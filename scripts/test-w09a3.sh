#!/bin/bash
# W09A3: `koala registry login|logout` and `koala secret set|inspect|rm`
# through the real CLI and the production routes (ImageControlRoutes,
# NamedSecretRoutes) as mounted by the C03 and W06A fixtures, which store
# into a temporary file keychain; the user's Keychain is never touched.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
EVIDENCE="$ROOT/.artifacts/w09a3/evidence/$STAMP"
BUILD="${KOALA_W09A3_BUILD:-$ROOT/.artifacts/w02c/build}"
RUNTIME="$(mktemp -d /tmp/koala-w09a3.XXXXXX)"
mkdir -p "$EVIDENCE/cases" "$RUNTIME/img" "$RUNTIME/sec"
chmod 700 "$EVIDENCE" "$RUNTIME"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w09a3/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w09a3/swiftpm-module-cache"
PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; done
  rm -rf "$RUNTIME"
}
trap cleanup EXIT

for product in koala koala-image-fixture koala-secrets-fixture; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
KOALA="$REL/koala"

# Canaries live outside the evidence tree; the validator scans for them.
python3 - "$RUNTIME" <<'PY'
import json, os, secrets, sys
runtime = sys.argv[1]
values = {
    "registry-password": b"c03-super-secret",  # what the registry fixture accepts
    "secret-binary": b"w09a3-bin-" + secrets.token_bytes(40) + b"\n",
    "secret-prompted": ("w09a3-typed-" + secrets.token_hex(20)).encode(),
    "inline-option": ("w09a3-inline-" + secrets.token_hex(12)).encode(),
}
for name, value in values.items():
    open(os.path.join(runtime, name), "wb").write(value)
open(os.path.join(runtime, "password-line"), "wb").write(values["registry-password"] + b"\n")
open(os.path.join(runtime, "oversize"), "wb").write(b"x" * (64 * 1024 + 1))
open(os.path.join(runtime, "empty"), "wb").close()
json.dump({name: value.hex() for name, value in values.items()},
          open(os.path.join(runtime, "canaries.json"), "w"))
PY

# The C03 TLS registry fixture (its audit logs Authorization, so it stays in RUNTIME).
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUNTIME/key.pem" -out "$RUNTIME/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUNTIME/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUNTIME/cert.pem" --key "$RUNTIME/key.pem" \
  --ready "$RUNTIME/registry.json" --audit "$RUNTIME/registry-audit.jsonl" \
  >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
PIDS+=($!)
for _ in $(seq 250); do [[ -f "$RUNTIME/registry.json" ]] && break; sleep 0.02; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUNTIME/registry.json")"

IMG_SOCK="$RUNTIME/img/koala.sock"
start_images() {  # GENERATION: a fresh image cache and file keychain
  rm -f "$RUNTIME/img.ready" "$IMG_SOCK"
  "$REL/koala-image-fixture" serve "$RUNTIME/img-state-$1" "$RUNTIME/img-images-$1" "$IMG_SOCK" "$(id -u)" 8 \
    "$RUNTIME/img.ready" "$CERT_SHA" "$RUNTIME/img-$1.keychain-db" \
    >"$EVIDENCE/image-fixture-$1.stdout" 2>"$EVIDENCE/image-fixture-$1.stderr" &
  IMG_PID=$!
  PIDS+=($IMG_PID)
  for _ in $(seq 250); do [[ -f "$RUNTIME/img.ready" ]] && break; sleep 0.02; done
}
start_images 1
SEC_SOCK="$RUNTIME/sec/koala.sock"
SEC_KEYCHAIN="$RUNTIME/secrets.keychain-db"; SEC_PASSWORD="koala-w09a3-fixture"
env -i PATH=/usr/bin:/bin TMPDIR="$RUNTIME" "$REL/koala-secrets-fixture" serve "$SEC_SOCK" "$(id -u)" \
  "$RUNTIME/sec.ready" "$SEC_KEYCHAIN" "$SEC_PASSWORD" create \
  >"$EVIDENCE/secrets-fixture.stdout" 2>"$EVIDENCE/secrets-fixture.stderr" &
PIDS+=($!)
for _ in $(seq 250); do [[ -f "$RUNTIME/img.ready" && -f "$RUNTIME/sec.ready" ]] && break; sleep 0.02; done

kcase() {  # NAME SOCKET STDIN -- ARGS...
  local name="$1" socket="$2" input="$3"; shift 4
  set +e
  "$KOALA" --socket "$socket" "$@" <"$input" >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"
  set -e
}
prompted() {  # NAME SOCKET INPUT PROMPT -- ARGS...
  local name="$1" socket="$2" input="$3" prompt="$4"; shift 5
  python3 "$SCRIPT_DIR/pty_prompt_driver.py" "$EVIDENCE/cases/$name.json" "$input" "$prompt" -- \
    "$KOALA" --socket "$socket" "$@"
}
no_tty() {  # NAME SOCKET -- ARGS...: a new session has no controlling terminal
  local name="$1" socket="$2"; shift 3
  python3 - "$EVIDENCE/cases/$name" "$KOALA" --socket "$socket" "$@" <<'PY'
import subprocess, sys
out = sys.argv[1]
p = subprocess.run(sys.argv[2:], stdin=subprocess.DEVNULL, capture_output=True, start_new_session=True)
open(out + ".out", "wb").write(p.stdout); open(out + ".err", "wb").write(p.stderr)
open(out + ".exit", "w").write(f"{p.returncode}\n")
PY
}
login_id() { sed -n 's/.*registry login \([0-9a-f-]\{36\}\)$/\1/p' "$EVIDENCE/cases/$1.err" | head -1; }

