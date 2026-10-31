#!/bin/bash
# C18 (#270): a finished run's directory is removed, on a KVM Linux host,
# through the installed, systemd-managed manager in the whole-manager harness
# (linux_system_harness.sh). As the user, with the real CLI:
#   1. a manager from before C18 (the default build): a VM started, a command
#      run, stopped; a job run. Their directories are left behind (the bug);
#   2. an upgrade to C18's manager (`koala system install` of a payload with
#      it): its startup sweep removes them, and the console still reads
#      (`koala logs --serial`);
#   3. with C18's manager: the VM started and stopped again, and a job: their
#      directories go at once; a VM left running across a manager restart
#      keeps its directory and runs on; stopped, nothing is left.
# Prints one PASS or FAIL line per check and a RESULT line.
#
#   test-c18-linux.sh C18_BUILD_DIR   (in the build volume, e.g. /build/c18/debug)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
NEW="${1:?the C18 build directory in the build volume}"
lsh_init c18-linux "" ""
lsh_start
lsh_setup

lsh_user "
  PIN=\$(cat pin); REGISTRY=\$(cat registry); IMAGE=\$REGISTRY/tools/busybox:v1
  K=payload/bin/koala
  run() { echo \"\\\$ \$*\"; \"\$@\"; echo \"[exit \$?]\"; }
  dirs() { echo \"\\\$ dirs \$1\"; ls \$XDG_RUNTIME_DIR/koala/run | sort; echo '---'; ls \$XDG_RUNTIME_DIR/koala/c | sort; echo '[exit 0]'; }
  runid() { \$K inspect \$1 --json | python3 -c 'import json,sys; v=json.load(sys.stdin); print((v.get(\"vm\") or v).get(\"currentRunId\") or \"\")'; }
  run \$K system install --registry-leaf-sha256 \$PIN
  CONFIG=\$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)' \"\$CONFIG\" \"\$PIN\"
  systemctl --user restart koala-manager.service
  for i in \$(seq 100); do [ -S \$XDG_RUNTIME_DIR/koala/manager.sock ] && break; sleep 0.2; done
  # 1. Before C18.
  run \$K create box --image \$IMAGE --cpus 1 --memory 256 --disk 1024 --no-internet --wait
  run \$K start box --wait
  echo \"box-run-1 \$(runid box)\"
  run \$K exec box -- /bin/busybox echo hello
  run \$K stop box --wait
  run \$K run --image \$IMAGE --cpus 1 --memory 256 --disk 1024 -- /bin/busybox echo job-before
  dirs before
" >"$OUT/phase1.log" 2>&1
# C18's manager as an upgrade, as a user gets it: a payload with its
# manager (and so its worker), its own install record.
docker exec -e NEW="$NEW" "$NAME" bash -c 'cp "$NEW/koala-manager" /home/koala-test/payload/libexec/koala/koala-manager
  cp /home/koala-test/reference /home/koala-test/reference-0.1.0-linux-amd64.1' >>"$OUT/setup.log" 2>&1
lsh_payload 0.0.2-c18 0.1.0-linux-amd64.1
lsh_user "
  PIN=\$(cat pin); K=payload-0.0.2-c18/bin/koala
  run() { echo \"\\\$ \$*\"; \"\$@\"; echo \"[exit \$?]\"; }
  dirs() { echo \"\\\$ dirs \$1\"; ls \$XDG_RUNTIME_DIR/koala/run | sort; echo '---'; ls \$XDG_RUNTIME_DIR/koala/c | sort; echo '[exit 0]'; }
  # 2. The upgrade to C18's manager: the startup sweep.
  run \$K system install --registry-leaf-sha256 \$PIN
  CONFIG=\$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)' \"\$CONFIG\" \"\$PIN\"
  systemctl --user restart koala-manager.service
  for i in \$(seq 150); do \$K list >/dev/null 2>&1 && break; sleep 0.2; done
  dirs swept
  echo \"\\\$ sweep log\"; grep 'finished run directories' ~/.local/share/koala/logs/manager.log; echo '[exit 0]'
" >"$OUT/upgrade.log" 2>&1
BOX_RUN=$(sed -n 's/^box-run-1 //p' "$OUT/phase1.log")
lsh_user "
  REGISTRY=\$(cat registry); IMAGE=\$REGISTRY/tools/busybox:v1; K=payload-0.0.2-c18/bin/koala
  run() { echo \"\\\$ \$*\"; \"\$@\"; echo \"[exit \$?]\"; }
  dirs() { echo \"\\\$ dirs \$1\"; ls \$XDG_RUNTIME_DIR/koala/run | sort; echo '---'; ls \$XDG_RUNTIME_DIR/koala/c | sort; echo '[exit 0]'; }
  runid() { \$K inspect \$1 --json | python3 -c 'import json,sys; v=json.load(sys.stdin); print((v.get(\"vm\") or v).get(\"currentRunId\") or \"\")'; }
  run \$K logs box --serial --run $BOX_RUN
  run \$K list
  # 3. With C18's manager: a stopped VM's and a job's directories go at
  # once; a manager restart with a VM running keeps that VM's.
  run \$K start box --wait
  echo \"box-run-2 \$(runid box)\"
  run \$K stop box --wait
  run \$K run --image \$IMAGE --cpus 1 --memory 256 --disk 1024 -- /bin/busybox echo job-after
  # A job's VM is removed in the background after its command ends.
  for i in \$(seq 60); do \$K list --json | python3 -c 'import json,sys; sys.exit(any(v.get(\"mode\") == \"job\" for v in json.load(sys.stdin)[\"items\"]))' && break; sleep 1; done
  dirs after
  run \$K create live --image \$IMAGE --cpus 1 --memory 256 --disk 1024 --no-internet --wait
  run \$K start live --wait
  echo \"live-run \$(runid live)\"
  systemctl --user restart koala-manager.service
  for i in \$(seq 150); do \$K list >/dev/null 2>&1 && break; sleep 0.2; done
  dirs restarted
  run \$K exec live -- /bin/busybox echo still-live
  run \$K stop live --wait
  run \$K rm box --wait
  run \$K rm live --wait
  dirs end
" >"$OUT/phase2.log" 2>&1
BOX_RUN2=$(sed -n 's/^box-run-2 //p' "$OUT/phase2.log")
LIVE_RUN=$(sed -n 's/^live-run //p' "$OUT/phase2.log")
lsh_collect
cat "$OUT/phase1.log" "$OUT/upgrade.log" "$OUT/phase2.log" >"$OUT/cli.log"

python3 -I - "$OUT" "$BOX_RUN" "$LIVE_RUN" "$BOX_RUN2" <<'PY' | tee "$OUT/validation.txt"
import os, re, sys
out, box, live, box2 = sys.argv[1:5]
text = open(os.path.join(out, "cli.log")).read()
def dirs(label):
    m = re.search(r"^\$ dirs " + label + r"\n(.*?)---\n(.*?)\[exit", text, re.S | re.M)
    return (m.group(1).split(), m.group(2).split()) if m else (None, None)
checks = []
def check(ok, label, detail=""): checks.append((bool(ok), label, detail))
before_runs, before_c = dirs("before")
swept_runs, swept_c = dirs("swept")
after_runs, after_c = dirs("after")
end_runs, end_c = dirs("end")
check(box, "the first run is known", box)
restarted_runs, restarted_c = dirs("restarted")
check(before_runs and box in before_runs and len(before_runs) >= 2 and len(before_c) >= 2,
      "before C18, terminated runs leave their directories (the bug)", f"{before_runs} {before_c}")
check(swept_runs == [] and swept_c == [], "the upgrade to C18's manager removes them at its startup",
      f"{swept_runs} {swept_c}")
sweep = re.search(r"removed (\d+) finished run directories", text)
check(sweep and int(sweep.group(1)) == len(before_runs), "the manager logs how many it removed",
      sweep.group(0) if sweep else "no log line")
check(live and restarted_runs == [live] and len(restarted_c) == 1 and "still-live" in text,
      "a manager restart with a VM running keeps that VM's directory, and the VM runs on",
      f"{restarted_runs} {restarted_c}")
serial = re.search(r"^\$ payload[^ ]*/bin/koala logs box --serial --run " + re.escape(box) + r"\n(.*?)\[exit (\d+)\]", text, re.S | re.M)
check(serial and serial.group(2) == "0" and len(serial.group(1)) > 200,
      "a swept run's console still reads (koala logs --serial --run)", serial.group(0)[-300:] if serial else "missing")
job = re.search(r"echo job-after\n(.*?)\[exit (\d+)\]", text, re.S)
check(job and job.group(2) == "0" and "job-after" in job.group(1), "a job runs with C18's manager",
      job.group(0)[-300:] if job else "missing")
check(box2 and after_runs == [] and after_c == [], "with C18's manager, a stopped VM's and a job's directories go at "
      "once", f"{after_runs} {after_c}")
check(end_runs == [] and end_c == [], "nothing is left at the end", f"{end_runs} {end_c}")
failed = [c for c in checks if not c[0]]
for ok, label, detail in checks:
    print(("PASS " if ok else "FAIL ") + label + (f" -- {detail}" if detail and not ok else ""))
print(f"RESULT {len(checks) - len(failed)} passed, {len(failed)} failed")
PY
grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation.txt"
