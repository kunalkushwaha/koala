#!/bin/bash
# C15 (#249): VM disks after a hard stop, on a KVM Linux host, through the
# installed, systemd-managed manager in the whole-manager harness
# (linux_system_harness.sh). Phases:
#   1. preview.16 (the archive; unjournaled disks) installed: a lean VM `old`
#      with a volume, marked; and the old worker with a full disk, for
#      comparison (`oldfull`: a command whose result can't be written);
#   2. this build installed over it (an upgrade): `old` starts and reads its
#      marks (a disk made before still works);
#   3. new disks and volumes: journaled and clean, exactly their capacity,
#      their journal's zeros not allocated, their UUIDs unique and matching;
#   4. a full disk: a command whose result can't be written ends lost at once,
#      the worker stopping the VM (Failed); started again, with space freed,
#      it runs commands;
#   5. hard stops during heavy writes: 20 rounds on `fresh` (its worker or its
#      hypervisor killed), then 10 on `old` (no journal), for comparison. After
#      each kill, e2fsck checks a copy of each disk as the guest will find it
#      (journaled: after replaying its journal, as the guest kernel does); then
#      the VM starts, runs a command and stops, and its disks are checked again.
# Prints the validator's PASS or FAIL lines and its RESULT line.
#
#   test-c15-linux.sh [PREVIEW_ARCHIVE_DIR [RELEASE [RUNTIME_BUILD]]]
#     (defaults ~/koala-preview/koala-0.1.0-preview.16,
#      .artifacts/release-linux/0.1.0-linux-amd64.1, .artifacts/runtime-linux/build-3)
set -uo pipefail
. "$(dirname -- "$0")/linux_system_harness.sh"
PREVIEW="${1:-$HOME/koala-preview/koala-0.1.0-preview.16}"
[ -x "$PREVIEW/libexec/koala/koala-manager" ] || { echo "FAIL no preview archive at $PREVIEW"; echo "RESULT 0 passed, 1 failed"; exit 1; }
lsh_init c15-linux "${2:-}" "${3:-}"
lsh_start
lsh_setup

# payload-old: preview.16's programs, naming the harness's release.
docker cp "$PREVIEW" "$NAME:/home/koala-test/payload-old" >/dev/null
docker exec "$NAME" bash -c '
  set -e
  P=/home/koala-test/payload-old; rm -f $P/share/koala/install.json
  (cd $P && python3 - "$(cat /home/koala-test/reference)" <<PY
import hashlib, json, os, sys
trust = json.load(open("/src/packaging/trust/koala-release-1.json"))
trust.update(json.load(open("/src/packaging/trust/koala-release-2.json")))
files = {}
for d, _, names in os.walk("."):
    for n in names:
        p = os.path.join(d, n)[2:]
        files[p] = hashlib.sha256(open(p, "rb").read()).hexdigest()
json.dump({"schemaVersion": 1, "version": "0.0.0-c15-preview16", "files": files,
           "runtime": {"reference": sys.argv[1]}, "trust": trust},
          open("share/koala/install.json", "w"), sort_keys=True)
PY
  )
  chown -R koala-test $P' >>"$OUT/setup.log" 2>&1 \
  || { echo "FAIL payload-old (see $OUT/setup.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }

COMMON='
  set -u
  EV=~/ev; PIN=$(cat ~/pin); REGISTRY=$(cat ~/registry); IMAGE=$REGISTRY/tools/busybox:v1
  SOCK=$XDG_RUNTIME_DIR/koala/manager.sock
  STORE=~/.local/share/koala
  cli() { local name="$1"; shift; "$K" "$@" </dev/null >"$EV/cli/$name.out" 2>"$EV/cli/$name.err"; echo $? >"$EV/cli/$name.exit"; }
  ready() { for _ in $(seq 120); do [ -S "$SOCK" ] && "$K" system info >/dev/null 2>&1 && return 0; sleep 0.5; done; echo "manager not ready" >&2; return 1; }
  pin() {
    CONFIG=$(find ~/.config ~/.local -name manager.json | head -1)
    python3 -c "import json,sys; c=json.load(open(sys.argv[1])); c[\"registryLeafSHA256\"]=sys.argv[2]; json.dump(c, open(sys.argv[1],\"w\"), indent=2, sort_keys=True)" "$CONFIG" "$PIN"
    systemctl --user restart koala-manager.service; ready
  }
  view() { "$K" inspect "$1" --json 2>/dev/null | python3 -c "import json,sys; b=json.load(sys.stdin); b=b.get(\"vm\", b); print(b.get(sys.argv[1]) or \"\")" "$2" 2>/dev/null; }
  vmid() { view "$1" id; }
  vmstate() { view "$1" observedState | tr A-Z a-z; }
  disk() { find "$STORE" -path "*/vms/$(vmid "$1")/writable.ext4" | head -1; }
  volume() { find "$STORE" -path "*/volumes/*/data.ext4" -newer "$EV/cli/$1-created.stamp" | head -1; }
  # A disk as e2fsck finds it: on a copy, its journal replayed first (as the
  # guest kernel does) when it has one. "fixes" counts what e2fsck -fy changed
  # besides that, except "counts": the free block and inode summary counts,
  # which the kernel recomputes when it mounts a disk after a crash. "clean"
  # is e2fsck -fn afterwards (0: no problem).
  fsck_copy() {
    local src="$1" copy=/tmp/c15-fsck.ext4
    rm -f $copy; cp --sparse=always "$src" $copy
    /usr/sbin/e2fsck -fy $copy >/tmp/c15-fy.txt 2>&1; local fy=$?
    /usr/sbin/e2fsck -fn $copy >/tmp/c15-fn.txt 2>&1; local fn=$?
    local all=$(grep -c -E "\? yes$" /tmp/c15-fy.txt)
    local counts=$(grep -B1 -E "\? yes$" /tmp/c15-fy.txt | grep -c "count wrong")
    echo "fy_exit=$fy fixes=$((all - counts)) counts=$counts replayed=$(grep -c -i "recovering journal" /tmp/c15-fy.txt) clean=$fn"
    sed -n "1,40p" /tmp/c15-fy.txt >>"$EV/stress/fsck.log"
    rm -f $copy
  }
  # The first control fsck: e2fsck -fn on a copy, nothing changed.
  fsck_raw() {
    local copy=/tmp/c15-fsck.ext4
    rm -f $copy; cp --sparse=always "$1" $copy
    /usr/sbin/e2fsck -fn $copy >/tmp/c15-fn.txt 2>&1; local fn=$?
    echo "raw_exit=$fn problems=$(grep -c -E "\? no$" /tmp/c15-fn.txt)"
    rm -f $copy
  }
  # C15A: the resolver file as the guest sees it, the hostname, and whether DNS answers.
  resolv() { cli "$2" exec "$1" -- /bin/sh -c "cat /etc/resolv.conf; echo ---; stat -c \"inode=%i mtime=%Y\" /etc/resolv.conf; if [ -L /etc/resolv.conf ]; then echo kind=link; else echo kind=file; fi; echo hostname=\$(hostname) hostfile=\$(cat /etc/hostname); nslookup -timeout=2 -retry=1 example.com 2>&1 | head -4"; }
  fill_and_exec() {  # VM NAME [next]: fill the VM disk, then (next) a command whose result cannot be written
    # dd leaves part of a block group free; small files take the last blocks.
    # The fill is itself a command whose result cannot be written: preview.16
    # never ends it, so it has a time limit too.
    local start=$(date +%s)
    timeout 120 "$K" exec "$1" --result-file "$EV/full/$2-fill-result.json" -- /bin/sh -c "dd if=/dev/zero of=/fill bs=1M 2>/dev/null; i=0; while echo x >/fill-\$i 2>/dev/null; do i=\$((i+1)); done; sync; df -k /; echo small_files=\$i" </dev/null >"$EV/full/$2-fill.out" 2>&1
    echo "exit=$? seconds=$(( $(date +%s) - start ))" >"$EV/full/$2-fill.txt"
    [ "${3:-}" = next ] || return 0
    start=$(date +%s)
    timeout 90 "$K" exec "$1" --result-file "$EV/full/$2-result.json" -- /bin/sh -c true </dev/null >"$EV/full/$2-exec.out" 2>&1
    echo "exit=$? seconds=$(( $(date +%s) - start ))" >"$EV/full/$2-exec.txt"
  }
  stress() {  # VM KIND ROUNDS
    local vm="$1" kind="$2" rounds="$3" i target pid
    local root=$(disk "$vm") vol=""
    [ "$vm" = fresh ] && vol=$(cat "$EV/disks/newvol.path")
    [ "$vm" = old ] && vol=$(cat "$EV/disks/oldvol.path")
    for i in $(seq "$rounds"); do
      local f="$EV/stress/$kind-$i.txt"
      target=worker; [ $((i % 2)) = 0 ] && target=hypervisor
      "$K" start "$vm" --wait --timeout 180 </dev/null >"$EV/stress/$kind-$i-start.out" 2>&1; echo "start=$?" >"$f"
      "$K" exec "$vm" -- /bin/sh -c "i=0; while :; do i=\$((i+1)); for d in /stress /data/stress; do mkdir -p \$d/d\$((i%40)); dd if=/dev/urandom of=\$d/d\$((i%40))/f\$i bs=4k count=\$((i%32+1)) 2>/dev/null; [ \$((i%9)) = 0 ] && rm -rf \$d/d\$(((i+20)%40)); done; [ \$((i%25)) = 0 ] && sync; done" </dev/null >/dev/null 2>&1 &
      local writer=$!
      sleep 4
      pid=$(python3 ~/procs.py $target | head -1 | cut -d" " -f1)
      echo "target=$target pid=$pid" >>"$f"
      [ -n "$pid" ] && kill -9 "$pid"
      for _ in $(seq 120); do s=$(vmstate "$vm"); case "$s" in ""|running|starting|stopping) ;; *) break ;; esac; sleep 0.5; done
      echo "after_kill=$(vmstate "$vm")" >>"$f"
      wait $writer 2>/dev/null
      # The disks as the guest will find them on its next start.
      echo "== $kind-$i after the kill" >>"$EV/stress/fsck.log"
      if [ "$kind" = fresh ]; then
        echo "kill_root_$(fsck_copy "$root")" | sed "s/ / kill_root_/g" >>"$f"
        echo "kill_vol_$(fsck_copy "$vol")" | sed "s/ / kill_vol_/g" >>"$f"
      else
        echo "kill_root_$(fsck_raw "$root")" | sed "s/ / kill_root_/g" >>"$f"
        echo "kill_vol_$(fsck_raw "$vol")" | sed "s/ / kill_vol_/g" >>"$f"
      fi
      "$K" start "$vm" --wait --timeout 180 </dev/null >"$EV/stress/$kind-$i-restart.out" 2>&1; echo "restart=$?" >>"$f"
      timeout 60 "$K" exec "$vm" -- /bin/sh -c "echo probe-$i > /probe && cat /probe && echo vol > /data/probe && cat /data/probe; echo ext4_errors=\$(dmesg | grep -c \"EXT4-fs error\")" </dev/null >"$EV/stress/$kind-$i-probe.out" 2>&1
      echo "probe=$?" >>"$f"
      grep -o "ext4_errors=[0-9]*" "$EV/stress/$kind-$i-probe.out" >>"$f"
      "$K" exec "$vm" -- /bin/sh -c "dmesg | grep -E \"EXT4-fs|JBD2\"" </dev/null >"$EV/stress/$kind-$i-dmesg.out" 2>&1
      "$K" stop "$vm" --wait --timeout 120 </dev/null >"$EV/stress/$kind-$i-stop.out" 2>&1; echo "stop=$?" >>"$f"
      echo "== $kind-$i after a clean stop" >>"$EV/stress/fsck.log"
      if [ "$kind" = fresh ]; then
        echo "root_$(fsck_copy "$root")" | sed "s/ / root_/g" >>"$f"
        echo "vol_$(fsck_copy "$vol")" | sed "s/ / vol_/g" >>"$f"
      else
        echo "root_$(fsck_raw "$root")" | sed "s/ / root_/g" >>"$f"
        echo "vol_$(fsck_raw "$vol")" | sed "s/ / vol_/g" >>"$f"
      fi
    done
  }
