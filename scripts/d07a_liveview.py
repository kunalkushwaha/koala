#!/usr/bin/env python3
"""D07a: the live view, from the Mac. Test-only.

  d07a_liveview.py PORT

Through the VM's published port: GET /vnc.html (noVNC), a WebSocket upgrade
on /websockify, then the VNC handshake inside it (the server's version, and
the security types it offers: 2 is a password, 1 would be none). Nothing is
sent after the security types, so no session is opened. Prints one JSON object."""
import base64
import json
import os
import socket
import struct
import sys
import urllib.request

PORT = int(sys.argv[1])
out = {}
try:
    with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/vnc.html", timeout=10) as response:
        body = response.read().decode("utf-8", "replace")
        out["page"] = {"status": response.status, "noVNC": "noVNC" in body}
except Exception as error:  # noqa: BLE001 - recorded
    out["page"] = {"error": str(error)[:200]}


def recv_frame(sock):
    header = sock.recv(2, socket.MSG_WAITALL)
    length = header[1] & 0x7f
    if length == 126:
        length = struct.unpack(">H", sock.recv(2, socket.MSG_WAITALL))[0]
    elif length == 127:
        length = struct.unpack(">Q", sock.recv(8, socket.MSG_WAITALL))[0]
    return header[0] & 0x0f, sock.recv(length, socket.MSG_WAITALL)


def send_frame(sock, payload):
    mask = os.urandom(4)
    sock.sendall(bytes([0x82, 0x80 | len(payload)]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))


try:
    sock = socket.create_connection(("127.0.0.1", PORT), timeout=10)
    key = base64.b64encode(os.urandom(16)).decode()
    sock.sendall((f"GET /websockify HTTP/1.1\r\nHost: 127.0.0.1:{PORT}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                  f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: binary\r\n\r\n").encode())
    head = b""
    while b"\r\n\r\n" not in head:
        head += sock.recv(1)
    out["upgrade"] = head.split(b"\r\n")[0].decode()
    buffer = b""
    while len(buffer) < 12:
        buffer += recv_frame(sock)[1]
    out["rfbVersion"] = buffer[:12].decode().strip()
    send_frame(sock, b"RFB 003.008\n")
    buffer = buffer[12:]
    while len(buffer) < 1:
        buffer += recv_frame(sock)[1]
    while len(buffer) < 1 + buffer[0]:
        buffer += recv_frame(sock)[1]
    out["securityTypes"] = list(buffer[1:1 + buffer[0]])
    sock.close()
except Exception as error:  # noqa: BLE001 - recorded
    out["websocketError"] = f"{type(error).__name__}: {str(error)[:200]}"
print(json.dumps(out, indent=1))
