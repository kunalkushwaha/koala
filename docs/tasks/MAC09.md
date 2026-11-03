# MAC09: R05B2 on the Mac — koala-init on Virtualization.framework

Status: Complete (2026-11-03)
Phase: R05B (#322), the Mac's counterpart of [R05B2](R05B2.md)
Design gate: Passed — 2026-11-03 (self-review; #322's steps; the maintainer's one-source direction)
Dependencies: [R05B2](R05B2.md) (merged, #324), [MAC08](MAC08.md)
Requirements: R04, R09; R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Why

MAC08 measured a 6.18 lean guest on VZ: its boot disks read ahead
8,192 KB (`max_sectors_kb` 4,096), against 128 KB on Kata's 6.12, so its
page cache more than doubles (52 → 127 MiB). R05B2 fixed the same on Linux
with `koala-init`, a freestanding helper that sets every virtio disk's
readahead to 128 KB, then runs the real init (lean 181 → 96 MiB, full
505 → 381 MiB on KVM). #322 asks for the Mac's counterpart.

## Design

The same as R05B2, for the Mac:

- **The worker** (`VZWorkerMachine`): the kernel command line comes from
  `WorkerBackendChecks.kernelCommandLine(_:full:koalaInit:)`, shared with
  Cloud Hypervisor; `koalaInit` is the runtime's guest protocol maximum
  ≥ 1.1, as `CHWorkerMachine` reads it. With a 1.0 runtime the line is what
  it was (the full profile's arguments unchanged; the lean line untouched).
  The lean VZ line has `init=/sbin/vminitd` and no `--` (Koala passes no
  init arguments), so `koala-init` takes its place and `-- /sbin/vminitd`
  follows.
- **The runtime** (`scripts/build-runtime.sh`, as `build-runtime-linux.sh`):
  - `koala-init` joins the guest tools (the shared Dockerfile already
    builds it, freestanding; R05B2 put it in the full root as
    `/sbin/koala-init`);
  - it is written into the lean init file system (Apple's `vminit` image)
    with `debugfs` from the pinned Ubuntu image, root's and `0755`;
  - the lean manifest gets the new `initSHA256`, `koalaInitSHA256`, and
    `guestProtocolMaximum` 1.1.
- **The validator** (`validate_r01a.py`, the Mac's check): `koala-init` in
  the guest tools; protocol 1.1 declared; the full root's `koala-init` is
  the guest tools' binary and the manifest's; the manifest's `initSHA256` is
  the shipped `init.ext4`.
- **Test fixture:** `KOALA_FIXTURE_GUEST_PROTOCOL_MINOR=1` makes the
  fixture's bundles declare 1.1, so a test manager boots through
  `koala-init` (default 1.0, unchanged).
- **Not changed:** `vminitd` (Apple's published image), the guest protocol
  document (R05B2 updated it), Linux.

## Acceptance criteria

- [x] AC1: the Mac's runtime build packs `koala-init` and declares 1.1; R01A
  passes, with the new checks.
- [x] AC2: on VZ with a 1.1 runtime, the lean guest boots through
  `koala-init` (its command line shows it), its boot disks read ahead
  128 KB, its page cache drops, and the functional check passes.
- [x] AC3: the same runtime declaring 1.0 boots as before (no `koala-init`
  on the command line, 8,192 KB readahead): old runtimes are unaffected.
- [x] AC4: a full VM boots through `koala-init` on VZ: readahead 128 KB,
  systemd `running`, Docker runs a container.
- [x] AC5: `swift test` passes.

## Planned validation

The runtime build; `test-r05b1-mac.sh` with the new runtime's lean and full
files, once declaring 1.0 and once 1.1 (with the full part); `swift test`.
Results on #322.

## Implement

- `Sources/KoalaWorker/VZWorkerMachine.swift`: `WorkerVMM` and
  `WorkerDeviceExtension` take `koalaInit`, read from the plan as
  `CHWorkerMachine` reads it; the command line is
  `WorkerBackendChecks.kernelCommandLine` for the full profile or with
  `koala-init`, and untouched otherwise.
- `Sources/KoalaJobVolumeSuccessFixture/main.swift`:
  `KOALA_FIXTURE_GUEST_PROTOCOL_MINOR=1` (tests only).
- `scripts/build-runtime.sh`: `koala-init` in the guest tools; written into
  `lean/init.ext4` with `debugfs`; the lean manifest's `initSHA256`,
  `koalaInitSHA256`, `guestProtocolMaximum` 1.1.
- `scripts/validate_r01a.py` (the Mac's `check`): the three checks above.
- `scripts/test-r05b1-mac.sh`, `scripts/validate_r05b1_mac.py` (MAC08's
  harness): an optional full-VM part (`KOALA_R05B1MAC_FULL=1`), the lean
  `/proc/cmdline`, and the expected readahead (`KOALA_R05B1MAC_EXPECT_KOALA_INIT`).

## Test

macOS 26.4.1, Apple silicon, on AC power, 2026-11-03, worktree `koala-mac09`
at `main` `66493ff` plus this change; Docker quit for the VM runs.

- **AC1, the runtime build:** `build-runtime.sh`, **R01A validation passed:
  18 checks** (`20261103T004210Z-6b8902bf`). The 3 new ones pass: protocol
  1.1; `koala-init` the same binary in the guest tools, full root and
  manifest; the manifest's `initSHA256` is the shipped image. The full root
  has 6,065 entries.
- **AC2/AC3/AC4, on VZ** (`test-r05b1-mac.sh` with that runtime's own lean
  files and full root and kernel; our lean kernel `d3e12c72…`):

  | Lean | declared 1.0 (`p10`, 16/16) | declared 1.1 (`p11`, 20/20) |
  | --- | --- | --- |
  | `/proc/cmdline` | `… init=/sbin/vminitd ro rootfstype=ext4 root=/dev/vda` | `… init=/sbin/koala-init ro rootfstype=ext4 root=/dev/vda -- /sbin/vminitd` |
  | `read_ahead_kb` (vda–vdd) | 8,192 | **128** |
  | `Cached`, median of 9 | 127.0 MiB | **51.4 MiB** |
  | guest used, median of 9 | 22.0 MiB | 22.3 MiB |
  | kernel boot p50 | 94 ms | 94 ms |
  | start p50 / p95 (n = 20) | 583 / 707 ms | 690 / 709 ms |
  | functional (exec, DNS, TCP, 4 MiB in and out) | pass | pass |

  **Full VM, declared 1.1:** `init=/sbin/koala-init … -- /sbin/init`,
  `read_ahead_kb` 128 on vda–vdc, systemd `running`, Docker runs a
  container, 5 starts p50 916 ms (767–1,034).
- **Start time, not an AC:** lean starts fall in two groups one `--wait`
  poll apart (~575 and ~690 ms): 11 of 20 in the faster group at 1.0, 5 of
  20 at 1.1; p95 unchanged. The compare's "no more than 100 ms slower at the
  median" check fails (690 vs 583 ms), one poll step. The console prints
  nothing after `Run /sbin/koala-init as init process`, so it can't be timed
  more finely here. On KVM the Linux session saw 1.1 move starts into the
  faster group; they read it as a few ms either way across a poll boundary,
  not worth a finer timer unless the p95 moves (#322).
- **AC5:** `swift test --no-parallel`: **879 tests passed**, exit 0,
  including R05B2's `KoalaInitCommandLineTests` (6).
- **Runs that didn't count:**
  - the first measurement run was refused: free disk 16 GiB after the
    runtime build, under the admission reserve. I freed only my own build
    intermediates (MAC08's F02/F08 builds, Go caches), reaching 23 GiB, and
    reran. Docker's 180 GB disk image is the user's and wasn't touched.
  - the validator read the full guest's systemd state from the whole saved
    output (the CLI's execution lines around `running`). It now picks the
    state line; the evidence was revalidated, not rerun.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed: R01A 18/18 with the new checks |
| AC2 | Passed: lean through `koala-init`, readahead 128 KB, cache 127 → 51 MiB, functional pass |
| AC3 | Passed: declared 1.0, the same runtime boots `vminitd` directly, readahead 8,192 KB, 16/16 |
| AC4 | Passed: full through `koala-init`, readahead 128 KB, systemd running, Docker runs a container |
| AC5 | Passed: 879 tests |

## Review (self-review)

- **One recipe:** the worker uses the same command-line function as Cloud
  Hypervisor, and the build packs `koala-init` the way Linux's does.
- **Apple's `vminit` image is modified** (one file added). Its manifest
  digest now names the modified image, the provenance records the new
  `init.ext4`, and `vminitd` itself is unchanged.
- **A runtime that declares 1.1 must carry `koala-init` in both images;**
  the validator enforces it at build time. A 1.1 declaration on a root
  without it would not boot (kernel: no init), so the fixture's switch is
  for tests only.
- **The start-time grouping** is recorded, not resolved, as agreed on #322.
- **Product code: `VZWorkerMachine` only** (its kernel command line, the same
  as a 1.0 runtime gets today); the rest is the Mac's build, its validator
  and test code. The Linux path is unchanged.
- **Next (#322):** R05B4A's ext4 normalization on the Mac's images (PR
  #327), and R05B3's full kernel at 6.18.60 for arm64.

## Completion

Complete. The Mac's runtime boots through `koala-init` when it declares 1.1:
the lean guest's page cache drops from 127 to 51 MiB, back to Kata's
level. The full guest also reads ahead 128 KB, and old runtimes are
unaffected.
