#!/bin/bash
# S04B (#256): the multi-VM endurance campaign on this Mac, ported from
# L16's test-l16.sh. See docs/tasks/S04B.md, "Adapted for this Mac (#256)".
# It installs a release built from main as the user's real Koala and runs
# the campaign against it with the real CLI. Steps:
#   1. preflight: refuses, changing nothing, if the lid is closed, the Mac is
#      on battery, under 60 GB are free, a VM is live, an s04b- VM or volume
#      exists, a harness port is taken, or the wakes don't match the
#      schedule or aren't scheduled (`pmset -g sched`);
#   2. setup: `$BUILD/bin/koala system install --stop-vms`; manager.json as
#      the install wrote it kept for the cleanup; logs.completedRetentionHours
#      1 and the manager restarted; busybox:1.36 pulled once and then used by
#      digest; the baseline (VMs, volumes, processes, listeners, run
#      directories, storage files, CLI transfers) recorded;
#   3. the sampler (s04b_sampler.py) and the campaign (s04b_driver.py), each
#      under `caffeinate -is`: the lean and full density stages, the
#      endurance stage with its faults and real sleeps, the final
#      reconciliation;
#   4. the evidence validated (validate_s04b.py): PASS and FAIL lines, NOTE
#      lines and a RESULT line.
# The cleanup trap (any exit) removes only s04b- VMs and volumes, restores
# manager.json and restarts the manager, and stops the sampler. It does not
# reinstall the user's own release: run /opt/homebrew/bin/koala system install.
#
#   S04B_BUILD=DIR [S04B_WAKES=T1,T2] test-s04b.sh [SCHEDULE]
#       SCHEDULE: scripts/fixtures/s04b-full.json (default; about 11 hours)
#       or scripts/fixtures/s04b-short.json (about 70 minutes plus the
#       retention wait, to prove the harness)
#   test-s04b.sh --plan [START_LOCAL_TIME] [SCHEDULE]
#       when each step would run, the wake times to schedule and the
#       `sudo pmset schedule wake` commands
#   S04B_BUILD=DIR test-s04b.sh --logout-prepare
#   S04B_BUILD=DIR test-s04b.sh --logout-check
#       the separate logout/login campaign (needs the user's hands)
#
# Environment: S04B_BUILD (an extracted package-release.sh archive: its
# bin/koala), S04B_WAKES (comma-separated local ISO times, one per sleep in
# the schedule, each scheduled beforehand with `sudo pmset schedule wake`),
# S04B_SKIP_SLEEP=1 (no sleeps: each is recorded as not run, and FAILs),
# S04B_OUT (the evidence directory), S04B_IMAGE, S04B_LEAN_ALT, S04B_PORT_BASE.
set -uo pipefail
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
KOALA_DIR="$HOME/Library/Application Support/Koala"
CONFIG="$KOALA_DIR/manager.json"
if [ -d "$HOME/work/koala/.artifacts" ]; then ARTIFACTS="$HOME/work/koala/.artifacts/s04b-mac"
else ARTIFACTS="$ROOT/.artifacts/s04b-mac"; fi
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
IMAGE_TAG="docker.io/library/busybox:1.36"

