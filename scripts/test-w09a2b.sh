#!/bin/bash
# W09A2B: `koala cp` against the launchd-installed manager with a real lean
# guest: trees and single files both ways (hashes, types, modes, links),
# replacement, hostile guest sources, helper trust, Ctrl-C in both
# directions, a manager restart mid-copy, usage errors and a stopped VM.
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
F02="${KOALA_F02_ARTIFACTS:-$ROOT/.artifacts/f02/runtime}"
F08="${KOALA_F08_ARTIFACTS:-$ROOT/.artifacts/f08/runtime}"
TOOLS="${KOALA_GUEST_TOOLS:-$ROOT/.artifacts/guest-tools/62e2810e33b6}"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/w09a2b/evidence/$STAMP"
BUILD="${KOALA_W09A2B_BUILD:-$ROOT/.artifacts/w02c/build}"
RUN="/tmp/koala-w09a2b-${TOKEN:0:8}"
mkdir -p "$EVIDENCE/api" "$EVIDENCE/cli" "$EVIDENCE/probes" "$RUN"
chmod 700 "$EVIDENCE" "$RUN"
export CLANG_MODULE_CACHE_PATH="$ROOT/.artifacts/w09a2b/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.artifacts/w09a2b/swiftpm-module-cache"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
INSTALLED=""
REGISTRY_PID=""
cleanup() {
  if [[ -n "$INSTALLED" ]]; then launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; fi
  [[ -n "$REGISTRY_PID" ]] && kill "$REGISTRY_PID" >/dev/null 2>&1 || true
  pkill -f -- "--run-dir $RUN/rt/" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT INT TERM

for product in koala-manager koala koala-transfer koala-job-volume-success-fixture koala-image-extractor; do
  swift build --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" \
    -c release --product "$product" 2>&1 | tee -a "$EVIDENCE/release-build.txt"
done
REL="$BUILD/arm64-apple-macosx/release"
GOFLAGS=-mod=readonly GOCACHE="$ROOT/.artifacts/portable/go-cache" GOMODCACHE="$ROOT/.artifacts/portable/go-mod" \
  go -C "$ROOT/NetworkHelper" build -trimpath -ldflags '-s -w' -o "$RUN/koala-net" ./cmd/koala-net
MANAGER="$RUN/koala-manager"; KOALA="$RUN/koala"; FIXTURE="$RUN/fixture"
cp "$REL/koala-manager" "$MANAGER"; cp "$REL/koala" "$KOALA"; cp "$REL/koala-transfer" "$RUN/koala-transfer"; cp "$REL/koala-job-volume-success-fixture" "$FIXTURE"
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$MANAGER"
codesign --force --sign - --identifier dev.koala.job-volume-success-fixture \
  --entitlements "$ROOT/config/koala-worker.entitlements" "$FIXTURE"
# C06A: the provider requires the App Sandbox, which needs a bundle.
bash "$ROOT/scripts/koala-net-app.sh" "$RUN/koala-net" "$RUN/KoalaNet.app"
codesign -d --entitlements :- "$MANAGER" >"$EVIDENCE/manager-entitlements.plist" 2>/dev/null
APP="$RUN/KoalaImageExtractor.app"; mkdir -p "$APP/Contents/MacOS"
cp "$REL/koala-image-extractor" "$APP/Contents/MacOS/"
cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>koala-image-extractor</string>
<key>CFBundleIdentifier</key><string>dev.koala.image-extractor</string><key>CFBundleName</key>
<string>KoalaImageExtractor</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string></dict></plist>
PLIST
codesign --force --sign - --timestamp=none --identifier dev.koala.image-extractor \
  --entitlements "$ROOT/Configuration/koala-image-extractor.entitlements" "$APP"
python3 "$ROOT/scripts/runtime_packages.py" fetch "$ROOT/Experiments/F08/Guest/debs" >/dev/null  # locked packages (R01A)
docker build --platform linux/arm64 --provenance=false --target subreaper-builder \
  --tag koala-w09a2b-guest-builder "$ROOT/Experiments/F08/Guest" >"$EVIDENCE/guest-helper-build.txt" 2>&1
docker rm -f "koala-w09a2b-${TOKEN:0:8}" >/dev/null 2>&1 || true
docker create --name "koala-w09a2b-${TOKEN:0:8}" koala-w09a2b-guest-builder >/dev/null
docker cp "koala-w09a2b-${TOKEN:0:8}:/koala-exec-status" "$RUN/helper"
mkdir -p "$RUN/agents"; docker cp "koala-w09a2b-${TOKEN:0:8}:/koala-transfer" "$RUN/agents/koala-transfer"
shasum -a 256 "$RUN/koala-transfer" "$RUN/agents/koala-transfer" "$ROOT/Experiments/F08/Guest/koala-transfer.c" >"$EVIDENCE/transfer-helpers.txt"
docker rm -f "koala-w09a2b-${TOKEN:0:8}" >/dev/null
"$SCRIPT_DIR/prepare-f08.sh" >"$EVIDENCE/prepare-f08.txt" 2>&1

SOCK="$RUN/sock/manager.sock"
KOALA_FIXTURE_LEAN_SBIN="$RUN/agents/koala-transfer" "$FIXTURE" prepare-manager "$RUN/roots" "$F02" "$F08" "$TOOLS/busybox" "$RUN/helper" "$FIXTURE" \
  "$RUN/rt" "$RUN/manager.json" "$SOCK" "$APP/Contents/MacOS/koala-image-extractor"
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

# Local test registry (C04 fixture) pinned by leaf certificate.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$RUN/key.pem" -out "$RUN/cert.pem" \
  -subj '/CN=127.0.0.1' -addext 'subjectAltName=IP:127.0.0.1' >/dev/null 2>&1
CERT_SHA="$(openssl x509 -in "$RUN/cert.pem" -outform der | shasum -a 256 | awk '{print $1}')"
PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/oci_registry_fixture.py" --cert "$RUN/cert.pem" \
  --key "$RUN/key.pem" --busybox "$TOOLS/busybox" --ready "$RUN/registry.json" --audit "$EVIDENCE/registry-audit.jsonl" \
  >"$EVIDENCE/registry.stdout" 2>"$EVIDENCE/registry.stderr" &
REGISTRY_PID=$!
for _ in $(seq 100); do [[ -f "$RUN/registry.json" ]] && break; sleep 0.1; done
REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["registry"])' "$RUN/registry.json")"
python3 - "$RUN/manager.json" "$CERT_SHA" <<'PY'
import json, sys
path, pin = sys.argv[1], sys.argv[2]
config = json.load(open(path)); config["registryLeafSHA256"] = pin
json.dump(config, open(path, "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"

# The test installation (R02 owns real installation), with the helper.
python3 - "$RUN/manager.json" "$RUN/KoalaNet.app/Contents/MacOS/koala-net" <<'PY'
import json, sys
config = json.load(open(sys.argv[1]))
config["networkHelper"] = sys.argv[2]
json.dump(config, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
cp "$RUN/manager.json" "$EVIDENCE/manager.json"
python3 - "$PLIST" "$MANAGER" "$RUN/manager.json" "$EVIDENCE/launchd-manager.log" <<'PY'
import plistlib, sys
plist, manager, config, log = sys.argv[1:5]
with open(plist, "wb") as handle:
    plistlib.dump({"Label": "dev.koala.manager", "ProgramArguments": [manager, "--config", config],
                   "RunAtLoad": False, "KeepAlive": False, "AbandonProcessGroup": True,
                   "ProcessType": "Interactive", "StandardErrorPath": log}, handle)
PY
chmod 644 "$PLIST"
launchctl bootstrap "gui/$(id -u)" "$PLIST"
INSTALLED=1

cli() {
  local name="$1"; shift
  set +e
  "$KOALA" --socket "$SOCK" "$@" >"$EVIDENCE/cli/$name.out" 2>"$EVIDENCE/cli/$name.err"
  echo $? >"$EVIDENCE/cli/$name.exit"
  set -e
}
call() {
  local name="$1" method="$2" path="$3" body="${4:-}"
  local args=(-s -o "$EVIDENCE/api/$name.json" -w '%{http_code}' --unix-socket "$SOCK" -X "$method")
  if [[ -n "$body" ]]; then args+=(-H 'Content-Type: application/json' --data-binary "$body"); fi
  curl "${args[@]}" "http://koala$path" >"$EVIDENCE/api/$name.status" || echo 000 >"$EVIDENCE/api/$name.status"
}
jf() { python3 -c "import json,sys;print(json.load(open(sys.argv[1]))$2)" "$1"; }
quote() { python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$1"; }
wait_op() {
  for _ in $(seq 1200); do
    call "$1" GET "/v1/operations/$2"
    case "$(jf "$EVIDENCE/api/$1.json" '["state"]' 2>/dev/null)" in succeeded|failed|cancelled) return 0;; esac
    sleep 0.5
  done
}
wait_exec() {
  for _ in $(seq 1200); do
    call "$1" GET "/v1/executions/$2"
    case "$(jf "$EVIDENCE/api/$1.json" '["state"]' 2>/dev/null)" in completed|failed) return 0;; esac
    sleep 0.5
  done
}
exec_in() {  # NAME VM RUN SCRIPT
  call "$1" POST "/v1/vms/$2/executions" "{\"runId\":\"$3\",\"arguments\":[\"/bin/sh\",\"-c\",$(quote "$4")],\"timeoutSeconds\":300}"
}
manager_pid() { pgrep -f -- "$MANAGER --config" | head -1; }

helpers() { { pgrep -f -- "$RUN/KoalaNet.app/Contents/MacOS/koala-net --production" || true; } | sort -n | tr "\n" " "; }
vm_doc() {  # NAME NETWORK_JSON
  printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"%s","mode":"environment","profile":"lean","image":{"kind":"oci","reference":"%s/tools/busybox:v1","platform":"linux/arm64"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":1024},"network":%s}}' \
    "$1" "$REGISTRY" "$2" >"$RUN/$1.json"
}
state() { "$KOALA" --socket "$SOCK" inspect --json "$1" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["observedState"])' 2>/dev/null; }
wait_state() {  # VM STATE SECONDS
  for _ in $(seq $(( $3 * 2 ))); do [[ "$(state "$1")" == "$2" ]] && return 0; sleep 0.5; done; return 1
}
probe() {  # NAME VM SCRIPT: exit code and output into probes/
  local vm="$2" run
  run="$("$KOALA" --socket "$SOCK" inspect --json "$vm" | python3 -c 'import json,sys;print(json.load(sys.stdin)["currentRunId"])')"
  exec_in "probe-$1" "$(cat "$RUN/id-$vm")" "$run" "$3"
  local id; id="$(jf "$EVIDENCE/api/probe-$1.json" '["executionId"]' 2>/dev/null || true)"
  if [[ -z "$id" ]]; then echo "no-exec" >"$EVIDENCE/probes/$1.exit"; return; fi
  wait_exec "probe-$1-result" "$id"
  jf "$EVIDENCE/api/probe-$1-result.json" '.get("exitCode")' >"$EVIDENCE/probes/$1.exit" 2>/dev/null || echo none >"$EVIDENCE/probes/$1.exit"
  "$KOALA" --socket "$SOCK" logs "$(cat "$RUN/id-$vm")" --run "$run" --execution "$id" >"$EVIDENCE/probes/$1.out" 2>&1 || true
}

K() { "$KOALA" --socket "$SOCK" "$@"; }
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; K "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"; echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
# A guest-side listing: type, mode, size and sha256 or link target per path.
LIST='cd "$1" && find . | LC_ALL=C sort | while IFS= read -r p; do
  if [ -L "$p" ]; then echo "$p link $(readlink "$p")";
  elif [ -d "$p" ]; then echo "$p dir $(stat -c %a "$p")";
  else echo "$p file $(stat -c %a "$p") $(stat -c %s "$p") $(sha256sum "$p" | cut -d" " -f1)"; fi; done'
glist() { kcase "$1" -- exec web -- /bin/sh -c "$LIST" sh "$2"; }
# Runs cp in the background, sends SIGINT (or restarts the manager) after
# the first progress line, and records the exit.
interrupt_cp() {  # NAME ACTION -- ARGS...
  local name="$1" action="$2"; shift 3
  set +e
  "$KOALA" --socket "$SOCK" "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err" &
  local pid=$! fired=no
  for _ in $(seq 600); do
    if grep -q '^progress ' "$EVIDENCE/cases/$name.err" 2>/dev/null; then
      if [[ "$action" == int ]]; then kill -INT "$pid"; else launchctl kickstart -k "$JOB"; fi
      fired=yes; break
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  wait "$pid"; echo $? >"$EVIDENCE/cases/$name.exit"
  echo "$fired" >"$EVIDENCE/cases/$name.fired"
  set -e
}
mkdir -p "$EVIDENCE/cases" "$RUN/host"
H="$RUN/host"
python3 - "$H" <<'PY'
import os, sys
host = sys.argv[1]
root = os.path.join(host, "tree")
os.makedirs(os.path.join(root, "sub"))
open(os.path.join(root, "empty"), "wb").close()
with open(os.path.join(root, "bin.dat"), "wb") as f: f.write(bytes(range(256)) * 4)
with open(os.path.join(root, "big.bin"), "wb") as f: f.write(os.urandom(8 << 20))
with open(os.path.join(root, "sub", "üñí.txt"), "w") as f: f.write("unicode\n")
with open(os.path.join(root, "exec.sh"), "w") as f: f.write("#!/bin/sh\necho hi\n")
os.symlink("../empty", os.path.join(root, "sub", "link"))
os.chmod(os.path.join(root, "bin.dat"), 0o600); os.chmod(os.path.join(root, "exec.sh"), 0o755)
os.chmod(os.path.join(root, "sub"), 0o700)
for name, file, text in [("one", "a.txt", "first\n"), ("two", "a.txt", "second\n"), ("exists", "a.txt", "keep\n"),
                         ("keepdir", "k.txt", "original\n")]:
    os.makedirs(os.path.join(host, name))
    with open(os.path.join(host, name, file), "w") as f: f.write(text)
os.makedirs(os.path.join(host, "big"))
with open(os.path.join(host, "big", "huge.bin"), "wb") as f: f.truncate(1536 << 20)
PY
cli start system start --timeout 120
kcase volume-create -- volume create scratch --size 4GiB --wait --timeout 120
kcase create -- create web --image "$REGISTRY/tools/busybox:v1" --mode environment --cpus 2 --memory 1024 --disk 1024 \
  --volume scratch:/data --wait --timeout 120
K inspect --json web | python3 -c 'import json,sys;print(json.load(sys.stdin)["id"])' >"$RUN/id-web"

# AC4: usage errors never reach the manager; a stopped VM is refused.
for c in "two-hosts:cp $H/one $H/x" "two-vms:cp web:/a web:/b" "relative-guest:cp $H/one web:tmp/x" \
         "trailing-slash:cp $H/one web:/tmp/" "one-arg:cp $H/one"; do
  name="${c%%:*}"; set +e
  "$KOALA" --socket "$RUN/no-such.sock" ${c#*:} </dev/null >"$EVIDENCE/cases/usage-$name.out" 2>"$EVIDENCE/cases/usage-$name.err"
  echo $? >"$EVIDENCE/cases/usage-$name.exit"; set -e
done
kcase stopped -- cp "$H/one" web:/tmp/one
kcase start -- start web --wait --timeout 300
kcase guest-tmp -- exec web -- /bin/sh -c 'mkdir -p /tmp'

# AC1: a tree both ways, and a one-file directory.
kcase tree-to -- cp --json "$H/tree" web:/tmp/t
glist guest-tree /tmp/t
kcase tree-from -- cp --json web:/tmp/t "$H/back"
kcase one-to -- cp "$H/one" web:/tmp/one
kcase guest-one -- exec web -- /bin/sh -c 'cat /tmp/one/a.txt'
# W04C: single files both ways, with their mode, and a single-file replace.
chmod 0640 "$H/one/a.txt"
kcase single-file -- cp "$H/one/a.txt" web:/tmp/a.txt
kcase guest-single -- exec web -- /bin/sh -c 'stat -c %a /tmp/a.txt; cat /tmp/a.txt'
kcase single-exists -- cp "$H/two/a.txt" web:/tmp/a.txt
kcase single-replace -- cp --replace "$H/two/a.txt" web:/tmp/a.txt
kcase guest-single-replaced -- exec web -- /bin/sh -c 'cat /tmp/a.txt'
kcase single-from -- cp web:/tmp/t/bin.dat "$H/bin-back.dat"
python3 -c 'import os,sys,hashlib;p=sys.argv[1];print(oct(os.stat(p).st_mode&0o777)[2:],hashlib.sha256(open(p,"rb").read()).hexdigest())' "$H/bin-back.dat" >"$EVIDENCE/cases/single-from.host" 2>&1 || true
kcase missing-parent -- cp "$H/one" web:/nope/one

# AC2: existing destinations, replacement, hostile guest sources, the helper.
kcase exists-to -- cp "$H/two" web:/tmp/one
kcase guest-one-kept -- exec web -- /bin/sh -c 'cat /tmp/one/a.txt'
kcase replace-to -- cp --replace "$H/two" web:/tmp/one
kcase guest-one-replaced -- exec web -- /bin/sh -c 'cat /tmp/one/a.txt'
kcase exists-from -- cp web:/tmp/one "$H/exists"
ls -a "$H/exists" >"$EVIDENCE/cases/exists-from.ls"; cat "$H/exists/a.txt" >"$EVIDENCE/cases/exists-from.host"
kcase replace-from -- cp --replace web:/tmp/one "$H/exists"
ls -a "$H/exists" >"$EVIDENCE/cases/replace-from.ls"; cat "$H/exists/a.txt" >"$EVIDENCE/cases/replace-from.host" || true
# A guest tree whose link leaves the copied root is refused (W04A2A).
kcase escaping-link -- cp web:/tmp/t/sub "$H/sub-only"
kcase hostile-make -- exec web -- /bin/sh -c 'mkdir -p /tmp/h1 /tmp/h2 /tmp/h3 && echo a >/tmp/h1/a && ln /tmp/h1/a /tmp/h1/b && mkfifo /tmp/h2/fifo && ln -s /etc/passwd /tmp/h3/out'
for h in h1 h2 h3; do kcase "hostile-$h" -- cp "web:/tmp/$h" "$H/$h"; done
kcase hostile-fifo-root -- cp web:/tmp/h2/fifo "$H/fifo"
mkdir -p "$RUN/badhelper"; cp "$RUN/koala-transfer" "$RUN/badhelper/koala-transfer"; chmod 775 "$RUN/badhelper/koala-transfer"
kcase helper-untrusted -- cp --transfer-helper "$RUN/badhelper/koala-transfer" "$H/one" web:/tmp/never
kcase helper-missing -- cp --transfer-helper "$RUN/none/koala-transfer" "$H/one" web:/tmp/never
kcase guest-never -- exec web -- /bin/sh -c 'ls -a /tmp; test ! -e /tmp/never'

# AC3: Ctrl-C both ways (preexisting destinations untouched), then a
# manager restart during a host -> guest copy.
kcase guest-keep -- exec web -- /bin/sh -c 'mkdir -p /data/keep /data/gdir && echo original >/data/keep/k.txt && dd if=/dev/zero of=/data/gdir/gbig bs=1M count=1024 2>/dev/null && sync'
interrupt_cp int-to int -- cp --replace "$H/big" web:/data/keep
sleep 3
kcase int-to-guest -- exec web -- /bin/sh -c 'cat /data/keep/k.txt; ls -a /data'
interrupt_cp int-from int -- cp --replace web:/data/gdir "$H/keepdir"
sleep 1
cat "$H/keepdir/k.txt" >"$EVIDENCE/cases/int-from.host"; ls -a "$H" >"$EVIDENCE/cases/int-from.ls"
interrupt_cp restart-to restart -- cp "$H/big" web:/data/huge
for _ in $(seq 120); do K system info >/dev/null 2>&1 && break; sleep 0.5; done
wait_state web Running 120 || true
sleep 3
# After the restart the VM may be Degraded (its network session was lost);
# the API still runs executions on it.
K inspect --json web >"$EVIDENCE/cases/restart-inspect.out" 2>&1 || true
probe restart-guest web 'ls -a /data'
for t in int-to int-from restart-to; do
  id="$(sed -n 's/^transfer //p' "$EVIDENCE/cases/$t.err" | head -1)"
  [[ -n "$id" ]] && call "$t-record" GET "/v1/file-transfers/$id"
done
{ pgrep -fl -- "$RUN/koala-transfer" || true; } >"$EVIDENCE/helpers-final.txt"
find "$RUN/host" -name '.koala-transfer-*' >"$EVIDENCE/host-staging.txt"

python3 - "$H" "$EVIDENCE/cases" <<'PY'
import hashlib, os, stat, sys
host, cases = sys.argv[1:3]
def listing(root):
    lines = []
    for dirpath, dirnames, filenames in os.walk(root):
        for name in sorted(dirnames + filenames):
            path = os.path.join(dirpath, name)
            rel = "./" + os.path.relpath(path, root)
            st = os.lstat(path)
            if stat.S_ISLNK(st.st_mode): lines.append(f"{rel} link {os.readlink(path)}")
            elif stat.S_ISDIR(st.st_mode): lines.append(f"{rel} dir {oct(st.st_mode & 0o777)[2:]}")
            else:
                digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
                lines.append(f"{rel} file {oct(st.st_mode & 0o777)[2:]} {st.st_size} {digest}")
    mode = oct(os.lstat(root).st_mode & 0o777)[2:]
    return "\n".join(sorted([f". dir {mode}"] + lines, key=lambda l: l.split(" ")[0].encode())) + "\n"
for name in ["tree", "back"]:
    open(os.path.join(cases, f"host-{name}.list"), "w").write(listing(os.path.join(host, name)) if os.path.exists(os.path.join(host, name)) else "")
open(os.path.join(cases, "hostile-host.ls"), "w").write("\n".join(sorted(os.listdir(host))) + "\n")
PY

kcase stop -- stop web --wait --timeout 300
kcase rm-web -- rm web --wait --timeout 120
kcase volume-rm -- volume rm scratch --wait --timeout 120
cli stop-final system stop --stop-vms --timeout 300
launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"; INSTALLED=""
pgrep -f -- "--run-dir $RUN/rt/" >"$EVIDENCE/workers-final.txt" || true
python3 "$SCRIPT_DIR/validate_w09a2b.py" "$EVIDENCE" | tee "$EVIDENCE/validator.stdout"
[[ -n "${KOALA_W09A2B_FAST:-}" ]] && { printf '%s\n' "$EVIDENCE"; exit 0; }
swift test --disable-sandbox --disable-automatic-resolution --scratch-path "$BUILD" 2>&1 | tee "$EVIDENCE/full-swift-test.txt" | tail -3
sw_vers >"$EVIDENCE/sw-vers.txt"
printf '%s\n' "$EVIDENCE"
