#!/bin/bash
# S02A2: a real, installed manager answers deeply nested JSON with 400 and stays
# up (F1, F2). Packages this tree, installs it into a temporary root with the
# published lean runtime, sends the requests over the manager's socket, then
# purges the temporary root (a non-default root: the keychain is untouched).
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"
E="$ROOT/.artifacts/s02a2/evidence/$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
mkdir -p "$E/cases"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
INSTALL_ROOT="/tmp/koala-s02a2-${TOKEN:0:8}"
OUT="$ROOT/.artifacts/s02a2/package-${TOKEN:0:8}"
VERSION="0.1.0-s02a2"
REFERENCE="$(python3 -c "import json;print(json.load(open('.artifacts/release/0.1.0-preview.1/publish.json'))['reference'])")"
SOCKET="$(getconf DARWIN_USER_TEMP_DIR)koala/manager.sock"
echo "evidence: $E"

[[ ! -e "$HOME/Library/LaunchAgents/dev.koala.manager.plist" ]] || { echo "a Koala manager is installed; refusing" >&2; exit 2; }
KOALA=""
cleanup() {
  if [[ -n "$KOALA" ]]; then
    "$KOALA" system uninstall --root "$INSTALL_ROOT" --purge --yes --stop-vms >"$E/cleanup.txt" 2>&1 || true
  fi
  rm -rf "$INSTALL_ROOT"
}
trap cleanup EXIT

{ sw_vers; swift --version 2>&1; git rev-parse HEAD; git status --short; } >"$E/toolchain.txt" 2>&1
bash scripts/package-release.sh --version "$VERSION" --runtime-reference "$REFERENCE" \
  --trust packaging/trust/koala-release-1.json --release-repo kunalkushwaha/koala-releases \
  --tap kunalkushwaha/koala --output "$OUT" >"$E/package.txt" 2>&1
mkdir -p "$INSTALL_ROOT/payload"
tar -xzf "$OUT/koala-$VERSION-darwin-arm64.tar.gz" -C "$INSTALL_ROOT/payload"
KOALA="$INSTALL_ROOT/payload/koala-$VERSION/bin/koala"

step() {  # NAME ARGS...: koala with output kept
  local name="$1"; shift
  set +e; "$KOALA" "$@" </dev/null >"$E/cases/$name.out" 2>"$E/cases/$name.err"; echo $? >"$E/cases/$name.exit"; set -e
}
manager_pid() { launchctl print "gui/$(id -u)/dev.koala.manager" 2>/dev/null | awk '/^\tpid = /{print $3}'; }
request() {  # NAME METHOD PATH BODY-FILE
  set +e
  curl --silent --show-error --max-time 30 --unix-socket "$SOCKET" -X "$2" \
    -H 'Content-Type: application/json' --data-binary "@$4" \
    --output "$E/cases/$1.json" --write-out '%{http_code}' "http://localhost$3" >"$E/cases/$1.status" 2>"$E/cases/$1.err"
  echo $? >"$E/cases/$1.exit"
  set -e
}

step install --json system install --root "$INSTALL_ROOT/root"
step info-before --json system info
manager_pid >"$E/pid-before.txt"

python3 - "$E" <<'EOF'
import sys
e = sys.argv[1]
deep = 4096
open(f"{e}/vm-deep.json", "w").write('{"name":"deep","image":' + "[" * deep + "]" * deep + "}")
open(f"{e}/vm-deep-objects.json", "w").write('{"name":"deep","spec":' + '{"a":' * deep + "1" + "}" * deep + "}")
open(f"{e}/credential-deep.json", "w").write('{"registry":"r.example","username":' + "[" * deep + "]" * deep + "}")
open(f"{e}/vm-shallow.json", "w").write('{"name":"x","image":' + "[" * 70 + "]" * 70 + "}")
EOF
request vm-deep POST /v1/vms "$E/vm-deep.json"
request vm-deep-objects POST /v1/vms "$E/vm-deep-objects.json"
request credential-deep POST /v1/registry-logins "$E/credential-deep.json"
request vm-depth-70 POST /v1/vms "$E/vm-shallow.json"
sleep 1
manager_pid >"$E/pid-after.txt"
step info-after --json system info
step list-after --json list

step uninstall --json system uninstall --root "$INSTALL_ROOT/root" --purge --yes --stop-vms
KOALA=""
pgrep -u "$(id -u)" -f 'koala-manager' >"$E/managers-final.txt" || true
python3 scripts/validate_s02a2.py "$E" | tee "$E/validator.txt"
