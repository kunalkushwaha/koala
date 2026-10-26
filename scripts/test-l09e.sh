#!/bin/bash
# L09E: install, upgrade and uninstall from the Debian package on a clean
# Ubuntu 24.04 system: a container of the plain ubuntu:24.04 image (pinned),
# given only what a real installation already has for this (systemd with a
# user bus) and booted with systemd as PID 1, with /dev/kvm. No Swift and
# nothing of Koala's build. The registry (the signed Linux runtime and
# a busybox image) runs in a second container, in the machine's network
# namespace, so the machine reaches it at 127.0.0.1 and holds none of it.
#   1. Two releases are packaged, V1 and V2, naming that runtime.
#   2. As root: `apt-get install ./koala_V1.deb` installs it and its
#      dependencies. As a user in the kvm group with lingering on:
#      `koala system check`, `koala system install`, a VM that starts and
#      runs a command.
#   3. `apt-get install ./koala_V2.deb` upgrades the package; the user's
#      `koala system install` upgrades the service, and the VM starts again
#      on V2's manager.
#   4. `koala system uninstall --purge --yes`, then `apt-get remove koala`:
#      nothing of Koala is left, on the system or in the user's home.
# Prints one PASS or FAIL line per check and a RESULT line.
#   test-l09e.sh [--build DIR]   (the packager's build directory)
set -uo pipefail
BUILD_ARGS=()
[[ "${1:-}" == --build ]] && BUILD_ARGS=(--build "$2")
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
UBUNTU="ubuntu@sha256:68ee22004a9109b44973313b02ff7b1de250f1de0f5ecb628d73f579aaff33ac"  # 24.04
RELEASE="$ROOT/.artifacts/release-linux/0.1.0-linux-amd64.1"
GUEST_TOOLS="$ROOT/.artifacts/runtime-linux/build-3/guest-tools"
TOOLS="$ROOT/Experiments/L02/.work"
OUT="$ROOT/.artifacts/l09e/$(date -u +%Y%m%dT%H%M%SZ)"
MACHINE="koala-l09e-machine-$$"; REGISTRY="koala-l09e-registry-$$"
V1=0.1.0-preview.l09e1; V2=0.1.0-preview.l09e2
mkdir -p "$OUT/registry" "$OUT/user"
echo "evidence: $OUT"
trap 'docker rm -f "$REGISTRY" "$MACHINE" >/dev/null 2>&1' EXIT
KVM_GID="$(stat -c %g /dev/kvm)"
fail_setup() { echo "FAIL $1"; echo "RESULT 0 passed, 1 failed"; exit 1; }

# The machine: ubuntu:24.04 with systemd and a user bus, as an installed system has.
docker run -d --name "$MACHINE" --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
  -v "$OUT":/out "$UBUNTU" bash -c '
    for attempt in 1 2 3; do
      apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq systemd systemd-sysv dbus dbus-user-session >/dev/null 2>&1 && break
      sleep 10
    done
    exec /lib/systemd/systemd' >/dev/null
for i in $(seq 900); do docker exec "$MACHINE" systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" && break; sleep 1; done
docker exec "$MACHINE" systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" || fail_setup "the machine never ran systemd"
docker exec "$MACHINE" bash -c 'dpkg -l | awk "/^ii/ {print \$2}"' >"$OUT/machine-packages-before.txt"
# The package Recommends apparmor, whose postinst reloads every profile it
# ships when it can reach the kernel's securityfs. The machine shares this
# host's kernel, so it must not see securityfs (L09F1: nothing but the user
# loads AppArmor policy on this host).
docker exec "$MACHINE" grep -q securityfs /proc/mounts \
  && fail_setup "securityfs is mounted in the machine; refusing (AppArmor policy would reach this host's kernel)"

