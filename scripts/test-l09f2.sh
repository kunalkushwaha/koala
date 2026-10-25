#!/bin/bash
# L09F2: end to end, as an unprivileged user, Koala's processes in their own
# namespaces. Needs Koala's AppArmor profile loaded on this host
# (packaging/linux/apparmor/koala: it lets the installed koala-manager and
# koala-confine, under ~/.local/share/koala/versions/, create user namespaces);
# without it the test stops at its first check. In L07G2's harness, with this
# tree's debug build (LSH_BUILD_DIR, built here first):
#   1. The manager finds namespaces available, through the package's
#      koala-confine (L10B), which starts the broker, koala-net's session and
#      each VM's worker.
#   2. With two VMs running (one with a network and a shared folder) and the
#      broker holding a credential, each process's namespaces, against the
#      manager's (/proc/PID/ns, readable to the user that owns them):
#      - the broker and koala-net's session: their own user, PID and mount
#        namespaces; the host's network;
#      - each VM's inner koala-confine, worker, cloud-hypervisor, virtiofsd
#        and koala-net device: one set of their own user, PID, mount and
#        network namespaces, not the other VM's; the outer koala-confine:
#        the manager's.
#   3. Each one's /proc (seen through /proc/PID/root/proc) lists only its
#      namespace's processes; a VM's network namespace has only `lo`.
#   4. The VMs run commands and read the shared folder; they stop and are
#      removed; uninstall leaves nothing.
# Prints one PASS or FAIL line per check and a RESULT line.
#   test-l09f2.sh
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init l09f2
export LSH_BUILD_DIR=/build/l09f2/debug
docker run --rm -v "$ROOT":/src:ro -v koala-linux-build:/build "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1
  git config --global --add safe.directory "*"; cd /src; mkdir -p /build/l09f2/tmp; export TMPDIR=/build/l09f2/tmp
  for p in koala koala-transfer koala-manager koala-image-extractor koala-broker koala-confine koala-runtime; do
    swift build --build-path /build/l09f2 --product $p 2>&1 | tail -1
  done' >"$OUT/build.log" 2>&1 || { echo "FAIL the build (see $OUT/build.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
