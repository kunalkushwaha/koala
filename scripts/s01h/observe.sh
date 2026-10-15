#!/bin/bash
# S01H: does a live network session resume after a long sleep? On the user's
# own installed Koala (the `koala` on PATH; nothing is unloaded). A small
# Alpine service VM runs busybox httpd (from busybox-extras: Alpine's busybox
# has no httpd), published on 127.0.0.1; a detached
# observer then records, every 30 s, host-timestamped:
#   udp   a DNS lookup from the VM (a new UDP flow each time)
#   tcp   an HTTP fetch from the VM (a new TCP flow each time)
#   http  the published port, from the Mac
#   pid   the network helper processes, and the VM's state
# and an attached exec in the VM prints a tick every 5 s throughout. The Mac
# then sleeps as it does every night (the lid closed); `finish` collects the
# power log and the manager's log, removes the VM and validates.
#
#   observe.sh start     create the VM, start the observer
#   observe.sh finish    stop, collect, remove, validate
#
# KOALA, KOALA_SOCKET and KOALA_MANAGER_LOG select another build (S01H runs
# this checkout's build: eval "$(scripts/s01h/session.sh env)").
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
STATE="$ROOT/.artifacts/s01h/current"
VM=s01h-probe
MANAGER_LOG="${KOALA_MANAGER_LOG:-$HOME/Library/Application Support/Koala/logs/manager.log}"

