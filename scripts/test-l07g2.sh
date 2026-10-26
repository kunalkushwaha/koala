#!/bin/bash
# L07G2: a VM through the whole manager on Linux, as a person runs it. L06F3's
# privileged container (systemd as PID 1, a lingering user, /dev/kvm) and local
# TLS registry, which also serves a busybox image (the runtime build's static
# amd64 busybox). The payload adds L02's pinned cloud-hypervisor and virtiofsd
# and koala-confine to L06F3's (staging them is L09). Then, as that user, in
# the user's systemd session, with the real CLI:
#   install   koala system install: the signed Linux runtime, the manager
#   create    an environment VM from the registry's busybox
#   start     start --wait, exec (the guest's architecture), list
#   restart   stop --wait, start --wait, exec: the guest's file persisted
#   procs     koala-confine supervises the worker; cloud-hypervisor holds its
#             own filter; nothing names the run once it is stopped
#   rm        rm --wait
#   job       koala run: the job's exit status, and its VM removed
# Prints one PASS or FAIL line per check and a RESULT line.
#
#   test-l07g2.sh [RELEASE [RUNTIME_BUILD]]
#     (defaults .artifacts/release-linux/0.1.0-linux-amd64.1, .artifacts/runtime-linux/build-3)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init l07g2 "${1:-}" "${2:-}"
lsh_start
lsh_setup

# As the user, inside the user's systemd session (systemd-run --user), as a
# login is. Each step prints "$ COMMAND", its output and "[exit N]".
lsh_user '
  PIN=$(cat pin); REGISTRY=$(cat registry); K=payload/bin/koala
  run() { echo "\$ $*"; "$@"; echo "[exit $?]"; }
  procs() { echo "\$ procs $1"; python3 procs.py $1; echo "[exit $?]"; }
  run $K system install --registry-leaf-sha256 $PIN
  CONFIG=$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
  run systemctl --user restart koala-manager.service
  for i in $(seq 100); do [ -S $XDG_RUNTIME_DIR/koala/manager.sock ] && break; sleep 0.2; done
  run $K create box --image $REGISTRY/tools/busybox:v1 --mode environment --cpus 1 --memory 512 --disk 1024 --wait
  run $K start box --wait
  run $K exec box -- /bin/sh -c "busybox uname -m; busybox uname -r; echo persisted > /mark; busybox cat /mark"
  run $K list
  procs supervisor
  procs worker
  procs hypervisor
  run $K stop box --wait
  run $K start box --wait
  run $K exec box -- /bin/sh -c "busybox cat /mark"
  run $K stop box --wait
  procs stopped
  run $K rm box --wait
  echo "\$ $K run --image $REGISTRY/tools/busybox:v1 -- /bin/sh -c ..."
  $K run --image $REGISTRY/tools/busybox:v1 -- /bin/sh -c "echo job; exit 3" > job.out 2>&1; code=$?
  cat job.out; echo "[exit $code]"
  run $K execution inspect $(grep -o "execution [0-9a-f-]*" job.out | head -1 | cut -d" " -f2)
  # A job'"'"'s VM is removed after koala run returns: up to 60 s.
  for i in $(seq 60); do [ "$($K list --json)" = "{\"items\":[]}" ] && break; sleep 1; done
  run $K list --json
' >"$OUT/cli.log" 2>&1
lsh_collect
cat "$OUT/cli.log"

python3 -I - "$OUT" <<'PY' | tee "$OUT/validation.txt"
import json, os, re, sys
out = sys.argv[1]
log = open(os.path.join(out, "cli.log")).read()
steps = []  # (command, body), in order; the CLI's path is dropped
for chunk in re.split(r"^\$ ", log, flags=re.M)[1:]:
    head, _, rest = chunk.partition("\n")
    steps.append((head.replace("payload/bin/koala ", "koala "), rest))
def step(prefix, n=0):
    found = [b for h, b in steps if h.startswith(prefix)]
    return found[n] if n < len(found) else ""
def ok(text): return re.search(r"\[exit 0\]\s*$", text.strip() + "\n") is not None
def exit_of(text):
    m = re.search(r"\[exit (\d+)\]", text); return int(m.group(1)) if m else -1
