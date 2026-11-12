#!/bin/bash
# S02A3: the decoder fuzz qualification campaign. Every target runs at
# least 100,000 inputs and 5 minutes:
#   Swift: 33 targets under ASan, KOALA_S02A3_JOBS at a time (default 6);
#   C: the transfer receiver under ASan+UBSan, in 8 shards (seeds 1-8);
#   Go: 6 targets with go test -fuzz, one at a time.
# Test-only overrides for a dry run: KOALA_S02A3_INPUTS, KOALA_S02A3_SECONDS.
# Evidence: .artifacts/s02a3/evidence/<time>-<uuid>.
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"
E="$ROOT/.artifacts/s02a3/evidence/$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
mkdir -p "$E/swift" "$E/go" "$E/c"
JOBS="${KOALA_S02A3_JOBS:-6}"
INPUTS="${KOALA_S02A3_INPUTS:-100000}"
SECONDS_EACH="${KOALA_S02A3_SECONDS:-300}"
C_SHARDS=8
C_INPUTS=$(( (INPUTS + C_SHARDS - 1) / C_SHARDS ))
export ASAN_FLAGS="--disable-sandbox --disable-automatic-resolution --sanitize=address --scratch-path $ROOT/.build-asan"
echo "evidence: $E"

{ echo "date: $(date -u +%FT%TZ)"; sw_vers; uname -m; sysctl -n hw.ncpu hw.memsize; swift --version 2>&1
  go version; clang --version | head -1; echo "head: $(git rev-parse HEAD)"; echo "status:"; git status --short
  echo "inputs=$INPUTS seconds=$SECONDS_EACH jobs=$JOBS cShards=$C_SHARDS"; } >"$E/toolchain.txt" 2>&1
python3 - "$E/corpus-digest.txt" <<'EOF'
import hashlib, pathlib, sys
root = pathlib.Path("fuzz/corpus"); lines = []
for path in sorted(p for p in root.rglob("*") if p.is_file()):
    lines.append(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path}")
body = "\n".join(lines) + "\n"
pathlib.Path(sys.argv[1]).write_text(f"corpus {hashlib.sha256(body.encode()).hexdigest()} ({len(lines)} files)\n" + body)
EOF
head -1 "$E/corpus-digest.txt"

echo "== inventory"
python3 scripts/check_fuzz_inventory.py >"$E/inventory.txt" 2>&1; echo $? >"$E/inventory.exit"
tail -1 "$E/inventory.txt"

echo "== ASan build and corpus replay"
# shellcheck disable=SC2086
swift build --build-tests $ASAN_FLAGS >"$E/asan-build.txt" 2>&1
set +e
# shellcheck disable=SC2086
swift test $ASAN_FLAGS --skip-build --filter corpusReplaysDeterministically >"$E/replay.txt" 2>&1
echo $? >"$E/replay.exit"
set -e

# `swift test` holds SwiftPM's build lock for its whole run, so parallel
# campaigns run the ASan test bundle directly, through SwiftPM's own testing
# helper. The helper is not instrumented, so the ASan runtime is preloaded;
# without it the bundle refuses to start ("interceptors not installed").
DEVELOPER="$(xcode-select -p)"
TOOLCHAIN="$DEVELOPER/Toolchains/XcodeDefault.xctoolchain"
PLATFORM="$DEVELOPER/Platforms/MacOSX.platform/Developer"
export HELPER="$TOOLCHAIN/usr/libexec/swift/pm/swiftpm-testing-helper"
export BUNDLE="$ROOT/.build-asan/arm64-apple-macosx/debug/KoalaPackageTests.xctest/Contents/MacOS/KoalaPackageTests"
export ASAN_RUNTIME="$(ls "$TOOLCHAIN"/usr/lib/clang/*/lib/darwin/libclang_rt.asan_osx_dynamic.dylib | head -1)"
export FRAMEWORKS="$PLATFORM/Library/Frameworks" LIBRARIES="$PLATFORM/usr/lib"
echo "runner: $HELPER" >>"$E/toolchain.txt"; echo "asan runtime: $ASAN_RUNTIME" >>"$E/toolchain.txt"