# AC1: login from stdin, a private pull with it, logout, the pull refused.
kcase login-stdin "$IMG_SOCK" "$RUNTIME/password-line" -- registry login "$REGISTRY" --username developer --password-stdin --json
LOGIN="$(login_id login-stdin)"
kcase pull-private "$IMG_SOCK" /dev/null -- image pull "$REGISTRY/private/demo:v1" --registry-login "$LOGIN" --wait --timeout 120
kcase logout "$IMG_SOCK" /dev/null -- registry logout "$LOGIN"
kcase pull-after-logout "$IMG_SOCK" /dev/null -- image pull "$REGISTRY/private/demo:v1" --registry-login "$LOGIN" --wait --timeout 120
# The no-echo prompt, against an empty image cache so the pull must authenticate.
kill "$IMG_PID"; wait "$IMG_PID" 2>/dev/null || true
start_images 2
prompted login-prompt "$IMG_SOCK" "$RUNTIME/registry-password" "Password for" -- registry login "$REGISTRY" --username developer
python3 -c 'import json,re,sys;t=json.load(open(sys.argv[1]))["terminal"];m=re.search(r"registry login ([0-9a-f-]{36})",t);print(m.group(1) if m else "")' \
  "$EVIDENCE/cases/login-prompt.json" >"$EVIDENCE/cases/login-prompt.id"
PROMPT_LOGIN="$(cat "$EVIDENCE/cases/login-prompt.id")"
kcase pull-prompted "$IMG_SOCK" /dev/null -- image pull "$REGISTRY/private/demo:v1" --registry-login "$PROMPT_LOGIN" --wait --timeout 120
kcase logout-prompted "$IMG_SOCK" /dev/null -- registry logout "$PROMPT_LOGIN"

# AC2: set from stdin (exact bytes, trailing newline kept), check, replace by prompt, rm.
kcase set-stdin "$SEC_SOCK" "$RUNTIME/secret-binary" -- secret set build-token --value-stdin --json
set +e
"$REL/koala-secrets-fixture" check "$SEC_KEYCHAIN" "$SEC_PASSWORD" build-token <"$RUNTIME/secret-binary" \
  >"$EVIDENCE/cases/check-stdin.out" 2>"$EVIDENCE/cases/check-stdin.err"; echo $? >"$EVIDENCE/cases/check-stdin.exit"
set -e
kcase inspect-1 "$SEC_SOCK" /dev/null -- secret inspect build-token --json
kcase inspect-human "$SEC_SOCK" /dev/null -- secret inspect build-token
prompted set-prompt "$SEC_SOCK" "$RUNTIME/secret-prompted" "Value for secret" -- secret set build-token
set +e
"$REL/koala-secrets-fixture" check "$SEC_KEYCHAIN" "$SEC_PASSWORD" build-token <"$RUNTIME/secret-prompted" \
  >"$EVIDENCE/cases/check-prompt.out" 2>"$EVIDENCE/cases/check-prompt.err"; echo $? >"$EVIDENCE/cases/check-prompt.exit"
set -e
kcase inspect-2 "$SEC_SOCK" /dev/null -- secret inspect build-token --json
kcase rm "$SEC_SOCK" /dev/null -- secret rm build-token
kcase inspect-gone "$SEC_SOCK" /dev/null -- secret inspect build-token

# AC4: usage errors before any request, values never printed.
NOWHERE="$RUNTIME/none/koala.sock"
kcase usage-registry "$NOWHERE" /dev/null -- registry login https://r.example --username u --password-stdin
kcase usage-name "$NOWHERE" /dev/null -- secret set .hidden --value-stdin
kcase usage-inline "$NOWHERE" /dev/null -- registry login r.example --username u "--password=$(cat "$RUNTIME/inline-option")"
kcase usage-empty "$SEC_SOCK" "$RUNTIME/empty" -- secret set empty-one --value-stdin
kcase usage-oversize "$SEC_SOCK" "$RUNTIME/oversize" -- secret set big-one --value-stdin
no_tty usage-no-tty "$SEC_SOCK" -- secret set tty-one
kcase never-created "$SEC_SOCK" /dev/null -- secret inspect empty-one

cp "$RUNTIME/registry-audit.jsonl" "$EVIDENCE/registry-audit.jsonl"  # presence flags only, no values
python3 "$SCRIPT_DIR/validate_w09a3.py" "$EVIDENCE" "$RUNTIME/canaries.json" "$RUNTIME/registry-audit.jsonl" \
  | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_W09A3_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 \
  | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
