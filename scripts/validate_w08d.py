#!/usr/bin/env python3
"""W08D: checks the evidence of scripts/test-w08d.sh.

One PASS or FAIL line per check, then a RESULT line; exit 1 on any FAIL.
"""
import json
import sqlite3
import sys
from datetime import datetime
from pathlib import Path

EVIDENCE = Path(sys.argv[1])
RESULTS = []


def check(name, ok, detail=""):
    RESULTS.append(ok)
    print(f"{'PASS' if ok else 'FAIL'} {name}" + (f": {detail}" if detail and not ok else ""))


def text(path):
    try:
        return (EVIDENCE / path).read_text()
    except OSError:
        return ""


def json_file(path):
    try:
        return json.loads(text(path))
    except ValueError:
        return None


def when(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def audit_rows(database):
    path = EVIDENCE / database
    if not path.exists():
        return []
    connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    connection.row_factory = sqlite3.Row
    rows = connection.execute(
        "SELECT a.*, v.name AS vm_name FROM audit_events a LEFT JOIN vms v ON v.id = a.vm_id "
        "ORDER BY a.sequence").fetchall()
    connection.close()
    return [dict(row) for row in rows]


def retention_of(rows, kind, vm_name):
    for row in rows:
        if row["kind"] == kind and row["vm_name"] == vm_name:
            return (when(row["retain_until"]) - when(row["recorded_at"])).total_seconds()
    return None


DAY = 86_400
KNOWN_REASONS = ["host-address", "prohibited-prefix", "protected-prefix", "non-global-unicast",
                 "internet-disabled", "broker-port", "unsupported-protocol", "unsupported-ipv6",
                 "route-uncertain", "stale-route-revision", "malformed-address", "active-flow-limit",
                 "pending-dial-limit", "broker-unavailable", "guest-unreachable", "listener-error"]

# --- W08D1 ---------------------------------------------------------------
for name, message in [("bad-zero", "audit.retentionDays (1 to 365 days)"),
                      ("bad-366", "audit.retentionDays (1 to 365 days)"),
                      ("bad-string", "audit.retentionDays (1 to 365 days)"),
                      ("bad-key", "unknown field audit.keepForever")]:
    exit_code = text(f"refused-{name}.exit").strip()
    log = text(f"refused-{name}.log")
    check(f"W08D1 AC3 {name}: the manager refuses to start (exit 2)", exit_code == "2", exit_code)
    check(f"W08D1 AC3 {name}: the log names the key", message in log, log.strip()[-200:])
    check(f"W08D1 AC3 {name}: nothing listens", text(f"refused-{name}.socket").strip() == "no")


def retention(name):
    report = json_file(f"cli/{name}.out") or {}
    return (report.get("manager") or {}).get("retention") or {}


check("W08D1 AC2 default: 720 audit hours, 24 log hours",
      retention("info-default-json") == {"auditHours": 720, "completedLogHours": 24},
      str(retention("info-default-json")))
check("W08D1 AC2 logs at 2160 hours, no audit: 2160 audit hours",
      retention("info-logs-2160-json") == {"auditHours": 2160, "completedLogHours": 2160},
      str(retention("info-logs-2160-json")))
check("W08D1 AC4 audit 90 days: --json reports 2160 audit hours, 24 log hours",
      retention("info-audit-90-json") == {"auditHours": 2160, "completedLogHours": 24},
      str(retention("info-audit-90-json")))
info = text("cli/info-audit-90.out").splitlines()
check("W08D1 AC4 system info reads 'events     kept 90 days'", "  events     kept 90 days" in info, str(info))
check("W08D1 AC4 the events line is within 100 columns",
      all(len(line) <= 100 for line in info if line.startswith("  events")))
# L13: from the final copy. Audit rows are made from completed operations
# by their own producer, a moment after `create --wait` returns, so the copy
# taken just after it may not hold d1-ninety's yet. A row's expiry is fixed
# when it is written.
rows = audit_rows("state-final.sqlite3")
default = retention_of(rows, "vm.created", "d1-default")
ninety = retention_of(rows, "vm.created", "d1-ninety")
check("W08D1 AC2 a row written under the default expires after 30 days",
      default is not None and abs(default - 30 * DAY) < 2, str(default))
check("W08D1 AC1 a row written under audit 90 expires after 90 days",
      ninety is not None and abs(ninety - 90 * DAY) < 2, str(ninety))

# --- W08D2 -----------------------------------------------------------------
rows3 = audit_rows("state-d3.sqlite3")
d2 = [row for row in rows3 if row["vm_name"] == "d2"]
created = [row for row in d2 if row["kind"] == "vm.created"]
updates = [row for row in d2 if row["kind"] == "spec.updated"]
check("W08D2 AC1 vm.created carries a grants digest",
      len(created) == 1 and (created[0]["grant_digest"] or "").startswith("sha256:"), str(created))
check("W08D2 AC2 two spec.updated rows, exactly once each across the restart", len(updates) == 2, str(updates))
if len(updates) == 2 and created:
    port, resources = updates
    check("W08D2 AC2 the port update: grants-changed, generation 2, a new digest",
          port["transition"] == "grants-changed" and port["count"] == 2
          and port["grant_digest"] != created[0]["grant_digest"], str(port))
    check("W08D2 AC2 the resources update: grants-unchanged, generation 3, the same digest",
          resources["transition"] == "grants-unchanged" and resources["count"] == 3
          and resources["grant_digest"] == port["grant_digest"], str(resources))
failed = [row for row in d2 if row["kind"] == "operation.failed" and row["transition"] == "vm.spec"]
check("W08D2 AC3 the update while running is operation.failed, not spec.updated",
      len(failed) == 1 and len(updates) == 2, str(failed))
events_text = text("cli/events-d2.out").splitlines()
spec_lines = [line for line in events_text if " spec.updated " in line]
check("W08D2 AC4 koala events shows spec.updated with grants=sha256:…",
      len(spec_lines) == 2 and all("grants=sha256:" in line and "transition=grants-" in line for line in spec_lines),
      str(spec_lines))
json_events = [json.loads(line) for line in text("cli/events-d2-json.out").splitlines() if line.startswith("{")]
created_json = [e for e in json_events if e.get("kind") == "vm.created"]
check("W08D2 AC4 --json vm.created keeps its fields and adds grantDigest",
      bool(created_json) and {"sequence", "recordedAt", "kind", "vmId", "operationId"} <= set(created_json[0])
      and created_json[0].get("grantDigest", "").startswith("sha256:"), str(created_json[:1]))

# --- W08D3 -----------------------------------------------------------------
probe = text("cli/probe-d3.out").split()
attempts = len(probe) // 2
refused = sum(1 for status in probe[1::2] if status != "0")
check("W08D3 every guest attempt failed", attempts >= 20 and refused == attempts, f"{refused}/{attempts}")
denied = [row for row in d2 if row["kind"] == "flow.denied"]
reasons = {row["transition"].split(".", 2)[2] for row in denied if row["transition"]}
ports = {row["transition"].split(".", 2)[1] for row in denied if row["transition"]}
check("W08D3 AC1 flow.denied rows for the VM, with its run", bool(denied)
      and all(row["vm_id"] and row["run_id"] for row in denied), str(denied[:2]))
tcp = [row["transition"].split(".", 2) for row in denied if row["transition"].startswith("tcp.")]
tcp_ports = {port for _, port, _ in tcp}
tcp_reasons = {reason for _, _, reason in tcp}
lan = text("host-lan.txt").strip()
check("W08D3 AC1 tcp rows for the ports tried (22, 80, and 9 on the host's LAN address)",
      {"22", "80"} <= tcp_ports and (lan == "none" or "9" in tcp_ports), f"tcp ports {tcp_ports}")
check("W08D3 AC1 the tcp rows' reasons are destination classes",
      tcp_reasons <= {"host-address", "prohibited-prefix", "protected-prefix", "non-global-unicast",
                      "internet-disabled"} and len(tcp_reasons) >= 2, f"tcp reasons {tcp_reasons}")
check("W08D3 every row's reason is a known class or unclassified",
      reasons <= set(KNOWN_REASONS) | {"unclassified"}, str(reasons))
total = sum(row["count"] or 0 for row in denied)
check("W08D3 AC2 the counts cover every attempt", total >= attempts, f"{total} < {attempts}")
check("W08D3 AC2 rows stay bounded: at most 4 per reason for a run under 2 minutes",
      len(denied) <= len(reasons) * 4, f"{len(denied)} rows, {len(reasons)} reasons")
running = [json.loads(line) for line in text("cli/events-d3-running.out").splitlines() if line.startswith("{")]
running_total = sum(e.get("count", 0) for e in running if e.get("kind") == "flow.denied")
check("W08D3 AC3 stopping the VM writes the pending counts", total > running_total, f"{running_total} -> {total}")
# The probe's own command line (the executions table) names the addresses;
# the claim is about audit rows.
audit_text = "\n".join(json.dumps(row) for row in rows3)
addresses = [t.split(":")[0] for t in text("d3-targets.txt").split()]
check("W08D3 AC5 no probed address in any audit row", bool(rows3) and not any(a in audit_text for a in addresses),
      str([a for a in addresses if a in audit_text]))
denied_lines = [line for line in events_text if " flow.denied " in line]
check("W08D3 AC6 koala events labels the refusal denied=",
      bool(denied_lines) and all(" denied=" in line and " count=" in line and "transition=" not in line
                                 for line in denied_lines),
      str(denied_lines[:2]))

# --- W08D4 -----------------------------------------------------------------
# L11: a Linux run (platform.txt) reads the journal, as its user, with the
# guide's command (journalctl -t koala-audit); a Mac run, the unified log.
LINUX = text("platform.txt").strip() == "linux"
messages = []
journal = []
for line in text("journal.ndjson" if LINUX else "unified-log.ndjson").splitlines():
    try:
        entry = json.loads(line)
    except ValueError:
        continue
    if LINUX and entry.get("SYSLOG_IDENTIFIER") == "koala-audit":
        journal.append(entry)
        message = entry.get("MESSAGE", "")
        messages.append(message if isinstance(message, str) else bytes(message).decode(errors="replace"))
    elif not LINUX and entry.get("subsystem") == "dev.koala" and entry.get("category") == "audit":
        messages.append(entry.get("eventMessage", ""))
if LINUX:
    check("L11 the user reads the journal without root (journalctl -t koala-audit)",
          text("journal.exit").strip() == "0" and text("journal-guide.exit").strip() == "0" and bool(messages),
          f"exit {text('journal.exit').strip()}, {len(messages)} lines: {text('journal.err').strip()[:200]}")
    uid = text("uid.txt").strip()
    check("L11 each line is the user's manager's (its uid, koala-manager.service)",
          bool(journal) and all(e.get("_UID") == uid and e.get("_SYSTEMD_USER_UNIT") == "koala-manager.service"
                                for e in journal),
          str({(e.get("_UID"), e.get("_SYSTEMD_USER_UNIT")) for e in journal}))
    check("W08D4 AC1 the journal has this run's audit lines", bool(messages), f"{len(messages)} lines")
else:
    check("W08D4 AC1 the unified log has this run's audit lines, readable (no <private>)",
          bool(messages) and not any("<private>" in m for m in messages), f"{len(messages)} lines")
mirrored = []
for message in messages:
    try:
        mirrored.append(json.loads(message))
    except ValueError:
        pass
final = audit_rows("state-final.sqlite3")
by_id = {row["id"]: row for row in final}
ids = [m["id"] for m in mirrored if "id" in m]
ours = [i for i in ids if i in by_id]
first = min((by_id[i]["sequence"] for i in ours), default=None)
expected = [row["id"] for row in final if first is not None and row["sequence"] >= first]
check("W08D4 AC1 every row from the first mirrored one is in the unified log",
      first is not None and set(expected) <= set(ours), f"missing {len(set(expected) - set(ours))} of {len(expected)}")
check("W08D4 AC2 across manager restarts, no row is written twice", len(ours) == len(set(ours)),
      f"{len(ours) - len(set(ours))} repeated")
# L11A: only audit lines carry the tag (no libdispatch or other line in it).
check("L11A every audit line is one JSON event (an id, or an event-gap)",
      bool(messages) and len(mirrored) == len(messages)
      and all(isinstance(m, dict) and ("id" in m or m.get("event") == "event-gap") for m in mirrored),
      str([m for m in messages if not m.startswith("{")][:3]))
check("W08D4 AC1 lines match their rows (kind, sequence)",
      all(by_id[m["id"]]["kind"] == m.get("kind") and by_id[m["id"]]["sequence"] == m.get("sequence")
          for m in mirrored if m.get("id") in by_id))

# --- L11: W08D1 through the Linux installer ---------------------------------
if LINUX:
    after = json_file("config/after-upgrade.json") or {}
    before = json_file("config/before-upgrade.json") or {}
    check("L11 W08D1 the upgrade install succeeded", text("install-upgrade.exit").strip() == "0",
          text("install-upgrade.log").strip()[-300:])
    check("L11 W08D1 the upgrade kept audit.retentionDays 90 in manager.json",
          before.get("audit") == {"retentionDays": 90} and after.get("audit") == {"retentionDays": 90},
          f"before {before.get('audit')}, after {after.get('audit')}")
    upgraded = text("cli/info-after-upgrade.out").splitlines()
    check("L11 W08D1 after the upgrade, system info reads 'events     kept 90 days'",
          "  events     kept 90 days" in upgraded, str(upgraded))
    check("L11 W08D1 after the upgrade, --json reports 2160 audit hours",
          retention("info-after-upgrade-json") == {"auditHours": 2160, "completedLogHours": 24},
          str(retention("info-after-upgrade-json")))

# --- L11A: the tag is the audit sink's, not the process's ------------------
# syslogProbe wrote {"probe":NONCE} through the sink and "plain NONCE" with
# syslog(3), as libdispatch does; probe.ndjson is the journal's entries for it.
if LINUX:
    nonce = text("probe-nonce.txt").strip()
    probe = {}
    for line in text("probe.ndjson").splitlines():
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        message = entry.get("MESSAGE", "")
        message = message if isinstance(message, str) else bytes(message).decode(errors="replace")
        if nonce and nonce in message:
            probe["sink" if message.startswith("{") else "plain"] = entry.get("SYSLOG_IDENTIFIER")
    check("L11A the probe ran (exit 0)", text("probe.exit").strip() == "0", text("probe.log").strip()[-300:])
    check("L11A the sink's line has the identifier koala-audit", probe.get("sink") == "koala-audit", str(probe))
    check("L11A the same process's syslog(3) line keeps its own identifier",
          "plain" in probe and probe["plain"] not in (None, "koala-audit"), str(probe))

# --- general ---------------------------------------------------------------
# A Linux run's container holds only this run's processes.
strays = [line for line in text("strays-after.txt").splitlines() if LINUX or "koala-w08d-" in line]
check("no worker or network helper of this run left running", not strays, str(strays))

passed = sum(RESULTS)
print(f"RESULT {passed} passed, {len(RESULTS) - passed} failed")
sys.exit(0 if all(RESULTS) else 1)
