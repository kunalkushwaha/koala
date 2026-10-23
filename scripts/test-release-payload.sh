#!/bin/bash
# L09C: release_payload.py's new and changed commands, on fixtures, in the
# pinned Swift image (for clang): install-json with one trust file (the
# Mac's call) and with two; conflicting trust files; the Linux
# self-contained check on ELF files built here (a listed library, an
# unlisted one, $ORIGIN, another search path, a resource bundle name, a
# static file); check-pin; check-version. One PASS or FAIL line per check
# and a RESULT line.
#   test-release-payload.sh
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
docker run --rm -v "$ROOT":/src:ro "$IMAGE" bash -c '
  apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq python3 >/dev/null 2>&1
  passed=0; failed=0
  check() { if [ "$1" = 0 ]; then echo "PASS $2"; passed=$((passed+1)); else echo "FAIL $2${3:+ -- $3}"; failed=$((failed+1)); fi; }
  P="python3 /src/scripts/release_payload.py"; W=$(mktemp -d); cd $W
  REF="127.0.0.1:5000/koala/runtime@sha256:$(printf a%.0s $(seq 64))"
  mkdir -p one/bin && echo hi >one/bin/koala
  $P install-json one 1.0.0 "$REF" /src/packaging/trust/koala-release-1.json
  python3 -c "import json,sys;d=json.load(open(\"one/share/koala/install.json\"));sys.exit(0 if d[\"trust\"]==json.load(open(\"/src/packaging/trust/koala-release-1.json\")) and list(d[\"files\"])==[\"bin/koala\"] else 1)"
  check $? "install-json with one trust file (the Mac call) trusts that file"
  mkdir -p two/bin && echo hi >two/bin/koala
  $P install-json two 1.0.0 "$REF" /src/packaging/trust/koala-release-1.json /src/packaging/trust/koala-release-2.json
  python3 -c "import json,sys;d=json.load(open(\"two/share/koala/install.json\"));sys.exit(0 if len(d[\"trust\"])==2 else 1)"
  check $? "install-json with both trust files trusts both keys"
  python3 -c "import json;k=json.load(open(\"/src/packaging/trust/koala-release-1.json\"));print(json.dumps({next(iter(k)):\"AAAA\"}))" >clash.json
  mkdir -p three/bin && echo hi >three/bin/koala
  out=$($P install-json three 1.0.0 "$REF" /src/packaging/trust/koala-release-1.json clash.json 2>&1)
  [ $? -ne 0 ] && grep -q "disagree" <<<"$out"; check $? "trust files naming one key ID twice are refused" "$out"
  out=$($P check-version 1.0.0 "registry/koala/runtime:latest" 2>&1)
  [ $? -ne 0 ] && grep -q "REGISTRY/REPOSITORY@sha256:DIGEST" <<<"$out"; check $? "a reference by tag is refused" "$out"
  out=$($P check-version "../1" "$REF" 2>&1); [ $? -ne 0 ]; check $? "a version with a slash is refused" "$out"

  printf "int main(void){return 0;}\n" >m.c
  printf "int f(void){return 1;}\n" >f.c && clang -shared -fPIC -o libf.so f.c
  printf "int f(void); int main(void){return f();}\n" >u.c
  printf "const char *n = \"koala_KoalaCore.resources\"; int main(void){return n[0];}\n" >r.c
  echo "{\"libc.so.6\": \"libc6\"}" >libs.json
  run() { rm -rf p && mkdir -p p/bin && cp "$1" p/bin/x && $P self-contained p libs.json 2>&1; }
  clang -o plain m.c; out=$(run plain); [ $? -eq 0 ] && grep -q "1 ELF files need only listed system libraries (libc6)" <<<"$out"
  check $? "an ELF file needing only listed libraries passes" "$out"
  clang -o origin m.c -Wl,-rpath,\$ORIGIN; out=$(run origin); check $? "a \$ORIGIN search path passes" "$out"
  clang -o unlisted u.c -L. -lf; out=$(run unlisted); [ $? -ne 0 ] && grep -q "needs libf.so, which the release does not list" <<<"$out"
  check $? "an unlisted library is refused" "$out"
  clang -o rpath m.c -Wl,-rpath,/build/release; out=$(run rpath); [ $? -ne 0 ] && grep -q "library search path /build/release" <<<"$out"
  check $? "a build-directory search path is refused" "$out"
  clang -o bundle r.c; out=$(run bundle); [ $? -ne 0 ] && grep -q "names koala_KoalaCore.resources" <<<"$out"
  check $? "a SwiftPM resource bundle name is refused" "$out"
  clang -static -o static m.c 2>/dev/null || gcc -static -o static m.c; out=$(run static); check $? "a static ELF file passes" "$out"
  # A dynamic file with its section headers removed (e_shnum 0): refused, not passed as static.
  cp plain noshdr && python3 -c "import sys;d=bytearray(open(sys.argv[1],\"rb\").read());d[0x3C:0x3E]=b\"\\0\\0\";open(sys.argv[1],\"wb\").write(d)" noshdr
  out=$(run noshdr); [ $? -ne 0 ] && grep -q "dynamic segment but no dynamic section" <<<"$out"
  check $? "a dynamic file without section headers is refused" "$out"
  rm -rf p && mkdir -p p/bin && echo "#!/bin/sh" >p/bin/script && out=$($P self-contained p libs.json 2>&1)
  grep -q "^0 ELF files" <<<"$out"; check $? "a script is not an ELF file" "$out"

  echo hi >tool; python3 -c "import hashlib,json;print(json.dumps({\"t\":{\"sha256\":hashlib.sha256(b\"hi\\n\").hexdigest(),\"version\":\"v1\"}}))" >pins.json
  out=$($P check-pin pins.json t tool 2>&1); check $? "check-pin accepts the pinned bytes" "$out"
  echo ho >tool; out=$($P check-pin pins.json t tool 2>&1); [ $? -ne 0 ] && grep -q "pins" <<<"$out"
  check $? "check-pin refuses other bytes" "$out"
  out=$($P key-lines /src/packaging/trust/koala-release-1.json /src/packaging/trust/koala-release-2.json)
  [ "$(grep -c "public key sha256" <<<"$out")" = 2 ]; check $? "key-lines prints one line per key" "$out"
  echo "RESULT $passed passed, $failed failed"; [ $failed -eq 0 ]'
