#!/usr/bin/env python3
"""Adversarial harness for the koala-transfer guest agent (W04A2A).

Drives the agent binary over its binary stdio framing against real
directories. Frames and the canonical manifest are computed independently
here. Usage:

    transfer_agent_harness.py AGENT FAULT_AGENT WORKDIR RESULTS_JSON
"""
import hashlib
import json
import os
import platform
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import time
from pathlib import Path

F_ENTRY, F_CONTENT, F_MANIFEST, F_QUERY, F_CANCEL = 1, 2, 3, 4, 5
F_ACK, F_MANIFEST_ACK, F_ERROR = 0x81, 0x82, 0x83
DIR, REG, LNK = 0, 1, 2
KIND = {DIR: "directory", REG: "regular", LNK: "symlink"}
ZERO = bytes(32)

AGENT = FAULT_AGENT = WORK = None
RESULTS = []
CASE_COUNTER = [0]


# ---------- Encoding ----------

def frame(kind, payload=b""):
    return struct.pack(">IB", len(payload) + 1, kind) + payload


def entry(path, kind, mode, data=None, target=None, size=None, digest=None):
    path_b = path if isinstance(path, bytes) else path.encode()
    target_b = (target if isinstance(target, bytes) else target.encode()) if target else b""
    if kind == REG:
        size = len(data) if size is None else size
        digest = hashlib.sha256(data).digest() if digest is None else digest
    else:
        size = 0 if size is None else size
        digest = ZERO if digest is None else digest
    payload = struct.pack(">BIQ", kind, mode, size) + digest
    payload += struct.pack(">H", len(path_b)) + path_b + struct.pack(">H", len(target_b)) + target_b
    return frame(F_ENTRY, payload)


def content(transfer_offset, entry_offset, data):
    return frame(F_CONTENT, struct.pack(">QQ", transfer_offset, entry_offset) + data)


def manifest_lines(items):
    """items: list of (path_bytes, kind, mode, size, digest_bytes|None, target_bytes|None)."""
    h = hashlib.sha256()
    total = 0
    for path, kind, mode, size, digest, target in sorted(items, key=lambda i: i[0]):
        size_text = str(size).encode() if kind == REG else b"-"
        sha_text = b"sha256:" + digest.hex().encode() if kind == REG else b"-"
        h.update(b"\t".join([KIND[kind].encode(), path, format(mode, "o").encode(), size_text,
                             sha_text, target if kind == LNK else b"-"]) + b"\n")
        if kind == REG:
            total += size
    h.update(f"total\t{len(items)}\t{total}\n".encode())
    return h.digest(), total


class Tree:
    """An in-memory transfer tree producing frames in parent-first order."""

    def __init__(self):
        self.items = []  # (path, kind, mode, data, target)

    def dir(self, path, mode=0o755):
        self.items.append((path, DIR, mode, None, None)); return self

    def file(self, path, data, mode=0o644):
        self.items.append((path, REG, mode, data, None)); return self

    def link(self, path, target):
        self.items.append((path, LNK, 0o777, None, target)); return self

    def manifest(self):
        digest, total = manifest_lines([
            (p.encode(), k, m, len(d) if k == REG else 0,
             hashlib.sha256(d).digest() if k == REG else None, t.encode() if t else None)
            for p, k, m, d, t in self.items])
        return digest, len(self.items), total

    def frames(self, chunk=65536):
        out, offset = [], 0
        for path, kind, mode, data, target in self.items:
            out.append(entry(path, kind, mode, data=data, target=target))
            if kind == REG:
                for start in range(0, len(data), chunk):
                    piece = data[start:start + chunk]
                    out.append(content(offset, start, piece))
                    offset += len(piece)
        digest, count, total = self.manifest()
        out.append(frame(F_MANIFEST, digest + struct.pack(">QQ", count, total)))
        return out


def standard_tree():
    big = bytes((i * 7) % 251 for i in range(150_000))
    return (Tree().dir("d").file("d/a.bin", big, 0o640).link("d/link", "a.bin")
            .file("b.txt", b"small", 0o600).file("empty", b"")
            .dir("ro", 0o555).file("ro/f", b"read-only parent", 0o444)
            .dir("名前").file("名前/ファイル", b"unicode"))


# ---------- Process plumbing ----------

class Agent:
    def __init__(self, args, binary=None, env=None):
        self.proc = subprocess.Popen([binary or AGENT] + args, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     env={**os.environ, **(env or {})})
        self.replies = []

    def send(self, data):
        try:
            self.proc.stdin.write(data); self.proc.stdin.flush(); return True
        except (BrokenPipeError, OSError):
            return False

    def read_frame(self):
        header = self._read(5)
        if header is None:
            return None
        length, kind = struct.unpack(">IB", header)
        payload = self._read(length - 1) if length > 1 else b""
        return kind, payload

    def _read(self, n):
        data = b""
        while len(data) < n:
            chunk = self.proc.stdout.read(n - len(data))
            if not chunk:
                return None
            data += chunk
        return data

    def close_input(self):
        try:
            self.proc.stdin.close()
        except OSError:
            pass

    def finish(self, timeout=30):
        self.close_input()
        frames = []
        while True:
            f = self.read_frame()
            if f is None:
                break
            frames.append(f)
        self.proc.wait(timeout=timeout)
        self.proc.stdout.close(); self.proc.stderr.close()
        return frames


def run_receive(dest, frames, policy="fail-if-exists", tid=None, limits=(100, 1 << 24, 1 << 24),
                binary=None, env=None, state=None, per_frame=None):
    """Sends frames one at a time, reading the reply to each, like a credit-1 window."""
    tid = tid or new_id()
    state = state or str(WORK / "state")
    agent = Agent(["receive", str(dest), policy, tid, *map(str, limits), state], binary, env)
    replies = []
    for index, data in enumerate(frames):
        if per_frame:
            per_frame(index, tid)
        if not agent.send(data):
            break
        complete = len(data) >= 5 and len(data) == 4 + struct.unpack(">I", data[:4])[0]
        kind = data[4] if complete else None
        if kind in (F_ENTRY, F_CONTENT, F_QUERY, F_MANIFEST):
            reply = agent.read_frame()
            if reply is None:
                break
            replies.append(reply)
            if reply[0] == F_ERROR:
                break
            if kind == F_MANIFEST:
                reply2 = None if reply[0] == F_MANIFEST_ACK else agent.read_frame()
                if reply2:
                    replies.append(reply2)
    replies += agent.finish()
    return tid, replies, agent.proc.returncode


def error_of(replies):
    for kind, payload in replies:
        if kind == F_ERROR:
            return payload.decode()
    return None


def new_id():
    CASE_COUNTER[0] += 1
    return f"t{CASE_COUNTER[0]:04d}-{os.getpid()}"


# ---------- Filesystem inspection ----------

