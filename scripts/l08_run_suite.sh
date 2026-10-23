#!/bin/bash
# L08A: runs a macOS suite's body unchanged on Linux, in the whole-manager
# harness (linux_system_harness.sh). The body is read from the suite's own
# script at run time: from its first helper definition (SUITES below) to the
# end; the setup before it (launchd, codesign, .app bundles, arm64-apple-macosx
# paths, the fixture-prepared manager) is replaced by the installed,
# systemd-managed manager. Recorded translations:
#   - the body sees the same variables: KOALA (the CLI), SOCK, MANAGER (the
#     installed koala-manager, as the service runs it), REGISTRY, EVIDENCE,
#     RUN, TOKEN, STAMP, SCRIPT_DIR, ROOT, JOB; the manager's runtimeRoot is
#     $RUN/rt, its stateRoot, storageRoot, artifactRoot and scratchRoot $RUN/roots/state, storage, artifacts and scratch
#     (the install's, moved),
#     and its network helper is koala-net at
#     $RUN/KoalaNet.app/Contents/MacOS/koala-net, where the fixture put them,
#     so that the body's own pgrep patterns find the real processes;
#   - scripts/l08-shims first on PATH: launchctl (systemctl --user), BSD stat
#     -f, shasum, sw_vers, security (Koala's Keychain items: the encrypted
#     secret files), sysctl (memory pressure from PSI), pgrep (a worker and
#     its koala-confine supervisor answer as the one worker, L08C2);
#   - a VM image's "platform": "linux/arm64" (any spacing) is linux/amd64, the
#     host's own architecture;
#   - the host's koala-transfer is at $RUN/koala-transfer, where the setup
#     staged it;
#   - `--catalog fixture-full` or a spec's `"reference": "fixture-full"` (the
#     fixture's full catalog) is the signed release's full catalog,
#     `ubuntu-24.04`;
#   - the registry's audit log starts empty, as a suite's own fixture did;
#   - (L08C1) a cleanup that does nothing (the container is the cleanup),
#     $RUN/manager.json linking to the installed config, the guest probes
#     (scripts/fixtures/koala-*.c) built static for the host in ~/fixtures,
#     and shims for ipconfig getifaddr and dscacheutil.
# A suite whose setup did more (fixture servers, keychains) has a prelude,
# scripts/l08-preludes/SUITE.sh, sourced before its body: what it defines is
# that suite's recorded translation. The fixtures built on Linux are in
# ~/fixtures. The body's own validator decides; this prints its output and
# its exit.
#
#   l08_run_suite.sh SUITE [PROFILE]   (w09a1, …; PROFILE lean|full for the
#                                      suites that take one, as their argument)
set -uo pipefail
SUITE="${1:?usage: l08_run_suite.sh SUITE [PROFILE]}"
PROFILE="${2:-}"
SUBST=""  # per suite: OLD=NEW replacements in the body, each recorded here
# L08C5: per suite, a block inside the body (from the line matching
# BLOCK_FROM to the next line matching BLOCK_TO) replaced by
# scripts/l08-preludes/SUITE.block.sh: a macOS setup that the suite runs
# between its helpers and its cases.
BLOCK_FROM=""; BLOCK_TO=""
# L08E1: a suite may run another suite's script (S04A2*'s are wrappers of
# S04A1's with their manifest), share a prelude, and call helpers of its
# script (HELPERS: NAME, or NAME<TAB>OLD<TAB>NEW lines) as translated copies:
# the platform and catalog translations below, then each pair, and those in
# scripts/l08-helpers/PRELUDE_NAME.json ({file, why, old, new}; multi-line);
# the body calls the copy (~/helpers/NAME) where it called "$SCRIPT_DIR/NAME".
SCRIPT_NAME="test-$SUITE.sh"; PRELUDE_NAME="$SUITE"; HELPERS=""; FAULT_BUILD=""
case "$SUITE" in
  w09a1) FROM='^cli\(\) \{'; FAST=KOALA_W09A1_FAST ;;
  w09a2a) FROM='^cli\(\) \{'; FAST=KOALA_W09A2A_FAST ;;
  w09a2b) FROM='^cli\(\) \{'; FAST=KOALA_W09A2B_FAST ;;
  w09b1) FROM='^cli\(\) \{'; FAST=KOALA_W09B1_FAST ;;
  w09b2) FROM='^cli\(\) \{'; FAST=KOALA_W09B2_FAST ;;
  # W09A3: on the Mac a fixture stored the pulled blobs; the real manager
  # extracts them, and C03's synthetic private/demo layer is not a tar. The
  # fixture's real image behind the same login is private/busybox.
  w09a3) FROM='^kcase\(\) \{'; FAST=KOALA_W09A3_FAST; SUBST='private/demo:v1=private/busybox:v1' ;;
  w09b4) FROM='^cli\(\) \{'; FAST=KOALA_W09B4_FAST ;;
  w09b3) FROM='^cli\(\) \{'; FAST=KOALA_W09B3_FAST ;;
  s01b2a) FROM='^cli\(\) \{'; FAST=KOALA_S01B2A_FAST ;;
  s02b3) FROM='^cli\(\) \{'; FAST=KOALA_S02B3_FAST ;;
  s02b4) FROM='^cli\(\) \{'; FAST=KOALA_S02B4_FAST ;;
  s01g) FROM='^K\(\) \{'; FAST=KOALA_S01G_FAST ;;
  # S01B2B, S01C2: on the Mac a fixture put the probes in the lean control
  # root; here the registry's tools/probes image carries them (L08C2).
  s01b2b) FROM='^cli\(\) \{'; FAST=KOALA_S01B2B_FAST
    SUBST='tools/busybox:v1=tools/probes:v1,/run/koala-control/usr/local/bin/koala-=/usr/local/bin/koala-' ;;
  s01c2) FROM='^cli\(\) \{'; FAST=KOALA_S01C2_FAST
    SUBST='tools/busybox:v1=tools/probes:v1,/run/koala-control/usr/local/bin/koala-=/usr/local/bin/koala-' ;;
  # B01A2B: its App Sandbox probe (sandbox_check through ctypes) becomes the
  # Linux sandbox's: the broker under koala-confine's seccomp filter (L08D1).
  b01a2b) FROM='^K\(\) \{'; FAST=KOALA_B01A2B_FAST
    BLOCK_FROM='^python3 -c .import ctypes,sys; l=ctypes.CDLL'; BLOCK_TO='^  >"\$EVIDENCE/broker/sandbox-check.txt"' ;;
  b01a2c) FROM='^K\(\) \{'; FAST=KOALA_B01A2C_FAST ;;
  b01b2) FROM='^K\(\) \{'; FAST=KOALA_B01B2_FAST ;;
  # B01A3: the profile is its mode, guide or template (L08D2).
  # Its 37-layer, 4.5 GB Hermes image needs the release extractor: the debug
  # build's passes outlast the 600 s preparation limit (L08D2).
  b01a3) FROM='^K\(\) \{'; FAST=KOALA_B01A3_FAST; EXTRACTOR=release
    [ "$PROFILE" = guide ] || [ "$PROFILE" = template ] || { echo "usage: l08_run_suite.sh b01a3 guide|template" >&2; exit 2; } ;;
  b01c1) FROM='^K\(\) \{'; FAST=KOALA_B01C1_FAST ;;
  # S03B: the example broker and its fixture, ported in L08D4 (L08D5).
  s03b) FROM='^K\(\) \{'; FAST=KOALA_S03B_FAST ;;
  # S02B1, S02B2: each installs Koala its own macOS way per profile inside
  # its body; the block becomes its Linux equivalent (L08C5).
  s02b1|s02b2) FROM='^cli\(\) \{'; FAST=KOALA_$(echo "$SUITE" | tr a-z A-Z)_FAST
    BLOCK_FROM='^# ---- Profile-specific setup'; BLOCK_TO='^fi$'
    [ "$PROFILE" = lean ] || [ "$PROFILE" = full ] || { echo "usage: l08_run_suite.sh $SUITE lean|full" >&2; exit 2; } ;;
  # L08E1: S04's crash campaign, each manifest through S04A1's script with a
  # fault-built manager; its driver as a translated copy (the hypervisor
  # process is cloud-hypervisor, where macOS's is Virtualization's).
  s04a1|s04a2a|s04a2b1|s04a2b2|s04a2b3a|s04a2b3b)
    FROM='^python3 "\$SCRIPT_DIR/s04a1_driver.py"'; FAST=KOALA_S04_FAST
    SCRIPT_NAME=test-s04a1.sh; PRELUDE_NAME=s04a; FAULT_BUILD=1; HELPERS=s04a1_driver.py ;;
  *) echo "unknown suite: $SUITE" >&2; exit 2 ;;
