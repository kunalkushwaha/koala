#!/bin/bash
# L09D: Koala's processes leave no core with their memory. In L07G2's harness,
# with the installed manager, a VM with a network and a shared folder runs and
# the broker holds a credential. Then, as the user:
#   1. Each live process's state: the manager, the broker, koala-net's
#      session and the image extractor (started as S04 starts it) are not
#      dumpable (their /proc/PID files belong to root); the
#      worker, its koala-confine, cloud-hypervisor, virtiofsd and koala-net's
#      vhost-user device stay dumpable (their supervisor needs ptrace access);
#      every one the manager started has coredump_filter 0 and a core limit
#      of 0 (the extractor here is started from the user's shell).
#   2. Crashes, read from the host's systemd-coredump journal (the kernel's
#      core handler is the host's; the evidence user is in `adm`):
#      cloud-hypervisor and the worker, sent SIGXCPU, leave a core without
#      memory (each well under its resident memory); the broker and the
#      manager, sent SIGXCPU, leave none. (Its default action dumps core, no
#      Koala program handles it, and it is checked not blocked first. Swift's backtracer and Rust's
#      handler catch a SIGSEGV another process sends, print, and carry on.)
#      (L09F2) A helper that is PID 1 of its own PID namespace (the broker,
#      with namespaces) ignores a signal from outside that it has no handler
#      for, as the kernel treats every namespace's init. A real crash is a
#      fault, which reaches it anyway, so it is crashed by one: fault.py
#      attaches (the user owns its user namespace), points its main thread
#      at address 0, and lets it go.
#   3. (L09G) Every one of those processes starts with no signal blocked.
# Prints one PASS or FAIL line per check and a RESULT line.
#   test-l09d.sh
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init l09d
# The tree's debug programs and koala-net (check-linux's build, with the pinned Go).
docker run --rm -v "$ROOT":/src:ro -v koala-linux-build:/build "$IMAGE" bash -c '
  set -e
  apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1
  git config --global --add safe.directory "*"; cd /src; export TMPDIR=/build/tmp
  for p in koala koala-transfer koala-manager koala-image-extractor koala-broker koala-confine koala-runtime koala-extractor-host-test; do
    swift build --build-path /build --product $p 2>&1 | tail -1
  done
  cd NetworkHelper && CGO_ENABLED=0 GOFLAGS=-mod=readonly GOCACHE=/build/go-cache GOMODCACHE=/build/go-mod \
    /build/go-1.26.2/go/bin/go build -trimpath -buildvcs=false -o /build/koala-net ./cmd/koala-net' >"$OUT/build.log" 2>&1 \
  || { echo "FAIL the build (see $OUT/build.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
