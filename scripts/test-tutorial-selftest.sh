#!/bin/sh
# D19A: check test-tutorial.py against its fixture: exactly the two marked commands fail,
# a skip is skipped, the rest pass. Needs a `koala` on PATH (it lists state, nothing else).
set -u
here=$(cd "$(dirname "$0")" && pwd)
out=$(python3 "$here/test-tutorial.py" "$here/fixtures/tutorial-selftest.md" --timeout 60 | grep -E '^(PASS|FAIL|SKIP|RESULT)')
expected='PASS echo hello
PASS cd /tmp && pwd
PASS printf '"'"'no newline'"'"'
PASS echo '"'"'id 3f9a1c2e-1111-4a4a-8b8b-0123456789ab at 2026-11-06 10:30:48'"'"'
PASS printf '"'"'a\nb\nc\nd\n'"'"'
PASS echo "size 614 MiB"
PASS printf '"'"'copying 1\rcopying 2\r\033[Kdone\n'"'"'
PASS [ -t 1 ] && echo '"'"'a terminal'"'"'
FAIL echo wrong   # must FAIL: output differs: output differs
PASS sh -c '"'"'echo nope >&2; exit 2'"'"'
PASS read v; echo "got ${#v} chars"
PASS save hello.json
PASS cat hello.json && rm hello.json
PASS printf '"'"'One? [y/N] '"'"'; read a; printf '"'"'Two? [y/N] '"'"'; read b; echo "got $a $b"
SKIP brew install something
FAIL false   # must FAIL: exit 1: exit 1
PASS the page leaves the VMs as it found them
PASS the page leaves the volumes as it found them
PASS the page leaves the policies as it found them
PASS the page removes no images
RESULT: FAIL (17 passed, 2 failed, 1 skipped)'
if [ "$out" = "$expected" ]; then
    echo "PASS test-tutorial.py: every line as expected"; echo "RESULT: PASS (1 passed, 0 failed)"; exit 0
fi
echo "FAIL test-tutorial.py: the lines differ"
tmp=$(mktemp -d); printf '%s\n' "$expected" > "$tmp/expected"; printf '%s\n' "$out" > "$tmp/got"
diff "$tmp/expected" "$tmp/got"; rm -rf "$tmp"
echo "RESULT: FAIL (0 passed, 1 failed)"; exit 1
