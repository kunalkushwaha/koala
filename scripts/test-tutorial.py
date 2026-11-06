#!/usr/bin/env python3
"""D19A: run a user-guide tutorial as written, and check that it says what Koala prints.

  test-tutorial.py PAGE.md [--koala DIR] [--transcript FILE] [--timeout S]

Every ```console block of PAGE is run in order, in one bash shell in a
pseudo-terminal (120 columns), as a reader runs it in Terminal, so `cd` and
variables carry from one command to the next, and Koala prints what a person
sees. A carriage return starts its line again, as on screen (a progress line
leaves only its last state); terminal escapes are dropped. A line starting with `$ ` is a
command (a line ending in ` \\` continues it); the lines after it, up to the
next command, are the output the page shows. The command's stdout and stderr,
together, must match that output, and it must exit 0.

Matching, after both sides are normalised (UUIDs, sha256 digests, other long
hex IDs, dates and times):
  - a line must match exactly, apart from trailing spaces;
  - `…` inside a line matches any text;
  - a line that is only `…` matches any number of lines, including none.

Directives, in an HTML comment on the line just before a block:
  <!-- tutorial: skip -->        the block isn't run (an install, an interactive shell)
  <!-- tutorial: fails -->       its commands must exit non-zero
  <!-- tutorial: stdin TEXT -->  its commands read TEXT (and a newline) on stdin
  <!-- tutorial: answer A B … -->  its command is asked questions ending in `[y/N] `:
                                 the runner types A, then B, …, with echo on, as a
                                 reader would (the command must fit on one line)
  <!-- tutorial: file NAME -->   the next (non-console) block is a file the reader
                                 saves: it is written to NAME in the shell's folder
And, anywhere in the page, a hidden step that is run but not compared:
  <!-- tutorial-run: COMMAND -->

The page must leave the machine as it found it: the VMs, volumes, policies and
images `koala` lists are recorded before the first command and compared after
the last. --koala DIR puts DIR first on PATH (a build's bin directory).
--transcript FILE writes every command and its real output, as console blocks,
for writing the page from a real run.

Prints one PASS or FAIL line per command, and a RESULT line.
"""
import argparse
import fcntl
import os
import pty
import re
import select
import struct
import subprocess
import sys
import termios
import time
import uuid

DIRECTIVE = re.compile(r"^<!--\s*tutorial:\s*(skip|fails|stdin|file|answer)(?:\s+(.*?))?\s*-->\s*$")
HIDDEN = re.compile(r"^<!--\s*tutorial-run:\s*(.*?)\s*-->\s*$")