esac
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init "l08-$SUITE${PROFILE:+-$PROFILE}"
SCRIPT="$ROOT/scripts/$SCRIPT_NAME"
[ -f "$SCRIPT" ] || { echo "FAIL no $SCRIPT"; exit 1; }
HELPERS="$HELPERS" HELPER_PAIRS="$ROOT/scripts/l08-helpers/$PRELUDE_NAME.json" python3 -I - "$SCRIPT" "$FROM" "$OUT/body.sh" "$SUBST" "$BLOCK_FROM" "$BLOCK_TO" "$ROOT/scripts/l08-preludes/$SUITE.block.sh" <<'PY'
import re, sys
lines = open(sys.argv[1]).read().splitlines(keepends=True)
start = next(i for i, line in enumerate(lines) if re.match(sys.argv[2], line))
if sys.argv[5]:
    first = next(i for i in range(start, len(lines)) if re.match(sys.argv[5], lines[i]))
    last = next(i for i in range(first + 1, len(lines)) if re.match(sys.argv[6], lines[i]))
    print(f"block: lines {first + 1}-{last + 1} replaced by {sys.argv[7].rsplit('/', 1)[-1]}")
    lines[first:last + 1] = [open(sys.argv[7]).read()]
# A VM image's platform, in JSON or a Python dict, with any spacing.
body = re.sub(r'("platform"\s*:\s*)"linux/arm64"', r'\1"linux/amd64"', "".join(lines[start:]))
# The fixture's full catalog is the signed release's: ubuntu-24.04, as a
# CLI flag or a spec's catalog reference (any spacing).
body = body.replace("--catalog fixture-full", "--catalog ubuntu-24.04")
body = re.sub(r'("reference"\s*:\s*)"fixture-full"', r'\1"ubuntu-24.04"', body)
for pair in filter(None, sys.argv[4].split(",")):
    old, new = pair.split("=", 1)
    body = body.replace(old, new)
