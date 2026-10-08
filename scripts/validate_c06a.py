#!/usr/bin/env python3
"""Independent checks over scripts/test-c06a.sh evidence (C06A)."""
import json
import plistlib
import sys
from pathlib import Path

ALLOWED = {"com.apple.security.app-sandbox": True, "com.apple.security.network.client": True,
           "com.apple.security.network.server": True}


def main():
    e = Path(sys.argv[1]); count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"C06A validation failed: {message}")

    def text(name):
        return (e / name).read_text()

    # AC1: the shipped bundle.
    sign = text("sign.txt")
    require("verify-ok" in sign and "Identifier=dev.koala.network-helper" in sign and "app bundle" in sign,
            f"KoalaNet.app verifies as a dev.koala.network-helper bundle: {sign}")
    require(plistlib.loads((e / "entitlements.plist").read_bytes()) == ALLOWED,
            f"exactly the three entitlements: {text('entitlements.plist')}")
    info = plistlib.loads((e / "Info.plist").read_bytes())
    require(info.get("CFBundleIdentifier") == "dev.koala.network-helper" and info.get("CFBundleExecutable") == "koala-net",
            f"Info.plist: {info}")
    files = json.loads(text("install.json"))["files"]
    for path in ("libexec/koala/KoalaNet.app/Contents/Info.plist", "libexec/koala/KoalaNet.app/Contents/MacOS/koala-net",
                 "share/koala/entitlements/koala-net.entitlements"):
        require(path in files, f"install.json lists {path}")
    require("libexec/koala/koala-net" not in files and text("bare-helper-in-payload.txt").strip() == "absent",
            "no bare helper in the payload")

    # AC2: the provider.
    status = text("confinement.exit").strip()
    require(status == "0", f"the fixture ran: exit {status}, {text('confinement.err')[-400:]}")
    report = json.loads(text("confinement.json"))
    require(report.get("activated") is True and report.get("sandboxed") is True,
            f"the sandboxed helper activated and sandbox_check reports it sandboxed: {report}")
    require(len(report.get("published", [])) == 1 and report["published"][0].startswith("127.0.0.1:")
            and not report["published"][0].endswith(":0"),
            f"it published a loopback port (network.server): {report.get('published')}")
    bare = report.get("bareError") or ""
    require("helper is not confined: no App Sandbox entitlement" in bare, f"the bare helper is refused: {bare!r}")
    require(report.get("barePhase") == "failed" and report.get("bareHelperAlive") is False
            and report.get("bareProcessExited") is True, f"the refused session failed and its helper is gone: {report}")
    raw = (e / "bare-entitlements.plist").read_bytes().strip()
    require(raw == b"" or plistlib.loads(raw) == {}, f"the bare signature has no entitlements: {raw[:200]!r}")

    # AC3: denials, each with a positive control.
    targets = text("targets.txt").splitlines(); residual = [r for r in text("residual.txt").splitlines() if r]
    checked = {t["path"]: t for t in report["targets"]}
    require(sorted(checked) == sorted(targets + residual) and len(targets) >= 4, f"every target was checked: {sorted(checked)}")
    for path in targets:
        target = checked[path]
        require(target["fixtureCanOpen"] is True, f"control: the fixture opens {path}")
        require(target["readDenied"] is True and target["writeDenied"] is True,
                f"the helper is denied reading and writing {path}: {target}")
    require(report.get("systemReadDenied") is False, "control: the helper may read libSystem")
    control = [json.loads(line) for line in text("probe-control.jsonl").splitlines()]
    sandboxed = [json.loads(line) for line in text("probe-sandboxed.jsonl").splitlines()]
    require(len(control) == len(sandboxed) >= 7 and [c["arg"] for c in control] == [s["arg"] for s in sandboxed],
            "the probe ran the same operations twice")
    for c, s in zip(control, sandboxed):
        require(c["ok"] is True, f"control: the unsandboxed probe can {c['arg']}")
        require(s["ok"] is False and s["errno"] == 1, f"the helper-signed probe gets EPERM for {s['arg']}: {s}")
    require(plistlib.loads((e / "probe-entitlements.plist").read_bytes()) == ALLOWED, "the probe is signed like the helper")
    require("c06a-probe-write" not in text("targets-after.txt"), "no probe file was left behind")
    # Recorded, not required: the App Sandbox base profile's keychain-file access.
    probed = [json.loads(line) for line in text("probe-residual.jsonl").splitlines()]
    notes = [f"{Path(p).name}: sandbox_check read {'denied' if checked[p]['readDenied'] else 'allowed'}, "
             f"write {'denied' if checked[p]['writeDenied'] else 'allowed'}; probe read "
             f"{'ok' if r['ok'] else 'errno ' + str(r['errno'])}" for p, r in zip(residual, probed)]
    for note in notes:
        print(f"residual: {note}")

    print(f"C06A validation passed: {count} checks ({len(checked)} targets, {len(sandboxed)} probe operations)")


if __name__ == "__main__":
    main()
