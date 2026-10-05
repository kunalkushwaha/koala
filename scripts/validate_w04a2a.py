#!/usr/bin/env python3
"""Independent checks over W04A2A agent-harness evidence."""
import json
import sys
from pathlib import Path

CHECKPOINTS = ["entry-created", "content-written", "file-fsynced", "dirs-fsynced",
               "before-publish", "after-prepare", "after-publish", "after-record"]
REQUIRED = [
    "receive-valid", "receive-replace", "receive-fail-if-exists",
    "receive-dest-symlink-fail-if-exists", "receive-dest-symlink-replace",
    "receive-path-dotdot", "receive-path-absolute", "receive-path-newline", "receive-path-tab",
    "receive-path-invalid-utf8", "receive-duplicate", "receive-case-alias", "receive-nfc-alias",
    "receive-kind-hardlink", "receive-mode-setuid", "receive-symlink-escape",
    "receive-symlink-absolute", "receive-content-gap", "receive-content-repeat",
    "receive-content-reorder", "receive-substitution", "receive-truncated-file-then-entry",
    "receive-truncated-file-then-manifest", "receive-budget-entries", "receive-budget-total",
    "receive-budget-entry", "receive-manifest-digest", "receive-manifest-omits-entry",
    "receive-cancel", "receive-eof-mid-file", "receive-eof-mid-frame", "receive-terminal-record",
    "receive-parent-symlink", "receive-stale-symlinked-staging", "receive-swap-depth1",
    "receive-swap-depth2", "receive-swap-depth3", "receive-swap-staging-root",
    "receive-parent-moved",
    "abort-only-removes-staging", "recover-identity-mismatch", "recover-forged-prepared", "recover-temporaries",
    "receive-host-gone-write", "receive-host-gone-eof", "install-secret",
    "receive-refuses-after-prepare", "receive-state-files", "send-valid-and-round-trip", "send-fifo", "send-socket",
    "send-hardlink", "send-symlink-escape", "send-symlink-absolute", "send-name-newline",
    "send-root-symlink", "send-changed-substitute", "send-changed-grow", "send-cancel",
    # W04C: single-file roots.
    "receive-file-root", "receive-file-root-policies", "receive-file-root-rejections",
    "send-file-root", "send-file-root-rejections", "send-file-root-changed",
] + [f"receive-kill-{c}-{m}" for c in CHECKPOINTS for m in ("replace", "absent")] \
  + [f"receive-file-root-kill-{c}-{m}" for c in CHECKPOINTS for m in ("replace", "absent")]


class Checks:
    count = 0

    def require(self, value, message):
        self.count += 1
        if not value:
            raise SystemExit(f"W04A2A validation failed: {message}")


def cases(path):
    data = json.loads(path.read_text())
    return data, {c["case"]: c for c in data["cases"]}


def main():
    evidence = Path(sys.argv[1])
    checks = Checks()
    runs = {
        "macos": evidence / "macos" / "results.json",
        "linux-overlay-root": evidence / "linux" / "overlay-root.json",
        "linux-tmpfs-root": evidence / "linux" / "tmpfs-root.json",
        "linux-tmpfs-user": evidence / "linux" / "tmpfs-user.json",
    }
    for label, path in runs.items():
        data, by_name = cases(path)
        checks.require(all(c["passed"] for c in data["cases"]), f"{label}: every case passed")
        missing = [name for name in REQUIRED if name not in by_name]
        checks.require(not missing, f"{label}: required cases present {missing}")
        system = data["platform"]["system"]
        checks.require(system == ("Darwin" if label == "macos" else "Linux"), f"{label}: platform")
        root = label.endswith("-root")
        checks.require((data["euid"] == 0) == root, f"{label}: privilege")
        checks.require(("send-device" in by_name) == root, f"{label}: device case under root only")
        alias = by_name["receive-case-alias"]["detail"]
        expected = "case-insensitive" if label == "macos" else "case-sensitive"
        checks.require(alias.startswith(expected), f"{label}: alias behaviour {alias}")
    checks.require("statically linked" in (evidence / "linux" / "file.txt").read_text(),
                   "Linux agent is static")
    # The harness must not be vacuous: each mutant fails the cases aimed at it.
    _, follow = cases(evidence / "mutants" / "follow.json")
    for name in ("receive-swap-depth1", "receive-swap-depth2", "receive-swap-depth3",
                 "receive-parent-symlink", "send-root-symlink"):
        checks.require(not follow[name]["passed"], f"link-following mutant caught by {name}")
    _, nocheck = cases(evidence / "mutants" / "nocheck.json")
    checks.require(not nocheck["receive-substitution"]["passed"],
                   "checksum-skipping mutant caught by substitution")
    print(f"W04A2A validation passed: {checks.count} checks")


if __name__ == "__main__":
    main()
