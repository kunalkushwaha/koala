#!/bin/bash
# L18 (#308): a runtime that differs from a runtime build only in the lean
# kernel, for an experiment: a hard-linked copy of the build (nothing in it
# is written in place: each changed file is a new file), the kernel swapped,
# its digest and size updated in lean/manifest.json and provenance.json,
# then bundled and verified with the throwaway key l18-exp (never a release
# key). Prints one PASS or FAIL line per check and a RESULT line.
#
#   l18-runtime.sh KERNEL NAME [RUNTIME_BUILD]
#     -> .artifacts/l18/runtime-NAME, .artifacts/l18/release-NAME
#   (L18_TOOL: the koala-runtime build directory, default /build/c26rel/release)
set -euo pipefail
KERNEL="$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")" NAME=$2
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
SOURCE="${3:-$ROOT/.artifacts/runtime-linux/build-5}"
OUT="$ROOT/.artifacts/l18"
RUNTIME="$OUT/runtime-$NAME" RELEASE="$OUT/release-$NAME"
TOOL="${L18_TOOL:-/build/c26rel/release}/koala-runtime"
IMG=swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278
pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
finish() { echo "RESULT $pass passed, $fail failed"; [ "$fail" -eq 0 ]; }

[ -n "$(ls -A "$OUT/keys" 2>/dev/null)" ] || { check "the throwaway key exists ($OUT/keys)" no; finish; }
BEFORE=$(sha256sum <"$SOURCE/lean/vmlinux.container" | cut -d' ' -f1)
rm -rf "$RUNTIME" "$RELEASE"
cp -al "$SOURCE" "$RUNTIME"
rm "$RUNTIME/lean/vmlinux.container" && cp "$KERNEL" "$RUNTIME/lean/vmlinux.container"
NEW=$(sha256sum <"$RUNTIME/lean/vmlinux.container" | cut -d' ' -f1) SIZE=$(stat -c %s "$RUNTIME/lean/vmlinux.container")
for f in lean/manifest.json provenance.json; do
  python3 - "$RUNTIME/$f" "$NEW" "$SIZE" <<'PY'
import json, os, sys
path, new, size = sys.argv[1], sys.argv[2], int(sys.argv[3])
doc = json.load(open(path))
def walk(o):
    if isinstance(o, dict):
        if o.get("path") == "lean/vmlinux.container":
            o["sha256"] = new
            if "sizeBytes" in o: o["sizeBytes"] = size
        if "kernelSHA256" in o: o["kernelSHA256"] = new
        for v in o.values(): walk(v)
    elif isinstance(o, list):
        for v in o: walk(v)
walk(doc)
os.unlink(path)  # a new file: never write through the build's hard link
json.dump(doc, open(path, "w"), indent=2, sort_keys=True)
PY
done
[ "$(sha256sum <"$SOURCE/lean/vmlinux.container" | cut -d' ' -f1)" = "$BEFORE" ] \
  && check "the source build's kernel is unchanged" ok || check "the source build's kernel is unchanged" no
grep -q "$NEW" "$RUNTIME/lean/manifest.json" && grep -q "$NEW" "$RUNTIME/provenance.json" \
  && check "$NAME: the kernel's digest is recorded ($NEW)" ok || check "$NAME: the kernel's digest is recorded" no

docker run --rm -v "$ROOT":/src -v koala-linux-build:/build -w /src "$IMG" bash -c '
  apt-get update -qq && apt-get install -y -qq libarchive13t64 libsqlite3-0 ca-certificates >/dev/null 2>&1
  as() { setpriv --reuid "$(stat -c %u /src)" --regid "$(stat -c %g /src)" --clear-groups env HOME=/tmp "$@"; }
  as '"$TOOL"' bundle --runtime-build /src/.artifacts/l18/runtime-'"$NAME"' --version 0.1.0-l18-'"$NAME"' \
    --key-id l18-exp --key-directory /src/.artifacts/l18/keys --repo /src --output /src/.artifacts/l18/release-'"$NAME"' >/dev/null
  as '"$TOOL"' verify --release /src/.artifacts/l18/release-'"$NAME"' --trust /src/.artifacts/l18/trust-l18.json' \
  >"$OUT/bundle-$NAME.log" 2>&1 && grep -q '"verified" : true' "$OUT/bundle-$NAME.log" \
  && check "$NAME: bundled and verified with the throwaway key" ok \
  || check "$NAME: bundled and verified with the throwaway key" no "see $OUT/bundle-$NAME.log"
finish
