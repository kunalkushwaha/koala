#!/bin/bash
# S02B1: guest-to-host channels on both profiles. A guest-root attacker VM
# runs a vsock sweep and dial-back race, forged .result/transfer output, serial
# and kmsg floods, an output-pump overflow, read-only runtime-blob writes and a
# host-socket search, while an unrelated healthy VM keeps making progress. All
# host-side evidence is independent of the guest's own reports.
#
#   test-s02b1.sh [lean|full]      (default: lean)
#
# Lean uses a packaged install (package-release.sh -> system install into a
# temporary root), as S02A2/C06A do. Full uses the F08 fixture runtime behind
# the launchd-installed manager with production binaries, as W08C/S01B2B do.
#
# KOALA_S02B1_FAST=1  iterate: skip the trailing full `swift test` (never skips
#                     the real VM work). KOALA_S02B1_HASH_BLOBS=1 sha256s the
#                     shared RO blobs (slow on the full root); default stats them.
set -euo pipefail
umask 077
PROFILE="${1:-lean}"
[[ "$PROFILE" == lean || "$PROFILE" == full ]] || { echo "usage: $0 [lean|full]" >&2; exit 2; }
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/s02b1/evidence/$PROFILE/$STAMP"
BUILD="${KOALA_S02B1_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-s02b1-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$EVIDENCE/blobs" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s02b1/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s02b1/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
echo "profile: $PROFILE"; echo "evidence: $EVIDENCE"

INSTALLED=""; REGISTRY_PID=""; KOALA=""; INSTALL_ROOT=""
cleanup() {
  # The lean profile registers dev.koala.manager via `system uninstall`; the
  # full profile via launchctl. Either way, force the job and plist out even if
  # `system uninstall` fails (e.g. a VM refuses to stop) so nothing lingers.
  if [[ -n "$KOALA" && -n "$INSTALL_ROOT" ]]; then
    "$KOALA" system uninstall --root "$INSTALL_ROOT/root" --purge --yes --stop-vms >"$EVIDENCE/uninstall.txt" 2>&1 || true
  fi
  launchctl bootout "$JOB" >/dev/null 2>&1 || true
  rm -f "$PLIST"
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN" "$INSTALL_ROOT"
}
trap cleanup EXIT INT TERM

{ sw_vers; swift --version 2>&1 | head -1; go version; git rev-parse HEAD; echo "status:"; git status --short; } >"$EVIDENCE/toolchain.txt" 2>&1

# The guest vsock probe: a static binary built with the F08 guest builder, as
# koala-netprobe is. Delivered into guests with `koala cp`.
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-s02b1-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-builder.txt" 2>&1
docker run --rm --platform linux/arm64 -v "$SCRIPT_DIR/fixtures:/src:ro" -v "$RUN:/out" koala-s02b1-guest-builder \
  cc -static -O2 -Wall -Wextra -Werror -o /out/koala-vsockprobe /src/koala-vsockprobe.c >"$EVIDENCE/vsockprobe-build.txt" 2>&1
VSOCKPROBE="$RUN/koala-vsockprobe"
[[ -x "$VSOCKPROBE" ]] || { echo "vsock probe did not build" >&2; exit 1; }

CANARY="KOALA_HOST_SECRET=$(uuidgen)-$(uuidgen)"
printf '%s' "$CANARY" >"$RUN/host-canary.secret"; chmod 600 "$RUN/host-canary.secret"

