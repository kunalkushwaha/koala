#!/bin/bash
# L05A: the release tool (koala-runtime) on Linux, against real registries.
#   ghcr     pull the published macOS release (0.1.0-preview.11) from ghcr.io
#            by digest with koala-release-1: every signed file arrives with
#            its signed digest (zlib inflates Apple's chunks), then this
#            x86_64 host refuses its linux/arm64 bundles, naming why (L05B)
#   local    a key made in a key directory; a release bundled and signed
#            with it; published to the local registry fixture (a canary
#            password on stdin), again (nothing uploaded), pulled back by
#            digest: identical, the full root sparse, the password in no output;
#            its bundles record device profile 2 and Landlock/seccomp (L05B)
# Runs the Linux build's koala-runtime (the koala-linux-build volume, built
# by check-linux.sh) in the pinned Swift image. Needs Docker and the network.
#
#   test-l05a.sh
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE=swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278
EVIDENCE="$ROOT/.artifacts/l05a/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$EVIDENCE"
echo "evidence: $EVIDENCE"
docker run --rm -e OWNER="$(id -u):$(id -g)" -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$EVIDENCE":/out "$IMAGE" bash -c '
set -uo pipefail
apt-get update -qq >/dev/null && apt-get install -y -qq python3 openssl libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null 2>&1
umask 077
TOOL=/build/debug/koala-runtime
RUN=/build/l05a-run; rm -rf "$RUN"; mkdir -p /out/cases "$RUN"
case_() { local name="$1"; shift; "$TOOL" "$@" </dev/null >/out/cases/$name.out 2>/out/cases/$name.err; echo $? >/out/cases/$name.exit; }
{ sha256sum "$TOOL"; uname -srm; cat /etc/os-release | grep PRETTY; } >/out/toolchain.txt

# 1. ghcr.io: the published macOS release.
case_ ghcr pull --reference ghcr.io/kunalkushwaha/koala-runtime@sha256:b58e4cabb10ff03ce67b702e6dc10fe690c80c0de45f89d3a62406af67f9433d \
  --trust /src/packaging/trust/koala-release-1.json --output "$RUN/ghcr"
python3 - "$RUN/ghcr" >/out/ghcr-files.txt <<PY
import hashlib, json, os, sys
root = sys.argv[1]
index = json.load(open(os.path.join(root, "release.json")))
ok = total = 0
for f in index["files"]:
    p = os.path.join(root, f["path"]); h = hashlib.sha256()
    try:
        with open(p, "rb") as fh:
            for block in iter(lambda: fh.read(1 << 20), b""): h.update(block)
    except OSError: continue
    if h.hexdigest() == f["sha256"] and os.path.getsize(p) == f["sizeBytes"]: ok += 1; total += f["sizeBytes"]
print(json.dumps({"version": index["version"], "keyId": index["keyId"], "files": len(index["files"]), "matching": ok, "bytes": total}))
PY
rm -rf "$RUN/ghcr"

