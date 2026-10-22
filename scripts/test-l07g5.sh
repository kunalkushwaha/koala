#!/bin/bash
# L07G5: C10C on Linux: a VM's runtime updated and rolled back, with real
# boots, through the installed manager (the shared harness,
# linux_system_harness.sh). Three releases reach the manager by upgrades of
# Koala itself, as on the Mac:
#   .1      0.1.0-linux-amd64.1 (koala-release-2), the first install
#   .2      0.1.0-linux-amd64.2 (koala-release-2), the first upgrade
#   broken  runtime build 3 with its lean kernel replaced by zeros, bundled and
#           signed here with a test key only this payload trusts
# As the user, with the real CLI, a lean VM:
#   create on .1, start, write a guest file, stop
#   update to .2 (koala runtime update), start: .2 runs, the file is there
#   update to broken, start: the boot fails, and the run keeps its reason
#   roll back to .2 (--rollback), start: it boots, the file is there
#   rm; nothing left
# Prints one PASS or FAIL line per check and a RESULT line.
#
#   test-l07g5.sh [RUNTIME_BUILD]   (default .artifacts/runtime-linux/build-3)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init l07g5 "" "${1:-}"
lsh_start
lsh_setup

# The broken release: build 3 with a lean kernel that cannot boot, signed with
# a key made here (never a release key).
docker exec "$NAME" bash -c '
  set -e
  B=/root/broken; mkdir -p $B
  cp -r --sparse=always /runtime-build/. $B/
  head -c 1048576 /dev/zero > $B/lean/vmlinux.container
  /build/debug/koala-runtime key create --key-id l07g5-test --key-directory /root/keys > /root/l07g5-test.json
  /build/debug/koala-runtime bundle --runtime-build $B --version 0.1.0-l07g5-broken --key-id l07g5-test \
    --output /root/release-broken --key-directory /root/keys --repo /src
  chmod 644 /root/l07g5-test.json' >>"$OUT/setup.log" 2>&1 \
  || { echo "FAIL the broken release (see $OUT/setup.log)"; tail -5 "$OUT/setup.log"; echo "RESULT 0 passed, 1 failed"; exit 1; }
lsh_publish /releases/0.1.0-linux-amd64.2 0.1.0-linux-amd64.2 /src/packaging/trust/koala-release-2.json
lsh_publish /root/release-broken 0.1.0-l07g5-broken /root/l07g5-test.json
lsh_payload 0.0.2-l07g5 0.1.0-linux-amd64.2
docker exec "$NAME" bash -c 'cp /root/l07g5-test.json /home/koala-test/ && chown koala-test /home/koala-test/l07g5-test.json'
lsh_payload 0.0.3-l07g5 0.1.0-l07g5-broken /home/koala-test/l07g5-test.json
docker exec "$NAME" bash -c 'for r in /releases/0.1.0-linux-amd64.1 /releases/0.1.0-linux-amd64.2 /root/release-broken; do
    python3 -c "import json,sys;print(json.load(open(sys.argv[1]))[\"runtimes\"][\"lean\"][\"digest\"])" $r/release.json; done' \
  >"$OUT/lean-digests.txt" 2>>"$OUT/setup.log"
read -r LEAN1 LEAN2 BROKEN < <(tr '\n' ' ' <"$OUT/lean-digests.txt")
echo "lean bundles: .1 $LEAN1  .2 $LEAN2  broken $BROKEN" | tee "$OUT/bundles.txt"

# As the user, in a login's systemd session. Each step prints "$ COMMAND", its
# output and "[exit N]".
lsh_user "
  PIN=\$(cat pin); REGISTRY=\$(cat registry)
  run() { echo \"\\\$ \$*\"; \"\$@\"; echo \"[exit \$?]\"; }
  pin() {
    CONFIG=\$(find ~/.config ~/.local -name manager.json | head -1)
    python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)' \"\$CONFIG\" \"\$PIN\"
    systemctl --user restart koala-manager.service
    for i in \$(seq 100); do [ -S \$XDG_RUNTIME_DIR/koala/manager.sock ] && break; sleep 0.2; done
  }
  K=payload/bin/koala
  run payload/bin/koala system install --registry-leaf-sha256 \$PIN; pin
  run \$K create box --image \$REGISTRY/tools/busybox:v1 --mode environment --cpus 1 --memory 512 --disk 1024 --wait
  run \$K start box --wait
  run \$K exec box -- /bin/sh -c 'echo kept > /mark; busybox uname -r'
  run \$K inspect box --json
  run \$K stop box --wait
  run payload-0.0.2-l07g5/bin/koala system install --registry-leaf-sha256 \$PIN; pin
  run \$K runtime update box --bundle $LEAN2 --wait
  run \$K start box --wait
  run \$K exec box -- /bin/sh -c 'busybox cat /mark'
  run \$K inspect box --json
  run \$K stop box --wait
  run payload-0.0.3-l07g5/bin/koala system install --registry-leaf-sha256 \$PIN; pin
  run \$K runtime update box --bundle $BROKEN --wait
  run \$K start box --wait
  run \$K inspect box --json
  run \$K stop box --wait
  run \$K runtime update box --bundle $LEAN2 --rollback --wait
  run \$K start box --wait
  run \$K exec box -- /bin/sh -c 'busybox cat /mark'
  run \$K inspect box --json
  run \$K stop box --wait
  run \$K rm box --wait
  echo '\$ procs stopped'; python3 procs.py stopped; echo '[exit 0]'
