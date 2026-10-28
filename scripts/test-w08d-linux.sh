#!/bin/bash
# W08DL (#221): W08D's audit trail on a KVM Linux host, through the installed,
# systemd-managed manager in the whole-manager harness (linux_system_harness.sh:
# systemd as PID 1, a lingering user in the KVM device's group, the local TLS
# registry and its busybox image). The phases are test-w08d.sh's, with its
# evidence layout, so validate_w08d.py judges both. Recorded translations:
#   - the manager is the user's koala-manager.service: configure writes the
#     installed manager.json, a start is `systemctl --user restart`, a stop
#     `systemctl --user stop`; a configuration the manager must refuse is
#     started directly, as test-w08d.sh does, from the installed version;
#   - the image is the registry's busybox for linux/amd64;
#   - the host's LAN address is the source address of its default route;
#   - W08D4: the journal, read as the user without root with the guide's
#     command (`journalctl -t koala-audit`), in place of `log show`; and, for
#     the record, the same with --user, and as root;
#   - W08D1 through the installer: a newer payload (the same programs) is
#     installed over the first with `koala system install`, as a .deb upgrade
#     is followed by it; the audit setting must survive, and the mirror must
#     neither repeat nor drop rows across that restart;
#   - L11A: syslogProbe, from this tree's test build, shows that only the
#     sink's lines carry the koala-audit identifier.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#
#   test-w08d-linux.sh [RELEASE [RUNTIME_BUILD]]
#     (defaults .artifacts/release-linux/0.1.0-linux-amd64.1, .artifacts/runtime-linux/build-3)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init w08d-linux "${1:-}" "${2:-}"
lsh_start
lsh_setup

# The user's part: the phases, as test-w08d.sh runs them. Each helper is
# test-w08d.sh's, for the installed manager.
COMMON='
  set -u
  EV=~/ev; K=~/payload/bin/koala; PIN=$(cat ~/pin); REGISTRY=$(cat ~/registry)
  CONFIG=~/.local/share/koala/manager.json
  SOCK=$XDG_RUNTIME_DIR/koala/manager.sock
  cli() { local name="$1"; shift; "$K" "$@" >"$EV/cli/$name.out" 2>"$EV/cli/$name.err"; echo $? >"$EV/cli/$name.exit"; }
  ready() { for _ in $(seq 120); do [ -S "$SOCK" ] && "$K" system info >/dev/null 2>&1 && return 0; sleep 0.5; done; echo "manager not ready" >&2; return 1; }
  start_manager() { systemctl --user restart koala-manager.service; ready; }
  stop_manager() { systemctl --user stop koala-manager.service; rm -f "$SOCK"; }
  snapshot() { local db; db=$(find ~/.local/share/koala -name state.sqlite3 | head -1)
    sqlite3 "$db" ".backup '"'"'$EV/$1.sqlite3'"'"'"; sqlite3 "$EV/$1.sqlite3" "PRAGMA journal_mode=DELETE;" >/dev/null; }
