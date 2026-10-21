#!/bin/bash
# L02C1: which virtiofsd sandbox can an unprivileged user get on this host?
# Runs the pinned virtiofsd (build-virtiofsd.sh) directly on the host, as the
# calling user (never root), once per --sandbox mode, and records whether it
# binds its socket or how it fails. Prints one line per mode (PASS = binds),
# the host facts that decide it, and a RESULT line. A mode that fails is a
# finding, not a script failure; the script fails only if run as root or if
# --sandbox none (the floor) does not work.
set -uo pipefail

HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
VIRTIOFSD="${L02_WORK:-$HERE/.work}/virtiofsd/virtiofsd"
[ "$(id -u)" -ne 0 ] || { echo "FAIL run as root; run as the user"; echo "RESULT 0 passed, 1 failed"; exit 1; }
[ -x "$VIRTIOFSD" ] || { echo "FAIL no virtiofsd; run build-virtiofsd.sh"; echo "RESULT 0 passed, 1 failed"; exit 1; }

echo "  host: $(. /etc/os-release; echo "$PRETTY_NAME"), kernel $(uname -r), uid $(id -u)"
echo "  kernel.apparmor_restrict_unprivileged_userns=$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo absent)"
echo "  unshare -Ur: $(unshare -Ur true 2>&1 && echo works || true)"

dir="$(mktemp -d)"; trap 'rm -rf "$dir"' EXIT
mkdir "$dir/share"
pass=0 fail=0 none_ok=no
for mode in namespace chroot none; do
  sock="$dir/$mode.sock"
  "$VIRTIOFSD" --socket-path "$sock" --shared-dir "$dir/share" --sandbox "$mode" 2> "$dir/$mode.err" &
  pid=$!
  for _ in $(seq 30); do [ -S "$sock" ] && break; kill -0 $pid 2>/dev/null || break; sleep 0.1; done
  if [ -S "$sock" ]; then
    echo "PASS --sandbox $mode: binds its socket as uid $(id -u)"; pass=$((pass + 1))
    [ "$mode" = none ] && none_ok=yes
  else
    echo "INFO --sandbox $mode: does not start: $(grep -v '^$' "$dir/$mode.err" | tail -1)"
  fi
  kill $pid 2>/dev/null; wait $pid 2>/dev/null
done
[ "$none_ok" = yes ] || { echo "FAIL --sandbox none does not start"; fail=1; }
echo "RESULT $pass of 3 modes start, $fail failed"
[ "$fail" -eq 0 ]
