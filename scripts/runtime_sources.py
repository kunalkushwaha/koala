#!/usr/bin/env python3
"""R05: the source set of one Linux runtime build, for its GPL and LGPL parts.

    runtime_sources.py --runtime-build DIR --tag TAG --output DIR [--repo-tree DIR]
    runtime_sources.py --self-test

Builds, from the runtime build's own pins (provenance.json, the package lock,
the images it records), a folder:

  kernel/    linux-6.18.60.tar.xz (sha256 checked against the pin); each
             kernel's built .config, from a rebuild with the pinned scripts in
             a fresh work folder whose output must equal the shipped kernel's
             digest; the recipe files (fragments, Kata's vendored fragments,
             containerization's config-x86_64, the build scripts)
  ubuntu/    `apt-get source --download-only` of the source package of every
             binary package in the full root, and of busybox and glibc (linked
             into the guest tools), at the installed versions, from
             snapshot.ubuntu.com at the lock's snapshot; apt checks every file
             against the signed Sources index
  alpine/    for each package of the control filesystem's Alpine image: its
             aports folder at the release's tag, and the upstream files its
             APKBUILD names, checked against the APKBUILD's sha512sums
  helpers/   Koala's guest helpers and koala-init, as compiled (Apache-2.0)
  manifest.json, SOURCES.md
             every shipped component, its licence, version and source file
             with its sha256; Docker's packages (Apache-2.0, from Docker's own
             repository) are listed with their upstream, not copied

  release/   the files for the GitHub release of the same tag: one tar per part
             (kernel, ubuntu, alpine, helpers; their contents are already
             compressed), manifest.json, SOURCES.md and SHA256SUMS

Downloads only from the pinned origins; prints one PASS or FAIL line per check
and a RESULT line. Publishes nothing.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUNNER = "koala-l02-runner:1"
SNAPSHOT_HOST = "http://snapshot.ubuntu.com/ubuntu"
APORTS = "https://gitlab.alpinelinux.org/alpine/aports.git"
DISTFILES = "https://distfiles.alpinelinux.org/distfiles"
DOCKER_ORIGINS = ("containerd.io", "docker-ce", "docker-buildx-plugin")

passed = failed = 0


def check(ok, label, detail=""):
    global passed, failed
    print(("PASS " if ok else "FAIL ") + label + (f": {detail}" if detail and not ok else ""), flush=True)
    passed, failed = passed + bool(ok), failed + (not ok)
    return ok


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def run(command, **kwargs):
    return subprocess.run(command, capture_output=True, text=True, **kwargs)


def docker(image, script, mounts=(), env=()):
    command = ["docker", "run", "--rm"]
    for host, guest, mode in mounts:
        command += ["-v", f"{host}:{guest}:{mode}"]
    for key, value in env:
        command += ["-e", f"{key}={value}"]
    return run(command + [image, "sh", "-c", script])


def provenance_input(provenance, name):
    return next(item for item in provenance["inputs"] if item["name"] == name)


def dpkg_status(image_dir, image):
    """The full root's /var/lib/dpkg/status, read with debugfs."""
    out = docker(RUNNER, f"debugfs -R 'cat /var/lib/dpkg/status' /x/{image} 2>/dev/null",
                 mounts=[(image_dir, "/x", "ro")])
    packages = []
    for entry in out.stdout.split("\n\n"):
        fields = {}
        for line in entry.splitlines():
            if line[:1] in (" ", "\t") or ":" not in line:
                continue
            key, value = line.split(":", 1)
            fields[key] = value.strip()
        if "Package" not in fields:
            continue
        source, version = fields.get("Source", fields["Package"]), fields["Version"]
        found = re.match(r"^(\S+) \((.+)\)$", source)
        if found:
            source, version = found.group(1), found.group(2)
        packages.append({"package": fields["Package"], "version": fields["Version"],
                         "source": source, "sourceVersion": version})
    return packages


