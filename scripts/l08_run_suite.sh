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
#     $RUN/rt, as the fixture prepared it;
#   - scripts/l08-shims first on PATH: launchctl (systemctl --user), BSD stat
#     -f, shasum, sw_vers;
#   - a VM image's "platform":"linux/arm64" is linux/amd64, the host's own
#     architecture.
# The body's own validator decides; this prints its output and its exit.
#
#   l08_run_suite.sh SUITE        (w09a1, …)
set -uo pipefail
SUITE="${1:?usage: l08_run_suite.sh SUITE}"
case "$SUITE" in
  w09a1) FROM='^cli\(\) \{'; FAST=KOALA_W09A1_FAST ;;
  *) echo "unknown suite: $SUITE" >&2; exit 2 ;;
esac
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init "l08-$SUITE"
SCRIPT="$ROOT/scripts/test-$SUITE.sh"
[ -f "$SCRIPT" ] || { echo "FAIL no $SCRIPT"; exit 1; }
python3 -I - "$SCRIPT" "$FROM" "$OUT/body.sh" <<'PY'
import re, sys
lines = open(sys.argv[1]).read().splitlines(keepends=True)
start = next(i for i, line in enumerate(lines) if re.match(sys.argv[2], line))
body = "".join(lines[start:]).replace('"platform":"linux/arm64"', '"platform":"linux/amd64"')
open(sys.argv[3], "w").write(body)
print(f"body: {len(lines) - start} lines from line {start + 1}")
PY
lsh_start
lsh_setup
docker exec "$NAME" bash -c 'install -d -m 755 /opt/koala-shims && cp /src/scripts/l08-shims/* /opt/koala-shims/'
docker cp "$OUT/body.sh" "$NAME:/home/koala-test/body.sh" && docker exec "$NAME" chown koala-test /home/koala-test/body.sh

# Install, pin the registry, put the runtime root where the fixture had it,
# then the body, with the suite's variables.
lsh_user "
  set -e
  PIN=\$(cat pin); TOKEN=\$(uuidgen | tr A-Z a-z); RUN=/tmp/koala-$SUITE-\${TOKEN:0:8}
  mkdir -p -m 700 \$RUN \$RUN/rt
  payload/bin/koala system install --registry-leaf-sha256 \$PIN >install.log 2>&1
  CONFIG=\$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; c[\"runtimeRoot\"]=sys.argv[3]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)' \"\$CONFIG\" \"\$PIN\" \"\$RUN/rt\"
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
export $FAST=1
mkdir -p /home/koala-test/evidence/api /home/koala-test/evidence/cli /home/koala-test/evidence/probes /home/koala-test/evidence/cases
ENV
  mkdir -p -m 700 evidence
  cat env.sh body.sh > suite.sh
  set +e; bash suite.sh > suite.log 2>&1; echo \"suite exit \$?\" >> suite.log
" >"$OUT/runner.log" 2>&1
docker exec "$NAME" bash -c 'cd /home/koala-test && tar -cf - evidence suite.log env.sh install.log' | tar -xf - -C "$OUT" 2>/dev/null
lsh_collect
tail -40 "$OUT/suite.log"
grep -q "^suite exit 0$" "$OUT/suite.log"
