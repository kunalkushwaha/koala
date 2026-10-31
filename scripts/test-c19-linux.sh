#!/bin/bash
# C19 (#272): a short command's output is never lost. On a KVM Linux host,
# through the installed, systemd-managed manager in the whole-manager harness
# (linux_system_harness.sh), as the user with the real CLI: ROUNDS rounds of
# four `koala run` jobs at once, each the L16 command that lost its output
# (2000 lines and `logs-ok`, about 16 ms) or a one-line echo. Every run must
# exit 0 and print exactly its output.
# Prints one PASS or FAIL line per check and a RESULT line.
#
#   test-c19-linux.sh [ROUNDS]   (LSH_BUILD_DIR, LSH_NET choose the build)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
ROUNDS="${1:-15}"
lsh_init c19-linux "" ""
lsh_start
lsh_setup

lsh_user "
  PIN=\$(cat pin); REGISTRY=\$(cat registry); IMAGE=\$REGISTRY/tools/busybox:v1
  K=payload/bin/koala
  \$K system install --registry-leaf-sha256 \$PIN
  CONFIG=\$(find ~/.config ~/.local -name manager.json | head -1)
  python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)' \"\$CONFIG\" \"\$PIN\"
  systemctl --user restart koala-manager.service
  for i in \$(seq 100); do [ -S \$XDG_RUNTIME_DIR/koala/manager.sock ] && break; sleep 0.2; done
  mkdir -p runs
  LOOP='i=0; while [ \$i -lt 2000 ]; do echo line-\$i; i=\$((i+1)); done; echo logs-ok'
  for r in \$(seq $ROUNDS); do
    for j in 1 2 3 4; do
      if [ \$j -le 2 ]; then CMD=\"\$LOOP\"; KIND=loop; else CMD='echo one-line'; KIND=line; fi
      ( \$K run --rm --image \$IMAGE --cpus 1 --memory 256 --disk 1024 -- /bin/sh -c \"\$CMD\" \
          >runs/\$r-\$j-\$KIND.out 2>runs/\$r-\$j-\$KIND.err; echo \$? >runs/\$r-\$j-\$KIND.code ) &
    done
    wait
  done
  tar -C runs -cf - . >runs.tar
" >"$OUT/cli.log" 2>&1
docker exec "$NAME" cat /home/koala-test/runs.tar >"$OUT/runs.tar" 2>>"$OUT/setup.log"
mkdir -p "$OUT/runs" && tar -C "$OUT/runs" -xf "$OUT/runs.tar" 2>>"$OUT/setup.log"
lsh_collect

python3 -I - "$OUT" "$ROUNDS" <<'PY' | tee "$OUT/validation.txt"
import os, sys
out, rounds = sys.argv[1], int(sys.argv[2])
runs = os.path.join(out, "runs")
loop = "".join(f"line-{i}\n" for i in range(2000)) + "logs-ok\n"
checks, bad = [], {"exit": [], "loop": [], "line": []}
def read(path):
    try: return open(path).read()
    except OSError: return None
total = 0
for r in range(1, rounds + 1):
    for j, kind in [(1, "loop"), (2, "loop"), (3, "line"), (4, "line")]:
        base = os.path.join(runs, f"{r}-{j}-{kind}")
        total += 1
        code = (read(base + ".code") or "").strip()
        if code != "0":
            bad["exit"].append(f"{r}-{j} exit {code!r}: {(read(base + '.err') or '')[-200:]}")
        want = loop if kind == "loop" else "one-line\n"
        got = read(base + ".out")
        if got != want:
            bad[kind].append(f"{r}-{j}: {0 if got is None else len(got)} bytes")
def check(ok, label, detail=""): checks.append((bool(ok), label, detail))
check(total == rounds * 4, f"{rounds * 4} runs were made", str(total))
check(not bad["exit"], "every run exits 0", "; ".join(bad["exit"][:5]))
check(not bad["loop"], "every 2000-line run prints all 2001 lines, in order", "; ".join(bad["loop"][:5]))
check(not bad["line"], "every one-line run prints its line", "; ".join(bad["line"][:5]))
failed = [c for c in checks if not c[0]]
for ok, label, detail in checks:
    print(("PASS " if ok else "FAIL ") + label + (f" -- {detail}" if detail and not ok else ""))
print(f"RESULT {len(checks) - len(failed)} passed, {len(failed)} failed")
PY
grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation.txt"
