#!/bin/bash
# R02T: the full profile, from an installed release archive (first written for
# 0.1.0-preview.11). The archive is installed into a test root (`system install
# --root`), which pulls its runtime from ghcr.io as a user's install does, then:
#   runtime  the test root's manager.json names the lean runtime, the full
#            runtime and the catalog entry ubuntu-24.04 of the expected Mac
#            runtime (scripts/fixtures/r02t-runtime-macos.json)
#   full     a full VM from `--catalog ubuntu-24.04`: systemd running, the
#            fixture's kernel, Docker 29.8.2 answering, `koala cp` in and out, a file
#            kept across a stop and start, its runtime the full one; removed
#   lean     a lean job still runs
# With --control (an older archive) the full create must fail with
# IMAGE_INCOMPATIBLE, with an empty catalog.
# `koala cp` runs with a temporary home (CFFIXED_USER_HOME), so the user's
# own cli-transfers folder is never used. No keychain item is written.
#
#   test-r02t.sh ARCHIVE EXPECTED_VERSION [--control]
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
ARCHIVE="$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")"
EXPECTED="$2"
MODE="${3:-release}"
[[ "$MODE" == release || "$MODE" == --control ]] || { echo "usage: test-r02t.sh ARCHIVE VERSION [--control]" >&2; exit 2; }
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed (clamshell sleep would suspend the VMs)" >&2; exit 1
fi
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"; TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/r02t/evidence/$STAMP"
RUN="/tmp/koala-r02t-$TAG"           # short: worker socket paths live under the root
INSTALL="$RUN/root"
CLI_HOME="$RUN/home"                 # koala cp's records go here, not to the user's folder
USER_RECORDS="$HOME/Library/Application Support/Koala/cli-transfers"
mkdir -p "$EVIDENCE/cases" "$RUN/pkg" "$CLI_HOME"; chmod 700 "$EVIDENCE" "$RUN"
echo "evidence: $EVIDENCE"
echo "$EXPECTED" >"$EVIDENCE/expected-version.txt"
echo "$MODE" >"$EVIDENCE/mode.txt"
records() { if [[ -d "$USER_RECORDS" ]]; then (cd "$USER_RECORDS" && ls -la); else echo absent; fi; }
records >"$EVIDENCE/user-records-before.txt"
INSTALLED=""
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; "$KOALA" "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
ccase() {  # NAME -- ARGS...: koala cp with the temporary home
  local name="$1"; shift; shift
  set +e; CFFIXED_USER_HOME="$CLI_HOME" HOME="$CLI_HOME" "$KOALA" "$@" </dev/null \
    >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
ok() { [[ "$(cat "$EVIDENCE/cases/$1.exit")" == 0 ]]; }
cleanup() {
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" system uninstall --root "$INSTALL" --purge --yes --stop-vms >"$EVIDENCE/purge.txt" 2>&1 || true
  fi
  launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  pkill -f -- "$INSTALL/" >/dev/null 2>&1 || true
  pgrep -f -- "$INSTALL/" >"$EVIDENCE/processes-after.txt" || true
  rm -rf "$RUN"
  # A --root purge also removes the user's shared ~/.koala/run (R02L): put it back.
  mkdir -p "$HOME/.koala/run"; chmod 700 "$HOME/.koala" "$HOME/.koala/run"
  records >"$EVIDENCE/user-records-after.txt"
}
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT TERM
{ sw_vers; git -C "$ROOT" rev-parse HEAD; shasum -a 256 "$ARCHIVE"; pmset -g batt | head -2; } \
  >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"

tar -xzf "$ARCHIVE" -C "$RUN/pkg"
PREFIX="$(ls -d "$RUN"/pkg/koala-*)"
KOALA="$PREFIX/bin/koala"
kcase version -- --version
kcase install -- system install --root "$INSTALL" --json
INSTALLED=1
cp "$INSTALL/manager.json" "$EVIDENCE/manager.json" 2>/dev/null || echo '{}' >"$EVIDENCE/manager.json"

# --- full: a VM from the catalog.
kcase full-create -- create r02tfull --catalog ubuntu-24.04 --wait --timeout 900
if ok full-create; then
  kcase full-start -- start r02tfull --wait --timeout 900
  kcase full-systemd -- exec r02tfull -- systemctl is-system-running --wait
  kcase full-kernel -- exec r02tfull -- uname -r
  kcase full-docker -- exec r02tfull -- docker info --format '{{.ServerVersion}}'
  echo "r02t-$TOKEN" >"$RUN/marker.txt"
  ccase cp-in -- cp "$RUN/marker.txt" r02tfull:/root/marker.txt
  ccase cp-out -- cp r02tfull:/root/marker.txt "$RUN/marker-back.txt"
  if cmp -s "$RUN/marker.txt" "$RUN/marker-back.txt"; then echo same; else echo different; fi >"$EVIDENCE/cp-roundtrip.txt"
  kcase full-stop -- stop r02tfull --wait --timeout 300
  kcase full-start-again -- start r02tfull --wait --timeout 900
  kcase full-kept -- exec r02tfull -- cat /root/marker.txt
  kcase full-inspect -- inspect r02tfull --json
  kcase full-stop-again -- stop r02tfull --wait --timeout 300
  kcase full-rm -- rm r02tfull --wait --timeout 300
fi
echo "r02t-$TOKEN" >"$EVIDENCE/marker-expected.txt"

# --- lean: a job still runs.
kcase lean-job -- run --image docker.io/library/alpine:3 -- uname -m
# The job's VM is removed after its command ends; wait for that (2 minutes at most).
for _ in $(seq 1 40); do
  kcase list-after -- list --json
  grep -q '"items" *: *\[ *\]' "$EVIDENCE/cases/list-after.out" && break
  sleep 3
done
kcase purge -- system uninstall --root "$INSTALL" --purge --yes --stop-vms --json
INSTALLED=""

date +%s >"$EVIDENCE/ended-epoch.txt"
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_r02t.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
