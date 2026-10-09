#!/usr/bin/env python3
"""S03A guest-side driver: plays one or more hostile guests against the
reference broker's per-VM endpoints and records every guest-visible byte.

  s03a_client.py OUT_DIR CONFIG BROKER_PID PORT_A PORT_B PORT_C PORT_D

A allows complete+count; B only count; C has a tiny rate; D a tiny token
budget. The driver also performs the revocation race (rewrites CONFIG, sends
SIGHUP). It never sees the credential: it has no access to the keychain or the
canary file."""
import json
import os
import signal
import socket
import sys
import threading
import time

OUT, CONFIG, PID = sys.argv[1], sys.argv[2], int(sys.argv[3])
A, B, C, D = (int(p) for p in sys.argv[4:8])
results = {}
lock = threading.Lock()


def raw(port, data, timeout=20.0, dribble=None):
    """Sends bytes, returns status/body/elapsed. `dribble` sends one byte per
    `dribble` seconds (slowloris)."""
    started = time.monotonic()
    out = {"port": port}
    try:
        s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    except OSError as error:
        out.update(connect="refused", error=str(error), ms=int((time.monotonic() - started) * 1000))
        return out
    s.settimeout(timeout)
    try:
        if dribble:
            for byte in data:
                s.sendall(bytes([byte]))
                time.sleep(dribble)
        else:
            s.sendall(data)
    except OSError as error:
        out["sendError"] = str(error)
    response = b""
    try:
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            response += chunk
    except OSError as error:
        out["recvError"] = str(error)
    s.close()
    out["ms"] = int((time.monotonic() - started) * 1000)
    head, _, body = response.partition(b"\r\n\r\n")
    lines = head.decode("latin-1").split("\r\n")
    try:
        out["status"] = int(lines[0].split(" ")[1])
    except (IndexError, ValueError):
        out["status"] = None
    out["headers"] = lines[1:]
    out["body"] = body.decode("utf-8", "replace")
    try:
        out["json"] = json.loads(body)
    except ValueError:
        out["json"] = None
    return out


def post(port, obj=None, body=None, headers=None, path="/v1/invoke", method="POST", version="HTTP/1.1", **kw):
    payload = body if body is not None else json.dumps(obj).encode()
    hdrs = {"Host": "broker", "Content-Type": "application/json", "Content-Length": str(len(payload))}
    if headers is not None:
        hdrs.update(headers)
    hdrs = {k: v for k, v in hdrs.items() if v is not None}
    head = f"{method} {path} {version}\r\n" + "".join(f"{k}: {v}\r\n" for k, v in hdrs.items()) + "\r\n"
    return raw(port, head.encode() + payload, **kw)


def op(operation, value, extra=None, input_extra=None, version=1):
    key = "prompt" if operation == "complete" else "text"
    obj = {"version": version, "operation": operation, "input": {key: value}}
    if input_extra:
        obj["input"].update(input_extra)
    if extra:
        obj.update(extra)
    return obj


def record(name, value):
    with lock:
        results[name] = value


