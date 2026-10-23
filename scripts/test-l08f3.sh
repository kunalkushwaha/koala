#!/bin/bash
# L08F3: koala-net, the image extractor and koala-broker are checked against
# their installed identities at each start, as the worker is. In L07G2's
# harness, with the installed manager: the configuration names each helper's
# sha256 identity, equal to the file's; a VM with a network starts; then each
# installed helper is changed by one byte in turn and what starts it must
# refuse (a VM start, an image pull, a broker credential), naming the
# mismatch in the manager's log; restored, each works again. Prints one PASS
# or FAIL line per check and a RESULT line.
#
#   test-l08f3.sh
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init l08f3
lsh_start
lsh_setup >"$OUT/setup.log" 2>&1 || { echo "FAIL setup (see $OUT/setup.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
lsh_user '
  PIN=$(cat pin)
  payload/bin/koala system install --registry-leaf-sha256 $PIN >install.log 2>&1
  CONFIG=$(systemctl --user show -p ExecStart --value koala-manager.service | sed -n "s/.*--config \([^ ;]*\).*/\1/p")
  echo "$CONFIG" >config-path.txt; cp "$CONFIG" config.json
  K() { payload/bin/koala --socket $XDG_RUNTIME_DIR/koala/manager.sock "$@"; }
  REG=$(cat registry)
  field() { python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get(sys.argv[2],\"\"))" "$CONFIG" "$1"; }
  # (No braces: systemd-run, which runs this, substitutes them.)
  for f in imageExtractor networkHelper brokerHelper; do
    path=$(field $f); id=$(field "$f"Identifier); [ -n "$id" ] || id=none
    echo "$f $id sha256:$(sha256sum "$path" | cut -d" " -f1)" >>identities.txt
  done
  # The manager'"'"'s stderr is its log file (the unit'"'"'s StandardError=append:), beside its config.
  LOG=$(dirname "$CONFIG")/logs/manager.log
  log_mark() { wc -l <"$LOG"; }
  log_since() { tail -n +$(($1 + 1)) "$LOG"; }
  tamper() { cp -p "$1" "$1.orig"; chmod u+w "$1"; printf x >>"$1"; }
  restore() { mv -f "$1.orig" "$1"; }

  K create net --image $REG/tools/busybox:v1 --mode environment --cpus 1 --memory 512 --disk 1024 --wait >/dev/null 2>&1
  K start net --wait >start-before.out 2>&1; echo $? >start-before.exit
  K stop net --wait >/dev/null 2>&1

  NET=$(field networkHelper); tamper "$NET"; mark=$(log_mark)
  K start net --wait >start-tampered.out 2>&1; echo $? >start-tampered.exit
  log_since $mark >start-tampered.log
  K inspect --json net >inspect-tampered.json 2>&1
  sqlite3 "$(field stateRoot)/state.sqlite3" "select kind, state, error_code, result_json from operations order by rowid desc limit 2" >ops-tampered.txt 2>&1
  restore "$NET"
  K start net --wait >start-restored.out 2>&1; echo $? >start-restored.exit
  K stop net --wait >/dev/null 2>&1

  EXTRACTOR=$(field imageExtractor); tamper "$EXTRACTOR"; mark=$(log_mark)
  K image pull $REG/tools/probes:v1 --wait --json >pull-tampered.out 2>&1; echo $? >pull-tampered.exit
  log_since $mark >pull-tampered.log; restore "$EXTRACTOR"
  K image pull $REG/tools/probes:v1 --wait --json >pull-restored.out 2>&1; echo $? >pull-restored.exit

  BROKER=$(field brokerHelper); tamper "$BROKER"; mark=$(log_mark)
  printf "l08f3-value-0123456789" | K credential set l08f3-key --value-stdin >cred-tampered.out 2>&1; echo $? >cred-tampered.exit
  log_since $mark >cred-tampered.log; restore "$BROKER"
  printf "l08f3-value-0123456789" | K credential set l08f3-key --value-stdin >cred-restored.out 2>&1; echo $? >cred-restored.exit
  echo "$LOG" >log-path.txt; cp "$LOG" manager-log.txt 2>/dev/null
' >"$OUT/user.log" 2>&1
docker exec "$NAME" bash -c 'cd /home/koala-test && tar -cf - log-path.txt manager-log.txt identities.txt config-path.txt config.json inspect-tampered.json ops-tampered.txt start-*.* pull-*.* cred-*.* 2>/dev/null' \
  | tar -xf - -C "$OUT" 2>/dev/null
python3 -I - "$OUT" <<'PY'
import json, os, sys
out = sys.argv[1]
passed = failed = 0
def read(name):
    path = os.path.join(out, name)
    return open(path, errors="replace").read().strip() if os.path.exists(path) else ""
def check(ok, label, detail=""):
    global passed, failed
    print(("PASS " if ok else "FAIL ") + label + ("" if ok or not detail else f" -- {detail[:300]}"))
    passed += ok; failed += not ok
rows = [l.split() for l in read("identities.txt").splitlines()]
check(len(rows) == 3 and all(r[1] == r[2] for r in rows),
      "the configuration names each helper's identity, and it is the installed file's", str(rows))
check(read("start-before.exit") == "0", "a VM with a network starts", read("start-before.out"))
mismatch = "does not match its installed identity"
check(read("start-tampered.exit") != "0" and mismatch in read("start-tampered.log"),
      "a changed koala-net is refused at start, and the log names the mismatch",
      read("start-tampered.out") + " | " + read("start-tampered.log")[-300:])
check(read("start-restored.exit") == "0", "restored, koala-net starts again", read("start-restored.out"))
pulled = read("pull-tampered.out")
check(read("pull-tampered.exit") != "0" and "IMAGE_PREPARATION_FAILED" in pulled and mismatch in pulled,
      "a changed extractor is refused: the pull fails, naming the mismatch", pulled)
check(read("pull-restored.exit") == "0", "restored, the image pulls", read("pull-restored.out"))
check(read("cred-tampered.exit") != "0" and mismatch in read("cred-tampered.log"),
      "a changed koala-broker is refused at start, and the log names the mismatch",
      read("cred-tampered.out") + " | " + read("cred-tampered.log")[-300:])
check(read("cred-restored.exit") == "0", "restored, the broker stores the credential", read("cred-restored.out"))
print(f"RESULT {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