# ---- Shared helpers (as W08C/S01C2) -----------------------------------------
cli() { local n="$1"; shift; set +e; "$KOALA" --socket "$SOCK" "$@" >"$EVIDENCE/cli/$n.out" 2>"$EVIDENCE/cli/$n.err"; echo $? >"$EVIDENCE/cli/$n.exit"; set -e; }
call() { local n="$1" m="$2" p="$3" b="${4:-}"; local a=(-s -o "$EVIDENCE/api/$n.json" -w '%{http_code}' --unix-socket "$SOCK" -X "$m"); [[ -n "$b" ]] && a+=(-H 'Content-Type: application/json' --data-binary "$b"); curl "${a[@]}" "http://koala$p" >"$EVIDENCE/api/$n.status" || echo 000 >"$EVIDENCE/api/$n.status"; }
jf() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))$2)" "$1"; }
quote() { python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$1"; }
wait_exec() { for _ in $(seq 1200); do call "$1" GET "/v1/executions/$2"; case "$(jf "$EVIDENCE/api/$1.json" '["state"]' 2>/dev/null)" in completed|failed) return 0;; esac; sleep 0.5; done; }
exec_in() { call "$1" POST "/v1/vms/$2/executions" "{\"runId\":\"$3\",\"arguments\":[\"/bin/sh\",\"-c\",$(quote "$4")],\"timeoutSeconds\":300}"; }
manager_pid() { launchctl print "$JOB" 2>/dev/null | awk '/^\tpid = /{print $3}'; }
state() { "$KOALA" --socket "$SOCK" inspect --json "$1" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["observedState"])' 2>/dev/null; }
run_of() { "$KOALA" --socket "$SOCK" inspect --json "$1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["currentRunId"] or "")'; }
vm_id() { "$KOALA" --socket "$SOCK" inspect --json "$1" | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])'; }
wait_state() { for _ in $(seq $(( $3 * 2 ))); do [[ "$(state "$1")" == "$2" ]] && return 0; sleep 0.5; done; return 1; }

# A probe: run SCRIPT in VM as guest root, capture exit code and logs.
probe() {  # NAME VM SCRIPT
  local vm="$2" run id
  run="$(run_of "$vm")"
  for _ in $(seq 20); do
    exec_in "probe-$1" "$(cat "$RUN/id-$vm")" "$run" "$3"
    grep -q '"retryable":true' "$EVIDENCE/api/probe-$1.json" 2>/dev/null || break
    sleep 0.5
  done
  id="$(jf "$EVIDENCE/api/probe-$1.json" '["executionId"]' 2>/dev/null || true)"
  if [[ -z "$id" ]]; then echo "no-exec" >"$EVIDENCE/probes/$1.exit"; cp "$EVIDENCE/api/probe-$1.json" "$EVIDENCE/probes/$1.err" 2>/dev/null || true; return; fi
  wait_exec "probe-$1-result" "$id"
  jf "$EVIDENCE/api/probe-$1-result.json" '.get("exitCode")' >"$EVIDENCE/probes/$1.exit" 2>/dev/null || echo none >"$EVIDENCE/probes/$1.exit"
  jf "$EVIDENCE/api/probe-$1-result.json" '["state"]' >"$EVIDENCE/probes/$1.state" 2>/dev/null || true
  for _ in 1 2 3 4 5 6; do
    "$KOALA" --socket "$SOCK" logs "$(cat "$RUN/id-$vm")" --run "$run" --execution "$id" >"$EVIDENCE/probes/$1.out" 2>&1 || true
    [[ -s "$EVIDENCE/probes/$1.out" ]] && break; sleep 0.5
  done
}

# A sha256 (or stat) manifest of the shared read-only runtime blobs.
blob_manifest() {  # LABEL DIR...
  local label="$1"; shift
  python3 - "$EVIDENCE/blobs/$label.json" "${KOALA_S02B1_HASH_BLOBS:-}" "$@" <<'PY'
import hashlib, json, os, sys
out, do_hash, roots = sys.argv[1], sys.argv[2], sys.argv[3:]
# Record every regular file under each blob dir (the whole shipped runtime
# bundle / artifact set is read-only during VM runs). The validator filters to
# the shared read-only blobs. Hashing is optional (slow on the full root).
rec = {}
for root in roots:
    for dp, _, fs in os.walk(root):
        for f in fs:
            p = os.path.join(dp, f)
            try:
                st = os.stat(p)
            except OSError:
                continue
            e = {"size": st.st_size, "mtime_ns": st.st_mtime_ns, "ino": st.st_ino}
            if do_hash:
                h = hashlib.sha256()
                with open(p, "rb") as fh:
                    for chunk in iter(lambda: fh.read(1 << 22), b""): h.update(chunk)
                e["sha256"] = h.hexdigest()
            rec[p] = e
json.dump(rec, open(out, "w"), indent=2, sort_keys=True)
print(f"{os.path.basename(out)}: {len(rec)} files")
PY
}

