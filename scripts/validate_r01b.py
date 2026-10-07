#!/usr/bin/env python3
"""Independent checks over scripts/test-r01b.sh evidence (R01B)."""
import json
import sys
from pathlib import Path


def main():
    evidence, runtime_build = Path(sys.argv[1]), Path(sys.argv[2])
    cases = evidence / "cases"
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"R01B validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name):
        return text(f"{name}.exit").strip()

    def js(name):
        try:
            return json.loads(text(name) or "null") or {}
        except json.JSONDecodeError:
            return {}

    # AC5: the key lives in a keychain, is created once and never overwritten.
    trust = json.loads((evidence / "trust.json").read_text())
    require(code("key-create") == "0" and list(trust) == ["r01b-test"] and len(trust["r01b-test"]) == 44,
            f"key create prints one base64 public key: {text('key-create.err')}")
    require(code("key-create-again") != "0" and "never overwritten" in text("key-create-again.err"),
            f"a second create is refused: {text('key-create-again.err')}")

    # AC1: the release builds and verifies; digests are content-derived.
    require(code("bundle") == "0", f"bundle: {text('bundle.err')}")
    verify = js("verify.out")
    require(code("verify") == "0" and verify.get("verified") is True, f"verify: {text('verify.err')}")
    index = json.loads((evidence / "release.json").read_text())
    require(index["runtimes"]["lean"]["digest"] == verify["lean"] and index["runtimes"]["full"]["digest"] == verify["full"]
            and index["catalogs"] == {"ubuntu-24.04": verify["catalog"]}, "the index names the verified digests")
    require(index["runtimes"]["full"]["family"] == "ubuntu-24.04-full-v1" and index["runtimes"]["lean"]["family"] == "koala-lean-v1",
            "runtime families")
    provenance = json.loads((runtime_build / "provenance.json").read_text())
    import hashlib
    require(index["provenanceSHA256"] == hashlib.sha256((runtime_build / "provenance.json").read_bytes()).hexdigest(),
            "the index names the R01A provenance it was built from")
    require(provenance["task"] == "R01A", "built from an R01A runtime build")

    # AC2: every tampered copy and the untrusted key are rejected.
    for name, expected in [("blob-byte", "files differ"), ("manifest", "files differ"),
                           ("catalog", "files differ"), ("index", "the release index changed after it was signed"),
                           ("extra-file", "files differ"), ("untrusted", "release index is not signed by a trusted key")]:
        require(code(f"tamper-{name}") == "1" and expected in text(f"tamper-{name}.err"),
                f"tamper {name} rejected with '{expected}': {text(f'tamper-{name}.err')}")

    # AC3: import, then lean and full VMs on the launchd manager.
    imported = js("import.out")
    require(code("import") == "0" and len(imported.get("imported", [])) == 3, f"import: {text('import.err')}")
    again = js("import-again.out")
    require(code("import-again") == "0" and again.get("imported") == [] and len(again.get("alreadyPresent", [])) == 3,
            "a second import changes nothing")
    configuration = imported["configuration"]
    require(configuration["defaultRuntimeDigests"] == {"lean": verify["lean"]}
            and configuration["runtimeDigestsByFamily"] == {"ubuntu-24.04-full-v1": verify["full"]}
            and configuration["catalogDigests"] == {"ubuntu-24.04": verify["catalog"]}
            and configuration["runtimeTrustKeys"] == trust, "import prints the manager configuration")
    for name in ("system-start", "lean-create", "lean-start", "full-create", "full-start"):
        require(code(name) == "0", f"{name}: {text(name + '.err')} {text(name + '.out')}")
    require(code("lean-exec") == "0" and "lean-ok" in text("lean-exec.out") and "Linux version" in text("lean-exec.out"),
            f"lean exec: {text('lean-exec.err')}")
    require(verify["lean"] in text("lean-inspect.out"), "lean inspect names the lean runtime digest")
    require(text("full-systemd.out").strip() in ("running", "degraded"), f"systemd: {text('full-systemd.out')}")
    require(code("full-docker") == "0" and text("full-docker.out").strip().startswith("29."),
            f"docker info: {text('full-docker.out')} {text('full-docker.err')}")
    require("6.18.5" in text("full-version.out"), f"the full kernel is R01A's: {text('full-version.out')}")
    lines = text("full-machine-id.out").split()
    require(len(lines) == 2 and lines[0] == "/etc/machine-id" and len(lines[1]) == 32,
            f"the D-Bus machine ID is the VM's own: {lines}")
    require(verify["full"] in text("full-inspect.out"), "full inspect names the full runtime digest")
    require(all(code(n) == "0" for n in ("full-stop", "full-rm", "lean-stop", "lean-rm", "system-stop")),
            "VMs stopped and removed")
    corrupt = text("corrupt-create.out") + text("corrupt-create.err")
    require(code("corrupt-create") != "0" and "RUNTIME_CORRUPT" in corrupt,
            f"the manager refuses a corrupted installed runtime: {corrupt}")
    require(js("list-final.out").get("items") == [], "no VM remains")
    require((evidence / "workers-final.txt").read_text().split() == [], "no worker remains")

    # AC4: no secret material; licence inventory covers the root.
    scan = json.loads((evidence / "release-scan.json").read_text())
    require(scan["hits"] == [], f"no key material in the release: {scan['hits']}")
    require(sorted(f["path"] for f in index["files"]) + ["release.json", "release.json.sig"] == sorted(scan["files"]),
            "the release holds exactly the indexed files")
    licenses = json.loads((evidence / "licenses-full.json").read_text())
    packages = {row.split("\t")[0] for row in (runtime_build / "full/package-lock.txt").read_text().splitlines() if row}
    require({p["package"] for p in licenses["packages"]} == packages
            and all(p["licenses"] and p["licenses"] != ["unknown"] for p in licenses["packages"]),
            "every full-root package has a licence entry")
    print(f"R01B validation passed: {count} checks")


if __name__ == "__main__":
    main()
