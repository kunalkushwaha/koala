#!/bin/bash
# L09C: the Linux release archive, built by package-release-linux.sh and used
# as a person would. Prints one PASS or FAIL line per check and a RESULT line.
#   1. In L07G2's harness (a registry serving the signed Linux runtime), the
#      archive is packaged twice, naming that runtime: the two are identical.
#   2. The packager refuses an unpinned cloud-hypervisor or virtiofsd, a bad
#      runtime reference and an existing output.
#   3. The archive: its files, modes and owners; install.json lists each with
#      its sha256, trusts both release keys and names the runtime; the pinned
#      programs are the pinned bytes; NOTICE and the notes say what they must.
#   4. On a plain Ubuntu 24.04 (no Swift), with the packages the notes list,
#      every program finds its libraries and `koala --version` names the
#      archive's version.
#   5. In the harness, from the extracted archive: a changed file is refused
#      and nothing is installed; `koala system install` then installs; a VM
#      with a shared folder is created, started (cloud-hypervisor and
#      virtiofsd from the installed version) and runs a command that reads
#      the folder; `koala system uninstall --purge --yes`
#      removes it all.
#   test-l09c.sh [--build DIR]   (DIR: the packager's build directory in the
#                                 koala-linux-build volume; its default
#                                 otherwise)
set -uo pipefail
BUILD_ARGS=()
[[ "${1:-}" == --build ]] && BUILD_ARGS=(--build "$2")
. "$(dirname -- "$0")/linux_system_harness.sh"
lsh_init l09c
UBUNTU="ubuntu@sha256:68ee22004a9109b44973313b02ff7b1de250f1de0f5ecb628d73f579aaff33ac"  # 24.04
VERSION=0.1.0-preview.l09c
lsh_start
lsh_setup >"$OUT/setup.log" 2>&1 || { echo "FAIL setup (see $OUT/setup.log)"; echo "RESULT 0 passed, 1 failed"; exit 1; }
REF="$(docker exec "$NAME" cat /home/koala-test/reference)"
echo "$REF" >"$OUT/reference.txt"

package() {  # RUN OUTPUT VM-TOOLS REFERENCE: package-RUN.log and .exit
  docker run --rm -v "$ROOT":/src:ro -v koala-linux-build:/build -v "$OUT":/out -v "$3":/vm-tools:ro "$IMAGE" \
    /src/scripts/package-release-linux.sh --version "$VERSION" --runtime-reference "$4" --vm-tools /vm-tools \
    --output "/out/$2" "${BUILD_ARGS[@]}" >"$OUT/package-$1.log" 2>&1
  echo $? >"$OUT/package-$1.exit"
}
package a a "$TOOLS" "$REF"
package b b "$TOOLS" "$REF"
# Refusals: a changed cloud-hypervisor; a reference by tag; an existing output.
mkdir -p "$OUT/tools-changed/bin" "$OUT/tools-changed/virtiofsd"
cp "$TOOLS/bin/cloud-hypervisor" "$OUT/tools-changed/bin/"; printf x >>"$OUT/tools-changed/bin/cloud-hypervisor"
cp "$TOOLS/virtiofsd/virtiofsd" "$OUT/tools-changed/virtiofsd/"
package badtools refused-tools "$OUT/tools-changed" "$REF"
package badref refused-ref "$TOOLS" "127.0.0.1:5000/koala/runtime:latest"
package again a "$TOOLS" "$REF"
ARCHIVE="$OUT/a/koala-$VERSION-linux-amd64.tar.gz"