VERSION="0.0.1-l09d-$(basename "$OUT" | tr -d 'TZ')"
SINCE="$(date '+%Y-%m-%d %H:%M:%S')"
lsh_start
lsh_setup /build/debug/koala-manager "$VERSION" >"$OUT/setup.log" 2>&1 \
  || { echo "FAIL setup (see $OUT/setup.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
lsh_user '
  PIN=$(cat pin); REG=$(cat registry)
  K() { payload/bin/koala --socket $XDG_RUNTIME_DIR/koala/manager.sock "$@"; }
  payload/bin/koala system install --registry-leaf-sha256 $PIN >install.out 2>&1
  printf "l09d-value-0123456789" | K credential set l09d-key --value-stdin >credential.out 2>&1
  mkdir -p ~/l09d-share && echo shared >~/l09d-share/file
  K create box --image $REG/tools/busybox:v1 --mode environment --cpus 1 --memory 512 --disk 1024 \
    --mount "$HOME/l09d-share:/mnt/share" --wait >create.out 2>&1
  K start box --wait >start.out 2>&1; echo $? >start.exit
  # A second VM: its worker is crashed on its own (a crashed hypervisor ends
  # its worker too).
  K create box2 --image $REG/tools/busybox:v1 --mode environment --cpus 1 --memory 512 --disk 1024 --wait >create2.out 2>&1
  K start box2 --wait >start2.out 2>&1; echo $? >start2.exit
  K exec box -- /bin/sh -c "busybox cat /mnt/share/file; busybox dd if=/dev/urandom of=/tmp/fill bs=1M count=64 2>/dev/null; echo filled" >exec.out 2>&1
  # The extractor as S04 starts it (L08E3): confined, then waiting on its plan.
  mkfifo plan.fifo
  /build/debug/koala-extractor-host-test inspect 3 4 3<>plan.fifo 4>extractor.result 2>extractor.err &
  sleep 3
  # Each process: role, pid, dumpable, exe readable, coredump_filter, core limit, RSS.
  # (L09F2) Dumpable is read from the owner of /proc/PID/status, root for a
  # process that is not: a readable exe is no proof once the process is in a
  # user namespace its user owns (that owner may read it either way).
  python3 - >state.txt <<"PY"
import os, re
def role(words):
    name = os.path.basename(words[0]) if words else ""
    if name == "koala-manager": return "manager" if "--config" in words else "worker" if "worker" in words else None
    if name == "koala-confine": return "supervisor" if "--profile" in words else None
    if name == "koala-broker": return "broker"
    if name == "koala-net": return "koala-net-device" if "--vhost-user" in words else "koala-net-session"
    if name in ("koala-image-extractor", "koala-extractor-host-test"): return "extractor"
    if name in ("cloud-hypervisor", "virtiofsd"): return name
    return None
for pid in sorted(int(p) for p in os.listdir("/proc") if p.isdigit()):
    try:
        words = open(f"/proc/{pid}/cmdline", "rb").read().decode(errors="replace").split("\0")
        if os.stat(f"/proc/{pid}").st_uid != os.getuid(): continue
    except OSError:
        continue
    r = role(words)
    if not r: continue
    try: dumpable = "yes" if os.stat(f"/proc/{pid}/status").st_uid == os.getuid() else "no"
    except OSError as e: dumpable = e.strerror
    try: os.readlink(f"/proc/{pid}/exe"); readable = "yes"
    except PermissionError: readable = "refused"
    except OSError as e: readable = e.strerror
    try: flt = open(f"/proc/{pid}/coredump_filter").read().strip()
    except OSError as e: flt = e.strerror
    limits = open(f"/proc/{pid}/limits").read()
    core = re.search(r"Max core file size\s+(\S+)\s+(\S+)", limits)
    status = open(f"/proc/{pid}/status").read()
    rss = re.search(r"VmRSS:\s+(\d+)", status)
    blocked = re.search(r"SigBlk:\s+(\S+)", status)
    mask = blocked.group(1) if blocked else "unknown"
    print(r, pid, f"dumpable={dumpable}", f"exe={readable}", f"filter={flt}", f"core={core.group(1)}/{core.group(2)}",
          f"rss_kb={rss.group(1) if rss else 0}", f"blocked={mask}")
PY
  kill %1 2>/dev/null
  # Crashes (SIGXCPU): cloud-hypervisor and the worker (dumpable, no memory), then the
  # broker and the manager (not dumpable). Each must end within 30 s on its own.
  # (L09F2) A namespace init ignores SIGXCPU from outside; a fault reaches it.
  cat >fault.py <<"PY"
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
libc.ptrace.restype = ctypes.c_long
libc.ptrace.argtypes = [ctypes.c_long, ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p]
pid = int(sys.argv[1])
def ptrace(request, data=None):
    if libc.ptrace(request, pid, None, data) == -1:
        raise OSError(ctypes.get_errno(), f"ptrace {request:#x}: {os.strerror(ctypes.get_errno())}")
ptrace(0x4206)  # PTRACE_SEIZE
ptrace(0x4207)  # PTRACE_INTERRUPT
os.waitpid(pid, 0x40000000)  # __WALL
regs = (ctypes.c_ulonglong * 27)()  # x86_64 user_regs_struct
ptrace(12, ctypes.addressof(regs))  # PTRACE_GETREGS
regs[15] = 2**64 - 1  # orig_rax: no system call to restart
regs[16] = 0  # rip
ptrace(13, ctypes.addressof(regs))  # PTRACE_SETREGS
ptrace(17)  # PTRACE_DETACH: it runs on, at address 0
PY
  crash() {  # ROLE SIGNAL: the first of its processes still running
    pid=""
    for p in $(awk -v r=$1 "\$1==r {print \$2}" state.txt); do kill -0 $p 2>/dev/null && { pid=$p; break; }; done
    [ -n "$pid" ] || { echo "$1 none"; return; }
    # The signal must be deliverable (not blocked), or "no core" means nothing.
    blocked=$(awk "/^SigBlk/ {print \$2}" /proc/$pid/status)
    number=$(kill -l $2)
    if [ $(( 0x$blocked >> (number - 1) & 1 )) = 1 ]; then echo "$1 $pid blocked"; return; fi
    if [ "$(awk "/^NSpid/ {print \$NF}" /proc/$pid/status)" = 1 ]; then
      how=fault; python3 fault.py $pid 2>>fault.err || { echo "$1 $pid fault-failed"; return; }
    else
      how=SIG$2; kill -$2 $pid
    fi
    # Ended: gone, or a zombie its parent has not reaped yet (kill -0 still succeeds on one).
    for i in $(seq 60); do
      { ! kill -0 $pid 2>/dev/null || [ "$(cut -d")" -f2 /proc/$pid/stat 2>/dev/null | cut -d" " -f2)" = Z ]; } \
        && { echo "$1 $pid $how ended"; return; }
      sleep 0.5
    done
    kill -KILL $pid; echo "$1 $pid $how hung"
  }
  { crash cloud-hypervisor XCPU; sleep 5; crash worker XCPU; crash broker XCPU; crash manager XCPU; } >crashes.txt
  sleep 5
