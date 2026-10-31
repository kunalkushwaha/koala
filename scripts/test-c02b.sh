#!/bin/bash
# C02B: runs the two WebSocket stream tests (the transfer stream and attach)
# RUNS times in TREE, one `swift test` each, with every CPU kept busy. A run
# that hasn't ended after LIMIT seconds is a hang: its process group is
# killed and the run counted. Both tests normally take well under a second.
#   scripts/test-c02b.sh TREE OUT [RUNS]     C02B_LIMIT=20 by default
set -uo pipefail
TREE="$1"; OUT="$2"; RUNS="${3:-100}"; LIMIT="${C02B_LIMIT:-20}"
FILTER='transferStreamsCarryRawFramesBothWays|attachCarriesBinaryBytesAndTheResult'
mkdir -p "$OUT"
cd "$TREE" || exit 1
swift build --build-tests >"$OUT/build.txt" 2>&1 || { echo "FAIL the tree builds"; tail -20 "$OUT/build.txt"; exit 1; }

set -m  # each background job gets its own process group
LOAD=()
for _ in $(seq "$(sysctl -n hw.ncpu)"); do yes >/dev/null & LOAD+=($!); done
trap 'kill "${LOAD[@]}" 2>/dev/null' EXIT

passed=0; hung=0; failed=0
for run in $(seq "$RUNS"); do
  log="$OUT/run-$run.txt"
  swift test --skip-build --filter "$FILTER" >"$log" 2>&1 &
  job=$!
  waited=0
  while kill -0 "$job" 2>/dev/null && [ "$waited" -lt $((LIMIT * 10)) ]; do sleep 0.1; waited=$((waited + 1)); done
  if kill -0 "$job" 2>/dev/null; then
    kill -9 -- "-$job" 2>/dev/null; wait "$job" 2>/dev/null
    hung=$((hung + 1)); echo "HANG run $run: not ended after ${LIMIT}s ($(grep -o 'Test [a-zA-Z]*() started' "$log" | tail -1))"
  elif wait "$job" && grep -q "Test run with 2 tests" "$log"; then
    passed=$((passed + 1)); echo "PASS run $run"
  else
    failed=$((failed + 1)); echo "FAIL run $run: $(grep -m1 -E '✘|error' "$log")"
  fi
done
echo "RESULT: $RUNS runs: $passed passed, $hung hung, $failed failed otherwise"
