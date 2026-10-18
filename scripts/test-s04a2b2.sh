#!/bin/bash
# S04A2B2: the host transfer helper killed at its own points during a real
# `koala cp` (push and pull), and the CLI itself killed mid-copy, offline
# against the local registry fixture, with the S04A1 harness. See
# docs/tasks/S04A2B2.md.
#   test-s04a2b2.sh [POINT|SCENARIO...]   (default: every case in the manifest)
set -euo pipefail
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec "$SCRIPT_DIR/test-s04a1.sh" --manifest "$SCRIPT_DIR/fixtures/s04a2b2-points.json" "$@"
