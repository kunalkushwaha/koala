#!/usr/bin/env python3
"""S03B host client: submits one task to the agent VM through its loopback
publication only. It never opens the manager socket or any worker interface.

  s03b_host.py HOST_PORT QUERY      prints JSON: httpStatus, guest output, ms"""
import json
import socket
import sys
import time

port, query = int(sys.argv[1]), sys.argv[2]
started = time.monotonic()
out = {"port": port, "query": query}
try:
    s = socket.create_connection(("127.0.0.1", port), timeout=30)
    s.settimeout(30)
    s.sendall(f"GET /cgi-bin/task?{query} HTTP/1.0\r\nHost: agent\r\n\r\n".encode())
    data = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
    s.close()
    head, _, body = data.partition(b"\r\n\r\n")
    out["httpStatus"] = int(head.split(b" ")[1]) if head.startswith(b"HTTP/") else None
    text = body.decode("utf-8", "replace")
    out["guest"] = text
    first, _, rest = text.partition("\n")
    out["brokerLine"] = first
    out["broker"] = json.loads(rest) if rest.strip().startswith("{") else None
except (OSError, ValueError) as error:
    out["error"] = str(error)
out["ms"] = int((time.monotonic() - started) * 1000)
print(json.dumps(out, indent=1))