# The registry, in the machine's network namespace.
docker run -d --name "$REGISTRY" --network "container:$MACHINE" -v "$ROOT":/src:ro -v koala-linux-build:/build \
  -v "$RELEASE":/release:ro -v "$GUEST_TOOLS":/guest-tools:ro -v "$OUT/registry":/registry "$IMAGE" bash -c '
    set -e
    apt-get update -qq >/dev/null 2>&1
    apt-get install -y -qq python3 openssl libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1
    R=/root/registry; mkdir -p $R
    printf "%s" "l09e-$(cat /proc/sys/kernel/random/uuid)" > $R/password
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout $R/key.pem -out $R/cert.pem \
      -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 >/dev/null 2>&1
    openssl x509 -in $R/cert.pem -outform der | sha256sum | cut -d" " -f1 > /registry/pin
    PYTHONDONTWRITEBYTECODE=1 python3 /src/scripts/oci_registry_fixture.py --cert $R/cert.pem --key $R/key.pem \
      --ready $R/ready.json --audit /registry/audit.jsonl --password-file $R/password \
      --busybox /guest-tools/busybox --architecture amd64 >/registry/fixture.log 2>&1 &
    for i in $(seq 100); do [ -f $R/ready.json ] && break; sleep 0.1; done
    REGISTRY=$(python3 -c "import json;print(json.load(open(\"$R/ready.json\"))[\"registry\"])")
    echo "$REGISTRY" > /registry/registry
    setpriv --reuid "$(stat -c %u /release)" --regid "$(stat -c %g /release)" --clear-groups env HOME=/tmp \
      /build/debug/koala-runtime publish --release /release --trust /src/packaging/trust/koala-release-2.json \
      --repository $REGISTRY/koala/runtime --tag 0.1.0-linux-amd64.1 --username developer --password-stdin \
      --pin-leaf-sha256 $(cat /registry/pin) < $R/password > $R/publish.json
    python3 -c "import json;print(json.load(open(\"$R/publish.json\"))[\"reference\"])" > /registry/reference
    sleep infinity' >/dev/null
for i in $(seq 600); do [ -s "$OUT/registry/reference" ] && break; sleep 1; done
[ -s "$OUT/registry/reference" ] || fail_setup "the registry never published the runtime (see docker logs)"
REF="$(cat "$OUT/registry/reference")"

# The two releases.
for v in "$V1" "$V2"; do
  docker run --rm -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$OUT":/out -v "$TOOLS":/vm-tools:ro "$IMAGE" \
    /src/scripts/package-release-linux.sh --version "$v" --runtime-reference "$REF" --vm-tools /vm-tools \
    --output "/out/$v" "${BUILD_ARGS[@]}" >"$OUT/package-$v.log" 2>&1 || fail_setup "packaging $v (see $OUT/package-$v.log)"
done
DEB1="/out/$V1/koala_${V1}_amd64.deb"; DEB2="/out/$V2/koala_${V2}_amd64.deb"

# The user: in the KVM device's group, lingering on.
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
PIN="$(cat "$OUT/registry/pin")"; REG="$(cat "$OUT/registry/registry")"
U=/out/user

# 2. Install V1.
as_root "apt-get install -y $DEB1 >/out/apt-install-1.log 2>&1; echo \$? >/out/apt-install-1.exit
  dpkg-query -W -f '\${Version}' koala >/out/dpkg-version-1.txt
  readlink -f /usr/bin/koala >/out/koala-link.txt
  ls -l /etc/apparmor.d/koala >/out/profile-file.txt 2>&1
  dpkg-query -W -f '\${Conffiles}' koala >/out/conffiles.txt
  ls /usr/lib/swift >/out/swift.txt 2>&1"