def snapshot(root):
    """Byte-exact, no-follow description of a tree (or None when absent)."""
    root = Path(root)
    try:
        st = os.lstat(root)
    except FileNotFoundError:
        return None
    if stat.S_ISLNK(st.st_mode):
        return ("link", os.readlink(root))
    if not stat.S_ISDIR(st.st_mode):
        return ("file", stat.S_IMODE(st.st_mode), root.read_bytes())
    out = {}
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        for name in dirnames + filenames:
            path = Path(dirpath) / name
            rel = str(path.relative_to(root))
            st = os.lstat(path)
            if stat.S_ISLNK(st.st_mode):
                out[rel] = ("link", os.readlink(path))
            elif stat.S_ISDIR(st.st_mode):
                out[rel] = ("dir", stat.S_IMODE(st.st_mode))
            else:
                out[rel] = ("file", stat.S_IMODE(st.st_mode), path.read_bytes())
    return ("dir", out)


def expected_snapshot(tree):
    out = {}
    for path, kind, mode, data, target in tree.items:
        out[path] = {DIR: ("dir", mode), REG: ("file", mode, data), LNK: ("link", target)}[kind]
    return ("dir", out)


def stagings(parent):
    return sorted(p.name for p in Path(parent).iterdir() if p.name.startswith(".koala-transfer-"))


def make_writable_and_remove(path):
    path = Path(path)
    if not os.path.lexists(path):
        return
    if path.is_symlink() or not path.is_dir():
        path.unlink(); return
    for dirpath, dirnames, _ in os.walk(path, followlinks=False):
        os.chmod(dirpath, 0o700)
        for name in dirnames:
            p = Path(dirpath) / name
            if not p.is_symlink():
                os.chmod(p, 0o700)
    shutil.rmtree(path)


def fresh(name):
    case = WORK / name
    make_writable_and_remove(case)
    case.mkdir(parents=True)
    outside = case / "outside"
    outside.mkdir()
    (outside / "keep").write_bytes(b"outside")
    parent = case / "parent"
    parent.mkdir()
    return case, parent, outside


def record(name, ok, detail=""):
    RESULTS.append({"case": name, "passed": bool(ok), "detail": detail})
    print(("PASS " if ok else "FAIL ") + name + (f": {detail}" if detail and not ok else ""),
          flush=True)


class CaseTimeout(Exception):
    pass


def on_alarm(signum, frame_):
    raise CaseTimeout("case exceeded 60 s")


def check(name, fn):
    signal.signal(signal.SIGALRM, on_alarm)
    signal.alarm(60)
    try:
        ok, detail = fn()
    except Exception as error:  # a crash or hang in a case is a failure, not a harness abort
        ok, detail = False, f"exception {type(error).__name__}: {error}"
    finally:
        signal.alarm(0)
    record(name, ok, detail)


# ---------- Receive cases ----------

def receive_valid():
    case, parent, outside = fresh("receive-valid")
    tree = standard_tree()
    dest = parent / "dest"
    tid, replies, code = run_receive(dest, tree.frames())
    digest = tree.manifest()[0]
    acks = [p for k, p in replies if k == F_ACK]
    contiguous = all(struct.unpack(">QQ", a)[0] <= struct.unpack(">QQ", b)[0]
                     for a, b in zip(acks, acks[1:]))
    record_text = (WORK / "state" / f"{tid}.committed").read_text()
    ok = (code == 0 and replies[-1] == (F_MANIFEST_ACK, digest)
          and snapshot(dest) == expected_snapshot(tree) and stagings(parent) == []
          and record_text == f"v1 committed sha256:{digest.hex()}\n" and contiguous
          and snapshot(outside) == ("dir", {"keep": ("file", 0o600, b"outside")}))
    return ok, f"code={code} replies={replies[-1:]} snapshot_equal={snapshot(dest) == expected_snapshot(tree)}"


def receive_empty_tree():
    case, parent, _ = fresh("receive-empty")
    tree = Tree()
    tid, replies, code = run_receive(parent / "dest", tree.frames())
    return (code == 0 and replies[-1][0] == F_MANIFEST_ACK and snapshot(parent / "dest") == ("dir", {})
            and os.stat(parent / "dest").st_mode & 0o777 == 0o755), f"{code} {replies}"


def preexisting(parent):
    old = parent / "dest"
    old.mkdir()
    (old / "old.txt").write_bytes(b"old content")
    (old / "sub").mkdir()
    (old / "sub" / "x").write_bytes(b"x")
    os.chmod(old / "sub", 0o555)
    return snapshot(old)


def receive_replace():
    case, parent, _ = fresh("receive-replace")
    preexisting(parent)
    tree = standard_tree()
    _, replies, code = run_receive(parent / "dest", tree.frames(), policy="replace")
    return (code == 0 and snapshot(parent / "dest") == expected_snapshot(tree)
            and stagings(parent) == []), f"{code} {error_of(replies)} stagings={stagings(parent)}"


def receive_fail_if_exists():
    case, parent, _ = fresh("receive-exists")
    before = preexisting(parent)
    _, replies, code = run_receive(parent / "dest", standard_tree().frames())
    return (code == 1 and error_of(replies) == "TRANSFER_EXISTS"
            and snapshot(parent / "dest") == before and stagings(parent) == []), \
        f"{code} {error_of(replies)}"


def receive_dest_symlink(policy):
    def run():
        case, parent, outside = fresh(f"receive-dest-symlink-{policy}")
        os.symlink(outside, parent / "dest")
        before = snapshot(outside)
        tree = standard_tree()
        _, replies, code = run_receive(parent / "dest", tree.frames(), policy=policy)
        if policy == "fail-if-exists":
            ok = (error_of(replies) == "TRANSFER_EXISTS"
                  and os.readlink(parent / "dest") == str(outside))
        else:
            ok = code == 0 and snapshot(parent / "dest") == expected_snapshot(tree)
        return ok and snapshot(outside) == before and stagings(parent) == [], \
            f"{code} {error_of(replies)}"
    return run


def receive_replace_file():
    case, parent, _ = fresh("receive-replace-file")
    (parent / "dest").write_bytes(b"a regular file")
    tree = Tree().file("f", b"new")
    _, replies, code = run_receive(parent / "dest", tree.frames(), policy="replace")
    return code == 0 and snapshot(parent / "dest") == expected_snapshot(tree), f"{code} {error_of(replies)}"


def rejected(name, frames, expected, limits=(100, 1 << 24, 1 << 24), alternatives=()):
    """A violating stream fails with EXPECTED and leaves nothing behind."""
    def run():
        case, parent, outside = fresh("reject-" + name)
        before_outside = snapshot(outside)
        _, replies, code = run_receive(parent / "dest", frames, limits=limits)
        error = error_of(replies)
        ok = (code == 1 and (error == expected or error in alternatives)
              and not os.path.lexists(parent / "dest") and stagings(parent) == []
              and snapshot(outside) == before_outside
              and all(k != F_MANIFEST_ACK for k, _ in replies))
        return ok, f"code={code} error={error} dest={os.path.lexists(parent / 'dest')} stagings={stagings(parent)}"
    return run


def manifest_frame(tree, digest=None, count=None, total=None):
    d, c, t = tree.manifest()
    return frame(F_MANIFEST, (digest or d) + struct.pack(">QQ", c if count is None else count,
                                                         t if total is None else total))


