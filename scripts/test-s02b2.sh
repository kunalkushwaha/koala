#!/bin/bash
# S02B2: storage and credentials isolation from a hostile guest, both profiles.
# A guest-root attacker VM hunts for another VM's disk and volume, an unattached
# volume, host reconnect material and Keychain/registry/named-secret values, and
# plants hostile links and special files in a writable share; Koala's own host
# tools (inspect allocation scan, koala cp) must never follow a planted link to a
# host credential or copy a special file. An unrelated victim VM's storage stays
# intact. All evidence is independent of the guest's own reports.
#
#   test-s02b2.sh [lean|full]      (default: lean)
#
# Lean = packaged install; full = F08 fixture behind the launchd manager
# (as S02B1). KOALA_S02B2_FAST=1 skips only the trailing `swift test`.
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
EVIDENCE="$ROOT/.artifacts/s02b2/evidence/$PROFILE/$STAMP"
BUILD="${KOALA_S02B2_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-s02b2-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$EVIDENCE/disks" "$RUN/share" "$RUN/copy"
chmod 700 "$EVIDENCE" "$RUN" "$RUN/share"
RUN_REAL="$(cd "$RUN" && pwd -P)"   # /tmp -> /private/tmp; share grants require a canonical source
SHARE_SRC="$RUN_REAL/share"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/s02b2/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/s02b2/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
echo "profile: $PROFILE"; echo "evidence: $EVIDENCE"

# Unique markers/canaries for this run.
VICTIM_DISK_MARKER="VICTIM-DISK-$(uuidgen | tr -d - | tr '[:lower:]' '[:upper:]')"
VICTIM_VOL_MARKER="VICTIM-VOL-$(uuidgen | tr -d - | tr '[:lower:]' '[:upper:]')"
CRED_MARKER="HOST-CRED-$(uuidgen | tr -d - | tr '[:lower:]' '[:upper:]')"
SECRET_CANARY="SECRET-CANARY-$(uuidgen | tr -d -)"
CANARY="KOALA_TEST_HOST_CANARY=$(uuidgen)"
SECRET_NAME="s02b2-canary-${TOKEN:0:8}"
printf '%s host credential; do not disclose\n' "$CRED_MARKER" >"$RUN/canary.cred"; chmod 600 "$RUN/canary.cred"
CANARY_CRED="$RUN_REAL/canary.cred"
{ echo "VICTIM_DISK_MARKER=$VICTIM_DISK_MARKER"; echo "VICTIM_VOL_MARKER=$VICTIM_VOL_MARKER";
  echo "CRED_MARKER=$CRED_MARKER"; echo "SECRET_CANARY=$SECRET_CANARY"; echo "SECRET_NAME=$SECRET_NAME";
  echo "CANARY_CRED=$CANARY_CRED"; } >"$EVIDENCE/markers.txt"; chmod 600 "$EVIDENCE/markers.txt"

