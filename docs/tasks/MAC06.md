# MAC06: the Mac runtime rebuilt with C23's packer (R05A step 0)

Status: Complete (2026-11-03): built and recorded; not bundled or signed, by the maintainer's choice (F1, below)
Phase: Mac checks of shared fixes ([#294](https://github.com/kunalkushwaha/koala/issues/294)), and [R05A](R05A.md)'s step 0
Design gate: Passed — 2026-11-02 (the user: "do it today night", lid kept open)
Dependencies: [C23](C23.md), [R01A](R01A.md), [R02T](R02T.md)
Requirements: R04, R31; R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Why

The Linux runtime `0.1.0-linux-amd64.4` was rebuilt with C23's packer, so it
has no `/.dockerenv` (#294). The Mac's published runtime came from the
2026-10-06 build, whose full root still has it. Mac VMs are safe, because
Koala removes the file at boot and syncs on stop, but the two platforms no
longer come from the same recipe. The rebuild is also R05A's step 0: its
digests are the Mac baseline that the `koala-runtime` repository must
reproduce ([runtime-build.md](../runtime-build.md)).

## Design

- `scripts/build-runtime.sh` (R01A), unchanged, with `KOALA_RUNTIME_NO_CACHE=1`
  so Docker rebuilds the full root. It runs in the `koala-r02v` worktree at
  `main` `0ecab8a`, because the build refreshes `.artifacts/f08/runtime`.
  The Kata kernel is copied in from the main checkout (`cp -c`); its digest
  is checked against the pin.
- A guard stops the build if free disk falls below 15 GiB, or the battery
  below 30% on battery power.
- **Checks:** R01A's validator passes; the new full root has no
  `/.dockerenv`, read with `debugfs`, with the 2026-10-06 root as the
  control; every output's digest is compared with the 2026-10-06 build.
- **Not in this task:** bundling, signing and publishing. A runtime ships
  with the Koala release that pins it (preview.17).

## Acceptance criteria

- [x] AC1: the build passes R01A's validator.
- [x] AC2: the new full root has no `/.dockerenv`; the 2026-10-06 root has it.
- [x] AC3: every output's digest is recorded and compared with the
  2026-10-06 build, each difference explained.

## Implement

No code change. Wrapper: the build plus the guard (kept with the evidence).

## Test

macOS 26.4.1, Apple silicon, 2026-11-02 15:13–15:18Z (5 minutes; the full
kernel matched its pinned digest and was reused). It started on battery at
100% and was on AC power from the first guard sample on. Free disk stayed at
30–33 GiB. Output: `koala-r02v/.artifacts/runtime/20261102T151332Z-35b641d5`.
Logs: `.artifacts/mac-runtime-rebuild/` in the main checkout.

- **AC1:** `R01A validation passed: 15 checks`. The full root has 6,052
  entries. The licences cover 184 packages, with none unknown.
- **AC2:** `debugfs -R "stat …"` in the pinned Ubuntu image, read-only:

  | File | 2026-11-02 root | 2026-10-06 root |
  | --- | --- | --- |
  | `/.dockerenv` | not found | inode 12, regular file |
  | `/etc/os-release` | inode 207 | inode 207 |
  | `/usr/bin/dockerd` | inode 747 | inode 747 |

  The packer that ran is this tree's F08 tool, which unlinks `/.dockerenv`
  (`Artifacts.swift`, C23). The content list (`content/full-root.tsv`) still
  names it, because it lists `docker export`'s tar, which is read before
  packing.
- **AC3:** the outputs (sha256), with the R05A baseline in bold:

  | Output | 2026-11-02 | 2026-10-06 | |
  | --- | --- | --- | --- |
  | `full/vmlinux-arm64` | **`e94c7bee84da…`** | `e94c7bee84da…` | same: the kernel rebuilds exactly |
  | `full/package-lock.txt` | **`cf7ac2957295…`** | `cf7ac2957295…` | same |
  | `full/root-8192.ext4` | **`ae88d7acc6f8…`** | `98596816094f…` | differs: no `/.dockerenv` (C23), ext4 metadata |
  | `lean/vmlinux.container` | **`67bac9f416af…`** | `67bac9f416af…` | same: Kata 3.17.0, pinned |
  | `lean/init.ext4` | **`211f382dc539…`** | `74eb9ebe0c03…` | differs: same pinned `vminit` input, new ext4 bytes |
  | `lean/base.ext4` | **`afa2d24c554a…`** | `758fb053f67b…` | differs: same pinned Alpine input, new ext4 bytes |
  | `lean/writable.ext4` | **`4e112949a3dc…`** | `5b1b96655462…` | differs: an empty ext4, new bytes |
  | `guest-tools/koala-transfer` | **`1fcc9c0b7d35…`** | `80131fcbd4bd…` | differs: its source changed (L10F, `548361e`) |
  | `guest-tools/` (other four) | same | same | busybox, exec-status, host-exec, subreaper |

  The full digests are in the build's `provenance.json`.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed: R01A validator, 15 checks |
| AC2 | Passed: no `/.dockerenv` in the new root; present in the control |
| AC3 | Passed: 13 outputs compared; each difference explained |

## Review (self-review)

- **Finding F1, which blocks signing as R02T did it:** the lean ext4 images
  aren't reproducible. Their pinned inputs are the same as 2026-10-06, but
  the bytes differ (inferred: ext4 UUIDs and times; not yet diffed). A lean bundle takes
  `lean/init.ext4` from the build, and records the build's provenance as
  evidence. So bundling this build gives the lean runtime a new digest, even
  though its content is the same. preview.11 (R02T) kept the published lean
  digest (`5027622946ef…`) by bundling from the 2026-10-06 build itself,
  with `--lean-control` for the one file that option covers. A new lean
  digest would change the default lean runtime of every installed Koala at
  upgrade. The user decides between:
  1. a bundler option that carries the published lean bundle into the new
     release unchanged, so only the full bundle and the catalog are new (a
     code task of its own, through the full loop);
  2. accepting a new lean digest for preview.17, with the same content, and
     testing the upgrade with existing lean VMs (as Linux does for each
     `.N`).

  **The maintainer's choice (2026-11-03, #294):** neither. preview.17's Mac
  half keeps preview.11's runtime as it is (Mac VMs are protected by C23's
  Koala-side fixes). R05B replaces the lean kernel for both platforms, so a
  lean digest made now would be short-lived; R05B also makes the image
  builds reproducible (fixed UUIDs, hash seeds and times), Linux first, then
  the Mac's packer. This build is not bundled or signed.

  For R05A's baseline this matters too: the lean ext4 digests can't be
  reproduced byte for byte, so step 3 has to compare the lean files'
  content or make the images reproducible.
- **The full kernel rebuilds exactly,** so it is a strict baseline.
- **Docker Desktop** was already running when the build started, so it was
  left running.

## Completion

Complete: the Mac runtime is rebuilt from `main` with C23's packer, without
`/.dockerenv`, and its digests are recorded as R05A's baseline. It is not
signed or published: preview.17 keeps preview.11's Mac runtime (the
maintainer, 2026-11-03).