# 2. A release made and signed on Linux, through a local registry.
KEYS="$RUN/keys"
case_ key-create key create --key-id l05a-test --key-directory "$KEYS"
case_ key-again key create --key-id l05a-test --key-directory "$KEYS"
stat -c "%a %s %n" "$KEYS" "$KEYS/l05a-test.ed25519" >/out/key-modes.txt
cp /out/cases/key-create.out "$RUN/trust.json"
B="$RUN/build"; mkdir -p "$B/lean" "$B/full" "$B/guest-tools" "$B/content"
printf "lean kernel" >"$B/lean/vmlinux.container"; printf init >"$B/lean/init.ext4"
printf alpine >"$B/lean/base.ext4"; printf writable >"$B/lean/writable.ext4"
printf "full kernel" >"$B/full/vmlinux-x86_64"; printf "systemd\t255\tamd64\n" >"$B/full/package-lock.txt"
for t in busybox koala-exec-status koala-transfer; do printf "$t" >"$B/guest-tools/$t"; done
printf "{\"lean\":true}" >"$B/content/licenses-lean.json"; printf "{\"full\":true}" >"$B/content/licenses-full.json"
printf "R01A validation passed: 15 checks (l05a fixture)" >"$B/validator.txt"
A=$(printf a%.0s $(seq 64)); F=$(printf 4%.0s $(seq 64))
printf "{\"inputs\":[{\"name\":\"vminitd-build\",\"sha256\":\"$F\"},{\"name\":\"ubuntu-base-image\",\"reference\":\"docker.io/library/ubuntu@sha256:$A\",\"sha256\":\"$A\"}]}" >"$B/provenance.json"
truncate -s 8G "$B/full/root-8192.ext4"   # sparse; the catalog names an 8 GiB disk
case_ bundle bundle --runtime-build "$B" --version 0.1.0-l05a --key-id l05a-test --output "$RUN/release" \
  --key-directory "$KEYS" --repo /src