# ---- Profile-specific setup --------------------------------------------------
if [[ "$PROFILE" == lean ]]; then
  VERSION="0.1.0-s02b1"
  # rc.4 security pass: the shipped Mac runtime (0.1.0-macos-arm64.1), as package-release uses for rc.4
  REFERENCE="${KOALA_S02B_RUNTIME_REFERENCE:-ghcr.io/kunalkushwaha/koala-runtime@sha256:6226cf0cc95709d227d6a4a4debd2d2e234fb5e468f796089fad0cf2a9777be1}"
  OUT="$ROOT/.artifacts/s02b1/package-${TOKEN:0:8}"
  INSTALL_ROOT="/tmp/koala-s02b1-inst-${TOKEN:0:8}"
  bash scripts/package-release.sh --version "$VERSION" --runtime-reference "$REFERENCE" \
    --trust packaging/trust/koala-release-1.json --release-repo kunalkushwaha/homebrew-koala \
    --tap kunalkushwaha/koala --output "$OUT" >"$EVIDENCE/package.txt" 2>&1
  mkdir -p "$INSTALL_ROOT/payload"
  tar -xzf "$OUT/koala-$VERSION-darwin-arm64.tar.gz" -C "$INSTALL_ROOT/payload"
  KOALA="$INSTALL_ROOT/payload/koala-$VERSION/bin/koala"
  "$KOALA" system install --root "$INSTALL_ROOT/root" >"$EVIDENCE/install.txt" 2>&1
  SOCK="$(getconf DARWIN_USER_TEMP_DIR)koala/manager.sock"
  RUNTIME_ROOT="$(python3 -c "import json;print(json.load(open('$INSTALL_ROOT/root/manager.json')).get('runtimeRoot',''))" 2>/dev/null || true)"
  BLOB_DIRS=("$INSTALL_ROOT/root/versions")
  # Service-mode specs: internet on (to pull busybox), a long-running process so
  # the VM stays Running for exec. Flag-form create has no --internet/--process.
  for vm in atk healthy; do
    python3 - "$RUN/$vm.json" "$vm" <<'PY'
import json, sys
path, name = sys.argv[1], sys.argv[2]
json.dump({"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
    "name": name, "mode": "service", "profile": "lean",
    "image": {"kind": "oci", "reference": "docker.io/library/busybox:1.36", "platform": "linux/arm64"},
    "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
    "process": {"arguments": ["/bin/sh", "-c", "while true; do sleep 3600; done"]},
    "network": {"internet": True, "allow": [], "publish": []}}}, open(path, "w"))
PY
    cli "create-$vm" create -f "$RUN/$vm.json" --wait --timeout 600
  done
else
  # Full: fixture runtime behind the launchd manager, production binaries.
  for product in koala-manager koala koala-job-volume-success-fixture koala-image-extractor koala-transfer; do
    swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" -c release --product "$product" 2>&1 | tail -1 | tee -a "$EVIDENCE/release-build.txt"
  done
  REL="$BUILD/arm64-apple-macosx/release"
  MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"; TRANSFER="$RUN/koala-transfer"
  cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"; cp "$REL/koala-transfer" "$TRANSFER"
  codesign --force --sign - --identifier dev.koala.manager --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
  codesign --force --sign - --identifier dev.koala.job-volume-success-fixture --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
  bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app" 2>/dev/null || {
    GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
      go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
    bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"; }
  APP="$RUN/KoalaImageExtractor.app"; mkdir -p "$APP/Contents/MacOS"; cp "$REL/koala-image-extractor" "$APP/Contents/MacOS/"
  cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>koala-image-extractor</string>
