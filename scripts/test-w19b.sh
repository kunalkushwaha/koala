#!/bin/bash
# W19B: domain grants on a real development manager, run directly (the
# user's installed manager keeps dev.koala.manager), with a local registry.
# A busybox VM with the internet off and --domain example.com:80,443, and a
# control VM without; probes from inside each (DNS, HTTP, HTTPS through the
# TLS server name, a wrong Host, the bare address); the plan, inspect, a
# refused spec, the audit ledger; then a soak of HTTPS fetches through the
# grant while the helper's memory and the Mac's own internet are sampled.
# The validator prints one PASS/FAIL line per check and a RESULT line.
#   scripts/test-w19b.sh                 the run (20-minute soak), then the full swift test
#   KOALA_W19B_FAST=1 ...                the run with a 1-minute soak, no swift test
#   KOALA_W19B_SOAK_MINUTES=N            the soak's length
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
F08_TOOL="${KOALA_F08_TOOL:-$ROOT/.artifacts/f08/bin/koala-f08}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w19b/evidence/$STAMP"
BUILD="${KOALA_W19B_BUILD:-$ROOT/.artifacts/w19b-build}"
RUN="/tmp/koala-w19b-${TOKEN:0:8}"
PROBE_HOST="${KOALA_W19B_PROBE_HOST:-example.com}"
OTHER_HOST="${KOALA_W19B_OTHER_HOST:-example.net}"
SOAK_MINUTES="${KOALA_W19B_SOAK_MINUTES:-$([[ -n "${KOALA_W19B_FAST:-}" ]] && echo 1 || echo 20)}"
mkdir -p "$EVIDENCE/cli" "$EVIDENCE/soak" "$RUN/home"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w19b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w19b/swiftpm-module-cache"
REGISTRY_PID=""; MANAGER_PID=""
cleanup() {
  # The network helpers' stderr logs, wherever the manager put them, for a failed probe.
  mkdir -p "$EVIDENCE/network-logs"
  find "$RUN" -name '*.stderr.log' -exec cp {} "$EVIDENCE/network-logs/" \; 2>/dev/null || true
  [[ -n "$MANAGER_PID" ]] && kill -9 "$MANAGER_PID" >/dev/null 2>&1 || true
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -9 -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  pkill -9 -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM
# Leaked workers from other runs hold RAM and fail admission.
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-before.txt" || true
# The probe needs this Mac's own internet: record it, so a failure there isn't read as the VM's.
set +e
curl -s -o /dev/null -m 10 -w '%{http_code}\n' "http://$PROBE_HOST/" >"$EVIDENCE/host-probe.txt" 2>&1
echo "exit $?" >>"$EVIDENCE/host-probe.txt"
set -e

for product in koala-manager koala koala-job-volume-success-fixture koala-image-extractor; do
  swift build --build-system native --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt" | tail -1
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/w19b/go-cache" GOMODCACHE="$ROOT/.artifacts/w19b/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/versions/0.0.0-test/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
mkdir -p "$RUN/versions/0.0.0-test"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"
APP="$RUN/KoalaImageExtractor.app"; mkdir -p "$APP/Contents/MacOS"
cp "$REL/koala-image-extractor" "$APP/Contents/MacOS/"
cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>koala-image-extractor</string>
<key>CFBundleIdentifier</key><string>dev.koala.image-extractor</string><key>CFBundleName</key>
<string>KoalaImageExtractor</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string></dict></plist>
PLIST
codesign --force --sign - --timestamp=none --identifier dev.koala.image-extractor \
  --entitlements "$ROOT/Configuration/koala-image-extractor.entitlements" "$APP"
# The guest's exec-status helper: the validated guest tools' copy.
cp "${KOALA_W19B_HELPER:-$TOOLS/koala-exec-status}" "$RUN/helper"
shasum -a 256 "$RUN/helper" >"$EVIDENCE/guest-helper.txt"
# The guest's TLS client: busybox's own TLS fails against common servers
# ("bad MAC"), even outside Koala, so the probe image carries a static Go one.
mkdir -p "$RUN/probes"
GUEST_ARCH="$([[ "$(uname -m)" == arm64 || "$(uname -m)" == aarch64 ]] && echo arm64 || echo amd64)"
GOCACHE="$ROOT/.artifacts/w19b/go-cache" GOOS=linux GOARCH="$GUEST_ARCH" CGO_ENABLED=0 \
  go build -trimpath -o "$RUN/probes/koala-tlsprobe" "$SCRIPT_DIR/fixtures/koala-tlsprobe.go"
shasum -a 256 "$RUN/probes/koala-tlsprobe" >"$EVIDENCE/tlsprobe.txt"
# Lean guests only: check the F08 runtime rather than rebuild it.
"$F08_TOOL" validate --artifact-dir "$F08" >"$EVIDENCE/f08-validate.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
"$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --probes "$RUN/probes" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
path, pin, helper = sys.argv[1:4]
config = json.load(open(path)); config["registryLeafSHA256"] = pin; config["networkHelper"] = helper
json.dump(config, open(path, "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

IMAGE="$REGISTRY/tools/probes:v1"
start_manager() {
  "$MANAGER" --config "$RUN/manager.json" >>"$EVIDENCE/manager.log" 2>&1 &
  MANAGER_PID=$!
  for _ in $(seq 120); do [[ -S "$SOCK" ]] && curl -s --unix-socket "$SOCK" http://koala/v1/system >/dev/null && return 0; sleep 0.5; done
  echo "manager not ready" >&2; return 1
}
stop_manager() {
  [[ -n "$MANAGER_PID" ]] || return 0
  kill -TERM "$MANAGER_PID" 2>/dev/null || true; wait "$MANAGER_PID" 2>/dev/null || true; MANAGER_PID=""
  rm -f "$SOCK"
}
cli() {  # NAME ARGS...: the real CLI, with a private home; stdin from /dev/null
  local name="$1"; shift
  set +e
  HOME="$RUN/home" CFFIXED_USER_HOME="$RUN/home" "$KOALA" --socket "$SOCK" "$@" \
    </dev/null >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
in_vm() {  # NAME VM ARGS...: busybox in the VM
  local name="$1" vm="$2"; shift 2
  cli "$name" exec "$vm" -- /bin/busybox "$@"
}
tls() {  # NAME VM ARGS...: the TLS probe in the VM
  local name="$1" vm="$2"; shift 2
  cli "$name" exec "$vm" -- /usr/local/bin/koala-tlsprobe "$@"
}
wait_pressure() {
  for _ in $(seq 120); do [[ "$(sysctl -n kern.memorystatus_vm_pressure_level)" == 1 ]] && return 0; sleep 1; done
}
snapshot() {  # NAME: a consistent copy of the state database
  sqlite3 "$RUN/roots/state/state.sqlite3" ".backup '$EVIDENCE/$1.sqlite3'"
  sqlite3 "$EVIDENCE/$1.sqlite3" 'PRAGMA journal_mode=DELETE;' >/dev/null
}

# Help and usage errors need no manager.
cli help create --help
cli refuse-internet create x --image "$IMAGE" --domain "$PROBE_HOST"
cli refuse-name create x --image "$IMAGE" --no-internet --domain localhost
cli refuse-run run --image "$IMAGE" --domain "$PROBE_HOST" -- true
# W19B F1: a public suffix is refused before anything is created.
cli refuse-suffix create x --image "$IMAGE" --no-internet --domain '*.co.uk'
cli refuse-suffix-below create x --image "$IMAGE" --no-internet --domain '*.amazonaws.com'

start_manager
wait_pressure
cli create-dom create dom --image "$IMAGE" --mode service --no-internet --domain "$PROBE_HOST:80,443" \
  --wait --timeout 300 -- /bin/busybox sleep 7200
cli start-dom start dom --wait --timeout 300
cli inspect-dom inspect dom
cli inspect-dom-json --json inspect dom
# A VM definition with a domain grant and the internet on is refused.
printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"bad","mode":"service","image":{"kind":"oci","reference":"%s","platform":"linux/arm64"},"network":{"internet":true,"allow":[{"kind":"domain","name":"%s","ports":[443]}],"publish":[]},"process":{"arguments":["/bin/busybox","sleep","60"]}}}' \
  "$IMAGE" "$PROBE_HOST" >"$RUN/bad.json"
cli refuse-spec create -f "$RUN/bad.json"
printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"badsuffix","mode":"service","image":{"kind":"oci","reference":"%s","platform":"linux/arm64"},"network":{"internet":false,"allow":[{"kind":"domain","name":"*.github.io","ports":[443]}],"publish":[]},"process":{"arguments":["/bin/busybox","sleep","60"]}}}' \
  "$IMAGE" >"$RUN/badsuffix.json"
