#!/bin/bash
# S03A: the fixed-authority reference host broker, host side. Builds
# koala-broker-example and its fixture (-c release), puts a random canary
# credential in a private temporary file keychain (never the login keychain),
# starts the hostile mock upstream and the broker with four per-VM endpoints,
# then runs the guest-side attack driver (s03a_client.py), config hardening and
# the revocation race. Real VMs reach the broker in S03B; this task proves the
# broker's own authority, limits, projection and revocation.
#
#   test-s03a.sh
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/s03a/evidence/$STAMP"
BUILD="${KOALA_S03A_BUILD:-$ROOT/.artifacts/s03a/build}"
# Secrets and sockets live outside the evidence tree; sun_path is short.
PRIV="$(mktemp -d /tmp/koala-s03a-priv.XXXXXX)"
RUN="$(mktemp -d /tmp/kb03a.XXXXXX)"
mkdir -p "$EVIDENCE/config"
chmod 700 "$EVIDENCE" "$PRIV" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s03a/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s03a/swiftpm-module-cache"
echo "evidence: $EVIDENCE"

KEYCHAIN="$PRIV/s03a.keychain-db"
UPSTREAM_PID=""; BROKER_PID=""; SAMPLER_PID=""
cleanup() {
  [[ -n "$SAMPLER_PID" ]] && kill "$SAMPLER_PID" >/dev/null 2>&1 || true
  [[ -n "$BROKER_PID" ]] && kill "$BROKER_PID" >/dev/null 2>&1 || true
  [[ -n "$UPSTREAM_PID" ]] && kill "$UPSTREAM_PID" >/dev/null 2>&1 || true
  if [[ -e "$KEYCHAIN" ]]; then
    "$BIN/koala-broker-fixture" keychain-delete "$KEYCHAIN" >"$EVIDENCE/keychain-delete.txt" 2>&1 || true
  fi
  { [[ -e "$KEYCHAIN" ]] && echo "keychain present" || echo "keychain absent"
    security list-keychains; } >"$EVIDENCE/keychain-after.txt" 2>&1 || true
  rm -rf "$PRIV" "$RUN"
}
trap cleanup EXIT INT TERM

{ sw_vers; swift --version 2>&1 | head -1; python3 --version; git -C "$ROOT" rev-parse HEAD
  echo "status:"; git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1

for product in koala-broker-example koala-broker-fixture; do
  swift build --package-path "$ROOT" --scratch-path "$BUILD" -c release --product "$product" 2>&1 | tail -1
done
BIN="$BUILD/release"
shasum -a 256 "$BIN/koala-broker-example" "$BIN/koala-broker-fixture" >"$EVIDENCE/binaries.sha256"
otool -L "$BIN/koala-broker-example" >"$EVIDENCE/broker-linkage.txt"
# The release payload never contains the example (its product list is explicit).
# Every broker line, in any case: the production koala-broker is packaged
# (B01A2b), so the validator looks for the example and fixture by name (S03A1).
grep -n -i "broker" "$ROOT/scripts/package-release.sh" >"$EVIDENCE/package-release-broker.txt" || true

security list-keychains >"$EVIDENCE/keychain-before.txt" 2>&1
"$BIN/koala-broker-fixture" keychain-create "$KEYCHAIN" dev.koala.s03a.example "$TOKEN" "$PRIV/canary" \
  "$BIN/koala-broker-example" >"$EVIDENCE/keychain-create.txt" 2>&1
security list-keychains >"$EVIDENCE/keychain-during.txt" 2>&1

"$BIN/koala-broker-fixture" upstream "$RUN/upstream.sock" "$EVIDENCE/upstream-capture.jsonl" \
  >"$EVIDENCE/upstream.log" 2>&1 &
UPSTREAM_PID=$!
for _ in $(seq 50); do [[ -S "$RUN/upstream.sock" ]] && break; sleep 0.1; done

# Four endpoints on free loopback ports.
read -r PA PB PC PD < <(python3 -c '
import socket
socks = [socket.socket() for _ in range(4)]
for s in socks: s.bind(("127.0.0.1", 0))
print(*[s.getsockname()[1] for s in socks])
for s in socks: s.close()')
CONFIG="$RUN/broker.json"
write_config() {  # $1 = target path
  python3 - "$1" <<EOF
import json, os, sys
cfg = {"version": 1, "upstreamSocket": "$RUN/upstream.sock",
       "credential": {"service": "dev.koala.s03a.example", "account": "$TOKEN", "keychain": "$KEYCHAIN"},
       "auditLog": "$EVIDENCE/audit.jsonl",
       "endpoints": [
         {"name": "vm-a", "vm": "vm-a", "run": "run-a", "port": $PA, "operations": ["complete", "count"], "ratePerMinute": 6000, "tokenBudget": 100000000},
         {"name": "vm-b", "vm": "vm-b", "run": "run-b", "port": $PB, "operations": ["count"], "ratePerMinute": 6000, "tokenBudget": 100000000},
         {"name": "vm-c", "vm": "vm-c", "run": "run-c", "port": $PC, "operations": ["complete"], "ratePerMinute": 5, "tokenBudget": 100000000},
         {"name": "vm-d", "vm": "vm-d", "run": "run-d", "port": $PD, "operations": ["complete"], "ratePerMinute": 6000, "tokenBudget": 50}]}
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps(cfg, indent=1).encode()); os.close(fd)
EOF
}
write_config "$CONFIG"
cp "$CONFIG" "$EVIDENCE/config/broker.json"

# Config hardening: each must refuse to start, before the real broker runs.
refuse() {  # name, config path
  local rc=0
  "$BIN/koala-broker-example" "$2" >"$EVIDENCE/config/$1.out" 2>&1 & local pid=$!
  for _ in $(seq 30); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$pid" 2>/dev/null; then kill "$pid"; echo "running" >"$EVIDENCE/config/$1.exit"; return; fi
  wait "$pid" || rc=$?
  echo "$rc" >"$EVIDENCE/config/$1.exit"
}
write_config "$RUN/mode.json"; chmod 644 "$RUN/mode.json"; refuse mode-0644 "$RUN/mode.json"
ln -s "$CONFIG" "$RUN/link.json"; refuse symlink "$RUN/link.json"
mutate() {  # name, python expression over cfg
  write_config "$RUN/$1.json"
  python3 - "$RUN/$1.json" "$2" <<'EOF'
import json, os, sys
cfg = json.load(open(sys.argv[1])); exec(sys.argv[2])
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_TRUNC); os.write(fd, json.dumps(cfg).encode()); os.close(fd)
EOF
  refuse "$1" "$RUN/$1.json"
}
mutate unknown-top 'cfg["upstreamUrl"] = "http://198.51.100.7/"'
mutate unknown-endpoint 'cfg["endpoints"][0]["headers"] = {"X": "y"}'
mutate unknown-operation 'cfg["endpoints"][0]["operations"] = ["complete", "shell"]'
mutate duplicate-port 'cfg["endpoints"][1]["port"] = cfg["endpoints"][0]["port"]'
mutate missing-credential 'cfg["credential"]["account"] = "no-such-account"'
mutate relative-upstream 'cfg["upstreamSocket"] = "upstream.sock"'

