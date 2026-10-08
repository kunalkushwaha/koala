#!/bin/bash
# W06C2: the secret-free broker path on real lean and full guests: an agent
# VM with secrets: [] and one host-service grant reaches only its broker,
# with no Keychain lookup, no delivery descriptor and no guest secret artifact.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w06c2/evidence/$STAMP"
BUILD="${KOALA_W06C2_BUILD:-$ROOT/.artifacts/w02c/build}"
STAGING="$ROOT/.artifacts/w06c2/r/${TOKEN:0:8}"
mkdir -p "$EVIDENCE" "$STAGING"
chmod 700 "$EVIDENCE" "$STAGING"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w06c2/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w06c2/swiftpm-module-cache"
RUNTIME_ROOT=""
cleanup() {
  pkill -f -- "--run-dir /tmp/koala-w06b-" >/dev/null 2>&1 || true
  docker rm -f "koala-w06c2-extract-${TOKEN:0:8}" >/dev/null 2>&1 || true
  if [[ -n "$RUNTIME_ROOT" && "$RUNTIME_ROOT" == /tmp/koala-w06b-* ]]; then rm -rf "$RUNTIME_ROOT"; fi
}
trap cleanup EXIT INT TERM

# The suite boots guests (W06C2 shares the fixture): current helpers and image.
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w06c2-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker create --name "koala-w06c2-extract-${TOKEN:0:8}" koala-w06c2-guest-builder >/dev/null
docker cp "koala-w06c2-extract-${TOKEN:0:8}:/koala-exec-status" "$STAGING/koala-exec-status"
docker cp "koala-w06c2-extract-${TOKEN:0:8}:/koala-transfer" "$STAGING/koala-transfer"
docker rm -f "koala-w06c2-extract-${TOKEN:0:8}" >/dev/null

for filter in KoalaSecretsTests KoalaImageTests KoalaManagerTests; do
  swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    --filter "$filter" --no-parallel 2>&1 | tee "$EVIDENCE/$filter.txt"
done
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-secret-delivery-fixture 2>&1 | tee "$EVIDENCE/release-build.txt"
BIN="$STAGING/koala-secret-delivery-fixture"
cp "$BUILD/arm64-apple-macosx/release/koala-secret-delivery-fixture" "$BIN"
chmod 700 "$BIN"
codesign --force --sign - --identifier dev.koala.secret-delivery-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$BIN"
codesign --verify --strict --verbose=4 "$BIN" 2>"$EVIDENCE/codesign-verify.txt"

# The signed production network helper (S01B2A/S01C1 sessions).
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$STAGING/koala-net" ./cmd/koala-net
chmod 700 "$STAGING/koala-net"
# C06A: the provider requires the App Sandbox, which needs a bundle.
bash "$ROOT/scripts/koala-net-app.sh" "$STAGING/koala-net" "$STAGING/KoalaNet.app"

# The test broker and an ungranted listener, both tracing every request.
python3 - "$STAGING/broker.json" "$EVIDENCE/broker-trace.jsonl" <<'PY' &
import http.server, json, sys, threading, time
ready, trace = sys.argv[1], sys.argv[2]
lock = threading.Lock()
def serve(name, body):
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            with lock, open(trace, "a") as handle:
                handle.write(json.dumps({"listener": name, "peer": self.client_address[0], "path": self.path,
                                         "at": time.time()}) + "\n")
            self.send_response(200); self.end_headers(); self.wfile.write(body)
        def log_message(self, *a): pass
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.server_address[1]
json.dump({"broker": serve("broker", b"broker-ok"), "other": serve("other", b"ungranted")}, open(ready, "w"))
threading.Event().wait()
PY
BROKER_PID=$!
trap 'kill $BROKER_PID 2>/dev/null; cleanup' EXIT INT TERM
for _ in $(seq 50); do [[ -s "$STAGING/broker.json" ]] && break; sleep 0.1; done
cp "$STAGING/broker.json" "$EVIDENCE/broker-ports.json"
: >"$EVIDENCE/broker-trace.jsonl"
BROKER_PORT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["broker"])' "$STAGING/broker.json")"
OTHER_PORT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["other"])' "$STAGING/broker.json")"

KOALA_W06C2_BROKER_PORT="$BROKER_PORT" KOALA_W06C2_OTHER_PORT="$OTHER_PORT" \
  "$BIN" broker "$EVIDENCE/broker" "$F02" "$F08" "$STAGING/koala-exec-status" "$STAGING/koala-transfer" \
  "$STAGING/KoalaNet.app/Contents/MacOS/koala-net" 2>&1 | tee "$EVIDENCE/suite.stdout"
RUNTIME_ROOT="$(cat "$EVIDENCE/broker/runtime-root.txt")"
pgrep -f -- "$STAGING/KoalaNet.app/Contents/MacOS/koala-net --production" >"$EVIDENCE/helpers-after.txt" || true
python3 "$SCRIPT_DIR/validate_w06c2.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
cleanup
find "$EVIDENCE/broker" -path '*/scratch/*' \( -name 'writable.ext4' -o -name 'root.ext4' \) -delete

[[ -n "${KOALA_W06C2_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
# The fixture's shared suite (W06B1/W06B2 cases) and W06A, C03, W01C.
"$SCRIPT_DIR/test-w06b1.sh" >"$EVIDENCE/w06b1-regression.txt" 2>&1
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  --no-parallel 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release 2>&1 | tee "$EVIDENCE/full-release-build.txt" | tail -2
python3 "$SCRIPT_DIR/generate-f10-contracts.py" --check | tee "$EVIDENCE/contract-check.txt"
bash -n "$SCRIPT_DIR/test-w06c2.sh"
PYTHONPYCACHEPREFIX="$ROOT/.artifacts/w06c2/pycache" python3 -m py_compile "$SCRIPT_DIR/validate_w06c2.py"
git -C "$ROOT" diff --check
printf 'static checks: pass\n' >"$EVIDENCE/static-checks.txt"
sw_vers >"$EVIDENCE/sw-vers.txt"
find "$EVIDENCE" -type f ! -name sha256-manifest.txt -print0 | sort -z | \
  xargs -0 shasum -a 256 >"$EVIDENCE/sha256-manifest.txt"
trap - EXIT INT TERM
printf '%s\n' "$EVIDENCE"
