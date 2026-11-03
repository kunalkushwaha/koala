#!/usr/bin/env python3
"""R05B4A: make an ext4 image's bytes depend only on its content.

    ext4_normalize.py IMAGE NAME [--runner IMAGE]

Two runtime builds from the same inputs made different ext4 images: the file
system's UUID (the superblock's and the journal superblock's copies), the
directory hash seed (images made by mkfs.ext4), the superblock's times, and
the times of the inodes made at build time. This sets each to a value that
depends only on NAME and a fixed date (2026-01-01T00:00:00Z):

- the UUID (tune2fs -U) and, with dir_index, the hash seed (debugfs ssv
  hash_seed), both from SHA-256 of "koala-runtime NAME";
- every inode of an initialised inode table (allocated, or freed by the
  formatter: its dtime): atime, ctime, mtime, crtime and dtime later than the
  fixed date clamped to it, nanoseconds zero (debugfs reads them, then sets
  only those); earlier times (files' own, from their layers) stay;
- last, the superblock's mkfs_time, wtime, mtime and lastcheck (debugfs ssv,
  with e2fsprogs' clock fixed by E2FSPROGS_FAKE_TIME), then copied to every
  backup superblock (tune2fs -c -1);
- the journal superblock's s_uuid and s_users[0] (written with dd in the runner: the tool
  refuses an external journal or one with checksums).

e2fsprogs runs in the pinned runner image (koala-l02-runner:1, as the rest of
the runtime build), so its tools keep metadata checksums right; e2fsck -fn
must find the image clean afterwards. Prints one PASS or FAIL line per check
and a RESULT line.
"""
import hashlib
import os
import re
import subprocess
import sys
import tempfile
import uuid

FIXED = 1767225600  # 2026-01-01T00:00:00Z
JBD2_MAGIC = 0xC03B3998
TIMES = ("atime", "ctime", "mtime", "crtime", "dtime")


class Image:
    def __init__(self, path, runner):
        self.path = os.path.abspath(path)
        self.dir, self.name = os.path.split(self.path)
        self.runner = runner

    def run(self, *command, stdin=None, check=True):
        """A tool in the runner image, the image's directory mounted at /x."""
        result = subprocess.run(
            # e2fsprogs' own "now" is the fixed time, so no tool stamps the
            # superblock's write time with the clock.
            ["docker", "run", "--rm", "-i", "-e", f"E2FSPROGS_FAKE_TIME={FIXED}",
             "-v", f"{self.dir}:/x", self.runner, *command],
            input=stdin, capture_output=True, text=True)
        if check and result.returncode != 0:
            raise SystemExit(f"FAIL {' '.join(command[:2])}: {result.stderr.strip()[:300]}")
        return result

    def at(self):
        return f"/x/{self.name}"


def header(image):
    text = image.run("dumpe2fs", "-h", image.at()).stdout
    fields = dict(line.split(":", 1) for line in text.splitlines() if ":" in line)
    return {k.strip(): v.strip() for k, v in fields.items()}


def initialised_inodes(image, per_group):
    """Every inode of each group whose inode table is initialised (not
    INODE_UNINIT): allocated ones, and free ones the formatter wrote."""
    text = image.run("dumpe2fs", image.at()).stdout
    inodes = []
    for group, flags in re.findall(r"^Group (\d+): .*?(\[[^\]]*\])?$", text, re.M):
        if "INODE_UNINIT" in flags:
            continue
        first = int(group) * per_group + 1
        inodes.extend(range(first, first + per_group))
    return inodes


def stats(image, inodes):
    """{inode: {field: seconds}} for the times later than FIXED, or with nanoseconds."""
    commands = "".join(f"stat <{n}>\n" for n in inodes)
    out = image.run("debugfs", "-f", "-", image.at(), stdin=commands).stdout
    later, current = {}, None
    for line in out.splitlines():
        found = re.match(r"^Inode: (\d+)\s", line)
        if found:
            current = int(found.group(1))
            continue
        found = re.match(r"^\s*(atime|ctime|mtime|crtime|dtime): 0x([0-9a-f]+)(?::([0-9a-f]+))?", line)
        if found and current is not None:
            seconds = int(found.group(2), 16)
            extra = int(found.group(3) or "0", 16)
            if seconds > FIXED or extra != 0:
                later.setdefault(current, {})[found.group(1)] = (seconds, extra)
    return later


