#!/bin/bash
# C06A: a packaged install runs a service VM that fetches over the internet
# and serves the result on a published loopback port.
set -euo pipefail
# Usage: test-c06a-network.sh PACKAGE-DIR EVIDENCE-DIR (a package-release.sh output)
PKG="$1"; E="$2"; mkdir -p "$E"
T="/tmp/koala-c06a-pkg-$(uuidgen | cut -c1-8)"
[[ ! -e "$HOME/Library/LaunchAgents/dev.koala.manager.plist" ]] || { echo "a manager is installed; refusing" >&2; exit 2; }
mkdir -p "$T/payload"; tar -xzf "$PKG"/koala-*-darwin-arm64.tar.gz -C "$T/payload"
K="$(ls -d "$T"/payload/koala-*)/bin/koala"
cleanup() { "$K" system uninstall --root "$T/root" --purge --yes --stop-vms >"$E/uninstall.txt" 2>&1 || true; rm -rf "$T"; }
trap cleanup EXIT
"$K" system install --root "$T/root" >"$E/install.txt" 2>&1
grep networkHelper "$T/root/manager.json" >"$E/manager-helper.txt"
cat >"$T/web.json" <<'JSON'
{"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
  "name": "c06a-web", "mode": "service", "profile": "lean",
  "image": {"kind": "oci", "reference": "docker.io/library/busybox:1.36", "platform": "linux/arm64"},
  "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
  "process": {"arguments": ["/bin/sh", "-c", "mkdir -p /tmp/w && (wget -q -O /tmp/w/page.html http://example.com && echo fetched >/tmp/w/ok || echo fetch-failed >/tmp/w/ok); exec busybox httpd -f -p 8080 -h /tmp/w"]},
  "network": {"internet": true, "publish": [{"protocol": "tcp", "hostPort": 18080, "guestPort": 8080}]}}}
JSON
"$K" create -f "$T/web.json" --wait --timeout 600 >"$E/create.txt" 2>&1
"$K" start c06a-web --wait >"$E/start.txt" 2>&1
for _ in $(seq 60); do curl -fsS http://127.0.0.1:18080/ok >"$E/ok.txt" 2>/dev/null && break; sleep 1; done
curl -fsS http://127.0.0.1:18080/page.html | head -c 300 >"$E/page.txt" || true
P=$(pgrep -f "$T/root/versions/.*/KoalaNet.app/Contents/MacOS/koala-net --production" | head -1 || true)
echo "helper pid ${P:-none}" >"$E/helper.txt"
[[ -n "$P" ]] && python3 -c "import ctypes,sys;l=ctypes.CDLL('/usr/lib/system/libsystem_sandbox.dylib');print('sandboxed',l.sandbox_check(ctypes.c_int(int(sys.argv[1])),None,ctypes.c_int(0)))" "$P" >>"$E/helper.txt"
"$K" logs c06a-web >"$E/logs.txt" 2>&1 || true
"$K" stop c06a-web --wait >"$E/stop.txt" 2>&1 || true
cat "$E/manager-helper.txt" "$E/ok.txt" "$E/helper.txt"; head -c 120 "$E/page.txt"; echo