'
lsh_user "$COMMON"'
  mkdir -p "$EV/cli" "$EV/config"; chmod 700 "$EV"
  echo linux >"$EV/platform.txt"; id -u >"$EV/uid.txt"
  # W08D4: the journal window starts before any manager of this run.
  date "+%Y-%m-%d %H:%M:%S" >"$EV/log-start.txt"
  "$K" system install --registry-leaf-sha256 "$PIN" >"$EV/install.log" 2>&1; echo $? >"$EV/install.exit"
  python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
  cp "$CONFIG" ~/manager-base.json
  MANAGER=$(ls ~/.local/share/koala/versions/*/koala-manager | head -1)
  configure() {
    python3 - ~/manager-base.json "$CONFIG" "$2" <<PY
import json, sys
base, out, patch = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
config = json.load(open(base))
for key, value in patch.items():
    if value is None: config.pop(key, None)
    else: config[key] = value
json.dump(config, open(out, "w"), indent=2, sort_keys=True)
PY
    cp "$CONFIG" "$EV/config/$1.json"
  }
  refused_start() {
    stop_manager
    "$MANAGER" --config "$CONFIG" >"$EV/refused-$1.log" 2>&1 &
    local pid=$!
    for _ in $(seq 40); do kill -0 $pid 2>/dev/null || break; sleep 0.25; done
    if kill -0 $pid 2>/dev/null; then kill -9 $pid; echo still-running >"$EV/refused-$1.exit"
    else wait $pid; echo $? >"$EV/refused-$1.exit"; fi
    [ -S "$SOCK" ] && echo yes >"$EV/refused-$1.socket" || echo no >"$EV/refused-$1.socket"
  }
  vm_doc() {
    printf "{\"apiVersion\":\"koala.dev/v1alpha1\",\"kind\":\"VirtualMachine\",\"spec\":{\"name\":\"%s\",\"mode\":\"environment\",\"profile\":\"lean\",\"image\":{\"kind\":\"oci\",\"reference\":\"%s/tools/busybox:v1\",\"platform\":\"linux/amd64\"},\"resources\":{\"vcpus\":1,\"memoryMiB\":512,\"diskMiB\":1024},\"network\":%s}}" \
      "$1" "$REGISTRY" "$2" >~/"$1.json"
  }

  # --- W08D1: retention ---
  configure bad-zero "{\"audit\": {\"retentionDays\": 0}}"; refused_start bad-zero
  configure bad-366 "{\"audit\": {\"retentionDays\": 366}}"; refused_start bad-366
  configure bad-string "{\"audit\": {\"retentionDays\": \"30\"}}"; refused_start bad-string
  configure bad-key "{\"audit\": {\"retentionDays\": 30, \"keepForever\": true}}"; refused_start bad-key
  configure default "{\"audit\": null, \"logs\": {\"perRunMiB\": 16, \"totalMiB\": 256, \"completedRetentionHours\": 24}}"
  start_manager
  cli info-default system info
  cli info-default-json --json system info
  vm_doc d1-default "{\"internet\":false}"
  cli create-d1-default create -f ~/d1-default.json --wait
  stop_manager
  configure logs-2160 "{\"audit\": null, \"logs\": {\"perRunMiB\": 16, \"totalMiB\": 256, \"completedRetentionHours\": 2160}}"
  start_manager
  cli info-logs-2160-json --json system info
  cli rm-d1-default rm d1-default --wait
  stop_manager
  configure audit-90 "{\"audit\": {\"retentionDays\": 90}, \"logs\": {\"perRunMiB\": 16, \"totalMiB\": 256, \"completedRetentionHours\": 24}}"
  start_manager
  cli info-audit-90 system info
  cli info-audit-90-json --json system info
  vm_doc d1-ninety "{\"internet\":false}"
  cli create-d1-ninety create -f ~/d1-ninety.json --wait
  snapshot state-d1

  # --- W08D2: spec.updated ---
  P_PUB=$((20000 + RANDOM % 20000)); echo "$P_PUB" >"$EV/d2-port.txt"
  vm_doc d2 "{\"internet\":false}"
  cli create-d2 create -f ~/d2.json --wait
  vm_doc d2 "{\"internet\":false,\"allow\":[],\"publish\":[{\"protocol\":\"tcp\",\"hostAddress\":\"127.0.0.1\",\"hostPort\":$P_PUB,\"guestPort\":8080}]}"
  cli update-d2-port update d2 -f ~/d2.json --wait
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); d[\"spec\"][\"resources\"][\"memoryMiB\"]=640; json.dump(d, open(sys.argv[1],\"w\"))" ~/d2.json
  cli update-d2-resources update d2 -f ~/d2.json --wait
  stop_manager
  start_manager

  # --- W08D3: flow.denied ---
  HOST_LAN=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -o "src [0-9.]*" | cut -d" " -f2)
  echo "${HOST_LAN:-none}" >"$EV/host-lan.txt"
  cli start-d2 start d2 --wait --timeout 300
  TARGETS="10.0.0.1:22 169.254.169.254:80${HOST_LAN:+ $HOST_LAN:9}"
  echo "$TARGETS" >"$EV/d3-targets.txt"
  cli probe-d3 exec d2 -- /bin/sh -c "for t in $TARGETS; do for i in 1 2 3 4 5 6 7 8 9 10; do /bin/busybox wget -q -T 2 -O /dev/null http://\$t/ 2>/dev/null; echo \"\$t \$?\"; done; done"
  cli update-d2-running update d2 -f ~/d2.json --wait
  cli events-d3-running --json events --vm d2
  cli stop-d2 stop d2 --wait --timeout 300
  sleep 3
  cli events-d2 events --vm d2
  cli events-d2-json --json events --vm d2
  snapshot state-d3
  cli events-all-json --json events
  cli events-all events
' >"$OUT/phases.log" 2>&1

# W08D1 through the installer: a newer payload over the first, as a .deb
# upgrade is followed by `koala system install`.
docker exec "$NAME" bash -c 'cp /home/koala-test/reference /home/koala-test/reference-base && chown koala-test /home/koala-test/reference-base'
lsh_payload 0.0.2-w08dl base

lsh_user "$COMMON"'
  cp "$CONFIG" "$EV/config/before-upgrade.json"
  ~/payload-0.0.2-w08dl/bin/koala system install --stop-vms >"$EV/install-upgrade.log" 2>&1; echo $? >"$EV/install-upgrade.exit"
  cp "$CONFIG" "$EV/config/after-upgrade.json"
  K=~/payload-0.0.2-w08dl/bin/koala
  ready
  cli info-after-upgrade system info
  cli info-after-upgrade-json --json system info
  # The end: the manager stops, the state is copied, then the journal is read
  # (test-w08d.sh order).
  stop_manager
  for role in supervisor worker hypervisor; do python3 ~/procs.py $role; done >"$EV/strays-after.txt"
  snapshot state-final
  sleep 2
  SINCE=$(cat "$EV/log-start.txt")
  journalctl -t koala-audit --since "$SINCE" --no-pager >"$EV/journal-guide.txt" 2>"$EV/journal-guide.err"; echo $? >"$EV/journal-guide.exit"
  journalctl -t koala-audit --since "$SINCE" -o json --no-pager >"$EV/journal.ndjson" 2>"$EV/journal.err"; echo $? >"$EV/journal.exit"
  journalctl --user -t koala-audit --since "$SINCE" -o json --no-pager >"$EV/journal-user.ndjson" 2>"$EV/journal-user.err"; echo $? >"$EV/journal-user.exit"
' >>"$OUT/phases.log" 2>&1

# For the record: what root sees, and where journald keeps the lines.
docker exec "$NAME" bash -c 'journalctl -t koala-audit -o json --no-pager | wc -l; ls -l /var/log/journal /run/log/journal 2>&1 | head -20' \
  >"$OUT/journal-root.txt" 2>&1
docker exec "$NAME" bash -c 'journalctl --version | head -1; uname -r' >"$OUT/host.txt" 2>&1
# L11A: the probe, in this container's journald: one line through the sink,
# one with syslog(3) from the same process, as libdispatch writes.
docker exec -e NONCE="l11a-$(cat /proc/sys/kernel/random/uuid)" "$NAME" bash -c '
  EV=/home/koala-test/ev; echo "$NONCE" >$EV/probe-nonce.txt; SINCE=$(date "+%Y-%m-%d %H:%M:%S")
  KOALA_SYSLOG_PROBE=$NONCE /build/debug/KoalaPackageTests.xctest --testing-library swift-testing \
    --filter syslogProbe >$EV/probe.log 2>&1; echo $? >$EV/probe.exit
  sleep 2
  journalctl --since "$SINCE" -o json --no-pager | grep -F "$NONCE" >$EV/probe.ndjson
  chown -R koala-test $EV'
lsh_collect
docker cp "$NAME:/home/koala-test/ev" "$OUT/ev" >/dev/null
python3 "$(dirname -- "$0")/validate_w08d.py" "$OUT/ev" | tee "$OUT/validator.stdout"
exit "${PIPESTATUS[0]}"