def patch_journal(image, uuid_bytes, journal_block, block_size):
    """s_uuid and s_users[0] of an internal journal without checksums. Read
    and checked here; written in the runner image, as the tools write (the
    runtime build's packer makes some images as root)."""
    start = journal_block * block_size
    with open(image.path, "rb") as f:
        f.seek(start)
        sb = f.read(1024)
    if int.from_bytes(sb[0:4], "big") != JBD2_MAGIC:
        raise SystemExit("FAIL the journal superblock's magic is not JBD2's")
    compat = int.from_bytes(sb[0x24:0x28], "big")
    incompat = int.from_bytes(sb[0x28:0x2C], "big")
    if compat & 0x1 or incompat & (0x8 | 0x10):
        raise SystemExit("FAIL the journal has checksums; refusing to write it by hand")
    escaped = "".join(f"\\{b:03o}" for b in uuid_bytes)
    for offset in (0x30, 0x100):
        image.run("sh", "-c", f"printf '{escaped}' | dd of={image.at()} bs=1 seek={start + offset} "
                  "count=16 conv=notrunc status=none")
    with open(image.path, "rb") as f:
        f.seek(start)
        after = f.read(1024)
    if after[0x30:0x40] != uuid_bytes or after[0x100:0x110] != uuid_bytes:
        raise SystemExit("FAIL the journal superblock's UUID copies were not written")


def main(argv):
    if len(argv) < 2:
        raise SystemExit(__doc__)
    runner = "koala-l02-runner:1"
    if "--runner" in argv:
        runner = argv[argv.index("--runner") + 1]
    image = Image(argv[0], runner)
    name = argv[1]
    passed = failed = 0

    def check(ok, label, detail=""):
        nonlocal passed, failed
        print(("PASS " if ok else "FAIL ") + label + (f": {detail}" if detail and not ok else ""))
        passed, failed = passed + bool(ok), failed + (not ok)

    h = header(image)
    features = h.get("Filesystem features", "").split()
    check("has_journal" not in features or h.get("Journal inode") == "8",
          f"{name}: an internal journal (or none)")
    digest = hashlib.sha256(f"koala-runtime {name}".encode()).digest()
    fs_uuid = uuid.UUID(bytes=digest[:16], version=4)
    seed = uuid.UUID(bytes=digest[16:32], version=4)

    image.run("tune2fs", "-U", str(fs_uuid), image.at(), stdin="y\n")

    per_group = int(h["Inodes per group"])
    inodes = initialised_inodes(image, per_group)
    later = stats(image, inodes)
    commands = []
    for inode, fields in sorted(later.items()):
        for field, (seconds, extra) in fields.items():
            if seconds > FIXED:
                commands.append(f"set_inode_field <{inode}> {field} @{FIXED}\n")
            if field != "dtime":
                commands.append(f"set_inode_field <{inode}> {field}_extra 0\n")
    if commands:
        image.run("debugfs", "-w", "-f", "-", image.at(), stdin="".join(commands))
    check(not stats(image, inodes), f"{name}: no time after 2026-01-01 in {len(inodes)} inodes "
          f"({len(later)} were changed)")
    # Last: the superblock (and the hash seed); each debugfs write above
    # moved wtime.
    ssv = "".join(f"ssv {field} @{FIXED}\n" for field in ("mkfs_time", "wtime", "mtime", "lastcheck"))
    if "dir_index" in features:
        ssv += f"ssv hash_seed {seed}\n"
    image.run("debugfs", "-w", "-f", "-", image.at(), stdin=ssv)
    # debugfs writes only the primary superblock; tune2fs writes every
    # backup from it (-c -1: no mount-count check, the same either way).
    image.run("tune2fs", "-c", "-1", image.at())

    if "has_journal" in features:
        block = image.run("debugfs", "-R", "bmap <8> 0", image.at()).stdout.strip().splitlines()[-1]
        patch_journal(image, fs_uuid.bytes, int(block), int(h["Block size"]))
    after = header(image)
    check(after.get("Filesystem UUID") == str(fs_uuid), f"{name}: UUID {fs_uuid}")
    check("dir_index" not in features or after.get("Directory Hash Seed") == str(seed), f"{name}: hash seed")
    fsck = image.run("e2fsck", "-fn", image.at(), check=False)
    check(fsck.returncode == 0, f"{name}: e2fsck -fn clean", fsck.stdout.strip()[-300:])
    print(f"RESULT {passed} passed, {failed} failed")
    return failed == 0


if __name__ == "__main__":
    sys.exit(0 if main(sys.argv[1:]) else 1)