" >"$OUT/cli.log" 2>&1
lsh_collect
cat "$OUT/cli.log"

python3 -I - "$OUT" "$LEAN1" "$LEAN2" "$BROKEN" <<'PY' | tee "$OUT/validation.txt"
import json, os, re, sys
out, lean1, lean2, broken = sys.argv[1:5]
steps = []
for chunk in re.split(r"^\$ ", open(os.path.join(out, "cli.log")).read(), flags=re.M)[1:]:
    head, _, rest = chunk.partition("\n")
    steps.append((re.sub(r"^payload[^ ]*/bin/koala ", "koala ", head), rest))
def step(prefix, n=0):
    found = [b for h, b in steps if h.startswith(prefix)]
    return found[n] if n < len(found) else ""
def exit_of(text):
    m = re.search(r"\[exit (\d+)\]", text); return int(m.group(1)) if m else -1
def ok(text): return exit_of(text) == 0
def body(text): return "\n".join(l for l in text.splitlines() if not l.startswith(("[exit", "execution ", "koala: execution ")))
def view(n):
    try:
        value = json.loads(body(step("koala inspect", n)))
        return value.get("vm", value)
    except ValueError:
        return {}
def digest(v): return json.dumps(v).count(lean1), json.dumps(v).count(lean2), json.dumps(v).count(broken)
checks = []
def check(passed, label, detail=""): checks.append((bool(passed), label, detail))
check(ok(step("koala system install")), "the first install (.1) succeeds", step("koala system install")[-300:])
check(ok(step("koala create")) and ok(step("koala start")), "a lean VM is created and starts on .1", step("koala start")[-300:])
check(ok(step("koala exec")), "the guest writes its file", step("koala exec")[-300:])
first = view(0)
check(digest(first)[0] > 0, "the VM's runtime is .1's lean bundle", json.dumps(first)[:400])
check(ok(step("koala system install", 1)), "the upgrade to .2 succeeds", step("koala system install", 1)[-300:])
check(ok(step("koala runtime update")), "koala runtime update selects .2", step("koala runtime update")[-300:])
check(ok(step("koala start", 1)), "the VM boots on .2", step("koala start", 1)[-300:])
check(ok(step("koala exec", 1)) and body(step("koala exec", 1)).strip() == "kept", "the guest's file survived the update",
      step("koala exec", 1)[-300:])
second = view(1)
check(digest(second)[1] > 0, "the VM's runtime is .2's lean bundle", json.dumps(second)[:400])
check(ok(step("koala system install", 2)), "the upgrade to the broken release succeeds (its key is trusted)",
      step("koala system install", 2)[-300:])
check(ok(step("koala runtime update", 1)), "koala runtime update selects the broken bundle", step("koala runtime update", 1)[-300:])
check(exit_of(step("koala start", 2)) != 0, "its boot fails", step("koala start", 2)[-300:])
failed = view(2)
check(failed.get("observedState") in ("Failed", "Stopped") and (failed.get("lastFailure") or {}).get("code"),
      "the failed run keeps its reason", json.dumps({k: failed.get(k) for k in ("observedState", "lastFailure")}))
check(ok(step("koala runtime update", 2)), "koala runtime update --rollback selects .2 again", step("koala runtime update", 2)[-300:])
check(ok(step("koala start", 3)), "the VM boots again after the rollback", step("koala start", 3)[-300:])
check(ok(step("koala exec", 2)) and body(step("koala exec", 2)).strip() == "kept",
      "the guest's file survived the failed boot and the rollback", step("koala exec", 2)[-300:])
third = view(3)
check(digest(third)[1] > 0, "the VM's runtime is .2's lean bundle again", json.dumps(third)[:400])
check(ok(step("koala rm")), "the VM is removed", step("koala rm")[-300:])
check([l for l in body(step("procs stopped")).splitlines() if l.strip()] == [], "nothing names a hypervisor directory",
      step("procs stopped"))
failed_checks = [c for c in checks if not c[0]]
for passed, label, detail in checks:
    print(("PASS " if passed else "FAIL ") + label + (f" -- {detail!r}" if detail and not passed else ""))
print(f"RESULT {len(checks) - len(failed_checks)} passed, {len(failed_checks)} failed")
PY
grep -q "^RESULT [1-9][0-9]* passed, 0 failed" "$OUT/validation.txt"