# The broker, with no inherited secrets in its environment.
env -i HOME="$HOME" PATH=/usr/bin:/bin "$BIN/koala-broker-example" "$CONFIG" 2>"$EVIDENCE/broker.stderr" &
BROKER_PID=$!
for _ in $(seq 50); do grep -q "ready" "$EVIDENCE/broker.stderr" 2>/dev/null && break; sleep 0.1; done
grep -q "ready endpoints=4" "$EVIDENCE/broker.stderr" || { echo "broker did not start" >&2; cat "$EVIDENCE/broker.stderr" >&2; exit 1; }
ps -E -ww -o pid=,command= -p "$BROKER_PID" >"$EVIDENCE/broker-ps-env.txt"
lsof -nP -p "$BROKER_PID" >"$EVIDENCE/broker-lsof-start.txt" 2>/dev/null || true
echo "ports A=$PA B=$PB C=$PC D=$PD broker=$BROKER_PID" >"$EVIDENCE/ports.txt"

# Resource sampler: RSS (KiB), open FDs and threads, every 0.25 s.
( while kill -0 "$BROKER_PID" 2>/dev/null; do
    rss=$(ps -o rss= -p "$BROKER_PID" 2>/dev/null | tr -d ' ')
    fds=$(lsof -nP -p "$BROKER_PID" 2>/dev/null | wc -l | tr -d ' ')
    thr=$(ps -M -p "$BROKER_PID" 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')
    echo "$(python3 -c 'import time; print(time.time())') $rss $fds $thr"
    sleep 0.25
  done ) >"$EVIDENCE/resources.tsv" &
SAMPLER_PID=$!

python3 "$SCRIPT_DIR/s03a_client.py" "$EVIDENCE" "$CONFIG" "$BROKER_PID" "$PA" "$PB" "$PC" "$PD" \
  >"$EVIDENCE/client.log" 2>&1
cp "$CONFIG" "$EVIDENCE/config/broker-after-revoke.json"
lsof -nP -p "$BROKER_PID" >"$EVIDENCE/broker-lsof-end.txt" 2>/dev/null || true
ps -E -ww -o pid=,command= -p "$BROKER_PID" >"$EVIDENCE/broker-ps-env-end.txt"

# SIGTERM revokes everything and exits.
kill -TERM "$BROKER_PID"
for _ in $(seq 50); do kill -0 "$BROKER_PID" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$BROKER_PID" 2>/dev/null; then echo "running" >"$EVIDENCE/broker-term.txt"; else
  rc=0; wait "$BROKER_PID" || rc=$?; echo "exited $rc" >"$EVIDENCE/broker-term.txt"; fi
BROKER_PID=""
kill "$SAMPLER_PID" >/dev/null 2>&1 || true; SAMPLER_PID=""
kill "$UPSTREAM_PID" >/dev/null 2>&1 || true; UPSTREAM_PID=""

# The canary is read only by the validator, then the keychain is deleted.
cp "$EVIDENCE/upstream-capture.jsonl.peak" "$EVIDENCE/upstream-peak.json" 2>/dev/null || true
CANARY_FILE="$PRIV/canary" python3 "$SCRIPT_DIR/validate_s03a.py" "$EVIDENCE" "$PA" "$PB" "$PC" "$PD" \
  | tee "$EVIDENCE/validation.txt"
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_s03a.py" --cleanup "$EVIDENCE" | tee -a "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt" && ! grep -q "^RESULT: FAIL" "$EVIDENCE/validation.txt"