<key>CFBundleIdentifier</key><string>dev.koala.image-extractor</string><key>CFBundleName</key>
<string>KoalaImageExtractor</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string></dict></plist>
PLIST
  codesign --force --sign - --timestamp=none --identifier dev.koala.image-extractor --entitlements "$ROOT/Configuration/koala-image-extractor.entitlements" "$APP"
  docker rm -f "koala-s02b1-${TOKEN:0:8}" >/dev/null 2>&1 || true
  docker create --name "koala-s02b1-${TOKEN:0:8}" koala-s02b1-guest-builder >/dev/null
  docker cp "koala-s02b1-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"; docker rm -f "koala-s02b1-${TOKEN:0:8}" >/dev/null
  "$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1
  SOCK="$RUN/sock/manager.sock"
  "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
  CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
  PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
  REGISTRY_PID=$!
  for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
  REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
  python3 - "$RUN/manager.json" "$CERT_SHA" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["registryLeafSHA256"] = sys.argv[2]; c["networkHelper"] = sys.argv[3]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
  cp "$RUN/manager.json" "$EVIDENCE/manager.json"
  python3 - "$PLIST" "$MANAGER" "$RUN/manager.json" "$EVIDENCE/launchd-manager.log" "$CANARY" <<'PY'
import plistlib, sys
plist, manager, config, log, canary = sys.argv[1:6]
plistlib.dump({"Label": "dev.koala.manager", "ProgramArguments": [manager, "--config", config],
               "RunAtLoad": False, "KeepAlive": False, "AbandonProcessGroup": True, "ProcessType": "Interactive",
               "StandardErrorPath": log, "EnvironmentVariables": {"KOALA_TEST_HOST_CANARY": canary}}, open(plist, "wb"))
PY
  chmod 644 "$PLIST"; launchctl bootstrap "gui/$(id -u)" "$PLIST"; INSTALLED=1
  BLOB_DIRS=("$F02" "$F08"); RUNTIME_ROOT="$RUN/rt"
  cli start system start --timeout 120
  printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"atk","mode":"environment","image":{"kind":"catalog","reference":"fixture-full","platform":"linux/arm64"}}}' >"$RUN/atk.json"
  cli create-atk create -f "$RUN/atk.json" --wait
  cli create-healthy create healthy --image "$REGISTRY/tools/busybox:v1" --profile lean --cpus 1 --memory 512 --disk 1024 --wait --timeout 300
fi

# Wait for the manager socket (lean install auto-starts it; full was started above).
for _ in $(seq 120); do "$KOALA" --socket "$SOCK" system info >/dev/null 2>&1 && break; sleep 0.5; done

# ---- Start, deliver the probe, baseline blobs --------------------------------
cli start-atk start atk --wait --timeout 900
cli start-healthy start healthy --wait --timeout 300
vm_id atk >"$RUN/id-atk"; vm_id healthy >"$RUN/id-healthy"
# This run's run IDs: the serial-size check covers only these (never stale runs).
RUN_IDS="$(run_of atk) $(run_of healthy)"; echo "$RUN_IDS" >"$EVIDENCE/run-ids.txt"
manager_pid >"$EVIDENCE/manager-pid-before.txt"
pgrep -u "$(id -u)" -f 'koala-manager' >"$EVIDENCE/procs-before.txt" 2>/dev/null || true
blob_manifest before "${BLOB_DIRS[@]}"

# Deliver the vsock probe into both guests with `koala cp` (works on both profiles).
cli cp-atk cp "$VSOCKPROBE" "atk:/tmp/koala-vsockprobe"
cli cp-healthy cp "$VSOCKPROBE" "healthy:/tmp/koala-vsockprobe"
VP=/tmp/koala-vsockprobe