def kernels(build, out, provenance, skip):
    """The tarball, each kernel's config from a rebuild that matches, the recipe."""
    kdir = os.path.join(out, "kernel")
    os.makedirs(kdir, exist_ok=True)
    pinned = provenance_input(provenance, "kernel-source")
    shipped = {item["path"]: item["sha256"] for item in provenance["outputs"]}
    work = tempfile.mkdtemp(prefix="r05-kernels-", dir=out)
    env = dict(os.environ, L02_WORK=work)
    if not skip:
        for script, label in (("build-kernel.sh", "full"), ("build-lean-kernel.sh", "lean")):
            result = run([os.path.join(ROOT, "Experiments/L02", script)], env=env)
            check(result.returncode == 0, f"the {label} kernel rebuilds with the pinned script",
                  (result.stdout + result.stderr)[-300:])
    rebuilt = {"full/vmlinux-x86_64": os.path.join(work, "kernel/vmlinux-x86_64"),
               "lean/vmlinux.container": os.path.join(work, "kernel-lean/vmlinux-lean-x86_64")}
    configs = {"full/vmlinux-x86_64": os.path.join(work, "kernel/config.built"),
               "lean/vmlinux.container": os.path.join(work, "kernel-lean/config.built")}
    entries = []
    for path, built in rebuilt.items():
        ok = os.path.exists(built) and sha256(built) == shipped.get(path)
        check(ok, f"{path}: the rebuild equals the shipped kernel ({shipped.get(path, '?')[:12]}…)")
        if ok:
            name = "config-full-x86_64" if path.startswith("full") else "config-lean-x86_64"
            shutil.copy(configs[path], os.path.join(kdir, name))
            entries.append({"component": path, "licenses": ["GPL-2.0-only"], "version": "Linux 6.18.60",
                            "config": f"kernel/{name}", "configSHA256": sha256(configs[path])})
    tarball = os.path.join(work, "kernel/source.tar.xz")
    if os.path.exists(tarball) and sha256(tarball) == pinned["sha256"]:
        shutil.copy(tarball, os.path.join(kdir, "linux-6.18.60.tar.xz"))
    check(os.path.exists(os.path.join(kdir, "linux-6.18.60.tar.xz"))
          and sha256(os.path.join(kdir, "linux-6.18.60.tar.xz")) == pinned["sha256"],
          f"linux-6.18.60.tar.xz matches the pin ({pinned['sha256'][:12]}…)")
    # containerization 0.47.0's own config and build.sh, which build-kernel.sh
    # takes from its checkout and checks by digest.
    for name, target in (("kernel/config-x86_64.upstream", "containerization-0.47.0-config-x86_64"),
                         ("kernel/build.sh", "containerization-0.47.0-build.sh")):
        if os.path.exists(os.path.join(work, name)):
            shutil.copy(os.path.join(work, name), os.path.join(kdir, target))
    check(all(os.path.exists(os.path.join(kdir, t)) for t in ("containerization-0.47.0-config-x86_64",
                                                             "containerization-0.47.0-build.sh")),
          "containerization 0.47.0's kernel config and build.sh, as the build used them")
    recipe = os.path.join(kdir, "recipe")
    os.makedirs(recipe, exist_ok=True)
    for rel in ("Experiments/L02/build-kernel.sh", "Experiments/L02/build-lean-kernel.sh",
                "Experiments/L02/build-full-root.sh",
                "Experiments/L02/kernel-x86_64.fragment", "Experiments/L02/kernel-lean-x86_64.fragment"):
        shutil.copy(os.path.join(ROOT, rel), recipe)
    shutil.copytree(os.path.join(ROOT, "Experiments/L02/kernel"), os.path.join(recipe, "kernel"), dirs_exist_ok=True)
    shutil.rmtree(work, ignore_errors=True)
    return entries


def dsc_sha256s(text):
    """{file: sha256} from a .dsc's Checksums-Sha256 field (its lines start
    with a space; the next field doesn't)."""
    if "\nChecksums-Sha256:" not in text:
        return {}
    listed = {}
    for line in text.split("\nChecksums-Sha256:", 1)[1].split("\n")[1:]:
        if not line.startswith(" "):
            break
        digest, _, filename = line.split()
        listed[filename] = digest
    return listed


def dsc_files_match(text, folder):
    listed = dsc_sha256s(text)
    return bool(listed) and all(os.path.exists(os.path.join(folder, f)) and sha256(os.path.join(folder, f)) == d
                                for f, d in listed.items())


