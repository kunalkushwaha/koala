#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/f11/evidence/$STAMP"
VALIDATORS="$EVIDENCE/validators"
BIN="$ROOT/.artifacts/f11/bin"
mkdir -p "$VALIDATORS" "$BIN"

python3 "$SCRIPT_DIR/validate_f01.py" --installed-tools > "$VALIDATORS/f01.txt"
python3 "$SCRIPT_DIR/validate_f02.py" \
  --artifacts "$ROOT/.artifacts/f02/runtime" \
  --evidence "$ROOT/.artifacts/f02/evidence" > "$VALIDATORS/f02.json"
python3 "$SCRIPT_DIR/validate_f03.py" --mode crash \
  --evidence "$ROOT/.artifacts/f03/evidence/crash-47c6fd50-44af-4bbb-84d2-e3e7830e77ef" \
  > "$VALIDATORS/f03-crash.json"
python3 "$SCRIPT_DIR/validate_f03.py" --mode session \
  --evidence "$ROOT/.artifacts/f03/evidence/session-470d8d5a-2b65-4d3b-9dbe-27f9515cd615" \
  > "$VALIDATORS/f03-session.json"
python3 "$SCRIPT_DIR/validate_f04.py" \
  "$ROOT/.artifacts/f04/evidence/20261002T041653Z/run-1/report.json" \
  "$ROOT/.artifacts/f04/evidence/20261002T041653Z/run-2/report.json" \
  "$ROOT/.artifacts/f04/evidence/20261002T041653Z/run-3/report.json" \
  > "$VALIDATORS/f04.json"
python3 "$SCRIPT_DIR/validate_f05.py" \
  "$ROOT/.artifacts/f05/evidence/vm-20261002T043351Z/report.json" \
  "$ROOT/.artifacts/f05/evidence/vm-20261002T043351Z/enospc-evidence.json" \
  > "$VALIDATORS/f05.json"
python3 "$SCRIPT_DIR/validate_f06.py" \
  "$ROOT/.artifacts/f06/evidence/20261002T051331Z" > "$VALIDATORS/f06.json"
python3 "$SCRIPT_DIR/validate_f07.py" \
  "$ROOT/.artifacts/f07/evidence/20261002T054142Z" > "$VALIDATORS/f07.json"
python3 "$SCRIPT_DIR/validate_f08.py" \
  "$ROOT/.artifacts/f08/evidence/20261002T074750Z" > "$VALIDATORS/f08.json"

xcrun swiftc -O "$ROOT/Experiments/F11/ProcessSampler.swift" \
  -module-cache-path "$ROOT/.artifacts/f11/clang-module-cache" \
  -o "$BIN/process-sampler"
TOPOLOGY="$EVIDENCE/final-topology.json"
DONE="$EVIDENCE/topology.done"
"$BIN/process-sampler" "$TOPOLOGY" "$DONE" &
SAMPLER_PID=$!
cleanup_sampler() {
  touch "$DONE"
  wait "$SAMPLER_PID" >/dev/null 2>&1 || true
}
trap cleanup_sampler EXIT INT TERM
set +e
"$SCRIPT_DIR/test-f09.sh" > "$EVIDENCE/f09-run.stdout" 2> "$EVIDENCE/f09-run.stderr"
F09_STATUS=$?
touch "$DONE"
wait "$SAMPLER_PID"
SAMPLER_STATUS=$?
trap - EXIT INT TERM
set -e
if [ "$F09_STATUS" -ne 0 ] || [ "$SAMPLER_STATUS" -ne 0 ]; then
  echo "F09 topology run or sampler failed" >&2
  exit 1
fi
F09_EVIDENCE="$(tail -n 1 "$EVIDENCE/f09-run.stdout")"
python3 "$SCRIPT_DIR/validate_f09.py" "$F09_EVIDENCE" > "$VALIDATORS/f09.json"

"$SCRIPT_DIR/test-f10.sh" > "$EVIDENCE/f10-run.stdout" 2> "$EVIDENCE/f10-run.stderr"
F10_EVIDENCE="$(tail -n 1 "$EVIDENCE/f10-run.stdout")"
cp "$F10_EVIDENCE/report.json" "$VALIDATORS/f10.json"

python3 "$SCRIPT_DIR/collect-f11.py" --evidence "$EVIDENCE" \
  --topology "$TOPOLOGY" --f09 "$F09_EVIDENCE" --f10 "$F10_EVIDENCE" \
  > "$EVIDENCE/collector.stdout"
python3 "$SCRIPT_DIR/validate_f11.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"

find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 \
  | sort -z | xargs -0 shasum -a 256 > "$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
