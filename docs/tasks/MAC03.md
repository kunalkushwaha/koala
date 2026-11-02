# MAC03: The release tests' TLS server stops without hanging the suite

Status: Complete (2026-11-02)
Phase: Mac checks of shared fixes (a test-harness hang found while running them)
Design gate: Passed 2026-11-02 (self-review; the user, 2026-11-02: "okay go ahead")
Dependencies: none
Requirements: R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Found

Running the full `swift test --no-parallel` on macOS for the Linux session's
Mac checks (#262, #268, #277, #280, #285, #290), the suite stopped and never
finished in **3 of 6 runs** (2026-11-01 and 2026-11-02, `main` `8606aac`,
`e50625d`, `d15a13a`, macOS 26.4.1, Apple silicon). A process sample each
time showed the test waiting in:

```
TLSServer.stop()  PinnedTLSTests.swift:66
  Process.waitUntilExit()
```

from the `defer` of `registryClientHonoursThePin` (once) or
`releaseClientHonoursThePinOnItsFirstStreamedRequest` (twice). The Python
TLS server the helper starts had already exited (no such process was left);
`waitUntilExit` never returned. Nothing else in the process was waiting:
the release and registry clients had finished their requests.

So it is the test helper, not the product. It blocks every Mac check that
starts with the full suite (C05, W08A, W08B and the suite itself).

## Design

- `TLSServer.stop()` no longer calls `waitUntilExit()`. It sends
  `terminate()`, then waits at most 10 seconds, every 10 ms, until either
  `process.isRunning` is false or `waitpid(pid, WNOHANG)` reports the child
  gone (its own pid, or `ECHILD` when Foundation has already reaped it). A
  server that has exited always ends the wait; one that hasn't is left after
  10 seconds (the next test uses its own port and directory).
- Why `waitUntilExit` hangs is not established: it runs the calling
  thread's run loop until Foundation sees the termination, and here it is
  called from a Swift concurrency thread. The change doesn't depend on that.
- Only this helper has the pattern in `Tests/` (`git grep`).

### Not changed

Product code. The tests' requests and expectations.

## Acceptance criteria

- [x] AC1: the two tests pass, alone, 50 times in a loop.
- [x] AC2: full `swift test --no-parallel` runs on macOS finish, several in
  a row (before: 3 of 6 hung).
- [x] AC3: the Linux build of the tests is unaffected (the file is the same
  on Linux, or not built there).

## Planned validation

An isolated worktree at `main` plus the change: the two tests 50 times; then
full suites back to back, each capped at 40 minutes, with the hang's place
sampled if one stops; the Linux container build of the tests.

## Implement

- `Tests/KoalaReleaseTests/PinnedTLSTests.swift`: `TLSServer.stop()` as
  designed (a bounded wait on `isRunning` and `waitpid(WNOHANG)`).

## Test

macOS 26.4.1, Apple silicon, on AC power, 2026-11-02, the `koala-mac03`
worktree (`main` `d15a13a` plus this change). Evidence in
`.artifacts/mac03/`.
- **The two tests, 50 times** (`swift test --filter
  'registryClientHonoursThePin|releaseClientHonoursThePinOnItsFirstStreamedRequest'`,
  each capped at 2 minutes): **50 passed**, none stopped.
- **Three full `swift test --no-parallel` runs, back to back**, each capped
  at 40 minutes: **all three finished**, in 78, 78 and 73 seconds of tests,
  862 tests each. Both TLS tests passed in every run (0.17–0.28 s). Before
  the change, 3 of 6 full runs stopped here.
- Each full run had 2 failures, both `DiskJournalTests.aNewDiskIsJournaledCleanAndExactlyItsCapacity`
  (128 MiB and 1 GiB): C22's check on APFS, which this task doesn't touch;
  reported on #262 with measurements.
- **Linux** (Docker, arm64, the pinned `swift@sha256:c2f3ac2e…` image, an
  export of this tree): `swift build --build-tests` succeeds, so the
  changed file compiles there (`linux.txt`). The release tests were not run
  there: my run as a second user stopped on SwiftPM's build lock in `/tmp`
  (`check-linux.sh` gives that user its own `TMPDIR`); the next
  `check-linux.sh` on `main` runs them.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed: 50 of 50 |
| AC2 | Passed: 3 full runs in a row finished (before: 3 of 6 stopped) |
| AC3 | Passed for the build; the Linux run of these two tests is left to `check-linux.sh` |

## Review (self-review)

- **Test code only;** the clients under test are unchanged.
- **No process is killed by pid:** the wait only reads `isRunning` and
  reaps with `WNOHANG`, so a reused pid can't be hit. A server that
  ignores `terminate()` is left after 10 seconds, its port and directory
  its own; the directory is removed as before.
- **Not established:** why `waitUntilExit()` hung. Three clean runs against
  three hangs in six is good evidence the hang is gone from this helper, not
  proof that `waitUntilExit()` is safe elsewhere; no other test helper uses
  it after `terminate()`.

## Completion

Complete. The full suite no longer stops in the release tests' TLS helper
on macOS.