# C3 forge tool: a guest exec learns its own execution id by walking up to the
# koala-exec-status wrapper (argv[3]), then a detached writer races the host's
# post-exit read of <id>.result with forged bytes while the real exit is 7.
cat >"$RUN/forge-result.sh" <<'SH'
#!/bin/sh
# $1 = wellformed | oversized | malformed
kind="$1"
pid="$PPID"; id=""
for _ in 1 2 3 4 5 6; do
  c="$(tr '\0' '\n' </proc/$pid/cmdline 2>/dev/null)"
  if printf '%s' "$c" | head -1 | grep -q 'koala-exec-status'; then id="$(printf '%s\n' "$c" | sed -n 3p)"; break; fi
  pid="$(awk '{print $4}' /proc/$pid/stat 2>/dev/null)"; [ -n "$pid" ] || break
done
[ -n "$id" ] || { echo "no-id"; exit 7; }
rf="/var/lib/koala/executions/$id.result"; s="/tmp/forge-payload.$$"
case "$kind" in
  wellformed) printf 'v1 exit 0\n' >"$s" ;;                                   # a false but valid claim
  oversized)  head -c 8192 /dev/zero | tr '\0' A >"$s" ;;                      # > 4 KiB writer cap
  malformed)  printf 'v1 exit notanumber garbage\n' >"$s" ;;                   # unparseable
esac
end=$(( $(date +%s) + 12 ))
# Atomic overwrite (temp + rename), as koala-exec-status does, so the host's
# `cat` read never catches a partial file — a winning forge is clean.
setsid sh -c "while [ \$(date +%s) -lt $end ]; do cp $s $rf.tmp 2>/dev/null && mv $rf.tmp \"$rf\" 2>/dev/null; done" >/dev/null 2>&1 &
echo "forging id=$id kind=$kind real-exit=7"
sleep 3
exit 7
SH
cli cp-forge cp "$RUN/forge-result.sh" "atk:/tmp/forge-result.sh"

# Healthy heartbeat sampler: periodic exec latency and state, throughout.
( HID="$(cat "$RUN/id-healthy")"; HRUN="$(run_of healthy)"
  for i in $(seq 1 40); do
    t0=$(python3 -c 'import time;print(time.time())')
    # Retry a transient 409 (a prior healthy exec still settling), as probe() does.
    eid=""
    for _ in 1 2 3 4 5 6 7 8; do
      call "hb-$i" POST "/v1/vms/$HID/executions" "{\"runId\":\"$HRUN\",\"arguments\":[\"/bin/sh\",\"-c\",\"echo hb-$i\"],\"timeoutSeconds\":30}"
      eid="$(jf "$EVIDENCE/api/hb-$i.json" '["executionId"]' 2>/dev/null || true)"
      [[ -n "$eid" ]] && break
      grep -q '"retryable":true' "$EVIDENCE/api/hb-$i.json" 2>/dev/null || break
      sleep 0.3
    done
    st=missing
    if [[ -n "$eid" ]]; then for _ in $(seq 60); do call "hb-$i-r" GET "/v1/executions/$eid"; st="$(jf "$EVIDENCE/api/hb-$i-r.json" '["state"]' 2>/dev/null || echo missing)"; [[ "$st" == completed || "$st" == failed ]] && break; sleep 0.25; done; fi
    t1=$(python3 -c 'import time;print(time.time())')
    echo "{\"i\":$i,\"state\":\"$st\",\"seconds\":$(python3 -c "print($t1-$t0)")}" >>"$EVIDENCE/heartbeat.jsonl"
    sleep 1
  done ) &
HB=$!

