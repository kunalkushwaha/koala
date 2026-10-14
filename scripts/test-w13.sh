#!/bin/bash
# W13: stopping a lean VM signals its workload first. On the launchd
# production manager (B01A3's setup, with this checkout's build), Alpine
# service VMs with volumes:
#   trapper  traps SIGTERM: writes "term", cleans up for 2 s, writes "clean",
#            exits 0 (AC1: markers present, stop takes about 2 s, not 10)
#   ignorer  ignores SIGTERM (AC2: stopped about 10 s later, Stopped)
#   env      an environment VM with no running execution (AC4: quick stop)
# A reader VM then shows each volume's markers.
#
#   test-w13.sh
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
IMAGE=docker.io/library/alpine:3
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w13/evidence/$STAMP"
BUILD="${KOALA_W13_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w13-$TAG"
mkdir -p "$EVIDENCE/cases" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w13/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w13/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed" >&2; exit 1
fi
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
echo "evidence: $EVIDENCE"
INSTALLED=""
cleanup() {
  if [[ -n "$INSTALLED" ]]; then
    "$KOALA" --socket "$SOCK" system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
    launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  fi
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT TERM
{ sw_vers; swift --version 2>&1 | head -1; go version; git -C "$ROOT" rev-parse HEAD; echo "status:"
  git -C "$ROOT" status --short; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"

# --- Build: production binaries and the guest tools (as B01A3; no broker in D07a).
for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tail -1 >>"$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-transfer" "$RUN/koala-transfer"
cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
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
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w13-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w13-$TAG" >/dev/null 2>&1 || true
docker create --name "koala-w13-$TAG" koala-w13-guest-builder >/dev/null
docker cp "koala-w13-$TAG:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-w13-$TAG:/koala-transfer" "$RUN/agents/koala-transfer"
docker rm -f "koala-w13-$TAG" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"

python3 - "$RUN/manager.json" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("registryLeafSHA256", None)
c["networkHelper"] = sys.argv[2]
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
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

K() { "$KOALA" --socket "$SOCK" "$@"; }
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; K "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
now() { python3 -c 'import time; print(f"{time.time():.2f}")'; }
timed_stop() {  # VM: stop --wait, recording the seconds it took
  local t0; t0="$(now)"
  kcase "stop-$1" -- stop "$1" --wait --timeout 120
  python3 -c "import sys; print(f'{float(sys.argv[2]) - float(sys.argv[1]):.2f}')" "$t0" "$(now)" >"$EVIDENCE/cases/stop-$1.seconds"
  kcase "inspect-$1" -- inspect "$1" --json
}
TRAPPER='echo started > /data/marks; trap "echo term >> /data/marks; sleep 2; echo clean >> /data/marks; sync; exit 0" TERM; while true; do sleep 1 & wait $!; done'
IGNORER='trap "" TERM; echo started > /data/marks; sync; exec sleep 3600'
K system start --timeout 120 >"$EVIDENCE/cases/system-start.out" 2>&1
kcase volume-a -- volume create w13-a --size 128MiB --wait
kcase volume-b -- volume create w13-b --size 128MiB --wait
kcase create-trapper -- create trapper --image "$IMAGE" --mode service --volume w13-a:/data --wait --timeout 600 -- /bin/sh -c "$TRAPPER"
kcase create-ignorer -- create ignorer --image "$IMAGE" --mode service --volume w13-b:/data --wait --timeout 600 -- /bin/sh -c "$IGNORER"
kcase create-env -- create env --image "$IMAGE" --wait --timeout 600
for vm in trapper ignorer env; do kcase "start-$vm" -- start "$vm" --wait --timeout 600; done
sleep 3
for vm in trapper ignorer env; do timed_stop "$vm"; done
kcase create-reader -- create reader --image "$IMAGE" --mode service --volume w13-a:/a:ro --volume w13-b:/b:ro \
  --wait --timeout 600 -- sleep 600
kcase start-reader -- start reader --wait --timeout 600
kcase marks -- exec reader -- /bin/sh -c 'echo "a: $(cat /a/marks | tr "\n" " ")"; echo "b: $(cat /b/marks | tr "\n" " ")"'
kcase stop-reader -- stop reader --wait --timeout 120
for vm in trapper ignorer env reader; do kcase "rm-$vm" -- rm "$vm" --wait --timeout 120; done
kcase volume-rm-a -- volume rm w13-a
kcase volume-rm-b -- volume rm w13-b
K system stop --stop-vms --timeout 300 >/dev/null 2>&1 || true
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
for _ in $(seq 0 20); do pgrep -f -- "--run-dir $RUN/rt/" >/dev/null || break; sleep 0.5; done
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
date +%s >"$EVIDENCE/ended-epoch.txt"
cleanup; trap - EXIT
python3 - "$EVIDENCE" <<'PY' | tee "$EVIDENCE/validation.txt"
import json, os, sys
E = sys.argv[1]
read = lambda *p: open(os.path.join(E, *p)).read() if os.path.exists(os.path.join(E, *p)) else ""
checks = []
def check(cond, label, detail=""):
    checks.append((bool(cond), label, detail))
seconds = {vm: float(read("cases", f"stop-{vm}.seconds") or 999) for vm in ("trapper", "ignorer", "env")}
state = {vm: json.loads(read("cases", f"inspect-{vm}.out") or "{}").get("observedState") for vm in ("trapper", "ignorer", "env")}
marks = dict(line.split(": ", 1) for line in read("cases", "marks.out").splitlines() if ": " in line)
for vm in ("trapper", "ignorer", "env"):
    check(read("cases", f"start-{vm}.exit").strip() == "0" and read("cases", f"stop-{vm}.exit").strip() == "0",
          f"{vm}: started and stopped", read("cases", f"stop-{vm}.err")[-200:])
check(marks.get("a", "").split() == ["started", "term", "clean"], "AC1: the trapper got SIGTERM and finished its cleanup",
      marks.get("a"))
check(2.0 <= seconds["trapper"] < 8.0, f"AC1: its stop took {seconds['trapper']:.1f} s (its 2 s cleanup, not the 10 s limit)")
check(marks.get("b", "").split() == ["started"], "AC2: the ignorer wrote nothing more", marks.get("b"))
check(9.0 <= seconds["ignorer"] < 20.0, f"AC2: its stop took {seconds['ignorer']:.1f} s (the 10 s limit, then killed)")
check(seconds["env"] < 6.0, f"AC4: the environment VM stopped in {seconds['env']:.1f} s")
check(all(s == "Stopped" for s in state.values()), "every VM ended Stopped", str(state))
check(read("workers-final.txt").strip() == "", "no worker remains")
failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
PY
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
