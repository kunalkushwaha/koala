#!/bin/bash
# C02B: runs the whole suite in parallel RUNS times in TREE (already built
# with --build-tests) and reports, per run, whether the transfer stream or
# attach test reached its one-minute time limit: the hang C02B records.
# Other failures are listed, not counted as hangs.
#   scripts/test-c02b-suite.sh TREE OUT [RUNS]
set -uo pipefail
TREE="$1"; OUT="$2"; RUNS="${3:-10}"
STREAMS='transferStreamsCarryRawFramesBothWays|attachCarriesBinaryBytesAndTheResult'
mkdir -p "$OUT"
cd "$TREE" || exit 1

clean=0; hung=0
for run in $(seq "$RUNS"); do
  log="$OUT/suite-$run.txt"
  swift test --skip-build --parallel >"$log" 2>&1
  status=$?
  total=$(grep -oE 'Test run with [0-9]+ tests' "$log" | tail -1)
  # A stream test that failed after 55 s or more reached its one-minute limit.
  limited=$(grep -E "^✘ Test ($STREAMS)\(\) failed after [0-9.]+ seconds" "$log" \
    | awk '{ for (i = 1; i <= NF; i++) if ($i == "after" && $(i + 1) >= 55) print $3 }' | sort -u | tr '\n' ' ')
  others=$(grep -E '^✘ Test [a-zA-Z]+\(\) failed' "$log" | grep -vE "$STREAMS" | grep -oE 'Test [a-zA-Z]+' | sort -u | tr '\n' ' ')
  if [ -n "$limited" ]; then
    hung=$((hung + 1)); echo "HANG run $run: ${limited}reached its time limit ($total; exit $status)${others:+; also failed: $others}"
  else
    clean=$((clean + 1)); echo "PASS run $run: no stream test reached its limit ($total; exit $status)${others:+; failed: $others}"
  fi
done
echo "RESULT: $RUNS runs: $clean without a stream hang, $hung with one"
