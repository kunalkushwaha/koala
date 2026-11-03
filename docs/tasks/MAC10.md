# MAC10: R05B4A on the Mac — reproducible ext4 images

Status: Complete (2026-11-03)
Phase: R05B (#322), the Mac's counterpart of [R05B4A](R05B4A.md)
Design gate: Passed — 2026-11-03 (self-review; #322: "the same script should apply to the Mac's images")
Dependencies: [R05B4A](R05B4A.md) (merged, #327), [MAC06](MAC06.md) (F1), [MAC09](MAC09.md)
Requirements: R04, R31; R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Why

MAC06's F1: two Mac runtime builds from the same pinned inputs made lean
ext4 images with different bytes (the UUID and the build-time directory
times), so any bundle of a new build got a new lean digest, and R05A step 3
couldn't prove the move by digest. R05B4A fixed it on Linux with
`scripts/ext4_normalize.py` (a fixed UUID, hash seed, superblock and inode
times, and the journal's UUID copies). #322 asks to apply it to the Mac's
images.

## Design

- **`scripts/build-runtime.sh`, as `build-runtime-linux.sh`:** after the
  last write to each image (the lean init's after `koala-init` is written
  in, MAC09), `ext4_normalize.py` normalizes `lean/init.ext4`,
  `lean/base.ext4`, `lean/writable.ext4` and `full/root-8192.ext4`, with the
  same names as Linux (`lean-init`, `lean-base`, `lean-writable`,
  `full-root`). The lean manifest's `initSHA256`, `baseSHA256` and
  `writableSHA256` are then the normalized images'.
- **The e2fsprogs runner:** the pinned Ubuntu image the Mac build already
  uses (24.04, e2fsprogs 1.47.0); the script's `--runner` takes any image
  with 1.47 (#322). Linux uses its `koala-l02-runner:1`, which the Mac
  doesn't build.
- **Provenance:** `recipe-ext4_normalize.py`, as the Linux record.
- **No change** to the script itself, the Linux build, or the validator
  (the Mac's check already requires the manifest's `initSHA256` to be the
  shipped image).

## Acceptance criteria

- [x] AC1: the Mac's runtime build normalizes the four images (each
  normalizer run passes, `e2fsck -fn` clean) and passes R01A.
- [x] AC2: two builds from the same inputs, the second rebuilding the full
  root without Docker's cache, give identical lean images; every
  difference that remains is explained.
- [x] AC3: the normalized runtime boots on VZ: lean and full through
  `koala-init`, the functional check, Docker in the full guest.

## Planned validation

Two runtime builds (`KOALA_RUNTIME_NO_CACHE=1` for the second), every output
compared; `test-r05b1-mac.sh` on the second build's files with protocol 1.1
and the full part. Results on #322.

## Implement

- `scripts/build-runtime.sh`: after `koala-init` is written into the lean
  init, `ext4_normalize.py` runs on the four images (Linux's names), with the
  pinned Ubuntu image as the e2fsprogs runner; the lean manifest's three
  image digests are refreshed.
- `scripts/runtime_provenance.py` (the Mac's `record`):
  `recipe-ext4_normalize.py`.

## Test

macOS 26.4.1, Apple silicon, on AC power, Docker Desktop 29.9.2, 2026-11-03,
worktree `koala-mac10` at `main` `bb4cb56` plus this change.

- **AC1:** both builds: each of the four normalizer runs `RESULT 5 passed,
  0 failed` (including `e2fsck -fn` clean); **R01A validation passed: 18
  checks** (`20261103T020320Z-2018f66e`, `20261103T021550Z-ff128588`).
- **AC2, build A then build B (`KOALA_RUNTIME_NO_CACHE=1`, the full root
  rebuilt by Docker without its cache): every output byte-identical.**

  | Output | sha256 (both builds) |
  | --- | --- |
  | `lean/vmlinux.container` | `d3e12c7273eb…` |
  | `lean/init.ext4` | `d3d6fc721348…` |
  | `lean/base.ext4` | `2fe37129168e…` |
  | `lean/writable.ext4` | `230a676408a9…` |
  | `lean/manifest.json` | `1f5e2405b3e3…` |
  | `full/vmlinux-arm64` | `e94c7bee84da…` |
  | `full/root-8192.ext4` | `755ee6f00d2f…` |
  | `full/package-lock.txt` | `cf7ac2957295…` |
  | the six guest tools | the same in both |

  Unlike Linux, where `init` and the full root still differ in `vminitd`
  and `vmexec` (built from Swift source), the Mac takes them from Apple's
  published `vminit` image, so its whole runtime is reproducible.
- **AC3, on VZ** (`test-r05b1-mac.sh`, build B's lean files and full
  root, protocol 1.1, the full part): **RESULT PASS (20/20)**.
  - Lean: through `koala-init`, readahead 128 KB, `Cached` 51.4 MiB, start
    p50/p95 589/704 ms, kernel boot 94 ms; functional pass.
  - Full: `init=/sbin/koala-init … -- /sbin/init`, readahead 128 KB, systemd
    `running`, Docker runs a container; 5 starts p50 984 ms.
- **A run that didn't count:** the first VZ run was refused at admission
  (free disk 18 GiB after two runtime builds). I removed my own
  regenerable outputs (build A, an old harness build, F02/F08 intermediates)
  to 22 GiB and reran.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed: four normalizer runs clean per build; R01A 18/18 twice |
| AC2 | Passed: every output identical across two builds, the second without Docker's cache |
| AC3 | Passed: 20/20 on VZ, lean and full |

## Review (self-review)

- **The same script and names as Linux;** only the runner image differs
  (the Mac build's pinned Ubuntu, e2fsprogs 1.47.0).
- **MAC06's F1 is closed for the Mac:** a new build reproduces the previous
  one, so R05A step 3 can prove the move by digest, and a lean runtime only
  gets a new digest when its content changes.
- **Build-only change;** the product and the validator are unchanged (the
  Mac's check already ties the manifest's init digest to the shipped
  image).
- **Shared follow-up (Linux's note on #322):** `debugfs -R` can exit 0 on a
  failed command, so the `koala-init` write step doesn't fail on a bad
  write on either platform; the boot checks catch it. To fix once, for
  both.

## Completion

Complete. The Mac's runtime build is reproducible: two builds from the same
inputs, the second without Docker's cache, give identical files throughout,
and the normalized runtime boots lean and full on VZ.
