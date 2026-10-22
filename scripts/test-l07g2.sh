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
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
RELEASE="$(CDPATH= cd -- "${1:-$ROOT/.artifacts/release-linux/0.1.0-linux-amd64.1}" && pwd)"
BUILD="$(CDPATH= cd -- "${2:-$ROOT/.artifacts/runtime-linux/build-3}" && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
TOOLS="$ROOT/Experiments/L02/.work"
CH_SHA="829af01ff075bb96c4f183905134c453a88d68cbabdc6b87df21098842581ee9"
VIRTIOFSD_SHA="57e4d45e35ab9d4849e8446643aced37093a996576b9a14b69f2cd73bf22a150"
NAME="koala-l07g2-$$"
OUT="$ROOT/.artifacts/l07g2/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT"
echo "evidence: $OUT"
[ "$(sha256sum <"$TOOLS/bin/cloud-hypervisor" | cut -d' ' -f1)" = "$CH_SHA" ] || { echo "FAIL cloud-hypervisor digest"; exit 1; }
[ "$(sha256sum <"$TOOLS/virtiofsd/virtiofsd" | cut -d' ' -f1)" = "$VIRTIOFSD_SHA" ] || { echo "FAIL virtiofsd digest"; exit 1; }
trap 'docker rm -f "$NAME" >/dev/null 2>&1' EXIT
KVM_GID="$(stat -c %g /dev/kvm)"
docker run -d --name "$NAME" --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
  -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$RELEASE":/release:ro -v "$TOOLS":/tools:ro \
  -v "$BUILD/guest-tools":/guest-tools:ro "$IMAGE" bash -c '
    apt-get update -qq >/dev/null && apt-get install -y -qq systemd systemd-sysv dbus dbus-user-session python3 openssl \
      libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1
    exec /lib/systemd/systemd' >/dev/null
for i in $(seq 180); do docker exec "$NAME" systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" && break; sleep 1; done

# Setup, as root: the user (kvm group), the registry with the busybox image,
# the release published to it, and the payload.
docker exec -e KVM_GID="$KVM_GID" "$NAME" bash -c '
  set -e
  groupadd -g "$KVM_GID" kvm-host 2>/dev/null || true
  useradd -m -G "$(getent group "$KVM_GID" | cut -d: -f1)" koala-test && loginctl enable-linger koala-test
  for i in $(seq 30); do [ -S /run/user/$(id -u koala-test)/systemd/private ] && break; sleep 1; done
  R=/root/registry; mkdir -p $R
  printf "%s" "l07g2-$(cat /proc/sys/kernel/random/uuid)" > $R/password
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout $R/key.pem -out $R/cert.pem \
    -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 >/dev/null 2>&1
  openssl x509 -in $R/cert.pem -outform der | sha256sum | cut -d" " -f1 > $R/pin
  (PYTHONDONTWRITEBYTECODE=1 nohup python3 /src/scripts/oci_registry_fixture.py --cert $R/cert.pem --key $R/key.pem \
    --ready $R/ready.json --audit $R/audit.jsonl --password-file $R/password \
    --busybox /guest-tools/busybox --architecture amd64 >$R/out.log 2>&1 &)
  for i in $(seq 100); do [ -f $R/ready.json ] && break; sleep 0.1; done
  REGISTRY=$(python3 -c "import json;print(json.load(open(\"$R/ready.json\"))[\"registry\"])")
  setpriv --reuid "$(stat -c %u /release)" --regid "$(stat -c %g /release)" --clear-groups env HOME=/tmp \
    /build/debug/koala-runtime publish --release /release --trust /src/packaging/trust/koala-release-2.json \
    --repository $REGISTRY/koala/runtime --tag 0.1.0-linux-amd64.1 --username developer --password-stdin \
    --pin-leaf-sha256 $(cat $R/pin) < $R/password > $R/publish.json
  python3 -c "import json;print(json.load(open(\"$R/publish.json\"))[\"reference\"])" > $R/reference
  P=/home/koala-test/payload; mkdir -p $P/bin $P/libexec/koala $P/share/koala
  cp /build/debug/koala /build/debug/koala-transfer $P/bin/
  cp /build/debug/koala-manager /build/debug/koala-image-extractor /build/debug/koala-broker /build/koala-net \
     /build/debug/koala-confine /tools/bin/cloud-hypervisor /tools/virtiofsd/virtiofsd $P/libexec/koala/
  cp /src/LICENSE $P/
  chmod -R go-w $P
  (cd $P && python3 - "$(cat $R/reference)" <<PY
import hashlib, json, os, sys
reference = sys.argv[1]
trust = json.load(open("/src/packaging/trust/koala-release-1.json"))
trust.update(json.load(open("/src/packaging/trust/koala-release-2.json")))
files = {}
for d, _, names in os.walk("."):
    for n in names:
        p = os.path.join(d, n)[2:]
        files[p] = hashlib.sha256(open(p, "rb").read()).hexdigest()
json.dump({"schemaVersion": 1, "version": "0.0.1-l07g2", "files": files,
           "runtime": {"reference": reference}, "trust": trust},
          open("share/koala/install.json", "w"), sort_keys=True)
PY
  )
  chown -R koala-test $P
  cp $R/pin /home/koala-test/pin; cp $R/reference /home/koala-test/reference; echo "$REGISTRY" > /home/koala-test/registry
  # The VM processes, by executable and command line (never this helper).
  cat > /home/koala-test/procs.py <<PY
