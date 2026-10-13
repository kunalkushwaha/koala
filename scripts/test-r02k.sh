#!/bin/bash
# R02K: run a release archive as on a fresh Mac (homebrew-koala#3). The
# binaries run under sandbox-exec, unable to read this checkout, so the build
# products a SwiftPM resource accessor falls back to don't exist, as on
# another Mac. The same profile keeps them away from the installed Koala:
# no launchctl, no ~/Library/LaunchAgents, no writes to the default root.
#   test-r02k.sh ARCHIVE [--expect-crash]
# Cases: the self-contained gate; `koala system install --root T/root` (the
# pull and the runtime import, then the plist write the sandbox denies); the
# installed koala-manager started directly with a private socket, then
# `koala list`. --expect-crash is the control: preview.4 must reproduce #3.
set -euo pipefail
umask 077
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"
ARCHIVE="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
MODE=fixed; [[ "${2:-}" == "--expect-crash" ]] && MODE=control
E="$ROOT/.artifacts/r02k/evidence/$(date -u +%Y%m%dT%H%M%SZ)-$MODE-$(uuidgen | tr '[:upper:]' '[:lower:]')"
mkdir -p "$E"
T="$(cd "$(mktemp -d /tmp/koala-r02k.XXXXXX)" && pwd -P)"  # short: sockets must fit sun_path
HOME_REAL="$(cd ~ && pwd -P)"
PLIST="$HOME_REAL/Library/LaunchAgents/dev.koala.manager.plist"
DEFAULT_ROOT="$HOME_REAL/Library/Application Support/Koala"
JOB="gui/$(id -u)/dev.koala.manager"
MANAGER_PID=""
cleanup() {
  [[ -n "$MANAGER_PID" ]] && kill -KILL "$MANAGER_PID" 2>/dev/null || true
  pgrep -f -- "$T/" >/dev/null 2>&1 && pkill -KILL -f -- "$T/" || true
  rm -rf "$T"
}
trap cleanup EXIT

installation() {  # the user's Koala, read from outside the sandbox
  { [[ -f "$PLIST" ]] && shasum -a 256 "$PLIST" | cut -d' ' -f1 || echo absent
    launchctl print "$JOB" 2>/dev/null | grep -E '^\s*(state|program) = ' | sed 's/^[[:space:]]*//' || echo not-loaded
  } >"$E/installation-$1.txt"
}
installation before
touch "$T/marker"

cat >"$T/fresh.sb" <<EOF
(version 1)
(allow default)
(deny file-read* (subpath "$ROOT"))
(deny file-read* file-write* (subpath "$HOME_REAL/Library/LaunchAgents"))
(deny file-write* (subpath "$DEFAULT_ROOT"))
(deny process-exec (literal "/bin/launchctl"))
EOF
cp "$T/fresh.sb" "$E/fresh.sb"
fresh() { sandbox-exec -f "$T/fresh.sb" "$@"; }
tar -xzf "$ARCHIVE" -C "$T"
PREFIX="$(ls -d "$T"/koala-*/)"; PREFIX="${PREFIX%/}"
VERSION="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$PREFIX/share/koala/install.json")"
echo "$VERSION" >"$E/version.txt"
set +e  # from here every case records its exit status

# The simulation holds: the checkout and launchctl are out of reach.
fresh /bin/ls "$ROOT/.artifacts" >"$E/probe-checkout.out" 2>&1; echo $? >"$E/probe-checkout.exit"
fresh /bin/launchctl print "$JOB" >"$E/probe-launchctl.out" 2>&1; echo $? >"$E/probe-launchctl.exit"
fresh /bin/cat "$PLIST" >/dev/null 2>"$E/probe-plist.out"; echo $? >"$E/probe-plist.exit"

# Case gate.
python3 "$ROOT/scripts/release_payload.py" self-contained "$PREFIX" >"$E/gate.out" 2>&1; echo $? >"$E/gate.exit"

