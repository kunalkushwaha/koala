#!/bin/bash
# L04A AC2: koala-confine never starts a program half-confined. Each case
# forces one failure and requires exit 70 with the program not run (it would
# create a marker file). Also shows the allowed case runs. Runs on the host.
# Prints one PASS/FAIL line per check and a RESULT line.
set -uo pipefail
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
C="$HERE/.work/bin/koala-confine"
T="$HERE/.work/refusals"; rm -rf "$T"; mkdir -p "$T/allowed"
pass=0 fail=0
check() { if [ "$2" = ok ]; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1${3:+: $3}"; fail=$((fail + 1)); fi; }
base() { echo "rx /usr/bin/touch"; echo "rx /usr/lib/x86_64-linux-gnu"; echo "rx /lib64"; echo "ro /etc/ld.so.cache"; echo "rw $T/allowed"
  for s in read lseek openat close fstat newfstatat mmap mprotect munmap brk arch_prctl set_tid_address set_robust_list rseq prlimit64 getrandom utimensat access pread64 dup2 exit_group; do echo "syscall $s"; done; }
case_() { # name, expected (run|refuse), profile file, extra args...
  local name="$1" expected="$2" profile="$3"; shift 3
  rm -f "$T/allowed/ran"
  "$C" --profile "$profile" "$@" -- /usr/bin/touch "$T/allowed/ran" > "$T/$name.out" 2>&1; local code=$?
  local ran=no; [ -e "$T/allowed/ran" ] && ran=yes
  echo "  $name: exit $code, program ran: $ran; $(tail -1 "$T/$name.out")"
  if [ "$expected" = run ]; then [ "$code" -eq 0 ] && [ "$ran" = yes ] && check "$name: runs" ok || check "$name" no "exit $code ran $ran"
  else [ "$code" -eq 70 ] && [ "$ran" = no ] && check "$name: refused with 70, program not run" ok || check "$name" no "exit $code ran $ran"; fi
}
base > "$T/good.profile"
case_ allowed run "$T/good.profile" --deny-probe "$HOME"
case_ landlock-abi-too-old refuse "$T/good.profile" --require-abi 99
{ base; echo "tcp-connect 9"; } > "$T/tcp.profile"
case_ tcp-probe-not-refused refuse "$T/tcp.profile"
case_ deny-probe-not-refused refuse "$T/good.profile" --deny-probe "$T/allowed"
printf 'rwx /tmp\n' > "$T/bad-rule.profile";        case_ unknown-rule refuse "$T/bad-rule.profile"
printf 'syscall nosuchcall\n' > "$T/bad-syscall.profile"; case_ unknown-syscall refuse "$T/bad-syscall.profile"
{ base; echo "ro $T/does-not-exist"; } > "$T/missing.profile"; case_ missing-profile-path refuse "$T/missing.profile"
case_ no-profile-file refuse "$T/nonexistent.profile"
{ base | grep -v '^rx /usr/bin/touch'; } > "$T/no-exec.profile"; case_ program-not-executable-under-profile refuse "$T/no-exec.profile"
echo "RESULT $pass passed, $fail failed"
[ "$fail" -eq 0 ]