def self_test():
    """The parser and the sums on made-up files, including tampered ones."""
    with tempfile.TemporaryDirectory() as d:
        for name, data in (("a.orig.tar.gz", b"upstream"), ("a.debian.tar.xz", b"debian")):
            open(os.path.join(d, name), "wb").write(data)
        h = lambda b: hashlib.sha256(b).hexdigest()
        dsc = ("Format: 3.0 (quilt)\nSource: a\nChecksums-Sha256:\n"
               f" {h(b'upstream')} 8 a.orig.tar.gz\n {h(b'debian')} 6 a.debian.tar.xz\n"
               "Files:\n d41d8cd98f00b204e9800998ecf8427e 8 a.orig.tar.gz\n")
        check(dsc_sha256s(dsc) == {"a.orig.tar.gz": h(b"upstream"), "a.debian.tar.xz": h(b"debian")},
              "self-test: the .dsc parser stops at the next field (Files: has MD5s)")
        check(dsc_files_match(dsc, d), "self-test: files that match their .dsc pass")
        open(os.path.join(d, "a.debian.tar.xz"), "wb").write(b"changed")
        check(not dsc_files_match(dsc, d), "self-test: a changed file fails its .dsc")
        check(not dsc_files_match("Source: a\n", d), "self-test: a .dsc without Checksums-Sha256 fails")
        out = os.path.join(d, "set")
        for part in ("kernel", "ubuntu", "alpine", "helpers"):
            os.makedirs(os.path.join(out, part))
            open(os.path.join(out, part, "f"), "w").write(part)
        for name in ("manifest.json", "SOURCES.md"):
            open(os.path.join(out, name), "w").write("{}")
        pack(out, "self-test")
        sums = run(["sha256sum", "-c", "SHA256SUMS"], cwd=os.path.join(out, "release"))
        check(sums.returncode == 0, "self-test: the release's SHA256SUMS verifies", sums.stdout[-200:])
        open(os.path.join(out, "release", "kernel.tar"), "ab").write(b"x")
        sums = run(["sha256sum", "-c", "SHA256SUMS"], cwd=os.path.join(out, "release"))
        check(sums.returncode != 0, "self-test: a changed release part fails SHA256SUMS")
    print(f"RESULT {passed} passed, {failed} failed")
    return failed == 0


def from_launchpad(udir, name, version):
    """One source package from Launchpad's primary archive, each file checked
    against the .dsc's Checksums-Sha256 (the .dsc itself over HTTPS)."""
    import urllib.parse
    import urllib.request
    query = urllib.parse.urlencode({"ws.op": "getPublishedSources", "source_name": name,
                                    "version": version, "exact_match": "true"})
    try:
        with urllib.request.urlopen(f"https://api.launchpad.net/1.0/ubuntu/+archive/primary?{query}", timeout=60) as r:
            entries = json.load(r)["entries"]
        if not entries:
            return False
        with urllib.request.urlopen(entries[0]["self_link"] + "?ws.op=sourceFileUrls", timeout=60) as r:
            urls = json.load(r)
        for url in urls:
            target = os.path.join(udir, urllib.parse.unquote(url.rsplit("/", 1)[1]))
            urllib.request.urlretrieve(url, target)
        dsc = next(os.path.join(udir, urllib.parse.unquote(u.rsplit("/", 1)[1])) for u in urls if u.endswith(".dsc"))
        if not dsc_files_match(open(dsc, errors="replace").read(), udir):
            return False
        with open(os.path.join(udir, "FROM-LAUNCHPAD.txt"), "a") as f:
            f.write(f"{name} {version}\n")
        return True
    except Exception as error:  # reported by the check
        print(f"NOTE Launchpad {name}={version}: {error}")
        return False


