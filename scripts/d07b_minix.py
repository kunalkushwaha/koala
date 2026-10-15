#!/usr/bin/env python3
"""D07b stand-in "mini-X": a site with X's page structure, on the Mac, reached
from the VM through a host-service grant. Test-only.

  d07b_minix.py PORT_FILE CAPTURE ME

Pages use X's markers: article[data-testid=tweet] with User-Name, tweetText,
a <time> inside the /HANDLE/status/ID link, and a reply button; a post's page
opens a dialog with an editable tweetTextarea_0 and a tweetButton that stays
disabled until there is text. The page counts input events and the time spent
composing, and sends them with the reply, so typing can be checked here.
Signed-out requests go to /login (a form with a password field; any password).
The posts are fixed, each testing one guardrail; post 1008 appears only from
the third signed-in /home request on. Two are as X can be: 1007 is a reply
to 1003, and its page shows 1003 above it, as X shows a thread; a reply to
1005 is recorded at once but answered only after 25 s, so its composer stays
open (a confirmation that never comes in time). As on X, home and post
pages also have an inline composer (tweetTextarea_0, tweetButtonInline)
before any dialog; it does nothing here, so typing into it posts nothing.
/compose/post opens a dialog for a new post, sent to /api/post with its
typing counts. As on X, a last word starting with # or @ opens suggestions
(role=listbox) under a layer that covers Post; Escape closes them, and an
Escape with none open closes the dialog. Every request, reply and post is
appended to CAPTURE."""
import html
import http.server
import json
import os
import secrets
import sys
import threading
import time
import urllib.parse

PORT_FILE, CAPTURE, ME = sys.argv[1:4]
lock = threading.Lock()
sessions = {}
state = {"homeViews": 0}
POSTS = {
    "1001": ("alice", "Koala microVMs make agent sandboxes easy"),
    "1002": ("alice", "More koala thoughts from alice"),
    "1003": ("bob", "Rainy weather in Tokyo today"),
    "1004": (ME, "My own koala post"),
    "1005": ("carol", "Comparing koala and other microVM tools"),
    "1006": ("dave", "koala long-answer test"),
    "1007": ("erin", "koala benchmark results are out"),
    "1008": ("frank", "Fresh koala news, just posted"),
    "9001": ("brandco", "Koala boots, shop now"),  # an ad: X shows no time on ads
}
ADS = {"9001"}
HOME = ["1001", "1002", "1003", "1004", "1005", "9001", "1006"]
SEARCH = {"koala": ["1005", "1007"]}
THREAD = {"1007": ["1003"]}  # the posts shown above a post on its page
SLOW = {"1005"}  # replies answered only after 25 s


def record(entry):
    with lock, open(CAPTURE, "a") as f:
        f.write(json.dumps({**entry, "at": time.time()}) + "\n")


def article(post_id):
    author, text = POSTS[post_id]
    return (f'<article data-testid="tweet" role="article" style="border-bottom:1px solid #ddd;padding:12px">'
            f'<div data-testid="User-Name"><a href="/{author}">{author.title()}</a> <span>@{author}</span></div>'
            + (f'<a href="/{author}/status/{post_id}">Ad</a>' if post_id in ADS else
               f'<a href="/{author}/status/{post_id}"><time datetime="2026-10-14T08:00:00.000Z">Oct 14</time></a>')
            + f'<div data-testid="tweetText" lang="en">{html.escape(text)}</div>'
            f'<div role="group"><button data-testid="reply" aria-label="Reply">Reply</button></div></article>')


SUGGEST = """<script>
let suggestShown = 0;
function suggestions(dialog, box) {  // X's typeahead: a layer over the dialog while # or @ is being typed
  const last = box.innerText.split(/\\s+/).pop() || '';
  let layer = document.getElementById('suggest');
  if (/^[#@]\\w+$/.test(last)) {
    if (!layer) {
      layer = document.createElement('div'); layer.id = 'suggest'; suggestShown += 1;
      layer.style = 'position:fixed;inset:0;background:transparent';
      layer.innerHTML = '<div role="listbox" style="position:absolute;top:40%;left:30%;background:#fff;border:1px solid #888">'
        + '<div role="option">' + last + 'Debate</div><div role="option">' + last + 'Talk</div></div>';
      document.body.appendChild(layer);
    }
  } else if (layer) layer.remove();
}
document.addEventListener('keydown', (e) => {
  if (e.key !== 'Escape') return;
  const layer = document.getElementById('suggest');
  if (layer) { layer.remove(); e.preventDefault(); return; }
  document.querySelectorAll('[role="dialog"]').forEach((d) => d.remove());  // Escape with no suggestions: the dialog goes
});
</script>"""

