#!/usr/bin/env python3
"""D07a validator (see test-d07a.sh).

  validate_d07a.py EVIDENCE

Asserts D07a's acceptance criteria from the evidence alone. The screen
capture (an X window dump of the virtual screen) is decoded here: the
stand-in's magenta banner must fill most of it."""
import json
import os
import struct
import sys
import time

E = sys.argv[1]
checks = []


def check(cond, label, detail=""):
    checks.append((bool(cond), label, detail))


def read(*parts):
    try:
        return open(os.path.join(E, *parts), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def case(name, where="cases"):
    return read(where, f"{name}.exit").strip(), read(where, f"{name}.out") + read(where, f"{name}.err")


def ok(name, where="cases"):
    return case(name, where)[0] == "0"


def load(text, default):
    try:
        return json.loads(text)
    except ValueError:
        return default


def magenta_share(path):
    """The share of the screen's pixels near #ff0080, from an XWD (ZPixmap, 24/32 bpp)."""
    data = open(path, "rb").read()
    fields = struct.unpack(">25I", data[:100])
    header, _, form, _, width, height, _, order, _, _, _, bpp, line = fields[:13]
    red_mask, green_mask, blue_mask, _, _, colors = fields[14:20]
    if form != 2 or bpp != 32:
        return None, f"format {form}, {bpp} bpp"
    pixels = data[header + colors * 12:]
    shift = lambda mask: (mask & -mask).bit_length() - 1
    rs, gs, bs = shift(red_mask), shift(green_mask), shift(blue_mask)
    endian = "little" if order == 0 else "big"
    hits = total = 0
    for y in range(0, height, 4):
        row = pixels[y * line:(y + 1) * line]
        for x in range(0, width, 4):
            value = int.from_bytes(row[x * 4:x * 4 + 4], endian)
            r, g, b = (value & red_mask) >> rs, (value & green_mask) >> gs, (value & blue_mask) >> bs
            total += 1
            hits += r > 230 and g < 30 and 100 < b < 160
    return hits / max(total, 1), f"{width}x{height}"


TAG = read("tag.txt").strip()
probes = {p: load(read("guest", f"probe-{p}.out"), {}) for p in ("1", "2", "3")}
start_log = read("guest", "start-log.out")

# --- AC1: the image, the packages once per disk.
image = read("image-reference.txt").strip()
check(image.startswith("docker.io/library/debian:trixie-slim -> docker.io/library/debian@sha256:"),
      "debian:trixie-slim, pinned by digest", image)
spec = load(read("cases", "inspect-created.out"), {}).get("spec", {})
check(ok("create-1") and ok("start-1") and spec.get("resources", {}).get("memoryMiB") == 4096,
      "a lean service VM (4096 MiB, 2 vCPUs, 16 GiB) was created and started", (case("create-1")[1] + case("start-1")[1])[-300:])
starts = start_log.split("== start")[1:]
check(len(starts) == 3 and "packages: installed" in starts[0] and "packages: already installed" in starts[1]
      and "packages: installed" in starts[2],
      "packages installed on first start, kept across stop and start, installed again on a new disk",
      str([s.splitlines()[1] if len(s.splitlines()) > 1 else s for s in starts]))
for n in ("1", "2", "3"):
    check(read("guest", f"ready-{n}.seconds").strip() and int(read("guest", f"ready-{n}.seconds") or 9999) < 1200,
          f"start {n}: Chromium and the live view ready in {read('guest', f'ready-{n}.seconds').strip()} s")

# --- AC2: Chromium, headed; its sandbox and memory recorded.
state = read("guest", "state-1.out")
check("sandbox=kept" in state or "sandbox=disabled" in state, "Chromium's sandbox mode is recorded",
      next((l for l in state.splitlines() if l.startswith("sandbox=")), "none"))
check("chromium: sandbox " in start_log and "FAILED" not in start_log, "Chromium started on the virtual screen, every time")
check("built on Debian" in start_log and "Chrome for Testing" not in start_log
      and "HeadlessChrome" not in probes["1"].get("userAgent", "x HeadlessChrome"),
      "the browser is Debian's Chromium, headed: not a testing or headless build",
      next((l for l in start_log.splitlines() if l.startswith("chromium: Chromium")), "none"))
rss = next((int(l.split("=")[1]) for l in state.splitlines() if l.startswith("chromiumRssKiB=") and l.split("=")[1].isdigit()), 0)
check(rss > 0, f"Chromium's memory in use is recorded: {rss // 1024} MiB (all its processes' RSS)")

# --- AC3: the live view from the Mac, and the screen.
view = load(read("liveview.json"), {})
check(view.get("page", {}).get("status") == 200 and view.get("page", {}).get("noVNC"), "the live view's page loads from the Mac",
      json.dumps(view)[:300])
check(" 101 " in view.get("upgrade", "") and view.get("rfbVersion", "").startswith("RFB 003."),
      "a WebSocket upgrade reaches the VNC server through the published port", json.dumps(view)[:300])
check(view.get("securityTypes") == [2], "the VNC server asks for a password (type 2), and offers no unauthenticated access",
      str(view.get("securityTypes")))
share, size = magenta_share(os.path.join(E, "guest", "screen.xwd")) if os.path.exists(os.path.join(E, "guest", "screen.xwd")) else (None, "missing")
check(share is not None and share > 0.5, f"the virtual screen ({size}) shows the page the agent opened: "
      f"{(share or 0) * 100:.0f}% of it is the banner's magenta")

# --- AC4: the agent's control over DevTools.
p1 = probes["1"]
check(p1.get("title") == f"Koala D07a {TAG}", "the probe attached over DevTools and read the stand-in's page", json.dumps(p1)[:300])
check(p1.get("signIn", {}).get("who") == "signed in as koala", "it filled and submitted the sign-in form",
      json.dumps(p1.get("errors", {}).get("signIn"))[:300])
check(p1.get("public", {}).get("title") == "Example Domain" and p1.get("public", {}).get("documentation"),
      "it opened a public site (example.com)", json.dumps(p1.get("public") or p1.get("errors", {}).get("public"))[:300])
check(not p1.get("errors"), "no probe step failed in phase 1", json.dumps(p1.get("errors"))[:400])
check(ok("cp-page") and os.path.exists(os.path.join(E, "guest", "page.png"))
      and os.path.getsize(os.path.join(E, "guest", "page.png")) > 1000, "it took a page screenshot")
check(p1.get("version", "").split(".")[0].isdigit(), f"Chromium {p1.get('version')}")

# --- AC5: the session survives.
check(probes["2"].get("whoami") == "signed in as koala" and probes["2"].get("cookies") == ["d07session"],
      "after stop and start, still signed in (the profile is on the volume)", json.dumps(probes["2"])[:200])
check(probes["3"].get("whoami") == "signed in as koala", "after rm and create with the same volume, still signed in",
      json.dumps(probes["3"])[:200])
site = [load(l, {}) for l in read("site-capture.jsonl").splitlines() if l.strip()]
check(sum(1 for r in site if r.get("path") == "/whoami" and r.get("session")) >= 3,
      "the stand-in saw the same session after each restart")

# --- AC6: DevTools stays inside; the password stays private.
check(read("mac-devtools.txt").startswith("refused"), "DevTools (9222) is not reachable from the Mac", read("mac-devtools.txt"))
check("devtools=0100007F:2406 state=0A" in state, "inside the VM, DevTools listens on 127.0.0.1 only",
      next((l for l in state.splitlines() if l.startswith("devtools=")), "none"))
check("password=600 root" in state, "the VNC password file is 0600, root's, in the volume",
      next((l for l in state.splitlines() if l.startswith("password=")), "none"))

# --- Teardown.
check(all(ok(n) for n in ("stop-3", "rm-2", "volume-rm")), "the VM and the volume were removed")
check(read("workers-final.txt").strip() == "", "no worker remains")
check(read("crash-reports.txt").strip() == "", "no crash reports", read("crash-reports.txt")[:200])
started, finished = int(read("started-epoch.txt") or 0), int(read("ended-epoch.txt") or 0)
sleeps = []
for line in read("pmset-sleep.txt").splitlines():
    try:
        at = time.mktime(time.strptime(line[:19], "%Y-%m-%d %H:%M:%S"))
    except ValueError:
        continue
    if started <= at <= finished and " Sleep " in line:
        sleeps.append(line[:60])
check(not sleeps, f"the Mac did not sleep during the run ({finished - started} s)", str(sleeps))

failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
