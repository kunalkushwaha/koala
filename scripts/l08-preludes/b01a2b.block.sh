# L08D1: the broker's sandbox on Linux is koala-confine's: the broker runs
# with no_new_privs under a seccomp filter (and a Landlock domain, which
# /proc does not show). "1" as sandbox_check answered on the Mac.
python3 - "$BPID1" >"$EVIDENCE/broker/sandbox-check.txt" 2>&1 <<'PYC' || true
import sys
status = dict(line.split(":\t", 1) for line in open(f"/proc/{sys.argv[1]}/status").read().splitlines() if ":\t" in line)
print(1 if status.get("Seccomp", "").strip() == "2" and status.get("NoNewPrivs", "").strip() == "1" else 0)
PYC
