#!/bin/bash
# R02T: the signed 0.1.0-preview.11 runtime, before it is published:
#   verify    `koala-runtime verify` with the committed trust (koala-release-1):
#             the lean, full and catalog digests
#   lean      the lean bundle equals preview.1's published bundle byte for byte,
#             except signature.json (a new signature over the same manifest)
#   registry  published to the local registry fixture (a canary password on
#             stdin), published again (nothing uploaded), pulled back by digest:
#             the same files, no blob over 32 MiB, the full root sparse
# No real registry is touched and no key is read.
#
#   test-r02t-runtime.sh RELEASE TOOL
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
RELEASE="$(CDPATH= cd -- "$1" && pwd)"
TOOL="$(CDPATH= cd -- "$(dirname -- "$2")" && pwd)/$(basename -- "$2")"
TRUST="${KOALA_R02T_TRUST:-$ROOT/packaging/trust/koala-release-1.json}"   # overridden only for a dry run
LEAN=5027622946efd338976be89e2802e2fed8e39f8a1091c1c77f208f444ed452b5
PUBLISHED="$ROOT/.artifacts/release/0.1.0-preview.1/runtime/bundles/sha256/$LEAN"
BUSYBOX="$ROOT/.artifacts/runtime/20261006T103531Z-e3f6a619/guest-tools/busybox"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/r02t/runtime-evidence/$STAMP"
RUN="$ROOT/.artifacts/r02t/run-${TOKEN:0:8}"   # on the data volume: the pull is about 10 GB logical, sparse
mkdir -p "$EVIDENCE/cases" "$RUN"; chmod 700 "$EVIDENCE" "$RUN"
echo "evidence: $EVIDENCE"
REGISTRY_PID=""
cleanup() {
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM
{ shasum -a 256 "$TOOL"; git -C "$ROOT" rev-parse HEAD; df -h "$ROOT" | tail -1; } >"$EVIDENCE/toolchain.txt"
tool() {  # NAME ARGS...
  local name="$1"; shift
  set +e; "$TOOL" "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}

# 1. Verify with the committed trust.
tool verify verify --release "$RELEASE" --trust "$TRUST"
cp "$RELEASE/release.json" "$EVIDENCE/release.json"

# 2. The lean bundle against the published one.
{
  for f in $( (cd "$PUBLISHED" && find . -type f | sort) ); do
    if cmp -s "$PUBLISHED/$f" "$RELEASE/bundles/sha256/$LEAN/$f"; then echo "same $f"; else echo "differs $f"; fi
  done
  diff <(cd "$PUBLISHED" && find . -type f | sort) <(cd "$RELEASE/bundles/sha256/$LEAN" && find . -type f | sort) \
    >/dev/null && echo "same file list" || echo "different file list"
} >"$EVIDENCE/lean-compare.txt"

# 3. The registry fixture: publish, publish again, pull by digest.
CANARY="r02t-canary-$(uuidgen)"
printf '%s' "$CANARY" >"$RUN/password"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
PIN="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" --key "$RUN/key.pem" \
  --busybox "$BUSYBOX" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  --password-file "$RUN/password" --fault-file "$RUN/fault" >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
for name in publish publish-again; do
  set +e
  "$TOOL" publish --release "$RELEASE" --trust "$TRUST" --repository "$REGISTRY/koala/runtime" \
    --tag 0.1.0-preview.11 --username developer --password-stdin --pin-leaf-sha256 "$PIN" <"$RUN/password" \
    >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"
  set -e
done
REFERENCE="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["reference"])' "$EVIDENCE/cases/publish.out" 2>/dev/null || true)"
tool pull pull --reference "$REFERENCE" --trust "$TRUST" --output "$RUN/pulled" --pin-leaf-sha256 "$PIN"
if diff -r "$RELEASE" "$RUN/pulled" >"$EVIDENCE/pull-diff.txt" 2>&1; then echo identical >>"$EVIDENCE/pull-diff.txt"; fi
FULLROOT="$(find "$RUN/pulled/bundles" -type f -size +4000M | head -1)"
if [[ -n "$FULLROOT" ]]; then
  printf '%s %s\n' "$(stat -f %z "$FULLROOT")" "$(( $(stat -f %b "$FULLROOT") * 512 ))" >"$EVIDENCE/full-root-sparse.txt"
fi
{ grep -c "$CANARY" "$EVIDENCE"/cases/* "$EVIDENCE/registry.stdout" "$EVIDENCE/registry.stderr" 2>/dev/null || true; } \
  | awk -F: '{s+=$2} END {print s+0}' >"$EVIDENCE/canary-count.txt"
cleanup; trap - EXIT

python3 - "$EVIDENCE" <<'PY' | tee "$EVIDENCE/validation.txt"
import json, os, sys
E = sys.argv[1]
LEAN = "sha256:5027622946efd338976be89e2802e2fed8e39f8a1091c1c77f208f444ed452b5"
FULL = "sha256:c12f69623a4e01be7a86c7df1a8b18b4ca455fa018ab9c3d00a00256f776923d"
CATALOG = "sha256:6d739a23177642f11723242f5e54f0066b78cc89b1daec5c65fcc6714cb3514f"
checks = []
def check(cond, label, detail=""): checks.append((bool(cond), label, detail))
def read(*p):
    try: return open(os.path.join(E, *p), encoding="utf-8", errors="replace").read()
    except OSError: return ""
def case(name):
    try: return json.loads(read("cases", f"{name}.out"))
    except ValueError: return {}
def ok(name): return read("cases", f"{name}.exit").strip() == "0"
verified = case("verify")
check(ok("verify") and verified.get("verified") is True and verified.get("version") == "0.1.0-preview.11",
      "the release verifies with koala-release-1, version 0.1.0-preview.11", read("cases", "verify.err")[-300:])
check(verified.get("lean") == LEAN, "the lean digest is the published one", str(verified.get("lean")))
check(verified.get("full") == FULL, "the full digest is R01A build 3's", str(verified.get("full")))
check(verified.get("catalog") == CATALOG, "the catalog digest is R01A build 3's", str(verified.get("catalog")))
lean = read("lean-compare.txt").splitlines()
check("same file list" in lean and "same ./manifest.json" in lean
      and all(l.startswith("same") for l in lean if "/blobs/" in l) and any("/blobs/" in l for l in lean),
      "the lean bundle's manifest and blobs equal the published bundle's", "\n".join(lean))
published = case("publish")
check(ok("publish") and published.get("reference", "").count("@sha256:") == 1,
      "published to the registry fixture", read("cases", "publish.err")[-300:])
check(0 < published.get("largestBlobBytes", 1 << 40) <= 32 * 1048576,
      "no blob is larger than 32 MiB", str(published.get("largestBlobBytes")))
audit = [json.loads(l) for l in read("registry-audit.jsonl").splitlines() if l.strip()]
uploads = [r for r in audit if r.get("method") == "PUT" and "/blobs/uploads/" in r.get("path", "") and r.get("status") == 201]
check(len(uploads) == published.get("uploadedBlobs") and all(r.get("bytes", 1 << 40) <= 32 * 1048576 for r in uploads),
      f"the registry received {len(uploads)} uploads, each at most 32 MiB",
      str(sorted(r.get("bytes") for r in uploads)[-3:]))
again = case("publish-again")
check(ok("publish-again") and again.get("uploadedBlobs") == 0 and again.get("reference") == published.get("reference"),
      "publishing again uploads nothing and gives the same reference", read("cases", "publish-again.out")[:300])
check(ok("pull") and read("pull-diff.txt").strip() == "identical",
      "pulled back by digest: the same files, byte for byte", (read("pull-diff.txt") + read("cases", "pull.err"))[-300:])
sparse = read("full-root-sparse.txt").split()
check(len(sparse) == 2 and int(sparse[1]) < int(sparse[0]) // 4,
      "the pulled full root is sparse on disk", read("full-root-sparse.txt"))
check(read("canary-count.txt").strip() == "0", "the push password appears in no output")
failed = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(f"{'PASS' if passed else 'FAIL'} {label}" + (f" -- {detail}" if detail and not passed else ""))
print(f"RESULT: {'PASS' if not failed else 'FAIL'} ({len(checks) - len(failed)}/{len(checks)})")
PY
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