import os
def translate(text):
    text = re.sub(r'("platform"\s*:\s*)"linux/arm64"', r'\1"linux/amd64"', text)
    text = text.replace("--catalog fixture-full", "--catalog ubuntu-24.04")
    return re.sub(r'("reference"\s*:\s*)"fixture-full"', r'\1"ubuntu-24.04"', text)
helpers = {}
for line in filter(None, os.environ.get("HELPERS", "").splitlines()):
    name, *pair = line.split("\t")
    text = helpers.get(name) or translate(open(os.path.join(os.path.dirname(sys.argv[1]), name)).read())
    if pair:
        assert text.count(pair[0]) == 1, f"{name}: not found once: {pair[0]}"
        text = text.replace(pair[0], pair[1])
    helpers[name] = text
import json
if os.path.exists(os.environ.get("HELPER_PAIRS", "")):
    for pair in json.load(open(os.environ["HELPER_PAIRS"])):
        name = pair["file"]
        text = helpers.get(name) or translate(open(os.path.join(os.path.dirname(sys.argv[1]), name)).read())
        assert text.count(pair["old"]) == 1, f"{name}: not found once: {pair['old']}"
        helpers[name] = text.replace(pair["old"], pair["new"])
helper_dir = os.path.join(os.path.dirname(sys.argv[3]), "helpers")
for name, text in helpers.items():
    os.makedirs(helper_dir, exist_ok=True)
    open(os.path.join(helper_dir, name), "w").write(text)
    assert body.count('"$SCRIPT_DIR/' + name + '"') >= 1, f"the body never calls {name}"
    body = body.replace('"$SCRIPT_DIR/' + name + '"', '"/home/koala-test/helpers/' + name + '"')
    print(f"helper: {name} (translated copy)")
