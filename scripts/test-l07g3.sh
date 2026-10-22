#!/bin/bash
# L07G3: crash recovery at each checkpoint on Linux (L07 AC2). The shared
# whole-manager harness (linux_system_harness.sh) with a fault-built
# koala-manager (-DKOALA_FAULT_POINTS, in its own build path) as the
# payload's manager; the worker is the same binary. A systemd drop-in gives
# the service KOALA_FAULT_FILE. Then, as the user, scripts/l07g3_driver.py
# runs each case of scripts/fixtures/l07g3-points.json with the real CLI.
# Prints one PASS or FAIL line per check and a RESULT line.
#
#   test-l07g3.sh [RELEASE [RUNTIME_BUILD]]
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init l07g3 "${1:-}" "${2:-}"

# The fault build, in its own path (the regular build is never a fault one).
docker run --rm -v "$ROOT":/src -v koala-linux-build:/build "$IMAGE" bash -c '
  apt-get update -qq >/dev/null && apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1
  git config --global --add safe.directory "*"  # the volume'"'"'s checkouts may belong to the test user
  cd /src && swift build --build-path /build/fault -Xswiftc -DKOALA_FAULT_POINTS --product koala-manager 2>&1 | tail -3' \
  >"$OUT/fault-build.log" 2>&1
grep -q "Build of product .koala-manager. complete\|Build complete" "$OUT/fault-build.log" \
  || { echo "FAIL the fault build (see $OUT/fault-build.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }

lsh_start
lsh_setup /build/fault/debug/koala-manager

# Install, pin the registry, give the service its fault file, and run the
# cases (as the user; the CLI finds the manager through XDG_RUNTIME_DIR).
lsh_user '
  set -e
  PIN=$(cat pin)
  payload/bin/koala system install --registry-leaf-sha256 $PIN
  CONFIG=$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
  mkdir -p -m 700 ~/fault ~/.config/systemd/user/koala-manager.service.d
  printf "[Service]\nEnvironment=KOALA_FAULT_FILE=%s/fault/fault.json\n" "$HOME" > ~/.config/systemd/user/koala-manager.service.d/fault.conf
  systemctl --user daemon-reload
  systemctl --user restart koala-manager.service
  for i in $(seq 100); do [ -S $XDG_RUNTIME_DIR/koala/manager.sock ] && break; sleep 0.2; done
' >"$OUT/install.log" 2>&1 || { echo "FAIL install (see $OUT/install.log)"; tail -5 "$OUT/install.log"; echo "RESULT 0 passed, 1 failed"; exit 1; }
docker exec -u koala-test -e XDG_RUNTIME_DIR=/run/user/1001 -e L07G3_ONLY="${L07G3_ONLY:-}" -w /home/koala-test "$NAME" \
  python3 -I /src/scripts/l07g3_driver.py /src/scripts/fixtures/l07g3-points.json /home/koala-test/l07g3 \
  2>&1 | tee "$OUT/driver.log"
docker exec "$NAME" bash -c 'cat /home/koala-test/l07g3/cases.jsonl' >"$OUT/cases.jsonl" 2>/dev/null
docker exec "$NAME" bash -c 'cat /home/koala-test/l07g3/checks.jsonl' >"$OUT/checks.jsonl" 2>/dev/null
lsh_collect

python3 -I "$ROOT/scripts/validate_l07g3.py" "$ROOT/scripts/fixtures/l07g3-points.json" "$OUT/checks.jsonl" \
  | tee "$OUT/validation.txt"
grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation.txt"