def ubuntu(build, out, lock_path):
    """Source packages from the snapshot the lock names."""
    udir = os.path.join(out, "ubuntu")
    os.makedirs(udir, exist_ok=True)
    snapshot = re.search(r"Ubuntu archive snapshot: (\S+)", open(lock_path).read()).group(1)
    packages = dpkg_status(os.path.join(build, "full"), "root-8192.ext4")
    tools = [line.split("\t") for line in open(os.path.join(build, "content/guest-tools-packages.tsv")).read().splitlines()]
    # Linked into or shipped as the guest tools: busybox, and glibc's static
    # libc in the C helpers.
    for name, version, _ in tools:
        if name in ("busybox-static", "libc6-dev"):
            packages.append({"package": name, "version": version, "source": "busybox" if name == "busybox-static" else "glibc",
                             "sourceVersion": version, "shippedIn": "guest tools"})
    wanted = sorted({(p["source"], p["sourceVersion"]) for p in packages if p["source"] not in DOCKER_ORIGINS})
    check(len(wanted) > 0, f"{len(packages)} binary packages map to {len(wanted)} Ubuntu source packages")
    image = re.search(r"^ARG UBUNTU_IMAGE=(\S+)", open(os.path.join(ROOT, "Experiments/F08/Guest/Dockerfile")).read(), re.M).group(1)
    sources = "\n".join(f"deb-src [check-valid-until=no] {SNAPSHOT_HOST}/{snapshot} {suite} main restricted universe multiverse"
                        for suite in ("noble", "noble-updates", "noble-security"))
    # The snapshot server redirects to HTTPS, so the image first gets its CA
    # certificates from its own sources; then only the snapshot's deb-src.
    script = f"""set -e
apt-get update -qq >/dev/null && apt-get install -y -qq ca-certificates >/dev/null
rm -f /etc/apt/sources.list.d/*
printf '%s\\n' "{sources}" > /etc/apt/sources.list
apt-get update > /tmp/update.log 2>&1
if grep -qE '^(W: Failed|E:)' /tmp/update.log; then cat /tmp/update.log; exit 1; fi
cd /out
failed=0
while read -r name version; do
  apt-get source --download-only -qq "$name=$version" >/dev/null 2>>/out/apt-warnings.txt || {{ echo "$name=$version" >> /out/failures.txt; failed=1; }}
done < /out/wanted.txt
chown -R {os.getuid()}:{os.getgid()} /out
exit $failed
"""
    with open(os.path.join(udir, "wanted.txt"), "w") as f:
        f.write("".join(f"{name} {version}\n" for name, version in wanted))
    result = docker(image, script, mounts=[(udir, "/out", "rw")])
    failures = open(os.path.join(udir, "failures.txt")).read().split() if os.path.exists(os.path.join(udir, "failures.txt")) else []
    dsc = lambda n, v: f"{n}_{re.sub(r'^[0-9]+:', '', v)}.dsc"
    snapshot_missing = [(n, v) for n, v in wanted if not os.path.exists(os.path.join(udir, dsc(n, v)))]
    print(f"NOTE {len(wanted) - len(snapshot_missing)} from the snapshot; not in its index: "
          + (" ".join(f"{n}={v}" for n, v in snapshot_missing) or "none"))
    # A package that came with the base image and was superseded before the
    # lock's snapshot is not in that snapshot's index; Launchpad keeps every
    # upload. Each file is checked against its .dsc's Checksums-Sha256.
    launchpad = {}
    for name, version in snapshot_missing:
        launchpad[f"{name}={version}"] = from_launchpad(udir, name, version)
    check(all(launchpad.values()) and result.returncode in (0, 1)
          and set(failures) == {f"{n}={v}" for n, v in snapshot_missing},
          f"every Ubuntu source package: the snapshot {snapshot}, else Launchpad ({len(launchpad)})",
          f"failures {failures[:5]}; launchpad {launchpad}; {result.stderr[-200:]}")
    missing = [f"{n}={v}" for n, v in wanted if not os.path.exists(os.path.join(udir, dsc(n, v)))]
    check(not missing, f"a .dsc for each of the {len(wanted)} source packages", " ".join(missing[:10]))
    for helper in ("wanted.txt", "failures.txt", "apt-warnings.txt"):
        if os.path.exists(os.path.join(udir, helper)):
            os.remove(os.path.join(udir, helper))
    return packages, snapshot