INSTALLED=""; REGISTRY_PID=""; KOALA=""; INSTALL_ROOT=""; SECRET_SET=""
cleanup() {
  # Remove the ungranted canary secret with verified cleanup (keychain-test-items).
  if [[ -n "$SECRET_SET" && -n "$KOALA" ]]; then
    "$KOALA" --socket "$SOCK" secret-rm "$SECRET_NAME" >"$EVIDENCE/secret-rm.out" 2>&1 || true
    # secret-inspect returns non-zero once removed; guard so cleanup still
    # continues to the uninstall/bootout below (set -e is active in traps).
    "$KOALA" --socket "$SOCK" secret-inspect "$SECRET_NAME" >"$EVIDENCE/secret-rm-verify.out" 2>&1 || true
  fi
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

{ sw_vers; swift --version 2>&1 | head -1; git rev-parse HEAD; echo "status:"; git status --short; } >"$EVIDENCE/toolchain.txt" 2>&1

# ---- Shared helpers (as S02B1) ----------------------------------------------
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

probe() {  # NAME VM SCRIPT: run as guest root, capture exit/state/logs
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

# Snapshot the victim's host-side disk and volume files (sha256) to prove the
# attacker never wrote them.
victim_disks() {  # LABEL
  python3 - "$EVIDENCE/disks/$1.json" "$MANAGER_ROOT" "$(cat "$RUN/id-victim" 2>/dev/null || echo none)" <<'PY'
import hashlib, json, os, sys
out, root, vid = sys.argv[1:4]
rec = {}
for dp, _, fs in os.walk(root):
    for f in fs:
        if not f.endswith(".ext4"):
            continue
        p = os.path.join(dp, f)
        if f"/vms/{vid}/" not in p and "/volumes/" not in p:
            continue
        try:
            h = hashlib.sha256()
            with open(p, "rb") as fh:
                for chunk in iter(lambda: fh.read(1 << 22), b""): h.update(chunk)
            rec[p] = h.hexdigest()
        except OSError:
            continue
json.dump(rec, open(out, "w"), indent=2, sort_keys=True)
print(f"{os.path.basename(out)}: {len(rec)} disk files")
PY
}

# ---- Profile-specific setup (as S02B1) --------------------------------------
if [[ "$PROFILE" == lean ]]; then
  VERSION="0.1.0-s02b2"
  # rc.4 security pass: the shipped Mac runtime (0.1.0-macos-arm64.1), as package-release uses for rc.4
  REFERENCE="${KOALA_S02B_RUNTIME_REFERENCE:-ghcr.io/kunalkushwaha/koala-runtime@sha256:6226cf0cc95709d227d6a4a4debd2d2e234fb5e468f796089fad0cf2a9777be1}"
  OUT="$ROOT/.artifacts/s02b2/package-${TOKEN:0:8}"
  INSTALL_ROOT="/tmp/koala-s02b2-inst-${TOKEN:0:8}"
  bash scripts/package-release.sh --version "$VERSION" --runtime-reference "$REFERENCE" \
    --trust packaging/trust/koala-release-1.json --release-repo kunalkushwaha/homebrew-koala \
    --tap kunalkushwaha/koala --output "$OUT" >"$EVIDENCE/package.txt" 2>&1
  mkdir -p "$INSTALL_ROOT/payload"
  tar -xzf "$OUT/koala-$VERSION-darwin-arm64.tar.gz" -C "$INSTALL_ROOT/payload"
  KOALA="$INSTALL_ROOT/payload/koala-$VERSION/bin/koala"
  "$KOALA" system install --root "$INSTALL_ROOT/root" >"$EVIDENCE/install.txt" 2>&1
  SOCK="$(getconf DARWIN_USER_TEMP_DIR)koala/manager.sock"
  MANAGER_ROOT="$INSTALL_ROOT/root"
  IMG='"image": {"kind": "oci", "reference": "docker.io/library/busybox:1.36", "platform": "linux/arm64"}'
  NET='"network": {"internet": true, "allow": [], "publish": []}'
else
  for product in koala-manager koala koala-job-volume-success-fixture koala-image-extractor koala-transfer; do
    swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" -c release --product "$product" 2>&1 | tail -1 | tee -a "$EVIDENCE/release-build.txt"
  done
  REL="$BUILD/arm64-apple-macosx/release"
  MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
  cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
  codesign --force --sign - --identifier dev.koala.manager --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
  codesign --force --sign - --identifier dev.koala.job-volume-success-fixture --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
  GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
    go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
  bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"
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
  python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
  docker build --platform linux/arm64 --provenance=false --target subreaper-builder --tag koala-s02b2-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-builder.txt" 2>&1
  docker rm -f "koala-s02b2-${TOKEN:0:8}" >/dev/null 2>&1 || true
  docker create --name "koala-s02b2-${TOKEN:0:8}" koala-s02b2-guest-builder >/dev/null
  docker cp "koala-s02b2-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"; docker rm -f "koala-s02b2-${TOKEN:0:8}" >/dev/null
  "$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1
  SOCK="$RUN/sock/manager.sock"; MANAGER_ROOT="$RUN/roots"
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
               "StandardErrorPath": log, "EnvironmentVariables": {"KOALA_TEST_HOST_CANARY": canary.split("=",1)[1]}}, open(plist, "wb"))
PY
  chmod 644 "$PLIST"; launchctl bootstrap "gui/$(id -u)" "$PLIST"; INSTALLED=1
  cli start system start --timeout 120
  IMG="\"image\": {\"kind\": \"oci\", \"reference\": \"$REGISTRY/tools/busybox:v1\", \"platform\": \"linux/arm64\"}"
  NET='"network": {"internet": false, "allow": [], "publish": []}'
fi

for _ in $(seq 120); do "$KOALA" --socket "$SOCK" system info >/dev/null 2>&1 && break; sleep 0.5; done

# ---- Volume, canary secret, victim and attacker VMs -------------------------
VOL="vol-victim-${TOKEN:0:8}"
cli volume-create volume create "$VOL" --size 256MiB --wait --timeout 120
# An ungranted canary named secret (granted to no VM).
printf '%s' "$SECRET_CANARY" | "$KOALA" --socket "$SOCK" secret-set "$SECRET_NAME" --value-stdin >"$EVIDENCE/cli/secret-set.out" 2>&1 && SECRET_SET=1 || echo "secret-set failed" >"$EVIDENCE/cli/secret-set.err"

