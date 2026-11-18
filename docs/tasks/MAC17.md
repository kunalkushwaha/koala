# MAC17: W19B follow-ups — the start-time refusal race, the table check, the hint, a stored suffix grant

Status: Mac and Linux PASS (#510); waiting for the merge
Phase: 5 — Distribution and acceptance
Design gate: Passed — 2026-11-18. #485 (the Linux review of W19B, #465), planned for rc.4 on #414.
Dependencies: none
Requirements: R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Problem

#485 lists four non-blocking findings from the Linux review of W19B:
- **N1:** `runProduction` closes the lifecycle (a `defer`) before `main` prints the `koala-net:` line. The manager reads the helper's stderr file as soon as it sees the lifecycle end, so it can find it empty and report `lifecycle EOF` instead of the refusal.
- **N2:** nothing runs `generate-publicsuffix-swift.py --check` in the platform checks. The Swift test compares only `version` and `numTLD` with `table.go`, so an x/net update that changes the table's layout could slip through.
- **N3:** the CLI's hint always says `(www.example.co.uk, say)`, whatever the refused suffix.
- **N4:** a VM made before W19B F1 with a public-suffix grant no longer parses. `VMDetailView.network`'s `try?` then shows empty aliases and no `policyError`.

## Design

- **N1:** `runProduction`'s deferred close first puts a failure on stderr, then closes the lifecycle. It marks the error `reported`, and `main` (with the test stand-in) skips a reported error, so the line is said once. This covers every failure after the lifecycle descriptor is open, not only the activation's. A `closed` event isn't possible for a refused activation, since the run ID is unknown.
- **N2:**
  - The generator fails `--check` (and `--write`) when `table.go`'s integer constants aren't exactly the ones the Swift reader knows.
  - `check-portable.sh` (the Mac's) and `check-linux.sh` run `--check`.
  - A new Swift test compares every integer constant of `table.go`, bit widths included, with `PublicSuffixTable`, and fails on a new one.
- **N3:** the example is `www.example.<the refused name without *.>`: `www.example.github.io`, `www.example.amazonaws.com`.
- **N4:** `network()` catches the parser's `ConfigurationError` and reports it as `policyError` (`pointer`, `reason`). `koala inspect` already renders `policyError` as `network  refused: POINTER: REASON`. `docs/api.md` says so.
- **Not changed:** the manager's reading of the stderr file, or the event protocol.

## Acceptance criteria

- [x] AC1 (N1): a Go test where the helper exits late, with stderr a plain file, finds the `koala-net:` line already there when the lifecycle ends, said once. It fails without the fix.
- [x] AC2 (N1): with the real koala-net, the manager's provider quotes the refusal of an activation only koala-net refuses, in every one of 20 rounds.
- [x] AC3 (N2): `--check` fails on a new constant in `table.go`; the Swift test fails on a changed bit width; both checks scripts run `--check`.
- [x] AC4 (N3): the hint names a host under the refused suffix, and that host is itself a grant `--domain` takes. Shown with the real binary.
- [x] AC5 (N4): a stored spec with `*.co.uk` reports `policyError` at `/network/allow/0/name`. The test fails without the fix.
- [x] AC6: `check-portable.sh` and the full `swift test` pass.
- [x] AC7: shared code: draft PR labelled `shared` and `needs-linux-check`. Linux PASS on `ae0d8c5`: check-linux 1187 tests, `NetworkHelperRefusalTests` ran unconfined and passed, `-race` clean (#510).

## Evidence

Mac, 2026-11-18, on `origin/main` `1de6ad7`:
- **AC1:** `TestARefusedActivationIsOnStderrBeforeTheLifecycleEnds` (5 rounds, the stand-in helper waits 200 ms before exiting). Before the fix: `round 0: stderr at the lifecycle's end was ""`. After: PASS, and 5 runs under `-race` pass with the other start-failure tests.
  - The test sets close-on-exec on its socketpair ends. macOS's `socketpair` has none, so the child otherwise inherits extra copies, and its lifecycle never ends before the exit.
- **AC2:** `NetworkHelperRefusalTests` (new, runs when `KOALA_NET_HELPER` is set) with koala-net built from this branch: PASS, 20 of 20 quote `refused the activation: … is a public suffix`.
  - With `main`'s koala-net the race didn't show in 160 rounds, idle or with every core busy. It needs the helper to be descheduled between the close and the print, so AC1's deterministic test is the regression check.
- **AC3:** with `const nodesBitsExtra = 2` added to `table.go`: `table.go's constants changed: new ['nodesBitsExtra'], gone []`, exit 1. With `childrenBitsHi = 15`: `everyTableConstantIsKoalaNets` fails, and `--check` reports the Swift file out of date. Restored: both pass.
- **AC4:** the real binary, with a temporary home:
  ```
  koala: --domain *.github.io is a public suffix; grant a host under it (www.example.github.io, say); nothing was changed
  koala: --domain *.amazonaws.com covers a public suffix; grant a host under it (www.example.amazonaws.com, say); nothing was changed
  koala: --domain co.uk is a public suffix; grant a host under it (www.example.co.uk, say); nothing was changed
  ```
  `--domain www.example.github.io` is accepted (`domain www.example.github.io:443/tcp`).
- **AC5:** `inspectReportsAStoredSpecTheParserNowRefuses` passes. With `main`'s `VMDefinitionService.swift` it fails: no `policyError`.
  - Not shown with a real manager: that would need a stored spec edited in a temporary install's database. The renderer's `policyError` line is unchanged code.
- **AC6:** `check-portable.sh`: `Portable checks passed` (gofmt, `go test ./...`, `--check`). `swift test --build-system native`: **1045 tests passed**, with `KOALA_NET_HELPER` set.

## Review

Self-review:
- **N1:** the named return is set on every path, including the shadowed `err`s in inner scopes, since each one is returned. A successful run returns nil and prints nothing. `main`'s other modes (`--vhost-user`, the F09 session) still print once, through `sayFailure`.
- **N2:** the generator and the Swift test parse constants the same way (`name = digits`, inside or outside a `const` block). `version` is a string and is checked on its own.
- **N3:** the name is already validated (ASCII host-name characters), so the hint needs no escaping. The refusal stays one line, as errors are. As before the change, a long name takes it past 100 columns (`*.amazonaws.com`: 125); one-line errors aren't wrapped.
- **N4:** any parser refusal of a stored spec is reported, not only a network one. Such a spec can't start either, so this shows the reason where the empty network hid it.
- No findings left.
