# MAC04: W08C expects audit events kept past the hour (W08D1)

Status: Complete (2026-11-02)
Phase: Mac checks of shared fixes (W08C for #277, found running it)
Design gate: Passed 2026-11-02 (self-review; the user approved the W08C runs in the manager slot, 2026-11-02)
Dependencies: [W08C](W08C.md), [W08D1](W08D1.md)
Requirements: R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Found

W08C (for #277) on `main` `d15a13a`, 2026-11-02, on the launchd slot: the
validator stopped at its first failure, `expired audit events are an
explicit event-gap`. After W08C's real one-hour wait, the event stream
started at `vm.started` (sequence 1), with no `event-gap`.

That is the product as specified since W08D1 (2026-10-28):
`logs.completedRetentionHours` sets only how long log segments are kept;
audit rows are kept `audit.retentionDays` (default 30 days, at least 1).
W08C (2026-10-05) sets `completedRetentionHours: 1` and still expected the
job's audit rows to be pruned after that hour. So the harness is out of
date, not the product.

With those two checks left out (a scratch copy of the validator, a
placeholder canary because the run's was deleted with its directory), the
recorded evidence passed **all 741 other checks**.

## Design

- `validate_w08c.py`, after the hour: the job's audit events are **still
  served**: the stream doesn't start with an `event-gap`, and the job's
  events are there with the same sequences as before the wait. Comment:
  audit retention is `audit.retentionDays` (W08D1), not the logs' hours.
- The log expiry checks after the hour are unchanged (they still apply).
- An event-gap for pruned audit rows is not tested by W08C any more: the
  shortest audit retention is a day. W08D1's own tests cover the
  retention setting.
- The harness is unchanged, except its comment before the wait, which said
  the same out-of-date thing.

## Acceptance criteria

- [x] AC1: on the 2026-11-02 evidence the new validator passes (the canary
  scan with a placeholder, recorded as such).
- [x] AC2: a new real W08C run on `main` with this change passes, with its
  own canary.

## Planned validation

The validator on the recorded evidence; then `scripts/test-w08c.sh` on the
launchd slot (the user's manager unloaded and restored as found, started
again after the restore), including the real one-hour wait.

## Implement

- `scripts/validate_w08c.py`: after the hour, the stream must not start with
  an `event-gap`, and the job's events must come back with the same
  sequences as before the wait. The comment gives the reason (W08D1).
- `scripts/test-w08c.sh`: the comment before the wait only; no command
  changed.

## Test

macOS 26.4.1 (25E253), Apple silicon, on AC power, 2026-11-02. The
`koala-r02v` worktree at `main` `b728041` with this validator. Run on the
launchd slot: the user's manager was unloaded and its plist was backed up
(sha256 `0a25ac749c31…`).

- **AC1, on the recorded evidence:** the new validator passed 743 checks.
  That evidence is from the 2026-11-02 run on `d15a13a`, with a placeholder
  canary because the run's own canary was deleted with its directory.
- **AC2, the real run:** `scripts/test-w08c.sh` exited 0, with
  **`W08C validation passed: 775 checks`**. The run used its own canary.
  - The job finished at 05:27:45Z.
  - The expiry was checked at 06:29:00Z, 61 min 15 s later, after the
    harness's prune.
  - The job's logs returned 410 (expired).
  - The event stream still started at `vm.started` (sequence 1). It had no
    `event-gap`, and the job's events had the same sequences as before the
    wait.
  - The run includes the full `swift test`: 862 tests passed.
  - Evidence: `koala-r02v/.artifacts/w08c/evidence/20261102T052343Z-fa146644-…`.
    The wrapper log is in `.artifacts/mac04/` of the main checkout.
- **An earlier attempt, before this run,** stopped at the start. A Python
  step got an empty API reply before any job ran, during the afternoon's
  memory pressure. The cause wasn't established beyond that. The retry
  waited for normal memory pressure and passed. The validator change
  doesn't touch that step.
- **The slot after the run:** the plist was restored with the same sha256
  and bootstrapped, then the manager was started. `launchctl` showed it
  running preview.16, and `koala list` showed `fs-trial` (Stopped), as
  before.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed: 743 checks on the 2026-11-02 evidence (placeholder canary, as recorded) |
| AC2 | Passed: a real W08C run on `main` `b728041` with this change, 775 checks, own canary, the real hour |

## Review (self-review)

- **The new check is not vacuous:**
  - `job_sequences` must not be empty (the existing check before it).
  - Pruned audit rows would fail it either way: a leading `event-gap`, or
    missing sequences.
- **What W08C doesn't cover any more:** an explicit `event-gap` for pruned
  audit rows, because the shortest audit retention is a day.
  - W08D1's tests cover the retention setting.
  - The event-gap encoding is unchanged and isn't covered by this harness.
- **Log expiry is still checked as before:** the 410 after the hour, and
  the prune.
- **Test code and a comment only;** the product is unchanged.

## Completion

Complete. W08C passes on macOS on `main` with the audit retention W08D1
specifies.