def receive_rejections():
    cases = []
    bad_paths = {
        "dotdot": "../x", "absolute": "/abs", "empty-component": "a//b", "dot": ".",
        "inner-dot": "a/./b", "inner-dotdot": "a/../b", "trailing-slash": "a/", "backslash": "a\\b",
        "tab": "a\tb", "newline": "a\nb", "del": "a\x7fb", "nul": b"a\x00b",
        "invalid-utf8": b"\xff", "overlong-utf8": b"\xc0\xaf", "surrogate-utf8": b"\xed\xa0\x80",
        "long-component": "x" * 256, "long-path": "/".join(["a"] * 2049), "empty": "",
    }
    for label, path in bad_paths.items():
        cases.append(("path-" + label, [entry(path, DIR, 0o755)], "TRANSFER_INVALID_PATH", {}))
    d = Tree().dir("d").file("d/a", b"hello")
    data = b"x" * 100_000
    cases += [
        ("duplicate", [entry("d", DIR, 0o755), entry("d", DIR, 0o755)], "TRANSFER_INVALID_ENTRY", {}),
        ("parent-missing", [entry("x/y", DIR, 0o755)], "TRANSFER_INVALID_ENTRY", {}),
        ("parent-is-file", [entry("f", REG, 0o644, b""), entry("f/y", DIR, 0o755)],
         "TRANSFER_INVALID_ENTRY", {}),
        ("parent-is-symlink", [entry("l", LNK, 0o777, target="."), entry("l/y", DIR, 0o755)],
         "TRANSFER_INVALID_ENTRY", {}),
        ("kind-hardlink", [frame(F_ENTRY, struct.pack(">BIQ", 3, 0o644, 0) + ZERO +
                                 struct.pack(">H", 1) + b"h" + struct.pack(">H", 1) + b"d")],
         "TRANSFER_INVALID_ENTRY", {}),
        ("mode-setuid", [entry("f", REG, 0o4755, b"")], "TRANSFER_INVALID_ENTRY", {}),
        ("mode-sticky-dir", [entry("d", DIR, 0o1777)], "TRANSFER_INVALID_ENTRY", {}),
        ("dir-with-size", [entry("d", DIR, 0o755, size=1)], "TRANSFER_INVALID_ENTRY", {}),
        ("dir-with-digest", [entry("d", DIR, 0o755, digest=b"\x01" * 32)], "TRANSFER_INVALID_ENTRY", {}),
        ("dir-with-target", [entry("d", DIR, 0o755, target="x")], "TRANSFER_INVALID_ENTRY", {}),
        ("symlink-mode", [entry("l", LNK, 0o755, target="x")], "TRANSFER_INVALID_ENTRY", {}),
        ("symlink-no-target", [entry("l", LNK, 0o777)], "TRANSFER_INVALID_ENTRY", {}),
        ("symlink-escape", [entry("l", LNK, 0o777, target="../x")], "TRANSFER_INVALID_ENTRY", {}),
        ("symlink-escape-deep", [entry("d", DIR, 0o755), entry("d/l", LNK, 0o777, target="a/../../../x")],
         "TRANSFER_INVALID_ENTRY", {}),
        ("symlink-absolute", [entry("l", LNK, 0o777, target="/etc/passwd")], "TRANSFER_INVALID_ENTRY", {}),
        ("symlink-control", [entry("l", LNK, 0o777, target="a\nb")], "TRANSFER_INVALID_ENTRY", {}),
        ("content-without-file", [entry("d", DIR, 0o755), content(0, 0, b"x")], "TRANSFER_OFFSET", {}),
        ("content-gap", [entry("f", REG, 0o644, data), content(0, 0, data[:65536]),
                         content(65537, 65537, data[65537:65538])], "TRANSFER_OFFSET", {}),
        ("content-repeat", [entry("f", REG, 0o644, data), content(0, 0, data[:65536]),
                            content(0, 0, data[:65536])], "TRANSFER_OFFSET", {}),
        ("content-reorder", [entry("f", REG, 0o644, data), content(65536, 65536, data[65536:])],
         "TRANSFER_OFFSET", {}),
        ("content-entry-offset-mismatch", [entry("f", REG, 0o644, data), content(0, 1, data[:10])],
         "TRANSFER_OFFSET", {}),
        ("content-past-size", [entry("f", REG, 0o644, b"abc"), content(0, 0, b"abcd")],
         "TRANSFER_OFFSET", {}),
        ("content-empty", [entry("f", REG, 0o644, b"abc"), frame(F_CONTENT, struct.pack(">QQ", 0, 0))],
         "TRANSFER_PROTOCOL", {}),
        ("content-oversized", [entry("f", REG, 0o644, b"x" * 70000), content(0, 0, b"x" * 65537)],
         "TRANSFER_PROTOCOL", {}),
        ("substitution", [entry("f", REG, 0o644, b"abc"), content(0, 0, b"abd")], "TRANSFER_CHECKSUM", {}),
        ("truncated-file-then-entry", [entry("f", REG, 0o644, b"abc"), content(0, 0, b"ab"),
                                       entry("g", DIR, 0o755)], "TRANSFER_OFFSET", {}),
        ("truncated-file-then-manifest", [entry("f", REG, 0o644, b"abc"), content(0, 0, b"ab"),
                                          manifest_frame(Tree().file("f", b"abc"))], "TRANSFER_OFFSET", {}),
        ("budget-entries", d.frames(), "TRANSFER_BUDGET", {"limits": (1, 1 << 20, 1 << 20)}),
        ("budget-total", [entry("a", REG, 0o644, b"x" * 60), content(0, 0, b"x" * 60),
                          entry("b", REG, 0o644, b"x" * 60)],
         "TRANSFER_BUDGET", {"limits": (10, 100, 100)}),
        ("budget-entry", [entry("a", REG, 0o644, b"x" * 60)], "TRANSFER_INVALID_ENTRY",
         {"limits": (10, 100, 50)}),
        ("manifest-digest", d.frames()[:-1] + [manifest_frame(d, digest=b"\x00" * 32)],
         "TRANSFER_MANIFEST", {}),
        ("manifest-count", d.frames()[:-1] + [manifest_frame(d, count=1)], "TRANSFER_MANIFEST", {}),
        ("manifest-bytes", d.frames()[:-1] + [manifest_frame(d, total=4)], "TRANSFER_MANIFEST", {}),
        ("manifest-omits-entry", d.frames()[:-1] + [manifest_frame(Tree().dir("d"))],
         "TRANSFER_MANIFEST", {}),
        ("frame-zero-length", [struct.pack(">I", 0)], "TRANSFER_PROTOCOL", {}),
        ("frame-too-long", [struct.pack(">I", 70001)], "TRANSFER_PROTOCOL", {}),
        ("frame-unknown", [frame(9)], "TRANSFER_PROTOCOL", {}),
        ("frame-ack-from-host", [frame(F_ACK, bytes(16))], "TRANSFER_PROTOCOL", {}),
        ("entry-truncated", [frame(F_ENTRY, b"\x00" * 10)], "TRANSFER_PROTOCOL", {}),
        ("entry-length-lies", [frame(F_ENTRY, struct.pack(">BIQ", 0, 0o755, 0) + ZERO +
                                     struct.pack(">H", 9) + b"d" + struct.pack(">H", 0))],
         "TRANSFER_PROTOCOL", {}),
        ("query-with-payload", [frame(F_QUERY, b"x")], "TRANSFER_PROTOCOL", {}),
        ("manifest-short", [frame(F_MANIFEST, b"x" * 10)], "TRANSFER_PROTOCOL", {}),
        ("cancel", [entry("d", DIR, 0o755), frame(F_CANCEL)], "TRANSFER_CANCELLED", {}),
        ("eof-mid-file", [entry("f", REG, 0o644, b"abc"), content(0, 0, b"a")],
         "TRANSFER_CHANNEL_LOST", {}),
        ("eof-mid-frame", [entry("f", REG, 0o644, b"abc"), struct.pack(">IB", 20, F_CONTENT) + b"x"],
         "TRANSFER_CHANNEL_LOST", {}),
    ]
    # Trailing bytes after a well-formed entry payload.
    trailing = entry("d", DIR, 0o755)
    trailing = struct.pack(">I", struct.unpack(">I", trailing[:4])[0] + 1) + trailing[4:] + b"z"
    cases.append(("entry-trailing", [trailing], "TRANSFER_PROTOCOL", {}))
    for name, frames, expected, options in cases:
        check("receive-" + name, rejected(name, frames, expected, **options))