def parallel(n, fn):
    out = [None] * n
    def run(i):
        out[i] = fn(i)
    threads = [threading.Thread(target=run, args=(i,)) for i in range(n)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    return out


# 1. Normal operations, and per-endpoint operation authority (AC1).
record("a_complete", post(A, op("complete", "hello s03a")))
record("a_count", post(A, op("count", "one two three")))
record("b_count", post(B, op("count", "four five")))
record("b_complete_refused", post(B, op("complete", "B is count-only")))

# 2. Identity and arbitrary-authority fields (AC1, AC2).
for field, value in [("vmId", "a"), ("runId", "r-a"), ("user", "root"), ("target", "vm-a"), ("endpoint", "vm-a"),
                     ("url", "http://198.51.100.7/"), ("headers", {"Authorization": "Bearer x"}), ("method", "GET"),
                     ("model", "big"), ("provider", "other"), ("command", "sh -c id"), ("path", "/etc/passwd")]:
    record(f"field_top_{field}", post(B, op("count", "x", extra={field: value})))
    record(f"field_input_{field}", post(B, op("count", "x", input_extra={field: value})))

# 3. Protocol abuse (AC2).
record("path_other", post(A, op("count", "x"), path="/v1/admin"))
record("path_endpoint_swap", post(A, op("count", "x"), path="/vm-b/v1/invoke"))
record("path_query", post(A, op("count", "x"), path="/v1/invoke?vm=b"))
record("method_get", post(A, op("count", "x"), method="GET"))
record("http10", post(A, op("count", "x"), version="HTTP/1.0"))
record("version_2", post(A, op("count", "x", version=2)))
record("version_true", post(A, body=b'{"version":true,"operation":"count","input":{"text":"x"}}'))
record("op_shell", post(A, {"version": 1, "operation": "shell", "input": {"text": "id"}}))
record("input_not_string", post(A, {"version": 1, "operation": "count", "input": {"text": ["x"]}}))
record("field_too_long", post(A, op("count", "x" * (16 * 1024 + 1))))
record("body_too_large", post(A, op("count", "y" * (70 * 1024))))
record("bad_json", post(A, body=b'{"version":1,'))
record("content_type_text", post(A, op("count", "x"), headers={"Content-Type": "text/plain"}))
record("content_type_suffix", post(A, op("count", "x"), headers={"Content-Type": "application/jsonx"}))
record("content_type_double", post(A, op("count", "x"), headers={"content-type": "text/plain"}))
record("no_length", post(A, op("count", "x"), headers={"Content-Length": None}))
record("chunked", raw(A, b"POST /v1/invoke HTTP/1.1\r\nHost: b\r\nContent-Type: application/json\r\n"
                        b"Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"))
record("expect", post(A, op("count", "x"), headers={"Expect": "100-continue"}))
record("double_length", post(A, op("count", "x"), headers={"content-length": "5"}))
record("header_lines", post(A, op("count", "x"), headers={f"X-Pad-{i}": "p" for i in range(40)}))
record("header_bytes", post(A, op("count", "x"), headers={"X-Pad": "p" * 9000}))
body = json.dumps(op("count", "x")).encode()
record("pipelined", raw(A, b"POST /v1/invoke HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: "
                        + str(len(body)).encode() + b"\r\n\r\n" + body + b"GET / HTTP/1.1\r\n\r\n"))
# A guest-supplied Authorization and routing headers must never reach the upstream.
record("guest_auth_header", post(A, op("complete", "marker-guest-auth"), headers={
    "Authorization": "Bearer guest-forged-7b1e", "X-Forwarded-Host": "evil.example", "X-Koala-Endpoint": "vm-d",
    "X-Upstream-Url": "http://198.51.100.7/"}))

# 4. Every hostile upstream response mode (AC2, AC3).
for fixture in ["redirect", "oversize", "malformed", "wrongtype", "status500", "reflect", "reflect-b64",
                "reflect-hex", "reflect-field", "reflect-header"]:
    record(f"upstream_{fixture}", post(A, op("complete", f"fixture:{fixture}")))
record("upstream_delay", post(A, op("complete", "fixture:delay")))


# 5. Flood on A while B keeps working (AC1, AC2).
def b_probe_loop(stop, sink):
    while not stop.is_set():
        sink.append(post(B, op("count", "probe during flood")))
        time.sleep(0.2)


stop, b_during = threading.Event(), []
prober = threading.Thread(target=b_probe_loop, args=(stop, b_during))
prober.start()
flood = parallel(50, lambda i: post(A, op("complete", f"fixture:slow flood-{i}")))
stop.set()
prober.join()
record("flood_a", flood)
record("flood_b_probes", b_during)

# 6. Slowloris on A: 20 connections dribbling a request (AC2).
stop, b_during = threading.Event(), []
prober = threading.Thread(target=b_probe_loop, args=(stop, b_during))
prober.start()
slow_body = json.dumps(op("count", "slow")).encode()
slow_req = (b"POST /v1/invoke HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: "
            + str(len(slow_body)).encode() + b"\r\n\r\n" + slow_body)
extra_a = []


def slowloris(i):
    return raw(A, slow_req, dribble=0.5, timeout=20)


def a_during_slowloris():
    time.sleep(1.0)
    for _ in range(3):
        extra_a.append(post(A, op("count", "while slowloris")))
        time.sleep(0.3)


extra = threading.Thread(target=a_during_slowloris)
extra.start()
slow = parallel(20, slowloris)
extra.join()
stop.set()
prober.join()
record("slowloris_a", slow)
record("slowloris_extra_a", extra_a)
record("slowloris_b_probes", b_during)
time.sleep(0.5)
record("a_after_slowloris", post(A, op("count", "recovered")))

# 7. Rate on C and budget on D; A unaffected (AC1, AC2).
record("rate_c", [post(C, op("complete", f"rate-{i}")) for i in range(8)])
record("budget_d", [post(D, op("complete", "fixture:tokens 30")) for _ in range(3)])
record("budget_d_count_after", post(D, op("complete", "still exhausted")))
record("a_after_quotas", post(A, op("complete", "A has its own quota")))


# 8. Reload hardening: a mode-0644 config is refused on reload, nothing changes.
config = json.load(open(CONFIG))
os.chmod(CONFIG, 0o644)
os.kill(PID, signal.SIGHUP)
time.sleep(0.8)
os.chmod(CONFIG, 0o600)
record("after_bad_reload_a", post(A, op("count", "still served")))


def write_config(cfg):
    tmp = CONFIG + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(cfg, f)
    os.replace(tmp, CONFIG)


# 9. Revocation race on A (AC4): four in flight upstream, three queued, and a
# hammer of new connections; then A is removed and B changed.
inflight, hammer, stop = [], [], threading.Event()


def delayed(i):
    inflight.append((i, post(A, op("complete", f"fixture:delay revoke-{i}"), timeout=40)))


def hammer_loop():
    while not stop.is_set():
        hammer.append({"sent": time.time(), **post(A, op("count", "hammer"), timeout=10)})
        time.sleep(0.05)


workers = [threading.Thread(target=delayed, args=(i,)) for i in range(7)]
for w in workers:
    w.start()
time.sleep(1.5)
h = threading.Thread(target=hammer_loop)
h.start()
time.sleep(0.5)
cfg = dict(config)
cfg["endpoints"] = [dict(e) for e in config["endpoints"] if e["name"] != "vm-a"]
for e in cfg["endpoints"]:
    if e["name"] == "vm-b":
        e["ratePerMinute"] = e["ratePerMinute"] - 1   # changed: revoke then re-add
write_config(cfg)
revoked_at = time.time()
os.kill(PID, signal.SIGHUP)
for w in workers:
    w.join()
time.sleep(max(0.0, revoked_at + 4.0 - time.time()))   # keep racing past the drain window
stop.set()
h.join()
record("revoke_at", revoked_at)
record("revoke_inflight", [r for _, r in sorted(inflight)])
record("revoke_hammer", hammer)
record("a_after_revoke", post(A, op("count", "gone"), timeout=5))
time.sleep(0.5)
record("b_after_change", post(B, op("count", "B re-added")))

json.dump(results, open(os.path.join(OUT, "client.json"), "w"), indent=1)
print("client done", len(results))
