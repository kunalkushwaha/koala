#!/bin/bash
# L06F3: `koala system install` on Linux pulls, verifies and imports a signed
# Linux runtime, as a person runs it. A privileged container runs systemd as
# PID 1 with a lingering user and /dev/kvm; a local registry (the OCI
# fixture, TLS pinned, a login) serves the signed release
# 0.1.0-linux-amd64.1 (L05D), published there with koala-runtime. Then, as
# that user, from a payload of the Linux build:
#   refused   a payload trusting only koala-release-1: the install refuses
#             in one line and installs nothing
#   install   a payload trusting both keys: pulled, verified, imported, the
#             manager started (systemd), `koala system info` names the runtime
#   again     the same payload again: unchanged, nothing pulled
# Prints one PASS or FAIL line per check and a RESULT line.
#
#   test-l06f3.sh [RELEASE]   (default .artifacts/release-linux/0.1.0-linux-amd64.1)
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
RELEASE="$(CDPATH= cd -- "${1:-$ROOT/.artifacts/release-linux/0.1.0-linux-amd64.1}" && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
NAME="koala-l06f3-$$"
OUT="$ROOT/.artifacts/l06f3/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT"
echo "evidence: $OUT"
trap 'docker rm -f "$NAME" >/dev/null 2>&1' EXIT
KVM_GID="$(stat -c %g /dev/kvm)"
docker run -d --name "$NAME" --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
  -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$RELEASE":/release:ro "$IMAGE" bash -c '
    apt-get update -qq >/dev/null && apt-get install -y -qq systemd systemd-sysv dbus dbus-user-session python3 openssl \
      libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1
    exec /lib/systemd/systemd' >/dev/null
for i in $(seq 180); do docker exec "$NAME" systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" && break; sleep 1; done

# Setup, as root: the user (kvm group), the registry, the release published to
# it, and two payloads that differ only in their trust.
docker exec -e KVM_GID="$KVM_GID" "$NAME" bash -c '
  set -e
  groupadd -g "$KVM_GID" kvm-host 2>/dev/null || true
  useradd -m -G "$(getent group "$KVM_GID" | cut -d: -f1)" koala-test && loginctl enable-linger koala-test
  for i in $(seq 30); do [ -S /run/user/$(id -u koala-test)/systemd/private ] && break; sleep 1; done
  R=/root/registry; mkdir -p $R
  printf "%s" "l06f3-$(cat /proc/sys/kernel/random/uuid)" > $R/password
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout $R/key.pem -out $R/cert.pem \
    -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 >/dev/null 2>&1
  openssl x509 -in $R/cert.pem -outform der | sha256sum | cut -d" " -f1 > $R/pin
  (PYTHONDONTWRITEBYTECODE=1 nohup python3 /src/scripts/oci_registry_fixture.py --cert $R/cert.pem --key $R/key.pem \
    --ready $R/ready.json --audit $R/audit.jsonl --password-file $R/password >$R/out.log 2>&1 &)
  for i in $(seq 100); do [ -f $R/ready.json ] && break; sleep 0.1; done
  REGISTRY=$(python3 -c "import json;print(json.load(open(\"$R/ready.json\"))[\"registry\"])")
  # As the owner of the release files (uid 1000): the bundle store accepts only
  # folders owned by the caller.
  setpriv --reuid "$(stat -c %u /release)" --regid "$(stat -c %g /release)" --clear-groups env HOME=/tmp \
    /build/debug/koala-runtime publish --release /release --trust /src/packaging/trust/koala-release-2.json \
    --repository $REGISTRY/koala/runtime --tag 0.1.0-linux-amd64.1 --username developer --password-stdin \
    --pin-leaf-sha256 $(cat $R/pin) < $R/password > $R/publish.json
  python3 -c "import json;print(json.load(open(\"$R/publish.json\"))[\"reference\"])" > $R/reference
  for variant in refused accepted; do
    P=/home/koala-test/payload-$variant; mkdir -p $P/bin $P/libexec/koala $P/share/koala
    cp /build/debug/koala /build/debug/koala-transfer $P/bin/
    cp /build/debug/koala-manager /build/debug/koala-image-extractor /build/debug/koala-broker /build/koala-net $P/libexec/koala/
    cp /src/LICENSE $P/
    (cd $P && python3 - "$variant" "$(cat $R/reference)" <<PY
import base64, hashlib, json, os, sys
variant, reference = sys.argv[1], sys.argv[2]
trust = json.load(open("/src/packaging/trust/koala-release-1.json"))
if variant == "accepted":
    trust.update(json.load(open("/src/packaging/trust/koala-release-2.json")))
files = {}
for d, _, names in os.walk("."):
    for n in names:
        p = os.path.join(d, n)[2:]
        files[p] = hashlib.sha256(open(p, "rb").read()).hexdigest()
json.dump({"schemaVersion": 1, "version": "0.0.1-l06f3", "files": files,
           "runtime": {"reference": reference}, "trust": trust},
          open("share/koala/install.json", "w"), sort_keys=True)
PY
    )
    chown -R koala-test $P
  done
  cp $R/pin /home/koala-test/pin; cp $R/reference /home/koala-test/reference; chown koala-test /home/koala-test/pin /home/koala-test/reference
