# MAC07: C26's remembered runtime verification on macOS

Status: Complete (2026-11-03)
Phase: Mac checks of shared fixes ([#315](https://github.com/kunalkushwaha/koala/issues/315), C26's AC4)
Design gate: Passed — 2026-11-03 (self-review; the user: "yes start")
Dependencies: [C26](C26.md), [MAC05](MAC05.md)
Requirements: R06, R07, R33; R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Why

C26 (#309) makes the manager remember each runtime file's verification in
`ARTIFACT_ROOT/verified/` and reuse it while the file's stamp (device, inode,
size, change and modification times) is unchanged; before, every start
re-hashed every runtime file. On the Mac, `VerificationStamp` reads
`st_ctimespec` and `st_mtimespec`, so this is that code's first Darwin
build. #315 asks for `swift test`, lean and full warm start times before and
after, the records' modes, and optionally a byte changed in place.

## Design

`scripts/test-c26-mac.sh`, on MAC05's development-manager setup (the user's
manager and `~/.koala` untouched; a private CLI home):

- **One variable:** the manager. The first phase runs a release
  `koala-manager` from `main` `8a404bc` (just before #316's merge, with
  C25), `KOALA_C26MAC_BEFORE_MANAGER`; the second this tree's. Same state,
  same VMs, same CLI (with C25).
- **A lean VM** (1 vCPU, 512 MiB, 1 GiB, no internet) and **a full VM**
  (`fixture-full`). In each phase: one warm-up start and stop per VM (with
  C26, the first start after an import hashes and records; C26's racily-
  clean rule), then ten rounds of `start --wait` and `stop --wait` per VM,
  timed by the CLI's wall clock (C25's 100 ms poll is the resolution).
- **The records:** `verified/`'s mode and owner, and each record's, after
  the second phase.
- **A byte changed in place** (#315's optional item): one byte of the lean
  kernel's blob (Kata's, pinned, only in the lean bundle) flipped at offset
  4096, keeping inode and size. The next lean start must be refused. The
  file is then restored in place, and after 3 s (past C26's 2 s window) a
  start must succeed and the record come back.
- **Validator** `scripts/validate_c26_mac.py`, bounds set before the first
  run: a full start at least 1 s quicker with C26 (W09B3: about 2.4 s of a
  Mac full start was re-hashing); a lean start not slower (its re-hash was
  about 0.19 s); `verified/` 0700 and every record 0600, the user's; the
  tamper refused and the restore accepted.
- Docker Desktop is quit for the run if its VM puts the Mac under memory
  pressure (it closed VM admission in MAC05), and started again after.

## Acceptance criteria

- [x] AC1: `swift test` on `main` with C26 passes, the new
  `RuntimeBundleTests` included (C26 added 5; #315 says 6).
- [x] AC2: the harness passes: full starts at least 1 s quicker, lean not
  slower; the records' modes; the tamper refused, the restore accepted.

## Planned validation

The harness once (more only if a run measures nothing), then
`swift test --no-parallel`, builds deleted after use (disk: about 31 GiB
free). Results posted on #315.

## Implement

- `scripts/test-c26-mac.sh`: MAC05's setup; the manager restarted on the same
  state for each phase; a lean and a full VM; warm-up, then ten timed starts
  and stops per VM per phase; the records listed with `stat`; the lean
  kernel's blob changed in place, then restored in place.
- `scripts/validate_c26_mac.py`: the checks above, with INFO lines for every
  duration.

## Test

macOS 26.4.1, Apple silicon, on AC power, 2026-11-02 15:39Z, worktree
`koala-mac07` at `main` `0ecab8a` (C26 merged). The before manager: a release
`koala-manager` built at `8a404bc` (sha256 `a27626722d00…`); this tree's
(`dba3cd991947…`). Docker Desktop was quit for the run and started again
after it. Evidence: `.artifacts/c26mac/evidence/20261102T153948Z-a8e6f13f-…`.

- **AC2, the harness: RESULT PASS (17/17).** 97 CLI calls, all exit 0 except
  the tampered start.

  | Warm `start --wait`, n = 10 | before C26 (median) | after C26 (median) | change |
  | --- | --- | --- | --- |
  | lean | 1,412 ms (1,317–1,443) | 787 ms (654–790) | −625 ms |
  | full | 4,332 ms (4,155–4,368) | 961 ms (865–1,002) | −3,371 ms |

  - **The warm-up starts:** before C26, lean 1,854 ms and full 4,209 ms.
    After C26, lean 1,114 ms and full 3,913 ms: the first start after the
    import hashes and records, then later starts reuse the records.
  - **Records:** before C26 there is no `verified/`. After C26 it is
    `drwx------`, the user's, with 8 records, all `-rw-------` and the
    user's: 3 for the lean bundle and 5 for the full one, each named
    `BUNDLE.BLOB`.
  - **A byte changed in place** at offset 4096 of the lean kernel's blob.
    The inode and size stayed the same, and the modification and change
    times moved. The next lean start **was refused** (`WORKER_NOT_STARTED`).
    Restored in place, the file had its SHA-256 again. After 3 s a start
    succeeded, and the kernel's record was back.
- **AC1:** `swift test --no-parallel`: **873 tests passed**, exit 0, in 80 s,
  with C26's 5 new tests:
  - `aVerifiedArtifactIsRememberedUntilItsFileChanges`
  - `aChangeInPlaceIsNoticedThroughTheStamp`, which relies on APFS moving
    the change time
  - `aRecordThatFailsAnyCheckIsIgnoredNotTrusted`
  - `withoutARecordDirectoryItStillVerifiesAndOffByDefaultWritesNone`
  - `aFileChangedJustBeforeItsHashIsNotRemembered`

  The suite had 868 tests before C26.
- **An attempt that measured nothing:** the first run stopped after creating
  the VMs. The harness's `records` listed `verified/`, which doesn't exist
  before C26, and under `set -e` and `pipefail` the failed `find` ended the
  script. Fixed with `|| true`, and the run repeated.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed: 873 tests, C26's 5 included |
| AC2 | Passed: 17/17; full start −3.4 s, lean −0.6 s; records 0700/0600; tamper refused, restore accepted |

## Review (self-review)

- **One variable:** the manager binary. Same state, VMs, CLI and host.
  The two phases ran one after the other, not alternating, because each
  switch restarts the manager.
- **Finding F1: a corrupt runtime file is refused, but the reason is
  generic.**
  - **What happens:** the CLI prints only `failed … WORKER_NOT_STARTED`,
    and the manager's log says "worker not started: runtime operation
    failed".
  - **Why (inferred from the code, not traced at run time):** the bundle
    store's mismatch is `RuntimeBundleError.corrupt`, and
    `ProductionWorkerRuntime.stableReason` maps any error it doesn't know to
    "runtime operation failed".
  - **Impact:** the start is correctly refused (safe), but nothing tells the
    user that a runtime file is damaged, or that reinstalling or updating
    the runtime fixes it.
  - **Not C26's change:** the mapping predates it, and C26 only makes a
    change in place reach the hash again.
  - **Reported on #315.** The fix would name the bundle errors in that
    mapping, and it belongs in its own task.
- **Test code only;** the product is unchanged.

## Completion

Complete. C26 works on macOS: starts reuse the remembered verification
(full −3.4 s, lean −0.6 s), the records are owner-only, a changed file is
hashed again and refused, and the suite passes. F1 is reported.
