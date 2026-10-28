#!/bin/bash
# L13 (#221): W18's `koala system info` on a KVM Linux host, through the
# installed, systemd-managed manager in the whole-manager harness
# (linux_system_harness.sh). The phases are test-w18.sh's, with its evidence
# layout, so validate_w18.py judges both. Recorded translations:
#   - the manager is the user's koala-manager.service, run from
#     ~/.local/share/koala/versions/<payload version>/;
#   - the image is the registry's busybox for linux/amd64;
#   - the CLI is the payload's, on the installed manager's socket.
# Linux only, for #221: the audit copy's drop count with the log daemon
# gone. As root, journald's sockets and service are stopped (the socket file
# stays, with nothing listening: a connect is refused);
# a VM's start and stop are audited and their lines dropped and counted.
# journald is started again, and the next VM's lines reach the journal with
# no further drop.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#
#   test-w18-linux.sh [RELEASE [RUNTIME_BUILD]]
#     (defaults .artifacts/release-linux/0.1.0-linux-amd64.1, .artifacts/runtime-linux/build-3)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init w18-linux "${1:-}" "${2:-}"
lsh_start
lsh_setup

COMMON='
  set -u
  EV=~/ev; K=~/payload/bin/koala; PIN=$(cat ~/pin); REGISTRY=$(cat ~/registry)
  CONFIG=~/.local/share/koala/manager.json
  SOCK=$XDG_RUNTIME_DIR/koala/manager.sock
  cli() { local name="$1"; shift; "$K" "$@" >"$EV/cli/$name.out" 2>"$EV/cli/$name.err"; echo $? >"$EV/cli/$name.exit"; }
  info() { cli "$1" system info; cli "$1-json" --json system info; }
  api() { curl -s --unix-socket "$SOCK" "http://koala$2" >"$EV/api/$1.json"; }
  ready() { for _ in $(seq 120); do [ -S "$SOCK" ] && "$K" system info >/dev/null 2>&1 && return 0; sleep 0.5; done; echo "manager not ready" >&2; return 1; }
  start_manager() { systemctl --user restart koala-manager.service; ready; }
  stop_manager() { systemctl --user stop koala-manager.service; rm -f "$SOCK"; }
  vm_doc() {
    printf "{\"apiVersion\":\"koala.dev/v1alpha1\",\"kind\":\"VirtualMachine\",\"spec\":{\"name\":\"%s\",\"mode\":\"environment\",\"profile\":\"lean\",\"image\":{\"kind\":\"oci\",\"reference\":\"%s/tools/busybox:v1\",\"platform\":\"linux/amd64\"},\"resources\":{\"vcpus\":1,\"memoryMiB\":%s,\"diskMiB\":1024},\"network\":{\"internet\":false}}}" \
      "$1" "$REGISTRY" "${2:-512}" >~/"$1.json"
  }
'
lsh_user "$COMMON"'
  mkdir -p "$EV/cli" "$EV/api" "$EV/config"; chmod 700 "$EV"
  echo linux >"$EV/platform.txt"
  "$K" system install --registry-leaf-sha256 "$PIN" >"$EV/install.log" 2>&1; echo $? >"$EV/install.exit"
  python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
  cp "$CONFIG" "$EV/config/base.json"
  ls ~/.local/share/koala/versions >"$EV/installed-versions.txt"
  start_manager
  vm_doc s1; vm_doc s2
  for vm in s1 s2; do cli "create-$vm" create -f ~/"$vm.json" --wait; done
  info info-idle
  cli start-s1 start s1 --wait --timeout 300
  info info-one
  cli start-s2 start s2 --wait --timeout 300
  info info-two

  # AC2: a VM asking for more memory than is free for new VMs is refused.
  BIG_MIB=$(python3 -c "import json,sys; m=json.load(open(sys.argv[1]))[\"status\"][\"admission\"][\"memory\"]; print(min(131072, m[\"availableBytes\"] // 1048576 + 512))" "$EV/cli/info-two-json.out")
  echo "$BIG_MIB" >"$EV/big-mib.txt"
  vm_doc big "$BIG_MIB"
  cli create-big create -f ~/big.json --wait
  cli start-big start big --wait --timeout 120
  info info-refused
  api status-raw /v1/system/status
  api system-raw /v1/system

  # AC4: the audit copy catches up.
  sleep 3
  info info-copied

  cli stop-s1 stop s1 --wait --timeout 300
  cli stop-s2 stop s2 --wait --timeout 300
  sleep 3
  info info-stopped
' >"$OUT/phases.log" 2>&1

# #221: the log daemon goes away. Its sockets go too, so /dev/log is gone.
docker exec "$NAME" bash -c 'systemctl stop systemd-journald-dev-log.socket systemd-journald.socket systemd-journald-audit.socket systemd-journald.service 2>&1
  sleep 1; ls -l /dev/log /run/systemd/journal/dev-log 2>&1; systemctl is-active systemd-journald.service 2>&1
  python3 -c "import socket; s=socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); s.connect(\"/dev/log\"); print(\"listening\")" 2>&1 | tail -1' >"$OUT/journald-stopped.txt" 2>&1
lsh_user "$COMMON"'
  date "+%Y-%m-%d %H:%M:%S" >"$EV/outage-start.txt"
  cli outage-start start s1 --wait --timeout 300
  cli outage-stop stop s1 --wait --timeout 300
  sleep 3
  info info-dropped
' >>"$OUT/phases.log" 2>&1
docker exec "$NAME" bash -c 'systemctl start systemd-journald-dev-log.socket systemd-journald.socket systemd-journald.service 2>&1
  sleep 1; ls -l /run/systemd/journal/dev-log 2>&1; systemctl is-active systemd-journald.service 2>&1' >"$OUT/journald-started.txt" 2>&1
lsh_user "$COMMON"'
  date "+%Y-%m-%d %H:%M:%S" >"$EV/recovered-start.txt"
  cli recovered-start start s2 --wait --timeout 300
  cli recovered-stop stop s2 --wait --timeout 300
  sleep 3
  info info-recovered
  stop_manager
  for role in supervisor worker hypervisor; do python3 ~/procs.py $role; done >"$EV/strays-after.txt"
  sleep 2
  journalctl -t koala-audit --since "$(cat "$EV/outage-start.txt")" -o json --no-pager >"$EV/journal.ndjson" 2>"$EV/journal.err"
' >>"$OUT/phases.log" 2>&1

docker exec "$NAME" bash -c 'uname -r; stat -f -c %T /home/koala-test/.local/share/koala; grep MemTotal /proc/meminfo; cat /sys/fs/cgroup/memory.max 2>&1' >"$OUT/host.txt" 2>&1
lsh_collect
docker cp "$NAME:/home/koala-test/ev" "$OUT/ev" >/dev/null
cp "$OUT/journald-stopped.txt" "$OUT/journald-started.txt" "$OUT/ev/"
python3 "$(dirname -- "$0")/validate_w18.py" "$OUT/ev" | tee "$OUT/validator.stdout"
exit "${PIPESTATUS[0]}"
