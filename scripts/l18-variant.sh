#!/bin/bash
# L18 (#308): builds one E3/E4/E5 variant of Koala in the experiment tree
# (a detached worktree on C26 with L18Experiment.swift; never merged) as a
# release build in the build volume's /build/l18exp. Prints PASS/FAIL and a
# RESULT line.
#
#   l18-variant.sh TREE 'ARGS' FPR 'MASKS'
#     ARGS   kernel arguments for both profiles, space-separated ('' for none)
#     FPR    true|false: free-page reporting
#     MASKS  units masked on the full profile, space-separated ('' for none)
set -euo pipefail
TREE="$(CDPATH= cd -- "$1" && pwd)" ARGS=$2 FPR=$3 MASKS=$4
list() { local out="" w; for w in $1; do out+="\"$w\", "; done; echo "[${out%, }]"; }
cat >"$TREE/Sources/KoalaWorker/L18Experiment.swift" <<SWIFT
// L18 (#308): experiment settings, never merged (scripts/l18-variant.sh).
enum L18Experiment {
    static let extraArguments: [String] = $(list "$ARGS")
    static let freePageReporting = $FPR
    static let fullMasks: [String] = $(list "$MASKS")
}
SWIFT
docker run --rm -v "$TREE":/src -v /home/kunal/work/koala/.git:/home/kunal/work/koala/.git:ro -v koala-linux-build:/build -w /src \
  swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278 bash -c '
  apt-get update -qq && apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev libsecret-1-dev >/dev/null 2>&1
  git config --global --add safe.directory "*"
  swift build -c release --build-path /build/l18exp > /build/l18exp.log 2>&1' \
  && echo "PASS the variant builds (args: ${ARGS:-none}; free-page reporting: $FPR; masks: ${MASKS:-none})" \
  && echo "RESULT 1 passed, 0 failed" \
  || { echo "FAIL the variant builds (see /build/l18exp.log in the build volume)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
