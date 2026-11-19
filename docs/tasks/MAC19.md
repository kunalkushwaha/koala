# MAC19: `koala stop` on a VM in transition says what to do (#501)

Status: Complete — Mac and Linux (KVM) evidence below; both platforms passed `17822f5`
Phase: 5 — Distribution and acceptance
Design gate: Passed — 2026-11-19. #501 (found by Linux while checking C62), planned for rc.4 on #414 and taken by the Mac with the user's OK.
Dependencies: none
Requirements: R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Problem

The manager stops only `Running`, `Degraded` and `TerminationUnknown` VMs (`VMLifecycleService.stop`); a `Stopped` or `Failed` one succeeds without effect. `Stopping`, `Starting`, `Creating` and `Deleting` get a 409, and `koala stop` printed it bare:
```
koala: error 409 INVALID_STATE: The resource's state does not permit this request. (request …)
```

## Design

- **When:** `koala stop` gets `409 INVALID_STATE` (text mode only), it reads the VM's state, as C62 does for `koala rm` after a 409.
  - No extra request on the usual path.
  - `--json` keeps the API's error, since the machine form doesn't change.
- **`Stopping`, with `--wait`:** the user asked to wait for a stop, so the CLI waits for the stop under way, polling the VM's state until `--timeout`.
  - `koala: NAME is already stopping; waiting for that stop.`, then `NAME stopped` and exit 0.
  - If the VM is gone (its cleanup policy removes it once stopped): `NAME stopped and was removed (its cleanup policy)`, exit 0.
  - `Failed`, `TerminationUnknown` or another state: two lines with what to run, exit 1.
  - At the timeout: exit 3, as other waits; on Ctrl-C, 130.
- **`Stopping`, without `--wait`:** `koala: NAME is already stopping; nothing was changed.` with `Wait for it: koala stop NAME --wait`. Exit 0, since what was asked is already happening.
- **`Starting` and `Creating`:** `When koala list shows it Running: koala stop NAME --wait`, exit 1.
- **`Deleting`:** `See it go: koala list`, exit 1.
- **A state the CLI doesn't know** (or one the manager would accept, if the state changed in between): the 409 is shown as before.
- The text is in `VMText` (`notStoppable`, `waitingForStop`, `stopUnderWayEnded`), next to C62's `notRemovable`, with names and states escaped.
- `koala start` isn't changed (not in #501).

## Acceptance criteria

- [x] AC1: unit tests check each state's text exactly, the states left to the manager, how a stop under way ends, and escaping.
- [x] AC2: a packaged build on real VMs: `stop` while stopping (with and without `--wait`), while starting, `--json` while stopping, then running and stopped as before.
- [x] AC3: the full `swift test` passes; packaging gate PASS.
- [x] AC4: shared code: draft PR labelled `shared` and `needs-linux-check`; Linux posted PASS on `17822f5`.

## Evidence

Mac, 2026-11-19, `803c8b3` (code as in this PR; only this record and the index row added since):
- **AC1:** `StopTextTests`: 5 of 5.
- **AC3:** `swift test --build-system native --no-parallel`: **1049 tests passed**. `package-release.sh --version 0.1.0-mac19.dev`: RESULT: PASS (6 passed, 0 failed).
- **AC2:** `.artifacts/release/pr-checks/mac19-vm.sh`. It uses the archive in a temporary `--root`, with the maintainer's own manager unloaded and restored (same plist hash, not running). The result was `RESULT 12 passed, 0 failed`:
  ```
  $ koala stop pipbox            # right after a `koala stop pipbox`
  koala: pipbox is already stopping; nothing was changed.
    Wait for it: koala stop pipbox --wait
  $ koala stop pipbox --wait     # right after a `koala stop pipbox`
  koala: pipbox is already stopping; waiting for that stop.
  pipbox stopped
  $ koala stop pipbox            # right after a `koala start pipbox`
  koala: pipbox is starting; nothing was changed.
    When koala list shows it Running: koala stop pipbox --wait
  ```
  - `stop --json` while stopping: exit 1, `koala: error 409 INVALID_STATE: …`, as before.
  - Running then stopped: `succeeded …`, exit 0, as before.
  - `Creating` and `Deleting` are covered by the unit tests only: they're too brief to catch from a script.

Linux, 2026-11-19, PASS on `17822f5` (#512, KVM):
- `scripts/check-linux.sh`: exit 0, 1191 tests passed (`main`'s 1187 plus `StopTextTests`' 4), 9 Go packages ok.
- Package: `0.1.0-mac19.dev` `.deb`, gate 9 of 9.
- KVM: the `.deb` on a clean Ubuntu 24.04 machine, three rounds of each case, `RESULT: PASS (5 passed, 0 failed)`. `stop` while stopping (exit 0, still Stopping), `stop --wait` while stopping (waits, `v stopped`, exit 0), `stop` while starting (exit 1, still Starting); `--json` unchanged (409, exit 1); running and stopped unchanged.

## Review

Self-review:
- **The 409 path re-reads the state, so it can't misreport a state that changed:** a state the manager would accept now shows the original error, not a refusal.
- **The wait loop:** it treats a transport error as "ask again" (a manager restart), and a 404 as removed. It always ends by `--timeout` or Ctrl-C.
- **Exit codes:** 0 when the VM is stopped or stopping as asked, 1 for a refusal or a stop that didn't end `Stopped`, 3 at the timeout. These match the other waits.
- **Text:** every line is under 100 columns for names up to 63 characters (`When koala list shows it Running: koala stop NAME --wait` is 57 + NAME). The name and state are escaped.
- No findings left.