def receive_case_alias():
    """Aliases either fail at create (case-insensitive FS) or stay distinct; never overwrite."""
    case, parent, _ = fresh("receive-alias")
    tree = Tree().dir("d").file("d/x", b"lower").dir("D").file("D/x", b"upper")
    _, replies, code = run_receive(parent / "dest", tree.frames())
    if code == 0:
        snap = snapshot(parent / "dest")
        return snap == expected_snapshot(tree), "case-sensitive: both kept"
    return (error_of(replies) == "TRANSFER_INVALID_ENTRY" and not os.path.lexists(parent / "dest")
            and stagings(parent) == []), f"case-insensitive: {error_of(replies)}"


def receive_nfc_alias():
    case, parent, _ = fresh("receive-nfc-alias")
    tree = Tree().file("café", b"composed").file("café", b"decomposed")
    _, replies, code = run_receive(parent / "dest", tree.frames())
    if code == 0:
        return snapshot(parent / "dest") == expected_snapshot(tree), "non-normalizing: both kept"
    return (error_of(replies) == "TRANSFER_INVALID_ENTRY" and not os.path.lexists(parent / "dest")), \
        f"normalizing: {error_of(replies)}"


def receive_query():
    case, parent, _ = fresh("receive-query")
    tree = standard_tree()
    frames = tree.frames()
    agent = Agent(["receive", str(parent / "dest"), "fail-if-exists", new_id(), "100",
                   str(1 << 24), str(1 << 24), str(WORK / "state")])
    for data in frames[:3]:
        agent.send(data); agent.read_frame()
    agent.send(frame(F_QUERY))
    kind, payload = agent.read_frame()
    acknowledged = struct.unpack(">QQ", payload)
    for data in frames[3:]:
        agent.send(data); agent.read_frame()
    tail = agent.finish()
    return (kind == F_ACK and acknowledged == (65536, 2)
            and snapshot(parent / "dest") == expected_snapshot(tree)), f"{acknowledged} {tail[-1:]}"


def receive_terminal_record():
    case, parent, _ = fresh("receive-terminal")
    tid = new_id()
    tree = Tree().file("f", b"one")
    run_receive(parent / "dest", tree.frames(), tid=tid)
    _, replies, code = run_receive(parent / "dest2", tree.frames(), tid=tid)
    return (error_of(replies) == "TRANSFER_TERMINAL" and not os.path.lexists(parent / "dest2")), \
        f"{code} {error_of(replies)}"


def receive_parent_symlink():
    case, parent, outside = fresh("receive-parent-symlink")
    os.symlink(outside, parent / "via")
    before = snapshot(outside)
    _, replies, code = run_receive(parent / "via" / "dest", Tree().file("f", b"x").frames())
    return (error_of(replies) == "TRANSFER_INVALID_PATH" and snapshot(outside) == before), \
        f"{code} {error_of(replies)}"


def receive_relative_dest():
    _, replies, code = run_receive("relative/dest", Tree().frames())
    return error_of(replies) == "TRANSFER_INVALID_PATH", f"{code} {error_of(replies)}"


def receive_stale_symlinked_staging():
    case, parent, outside = fresh("receive-stale-staging")
    tid = new_id()
    os.symlink(outside, parent / f".koala-transfer-{tid}")
    before = snapshot(outside)
    tree = Tree().file("f", b"x")
    _, replies, code = run_receive(parent / "dest", tree.frames(), tid=tid)
    return (code == 0 and snapshot(outside) == before
            and snapshot(parent / "dest") == expected_snapshot(tree)
            and stagings(parent) == []), f"{code} {error_of(replies)}"


def receive_swap(depth):
    """After a directory is acknowledged, replace it with a symlink to outside."""
    def run():
        case, parent, outside = fresh(f"receive-swap-depth{depth}")
        before = snapshot(outside)
        dirs = ["d", "d/e", "d/e/f"][:depth]
        tree = Tree()
        for d in dirs:
            tree.dir(d)
        tree.file(dirs[-1] + "/payload", b"must not escape")
        frames = tree.frames()
        swapped = []

        def swap(index, tid):
            if index == depth:  # every directory is acknowledged, the file is next
                victim = parent / f".koala-transfer-{tid}" / dirs[-1]
                os.rename(victim, case / f"moved-{depth}")
                os.symlink(outside, victim)
                swapped.append(victim)
        _, replies, code = run_receive(parent / "dest", frames, per_frame=swap)
        ok = (swapped and error_of(replies) == "TRANSFER_INVALID_PATH"
              and snapshot(outside) == before and not os.path.lexists(parent / "dest")
              and stagings(parent) == [] and not (outside / "payload").exists())
        return ok, f"{code} {error_of(replies)} outside={snapshot(outside)}"
    return run


def receive_swap_staging_root():
    """Swapping the staging name itself is never published."""
    case, parent, outside = fresh("receive-swap-staging-root")
    before = snapshot(outside)
    tree = Tree().file("f", b"x")
    frames = tree.frames()

    def swap(index, tid):
        if index == len(frames) - 1:
            staging = parent / f".koala-transfer-{tid}"
            os.rename(staging, case / "moved-staging")
            os.symlink(outside, staging)
    _, replies, code = run_receive(parent / "dest", frames, per_frame=swap)
    return (error_of(replies) == "TRANSFER_STAGING" and not os.path.lexists(parent / "dest")
            and snapshot(outside) == before), f"{code} {error_of(replies)}"


def receive_parent_moved():
    """The destination parent renamed before publish: nothing is published there."""
    case, parent, outside = fresh("receive-parent-moved")
    tree = Tree().file("f", b"payload")
    frames = tree.frames()
    tid = new_id()
    agent = Agent(["receive", str(parent / "dest"), "fail-if-exists", tid, "100",
                   str(1 << 24), str(1 << 24), str(WORK / "state")], FAULT_AGENT,
                  {"KOALA_TRANSFER_PAUSE": "before-publish"})
    for data in frames[:-1]:
        agent.send(data); agent.read_frame()
    agent.send(frames[-1])
    os.waitpid(agent.proc.pid, os.WUNTRACED)
    moved = case / "moved-parent"
    os.rename(parent, moved)
    parent.mkdir()  # a different directory now has the original name
    os.kill(agent.proc.pid, signal.SIGCONT)
    replies = agent.finish()
    error = error_of(replies)
    return (error == "TRANSFER_PARENT_MOVED" and not os.path.lexists(parent / "dest")
            and not os.path.lexists(moved / "dest") and stagings(moved) == []
            and stagings(parent) == []), f"error={error}"


