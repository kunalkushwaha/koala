#!/bin/bash
# R02S: what 0.1.0-preview.10 adds, from a release archive's own `koala`
# (W16's listings). It needs no manager or VM. A temporary home keeps the
# user's template cache out of it, so only the built-in templates are listed.
#   policy     `policy templates` is a table; `policy templates openai` and
#              `github` are the details; an unknown name is refused
#   list       `template list` shows VM and policy templates, grouped
#   json       `policy templates --json` as before, `policy templates openai
#              --json` one object, `template list --json` with policyTemplates
# Run on an older archive, it is the control: those checks should fail there.
#
#   test-r02s.sh ARCHIVE EXPECTED_VERSION
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
ARCHIVE="$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")"
EXPECTED="$2"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-${TOKEN:0:8}"
EVIDENCE="$ROOT/.artifacts/r02s/evidence/$STAMP"
RUN="/tmp/koala-r02s-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/cases" "$RUN/pkg" "$RUN/home"; chmod 700 "$EVIDENCE" "$RUN"
trap 'rm -rf "$RUN"' EXIT
echo "evidence: $EVIDENCE"
echo "$EXPECTED" >"$EVIDENCE/expected-version.txt"
{ sw_vers; git -C "$ROOT" rev-parse HEAD; shasum -a 256 "$ARCHIVE"; } >"$EVIDENCE/toolchain.txt" 2>&1
tar -xzf "$ARCHIVE" -C "$RUN/pkg"
KOALA="$(ls -d "$RUN"/pkg/koala-*)/bin/koala"
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; CFFIXED_USER_HOME="$RUN/home" "$KOALA" "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
kcase version -- --version
kcase policy-templates -- policy templates
kcase policy-templates-openai -- policy templates openai
kcase policy-templates-github -- policy templates github
kcase policy-templates-unknown -- policy templates nope
kcase policy-templates-json -- policy templates --json
kcase policy-templates-openai-json -- policy templates openai --json
kcase template-list -- template list
kcase template-list-json -- template list --json
kcase help-policy-templates -- help policy templates
python3 "$SCRIPT_DIR/validate_r02s.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