cli refuse-spec-suffix create -f "$RUN/badsuffix.json"
cli list-after-suffix --json list

# The probes, from inside the VM with the grant. Domain grants are TLS
# only (W19A, the Linux review of #462): plain HTTP is refused even to the
# granted host, on a granted port.
in_vm dns-granted dom nslookup "$PROBE_HOST"
in_vm dns-other dom nslookup "$OTHER_HOST"
in_vm http-granted dom wget -q -T 10 -O /dev/null "http://$PROBE_HOST/"
tls https-granted dom "$PROBE_HOST"
in_vm http-other dom wget -q -T 10 -O /dev/null "http://$OTHER_HOST/"
in_vm http-wrong-host dom wget -q -T 10 -O /dev/null --header "Host: $OTHER_HOST" "http://$PROBE_HOST/"
ADDRESS="$(python3 -c 'import re,sys; t=open(sys.argv[1]).read().split("Name:",1)[-1]; m=re.findall(r"Address(?: \d+)?:\s*(\d+\.\d+\.\d+\.\d+)", t); print(m[0] if m else "")' "$EVIDENCE/cli/dns-granted.out")"
echo "$ADDRESS" >"$EVIDENCE/granted-address.txt"
in_vm http-address dom wget -q -T 10 -O /dev/null "http://$ADDRESS/"
in_vm https-address-busybox dom wget -q -T 10 --no-check-certificate -O /dev/null "https://$ADDRESS/"
tls https-no-sni dom -addr "$ADDRESS" -sni - "$PROBE_HOST"
tls https-sni-other dom -addr "$ADDRESS" -sni "$OTHER_HOST" "$OTHER_HOST"
tls https-granted-port80 dom -port 80 "$PROBE_HOST"
tls https-granted-again dom "$PROBE_HOST"

