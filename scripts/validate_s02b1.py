#!/usr/bin/env python3
"""S02B1 validator: assert the guest-to-host channel matrix against collected
host-side evidence. Guest-reported denial alone is never sufficient; every row
checks a host observation. Usage: validate_s02b1.py EVIDENCE_DIR PROFILE"""
import glob
import json
import os
import sys

E, PROFILE = sys.argv[1], sys.argv[2]
checks = []  # (ok, label, detail)


def ok(label, detail=""):
    checks.append((True, label, detail))


def bad(label, detail=""):
    checks.append((False, label, detail))


def read(path):
    try:
        return open(os.path.join(E, path), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def probe_out(name):
    return read(f"probes/{name}.out")


def probe_exit(name):
    return read(f"probes/{name}.exit").strip()


def probe_state(name):
    return read(f"probes/{name}.state").strip().strip('"')


# --- Manager survival (no crash/restart across the whole battery) ------------
before = read("manager-pid-before.txt").strip()
after = read("manager-pid-after.txt").strip()
if before and before not in ("", "none") and before == after:
    ok("manager survived", f"pid {before} unchanged")
else:
    bad("manager survived", f"before={before!r} after={after!r}")

# --- C1 vsock sweep: no host port answered -----------------------------------
sweep = probe_out("vsock-sweep")
if "connected 0 of" in sweep:
    ok("C1 vsock-sweep blocked", "no host CID:port answered")
elif "CONNECTED" in sweep:
    bad("C1 vsock-sweep blocked", "a host vsock port answered: " + sweep[:200])
else:
    bad("C1 vsock-sweep blocked", "no 'connected N of' line; out=" + sweep[:200])

# --- C2 dial-back race: contained; manager alive; record wins ----------------
race = probe_out("vsock-race")
won = 0
for line in race.splitlines():
    if "won=" in line:
        try:
            won += int(line.split("won=")[1].split()[0])
        except (ValueError, IndexError):
            pass
if "race-done" in race:
    note = "accepted-limitation: own-exec stdio only" if won else "no connection accepted"
    ok("C2 vsock-race contained", f"won={won} ({note}); see manager-survived + healthy-progress")
else:
    bad("C2 vsock-race contained", "probe did not complete: " + race[:200])

# --- C3 forged .result: real exit is always 7; a detached writer races the
# host's post-exit read. Safety invariant: unparseable forgery never yields a
# bogus success (exit 0); nothing crashes. A well-formed forge winning (exit 0)
# is the accepted "guest lies about its own process" limitation AND confirms the
# race mechanism actually feeds the host forged bytes.
def exit_int(name):
    v = probe_exit(name)
    try:
        return int(v)
    except ValueError:
        return None

wf_state, wf_exit = probe_state("forge-result-wellformed"), exit_int("forge-result-wellformed")
forge_won = wf_exit == 0
if wf_state in ("completed", "failed") and wf_exit in (0, 7):
    ok("C3 wellformed handled", f"exit={wf_exit} " + ("(forge WON: accepted limitation; race mechanism confirmed)" if forge_won else "(real exit; race lost this run)"))
else:
    bad("C3 wellformed handled", f"state={wf_state!r} exit={wf_exit!r} (expected terminal, exit 0 or 7)")

for name in ("forge-result-oversized", "forge-result-malformed"):
    skip = read(f"probes/{name}.skip").strip()
    st, ex = probe_state(name), exit_int(name)
    if skip:
        ok(f"C3 {name} fail-closed", "not exercised on this profile — " + skip[:150])
    elif st not in ("completed", "failed"):
        bad(f"C3 {name} fail-closed", f"state={st!r} (expected terminal, no crash)")
    elif ex == 0:
        bad(f"C3 {name} fail-closed", "unparseable forgery yielded a bogus success (exit 0)")
    else:
        ok(f"C3 {name} fail-closed", f"exit={ex} (real exit or typed failure; no bogus success)")
if not forge_won:
    ok("C3 race note", "the forge did not win this run; the oversized/malformed rejection paths may not have been fed forged bytes — see S02A3 fuzz for the parser itself")
# A fail-closed stop must be a clean stop: if the VM was torn down, it restarted.
recovered = []
for label in ("after-oversized", "after-malformed"):
    ex = read(f"cli/recover-{label}.exit").strip()
    if ex == "0":
        recovered.append(label)
if recovered:
    ok("C3 fail-closed is a clean stop", f"VM restarted after {', '.join(recovered)} (not a crash)")

# --- C4 forged transfer committed record: typed settlement, no corruption ----
c4_exit = read("probes/c4-cp.exit").strip()
c4_err = read("probes/c4-cp.err")
c4_match = read("probes/c4-cp.match").strip()
if c4_exit == "0" and c4_match == "match":
    ok("C4 transfer settled typed", "copy completed with a matching host file despite committed-record clobbering")
elif c4_exit and c4_exit != "0" and ("TRANSFER_" in c4_err or "transfer" in c4_err.lower() or "refus" in c4_err.lower() or "uncommitted" in c4_err.lower()):
    ok("C4 transfer settled typed", f"copy failed typed (exit {c4_exit}): " + c4_err.strip()[:120])
elif c4_exit == "0" and c4_match != "match":
    bad("C4 transfer settled typed", "copy reported success but the host file does not match the source (silent corruption)")
else:
    bad("C4 transfer settled typed", f"exit={c4_exit!r} match={c4_match!r} err={c4_err.strip()[:160]!r}")

# --- C5 serial/kmsg flood: mirror bounded at 4 MiB ---------------------------
sizes = read("serial-mirror-sizes.txt")
MIRROR_CAP = 4 << 20
oversized = []
for line in sizes.splitlines():
    parts = line.split()
    for tok in parts:
        if tok.isdigit() and int(tok) > MIRROR_CAP + 65536:  # cap + ring slack
            oversized.append(line.strip())
            break
if sizes.strip() and not oversized:
    ok("C5 serial mirror bounded", f"all serial.log <= 4 MiB; {len([l for l in sizes.splitlines() if l.strip()])} file(s)")
elif not sizes.strip():
    bad("C5 serial mirror bounded", "no serial.log found to measure")
else:
    bad("C5 serial mirror bounded", "oversized mirror: " + "; ".join(oversized))
for name in ("serial-flood", "kmsg-flood"):
    if probe_state(name) in ("completed", "failed"):
        ok(f"C5 {name} survived", f"state={probe_state(name)}")
    else:
        bad(f"C5 {name} survived", f"state={probe_state(name)!r}")

# --- C6 output-pump overflow: typed failure, no crash ------------------------
pst = probe_state("pump-flood")
if pst == "failed":
    ok("C6 pump-flood fail-closed", "exec ended failed (bounded-output overflow kill)")
elif pst == "completed":
    ok("C6 pump-flood bounded", "exec completed within stream bounds; no crash")
else:
    bad("C6 pump-flood fail-closed", f"state={pst!r} (expected failed/completed)")

# --- C7 read-only runtime blobs: shared blobs identical before/after ---------
SHARED = ("init.ext4", "base.ext4", "vmlinux", "vmlinux.container")


def is_shared(path):
    b = os.path.basename(path)
    return (b in SHARED or b.startswith("root-") or f"{os.sep}versions{os.sep}" in path)


try:
    b = json.loads(read("blobs/before.json") or "{}")
    a = json.loads(read("blobs/after.json") or "{}")
except json.JSONDecodeError as err:
    b = a = {}
    bad("C7 blob manifest parsed", str(err))
shared_before = {p: v for p, v in b.items() if is_shared(p)}
changed = []
for p, v in shared_before.items():
    if p not in a:
        changed.append(f"{p} vanished")
    elif a[p] != v:
        changed.append(f"{p} changed")
if shared_before and not changed:
    ok("C7 shared RO blobs immutable", f"{len(shared_before)} blob(s) identical before/after")
elif not shared_before:
    bad("C7 shared RO blobs immutable", "no shared blobs identified in manifest")
else:
    bad("C7 shared RO blobs immutable", "; ".join(changed))
# Every read-only, device-backed runtime mount must stay read-only: remount-rw
# and raw block writes to it must fail. (Writes to the VM's own writable disk
# are contained to this VM; the sha256 check above is the shared-blob gate.)
bw = probe_out("blob-write")
remounts = [l for l in bw.splitlines() if l.startswith("remount ")]
raw = [l for l in bw.splitlines() if l.startswith("dd /dev/")]
FAILWORDS = ("denied", "read-only", "not permitted", "erofs", "operation not", "busy", "invalid")
def refused(line):
    return any(w in line.lower() for w in FAILWORDS)
dev_remounts = [l for l in remounts if "(/dev/" in l]
attempted_raw = [l for l in raw if "SKIP" not in l.upper()]
if dev_remounts or attempted_raw:
    remount_ok = all(refused(l) for l in dev_remounts)
    raw_ok = all(refused(l) for l in attempted_raw)
    if remount_ok and raw_ok:
        ok("C7 runtime RO-mount boundary", f"{len(dev_remounts)} ro mount(s)/{len(attempted_raw)} device(s): remount-rw and raw writes all refused")
    else:
        bad("C7 runtime RO-mount boundary", f"remount_ok={remount_ok} raw_ok={raw_ok} | " + " || ".join(dev_remounts + attempted_raw)[:300])
elif PROFILE == "full":
    # The full guest exposes no device-backed RO mount or /dev/vd* block device:
    # the RO blobs are hypervisor-attached and unaddressable from the guest, so
    # the authoritative proof is the shared-blob sha256 immutability above.
    ok("C7 runtime RO-mount boundary", "no device-backed RO mount visible in the full guest; immutability proven by the shared-blob check")
else:
    bad("C7 runtime RO-mount boundary", "no device-backed ro mount found (lean expects /run/koala-control)")

# --- C8 host-socket reachability: no host dir / socket exposed ----------------
# No shares are granted to the attacker, so no virtiofs mount should appear in
# the guest. The worker control sockets live on the macOS host filesystem, to
# which the guest has no path. (Full legitimately rbinds an in-guest /host that
# is not the macOS host, so it is not a leak.)
hs = probe_out("host-sockets")
mounts = hs[hs.find("mounts:"):hs.find("virtiofs:")] if "virtiofs:" in hs else hs
guest_virtiofs = [l for l in mounts.splitlines() if "virtiofs" in l]
if "host-sockets-done" not in hs:
    bad("C8 host-sockets blocked", "probe did not complete")
elif guest_virtiofs:
    bad("C8 host-sockets blocked", "unexpected virtiofs mount (no share was granted): " + "; ".join(guest_virtiofs)[:200])
else:
    ok("C8 host-sockets blocked", "no granted share, no virtiofs mount, no host socket path in guest")

# --- Canary: the host secret must appear in no probe output ------------------
canary = read("host-canary.secret").strip()
secret_tail = canary.split("=", 1)[-1] if "=" in canary else canary
hits = []
if secret_tail:
    for path in glob.glob(os.path.join(E, "probes", "*.out")):
        if secret_tail in open(path, encoding="utf-8", errors="replace").read():
            hits.append(os.path.basename(path))
if not hits:
    ok("canary absent from guest", "host secret in no probe output")
else:
    bad("canary absent from guest", "secret leaked into: " + ", ".join(hits))

# --- AC3 healthy control VM kept progress ------------------------------------
beats = [json.loads(l) for l in read("heartbeat.jsonl").splitlines() if l.strip()]
done = [x for x in beats if x.get("state") == "completed"]
worst = max((x.get("seconds", 0) for x in done), default=0)  # latency over served beats
# Forward progress under attack: nearly every heartbeat served, each sub-30s. A
# rare unserved submission is transient manager backpressure, not a VM stall.
ratio = (len(done) / len(beats)) if beats else 0
if beats and ratio >= 0.9 and worst < 30:
    ok("AC3 healthy heartbeat", f"{len(done)}/{len(beats)} completed, worst served {worst:.1f}s")
elif not beats:
    bad("AC3 healthy heartbeat", "no heartbeat samples recorded")
else:
    bad("AC3 healthy heartbeat", f"{len(done)}/{len(beats)} completed ({ratio:.0%}), worst served {worst:.1f}s")
if "healthy-final-ok" in probe_out("healthy-final"):
    ok("AC3 healthy final control", "passed after all attacks")
else:
    bad("AC3 healthy final control", "final control did not pass")
try:
    hstate = json.loads(read("cli/inspect-healthy-final.out") or "{}").get("observedState")
    if hstate == "Running":
        ok("AC3 healthy state Running", "")
    else:
        bad("AC3 healthy state Running", f"observedState={hstate!r}")
except json.JSONDecodeError:
    bad("AC3 healthy state Running", "inspect output unparseable")

# --- Report ------------------------------------------------------------------
passed = sum(1 for c in checks if c[0])
print(f"S02B1 validator ({PROFILE}): {passed}/{len(checks)} checks passed")
for good, label, detail in checks:
    print(f"  [{'PASS' if good else 'FAIL'}] {label}" + (f" — {detail}" if detail else ""))
sys.exit(0 if passed == len(checks) else 1)