NORMALISE = [
    (re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"), "<uuid>"),
    (re.compile(r"sha256:[0-9a-f]{6,64}…?"), "sha256:<hex>"),
    (re.compile(r"\b(?=[0-9a-f]*[a-f])(?=[0-9a-f]*[0-9])[0-9a-f]{7,64}\b"), "<hex>"),
    (re.compile(r"\b\d{4}-\d{2}-\d{2}([T ]\d{2}:\d{2}:\d{2}(\.\d+)?Z?)?"), "<date>"),
    (re.compile(r"\b\d{2}:\d{2}:\d{2}\b"), "<time>"),
]


def normalise(line):
    line = line.rstrip()
    for pattern, replacement in NORMALISE:
        line = pattern.sub(replacement, line)
    return line


def parse(text):
    """Steps: ("cmd", command, expected_lines, mode, stdin) or ("hidden", command)."""
    steps, lines, i = [], text.split("\n"), 0
    pending = None
    while i < len(lines):
        line = lines[i]
        hidden = HIDDEN.match(line)
        if hidden:
            steps.append(("hidden", hidden.group(1)))
            i += 1
            continue
        directive = DIRECTIVE.match(line)
        if directive:
            pending = (directive.group(1), directive.group(2) or "")
            i += 1
            continue
        if line.strip().startswith("```") and line.strip() != "```console" and pending and pending[0] == "file":
            # A file the reader saves: the block's text, written as the page shows it.
            name, content = pending[1], []
            pending = None
            i += 1
            while i < len(lines) and lines[i].strip() != "```":
                content.append(lines[i])
                i += 1
            i += 1
            steps.append(("file", name, "\n".join(content) + "\n"))
            continue
        if line.strip() == "```console":
            mode, stdin = "ok", None
            if pending:
                kind, value = pending
                mode = {"skip": "skip", "fails": "fails"}.get(kind, "ok")
                stdin = value if kind == "stdin" else None
                if kind == "answer":
                    stdin = ("answers", value.split())
            pending = None
            i += 1
            block = []
            while i < len(lines) and lines[i].strip() != "```":
                block.append(lines[i])
                i += 1
            i += 1
            command, expected = None, []
            j = 0
            while j < len(block):
                if block[j].startswith("$ "):
                    if command is not None:
                        steps.append(("cmd", command, expected, mode, stdin))
                    command, expected = block[j][2:], []
                    while command.endswith(" \\") and j + 1 < len(block):
                        j += 1
                        command = command[:-1] + "\n" + block[j]
                elif command is not None:
                    expected.append(block[j])
                j += 1
            if command is not None:
                steps.append(("cmd", command, expected, mode, stdin))
            continue
        if line.strip():
            pending = None
        i += 1
    return steps


def matches(expected, actual):
    """True when the actual lines match the expected ones (see the module doc)."""
    expected = [normalise(line) for line in expected]
    actual = [normalise(line) for line in actual]
    while expected and not expected[-1]:
        expected.pop()
    while actual and not actual[-1]:
        actual.pop()

    def line_ok(pattern, text):
        if "…" not in pattern:
            return pattern == text
        regex = ".*".join(re.escape(part) for part in pattern.split("…"))
        return re.fullmatch(regex, text) is not None

    def walk(e, a):
        if e == len(expected):
            return a == len(actual)
        if expected[e] == "…":
            return any(walk(e + 1, k) for k in range(a, len(actual) + 1))
        return a < len(actual) and line_ok(expected[e], actual[a]) and walk(e + 1, a + 1)

    return walk(0, 0)


ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07")


def render(text):
    """What a terminal shows: a carriage return starts its line again; escapes are dropped."""
    lines = []
    for line in text.replace("\r\n", "\n").split("\n"):
        parts = [part for part in line.split("\r") if ANSI.sub("", part)]
        lines.append(ANSI.sub("", parts[-1]) if parts else "")
    return lines


class Shell:
    """One bash in a pseudo-terminal, as in a reader's Terminal: commands see a terminal on
    stdout and stderr (stdin is /dev/null, or the page's text). Echo and prompts are off."""

    def __init__(self, env, cwd, columns=120):
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(cwd)
            os.execve("/bin/bash", ["bash", "--noprofile", "--norc", "--noediting"], env)
        self.pid, self.fd, self.pending = pid, fd, b""
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 50, columns, 0, 0))
        os.write(fd, b"stty -echo; PS1=''; PS2=''; unset PROMPT_COMMAND\n")
        time.sleep(0.5)
        self.run("true", timeout=30)   # drains what was echoed before echo went off

    def run(self, command, stdin=None, timeout=900):
        marker = "__TUTORIAL_" + uuid.uuid4().hex + "__"
        answers = None
        if isinstance(stdin, tuple):
            # Typed at the command's prompts: stdin stays the terminal, echo on. One line, so
            # bash has read all of it before the command starts reading the terminal.
            answers = list(stdin[1])
            os.write(self.fd, (f"stty echo; {{ {command}; }}; __tutorial_status=$?; stty -echo; "
                               f"echo; echo {marker} $__tutorial_status\n").encode())
        elif stdin is None:
            script = f"{{ {command}\n}} </dev/null 2>&1\n"
        else:
            script = f"{{ {command}\n}} 2>&1 <<'{marker}IN'\n{stdin}\n{marker}IN\n"
        if answers is None:
            os.write(self.fd, (script + f"__tutorial_status=$?; echo; echo {marker} $__tutorial_status\n").encode())
        answered = 0
        end = re.compile(re.escape(marker).encode() + rb" (\d+)\r?\n")
        deadline = time.monotonic() + timeout
        interrupted = False
        while not end.search(self.pending):
            left = deadline - time.monotonic()
            ready, _, _ = select.select([self.fd], [], [], max(left, 0))
            if not ready:
                if interrupted:
                    raise RuntimeError("the shell doesn't answer after its command was ended")
                # End the stuck command (the shell's children), so the shell goes on and the
                # page's later steps, its cleanup among them, still run.
                subprocess.run(["pkill", "-TERM", "-P", str(self.pid)], check=False)
                interrupted, deadline = True, time.monotonic() + 30
                continue
            try:
                chunk = os.read(self.fd, 65536)
            except OSError:
                chunk = b""
            if not chunk:
                raise RuntimeError("the shell exited")
            self.pending += chunk
            if answers is not None:
                asked = len(re.findall(rb"\[y/N\] ", self.pending))
                while answered < asked and answered < len(answers):
                    os.write(self.fd, (answers[answered] + "\n").encode())
                    answered += 1
        found = end.search(self.pending)
        before, status = self.pending[:found.start()], int(found.group(1))
        self.pending = self.pending[found.end():]
        out = render(before.decode("utf-8", "replace"))
        if out and out[-1] == "":
            out.pop()      # the text before the marker ends with a newline
        if out and out[-1] == "":
            out.pop()      # the `echo` that ends a last line with no newline
        if interrupted:
            raise TimeoutError(out)
        return status, out


