#!/bin/bash
# S04A2B3b: koala-broker crashed at its own points (delivered by the manager's
# supervisor), with a no-credential policy and B01A1's local TLS upstream (no
# Keychain), offline against the local registry fixture, with the S04A1
# harness. See docs/tasks/S04A2B3b.md.
#   test-s04a2b3b.sh [POINT|TRIGGER...]   (default: every case in the manifest)
set -euo pipefail
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec "$SCRIPT_DIR/test-s04a1.sh" --manifest "$SCRIPT_DIR/fixtures/s04a2b3b-points.json" "$@"
