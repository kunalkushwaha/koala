#!/usr/bin/env python3
"""D13: the live view's WebSocket, as noVNC opens it.

  ws_probe.py PORT [PASSWORD_FILE]

Prints the HTTP status of the upgrade. With 101, it also prints the first
bytes the relay forwards from the screen: Xvnc's banner, `RFB 003.008`.
The password (user koala) is read from a file, never argv.
"""
import base64
import os
import socket
import sys

port = int(sys.argv[1])
headers = [f"GET /websockify HTTP/1.1", f"Host: 127.0.0.1:{port}", "Upgrade: websocket", "Connection: Upgrade",
           "Sec-WebSocket-Key: " + base64.b64encode(os.urandom(16)).decode(), "Sec-WebSocket-Version: 13",
           "Sec-WebSocket-Protocol: binary", f"Origin: http://127.0.0.1:{port}"]
if len(sys.argv) > 2:
    password = open(sys.argv[2]).read()
    headers.append("Authorization: Basic " + base64.b64encode(f"koala:{password}".encode()).decode())
s = socket.create_connection(("127.0.0.1", port), timeout=10)
s.sendall(("\r\n".join(headers) + "\r\n\r\n").encode())
response = b""
while b"\r\n\r\n" not in response:
    chunk = s.recv(4096)
    if not chunk:
        break
    response += chunk
head, _, rest = response.partition(b"\r\n\r\n")
status = head.split(b" ", 2)[1].decode() if head.count(b" ") >= 1 else "none"
print(f"status {status}")
if status == "101":
    data = rest
    while len(data) < 2 + 12:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
    length = data[1] & 0x7F  # a short server frame: no mask, length < 126
    payload = data[2:2 + length]
    print("first bytes " + payload[:12].decode("ascii", "replace").strip())
s.close()
