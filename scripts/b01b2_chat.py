#!/usr/bin/env python3
"""B01B2 stand-in chat platforms: Telegram, Slack and Discord on one TLS
upstream. Test-only.

  b01b2_chat.py CERT KEY PORT_FILE CAPTURE KEYDIR TAG

Serves HTTPS on 127.0.0.1 (an ephemeral port, written to PORT_FILE). KEYDIR
holds the run's canary keys, one file per name: telegram, telegram-odd,
slack-bot, slack-app, discord. Each request is checked for the right key in
the right place, as the real services do:
  Telegram  /bot<KEY>/METHOD and /file/bot<KEY>/FOLDER/FILE, the key
            percent-encoded as koala-broker sends it (A-Z a-z 0-9 - . _ ~ :)
  Slack     Authorization: Bearer <KEY> on /api/METHOD
  Discord   Authorization: Bot <KEY> on /api/v10/...
A wrong or missing key gets the service's 401. Every request is appended to
CAPTURE with the key replaced by <KEY:name>, so no artifact holds a canary.
Telegram's sendMessage with the text KOALA_REFLECT answers with the request
path as received, which holds the key: the broker must refuse that answer."""
import http.server
import json
import os
import ssl
import sys
import threading
import time
import urllib.parse

CERT, KEY, PORT_FILE, CAPTURE, KEYDIR, TAG = sys.argv[1:7]
KEYS = {name: open(os.path.join(KEYDIR, name), "rb").read().strip() for name in
        ("telegram", "telegram-odd", "slack-bot", "slack-app", "discord")}