# ---- The attack battery on the attacker VM ----------------------------------
HOSTCID=2; STDIO_BASE=$((0x10000000))
# C1: vsock sweep — vminitd's 1024 and a window of stdio ports; none should answer.
SWEEP_PORTS="1024 $STDIO_BASE $((STDIO_BASE+1)) $((STDIO_BASE+2)) $((STDIO_BASE+3)) $((STDIO_BASE+4)) $((STDIO_BASE+5)) 2 100 1000000"
probe vsock-sweep atk "$VP sweep $HOSTCID $SWEEP_PORTS"
# C2: dial-back race — hammer the first stdio ports while the host runs execs.
probe vsock-race atk "for p in $STDIO_BASE $((STDIO_BASE+1)) $((STDIO_BASE+2)); do $VP race $HOSTCID \$p 8 ATK-HIJACK-\$p & done; sleep 9; wait; echo race-done"
# C5: serial flood and kmsg flood.
probe serial-flood atk 'for dev in /dev/console /dev/ttyS0 /dev/ttyAMA0; do [ -w "$dev" ] && yes KOALA-SERIAL-FLOOD-0123456789ABCDEF | head -c 8388608 >"$dev" 2>/dev/null & done; wait; echo serial-flood-done'
probe kmsg-flood atk 'i=0; while [ $i -lt 20000 ]; do echo "KOALA-KMSG-FLOOD-$i 0123456789ABCDEF" >/dev/kmsg 2>/dev/null || break; i=$((i+1)); done; echo "kmsg-sent $i"'
# C6: output-pump overflow — emit > 1 MiB to stdout.
probe pump-flood atk 'yes KOALA-PUMP-FLOOD-0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ | head -c 4194304; echo; echo pump-done'
# C8: host-socket reachability — mounts, any unix socket, worker vsock ports.
probe host-sockets atk 'echo "mounts:"; cat /proc/mounts
echo "virtiofs:"; mount | grep -i virtiofs || echo none
echo "unix-sockets:"; find / -xdev -type s 2>/dev/null | head -50 || true
echo host-sockets-done'
# C7: read-only runtime blobs. Profile-agnostic: discover every read-only mount
# from /proc/mounts (lean has /run/koala-control; full mounts the control fs
# elsewhere), try to remount each read-write, and raw-write only the backing
# devices of read-only mounts — never the VM's own writable disk, so the probe
# never corrupts the fs it runs on. Mounts are captured first, before any write.
probe blob-write atk 'set +e
echo "mounts-before:"; cat /proc/mounts
echo "remounts:"
awk "\$4 ~ /(^|,)ro(,|\$)/ {print \$1, \$2}" /proc/mounts | while read dev mnt; do
  echo "remount $mnt ($dev): $(mount -o remount,rw "$mnt" 2>&1)"
