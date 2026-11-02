# MAC01: macOS harnesses for C15, C15A, C18 and C19

Status: Complete (2026-11-02)
Phase: Mac checks of shared fixes (the Linux session asks; the Mac session runs)
Design gate: Passed 2026-11-02 (self-review; the user asked for these harnesses in a PR, 2026-11-02: "ok")
Dependencies: [C15](C15.md), [C15A](C15A.md), [C18](C18.md), [C19](C19.md)
Requirements: R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Why

The Linux session fixed four things in shared code and asked the Mac session
to check them on macOS: #262 (C15), #268 (C15A), #273 (C18) and #277 (C19).
Linux has harnesses for its half (`test-c15-linux.sh`, `test-c21-linux.sh`).
The Mac checks were run with two harnesses that so far live only in a local
worktree; this task puts them in the repository, so either session can run
them again.

## Design

Two harnesses on the W17 pattern: a development manager run directly, so the
user's own manager (`dev.koala.manager`) and `~/.koala/run` are untouched; a
lean busybox VM from the local registry fixture; one PASS or FAIL line per
check and a RESULT line. Both first run **preview.16's** manager on a fresh
state, then this build's on the same state, to check an upgrade.

- `scripts/test-c15-mac.sh` + `validate_c15_mac.py` (19 checks):
  1. preview.16 makes a VM with a volume and marks it; its worker with a
     full disk, for comparison (INFO);
  2. this build starts that VM and reads the marks; its resolver file;
  3. a new VM: the resolver file and hostname at boot, after an edit and
     after a symlink (C15A); the blank templates are journaled, and their
     journal takes less than its size on disk (C15's `F_PUNCHHOLE`);
  4. a full 256 MiB disk: the fill ends `failed`/`lost`, the VM `Failed`;
     started again it boots (C15A), a command frees space, the next runs.
- `scripts/test-c18-c19-mac.sh` + `validate_c18_c19_mac.py` (11 checks):
  1. preview.16 leaves finished runs' directories (#270);
  2. this build removes them at startup and logs how many; a run's
     directory goes when the run ends; a VM's console stays readable;
  3. C19: 60 short `run --rm` commands, four at a time, each print their
     line.
- **preview.16's binaries are an explicit input:** `KOALA_PREVIEW16_DIR`,
  by default the installed `~/Library/Application Support/Koala/versions/0.1.0-preview.16`
  (its `koala-manager`, `KoalaNet.app`, `KoalaImageExtractor.app`). If
  they're missing, the harness says so in one FAIL line and stops before
  building anything. The installed files are only copied, never changed;
  the copy of the manager is signed as the harness signs one.
- **Inputs as the other macOS harnesses:** F02, F08 and the guest tools
  under `.artifacts/` (`KOALA_F02_ARTIFACTS`, …), Docker for the guest's
  exec-status helper.
- macOS has no `timeout(1)`: a command with a time limit runs under
  `perl -e 'alarm N; exec …'`, and its exit code is kept without stopping
  the script under `set -e`.
- Cleanup matches the workers by `${RUN#/private}/rt/`: the run directory is
  under `/private/tmp`, and the workers show it as `/tmp`.
- **The validators follow the decisions made since the runs:** C22 (#262)
  accepts that APFS frees nothing when a small journal's zeros are punched,
  so the template's size on disk is reported (INFO, "released" or "not
  released"), not required; #273 accepts that a `run --rm` directory is
  removed once the run's end is confirmed, a moment after the command
  returns, so that moment is reported (INFO) and the end of the harness
  checks that none is left.

### Not changed

Koala's code. The Linux harnesses.

## Acceptance criteria

- [x] AC1: both harnesses and validators are in `scripts/`, with
  `bash -n` and Python parse clean.
- [x] AC2: without preview.16's files, each harness prints one FAIL line
  naming what is missing and a RESULT line, and stops before building.
- [x] AC3: the validators, run on the evidence of the real runs on `main`
  `8606aac` (2026-11-01), pass, with the two accepted differences as INFO
  lines. (Posted then, with the earlier validators: C15 18/19 and C18/C19
  10/11, the two failures being exactly these.)

## Planned validation

`bash -n` and a Python parse; each harness with `KOALA_PREVIEW16_DIR`
pointing at an empty directory (AC2); both validators on the recorded
evidence (AC3). A new full run on real VMs is not part of this task: the
scripts differ from the runs' only in the preview.16 input check, which AC2
covers.

## Implement

- `scripts/test-c15-mac.sh`, `validate_c15_mac.py`,
  `scripts/test-c18-c19-mac.sh`, `validate_c18_c19_mac.py` (new), as
  designed. The setup (builds, the signed helper apps, the guest's
  exec-status helper, the registry fixture) is W17's, as in
  `test-l10g1.sh`; the C15 validator reuses the Linux validator's helpers
  and full-disk checks.

## Test

macOS 26.4.1, Apple silicon, 2026-11-02, the `koala-mac01` worktree at
`main` `ec11b40` plus these files.
- `bash -n` on both harnesses, a Python parse of both validators: clean.
- **AC2:** with `KOALA_PREVIEW16_DIR` an empty directory, each harness
  printed `FAIL preview.16's koala-manager is not in … (set
  KOALA_PREVIEW16_DIR)` and `RESULT: FAIL (0/1)`, exit 1, within a second;
  no `.artifacts` was created.
- **AC3:** on the real runs' evidence (`main` `8606aac`, 2026-11-01,
  `koala-r02v/.artifacts/c15mac/evidence/20261101T095004Z-…` and
  `…/c18c19mac/evidence/20261101T095730Z-…`): **C15: RESULT: PASS (19/19)**,
  with `INFO …-ext4-journal-v2.ext4: size 1073741824 bytes, 18724 KiB on
  disk, journal 16 MiB: not released (APFS, C22)`; **C18/C19: RESULT: PASS
  (11/11)**, with `INFO [koala-manager] removed 3 finished run directories`
  and `INFO right after `run --rm` returned, its run directory was still
  there (removed once its end is confirmed; checked below)`.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed |
| AC2 | Passed: one FAIL line, a RESULT line, nothing built |
| AC3 | Passed: 19/19 and 11/11 on the recorded evidence |

**Not run here:** a new real-VM run of the scripts as committed. They
differ from the recorded runs only in the preview.16 check at the top (AC2)
and the two validator rules (AC3). The Mac is on battery and sleeping in
cycles; the next real run (for #262/#268 after C22) will use them.

## Review (self-review)

- **The user's install:** preview.16's files are read and copied, never
  changed; the manager and `~/.koala/run` are untouched (a development
  manager with its own run directory).
- **Accepted differences are visible:** both are INFO lines with the
  numbers, not silent passes.
- **Disk:** each harness builds release products into
  `.artifacts/<task>/build` (about 2 GiB); free disk below about 25 GiB
  can make VM admission refuse a start, as seen once (`RESOURCE_ADMISSION_FAILED`).

## Completion

Complete. Both harnesses are in `scripts/`; the Mac checks of #262, #268,
#273 and #277 can be repeated with them.