def image_changes(before_json, after_json):
    """(references gone, references added or with a new digest), from `koala image list --json`."""
    import json

    def refs(text):
        try:
            data = json.loads(text)
        except ValueError:
            return {}
        items = (data.get("items") or data.get("images") or []) if isinstance(data, dict) else data
        found = {}
        for item in items if isinstance(items, list) else []:
            if isinstance(item, dict):
                ref = item.get("reference") or item.get("ref") or item.get("name") or json.dumps(item, sort_keys=True)
                found[ref] = item.get("manifestDigest") or item.get("digest") or json.dumps(item, sort_keys=True)
        return found
    old, new = refs(before_json), refs(after_json)
    gone = sorted(set(old) - set(new))
    changed = sorted(r for r in new if r not in old or old[r] != new[r])
    return gone, changed


def koala_state(shell):
    state = {}
    for name, command in (("VMs", "koala list --json"), ("volumes", "koala volume list --json"),
                          ("policies", "koala policy list --json"), ("images", "koala image list --json")):
        status, out = shell.run(command)
        text = "\n".join(out)
        if name == "policies":
            text = policy_names(text)
        state[name] = (status, text)
    return state


def policy_names(text):
    """The policies a page could have added, removed, enabled or disabled: names and
    `disabled` only. Whether the broker has loaded a policy (`loaded`, `error`) changes
    on its own when the broker starts, for example for a version 1 policy."""
    import json
    try:
        data = json.loads(text)
    except ValueError:
        return text
    items = data.get("policies", []) if isinstance(data, dict) else []
    return json.dumps(sorted((item.get("name"), bool(item.get("disabled"))) for item in items
                             if isinstance(item, dict)))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("page")
    parser.add_argument("--koala", help="a directory to put first on PATH")
    parser.add_argument("--transcript")
    parser.add_argument("--timeout", type=int, default=900)
    args = parser.parse_args()

    steps = parse(open(args.page, encoding="utf-8").read())
    env = dict(os.environ)
    if args.koala:
        env["PATH"] = os.path.abspath(args.koala) + os.pathsep + env["PATH"]
    workdir = os.environ.get("TUTORIAL_DIR") or os.getcwd()
    shell = Shell(env, workdir)
    before = koala_state(shell)

    passed = failed = skipped = 0
    transcript = []
    for step in steps:
        if step[0] == "hidden":
            status, out = shell.run(step[1], timeout=args.timeout)
            transcript.append(f"<!-- tutorial-run: {step[1]} --> (exit {status})")
            if status != 0:
                print(f"FAIL hidden step: {step[1]} (exit {status})")
                print("\n".join("     | " + line for line in out[-10:]))
                failed += 1
            continue
        if step[0] == "file":
            mark = "__TUTORIAL_FILE_" + uuid.uuid4().hex
            status, out = shell.run(f"cat > {step[1]} <<'{mark}'\n{step[2]}{mark}", timeout=30)
            transcript.append(f"<!-- tutorial: file {step[1]} --> (exit {status})")
            if status == 0:
                print(f"PASS save {step[1]}")
                passed += 1
            else:
                print(f"FAIL save {step[1]} (exit {status})")
                failed += 1
            continue
        _, command, expected, mode, stdin = step
        first = command.split("\n")[0]
        if mode == "skip":
            print(f"SKIP {first}")
            skipped += 1
            continue
        try:
            status, out = shell.run(command, stdin=stdin, timeout=args.timeout)
        except TimeoutError as stuck:
            print(f"FAIL {first}: no answer in {args.timeout} s; the command was ended")
            print("\n".join("     | " + line for line in stuck.args[0][-10:]))
            failed += 1
            continue
        transcript.append("```console\n$ " + command + ("\n" + "\n".join(out) if out else "") + "\n```"
                          + f"  (exit {status})")
        exit_ok = status != 0 if mode == "fails" else status == 0
        if exit_ok and matches(expected, out):
            print(f"PASS {first}")
            passed += 1
        else:
            why = f"exit {status}" if not exit_ok else "output differs"
            print(f"FAIL {first}: {why}")
            print("     page shows:")
            print("\n".join("     | " + line for line in expected) or "     | (nothing)")
            print("     koala printed:")
            print("\n".join("     | " + line for line in out) or "     | (nothing)")
            failed += 1

    after = koala_state(shell)
    for name in before:
        if name == "images":
            # Downloading an image is a normal side effect (pages say so); removing one isn't.
            gone, new = image_changes(before[name][1], after[name][1])
            if not gone:
                note = f" ({len(new)} added or updated: {', '.join(new)})" if new else ""
                print(f"PASS the page removes no images{note}")
                passed += 1
            else:
                print(f"FAIL the page removes images: {', '.join(gone)}")
                failed += 1
        elif before[name] == after[name]:
            print(f"PASS the page leaves the {name} as it found them")
            passed += 1
        else:
            print(f"FAIL the page leaves the {name} changed")
            print("     before: " + before[name][1][:2000])
            print("     after:  " + after[name][1][:2000])
            failed += 1
    if args.transcript:
        with open(args.transcript, "w", encoding="utf-8") as f:
            f.write("\n\n".join(transcript) + "\n")
    print(f"RESULT: {'PASS' if failed == 0 else 'FAIL'} ({passed} passed, {failed} failed, {skipped} skipped)")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
