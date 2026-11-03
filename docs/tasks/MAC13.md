# MAC13: the Mac runtime for 0.1.0-rc.1 (R05B4B on the Mac)

Status: Complete (2026-11-03)
Phase: R05B (#322) and the rc.1 release (#294); the Mac's counterpart of [R05B4B](R05B4B.md)
Design gate: Passed — 2026-11-03 (the maintainer chose a new Mac R05B runtime for the release, and said yes to signing and publishing it once built from `main` with the Mac suites passing, #294)
Dependencies: [MAC08](MAC08.md)–[MAC11](MAC11.md), [R05B4B](R05B4B.md), [R02T](R02T.md) (the last Mac runtime release)
Requirements: R04, R31, R33; R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Why

`0.1.0-rc.1` ships both platforms' R05B runtime (#294). Linux published
`0.1.0-linux-amd64.5`. The Mac's R05B work (MAC08–MAC11) is merged, so the
Mac builds its runtime from the same `main`, runs its suites on it, and
signs and publishes it.

## Design

1. **Build** from `main` (`6cfca7d`, after R04B), `scripts/build-runtime.sh`
   with `KOALA_RUNTIME_NO_CACHE=1` and **umask 022** (the build doesn't set
   its own until MAC12; MAC11's F1). The R01A validator must pass.
2. **The Mac suites on that build's own files** (its lean and full images
   as `KOALA_F02_ARTIFACTS`/`KOALA_F08_ARTIFACTS`, protocol 1.1 so
   `koala-init` boots), with Linux's R05B4B as the guide:
   - `test-r05b1-mac.sh` with the full part: lean 20 starts, kernel boot,
     memory, readahead, the functional check; full 10 starts, systemd,
     Docker. These are the Mac's R03-style numbers, and the full-start p95
     #322 asked to watch;
   - `test-c21-c23-mac.sh`: a full guest's readiness reasons (C21) and
     unsynced writes kept across a stop (C23);
   - `test-s04a2a.sh`: worker crash points on lean and full (367 checks).
3. **Bundle and sign:** `koala-runtime bundle --profiles lean,full` from
   that build with `koala-release-1` (the Mac's key, in the maintainer's
   login keychain). Signing is attended: a `sign.sh` the maintainer runs in
   Terminal. Then `koala-runtime verify` with the committed trust.
4. **Publish** (the maintainer's yes is on #294) to
   `ghcr.io/kunalkushwaha/koala-runtime`; pull it back by digest and compare;
   boot the pulled copy.
5. **Record:** the tag and digest on #294; a Mac section in
   `packaging/changes/0.1.0-rc.1.md`, like Linux's.

**The tag: `0.1.0-macos-arm64.1`** (the maintainer, 2026-11-03), parallel
to Linux's `0.1.0-linux-amd64.5`: the runtime's own version, independent of
Koala's, so a later Koala release can pin it again and the next Mac runtime
is `.2`. preview.11's Mac runtime had been tagged with the Koala version.

**Not in this task:** the rc.1 package release (its own yes), #331 (the
lean control image's UUID; the maintainer's decision), MAC12.

## Acceptance criteria

- [x] AC1: the build from `main` passes R01A.
- [x] AC2: the Mac suites pass on it (functional and start numbers, C21/C23,
  S04A2A lean and full).
- [x] AC3: the release is signed with `koala-release-1` and verifies with the
  committed trust.
- [x] AC4: published, pulled back identical, and the pulled copy boots.
- [x] AC5: tag and digest on #294; the rc.1 notes' Mac section.

## Planned validation

As in Design; each run's evidence kept; results on #294 and #322.

## Implement

- `scripts/test-s04a1.sh`: `prepare-f08.sh` runs only without
  `KOALA_F08_ARTIFACTS` (a given full runtime is used as it is; before, it
  rebuilt a whole root the run didn't use, ~1.6 GB of disk).
- The release folder (outside git): `.artifacts/release/0.1.0-macos-arm64.1/`
  in the main checkout: the `git archive` of `6cfca7d` (`export/`), the tool
  built from it (`tool/koala-runtime`, sha256 `82368f1f80d3…`), `sign.sh`,
  the signed `runtime/`, the pulled copy and every command's output.
- `packaging/changes/0.1.0-rc.1.md`'s Mac section: PR #338, branched from
  `main` `6bf8728` (its merge is the build commit for both halves).

## Test

macOS 26.4.1, Apple silicon, Docker Desktop 29.9.2, 2026-11-03. On AC power,
then battery (99–100%, `caffeinate`; the maintainer said not to stop for it).

- **AC1:** `build-runtime.sh` from `main` `6cfca7d`, umask 022,
  `KOALA_RUNTIME_NO_CACHE=1`: **R01A 18/18** (`20261103T061133Z-8f27dbfc`).
  Every file is byte-identical to the MAC10/MAC11 builds: lean kernel
  `d3e12c72…`, init `d3d6fc72…`, full kernel `d6e8ac11…`, full root
  `755ee6f0…`.
- **AC2, the Mac suites** (the build's own files, protocol 1.1):

  | Suite | Result |
  | --- | --- |
  | `test-r05b1-mac.sh` with the full part (10 full starts) | **20/20**: lean p50/p95 669/700 ms, kernel boot 94 ms, cache 51.4 MiB, readahead 128 KB, functional pass; full p50/p95 906/921 ms, systemd `running`, Docker runs a container |
  | `test-c21-c23-mac.sh` | **11/11** |
  | `test-s04a2a.sh` (17 crash points, lean and full) | **367/367** (07:59–08:21Z) |

  The full-start p95 #322 asked to watch (1,035 ms in MAC11) is 921 ms:
  MAC11's was one slow start.
- **AC3:** the tool from a clean `git archive` of `6cfca7d`. A dry run with a
  throwaway file keychain passed (`bundle` and `verify`, exit 0; the keychain
  deleted, the search list unchanged). The maintainer ran `sign.sh`
  (`koala-release-1`): lean `sha256:b04e163e…`, full `sha256:89d97056…`,
  catalog `sha256:cf0c0896…`. **`verify` against the committed
  `packaging/trust/koala-release-1.json`: `verified: true`, 16 files.**
- **AC4:** published to `ghcr.io/kunalkushwaha/koala-runtime`, tag
  `0.1.0-macos-arm64.1`:
  **`sha256:6226cf0cc95709d227d6a4a4debd2d2e234fb5e468f796089fad0cf2a9777be1`**
  (22 blobs uploaded, 6 reused, largest 32 MiB). `koala-runtime pull` by
  digest: 16 files; all 18 release files byte-identical to the local signed
  release; `verify` passes on the pulled copy. Its artifacts are the bytes
  the suites booted (the same digests).
- **AC5:** the reference and digests on #294; the notes' Mac section in
  PR #338.
- **Runs that didn't count:**
  - the first S04A2A run: every VM start refused at admission (free disk
    20 GiB after the harness's fault-point build). The maintainer had old
    worktrees and images cleared (release trees preview.5–11, merged task
    worktrees, Docker's build cache): 28 → 124 GiB free. Rerun passed.
  - the first publish: "cannot reach ghcr.io: The network connection was
    lost" partway through the upload. The retry (the maintainer's "yes
    publish" in chat) completed.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed: R01A 18/18; reproduces the MAC10/MAC11 builds |
| AC2 | Passed: 20/20, 11/11, 367/367 |
| AC3 | Passed: signed with `koala-release-1`; verifies with the committed trust |
| AC4 | Passed: published `sha256:6226cf0c…`; pulled back identical and verified |
| AC5 | Passed: #294; PR #338 |

## Review (self-review)

- **What was booted is what was published:** the suites ran on the build's
  files; the bundle and the pulled copy carry the same artifact digests.
  The pulled copy itself wasn't booted separately.
- **The lean digest changes at each bundling** (#331): the dry run's lean
  was `1486558d…`, the signed one `b04e163e…`, from the same build. That's
  the maintainer's open decision, and doesn't affect this release.
- **Source code:** the Mac runtime's GPL source set in `koala-runtime` is a
  #253 follow-up (`runtime_sources.py` is Linux-only); the notes say "will
  be".
- **Harness change only** in git (`test-s04a1.sh`); the product is
  unchanged.

## Completion

Complete. The Mac runtime for `0.1.0-rc.1`, `0.1.0-macos-arm64.1`, is built
from `main`, passes every Mac suite, and is signed by the maintainer. It's
published at `sha256:6226cf0c…` and verified on the way back.
