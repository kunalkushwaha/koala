#!/bin/bash
# L07G3: the Linux whole-manager harness, shared by test-l07g2.sh and
# test-l07g3.sh (from L06F3's): a privileged container with systemd as PID 1
# (which also gives /dev/kvm and no Docker seccomp profile), a lingering user
# in the KVM device's group, a local TLS registry serving the signed release
# and a busybox image (the runtime build's static amd64 busybox), and a payload
# of the Linux build with L02's pinned cloud-hypervisor and virtiofsd. Source
# it, then:
#   lsh_init TASK [RELEASE [RUNTIME_BUILD]]   evidence directory, digests, NAME
#                                             (RELEASE: or LSH_RELEASE)
#   lsh_start                                 the container, until systemd runs
#   lsh_setup [MANAGER [VERSION]]             user, registry, release, payload
#                                             (L18: LSH_TRUST, a trust file for a
#                                             release signed with a test key: it
#                                             publishes with it, and the payload
#                                             trusts it too)
#                                             (LSH_BUILD_DIR, L09F2: the debug
#                                             build's directory, /build/debug
#                                             by default; MANAGER: the koala-manager to
#                                             ship, a path in the container;
#                                             LSH_EXTRACTOR, L08D2: the image
#                                             extractor, the debug build's by
#                                             default; LSH_NET and LSH_BROKER,
#                                             L08E4: koala-net and koala-broker,
#                                             the regular builds by default;
#                                             L10B: the package's koala-confine
#                                             at /usr/lib/koala/libexec/koala,
#                                             unless LSH_NO_GATEWAY=1)
#   lsh_publish RELEASE TAG TRUST             (L07G5) a release directory in the
#                                             container, published to the
#                                             registry as TAG; its reference in
#                                             ~/reference-TAG
#   lsh_payload VERSION TAG [TRUST]           (L07G5) ~/payload-VERSION: the same
#                                             programs, naming TAG's release,
#                                             trusting both release keys and
#                                             TRUST (a key create output)
#   lsh_user SCRIPT                           SCRIPT as the user, in a login's
#                                             systemd session
#   lsh_collect                               logs into the evidence directory
# The user's home holds: payload/ (bin/koala), pin, registry, reference and
# procs.py (VM processes by role: supervisor, worker, hypervisor, stopped).
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
# L09C: the VM programs' pins, as the release packager checks them.
lsh_pin() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))[sys.argv[2]]["sha256"])' \
  "$(dirname -- "${BASH_SOURCE[0]}")/../packaging/linux/vm-tools.json" "$1"; }
CH_SHA="$(lsh_pin cloud-hypervisor)"
VIRTIOFSD_SHA="$(lsh_pin virtiofsd)"

lsh_init() {
  ROOT="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
  # (L05D2) LSH_RELEASE: another signed release folder, for a suite run against it.
  RELEASE="$(CDPATH= cd -- "${2:-${LSH_RELEASE:-$ROOT/.artifacts/release-linux/0.1.0-linux-amd64.1}}" && pwd)"
  BUILD="$(CDPATH= cd -- "${3:-$ROOT/.artifacts/runtime-linux/build-3}" && pwd)"
  TOOLS="$ROOT/Experiments/L02/.work"
  NAME="koala-$1-$$"
  OUT="$ROOT/.artifacts/$1/$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$OUT"
  echo "evidence: $OUT"
  [ "$(sha256sum <"$TOOLS/bin/cloud-hypervisor" | cut -d' ' -f1)" = "$CH_SHA" ] || { echo "FAIL cloud-hypervisor digest"; exit 1; }
  [ "$(sha256sum <"$TOOLS/virtiofsd/virtiofsd" | cut -d' ' -f1)" = "$VIRTIOFSD_SHA" ] || { echo "FAIL virtiofsd digest"; exit 1; }
  trap 'docker rm -f "$NAME" >/dev/null 2>&1' EXIT
  KVM_GID="$(stat -c %g /dev/kvm)"
}

lsh_start() {
  docker run -d --name "$NAME" --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
    -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$RELEASE":/release:ro -v "$TOOLS":/tools:ro -v "$BUILD":/runtime-build:ro -v "$ROOT/.artifacts/release-linux":/releases:ro \
    -v "$BUILD/guest-tools":/guest-tools:ro "$IMAGE" bash -c '
      # The packages, retried: a mirror that fails once must not leave a
    # container without systemd (L08B: one run lost loginctl).
    for attempt in 1 2 3; do
      apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq systemd systemd-sysv dbus dbus-user-session python3 openssl curl uuid-runtime lsof procps sqlite3 iproute2 python3-pip \
        libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1 && break
      sleep 10
    done
      exec /lib/systemd/systemd' >/dev/null
  # Up to 15 min: the packages come first, and a slow mirror (L08B saw
  # 1.3 MB/s) takes minutes; setup must not start before systemd runs.
  for i in $(seq 900); do docker exec "$NAME" systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" && break; sleep 1; done
  docker exec "$NAME" systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" \
    || { echo "FAIL the container never ran systemd (its packages did not install)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
}