case "${1:-}" in
start)
  [[ -e "$STATE" ]] && { echo "an observation is running: $(cat "$STATE")" >&2; exit 1; }
  EVIDENCE="$ROOT/.artifacts/s01h/evidence/$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$EVIDENCE/cases"; chmod 700 "$EVIDENCE"
  # k: the koala CLI to use, as a script the detached observer can run too.
  if [[ -n "${KOALA:-}" ]]; then
    printf '#!/bin/sh\nexec %q --socket %q "$@"\n' "$KOALA" "${KOALA_SOCKET:?KOALA_SOCKET with KOALA}" >"$EVIDENCE/k"
    cp "$ROOT/.artifacts/s01h/build-commit.txt" "$EVIDENCE/build-commit.txt" 2>/dev/null || true
  else
    printf '#!/bin/sh\nexec koala "$@"\n' >"$EVIDENCE/k"
  fi
  chmod 700 "$EVIDENCE/k"
  "${KOALA:-koala}" --version >"$EVIDENCE/koala-version.txt"  # --version takes no --socket
  "$EVIDENCE/k" list --json >"$EVIDENCE/cases/list-before.json"
  PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  echo "$PORT" >"$EVIDENCE/port.txt"
  "$EVIDENCE/k" create "$VM" --image docker.io/library/alpine:3 --mode service --memory 256 --cpus 1 --disk 1024 \
    --publish "127.0.0.1:$PORT:8080" --wait --timeout 600 \
    -- /bin/sh -c 'apk add --no-cache -q busybox-extras && mkdir -p /srv && echo s01h-ok >/srv/index.html && exec httpd -f -p 8080 -h /srv' \
    >"$EVIDENCE/cases/create.out" 2>&1
  "$EVIDENCE/k" start "$VM" --wait --timeout 300 >"$EVIDENCE/cases/start.out" 2>&1
  # The service must answer before the observation starts.
  for _ in $(seq 60); do
    [[ "$(curl -s -m 3 "http://127.0.0.1:$PORT/index.html" || true)" == s01h-ok ]] && break; sleep 2
  done
  "$EVIDENCE/k" inspect "$VM" --json >"$EVIDENCE/cases/inspect-before.json"
  if [[ "$(curl -s -m 3 "http://127.0.0.1:$PORT/index.html" || true)" != s01h-ok ]]; then
    echo "the probe VM's service never answered; see koala inspect $VM" >&2; exit 1
  fi
  wc -c <"$MANAGER_LOG" | tr -d ' ' >"$EVIDENCE/manager-log-offset.txt"
  date +%s >"$EVIDENCE/started-epoch.txt"
  echo "$EVIDENCE" >"$STATE"
  # The observer and the ticks, detached so that they outlive this shell.
  nohup bash -c '
    E="$1"; VM="$2"; PORT="$3"; MLOG="$4"
    stamp() { perl -MTime::HiRes=time -ne "BEGIN { \$| = 1 } printf \"%.3f %s\", time, \$_"; }
    tail -n 0 -F "$MLOG" 2>/dev/null | stamp >"$E/manager-ts.log" &
    ( "$E/k" exec "$VM" -- /bin/sh -c "i=0; while [ ! -e /s01h-stop ]; do i=\$((i+1)); echo tick-\$i; sleep 5; done; echo ticks-done" \
        </dev/null 2>"$E/ticks.err"; echo "exit $?" ) | stamp >"$E/ticks.log" &
    while [ ! -e "$E/stop" ]; do
      { perl -e "alarm 25; exec @ARGV" "$E/k" exec "$VM" -- /bin/sh -c \
          "nslookup example.com 1.1.1.1 >/dev/null 2>&1 && echo udp-ok || echo udp-fail
           wget -q -T 8 -O /dev/null http://example.com/ && echo tcp-ok || echo tcp-fail" </dev/null 2>/dev/null \
          || echo "exec-fail"
        echo "http-$(curl -s -m 5 -o /dev/null -w "%{http_code}" "http://127.0.0.1:$PORT/index.html" || true)"
        echo "pid $(pgrep -f "koala-ne[t] --production" | sort -n | tr "\n" " ")"
        echo "state $("$E/k" inspect "$VM" --json 2>/dev/null | python3 -c "import json,sys; print(json.load(sys.stdin).get(\"observedState\"))" 2>/dev/null)"
      } | stamp >>"$E/probes.log"
      sleep 30
    done
    pkill -f -- "tail -n 0 -F $MLOG"
    wait
  ' observer "$EVIDENCE" "$VM" "$PORT" "$MANAGER_LOG" >"$EVIDENCE/observer.out" 2>&1 </dev/null &
  echo $! >"$EVIDENCE/observer.pid"
  disown
  echo "observing: $EVIDENCE"
  ;;
finish)
  EVIDENCE="$(cat "$STATE")"
  touch "$EVIDENCE/stop"
  "$EVIDENCE/k" exec "$VM" -- /bin/sh -c 'touch /s01h-stop' >"$EVIDENCE/cases/stop-ticks.out" 2>&1 || true
  for _ in $(seq 60); do kill -0 "$(cat "$EVIDENCE/observer.pid")" 2>/dev/null || break; sleep 1; done
  date +%s >"$EVIDENCE/ended-epoch.txt"
  START="$(cat "$EVIDENCE/started-epoch.txt")"
  pmset -g log | awk -v s="$(date -r "$START" '+%Y-%m-%d %H:%M:%S')" \
    '($1 " " $2) >= s && (($4 == "Wake" && $5 != "Requests") || $4 == "Sleep" || $4 == "DarkWake")' \
    >"$EVIDENCE/pmset-log.txt" 2>&1 || true
  tail -c +"$(( $(cat "$EVIDENCE/manager-log-offset.txt") + 1 ))" "$MANAGER_LOG" >"$EVIDENCE/manager-log.txt" || true
  "$EVIDENCE/k" inspect "$VM" --json >"$EVIDENCE/cases/inspect-after.json" 2>&1 || true
  "$EVIDENCE/k" exec "$VM" -- /bin/sh -c 'echo after-ok' >"$EVIDENCE/cases/exec-after.out" 2>&1 || true
  "$EVIDENCE/k" stop "$VM" --wait --timeout 300 >"$EVIDENCE/cases/stop.out" 2>&1 || true
  "$EVIDENCE/k" rm "$VM" --wait --timeout 300 >"$EVIDENCE/cases/rm.out" 2>&1 || true
  "$EVIDENCE/k" list --json >"$EVIDENCE/cases/list-after.json" 2>&1 || true
  rm -f "$STATE"
  python3 "$SCRIPT_DIR/validate.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
  ;;
*) echo "usage: observe.sh start|finish" >&2; exit 2 ;;
esac
