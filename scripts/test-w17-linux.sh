#!/bin/bash
# L12 (#226): W17's `koala stats` on a KVM Linux host, through the installed,
# systemd-managed manager in the whole-manager harness (linux_system_harness.sh:
# systemd as PID 1, a lingering user in the KVM device's group, the local TLS
# registry and its busybox image). The phases are test-w17.sh's, with its
# evidence layout, so validate_w17.py judges both. Recorded translations:
#   - the manager is the user's koala-manager.service: a start is
#     `systemctl --user restart`, a stop `systemctl --user stop`;
#   - the image is the registry's busybox for linux/amd64;
#   - the CLI is the payload's, on the installed manager's socket; the raw
#     API is curl on the same socket;
#   - the download through the published port runs in the container, where
#     the port is published.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#
#   test-w17-linux.sh [RELEASE [RUNTIME_BUILD]]
#     (defaults .artifacts/release-linux/0.1.0-linux-amd64.1, .artifacts/runtime-linux/build-3)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init w17-linux "${1:-}" "${2:-}"
lsh_start
lsh_setup

lsh_user '
  set -u
  EV=~/ev; K=~/payload/bin/koala; PIN=$(cat ~/pin); REGISTRY=$(cat ~/registry)
  CONFIG=~/.local/share/koala/manager.json
  SOCK=$XDG_RUNTIME_DIR/koala/manager.sock
  mkdir -p "$EV/cli" "$EV/api" "$EV/config" "$EV/probes"; chmod 700 "$EV"
  echo linux >"$EV/platform.txt"
  cli() { local name="$1"; shift; "$K" "$@" >"$EV/cli/$name.out" 2>"$EV/cli/$name.err"; echo $? >"$EV/cli/$name.exit"; }
  ready() { for _ in $(seq 120); do [ -S "$SOCK" ] && "$K" system info >/dev/null 2>&1 && return 0; sleep 0.5; done; echo "manager not ready" >&2; return 1; }
  start_manager() { systemctl --user restart koala-manager.service; ready; }
  stop_manager() { systemctl --user stop koala-manager.service; rm -f "$SOCK"; }
  api() { curl -s --unix-socket "$SOCK" "http://koala$2" >"$EV/api/$1.json"; }
  interrupted() {  # NAME SECONDS ARGS...: the CLI until SIGINT after SECONDS
    local name="$1" seconds="$2"; shift 2
    "$K" "$@" >"$EV/cli/$name.out" 2>"$EV/cli/$name.err" &
    local pid=$!
    sleep "$seconds"; kill -INT "$pid" 2>/dev/null
    wait "$pid"; echo $? >"$EV/cli/$name.exit"
  }
  vm_doc() {
    printf "{\"apiVersion\":\"koala.dev/v1alpha1\",\"kind\":\"VirtualMachine\",\"spec\":{\"name\":\"%s\",\"mode\":\"environment\",\"profile\":\"lean\",\"image\":{\"kind\":\"oci\",\"reference\":\"%s/tools/busybox:v1\",\"platform\":\"linux/amd64\"},\"resources\":{\"vcpus\":1,\"memoryMiB\":512,\"diskMiB\":1024},\"network\":%s%s}}" \
      "$1" "$REGISTRY" "$2" "${3:-}" >~/"$1.json"
  }

  "$K" system install --registry-leaf-sha256 "$PIN" >"$EV/install.log" 2>&1; echo $? >"$EV/install.exit"
  python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
  cp "$CONFIG" "$EV/config/base.json"
  start_manager
  P_WEB=$((20000 + RANDOM % 20000)); echo "$P_WEB" >"$EV/web-port.txt"
  vm_doc s1 "{\"internet\":false,\"allow\":[],\"publish\":[{\"protocol\":\"tcp\",\"hostAddress\":\"127.0.0.1\",\"hostPort\":$P_WEB,\"guestPort\":8080}]}"
  # L12A: s2 shares a folder, so its VM has a virtiofsd.
  mkdir -p ~/w17-share && echo shared >~/w17-share/hello.txt
  vm_doc s2 "{\"internet\":false}" ",\"shares\":[{\"source\":\"$HOME/w17-share\",\"destination\":\"/mnt/share\",\"readOnly\":true}]"
  vm_doc s3 "{\"internet\":false}"
  for vm in s1 s2 s3; do cli "create-$vm" create -f ~/"$vm.json" --wait; done

  # --- Nothing running yet; s3 stays stopped throughout ---
  cli table-none stats
  cli s3-stopped-json --json stats s3
  cli s3-stopped stats s3

  # --- W17A: two running VMs ---
  cli start-s1 start s1 --wait --timeout 300
  cli start-s2 start s2 --wait --timeout 300
  cli s1-idle-json --json stats s1
  api all-idle /v1/stats
  cli table-idle stats
  cli s1-idle stats s1

  # --- W17B: guest memory and CPU ---
  "$K" exec s1 -- /bin/sh -c "dd if=/dev/zero bs=209715200 count=1 2>/dev/null | sleep 10" \
    >"$EV/cli/hog-memory.out" 2>"$EV/cli/hog-memory.err" &
  HOG_PID=$!
  sleep 5
  cli s1-hogged-json --json stats s1
  wait "$HOG_PID"; echo $? >"$EV/cli/hog-memory.exit"
  cli fill-disk exec s1 -- /bin/sh -c "dd if=/dev/zero of=/fill bs=1048576 count=200 2>&1; sync; ls -l /fill"
  sleep 1
  cli s1-filled-json --json stats s1

  "$K" exec s1 -- /bin/sh -c "end=\$((\$(date +%s) + 15)); while [ \"\$(date +%s)\" -lt \"\$end\" ]; do :; done" \
    >"$EV/cli/busy.out" 2>"$EV/cli/busy.err" &
  BUSY_PID=$!
  sleep 3
  cli s1-busy-a-json --json stats s1
  sleep 2
  cli s1-busy-b-json --json stats s1
  cli table-busy stats
  cli s1-busy stats s1
  wait "$BUSY_PID"; echo $? >"$EV/cli/busy.exit"

  # --- W17C: bytes through a published port ---
  cli web-content exec s1 -- /bin/sh -c "mkdir -p /root/www && dd if=/dev/zero of=/root/www/big bs=1048576 count=20 2>&1"
  "$K" exec s1 -- /bin/busybox httpd -f -p 8080 -h /root/www >"$EV/cli/httpd.out" 2>"$EV/cli/httpd.err" &
  HTTPD_PID=$!
  sleep 2
  curl -s -o /dev/null -w "%{http_code} %{size_download}\n" "http://127.0.0.1:$P_WEB/big" >"$EV/probes/download.txt"
  sleep 7
  cli s1-net-json --json stats s1
  cli table-net stats
  cli s1-net stats s1
  # L12A: the process tree beside the figures, to compare with /proc.
  ps -u "$(id -u)" -o pid,ppid,rss,time,comm,args --forest | cut -c1-200 >"$EV/ps-net.txt"
  kill -INT "$HTTPD_PID" 2>/dev/null; wait "$HTTPD_PID"; echo $? >"$EV/cli/httpd.exit"

  # --- AC4: --follow, text and JSON ---
  interrupted follow 5 stats --follow
  interrupted follow-json 5 --json stats --follow
  interrupted follow-s2 5 stats s2 --follow

  # --- After a manager restart the figures keep coming ---
  stop_manager
  start_manager
  sleep 12
  cli s2-restart-json --json stats s2
  cli s1-restart-json --json stats s1

  # --- Stopping: the stopped VM leaves the table ---
  cli stop-s1 stop s1 --wait --timeout 300
  cli s1-stopped-json --json stats s1
  cli s1-stopped stats s1
  cli table-one stats
  cli stop-s2 stop s2 --wait --timeout 300
  cli table-after stats
  cli table-after-json --json stats

  stop_manager
  for role in supervisor worker hypervisor; do python3 ~/procs.py $role; done >"$EV/strays-after.txt"
  "$K" stats --help >"$EV/cli/help.out" 2>&1
' >"$OUT/phases.log" 2>&1

docker exec "$NAME" bash -c 'uname -r; stat -f -c %T /home/koala-test/.local/share/koala' >"$OUT/host.txt" 2>&1
lsh_collect
docker cp "$NAME:/home/koala-test/ev" "$OUT/ev" >/dev/null
python3 "$(dirname -- "$0")/validate_w17.py" "$OUT/ev" | tee "$OUT/validator.stdout"
exit "${PIPESTATUS[0]}"