case_ verify verify --release "$RUN/release" --trust "$RUN/trust.json"
cat "$RUN"/release/bundles/sha256/*/manifest.json >/out/manifests.jsonl 2>/dev/null; echo >>/out/manifests.jsonl
CANARY="l05a-canary-$(cat /proc/sys/kernel/random/uuid)"; printf "%s" "$CANARY" >"$RUN/password"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 >/dev/null 2>&1
PIN=$(openssl x509 -in "$RUN/cert.pem" -outform der | sha256sum | cut -d" " -f1)
PYTHONDONTWRITEBYTECODE=1 python3 /src/scripts/oci_registry_fixture.py --cert "$RUN/cert.pem" --key "$RUN/key.pem" \
  --ready "$RUN/registry.json" --audit /out/registry-audit.jsonl --password-file "$RUN/password" \
  >/out/registry.stdout 2>/out/registry.stderr &
for _ in $(seq 100); do [ -f "$RUN/registry.json" ] && break; sleep 0.1; done
REGISTRY=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[\"registry\"])" "$RUN/registry.json")
for name in publish publish-again; do
  "$TOOL" publish --release "$RUN/release" --trust "$RUN/trust.json" --repository "$REGISTRY/koala/runtime" \
    --tag 0.1.0-l05a --username developer --password-stdin --pin-leaf-sha256 "$PIN" <"$RUN/password" \
    >/out/cases/$name.out 2>/out/cases/$name.err; echo $? >/out/cases/$name.exit
done
REFERENCE=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[\"reference\"])" /out/cases/publish.out 2>/dev/null || true)
case_ pull pull --reference "$REFERENCE" --trust "$RUN/trust.json" --output "$RUN/pulled" --pin-leaf-sha256 "$PIN"
case_ wrong-pin pull --reference "$REFERENCE" --trust "$RUN/trust.json" --output "$RUN/refused" \
  --pin-leaf-sha256 $(printf 0%.0s $(seq 64))
if diff -r "$RUN/release" "$RUN/pulled" >/out/pull-diff.txt 2>&1; then echo identical >>/out/pull-diff.txt; fi
ROOTFILE=$(find "$RUN/pulled/bundles" -type f -size +4000M | head -1)
[ -n "$ROOTFILE" ] && stat -c "%s %b %B" "$ROOTFILE" >/out/full-root-sparse.txt
grep -l "$CANARY" /out/cases/* /out/registry.stdout /out/registry.stderr 2>/dev/null | wc -l >/out/canary-count.txt
kill %1 2>/dev/null; rm -rf "$RUN"
chown -R "$OWNER" /out
'
python3 - "$EVIDENCE" <<'PY' | tee "$EVIDENCE/validation.txt"
import json, os, sys
E = sys.argv[1]
checks = []
def check(cond, label, detail=""): checks.append((bool(cond), label, detail))
def read(*p):
    try: return open(os.path.join(E, *p), encoding="utf-8", errors="replace").read()
    except OSError: return ""
def case(name):
    try: return json.loads(read("cases", f"{name}.out"))
    except ValueError: return {}
def ok(name): return read("cases", f"{name}.exit").strip() == "0"
try: files = json.loads(read("ghcr-files.txt"))
except ValueError: files = {}
check(files.get("version") == "0.1.0-preview.11" and files.get("keyId") == "koala-release-1",
      "ghcr.io: the signed index of 0.1.0-preview.11 (koala-release-1) was pulled and verified", read("cases", "ghcr.err")[-300:])
check(files.get("files", 0) > 0 and files.get("matching") == files.get("files"),
      f"ghcr.io: all {files.get('files')} files arrived with their signed digests ({files.get('bytes', 0) / 1e9:.1f} GB)",
      str(files))
err = read("cases", "ghcr.err")
check(not ok("ghcr") and "the lean bundle is for another host: its platform" in err and len(err.strip().splitlines()) == 1,
      "ghcr.io: this x86_64 host refuses the release's linux/arm64 bundles, in one line naming the platform",
      err.strip()[-300:])
modes = read("key-modes.txt").split("\n")
check(ok("key-create") and modes[0].startswith("700 ") and modes[1].startswith("600 32 "),
      "key create: a 0700 key directory and a 0600 key of 32 bytes", read("key-modes.txt"))
check(not ok("key-again") and "never overwritten" in read("cases", "key-again.err"),
      "key create again: refused, the key never overwritten", read("cases", "key-again.err"))
check(ok("bundle") and case("bundle").get("keyId") == "l05a-test", "bundle: signed with the key file", read("cases", "bundle.err")[-300:])
check(ok("verify") and case("verify").get("verified") is True, "verify: the release verifies on Linux", read("cases", "verify.err")[-300:])
manifests = [json.loads(l) for l in read("manifests.jsonl").replace("}{", "}\n{").splitlines() if l.strip()]
check(len(manifests) == 2 and all(m.get("platform") == "linux/amd64" and m.get("deviceProfileMajor") == 2
      and m.get("sandboxCompatibility", {}).get("workerMechanism") == "landlock-seccomp-per-run" for m in manifests),
      "bundle: both manifests say linux/amd64, device profile 2, landlock-seccomp-per-run",
      str([(m.get("platform"), m.get("deviceProfileMajor"), m.get("sandboxCompatibility")) for m in manifests]))
published = case("publish")
check(ok("publish") and published.get("reference", "").count("@sha256:") == 1,
      "publish: to the local registry fixture, with a login", read("cases", "publish.err")[-300:])
audit = [json.loads(l) for l in read("registry-audit.jsonl").splitlines() if l.strip()]
uploads = [r for r in audit if r.get("method") == "PUT" and "/blobs/uploads/" in r.get("path", "") and r.get("status") == 201]
check(len(uploads) == published.get("uploadedBlobs", -1), f"the registry received {len(uploads)} uploads")
again = case("publish-again")
check(ok("publish-again") and again.get("uploadedBlobs") == 0 and again.get("reference") == published.get("reference"),
      "publish again: nothing uploaded, the same reference", read("cases", "publish-again.out")[:300])
check(ok("pull") and read("pull-diff.txt").strip() == "identical",
      "pull: the same files, byte for byte", (read("pull-diff.txt") + read("cases", "pull.err"))[-300:])
sparse = read("full-root-sparse.txt").split()
check(len(sparse) == 3 and int(sparse[1]) * int(sparse[2]) < int(sparse[0]) // 4,
      "pull: the full root is sparse on disk", read("full-root-sparse.txt"))
check(not ok("wrong-pin") and len(read("cases", "wrong-pin.err").strip().splitlines()) == 1,
      "pull with another pin: refused in one line", read("cases", "wrong-pin.err").strip())
check(read("canary-count.txt").strip() == "0", "the push password appears in no output")
failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
PY
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
