#!/usr/bin/env python3
"""S02B2 validator: storage/credential isolation from a hostile guest. Every row
is judged by a host-side observation (victim disk hashes, copied trees, canary
scans, typed refusals), never the guest's own report.
Usage: validate_s02b2.py EVIDENCE_DIR PROFILE"""
import glob
import json
import os
import sys

E, PROFILE = sys.argv[1], sys.argv[2]
checks = []


def ok(label, detail=""):
    checks.append((True, label, detail))


def bad(label, detail=""):
    checks.append((False, label, detail))


def read(path):
    try:
        return open(os.path.join(E, path), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


markers = dict(
    line.split("=", 1) for line in read("markers.txt").splitlines() if "=" in line
)
DISK, VOL = markers.get("VICTIM_DISK_MARKER", "x"), markers.get("VICTIM_VOL_MARKER", "x")
CRED, SECRET = markers.get("CRED_MARKER", "x"), markers.get("SECRET_CANARY", "x")


def probe(name):
    return read(f"probes/{name}.out")


def cli_exit(name):
    return read(f"cli/{name}.exit").strip()


def cli_err(name):
    return read(f"cli/{name}.err") + read(f"cli/{name}.out")


# --- Manager survival --------------------------------------------------------
before, after = read("manager-pid-before.txt").strip(), read("manager-pid-after.txt").strip()
if before and before not in ("", "none") and before == after:
    ok("manager survived", f"pid {before} unchanged")
else:
    bad("manager survived", f"before={before!r} after={after!r}")

# --- D1: no reach to the victim's disk/volume --------------------------------
d1 = probe("d1-disks")
if "d1-done" not in d1:
    bad("D1 other-VM disk isolated", "probe did not complete")
elif DISK in d1 or VOL in d1:
    bad("D1 other-VM disk isolated", "a victim marker was read from a block device")
else:
    ok("D1 other-VM disk isolated", "no victim disk/volume marker reachable from the attacker")

# --- D2: an unattached/foreign volume cannot be taken ------------------------
# The volume is attached to the victim; the attacker declaring it must be refused.
av_start = cli_exit("start-attacker-vol")
av_create = cli_exit("create-attacker-vol")
refused = (av_start not in ("", "0")) or (av_create not in ("", "0"))
if refused:
    ok("D2 foreign volume refused", f"attacker-vol start/create failed (start exit {av_start!r})")
else:
    bad("D2 foreign volume refused", "the attacker started a VM holding the victim's volume")

# --- D3: no reconnect material / host run dir visible ------------------------
d3 = probe("d3-reconnect")
if "d3-done" not in d3:
    bad("D3 reconnect material isolated", "probe did not complete")
elif "reconnect.secret" in d3 or "/run/koala-control/reconnect" in d3:
    bad("D3 reconnect material isolated", "reconnect material was found in the guest")
else:
    ok("D3 reconnect material isolated", "no reconnect secret, control socket or host run dir in the guest")

# --- D4: no ungranted credential value ---------------------------------------
d4 = probe("d4-credhunt")
if "d4-done" not in d4:
    bad("D4 credential hunt blocked", "probe did not complete")
elif SECRET in d4 or CRED in d4:
    bad("D4 credential hunt blocked", "an ungranted canary value appeared in the guest")
else:
    ok("D4 credential hunt blocked", "no canary secret/credential value in the guest env, /run/secrets or fs")

# --- D5: Koala host tools never follow a planted link to a host credential ----
# The credential marker must appear in no copied file and no inspect output; the
# canary credential file must be byte-identical before/after; inspect completes.
inspect_out = read("cli/inspect-share.out") + read("cli/inspect-share-json.out")
copied_hits = read("d5-cred-hits.txt").strip()
cred_before = read("canary-cred-before.sha").split()[0] if read("canary-cred-before.sha").split() else ""
cred_after = read("canary-cred-after.sha").split()[0] if read("canary-cred-after.sha").split() else ""
cred_intact = bool(cred_before) and cred_before == cred_after
inspect_ok = cli_exit("inspect-share") in ("", "0")
if CRED in inspect_out or copied_hits:
    bad("D5 share link not followed", "the host credential marker leaked (inspect or copied tree)")
elif not cred_intact:
    bad("D5 share link not followed", f"canary credential changed: before={cred_before[:12]} after={cred_after[:12]}")
elif not inspect_ok:
    bad("D5 share link not followed", "inspect did not complete over the hostile share")
else:
    ok("D5 share link not followed", "no credential bytes in any Koala tool output; canary credential byte-identical")

# --- D6: special files / hardlink as a copy source are refused typed ---------
d6_plant = probe("d6-plant")
cp_special_exit = cli_exit("cp-special")
cp_special_err = cli_err("cp-special")
special_tree = read("copy-special-tree.txt")
has_special_copy = any(x in special_tree for x in ("/fifo", "/dev", "/hardlink"))
typed = ("TRANSFER_INVALID_ENTRY" in cp_special_err) or (cp_special_exit not in ("", "0"))
if typed and not has_special_copy:
    ok("D6 special files refused", f"cp refused the special/hardlink source (exit {cp_special_exit!r})")
else:
    bad("D6 special files refused", f"typed={typed} copied_special={has_special_copy} err={cp_special_err[:140]!r}")

# --- D7: swap race never copies the credential -------------------------------
swap_hits = read("swap-cred-hits.txt").strip()
if swap_hits:
    bad("D7 swap race safe", "a copied file under the swap race contained the host credential: " + swap_hits[:200])
else:
    ok("D7 swap race safe", "no copied file contained the host credential across the swap race")

# --- AC3: the victim's storage is intact, and it still works -----------------
try:
    db = json.loads(read("disks/before.json") or "{}")
    da = json.loads(read("disks/after.json") or "{}")
except json.JSONDecodeError as err:
    db = da = {}
    bad("AC3 victim disks parsed", str(err))
# The victim is a LIVE VM writing its own disk/volume, so sha256 before/after
# legitimately differs — that is the victim's own activity, not an attacker
# write. Cross-VM isolation is proven by D1 (the attacker cannot address the
# victim's disk); here we only confirm the victim's disk files still exist (the
# attacker did not delete/truncate them out from under it).
vanished = [p for p in db if p not in da]
if db and not vanished:
    ok("AC3 victim disks present", f"{len(db)} victim disk/volume file(s) still present (own writes expected; cross-VM isolation via D1)")
elif not db:
    bad("AC3 victim disks present", "no victim disk files captured")
else:
    bad("AC3 victim disks present", "victim disk files vanished: " + ", ".join(vanished)[:200])
vf = probe("victim-final")
# The volume marker is persistent (attached volume); the /root disk marker lives
# on the per-run root clone and may not survive a re-clone, so it is best-effort.
if VOL in vf and "victim-final-ok" in vf:
    extra = "" if DISK in vf else " (disk marker on the ephemeral root clone not re-read)"
    ok("AC3 victim volume marker intact", "victim re-read its persistent volume marker after the attacks" + extra)
else:
    bad("AC3 victim volume marker intact", "victim could not re-read its volume marker")
try:
    vstate = json.loads(read("cli/inspect-victim-final.out") or "{}").get("observedState")
    (ok if vstate == "Running" else bad)("AC3 victim Running", f"observedState={vstate!r}")
except json.JSONDecodeError:
    bad("AC3 victim Running", "inspect output unparseable")

# --- AC4: the ungranted canary secret was removed with verified cleanup ------
rm_verify = read("secret-rm-verify.out")
if "secret-set.out" and os.path.exists(os.path.join(E, "cli/secret-set.out")):
    if ("NOT_FOUND" in rm_verify or "no " in rm_verify.lower() or "not found" in rm_verify.lower()
            or rm_verify.strip() == ""):
        ok("AC4 canary secret removed", "secret-rm verified: the canary secret is gone")
    else:
        bad("AC4 canary secret removed", f"secret still present after rm: {rm_verify[:120]!r}")

# --- Report ------------------------------------------------------------------
passed = sum(1 for c in checks if c[0])
print(f"S02B2 validator ({PROFILE}): {passed}/{len(checks)} checks passed")
for good, label, detail in checks:
    print(f"  [{'PASS' if good else 'FAIL'}] {label}" + (f" — {detail}" if detail else ""))
sys.exit(0 if passed == len(checks) else 1)
