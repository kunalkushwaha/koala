#!/bin/bash
# L09L: upgrade from a published release's Debian package to the next one, as
# the user guide's "Upgrading" has it, on a clean Ubuntu 24.04 system (L09H's
# machine: the plain ubuntu:24.04 image, pinned, with systemd and a user bus,
# booted with systemd as PID 1, with /dev/kvm). No local registry: the runtime
# comes from ghcr.io and the image from Docker Hub.
#   1. Both .debs match their .sha256 files.
#   2. FROM: `apt-get install`, `koala system check`, `koala system install`,
#      a volume and a VM using it, a file on each; the VM left running.
#   3. `apt-get install ./TO.deb` with the VM running: TO is installed and its
#      AppArmor profile in place; the previous manager and the VM keep running.
#   4. `koala system install` refuses while the VM runs and changes nothing;
#      `--stop-vms` upgrades the service to TO's manager.
#   5. The VM made on FROM starts on TO, with its disk and its volume.
#   6. `koala system uninstall --purge --yes`, then `apt-get purge koala`:
#      nothing of Koala is left.
# Prints one PASS or FAIL line per check and a RESULT line.
#   test-l09l.sh FROM_DIR FROM_VERSION TO_DIR TO_VERSION
set -uo pipefail
[ $# -eq 4 ] || { echo "usage: test-l09l.sh FROM_DIR FROM_VERSION TO_DIR TO_VERSION" >&2; exit 2; }
FROM_DIR="$(CDPATH= cd -- "$1" && pwd)"; V1="$2"
TO_DIR="$(CDPATH= cd -- "$3" && pwd)"; V2="$4"
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
UBUNTU="ubuntu@sha256:68ee22004a9109b44973313b02ff7b1de250f1de0f5ecb628d73f579aaff33ac"  # 24.04
DEB1="koala_${V1}_amd64.deb"; DEB2="koala_${V2}_amd64.deb"
OUT="$ROOT/.artifacts/l09l/$(date -u +%Y%m%dT%H%M%SZ)"
MACHINE="koala-l09l-machine-$$"
mkdir -p "$OUT/user"
echo "evidence: $OUT"
trap 'docker rm -f "$MACHINE" >/dev/null 2>&1' EXIT
KVM_GID="$(stat -c %g /dev/kvm)"
fail_setup() { echo "FAIL $1"; echo "RESULT 0 passed, 1 failed"; exit 1; }
[ -f "$FROM_DIR/$DEB1" ] || fail_setup "no $DEB1 in $FROM_DIR"
[ -f "$TO_DIR/$DEB2" ] || fail_setup "no $DEB2 in $TO_DIR"
(cd "$FROM_DIR" && sha256sum -c "$DEB1.sha256") >"$OUT/sha256-1.txt" 2>&1; echo $? >"$OUT/sha256-1.exit"
(cd "$TO_DIR" && sha256sum -c "$DEB2.sha256") >"$OUT/sha256-2.txt" 2>&1; echo $? >"$OUT/sha256-2.exit"

docker run -d --name "$MACHINE" --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
  -v "$OUT":/out -v "$FROM_DIR":/from:ro -v "$TO_DIR":/to:ro "$UBUNTU" bash -c '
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
execstart() { echo "systemctl --user show -p ExecStart --value koala-manager.service >$U/$1"; }

# 2. FROM, as a user has it; the VM left running.
as_root "apt-get install -y /from/$DEB1 >/out/apt-install-1.log 2>&1; echo \$? >/out/apt-install-1.exit
  dpkg-query -W -f '\${Version}' koala >/out/dpkg-version-1.txt
  md5sum /etc/apparmor.d/koala >/out/profile-1.md5 2>&1"
as_user "
  koala --version >$U/version-1.txt 2>&1
  koala system check >$U/check.txt 2>&1; echo \$? >$U/check.exit
  koala system install >$U/install-1.txt 2>&1; echo \$? >$U/install-1.exit
  $(execstart execstart-1.txt)
  koala volume create keep --size 256MiB --wait >$U/volume.txt 2>&1; echo \$? >$U/volume.exit
  koala create box --image docker.io/library/alpine:3 --volume keep:/data --wait >$U/create.txt 2>&1; echo \$? >$U/create.exit
  koala start box --wait >$U/start-1.txt 2>&1; echo \$? >$U/start-1.exit
  koala exec box -- /bin/sh -c 'echo l09l-disk >/root/l09l && echo l09l-volume >/data/l09l && sync && echo written' >$U/write.txt 2>&1; echo \$? >$U/write.exit
" >"$OUT/user-1.log" 2>&1

# 3. The newer package, with the VM running.
as_root "apt-get install -y /to/$DEB2 </dev/null >/out/apt-install-2.log 2>&1; echo \$? >/out/apt-install-2.exit
  dpkg-query -W -f '\${Version}' koala >/out/dpkg-version-2.txt
  dpkg-query -W -f '\${Conffiles}' koala >/out/conffiles-2.txt
  md5sum /etc/apparmor.d/koala >/out/profile-2.md5 2>&1"
as_user "
  koala --version >$U/version-2.txt 2>&1
  $(execstart execstart-after-apt.txt)
  koala exec box -- /bin/sh -c 'echo still-running' >$U/exec-after-apt.txt 2>&1; echo \$? >$U/exec-after-apt.exit
" >"$OUT/user-2.log" 2>&1

# 4. The service: refused while the VM runs, then upgraded with --stop-vms.
as_user "
  koala system install >$U/install-refused.txt 2>&1; echo \$? >$U/install-refused.exit
  $(execstart execstart-refused.txt)
  koala exec box -- /bin/sh -c 'echo after-refusal' >$U/exec-after-refusal.txt 2>&1; echo \$? >$U/exec-after-refusal.exit
  koala system install --stop-vms >$U/install-2.txt 2>&1; echo \$? >$U/install-2.exit
  $(execstart execstart-2.txt)
" >"$OUT/user-3.log" 2>&1

# 5. On TO: the VM made on FROM, with its disk and its volume.
as_user "
  koala start box --wait >$U/start-2.txt 2>&1; echo \$? >$U/start-2.exit
  koala exec box -- /bin/sh -c 'cat /root/l09l /data/l09l' >$U/read.txt 2>&1; echo \$? >$U/read.exit
  koala volume ls >$U/volumes.txt 2>&1
  koala stop box --wait >$U/stop.txt 2>&1; echo \$? >$U/stop.exit
" >"$OUT/user-4.log" 2>&1

# 6. Removal.
as_user "
  koala system uninstall --purge --yes >$U/uninstall.txt 2>&1; echo \$? >$U/uninstall.exit
" >"$OUT/user-5.log" 2>&1
as_root "apt-get purge -y koala >/out/apt-purge.log 2>&1; echo \$? >/out/apt-purge.exit
  { ls -d /usr/lib/koala /usr/bin/koala /etc/apparmor.d/koala /home/koala-user/.local/share/koala \
      /home/koala-user/.config/koala /home/koala-user/.config/systemd/user/koala-manager.service; } >/out/after.txt 2>&1
  pgrep -u koala-user -l 'koala|cloud-hyperv|virtiofsd' >/out/processes-after.txt; true"

python3 -I - "$OUT" "$V1" "$V2" <<'PY'
import os, sys
out, v1, v2 = sys.argv[1:4]
passed = failed = 0
def read(name):
    path = os.path.join(out, name)
    return open(path, errors="replace").read().strip() if os.path.exists(path) else ""
def check(ok, label, detail=""):
    global passed, failed
    print(("PASS " if ok else "FAIL ") + label + ("" if ok or not detail else f" -- {detail[-400:]}"))
    passed += bool(ok); failed += not ok
deb1, deb2 = v1.replace("-", "~", 1), v2.replace("-", "~", 1)
manager = lambda v: f"/versions/{v}/koala-manager"
check(read("sha256-1.exit") == "0" and read("sha256-2.exit") == "0", "both .debs match their .sha256",
      read("sha256-1.txt") + read("sha256-2.txt"))
check("koala" not in read("machine-packages-before.txt").split(), "the machine starts without Koala")
# 2. FROM
check(read("apt-install-1.exit") == "0" and read("dpkg-version-1.txt") == deb1, f"apt installs {deb1}",
      read("apt-install-1.log"))
check(read("user/version-1.txt") == f"koala {v1}", f"koala --version names {v1}", read("user/version-1.txt"))
check(read("user/check.exit") == "0", "koala system check passes for the user", read("user/check.txt"))
check(read("user/install-1.exit") == "0" and manager(v1) in read("user/execstart-1.txt"),
      f"koala system install installs {v1}'s manager", read("user/install-1.txt") + read("user/execstart-1.txt"))
check(read("user/volume.exit") == "0" and read("user/create.exit") == "0" and read("user/start-1.exit") == "0",
      "a volume, and a VM using it, are created and the VM starts",
      read("user/volume.txt") + read("user/create.txt") + read("user/start-1.txt"))
check(read("user/write.exit") == "0" and "written" in read("user/write.txt"),
      "a file is written on the VM's disk and on the volume", read("user/write.txt"))
# 3. The newer package, with the VM running
apt2 = read("apt-install-2.log")
check(read("apt-install-2.exit") == "0" and read("dpkg-version-2.txt") == deb2, f"apt upgrades to {deb2}", apt2)
check("Configuration file" not in apt2 and "DOWNGRADE" not in apt2.upper(), "apt asks nothing", apt2)
profile_md5 = read("profile-2.md5").split()[:1]
recorded = [l.split() for l in read("conffiles-2.txt").splitlines() if "/etc/apparmor.d/koala" in l]
check(bool(profile_md5) and bool(recorded) and recorded[0][1] == profile_md5[0],
      f"the AppArmor profile on disk is {v2}'s", read("profile-2.md5") + " / " + read("conffiles-2.txt"))
check(read("user/version-2.txt") == f"koala {v2}", f"koala --version names {v2}", read("user/version-2.txt"))
check(manager(v1) in read("user/execstart-after-apt.txt") and read("user/exec-after-apt.exit") == "0"
      and "still-running" in read("user/exec-after-apt.txt"),
      f"until koala system install, {v1}'s manager keeps running, and so does the VM",
      read("user/execstart-after-apt.txt") + read("user/exec-after-apt.txt"))
# 4. The service
check(read("user/install-refused.exit") not in ("", "0") and "--stop-vms" in read("user/install-refused.txt"),
      "koala system install refuses while a VM runs, and names --stop-vms", read("user/install-refused.txt"))
check(manager(v1) in read("user/execstart-refused.txt") and read("user/exec-after-refusal.exit") == "0",
      "the refusal changes nothing: the same manager, the VM still running",
      read("user/execstart-refused.txt") + read("user/exec-after-refusal.txt"))
check(read("user/install-2.exit") == "0" and manager(v2) in read("user/execstart-2.txt"),
      f"koala system install --stop-vms upgrades the service to {v2}'s manager",
      read("user/install-2.txt") + read("user/execstart-2.txt"))
# 5. On TO
check(read("user/start-2.exit") == "0", f"the VM made on {v1} starts on {v2}", read("user/start-2.txt"))
# koala exec also prints its own "execution ..." lines.
check(read("user/read.exit") == "0" and {"l09l-disk", "l09l-volume"} <= set(read("user/read.txt").splitlines()),
      "its disk's file and its volume's file are kept", read("user/read.txt"))
check("keep" in read("user/volumes.txt").split(), "koala volume ls still lists the volume", read("user/volumes.txt"))
check(read("user/stop.exit") == "0", "the VM stops", read("user/stop.txt"))
# 6. Removal
check(read("user/uninstall.exit") == "0", "koala system uninstall --purge --yes succeeds", read("user/uninstall.txt"))
check(read("apt-purge.exit") == "0", "apt purges koala", read("apt-purge.log"))
check(all("No such file" in l for l in read("after.txt").splitlines()) and read("after.txt"),
      "nothing of Koala is left on the system or in the user's home", read("after.txt"))
check(read("processes-after.txt") == "", "no Koala process is left", read("processes-after.txt"))
print(f"RESULT {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
