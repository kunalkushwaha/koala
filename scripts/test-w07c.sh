#!/bin/bash
# W07C: production CLI journeys against the launchd-installed manager
# (test installation of dev.koala.manager): file/flag creation compared
# with curl, restart during wait, stale ETag, collisions, runtime update,
# failed boot and rollback, terminal and pipeline output.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w07c/evidence/$STAMP"
BUILD="${KOALA_W07C_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w07c-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w07c/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w07c/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
INSTALLED=""
REGISTRY_PID=""
cleanup() {
  if [[ -n "$INSTALLED" ]]; then launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; fi
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

for product in koala-manager koala koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
codesign -d --entitlements :- "$MANAGER" >"$EVIDENCE/manager-entitlements.plist" 2>/dev/null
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
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w07c-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w07c-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w07c-${TOKEN:0:8}" koala-w07c-guest-builder >/dev/null
docker cp "koala-w07c-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
docker rm -f "koala-w07c-${TOKEN:0:8}" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
"$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

# Local test registry (C04 fixture) pinned by leaf certificate.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
python3 - "$RUN/manager.json" "$CERT_SHA" <<'PY'
import json, sys
path, pin = sys.argv[1], sys.argv[2]
config = json.load(open(path)); config["registryLeafSHA256"] = pin
json.dump(config, open(path, "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

# The test installation (R02 owns real installation).
python3 - "$PLIST" "$MANAGER" "$RUN/manager.json" "$EVIDENCE/launchd-manager.log" <<'PY'
import plistlib, sys
plist, manager, config, log = sys.argv[1:5]
with open(plist, "wb") as handle:
    plistlib.dump({"Label": "dev.koala.manager", "ProgramArguments": [manager, "--config", config],
                   "RunAtLoad": False, "KeepAlive": False, "AbandonProcessGroup": True,
                   "ProcessType": "Interactive", "StandardErrorPath": log}, handle)
PY
chmod 644 "$PLIST"
launchctl bootstrap "gui/$(id -u)" "$PLIST"
INSTALLED=1

cli() {
  local name="$1"; shift
  set +e
  "$KOALA" --socket "$SOCK" "$@" >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
call() {
  local name="$1" method="$2" path="$3" body="${4:-}"; shift 4 || shift $#
  local args=(-s -o "$EVIDENCE/api/$name.json" -D "$EVIDENCE/api/$name.headers" -w '%{http_code}'
              --unix-socket "$SOCK" -X "$method")
  for header in "$@"; do args+=(-H "$header"); done
  if [[ -n "$body" ]]; then args+=(-H 'Content-Type: application/json' --data-binary "$body"); fi
  curl "${args[@]}" "http://koala$path" >"$EVIDENCE/api/$name.status"
}
jf() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))$2)" "$1"; }
wait_op() {
  for _ in $(seq 600); do
    call "$1" GET "/v1/operations/$2"
    case "$(jf "$EVIDENCE/api/$1.json" '["state"]')" in succeeded|failed|cancelled) return 0;; esac
    sleep 0.5
  done
}
disk() { stat -f '%d:%i' "$RUN/roots/storage/vms/$1/writable.ext4" 2>/dev/null || echo absent; }
cp "$RUN/runtimes.json" "$EVIDENCE/runtimes.json"
FULL_UPDATE="$(jf "$RUN/runtimes.json" '["fullUpdate"]')"
FULL_FAILED="$(jf "$RUN/runtimes.json" '["fullFailed"]')"

cli start system start --timeout 120

# File and flag journeys, each compared with the same spec through curl.
printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"full-file","mode":"environment","image":{"kind":"catalog","reference":"fixture-full","platform":"linux/arm64"}}}' >"$RUN/full.json"
cli full-file create -f "$RUN/full.json" --wait
call full-curl POST /v1/vms '{"name":"full-curl","mode":"environment","image":{"kind":"catalog","reference":"fixture-full","platform":"linux/arm64"}}' 'Idempotency-Key: full-curl-1'
wait_op full-curl-op "$(jf "$EVIDENCE/api/full-curl.json" '["operationId"]')"
# A lost receipt: the same keyed request returns the original operation.
call full-curl-replay POST /v1/vms '{"name":"full-curl","mode":"environment","image":{"kind":"catalog","reference":"fixture-full","platform":"linux/arm64"}}' 'Idempotency-Key: full-curl-1'
cli full-flags create full-flags --image catalog:fixture-full --wait
cli lean-flags create lean-flags --image "$REGISTRY/prepared/demo:v1" --profile lean --cpus 1 --memory 512 --disk 1024 --wait --timeout 300
call lean-curl POST /v1/vms "{\"name\":\"lean-curl\",\"mode\":\"environment\",\"profile\":\"lean\",\"image\":{\"kind\":\"oci\",\"reference\":\"$REGISTRY/prepared/demo:v1\",\"platform\":\"linux/arm64\"},\"resources\":{\"vcpus\":1,\"memoryMiB\":512,\"diskMiB\":1024}}" 'Idempotency-Key: lean-curl-1'
wait_op lean-curl-op "$(jf "$EVIDENCE/api/lean-curl.json" '["operationId"]')"
for vm in full-file full-curl full-flags lean-flags lean-curl; do cli "inspect-$vm" --json inspect "$vm"; done
cli lean-start start lean-flags --wait --timeout 300
cli lean-stop stop lean-flags --wait

