#!/bin/bash
# S04A2B3a: koala-net crashed at its own points (handed over by the manager),
# before and after `ready`, and with a manager restart, offline against the
# local registry fixture, with the S04A1 harness. See docs/tasks/S04A2B3a.md.
#   test-s04a2b3a.sh [POINT...]   (default: every case in the manifest)
set -euo pipefail
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec "$SCRIPT_DIR/test-s04a1.sh" --manifest "$SCRIPT_DIR/fixtures/s04a2b3a-points.json" "$@"