' >"$OUT/setup.log" 2>&1 || { echo "FAIL setup (see $OUT/setup.log)"; tail -5 "$OUT/setup.log"; echo "RESULT 0 passed, 1 failed"; exit 1; }

# As the user, with the real CLI from each payload, inside the user's systemd
# session (systemd-run --user), as a login is: `koala system install` checks
# that it runs under user@UID.service.
docker exec -u koala-test -e XDG_RUNTIME_DIR=/run/user/1001 -w /home/koala-test "$NAME" \
  systemd-run --user --wait --pipe --quiet --collect --working-directory=/home/koala-test bash -c '
  PIN=$(cat pin)
  run() { echo "\$ $*"; "$@"; echo "[exit $?]"; }
  run payload-refused/bin/koala system install --registry-leaf-sha256 $PIN
  run ls -A .local/share/koala .config/systemd/user
  run payload-accepted/bin/koala system install --registry-leaf-sha256 $PIN
  run payload-accepted/bin/koala system info
  run systemctl --user is-active koala-manager.service
  run payload-accepted/bin/koala system install --registry-leaf-sha256 $PIN
' >"$OUT/cli.log" 2>&1
docker exec -u koala-test "$NAME" bash -c 'cat ~/.config/koala/manager.json 2>/dev/null || find ~ -name manager.json -exec cat {} \;' \
  >"$OUT/manager.json" 2>&1
docker exec "$NAME" cat /root/registry/audit.jsonl >"$OUT/registry-audit.jsonl" 2>/dev/null
docker exec "$NAME" cat /root/registry/publish.json >"$OUT/publish.json" 2>/dev/null
cat "$OUT/cli.log"

python3 -I - "$OUT" "$RELEASE" <<'PY' | tee "$OUT/validation.txt"
import json, os, re, sys
out, release = sys.argv[1], sys.argv[2]
log = open(os.path.join(out, "cli.log")).read()
sections = re.split(r"^\$ ", log, flags=re.M)[1:]
def section(n): return sections[n] if n < len(sections) else ""
def exit_of(text):
    m = re.search(r"\[exit (\d+)\]", text); return int(m.group(1)) if m else -1
checks = []
def check(ok, label, detail=""): checks.append((bool(ok), label, detail))
verified = json.load(open(os.path.join(release, "release.json")))
lean, full = verified["runtimes"]["lean"]["digest"], verified["runtimes"]["full"]["digest"]
refused = section(0)
# The progress line ("koala: pulling the runtime ...") precedes the refusal.
lines = [l for l in refused.splitlines()[1:] if not l.startswith("[exit") and not l.startswith("koala: pulling")]
check(exit_of(refused) != 0 and len(lines) == 1 and "INSTALL_RUNTIME_FAILED" in lines[0]
      and "not signed by a trusted key" in lines[0],
      "a payload trusting only koala-release-1 is refused in one line", refused.strip()[-400:])
check("koala-manager.service" not in section(1) and "cannot access '.config/systemd/user'" in section(1),
      "the refusal installed no service (the data root holds only empty downloads/ and versions/)", section(1).strip())
accepted = section(2)
check(exit_of(accepted) == 0 and "pulling the runtime" in accepted, "the install pulls the signed runtime and succeeds",
      accepted.strip()[-600:])
info = section(3)
check(exit_of(info) == 0, "koala system info runs", info.strip()[-400:])
check(section(4).splitlines()[1:2] == ["active"], "systemd runs koala-manager.service", section(4).strip())
try: manager = json.load(open(os.path.join(out, "manager.json")))
except ValueError: manager = {}
check(manager.get("defaultRuntimeDigests", {}).get("lean") == lean
      and full in manager.get("runtimeDigestsByFamily", {}).values(),
      "the manager's configuration names the release's lean and full runtimes",
      json.dumps({k: manager.get(k) for k in ("defaultRuntimeDigests", "runtimeDigestsByFamily")}))
check(set(manager.get("runtimeTrustKeys", {})) >= {"koala-release-1", "koala-release-2"},
      "the manager trusts both release keys", str(sorted(manager.get("runtimeTrustKeys", {}))))
again = section(5)
check(exit_of(again) == 0 and "pulling the runtime" not in again, "installing the same payload again pulls nothing",
      again.strip()[-300:])
audit = [json.loads(l) for l in open(os.path.join(out, "registry-audit.jsonl")) if l.strip()]
blob_gets = [r for r in audit if r.get("method") == "GET" and "/blobs/" in r.get("path", "")]
check(len(blob_gets) > 0, f"the registry served {len(blob_gets)} blob downloads")
failed = [c for c in checks if not c[0]]
for ok, label, detail in checks:
    print(("PASS " if ok else "FAIL ") + label + (f" -- {detail}" if detail and not ok else ""))
print(f"RESULT {len(checks) - len(failed)} passed, {len(failed)} failed")
PY
grep -q "^RESULT .* 0 failed" "$OUT/validation.txt"
