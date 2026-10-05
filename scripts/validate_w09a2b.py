#!/usr/bin/env python3
"""Independent checks over W09A2B evidence: `koala cp` on a real lean guest
(trees and files both ways, replacement, hostile sources, helper trust,
Ctrl-C, a manager restart, usage errors)."""
import json
import sys
from pathlib import Path


def main():
    evidence = Path(sys.argv[1])
    cases = evidence / "cases"
    count = 0

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"W09A2B validation failed: {message}")

    def text(name):
        path = cases / name
        return path.read_text(errors="replace") if path.exists() else ""

    def code(name):
        return text(f"{name}.exit").strip()

    def record(name):
        path = evidence / "api" / f"{name}-record.json"
        return json.loads(path.read_text()) if path.exists() else {}

    # AC4: usage errors exit 2 before any manager contact; a stopped VM.
    for name in ["two-hosts", "two-vms", "relative-guest", "trailing-slash", "one-arg"]:
        require(code(f"usage-{name}") == "2" and "manager unavailable" not in text(f"usage-{name}.err"),
                f"usage error {name} exits 2 without the manager: {code(f'usage-{name}')} {text(f'usage-{name}.err')}")
    require(code("stopped") == "1" and "not running" in text("stopped.err") and not any(line.startswith("transfer ") for line in text("stopped.err").splitlines()),
            f"a stopped VM is refused before a transfer is created: {text('stopped.err')}")

    # AC1: a tree both ways; the guest and the copy back match the source.
    source = text("host-tree.list")
    require(source.count("\n") == 8, f"the source tree has its 8 entries: {source}")
    # The root has no entry in the protocol (W04A1): it is created 0755 and
    # only its contents carry modes (accepted; W04C).
    body = lambda listing: [line for line in listing.splitlines() if not line.startswith(". ")]
    require(code("tree-to") == "0", f"tree host -> guest: {text('tree-to.err')}")
    require(code("guest-tree") == "0" and body(text("guest-tree.out")) == body(source)
            and ". dir 755" in text("guest-tree.out").splitlines(),
            f"the guest tree matches (types, modes, sizes, sha256, link targets):\n{text('guest-tree.out')}\nvs\n{source}")
    require(code("tree-from") == "0" and body(text("host-back.list")) == body(source),
            f"the tree copied back matches:\n{text('host-back.list')}")
    view = json.loads(text("tree-from.out") or "{}")
    require(view.get("state") == "completed" and view.get("direction") == "from-guest"
            and view.get("acknowledgedEntries") == 7, f"--json prints the final transfer view: {view}")
    require("copied 7 entries" in text("tree-to.err"), f"the summary reports the copy: {text('tree-to.err')}")
    require(code("one-to") == "0" and text("guest-one.out") == "first\n", "a one-file directory host -> guest")
    # W04C: single files both ways keep their bytes and mode.
    require(code("single-file") == "0" and text("guest-single.out") == "640\nfirst\n",
            f"a single file host -> guest keeps mode and bytes: {text('single-file.err')} {text('guest-single.out')}")
    require(code("single-exists") == "1" and "TRANSFER_EXISTS" in text("single-exists.err"), "an existing guest file is refused")
    require(code("single-replace") == "0" and text("guest-single-replaced.out") == "second\n", "--replace swaps a single file")
    bin_line = next((l for l in source.splitlines() if l.startswith("./bin.dat ")), "")
    require(code("single-from") == "0" and text("single-from.host").split() == bin_line.split()[2:3] + bin_line.split()[4:5],
            f"a single file guest -> host keeps mode and bytes: {text('single-from.host')} vs {bin_line}")
    require(code("missing-parent") == "1" and "TRANSFER_INVALID_PATH" in text("missing-parent.err"),
            f"a guest destination without a parent directory is refused: {text('missing-parent.err')}")

    # AC2: existing destinations and replacement.
    require(code("exists-to") == "1" and "TRANSFER_EXISTS" in text("exists-to.err")
            and text("guest-one-kept.out") == "first\n", f"an existing guest directory is refused and kept: {text('exists-to.err')}")
    require(code("replace-to") == "0" and text("guest-one-replaced.out") == "second\n", "--replace replaces it")
    require(code("exists-from") == "1" and "TRANSFER_EXISTS" in text("exists-from.err")
            and text("exists-from.host") == "keep\n", f"an existing host directory is refused and kept: {text('exists-from.err')}")
    replaced = text("replace-from.ls").split()
    require(code("replace-from") == "0" and text("replace-from.host") == "second\n" and replaced == [".", "..", "a.txt"],
            f"--replace swaps the host directory: {replaced}")
    require(code("escaping-link") == "1" and "TRANSFER_INVALID_ENTRY" in text("escaping-link.err")
            and "sub-only" not in text("hostile-host.ls").split(), f"a link leaving the copied root is refused: {text('escaping-link.err')}")
    # Hostile guest sources: nothing published, no staging left on the host.
    require(code("hostile-make") == "0", "the hostile guest trees were made")
    listing = text("hostile-host.ls").split()
    for h in ["h1", "h2", "h3"]:
        require(code(f"hostile-{h}") == "1" and "TRANSFER_" in text(f"hostile-{h}.err") and h not in listing,
                f"hostile source {h} is refused with nothing published: {text(f'hostile-{h}.err')}")
    require(code("hostile-fifo-root") == "1" and "TRANSFER_INVALID_ENTRY" in text("hostile-fifo-root.err")
            and "fifo" not in listing, f"a FIFO root is refused: {text('hostile-fifo-root.err')}")
    require((evidence / "host-staging.txt").read_text().strip() == "", "no host staging tree remains")
    # The helper is checked before any transfer is created.
    for name in ["helper-untrusted", "helper-missing"]:
        require(code(name) == "1" and "refusing the transfer helper" in text(f"{name}.err")
                and not any(line.startswith("transfer ") for line in text(f"{name}.err").splitlines()),
                f"{name}: refused before a transfer exists: {text(f'{name}.err')}")
    require(code("guest-never") == "0", "nothing reached the guest from a refused helper")

    # AC3: Ctrl-C both ways, then a manager restart host -> guest.
    for name in ["int-to", "int-from", "restart-to"]:
        require(text(f"{name}.fired").strip() == "yes", f"{name}: the interruption fired during the copy")
    require(code("int-to") == "130" and record("int-to").get("state") == "cancelled",
            f"Ctrl-C host -> guest exits 130 and cancels: {code('int-to')} {record('int-to')}")
    guest = text("int-to-guest.out")
    require(guest.startswith("original\n") and ".koala-transfer-" not in guest,
            f"the guest destination is untouched and no staging remains: {guest}")
    require(code("int-from") == "130" and record("int-from").get("state") == "cancelled",
            f"Ctrl-C guest -> host exits 130 and cancels: {code('int-from')} {record('int-from')}")
    require(text("int-from.host") == "original\n" and ".koala-transfer-" not in text("int-from.ls"),
            "the host destination is untouched and no staging remains")
    restarted = record("restart-to")
    require(code("restart-to") == "1" and restarted.get("state") == "failed"
            and restarted.get("errorCode", "") in text("restart-to.err"),
            f"a manager restart ends the copy with the ledger's code: {code('restart-to')} {restarted} {text('restart-to.err')}")
    after = (evidence / "probes" / "restart-guest.out").read_text(errors="replace") if (evidence / "probes" / "restart-guest.out").exists() else ""
    require((evidence / "probes" / "restart-guest.exit").read_text().strip() == "0" and "huge" not in after.split() and ".koala-transfer-" not in after, f"no partial destination or staging after the restart: {after}")
    require((evidence / "helpers-final.txt").read_text().strip() == "", "no host helper process remains")
    require(text("../workers-final.txt").split() == [], "no worker remains")
    print(f"W09A2B validation passed: {count} checks")


if __name__ == "__main__":
    main()
