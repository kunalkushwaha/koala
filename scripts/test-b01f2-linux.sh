#!/bin/bash
# L15B (#245, part 1): B01F2's refusals across the broker's planned restart,
# on a KVM Linux host, through the installed, systemd-managed manager in the
# whole-manager harness (linux_system_harness.sh). On Linux the broker's
# sandbox allows only the ports its policies name (L06D3c), so a policy for a
# new port restarts it; B01F2 hands the refusals to the new broker. Phases:
#   1. a strict policy (auth none) for a local TLS upstream on port A, pinned
#      by its own leaf; a lean VM with internet off and one grant to it;
#   2. from the VM: one allowed request and five refused ones (two the same);
#      the refusals and the broker's PID;
#   3. a second policy for an upstream on a new port B: the planned restart;
#      the refusals again (the same entries, counts and since), the broker's
#      new PID, and the VM's allowed request still served (re-attached);
#   4. the broker killed (an unplanned exit): its refusals are gone.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#
#   test-b01f2-linux.sh [RELEASE [RUNTIME_BUILD]]
#     (defaults .artifacts/release-linux/0.1.0-linux-amd64.1, .artifacts/runtime-linux/build-3)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init b01f2-linux "${1:-}" "${2:-}"
lsh_start
lsh_setup

# The two upstreams (B01A1's), as root, sharing one self-signed leaf.
docker exec "$NAME" bash -c '
  set -e
  U=/root/upstream; mkdir -p $U
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout $U/key.pem -out $U/cert.pem \
    -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 >/dev/null 2>&1
  for side in a b; do
    (PYTHONDONTWRITEBYTECODE=1 nohup python3 /src/scripts/b01a1_upstream.py $U/cert.pem $U/key.pem \
      $U/port-$side $U/capture-$side.jsonl >$U/out-$side.log 2>&1 &)
  done
  for i in $(seq 50); do [ -s $U/port-a ] && [ -s $U/port-b ] && break; sleep 0.1; done
  openssl x509 -in $U/cert.pem -outform der | sha256sum | cut -d" " -f1 >/home/koala-test/upstream-pin
  cp $U/port-a $U/port-b /home/koala-test/
  chown koala-test /home/koala-test/upstream-pin /home/koala-test/port-a /home/koala-test/port-b
' >"$OUT/upstreams.log" 2>&1

COMMON='
  set -u
  EV=~/ev; K=~/payload/bin/koala; PIN=$(cat ~/pin); REGISTRY=$(cat ~/registry)
  CONFIG=~/.local/share/koala/manager.json
  SOCK=$XDG_RUNTIME_DIR/koala/manager.sock
  cli() { local name="$1"; shift; "$K" "$@" </dev/null >"$EV/cli/$name.out" 2>"$EV/cli/$name.err"; echo $? >"$EV/cli/$name.exit"; }
  api() { curl -s --unix-socket "$SOCK" "http://koala$2" >"$EV/api/$1.json"; }
  ready() { for _ in $(seq 120); do [ -S "$SOCK" ] && "$K" system info >/dev/null 2>&1 && return 0; sleep 0.5; done; echo "manager not ready" >&2; return 1; }
  broker_pid() { pgrep -u "$(id -u)" -x koala-broker | head -1; }
  gx() {  # NAME SCRIPT: a shell command in the VM (retries a transient 409)
    for _ in $(seq 20); do
      "$K" exec agent -- /bin/sh -c "$2" </dev/null >"$EV/guest/$1.out" 2>"$EV/guest/$1.err"
      echo $? >"$EV/guest/$1.exit"
      grep -q "409 CONFLICT" "$EV/guest/$1.err" || break
      sleep 0.5
    done
  }
  ask() {  # NAME METHOD PATH [BODY]: one request from the guest through the grant
    local cmd="wget -q -T 15 -O -" body="${4:-}"
    [ -n "$body" ] || body="{}"
    if [ "$2" = POST ]; then
      cmd="$cmd --header $(printf %q "Content-Type: application/json") --post-data $(printf %q "$body")"
    fi
    gx "$1" "$cmd $(printf %q "http://api.broker.koala.internal$3") 2>&1; echo \" exit=\$?\""
  }
  policy() {  # FILE NAME PORT
    python3 - "$1" "$2" "https://127.0.0.1:$3" "$(cat ~/upstream-pin)" <<PY
import json, sys
path, name, origin, pin = sys.argv[1:5]
json.dump({"version": 1, "name": name, "upstream": {"origin": origin, "tlsPinSHA256": pin},
           "auth": {"scheme": "none"}, "rules": [{"method": "POST", "path": "/v1/chat/completions"}],
           "requestHeaders": ["content-type", "accept"], "responseHeaders": ["content-type"],
           "body": {"maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": {"model": ["model-a"]}},
           "perVM": {"requestsPerMinute": 600, "concurrency": 4, "responseMiB": 4, "timeoutSeconds": 30, "idleSeconds": 10},
           "guestEnvironment": {"API_BASE": "http://{grant}.broker.koala.internal"}}, open(path, "w"), indent=1)
PY
  }
