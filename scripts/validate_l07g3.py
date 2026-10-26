#!/usr/bin/env python3
"""L07G3: the PASS or FAIL lines of l07g3_driver.py's checks, and a RESULT
line. A failing check that its case's `knownGap` names (as S04A2A's manifest
does, for a deferred task) is printed as KNOWN-GAP and not counted as a
failure; a known gap that now passes is printed too, so the gap task can be
closed.

  validate_l07g3.py MANIFEST CHECKS_JSONL
"""
import json
import sys

manifest = json.load(open(sys.argv[1]))
checks = [json.loads(line) for line in open(sys.argv[2]) if line.strip()]
gaps = {}
for index, case in enumerate(manifest["cases"], 1):
    if case.get("knownGap"):
        gaps[f"{index:02d}"] = case["knownGap"]
passed = failed = known = 0
notes = []
for item in checks:
    number = item["case"][:2]
    gap = gaps.get(number)
    if gap and item["label"] in gap["checks"]:
        if item["ok"]:
            notes.append(f"KNOWN-GAP [{item['case']}] {item['label']}: now passes in this case ({gap['task']})")
        else:
            known += 1
            print(f"KNOWN-GAP [{item['case']}] {item['label']} ({gap['task']})")
            continue
    if item["ok"]:
        passed += 1
        print(f"PASS [{item['case']}] {item['label']}")
    else:
        failed += 1
        print(f"FAIL [{item['case']}] {item['label']} -- {item['detail']}")
for note in notes:
    print(note)
print(f"RESULT {passed} passed, {failed} failed, {known} known gaps")
