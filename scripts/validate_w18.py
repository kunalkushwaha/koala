#!/usr/bin/env python3
"""W18: checks the evidence of scripts/test-w18.sh.

Facts come from `system info --json` and the raw API; the text is checked for
what a person reads. One PASS or FAIL line per check, then a RESULT line;
exit 1 on any FAIL.
"""
import json
import sys
from pathlib import Path

EVIDENCE = Path(sys.argv[1])
RESULTS = []
MIB = 1 << 20


def check(name, ok, detail=""):
    RESULTS.append(bool(ok))
    print(f"{'PASS' if ok else 'FAIL'} {name}" + (f": {detail}" if detail and not ok else ""))


def text(path):
    try:
        return (EVIDENCE / path).read_text()
    except OSError:
        return ""


def doc(path):
    try:
        return json.loads(text(path))
    except ValueError:
        return {}


def code(name):
    return text(f"cli/{name}.exit").strip()


def admission(name):
    return ((doc(f"cli/{name}-json.out").get("status") or {}).get("admission")) or {}


def readable(name):
    """No escapes; W18's rows within 100 columns. The install row predates
    W18 and holds a path, which isn't wrapped."""
    out = text(f"cli/{name}.out")
    return out and "\x1b" not in out and all(len(line) <= 100 for line in out.splitlines()
                                              if not line.startswith("  install "))


# L13: a Linux run (platform.txt, test-w18-linux.sh): the installed manager
# runs from versions/<payload version>/, and the audit copy goes to syslog,
# which reports drops.
LINUX = text("platform.txt").strip() == "linux"
idle, one, two = admission("info-idle"), admission("info-one"), admission("info-two")
memory = lambda a: a.get("memory") or {}
disk = lambda a: a.get("disk") or {}

# --- AC1: the figures follow the store's formulas, and move with running VMs ------
for name, a in (("idle", idle), ("one", one), ("two", two)):
    m, d = memory(a), disk(a)
    check(f"AC1 memory follows physical - reserve - reserved ({name})",
          a.get("available") is True
          and m.get("availableBytes") == max(0, m.get("physicalBytes", 0) - m.get("hostReserveBytes", 0)
                                             - m.get("reservedBytes", 0)), json.dumps(m))
    check(f"AC1 disk follows free - reserve - promised ({name})",
          d.get("availableBytes") == max(0, d.get("freeBytes", 0) - d.get("hostReserveBytes", 0)
                                         - d.get("promisedBytes", 0)), json.dumps(d))
