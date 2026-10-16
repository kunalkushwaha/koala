#!/bin/bash
# W15: templates hosted in the tap, fetched on request. Packages a release
# archive whose trust is a throwaway key (in a temporary keychain; never the
# release key), builds and signs template trees with templates-index.py and
# koala-runtime sign (a good one, and tampered ones), and runs the archive's
# koala `template update` against them over file:// and a loopback http
# server. koala runs with a temporary home (CFFIXED_USER_HOME), so the
# user's own ~/Library/Application Support/Koala is never touched. No
# manager, VM or network beyond 127.0.0.1 is used. Publishes nothing.
#   KOALA_W15_BUILD  the SwiftPM scratch path (default: package-release.sh's)
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-${TOKEN:0:8}"
EVIDENCE="$ROOT/.artifacts/w15/evidence/$STAMP"
CASES="$EVIDENCE/cases"
BUILD="${KOALA_W15_BUILD:-$ROOT/.artifacts/release/build}"
RUN="/tmp/koala-w15-${TOKEN:0:8}"
VERSION="0.0.0-w15test"
FAKE_HOME="$RUN/home"
CACHE="$FAKE_HOME/Library/Application Support/Koala/templates"
USER_CACHE="$HOME/Library/Application Support/Koala/templates"
KEYCHAIN="$RUN/w15-test.keychain-db"
SERVER_PIDS=()
mkdir -p "$CASES" "$RUN/trees" "$FAKE_HOME"
chmod 700 "$EVIDENCE" "$RUN"

listing() {  # DIR: every path's mode, and every file's sha256; or "absent"
  if [[ -e "$1" ]]; then
    (cd "$1" && find . -print0 | sort -z | xargs -0 stat -f '%Sp %N' && find . -type f -print0 | sort -z | xargs -0 shasum -a 256)
  else
    echo absent
  fi
}
listing "$USER_CACHE" >"$EVIDENCE/user-cache-before.txt"

cleanup() {
  for pid in "${SERVER_PIDS[@]:-}"; do [[ -n "$pid" ]] && kill "$pid" >/dev/null 2>&1 || true; done
  security delete-keychain "$KEYCHAIN" >/dev/null 2>&1 || true
  {
    echo "keychain file: $([[ -e "$KEYCHAIN" ]] && echo present || echo absent)"
    echo "in the search list: $(security list-keychains -d user | grep -c "$KEYCHAIN" || true)"
  } >"$EVIDENCE/keychain-cleanup.txt"
  listing "$USER_CACHE" >"$EVIDENCE/user-cache-after.txt"
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

# 1. The tool, a throwaway key that the archive trusts, and one it doesn't.
swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
  -c release --product koala-runtime 2>&1 | tail -1
TOOL="$RUN/koala-runtime"; cp "$BUILD/arm64-apple-macosx/release/koala-runtime" "$TOOL"
codesign --force --sign - --identifier dev.koala.runtime-tool "$TOOL"
security create-keychain -p "$TOKEN" "$KEYCHAIN" && security unlock-keychain -p "$TOKEN" "$KEYCHAIN"
"$TOOL" key create --key-id w15-test --keychain "$KEYCHAIN" >"$RUN/trust.json"
"$TOOL" key create --key-id w15-other --keychain "$KEYCHAIN" >"$EVIDENCE/other-key.json"
cp "$RUN/trust.json" "$EVIDENCE/trust.json"

# 2. A release archive with that trust. Its runtime reference is never used.
bash "$SCRIPT_DIR/package-release.sh" --version "$VERSION" \
  --runtime-reference "127.0.0.1:5000/koala/runtime@sha256:$(printf '0%.0s' {1..64})" --trust "$RUN/trust.json" \
  --release-repo example/koala-releases --tap example/koala --output "$RUN/package" --build "$BUILD" \
  >"$CASES/package.out" 2>"$CASES/package.err"
mkdir "$RUN/archive"
tar -xzf "$RUN/package/koala-$VERSION-darwin-arm64.tar.gz" -C "$RUN/archive"
KOALA="$RUN/archive/koala-$VERSION/bin/koala"
DEV="$BUILD/arm64-apple-macosx/release/koala"   # the same build, not in a release layout
cp "$RUN/archive/koala-$VERSION/share/koala/install.json" "$EVIDENCE/install.json"

# 3. The templates of this checkout with hermes and openai raised to v2, and
# a VM template in a format this koala can't read.
python3 - "$ROOT" "$RUN/repo2" <<'EOF'
import json, shutil, sys
from pathlib import Path
root, out = Path(sys.argv[1]), Path(sys.argv[2])
for pattern in ("examples/*/template.json", "Configuration/broker-templates/*.json"):
    for path in root.glob(pattern):
        target = out / path.relative_to(root)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target)
for path in (out / "examples/hermes/template.json", out / "Configuration/broker-templates/openai.json"):
    document = json.loads(path.read_text())
    document["version"] = 2
    document["description"] += " (W15 test v2)"
    path.write_text(json.dumps(document, indent=1) + "\n")
future = json.loads((out / "examples/hermes/template.json").read_text())
future.update(name="future", format=2, version=1)
(out / "examples/future").mkdir()
(out / "examples/future/template.json").write_text(json.dumps(future) + "\n")
EOF

