#!/bin/bash
# S02A1: decoder inventory and fuzz harness, with smoke campaigns.
#   KOALA_S02A1_INPUTS   Swift smoke inputs per target (default 2000)
#   KOALA_S02A1_GO_TIME  Go fuzz time per target (default 10s)
#   KOALA_S02A1_C_INPUTS C smoke inputs (default 500)
# Evidence: .artifacts/s02a1/evidence/<time>-<uuid>. Findings from smoke
# campaigns are recorded, not failures of this harness: they go to S02A2.
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"
E="$ROOT/.artifacts/s02a1/evidence/$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
mkdir -p "$E/swift" "$E/go" "$E/c"
INPUTS="${KOALA_S02A1_INPUTS:-2000}"; GO_TIME="${KOALA_S02A1_GO_TIME:-10s}"; C_INPUTS="${KOALA_S02A1_C_INPUTS:-500}"
ASAN=(--disable-sandbox --disable-automatic-resolution --sanitize=address --scratch-path "$ROOT/.build-asan")
echo "evidence: $E"

{ sw_vers; uname -m; swift --version 2>&1; go version; clang --version | head -1; git rev-parse HEAD; git status --short; } \
  >"$E/toolchain.txt" 2>&1

echo "== inventory"
python3 scripts/check_fuzz_inventory.py >"$E/inventory.txt" 2>&1; echo $? >"$E/inventory.exit"
cat "$E/inventory.txt" | tail -1

echo "== ASan build and corpus replay"
swift build --build-tests "${ASAN[@]}" >"$E/asan-build.txt" 2>&1
set +e
swift test "${ASAN[@]}" --skip-build --filter corpusReplaysDeterministically >"$E/replay.txt" 2>&1
echo $? >"$E/replay.exit"
set -e

campaign() {  # NAME INPUTS DIR: one Swift target in its own ASan process
  local name="$1" inputs="$2" dir="$3"
  mkdir -p "$dir"
  set +e
  # A small ASan quarantine, so freed memory does not read as growth.
  ASAN_OPTIONS="quarantine_size_mb=16:thread_local_quarantine_size_kb=64" \
  KOALA_FUZZ_TARGET="$name" KOALA_FUZZ_INPUTS="$inputs" KOALA_FUZZ_SEED=1 KOALA_FUZZ_OUT="$dir" \
    KOALA_FUZZ_DEADLINE=5 KOALA_FUZZ_RSS_MIB=256 \
    swift test "${ASAN[@]}" --skip-build --filter 'KoalaFuzzTests.campaign' >"$dir/log.txt" 2>&1
  echo $? >"$dir/exit"
  set -e
}

echo "== Swift oracle self-tests"
for name in selftest-crash selftest-hang selftest-grow selftest-fd; do
  campaign "$name" 2000 "$E/swift/$name"
  echo "  $name exit=$(cat "$E/swift/$name/exit")"
done

echo "== Swift smoke campaigns ($INPUTS inputs each)"
for name in $(python3 -c "import json;print(' '.join(sorted({e['target'] for e in json.load(open('fuzz/inventory.json'))['entries'] if ':' not in e['target'] and e['target']!='none'})))"); do
  campaign "$name" "$INPUTS" "$E/swift/$name"
  echo "  $name exit=$(cat "$E/swift/$name/exit")"
done

echo "== Go fuzz targets ($GO_TIME each)"
for target in session:FuzzFrameGuard shared:FuzzParseManifest shared:FuzzParseControl contract:FuzzReadActivation policy:FuzzParse; do
  package="${target%%:*}"; function="${target##*:}"
  set +e
  (cd NetworkHelper && go test "./internal/$package" -run '^$' -fuzz "^$function\$" -fuzztime="$GO_TIME") \
    >"$E/go/$function.txt" 2>&1
  echo $? >"$E/go/$function.exit"
  set -e
  echo "  $function exit=$(cat "$E/go/$function.exit")"
done
(cd NetworkHelper && go test ./... ) >"$E/go/test-all.txt" 2>&1; echo $? >"$E/go/test-all.exit"

echo "== C helper (ASan and UBSan)"
set +e
python3 scripts/fuzz_c_transfer.py --out "$E/c/selftest" --selftest >"$E/c/selftest.txt" 2>&1; echo $? >"$E/c/selftest.exit"
python3 scripts/fuzz_c_transfer.py --out "$E/c/smoke" --inputs "$C_INPUTS" --seed 1 >"$E/c/smoke.txt" 2>&1; echo $? >"$E/c/smoke.exit"
set -e

python3 scripts/validate_s02a1.py "$E" | tee "$E/validator.txt"