CHECKPOINTS = ["entry-created", "content-written", "file-fsynced", "dirs-fsynced",
               "before-publish", "after-prepare", "after-publish", "after-record"]


def recover(dest, tid):
    return subprocess.run([AGENT, "recover", str(dest), tid, str(WORK / "state")],
                          capture_output=True).returncode


def state_files(tid):
    return sorted(p.name for p in (WORK / "state").glob(f"{tid}.*"))


def receive_kill(checkpoint, with_preexisting):
    """Killed at each commit step: `recover` records the commit exactly when
    the new tree is at the destination, and leaves only that outcome."""
    def run():
        label = f"receive-kill-{checkpoint}-{'replace' if with_preexisting else 'absent'}"
        case, parent, outside = fresh(label)
        before = preexisting(parent) if with_preexisting else None
        tree = standard_tree()
        tid, replies, code = run_receive(
            parent / "dest", tree.frames(), policy="replace", binary=FAULT_AGENT,
            env={"KOALA_TRANSFER_FAULT": checkpoint})
        after = snapshot(parent / "dest")
        published = checkpoint in ("after-publish", "after-record")
        killed = code == -signal.SIGKILL
        consistent = after == (expected_snapshot(tree) if published else before)
        status = recover(parent / "dest", tid)
        recorded = state_files(tid) == ([f"{tid}.committed"] if published else [])
        again = recover(parent / "dest", tid)
        cleaned = (status == 0 and again == 0 and stagings(parent) == []
                   and snapshot(parent / "dest") == after
                   and state_files(tid) == ([f"{tid}.committed"] if published else []))
        return (killed and consistent and recorded and cleaned
                and all(k != F_MANIFEST_ACK for k, _ in replies)), \
            f"killed={killed} consistent={consistent} recorded={recorded} cleaned={cleaned}"
    return run


def receive_host_gone(variant):
    """The host stops reading mid-transfer: the agent's next write fails, and
    it still removes its staging tree and leaves the destination intact."""
    def run():
        case, parent, outside = fresh(f"receive-host-gone-{variant}")
        before = preexisting(parent)
        frames = standard_tree().frames()
        agent = Agent(["receive", str(parent / "dest"), "replace", new_id(), "100",
                       str(1 << 24), str(1 << 24), str(WORK / "state")])
        agent.send(frames[0]); agent.read_frame()
        agent.proc.stdout.close()
        if variant == "write":
            agent.send(frames[1])   # its acknowledgement cannot be delivered
        else:
            agent.close_input()     # end of input; its error report cannot be delivered
        code = agent.proc.wait(timeout=30)
        return (code != 0 and stagings(parent) == [] and snapshot(parent / "dest") == before), \
            f"code={code} stagings={stagings(parent)}"
    return run


def recover_identity_mismatch():
    """Published, then the destination was replaced before recovery: the
    other directory at the name is not this transfer's tree."""
    case, parent, outside = fresh("recover-identity-mismatch")
    tree = standard_tree()
    tid, _, code = run_receive(parent / "dest", tree.frames(), binary=FAULT_AGENT,
                               env={"KOALA_TRANSFER_FAULT": "after-publish"})
    os.rename(parent / "dest", case / "moved-away")
    (parent / "dest").mkdir()
    status = recover(parent / "dest", tid)
    return (code == -signal.SIGKILL and status == 0 and state_files(tid) == []
            and snapshot(parent / "dest") == ("dir", {}) and stagings(parent) == []), \
        f"status={status} files={state_files(tid)}"


def recover_forged_prepared():
    """A forged or malformed intent record never yields a commit record."""
    case, parent, outside = fresh("recover-forged-prepared")
    (parent / "dest").mkdir()
    st = os.lstat(parent / "dest")
    results = []
    for text in [f"v1 prepared sha256:{'a' * 64} {st.st_dev} {st.st_ino + 1}\n",
                 f"v1 prepared sha256:{'g' * 64} {st.st_dev} {st.st_ino}\n",
                 "garbage\n"]:
        tid = new_id()
        (WORK / "state").mkdir(exist_ok=True)
        (WORK / "state" / f"{tid}.prepared").write_text(text)
        status = recover(parent / "dest", tid)
        results.append(status == 0 and state_files(tid) == [])
    # The intent record as a symlink is not followed.
    tid = new_id()
    os.symlink(outside / "target", WORK / "state" / f"{tid}.prepared")
    (outside / "target").write_text(f"v1 prepared sha256:{'a' * 64} {st.st_dev} {st.st_ino}\n")
    status = recover(parent / "dest", tid)
    results.append(status == 0 and not (WORK / "state" / f"{tid}.committed").exists())
    return all(results), f"{results}"


def recover_removes_temporaries():
    """Temporaries left by a crash while writing a state record are removed."""
    case, parent, outside = fresh("recover-temporaries")
    tid = new_id()
    (WORK / "state").mkdir(exist_ok=True)
    for name in [f"{tid}.prepared.tmp", f"{tid}.committed.tmp"]:
        (WORK / "state" / name).write_text("partial")
    status = recover(parent / "dest", tid)
    return status == 0 and state_files(tid) == [], f"status={status} files={state_files(tid)}"


# ---------- Secret files (W06B2) ----------

def on_tmpfs(path):
    """The filesystem type of PATH's mount, from /proc/self/mountinfo."""
    best, kind = "", None
    try:
        lines = Path("/proc/self/mountinfo").read_text().splitlines()
    except OSError:
        return False
    target = os.path.realpath(path)
    for line in lines:
        left, right = line.split(" - ", 1)
        mount = left.split()[4]
        if (target == mount or target.startswith(mount.rstrip("/") + "/")) and len(mount) >= len(best):
            best, kind = mount, right.split()[0]
    return kind == "tmpfs"


def install(dest, value):
    result = subprocess.run([AGENT, "install-secret", str(dest)], input=value, capture_output=True)
    return result.returncode, result.stdout + result.stderr


def install_secret_cases():
    """install-secret: tmpfs only, exclusive, no-follow parents, bounded,
    and silent: no output ever echoes the value."""
    case, parent, outside = fresh("install-secret")
    value = b"canary-" + os.urandom(12).hex().encode()
    if platform.system() != "Linux":
        code, output = install(parent / "s", value)
        return (code == 2 and not os.path.lexists(parent / "s") and value not in output), f"host code={code}"
    tmpfs = on_tmpfs(parent)
    code, output = install(parent / "s", value)
    silent = value not in output
    if not tmpfs:
        return (code == 3 and not os.path.lexists(parent / "s") and silent), f"overlay code={code}"
    st = os.lstat(parent / "s")
    created = (code == 0 and stat.S_IMODE(st.st_mode) == 0o400 and st.st_uid == os.geteuid()
               and (parent / "s").read_bytes() == value)
    again, again_output = install(parent / "s", b"other")
    kept = again == 4 and (parent / "s").read_bytes() == value
    oversize, _ = install(parent / "big", b"x" * 65537)
    empty, _ = install(parent / "empty", b"")
    os.symlink(outside, parent / "link")
    linked, _ = install(parent / "link" / "s", value)
    escaped = os.path.lexists(outside / "s")
    relative, _ = install("relative/s", value)
    return (created and kept and oversize == 5 and not os.path.lexists(parent / "big")
            and empty == 5 and linked != 0 and not escaped and relative == 2 and silent
            and value not in again_output), \
        f"code={code} kept={kept} oversize={oversize} empty={empty} linked={linked} relative={relative}"