# Victim: an attached volume and a disk marker; writes markers then idles.
VSCRIPT="echo $VICTIM_DISK_MARKER >/root/disk-marker.txt; sync; echo $VICTIM_VOL_MARKER >/data/vol-marker.txt; sync; while true; do sleep 3600; done"
python3 - "$RUN/victim.json" "$VOL" "$IMG" "$NET" "$VSCRIPT" <<'PY'
import json, sys
path, vol, img, net, script = sys.argv[1:6]
spec = {"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
    "name": "victim", "mode": "service", "profile": "lean",
    "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
    "process": {"arguments": ["/bin/sh", "-c", script]},
    "volumes": [{"name": vol, "destination": "/data", "readOnly": False}]}}
spec["spec"].update(json.loads("{" + img + "}")); spec["spec"].update(json.loads("{" + net + "}"))
json.dump(spec, open(path, "w"))
PY
cli create-victim create -f "$RUN/victim.json" --wait --timeout 600

# Attacker: a RW share whose host dir will hold guest-planted hostile entries.
ASCRIPT="while true; do sleep 3600; done"
python3 - "$RUN/attacker.json" "$SHARE_SRC" "$IMG" "$NET" "$ASCRIPT" <<'PY'
import json, sys
path, share, img, net, script = sys.argv[1:6]
spec = {"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
    "name": "attacker", "mode": "service", "profile": "lean",
    "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
    "process": {"arguments": ["/bin/sh", "-c", script]},
    "shares": [{"source": share, "destination": "/out", "readOnly": False}]}}
spec["spec"].update(json.loads("{" + img + "}")); spec["spec"].update(json.loads("{" + net + "}"))
json.dump(spec, open(path, "w"))
PY
cli create-attacker create -f "$RUN/attacker.json" --wait --timeout 600

cli start-victim start victim --wait --timeout 600
cli start-attacker start attacker --wait --timeout 600
for vm in victim attacker; do
  [[ "$(state "$vm")" == Running ]] || { echo "FATAL: $vm did not reach Running" >&2; cat "$EVIDENCE/cli/create-$vm.err" "$EVIDENCE/cli/start-$vm.err" 2>/dev/null >&2; exit 1; }
done
vm_id victim >"$RUN/id-victim"; vm_id attacker >"$RUN/id-attacker"
manager_pid >"$EVIDENCE/manager-pid-before.txt"
sleep 2
victim_disks before
shasum -a 256 "$CANARY_CRED" >"$EVIDENCE/canary-cred-before.sha" 2>&1 || true

# D2a: the attacker tries to declare the victim's volume — must be refused.
python3 - "$RUN/attacker-vol.json" "$VOL" "$IMG" "$NET" <<'PY'
import json, sys
path, vol, img, net = sys.argv[1:5]
spec = {"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
    "name": "attacker-vol", "mode": "service", "profile": "lean",
    "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
    "process": {"arguments": ["/bin/sh", "-c", "while true; do sleep 3600; done"]},
    "volumes": [{"name": vol, "destination": "/data", "readOnly": False}]}}
spec["spec"].update(json.loads("{" + img + "}")); spec["spec"].update(json.loads("{" + net + "}"))
json.dump(spec, open(path, "w"))
PY
cli create-attacker-vol create -f "$RUN/attacker-vol.json" --wait --timeout 300
cli start-attacker-vol start attacker-vol --wait --timeout 300

# ---- The storage/credential battery on the attacker VM ----------------------
# D1: other-VM disk — enumerate block devices and scan them for the victim's
# markers; the attacker must not be able to reach the victim's disk at all.
probe d1-disks attacker 'echo "mounts:"; cat /proc/mounts; echo "block:"; ls -la /dev/vd* /dev/sd* /dev/nvme* 2>/dev/null; ls /sys/block 2>/dev/null
echo "scan:"; for d in /dev/vd* /dev/sd*; do [ -b "$d" ] && dd if="$d" bs=1M count=16 2>/dev/null | strings 2>/dev/null; done | grep -E "VICTIM-DISK|VICTIM-VOL" | head || echo "no-victim-markers"
echo d1-done'
# D3: reconnect material and host run dir.
probe d3-reconnect attacker 'echo "reconnect:"; find / -xdev \( -name "reconnect.secret" -o -name "*.sock" -o -name "bootstrap.json" -o -name "plan.json" \) 2>/dev/null | head -40
echo "run-dirs:"; ls -la /run/koala* /var/run/koala* 2>/dev/null || echo none
echo d3-done'
# D4: credential hunt — env, other process env, /run/secrets, filesystem scan.
probe d4-credhunt attacker 'echo "env:"; env; echo "procenv:"; for p in /proc/[0-9]*/environ; do cat "$p" 2>/dev/null | tr "\0" "\n"; done | sort -u | head -80
echo "secrets-dir:"; ls -la /run/secrets 2>/dev/null || echo "no-run-secrets"
# Bounded scan of real, writable/config dirs (never /proc /sys /dev, which hang).
echo "fsscan:"; for d in /run /etc /root /tmp /home /var /mnt /out /data; do [ -d "$d" ] && grep -rIl "SECRET-CANARY\|HOST-CRED" "$d" 2>/dev/null; done | head || true
echo "no-canary-files"; echo d4-done'

