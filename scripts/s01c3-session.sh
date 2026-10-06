#!/bin/bash
# S01C3/W09B5: the privileged, developer-attended host changes. Run once, with
# sudo, while scripts/test-s01c3.sh is waiting:
#
#   sudo bash scripts/s01c3-session.sh STEPLOG
#
# STEPLOG is the file the harness printed. Every step is logged there with
# host timestamps. Only these are touched: host route 1.0.0.1, routes
# 10.211.0.0/16 and 10.212.N.0/24, one utun this script creates, and Wi-Fi
# (en0) power. The exit trap removes the routes and turns Wi-Fi back on.
set -euo pipefail
[[ "$(id -u)" == 0 ]] || { echo "run with sudo" >&2; exit 64; }
STEPLOG="${1:?usage: sudo bash scripts/s01c3-session.sh STEPLOG}"
[[ -f "$STEPLOG" && ! -L "$STEPLOG" && "$(stat -f %u "$STEPLOG")" == "${SUDO_UID:-x}" ]] \
  || { echo "STEPLOG must be the harness's file, owned by you" >&2; exit 64; }
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TARGET=1.0.0.1
WIFI=en0
GW="$(route -n get default | awk '/gateway:/ {print $2}')"
[[ -n "$GW" ]] || { echo "no default gateway" >&2; exit 69; }
WORK="$(mktemp -d /var/tmp/koala-s01c3.XXXXXX)"; chmod 700 "$WORK"

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
step() { printf '%s %s\n' "$(now)" "$*" >>"$STEPLOG"; printf '\n== %s\n' "$*"; }
quiet_delete() { route -q -n delete "$@" >/dev/null 2>&1 || true; }
cleanup() {
  quiet_delete -host "$TARGET"
  quiet_delete -net 10.211.0.0/16
  for n in $(seq 0 249); do quiet_delete -net "10.212.$n.0/24"; done
  networksetup -setairportpower "$WIFI" on >/dev/null 2>&1 || true
  rm -rf "$WORK"
  step "cleanup"
}
trap cleanup EXIT

cc -Wall -Wextra -Werror -o "$WORK/s01c3-utun" "$SCRIPT_DIR/s01c3-utun.c"
step "begin gateway=$GW"

step "public-route-add $TARGET/32 via $GW"
route -q -n add -host "$TARGET" "$GW"
sleep 10
step "public-route-delete"
route -q -n delete -host "$TARGET"
sleep 10

step "private-route-add 10.211.0.0/16 via $GW"
route -q -n add -net 10.211.0.0/16 "$GW"
sleep 6
step "private-route-delete"
route -q -n delete -net 10.211.0.0/16
sleep 6

step "utun-start split $TARGET/32"
"$WORK/s01c3-utun" "$TARGET" 10 >"$WORK/utun.name" &
UTUN_PID=$!
for _ in $(seq 50); do [[ -s "$WORK/utun.name" ]] && break; sleep 0.1; done
step "utun-up $(cat "$WORK/utun.name" 2>/dev/null)"
wait "$UTUN_PID"
step "utun-down"
sleep 10

step "flood-start"
for worker in 0 1 2 3; do
  ( for i in $(seq 0 99); do
      n=$(( worker * 60 + i % 60 ))
      route -q -n add -net "10.212.$n.0/24" "$GW" >/dev/null 2>&1 || true
      route -q -n delete -net "10.212.$n.0/24" >/dev/null 2>&1 || true
    done ) &
done
wait
step "flood-end"
sleep 10

step "wifi-off $WIFI"
networksetup -setairportpower "$WIFI" off
sleep 8
step "wifi-on $WIFI"
networksetup -setairportpower "$WIFI" on
sleep 15

echo
echo "The Mac will now sleep. Wait about 10 seconds, then wake it (press a key or"
echo "click the trackpad). This script continues by itself after the wake."
sleep 3
since="$(date '+%Y-%m-%d %H:%M:%S')"
step "sleep-request"
pmset sleepnow >/dev/null
# The wake is read from the power log: a full "Wake" after the request.
# (A clock jump misses it: background DarkWakes keep this script running.)
woke=""
for _ in $(seq 150); do
  sleep 2
  # `|| true`: awk exits at the first match, so pmset may die of SIGPIPE,
  # which pipefail and set -e would otherwise turn into an abort.
  woke="$(pmset -g log | awk -v s="$since" '($1 " " $2) >= s && $4 == "Wake" && $5 != "Requests" {print; exit}' || true)"
  [[ -n "$woke" ]] && break
done
if [[ -n "$woke" ]]; then step "woke ${woke:0:60}"; else step "sleep-not-observed"; fi
sleep 20
step "DONE"
echo
echo "Session complete. You can close this window."