' >"$OUT/user.log" 2>&1
docker exec "$NAME" bash -c 'cd /home/koala-test && tar -cf - *.out *.exit *.txt extractor.err fault.err 2>/dev/null' | tar -xf - -C "$OUT" 2>/dev/null
lsh_collect
# The host's core handler's records since the start, for this run's version path.
journalctl --no-pager -o json --since "$SINCE" MESSAGE_ID=fc2e22bc6ee647b6b90729ab34a250b1 >"$OUT/coredumps.json" 2>"$OUT/coredumps.err"

python3 -I - "$OUT" "$VERSION" <<'PY'
import json, os, sys
out, version = sys.argv[1:3]
passed = failed = 0
def read(name):
    path = os.path.join(out, name)
    return open(path, errors="replace").read().strip() if os.path.exists(path) else ""
def check(ok, label, detail=""):
    global passed, failed
    print(("PASS " if ok else "FAIL ") + label + ("" if ok or not detail else f" -- {detail[-400:]}"))
    passed += bool(ok); failed += not ok
check(read("start.exit") == "0" and "filled" in read("exec.out") and "shared" in read("exec.out"),
      "a VM with a network and a shared folder runs", read("start.out") + read("exec.out"))
check(read("start2.exit") == "0", "a second VM runs", read("start2.out"))
rows = {}
for line in read("state.txt").splitlines():
    parts = line.split()
    fields = dict(p.split("=", 1) for p in parts[2:])
    rows.setdefault(parts[0], []).append(dict(fields, pid=parts[1]))
for role, dumpable in (("manager", False), ("broker", False), ("koala-net-session", False), ("extractor", False),
                       ("worker", True), ("supervisor", True), ("cloud-hypervisor", True), ("virtiofsd", True),
                       ("koala-net-device", True)):
    found = rows.get(role, [])
    check(bool(found), f"{role} is running", read("state.txt"))
    if not found:
        continue
    check(all(r["dumpable"] == ("yes" if dumpable else "no") and (r["exe"] == "yes" or not dumpable) for r in found),
          f"{role} is {'dumpable (its supervisor needs ptrace access)' if dumpable else 'not dumpable'}", str(found))
    # L09G: every process starts with no signal blocked (before, one spawned
    # by the manager inherited its thread's mask: SIGTERM, SIGINT, SIGXCPU...).
    # cloud-hypervisor blocks SIGINT, SIGTERM and SIGWINCH itself once it runs
    # (its signal thread takes them): that mask, not the spawning thread's.
    own = "0000000008004002" if role == "cloud-hypervisor" else "0000000000000000"
    check(all(r["blocked"] == own for r in found),
          f"{role} has no signal blocked" + (" but the three it blocks itself" if role == "cloud-hypervisor" else ""), str(found))
    if role == "extractor":
        continue  # started from the user's shell here; in production it inherits the manager's
    check(all(r["filter"] == "00000000" and r["core"] == "0/0" for r in found),
          f"{role}: coredump_filter 0 and core limit 0", str(found))
crashes = dict((l.split()[0], l.split()[1:]) for l in read("crashes.txt").splitlines())
records = []
for line in read("coredumps.json").splitlines():
    record = json.loads(line)
    if f"/{version}/" in record.get("COREDUMP_EXE", "") or f"/{version}/" in record.get("COREDUMP_CMDLINE", ""):
        records.append(record)
def record_for(name):
    return [r for r in records if os.path.basename(r.get("COREDUMP_EXE", "")) == name]
for role, name in (("cloud-hypervisor", "cloud-hypervisor"), ("worker", "koala-manager")):
    ended = crashes.get(role, ["", "missing"])[-1] == "ended"
    matches = [r for r in record_for(name) if (role == "worker") == ("worker" in r.get("COREDUMP_CMDLINE", ""))]
    rss = max((int(r["rss_kb"]) for r in rows.get(role, [])), default=0)
    sizes = []
    for r in matches:
        path = r.get("COREDUMP_FILENAME", "")
        sizes.append(os.stat(path).st_size if path and os.path.exists(path) else -1)
    check(ended and len(matches) == 1, f"{role}, crashed, leaves one core record", f"{crashes.get(role)} {len(matches)}")
    check(sizes and all(0 <= s < 1_000_000 for s in sizes) and rss > 20_000,
          f"{role}'s core holds no memory ({sizes} bytes compressed, resident {rss} KB)", f"{sizes} {rss}")
for role, name in (("broker", "koala-broker"), ("manager", "koala-manager")):
    ended = crashes.get(role, ["", "missing"])[-1] == "ended"
    matches = [r for r in record_for(name) if (role == "manager") == ("--config" in r.get("COREDUMP_CMDLINE", ""))]
    how = crashes.get(role, [""])[1] if len(crashes.get(role, [])) == 3 else "?"
    check(ended, f"{role}, crashed ({'a fault: PID 1 of its namespace' if how == 'fault' else how}), ended on its own",
          str(crashes.get(role)) + " " + read("fault.err"))
    check(not matches, f"{role} left no core record", str([m.get("COREDUMP_CMDLINE") for m in matches]))
check(read("coredumps.err") == "", "the host's core records were readable", read("coredumps.err"))
print(f"RESULT {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
