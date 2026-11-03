#!/bin/bash
# L16 (#257): S04B's endurance campaign on a KVM Linux host, through the
# installed, systemd-managed manager in the whole-manager harness
# (linux_system_harness.sh). See docs/tasks/L16.md. Steps:
#   1. setup: the signed runtimes .1 and .2 published, Koala installed (.1)
#      and upgraded (.2), so both lean bundles are on hand for runtime
#      update and rollback; logs.completedRetentionHours 1; the host's
#      conditions recorded;
#   2. the sampler (l16_sampler.py) as root in its own system unit, one
#      sample a minute;
#   3. the campaign (l16_driver.py campaign): the lean and full density
#      stages, the endurance stage with its faults, the final
#      reconciliation;
#   4. the logout/login campaign: VMs running and a long command
#      (logout-prepare), then as root linger off and terminate-user, what
#      is left recorded, linger on (a login), then logout-check;
#   5. the evidence copied out and validated (validate_l16.py).
# Prints the validator's PASS, FAIL and NOTE lines and its RESULT line.
#
#   test-l16.sh [SCHEDULE]   (default scripts/fixtures/l16-full.json; the
#                             harness's proof is scripts/fixtures/l16-short.json)
#   test-l16.sh --restarts N (#279: the same setup, then the driver's
#                             restarts phase: N full-VM restarts under load,
#                             and a PASS or FAIL line per kind of operation)
#   test-l16.sh --scenarios N (#279: N cycles of a full-VM restart and one
#                             of the campaign's faults, in rotation)
# L16_UPGRADE (R05B4B): the release the setup upgrades to, a folder in
# .artifacts/release-linux (default 0.1.0-linux-amd64.2); L16_UPGRADE_TRUST:
# its trust file, relative to the repository, for one signed with a test key.
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
RESTARTS=""; PHASE=restarts
case "${1:-}" in
  --restarts) RESTARTS="${2:?--restarts N}"; set -- scripts/fixtures/l16-short.json ;;
  --scenarios) RESTARTS="${2:?--scenarios N}"; PHASE=scenarios; set -- scripts/fixtures/l16-short.json ;;
esac
SCHEDULE="${1:-scripts/fixtures/l16-full.json}"
lsh_init l16 "" ""
cp "$ROOT/$SCHEDULE" "$OUT/schedule.json"
{
  echo "schedule: $SCHEDULE; upgrade: ${L16_UPGRADE:-0.1.0-linux-amd64.2}"; date -u +%FT%TZ; uname -a; nproc; free -m; df -h /
  echo "load: $(cat /proc/loadavg)"
  echo "containers:"; docker ps --format '{{.Names}} {{.Image}} {{.Status}}'
} >"$OUT/host.txt" 2>&1
lsh_start
lsh_setup
UPGRADE="${L16_UPGRADE:-0.1.0-linux-amd64.2}"
UPGRADE_TRUST="${L16_UPGRADE_TRUST:+/src/$L16_UPGRADE_TRUST}"
lsh_publish "/releases/$UPGRADE" "$UPGRADE" "${UPGRADE_TRUST:-/src/packaging/trust/koala-release-2.json}"
lsh_payload 0.0.2-l16 "$UPGRADE" "$UPGRADE_TRUST"
docker exec -e UPGRADE="$UPGRADE" "$NAME" bash -c 'python3 - <<PY
import json, os
digest = lambda r: json.load(open(f"/releases/{r}/release.json"))["runtimes"]["lean"]["digest"]
json.dump({"lean1": digest("0.1.0-linux-amd64.1"), "lean2": digest(os.environ["UPGRADE"])},
          open("/home/koala-test/lean-digests.json", "w"))
PY
chown koala-test /home/koala-test/lean-digests.json; cat /home/koala-test/lean-digests.json' >"$OUT/lean-digests.json" 2>>"$OUT/setup.log" \
  || { echo "FAIL the lean digests (see $OUT/setup.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }

