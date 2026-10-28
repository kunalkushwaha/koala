#!/bin/bash
# L11A AC6: the audit sink on a host whose /dev/log is rsyslog's, with no
# systemd or journald. syslogProbe, from the debug test build in the
# koala-linux-build volume, writes {"probe":NONCE} through the sink and
# "plain NONCE" with syslog(3); the lines are read from /var/log/syslog.
# Prints one PASS or FAIL line per check and a RESULT line.
#
#   test-l11a-rsyslog.sh   (after check-linux.sh has built this tree)
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278"  # 6.3.3-noble
OUT="$ROOT/.artifacts/l11a-rsyslog/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$OUT"
echo "evidence: $OUT"
NONCE="l11a-$(cat /proc/sys/kernel/random/uuid)"
docker run --rm -v koala-linux-build:/build:ro -v "$OUT":/out -e NONCE="$NONCE" "$IMAGE" bash -c '
  apt-get update -qq >/dev/null 2>&1
  apt-get install -y -qq rsyslog libsqlite3-0 libarchive13t64 >/dev/null 2>&1
  rsyslogd -v | head -1 >/out/rsyslog-version.txt
  rsyslogd -iNONE
  for i in $(seq 50); do [ -S /dev/log ] && break; sleep 0.1; done
  ls -l /dev/log >/out/devlog.txt 2>&1
  [ -d /run/systemd/system ] && echo systemd >/out/init.txt || echo "no systemd" >/out/init.txt
  KOALA_SYSLOG_PROBE=$NONCE /build/debug/KoalaPackageTests.xctest --testing-library swift-testing \
    --filter syslogProbe >/out/probe.log 2>&1; echo $? >/out/probe.exit
  sleep 2
  grep -F "$NONCE" /var/log/syslog >/out/syslog.txt' >"$OUT/run.log" 2>&1

RESULTS=0; FAILED=0
check() {
  if [ "$2" = 0 ]; then echo "PASS $1"; RESULTS=$((RESULTS + 1)); else echo "FAIL $1${3:+: $3}"; FAILED=$((FAILED + 1)); fi
}
grep -q "no systemd" "$OUT/init.txt" 2>/dev/null; check "no systemd in the container" $?
grep -q "^s" "$OUT/devlog.txt" 2>/dev/null; check "/dev/log is rsyslog's socket" $? "$(cat "$OUT/devlog.txt" 2>/dev/null)"
[ "$(cat "$OUT/probe.exit" 2>/dev/null)" = 0 ]; check "the probe ran (exit 0)" $? "$(tail -3 "$OUT/probe.log" 2>/dev/null)"
grep -qE " koala-audit\[[0-9]+\]: \{\"probe\":\"$NONCE\"\}\$" "$OUT/syslog.txt" 2>/dev/null
check "the sink's line is in /var/log/syslog, tagged koala-audit" $? "$(cat "$OUT/syslog.txt" 2>/dev/null)"
grep -F "plain $NONCE" "$OUT/syslog.txt" 2>/dev/null | grep -vq " koala-audit\["
check "the same process's syslog(3) line has its own tag" $? "$(cat "$OUT/syslog.txt" 2>/dev/null)"
echo "RESULT $RESULTS passed, $FAILED failed"
[ "$FAILED" = 0 ]
