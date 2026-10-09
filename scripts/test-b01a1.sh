#!/bin/bash
# B01A1: the koala-broker engine, host side. Builds koala-broker -c release,
# puts four random canary credentials (bearer, header, basic, query) in a
# private temporary file keychain (never the login keychain), starts a hostile
# TLS upstream pinned by its self-signed leaf, writes good and bad policies,
# and runs the driver, which stands in for the manager (FD 3) and koala-net
# (per-VM datagram channels with passed connection sockets).
#
#   test-b01a1.sh
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/b01a1/evidence/$STAMP"
BUILD="${KOALA_B01A1_BUILD:-$ROOT/.artifacts/b01a1/build}"
PRIV="$(mktemp -d /tmp/koala-b01a1-priv.XXXXXX)"   # keychain and canaries, never part of the evidence
RUN="$(mktemp -d /tmp/kb01.XXXXXX)"
mkdir -p "$EVIDENCE/policies-initial"
chmod 700 "$EVIDENCE" "$PRIV" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/b01a1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/b01a1/swiftpm-module-cache"
echo "evidence: $EVIDENCE"
KEYCHAIN="$PRIV/b01a1.keychain-db"
UPSTREAM_PID=""; SAMPLER_PID=""
cleanup() {
  [[ -n "$SAMPLER_PID" ]] && kill "$SAMPLER_PID" >/dev/null 2>&1 || true
  [[ -n "$UPSTREAM_PID" ]] && kill "$UPSTREAM_PID" >/dev/null 2>&1 || true
  if [[ -f "$EVIDENCE/broker.pid" ]]; then kill "$(cat "$EVIDENCE/broker.pid")" >/dev/null 2>&1 || true; fi
  if [[ -e "$KEYCHAIN" ]]; then
    "$BIN/koala-broker-fixture" keychain-delete "$KEYCHAIN" >"$EVIDENCE/keychain-delete.txt" 2>&1 || true
  fi
  { [[ -e "$KEYCHAIN" ]] && echo "keychain present" || echo "keychain absent"; security list-keychains; } \
    >"$EVIDENCE/keychain-after.txt" 2>&1 || true
  rm -rf "$PRIV" "$RUN"
}
trap cleanup EXIT INT TERM
{ sw_vers; swift --version 2>&1 | head -1; python3 --version; git -C "$ROOT" rev-parse HEAD; echo "status:"
  git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1

for product in koala-broker koala-broker-fixture; do
  swift build --package-path "$ROOT" --scratch-path "$BUILD" -c release --product "$product" 2>&1 | tail -1
done
BIN="$BUILD/release"
shasum -a 256 "$BIN/koala-broker" >"$EVIDENCE/binary.sha256"
otool -L "$BIN/koala-broker" >"$EVIDENCE/broker-linkage.txt"

# Four credentials in one temporary keychain, each trusted only to koala-broker.
SERVICE=dev.koala.broker-credential.v1
security list-keychains >"$EVIDENCE/keychain-before.txt" 2>&1
"$BIN/koala-broker-fixture" keychain-create "$KEYCHAIN" "$SERVICE" cred-bearer "$PRIV/canary-bearer" "$BIN/koala-broker" >/dev/null
"$BIN/koala-broker-fixture" keychain-add "$KEYCHAIN" "$SERVICE" cred-header "$PRIV/canary-header" "$BIN/koala-broker" >/dev/null
"$BIN/koala-broker-fixture" keychain-add "$KEYCHAIN" "$SERVICE" cred-basic "$PRIV/canary-basic" "$BIN/koala-broker" "b01user:" >/dev/null
"$BIN/koala-broker-fixture" keychain-add "$KEYCHAIN" "$SERVICE" cred-query "$PRIV/canary-query" "$BIN/koala-broker" >/dev/null
security list-keychains >"$EVIDENCE/keychain-during.txt" 2>&1

# The hostile TLS upstream, pinned by its self-signed leaf.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
python3 "$SCRIPT_DIR/b01a1_upstream.py" "$RUN/cert.pem" "$RUN/key.pem" "$RUN/upstream.port" \
  "$EVIDENCE/upstream-capture.jsonl" >"$EVIDENCE/upstream.log" 2>&1 &
UPSTREAM_PID=$!
for _ in $(seq 50); do [[ -s "$RUN/upstream.port" ]] && break; sleep 0.1; done
ORIGIN="https://127.0.0.1:$(cat "$RUN/upstream.port")"

# Policies: four good ones (one per scheme) and the refusals AC1 checks.
POL="$RUN/policies"; mkdir -m 700 "$POL"
python3 - "$POL" "$ORIGIN" "$PIN" <<'PY'
import json, os, sys
pol, origin, pin = sys.argv[1:4]
limits = {"requestsPerMinute": 600, "concurrency": 4, "responseMiB": 1, "timeoutSeconds": 5, "idleSeconds": 2}
def write(name, obj, mode=0o600):
    path = os.path.join(pol, name + ".json")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    os.write(fd, (obj if isinstance(obj, str) else json.dumps(obj, indent=1)).encode()); os.close(fd)
    os.chmod(path, mode)
def policy(name, auth, rules, request=("content-type", "accept", "x-trace"), field=None):
    body = {"maxKiB": 64, "contentTypes": ["application/json"]}
    if field: body["fieldAllow"] = field
    return {"version": 1, "name": name, "upstream": {"origin": origin, "tlsPinSHA256": pin}, "auth": auth,
            "rules": rules, "requestHeaders": list(request), "responseHeaders": ["content-type", "x-request-id"],
            "body": body, "perVM": dict(limits),
            "guestEnvironment": {"OPENAI_BASE_URL": "http://{grant}.broker.koala.internal/v1", "OPENAI_API_KEY": "koala-brokered"}}
write("p-bearer", policy("p-bearer", {"scheme": "bearer", "credential": "cred-bearer"},
      [{"method": "POST", "path": "/v1/chat/completions"}, {"method": "GET", "path": "/v1/models"},
       {"method": "GET", "path": "/repos/{owner}/{repo}/pulls", "params": {"owner": ["acme"]}, "query": ["page"]}],
      field={"model": ["model-a"]}))
write("p-header", policy("p-header", {"scheme": "header", "header": "x-api-key", "credential": "cred-header"},
      [{"method": "POST", "path": "/v1/messages"}], request=("content-type", "accept", "anthropic-version")))
write("p-basic", policy("p-basic", {"scheme": "basic", "credential": "cred-basic"}, [{"method": "GET", "path": "/v1/models"}]))
write("p-query", policy("p-query", {"scheme": "query", "query": "key", "credential": "cred-query"},
      [{"method": "GET", "path": "/v1/models"}]))
good = policy("bad-x", {"scheme": "bearer", "credential": "cred-bearer"}, [{"method": "GET", "path": "/v1/models"}])
def bad(name, edit, mode=0o600):
    obj = json.loads(json.dumps(good)); obj["name"] = name; edit(obj); write(name, obj, mode)
bad("bad-mode", lambda o: None, mode=0o644)
bad("bad-unknown", lambda o: o.update(proxy="http://198.51.100.7"))
bad("bad-header", lambda o: o.update(requestHeaders=["authorization"]))
bad("bad-origin", lambda o: o["upstream"].update(origin="http://api.example.com", tlsPinSHA256=None))
bad("bad-pin", lambda o: o["upstream"].update(tlsPinSHA256=pin.upper()))
bad("bad-name", lambda o: o.update(name="something-else"))
bad("bad-template", lambda o: o.update(rules=[{"method": "GET", "path": "/v1/{a}/{a}"}]))
bad("bad-limits", lambda o: o["perVM"].update(concurrency=0))
os.symlink(os.path.join(pol, "p-bearer.json"), os.path.join(pol, "bad-link.json"))
PY
cp -P "$POL"/*.json "$EVIDENCE/policies-initial/" 2>/dev/null || true

# Resource sampler, started once the broker is up.
( for _ in $(seq 100); do [[ -s "$EVIDENCE/broker.pid" ]] && break; sleep 0.1; done
  BPID="$(cat "$EVIDENCE/broker.pid")"
  while kill -0 "$BPID" 2>/dev/null; do
    rss=$(ps -o rss= -p "$BPID" 2>/dev/null | tr -d ' ')
    fds=$(lsof -nP -p "$BPID" 2>/dev/null | wc -l | tr -d ' ')
    thr=$(ps -M -p "$BPID" 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')
    echo "$(python3 -c 'import time; print(time.time())') $rss $fds $thr"
    sleep 0.25
  done ) >"$EVIDENCE/resources.tsv" &
SAMPLER_PID=$!
( for _ in $(seq 100); do [[ -s "$EVIDENCE/broker.pid" ]] && break; sleep 0.1; done
  sleep 1; ps -E -ww -o pid=,command= -p "$(cat "$EVIDENCE/broker.pid")" >"$EVIDENCE/broker-ps-env.txt" 2>&1 ) &

python3 "$SCRIPT_DIR/b01a1_driver.py" "$BIN/koala-broker" "$POL" "$EVIDENCE/audit.jsonl" "$KEYCHAIN" "$EVIDENCE" \
  "$EVIDENCE/broker.stderr" >"$EVIDENCE/driver.log" 2>&1 || { echo "driver failed" >&2; tail -20 "$EVIDENCE/driver.log" >&2; }
kill "$SAMPLER_PID" >/dev/null 2>&1 || true; SAMPLER_PID=""
kill "$UPSTREAM_PID" >/dev/null 2>&1 || true; UPSTREAM_PID=""

python3 "$SCRIPT_DIR/validate_b01a1.py" "$EVIDENCE" "$PRIV" | tee "$EVIDENCE/validation.txt"
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_b01a1.py" --cleanup "$EVIDENCE" | tee -a "$EVIDENCE/validation.txt"
! grep -q "^RESULT: FAIL" "$EVIDENCE/validation.txt"