def alpine(build, out, provenance):
    """aports at the release's tag, and each package's upstream files."""
    adir = os.path.join(out, "alpine")
    os.makedirs(adir, exist_ok=True)
    listing = docker(RUNNER, "debugfs -R 'cat /etc/alpine-release' /x/base.ext4 2>/dev/null; echo ---;"
                     " debugfs -R 'cat /lib/apk/db/installed' /x/base.ext4 2>/dev/null",
                     mounts=[(os.path.join(build, "lean"), "/x", "ro")]).stdout
    release, db = listing.split("---", 1)
    release = release.strip()
    packages, current = [], {}
    for line in db.splitlines() + [""]:
        if not line.strip():
            if "P" in current:
                packages.append({"package": current["P"], "version": current["V"], "licenses": current.get("L", ""),
                                 "origin": current.get("o", current["P"])})
            current = {}
        elif line[1:2] == ":":
            current[line[0]] = line[2:]
    origins = sorted({p["origin"] for p in packages})
    check(re.match(r"^\d+\.\d+\.\d+$", release) is not None and origins,
          f"Alpine {release}: {len(packages)} packages from {len(origins)} aports")
    branch = ".".join(release.split(".")[:2])
    script = f"""set -e
apk add -q git >/dev/null
git clone -q --depth 1 --branch v{release} --filter=blob:none --sparse {APORTS} /tmp/aports
cd /tmp/aports
git sparse-checkout set {' '.join(f'main/{o} community/{o}' for o in origins)} >/dev/null 2>&1
for o in {' '.join(origins)}; do
  d=$(ls -d main/$o community/$o 2>/dev/null | head -1)
  [ -n "$d" ] || {{ echo "no aport $o" >> /out/failures.txt; continue; }}
  mkdir -p /out/$o && cp -r "$d"/. /out/$o/
  # The APKBUILD names its sources and their sha512s; fetch the remote ones.
  ( cd /out/$o
    . ./APKBUILD 2>/dev/null
    printf '%s\\n' $source | while read -r s; do
      case "$s" in *::*) name="${{s%%::*}}"; url="${{s#*::}}" ;; *) name="${{s##*/}}"; url="$s" ;; esac
      # Upstream first, then Alpine's own copy of every upstream file
      # (distfiles); the sha512 check below is the same either way.
      case "$url" in http://*|https://*|ftp://*)
        wget -q -T 60 -t 2 -O "$name" "$url" \
          || wget -q -T 60 -t 2 -O "$name" "{DISTFILES}/v{branch}/$name" \
          || echo "fetch $o $url" >> /out/failures.txt ;; esac
    done
    printf '%s\\n' "$sha512sums" | sed '/^$/d' > SHA512SUMS
    sha512sum -c SHA512SUMS >/dev/null 2>&1 || echo "sha512 $o" >> /out/failures.txt
    echo "$pkgname $pkgver-r$pkgrel" > PKGVER )
done
chown -R {os.getuid()}:{os.getgid()} /out
"""
    # The tools run in the pinned Alpine image itself (build-runtime-linux.sh's ALPINE).
    image = re.search(r'^ALPINE="([^"]+)"', open(os.path.join(ROOT, "scripts/build-runtime-linux.sh")).read(), re.M).group(1)
    result = docker(image, script, mounts=[(adir, "/out", "rw")])
    failures = open(os.path.join(adir, "failures.txt")).read().strip() if os.path.exists(os.path.join(adir, "failures.txt")) else ""
    check(result.returncode == 0 and not failures, f"aports v{release} and every upstream file, sha512-checked",
          (failures or result.stderr)[-400:])
    for p in packages:
        pkgver = open(os.path.join(adir, p["origin"], "PKGVER")).read().split()[1] if os.path.exists(os.path.join(adir, p["origin"], "PKGVER")) else "?"
        p["aportVersion"] = pkgver
    mismatched = [f"{p['package']} {p['version']} (aport {p['aportVersion']})" for p in packages
                  if p["aportVersion"] != p["version"]]
    check(not mismatched, "each package's version equals its aport's at the tag", "; ".join(mismatched[:5]))
    if os.path.exists(os.path.join(adir, "failures.txt")):
        os.remove(os.path.join(adir, "failures.txt"))
    return packages, release, image


def helpers(out):
    """The full root's build context (its Dockerfile, which compiles the
    helpers, and every file it copies), without the cached .debs."""
    hdir = os.path.join(out, "helpers")
    os.makedirs(hdir, exist_ok=True)
    guest = os.path.join(ROOT, "Experiments/F08/Guest")
    names = sorted(n for n in os.listdir(guest) if os.path.isfile(os.path.join(guest, n)))
    for name in names:
        shutil.copy(os.path.join(guest, name), hdir)
    sources = [n for n in names if n.endswith(".c")]
    check("Dockerfile" in names and len(sources) >= 5,
          f"the guest build context: {len(names)} files, {len(sources)} helper sources")


