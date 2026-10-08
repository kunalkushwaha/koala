#!/bin/bash
# R02G: upgrade a temporary root from one release archive to the next.
#   test-r02g.sh OLD_ARCHIVE NEW_ARCHIVE
# Installs OLD with `system install --root`, creates a volume, installs NEW
# over it, then checks the version, the volume and the new manager against a
# deeply nested body (S02A2). Purges the temporary root at the end (a
# non-default root: the keychain is untouched).
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
OLD_ARCHIVE="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
NEW_ARCHIVE="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
cd "$ROOT"
E="$ROOT/.artifacts/r02g/evidence/$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
mkdir -p "$E/cases"
T="/tmp/koala-r02g-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-8)"
SOCKET="$(getconf DARWIN_USER_TEMP_DIR)koala/manager.sock"
echo "evidence: $E"

[[ ! -e "$HOME/Library/LaunchAgents/dev.koala.manager.plist" ]] || { echo "a Koala manager is installed; refusing" >&2; exit 2; }
KOALA=""
cleanup() {
  if [[ -n "$KOALA" ]]; then
    "$KOALA" system uninstall --root "$T/root" --purge --yes --stop-vms >"$E/cleanup.txt" 2>&1 || true
  fi
  rm -rf "$T"
}
trap cleanup EXIT

{ sw_vers; git rev-parse HEAD; shasum -a 256 "$OLD_ARCHIVE" "$NEW_ARCHIVE"; } >"$E/toolchain.txt" 2>&1
mkdir -p "$T/old" "$T/new"
tar -xzf "$OLD_ARCHIVE" -C "$T/old"
tar -xzf "$NEW_ARCHIVE" -C "$T/new"
OLD="$(ls -d "$T"/old/koala-*/bin/koala)"
NEW="$(ls -d "$T"/new/koala-*/bin/koala)"

step() {  # NAME KOALA ARGS...
  local name="$1" koala="$2"; shift 2
  set +e; "$koala" "$@" </dev/null >"$E/cases/$name.out" 2>"$E/cases/$name.err"; echo $? >"$E/cases/$name.exit"; set -e
}
manager_pid() { launchctl print "gui/$(id -u)/dev.koala.manager" 2>/dev/null | awk '/^\tpid = /{print $3}'; }

KOALA="$OLD"
step old-version "$OLD" --version
step old-install "$OLD" --json system install --root "$T/root"
step old-volume "$OLD" --json volume create r02g-keep --size 128MiB
step old-volumes "$OLD" --json volume list
manager_pid >"$E/pid-old.txt"

KOALA="$NEW"
step new-version "$NEW" --version
step new-install "$NEW" --json system install --root "$T/root"
step new-info "$NEW" --json system info
step new-volumes "$NEW" --json volume list
manager_pid >"$E/pid-new.txt"
python3 -c 'import sys; open(sys.argv[1], "w").write("{\"name\":\"deep\",\"image\":" + "[" * 4096 + "]" * 4096 + "}")' "$E/deep.json"
set +e
curl --silent --show-error --max-time 30 --unix-socket "$SOCKET" -X POST -H 'Content-Type: application/json' \
  --data-binary "@$E/deep.json" --output "$E/cases/deep.json" --write-out '%{http_code}' \
  http://localhost/v1/vms >"$E/cases/deep.status" 2>"$E/cases/deep.err"
echo $? >"$E/cases/deep.exit"
set -e
sleep 1
manager_pid >"$E/pid-after.txt"
step new-volume-rm "$NEW" --json volume rm r02g-keep
step uninstall "$NEW" --json system uninstall --root "$T/root" --purge --yes --stop-vms
KOALA=""
pgrep -u "$(id -u)" -f 'koala-manager' >"$E/managers-final.txt" || true
python3 scripts/validate_r02g.py "$E" | tee "$E/validator.txt"
