#!/usr/bin/env python3
"""Independent checks over scripts/test-r01c.sh evidence (R01C)."""
import json
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1]); cases = evidence / "cases"; count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"R01C validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name): return text(f"{name}.exit").strip()

    def js(name):
        try: return json.loads(text(name) or "null") or {}
        except json.JSONDecodeError: return {}

    index = json.loads((evidence / "release.json").read_text())
    require(list(index["runtimes"]) == ["lean"] and index["catalogs"] == {}, f"a lean-only release: {index['runtimes']}")
    require(not any(f["path"].startswith("catalogs/") or "full" in f["path"] for f in index["files"]),
            "no full runtime or catalog file in the release")

    # AC1: publish, pull by digest, byte-identical, sparse, no blob over 32 MiB.
    published = js("publish.out")
    require(code("publish") == "0" and "@sha256:" in published.get("reference", ""), f"publish: {text('publish.err')}")
    require(published["largestBlobBytes"] <= 32 * 1048576, f"largest blob {published['largestBlobBytes']}")
    again = js("publish-again.out")
    require(code("publish-again") == "0" and again.get("uploadedBlobs") == 0 and again.get("reference") == published["reference"],
            f"a second publish uploads nothing: {again} {text('publish-again.err')}")
    audit = [json.loads(line) for line in (evidence / "registry-audit.jsonl").read_text().splitlines() if line]
    uploads = [r for r in audit if r["method"] == "PUT" and "/blobs/uploads/" in r["path"] and r["status"] == 201]
    require(len(uploads) == published["uploadedBlobs"] and all(r["bytes"] <= 32 * 1048576 for r in uploads),
            f"the registry received {len(uploads)} uploads, all at most 32 MiB: {[r.get('bytes') for r in uploads]}")
    pulled = js("pull.out")
    require(code("pull") == "0" and pulled.get("downloadedFiles") == len(index["files"]), f"pull: {text('pull.err')}")
    require(text("pull-diff.txt").strip() == "identical", f"pulled files equal the release: {text('pull-diff.txt')[:300]}")
    logical, allocated = map(int, text("sparse.txt").split())
    require(logical >= 256 * 1048576 and allocated < logical // 2, f"the init image is sparse: {logical} logical, {allocated} allocated")

    # AC3: failures leave nothing usable; resume reuses completed files.
    require(code("pull-corrupt") == "1" and "does not match its digest" in text("pull-corrupt.err"),
            f"a corrupted blob is refused: {text('pull-corrupt.err')}")
    require(code("pull-untrusted") == "1" and "not signed by a trusted key" in text("pull-untrusted.err"),
            f"an untrusted release is refused: {text('pull-untrusted.err')}")
    require(code("pull-unreachable") == "1" and "cannot reach 127.0.0.1:9" in text("pull-unreachable.err"),
            f"an unreachable registry gives a clear error: {text('pull-unreachable.err')}")
    resumed = js("pull-resume.out")
    require(code("pull-resume") == "0" and resumed.get("keptFiles", 0) >= 1
            and resumed["keptFiles"] + resumed["downloadedFiles"] == len(index["files"]),
            f"the interrupted pull resumed: {resumed} {text('pull-resume.err')}")

    # AC2: import and a lean VM; full refused.
    imported = js("import.out")
    configuration = imported.get("configuration", {})
    require(code("import") == "0" and configuration.get("catalogDigests") == {}
            and configuration.get("runtimeDigestsByFamily") == {}, f"import (lean only): {text('import.err')}")
    for name in ("system-start", "lean-create", "lean-start", "lean-stop", "lean-rm", "system-stop"):
        require(code(name) == "0", f"{name}: {text(name + '.err')} {text(name + '.out')}")
    require(code("lean-exec") == "0" and "lean-ok" in text("lean-exec.out"), f"lean exec: {text('lean-exec.err')}")
    require(index["runtimes"]["lean"]["digest"] in text("lean-inspect.out"), "inspect names the pulled lean runtime")
    refused = text("full-refused.out") + text("full-refused.err")
    require(code("full-refused") != "0" and "IMAGE_INCOMPATIBLE" in refused, f"a full VM is refused: {refused}")
    require(js("list-final.out").get("items") == [], "no VM remains")
    require((evidence / "workers-final.txt").read_text().split() == [], "no worker remains")

    # AC4: the canary password only ever went through stdin.
    scan = json.loads((evidence / "canary-scan.json").read_text())
    require(scan["psSamples"] > 0 and scan["scannedFiles"] > 20 and scan["hits"] == [],
            f"the canary is in no argument list, evidence or pulled file: {scan}")
    print(f"R01C validation passed: {count} checks")


if __name__ == "__main__":
    main()