build() {  # NAME SERIAL
  python3 "$SCRIPT_DIR/templates-index.py" "$RUN/trees/$1" --serial "$2" --repo "$RUN/repo2" >"$CASES/tree-$1.out"
}
sign() {  # NAME KEY
  "$TOOL" sign --key-id "$2" --keychain "$KEYCHAIN" --input "$RUN/trees/$1/templates/index.json" \
    --output "$RUN/trees/$1/templates/index.json.sig" >"$CASES/sign-$1.out"
}
build good 5; sign good w15-test
cp -R "$RUN/trees/good/templates" "$EVIDENCE/good-tree"
build http 6; sign http w15-test
build other-key 7; sign other-key w15-other
build older 4; sign older w15-test
build changed-file 7; sign changed-file w15-test
printf ' ' >>"$RUN/trees/changed-file/templates/vm/hermes.json"
build changed-index 7; sign changed-index w15-test
sed -i '' 's/"serial":7,/"serial":8,/' "$RUN/trees/changed-index/templates/index.json"
build missing-file 7; sign missing-file w15-test
rm "$RUN/trees/missing-file/templates/policy/slack.json"
build oversized 7
python3 -c 'import sys; open(sys.argv[1], "a").write(" " * 300000)' "$RUN/trees/oversized/templates/index.json"
sign oversized w15-test
build wrong-version 7
python3 - "$RUN/trees/wrong-version/templates/index.json" <<'EOF'
import json, sys
index = json.load(open(sys.argv[1]))
for entry in index["templates"]:
    if entry["name"] == "hermes":
        entry["version"] = 3
open(sys.argv[1], "w").write(json.dumps(index, sort_keys=True, separators=(",", ":")))
EOF
sign wrong-version w15-test

serve() {  # NAME DIRECTORY MODE: a loopback http server; sets PORT
  python3 - "$2" "$RUN/$1.port" "$3" "$EVIDENCE/$1-requests.log" <<'EOF' &
import functools, http.server, sys, time
directory, port_file, mode, log = sys.argv[1:]
class Handler(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        with open(log, "a") as out:
            out.write(f"{self.path} cookie={self.headers.get('Cookie')} authorization={self.headers.get('Authorization')}\n")
        if mode == "stall":
            time.sleep(120)
            return
        if mode == "redirect":
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{self.server.server_port}/followed{self.path}")
            self.end_headers()
            return
        super().do_GET()
    def log_message(self, *arguments):
        pass
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Handler, directory=directory))
open(port_file, "w").write(str(server.server_port))
server.serve_forever()
EOF
  SERVER_PIDS+=($!)
  for _ in $(seq 50); do [[ -s "$RUN/$1.port" ]] && break; sleep 0.1; done
  PORT="$(cat "$RUN/$1.port")"
}

k() {  # CASE KOALA ARGS...: koala with the temporary home; its output, exit and the cache afterwards
  local name="$1" binary="$2"; shift 2
  set +e
  CFFIXED_USER_HOME="$FAKE_HOME" "$binary" "$@" >"$CASES/$name.out" 2>"$CASES/$name.err" </dev/null
  echo $? >"$CASES/$name.exit"
  set -e
  listing "$CACHE" >"$CASES/$name.cache"
  ls -a "$FAKE_HOME/Library/Application Support/Koala" >"$CASES/$name.parent" 2>/dev/null || echo absent >"$CASES/$name.parent"
}
src() { echo "file://$RUN/trees/$1/"; }

# 4. Before anything is downloaded, and the refusals that come first.
k before-list "$KOALA" template list
k dev-build "$DEV" template update --source "$(src good)"
k http-remote "$KOALA" template update --source http://example.com/koala/
k bad-scheme "$KOALA" template update --source ftp://127.0.0.1/koala/
k other-key-first "$KOALA" template update --source "$(src other-key)"

# 5. A signed tree is kept, and its newer templates are used.
k good "$KOALA" template update --source "$(src good)"
k good-again-json "$KOALA" template update --source "$(src good)" --json
k list "$KOALA" template list
k list-json "$KOALA" template list --json
k inspect "$KOALA" template inspect hermes
k policy-templates "$KOALA" policy templates
k policy-templates-json "$KOALA" policy templates --json
k policy-print "$KOALA" policy create w15-openai --template openai --model gpt-4.1-mini --print

# 6. Each of these is refused, and the cache stays as it was.
for tree in other-key older changed-file changed-index missing-file oversized wrong-version; do
  k "$tree" "$KOALA" template update --source "$(src "$tree")"
done
serve redirect "$RUN/trees/http" redirect
k redirect "$KOALA" template update --source "http://127.0.0.1:$PORT/"

# 7. Over loopback http.
serve http "$RUN/trees/http" serve
k http "$KOALA" template update --source "http://127.0.0.1:$PORT/"

# 8. Ctrl-C while a server doesn't answer: koala stops at once, and keeps nothing.
serve stall "$RUN/trees/good" stall
started="$(date +%s)"
set +e
CFFIXED_USER_HOME="$FAKE_HOME" "$KOALA" template update --source "http://127.0.0.1:$PORT/" \
  >"$CASES/interrupt.out" 2>"$CASES/interrupt.err" </dev/null &
pid=$!
sleep 2
kill -INT "$pid"
wait "$pid"; echo $? >"$CASES/interrupt.exit"
set -e
echo $(( $(date +%s) - started )) >"$CASES/interrupt.seconds"
listing "$CACHE" >"$CASES/interrupt.cache"
ls -a "$FAKE_HOME/Library/Application Support/Koala" >"$CASES/interrupt.parent"

# 9. A cache changed on disk is ignored, with a warning; an update repairs it.
printf ' ' >>"$CACHE/vm/hermes.json"
k tampered-list "$KOALA" template list
k tampered-policy-templates "$KOALA" policy templates
k repair "$KOALA" template update --source "$(src http)"
k repaired-list "$KOALA" template list

# 10. Clean up first: the validator checks the keychain and the user's cache afterwards.
cleanup; trap - EXIT INT TERM
echo "evidence: $EVIDENCE"
python3 "$SCRIPT_DIR/validate_w15.py" "$EVIDENCE" | tee "$EVIDENCE/validator.txt"
exit "${PIPESTATUS[0]}"