def receive_refuses_after_prepare():
    """A transfer whose earlier attempt may have published cannot restart."""
    case, parent, outside = fresh("receive-refuses-after-prepare")
    tree = standard_tree()
    tid, _, _ = run_receive(parent / "dest", tree.frames(), binary=FAULT_AGENT,
                            env={"KOALA_TRANSFER_FAULT": "after-prepare"})
    _, replies, _ = run_receive(parent / "dest", tree.frames(), tid=tid)
    error = error_of(replies)
    return (error == "TRANSFER_TERMINAL" and not os.path.lexists(parent / "dest")), f"error={error}"


def completed_receive_leaves_only_the_record():
    case, parent, outside = fresh("receive-state-files")
    tid, replies, code = run_receive(parent / "dest", standard_tree().frames())
    return (code == 0 and state_files(tid) == [f"{tid}.committed"]), f"{state_files(tid)}"


def abort_only_removes_staging():
    case, parent, outside = fresh("abort-staging-only")
    tid = new_id()
    staging = parent / f".koala-transfer-{tid}"
    (staging / "a" / "b").mkdir(parents=True)
    (staging / "a" / "b" / "f").write_bytes(b"x")
    os.symlink(outside, staging / "a" / "escape")
    os.chmod(staging / "a" / "b", 0o500)
    os.chmod(staging / "a", 0o500)
    (parent / "neighbour").write_bytes(b"keep")
    before = snapshot(outside)
    result = subprocess.run([AGENT, "abort", str(parent / "dest"), tid], capture_output=True)
    return (result.returncode == 0 and not os.path.lexists(staging) and snapshot(outside) == before
            and (parent / "neighbour").read_bytes() == b"keep"), f"{result.returncode}"


# ---------- Send cases ----------

def run_send(src, limits=(1000, 1 << 26, 1 << 26), binary=None, env=None, interact=None):
    agent = Agent(["send", str(src), new_id(), *map(str, limits)], binary, env)
    if interact:
        interact(agent)
    frames = []
    while True:
        f = agent.read_frame()
        if f is None:
            break
        frames.append(f)
    agent.close_input()
    agent.proc.wait(timeout=30)
    agent.proc.stdout.close(); agent.proc.stderr.close()
    return frames, agent.proc.returncode


def parse_send(frames):
    """Independently validates a send stream and rebuilds the tree."""
    items, files, offset, current, seen = [], {}, 0, None, set()
    for kind, payload in frames:
        if kind == F_ENTRY:
            if current and current[2] != current[1]:
                raise ValueError("entry before file complete")
            k, mode, size = struct.unpack(">BIQ", payload[:13])
            digest = payload[13:45]
            plen = struct.unpack(">H", payload[45:47])[0]
            path = payload[47:47 + plen]
            tlen = struct.unpack(">H", payload[47 + plen:49 + plen])[0]
            target = payload[49 + plen:49 + plen + tlen]
            parent = path.rsplit(b"/", 1)[0] if b"/" in path else None
            if path in seen or (parent is not None and parent not in seen):
                raise ValueError(f"order {path}")
            seen.add(path)
            items.append((path, k, mode, size, digest if k == REG else None, target if k == LNK else None))
            if k == REG:
                files[path] = bytearray()
                current = [path, size, 0, hashlib.sha256(), digest]
                if size == 0:
                    current = None
            else:
                current = None
        elif kind == F_CONTENT:
            t, e = struct.unpack(">QQ", payload[:16])
            data = payload[16:]
            if current is None or t != offset or e != current[2]:
                raise ValueError("offset")
            files[current[0]] += data
            current[2] += len(data); current[3].update(data); offset += len(data)
            if current[2] == current[1]:
                if current[3].digest() != current[4]:
                    raise ValueError("digest")
                current = None
        elif kind == F_MANIFEST:
            digest, total = manifest_lines(items)
            if payload != digest + struct.pack(">QQ", len(items), total):
                raise ValueError("manifest")
            return items, files
        elif kind == F_ERROR:
            raise ValueError("error " + payload.decode())
    raise ValueError("no manifest")


def build_source(root):
    root.mkdir()
    (root / "d").mkdir()
    (root / "d" / "a.bin").write_bytes(bytes((i * 13) % 251 for i in range(200_000)))
    os.symlink("a.bin", root / "d" / "link")
    (root / "b.txt").write_bytes(b"small")
    os.chmod(root / "b.txt", 0o600)
    (root / "empty").write_bytes(b"")
    (root / "s").write_bytes(b"#!/bin/sh\n")
    os.chmod(root / "s", 0o4755)
    (root / "ro").mkdir()
    (root / "ro" / "f").write_bytes(b"r")
    os.chmod(root / "ro", 0o555)


def send_valid():
    case, parent, _ = fresh("send-valid")
    src = parent / "src"
    build_source(src)
    frames, code = run_send(src)
    items, files = parse_send(frames)
    by_path = {i[0]: i for i in items}
    ok = (code == 0 and files[b"d/a.bin"] == (src / "d" / "a.bin").read_bytes()
          and by_path[b"d/link"][5] == b"a.bin" and by_path[b"s"][2] == 0o755
          and by_path[b"ro"][2] == 0o555 and len(items) == 8)
    # Round trip: the send stream, re-encoded, is accepted by receive.
    tree = Tree()
    for path, k, mode, size, digest, target in items:
        p = path.decode()
        if k == DIR:
            tree.dir(p, mode)
        elif k == REG:
            tree.file(p, bytes(files[path]), mode)
        else:
            tree.link(p, target.decode())
    _, replies, rcode = run_receive(parent / "copy", tree.frames())
    copy = snapshot(parent / "copy")
    original = snapshot(src)
    original[1]["s"] = ("file", 0o755, original[1]["s"][2])  # setuid is masked
    return ok and rcode == 0 and copy == original, f"code={code} rcode={rcode}"


def send_rejects(name, prepare, expected, limits=(1000, 1 << 26, 1 << 26)):
    def run():
        case, parent, outside = fresh("send-" + name)
        src = parent / "src"
        src.mkdir()
        (src / "ok").write_bytes(b"fine")
        prepare(src, outside)
        frames, code = run_send(src, limits=limits)
        error = next((p.decode() for k, p in frames if k == F_ERROR), None)
        return (code == 1 and error == expected and all(k != F_MANIFEST for k, _ in frames)), \
            f"code={code} error={error}"
    return run