# Case CLI: the command from the issue, in a temporary root.
echo "koala system install --root T/root" >"$E/install.cmd"
fresh "$PREFIX/bin/koala" system install --root "$T/root" >"$E/install.out" 2>"$E/install.err"
echo $? >"$E/install.exit"
DB="$T/root/state/state.sqlite3"
[[ -f "$DB" ]] && sqlite3 "$DB" 'PRAGMA user_version;' >"$E/state-user-version.txt" 2>&1
[[ -f "$T/root/manager.json" ]] && cp "$T/root/manager.json" "$E/manager.json"

# Case manager: the installed manager, directly, with a private socket and
# runtime root. The control has no manager.json (its import crashed), so it
# gets the trust keys from install.json and no runtimes.
MANAGER="$T/root/versions/$VERSION/koala-manager"
python3 - "$T" "$PREFIX/share/koala/install.json" <<'PY' >"$E/manager-config.txt" 2>&1
import json, os, sys
t, install = sys.argv[1:3]
path = os.path.join(t, "root", "manager.json")
if os.path.exists(path):
    config = json.load(open(path))
else:
    root = os.path.join(t, "root")
    config = {"schemaVersion": 1, "stateRoot": f"{root}/state", "storageRoot": f"{root}/storage",
              "artifactRoot": f"{root}/artifacts", "scratchRoot": f"{root}/scratch",
              "workerCodeIdentifier": "dev.koala.manager",
              "imageExtractor": f"{root}/versions/x/KoalaImageExtractor.app/Contents/MacOS/koala-image-extractor",
              "runtimeTrustKeys": json.load(open(install))["trust"], "defaultRuntimeDigests": {},
              "catalogDigests": {}, "runtimeDigestsByFamily": {}}
    for key in ("stateRoot", "storageRoot", "artifactRoot", "scratchRoot"):
        os.makedirs(config[key], mode=0o700, exist_ok=True)
config["socket"] = os.path.join(t, "m.sock")
config["runtimeRoot"] = os.path.join(t, "run")
os.makedirs(config["runtimeRoot"], mode=0o700, exist_ok=True)
json.dump(config, open(os.path.join(t, "manager-test.json"), "w"))
print("from manager.json" if os.path.exists(path) else "from install.json")
PY
if [[ -x "$MANAGER" ]]; then
  # sandbox-exec execs the manager, so $! is the manager itself.
  sandbox-exec -f "$T/fresh.sb" "$MANAGER" --config "$T/manager-test.json" >"$E/manager.out" 2>"$E/manager.err" &
  MANAGER_PID=$!
  for _ in $(seq 1 120); do
    [[ -S "$T/m.sock" ]] && break
    kill -0 "$MANAGER_PID" 2>/dev/null || break
    sleep 0.25
  done
  if [[ -S "$T/m.sock" ]]; then
    fresh "$PREFIX/bin/koala" --socket "$T/m.sock" list --json >"$E/list.out" 2>"$E/list.err"; echo $? >"$E/list.exit"
    kill -TERM "$MANAGER_PID" 2>/dev/null
  fi
  for _ in $(seq 1 120); do kill -0 "$MANAGER_PID" 2>/dev/null || break; sleep 0.25; done
  kill -0 "$MANAGER_PID" 2>/dev/null && { echo still-running >"$E/manager.exit"; kill -KILL "$MANAGER_PID"; }
  wait "$MANAGER_PID" 2>/dev/null; STATUS=$?
  [[ -f "$E/manager.exit" ]] || echo "$STATUS" >"$E/manager.exit"
  MANAGER_PID=""
  [[ -f "$DB" ]] && sqlite3 "$DB" 'PRAGMA user_version;' >"$E/state-user-version-after-manager.txt" 2>&1
else
  echo "no installed manager" >"$E/manager.exit"
fi
set -e

installation after
find "$DEFAULT_ROOT" -newer "$T/marker" -print 2>/dev/null | head -20 >"$E/default-root-changed.txt" || true
pgrep -fl -- "$T/" >"$E/leftover-processes.txt" 2>/dev/null || true
python3 "$ROOT/scripts/validate_r02k.py" "$E" "$MODE" | tee "$E/validation.txt"
echo "evidence: $E"
grep -q '^RESULT: PASS' "$E/validation.txt"
