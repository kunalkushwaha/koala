#!/bin/bash
# C13: run a built `koala` with each help form and usage error, and keep
# stdout, stderr and the exit status. No manager is needed.
#   test-c13.sh [KOALA]   (default: .build/debug/koala)
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"
K="${1:-.build/debug/koala}"
E="$ROOT/.artifacts/c13/evidence/$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
mkdir -p "$E/cases"
{ git rev-parse HEAD; git status --short; "$K" --version; } >"$E/toolchain.txt" 2>&1
echo "evidence: $E"
n=0
while IFS= read -r line; do
  n=$((n + 1)); f="$E/cases/$(printf %02d "$n")"
  printf '%s\n' "$line" >"$f.cmd"
  # Word-split on purpose: each line is a list of plain arguments.
  # shellcheck disable=SC2086
  set +e; "$K" $line </dev/null >"$f.out" 2>"$f.err"; echo $? >"$f.exit"; set -e
done <<'EOF'

--help
-h
help
help volume create
volume --help
create --help
run --help
exec --help
cp --help
system install --help
foo
volume
volume nope
help nope
volume create data
list extra
start
run --image x
--bogus
ps --help
images --help
volume ls --help
EOF
python3 scripts/validate_c13.py "$E" | tee "$E/validator.txt"
