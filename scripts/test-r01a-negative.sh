#!/bin/bash
# R01A AC3: a wrong lock digest, an unlocked list entry and a lock missing a
# dependency must each fail the locked install. Runs the helper stage on a
# scratch copy of the build context; the repository is not modified.
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
OUT="${1:-$ROOT/.artifacts/r01a/negative-$(date -u +%Y%m%dT%H%M%SZ)}"
mkdir -p "$OUT"
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null

case_build() {  # NAME EXPECTED-MESSAGE MUTATION
  local name="$1" expected="$2" mutation="$3" context="$OUT/$1/context"
  mkdir -p "$OUT/$name"
  cp -R "$ROOT/Experiments/F08/Guest/." "$context"
  (cd "$context" && eval "$mutation")
  set +e
  docker build --no-cache --platform linux/arm64 --provenance=false --target subreaper-builder \
    --tag "koala-r01a-negative-$name" "$context" >"$OUT/$name/build.txt" 2>&1
  local status=$?
  set -e
  rm -rf "$context"
  docker rmi "koala-r01a-negative-$name" >/dev/null 2>&1 || true
  if [[ "$status" != 0 ]] && grep -q -- "$expected" "$OUT/$name/build.txt"; then
    echo "PASS $name: build failed with \"$expected\"" | tee "$OUT/$name/result.txt"
  else
    echo "FAIL $name: status=$status, expected \"$expected\"" | tee "$OUT/$name/result.txt"
    return 1
  fi
}

# 1. A locked file whose digest does not match.
case_build wrong-digest "koala-apt: SHA-256 mismatch for busybox-static" \
  "awk -F '\t' 'BEGIN{OFS=\"\t\"} \$1==\"builder\" && \$2==\"busybox-static\" {\$5=\"0000000000000000000000000000000000000000000000000000000000000000\"} {print}' runtime-packages.lock > l && mv l runtime-packages.lock"
# 2. A package added to a list without regenerating the lock.
case_build unlocked-list-entry "koala-apt: vim is in packages-builder.txt but not in the builder lock" \
  "echo vim >> packages-builder.txt"
# 3. A lock missing a dependency of a listed package.
case_build missing-dependency "E: Unable to correct problems, you have held broken packages" \
  "awk -F '\t' '!(\$1==\"builder\" && \$2==\"libgcc-13-dev\")' runtime-packages.lock > l && mv l runtime-packages.lock"
echo "R01A negative cases passed: $OUT"
