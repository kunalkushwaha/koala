# MAC02: a macOS harness for C21 and C23 on a full VM

Status: Complete (2026-11-02)
Phase: Mac checks of shared fixes (the Linux session asks; the Mac session runs)
Design gate: Passed 2026-11-02 (self-review; #285 and #290 ask for these checks on a full VM; the user: "okay go ahead")
Dependencies: [C21](C21.md), [C23](C23.md), [MAC01](MAC01.md) (the setup it shares)
Requirements: R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Why

#285 (C21) and #290 (C23) ask the Mac session to check, on a real full
(systemd) VM, what `test-c21-linux.sh` and `test-c23-linux.sh` check on
KVM. This task adds the macOS harness.

## Design

`scripts/test-c21-c23-mac.sh [ROUNDS]` + `validate_c21_c23_mac.py`: MAC01's
setup (a development manager run directly, the user's own manager and
`~/.koala/run` untouched), and a full VM from the F08 catalog image
`fixture-full`:
1. **C23:** ROUNDS (default 3) rounds of files written in the guest's own
   root through `systemd-run` with no sync, then at once `koala stop` and
   `koala start`; each file comes back whole. After the first restart
   `systemd-detect-virt -c` is `none` and `/.dockerenv` is absent.
2. **C21:** a failing unit of the guest's own (`c21-fail.service`): after a
   stop and start the VM is `Running`, the unit `failed`.
3. **C21:** a drop-in makes `koala-network.service` fail: the start fails
   `BOOT_FAILED`, and `koala inspect` says "Koala's guest unit
   koala-network.service failed".
`koala system info --json` is saved before and after the create: it gives
admission's reason when a start is refused.

## Acceptance criteria

- [x] AC1: the harness and validator parse (`bash -n`, Python).
- [x] AC2: a real run on `main` passes every check, and its results are
  posted on #285 and #290.

## Implement

`scripts/test-c21-c23-mac.sh`, `scripts/validate_c21_c23_mac.py` (new).

## Test

macOS 26.4.1, Apple silicon, on AC power, 2026-11-02, `main` `d15a13a`
(with C21 and C23), the `koala-r02v` worktree (the VM inputs):
**RESULT: PASS (11/11)** (`koala-r02v/.artifacts/c21c23mac/evidence/20261102T030303Z-b03be3ef-f76e-4014-918d-c29520d4b289`).
- C23: rounds 1–3, `/etc/c23-rN` = `round-N`, `/var/c23-rN` 4,194,304
  bytes, all `x`; `detect_virt_c=none`, `dockerenv=absent`.
- C21: `c21-fail.service` `failed`, the guest `degraded`, the VM
  `Running`; with `koala-network.service` failing, `BOOT_FAILED` and
  "Koala's guest unit koala-network.service failed (exit-code): …".
- **Found in Test:**
  - The first runs were refused `RESOURCE_ADMISSION_FAILED` at the create.
    The saved `system info` gave the reason: "macOS memory pressure is
    warning" (Docker Desktop's VM and other apps). With pressure normal,
    the run passed. That's why the harness keeps the `system info` calls.
  - Before that, the disk reserve (2% of a 926 GiB volume, about 18.5 GiB)
    left too little room; builds in the worktree were removed.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed |
| AC2 | Passed: 11/11; posted on #285 and #290 |

## Review (self-review)

- The user's install is untouched: a development manager with its own run
  directory; no preview.16 here.
- A full VM needs memory pressure normal and room above the disk reserve;
  the harness doesn't try to make room, it records why a start is refused.

## Completion

Complete. The Mac half of C21 (AC5) and C23 can be repeated with
`scripts/test-c21-c23-mac.sh`.