as_user "
  koala --version >$U/version-1.txt 2>&1
  koala system check >$U/check.txt 2>&1; echo \$? >$U/check.exit
  koala system install --registry-leaf-sha256 $PIN >$U/install-1.txt 2>&1; echo \$? >$U/install-1.exit
  systemctl --user show -p ExecStart --value koala-manager.service >$U/execstart-1.txt
  koala create box --image $REG/tools/busybox:v1 --mode environment --cpus 1 --memory 512 --disk 1024 --wait >$U/create.txt 2>&1; echo \$? >$U/create.exit
  koala start box --wait >$U/start-1.txt 2>&1; echo \$? >$U/start-1.exit
  koala exec box -- /bin/sh -c 'echo l09e-v1; busybox uname -m' >$U/exec-1.txt 2>&1; echo \$? >$U/exec-1.exit
  koala stop box --wait >$U/stop-1.txt 2>&1
  koala list >$U/list-1.txt 2>&1
  grep "namespaces:" ~/.local/share/koala/logs/manager.log >$U/manager-namespaces.txt 2>&1
" >"$OUT/user-1.log" 2>&1

# 3. Upgrade to V2.
as_root "apt-get install -y $DEB2 >/out/apt-install-2.log 2>&1; echo \$? >/out/apt-install-2.exit
  dpkg-query -W -f '\${Version}' koala >/out/dpkg-version-2.txt"
as_user "
  koala --version >$U/version-2.txt 2>&1
  koala system install --registry-leaf-sha256 $PIN >$U/install-2.txt 2>&1; echo \$? >$U/install-2.exit
  systemctl --user show -p ExecStart --value koala-manager.service >$U/execstart-2.txt
  koala start box --wait >$U/start-2.txt 2>&1; echo \$? >$U/start-2.exit
  koala exec box -- /bin/sh -c 'echo l09e-v2' >$U/exec-2.txt 2>&1; echo \$? >$U/exec-2.exit
  koala stop box --wait >/dev/null 2>&1
" >"$OUT/user-2.log" 2>&1

# 4. Uninstall.
as_user "
  koala system uninstall --purge --yes >$U/uninstall.txt 2>&1; echo \$? >$U/uninstall.exit
" >"$OUT/user-3.log" 2>&1
as_root "apt-get remove -y koala >/out/apt-remove.log 2>&1; echo \$? >/out/apt-remove.exit
  { ls -d /usr/lib/koala /usr/bin/koala /home/koala-user/.local/share/koala /home/koala-user/.config/koala \
      /home/koala-user/.config/systemd/user/koala-manager.service; } >/out/after.txt 2>&1
  pgrep -u koala-user -l 'koala|cloud-hyperv|virtiofsd' >/out/processes-after.txt
  ls /etc/apparmor.d/koala >/out/profile-after-remove.txt 2>&1
  apt-get purge -y koala >/out/apt-purge.log 2>&1; echo \$? >/out/apt-purge.exit
  ls /etc/apparmor.d/koala >/out/profile-after-purge.txt 2>&1; true"
docker exec "$MACHINE" bash -c 'dpkg -l | awk "/^ii/ {print \$2}"' >"$OUT/machine-packages-after.txt"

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
before = set(read("machine-packages-before.txt").split())
check("koala" not in before and not any(p.startswith("swiftlang") for p in before), "the machine starts without Koala or Swift")
check("No such file" in read("swift.txt"), "no Swift libraries on the machine", read("swift.txt"))
check(read("apt-install-1.exit") == "0" and read("dpkg-version-1.txt") == deb1,
      f"apt installs koala {deb1} and its dependencies", read("apt-install-1.log"))
check("Each user runs: koala system install" in read("apt-install-1.log"), "apt shows the next step")
check(read("koala-link.txt") == "/usr/lib/koala/bin/koala", "/usr/bin/koala is the package's", read("koala-link.txt"))
check(read("user/version-1.txt") == f"koala {v1}", "koala --version names V1", read("user/version-1.txt"))
check(read("user/check.exit") == "0", "koala system check passes for the user", read("user/check.txt"))
# L09F1: the package ships Koala's AppArmor profile as a conffile. This machine
# has no AppArmor tools and no securityfs, so the package loads nothing. (L10B)
# Whether namespaces are available depends on this host's kernel: where its
# user loaded Koala's profile, it applies by path to the machine's
# /usr/lib/koala/libexec/koala/koala-confine. Either way Koala is Ready, and the
# check and the manager's log agree; available means through the package's
# koala-confine (the gateway), never the user's own copy.
check("/etc/apparmor.d/koala" in read("profile-file.txt") and "/etc/apparmor.d/koala" in read("conffiles.txt"),
      "the package installs its AppArmor profile as a conffile", read("profile-file.txt") + read("conffiles.txt"))
