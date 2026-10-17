#!/bin/bash
# S04A2B1: refuse any binary that has a crash-test switch compiled in. Test
# builds made with -D KOALA_FAULT_POINTS (Swift) or -DKOALA_TRANSFER_FAULTS
# (the C transfer helper) carry the variable names they read; release builds
# never do. package-release.sh runs this on every shipped binary.
#   check-fault-free.sh BINARY...
set -euo pipefail
PATTERN='KOALA_FAULT_FILE|KOALA_FAULT_POINT|KOALA_TRANSFER_FAULT'
[[ $# -gt 0 ]] || { echo "usage: check-fault-free.sh BINARY..." >&2; exit 2; }
passed=0; failed=0
for binary in "$@"; do
  name="$(basename -- "$binary")"
  if [[ ! -f "$binary" ]]; then
    echo "FAIL $name: no such file ($binary)"; failed=$((failed + 1)); continue
  fi
  found="$(strings -a "$binary" | grep -E -o "$PATTERN" | sort -u | tr '\n' ' ' || true)"
  if [[ -n "$found" ]]; then
    echo "FAIL $name: built with crash-test switches (${found% })"; failed=$((failed + 1))
  else
    echo "PASS $name: no crash-test switch"; passed=$((passed + 1))
  fi
done
echo "RESULT: $([[ $failed -eq 0 ]] && echo PASS || echo FAIL) ($passed passed, $failed failed)"
[[ $failed -eq 0 ]]
