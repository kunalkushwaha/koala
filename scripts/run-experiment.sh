#!/bin/bash
set -uo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
EXPERIMENT_ROOT="${KOALA_EXPERIMENT_ROOT:-$ROOT/.artifacts/experiments}"

if [ "$#" -lt 2 ]; then
  echo "Usage: run-experiment.sh EXPERIMENT_ID COMMAND [ARG ...]" >&2
  exit 64
fi

EXPERIMENT_ID="$1"
shift
case "$EXPERIMENT_ID" in
  *[!A-Za-z0-9._-]*|'')
    echo "Experiment ID must contain only letters, digits, dot, underscore, or hyphen" >&2
    exit 64
    ;;
esac

mkdir -p "$EXPERIMENT_ROOT"
RUN_DIR="$(mktemp -d "$EXPERIMENT_ROOT/$EXPERIMENT_ID.XXXXXXXX")" || exit 1
SCRATCH_DIR="$RUN_DIR/scratch"
mkdir -p "$SCRATCH_DIR"

cleanup_scratch() {
  case "$SCRATCH_DIR" in
    "$RUN_DIR"/scratch) rm -rf -- "$SCRATCH_DIR" ;;
    *) echo "Refusing unsafe scratch cleanup: $SCRATCH_DIR" >&2; return 1 ;;
  esac
}
trap cleanup_scratch EXIT

printf '%q ' "$@" > "$RUN_DIR/command.txt"
printf '\n' >> "$RUN_DIR/command.txt"
{
  uname -a
  sw_vers
  xcodebuild -version
  xcrun swift --version
  go version
} > "$RUN_DIR/environment.txt" 2>&1

STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
KOALA_EXPERIMENT_SCRATCH="$SCRATCH_DIR" "$@" > "$RUN_DIR/stdout.log" 2> "$RUN_DIR/stderr.log"
STATUS=$?
FINISHED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

cat > "$RUN_DIR/result.json" <<EOF
{
  "schemaVersion": 1,
  "experimentId": "$EXPERIMENT_ID",
  "startedAt": "$STARTED_AT",
  "finishedAt": "$FINISHED_AT",
  "exitStatus": $STATUS
}
EOF

echo "$RUN_DIR"
exit "$STATUS"