open(sys.argv[3], "w").write(body)
print(f"body: {len(lines) - start} lines from line {start + 1}")
PY
# (L08D2) A suite that needs the release extractor builds it from this tree
# (an up-to-date build is quick) and ships it in the payload.
if [ "${EXTRACTOR:-}" = release ]; then
  docker run --rm -v "$ROOT":/src -v koala-linux-build:/build "$IMAGE" bash -c '
    apt-get update -qq && apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null
    cd /src && export TMPDIR=/build/tmp && git config --global --add safe.directory "*"
    swift build -c release --product koala-image-extractor --build-path /build' >"$OUT/extractor-build.log" 2>&1 \
    || { echo "FAIL the release extractor did not build (see $OUT/extractor-build.log)"; exit 1; }
  export LSH_EXTRACTOR=/build/release/koala-image-extractor
fi
# (L08E1) S04's suites: koala-manager (and so its worker) built with fault
# points, in its own build path, as the payload's manager (as L07G3); (L08E3)
# the extractor too, as the payload's, and koala-extractor-host-test.
MANAGER_BUILD=""
if [ -n "$FAULT_BUILD" ]; then
  docker run --rm -v "$ROOT":/src -v koala-linux-build:/build "$IMAGE" bash -c '
    apt-get update -qq && apt-get install -y -qq libsqlite3-dev libarchive-dev libbz2-dev liblzma-dev libssl-dev zlib1g-dev >/dev/null
    cd /src && export TMPDIR=/build/tmp && git config --global --add safe.directory "*"
    for product in koala-manager koala-image-extractor koala-extractor-host-test koala-broker; do
      swift build --build-path /build/fault -Xswiftc -DKOALA_FAULT_POINTS --product $product || exit 1
    done
    # (L08E4) koala-net with its points (-tags koalafaults), with the pinned
    # Go toolchain check-linux fetched, built as check-linux builds it.
    cd /src/NetworkHelper && CGO_ENABLED=0 GOFLAGS=-mod=readonly GOCACHE=/build/go-cache GOMODCACHE=/build/go-mod \
      GOTOOLCHAIN=local /build/go-1.26.2/go/bin/go build -tags koalafaults -trimpath -buildvcs=false \
      -o /build/fault/koala-net ./cmd/koala-net' >"$OUT/fault-build.log" 2>&1 \
    || { echo "FAIL the fault build (see $OUT/fault-build.log)"; exit 1; }
  MANAGER_BUILD=/build/fault/debug/koala-manager
  export LSH_EXTRACTOR=/build/fault/debug/koala-image-extractor LSH_BROKER=/build/fault/debug/koala-broker \
    LSH_NET=/build/fault/koala-net
fi
lsh_start
lsh_setup $MANAGER_BUILD
docker exec "$NAME" bash -c 'install -d -m 755 /opt/koala-shims && cp /src/scripts/l08-shims/* /opt/koala-shims/
  install -d -o koala-test /home/koala-test/fixtures
  for f in koala-secrets-fixture koala-broker-example koala-broker-fixture; do [ -x /build/debug/$f ] && install -o koala-test -m 0755 /build/debug/$f /home/koala-test/fixtures/; done
  # The guest probes, built static for the host by the harness (L08C1); the
  # setups built them for arm64.
  install -o koala-test -m 0755 /root/probes/koala-* /home/koala-test/fixtures/
  # The registry'"'"'s password and its audit log, readable to the suites.
  install -o koala-test -m 0600 /root/registry/password /home/koala-test/registry-password
  chmod 755 /root /root/registry && chmod 644 /root/registry/audit.jsonl
  # The audit starts empty, as a fixture'"'"'s did when the suite started it:
  # the release'"'"'s publish above is not one of the suite'"'"'s requests.
  : > /root/registry/audit.jsonl'
docker cp "$OUT/body.sh" "$NAME:/home/koala-test/body.sh" && docker exec "$NAME" chown koala-test /home/koala-test/body.sh
if [ -d "$OUT/helpers" ]; then
  docker cp "$OUT/helpers" "$NAME:/home/koala-test/helpers" && docker exec "$NAME" chown -R koala-test /home/koala-test/helpers
fi