MODE=campaign
case "${1:-}" in
  --plan)
    shift
    START=""; SCHEDULE="scripts/fixtures/s04b-full.json"
    for arg in "$@"; do case "$arg" in *.json) SCHEDULE="$arg" ;; *) START="$arg" ;; esac; done
    case "$SCHEDULE" in /*) ;; *) SCHEDULE="$ROOT/$SCHEDULE" ;; esac
    exec python3 -I "$SCRIPT_DIR/s04b_driver.py" plan "$SCHEDULE" "$START" ;;
  --logout-prepare) MODE=logout-prepare ;;
  --logout-check) MODE=logout-check ;;
  -*) echo "usage: test-s04b.sh [SCHEDULE] | --plan [START] [SCHEDULE] | --logout-prepare | --logout-check" >&2; exit 2 ;;
esac
SCHEDULE="${1:-scripts/fixtures/s04b-full.json}"
case "$SCHEDULE" in /*) ;; *) SCHEDULE="$ROOT/$SCHEDULE" ;; esac
[ "$MODE" = campaign ] || SCHEDULE=""

BUILD="${S04B_BUILD:-}"
if [ -z "$BUILD" ] || [ ! -x "$BUILD/bin/koala" ]; then
  echo "FAIL S04B_BUILD must name an extracted release (its bin/koala); nothing was changed"
  echo "RESULT 0 passed, 1 failed"; exit 1
fi
K="$BUILD/bin/koala"
export S04B_KOALA="$K"

if [ "$MODE" = logout-check ]; then
  OUT="${S04B_OUT:-$(cat "$ARTIFACTS/logout-latest" 2>/dev/null)}"
  [ -n "$OUT" ] && [ -f "$OUT/logout.jsonl" ] || {
    echo "FAIL no logout-prepare evidence found; run test-s04b.sh --logout-prepare first; nothing was changed"
    echo "RESULT 0 passed, 1 failed"; exit 1; }
else
  if [ "$MODE" = campaign ]; then OUT="${S04B_OUT:-$ARTIFACTS/$STAMP}"; else OUT="${S04B_OUT:-$ARTIFACTS/$STAMP-logout}"; fi
  mkdir -p "$OUT"
fi
chmod 700 "$OUT"
# A frozen copy of the harness: editing the checkout during a run changes nothing.
mkdir -p "$OUT/harness"
for f in s04b_driver.py s04b_sampler.py validate_s04b.py test-s04b.sh; do
  [ -f "$OUT/harness/$f" ] || cp "$SCRIPT_DIR/$f" "$OUT/harness/$f"
done
H="$OUT/harness"
driver() { python3 -I "$H/s04b_driver.py" "$@" "$OUT"; }
koala_json() { "$K" "$@" --json 2>/dev/null; }
fail_out() {  # LABEL: one FAIL line and the RESULT line, then exit 1 (the trap cleans up)
  echo "FAIL $1"; echo "RESULT 0 passed, 1 failed"; exit 1
}

host_conditions() {
  {
    echo "date: $(date -u +%FT%TZ) (local $(date +%FT%T%z))"
    echo "harness: $(git -C "$ROOT" rev-parse HEAD 2>/dev/null) $(git -C "$ROOT" status --short scripts 2>/dev/null | tr '\n' ' ')"
    echo "build: $BUILD ($("$K" --version 2>&1))"; echo "schedule: ${SCHEDULE:-none}"
    sw_vers; uname -a
    echo "memory: $(sysctl -n hw.memsize) bytes; cpus: $(sysctl -n hw.ncpu)"
    echo "load: $(sysctl -n vm.loadavg)"; memory_pressure -Q 2>/dev/null | tail -1
    echo "free: $(df -k "$KOALA_DIR" | tail -1)"
    pmset -g batt; pmset -g therm
    ioreg -r -k AppleClamshellState -d 1 | grep -E '"AppleClamshellState"'
    echo "scheduled power events:"; pmset -g sched
    echo "S04B_WAKES=${S04B_WAKES:-} S04B_SKIP_SLEEP=${S04B_SKIP_SLEEP:-}"
    echo "Virtualization processes (Docker Desktop's are not Koala's):"
    ps -axo pid,ppid,rss,lstart,command | grep -E 'com.apple.Virtualization.VirtualMachine' | grep -v grep | cut -c1-200
    echo "heaviest processes:"; ps -axo pid,rss,%cpu,comm -m | head -15
    echo "docker containers:"; docker ps --format '{{.Names}} {{.Image}} {{.Status}}' 2>&1 | head -20
  } >"$OUT/host$1.txt" 2>&1
}

pull_image() {  # the lean image, pulled once (the internet is used only here), then used by digest
  if [ -n "${S04B_IMAGE:-}" ]; then echo "{\"reference\": \"$S04B_IMAGE\"}" >"$OUT/image.json"; return 0; fi
  "$K" image pull "$IMAGE_TAG" --wait --timeout 600 >"$OUT/image-pull.log" 2>&1 || return 1
  local digest
  digest="$(koala_json image list | python3 -I -c '
import json, sys
for i in json.load(sys.stdin).get("items", []):
    if i.get("reference", "").endswith("library/busybox:1.36") and i.get("platform") == "linux/arm64":
        print(i["manifestDigest"]); break')"
  [ -n "$digest" ] || return 1
  S04B_IMAGE="docker.io/library/busybox@$digest"
  local by=digest
  # If a reference by digest can't be pulled, the tag is used, and recorded.
  "$K" image pull "$S04B_IMAGE" --wait --timeout 600 >>"$OUT/image-pull.log" 2>&1 || { S04B_IMAGE="$IMAGE_TAG"; by=tag; }
  printf '{"tag": "%s", "digest": "%s", "reference": "%s", "by": "%s"}\n' \
    "$IMAGE_TAG" "$digest" "$S04B_IMAGE" "$by" >"$OUT/image.json"
}

remove_ours() {  # stop and remove only s04b- VMs and volumes, through the CLI
  local names
  names="$(koala_json list | python3 -I -c '
import json, sys
print("\n".join(v["name"] for v in json.load(sys.stdin).get("items", []) if v.get("name", "").startswith("s04b-")))' 2>/dev/null)"
  for vm in $names; do
    "$K" stop "$vm" --wait --timeout 300 </dev/null >>"$OUT/cleanup.log" 2>&1
    "$K" rm "$vm" --wait --timeout 300 </dev/null >>"$OUT/cleanup.log" 2>&1 && echo "removed VM $vm" >>"$OUT/cleanup.log"
  done
  names="$(koala_json volume list | python3 -I -c '
import json, sys
print("\n".join(v["name"] for v in json.load(sys.stdin).get("items", []) if v.get("name", "").startswith("s04b-")))' 2>/dev/null)"
  for volume in $names; do
    "$K" volume rm "$volume" --wait --timeout 120 </dev/null >>"$OUT/cleanup.log" 2>&1 \
      && echo "removed volume $volume" >>"$OUT/cleanup.log"
  done
}

SAMPLER=""; RESTORE=""
stop_sampler() {
  [ -n "$SAMPLER" ] || return 0
  touch "$OUT/sampler.stop"
  for _ in $(seq 20); do kill -0 "$SAMPLER" 2>/dev/null || break; sleep 0.5; done
  if kill -0 "$SAMPLER" 2>/dev/null; then pkill -P "$SAMPLER" 2>/dev/null; kill "$SAMPLER" 2>/dev/null; fi
  SAMPLER=""
}
cleanup() {
  local status=$?
  trap - EXIT INT TERM
  stop_sampler
  echo "cleanup $(date -u +%FT%TZ), exit $status" >>"$OUT/cleanup.log"
  if "$K" list --json </dev/null >/dev/null 2>&1 || "$K" system start --timeout 120 </dev/null >>"$OUT/cleanup.log" 2>&1; then
    remove_ours
  fi
  if [ -n "$RESTORE" ] && [ -f "$RESTORE" ]; then
    cp "$RESTORE" "$CONFIG" && echo "restored manager.json as the install wrote it" >>"$OUT/cleanup.log"
    "$K" system stop </dev/null >>"$OUT/cleanup.log" 2>&1
    "$K" system start --timeout 120 </dev/null >>"$OUT/cleanup.log" 2>&1
  fi
  echo "NOTE cleanup: only s04b- VMs and volumes were removed (see $OUT/cleanup.log)."
  echo "NOTE Koala is still the build from $BUILD. Restore your own release with: /opt/homebrew/bin/koala system install"
  exit "$status"
}

# --- the logout/login campaign -------------------------------------------------------
if [ "$MODE" = logout-prepare ]; then
  host_conditions -logout
  driver preflight >"$OUT/preflight.log" 2>&1 \
    || { sed 's/^REFUSED /FAIL preflight: /' "$OUT/preflight.log"; echo "RESULT 0 passed, 1 failed"; exit 1; }
  installed="$(koala_json system info | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["manager"]["version"])' 2>/dev/null)"
  built="$("$K" --version 2>/dev/null | awk '{print $2}')"
  [ "$installed" = "$built" ] || fail_out "the installed manager is $installed, not the build's $built; run the campaign (which installs it) first; nothing was changed"
  trap 'stop_sampler; remove_ours; echo "NOTE logout-prepare failed: its VMs were removed"; exit 1' INT TERM
  pull_image || fail_out "the image pull (see $OUT/image-pull.log)"
  export S04B_IMAGE
  driver baseline >>"$OUT/setup.log" 2>&1 || fail_out "the baseline (see $OUT/setup.log)"
  if ! driver logout-prepare >"$OUT/driver.log" 2>&1; then
    remove_ours; fail_out "logout-prepare (see $OUT/driver.log); its VMs were removed"
  fi
  echo "$OUT" >"$ARTIFACTS/logout-latest"
  python3 -I -c '
import json, sys
for c in map(json.loads, open(sys.argv[1])):
    print(("PASS " if c["ok"] else "FAIL ") + c["label"] + ("" if c["ok"] else " -- " + c["detail"][:300]))' "$OUT/checks.jsonl"
  echo "Now log out and log back in, then run: S04B_BUILD=$BUILD $SCRIPT_DIR/test-s04b.sh --logout-check"
  exit 0
fi
if [ "$MODE" = logout-check ]; then
  trap 'remove_ours; echo "NOTE only s04b- VMs and volumes were removed"; echo "NOTE Koala is still the build from $BUILD. Restore your own release with: /opt/homebrew/bin/koala system install"' EXIT
  host_conditions -logout-check
  S04B_IMAGE="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["reference"])' "$OUT/image.json")"
  export S04B_IMAGE
  driver logout-check >>"$OUT/driver.log" 2>&1; echo "logout-check exit $?" >>"$OUT/driver.log"
  python3 -I "$H/validate_s04b.py" --logout "$OUT" | tee "$OUT/validation-logout.txt"
  grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation-logout.txt"
  exit
fi

# --- the campaign ------------------------------------------------------------------------
cp "$SCHEDULE" "$OUT/schedule.json" || fail_out "no schedule $SCHEDULE"
host_conditions ""
S04B_SCHEDULE="$OUT/schedule.json" driver preflight >"$OUT/preflight.log" 2>&1 \
  || { sed 's/^REFUSED /FAIL preflight: /' "$OUT/preflight.log"; echo "RESULT 0 passed, 1 failed"; exit 1; }
trap cleanup EXIT INT TERM
echo "setup $(date -u +%FT%TZ); evidence in $OUT"

# Install the build. `system install` rewrites manager.json, keeping its
# logs, audit, maximumActiveConnections and registryLeafSHA256 keys: so the
# file the install wrote (without our retention) is the one restored.
cp "$CONFIG" "$OUT/manager.json.before-install" 2>/dev/null
cp "$KOALA_DIR/install-state.json" "$OUT/install-state.before.json" 2>/dev/null
"$K" system install --stop-vms </dev/null >"$OUT/install.log" 2>&1 || fail_out "install (see $OUT/install.log)"
cp "$CONFIG" "$OUT/manager.json.installed" && RESTORE="$OUT/manager.json.installed"
cp "$HOME/Library/LaunchAgents/dev.koala.manager.plist" "$OUT/launch-agent.plist" 2>/dev/null
python3 -I - "$CONFIG" <<'PY' || fail_out "manager.json's log retention"
import json, sys
c = json.load(open(sys.argv[1]))
c["logs"] = {"perRunMiB": 16, "totalMiB": 256, "completedRetentionHours": 1}
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cp "$CONFIG" "$OUT/manager.json.run"
"$K" system stop </dev/null >>"$OUT/install.log" 2>&1
"$K" system start --timeout 120 </dev/null >>"$OUT/install.log" 2>&1 || fail_out "the manager didn't start (see $OUT/install.log)"
koala_json system info >"$OUT/system-info.json"
python3 -I -c '
import json, sys
info = json.load(open(sys.argv[1]))
sys.exit(0 if info["manager"]["retention"]["completedLogHours"] == 1 else 1)' "$OUT/system-info.json" \
  || fail_out "the manager doesn't report completedLogHours 1 (see $OUT/system-info.json)"
pull_image || fail_out "the image pull (see $OUT/image-pull.log)"
export S04B_IMAGE
driver baseline >>"$OUT/setup.log" 2>&1 || fail_out "the baseline (see $OUT/setup.log)"

caffeinate -is python3 -I "$H/s04b_sampler.py" "$OUT" 60 >>"$OUT/sampler.log" 2>&1 &
SAMPLER=$!
echo "campaign started $(date -u +%FT%TZ)"
caffeinate -is python3 -I "$H/s04b_driver.py" campaign "$OUT/schedule.json" "$OUT" >"$OUT/driver.log" 2>&1
echo "campaign exit $?" >>"$OUT/driver.log"
stop_sampler

# The manager's lines written during the run (UTC-timestamped since C38).
FROM="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["managerLogBytes"])' "$OUT/baseline.json" 2>/dev/null || echo 0)"
tail -c "+$((FROM + 1))" "$KOALA_DIR/logs/manager.log" >"$OUT/manager-run.log" 2>/dev/null
python3 -I "$H/validate_s04b.py" "$OUT/schedule.json" "$OUT" | tee "$OUT/validation.txt"
grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation.txt"
