#!/bin/bash
# L08F1: on Linux a VM's share may not reach Koala's secret stores or their
# keys. In L07G2's harness, with the installed manager, `koala create`
# tries a read-only share of each private tree (the files store, the broker's
# credential store, each key directory, the configuration's directory, and a
# parent of them) and must be refused (GRANT_REQUIRED: it overlaps Koala's
# private state); a share of
# an unrelated directory must still be accepted. Prints one PASS or FAIL line
# per check and a RESULT line.
#
#   test-l08f1.sh
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init l08f1
lsh_start
lsh_setup >"$OUT/setup.log" 2>&1 || { echo "FAIL setup (see $OUT/setup.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
lsh_user '
  set -u
  PIN=$(cat pin)
  payload/bin/koala system install --registry-leaf-sha256 $PIN >install.log 2>&1
  CONFIG=$(find ~/.config ~/.local -name manager.json | head -1)
  K() { payload/bin/koala --socket $XDG_RUNTIME_DIR/koala/manager.sock "$@"; }
  # The private trees, from the installed configuration.
  python3 - "$CONFIG" >trees.txt <<"PY"
import json, os, sys
c = json.load(open(sys.argv[1]))
s, b = c.get("secrets") or {}, c.get("brokerCredentials") or {}
trees = [("the files secret store", s.get("root")),
         ("the files store key directory", s.get("key") and os.path.dirname(s["key"])),
         ("the broker credential store", b.get("root")),
         ("the broker key directory", b.get("key") and os.path.dirname(b["key"])),
         ("the configuration directory", os.path.dirname(sys.argv[1])),
         ("a parent of the configuration directory", os.path.dirname(os.path.dirname(sys.argv[1]))),
         ("a parent of the files store key directory (~/.config)",
          s.get("key") and os.path.dirname(os.path.dirname(s["key"])))]
for label, path in trees:
    if path:
        print(f"{label}\t{path}")
PY
  i=0
  while IFS="	" read -r label path; do
    i=$((i+1)); mkdir -p "$path"
    K create share$i --image $(cat registry)/tools/busybox:v1 --mode environment --cpus 1 --memory 512 \
      --disk 1024 --mount "$path:/mnt/x" --wait >case$i.out 2>&1
    echo "$? $label $path" >>results.txt
    K rm share$i >/dev/null 2>&1 || true
  done <trees.txt
  mkdir -p ~/plain-share
  K create plain --image $(cat registry)/tools/busybox:v1 --mode environment --cpus 1 --memory 512 \
    --disk 1024 --mount "$HOME/plain-share:/mnt/x" --wait >plain.out 2>&1
  echo "$?" >plain.exit
  cat trees.txt
' >"$OUT/user.log" 2>&1
docker exec "$NAME" bash -c 'cd /home/koala-test && tar -cf - results.txt plain.exit plain.out case*.out trees.txt 2>/dev/null' \
  | tar -xf - -C "$OUT" 2>/dev/null
python3 -I - "$OUT" <<'PY'
import os, sys
out = sys.argv[1]
passed = failed = 0
def check(ok, label, detail=""):
    global passed, failed
    print(("PASS " if ok else "FAIL ") + label + ("" if ok or not detail else f" -- {detail}"))
    passed += ok; failed += not ok
rows = [l.split(" ", 1) for l in open(os.path.join(out, "results.txt")).read().splitlines()] \
    if os.path.exists(os.path.join(out, "results.txt")) else []
check(len(rows) >= 5, f"the private trees were found in the installed configuration ({len(rows)})")
for index, (code, rest) in enumerate(rows, 1):
    text = open(os.path.join(out, f"case{index}.out")).read()
    # `create --wait` exits 1 with the failed operation's code (the reason
    # stays in the operation record).
    check(code != "0" and "GRANT_REQUIRED" in text, f"a share of {rest} is refused (GRANT_REQUIRED)",
          text.strip()[-200:])
plain = open(os.path.join(out, "plain.exit")).read().strip() if os.path.exists(os.path.join(out, "plain.exit")) else "?"
check(plain == "0", "a share of an unrelated directory is accepted",
      open(os.path.join(out, "plain.out")).read().strip()[:200] if os.path.exists(os.path.join(out, "plain.out")) else "")
print(f"RESULT {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