campaign() {  # NAME OUT-DIR [INPUTS]: one Swift target in its own ASan process
  local name="$1" dir="$2" count="${3:-$INPUTS}" seconds="${4:-$SECONDS_EACH}"
  mkdir -p "$dir"
  set +e
  DYLD_INSERT_LIBRARIES="$ASAN_RUNTIME" DYLD_FRAMEWORK_PATH="$FRAMEWORKS" DYLD_LIBRARY_PATH="$LIBRARIES" \
  ASAN_OPTIONS="quarantine_size_mb=16:thread_local_quarantine_size_kb=64" \
  KOALA_FUZZ_TARGET="$name" KOALA_FUZZ_INPUTS="$count" KOALA_FUZZ_SECONDS="$seconds" KOALA_FUZZ_SEED=1 \
    KOALA_FUZZ_OUT="$dir" KOALA_FUZZ_DEADLINE=5 KOALA_FUZZ_RSS_MIB=256 \
    "$HELPER" --test-bundle-path "$BUNDLE" --filter 'KoalaFuzzTests.campaign' "$BUNDLE" --testing-library swift-testing \
    >"$dir/log.txt" 2>&1
  echo $? >"$dir/exit"
  set -e
  echo "  $name exit=$(cat "$dir/exit") $(date +%T)"
}
export -f campaign
export E INPUTS SECONDS_EACH

echo "== oracle self-tests through the same runner"
for name in selftest-crash selftest-hang selftest-grow selftest-fd; do
  campaign "$name" "$E/selftest/$name" 2000 0
done

echo "== C shards ($C_SHARDS x $C_INPUTS inputs, ${SECONDS_EACH}s each), in the background"
C_PIDS=()
for shard in $(seq 1 "$C_SHARDS"); do
  ( set +e
    python3 scripts/fuzz_c_transfer.py --out "$E/c/shard-$shard" --inputs "$C_INPUTS" --seconds "$SECONDS_EACH" \
      --seed "$shard" >"$E/c/shard-$shard.txt" 2>&1
    echo $? >"$E/c/shard-$shard.exit" ) &
  C_PIDS+=($!)
done

echo "== Swift campaigns ($INPUTS inputs and ${SECONDS_EACH}s each, $JOBS at a time) from $(date +%T)"
python3 -c "import json;print('\n'.join(sorted({e['target'] for e in json.load(open('fuzz/inventory.json'))['entries'] if ':' not in e['target'] and e['target']!='none'})))" \
  >"$E/swift-targets.txt"
xargs -P "$JOBS" -I{} bash -c 'campaign "$1" "$E/swift/$1"' _ {} <"$E/swift-targets.txt"

echo "== waiting for the C shards"
for pid in "${C_PIDS[@]}"; do wait "$pid" || true; done
for shard in $(seq 1 "$C_SHARDS"); do echo "  shard $shard exit=$(cat "$E/c/shard-$shard.exit") $(tail -1 "$E/c/shard-$shard.txt")"; done

echo "== Go fuzz targets (${SECONDS_EACH}s each)"
for target in session:FuzzFrameGuard session:FuzzDomainPeek shared:FuzzParseManifest shared:FuzzParseControl contract:FuzzReadActivation policy:FuzzParse; do
  package="${target%%:*}"; function="${target##*:}"
  set +e
  (cd NetworkHelper && go test "./internal/$package" -run '^$' -fuzz "^$function\$" -fuzztime="${SECONDS_EACH}s") \
    >"$E/go/$function.txt" 2>&1
  echo $? >"$E/go/$function.exit"
  set -e
  echo "  $function exit=$(cat "$E/go/$function.exit") $(grep -o 'execs: [0-9]*' "$E/go/$function.txt" | tail -1)"
done
(cd NetworkHelper && go test ./...) >"$E/go/test-all.txt" 2>&1; echo $? >"$E/go/test-all.exit"

python3 scripts/validate_s02a3.py "$E" | tee "$E/validator.txt"
