#!/usr/bin/env python3
"""B01A1 driver: stands in for the manager (control socket on the broker's FD 3)
and for koala-net (a per-VM datagram channel carrying one passed stream socket
per guest connection), and plays hostile guests. It never sees a credential.

  b01a1_driver.py BROKER POLICIES AUDIT KEYCHAIN OUT STDERR

Writes OUT/results.json and the raw guest-received bytes under OUT/guest/."""
import json
import os
import socket
import struct
import sys
import threading
import time

BROKER, POLICIES, AUDIT, KEYCHAIN, OUT, STDERR = sys.argv[1:7]
os.makedirs(os.path.join(OUT, "guest"), exist_ok=True)
results = {}


def record(name, value):
    results[name] = value


# --- The broker process, with its control socket on FD 3 ---------------------
control, child_end = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
err = os.open(STDERR, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
pid = os.posix_spawn(BROKER, [BROKER, "--policies", POLICIES, "--audit", AUDIT, "--keychain", KEYCHAIN],
                     {"HOME": os.environ["HOME"], "PATH": "/usr/bin:/bin"},
                     file_actions=[(os.POSIX_SPAWN_DUP2, child_end.fileno(), 3),
                                   (os.POSIX_SPAWN_DUP2, err, 2)])
child_end.close()
os.close(err)
record("brokerPid", pid)
with open(os.path.join(OUT, "broker.pid"), "w") as f:
    f.write(str(pid))
control_lock = threading.Lock()


def ctl(message, fd=None):
    data = json.dumps(message).encode()
    frame = struct.pack(">I", len(data)) + data
    with control_lock:
        if fd is None:
            control.sendall(frame)
        else:
            socket.send_fds(control, [frame], [fd])
        size = struct.unpack(">I", recv_exact(control, 4))[0]
        return json.loads(recv_exact(control, size))


def recv_exact(sock, n):
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            raise EOFError("control closed")
        data += chunk
    return data


time.sleep(1.0)  # the broker loads policies and credentials


class VM:
    """One attached run: the koala-net end of its datagram channel."""

    def __init__(self, vm, run, grants):
        self.vm, self.run = vm, run
        self.net, broker_end = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.reply = ctl({"op": "attach", "vm": vm, "run": run, "grants": grants}, broker_end.fileno())
        broker_end.close()
        self.lock, self.acks, self.seq = threading.Lock(), {}, 0
        threading.Thread(target=self.read_acks, daemon=True).start()

    def read_acks(self):
        while True:
            try:
                message = json.loads(self.net.recv(256))
            except (OSError, ValueError):
                return
            with self.lock:
                event = self.acks.pop(message.get("ack"), None)
            if event:
                event.set()

    def connect(self, grant):
        """As koala-net will: pass one end, and keep it open until the broker
        acknowledges (a passed socket must not be only in flight on macOS)."""
        guest, relay = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        with self.lock:
            self.seq += 1
            ident, event = self.seq, threading.Event()
            self.acks[ident] = event
        try:
            socket.send_fds(self.net, [json.dumps({"grant": grant, "id": ident}).encode()], [relay.fileno()])
        except OSError as error:
            guest.close()
            relay.close()
            raise error
        event.wait(5)
        relay.close()
        return guest


def exchange(vm, grant, method, path, headers=None, body=None, name=None, timeout=30, raw=None):
    """One guest request over a fresh relayed connection. Records timing of
    the first body byte and of each chunk, and keeps the raw bytes."""
    started = time.monotonic()
    out = {"vm": vm.vm, "grant": grant, "method": method, "path": path}
    try:
        sock = vm.connect(grant)
    except OSError as error:
        out.update(connect=str(error), ms=0)
        return out
    sock.settimeout(timeout)
    if raw is None:
        payload = b"" if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
        hdrs = {"Host": "openai.broker.koala.internal", "Content-Type": "application/json"}
        if payload or method in ("POST", "PUT", "PATCH"):
            hdrs["Content-Length"] = str(len(payload))
        for k, v in (headers or {}).items():
            if v is None:
                hdrs.pop(k, None)
            else:
                hdrs[k] = v
        raw = f"{method} {path} HTTP/1.1\r\n".encode() + "".join(f"{k}: {v}\r\n" for k, v in hdrs.items()).encode() \
            + b"\r\n" + payload
    try:
        sock.sendall(raw)
    except OSError as error:
        out["sendError"] = str(error)
    data, marks = b"", []
    try:
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            marks.append((round((time.monotonic() - started) * 1000), len(data), len(chunk)))
            data += chunk
    except OSError as error:
        out["recvError"] = str(error)
    sock.close()
    out["ms"] = int((time.monotonic() - started) * 1000)
    out["chunks"] = marks[:200]
    if name:
        with open(os.path.join(OUT, "guest", name + ".bin"), "wb") as f:
            f.write(data)
    head, sep, rest = data.partition(b"\r\n\r\n")
    lines = head.decode("latin-1").split("\r\n")
    try:
        out["status"] = int(lines[0].split(" ")[1])
    except (IndexError, ValueError):
        out["status"] = None
    out["headers"] = [line.split(":", 1)[0].lower() for line in lines[1:] if ":" in line]
    out["headerValues"] = {line.split(":", 1)[0].lower(): line.split(":", 1)[1].strip() for line in lines[1:] if ":" in line}
    body_bytes, complete = rest, True
    if "transfer-encoding" in out["headers"]:
        body_bytes, complete = dechunk(rest)
    out["complete"] = complete
    out["body"] = body_bytes.decode("utf-8", "replace")[:4000]
    out["bodyTail"] = body_bytes.decode("utf-8", "replace")[-400:]
    out["bodyBytes"] = len(body_bytes)
    try:
        out["json"] = json.loads(body_bytes)
    except ValueError:
        out["json"] = None
    # When the first body byte arrived (for streaming latency).
    header_len = len(head) + len(sep)
    out["firstBodyMs"] = next((t for t, offset, size in marks if offset + size > header_len), None)
    return out


def dechunk(data):
    body, rest = b"", data
    while True:
        line, sep, rest = rest.partition(b"\r\n")
        if not sep:
            return body, False
        try:
            size = int(line, 16)
        except ValueError:
            return body, False
        if size == 0:
            return body, True
        if len(rest) < size + 2:
            return body + rest[:size], False
        body, rest = body + rest[:size], rest[size + 2:]


def code(r):
    return ((r.get("json") or {}).get("error") or {}).get("code") if isinstance(r.get("json"), dict) else None


# --- AC1: policy loading, attach validation ---------------------------------
record("reload_initial", ctl({"op": "reload"}))
record("attach_unknown_policy", VM("vm-x", "run-x", [{"name": "openai", "policy": "no-such"}]).reply)
record("attach_loosen", VM("vm-y", "run-y", [{"name": "openai", "policy": "p-bearer",
                                                "limits": {"concurrency": 99}}]).reply)
A = VM("vm-a", "run-a1", [{"name": "openai", "policy": "p-bearer", "limits": {"concurrency": 2}},
                          {"name": "anthropic", "policy": "p-header"},
                          {"name": "basic", "policy": "p-basic"},
                          {"name": "query", "policy": "p-query"}])
B = VM("vm-b", "run-b1", [{"name": "anthropic", "policy": "p-header"},
                          {"name": "rate", "policy": "p-bearer", "limits": {"requestsPerMinute": 5}}])
record("attach_a", A.reply)
record("attach_b", B.reply)
record("attach_duplicate", VM("vm-a", "run-a1", [{"name": "openai", "policy": "p-bearer"}]).reply)

# --- AC2/AC3: the normal path for every scheme ------------------------------
chat = {"model": "model-a", "messages": [{"role": "user", "content": "hi"}], "marker": "m-normal-7f3a"}
record("a_chat", exchange(A, "openai", "POST", "/v1/chat/completions", body=chat, name="a_chat",
                          headers={"Authorization": "Bearer guest-forged-91c2", "Cookie": "c=guest",
                                   "X-Forwarded-For": "6.6.6.6", "X-Koala-VM": "vm-b", "X-Trace": "trace-ok-55"}))
record("a_models", exchange(A, "openai", "GET", "/v1/models"))
record("a_pulls", exchange(A, "openai", "GET", "/repos/acme/app/pulls?page=2"))
record("a_header_scheme", exchange(A, "anthropic", "POST", "/v1/messages", body={"marker": "m-header"}))
record("a_basic_scheme", exchange(A, "basic", "GET", "/v1/models"))
record("a_query_scheme", exchange(A, "query", "GET", "/v1/models"))
record("b_header_scheme", exchange(B, "anthropic", "POST", "/v1/messages", body={"marker": "m-header-b"}))

# --- AC2: refusals before the upstream --------------------------------------
refusals = {
    "path_dotdot": ("POST", "/v1/x/../chat/completions"), "path_double": ("POST", "/v1//chat/completions"),
    "path_enc_slash": ("POST", "/v1/chat%2Fcompletions"), "path_enc_dot": ("POST", "/v1/%2e%2e/models"),
    "path_backslash": ("POST", "/v1\\chat/completions"), "path_other": ("POST", "/v1/admin"),
    "method_other": ("DELETE", "/v1/models"), "param_other": ("GET", "/repos/evil/app/pulls"),
    "query_other": ("GET", "/repos/acme/app/pulls?state=all"), "query_models": ("GET", "/v1/models?x=1"),
}
for name, (method, path) in refusals.items():
    record(name, exchange(A, "openai", method, path, body=chat if method == "POST" else None))
record("path_nonascii", exchange(A, "openai", "POST", "/v1/chat/complétions", raw="POST /v1/chat/complétions HTTP/1.1\r\n"
                                 "Content-Type: application/json\r\nContent-Length: 2\r\n\r\n{}".encode("utf-8")))
record("model_other", exchange(A, "openai", "POST", "/v1/chat/completions", body={"model": "model-b"}))
record("model_duplicate", exchange(A, "openai", "POST", "/v1/chat/completions",
                                   body=b'{"model":"model-a","model":"model-b"}'))
record("content_type", exchange(A, "openai", "POST", "/v1/chat/completions", body=chat,
                                headers={"Content-Type": "text/plain"}))
record("chunked_request", exchange(A, "openai", "POST", "/v1/chat/completions", raw=b"POST /v1/chat/completions HTTP/1.1\r\n"
                                   b"Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n"))
record("no_length", exchange(A, "openai", "POST", "/v1/chat/completions", raw=b"POST /v1/chat/completions HTTP/1.1\r\n"
                             b"Content-Type: application/json\r\n\r\n{}"))
record("body_too_large", exchange(A, "openai", "POST", "/v1/chat/completions", body={"model": "model-a", "x": "y" * 70000}))
record("header_flood", exchange(A, "openai", "POST", "/v1/chat/completions", body=chat,
                                headers={f"X-Pad-{i}": "p" for i in range(40)}))
record("wrong_grant_b_uses_openai", exchange(B, "openai", "POST", "/v1/chat/completions", body=chat))
record("redirect", exchange(A, "openai", "POST", "/v1/chat/completions", body={"model": "model-a", "fixture": "redirect"}))
record("error500", exchange(A, "openai", "POST", "/v1/chat/completions", body={"model": "model-a", "fixture": "error500"}))

# --- AC3: echoes ---------------------------------------------------------------
for fixture in ["reflect", "reflect-b64", "reflect-hex", "sse-split", "reflect-401", "reflect-header-allowed",
                "reflect-header-dropped"]:
    record("echo_" + fixture, exchange(A, "openai", "POST", "/v1/chat/completions",
                                       body={"model": "model-a", "fixture": fixture}, name="echo_" + fixture))
for grant in ("anthropic", "basic", "query"):
    path, method = ("/v1/messages", "POST") if grant == "anthropic" else ("/v1/models", "GET")
    if method == "POST":
        record(f"echo_{grant}", exchange(A, grant, method, path, body={"fixture": "reflect"}, name=f"echo_{grant}"))

# --- AC4: streaming ------------------------------------------------------------
record("sse", exchange(A, "openai", "POST", "/v1/chat/completions", body={"model": "model-a", "fixture": "sse"}, name="sse"))
record("idle", exchange(A, "openai", "POST", "/v1/chat/completions", body={"model": "model-a", "fixture": "idle"}))
record("drip", exchange(A, "openai", "POST", "/v1/chat/completions", body={"model": "model-a", "fixture": "drip"}))
record("oversize", exchange(A, "openai", "POST", "/v1/chat/completions", body={"model": "model-a", "fixture": "oversize"}))


# --- AC5: limits, isolation, revocation -----------------------------------------
def parallel(n, fn):
    out = [None] * n
    threads = [threading.Thread(target=lambda i=i: out.__setitem__(i, fn(i))) for i in range(n)]
    [t.start() for t in threads]
    [t.join() for t in threads]
    return out


record("rate_b", [exchange(B, "rate", "GET", "/v1/models") for _ in range(7)])
record("rate_a_unaffected", exchange(A, "openai", "GET", "/v1/models"))
record("concurrency_a", parallel(6, lambda i: exchange(A, "openai", "POST", "/v1/chat/completions",
                                                         body={"model": "model-a", "fixture": "slow"})))
record("flood_a", parallel(60, lambda i: exchange(A, "anthropic", "POST", "/v1/messages",
                                                    body={"fixture": "slow"}, timeout=20)))
record("b_during_flood", exchange(B, "anthropic", "POST", "/v1/messages", body={"marker": "b-ok"}))


def background(vm, grant, fixture, sink):
    sink.append(exchange(vm, grant, "POST", "/v1/messages" if grant == "anthropic" else "/v1/chat/completions",
                         body={"model": "model-a", "fixture": fixture}))


# disable during a stream, then enable
sink = []
t = threading.Thread(target=background, args=(A, "openai", "long", sink))
t.start()
time.sleep(1.0)
disable_at = time.monotonic()
record("disable_reply", ctl({"op": "disable", "policy": "p-bearer"}))
t.join()
record("disable_stream", {**sink[0], "afterDisableMs": int((time.monotonic() - disable_at) * 1000)})
record("while_disabled", exchange(A, "openai", "GET", "/v1/models"))
record("other_policy_while_disabled", exchange(A, "anthropic", "POST", "/v1/messages", body={"marker": "still"}))
record("enable_reply", ctl({"op": "enable", "policy": "p-bearer"}))
record("after_enable", exchange(A, "openai", "GET", "/v1/models"))

# reload with a changed policy during a stream
sink = []
t = threading.Thread(target=background, args=(A, "anthropic", "long", sink))
t.start()
time.sleep(1.0)
path = os.path.join(POLICIES, "p-header.json")
policy = json.load(open(path))
policy["perVM"]["requestsPerMinute"] = 599
tmp = path + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps(policy).encode())
os.close(fd)
os.replace(tmp, path)
# B01F2: what the broker kept of the refusals above (memory only).
record("refusals_bearer", ctl({"op": "refusals", "policy": "p-bearer"}))
record("refusals_all", ctl({"op": "refusals"}))
record("reload_changed", ctl({"op": "reload"}))
t.join()
record("reload_stream", sink[0])

# status, then detach B during a stream
record("status", ctl({"op": "status"}))
sink = []
t = threading.Thread(target=background, args=(B, "anthropic", "long", sink))
t.start()
time.sleep(1.0)
detach_at = time.monotonic()
record("detach_reply", ctl({"op": "detach", "vm": "vm-b", "run": "run-b1"}))
t.join()
record("detach_stream", {**sink[0], "afterDetachMs": int((time.monotonic() - detach_at) * 1000)})
record("b_after_detach", exchange(B, "anthropic", "POST", "/v1/messages", body={"marker": "gone"}, timeout=5))

# koala-net closing A's channel detaches A
A.net.close()
time.sleep(1.5)
record("status_after_close", ctl({"op": "status"}))

# The manager going away stops the broker.
control.close()
deadline = time.time() + 5
exit_status = None
while time.time() < deadline:
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        exit_status = os.waitstatus_to_exitcode(status)
        break
    time.sleep(0.1)
record("exitAfterControlClose", exit_status)
json.dump(results, open(os.path.join(OUT, "results.json"), "w"), indent=1)
print("driver done", len(results))