# 4. A plain Ubuntu 24.04: the notes' packages, then each program's libraries.
PACKAGES_LINE="$(sed -n 's/^  sudo apt install //p' "$OUT/a/RELEASE_NOTES.md" | head -1)"
docker run --rm -v "$OUT/a":/a:ro -e PACKAGES_LINE="$PACKAGES_LINE" -e VERSION="$VERSION" "$UBUNTU" bash -c '
  apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq $PACKAGES_LINE >/dev/null 2>&1; echo "apt $?"
  ls /usr/lib/swift >/dev/null 2>&1 && echo "swift present" || echo "swift absent"
  mkdir /x && tar -xzf /a/koala-$VERSION-linux-amd64.tar.gz -C /x && cd /x/koala-$VERSION
  for f in bin/* libexec/koala/*; do echo "ldd $f: $(ldd $f 2>&1 | grep -c "not found")"; done
  echo "version: $(bin/koala --version 2>&1)"
  echo "help: $(bin/koala --help >/dev/null 2>&1; echo $?)"' >"$OUT/ubuntu.txt" 2>&1

# 5. As the user, in the harness.
docker cp "$ARCHIVE" "$NAME:/home/koala-test/" && docker exec "$NAME" chown koala-test "/home/koala-test/$(basename "$ARCHIVE")"
lsh_user '
  V='"$VERSION"'; PIN=$(cat pin); REG=$(cat registry)
  mkdir rel tampered; tar -xzf koala-$V-linux-amd64.tar.gz -C rel; tar -xzf koala-$V-linux-amd64.tar.gz -C tampered
  printf x >>tampered/koala-$V/libexec/koala/virtiofsd
  tampered/koala-$V/bin/koala system install --registry-leaf-sha256 $PIN >tampered.out 2>&1; echo $? >tampered.exit
  ls ~/.config/systemd/user/koala-manager.service >tampered-unit.txt 2>&1; ls ~/.local/share/koala/versions >>tampered-unit.txt 2>&1
  K=rel/koala-$V/bin/koala
  $K system install --registry-leaf-sha256 $PIN >install.out 2>&1; echo $? >install.exit
  systemctl --user show -p ExecStart --value koala-manager.service >execstart.txt
  ls -la ~/.local/share/koala/versions/$V >staged.txt 2>&1
  $K --version >version.txt 2>&1
  # A shared folder, so the VM runs virtiofsd.
  mkdir -p ~/l09c-share && echo l09c-shared >~/l09c-share/file
  $K create box --image $REG/tools/busybox:v1 --mode environment --cpus 1 --memory 512 --disk 1024 \
    --mount "$HOME/l09c-share:/mnt/share" --wait >create.out 2>&1; echo $? >create.exit
  $K start box --wait >start.out 2>&1; echo $? >start.exit
  python3 procs.py hypervisor >hypervisor.txt; python3 procs.py supervisor >supervisor.txt
  for p in $(pgrep -u $(id -u) -x virtiofsd); do readlink /proc/$p/exe || tr "\0" " " </proc/$p/cmdline; echo; done >virtiofsd.txt
  $K exec box -- /bin/sh -c "echo l09c-hello; busybox uname -m; busybox cat /mnt/share/file" >exec.out 2>&1; echo $? >exec.exit
  $K stop box --wait >stop.out 2>&1; echo $? >stop.exit
  $K rm box >rm.out 2>&1; echo $? >rm.exit
  $K system uninstall --purge --yes >uninstall.out 2>&1; echo $? >uninstall.exit
  { ls ~/.config/systemd/user/koala-manager.service; ls ~/.local/share/koala; ls ~/.config/koala; } >after.txt 2>&1
' >"$OUT/user.log" 2>&1
docker exec "$NAME" bash -c 'cd /home/koala-test && tar -cf - *.out *.exit *.txt 2>/dev/null' | tar -xf - -C "$OUT" 2>/dev/null
lsh_collect

python3 -I - "$OUT" "$VERSION" "$REF" "$ROOT" <<'PY'
import base64, hashlib, json, os, re, sys, tarfile
out, version, reference, root = sys.argv[1:5]
passed = failed = 0
def read(name):
    path = os.path.join(out, name)
    return open(path, errors="replace").read().strip() if os.path.exists(path) else ""
def check(ok, label, detail=""):
    global passed, failed
    print(("PASS " if ok else "FAIL ") + label + ("" if ok or not detail else f" -- {detail[-400:]}"))
    passed += bool(ok); failed += not ok
def sha(data): return hashlib.sha256(data).hexdigest()
name = f"koala-{version}-linux-amd64.tar.gz"
archive = os.path.join(out, "a", name)

# 1. Packaging, twice.
check(read("package-a.exit") == "0" and os.path.exists(archive), "the archive is packaged", read("package-a.log"))
digest_a = sha(open(archive, "rb").read()) if os.path.exists(archive) else ""
other = os.path.join(out, "b", name)
digest_b = sha(open(other, "rb").read()) if os.path.exists(other) else "missing"
check(digest_a == digest_b, "packaged again, the archive is identical", f"{digest_a} vs {digest_b}")
check(read(f"a/{name}.sha256") == f"{digest_a}  {name}", "the .sha256 file names the archive's digest", read(f"a/{name}.sha256"))

# 2. Refusals.
refused = os.path.join(out, "refused-tools")
check(read("package-badtools.exit") not in ("", "0") and "cloud-hypervisor:" in read("package-badtools.log")
      and "pins" in read("package-badtools.log")
      and not any(f.endswith(".tar.gz") for _, _, names in os.walk(refused) for f in names),
      "an unpinned cloud-hypervisor is refused, with no archive", read("package-badtools.log"))
check(read("package-badref.exit") not in ("", "0") and "must be REGISTRY/REPOSITORY@sha256:DIGEST" in read("package-badref.log")
      and "Build of product" not in read("package-badref.log"),
      "a runtime reference by tag is refused before building", read("package-badref.log"))
check(read("package-again.exit") not in ("", "0") and "exists" in read("package-again.log"),
      "an existing output is refused", read("package-again.log"))

# 3. The archive.
expected_programs = {"bin/koala", "bin/koala-transfer", "libexec/koala/koala-manager", "libexec/koala/koala-image-extractor",
                     "libexec/koala/koala-broker", "libexec/koala/koala-net", "libexec/koala/koala-confine",
                     "libexec/koala/cloud-hypervisor", "libexec/koala/virtiofsd"}
members, data = {}, {}
if os.path.exists(archive):
    with tarfile.open(archive) as tar:
        for member in tar.getmembers():
            members[member.name] = member
            if member.isfile():
                data[member.name] = tar.extractfile(member).read()
top = f"koala-{version}/"
files = {n[len(top):]: d for n, d in data.items()}
check(all(n == top.rstrip("/") or n.startswith(top) for n in members), "every entry is under koala-VERSION/", str(list(members)[:5]))
check(all(m.isfile() or m.isdir() for m in members.values()), "the archive has no links")
check(all(m.uid == 0 and m.gid == 0 and m.mtime == members[top.rstrip("/")].mtime for m in members.values()) if members else False,
      "entries carry no owner and one fixed time")
missing = expected_programs - files.keys()
check(not missing, "the nine programs are in bin/ and libexec/koala/", str(sorted(missing)))
check(all(members[top + p].mode == 0o755 for p in expected_programs if top + p in members), "each program is 0755")
check({"LICENSE", "NOTICE", "share/koala/install.json"} <= files.keys(), "LICENSE, NOTICE and install.json are there")
check(any(f.startswith("share/koala/broker-templates/") for f in files) and any(f.startswith("share/koala/vm-templates/") for f in files),
      "the broker and VM templates are there")
manifest = json.loads(files.get("share/koala/install.json", b"{}"))
listed = manifest.get("files", {})
check(set(listed) == set(files) - {"share/koala/install.json"} and all(sha(files[f]) == h for f, h in listed.items()),
      "install.json lists every other file with its sha256", str(set(files) ^ set(listed))[:300])
trust = {}
for name_ in ("koala-release-1.json", "koala-release-2.json"):
    trust.update(json.load(open(os.path.join(root, "packaging/trust", name_))))
check(manifest.get("trust") == trust, "install.json trusts both release keys", str(list(manifest.get("trust", {}))))
check(manifest.get("runtime", {}).get("reference") == reference and manifest.get("version") == version,
      "install.json names the version and the runtime", str(manifest.get("runtime")))
pins = json.load(open(os.path.join(root, "packaging/linux/vm-tools.json")))
for tool in ("cloud-hypervisor", "virtiofsd"):
    got = sha(files.get(f"libexec/koala/{tool}", b""))
    check(got == pins[tool]["sha256"], f"{tool} is the pinned build ({pins[tool]['version']})", got)
notice = files.get("NOTICE", b"").decode(errors="replace")
resolved = json.load(open(os.path.join(root, "Package.resolved")))["pins"]
check(all(f"\n{p['identity']} " in notice for p in resolved), "NOTICE names every Swift package",
      str([p["identity"] for p in resolved if f"\n{p['identity']} " not in notice]))
for needle, label in (("Swift standard library, Foundation and Dispatch", "the Swift runtime"), ("ICU 76.1", "ICU"),
                      ("UNICODE LICENSE V3", "ICU's licence text"), ("Runtime Library Exception", "Swift's licence text"),
                      ("cloud-hypervisor v52.0", "cloud-hypervisor"), ("virtiofsd v1.13.3", "virtiofsd"),
                      ("Go standard library and runtime", "Go"), ("golang.org/x/sys", "koala-net's Go modules")):
    check(needle in notice, f"NOTICE covers {label}")
notes = read("a/RELEASE_NOTES.md")
check(notes.startswith("# Koala ") and "(preview)" not in notes.splitlines()[0] and "**Koala on Linux.**" in notes,
      "the notes' title and opening say Koala on Linux, not a preview")
check(digest_a in notes and reference in notes and all(k in notes for k in trust), "the notes give the digest, the runtime and both keys")
check(not re.search(r"@[A-Z_]+@", notes), "the notes have no placeholder left")
self_contained = read("package-a.log")
check(re.search(r"\d+ ELF files need only listed system libraries", self_contained) is not None,
      "the packager's self-contained check ran", self_contained[-300:])
check("RESULT: PASS (9 passed, 0 failed)" in self_contained, "the packager's crash-switch check passed on all nine programs")

# 4. Plain Ubuntu.
ubuntu = read("ubuntu.txt")
check("apt 0" in ubuntu and "swift absent" in ubuntu, "a plain Ubuntu 24.04 installs the notes' packages (no Swift)", ubuntu)
lines = re.findall(r"ldd (\S+): (\d+)", ubuntu)
check(len(lines) == 9 and all(n == "0" for _, n in lines), "there, every program finds its libraries", str(lines))
check(f"version: koala {version}" in ubuntu, "there, koala --version names the archive's version", ubuntu)
check("help: 0" in ubuntu, "there, koala --help runs")

# 5. Install, a VM, uninstall.
check(read("tampered.exit") not in ("", "0") and "INSTALL_PAYLOAD_INVALID" in read("tampered.out")
      and "virtiofsd" in read("tampered.out"), "a changed virtiofsd is refused", read("tampered.out"))
check("No such file" in read("tampered-unit.txt") and read("tampered-unit.txt").count("No such file") == 2,
      "the refused install changed nothing", read("tampered-unit.txt"))
check(read("install.exit") == "0", "koala system install installs from the archive", read("install.out"))
check(f"/versions/{version}/koala-manager" in read("execstart.txt"), "the service runs the installed version's manager", read("execstart.txt"))
staged = read("staged.txt")
check(all(t in staged for t in ("cloud-hypervisor", "virtiofsd", "koala-confine", "koala-net", "koala-broker")),
      "cloud-hypervisor, virtiofsd and the helpers are staged", staged)
check(read("version.txt") == f"koala {version}", "koala --version names it", read("version.txt"))
check(read("create.exit") == "0" and read("start.exit") == "0", "a VM is created and starts", read("create.out") + read("start.out"))
check(f"/versions/{version}/cloud-hypervisor" in read("hypervisor.txt"), "its cloud-hypervisor is the installed one", read("hypervisor.txt"))
check(f"/versions/{version}/koala-confine" in read("supervisor.txt"), "its supervisor is the installed koala-confine", read("supervisor.txt"))
check(f"/versions/{version}/virtiofsd" in read("virtiofsd.txt"), "its virtiofsd is the installed one", read("virtiofsd.txt"))
check(read("exec.exit") == "0" and "l09c-hello" in read("exec.out") and "x86_64" in read("exec.out"),
      "a command runs in the VM", read("exec.out"))
check("l09c-shared" in read("exec.out"), "it reads the shared folder (through virtiofsd)", read("exec.out"))
check(read("stop.exit") == "0" and read("rm.exit") == "0", "the VM stops and is removed", read("stop.out") + read("rm.out"))
check(read("uninstall.exit") == "0", "koala system uninstall --purge --yes succeeds", read("uninstall.out"))
check(read("after.txt").count("No such file") == 3, "the unit, the data and the keys are gone", read("after.txt"))
print(f"RESULT {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
