#!/usr/bin/env python3
"""Reruns every W03 child's independent validator against its final evidence.

Validators that check the current state schema run against today's fresh
regression evidence (the newest directory); the rest run against the
evidence recorded in their task records.
"""
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FIXTURE = "bin/koala-job-volume-success-fixture"


def newest(task):
    directories = sorted((ROOT / ".artifacts" / task / "evidence").glob("2*"))
    return directories[-1] if directories else None


def recorded(task, stamp):
    return ROOT / ".artifacts" / task / "evidence" / stamp


CASES = [
    ("W03A", "w03a", lambda e: [e, ROOT], "newest"),
    ("W03B", "w03b", lambda e: [e, ROOT], "newest"),
    ("W03C1", "w03c1", lambda e: [e, ROOT], "newest"),
    ("W03C2B", "w03c2b", lambda e: [e], "newest"),
    # The fresh success run is nested in the newest B2B evidence.
    ("W03C2C2B2A", "w03c2c2b2b", lambda e: [e / "b2a-regression", e / FIXTURE], "newest"),
    ("W03C2C2B2B", "w03c2c2b2b", lambda e: [e, e / FIXTURE], "newest"),
    # The fresh sandboxed disruption run is nested in the newest C3B evidence.
    ("W03C2C3A", "w03c2c3b", lambda e: [e / "c3a-regression", e / FIXTURE], "newest"),
    ("W03C2C3B", "w03c2c3b", lambda e: [e, e / FIXTURE], "newest"),
    ("W03C2C3C", "w03c2c3c", lambda e: [e, e / FIXTURE], "newest"),
    ("W03C2C3D", "w03c2c3d", lambda e: [e, e / FIXTURE],
     "20261004T055525Z-0353045c-6c04-4432-a4ee-81d9011267cb"),
    ("W03C2C3E", "w03c2c3e", lambda e: [e], "newest"),
    ("W03C2C3F", "w03c2c3f", lambda e: [e], "newest"),
]


def main():
    failures = 0
    for name, task, arguments, which in CASES:
        evidence = newest(task) if which == "newest" else recorded(task, which)
        if evidence is None or not evidence.is_dir():
            print(f"{name}: MISSING evidence"); failures += 1; continue
        result = subprocess.run(
            [sys.executable, str(ROOT / "scripts" / f"validate_{name.lower()}.py"),
             *map(str, arguments(evidence))],
            capture_output=True, text=True, cwd=ROOT)
        line = (result.stdout.strip().splitlines() or result.stderr.strip().splitlines()
                or ["no output"])[-1]
        print(f"{name}: {'PASS' if result.returncode == 0 else 'FAIL'} "
              f"{evidence.name[:32]} {line}")
        failures += result.returncode != 0
    print(f"consolidated: {len(CASES) - failures}/{len(CASES)} validators passed")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
