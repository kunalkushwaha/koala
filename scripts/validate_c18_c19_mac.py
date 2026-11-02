#!/usr/bin/env python3
"""C18 (#273) and C19 (#277) on macOS: validates test-c18-c19-mac.sh's
evidence. One PASS/FAIL line per check, INFO lines, then a RESULT line."""
import os
import sys

E = sys.argv[1]
passed = failed = 0


def check(cond, label, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS {label}")
    else:
        failed += 1
        print(f"FAIL {label}" + (f": {detail}" if detail else ""))


def read(*parts):
    path = os.path.join(E, *parts)
    return open(path, encoding="utf-8", errors="replace").read() if os.path.exists(path) else ""


def ok(name):
    return read("cli", name + ".exit").strip() == "0"


def dirs(name):
    return set(read(name).split())


# 1. preview.16 leaves finished runs' directories (the bug, #270).
left = dirs("rt-p16.txt") - dirs("rt-0.txt")
check(all(ok(n) for n in ("p16-run1", "p16-run2", "kept-create", "kept-start", "kept-stop"))
      and "p16-one" in read("cli", "p16-run1.out") and "p16-two" in read("cli", "p16-run2.out"),
      "preview.16 runs two commands and starts and stops a VM")
check(len(left) >= 3 and read("kept-run.txt").strip() in left,
      f"preview.16 leaves the finished runs' directories ({len(left)})", str(sorted(left)))

# 2. This build: startup removes them; each run's directory goes when it ends.
check(not dirs("rt-new-startup.txt"), "C18: at startup this build removes every finished run's directory",
      read("rt-new-startup.txt")[:300])
check(read("startup-removed.txt").strip() != "", "C18: the manager logs how many it removed",
      read("startup-removed.txt"))
print(f"INFO {read('startup-removed.txt').strip()}")
check(ok("kept-logs") and read("cli", "kept-logs.out").strip() != "",
      "C18: a VM's console from before the upgrade can still be read (logs --serial --run)",
      read("cli", "kept-logs.err")[-300:])
# C18 removes a run's directory once its end is confirmed, which can be just
# after `run --rm` returns (#273); the end of this harness checks none is left.
check(ok("new-run") and "new-one" in read("cli", "new-run.out"), "C18: a `run --rm` command runs and prints",
      read("cli", "new-run.err")[-300:])
lingering = sorted(dirs("rt-after-run.txt") - dirs("rt-before-run.txt"))
print(f"INFO right after `run --rm` returned, its run directory was {'still there' if lingering else 'gone'}"
      + (" (removed once its end is confirmed; checked below)" if lingering else ""))
fresh = read("fresh-run.txt").strip()
check(ok("fresh-start") and ok("fresh-stop") and fresh and fresh not in dirs("rt-fresh-stopped.txt"),
      "C18: a VM's run directory is gone once it stops", f"run {fresh}; left {sorted(dirs('rt-fresh-stopped.txt'))}")
check(ok("fresh-logs") and read("cli", "fresh-logs.out").strip() != "",
      "C18: the stopped VM's console can still be read", read("cli", "fresh-logs.err")[-300:])

# 3. C19: every short command prints its line.
missing = [n for n in range(1, 61)
           if read("c19", f"{n}.exit").strip() != "0" or f"one-line-{n}" not in read("c19", f"{n}.out")]
check(not missing, "C19: 60 short `run --rm` commands, four at a time, each print their line",
      f"{len(missing)} did not: {missing[:10]} {read('c19', f'{missing[0]}.err')[-200:] if missing else ''}")
check(not dirs("rt-end.txt"), "C18: no run directory is left after them", read("rt-end.txt")[:300])
check(not read("strays-after.txt").strip(), "no worker left running", read("strays-after.txt"))
print(f"RESULT: {'PASS' if failed == 0 else 'FAIL'} ({passed}/{passed + failed})")
sys.exit(1 if failed else 0)
