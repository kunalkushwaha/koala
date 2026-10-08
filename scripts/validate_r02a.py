#!/usr/bin/env python3
"""Independent checks over scripts/test-r02a.sh evidence (R02A)."""
import json
import plistlib
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1]); cases = evidence / "cases"; count = 0
    token = (evidence / "token.txt").read_text().strip()

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"R02A validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name): return text(f"{name}.exit").strip()

    def both(name): return text(f"{name}.out") + text(f"{name}.err")

    def state(name):
        lines = text(f"{name}.state").splitlines() + ["", "", ""]
        return {"manager": lines[0], "job": lines[1], "versions": lines[2].split()}

    def out_json(name):
        try: return json.loads(text(f"{name}.out"))
        except ValueError: return {}

    # AC1: install from a payload; signed, entitled, running as the user, idempotent.
    require(text("version-a.out").strip() == "koala 0.0.1-r02a", f"--version from the payload: {both('version-a')}")
    require(code("install-a") == "0" and out_json("install-a").get("action") == "installed"
            and out_json("install-a").get("runtimePulled") is True, f"install A: {both('install-a')}")
    a = state("install-a")
    require(a["manager"].endswith("/versions/0.0.1-r02a/koala-manager") and a["job"] == "job-loaded",
            f"the plist names A's manager and launchd has the job: {a}")
    plist = plistlib.loads((evidence / "installed.plist").read_bytes())
    require(plist.get("AbandonProcessGroup") is True and plist.get("RunAtLoad") is False
            and plist["ProgramArguments"][1] == "--config", f"the plist's shape: {plist}")
    manager = json.loads((evidence / "manager.json").read_text())
    require(manager["runtimeRoot"].endswith("/.koala/run") and manager["defaultRuntimeDigests"].get("lean", "").startswith("sha256:")
            and manager["networkHelper"].endswith("/versions/0.0.1-r02a/KoalaNet.app/Contents/MacOS/koala-net"), f"manager.json: {manager}")
    for item, identifier, entitled in [("koala-manager", "dev.koala.manager", "com.apple.security.virtualization"),
                                       ("KoalaNet.app", "dev.koala.network-helper", "com.apple.security.network.server"),  # C06A
                                       ("KoalaImageExtractor.app", "dev.koala.image-extractor", "<dict>")]:
        signed = text(f"sign-{item}.txt")
        require("verify-ok" in signed and f"Identifier={identifier}" in signed
                and (entitled is None and "<key>" not in signed or entitled is not None and entitled in signed),
                f"{item} is re-signed with its identifier and entitlements: {signed}")
    modes = text("modes.txt").splitlines()
    require(modes[0].startswith("drwx------") and modes[1].startswith("-rw-------") and modes[2].startswith("-rw-r--r--"),
            f"root 0700, manager.json 0600, plist 0644: {modes}")
    require(text("manager-process.txt").strip() and all(not line.startswith("root ")
            for line in text("manager-process.txt").splitlines()), "the manager runs as the user, not root")
    require(code("run-a") == "0" and "r02a-run-ok" in text("run-a.out"), f"a job runs on A: {both('run-a')}")
    require(code("write") == "0" and f"r02a-data-{token}" in text("write.out"), f"data written: {both('write')}")
    require(code("install-a-again") == "0" and out_json("install-a-again").get("action") == "unchanged"
            and out_json("install-a-again").get("runtimePulled") is False, f"a repeat install is a no-op: {both('install-a-again')}")

    # AC3: upgrade refused with a running VM, drained with --stop-vms, data kept.
    require(code("install-b-refused") == "1" and "INSTALL_VMS_RUNNING" in both("install-b-refused"),
            f"upgrade refused while dev runs: {both('install-b-refused')}")
    require(state("install-b-refused")["manager"].endswith("/0.0.1-r02a/koala-manager")
            and "0.0.2-r02a" not in state("install-b-refused")["versions"], "A keeps serving after the refusal")
    require(code("info-after-refused") == "0" and out_json("info-after-refused").get("manager") not in (None, {}),
            f"A's manager still answers: {both('info-after-refused')}")
    b = out_json("install-b")
    require(code("install-b") == "0" and b.get("action") == "upgraded" and b.get("previousVersion") == "0.0.1-r02a",
            f"upgrade to B: {both('install-b')}")
    require(state("install-b")["manager"].endswith("/0.0.2-r02a/koala-manager"), "the plist names B")
    require(text("version-b.out").strip() == "koala 0.0.2-r02a", "B's --version")
    require(code("read-b") == "0" and text("read-b.out").strip() == f"r02a-data-{token}", f"data kept across the upgrade: {both('read-b')}")

    # AC3: a manager that won't start rolls back to the working version.
    require(code("install-c") == "1" and "INSTALL_START_FAILED" in both("install-c")
            and "0.0.2-r02a is running again" in both("install-c"), f"C rolled back: {both('install-c')}")
    c = state("install-c")
    require(c["manager"].endswith("/0.0.2-r02a/koala-manager") and c["job"] == "job-loaded"
            and "0.0.3-r02a" not in c["versions"], f"B restored, C removed: {c}")
    require(code("info-after-c") == "0" and out_json("info-after-c").get("manager") not in (None, {}), "B answers after the rollback")

    # AC4: a damaged payload changes nothing.
    require(code("install-d") == "1" and "INSTALL_PAYLOAD_INVALID" in both("install-d")
            and "libexec/koala/KoalaNet.app/Contents/MacOS/koala-net" in both("install-d"), f"damaged payload refused: {both('install-d')}")
    require(state("install-d") == c, "nothing changed after the damaged payload")

    # AC3: a newer state schema: no manager can start, so the downgrade is refused unchanged.
    require(code("install-a-newer-schema") == "1" and "INSTALL_MANAGER_UNAVAILABLE" in both("install-a-newer-schema"),
            f"downgrade over a newer schema refused: {both('install-a-newer-schema')}")
    require(state("install-a-newer-schema")["manager"].endswith("/0.0.2-r02a/koala-manager"), "the plist still names B")
    require("newer than supported" in text("manager-log-newer-schema.txt"),
            f"the manager refused the newer schema: {text('manager-log-newer-schema.txt')}")
    require(code("start-after-schema") == "0", "B starts again once the schema is restored")

    # AC2: uninstall refuses live VMs, then keeps the data; a reinstall reuses it.
    require(code("uninstall-refused") == "1" and "INSTALL_VMS_RUNNING" in both("uninstall-refused")
            and state("uninstall-refused")["job"] == "job-loaded", f"uninstall refused while dev runs: {both('uninstall-refused')}")
    u = out_json("uninstall"); kept = " ".join(u.get("retained", []))
    require(code("uninstall") == "0" and all(f"/{name}" in kept for name in ("state", "storage", "artifacts")),
            f"uninstall keeps the data: {both('uninstall')}")
    require(state("uninstall") == {"manager": "no-plist", "job": "job-absent", "versions": []}, f"job gone: {state('uninstall')}")
    listing = text("after-uninstall-ls.txt")
    require("storage" in listing and "versions" not in listing and "manager.json" not in listing, f"root after uninstall: {listing}")
    require(text("rt-after-uninstall.txt").strip() == "absent", "the runtime root is removed")
    require(code("reinstall") == "0" and out_json("reinstall").get("action") == "installed", f"reinstall: {both('reinstall')}")
    names = [item.get("name") for item in out_json("list-reinstalled").get("items", [])]
    require("dev" in names, f"the reinstall sees dev: {names}")
    require(code("read-reinstalled") == "0" and text("read-reinstalled.out").strip() == f"r02a-data-{token}",
            f"data after reinstall: {both('read-reinstalled')}")

    # AC2: purge needs --yes, then removes the root; the keychain is untouched (non-default root).
    require(code("purge-refused") == "1" and "INSTALL_PURGE_NEEDS_YES" in both("purge-refused")
            and text("root-after-purge-refused.txt").strip() == "present", f"purge needs --yes: {both('purge-refused')}")
    p = out_json("purge")
    require(code("purge") == "0" and p.get("keychainItemsDeleted") is None and "keychain" in (p.get("note") or ""),
            f"purge of a non-default root: {both('purge')}")
    require(text("root-after-purge.txt").strip() == "absent" and state("purge")["job"] == "job-absent", "root and job gone")
    require((evidence / "keychain-before.txt").read_text() == (evidence / "keychain-after.txt").read_text(),
            "the keychain's Koala items are unchanged")
    require((evidence / "workers-final.txt").read_text().split() == [], "no worker remains")
    print(f"R02A validation passed: {count} checks")


if __name__ == "__main__":
    main()