# Setup, as root: the user (kvm group), the registry with the busybox image,
# the release published to it, and the payload.
lsh_setup() {
  # (L09F2) LSH_BUILD_DIR: the debug build's directory in the build volume
  # (another task's build, beside /build/debug).
  local build="${LSH_BUILD_DIR:-/build/debug}"
  local manager="${1:-$build/koala-manager}" version="${2:-0.0.1-$(basename "$(dirname "$OUT")")}"
  local extractor="${LSH_EXTRACTOR:-$build/koala-image-extractor}"
  local net="${LSH_NET:-/build/koala-net}" broker="${LSH_BROKER:-$build/koala-broker}"
  docker exec -e KVM_GID="$KVM_GID" -e MANAGER="$manager" -e VERSION="$version" -e EXTRACTOR="$extractor" \
    -e NO_GATEWAY="${LSH_NO_GATEWAY:-0}" -e TRUST="${LSH_TRUST:+/src/$LSH_TRUST}" \
    -e NET="$net" -e BROKER="$broker" -e B="$build" "$NAME" bash -c '
  set -e
  groupadd -g "$KVM_GID" kvm-host 2>/dev/null || true
  useradd -m -G "$(getent group "$KVM_GID" | cut -d: -f1)" koala-test && loginctl enable-linger koala-test
  for i in $(seq 30); do [ -S /run/user/$(id -u koala-test)/systemd/private ] && break; sleep 1; done
  R=/root/registry; mkdir -p $R
  printf "%s" "l07g2-$(cat /proc/sys/kernel/random/uuid)" > $R/password
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout $R/key.pem -out $R/cert.pem \
    -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 >/dev/null 2>&1
  openssl x509 -in $R/cert.pem -outform der | sha256sum | cut -d" " -f1 > $R/pin
  # L08C2: the guest probes, static for the host, for the registry'"'"'s
  # tools/probes image and the suites'"'"' ~/fixtures.
  mkdir -p /root/probes
  for c in /src/scripts/fixtures/koala-*.c; do clang -static -O2 -o /root/probes/$(basename $c .c) $c; done
  (PYTHONDONTWRITEBYTECODE=1 nohup python3 /src/scripts/oci_registry_fixture.py --cert $R/cert.pem --key $R/key.pem \
    --ready $R/ready.json --audit $R/audit.jsonl --password-file $R/password \
    --busybox /guest-tools/busybox --probes /root/probes --architecture amd64 >$R/out.log 2>&1 &)
  for i in $(seq 100); do [ -f $R/ready.json ] && break; sleep 0.1; done
  REGISTRY=$(python3 -c "import json;print(json.load(open(\"$R/ready.json\"))[\"registry\"])")
  setpriv --reuid "$(stat -c %u /release)" --regid "$(stat -c %g /release)" --clear-groups env HOME=/tmp \
    $B/koala-runtime publish --release /release --trust "${TRUST:-/src/packaging/trust/koala-release-2.json}" \
    --repository $REGISTRY/koala/runtime --tag 0.1.0-linux-amd64.1 --username developer --password-stdin \
    --pin-leaf-sha256 $(cat $R/pin) < $R/password > $R/publish.json
  python3 -c "import json;print(json.load(open(\"$R/publish.json\"))[\"reference\"])" > $R/reference
  P=/home/koala-test/payload; mkdir -p $P/bin $P/libexec/koala $P/share/koala
  cp $B/koala $B/koala-transfer $P/bin/
  cp "$MANAGER" "$EXTRACTOR" "$BROKER" "$NET" \
     $B/koala-confine /tools/bin/cloud-hypervisor /tools/virtiofsd/virtiofsd $P/libexec/koala/
  cp /src/LICENSE $P/
  chmod -R go-w $P
  (cd $P && python3 - "$(cat $R/reference)" <<PY
import hashlib, json, os, sys
reference = sys.argv[1]
trust = json.load(open("/src/packaging/trust/koala-release-1.json"))
trust.update(json.load(open("/src/packaging/trust/koala-release-2.json")))
if os.environ.get("TRUST"):
    trust.update(json.load(open(os.environ["TRUST"])))
files = {}
for d, _, names in os.walk("."):
    for n in names:
        p = os.path.join(d, n)[2:]
        files[p] = hashlib.sha256(open(p, "rb").read()).hexdigest()
json.dump({"schemaVersion": 1, "version": os.environ["VERSION"], "files": files,
           "runtime": {"reference": reference}, "trust": trust},
          open("share/koala/install.json", "w"), sort_keys=True)
PY
  )
  chown -R koala-test $P
  # (L10B) the package'"'"'s koala-confine, as the koala .deb installs it: root'"'"'s,
  # writable by no one else; the manager'"'"'s route to namespaces.
  # LSH_NO_GATEWAY=1 leaves it out (an archive install).
  if [ "$NO_GATEWAY" != 1 ]; then install -D -m 0755 -o root -g root $B/koala-confine /usr/lib/koala/libexec/koala/koala-confine; fi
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
        # (L09F2) ppid, and nspid: its PID in its own PID namespace (1 for a
        # VM inner koala-confine).
        print(pid, exe, "filters=" + status.get("Seccomp_filters", "").strip(), "nnp=" + status.get("NoNewPrivs", "").strip(),
              "ppid=" + status.get("PPid", "").strip(), "nspid=" + status.get("NSpid", "").split()[-1])
PY
  chown koala-test /home/koala-test/pin /home/koala-test/reference /home/koala-test/registry /home/koala-test/procs.py
' >"$OUT/setup.log" 2>&1 \
  || { echo "FAIL setup (see $OUT/setup.log)"; tail -5 "$OUT/setup.log"; echo "RESULT 0 passed, 1 failed"; exit 1; }
}

