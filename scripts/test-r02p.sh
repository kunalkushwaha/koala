#!/bin/bash
# R02P: what 0.1.0-preview.8 adds, from an installed release archive. The
# archive is installed into a test root (`system install --root`), the way a
# user installs it, then:
#   help      `koala help policy create` gives Mistral for --origin, not Groq,
#             and the openai template's description no longer names Groq (D08)
#   notice    the archive's NOTICE names gvisor-tap-vsock v0.9.0 and the new
#             gVisor (S01F)
#   connects  a python:3-alpine VM sends ten bursts of UDP datagrams (as QUIC
#             opens), then opens 30, 64 and 128 TCP connections at once to
#             1.1.1.1:443; all must succeed (S01G: beyond 32 setups they wait)
# Run on an older archive, it is the control: those checks should fail there.
#
#   test-r02p.sh ARCHIVE EXPECTED_VERSION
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
EVIDENCE="$ROOT/.artifacts/r02p/evidence/$STAMP"
RUN="/tmp/koala-r02p-$TAG"           # short: worker socket paths live under the root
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
PREFIX="$(ls -d "$RUN"/pkg/koala-*)"
KOALA="$PREFIX/bin/koala"
cp "$PREFIX/NOTICE" "$EVIDENCE/NOTICE"
kcase version -- --version
kcase help-policy-create -- help policy create
kcase install -- system install --root "$INSTALL" --json
INSTALLED=1
kcase policy-templates -- policy templates
kcase policy-templates-json -- policy templates --json

# --- connects: UDP bursts, then 30, 64 and 128 TCP connections at once.
CONNECTS='
import socket, collections, concurrent.futures as cf, time, json
def connects(n):
    def one(_):
        s = socket.socket(); s.settimeout(30); t0 = time.monotonic()
        try: s.connect(("1.1.1.1", 443)); return "ok", time.monotonic() - t0, s
        except Exception as e: return type(e).__name__, time.monotonic() - t0, None
    with cf.ThreadPoolExecutor(n) as ex: res = list(ex.map(one, range(n)))
    for _, _, s in res:
        if s: s.close()
    ok = [t for r, t, _ in res if r == "ok"]
    return {"n": n, "results": dict(collections.Counter(r for r, _, _ in res)),
            "slowest": round(max(ok), 3) if ok else None}
for flow in range(10):  # ten flows, eight datagrams each, back to back
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    for i in range(8): u.sendto(bytes([flow, i]) * 600, ("1.1.1.1", 443))
    u.close()
time.sleep(2)
for n in (30, 64, 128):
    print(json.dumps(connects(n)), flush=True); time.sleep(3)
'
kcase create-net -- create net --image docker.io/library/python:3-alpine --mode service --wait --timeout 900 -- sleep 3600
kcase start-net -- start net --wait --timeout 900
kcase connects -- exec net -- python3 -c "$CONNECTS"
kcase stop-net -- stop net --wait --timeout 120
kcase rm-net -- rm net --wait --timeout 120
kcase purge -- system uninstall --root "$INSTALL" --purge --yes --stop-vms --json
INSTALLED=""

date +%s >"$EVIDENCE/ended-epoch.txt"
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_r02p.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