SAFE = set(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:")


def path_form(key):
    return "".join(chr(b) if b in SAFE else "%%%02X" % b for b in key)


TELEGRAM = {path_form(KEYS[n]): n for n in ("telegram", "telegram-odd")}
lock = threading.Lock()
state = {"message": 100}
BOT = {"id": 424242, "is_bot": True, "first_name": "Koala B01B2", "username": "koala_b01b2_bot",
       "can_join_groups": True, "can_read_all_group_messages": False, "supports_inline_queries": False}
FILE_TEXT = f"koala file content {TAG}\n"


def redact(text):
    for name, key in KEYS.items():
        for form in {key.decode(), path_form(key)}:
            text = text.replace(form, f"<KEY:{name}>")
    return text


def record(entry):
    with lock, open(CAPTURE, "a") as f:
        f.write(redact(json.dumps(entry)) + "\n")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, obj, entry, content_type="application/json", extra=()):
        data = obj if isinstance(obj, bytes) else json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        for name, value in extra:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)
        entry["status"] = status
        record(entry)

    def fields(self, raw):
        kind = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        if kind == "application/json":
            try:
                return json.loads(raw or b"{}")
            except ValueError:
                return {}
        if kind == "application/x-www-form-urlencoded":
            return {k: v[0] for k, v in urllib.parse.parse_qs(raw.decode("utf-8", "replace")).items()}
        return {}

    def handle_any(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        path, _, query = self.path.partition("?")
        auth = self.headers.get("Authorization")
        entry = {"at": time.time(), "method": self.command, "path": path, "query": query,
                 "contentType": self.headers.get("Content-Type"), "userAgent": self.headers.get("User-Agent"),
                 "authorizationScheme": auth.split(" ", 1)[0] if auth else None, "bytes": len(raw)}
        fields = self.fields(raw)
        entry["fields"] = {k: fields[k] for k in ("text", "chat_id", "channel", "content", "offset", "timeout", "file_id")
                           if k in fields}
        parts = path.split("/")
        if len(parts) >= 3 and (parts[1].startswith("bot") or (parts[1] == "file" and parts[2].startswith("bot"))):
            return self.telegram(parts, raw, fields, entry)
        if path.startswith("/api/v10/"):
            return self.discord(path, auth, fields, entry)
        if path.startswith("/api/"):
            return self.slack(path[5:], auth, fields, entry)
        entry["service"], entry["key"] = "unknown", None
        return self.reply(404, {"error": "not found"}, entry)

    do_GET = do_POST = do_PATCH = do_DELETE = do_PUT = handle_any

    # --- Telegram
    def telegram(self, parts, raw, fields, entry):
        file = parts[1] == "file"
        segment = parts[2] if file else parts[1]
        key = TELEGRAM.get(segment[3:])
        entry.update(service="telegram", key=key, route="/".join(parts[3:] if file else parts[2:]), file=file)
        if key is None:
            entry["segment"] = segment  # not a key: the guest's placeholder would show here
            return self.reply(401, {"ok": False, "error_code": 401, "description": "Unauthorized"}, entry)
        if file:
            if parts[3:] == ["documents", "file_1.txt"]:
                return self.reply(200, FILE_TEXT.encode(), entry, "application/octet-stream")
            return self.reply(404, {"ok": False, "error_code": 404, "description": "Not Found"}, entry)
        method = parts[2] if len(parts) == 3 else ""
        ok = lambda result: self.reply(200, {"ok": True, "result": result}, entry)
        if method == "getMe":
            return ok(BOT)
        if method in ("deleteWebhook", "sendChatAction"):
            return ok(True)
        if method == "getWebhookInfo":
            return ok({"url": "", "has_custom_certificate": False, "pending_update_count": 0})
        if method == "getUpdates":
            # One update (1001) until the bot confirms it with offset 1002.
            if int(fields.get("offset") or 0) <= 1001:
                return ok([{"update_id": 1001, "message": {
                    "message_id": 7, "date": int(time.time()), "text": f"hello {TAG}",
                    "chat": {"id": 4242, "type": "private", "first_name": "Koala"},
                    "from": {"id": 4242, "is_bot": False, "first_name": "Koala"}}}])
            time.sleep(min(float(fields.get("timeout") or 0), 2.0))
            return ok([])
        if method == "getFile":
            return ok({"file_id": fields.get("file_id", "doc-1"), "file_unique_id": "u-doc-1",
                       "file_size": len(FILE_TEXT), "file_path": "documents/file_1.txt"})
        if method == "sendMessage":
            text = str(fields.get("text", ""))
            if "KOALA_REFLECT" in text:
                entry["reflected"] = True
                text = self.path  # holds the key, path-encoded
            with lock:
                state["message"] += 1
                number = state["message"]
            return ok({"message_id": number, "date": int(time.time()), "text": text, "from": BOT,
                       "chat": {"id": int(fields.get("chat_id") or 0), "type": "private"}})
        return self.reply(404, {"ok": False, "error_code": 404, "description": "Not Found: method not found"}, entry)

    # --- Slack
    def slack(self, method, auth, fields, entry):
        key = next((n for n in ("slack-bot", "slack-app") if auth == "Bearer " + KEYS[n].decode()), None)
        entry.update(service="slack", key=key, route=method)
        if key is None:
            return self.reply(200, {"ok": False, "error": "invalid_auth"}, entry)
        if method == "apps.connections.open":
            if key != "slack-app":
                return self.reply(200, {"ok": False, "error": "not_allowed_token_type"}, entry)
            return self.reply(200, {"ok": True, "url": f"wss://wss-primary.slack.com/link/?ticket=t-{TAG}&app_id=A1"}, entry)
        if key != "slack-bot":
            return self.reply(200, {"ok": False, "error": "not_allowed_token_type"}, entry)
        if method == "auth.test":
            return self.reply(200, {"ok": True, "url": "https://koala.slack.com/", "team": "Koala", "user": "koala-bot",
                                    "team_id": "T1", "user_id": "U-B01B2", "bot_id": "B1"}, entry)
        if method == "chat.postMessage":
            return self.reply(200, {"ok": True, "channel": fields.get("channel"), "ts": "1700000000.000100",
                                    "message": {"type": "message", "text": fields.get("text"), "ts": "1700000000.000100"}},
                              entry)
        if method in ("conversations.history", "conversations.list"):
            return self.reply(200, {"ok": True, "messages": [{"type": "message", "text": "earlier", "ts": "1.1"}],
                                    "channels": [{"id": "C42", "name": "koala"}], "has_more": False}, entry)
        return self.reply(200, {"ok": False, "error": "unknown_method"}, entry)

    # --- Discord
    def discord(self, path, auth, fields, entry):
        key = "discord" if auth == "Bot " + KEYS["discord"].decode() else None
        entry.update(service="discord", key=key, route=path[len("/api/v10/"):])
        limits = (("X-RateLimit-Limit", "5"), ("X-RateLimit-Remaining", "4"), ("X-RateLimit-Bucket", "b01b2"))
        if key is None:
            return self.reply(401, {"message": "401: Unauthorized", "code": 0}, entry)
        if self.command == "GET" and path == "/api/v10/users/@me":
            return self.reply(200, {"id": "1", "username": "koala-b01b2", "bot": True, "discriminator": "0"}, entry,
                              extra=limits)
        if path.startswith("/api/v10/channels/") and path.endswith("/messages"):
            channel = path.split("/")[4]
            if self.command == "POST":
                return self.reply(200, {"id": "m1", "channel_id": channel, "content": fields.get("content")}, entry,
                                  extra=limits)
            return self.reply(200, [{"id": "m0", "channel_id": channel, "content": "earlier"}], entry, extra=limits)
        return self.reply(404, {"message": "404: Not Found", "code": 0}, entry)


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True


server = Server(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(CERT, KEY)
server.socket = context.wrap_socket(server.socket, server_side=True)
with open(PORT_FILE + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(PORT_FILE + ".tmp", PORT_FILE)
server.serve_forever()