lsh_publish() {
  docker exec -e RELEASE_DIR="$1" -e TAG="$2" -e TRUST="$3" "$NAME" bash -c '
  set -e
  R=/root/registry; REGISTRY=$(cat /home/koala-test/registry)
  # The bundle store accepts only folders owned by the caller.
  setpriv --reuid "$(stat -c %u "$RELEASE_DIR")" --regid "$(stat -c %g "$RELEASE_DIR")" --clear-groups env HOME=/tmp \
    /build/debug/koala-runtime publish --release "$RELEASE_DIR" --trust "$TRUST" \
    --repository $REGISTRY/koala/runtime --tag "$TAG" --username developer --password-stdin \
    --pin-leaf-sha256 $(cat $R/pin) < $R/password > $R/publish-$TAG.json
  python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[\"reference\"])" $R/publish-$TAG.json > /home/koala-test/reference-$TAG
  chown koala-test /home/koala-test/reference-$TAG' >>"$OUT/setup.log" 2>&1 \
    || { echo "FAIL publish $2 (see $OUT/setup.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
}

lsh_payload() {
  docker exec -e VERSION="$1" -e TAG="$2" -e EXTRA_TRUST="${3:-}" "$NAME" bash -c '
  set -e
  P=/home/koala-test/payload-$VERSION; rm -rf $P; cp -a /home/koala-test/payload $P
  rm -f $P/share/koala/install.json
  (cd $P && python3 - "$(cat /home/koala-test/reference-$TAG)" <<PY
import hashlib, json, os, sys
trust = json.load(open("/src/packaging/trust/koala-release-1.json"))
trust.update(json.load(open("/src/packaging/trust/koala-release-2.json")))
if os.environ["EXTRA_TRUST"]:
    trust.update(json.load(open(os.environ["EXTRA_TRUST"])))
files = {}
for d, _, names in os.walk("."):
    for n in names:
        p = os.path.join(d, n)[2:]
        files[p] = hashlib.sha256(open(p, "rb").read()).hexdigest()
json.dump({"schemaVersion": 1, "version": os.environ["VERSION"], "files": files,
           "runtime": {"reference": sys.argv[1]}, "trust": trust},
          open("share/koala/install.json", "w"), sort_keys=True)
PY
  )
  chown -R koala-test $P' >>"$OUT/setup.log" 2>&1 \
    || { echo "FAIL payload $1 (see $OUT/setup.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
}

lsh_user() {
  docker exec -u koala-test -e XDG_RUNTIME_DIR=/run/user/1001 -w /home/koala-test "$NAME" \
    systemd-run --user --wait --pipe --quiet --collect --working-directory=/home/koala-test bash -c "$1"
}

# The manager's log, and each run's worker stderr and journal.
lsh_collect() {
  docker exec -u koala-test "$NAME" bash -c 'journalctl --user -u koala-manager.service --no-pager | tail -200' >"$OUT/manager-journal.log" 2>&1
  docker exec -u koala-test "$NAME" bash -c 'cd ~ && find . \( -name manager.log -o -name worker.stderr -o -name journal.jsonl -o -name "*.journal" \) -type f \
    | while read f; do echo "=== $f"; tail -c 20000 "$f"; done' >"$OUT/logs.txt" 2>&1
  docker exec "$NAME" cat /root/registry/audit.jsonl >"$OUT/registry-audit.jsonl" 2>/dev/null
}
