#!/bin/bash
# S04A2B1: the image extractor crashed at its own points (handed over by the
# manager), and the manager during image work, offline against the local
# registry fixture, with the S04A1 harness. See docs/tasks/S04A2B1.md.
#   test-s04a2b1.sh [POINT|SCENARIO...]   (default: every case in the manifest)
set -euo pipefail
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec "$SCRIPT_DIR/test-s04a1.sh" --manifest "$SCRIPT_DIR/fixtures/s04a2b1-points.json" "$@"
