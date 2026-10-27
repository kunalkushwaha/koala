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
rows = audit_rows("state-d1.sqlite3")
default = retention_of(rows, "vm.created", "d1-default")
ninety = retention_of(rows, "vm.created", "d1-ninety")
check("W08D1 AC2 a row written under the default expires after 30 days",
      default is not None and abs(default - 30 * DAY) < 2, str(default))
check("W08D1 AC1 a row written under audit 90 expires after 90 days",
      ninety is not None and abs(ninety - 90 * DAY) < 2, str(ninety))

# --- general ---------------------------------------------------------------
strays = [line for line in text("strays-after.txt").splitlines() if "koala-w08d-" in line]
check("no worker or network helper of this run left running", not strays, str(strays))

passed = sum(RESULTS)
print(f"RESULT {passed} passed, {len(RESULTS) - passed} failed")
sys.exit(0 if all(RESULTS) else 1)