def sources_md(manifest, licences):
    """The human list: every component, its licence, version and source file."""
    tag, files = manifest["runtime"], manifest["files"]
    lines = [f"# Sources of the Koala runtime `{tag}`", "",
             f"Built from Koala commit `{manifest['runtimeBuildCommit']}`. Every file below is in the",
             f"release `{tag}` of this repository, in the part named in its path",
             "(`kernel/...` is in `kernel.tar`), with its SHA-256 in `manifest.json`.", "",
             "## Linux kernels", "", "| Kernel | Licence | Version | Source | Build configuration |",
             "| --- | --- | --- | --- | --- |"]
    for k in manifest["kernels"]:
        lines.append(f"| `{k['component']}` | GPL-2.0-only | {k['version']} | `kernel/linux-6.18.60.tar.xz` | `{k['config']}` |")
    lines += ["", "Each kernel's build configuration comes from rebuilding it with the scripts and",
              "fragments in `kernel/recipe/`; the rebuild is byte-identical to the shipped kernel.", "",
              f"## Ubuntu packages (snapshot `{manifest['ubuntu']['snapshot']}`)", "",
              "| Package | Version | Licence | Source package |", "| --- | --- | --- | --- |"]
    for p in sorted(manifest["ubuntu"]["packages"], key=lambda p: p["package"]):
        lic = ", ".join(licences.get(p["package"], [])) or ("see the source's debian/copyright" if p["source"] not in DOCKER_ORIGINS else "Apache-2.0")
        where = (f"`ubuntu/{p['source']}_{re.sub(r'^[0-9]+:', '', p['sourceVersion'])}.dsc`"
                 if p["source"] not in DOCKER_ORIGINS else "Docker's repository, not copied")
        lines.append(f"| {p['package']}{' (' + p['shippedIn'] + ')' if p.get('shippedIn') else ''} | {p['version']} | {lic} | {where} |")
    lines += ["", f"## Alpine packages (Alpine {manifest['alpine']['release']}, the control filesystem)", "",
              "| Package | Version | Licence | Source |", "| --- | --- | --- | --- |"]
    for p in sorted(manifest["alpine"]["packages"], key=lambda p: p["package"]):
        lines.append(f"| {p['package']} | {p['version']} | {p['licenses']} | `alpine/{p['origin']}/` (APKBUILD and upstream files) |")
    lines += ["", "## Koala's guest helpers", "",
              "Apache-2.0, statically linked with glibc (LGPL-2.1; its source is `ubuntu/glibc_*.dsc`).",
              "Their sources are in `helpers/`.", ""]
    return "\n".join(lines)


def pack(out, tag):
    """The release's files: a tar per part, the lists, SHA256SUMS."""
    rdir = os.path.join(out, "release")
    os.makedirs(rdir, exist_ok=True)
    for part in ("kernel", "ubuntu", "alpine", "helpers"):
        result = run(["tar", "--sort=name", "--owner=0", "--group=0", "--numeric-owner",
                      "--mtime=2026-01-01 00:00:00", "-cf", os.path.join(rdir, f"{part}.tar"), part], cwd=out)
        check(result.returncode == 0, f"release part {part}.tar", result.stderr[-200:])
    for name in ("manifest.json", "SOURCES.md"):
        shutil.copy(os.path.join(out, name), rdir)
    names = sorted(n for n in os.listdir(rdir) if n != "SHA256SUMS")
    with open(os.path.join(rdir, "SHA256SUMS"), "w") as f:
        f.write("".join(f"{sha256(os.path.join(rdir, n))}  {n}\n" for n in names))
    big = [n for n in names if os.path.getsize(os.path.join(rdir, n)) >= 2 * 10**9]
    check(not big, f"every release file is under GitHub's 2 GB limit ({len(names)} files, tag {tag})", " ".join(big))


def repo_tree(out, tree, tag):
    """TAG/ in the koala-runtime tree: the lists, and the recipe in the
    layout the scripts expect (recipe/L02 is Koala's Experiments/L02)."""
    target = os.path.join(tree, tag)
    if os.path.exists(target):
        raise SystemExit(f"FAIL {target} exists")
    recipe = os.path.join(target, "recipe")
    shutil.copytree(os.path.join(out, "kernel/recipe"), os.path.join(recipe, "L02"))
    for name in ("config-full-x86_64", "config-lean-x86_64", "containerization-0.47.0-config-x86_64",
                 "containerization-0.47.0-build.sh"):
        shutil.copy(os.path.join(out, "kernel", name), os.path.join(recipe, "L02", name))
    shutil.copytree(os.path.join(out, "helpers"), os.path.join(recipe, "guest"))
    for name in ("SOURCES.md", "manifest.json"):
        shutil.copy(os.path.join(out, name), target)
    with open(os.path.join(recipe, "README.md"), "w") as f:
        f.write(RECIPE_README.format(tag=tag))
    count = sum(len(files) for _, _, files in os.walk(target))
    check(count > 0, f"the repository tree's {tag}/: {count} files")