# A lean job through the public jobs API (the CLI's run command is W09A);
# the registry busybox image carries a shell, the demo image does not.
call job POST /v1/jobs "{\"name\":\"lean-job\",\"mode\":\"job\",\"profile\":\"lean\",\"image\":{\"kind\":\"oci\",\"reference\":\"$REGISTRY/tools/busybox:v1\",\"platform\":\"linux/arm64\"},\"resources\":{\"vcpus\":1,\"memoryMiB\":512,\"diskMiB\":1024},\"process\":{\"arguments\":[\"/bin/sh\",\"-c\",\"exit 0\"]}}" 'Idempotency-Key: job-1'
wait_op job-op "$(jf "$EVIDENCE/api/job.json" '["operationId"]')"
call job-exec GET "/v1/executions/$(jf "$EVIDENCE/api/job-op.json" '["result"]["executionId"]')"

# Refusals.
cli collision create -f "$RUN/full.json" --wait
cli bad-pair create bad-pair --catalog fixture-full --profile lean --wait
call bad-pair-oci POST /v1/vms "{\"name\":\"bad-oci\",\"mode\":\"environment\",\"profile\":\"full\",\"image\":{\"kind\":\"oci\",\"reference\":\"fixture/lean\",\"platform\":\"linux/arm64\"}}"
wait_op bad-pair-oci-op "$(jf "$EVIDENCE/api/bad-pair-oci.json" '["operationId"]')"
call stale-start POST "/v1/vms/$(jf "$EVIDENCE/cli/inspect-full-file.out" '["id"]')/start" '{}' 'If-Match: "k1.stale"'
call stale-spec PUT "/v1/vms/$(jf "$EVIDENCE/cli/inspect-full-file.out" '["id"]')/spec" '{"name":"full-file","mode":"environment","image":{"kind":"catalog","reference":"fixture-full","platform":"linux/arm64"}}' 'If-Match: "k1.stale"'

# The manager is killed during start --wait; the same operation completes.
FULL_ID="$(jf "$EVIDENCE/cli/inspect-full-file.out" '["id"]')"
DISK_BEFORE="$(disk "$FULL_ID")"
set +e
"$KOALA" --socket "$SOCK" start full-file --wait --timeout 900 >"$EVIDENCE/cli/restart-wait.out" 2>"$EVIDENCE/cli/restart-wait.err" &
WAITER=$!
# Kill once the worker exists and the guest is still booting.
for _ in $(seq 300); do pgrep -f -- "--run-dir $RUN/rt/" >/dev/null && break; sleep 0.1; done
sleep 1
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-before-kill.txt" || true
launchctl kill SIGKILL "$JOB"
sleep 2
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-after-kill.txt" || true
"$KOALA" --socket "$SOCK" system start --timeout 120 >"$EVIDENCE/cli/restart-start.out" 2>&1
wait "$WAITER"; echo $? >"$EVIDENCE/cli/restart-wait.exit"
set -e
cli after-restart --json inspect full-file
# The keyed start replays after the restart without a second run.
call start-key POST "/v1/vms/$FULL_ID/start" '{}' 'Idempotency-Key: start-key-1'
call start-key-replay POST "/v1/vms/$FULL_ID/start" '{}' 'Idempotency-Key: start-key-1'

# Runtime: stopped-only update, failed boot, explicit rollback.
cli update-running runtime update full-file --bundle "$FULL_UPDATE" --wait
cli stop-1 stop full-file --wait --timeout 300
cli update runtime update full-file --bundle "$FULL_UPDATE" --wait --timeout 300
cli start-updated start full-file --wait --timeout 900
cli inspect-updated --json inspect full-file
cli stop-2 stop full-file --wait --timeout 300
cli update-failed runtime update full-file --bundle "$FULL_FAILED" --wait --timeout 300
cli start-failed start full-file --wait --timeout 900
cli inspect-failed --json inspect full-file
cli rollback runtime update full-file --bundle "$FULL_UPDATE" --rollback --wait --timeout 300
cli start-rollback start full-file --wait --timeout 900
cli inspect-rollback --json inspect full-file
cli export inspect full-file --export
DISK_AFTER="$(disk "$FULL_ID")"
printf '%s\n%s\n' "$DISK_BEFORE" "$DISK_AFTER" >"$EVIDENCE/disk-identity.txt"
cli stop-3 stop full-file --wait --timeout 300

# Terminal and pipeline rendering of the same listing.
script -q "$EVIDENCE/cli/list-tty.raw" "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 || true
"$KOALA" --socket "$SOCK" list >"$EVIDENCE/cli/list-pipe.out" 2>"$EVIDENCE/cli/list-pipe.err"
# Untrusted text in an error is escaped on a terminal and in a pipeline.
HOSTILE="$(printf 'no\033]0;owned\007such')"
script -q "$EVIDENCE/cli/hostile-tty.raw" "$KOALA" --socket "$SOCK" inspect "$HOSTILE" >/dev/null 2>&1 || true
cli hostile-pipe inspect "$HOSTILE"
cli list-json --json list
call list-curl GET "/v1/vms?limit=200"

for vm in full-file full-curl full-flags lean-flags lean-curl; do cli "rm-$vm" rm "$vm" --wait --timeout 300; done
cli stop-final system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
sleep 1
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
sqlite3 "$RUN/roots/state/state.sqlite3" ".backup '$EVIDENCE/state.sqlite3'"

python3 "$SCRIPT_DIR/validate_w07c.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
printf "%s\n" "$EVIDENCE"; [[ -n "${KOALA_W07C_QUICK:-}" ]] && exit 0
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt"
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w07c.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w07c/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w07c.py"
git -C "$ROOT" diff --check
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt ! -name '*.sqlite3*' -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
printf '%s\n' "$EVIDENCE"