COMPOSER = SUGGEST + """<script>
let events = 0, firstAt = 0;
document.querySelectorAll('[data-testid="reply"]').forEach((button) => button.addEventListener('click', () => {
  if (document.getElementById('composer')) return;
  const post = button.closest('article').querySelector('a[href*="/status/"]').getAttribute('href').split('/').pop();
  const dialog = document.createElement('div');
  dialog.id = 'composer'; dialog.setAttribute('role', 'dialog');
  dialog.innerHTML = '<div data-testid="tweetTextarea_0" contenteditable="true" role="textbox" style="border:1px solid #888;min-height:60px"></div>'
    + '<button data-testid="tweetButton" disabled>Reply</button>';
  document.body.appendChild(dialog);
  const box = dialog.querySelector('[data-testid="tweetTextarea_0"]'), send = dialog.querySelector('[data-testid="tweetButton"]');
  box.addEventListener('input', () => { events += 1; firstAt = firstAt || Date.now(); send.disabled = !box.innerText.trim(); suggestions(dialog, box); });
  send.addEventListener('click', async () => {
    const response = await fetch('/api/reply', {method: 'POST', headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({inReplyTo: post, text: box.innerText, inputEvents: events, composeMs: Date.now() - firstAt})});
    if (response.ok) { dialog.remove(); events = 0; firstAt = 0; }
  });
}));
</script>"""


INLINE = ('<div><div data-testid="tweetTextarea_0" contenteditable="true" role="textbox" '
          'style="border:1px dashed #bbb;min-height:30px"></div><button data-testid="tweetButtonInline">Post</button></div>')

NEW_POST = """<div id="newpost" role="dialog"><div data-testid="tweetTextarea_0" contenteditable="true" role="textbox"
style="border:1px solid #888;min-height:60px"></div><button data-testid="tweetButton" disabled>Post</button></div>
<script>
(() => {
  let events = 0, firstAt = 0;
  const dialog = document.getElementById('newpost');
  const box = dialog.querySelector('[data-testid="tweetTextarea_0"]'), send = dialog.querySelector('[data-testid="tweetButton"]');
  box.addEventListener('input', () => { events += 1; firstAt = firstAt || Date.now(); send.disabled = !box.innerText.trim(); suggestions(dialog, box); });
  send.addEventListener('click', async () => {
    const response = await fetch('/api/post', {method: 'POST', headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({text: box.innerText, inputEvents: events, composeMs: Date.now() - firstAt, suggestShown})});
    if (response.ok) dialog.remove();
  });
})();
</script>"""


def page(title, body):
    return (f"<!doctype html><html><head><meta charset=utf-8><title>{title}</title></head>"
            f"<body style='font-family:sans-serif;max-width:600px;margin:auto'>{body}{COMPOSER}</body></html>").encode()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def user(self):
        for part in (self.headers.get("Cookie") or "").split(";"):
            name, _, value = part.strip().partition("=")
            if name == "auth_token":
                with lock:
                    return sessions.get(value)
        return None

    def send(self, status, data, kind="text/html; charset=utf-8", headers=()):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        for name, value in headers:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        user = self.user()
        record({"method": "GET", "path": url.path, "query": url.query, "signedIn": bool(user)})
        if url.path == "/login":
            return self.send(200, page("Log in", "<form method=post action=/login><input name=username>"
                                                  "<input name=password type=password><button type=submit>Log in</button></form>"))
        if not user:
            return self.send(302, b"", headers=[("Location", "/login")])
        if url.path == "/home":
            with lock:
                state["homeViews"] += 1
                views = state["homeViews"]
            ids = HOME + (["1008"] if views >= 3 else [])
            return self.send(200, page("Home", INLINE + "".join(article(i) for i in ids)))
        if url.path == "/compose/post":
            return self.send(200, page("Post", INLINE + "".join(article(i) for i in HOME) + NEW_POST))
        if url.path == "/search":
            query = urllib.parse.parse_qs(url.query).get("q", [""])[0].lower()
            return self.send(200, page("Search", "".join(article(i) for i in SEARCH.get(query, []))))
        parts = url.path.strip("/").split("/")
        if len(parts) == 3 and parts[1] == "status" and parts[2] in POSTS and POSTS[parts[2]][0] == parts[0]:
            return self.send(200, page("Post", "".join(article(i) for i in THREAD.get(parts[2], []) + [parts[2]]) + INLINE))
        return self.send(404, page("404", "Not found"))

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path == "/login":
            form = urllib.parse.parse_qs(raw.decode())
            token = secrets.token_hex(16)
            with lock:
                sessions[token] = form.get("username", ["?"])[0]
            record({"method": "POST", "path": "/login", "user": sessions[token]})
            return self.send(303, b"", headers=[("Location", "/home"),
                                                ("Set-Cookie", f"auth_token={token}; Max-Age=86400; Path=/; HttpOnly")])
        if self.path == "/api/post":
            user = self.user()
            body = json.loads(raw or b"{}")
            record({"method": "POST", "path": "/api/post", "signedIn": bool(user), "user": user, "text": body.get("text"),
                    "inputEvents": body.get("inputEvents"), "composeMs": body.get("composeMs"),
                    "suggestShown": body.get("suggestShown")})
            return self.send(200 if user else 401, b"{}", "application/json")
        if self.path == "/api/reply":
            user = self.user()
            body = json.loads(raw or b"{}")
            record({"method": "POST", "path": "/api/reply", "signedIn": bool(user), "user": user,
                    "inReplyTo": body.get("inReplyTo"), "text": body.get("text"),
                    "inputEvents": body.get("inputEvents"), "composeMs": body.get("composeMs")})
            if not user:
                return self.send(401, b"{}", "application/json")
            if body.get("inReplyTo") in SLOW:
                time.sleep(25)
            try:
                return self.send(200, b'{"ok": true}', "application/json")
            except OSError:
                return None  # the page had moved on
        return self.send(404, b"")


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(PORT_FILE + ".tmp", PORT_FILE)
server.serve_forever()
