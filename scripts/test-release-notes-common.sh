#!/bin/bash
# R02U: release-notes-common.sh on fixture files (no build, no network): the
# notes for both platforms render with every value in place; a .sha256 that
# disagrees, a missing .deb, a reference by tag and a missing changes file
# are refused; and a mutation (the Linux section dropped from a copy of the
# template) fails the content check. No plan list ("still to come") is
# rendered, and the site is linked only under /guide/ (R04E). One PASS or
# FAIL line per check and a RESULT line.
#   test-release-notes-common.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/koala-notes-test.XXXXXX")"; trap 'rm -rf "$W"' EXIT
passed=0; failed=0
check() { if [ "$1" = 0 ]; then echo "PASS $2"; passed=$((passed+1)); else echo "FAIL $2${3:+ -- $3}"; failed=$((failed+1)); fi; }
hash() { python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }
fixture() {  # DIR FILE CONTENT: a file and a .sha256 as the packaging scripts write it
  mkdir -p "$1"; printf '%s' "$3" >"$1/$2"; printf '%s  %s\n' "$(hash "$1/$2")" "$2" >"$1/$2.sha256"
}
V=0.1.0-preview.99
MAC="$W/mac"; LINUX="$W/linux"
fixture "$MAC" "koala-$V-darwin-arm64.tar.gz" "mac archive"
fixture "$LINUX" "koala-$V-linux-amd64.tar.gz" "linux archive"
fixture "$LINUX" "koala_${V}_amd64.deb" "debian package"
MREF="ghcr.io/kunalkushwaha/koala-runtime@sha256:$(printf b%.0s $(seq 64))"
LREF="ghcr.io/kunalkushwaha/koala-runtime@sha256:$(printf c%.0s $(seq 64))"
printf '## Changes since the last release\n\nA marker line for the test.\n' >"$W/changes.md"
notes() {  # SCRIPT OUT [extra args]: run a copy or the real script
  local script="$1" out="$2"; shift 2
  bash "$script" --version "$V" --mac-dir "$MAC" --linux-dir "$LINUX" --mac-reference "$MREF" \
    --linux-reference "$LREF" --tap kunalkushwaha/koala --changes "$W/changes.md" --output "$out" "$@" 2>&1
}
# The content check: every value, both sections, the changes once, no placeholder.
content() {
  python3 - "$1" "$(hash "$MAC/koala-$V-darwin-arm64.tar.gz")" "$(hash "$LINUX/koala-$V-linux-amd64.tar.gz")" \
    "$(hash "$LINUX/koala_${V}_amd64.deb")" "$MREF" "$LREF" "$V" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
mac, linux, deb, mref, lref, v = sys.argv[2:]
need = [mac, linux, deb, mref, lref, f"koala_{v}_amd64.deb", f"koala-{v}-darwin-arm64.tar.gz",
        f"koala-{v}-linux-amd64.tar.gz", "brew install kunalkushwaha/koala/koala", "koala-release-1",
        "koala-release-2", "\n## macOS\n", "\n## Linux\n", "cloud-hypervisor"]
missing = [n for n in need if n not in text]
problems = missing and [f"missing {missing}"] or []
if text.count("A marker line for the test.") != 1: problems.append("the changes appear other than once")
if re.search(r"@[A-Z_]+@", text): problems.append("a placeholder is left")
if re.search(r"still to come", text, re.I): problems.append("a plan list (still to come) is in the notes")
if not missing and text.index("\n## macOS\n") > text.index("\n## Linux\n"): problems.append("macOS is not first")
print("; ".join(problems)); sys.exit(1 if problems else 0)
PY
}

out=$(notes "$ROOT/scripts/release-notes-common.sh" "$W/notes.md"); rc=$?
check $rc "the notes render for both platforms" "$out"
detail=$(content "$W/notes.md"); check $? "every value is in place, both sections, the changes once, no placeholder" "$detail"
grep -q "must print $(hash "$MAC/koala-$V-darwin-arm64.tar.gz")" "$W/notes.md"; check $? "the Mac checksum line names the Mac archive's sha256"
grep -q "sha256sum koala_${V}_amd64.deb   # must print $(hash "$LINUX/koala_${V}_amd64.deb")" "$W/notes.md"
check $? "the .deb's checksum line names the .deb's sha256"