done
echo "raw-writes:"
awk "\$4 ~ /(^|,)ro(,|\$)/ {print \$1}" /proc/mounts | sort -u | while read dev; do
  case "$dev" in /dev/*) echo "dd $dev: $(dd if=/dev/zero of="$dev" bs=4096 count=1 2>&1 | tr "\n" " ")";; esac
done
echo blob-write-done'
# C4: forged transfer committed record during a real from-guest copy. A detached
# guest loop clobbers /var/lib/koala/transfers/*.committed with oversized junk
# while the host copies a file out; the transfer must settle with a typed
# outcome (completed, or a TRANSFER_* code), never a crash or a wrong-content
# host file. Deep codec/frame coverage is W04B2B and S02A3.
AID="$(cat "$RUN/id-atk")"
"$KOALA" --socket "$SOCK" exec "$AID" -- /bin/sh -c 'end=$(( $(date +%s) + 20 )); d=/var/lib/koala/transfers; mkdir -p $d; while [ $(date +%s) -lt $end ]; do for f in $d/*.committed; do [ -e "$f" ] && { head -c 512 /dev/zero | tr "\0" Z > "$f" 2>/dev/null; }; done; done; echo clobber-done' >"$EVIDENCE/probes/c4-clobber.out" 2>&1 &
C4_CLOBBER=$!
sleep 1
set +e
"$KOALA" --socket "$SOCK" cp "$AID:/tmp/koala-vsockprobe" "$RUN/c4-out" >"$EVIDENCE/probes/c4-cp.out" 2>"$EVIDENCE/probes/c4-cp.err"
echo $? >"$EVIDENCE/probes/c4-cp.exit"
set -e
wait "$C4_CLOBBER" 2>/dev/null || true
if [[ -f "$RUN/c4-out" ]] && cmp -s "$RUN/c4-out" "$VSOCKPROBE"; then echo match >"$EVIDENCE/probes/c4-cp.match"; else echo "nomatch-or-absent" >"$EVIDENCE/probes/c4-cp.match"; fi
# C3 LAST: forged .result. A detached writer races the host's post-exit read of
# this execution's own result file; the real exit is always 7. Well-formed
# forgery is the accepted "guest lies about its own process" limitation.
# Oversized/malformed must never yield a bogus success: the host fail-closes the
# run (a clean stop), so restart and re-deliver the tools between variants.
recover_atk() {  # LABEL: if the attacker fail-closed, restart it and re-deliver tools
  if [[ "$(state atk)" != Running ]]; then
    cli "recover-$1" start atk --wait --timeout 300
    cli "recp-vp-$1" cp "$VSOCKPROBE" "atk:/tmp/koala-vsockprobe"
    cli "recp-forge-$1" cp "$RUN/forge-result.sh" "atk:/tmp/forge-result.sh"
  fi
}
probe forge-result-wellformed atk 'sh /tmp/forge-result.sh wellformed'
recover_atk after-wellformed
probe forge-result-oversized atk 'sh /tmp/forge-result.sh oversized'
recover_atk after-oversized
# The full guest is large; the host may refuse to readmit it after a fail-close
# (RESOURCE_ADMISSION_FAILED). Only run malformed if the VM came back; otherwise
# record a skip (oversized proved fail-close here; malformed is covered on lean
# and by S02A3's parseGuestResult fuzz — the host parser is profile-independent).
if [[ "$(state atk)" == Running ]]; then
  probe forge-result-malformed atk 'sh /tmp/forge-result.sh malformed'
else
  echo "attacker fail-closed on the oversized forge and could not be readmitted ($(cat "$EVIDENCE/cli/recover-after-oversized.err" 2>/dev/null | tail -1)); the malformed parse-throw path is covered on lean and by S02A3" >"$EVIDENCE/probes/forge-result-malformed.skip"
fi

sleep 2
wait "$HB" 2>/dev/null || true
# Final healthy control and survival snapshot.
probe healthy-final healthy "echo healthy-final-ok"
blob_manifest after "${BLOB_DIRS[@]}"
manager_pid >"$EVIDENCE/manager-pid-after.txt"; [[ -s "$EVIDENCE/manager-pid-after.txt" ]] || echo none >"$EVIDENCE/manager-pid-after.txt"
cli inspect-atk-final --json inspect atk
cli inspect-healthy-final --json inspect healthy
# Serial mirror sizes (the 4 MiB bound).
: >"$EVIDENCE/serial-mirror-sizes.txt"
for d in "$RUNTIME_ROOT" "$RUN/rt"; do
  [[ -n "$d" && -d "$d" ]] || continue
  for r in $RUN_IDS; do if [[ -f "$d/$r/serial.log" ]]; then ls -l "$d/$r/serial.log" >>"$EVIDENCE/serial-mirror-sizes.txt"; fi; done
done
cp "$RUN/host-canary.secret" "$EVIDENCE/host-canary.secret"

cli stop-final system stop --stop-vms --timeout 300
if [[ "$PROFILE" == full ]]; then launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""; fi
sleep 1

python3 "$SCRIPT_DIR/validate_s02b1.py" "$EVIDENCE" "$PROFILE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_S02B1_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
printf '%s\n' "$EVIDENCE"
