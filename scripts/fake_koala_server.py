#!/usr/bin/env python3
"""A scripted Koala API stand-in on a Unix socket for CLI failure cases.

  fake_koala_server.py SOCKET LOG MODE
  MODE lost-once  first request is read and dropped, then receipts
       lost-always every request is read and dropped
       hostile     list/inspect/errors carry terminal controls
       ambiguous   two VMs share the name "dev"
       pending     operations stay pending (for interrupted waits)
Each request's method, path and Idempotency-Key is appended to LOG as JSON.
"""
import json
import os
import socket
import sys

path, log, mode = sys.argv[1], sys.argv[2], sys.argv[3]
os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
os.chmod(os.path.dirname(path), 0o700)
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path)
server.listen(16)
EVIL = "dev\u001b[31m‮evil\u009b"
VM = {"id": "11111111-1111-4111-8111-111111111111", "name": EVIL, "mode": "environment",
      "observedState": "Running\u001b[2J", "specGeneration": 1}


def reply(conn, status, body, extra=""):
    data = json.dumps(body).encode()
    conn.sendall(f"HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {len(data)}\r\n"
                 f"{extra}Connection: close\r\n\r\n".encode() + data)


count = 0
while True:
    conn, _ = server.accept()
    request = b""
    while b"\r\n\r\n" not in request:
        chunk = conn.recv(65536)
        if not chunk:
            break
        request += chunk
    head = request.split(b"\r\n\r\n", 1)[0].decode(errors="replace").split("\r\n")
    method, target = head[0].split(" ")[:2]
    key = next((h.split(":", 1)[1].strip() for h in head[1:] if h.lower().startswith("idempotency-key:")), None)
    with open(log, "a") as handle:
        handle.write(json.dumps({"method": method, "path": target, "key": key}) + "\n")
    count += 1
    if target.startswith("/v1/vms?") and mode == "ambiguous":
        reply(conn, "200 OK", {"items": [dict(VM, name="dev"),
                                         dict(VM, id="33333333-3333-4333-8333-333333333333", name="dev")]})
    elif target.startswith("/v1/vms?"):
        reply(conn, "200 OK", {"items": [VM]})
    elif method == "GET" and target.startswith("/v1/operations/"):
        reply(conn, "200 OK", {"operationId": target.rsplit("/", 1)[1], "state": "pending",
                               "kind": "vm.start", "checkpoint": "accepted"})
    elif method == "GET" and target.startswith("/v1/vms/"):
        if mode == "hostile":
            reply(conn, "409 Conflict", {"error": {"code": "BAD\u001b]0;pwned\u0007", "message":
                  "msg\u001b[1mbold‮", "retryable": False, "requestId": "r\u001b"}})
        else:
            reply(conn, "200 OK", VM, extra='ETag: "k1.x"\r\n')
    elif method == "POST" and (mode == "lost-always" or (mode == "lost-once" and
                                                         sum(1 for _ in open(log)) == 2)):
        pass  # read and dropped: the outcome is unknown to the client
    elif method == "POST":
        reply(conn, "202 Accepted", {"operationId": "22222222-2222-4222-8222-222222222222",
                                     "kind": "vm.start", "state": "pending", "replayed": False,
                                     "resourceId": VM["id"]})
    conn.close()