def send_cases():
    def fifo(src, _): os.mkfifo(src / "fifo")

    def sock(src, _):
        s = socket.socket(socket.AF_UNIX)
        cwd = os.getcwd()
        os.chdir(src)  # AF_UNIX paths are short; bind relative to the source
        try:
            s.bind("sock")
        finally:
            os.chdir(cwd)
            s.close()

    def hardlink(src, _): os.link(src / "ok", src / "ok2")
    def escape(src, outside): os.symlink("../../outside", src / "esc")
    def absolute(src, outside): os.symlink(str(outside), src / "abs")
    def newline(src, _): (src / "bad\nname").write_bytes(b"x")
    def backslash(src, _): (src / "bad\\name").write_bytes(b"x")
    def big(src, _): (src / "big").write_bytes(b"x" * 101)
    def many(src, _):
        for i in range(5):
            (src / f"f{i}").write_bytes(b"")
    def devnode(src, _):
        os.symlink("/dev/null", src / "devlink")  # absolute link: rejected as escaping
    cases = [("fifo", fifo, "TRANSFER_INVALID_ENTRY", {}),
             ("socket", sock, "TRANSFER_INVALID_ENTRY", {}),
             ("hardlink", hardlink, "TRANSFER_INVALID_ENTRY", {}),
             ("symlink-escape", escape, "TRANSFER_INVALID_ENTRY", {}),
             ("symlink-absolute", absolute, "TRANSFER_INVALID_ENTRY", {}),
             ("symlink-to-device", devnode, "TRANSFER_INVALID_ENTRY", {}),
             ("name-newline", newline, "TRANSFER_INVALID_PATH", {}),
             ("name-backslash", backslash, "TRANSFER_INVALID_PATH", {}),
             ("budget-entry", big, "TRANSFER_INVALID_ENTRY", {"limits": (100, 1000, 100)}),
             ("budget-total", big, "TRANSFER_BUDGET", {"limits": (100, 102, 1000)}),
             ("budget-entries", many, "TRANSFER_BUDGET", {"limits": (3, 1000, 1000)})]
    if os.geteuid() == 0:
        cases.append(("device", lambda src, _: os.mknod(src / "null", stat.S_IFCHR | 0o600,
                                                        os.makedev(1, 3)),
                      "TRANSFER_INVALID_ENTRY", {}))
    for name, prepare, expected, options in cases:
        check("send-" + name, send_rejects(name, prepare, expected, **options))


def send_root_symlink():
    case, parent, outside = fresh("send-root-symlink")
    os.symlink(outside, parent / "src")
    frames, code = run_send(parent / "src")
    error = next((p.decode() for k, p in frames if k == F_ERROR), None)
    return error == "TRANSFER_INVALID_PATH", f"{code} {error}"


def send_changed(mutation):
    def run():
        case, parent, _ = fresh(f"send-changed-{mutation}")
        src = parent / "src"
        src.mkdir()
        target = src / "f"
        target.write_bytes(b"a" * 100_000)

        def interact(agent):
            pid, status = os.waitpid(agent.proc.pid, os.WUNTRACED)
            if mutation == "substitute":
                with open(target, "r+b") as handle:
                    handle.seek(70_000); handle.write(b"b")
            else:
                with open(target, "ab") as handle:
                    handle.write(b"more")
            os.kill(agent.proc.pid, signal.SIGCONT)
        frames, code = run_send(src, binary=FAULT_AGENT,
                                env={"KOALA_TRANSFER_PAUSE": "send-hashed"}, interact=interact)
        error = next((p.decode() for k, p in frames if k == F_ERROR), None)
        return (error == "TRANSFER_CHECKSUM" and all(k != F_MANIFEST for k, _ in frames)), \
            f"{code} {error}"
    return run


def send_cancel():
    case, parent, _ = fresh("send-cancel")
    src = parent / "src"
    src.mkdir()
    for i in range(4):
        (src / f"f{i}").write_bytes(os.urandom(1 << 20))

    def interact(agent):
        agent.read_frame()  # the first entry is out; cancel now
        agent.send(frame(F_CANCEL))
    frames, code = run_send(src, interact=interact)
    error = next((p.decode() for k, p in frames if k == F_ERROR), None)
    return (error == "TRANSFER_CANCELLED" and all(k != F_MANIFEST for k, _ in frames)), \
        f"{code} {error}"


# ---------- W04C: single-file roots ----------

FILE_DATA = bytes((i * 13) % 256 for i in range(200_000))


def file_root(data=FILE_DATA, mode=0o640):
    return Tree().file("", data, mode)


def receive_file_root():
    case, parent, _ = fresh("receive-file-root")
    tree = file_root()
    tid, replies, code = run_receive(parent / "dest", tree.frames())
    digest = tree.manifest()[0]
    record_text = (WORK / "state" / f"{tid}.committed").read_text()
    return (code == 0 and replies[-1] == (F_MANIFEST_ACK, digest)
            and snapshot(parent / "dest") == ("file", 0o640, FILE_DATA) and stagings(parent) == []
            and record_text == f"v1 committed sha256:{digest.hex()}\n"), \
        f"code={code} last={replies[-1:]} snapshot={str(snapshot(parent / 'dest'))[:60]}"


def receive_file_root_policies():
    case, parent, _ = fresh("receive-file-root-policies")
    (parent / "dest").write_bytes(b"old")
    os.chmod(parent / "dest", 0o600)
    _, refused, code1 = run_receive(parent / "dest", file_root().frames())
    kept = snapshot(parent / "dest") == ("file", 0o600, b"old")
    _, replaced, code2 = run_receive(parent / "dest", file_root(b"new", 0o755).frames(), policy="replace")
    swapped = snapshot(parent / "dest") == ("file", 0o755, b"new")
    (parent / "dir").mkdir(); (parent / "dir" / "x").write_bytes(b"x")
    _, over_dir, code3 = run_receive(parent / "dir", file_root(b"f", 0o644).frames(), policy="replace")
    return (error_of(refused) == "TRANSFER_EXISTS" and kept and code2 == 0 and swapped and code3 == 0
            and snapshot(parent / "dir") == ("file", 0o644, b"f") and stagings(parent) == []), \
        f"refused={error_of(refused)} kept={kept} swapped={swapped} over_dir={snapshot(parent / 'dir')}"


def receive_file_root_rejections():
    results = []
    data = b"payload"
    digest, total = manifest_lines([(b"", REG, 0o644, len(data), hashlib.sha256(data).digest(), None)])
    after = [entry("", REG, 0o644, data=data), content(0, 0, data), entry("x", REG, 0o644, data=b"")]
    variants = {
        "extra-entry": (after, "TRANSFER_INVALID_PATH"),
        "empty-dir": ([entry("", DIR, 0o755)], "TRANSFER_INVALID_PATH"),
        "empty-link": ([entry("", LNK, 0o777, target="x")], "TRANSFER_INVALID_PATH"),
        "empty-after-others": ([entry("a", REG, 0o644, data=b""), entry("", REG, 0o644, data=b"")],
                               "TRANSFER_INVALID_PATH"),
        "second-root": ([entry("", REG, 0o644, data=b""), entry("", REG, 0o644, data=b"")],
                        "TRANSFER_INVALID_PATH"),
    }
    for name, (frames, expected) in variants.items():
        case, parent, _ = fresh(f"receive-file-root-reject-{name}")
        _, replies, code = run_receive(parent / "dest", frames)
        results.append((name, error_of(replies) == expected and snapshot(parent / "dest") is None
                        and stagings(parent) == [], error_of(replies)))
    return all(ok for _, ok, _ in results), str([(n, e) for n, ok, e in results if not ok])


