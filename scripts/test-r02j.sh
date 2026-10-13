#!/bin/bash
# R02J: upgrade a temporary root from one preview to the next over a RUNNING
# networked VM, and check that C06A's helper packaging change carries over.
#   test-r02j.sh OLD_ARCHIVE NEW_ARCHIVE
# Under OLD: install, a volume, and a service VM (busybox httpd published on
# loopback, internet on) that serves and fetches. NEW must refuse to install
# while that VM runs, then install with --stop-vms. Under NEW: the version, the
# volume, manager.json naming KoalaNet.app, the VM restarted, serving and
# fetching, its helper App-Sandboxed (sandbox_check 1; the manager, as a control,
# 0), and deep JSON refused (R02G's check). Purges the temporary root at the end
# (a non-default root: the keychain is untouched).
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
OLD_ARCHIVE="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
NEW_ARCHIVE="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
cd "$ROOT"
E="$ROOT/.artifacts/r02j/evidence/$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
mkdir -p "$E/cases"
T="/tmp/koala-r02j-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-8)"
SOCKET="$(getconf DARWIN_USER_TEMP_DIR)koala/manager.sock"
echo "evidence: $E"

[[ ! -e "$HOME/Library/LaunchAgents/dev.koala.manager.plist" ]] || { echo "a Koala manager is installed; refusing" >&2; exit 2; }
KOALA=""
cleanup() {
  if [[ -n "$KOALA" ]]; then
    "$KOALA" system uninstall --root "$T/root" --purge --yes --stop-vms >"$E/cleanup.txt" 2>&1 || true
  fi
  rm -rf "$T"
}
trap cleanup EXIT

{ sw_vers; git rev-parse HEAD; shasum -a 256 "$OLD_ARCHIVE" "$NEW_ARCHIVE"; } >"$E/toolchain.txt" 2>&1
mkdir -p "$T/old" "$T/new"
tar -xzf "$OLD_ARCHIVE" -C "$T/old"
tar -xzf "$NEW_ARCHIVE" -C "$T/new"
OLD="$(ls -d "$T"/old/koala-*/bin/koala)"
NEW="$(ls -d "$T"/new/koala-*/bin/koala)"
# R02L: the versions come from the archives (preview.3 -> 4 for R02J, 4 -> 5 for R02L).
version_of() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$(dirname "$(dirname "$1")")/share/koala/install.json"; }
OLD_VERSION="$(version_of "$OLD")"; NEW_VERSION="$(version_of "$NEW")"
echo "$OLD_VERSION -> $NEW_VERSION" >"$E/versions.txt"

step() {  # NAME KOALA ARGS...
  local name="$1" koala="$2"; shift 2
  set +e; "$koala" "$@" </dev/null >"$E/cases/$name.out" 2>"$E/cases/$name.err"; echo $? >"$E/cases/$name.exit"; set -e
}
manager_pid() { launchctl print "gui/$(id -u)/dev.koala.manager" 2>/dev/null | awk '/^\tpid = /{print $3}'; }
sandboxed() {  # PID -> sandbox_check's answer (1 = sandboxed)
  python3 -c "import ctypes,sys;l=ctypes.CDLL('/usr/lib/system/libsystem_sandbox.dylib');print(l.sandbox_check(ctypes.c_int(int(sys.argv[1])),None,ctypes.c_int(0)))" "$1"
}
serve() {  # LABEL: the published page and the guest's internet fetch, read from the host
  local port
  port="$("$KOALA" inspect --json web 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["network"]["published"][0]["hostPort"])' 2>/dev/null || true)"
  echo "${port:-none}" >"$E/cases/$1-port.txt"
  for _ in $(seq 60); do curl -fsS "http://127.0.0.1:$port/ok" >"$E/cases/$1-ok.txt" 2>/dev/null && break; sleep 1; done
  curl -fsS "http://127.0.0.1:$port/page.html" 2>/dev/null | head -c 300 >"$E/cases/$1-page.txt" || true
}
cat >"$T/web.json" <<'JSON'
{"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
  "name": "web", "mode": "service", "profile": "lean",
  "image": {"kind": "oci", "reference": "docker.io/library/busybox:1.36", "platform": "linux/arm64"},
  "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
  "process": {"arguments": ["/bin/sh", "-c", "mkdir -p /tmp/w && (wget -q -O /tmp/w/page.html http://example.com && echo fetched >/tmp/w/ok || echo fetch-failed >/tmp/w/ok); exec busybox httpd -f -p 8080 -h /tmp/w"]},
  "network": {"internet": true, "allow": [], "publish": [{"protocol": "tcp", "hostPort": 0, "guestPort": 8080}]}}}