RECIPE_README = """# The recipe of `{tag}`

The files Koala's runtime build used, as they were at the build's commit.

- **`L02/`** builds the two Linux kernels. `build-kernel.sh` builds the full
  kernel from containerization 0.47.0's `config-x86_64` and build script
  (both here, checked by digest) plus `kernel-x86_64.fragment`.
  `build-lean-kernel.sh` builds the lean kernel from `allnoconfig`, Kata
  Containers 3.17.0's fragments (`kernel/kata-3.17.0/`, Apache-2.0) and
  `kernel-lean-x86_64.fragment`. `config-full-x86_64` and
  `config-lean-x86_64` are the configurations each build produced; with
  them, `make vmlinux` on Linux 6.18.60 gives the shipped kernels. Both
  scripts run in Docker (Ubuntu 24.04 by digest), with
  `KBUILD_BUILD_TIMESTAMP="2026-01-01 00:00:00 UTC"`,
  `KBUILD_BUILD_USER=koala` and `KBUILD_BUILD_HOST=koala`.
- **`guest/`** builds the full VM's root image (`L02/build-full-root.sh` runs it for amd64): its `Dockerfile` (which also
  compiles Koala's guest helpers, statically linked with glibc) and every
  file it copies. The Ubuntu packages it installs are those in
  `runtime-packages-amd64.lock`; their sources are in this runtime's
  release.
"""


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    parser = argparse.ArgumentParser()
    parser.add_argument("--runtime-build", required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--skip-kernels", action="store_true", help="for a dry run of the rest; never for a release")
    parser.add_argument("--repo-tree", help="a koala-runtime checkout: writes TAG/ (lists and recipe) into it")
    args = parser.parse_args(argv)
    build, out = os.path.abspath(args.runtime_build), os.path.abspath(args.output)
    if os.path.exists(out) and os.listdir(out):
        raise SystemExit(f"FAIL {out} is not empty")
    os.makedirs(out, exist_ok=True)
    provenance = json.load(open(os.path.join(build, "provenance.json")))
    lock = provenance_input(provenance, "package-lock")
    lock_path = os.path.join(ROOT, lock["path"])
    check(sha256(lock_path) == lock["sha256"], f"the package lock is the build's ({lock['sha256'][:12]}…)")

    kernel_entries = kernels(build, out, provenance, args.skip_kernels)
    ubuntu_packages, snapshot = ubuntu(build, out, lock_path)
    alpine_packages, release, alpine_image = alpine(build, out, provenance)
    helpers(out)

    files = {}
    for dirpath, _, names in os.walk(out):
        for name in names:
            path = os.path.join(dirpath, name)
            files[os.path.relpath(path, out)] = sha256(path)
    manifest = {
        "schemaVersion": 1, "runtime": args.tag, "runtimeBuildCommit": provenance["environment"]["gitCommit"],
        "kernels": kernel_entries,
        "ubuntu": {"snapshot": snapshot, "packages": ubuntu_packages},
        "alpine": {"release": release, "image": alpine_image, "packages": alpine_packages},
        "notCopied": [{"package": p["package"], "version": p["version"], "licenses": ["Apache-2.0"],
                       "upstream": "https://download.docker.com/linux/ubuntu (source: github.com/docker, github.com/containerd)"}
                      for p in ubuntu_packages if p["source"] in DOCKER_ORIGINS],
        "files": files,
    }
    with open(os.path.join(out, "manifest.json"), "w") as f:
        json.dump(manifest, f, indent=2, sort_keys=True)
    licences = {p["package"]: p.get("licenses", []) for p in json.load(open(os.path.join(build, "content/licenses-full.json"))).get("packages", [])}
    with open(os.path.join(out, "SOURCES.md"), "w") as f:
        f.write(sources_md(manifest, licences))
    pack(out, args.tag)
    if args.repo_tree:
        repo_tree(out, os.path.abspath(args.repo_tree), args.tag)
    total = sum(os.path.getsize(os.path.join(out, p)) for p in files)
    print(f"NOTE {len(files)} files, {total / (1 << 20):.0f} MiB in {out}")
    print(f"RESULT {passed} passed, {failed} failed")
    return failed == 0


if __name__ == "__main__":
    sys.exit(0 if main(sys.argv[1:]) else 1)
