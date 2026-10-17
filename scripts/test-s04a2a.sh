#!/bin/bash
# S04A2A: the worker crashed at its own points (and killed idle), on lean and
# full VMs, with the S04A1 harness. See docs/tasks/S04A2A.md.
#   test-s04a2a.sh [POINT...]   (default: every case in the manifest)
set -euo pipefail
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec "$SCRIPT_DIR/test-s04a1.sh" --manifest "$SCRIPT_DIR/fixtures/s04a2a-points.json" "$@"