# Install, pin the registry, put the runtime root where the fixture had it,
# then the body, with the suite's variables.
lsh_user "
  set -e
  PIN=\$(cat pin); TOKEN=\$(uuidgen | tr A-Z a-z); RUN=/tmp/koala-$SUITE-\${TOKEN:0:8}
  mkdir -p -m 700 \$RUN \$RUN/rt \$RUN/KoalaNet.app/Contents/MacOS
  install -m 0700 payload/bin/koala-transfer \$RUN/koala-transfer
  payload/bin/koala system install --registry-leaf-sha256 \$PIN >install.log 2>&1
  CONFIG=\$(find ~/.config ~/.local -name manager.json | head -1)
  install -m 0700 \$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[\"networkHelper\"])' \"\$CONFIG\") \$RUN/KoalaNet.app/Contents/MacOS/koala-net
  # The roots where the fixture had them, under \$RUN/roots, which the bodies
  # copy into their evidence and scan: state (with what the install
  # imported), storage (VM disks and volumes, L08D1), and artifacts
  # (prepared images) and scratch (L08D2).
  systemctl --user stop koala-manager.service
  mkdir -p -m 700 \$RUN/roots
  python3 - \"\$CONFIG\" \"\$PIN\" \"\$RUN\" <<'PY'
import json, os, shutil, sys
config, pin, run = sys.argv[1:]
c = json.load(open(config))
for key, name in (('stateRoot', 'state'), ('storageRoot', 'storage'),
                  ('artifactRoot', 'artifacts'), ('scratchRoot', 'scratch')):
    target = os.path.join(run, 'roots', name)
    if os.path.isdir(c[key]):
        shutil.move(c[key], target)
    else:
        os.makedirs(target, mode=0o700)
    c[key] = target
c.update(registryLeafSHA256=pin, runtimeRoot=run + '/rt',
         networkHelper=run + '/KoalaNet.app/Contents/MacOS/koala-net')
json.dump(c, open(config, 'w'), indent=2, sort_keys=True)
PY
  # Where the fixture wrote the config; bodies edit it there (L08C1).
  ln -sf \"\$CONFIG\" \$RUN/manager.json
  systemctl --user restart koala-manager.service
  for i in \$(seq 100); do [ -S \$XDG_RUNTIME_DIR/koala/manager.sock ] && break; sleep 0.2; done
  MANAGER=\$(systemctl --user show -p ExecStart --value koala-manager.service | sed -n 's/.*path=\\([^ ;]*\\).*/\\1/p')
  cat > env.sh <<ENV
set -euo pipefail
umask 077
export PATH=/opt/koala-shims:\$PATH
SCRIPT_DIR=/src/scripts; ROOT=/src
TOKEN=\$TOKEN; STAMP=\$(date -u +%Y%m%dT%H%M%SZ)-\$TOKEN
EVIDENCE=/home/koala-test/evidence; RUN=\$RUN
KOALA=/home/koala-test/payload/bin/koala; SOCK=\$XDG_RUNTIME_DIR/koala/manager.sock
MANAGER=\$MANAGER; REGISTRY=\$(cat registry); JOB=gui/\$(id -u)/dev.koala.manager; INSTALLED=1
PLIST=\$RUN/dev.koala.manager.plist
INSTALLED=1; REGISTRY_PID=""
# The setup's cleanup stopped the job and removed RUN; here the container,
# removed after the evidence is copied out, is the cleanup (L08C1).
cleanup() { :; }
export $FAST=1
PROFILE=$PROFILE
SUITE=$SUITE
mkdir -p /home/koala-test/evidence/api /home/koala-test/evidence/cli /home/koala-test/evidence/probes /home/koala-test/evidence/cases
ENV
  mkdir -p -m 700 evidence
  cat env.sh > suite.sh
  [ -f /src/scripts/l08-preludes/$PRELUDE_NAME.sh ] && cat /src/scripts/l08-preludes/$PRELUDE_NAME.sh >> suite.sh
  cat body.sh >> suite.sh
  set +e; bash suite.sh > suite.log 2>&1; echo \"suite exit \$?\" >> suite.log
" >"$OUT/runner.log" 2>&1
docker exec "$NAME" bash -c 'cd /home/koala-test && tar -cf - evidence suite.log env.sh install.log' | tar -xf - -C "$OUT" 2>/dev/null
lsh_collect
tail -40 "$OUT/suite.log"
grep -q "^suite exit 0$" "$OUT/suite.log"