# Install .1, upgrade to .2 (both bundles imported), then the registry pin
# and the one-hour log retention, and the manager restarted with them.
lsh_user '
  set -e
  PIN=$(cat pin)
  payload/bin/koala system install --registry-leaf-sha256 $PIN
  payload-0.0.2-l16/bin/koala system install --registry-leaf-sha256 $PIN
  CONFIG=$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; c[\"logs\"]={\"perRunMiB\":16,\"totalMiB\":256,\"completedRetentionHours\":1}; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
  systemctl --user restart koala-manager.service
  for i in $(seq 100); do [ -S $XDG_RUNTIME_DIR/koala/manager.sock ] && break; sleep 0.2; done
  mkdir -p ~/l16
  payload/bin/koala system info --json
' >"$OUT/install.log" 2>&1 || { echo "FAIL install (see $OUT/install.log)"; tail -5 "$OUT/install.log"; echo "RESULT 0 passed, 1 failed"; exit 1; }

docker exec "$NAME" systemd-run --unit l16-sampler --quiet \
  python3 -I /src/scripts/l16_sampler.py /home/koala-test/l16 koala-test 60 >>"$OUT/setup.log" 2>&1 \
  || { echo "FAIL the sampler (see $OUT/setup.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }

driver() {
  docker exec -u koala-test -e XDG_RUNTIME_DIR=/run/user/1001 -w /home/koala-test "$NAME" \
    python3 -I /src/scripts/l16_driver.py "$@" /home/koala-test/l16
}
if [ -n "$RESTARTS" ]; then
  echo "$PHASE started $(date -u +%FT%TZ); evidence in $OUT"
  driver "$PHASE" "$RESTARTS" >"$OUT/driver.log" 2>&1; echo "$PHASE exit $?" >>"$OUT/driver.log"
  docker exec "$NAME" systemctl stop l16-sampler >/dev/null 2>&1
  docker exec "$NAME" bash -c 'cd /home/koala-test/l16 && tar --exclude=tmp -cf - .' | tar -C "$OUT" -xf - 2>>"$OUT/setup.log"
  lsh_collect
  docker exec -u koala-test "$NAME" journalctl --user -u koala-manager.service --no-pager \
    >"$OUT/manager-journal-full.log" 2>&1
  python3 -I - "$OUT" <<'PY' | tee "$OUT/validation.txt"
import json, os, sys
out = sys.argv[1]
read = lambda n: [json.loads(l) for l in open(os.path.join(out, n))] if os.path.exists(os.path.join(out, n)) else []
checks = [(c["ok"], c["label"], c.get("detail", "")) for c in read("checks.jsonl")]
by_kind = {}
for o in read("ops.jsonl"):
    by_kind.setdefault(o["kind"], []).append(o)
for kind in sorted(by_kind):
    failed = [o for o in by_kind[kind] if not o["ok"]]
    checks.append((not failed, f"{kind}: {len(by_kind[kind]) - len(failed)} of {len(by_kind[kind])} succeeded",
                   json.dumps([{k: f[k] for k in ("minute", "target", "detail")} for f in failed[:3]])))
restarted = len([o for o in by_kind.get("env.stop", []) if o["stage"] in ("restarts", "scenarios")])
checks.append((restarted >= 1, f"restarts: {restarted} full-VM restarts ran", ""))
faults = read("faults.jsonl")
if faults:
    checks.append((all(f.get("end") for f in faults), f"faults: {len(faults)} injected and ended", ""))
for kind in ("job.logs", "lean.exec"):
    checks.append((len(by_kind.get(kind, [])) >= restarted, f"restarts: the load ran ({kind}, {len(by_kind.get(kind, []))} times)", ""))
for ok, label, detail in checks:
    print(("PASS " if ok else "FAIL ") + label + (f" -- {detail[:400]}" if detail and not ok else ""))
failed = sum(1 for c in checks if not c[0])
print(f"RESULT {len(checks) - failed} passed, {failed} failed")
PY
  grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation.txt"
  exit
fi
echo "campaign started $(date -u +%FT%TZ); evidence in $OUT"
driver campaign "/src/$SCHEDULE" >"$OUT/driver.log" 2>&1; echo "campaign exit $?" >>"$OUT/driver.log"

# The logout/login campaign.
driver logout-prepare >>"$OUT/driver.log" 2>&1; echo "logout-prepare exit $?" >>"$OUT/driver.log"
docker exec -i "$NAME" python3 -I - <<'PY' >>"$OUT/driver.log" 2>&1
import json, os, pwd, subprocess, time
uid = pwd.getpwnam("koala-test").pw_uid
KOALA = ("koala-manager", "koala-confine", "cloud-hypervisor", "virtiofsd", "koala-net", "koala-broker")
def left():
    found = []
    for p in os.listdir("/proc"):
        try:
            if p.isdigit() and os.stat(f"/proc/{p}").st_uid == uid and os.path.basename(os.readlink(f"/proc/{p}/exe")) in KOALA:
                found.append(open(f"/proc/{p}/cmdline", "rb").read().replace(b"\0", b" ").decode(errors="replace")[:160])
        except OSError:
            pass
    return found
before = left()
started = time.time()
subprocess.run(["loginctl", "disable-linger", "koala-test"])
subprocess.run(["loginctl", "terminate-user", "koala-test"])
while time.time() - started < 180 and (left() or subprocess.run(["systemctl", "is-active", "--quiet", f"user@{uid}.service"]).returncode == 0):
    time.sleep(1)
record = {"before": len(before), "left": left(), "seconds": round(time.time() - started, 1),
          "userManager": subprocess.run(["systemctl", "is-active", f"user@{uid}.service"], capture_output=True, text=True).stdout.strip()}
subprocess.run(["pkill", "-u", "koala-test", "-x", "koala"])  # the driver's own exec client, outside the session
open("/home/koala-test/l16/logout-root.jsonl", "a").write(json.dumps(record) + "\n")
subprocess.run(["loginctl", "enable-linger", "koala-test"])
for _ in range(60):
    if os.path.exists(f"/run/user/{uid}/systemd/private"):
        break
    time.sleep(1)
print("logout:", json.dumps(record))
PY
driver logout-check >>"$OUT/driver.log" 2>&1; echo "logout-check exit $?" >>"$OUT/driver.log"

docker exec "$NAME" systemctl stop l16-sampler >/dev/null 2>&1
docker exec "$NAME" bash -c 'cd /home/koala-test/l16 && tar --exclude=tmp -cf - .' | tar -C "$OUT" -xf - 2>>"$OUT/setup.log"
lsh_collect
# #279: the manager's whole journal, not lsh_collect's last 200 lines.
docker exec -u koala-test "$NAME" journalctl --user -u koala-manager.service --no-pager \
  >"$OUT/manager-journal-full.log" 2>&1
python3 -I "$ROOT/scripts/validate_l16.py" "$OUT/schedule.json" "$OUT" | tee "$OUT/validation.txt"
grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation.txt"
