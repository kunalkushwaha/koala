# MAC20: the Mac security suites run on rc.4's code (harness drift since October)

Status: Complete — 2026-11-20 (Mac evidence below); merges after rc.4's UNFREEZE
Phase: 5 — Distribution and acceptance
Design gate: Passed — 2026-11-20. The user asked for the Mac security suites on rc.4 today (fuzz tomorrow), after the security-bar discussion ([security bar at v1]: the suites last ran together in October).
Dependencies: none
Requirements: R39 applies to every task. Test-only: no product code changes.

Follow the mandatory [development loop](../development.md).

## Problem

The Mac security suites (S01B2B, S01C2, S01C3, S02B1–S02B4, S03B, B01A2b, B01A3) last ran on 2026-10-06 to 10-16. Run on rc.4's code (`fc3e999`), four harnesses had drifted. None of the drift was in the product:
- **S02B1 and S02B2 (lean):** they packaged a release with the runtime reference read from `.artifacts/release/0.1.0-preview.1/publish.json`. That file is only in the main checkout, and it names preview.1's runtime.
- **B01A2b:** it wrote a version-1 policy into the manager's `broker/policies` folder. Since then, policies are `"version": 2`, are stored by the manager, and are pushed to the broker (`koala policy add`). The broker started with no policies and correctly refused the VM with `GRANT_REQUIRED: unknown_policy`.
- **B01A3:** it expected the built-in `openai` template at v1 (v2 since rc.2), the v1 policy shape (`auth.credential`), and a failure line without its reason.
- **`prepare-f08.sh`:** from a worktree, it deletes and rebuilds the 64 GB F08 root whenever the input stamp differs. The October F08 runtime predates MAC11's 6.18.60 kernel, so it always differs.

## Design

- **S02B1 and S02B2:** the lean profile packages with `KOALA_S02B_RUNTIME_REFERENCE`, which defaults to the shipped Mac runtime (`0.1.0-macos-arm64.1`, the one rc.4's package uses). The lean runs therefore test the runtime users install.
- **B01A2b:**
  - The same test policy is written as a `"version": 2` file: the key is named in `keys`, and the bearer header is added from it.
  - It is added with `koala policy add -f` after `koala credential set`.
  - It is kept in the evidence as before.
- **B01A3:** the expectations follow rc.4: `openai` v2, the v2 policy shape (`keys.api`, and the `add` header from `{key:api}`), and `Failed: GRANT_REQUIRED (reason) at …`.
- **`prepare-f08.sh`:** `KOALA_F08_NO_REBUILD=1` refuses instead of deleting and rebuilding. It's opt-in, so the default is unchanged.

## Acceptance criteria

- [x] AC1: each changed harness passes on rc.4's code on real VMs.
- [x] AC2: every other Mac security suite (S02A3's fuzz excepted, run next) is run on the same code, and its result recorded.
- [x] AC3: no product code changed.

## Evidence

Mac, 2026-11-20, rc.4 (`fc3e999`) plus this branch's harness changes.
- **The F08 test root:** rebuilt once with the pinned 6.18.60 kernel (MAC11's hash), from the worktree.
- **Fast mode:** each suite's trailing `swift test` was skipped. That tree's full `swift test` passed separately (rc.4 part A, 1049 tests).
- **The maintainer's slot:** unloaded and restored for each window (same plist sha256, not running).

| Suite | Result |
|---|---|
| S01B2B port publication | PASS 72/72 |
| S01C2 guest-root network matrix (lean) | PASS 40/40 |
| S02B1 guest-to-host channels | lean PASS 19/19 (shipped runtime); full PASS 19/19 |
| S02B2 storage and credential isolation | lean PASS 12/12; full PASS 12/12 |
| S02B3 full-profile network, publication and helper-admin abuse | PASS 38/38 |
| S02B4 floods, faults and ceilings | PASS 19/19 |
| S03B secret-free broker proof | PASS 63/63 |
| B01A2b broker policy and crash | PASS 29/29 (after the port) |
| B01A3 Hermes through the broker | PASS 69/69 (the fixed validator, on the same run's evidence; 62/69 before) |
| S01C3 host routes, VPN, Wi-Fi, sleep (attended) | **FAIL, both runs:** the guest's access to the target doesn't come back after some route revisions. This is a product regression since October's 44/44; filed as #517. Every other check in the run passed. |

Evidence: `.artifacts/release/0.1.0-rc.4/security/` (the drivers, logs and summaries) and each suite's `.artifacts/<suite>/evidence/` in the rc4 worktree.

**Not run:** S02A3 (the fuzz campaign), which is planned for 2026-11-21.

## Review

Self-review:
- **The harness changes only follow the product's current interfaces.** No check was weakened:
  - B01A3's policy check now also requires `version == 2` and the `add` header.
  - The failure-line pattern still requires `GRANT_REQUIRED` and the time.
- **The default runtime reference is pinned by digest,** the same digest as rc.4's packaging, and it can be overridden.
- **The `prepare-f08.sh` guard is opt-in,** so the default behaviour is unchanged.
- **One finding during the run was my own error, not Koala's:** a Docker Desktop VM process was taken for an orphaned Koala VM (#518, withdrawn).