check("AC1 the disk reserve is 2% of the volume, at least 2 GiB",
      disk(idle).get("hostReserveBytes") == max(2 << 30, disk(idle).get("capacityBytes", 0) * 2 // 100),
      json.dumps(disk(idle)))
check("AC1 each running 512 MiB lean VM reserves 704 MiB",
      memory(one).get("reservedBytes", 0) - memory(idle).get("reservedBytes", 0) == 704 * MIB
      and memory(two).get("reservedBytes", 0) - memory(one).get("reservedBytes", 0) == 704 * MIB,
      f"{memory(idle).get('reservedBytes')} {memory(one).get('reservedBytes')} {memory(two).get('reservedBytes')}")
check("AC1 running VMs are counted", (idle.get("runningVMs"), one.get("runningVMs"), two.get("runningVMs")) == (0, 1, 2),
      f"{idle.get('runningVMs')} {one.get('runningVMs')} {two.get('runningVMs')}")
check("AC1 new VMs are accepted while there is room",
      idle.get("acceptingNewVMs") is True and "accepted (0 running)" in text("cli/info-idle.out"),
      text("cli/info-idle.out"))

# --- AC2: a VM asking for more memory than is free is refused --------------------------
big = int(text("big-mib.txt").strip() or 0)
check("AC2 the oversized VM asks for more than `memory.availableBytes`",
      big * MIB + 192 * MIB > memory(two).get("availableBytes", 0), f"{big} MiB vs {memory(two).get('availableBytes')}")
check("AC2 starting it is refused with RESOURCE_ADMISSION_FAILED",
      code("start-big") != "0" and "RESOURCE_ADMISSION_FAILED" in text("cli/start-big.err") + text("cli/start-big.out"),
      text("cli/start-big.err")[-300:])
refusal = " ".join((text("cli/start-big.out") + text("cli/start-big.err")).split())  # the CLI wraps it
check("AC2 the refusal says what was needed and what is free, and where to look",
      "RESOURCE_ADMISSION_FAILED: not enough memory for new VMs: this VM needs" in refusal
      and "is free for new VMs; see koala system info" in refusal, refusal)
refused = admission("info-refused")
check("AC2 after the refusal, `system info` shows less free than the VM needed",
      memory(refused).get("availableBytes", 0) < big * MIB + 192 * MIB and refused.get("runningVMs") == 2)
info_text = text("cli/info-two.out")
check("AC2 the memory and disk lines say what is free for new VMs and why",
      all(part in info_text for part in ("free for new VMs:", "kept for the system", "reserved by running VMs",
                                         "a new VM needs its memory plus 192 MiB (lean) or 256 MiB (full)",
                                         "kept free", "promised to running VMs")), info_text)

# --- AC3: versions ---------------------------------------------------------------
raw_status, raw_system = doc("api/status-raw.json"), doc("api/system-raw.json")
if LINUX:
    installed = text("installed-versions.txt").split()
    version = installed[0] if len(installed) == 1 else None
    check("L13 AC3 the installed manager reports its versions/<v>/ version",
          version is not None and raw_status.get("version") == version and raw_system.get("version") == version,
          f"{installed} {raw_status.get('version')} {raw_system.get('version')}")
    check("L13 AC3 the installed CLI and manager agree: one version",
          version is not None and f"  version    {version}\n" in info_text, info_text.splitlines()[:3])
else:
    check("AC3 a manager run from versions/0.0.0-test/ reports that version",
          raw_status.get("version") == "0.0.0-test" and raw_system.get("version") == "0.0.0-test",
          f"{raw_status.get('version')} {raw_system.get('version')}")
    check("AC3 the development CLI says whose version is whose, without a restart hint",
          "  version    dev (manager 0.0.0-test)\n" in info_text, info_text.splitlines()[:3])

# --- AC4: the audit copy ------------------------------------------------------------
def audit_copy(name):
    return (doc(f"cli/{name}-json.out").get("status") or {}).get("auditCopy") or {}


copy = audit_copy("info-copied")
if LINUX:
    check("L13 AC4 the audit copy is up to date, goes to syslog, and has dropped nothing",
          copy.get("behind") == 0 and copy.get("destination") == "syslog (koala-audit)"
          and copy.get("droppedLines") == 0
          and "  audit copy syslog (koala-audit), up to date; none dropped\n" in text("cli/info-copied.out"),
          json.dumps(copy))
    # #221: the log daemon gone, then back.
    check("L13 with journald stopped, nothing listens on /dev/log (a connect is refused)",
          "inactive" in text("journald-stopped.txt").split()
          and "ConnectionRefusedError" in text("journald-stopped.txt"), text("journald-stopped.txt"))
    dropped = audit_copy("info-dropped")
    count = dropped.get("droppedLines")
    check("L13 the outage's audit lines are dropped and counted; the copy is not held back",
          code("outage-start") == "0" and code("outage-stop") == "0" and isinstance(count, int) and count > 0
          and dropped.get("behind") == 0, json.dumps(dropped))
    check("L13 system info says how many lines were dropped",
          isinstance(count, int) and f"; {count} line{'s' if count != 1 else ''} dropped\n" in text("cli/info-dropped.out"),
          text("cli/info-dropped.out"))
    recovered = audit_copy("info-recovered")
    check("L13 once journald is back, nothing more is dropped",
          "active" in text("journald-started.txt").split() and code("recovered-start") == "0"
          and recovered.get("droppedLines") == count and recovered.get("behind") == 0, json.dumps(recovered))
    lines = []
    for line in text("journal.ndjson").splitlines():
        try:
            entry = json.loads(line)
            lines.append(json.loads(entry.get("MESSAGE", "")))
        except (ValueError, TypeError):
            continue
    since = text("recovered-start.txt").strip().replace(" ", "T")
    kinds = [m.get("kind") for m in lines]
    check("L13 after journald is back, the next VM's events reach the journal, and none from the outage",
          {"vm.started", "vm.stopped"} <= set(kinds) and all(m.get("recordedAt", "") >= since for m in lines),
          f"since {since}: {[(m.get('kind'), m.get('recordedAt')) for m in lines]}")
else:
    check("AC4 the audit copy is up to date and names its destination",
          copy.get("behind") == 0 and copy.get("destination") == "the unified log (dev.koala, audit)", json.dumps(copy))
    check("AC4 macOS reports no drop count (null), and says so",
          "droppedLines" in copy and copy["droppedLines"] is None
          and "drops aren't reported by macOS" in text("cli/info-copied.out"), json.dumps(copy))

# --- AC7: compatibility and reading -----------------------------------------------
check("AC7 /v1/system keeps its keys (retention among them)",
      {"apiVersion", "serverBuild", "architecture", "admission", "capabilities", "budgets", "retention"} <= set(raw_system),
      sorted(raw_system))
check("AC7 the events row is unchanged", "  events     kept 30 days\n" in info_text, info_text)
for name in ("info-idle", "info-one", "info-two", "info-refused", "info-copied", "info-stopped"):
    check(f"AC7 `{name}` reads cleanly (no escapes, within 100 columns)", code(name) == "0" and readable(name))
stopped = admission("info-stopped")
check("after both stops, the reservations are released",
      stopped.get("runningVMs") == 0 and memory(stopped).get("reservedBytes") == memory(idle).get("reservedBytes"),
      json.dumps(memory(stopped)))

# A Linux run's container holds only this run's processes.
strays = [line for line in text("strays-after.txt").splitlines() if LINUX or "koala-w18-" in line]
check("no worker or network helper of this run left running", not strays, str(strays))

passed = sum(RESULTS)
print(f"RESULT {passed} passed, {len(RESULTS) - passed} failed")
sys.exit(0 if all(RESULTS) else 1)