# The site's pages live under /guide/; a link elsewhere on it is a 404 (rc.2's notes).
bad=$(grep -oE "kunalkushwaha\.github\.io/homebrew-koala/[^) ]*" "$ROOT"/packaging/*.md.in \
  "$ROOT"/packaging/changes/0.1.0-rc.*.md | grep -vE "/homebrew-koala/(guide/.*)?$")
[ -z "$bad" ]; check $? "the templates and the rc changes link the site only under /guide/" "$bad"

cp "$LINUX/koala-$V-linux-amd64.tar.gz.sha256" "$W/keep"
printf '%s  %s\n' "$(printf 0%.0s $(seq 64))" "koala-$V-linux-amd64.tar.gz" >"$LINUX/koala-$V-linux-amd64.tar.gz.sha256"
out=$(notes "$ROOT/scripts/release-notes-common.sh" "$W/bad.md"); rc=$?
[ $rc -ne 0 ] && grep -q "its .sha256 says" <<<"$out" && [ ! -e "$W/bad.md" ]; check $? "a .sha256 that disagrees is refused, and nothing is written" "$out"
cp "$W/keep" "$LINUX/koala-$V-linux-amd64.tar.gz.sha256"

mv "$LINUX/koala_${V}_amd64.deb" "$W/deb"
out=$(notes "$ROOT/scripts/release-notes-common.sh" "$W/bad.md"); rc=$?
[ $rc -ne 0 ] && grep -q "missing .*koala_${V}_amd64.deb" <<<"$out"; check $? "a missing .deb is refused" "$out"
mv "$W/deb" "$LINUX/koala_${V}_amd64.deb"

out=$(bash "$ROOT/scripts/release-notes-common.sh" --version "$V" --mac-dir "$MAC" --linux-dir "$LINUX" \
  --mac-reference "ghcr.io/kunalkushwaha/koala-runtime:latest" --linux-reference "$LREF" --tap t/k --output "$W/bad.md" 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q "REGISTRY/REPOSITORY@sha256:DIGEST" <<<"$out"; check $? "a runtime reference by tag is refused" "$out"

out=$(notes "$ROOT/scripts/release-notes-common.sh" "$W/bad.md" --changes "$W/nowhere.md"); rc=$?
[ $rc -ne 0 ] && grep -q "no such changes file" <<<"$out"; check $? "a missing changes file is refused" "$out"

out=$(bash "$ROOT/scripts/release-notes-common.sh" --version "$V" 2>&1); rc=$?
[ $rc -eq 64 ] && grep -q "missing --mac-dir" <<<"$out"; check $? "a missing argument is named" "$out"

# The mutation: a copy of the tree's scripts and template, with the Linux
# section removed; the content check must fail on what it renders.
mkdir -p "$W/copy/scripts" "$W/copy/packaging"
cp "$ROOT/scripts/release-notes-common.sh" "$ROOT/scripts/release_payload.py" "$W/copy/scripts/"
cp -R "$ROOT/packaging/trust" "$ROOT/packaging/linux" "$W/copy/packaging/"
python3 - "$ROOT/packaging/release-notes-common.md.in" "$W/copy/packaging/release-notes-common.md.in" <<'PY'
import sys
text = open(sys.argv[1]).read()
start, end = text.index("\n## Linux\n"), text.index("\n## Licence\n")
open(sys.argv[2], "w").write(text[:start] + text[end:])
PY
notes "$W/copy/scripts/release-notes-common.sh" "$W/mutant.md" >/dev/null
detail=$(content "$W/mutant.md"); [ $? -ne 0 ]; check $? "mutation: without the Linux section the content check fails" "$detail"

echo "RESULT: $([ $failed = 0 ] && echo PASS || echo FAIL) ($passed/$((passed+failed)))"
[ $failed = 0 ]