lsh_start
lsh_setup "$LSH_BUILD_DIR/koala-manager" >"$OUT/setup.log" 2>&1 \
  || { echo "FAIL setup (see $OUT/setup.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
lsh_user '
  PIN=$(cat pin); REG=$(cat registry)
  K() { payload/bin/koala --socket $XDG_RUNTIME_DIR/koala/manager.sock "$@"; }
  payload/bin/koala system install --registry-leaf-sha256 $PIN >install.out 2>&1
  payload/bin/koala system check >check.out 2>&1
  printf "l09f2-value-0123456789" | K credential set l09f2-key --value-stdin >credential.out 2>&1
  mkdir -p ~/l09f2-share && echo l09f2-shared >~/l09f2-share/file
  K create box --image $REG/tools/busybox:v1 --mode environment --cpus 1 --memory 512 --disk 1024 \
    --mount "$HOME/l09f2-share:/mnt/share" --wait >create.out 2>&1
  K start box --wait >start.out 2>&1; echo $? >start.exit
  K create box2 --image $REG/tools/busybox:v1 --mode environment --cpus 1 --memory 512 --disk 1024 --wait >create2.out 2>&1
  K start box2 --wait >start2.out 2>&1; echo $? >start2.exit
  K exec box -- /bin/sh -c "echo l09f2-hello; busybox cat /mnt/share/file" >exec.out 2>&1; echo $? >exec.exit
  K exec box2 -- /bin/sh -c "echo l09f2-box2" >exec2.out 2>&1; echo $? >exec2.exit
  grep "namespaces:" ~/.local/share/koala/logs/manager.log >manager-namespaces.txt 2>&1
  python3 - >namespaces.txt <<"PY"
import os
def words(pid):
    try: return open(f"/proc/{pid}/cmdline", "rb").read().decode(errors="replace").split("\0")
    except OSError: return []
def role(pid, w):
    name = os.path.basename(w[0]) if w and w[0] else ""
    if name == "koala-manager": return "manager" if "--config" in w else "worker" if "worker" in w else None
    if name == "koala-confine" and "--profile" in w:
        try: parent = int(open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[1])
        except Exception: return None
        return "inner-supervisor" if os.path.basename((words(parent) or [""])[0]) == "koala-confine" else "outer-supervisor"
    if name == "koala-broker": return "broker"
    if name == "koala-net": return "koala-net-device" if "--vhost-user" in w else "koala-net-session"
    if name in ("cloud-hypervisor", "virtiofsd"): return name
    return None
for pid in ["self"] + sorted(int(p) for p in os.listdir("/proc") if p.isdigit()):
    if pid == "self":
        r = "host"  # this shell: in the user session, as the manager is
    else:
        try:
            if os.stat(f"/proc/{pid}").st_uid != os.getuid(): continue
        except OSError: continue
        r = role(pid, words(pid))
        if not r: continue
    ns = {}
    for kind in ("user", "pid", "mnt", "net"):
        try:
            link = os.readlink(f"/proc/{pid}/ns/{kind}")
            ns[kind] = "".join(c for c in link if c.isdigit()) or "raw:" + link.replace(" ", "_")
        except Exception as error: ns[kind] = "unreadable:" + type(error).__name__
    try: seen = sum(1 for e in os.listdir(f"/proc/{pid}/root/proc") if e.isdigit())
    except Exception as error: seen = "unreadable:" + type(error).__name__
    try:
        devices = sorted(l.split(":")[0].strip() for l in open(f"/proc/{pid}/net/dev").read().splitlines()[2:])
    except Exception: devices = ["unreadable"]
    # (L10B) the program of the parent, by its command line (the outer
    # koala-confine is not readable through /proc/PID/exe).
    try: ppid = int(open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[1]) if pid != "self" else 0
    except Exception: ppid = 0
    parent = ((words(ppid) or ["-"])[0] or "-") if ppid else "-"
    program = ((words(pid) or ["-"])[0] or "-") if pid != "self" else "-"
    print(r, pid, " ".join(f"{k}={v}" for k, v in ns.items()), f"procs={seen}", "netdevs=" + ",".join(devices),
          "parent=" + parent, "program=" + program)
PY
  K stop box --wait >stop.out 2>&1; echo $? >stop.exit
  K stop box2 --wait >stop2.out 2>&1; echo $? >stop2.exit
  K rm box >/dev/null 2>&1; K rm box2 >/dev/null 2>&1
  payload/bin/koala system uninstall --purge --yes >uninstall.out 2>&1; echo $? >uninstall.exit
' >"$OUT/user.log" 2>&1
docker exec "$NAME" bash -c 'cd /home/koala-test && tar -cf - *.out *.exit *.txt 2>/dev/null' | tar -xf - -C "$OUT" 2>/dev/null
lsh_collect

python3 -I - "$OUT" <<'PY'
import os, sys
out = sys.argv[1]
passed = failed = 0
def read(name):
    path = os.path.join(out, name)
    return open(path, errors="replace").read().strip() if os.path.exists(path) else ""
def check(ok, label, detail=""):
    global passed, failed
    print(("PASS " if ok else "FAIL ") + label + ("" if ok or not detail else f" -- {detail[-500:]}"))
    passed += bool(ok); failed += not ok
check("namespaces: available" in read("manager-namespaces.txt"), "the manager finds namespaces available (the profile is loaded)",
      read("manager-namespaces.txt"))
check(any(l.split()[:2] == ["namespaces", "pass"] for l in read("check.out").splitlines()),
      "koala system check reports them", read("check.out"))
rows = {}
for line in read("namespaces.txt").splitlines():
    parts = line.split()
    fields = dict(p.split("=", 1) for p in parts[2:])
    rows.setdefault(parts[0], []).append(dict(fields, process=parts[1]))
# The manager is not dumpable (L09D): its /proc/PID/ns is not readable to its
# own user. This shell runs in the same user session, so its namespaces are
# the manager's, the host's.
manager = (rows.get("host") or [{}])[0]
check(bool(rows.get("manager")), "the manager is found", read("namespaces.txt"))
def same(a, b, kinds): return all(a.get(k) == b.get(k) and not a.get(k, "").startswith("unreadable") for k in kinds)
def other(a, b, kinds): return all(a.get(k) != b.get(k) and not a.get(k, "").startswith("unreadable") for k in kinds)
for role in ("broker", "koala-net-session"):
    found = rows.get(role, [])
    check(bool(found) and all(other(r, manager, ("user", "pid", "mnt")) for r in found),
          f"{role}: its own user, PID and mount namespaces", str(found))
    check(bool(found) and all(same(r, manager, ("net",)) for r in found), f"{role}: the host's network", str(found))
    check(bool(found) and all(isinstance(r["procs"], str) and r["procs"].isdigit() and int(r["procs"]) <= 2 for r in found),
          f"{role}: its /proc lists only its own namespace's processes", str(found))
# L10B: the package's koala-confine starts the namespaced helpers.
gateway = "/usr/lib/koala/libexec/koala/koala-confine"
check(f"helpers start through {gateway}" in read("manager-namespaces.txt"),
      "the manager starts its helpers through the package's koala-confine", read("manager-namespaces.txt"))
for role in ("broker", "koala-net-session"):
    found = rows.get(role, [])
    check(bool(found) and all(r.get("parent") == gateway for r in found),
          f"{role}: started by the package's koala-confine", str(found))
outer = rows.get("outer-supervisor", [])
check(bool(outer) and all(r.get("program") == gateway for r in outer),
      "each VM's outer koala-confine is the package's", str(outer))
check(len(outer) == 2 and all(same(r, manager, ("user", "pid", "mnt", "net")) for r in outer),
      "each VM's outer koala-confine stays in the manager's namespaces", str(outer))
vm_roles = ("inner-supervisor", "worker", "cloud-hypervisor", "koala-net-device")
for role in vm_roles + ("virtiofsd",):
    found = rows.get(role, [])
    check(bool(found) and all(other(r, manager, ("user", "pid", "mnt", "net")) for r in found),
          f"{role}: its own user, PID, mount and network namespaces", str(found))
# Per VM: group by user namespace; each group holds one of each VM role.
groups = {}
for role in vm_roles + ("virtiofsd",):
    for r in rows.get(role, []):
        groups.setdefault(r["user"], {}).setdefault(role, []).append(r)
check(len(groups) == 2, "the two VMs have separate namespaces", str(list(groups)))
check(all(all(role in g for role in vm_roles) for g in groups.values()),
      "within a VM, its supervisor, worker, hypervisor and network device share them", str(groups)[:500])
vm_rows = [r for role in vm_roles + ("virtiofsd",) for r in rows.get(role, [])]
check(bool(vm_rows) and all(r["netdevs"] == "lo" for r in vm_rows), "a VM's network namespace has only lo",
      str([(r["process"], r["netdevs"]) for r in vm_rows]))
check(bool(vm_rows) and all(r["procs"].isdigit() and int(r["procs"]) <= 8 for r in vm_rows),
      "a VM's /proc lists only its own processes", str([(r["process"], r["procs"]) for r in vm_rows]))
check(read("start.exit") == "0" and read("start2.exit") == "0", "both VMs start", read("start.out") + read("start2.out"))
check(read("exec.exit") == "0" and "l09f2-hello" in read("exec.out") and "l09f2-shared" in read("exec.out"),
      "a command runs, and reads the shared folder", read("exec.out"))
check(read("exec2.exit") == "0" and "l09f2-box2" in read("exec2.out"), "the second VM runs a command", read("exec2.out"))
check(read("stop.exit") == "0" and read("stop2.exit") == "0", "both VMs stop", read("stop.out") + read("stop2.out"))
check(read("uninstall.exit") == "0", "uninstall succeeds", read("uninstall.out"))
print(f"RESULT {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