# The control: the internet off and no domain grant.
wait_pressure
cli create-ctl create ctl --image "$IMAGE" --mode service --no-internet --wait --timeout 300 -- /bin/busybox sleep 7200
cli start-ctl start ctl --wait --timeout 300
in_vm ctl-dns ctl nslookup "$PROBE_HOST"
tls ctl-https ctl "$PROBE_HOST"
tls ctl-https-address ctl -addr "$ADDRESS" "$PROBE_HOST"
cli stop-ctl stop ctl --wait --timeout 300

# The soak: one HTTPS fetch through the grant every 2 s; the helper's memory
# and the Mac's own reach to the host are sampled every 20 s.
NET_PID="$(pgrep -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net" | head -1 || true)"
echo "$NET_PID" >"$EVIDENCE/soak/net-pid.txt"
(
  for sample in $(seq 0 $((SOAK_MINUTES * 3))); do
    rss="$(ps -o rss= -p "$NET_PID" 2>/dev/null | tr -d ' ' || true)"
    host="$(curl -s -o /dev/null -m 10 -w '%{http_code}' "https://$PROBE_HOST/" || true)"
    echo "$sample ${rss:-gone} ${host:-000}" >>"$EVIDENCE/soak/samples.txt"
    sleep 20
  done
) &
SAMPLER=$!
SECONDS_TOTAL=$((SOAK_MINUTES * 60))
in_vm soak dom sh -c "end=\$((\$(/bin/busybox date +%s) + $SECONDS_TOTAL)); ok=0; fail=0; while [ \$(/bin/busybox date +%s) -lt \$end ]; do if /usr/local/bin/koala-tlsprobe $PROBE_HOST >/dev/null; then ok=\$((ok+1)); else fail=\$((fail+1)); echo \"fail at \$(/bin/busybox date +%s)\"; fi; /bin/busybox sleep 2; done; echo ok=\$ok fail=\$fail"
kill "$SAMPLER" 2>/dev/null || true; wait "$SAMPLER" 2>/dev/null || true
cli stats-dom --json stats dom

cli stop-dom stop dom --wait --timeout 300
sleep 2
snapshot state-after
stop_manager
pgrep -fl 'koala-manager worker --run-dir|koala-net --production' >"$EVIDENCE/strays-after.txt" || true

python3 "$SCRIPT_DIR/validate_w19b.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
printf '%s\n' "$EVIDENCE"; [[ -n "${KOALA_W19B_FAST:-}" ]] && exit 0
swift test --build-system native --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
(cd "$ROOT/NetworkHelper" && go test ./...) >"$EVIDENCE/go-test.txt" 2>&1
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w19b.sh"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sqlite3' -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
