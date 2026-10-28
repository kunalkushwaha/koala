#!/bin/bash
# L09H: the release's own Debian package, as a user gets it, on a clean
# Ubuntu 24.04 system (L09E's machine: the plain ubuntu:24.04 image, pinned,
# with systemd and a user bus, booted with systemd as PID 1, with /dev/kvm).
# No local registry: the runtime comes from ghcr.io, as the package names it,
# and the image from Docker Hub, as the user guide's first example has it.
#   1. The .deb's sha256 matches its .sha256 file.
#   2. As root: `apt-get install ./koala_V.deb`.
#   3. As a user in the kvm group with lingering on: `koala system check`,
#      `koala system install` (the runtime pulled from ghcr.io and verified),
#      `koala run` (the guide's example), then a VM that is created,
#      started, runs a command, stops and is removed. While it runs (L14):
#      `koala stats` has the guest's figures, and `koala system info` the
#      release's version and the koala-audit copy.
#   4. `koala system uninstall --purge --yes`, then `apt-get purge koala`:
#      nothing of Koala is left.
# Prints one PASS or FAIL line per check and a RESULT line.
#   test-l09h.sh RELEASE_DIR VERSION
set -uo pipefail
DIR="$(CDPATH= cd -- "$1" && pwd)"; VERSION="$2"
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
UBUNTU="ubuntu@sha256:68ee22004a9109b44973313b02ff7b1de250f1de0f5ecb628d73f579aaff33ac"  # 24.04
DEB="koala_${VERSION}_amd64.deb"
OUT="$ROOT/.artifacts/l09h/$(date -u +%Y%m%dT%H%M%SZ)"
MACHINE="koala-l09h-machine-$$"
mkdir -p "$OUT/user"
echo "evidence: $OUT"
trap 'docker rm -f "$MACHINE" >/dev/null 2>&1' EXIT
KVM_GID="$(stat -c %g /dev/kvm)"
fail_setup() { echo "FAIL $1"; echo "RESULT 0 passed, 1 failed"; exit 1; }
[ -f "$DIR/$DEB" ] || fail_setup "no $DEB in $DIR"
(cd "$DIR" && sha256sum -c "$DEB.sha256") >"$OUT/sha256.txt" 2>&1; echo $? >"$OUT/sha256.exit"

docker run -d --name "$MACHINE" --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
  -v "$OUT":/out -v "$DIR":/release:ro "$UBUNTU" bash -c '
    for attempt in 1 2 3; do
      apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq systemd systemd-sysv dbus dbus-user-session >/dev/null 2>&1 && break
      sleep 10
    done
    exec /lib/systemd/systemd' >/dev/null
for i in $(seq 900); do docker exec "$MACHINE" systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" && break; sleep 1; done
docker exec "$MACHINE" systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" || fail_setup "the machine never ran systemd"
# As L09E: the package Recommends apparmor, whose postinst would reload this
# host's AppArmor policy through a visible securityfs.
docker exec "$MACHINE" grep -q securityfs /proc/mounts \
  && fail_setup "securityfs is mounted in the machine; refusing (AppArmor policy would reach this host's kernel)"
docker exec "$MACHINE" bash -c 'dpkg -l | awk "/^ii/ {print \$2}"' >"$OUT/machine-packages-before.txt"

docker exec -e KVM_GID="$KVM_GID" "$MACHINE" bash -c '
  groupadd -g "$KVM_GID" kvm-host 2>/dev/null || true
  useradd -m -G "$(getent group "$KVM_GID" | cut -d: -f1)" koala-user && loginctl enable-linger koala-user
  for i in $(seq 30); do [ -S /run/user/$(id -u koala-user)/systemd/private ] && break; sleep 1; done
  chown koala-user /out/user
  id -u koala-user' >"$OUT/user-id.txt" 2>&1
USER_ID="$(tail -1 "$OUT/user-id.txt")"
as_root() { docker exec "$MACHINE" bash -c "$1"; }
as_user() {  # in the user's systemd session, as a login would run it
  docker exec -u koala-user -e XDG_RUNTIME_DIR="/run/user/$USER_ID" -w /home/koala-user "$MACHINE" \
    systemd-run --user --wait --pipe --quiet --collect --working-directory=/home/koala-user bash -c "$1"
}
U=/out/user

as_root "apt-get install -y /release/$DEB >/out/apt-install.log 2>&1; echo \$? >/out/apt-install.exit
  dpkg-query -W -f '\${Version}' koala >/out/dpkg-version.txt"