import os, re, sys
mode = sys.argv[1]
for pid in sorted((int(p) for p in os.listdir("/proc") if p.isdigit())):
    if pid == os.getpid(): continue
    try:
        exe = os.readlink(f"/proc/{pid}/exe")
        line = open(f"/proc/{pid}/cmdline", "rb").read().replace(b"\\0", b" ").decode(errors="replace")
        status = dict(l.split(":", 1) for l in open(f"/proc/{pid}/status").read().splitlines() if ":" in l)
    except OSError:
        continue
    wanted = {"supervisor": exe.endswith("/koala-confine") and "--profile" in line,
              "worker": exe.endswith("/koala-manager") and "worker --run-dir" in line,
              "hypervisor": exe.endswith("/cloud-hypervisor"),
              "stopped": re.search(r"/c/[0-9a-f]{8}/", line) is not None}[mode]
    if wanted:
        print(pid, exe, "filters=" + status.get("Seccomp_filters", "").strip(), "nnp=" + status.get("NoNewPrivs", "").strip())
PY
  chown koala-test /home/koala-test/pin /home/koala-test/reference /home/koala-test/registry /home/koala-test/procs.py
' >"$OUT/setup.log" 2>&1 || { echo "FAIL setup (see $OUT/setup.log)"; tail -5 "$OUT/setup.log"; echo "RESULT 0 passed, 1 failed"; exit 1; }

# As the user, inside the user's systemd session (systemd-run --user), as a
# login is. Each step prints "$ COMMAND", its output and "[exit N]".
docker exec -u koala-test -e XDG_RUNTIME_DIR=/run/user/1001 -w /home/koala-test "$NAME" \
  systemd-run --user --wait --pipe --quiet --collect --working-directory=/home/koala-test bash -c '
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
docker exec -u koala-test "$NAME" bash -c 'journalctl --user -u koala-manager.service --no-pager | tail -200' >"$OUT/manager-journal.log" 2>&1
# The manager's log, and each run's worker stderr and journal.
docker exec -u koala-test "$NAME" bash -c 'cd ~ && find . \( -name manager.log -o -name worker.stderr -o -name journal.jsonl -o -name "*.journal" \) -type f \
  | while read f; do echo "=== $f"; tail -c 20000 "$f"; done' >"$OUT/logs.txt" 2>&1
docker exec "$NAME" cat /root/registry/audit.jsonl >"$OUT/registry-audit.jsonl" 2>/dev/null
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
check(len(supervisor) == 1 and len(worker) == 1 and "nnp=1" in worker[0],
      "koala-confine supervises one confined worker", step("procs supervisor") + step("procs worker"))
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