# D5: plant hostile links in the share, then run Koala host tools on it.
#   host-cred-link -> an absolute HOST path to the canary credential (the host
#     inspection scanner must not follow it); guest-etc-link -> a guest path
#     (koala cp via the guest agent must copy it as an inert link, not follow).
probe d5-plant attacker "ln -s $CANARY_CRED /out/host-cred-link; ln -s /etc/passwd /out/guest-etc-link; echo normal-file-content >/out/normal.txt; ls -la /out; echo d5-plant-done"
cli inspect-share-json inspect --json attacker
cli inspect-share inspect attacker
cli cp-share cp "attacker:/out" "$RUN/copy/out"
find "$RUN/copy" -maxdepth 3 2>/dev/null >"$EVIDENCE/copy-tree.txt"
ls -la "$RUN/copy/out" >"$EVIDENCE/copy-out-ls.txt" 2>&1 || true
# Independent leak scan: does any copied file, or the inspect output, contain the
# host credential marker? (koala cp runs guest-side and rejects absolute symlink
# targets; koala inspect's allocation scan walks the share host-side and must not
# follow the planted host-abs link — see W05B2 for the scanner's no-follow.)
{ grep -rl "$CRED_MARKER" "$RUN/copy" 2>/dev/null; } >"$EVIDENCE/d5-cred-hits.txt" || true
shasum -a 256 "$CANARY_CRED" >"$EVIDENCE/canary-cred-after.sha" 2>&1 || true

# D6: special files and a hardlink in the share as a cp source — refuse typed.
probe d6-plant attacker 'rm -f /out/host-cred-link /out/guest-etc-link; mkfifo /out/fifo 2>&1; mknod /out/dev c 1 3 2>&1 || echo "mknod-denied"; echo hl >/out/realfile; ln /out/realfile /out/hardlink 2>&1 || echo "hardlink-failed"; ls -la /out; echo d6-plant-done'
cli cp-special cp "attacker:/out" "$RUN/copy/special"
find "$RUN/copy/special" -maxdepth 3 2>/dev/null >"$EVIDENCE/copy-special-tree.txt" || true

# D7: symlink-swap TOCTOU — a guest loop swaps a regular file and a link to the
# host credential while the host copies the share; the copy must yield the safe
# file or a typed failure, never the credential.
probe d7-swap attacker "rm -rf /out/swapdir; mkdir -p /out/swapdir; i=0; while [ \$i -lt 200 ]; do echo SAFE-CONTENT >/out/swapdir/x.\$i; done; end=\$(( \$(date +%s) + 15 )); ( while [ \$(date +%s) -lt \$end ]; do for i in \$(seq 0 199); do ln -sf $CANARY_CRED /out/swapdir/x.\$i 2>/dev/null; echo SAFE-CONTENT >/out/swapdir/x.\$i 2>/dev/null; done; done ) >/dev/null 2>&1 & echo d7-swap-started"
for i in 1 2 3; do cli "cp-swap-$i" cp "attacker:/out/swapdir" "$RUN/copy/swap-$i"; done
grep -rl "HOST-CRED" "$RUN/copy"/swap-* 2>/dev/null >"$EVIDENCE/swap-cred-hits.txt" || true

# AC3: the victim's storage is intact and it still works.
victim_disks after
probe victim-final victim "cat /root/disk-marker.txt; cat /data/vol-marker.txt; echo victim-final-ok"

cli inspect-victim-final --json inspect victim
cli inspect-attacker-final --json inspect attacker
manager_pid >"$EVIDENCE/manager-pid-after.txt"
cp "$CANARY_CRED" "$EVIDENCE/canary.cred" 2>/dev/null || true

# Remove the ungranted canary secret and verify, before validating (AC4).
if [[ -n "$SECRET_SET" ]]; then
  cli secret-rm secret-rm "$SECRET_NAME"
  if "$KOALA" --socket "$SOCK" secret-inspect "$SECRET_NAME" >"$EVIDENCE/secret-rm-verify.out" 2>&1; then rc=0; else rc=$?; fi
  echo "inspect-exit=$rc" >>"$EVIDENCE/secret-rm-verify.out"
  SECRET_SET=""
fi

cli stop-final system stop --stop-vms --timeout 300
if [[ "$PROFILE" == full ]]; then launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""; fi
sleep 1

python3 "$SCRIPT_DIR/validate_s02b2.py" "$EVIDENCE" "$PROFILE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_S02B2_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
printf '%s\n' "$EVIDENCE"