'
lsh_user "$COMMON"'
  mkdir -p "$EV/cli" "$EV/api" "$EV/guest" "$EV/broker" "$EV/config"; chmod 700 "$EV"
  "$K" system install --registry-leaf-sha256 "$PIN" >"$EV/install.log" 2>&1; echo $? >"$EV/install.exit"
  python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
  cp "$CONFIG" "$EV/config/base.json"
  systemctl --user restart koala-manager.service; ready

  # 1. The strict policy on port A, and the VM.
  policy ~/strict.json b01f2-strict "$(cat ~/port-a)"
  cli policy-add policy add -f ~/strict.json
  printf "{\"apiVersion\":\"koala.dev/v1alpha1\",\"kind\":\"VirtualMachine\",\"spec\":{\"name\":\"agent\",\"mode\":\"environment\",\"profile\":\"lean\",\"image\":{\"kind\":\"oci\",\"reference\":\"%s/tools/busybox:v1\",\"platform\":\"linux/amd64\"},\"resources\":{\"vcpus\":1,\"memoryMiB\":512,\"diskMiB\":1024},\"network\":{\"internet\":false,\"allow\":[{\"kind\":\"broker\",\"name\":\"api\",\"policy\":\"b01f2-strict\"}],\"publish\":[]},\"secrets\":[]}}" \
    "$REGISTRY" >~/agent.json
  cli create create -f ~/agent.json --wait
  cli start start agent --wait --timeout 300

  # 2. One allowed request, five refused (the embeddings twice).
  ask before-chat-a POST /v1/chat/completions "{\"model\":\"model-a\",\"marker\":\"m-b01f2\"}"
  ask before-embeddings POST /v1/embeddings "{\"input\":\"secret-body-text\"}"
  ask before-embeddings-2 POST /v1/embeddings "{\"input\":\"secret-body-text\"}"
  ask before-models-limit GET "/v1/models?limit=5"
  ask before-chat-b POST /v1/chat/completions "{\"model\":\"model-b\"}"
  ask before-item-1234 GET /v1/items/1234
  broker_pid >"$EV/broker/pid-before.txt"
  api refusals-before /v1/broker/policies/b01f2-strict/refusals
  cli suggest-before --json policy suggest b01f2-strict

  # 3. A policy on a new port: the planned restart.
  policy ~/second.json b01f2-second "$(cat ~/port-b)"
  cli policy-add-second policy add -f ~/second.json
  for _ in $(seq 40); do p=$(broker_pid); [ -n "$p" ] && [ "$p" != "$(cat "$EV/broker/pid-before.txt")" ] && break; sleep 0.25; done
  broker_pid >"$EV/broker/pid-planned.txt"
  api refusals-planned /v1/broker/policies/b01f2-strict/refusals
  cli suggest-planned --json policy suggest b01f2-strict
  cli suggest-planned-text policy suggest b01f2-strict
  ask planned-chat-a POST /v1/chat/completions "{\"model\":\"model-a\"}"
  ask planned-item-1234 GET /v1/items/1234
  api refusals-planned-2 /v1/broker/policies/b01f2-strict/refusals

  # 4. An unplanned exit: the broker killed.
  kill -9 "$(cat "$EV/broker/pid-planned.txt")"
  sleep 2
  api refusals-killed /v1/broker/policies/b01f2-strict/refusals
  ask killed-chat-a POST /v1/chat/completions "{\"model\":\"model-a\"}"
  for _ in $(seq 40); do p=$(broker_pid); [ -n "$p" ] && [ "$p" != "$(cat "$EV/broker/pid-planned.txt")" ] && break; sleep 0.25; done
  broker_pid >"$EV/broker/pid-killed.txt"
  api refusals-killed-2 /v1/broker/policies/b01f2-strict/refusals

  cli stop stop agent --wait --timeout 120
  cli rm rm agent
  systemctl --user stop koala-manager.service
  for role in supervisor worker hypervisor; do python3 ~/procs.py $role; done >"$EV/strays-after.txt"
' >"$OUT/phases.log" 2>&1

lsh_collect
docker cp "$NAME:/home/koala-test/ev" "$OUT/ev" >/dev/null
docker exec "$NAME" bash -c 'cat /root/upstream/capture-a.jsonl' >"$OUT/ev/broker/upstream-capture-a.jsonl" 2>/dev/null
python3 "$(dirname -- "$0")/validate_b01f2_linux.py" "$OUT/ev" | tee "$OUT/validator.stdout"
exit "${PIPESTATUS[0]}"