'
lsh_user "$COMMON"'
  mkdir -p "$EV/cli" "$EV/disks" "$EV/full" "$EV/stress"; chmod 700 "$EV"

  # 1. preview.16: unjournaled disks.
  K=~/payload-old/bin/koala
  "$K" system install --registry-leaf-sha256 "$PIN" >"$EV/install-old.log" 2>&1; echo $? >"$EV/install-old.exit"; pin
  "$K" --version >"$EV/version-old.txt" 2>&1
  touch "$EV/cli/oldvol-created.stamp"; sleep 1
  cli oldvol-create volume create oldvol --size 256MiB
  cli old-create create old --image "$IMAGE" --mode environment --cpus 1 --memory 512 --disk 1024 --volume oldvol:/data --no-internet --wait
  cli old-start start old --wait --timeout 180
  cli old-mark exec old -- /bin/sh -c "echo made-by-preview16 > /mark && echo vol-by-preview16 > /data/mark && sync"
  resolv old old-resolv-old
  cli old-stop stop old --wait --timeout 120
  disk old >"$EV/disks/old.path"; volume oldvol >"$EV/disks/oldvol.path"
  /usr/sbin/dumpe2fs -h "$(cat "$EV/disks/old.path")" >"$EV/disks/old-before.dumpe2fs" 2>&1
  /usr/sbin/dumpe2fs -h "$(cat "$EV/disks/oldvol.path")" >"$EV/disks/oldvol-before.dumpe2fs" 2>&1
  # The old worker, a full disk: for comparison.
  cli oldfull-create create oldfull --image "$IMAGE" --mode environment --cpus 1 --memory 512 --disk 256 --no-internet --wait
  cli oldfull-start start oldfull --wait --timeout 180
  fill_and_exec oldfull oldfull next
  cli oldfull-stop stop oldfull --wait --timeout 120
  # For comparison: whether preview.16 starts a VM whose disk is full.
  cli oldfull-restart start oldfull --wait --timeout 180
  cli oldfull-stop2 stop oldfull --wait --timeout 120
  cli oldfull-rm rm oldfull

  # 2. This build, over it.
  K=~/payload/bin/koala
  "$K" system install --registry-leaf-sha256 "$PIN" >"$EV/install-new.log" 2>&1; echo $? >"$EV/install-new.exit"; pin
  "$K" --version >"$EV/version-new.txt" 2>&1
  cli old-start-new start old --wait --timeout 180
  cli old-read exec old -- /bin/sh -c "cat /mark /data/mark && echo after-upgrade > /mark2 && cat /mark2"
  resolv old old-resolv-new
  cli old-stop-new stop old --wait --timeout 120
  /usr/sbin/dumpe2fs -h "$(cat "$EV/disks/old.path")" >"$EV/disks/old-after.dumpe2fs" 2>&1

  # 3. New disks and volumes.
  touch "$EV/cli/newvol-created.stamp"; sleep 1
  cli newvol-create volume create newvol --size 1GiB
  cli fresh-create create fresh --image "$IMAGE" --mode environment --cpus 1 --memory 512 --disk 1024 --volume newvol:/data --no-internet --wait
  volume newvol >"$EV/disks/newvol.path"  # ready: fresh was created with it
  cli fresh2-create create fresh2 --image "$IMAGE" --mode environment --cpus 1 --memory 512 --disk 2048 --no-internet --wait
  # As created: before any guest has written to it (or used its journal).
  for vm in fresh fresh2; do
    p=$(disk $vm); echo "$p" >"$EV/disks/$vm-created.path"
    [ -n "$p" ] && stat -c "size=%s blocks=%b" "$p" >"$EV/disks/$vm-created.stat"
  done
  stat -c "size=%s blocks=%b" "$(cat "$EV/disks/newvol.path")" >"$EV/disks/newvol-created.stat"
  for vm in fresh fresh2; do
    cli $vm-start start $vm --wait --timeout 180
    if [ $vm = fresh ]; then
      # C15A: written at the first boot; an edited file is rewritten in
      # place at the next; a symlink is replaced by a file.
      resolv fresh fresh-resolv1
      cli fresh-edit exec fresh -- /bin/sh -c "echo nameserver 192.0.2.53 > /etc/resolv.conf"
      cli fresh-stop-a stop fresh --wait --timeout 120
      cli fresh-start-b start fresh --wait --timeout 180
      resolv fresh fresh-resolv2
      cli fresh-link exec fresh -- /bin/sh -c "rm /etc/resolv.conf && ln -s /run/none/resolv.conf /etc/resolv.conf"
      cli fresh-stop-b stop fresh --wait --timeout 120
      cli fresh-start-c start fresh --wait --timeout 180
      resolv fresh fresh-resolv3
    fi
    cli $vm-stop stop $vm --wait --timeout 120
    disk $vm >"$EV/disks/$vm.path"
  done
  for d in fresh fresh2 newvol; do
    p=$(cat "$EV/disks/$d.path")
    /usr/sbin/dumpe2fs -h "$p" >"$EV/disks/$d.dumpe2fs" 2>&1
    stat -c "size=%s blocks=%b" "$p" >"$EV/disks/$d.stat"
    first=$(/usr/sbin/debugfs -R "bmap <8> 0" "$p" 2>/dev/null)
    echo "journal_block=$first" >>"$EV/disks/$d.stat"
    python3 -c "import sys,uuid; f=open(sys.argv[1],\"rb\"); f.seek(1024+104); a=f.read(16); f.seek(int(sys.argv[2])*4096+0x30); b=f.read(16); print(\"fs_uuid=%s journal_uuid=%s\" % (uuid.UUID(bytes=a), uuid.UUID(bytes=b)))" "$p" "${first:-0}" >>"$EV/disks/$d.stat"
    echo "$(fsck_copy "$p")" >>"$EV/disks/$d.stat"
  done
  ls -l "$STORE"/storage/templates/ >"$EV/disks/templates.txt" 2>&1 || find "$STORE" -name "*.ext4" -path "*templates*" -exec ls -ls {} + >"$EV/disks/templates.txt"

  # 4. A full disk, with this build.
  cli full-create create full --image "$IMAGE" --mode environment --cpus 1 --memory 512 --disk 256 --no-internet --wait
  cli full-start start full --wait --timeout 180
  # The result of the fill itself cannot be written: the worker stops the VM.
  fill_and_exec full full
  for _ in $(seq 60); do case "$(vmstate full)" in running|starting|stopping) sleep 0.5 ;; *) break ;; esac; done
  cli full-state inspect full --json
  # C15A: started again while still full, it boots; a command that frees
  # space completes, and the next one runs.
  cli full-restart start full --wait --timeout 180
  # The run that start made: its worker log and the guest console.
  for f in serial.log worker.stderr; do
    p=$(find ~ "$XDG_RUNTIME_DIR" -name "$f" -newer "$EV/cli/full-state.out" 2>/dev/null | head -1)
    [ -n "$p" ] && tail -c 12000 "$p" >"$EV/full/full-restart-$f"
  done
  timeout 90 "$K" exec full --result-file "$EV/full/full-free-result.json" -- /bin/sh -c "rm -f /fill /fill-*; sync; df -k /" </dev/null >"$EV/full/full-free.out" 2>&1; echo "exit=$?" >"$EV/full/full-free.txt"
  timeout 90 "$K" exec full --result-file "$EV/full/full-after-result.json" -- /bin/sh -c true </dev/null >"$EV/full/full-after.out" 2>&1; echo "exit=$?" >"$EV/full/full-after.txt"
  cli full-stop stop full --wait --timeout 120
  cli full-rm rm full

  # 5. Hard stops during heavy writes.
  stress fresh fresh 20
  stress old old 10

  for vm in fresh fresh2 old; do cli $vm-rm rm $vm; done
  for v in newvol oldvol; do cli $v-rm volume rm $v; done
  systemctl --user stop koala-manager.service
  for role in supervisor worker hypervisor; do python3 ~/procs.py $role; done >"$EV/strays-after.txt"
' >"$OUT/phases.log" 2>&1

lsh_collect
docker cp "$NAME:/home/koala-test/ev" "$OUT/ev" >/dev/null
python3 "$(dirname -- "$0")/validate_c15_linux.py" "$OUT/ev" | tee "$OUT/validator.stdout"
exit "${PIPESTATUS[0]}"