JSON

# --- preview.3: install, a volume, a running networked VM --------------------
KOALA="$OLD"
step old-version "$OLD" --version
step old-install "$OLD" --json system install --root "$T/root"
step old-volume "$OLD" --json volume create r02j-keep --size 128MiB
step old-create "$OLD" create -f "$T/web.json" --wait --timeout 600
step old-start "$OLD" start web --wait --timeout 600
serve old
grep '"networkHelper"' "$T/root/manager.json" >"$E/old-helper.txt" 2>/dev/null || true
manager_pid >"$E/pid-old.txt"

# --- preview.4 over it: refused while the VM runs, then --stop-vms -----------
KOALA="$NEW"
step new-version "$NEW" --version
step new-install-refused "$NEW" --json system install --root "$T/root"
step new-install "$NEW" --json system install --root "$T/root" --stop-vms
step new-info "$NEW" --json system info
step new-volumes "$NEW" --json volume list
grep '"networkHelper"' "$T/root/manager.json" >"$E/new-helper.txt" 2>/dev/null || true
manager_pid >"$E/pid-new.txt"

# --- the VM under preview.4: restart, serve, fetch, sandboxed helper ---------
step new-start "$NEW" start web --wait --timeout 600
serve new
HELPER="$(pgrep -f "$T/root/versions/.*/KoalaNet.app/Contents/MacOS/koala-net --production" | head -1 || true)"
echo "${HELPER:-none}" >"$E/helper-pid.txt"
[[ -n "$HELPER" ]] && sandboxed "$HELPER" >"$E/helper-sandboxed.txt" || echo none >"$E/helper-sandboxed.txt"
MPID="$(manager_pid)"; [[ -n "$MPID" ]] && sandboxed "$MPID" >"$E/manager-sandboxed.txt" || echo none >"$E/manager-sandboxed.txt"
pgrep -fl "koala-net" >"$E/helpers-all.txt" || true

# --- R02G's check: the new manager refuses deep JSON and stays up ------------
python3 -c 'import sys; open(sys.argv[1], "w").write("{\"name\":\"deep\",\"image\":" + "[" * 4096 + "]" * 4096 + "}")' "$E/deep.json"
set +e
curl --silent --show-error --max-time 30 --unix-socket "$SOCKET" -X POST -H 'Content-Type: application/json' \
  --data-binary "@$E/deep.json" --output "$E/cases/deep.json" --write-out '%{http_code}' \
  http://localhost/v1/vms >"$E/cases/deep.status" 2>"$E/cases/deep.err"
set -e
sleep 1
manager_pid >"$E/pid-after.txt"

step stop "$NEW" stop web --wait --timeout 300
step rm "$NEW" rm web --wait --timeout 300
step new-volume-rm "$NEW" --json volume rm r02j-keep
step uninstall "$NEW" --json system uninstall --root "$T/root" --purge --yes --stop-vms
KOALA=""
pgrep -u "$(id -u)" -f 'koala-manager' >"$E/managers-final.txt" || true
pgrep -u "$(id -u)" -f 'koala-net' >"$E/helpers-final.txt" || true
python3 scripts/validate_r02j.py "$E" "$OLD_VERSION" "$NEW_VERSION" | tee "$E/validator.txt"
