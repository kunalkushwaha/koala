#!/usr/bin/env python3
"""W17: checks the evidence of scripts/test-w17.sh.

Facts come from `--json` and the raw API; the text views are checked for
what a person reads (rows, labels, sources, width). One PASS or FAIL line per
check, then a RESULT line; exit 1 on any FAIL.
"""
import json
import re
import sys
from datetime import datetime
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


def stats(name):
    return doc(f"cli/{name}.out")


def when(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def guest(view):
    return view.get("guest") or {}


def usage(view):
    return view.get("usage") or {}


def writable(view):
    return next((d for d in usage(view).get("disks", []) if d.get("role") == "writable"), {})


def network(view):
    return usage(view).get("network") or {}


def readable(name):
    """A text view as a person reads it: no escape bytes, within 100 columns."""
    out = text(f"cli/{name}.out")
    return out and "\x1b" not in out and all(len(line) <= 100 for line in out.splitlines())


def rows(name):
    return [line.split()[0] for line in text(f"cli/{name}.out").splitlines()[1:-1] if line.strip()]


# --- W17A: host figures ----------------------------------------------------------
# L12: a Linux run (platform.txt, test-w17-linux.sh). L12A: Koala's own
# processes are measured there from /proc, and the VM's own figures are
# Cloud Hypervisor's and virtiofsd's (`usage.vm`), not Apple's process.
LINUX = text("platform.txt").strip() == "linux"
idle = stats("s1-idle-json")
processes = usage(idle).get("processes") or {}
members = {m.get("role"): m for m in processes.get("members", [])}


def vm(view):
    return usage(view).get("vm") or {}


if LINUX:
    # CPU is counted in clock ticks (10 ms), so an idle koala-net can be at 0:
    # its CPU is checked after the guest's traffic (s1-net).
    net_members = {m.get("role"): m for m in usage(stats("s1-net-json")).get("processes", {}).get("members", [])}
    check("L12A AC1 the worker, its network device and koala-net are measured",
          code("s1-idle-json") == "0" and set(members) == {"worker", "network-device", "network-helper"}
          and all(m.get("footprintBytes", 0) > 0 for m in members.values())
          and members["worker"].get("cpuNanoseconds", 0) > 0
          and set(net_members) == set(members)
          and all(m.get("cpuNanoseconds", 0) > 0 for m in net_members.values()),
          json.dumps(processes) + " then " + json.dumps(net_members))
    check("L12 W17A AC1 the host figures say what they leave out, for this host (not Apple's process)",
          usage(idle).get("provenance") == "host-observed" and "Cloud Hypervisor" in processes.get("excludes", "")
          and "Apple" not in processes.get("excludes", "") and "Apple" not in text("cli/s1-net.out"),
          processes.get("excludes", ""))
    vm_idle, vm_hogged = vm(idle), vm(stats("s1-hogged-json"))
    vm_roles = [m.get("role") for m in vm_idle.get("members", [])]
    check("L12A AC2 the VM's own figures: Cloud Hypervisor alone, for a VM without a shared folder",
          vm_idle.get("available") is True and vm_roles == ["hypervisor"]
          and vm_idle.get("memoryBytes", 0) > 0 and vm_idle.get("cpuNanoseconds", 0) > 0, json.dumps(vm_idle))
    s2_idle = next((v for v in doc("api/all-idle.json").get("vms", []) if v.get("name") == "s2"), {})
    s2_vm = vm(s2_idle)
    check("L12A AC2 a VM with a shared folder: Cloud Hypervisor and virtiofsd",
          s2_vm.get("available") is True
          and [m.get("role") for m in s2_vm.get("members", [])] == ["hypervisor", "file-share"]
          and all(m.get("memoryBytes", 0) > 0 for m in s2_vm.get("members", [])), json.dumps(s2_vm))
    vm_rise = vm_hogged.get("memoryBytes", 0) - vm_idle.get("memoryBytes", 0)
    check("L12A AC2 200 MiB held in the guest raises the VM's memory by at least 150 MiB", vm_rise >= 150 * MIB,
          f"rose {vm_rise / MIB:.1f} MiB: {json.dumps(vm_idle)} then {json.dumps(vm_hogged)}")
    va, vb = stats("s1-busy-a-json"), stats("s1-busy-b-json")
    span = (when(vb["sampledAt"]) - when(va["sampledAt"])).total_seconds() if va.get("sampledAt") and vb.get("sampledAt") else 0
    vm_rate = (vm(vb).get("cpuNanoseconds", 0) - vm(va).get("cpuNanoseconds", 0)) / 1e9 / span if span > 0 else 0
    check("L12A AC2 a guest busy loop gives the VM at least 0.5 s of CPU per second", vm_rate >= 0.5,
          f"{vm_rate:.2f} s/s over {span:.1f} s")
    check("L12A AC3 the details show the VM's own CPU as a percentage, measured by the host",
          re.search(r"  vm         \S+ \S+ memory, \d+\.\d s CPU \(\d+\.\d%\)\n             Cloud Hypervisor, "
                    r"measured by the host", text("cli/s1-busy.out")) is not None, text("cli/s1-busy.out"))
    restarted = stats("s1-restart-json")
    check("L12A after a manager restart the VM and the new koala-net are still measured",
          vm(restarted).get("available") is True
          and "network-helper" in {m.get("role") for m in usage(restarted).get("processes", {}).get("members", [])},
          json.dumps(usage(restarted).get("processes")) + " " + json.dumps(vm(restarted)))
    check("L12A a stopped VM has no vm section", "vm" not in usage(stats("s1-stopped-json")),
          json.dumps(usage(stats("s1-stopped-json"))))
else:
    check("W17A AC1 the worker and koala-net are measured",
          code("s1-idle-json") == "0" and set(members) == {"worker", "network-helper"}
          and all(m.get("footprintBytes", 0) > 0 and m.get("cpuNanoseconds", 0) > 0 for m in members.values()),
          json.dumps(processes))
    check("W17A AC1 the host figures say what they leave out",
          usage(idle).get("provenance") == "host-observed" and "Virtualization" in processes.get("excludes", ""))
check("W17A AC1 the writable disk's logical size is the configured disk",
      writable(idle).get("logicalBytes") == 1024 * MIB, json.dumps(usage(idle).get("disks")))
filled = stats("s1-filled-json")
grown = writable(filled).get("allocatedBytes", 0) - writable(idle).get("allocatedBytes", 0)
check("W17A AC2 writing 200 MiB in the guest allocates at least 150 MiB more", grown >= 150 * MIB,
      f"grew {grown / MIB:.1f} MiB; {text('cli/fill-disk.out').strip()}")
net = network(stats("s1-net-json"))
check("W17A AC1 the network counts the connections made",
      net.get("available") is True and net.get("openedFlows", 0) >= 1, json.dumps(net))

check("W17A AC3 with nothing running: `No running VMs.`",
      code("table-none") == "0" and text("cli/table-none.out") == "No running VMs.\n", text("cli/table-none.out"))
check("W17A AC3 the table lists the two running VMs, not the stopped one",
      sorted(rows("table-idle")) == ["s1", "s2"], text("cli/table-idle.out"))
check("W17A AC3 the table has its header and says where figures come from",
      text("cli/table-idle.out").startswith("NAME ") and "reported by each guest (not verified)" in text("cli/table-idle.out"))
check("W17A AC3 after one stop, only the running VM", rows("table-one") == ["s2"], text("cli/table-one.out"))
check("W17A AC3 after both stops, nothing", text("cli/table-after.out") == "No running VMs.\n"
      and stats("table-after-json").get("vms") == [], text("cli/table-after.out"))
all_idle = doc("api/all-idle.json")
check("W17A GET /v1/stats returns one view per running VM, by name",
      [v.get("name") for v in all_idle.get("vms", [])] == ["s1", "s2"] and "sampledAt" in all_idle)

blocks = [b for b in text("cli/follow.out").split("\n\n") if b.strip()]
check("W17A AC4 --follow prints a new table every 2 seconds until Ctrl-C (exit 130)",
      code("follow") == "130" and len(blocks) >= 2 and all(b.startswith("NAME ") for b in blocks),
      f"exit {code('follow')}, {len(blocks)} blocks")
lines = [line for line in text("cli/follow-json.out").splitlines() if line.strip()]
parsed = [json.loads(line) for line in lines if line.startswith("{")]
check("W17A AC4 --json --follow prints one JSON object per line",
      code("follow-json") == "130" and len(parsed) >= 2 and len(parsed) == len(lines)
      and all("vms" in p for p in parsed), f"exit {code('follow-json')}, {len(lines)} lines")
details = [b for b in text("cli/follow-s2.out").split("\n\n") if b.strip()]
check("W17A AC4 one VM's --follow repeats its details",
      code("follow-s2") == "130" and len(details) >= 2 and all(b.startswith("s2 (") for b in details))

for name in ("s3-stopped-json", "s1-stopped-json"):
    view = stats(name)
    check(f"W17A AC5 a stopped VM has no usage, and the existing keys ({name})",
          code(name) == "0" and view.get("usage") is None and view.get("host") is None
          and view.get("currentRunId") is None and view.get("provenance") == "manager-reservations"
          and guest(view).get("available") is False and guest(view).get("reason") == "the VM is not running"
          and {"vmId", "name", "observedState", "sampledAt"} <= set(view), json.dumps(view))
check("W17A AC5 the reservations are still there while running",
      (idle.get("host") or {}).get("guestMemoryBytes") == 512 * MIB and idle.get("provenance") == "manager-reservations")

for name in ("table-idle", "table-busy", "table-net", "s1-idle", "s1-busy", "s1-net", "s1-stopped", "s3-stopped"):
    check(f"W17A AC7 `{name}` reads cleanly (no escapes, within 100 columns)", readable(name))
details_text = text("cli/s1-net.out")
labels = ["  disk used  ", "allocated of", "shares blocks with the image", "  network    ", "  koala      ",
          "reserved by the manager", "reported by the guest, not verified", "are not included"]
# L12A: on Linux the VM's own line follows.
if LINUX:
    labels.append("  vm         ")
check("W17A AC7 the details name each source", all(label in details_text for label in labels), details_text)
check("W17A AC7 help describes the table", "Without a VM, a table of every running VM" in text("cli/help.out"),
      text("cli/help.out")[:300])

# --- W17B: guest figures -------------------------------------------------------
reported = guest(idle)
check("W17B AC1 the guest's figures are there and marked untrusted",
      reported.get("available") is True and reported.get("provenance") == "guest-reported"
      and reported.get("trusted") is False
      and all(isinstance(reported.get(k), int) for k in ("memoryBytes", "cpuMicroseconds", "processes")),
      json.dumps(reported))
hogged = guest(stats("s1-hogged-json"))
rise = hogged.get("memoryBytes", 0) - reported.get("memoryBytes", 0)
check("W17B AC2 200 MiB held in the guest raises its memory by at least 150 MiB", rise >= 150 * MIB,
      f"rose {rise / MIB:.1f} MiB; {text('cli/hog-memory.out').strip()[-300:]}")
a, b = guest(stats("s1-busy-a-json")), guest(stats("s1-busy-b-json"))
seconds = (when(b["sampledAt"]) - when(a["sampledAt"])).total_seconds() if a.get("sampledAt") and b.get("sampledAt") else 0
rate = (b.get("cpuMicroseconds", 0) - a.get("cpuMicroseconds", 0)) / 1e6 / seconds if seconds > 0 else 0
check("W17B AC2 a busy loop uses at least 0.5 s of CPU per second", rate >= 0.5, f"{rate:.2f} s/s over {seconds:.1f} s")
busy_row = next((line for line in text("cli/table-busy.out").splitlines() if line.startswith("s1 ")), "")
percent = busy_row.split()[1] if len(busy_row.split()) > 1 else "-"
check("W17B AC2 the table shows at least 50% CPU for it",
      percent.endswith("%") and float(percent[:-1]) >= 50, busy_row)
check("W17B AC2 the details show the guest's CPU as a percentage",
      re.search(r"s CPU \(\d+\.\d%\)", text("cli/s1-busy.out")) is not None, text("cli/s1-busy.out"))
check("W17B the busy exec ran to its end", code("busy") == "0", text("cli/busy.err"))
check("W17B after a manager restart the worker still answers",
      guest(stats("s2-restart-json")).get("available") is True, json.dumps(stats("s2-restart-json").get("guest")))
check("W17B AC6 a stopped VM's view is unchanged", guest(stats("s3-stopped-json")).get("available") is False)
check("W17B stopping a VM that answered statistics still works",
      code("stop-s1") == "0" and code("stop-s2") == "0", text("cli/stop-s1.err") + text("cli/stop-s2.err"))

# --- W17C: network bytes -------------------------------------------------------
download = text("probes/download.txt").split()
check("W17C the host downloaded 20 MiB from the guest's httpd",
      download[:1] == ["200"] and int(download[1]) == 20 * MIB if len(download) == 2 else False, str(download))
check("W17C AC1 koala-net counted at least 20 MiB sent by the guest",
      net.get("guestSentBytes", 0) >= 20 * MIB and net.get("guestReceivedBytes", 0) > 0, json.dumps(net))
net_row = next((line for line in text("cli/table-net.out").splitlines() if line.startswith("s1 ")), "")
check("W17C AC1 the table shows it under NET I/O", "MiB" in " ".join(net_row.split()[-3:]), net_row)
check("W17C the details show received and sent bytes", " received, " in text("cli/s1-net.out")
      and " sent; " in text("cli/s1-net.out"))
restarted = network(stats("s1-restart-json"))
check("W17C after a manager restart the rebuilt session counts again",
      restarted.get("available") is True and "guestSentBytes" in restarted, json.dumps(restarted))

# --- general -----------------------------------------------------------------------
# A Linux run's container holds only this run's processes.
strays = [line for line in text("strays-after.txt").splitlines() if LINUX or "koala-w17-" in line]
check("no worker or network helper of this run left running", not strays, str(strays))

passed = sum(RESULTS)
print(f"RESULT {passed} passed, {len(RESULTS) - passed} failed")
sys.exit(0 if all(RESULTS) else 1)
