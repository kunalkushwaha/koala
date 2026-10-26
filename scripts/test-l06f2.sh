#!/bin/bash
# L06F2: `koala system install` against a real systemd user manager. Runs a
# privileged container with systemd as PID 1 and a lingering user, builds a
# payload from the Linux build (scripts/check-linux.sh's volume), and runs
# SystemdInstallTests there. Prints one PASS or FAIL line per check.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
NAME="koala-l06f2-$$"
OUT="$(mktemp -d)"
trap 'docker rm -f "$NAME" >/dev/null 2>&1; rm -rf "$OUT"' EXIT
docker run -d --name "$NAME" --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
  -v "$ROOT":/src:ro -v koala-linux-build:/build "$IMAGE" bash -c '
    apt-get update -qq >/dev/null && apt-get install -y -qq systemd systemd-sysv dbus dbus-user-session python3 \
      libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1
    exec /lib/systemd/systemd' >/dev/null
for i in $(seq 120); do docker exec "$NAME" systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" && break; sleep 1; done
docker exec "$NAME" bash -c '
  set -e
  useradd -m koala-test && loginctl enable-linger koala-test
  for i in $(seq 30); do [ -S /run/user/$(id -u koala-test)/systemd/private ] && break; sleep 1; done
  P=/home/koala-test/payload; mkdir -p $P/bin $P/libexec/koala $P/share/koala
  cp /build/debug/koala /build/debug/koala-transfer $P/bin/
  cp /build/debug/koala-manager /build/debug/koala-image-extractor /build/debug/koala-broker /build/koala-net $P/libexec/koala/
  cp /src/LICENSE $P/
  cd $P && python3 - <<PY
import hashlib, json, os
files = {}
for d, _, names in os.walk("."):
    for n in names:
        p = os.path.join(d, n)[2:]
        files[p] = hashlib.sha256(open(p, "rb").read()).hexdigest()
json.dump({"schemaVersion": 1, "version": "0.0.1-l06f2", "files": files,
           "runtime": {"reference": "ghcr.io/kunalkushwaha/koala-runtime@sha256:" + "a" * 64},
           "trust": {"koala-release-2": "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc="}},
          open("share/koala/install.json", "w"), sort_keys=True)
PY
  chown -R koala-test $P; chmod -R a+rwX /build
  mkdir /work && cd /src && tar --exclude=./.build --exclude=./.build-linux --exclude=./Experiments/L02/.work \
    --exclude=./Experiments/L04/.work -cf - . | tar -xf - -C /work && chown -R koala-test /work
' >/dev/null 2>&1 || { echo "FAIL container setup"; exit 1; }
docker exec -u koala-test -e XDG_RUNTIME_DIR=/run/user/1001 -e KOALA_SYSTEMD_TEST=1 -e KOALA_PAYLOAD=/home/koala-test/payload \
  -w /work "$NAME" bash -c 'TMPDIR=/build/tmp swift test --skip-build --build-path /build --filter aRealSystemdUserServiceInstallsRunsAndUninstalls 2>&1' > "$OUT/test.log"
grep -E "^(REPORT|UNIT|STATUS|CGROUP|CONFIG|UNINSTALL|progress)|^\[|^  |koala-manager|Loaded|Active|CGroup" "$OUT/test.log" | head -40
# The real CLI, from the payload, as a person would run it.
docker exec -u koala-test -e XDG_RUNTIME_DIR=/run/user/1001 "$NAME" bash -c '
  echo "\$ koala system check"; /home/koala-test/payload/bin/koala system check; echo "[exit $?]"
  echo "\$ koala system install"; /home/koala-test/payload/bin/koala system install; echo "[exit $?]"
  echo "\$ koala system info"; /home/koala-test/payload/bin/koala system info; echo "[exit $?]"' > "$OUT/cli.log" 2>&1
cat "$OUT/cli.log"
passed=0; failed=0
check() { if grep -q "$2" "$OUT/test.log"; then echo "PASS $1"; passed=$((passed+1)); else echo "FAIL $1"; failed=$((failed+1)); fi; }
check "install through systemctl --user" "REPORT InstallReport"
check "the unit is the installer's" "# Koala manager, written by koala system install"
check "the manager runs in its own cgroup" "CGROUP .*koala-manager.service"
check "uninstall removed the service" "UNINSTALL removed="
check "the Swift test passed" "✔ Test aRealSystemdUserServiceInstallsRunsAndUninstalls() passed"
if grep -A2 '^\$ koala system install' "$OUT/cli.log" | grep -qE '^koala: .*INSTALL_UNSUPPORTED_HOST|^koala: .*kvm'; then
  echo "PASS the CLI refuses this host in one line, naming the fix"; passed=$((passed+1))
else echo "FAIL the CLI refuses this host in one line, naming the fix"; failed=$((failed+1)); fi
echo "RESULT $passed passed, $failed failed"
[ "$failed" = 0 ]
