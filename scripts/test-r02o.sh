#!/bin/bash
# R02O: what 0.1.0-preview.7 adds, from an installed release archive. The
# archive is installed into a test root (`system install --root`), the way a
# user installs it, then:
#   templates  `policy templates` lists the six built-in templates
#   stop       a lean Alpine service whose command traps SIGTERM gets it on
#              `koala stop`, finishes its 2 s cleanup and exits; its markers
#              are read after a restart (W13)
#   network    a python:3-alpine VM sends ten bursts of UDP datagrams (eight
#              per flow, as QUIC opens), then opens 30 TCP connections at
#              once; before and after (S01D)
# Run on an older archive, it is the control: the stop and network checks
# should fail there.
#
#   test-r02o.sh ARCHIVE EXPECTED_VERSION
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
ARCHIVE="$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")"
EXPECTED="$2"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed (clamshell sleep would suspend the VMs' network)" >&2; exit 1
fi
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"; TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/r02o/evidence/$STAMP"
RUN="/tmp/koala-r02o-$TAG"           # short: worker socket paths live under the root
INSTALL="$RUN/root"
mkdir -p "$EVIDENCE/cases" "$RUN/pkg"; chmod 700 "$EVIDENCE" "$RUN"
echo "evidence: $EVIDENCE"
echo "$EXPECTED" >"$EVIDENCE/expected-version.txt"
INSTALLED=""
K() { "$KOALA" "$@"; }
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; K "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
cleanup() {
  if [[ -n "$INSTALLED" ]]; then
    K system uninstall --root "$INSTALL" --purge --yes --stop-vms >"$EVIDENCE/purge.txt" 2>&1 || true
  fi
  launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  pkill -f -- "$INSTALL/" >/dev/null 2>&1 || true
  pgrep -f -- "$INSTALL/" >"$EVIDENCE/processes-after.txt" || true
  rm -rf "$RUN"
  # A --root purge also removes the user's shared ~/.koala/run (R02L): put it back.
  mkdir -p "$HOME/.koala/run"; chmod 700 "$HOME/.koala" "$HOME/.koala/run"
}
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT TERM
{ sw_vers; git -C "$ROOT" rev-parse HEAD; shasum -a 256 "$ARCHIVE"; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"

tar -xzf "$ARCHIVE" -C "$RUN/pkg"
KOALA="$(ls -d "$RUN"/pkg/koala-*)/bin/koala"
kcase version -- --version
kcase install -- system install --root "$INSTALL" --json
INSTALLED=1
kcase policy-templates -- policy templates --json

# --- stop: SIGTERM reaches the VM's command, which finishes its cleanup.
now() { python3 -c 'import time; print(f"{time.time():.2f}")'; }
TRAPPER='echo started >> /data/marks; sync; trap "echo term >> /data/marks; sleep 2; echo clean >> /data/marks; sync; exit 0" TERM; while true; do sleep 1 & wait $!; done'
kcase volume -- volume create r02o-marks --size 128MiB --wait
kcase create-trapper -- create trapper --image docker.io/library/alpine:3 --mode service --volume r02o-marks:/data \
  --wait --timeout 900 -- /bin/sh -c "$TRAPPER"
kcase start-trapper -- start trapper --wait --timeout 900
sleep 3
T0="$(now)"; kcase stop-trapper -- stop trapper --wait --timeout 120; T1="$(now)"
python3 -c "import sys; print(f'{float(sys.argv[2]) - float(sys.argv[1]):.2f}')" "$T0" "$T1" >"$EVIDENCE/cases/stop-trapper.seconds"
kcase inspect-trapper -- inspect trapper --json
kcase restart-trapper -- start trapper --wait --timeout 300
sleep 2
kcase marks -- exec trapper -- /bin/cat /data/marks
kcase stop-trapper-2 -- stop trapper --wait --timeout 120
kcase rm-trapper -- rm trapper --wait --timeout 120

# --- network: UDP bursts, then 30 TCP connections at once.
BURST='
import socket, sys, collections, concurrent.futures as cf, time
def connects(n):
    def one(_):
        s = socket.socket(); s.settimeout(8)
        try: s.connect(("1.1.1.1", 443)); return "ok", s
        except Exception as e: return type(e).__name__, None
    with cf.ThreadPoolExecutor(n) as ex: res = list(ex.map(one, range(n)))
    for _, s in res:
        if s: s.close()
    return dict(collections.Counter(r for r, _ in res))
print("before", connects(30), flush=True)
for flow in range(10):  # ten flows, eight datagrams each, back to back
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    for i in range(8): u.sendto(bytes([flow, i]) * 600, ("1.1.1.1", 443))
    u.close()
time.sleep(2)
print("after", connects(30), flush=True)
'
kcase create-net -- create net --image docker.io/library/python:3-alpine --mode service --wait --timeout 900 -- sleep 3600
kcase start-net -- start net --wait --timeout 900
kcase burst -- exec net -- python3 -c "$BURST"
kcase stop-net -- stop net --wait --timeout 120
kcase rm-net -- rm net --wait --timeout 120
kcase volume-rm -- volume rm r02o-marks
kcase purge -- system uninstall --root "$INSTALL" --purge --yes --stop-vms --json
INSTALLED=""

date +%s >"$EVIDENCE/ended-epoch.txt"
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_r02o.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