as_user "
  koala --version >$U/version.txt 2>&1
  koala system check >$U/check.txt 2>&1; echo \$? >$U/check.exit
  koala system install >$U/install.txt 2>&1; echo \$? >$U/install.exit
  koala run --image docker.io/library/alpine:3 -- /bin/sh -c 'echo hello from the guest; uname -m' >$U/run.txt 2>&1; echo \$? >$U/run.exit
  koala create dev --image docker.io/library/alpine:3 --wait >$U/create.txt 2>&1; echo \$? >$U/create.exit
  koala start dev --wait >$U/start.txt 2>&1; echo \$? >$U/start.exit
  koala exec dev -- /bin/sh -c 'echo l09h; cat /etc/alpine-release' >$U/exec.txt 2>&1; echo \$? >$U/exec.exit
  koala list >$U/list.txt 2>&1
  # L14: preview.16's stats and system info, with the runtime from ghcr.io.
  koala --json stats dev >$U/stats.json 2>$U/stats.err; echo \$? >$U/stats.exit
  koala stats >$U/stats-table.txt 2>&1
  koala --json system info >$U/info-running.json 2>&1
  koala system info >$U/info-running.txt 2>&1
  koala stop dev --wait >$U/stop.txt 2>&1; echo \$? >$U/stop.exit
  koala rm dev --wait >$U/rm.txt 2>&1; echo \$? >$U/rm.exit
  koala system info >$U/info.txt 2>&1
  koala system uninstall --purge --yes >$U/uninstall.txt 2>&1; echo \$? >$U/uninstall.exit
" >"$OUT/user.log" 2>&1
as_root "apt-get purge -y koala >/out/apt-purge.log 2>&1; echo \$? >/out/apt-purge.exit
  { ls -d /usr/lib/koala /usr/bin/koala /etc/apparmor.d/koala /home/koala-user/.local/share/koala \
      /home/koala-user/.config/koala /home/koala-user/.config/systemd/user/koala-manager.service; } >/out/after.txt 2>&1
  pgrep -u koala-user -l 'koala|cloud-hyperv|virtiofsd' >/out/processes-after.txt; true"

python3 -I - "$OUT" "$VERSION" <<'PY'
import os, sys
out, version = sys.argv[1:3]
passed = failed = 0
def read(name):
    path = os.path.join(out, name)
    return open(path, errors="replace").read().strip() if os.path.exists(path) else ""
def check(ok, label, detail=""):
    global passed, failed
    print(("PASS " if ok else "FAIL ") + label + ("" if ok or not detail else f" -- {detail[-400:]}"))
    passed += bool(ok); failed += not ok
check(read("sha256.exit") == "0", "the .deb matches its .sha256", read("sha256.txt"))
check("koala" not in read("machine-packages-before.txt").split(), "the machine starts without Koala")
check(read("apt-install.exit") == "0" and read("dpkg-version.txt") == version.replace("-", "~", 1),
      "apt installs the release's .deb and its dependencies", read("apt-install.log"))
check(read("user/version.txt") == f"koala {version}", f"koala --version names {version}", read("user/version.txt"))
check(read("user/check.exit") == "0", "koala system check passes for the user", read("user/check.txt"))
check(read("user/install.exit") == "0" and "ghcr.io/kunalkushwaha/koala-runtime" in read("user/install.txt"),
      "koala system install pulls the runtime from ghcr.io and installs", read("user/install.txt"))
check(read("user/run.exit") == "0" and "hello from the guest" in read("user/run.txt") and "x86_64" in read("user/run.txt"),
      "the guide's koala run example works, with Docker Hub's alpine", read("user/run.txt"))
check(read("user/create.exit") == "0" and read("user/start.exit") == "0", "a VM is created and starts",
      read("user/create.txt") + read("user/start.txt"))
check(read("user/exec.exit") == "0" and "l09h" in read("user/exec.txt"), "a command runs in it", read("user/exec.txt"))
import json
def load(name):
    try:
        return json.loads(read(name))
    except ValueError:
        return {}
stats = load("user/stats.json")
guest = stats.get("guest") or {}
check(read("user/stats.exit") == "0" and guest.get("available") is True and guest.get("trusted") is False
      and (guest.get("memoryBytes") or 0) > 0 and (guest.get("processes") or 0) >= 1,
      "koala stats shows the guest's own figures, with the runtime from ghcr.io (L14)", read("user/stats.json"))
check(any(d.get("role") == "writable" and d.get("allocatedBytes", 0) > 0 for d in (stats.get("usage") or {}).get("disks", [])),
      "koala stats shows the writable disk's allocation (L14)", read("user/stats.json"))
status = load("user/info-running.json").get("status") or {}
check(status.get("version") == version and (status.get("auditCopy") or {}).get("destination") == "syslog (koala-audit)"
      and (status.get("admission") or {}).get("runningVMs") == 1,
      "koala system info: this release's version, the koala-audit copy, one running VM (L14)", read("user/info-running.json"))
check(read("user/stop.exit") == "0" and read("user/rm.exit") == "0", "it stops and is removed",
      read("user/stop.txt") + read("user/rm.txt"))
check(read("user/uninstall.exit") == "0", "koala system uninstall --purge --yes succeeds", read("user/uninstall.txt"))
check(read("apt-purge.exit") == "0", "apt purges koala", read("apt-purge.log"))
check(all("No such file" in l for l in read("after.txt").splitlines()) and read("after.txt"),
      "nothing of Koala is left on the system or in the user's home", read("after.txt"))
check(read("processes-after.txt") == "", "no Koala process is left", read("processes-after.txt"))
print(f"RESULT {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