namespace_lines = [l for l in read("user/check.txt").splitlines() if l.split()[:1] == ["namespaces"]]
logged = read("user/manager-namespaces.txt")
if any("unavailable" in l for l in namespace_lines):
    check(any(l.split()[:2] == ["namespaces", "info"] for l in namespace_lines),
          "without the profile in the kernel, koala system check reports namespaces unavailable, and still Ready",
          read("user/check.txt"))
    check("namespaces: unavailable" in logged and "helpers run without a private /proc" in logged,
          "the manager logs that helpers run without a private /proc", logged)
else:
    check(any(l.split()[:2] == ["namespaces", "pass"] for l in namespace_lines),
          "with this host's profile in the kernel, koala system check reports namespaces in use",
          read("user/check.txt"))
    check("namespaces: available (helpers start through /usr/lib/koala/libexec/koala/koala-confine)" in logged,
          "the manager starts its helpers through the package's koala-confine", logged)
check(read("user/install-1.exit") == "0", "koala system install installs V1", read("user/install-1.txt"))
check(f"/versions/{v1}/koala-manager" in read("user/execstart-1.txt"), "the service runs V1's manager", read("user/execstart-1.txt"))
check(read("user/create.exit") == "0" and read("user/start-1.exit") == "0", "a VM is created and starts",
      read("user/create.txt") + read("user/start-1.txt"))
check(read("user/exec-1.exit") == "0" and "l09e-v1" in read("user/exec-1.txt") and "x86_64" in read("user/exec-1.txt"),
      "a command runs in it", read("user/exec-1.txt"))
check(read("apt-install-2.exit") == "0" and read("dpkg-version-2.txt") == deb2, f"apt upgrades to {deb2}", read("apt-install-2.log"))
check(read("user/version-2.txt") == f"koala {v2}", "koala --version names V2", read("user/version-2.txt"))
check(read("user/install-2.exit") == "0" and v1 in read("user/install-2.txt") and v2 in read("user/install-2.txt"),
      "koala system install upgrades the service from V1 to V2", read("user/install-2.txt"))
check(f"/versions/{v2}/koala-manager" in read("user/execstart-2.txt"), "the service runs V2's manager", read("user/execstart-2.txt"))
check(read("user/start-2.exit") == "0" and read("user/exec-2.exit") == "0" and "l09e-v2" in read("user/exec-2.txt"),
      "the VM made on V1 starts and runs a command on V2", read("user/start-2.txt") + read("user/exec-2.txt"))
check(read("user/uninstall.exit") == "0", "koala system uninstall --purge --yes succeeds", read("user/uninstall.txt"))
check("keyring item" in read("user/uninstall.txt") and "keychain" not in read("user/uninstall.txt"),
      "its output names the keyring, not the Mac's keychain", read("user/uninstall.txt"))
check(read("apt-remove.exit") == "0", "apt removes koala", read("apt-remove.log"))
check(read("after.txt").count("No such file") == 5, "nothing of Koala is left on the system or in the home", read("after.txt"))
check(read("processes-after.txt") == "", "no Koala process is left", read("processes-after.txt"))
check("No such file" not in read("profile-after-remove.txt") and read("apt-purge.exit") == "0"
      and "No such file" in read("profile-after-purge.txt"),
      "apt remove keeps the profile (a conffile); apt purge removes it",
      read("profile-after-remove.txt") + read("profile-after-purge.txt"))
print(f"RESULT {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