checks = []
def check(passed, label, detail=""): checks.append((bool(passed), label, detail))
# The output alone: without the exit marker and koala exec's own lines (the
# execution's ID before, and its end after).
def body(text): return "\n".join(l for l in text.splitlines()
                                 if not l.startswith(("[exit", "execution ", "koala: execution ")))
check(ok(step("koala system install")), "koala system install succeeds", step("koala system install")[-400:])
check(ok(step("systemctl --user restart")), "the manager restarts with the registry pinned", step("systemctl")[-300:])
check(ok(step("koala create")), "koala create makes the VM from the registry's busybox", step("koala create")[-400:])
check(ok(step("koala start")), "koala start --wait starts it", step("koala start")[-400:])
first = step("koala exec")
check(ok(first) and body(first).splitlines()[:1] == ["x86_64"] and "persisted" in first,
      "koala exec runs in the guest (x86_64) and writes a file", first[-400:])
listing = step("koala list")
check(ok(listing) and re.search(r"\bbox\b.*\brunning\b", listing, re.I), "koala list shows the VM running", listing[-400:])
supervisor = [l for l in step("procs supervisor").splitlines() if "koala-confine" in l]
worker = [l for l in step("procs worker").splitlines() if "koala-manager" in l]
hypervisor = [l for l in step("procs hypervisor").splitlines() if "cloud-hypervisor" in l]
# (L09F2) With namespaces, a VM has two: the outer one, in the manager's
# namespaces, and its child, the inner one, PID 1 of the VM's own; the worker
# is the inner one's child. Without, one, the worker's parent.
def field(line, name):
    found = re.search(name + r"=(\S+)", line)
    return found.group(1) if found else None
# (L10B) Through the gateway, the broker's and koala-net's koala-confine are
# listed too: keep the worker's parent and that one's parent.
by_pid = {l.split()[0]: l for l in supervisor}
chain, parent = [], field(worker[0], "ppid") if len(worker) == 1 else None
while parent in by_pid and len(chain) < 2:
    chain.insert(0, by_pid[parent]); parent = field(by_pid[parent], "ppid")
if chain: supervisor = chain
pids = [l.split()[0] for l in supervisor]
nested = (len(supervisor) == 2 and field(supervisor[1], "ppid") == pids[0]
          and field(supervisor[0], "nspid") == pids[0] and field(supervisor[1], "nspid") == "1")
check((len(supervisor) == 1 or nested) and len(worker) == 1 and "nnp=1" in worker[0]
      and pids and field(worker[0], "ppid") == pids[-1],
      "koala-confine supervises one confined worker" + (" (outer and inner supervisor)" if nested else ""),
      step("procs supervisor") + step("procs worker"))
def filters(line): return int(re.search(r"filters=(\d+)", line).group(1)) if line else 0
check(len(hypervisor) == 1 and filters(hypervisor[0]) > filters(worker[0] if worker else ""),
      "cloud-hypervisor holds its own filter on top of the worker's", step("procs hypervisor"))
check(ok(step("koala stop")), "koala stop --wait stops it", step("koala stop")[-300:])
check(ok(step("koala start", 1)), "koala start --wait starts it again", step("koala start", 1)[-300:])
second = step("koala exec", 1)
check(ok(second) and body(second).strip() == "persisted", "the guest's file persisted across the restart", second[-300:])
check(ok(step("koala stop", 1)), "koala stop --wait stops it again", step("koala stop", 1)[-300:])
check([l for l in step("procs stopped").splitlines() if l and not l.startswith("[exit")] == [],
      "once stopped, no process names a hypervisor directory", step("procs stopped"))
check(ok(step("koala rm")), "koala rm --wait removes it", step("koala rm")[-300:])
job = step("koala run")
check(exit_of(job) == 3 and "job" in job, "koala run returns the job's exit status (3)", job[-400:])
final = step("koala list", 1)
try:
    vms = json.loads(body(final))
    names = [v.get("name") for v in vms["items"]]
except (ValueError, KeyError, TypeError):
    names = None
check(ok(final) and names == [], "afterwards no VM is left (the job's VM was removed)", final[-400:])
failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(("PASS " if passed else "FAIL ") + label + (f" -- {detail!r}" if detail and not passed else ""))
print(f"RESULT {len(checks) - len(failed)} passed, {len(failed)} failed")
PY
grep -q "^RESULT .* 0 failed" "$OUT/validation.txt"