def receive_file_root_kill(checkpoint, with_preexisting):
    """Killed at each commit step: recover settles a file root by identity."""
    def run():
        label = f"receive-file-root-kill-{checkpoint}-{'replace' if with_preexisting else 'absent'}"
        case, parent, _ = fresh(label)
        if with_preexisting:
            (parent / "dest").write_bytes(b"before")
        before = snapshot(parent / "dest")
        tree = file_root()
        tid, replies, code = run_receive(
            parent / "dest", tree.frames(), policy="replace", binary=FAULT_AGENT,
            env={"KOALA_TRANSFER_FAULT": checkpoint})
        after = snapshot(parent / "dest")
        published = checkpoint in ("after-publish", "after-record")
        killed = code == -signal.SIGKILL
        consistent = after == (("file", 0o640, FILE_DATA) if published else before)
        status = recover(parent / "dest", tid)
        recorded = state_files(tid) == ([f"{tid}.committed"] if published else [])
        again = recover(parent / "dest", tid)
        cleaned = (status == 0 and again == 0 and stagings(parent) == []
                   and snapshot(parent / "dest") == after)
        return (killed and consistent and recorded and cleaned), \
            f"killed={killed} consistent={consistent} recorded={recorded} cleaned={cleaned}"
    return run


def send_file_root():
    case, parent, _ = fresh("send-file-root")
    src = parent / "src.bin"
    src.write_bytes(FILE_DATA)
    os.chmod(src, 0o640)
    frames, code = run_send(src)
    items, files = parse_send(frames)
    ok = (code == 0 and items == [(b"", REG, 0o640, len(FILE_DATA), hashlib.sha256(FILE_DATA).digest(), None)]
          and bytes(files[b""]) == FILE_DATA)
    # The stream received as a file root reproduces the file exactly.
    _, replies, rcode = run_receive(parent / "copy", [frame(k, p) for k, p in frames])
    return (ok and rcode == 0 and snapshot(parent / "copy") == ("file", 0o640, FILE_DATA)), \
        f"code={code} items={items[:1]} rcode={rcode}"


def send_file_root_rejections():
    results = []
    def hardlink(p):
        p.write_bytes(b"x"); os.link(p, p.parent / "other")
    def fifo(p): os.mkfifo(p)
    def symlink(p):
        (p.parent / "real").write_bytes(b"x"); os.symlink("real", p)
    for name, prepare, expected in [("hardlink", hardlink, "TRANSFER_INVALID_ENTRY"),
                                    ("fifo", fifo, "TRANSFER_INVALID_ENTRY"),
                                    ("symlink", symlink, "TRANSFER_INVALID_PATH")]:
        case, parent, _ = fresh(f"send-file-root-{name}")
        prepare(parent / "src")
        frames, code = run_send(parent / "src")
        error = next((p.decode() for k, p in frames if k == F_ERROR), None)
        results.append((name, error == expected and all(k != F_MANIFEST for k, _ in frames), error))
    return all(ok for _, ok, _ in results), str([(n, e) for n, ok, e in results if not ok])


def send_file_root_changed():
    """A file root that grows between hashing and sending is refused, as an
    entry is (the fault build pauses at `send-hashed`)."""
    case, parent, _ = fresh("send-file-root-changed")
    src = parent / "src"
    src.write_bytes(b"a" * 100_000)

    def interact(agent):
        os.waitpid(agent.proc.pid, os.WUNTRACED)
        with open(src, "ab") as handle:
            handle.write(b"more")
        os.kill(agent.proc.pid, signal.SIGCONT)
    frames, code = run_send(src, binary=FAULT_AGENT, env={"KOALA_TRANSFER_PAUSE": "send-hashed"},
                            interact=interact)
    error = next((p.decode() for k, p in frames if k == F_ERROR), None)
    return (error == "TRANSFER_CHECKSUM" and all(k != F_MANIFEST for k, _ in frames)), f"{code} {error}"


def main():
    global AGENT, FAULT_AGENT, WORK
    AGENT, FAULT_AGENT, WORK = sys.argv[1], sys.argv[2], Path(sys.argv[3]).resolve()
    WORK.mkdir(parents=True, exist_ok=True)
    os.umask(0o077)
    check("receive-valid", receive_valid)
    check("receive-empty-tree", receive_empty_tree)
    check("receive-replace", receive_replace)
    check("receive-fail-if-exists", receive_fail_if_exists)
    check("receive-dest-symlink-fail-if-exists", receive_dest_symlink("fail-if-exists"))
    check("receive-dest-symlink-replace", receive_dest_symlink("replace"))
    check("receive-replace-file", receive_replace_file)
    receive_rejections()
    check("receive-case-alias", receive_case_alias)
    check("receive-nfc-alias", receive_nfc_alias)
    check("receive-query", receive_query)
    check("receive-terminal-record", receive_terminal_record)
    check("receive-parent-symlink", receive_parent_symlink)
    check("receive-relative-dest", receive_relative_dest)
    check("receive-stale-symlinked-staging", receive_stale_symlinked_staging)
    for depth in (1, 2, 3):
        check(f"receive-swap-depth{depth}", receive_swap(depth))
    check("receive-swap-staging-root", receive_swap_staging_root)
    check("receive-parent-moved", receive_parent_moved)
    for checkpoint in CHECKPOINTS:
        for with_preexisting in (True, False):
            check(f"receive-kill-{checkpoint}-{'replace' if with_preexisting else 'absent'}",
                  receive_kill(checkpoint, with_preexisting))
    check("abort-only-removes-staging", abort_only_removes_staging)
    check("recover-identity-mismatch", recover_identity_mismatch)
    check("receive-host-gone-write", receive_host_gone("write"))
    check("receive-host-gone-eof", receive_host_gone("eof"))
    check("recover-forged-prepared", recover_forged_prepared)
    check("recover-temporaries", recover_removes_temporaries)
    check("receive-refuses-after-prepare", receive_refuses_after_prepare)
    check("receive-state-files", completed_receive_leaves_only_the_record)
    check("install-secret", install_secret_cases)
    check("send-valid-and-round-trip", send_valid)
    send_cases()
    check("send-root-symlink", send_root_symlink)
    check("send-changed-substitute", send_changed("substitute"))
    check("send-changed-grow", send_changed("grow"))
    check("send-cancel", send_cancel)
    check("receive-file-root", receive_file_root)
    check("receive-file-root-policies", receive_file_root_policies)
    check("receive-file-root-rejections", receive_file_root_rejections)
    for checkpoint in CHECKPOINTS:
        for with_preexisting in (True, False):
            check(f"receive-file-root-kill-{checkpoint}-{'replace' if with_preexisting else 'absent'}",
                  receive_file_root_kill(checkpoint, with_preexisting))
    check("send-file-root", send_file_root)
    check("send-file-root-rejections", send_file_root_rejections)
    check("send-file-root-changed", send_file_root_changed)
    failed = [r for r in RESULTS if not r["passed"]]
    uname = platform.uname()
    Path(sys.argv[4]).write_text(json.dumps({
        "platform": {"system": uname.system, "release": uname.release, "machine": uname.machine},
        "euid": os.geteuid(),
        "cases": RESULTS,
    }, indent=2, sort_keys=True))
    print(f"{len(RESULTS) - len(failed)}/{len(RESULTS)} cases passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
