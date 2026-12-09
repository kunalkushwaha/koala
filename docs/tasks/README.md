# Implementation backlog

Created 2026-10-02 from the approved [requirements](../requirements.md), [design](../design.md) and decision records. There are **38 parent tasks** across five phases, and phase 6 (Linux hosts, L01–L10) since ADR 0006. **F01 through F11, C01 through C10, W01/W01A–W01C, W02/W02A–W02C, W03 (all children through W03C2C3F), W04 (W04A1, W04A2A, W04A2B1, W04A2B2, W04B1, W04B2A, W04B2B), W05 (W05A1–W05A2, W05B1–W05B2), W06 (W06A, W06B1–W06B2, W06C1–W06C2), W07 (W07A, W07B1–W07B3B, W07C), W08 (W08A1–W08A3, W08B1–W08B2, W08C), S01A (S01A1–S01A2), S01B (S01B1, S01B2A, S01B2B), S01C (S01C1–S01C3), W09 (W09A1, W09A2A, W09A2B, W09A3, W09B1–W09B5), W04C, W01D, W06D, C02A, C09E, C11, D01–D04, R01A–R01C, C04B, R02A, R02B, W01F, R02D, R02C, R02F, D05, S02A1, S02A2, R02G, R02H, R02I, C13, C13A, S02A (S02A1–S02A3), C06A, S02A2B3, C13B, S02B (S02B1–S02B4), R02J and the S01/S02 parents are Complete**; phases 1 and 2 are closed. Gaps found along the way: [C09D](C09D.md); [C12](C12.md) (daemon settings); [C09E](C09E.md) is Complete; [C02A](C02A.md) (server stop deadlock, found in W09A2A) is Complete; [W01D](W01D.md) (full-profile executions in systemd's namespaces, found in W09B3) is Complete; [W06D](W06D.md) (login-keychain secret and registry stores, found in W09B4) is Complete; [W01E](W01E.md) (terminal device names in full-profile PTYs, found in W01D) is open.

Next (user decision 2026-10-06, "Path A"): the preview **`0.1.0-preview.1` was published on 2026-10-07** ([R02C](R02C.md)), **`0.1.0-preview.2`** (the S02A2 decoder fixes) and **`0.1.0-preview.3`** (help, aliases, input hardening) on 2026-10-08 ([R02G](R02G.md), [R02H](R02H.md)); **`0.1.0-preview.4`** (helper App Sandbox, hostile-VM testing) on 2026-10-09 ([R02J](R02J.md)); lean runtime only, `brew install kunalkushwaha/koala/koala`. C04B, R02A, R02B and R01A–R01C are Complete. [W01F](W01F.md) (lean VMs ignored the image) and [R02D](R02D.md) (the keychain purge) were found by R02C's checks and fixed before publishing. [R02E](R02E.md), the clean-account test on another Mac, is open (postponed by the user). **[R02K](R02K.md)** (Complete 2026-10-13) fixes [homebrew-koala#3](https://github.com/kunalkushwaha/homebrew-koala/issues/3): on a fresh Mac, preview.4's `koala system install` and manager crash on a missing resource bundle. **`0.1.0-preview.5`** (that fix only, on branch `release/0.1.0-preview.5`) was published on 2026-10-13 ([R02L](R02L.md)); the user will test it on a fresh Mac (R02E). Follow-up from R02L: an uninstall of a non-default root (`--root … --purge`) deletes the shared runtime root `~/.koala/run`. S02 is Complete; S03 is Complete (2026-10-09: [S03A](S03A.md) reference host broker, [S03B](S03B.md) secret-free agent on real VMs); then S04, R03 and R04 for v0.1; W09 is Complete (2026-10-06); W01E is the only open phase-3 task. Documentation D01–D04 is Complete (diagrams, [user guide](../user-guide/README.md), [developer guide](../developer-guide.md)). Watch items:
- the client stream test hang (W09A3, recurred in W09B4), and two more WebSocket/control timing tests that failed on 2026-10-06 while the unattended Mac was in clamshell and maintenance sleep (R01A). Long runs now use `caffeinate -is` with the lid open; root cause of the original hang open;
- `koala-net` runs in the App Sandbox since [C06A](C06A.md); the base profile still lets it reach `~/Library/Keychains` (measured), and a stricter Seatbelt option is [C06B](C06B.md), pending the user's decision;
- R03's verify-once decision is not implemented yet; the startup diagram shows today's re-verification (D01);
- whether a VM can use an image pulled with a registry login is untested: `create` and `run` take no login (D02);
- a failed `create` (`failCreate`, `recover`) and API pulls (`POST /v1/images/pull`) may leave `operation` artifact references, so `image prune` may not reclaim those images; inferred from the code (W01F);
- after an upgrade, the new ad-hoc signed `koala-manager` may be refused, or prompt, when it reads the keychain items the old one created; inferred, not verified; check before a second release (R02D);
- lean `--user` takes numeric IDs only; user names from the image's `/etc/passwd` are not resolved (W01F).

Every task follows
**design → implement → test → verify → review**.

## How to use this backlog

- Each task file is the authoritative status/evidence record. The tables below provide navigation and dependencies, not a second editable status database.
- Dependencies must be Complete before implementation begins. Designs may be refined earlier, but must be reconciled with prerequisite findings.
- Phases group outcomes; task dependencies determine execution order. In particular, S01 networking completes before W09's CLI journey tests. F11 is a hard prerequisite for all production-core work.
- A task starts at Design with a planning brief. That is not a passed design gate. Record concrete interfaces, fixtures and commands before coding.
- A failed gate returns work to the affected stage. Missing required hardware, credentials, evidence or product decisions blocks the task.
- Review may be an explicitly labelled self-review unless a separate reviewer is assigned. The loop does not add routine user-approval steps.
- Split oversized tasks before coding, retain their acceptance criteria and update dependent links. Do not hide required work in follow-ups.
- No delivery dates or numeric performance targets are invented here; F11 establishes the agreed measured budgets.
- Prototype code may be promoted after review, but production tasks must still meet their own contracts and evidence gates.

## Phase gates and scope

| Gate | Completion evidence |
| --- | --- |
| Phase 1 / F11 | Actual launchd, balloon, sparse-storage, network, guest-profile and sandbox results; frozen contracts and agreed performance budgets. Core implementation cannot start before this passes. |
| Phase 2 / C09 plus C10 | Durable persistent lifecycle, authenticated recovery, resource admission and compatible runtime updates using production workers. This is a development milestone, not a v0.1 security/release claim. |
| Phase 3 / W09 | End-to-end CLI developer workflows, bounded streams, automatic failed-job cleanup, files/shares/secrets and retained results. |
| Phase 4 / S02–S04 | Integrated malicious-guest tests, secret-free broker example, and crash/pressure/endurance evidence. Domain security checks also occur in earlier tasks. |
| Phase 5 / R04 | Signed artifacts, clean installation/upgrade, measured target compliance, full requirement/evidence coverage and completed task reviews. |

Direct guest GPU access, built-in broker/provider plugins, SDK releases, snapshots/clones, live user-policy updates, peer-VM grants, native image building, auto-restart and x86 support remain outside v0.1. F10 preserves appropriate future identities/compatibility boundaries without implementing those features. Docker builds inside the full Linux guest remain included.

Host-service grants and route/VPN reclassification remain required. Both lean and full systemd/Docker profiles ship; Go is approved, while dedicated/shared networking is decided by F07.

## External decisions and resources

| Item | Owning task | Required by |
| --- | --- | --- |
| Apple-silicon Mac on macOS 26+, toolchains and suitable isolated test resources | F01 | Hardware experiments from F02 onward |
| Pinned curated Linux/kernel/Docker versions and measured profile defaults | F08 | F10/F11 contracts and production work |
| Numeric performance budgets, hardware/workload baseline and any feasibility-driven scope revision | F11 | Core implementation and release acceptance |
| Distribution channel/license, signing/notarization access and clean install test account | R02 | Distribution qualification; missing access remains Blocked |
| Final publishing authorization | Outside this backlog's implementation scope | Publishing a reviewed release candidate |

## 1 — Feasibility and contracts

| Task | Outcome | Depends on |
| --- | --- | --- |
| [F01](F01.md) | Reproducible build and experiment harness | None |
| [F02](F02.md) | Lean Linux boot and guest-control proof | [F01](F01.md) |
| [F03](F03.md) | launchd ownership, logout and QoS proof | [F02](F02.md) |
| [F04](F04.md) | Balloon reclamation and memory accounting proof | [F02](F02.md) |
| [F05](F05.md) | Sparse ext4 templates and APFS density proof | [F02](F02.md) |
| [F06](F06.md) | Host-enforced network boundary proof | [F02](F02.md) |
| [F07](F07.md) | Network-helper placement benchmark | [F04](F04.md), [F06](F06.md) |
| [F08](F08.md) | Full systemd and Docker guest proof | [F02](F02.md), [F05](F05.md), [F06](F06.md) |
| [F09](F09.md) | Signed helper sandbox feasibility | [F03](F03.md), [F06](F06.md), [F08](F08.md) |
| [F10](F10.md) | Freeze versioned API and internal contracts | [F02](F02.md), [F06](F06.md), [F08](F08.md), [F09](F09.md) |
| [F10A](F10A.md) | Issue #139 (found by L08D3): `openapi.json` lacked the broker endpoints that `docs/api.md` lists (B01A2b, B01A2c, B01B1), and the contract manifest was stale since C14, so F10 and B01A2A failed; the six broker paths and their schemas are in the contract (Complete 2026-10-23) | [F10](F10.md), [B01A2](B01A2.md), [B01B1](B01B1.md) |
| [F11](F11.md) | Phase-1 gate and performance budget decision | [F03](F03.md), [F04](F04.md), [F05](F05.md), [F07](F07.md), [F08](F08.md), [F09](F09.md), [F10](F10.md) |

## 2 — Persistent core

| Task | Outcome | Depends on |
| --- | --- | --- |
| [C01](C01.md) | Durable state store and migrations | [F11](F11.md) |
| [C02](C02.md) | Private local API and durable operations | [C01](C01.md) |
| [C02A](C02A.md) | Local API server stop under a saturated default-QoS pool (gap found in W09A2A) | [C02](C02.md) |
| [C03](C03.md) | OCI fetch and private-registry credentials | [C02](C02.md) |
| [C04](C04.md) | OCI extraction and immutable image cache | [C03](C03.md) |
| [C05](C05.md) | Managed disks, volume leases and cleanup primitives | [C01](C01.md), [C04](C04.md) |
| [C06](C06.md) | Production network session provider | [C02](C02.md), [F07](F07.md) |
| [C07](C07.md) | Production VZ worker and serial diagnostics | [C02](C02.md), [C05](C05.md), [C06](C06.md) |
| [C08](C08.md) | Admission reservations and resource telemetry | [C05](C05.md), [C07](C07.md) |
| [C09](C09.md) | Manager lifecycle and crash reconciliation | [C02](C02.md), [C07](C07.md), [C08](C08.md) |
| [C09A](C09A.md) | Atomic lifecycle state transitions | [C02](C02.md), [C07](C07.md), [C08](C08.md) |
| [C09B](C09B.md) | Manager and worker-process composition | [C09A](C09A.md), [C07](C07.md), [C08](C08.md) |
| [C09C](C09C.md) | Production launchd worker ownership and recovery | [C09B](C09B.md), [C07](C07.md), [F03](F03.md) |
| [C09D](C09D.md) | Per-run runtime scratch cleanup (gap found in W05A2) | [C09B](C09B.md), [W03B](W03B.md), [C10C](C10C.md) |
| [C09E](C09E.md) | Restart of a persistent VM after confirmed failure (gap found in W05B2) | [C09B](C09B.md), [C09C](C09C.md) |
| [C09F](C09F.md) | Network-session re-adoption and worker reaping after a manager crash (gap found in S02B4) | [C09C](C09C.md), [C09E](C09E.md) |
| [C10](C10.md) | Stopped-VM runtime updates and rollback | [C09](C09.md) |
| [C10A](C10A.md) | Signed runtime bundle verification and compatibility | [C04](C04.md), [F10](F10.md) |
| [C10B](C10B.md) | Runtime selection and rollback transaction | [C10A](C10A.md), [C09](C09.md), [C04](C04.md), [F10](F10.md) |
| [C10C](C10C.md) | Production runtime resolver and real update/rollback boot | [C10B](C10B.md), [C07](C07.md), [C09](C09.md) |
| [C11](C11.md) | Production manager executable composition (gap) | [C09B](C09B.md), [W07B3A](W07B3A.md), [W04B](W04B.md), [W06B](W06B.md) |
| [C04B](C04B.md) | Anonymous pulls from public registries (gap found in R01C; Complete) | [C04](C04.md), [W09A3](W09A3.md) |
| [C12](C12.md) | Load the documented daemon settings into koala-manager | [C11](C11.md), [W07A](W07A.md) |
| [C13](C13.md) | Readable `koala` help (Docker/kubectl style) | [W07B3A](W07B3A.md), [R02A](R02A.md) |
| [C02B](C02B.md) | Intermittent hang in a transfer stream test: the product's lost first WebSocket frame, fixed by L08B; confirmed on macOS (#250; Complete 2026-10-31) | [C02A](C02A.md), [W09A2B](W09A2B.md) |
| [C06A](C06A.md) | Run `koala-net` in the App Sandbox (gap; blocks S02B AC4) | [C06](C06.md), [F09](F09.md), [R02A](R02A.md) |
| [C06B](C06B.md) | A deny-default Seatbelt profile for `koala-net` (option) | [C06A](C06A.md), [W05A2](W05A2.md) |
| [S02A2B3](S02A2B3.md) | Pinned TLS on streamed requests (regression) | [S02A2B1](S02A2B1.md) |
| [C13A](C13A.md) | Docker-style command aliases (`ps`, `ls`, `images`) | [C13](C13.md) |
| [C13B](C13B.md) | A koala mascot in the help overview and README | [C13](C13.md), [C13A](C13A.md) |

## 3 — Developer workflows

| Task | Outcome | Depends on |
| --- | --- | --- |
| [W01](W01.md) | Guest executions and durable results | [C09](C09.md) |
| [W01A](W01A.md) | Durable execution ledger and worker engine | [C09](C09.md), [C01](C01.md), [F10](F10.md) |
| [W01B](W01B.md) | Process resolution, execution API and mode lifecycle | [W01A](W01A.md), [C04](C04.md), [C09](C09.md) |
| [W01C](W01C.md) | Real lean/full guest execution and recovery proof | [W01B](W01B.md), [C07](C07.md), [F02](F02.md), [F08](F08.md) |
| [W01D](W01D.md) | Full-profile executions in systemd's namespaces (found in W09B3) | [W01C](W01C.md), [W03C2C2B2A](W03C2C2B2A.md) |
| [W01E](W01E.md) | Terminal device names in full-profile PTY executions (found in W01D) | [W01D](W01D.md) |
| [W01F](W01F.md) | Lean environment and service VMs boot the image (gap found in R02C) | [W01](W01.md), [W07](W07.md), [W09](W09.md) |
| [W02](W02.md) | Interactive attach and stream backpressure | [W01](W01.md) |
| [W02A](W02A.md) | Bounded execution stream hub and worker data channel | [W01](W01.md) |
| [W02B](W02B.md) | Private Unix WebSocket attach transport | [W02A](W02A.md), [C02](C02.md) |
| [W02C](W02C.md) | Real guest pipes and PTY attach proof | [W02B](W02B.md), [W01C](W01C.md), [C07](C07.md) |
| [W03](W03.md) | Disposable jobs, deadlines and automatic cleanup | [W01](W01.md), [C08](C08.md) |
| [W03A](W03A.md) | Durable deadlines and execution cancellation | [W01](W01.md), [C09](C09.md) |
| [W03B](W03B.md) | Restart-safe disposable cleanup coordinator | [W03A](W03A.md), [C05](C05.md), [C09](C09.md) |
| [W03C](W03C.md) | Disposable job API and real failure matrix | [W03B](W03B.md), [W01C](W01C.md), [C08](C08.md) |
| [W03C1](W03C1.md) | Durable disposable-job API and orchestration ledger | [W03B](W03B.md), [W01C](W01C.md), [C08](C08.md) |
| [W03C2](W03C2.md) | Production job composition and real failure matrix | [W03C1](W03C1.md), [W01C](W01C.md), [C10C](C10C.md) |
| [W03C2A](W03C2A.md) | Durable job identity handoff to primary execution | [W03C1](W03C1.md), [W01C](W01C.md) |
| [W03C2B](W03C2B.md) | Production job backend composition | [W03C2A](W03C2A.md), [W03B](W03B.md), [C10C](C10C.md) |
| [W03C2C](W03C2C.md) | Real production job adapters and failure matrix | [W03C2B](W03C2B.md), [W01C](W01C.md), [C10C](C10C.md) |
| [W03C2C1](W03C2C1.md) | Lean OCI workload-root launch binding | [W03C2B](W03C2B.md), [C10C](C10C.md), [W01C](W01C.md) |
| [W03C2C2](W03C2C2.md) | Full catalog materialization and core real outcomes | [W03C2C1](W03C2C1.md), [W03C2B](W03C2B.md), [C10C](C10C.md), [W01C](W01C.md) |
| [W03C2C2A](W03C2C2A.md) | Signed catalog and private-root materialization | [W03C2C1](W03C2C1.md), [W03C2B](W03C2B.md), [C10C](C10C.md) |
| [W03C2C2B](W03C2C2B.md) | Volume binding and signed real outcome matrix | [W03C2C2A](W03C2C2A.md), [W03C2C1](W03C2C1.md), [W03C2B](W03C2B.md), [C10C](C10C.md), [W01C](W01C.md) |
| [W03C2C2B1](W03C2C2B1.md) | Named-volume production launch binding | [W03C2C2A](W03C2C2A.md), [W03C2C1](W03C2C1.md), [W03C2B](W03C2B.md), [C10C](C10C.md) |
| [W03C2C2B2](W03C2C2B2.md) | Signed real job and volume outcome matrix | [W03C2C2B1](W03C2C2B1.md), [W03C2C2A](W03C2C2A.md), [W03C2C1](W03C2C1.md), [W03C2B](W03C2B.md), [C10C](C10C.md), [W01C](W01C.md) |
| [W03C2C2B2A](W03C2C2B2A.md) | Signed real success and volume semantics | [W03C2C2B1](W03C2C2B1.md), [W03C2C2A](W03C2C2A.md), [W03C2C1](W03C2C1.md), [W03C2B](W03C2B.md), [C10C](C10C.md), [W01C](W01C.md) |
| [W03C2C2B2B](W03C2C2B2B.md) | Signed terminal-outcome matrix | [W03C2C2B2A](W03C2C2B2A.md), [W03C2C2B1](W03C2C2B1.md), [W03C2C2A](W03C2C2A.md), [W03C2C1](W03C2C1.md), [W03C2B](W03C2B.md), [W01C](W01C.md) |
| [W03C2C3](W03C2C3.md) | Disruptive recovery and retention matrix | [W03C2C2](W03C2C2.md), [W03B](W03B.md), [C09C](C09C.md), [C08](C08.md), [W01C](W01C.md) |
| [W03C2C3A](W03C2C3A.md) | Signed worker disruption and confirmed-loss recovery | [W03C2C2](W03C2C2.md), [W03B](W03B.md), [C09C](C09C.md), [W01C](W01C.md) |
| [W03C2C3B](W03C2C3B.md) | Signed launchd manager replacement matrix | [W03C2C3A](W03C2C3A.md), [C09C](C09C.md), [W03C2C2B2A](W03C2C2B2A.md) |
| [W03C2C3C](W03C2C3C.md) | Signed APFS pressure and cleanup ENOSPC recovery | [W03C2C3B](W03C2C3B.md), [C08](C08.md), [C09B](C09B.md), [W03B](W03B.md), [F05](F05.md) |
| [W03C2C3D](W03C2C3D.md) | Actual host sleep/wake deadline enforcement | [W03C2C3C](W03C2C3C.md), [W03A](W03A.md), [W03B](W03B.md), [C09B](C09B.md), [W01C](W01C.md) |
| [W03C2C3E](W03C2C3E.md) | Disposable-job share retention | [W05B](W05B.md), [W03C2C3D](W03C2C3D.md), [W03B](W03B.md) |
| [W03C2C3F](W03C2C3F.md) | Real hung-control deadline escalation | [W03C2C3A](W03C2C3A.md), [W03C2C3D](W03C2C3D.md), [W03A](W03A.md) |
| [W04](W04.md) | Bounded guest file transfers | [W02](W02.md) |
| [W04A](W04A.md) | Durable bounded file-transfer protocol | [W02](W02.md), [W01](W01.md) |
| [W04A1](W04A1.md) | Transfer contract, ledger, codec and manager service | [W02](W02.md), [W01](W01.md) |
| [W04A2](W04A2.md) | Guest transfer agent and worker channel | [W04A1](W04A1.md), [W02C](W02C.md) |
| [W04A2A](W04A2A.md) | Guest transfer agent | [W04A1](W04A1.md) |
| [W04A2B](W04A2B.md) | Worker transfer channel and wiring | [W04A2A](W04A2A.md), [W02C](W02C.md) |
| [W04A2B1](W04A2B1.md) | Worker transfer relay and manager channel | [W04A2A](W04A2A.md), [W02C](W02C.md) |
| [W04A2B2](W04A2B2.md) | Client transfer stream, route and startup wiring | [W04A2B1](W04A2B1.md) |
| [W04B](W04B.md) | Safe host file materialization and real copy proof | [W04A](W04A.md), [W02C](W02C.md) |
| [W04B1](W04B1.md) | Safe host materialization library | [W04A](W04A.md) |
| [W04B2](W04B2.md) | Real lean and full copy proof | [W04B1](W04B1.md), [W02C](W02C.md) |
| [W04B2A](W04B2A.md) | Commit settlement across agent and manager failures | [W04B1](W04B1.md) |
| [W04B2B](W04B2B.md) | Real lean and full copy proof through the client API | [W04B2A](W04B2A.md), [W02C](W02C.md) |
| [W05](W05.md) | Explicit VirtioFS directory grants | [C09](C09.md), [W01](W01.md) |
| [W05A](W05A.md) | Share grant authorization and boot revalidation | [C09](C09.md), [W01](W01.md), [F09](F09.md) |
| [W05A1](W05A1.md) | Durable share grants and boot revalidation | [C09](C09.md), [W01](W01.md), [F09](F09.md) |
| [W05A2](W05A2.md) | Production per-run worker Seatbelt sandbox | [W05A1](W05A1.md), [F09](F09.md), [C07](C07.md), [C09C](C09C.md) |
| [W05B](W05B.md) | Production VirtioFS shares and hostile-link proof | [W05A1](W05A1.md), [W05A2](W05A2.md), [C07](C07.md) |
| [W05B1](W05B1.md) | Production VirtioFS shares and guest attack matrix | [W05A1](W05A1.md), [W05A2](W05A2.md), [C07](C07.md) |
| [W05B2](W05B2.md) | Share lifecycle authority, host no-follow tools and allocation | [W05B1](W05B1.md), [C09C](C09C.md) |
| [W06](W06.md) | Explicit guest secrets and host credential isolation | [C03](C03.md), [W01](W01.md) |
| [W06A](W06A.md) | Named-secret Keychain store and metadata API | [C03](C03.md), [C02](C02.md) |
| [W06B](W06B.md) | Memory-only secret resolution and guest delivery | [W06A](W06A.md), [C09](C09.md), [W01](W01.md) |
| [W06B1](W06B1.md) | Secret resolution and private manager-to-worker delivery | [W06A](W06A.md), [C09](C09.md), [W01](W01.md) |
| [W06B2](W06B2.md) | Guest secret delivery on real lean and full guests | [W06B1](W06B1.md) |
| [W06C](W06C.md) | Real secret isolation and zero-secret guest proof | [W06B](W06B.md), [W01C](W01C.md), [F09](F09.md) |
| [W06C1](W06C1.md) | Real Keychain secret isolation proof | [W06B](W06B.md), [W01C](W01C.md) |
| [W06C2](W06C2.md) | Secret-free broker path proof | [W06C1](W06C1.md), [S01C](S01C.md), [F09](F09.md) |
| [W06D](W06D.md) | Secret and registry stores in the login keychain (gap found in W09B4) | [W06A](W06A.md), [W09A3](W09A3.md), [R02](R02.md) |
| [W07](W07.md) | Configuration parsing and basic CLI | [C09](C09.md), [C10](C10.md), [F10](F10.md), [W02B](W02B.md) |
| [W07A](W07A.md) | Strict configuration parsing and normalization | [F10](F10.md), [C01](C01.md) |
| [W07B](W07B.md) | Unix API client and basic lifecycle CLI | [W07A](W07A.md), [W02B](W02B.md), [C09](C09.md), [C10](C10.md) |
| [W07B1](W07B1.md) | VM definition API (create, list, inspect, spec, remove) | [W07A](W07A.md), [C09](C09.md), [C10](C10.md), [C09E](C09E.md) |
| [W07B2](W07B2.md) | VM lifecycle API (start, stop) | [W07B1](W07B1.md) |
| [W07B3](W07B3.md) | Unix API client and basic lifecycle CLI | [W07B1](W07B1.md), [W07B2](W07B2.md), [W02B](W02B.md) |
| [W07B3A](W07B3A.md) | KoalaClient and the VM lifecycle CLI | [W07B1](W07B1.md), [W07B2](W07B2.md), [W02B](W02B.md) |
| [W07B3B](W07B3B.md) | CLI system control, configuration, images and runtime | [W07B3A](W07B3A.md) |
| [W07C](W07C.md) | Production configuration and lifecycle CLI proof | [W07B](W07B.md), [C10C](C10C.md), [W01C](W01C.md) |
| [W08](W08.md) | Logs, audit events and bounded retention | [W01](W01.md), [C02](C02.md) |
| [W08A](W08A.md) | Durable bounded log, event and audit store | [W01](W01.md), [C02](C02.md), [C09](C09.md) |
| [W08A1](W08A1.md) | Log spool, audit rows and retention store | [W01](W01.md), [C02](C02.md), [C09](C09.md) |
| [W08A2](W08A2.md) | Log producers with durable source cursors, and the audit projector | [W08A1](W08A1.md), [W02B](W02B.md), [C09](C09.md) |
| [W08A3](W08A3.md) | Spool, producers and audit in koala-manager on real guests | [W08A2](W08A2.md), [C11](C11.md) |
| [W08B](W08B.md) | Resumable log and event streaming API | [W08A](W08A.md), [W02B](W02B.md), [C02](C02.md) |
| [W08B1](W08B1.md) | Streaming transport and the resumable logs API | [W08A](W08A.md), [W02B](W02B.md), [C02](C02.md) |
| [W08B2](W08B2.md) | Server-sent audit events | [W08B1](W08B1.md) |
| [W08C](W08C.md) | Real noisy-workload retention and recovery proof | [W08B](W08B.md), [W01C](W01C.md), [W03C](W03C.md), [C09C](C09C.md) |
| [W08D](W08D.md) | An audit trail that can answer a security review (the user, 2026-10-27; proposal 2a, `execution.started`, left out by the user) | [W08](W08.md), [S01B2A](S01B2A.md), [W09B2](W09B2.md) |
| [W08D1](W08D1.md) | Audit events kept 30 days by default (`audit.retentionDays`, 1–365), apart from log retention, shown by `koala system info` | [W08A3](W08A3.md) |
| [W08D2](W08D2.md) | `spec.updated` events with the grants' digest; `vm.created` carries the first | [W08A3](W08A3.md), [W09B2](W09B2.md) |
| [W08D3](W08D3.md) | `flow.denied` events from the network helper's denials, counted per run, reason and minute | [S01B2A](S01B2A.md), [W08A3](W08A3.md) |
| [W08D4](W08D4.md) | Every audit event copied to the unified log (`dev.koala`), and to syslog (the journal) on Linux | [W08B2](W08B2.md) |
| [W17](W17.md) | `koala stats` shows what a VM uses, not only what was reserved (the user, 2026-10-28: all of the proposal except the VM's own CPU and RAM on macOS). Complete on macOS; Linux host run [#226](https://github.com/kunalkushwaha/koala/issues/226) | [W09A2A](W09A2A.md), [W12](W12.md), [S01B2A](S01B2A.md) |
| [W17A](W17A.md) | Host figures (Koala's worker and koala-net, disk files, flow counts), `koala stats` as a table of running VMs, `--follow`, `GET /v1/stats` | [W09A2A](W09A2A.md), [W12](W12.md) |
| [W17B](W17B.md) | Guest-reported memory, CPU time and processes (vminitd's cgroup figures), marked untrusted, through a worker `statistics` operation | [W17A](W17A.md) |
| [W17C](W17C.md) | Network bytes and packets counted at koala-net's virtual NIC (a `counters` event) | [W17A](W17A.md), [W08D3](W08D3.md) |
| [W18](W18.md) | `koala system info` explains capacity for new VMs (memory and disk free, reserves, what running VMs hold, the refusal reason and its fix), the audit copy (lines waiting; drops on Linux) and versions; a start refused by the store's capacity check is `RESOURCE_ADMISSION_FAILED` with figures (the user, 2026-10-28). Complete on macOS; Linux drop count on KVM: #221 | [W08D4](W08D4.md), [W10C](W10C.md) |
| [W19](W19.md) | Domain grants (#460): reach named hosts with the internet off; the TLS server name or HTTP Host is checked too (the user, 2026-11-11). Planning brief: W19A, then W19B | [S01](S01.md) |
| [W19A](W19A.md) | koala-net enforces domain grants: the activation's `domains`, DNS for granted names only (public answers held 10 minutes), and a connection relayed only when its TLS server name or HTTP Host is granted and resolved to its address; a fuzz target. No manager sends domains yet. Complete on the Mac (2026-11-11); Linux check pending | [W19](W19.md), [S01](S01.md) |
| [W19B](W19B.md) | Domain grants in VM definitions (`{"kind": "domain"}`, the internet off only) and `koala create --no-internet --domain NAME[:PORTS]`: the parser, compiler and provider check them, the activation carries them, the plan and inspect show them, the ledger classifies their refusals; real VMs: HTTPS through a grant, every bypass refused, a 20-minute soak. Complete on the Mac (2026-11-12); Linux check pending | [W19A](W19A.md) |
| [W09](W09.md) | CLI developer workflows end to end | [W02](W02.md), [W03](W03.md), [W04](W04.md), [W05](W05.md), [W06](W06.md), [W07](W07.md), [W08](W08.md), [S01](S01.md) |
| [W09A](W09A.md) | Complete developer CLI command composition | [W02](W02.md), [W03](W03.md), [W04](W04.md), [W05](W05.md), [W06](W06.md), [W07](W07.md), [W08](W08.md), [S01](S01.md) |
| [W09A1](W09A1.md) | run, exec and attach | [W02B](W02B.md), [W07C](W07C.md), [W08B1](W08B1.md) |
| [W09A2](W09A2.md) | cp, volume, console, stats and creation flags | [W09A1](W09A1.md) |
| [W09A2A](W09A2A.md) | volume, console, stats and creation flags | [W09A1](W09A1.md) |
| [W09A2B](W09A2B.md) | cp over the transfer WebSocket | [W09A2A](W09A2A.md) |
| [W04C](W04C.md) | Single-file transfer roots (gap found in W09A2B) | [W04B2B](W04B2B.md), [W09A2B](W09A2B.md) |
| [W09A3](W09A3.md) | registry login/logout and secret set/inspect/rm | [W09A1](W09A1.md) |
| [W09B](W09B.md) | Production developer workflows end to end | [W09A](W09A.md), [W02C](W02C.md), [W03C](W03C.md), [W04B](W04B.md), [W05B](W05B.md), [W06C](W06C.md), [W07C](W07C.md), [W08C](W08C.md), [S01C](S01C.md) |
| [W09B1](W09B1.md) | Disposable CI journey on a lean guest | [W09A](W09A.md), [W03C](W03C.md), [W04B](W04B.md) |
| [W09B2](W09B2.md) | Persistent lean localhost service journey | [W09B1](W09B1.md), [W07C](W07C.md), [W05B](W05B.md) |
| [W09B3](W09B3.md) | Full systemd/Docker environment journey | [W09B2](W09B2.md), [W07C](W07C.md), [W08C](W08C.md), [W01D](W01D.md) |
| [W09B4](W09B4.md) | Agent workload and credentials on the real manager | [W09B2](W09B2.md), [W06C](W06C.md), [W09A3](W09A3.md), [S01B](S01B.md), [W06D](W06D.md) |
| [W09B5](W09B5.md) | Host sleep/wake and privileged route changes during the journeys | [W09B1](W09B1.md)–[W09B3](W09B3.md), [S01C3](S01C3.md) |

### Documentation

| Task | Outcome | Dependencies |
| --- | --- | --- |
| [D01](D01.md) | Design diagrams that match v0.1 as built | [W01D](W01D.md), [W06D](W06D.md), [W09B3](W09B3.md), [F07](F07.md) |
| [D02](D02.md) | User guide for the `koala` CLI | [W09](W09.md) |
| [D03](D03.md) | Developer (contributor) guide | — |
| [D04](D04.md) | Bring the existing documents in line with the code | [D01](D01.md)–[D03](D03.md) |
| [D05](D05.md) | Diagrams in the user guide (SVG) | [D02](D02.md), [R02F](R02F.md) |
| [D06](D06.md) | User-guide example: the Hermes agent in a lean VM | [D02](D02.md), [R02F](R02F.md), [R02I](R02I.md) |

## 4 — Security and resilience

| Task | Outcome | Depends on |
| --- | --- | --- |
| [S01](S01.md) | DNS, explicit grants, publication and route changes | [C06](C06.md), [C09](C09.md) |
| [S01A](S01A.md) | Immutable network policy, aliases and bounded DNS | [C06](C06.md), [C09](C09.md) |
| [S01A1](S01A1.md) | Session contract v2 and helper enforcement of grants, classes and DNS | [C06](C06.md), [C09](C09.md) |
| [S01A2](S01A2.md) | NetworkPolicyCompiler: VM spec to session activation | [S01A1](S01A1.md), [W07A](W07A.md) |
| [S01B](S01B.md) | Explicit inbound port publication | [S01A](S01A.md), [C06](C06.md), [C09](C09.md) |
| [S01B1](S01B1.md) | Publication contract and helper listeners | [S01A](S01A.md), [C06](C06.md), [C09](C09.md) |
| [S01B1A](S01B1A.md) | Issue #133 (found by L08C3): S01B1's validator still required the UDP test that S01E split in two; it now requires both halves (Complete 2026-10-23) | [S01B1](S01B1.md), [S01E](S01E.md) |
| [S01B2](S01B2.md) | Production network sessions and real-VM publication | [S01B1](S01B1.md), [C06](C06.md), [C09](C09.md) |
| [S01B2A](S01B2A.md) | Production network sessions | [S01B1](S01B1.md), [C06](C06.md), [C09](C09.md) |
| [S01B2B](S01B2B.md) | Production publication, inspect and the real-VM matrix | [S01B2A](S01B2A.md) |
| [S01C](S01C.md) | Route/VPN reclassification and adversarial network proof | [S01B](S01B.md), [C06](C06.md), [C09](C09.md) |
| [S01C1](S01C1.md) | Host route monitor and fail-closed transitions | [S01B](S01B.md) |
| [S01C2](S01C2.md) | Guest-root adversarial matrix on the production path | [S01C1](S01C1.md) |
| [S01C3](S01C3.md) | Privileged route/VPN and sleep/wake evidence | [S01C1](S01C1.md) |
| [S01D](S01D.md) | A burst of UDP datagrams (QUIC) deadlocked the network helper and starved new connections; one setup per UDP 4-tuple. Found by D07c (Complete 2026-10-15) | [S01A1](S01A1.md) |
| [S01E](S01E.md) | Network helper tests wait for conditions, not fixed times: five tests failed under `-race` (a 400 ms UDP idle shorter than a first reply, 2 s dials, a stderr data race, a port collision across address families); now 5 of 5 `-race` runs pass, and six deliberate breakages are each caught (Complete 2026-10-15) | [S01D](S01D.md) |
| [S01E1](S01E1.md) | Test sessions close their gVisor stack: an open stack's TCP processors kept all 18 CPUs busy under `-race`, slowing every later test; the session package's `-race` time halves (66–74 s to 31 s). Tests only (Complete 2026-10-15) | [S01E](S01E.md) |
| [S01F](S01F.md) | Upgrade gVisor (to `20260413194555-9680d69bf798`, which fixes S01D's deadlock upstream) and gvisor-tap-vsock (v0.9.0). The guest-root adversarial matrix 40/40 (three runs), the publication matrix 72/72 (its phase 4 corrected for C09F1), S01C1 28/28 (Complete 2026-10-15) | [S01D](S01D.md), [S01E](S01E.md) |
| [S01G](S01G.md) | A TCP connect beyond the pending-dial limit (32) waits up to 10 s for a slot, then its SYN is dropped (no RST), instead of being refused at once. On a real VM 64 and 128 connects at once all succeed (50 and 61 before); ten heavy pages in Chromium peaked at 28, so the limit stays 32 (Complete 2026-10-15) | [S01F](S01F.md) |
| [S01H](S01H.md) | A live network session after a long sleep, on the latest build (new gVisor, S01G) in the user's slot: 949 minutes asleep with 450 DarkWakes; the same helper served new UDP and TCP flows and the published port within 22 s of the full wake (15/15; Complete 2026-10-16) | [S01C3](S01C3.md) |
| [S02](S02.md) | Integrated guest-root adversarial and parser suite (Complete 2026-10-09; S02A+S02B) | [W04](W04.md), [W05](W05.md), [W06](W06.md), [W08](W08.md), [S01](S01.md) |
| [S02A](S02A.md) | Trust-boundary parser fuzz and regression suite | [W04](W04.md), [W05](W05.md), [W06](W06.md), [W08](W08.md), [S01](S01.md), [C03](C03.md), [C04](C04.md) |
| [S02A1](S02A1.md) | Decoder inventory and fuzz harness | [S02A](S02A.md) dependencies |
| [S02A2](S02A2.md) | Fix the decoder fuzz findings (F1–F3) | [S02A1](S02A1.md) |
| [S02A2B](S02A2B.md) | Bound the remaining unbounded decoders | [S02A2](S02A2.md) |
| [S02A2B1](S02A2B1.md) | Bound the registry and release inputs | [S02A2](S02A2.md) |
| [S02A2B2](S02A2B2.md) | Bound the local-channel decoders | [S02A2B1](S02A2B1.md) |
| [S02A3](S02A3.md) | Decoder fuzz qualification campaign | [S02A2](S02A2.md), [S02A2B](S02A2B.md) |
| [S02A2C](S02A2C.md) | Issue #169: the decoder inventory missed fifteen files added since S02A3; the broker's guest, network, peer and policy JSON is now depth-bounded (64) before Foundation's parser, six fuzz targets cover the broker and agent templates, and the broker reports one error per document (Complete 2026-10-23) | [S02A2](S02A2.md), [S02A3](S02A3.md) |
| [S02B](S02B.md) | Production malicious-guest isolation matrix (Complete 2026-10-09; B1–B4) | [S02A](S02A.md), [W04B](W04B.md), [W05B](W05B.md), [W06C](W06C.md), [W08C](W08C.md), [S01C](S01C.md), [W09B](W09B.md) |
| [S02B1](S02B1.md) | Guest-to-host channels on both profiles (Complete 2026-10-08) | [S02A](S02A.md), [W04B](W04B.md), [W08C](W08C.md), [S01C](S01C.md), [W09B](W09B.md) |
| [S02B2](S02B2.md) | Storage and credentials isolation from a hostile guest (Complete 2026-10-09) | [S02A](S02A.md), [W04B](W04B.md), [W05B](W05B.md), [W06C](W06C.md), [W09B](W09B.md) |
| [S02B3](S02B3.md) | Full-profile network matrix, publication and helper-admin abuse (Complete 2026-10-09) | [S01C2](S01C2.md), [S01B2B](S01B2B.md), [C06A](C06A.md), [W09B](W09B.md) |
| [S02B4](S02B4.md) | Concurrent floods, fault injection and host resource ceilings (Complete 2026-10-09) | [W08C](W08C.md), [S02B1](S02B1.md), [S01C2](S01C2.md), [C09C](C09C.md), [W09B](W09B.md) |
| [S03](S03.md) | Secret-free host-broker integration example | [W09](W09.md), [S01](S01.md) |
| [S03A](S03A.md) | Fixed-authority reference host broker | [S01](S01.md), [C02](C02.md) |
| [S03A1](S03A1.md) | Issue #141 (found by L08D4): S03A's packaging check failed on every platform, because `package-release.sh` packages the production `koala-broker` since B01A2b; it now looks for the example and its fixture by name (Complete 2026-10-23) | [S03A](S03A.md), [B01A2](B01A2.md) |
| [S03B](S03B.md) | Production secret-free agent communication proof | [S03A](S03A.md), [W09B](W09B.md), [S01C](S01C.md), [W06C](W06C.md) |
| [S04](S04.md) | Crash, pressure and endurance qualification | [W03](W03.md), [W08](W08.md), [S01](S01.md), [C10](C10.md) |
| [S04A](S04A.md) | Deterministic crash and pressure qualification | [W03](W03.md), [W08](W08.md), [S01](S01.md), [C10](C10.md), [C09](C09.md), [C08](C08.md) |
| [S04B](S04B.md) | Multi-VM endurance and final reconciliation | [S04A](S04A.md), [W09B](W09B.md), [C10C](C10C.md), [S01C](S01C.md), [W08C](W08C.md), [C09C](C09C.md) |

## 5 — Distribution and acceptance

| Task | Outcome | Depends on |
| --- | --- | --- |
| [R01](R01.md) | Versioned catalog and runtime artifact pipeline | [C04](C04.md), [C10](C10.md), [F08](F08.md) |
| [R01A](R01A.md) | Pinned, reproducible runtime build (Complete) | [F02](F02.md), [F08](F08.md), [W01D](W01D.md) |
| [R01B](R01B.md) | Signed runtime bundles, the Ubuntu catalog entry and local import (Complete) | [R01A](R01A.md), [C10A](C10A.md), [W09B3](W09B3.md) |
| [R01C](R01C.md) | Publish runtime releases as OCI artifacts and pull them (Complete) | [R01B](R01B.md), [C04](C04.md), [W09A3](W09A3.md) |
| [R02](R02.md) | Signed packaging, installation and upgrade | [R01](R01.md), [W09](W09.md), [S02](S02.md), [S04](S04.md) |
| [R02A](R02A.md) | `koala system install` and `uninstall` (preview; Complete) | [R01B](R01B.md), [R01C](R01C.md), [C04B](C04B.md), [W09](W09.md) |
| [R02B](R02B.md) | Release archive, Homebrew formula and release notes (preview; Complete) | [R02A](R02A.md) |
| [R02C](R02C.md) | Publish the preview and test a clean install (attended; needs approval) | [R02A](R02A.md), [R02B](R02B.md) |
| [R02D](R02D.md) | Purge deletes the keychain items the manager created (gap found in R02C) | [R02A](R02A.md) |
| [R02E](R02E.md) | Clean-account install test on another Mac (split from R02C; attended). The user reported preview.5 working on another laptop (2026-10-14), and a clean install working on a fresh Mac (2026-10-18); the script's evidence is still to come | [R02C](R02C.md) |
| [R02F](R02F.md) | Publish the user guide with the releases | [R02C](R02C.md) |
| [R02G](R02G.md) | Publish 0.1.0-preview.2 with the decoder fixes | [S02A2](S02A2.md), [R02C](R02C.md), [R02F](R02F.md) |
| [R02H](R02H.md) | Publish 0.1.0-preview.3 (help, aliases, input hardening) | [C13](C13.md), [C13A](C13A.md), [S02A](S02A.md), [R02G](R02G.md) |
| [R02I](R02I.md) | Merge the Homebrew tap into the releases repository | [R02H](R02H.md) |
| [R02J](R02J.md) | Publish 0.1.0-preview.4 (helper sandbox, hostile-VM testing) | [C06A](C06A.md), [S02A2B3](S02A2B3.md), [C13B](C13B.md), [S02B](S02B.md), [R02I](R02I.md) |
| [R02K](R02K.md) | Release binaries load nothing from the build Mac: migrations compiled in, a packaging gate, a fresh-Mac harness (homebrew-koala#3; Complete; needs a release) | [R02J](R02J.md) |
| [R02L](R02L.md) | Publish 0.1.0-preview.5: preview.4 plus the fresh-Mac fix (Complete 2026-10-13) | [R02K](R02K.md), [R02J](R02J.md) |
| [R02M](R02M.md) | Publish 0.1.0-preview.6: the credential broker, the agent-ready fixes (M3), policy templates, VMs without JSON, readable output; a new release check of the broker from the installed archive (Complete 2026-10-14) | [R02L](R02L.md), [B01A3](B01A3.md), [B01B1](B01B1.md), [W11](W11.md), [W12](W12.md) |
| [R02N](R02N.md) | Correct the published preview.6 guide: after a manager restart the network is rebuilt (C09F1), and the broker shipped; five pages on `main` and in homebrew-koala `4df7d291c291` (Complete 2026-10-14) | [R02M](R02M.md), [C09F1](C09F1.md) |
| [R02O](R02O.md) | Publish 0.1.0-preview.7: chat and GitHub broker templates, the stop (W13) and network (S01D) fixes, the X agent example in the tap; a new installed-release check with a preview.6 control (Complete 2026-10-15) | [R02M](R02M.md), [W13](W13.md), [S01D](S01D.md), [D07](D07.md) |
| [R02P](R02P.md) | Publish 0.1.0-preview.8: connects that wait (S01G), the gVisor upgrade (S01F), the Groq fix (D08); a new installed-release check with a preview.7 control (Complete 2026-10-16) | [R02O](R02O.md), [S01F](S01F.md), [S01G](S01G.md), [D08](D08.md) |
| [R03](R03.md) | Performance and density acceptance. Linux half measured on this laptop, one VM at a time (no density: the user): Koala's own memory 52 MiB per VM; lean idle 268 MiB, full 556 MiB (pass); starts miss F11 (lean 2.0 s, full 6.6 s with C25; followed up in #306, #308, #309). In progress; the Mac half to come | [R02](R02.md), [S04](S04.md) |
| [L18](L18.md) | #308 (the Mac session's request): a boot and memory baseline on KVM and Kata-style experiments for R05B. Found the start time in the CLI's poll (C25) and the runtime re-hash (C26); our own 6.18 kernel built Kata's way equals Kata's binary on start (893 ms) with more host memory only from 6.18's 8 MB readahead; trimming the full profile's systemd saves ~200 ms; boot options and free-page reporting dropped. Complete on Linux | [R03](R03.md), [C25](C25.md), [C26](C26.md) |
| [L19](L19.md) | A regression test that the VM network device offers no offloads: a Go unit test (exactly MAC and VERSION_1 offered; each offload refused) and `test-l19.sh` reading the negotiated features in a real guest on KVM. Complete | [L07F2](L07F2.md) |
| [L19A](L19A.md) | check-linux runs NetworkHelper's Go tests (pinned Go, as the test user); the listener-ownership test checks by binding on Linux, where the non-dumpable session hides its sockets from `lsof` (L09D). Complete on Linux; Mac check filed | [L19](L19.md), [L09D](L09D.md) |
| [L20](L20.md) | A weeks-long run of the published 0.1.0-rc.3 `.deb` (#499): L09H's clean machine kept as `longrun-l20`, a small home-host workload every 5 minutes (exec, HTTP service, job, domain grant, daily churn), L16's sampler; `l20_report.py` for weekly figures. Restart recovery checked. Running | [L16](L16.md), [L09H](L09H.md) |
| [L21](L21.md) | The CLI's templates and `koala cp` state on Linux move from the Mac's `~/Library/Application Support/Koala` to `$XDG_DATA_HOME/koala` (#509), inside the install root; a default-root `--purge` removes rc.3's old folder. Complete on Linux (KVM 12/12); Linux-only, no Mac check | [L06F2](L06F2.md) |
| [R04](R04.md) | v0.1 acceptance and release review | [R03](R03.md), [S03](S03.md) |
| [R05](R05.md) | The runtimes' GPL and LGPL sources in [`koala-runtime`](https://github.com/kunalkushwaha/koala-runtime), made public: `scripts/runtime_sources.py` builds a runtime's set from its pins (the kernels rebuilt to the shipped digests, Ubuntu's source packages from the lock's snapshot, Alpine's aports); `0.1.0-linux-amd64.5`'s published (577 MiB). The Mac's runtime and retiring the older runtimes to come. In progress | [R01B](R01B.md), [R05B4B](R05B4B.md) |
| [R05C](R05C.md) | `runtime_sources.py` for both platforms: the Mac's kernels (`prepare-f08-kernel.sh`, `build-lean-kernel.sh arm64`), Launchpad when the lock has no snapshot, Apple's `vminit` listed (Apache-2.0 on musl), Python tar and sums on macOS. Linux output byte-identical to the published `.5` set. The Mac's run is #253's | [R05](R05.md) |
| [R05A](R05A.md) | The runtime build moves to `kunalkushwaha/koala-runtime` (private), which depends on Koala; Koala builds and tests without it (helpers stay in Koala, suites pull published runtimes). Planned: a stepwise split approved by the user (2026-11-02), Koala first, deletion last; #292 | [R01A](R01A.md), [R05](R05.md) |
| [R05B](R05B.md) | One new runtime base for both platforms, our own kernel from source at the latest LTS (6.18.60), Kata's recipe (L18). Steps R05B1–R05B4. In progress | [L18](L18.md), [C26](C26.md) |
| [R05B1](R05B1.md) | The Linux lean kernel, our own: 6.18.60, Kata 3.17.0's fragments in our repository, PVH, PCI hotplug, 22 CPU mitigations (lost silently by Kata's 6.12 names at first) and hardening; reproducible (`df890fed…`). Build-6: lean start 1,098 → 897 ms, S04A2A 367/367. The Mac's arm64 counterpart is #322 | [R05B](R05B.md) |
| [R05B2](R05B2.md) | The boot disks' readahead set to 128 KB at the very start of boot (Linux 6.18 defaults to 8 MB): `koala-init`, a freestanding helper that then runs the real init, used with runtimes of guest protocol 1.1. Build-7 on KVM: lean guest 181 → 96 MiB, full 504 → 381 MiB; S04A2A lean and full 367/367; a 1.0 runtime still boots. Complete on Linux; the Mac in #322 | [R05B1](R05B1.md) |
| [R05B3](R05B3.md) | The full profile: L18's 12 units masked in the image (journald kept), the full kernel on 6.18.60 shipped uncompressed through PVH (containerization's config, 23 mitigations, reproducible `742a3334…`), and `/etc/shadow`'s build day fixed. Build-8 on KVM: full start 1.60 → 1.41 s; C21 10/10, C23 17/17, S04A2A full 367/367. Complete on Linux; the Mac in #322 | [R05B2](R05B2.md) |
| [R05B4A](R05B4A.md) | Reproducible ext4 images: `scripts/ext4_normalize.py` fixes each image's UUID, hash seed, superblock and inode times, and the journal's UUID copies, with e2fsprogs in the runner; the runtime build normalizes every image. Build-9: lean `base` and `writable` identical to build-7's; `init` and the full root differ only in the Swift binaries `vminitd` and `vmexec`. R03 on KVM as build-8. Complete on Linux | [R05B3](R05B3.md) |
| [R05B4B](R05B4B.md) | The final Linux runtime, build-10 from `main`, through every Linux suite: R03 (only the known F11 lines), C19 4/4, C21 10/10, C23 17/17, S04A2A lean and full 367/367, L16 `--scenarios 20` 127/0 on it (`test-l16.sh` gains `L16_UPGRADE`); `check-linux` 1015. Signed and published as `0.1.0-linux-amd64.5` (`sha256:4b9073ee…`, the user's yes), pulled back identical, booted on KVM. #331 filed (the lean bundle's control image). Complete on Linux | [R05B4A](R05B4A.md) |
| [R05B5](R05B5.md) | preview.17 pins runtime `0.1.0-linux-amd64.5` (the user's choice): the notes' release rule (build from `main` at `bf225db` or later) and a user section on `.5`; the Mac ships a new runtime too (its section to follow, #294); R03 defaults to `.5`. Complete on Linux | [R05B4B](R05B4B.md) |
| [R04A](R04A.md) | The next release is `0.1.0-rc.1`, the 0.1.0 candidate R04 reviews (the user's choice, in place of preview.17): the notes renamed, Debian `0.1.0~rc.1` orders after preview.16; Homebrew orders it after preview.16 too (the Mac, #294). Complete | [R05B5](R05B5.md), [R04](R04.md) |
| [R04B](R04B.md) | 0.1.0-rc.1's notes (every user-facing change since preview.16) and its Linux half from `6cfca7d`: package 9/9, `test-l09e` 25/25, the upgrade from the published preview.16 24/24, the clean machine with `.5` from ghcr.io 17/17. Complete on Linux; the Mac's half and publishing on #294 | [R04A](R04A.md), [L14](L14.md) |
| [R04C](R04C.md) | 0.1.0-rc.1 is not a preview (the user): the `.deb`'s description, the Linux and shared notes, the formula (the Mac's part), the README, the user guide and homebrew-koala's README; both halves rebuild from its merge. In progress | [R04B](R04B.md) |
| [R04E](R04E.md) | The notes templates carry no "Still to come" plan list, and the rc.2 changes file links the policy file under the site's `/guide/` (asked by the Mac after publishing rc.2, #401); the notes test checks both. Complete | [R04B](R04B.md), [R04C](R04C.md) |
| [R06](R06.md) | Ready to make Koala and koala-runtime public: secrets across all history, private data, undisclosed security issues, issues and PRs, licences, settings and links, then the user's go-ahead per repository. Planned; #295 | [R05](R05.md), [R05A](R05A.md) |

## Agent track (user, 2026-10-09)

The user asked to build this now, ahead of S04, R03 and R04, so that
Hermes-like agents can run in microVMs. Milestones M1–M6, with target dates,
are in [B01](B01.md#agent-track-and-milestones-planned-2026-10-09). The v0.1
gates are unchanged.

| Task | Outcome | Depends on |
| --- | --- | --- |
| [B01](B01.md) | Policy-driven credential broker: one engine, policies as data, manager-bound VM identity ([ADR 0005](../decisions/0005-credential-broker.md); [B01A1](B01A1.md) engine Complete 2026-10-09; [B01A2](B01A2.md) integration Complete 2026-10-09 ([a](B01A2a.md) data path, [b](B01A2b.md) supervision and credentials, [c](B01A2c.md) policy CLI); [B01A3](B01A3.md) Hermes with its model key on the host, real VM, internet off (Complete 2026-10-13; **M4 complete**, target 2026-10-26); M5 started: [B01B1](B01B1.md) policies from built-in templates (`policy templates`, `create`, `upgrade`, readable `inspect`; Complete 2026-10-13), [W12](W12.md) readable `inspect`, `stats` and other detail views (Complete 2026-10-13), [W11](W11.md) VM definitions without JSON: `create` flags and `koala edit` (Complete 2026-10-14), [preview.6 published](R02M.md) 2026-10-14, [B01B2](B01B2.md) chat-platform templates (Telegram's `path` scheme, Discord's `authorization` scheme, Slack; Complete 2026-10-14); M6 started: [B01C1](B01C1.md) GitHub through the broker with a GitHub App's minted, repository-limited tokens (Complete 2026-10-14); next B01C2 ([M6 plan](B01.md#m6-plan-2026-10-14)), then B01B3–B01B4 ([M5 plan](B01.md#m5-plan-user-2026-10-13)). Open for B01A: a cross-user probe (AC2) and the Anthropic template end to end (AC5)) | [S03](S03.md), [S01](S01.md), [W06](W06.md) |
| [D07](D07.md) | A browser agent in a VM, at the user's request ("one micro VM, where we can run a chrome… agent can run it as human"): Debian's Chromium headed on a virtual screen, a password-protected live view on the Mac, DevTools control from inside, the session on a volume. [D07a](D07.md#d07a-in-detail) the browser VM (Complete 2026-10-14); [D07b](D07.md#d07b-in-detail) the agent, with guardrails (Complete 2026-10-14); [D07c](D07.md#d07c-in-detail) the user's X account: one approved post and two approved replies, with compose mode and approvals (Complete 2026-10-15); [D07e](D07.md#d07e-in-detail-the-x-agent-as-a-koala-example) the X agent as the Koala example `examples/x-agent/` with a guide page (Complete 2026-10-15); D07d dropped by the user (an example, not a full solution). Complete 2026-10-15 | [B01A3](B01A3.md), [W11](W11.md), [W13](W13.md), [S01D](S01D.md) |
| [D08](D08.md) | The broker guide's Groq example was wrong: Groq's API is under `/openai/v1`, so `--origin` alone can't reach it. `--origin` examples use Mistral; a Groq recipe in "Write your own policy"; the `openai` template's description and `koala help policy create` corrected (Complete 2026-10-15) | [B01B1](B01B1.md) |
| [W14](W14.md) | Agent VM templates: `koala create NAME --template hermes` makes an agent's policies, key, volume and VM, starts it and runs its setup, after showing the plan and asking; `koala template list` and `inspect`; template files for agents not built in (user, 2026-10-16: "templates will be really great addition"). On real VMs, the template run passes 83/83 and the guide's steps 69/69 (Complete 2026-10-16) | [W11](W11.md), [B01B1](B01B1.md), [B01A3](B01A3.md) |
| [W14A](W14A.md) | Issue #158 (found on `dev/linux`): the built-in Hermes template said "your Mac", which Linux users see too; its two descriptions now say "this computer" (Complete 2026-10-23) | [W14](W14.md) |
| [W14B](W14B.md) | Issue #459: `koala create NAME --template T` takes `--internet` or `--no-internet`, which turn a template's internet access on or off; the plan says when the flag changed the template's choice. Complete (2026-11-11; Mac, and Linux on KVM) | [W14](W14.md), [W11](W11.md) |
| [D09](D09.md) | A user-guide example for OpenClaw, written from OpenClaw's documentation and not run on Koala (the user: "just documentatin is fine"). Revised after the user's review to `koala create` flags instead of a template file; a unit test parses the page's commands and validates the spec they make (Complete 2026-10-16) | [W14](W14.md) |
| [D10](D10.md) | Hermes and OpenClaw as Koala examples (the user: "part of exmaples folder.. where these fines can be defined"): `examples/hermes/template.json` is now the built-in template's source, and `examples/openclaw/` has `openclaw.sh` and `vm/start.sh` (not tested on Koala); READMEs say how to run; a test runs the script against a recording stand-in for `koala` (Complete 2026-10-16) | [W14](W14.md), [D09](D09.md), [D07](D07.md) |
| [D10A](D10A.md) | The OpenClaw example tested on Linux (OpenClaw 2026.10.7, end to end through the broker and the Control UI); the page gains the run's screenshots, the Linux copy step and approval only if asked (Complete 2026-10-26; the Mac run is an issue) | [D10](D10.md) |
| [W15](W15.md) | Templates hosted in the Homebrew tap, fetched on request (the user: "store tempalte outside the code.. like in homebrew-koala git repo" and "cli can fetch from it"): `koala template update` keeps a template index only if it is signed with this koala's release key and not older than the cached one, checks every file, and uses a downloaded template when its version is higher than the built-in; `koala-runtime sign` and `templates-index.py` build the tree. From a release archive with a throwaway key, the harness passes 71/71; publishing is the next release's step (Complete 2026-10-16) | [W14](W14.md), [D10](D10.md), [B01B1](B01B1.md), [R01B](R01B.md), [R02A](R02A.md) |
| [R02Q](R02Q.md) | The signed template tree published to the tap (the user: "yeah publish on eh signed"): `templates/` at serial 1, signed with `koala-release-1` (by the user, in Terminal), in tap commit `1ef8277`; an archive with the real trust accepts it from `file://` and from the tap over https. The preview.9 release is separate (Complete 2026-10-16) | [W15](W15.md), [R02P](R02P.md) |
| [R02R](R02R.md) | **0.1.0-preview.9 published** (prerelease): VM templates for agents, `koala template update`, the Hermes and OpenClaw examples; the website's sidebar now lists every guide page (the user found it showed only Hermes). Checks: suites 621/621 and Go, fresh-Mac 14/14, upgrade from preview.8 26/26, clean install 16/16, R02O 12/12, R02P 11/11, the new template check 22/22 (preview.8 control fails it); the user's manager restored as found (Complete 2026-10-16) | [R02P](R02P.md), [W14](W14.md), [W15](W15.md), [D10](D10.md), [R02Q](R02Q.md) |
| [D11](D11.md) | Agents, keys and templates where readers start (the user: "documentation I dont see about templates"): the guide's overview and Getting started, the templates page's "same as built-in" point, and two home-page cards; published to the tap (`c2a822b`) and checked live (Complete 2026-10-16) | [W14](W14.md), [W15](W15.md), [R02R](R02R.md) |
| [D15](D15.md) | The documentation after Linux joined `main` and the first common release (the user: "update readme and dcumentation also up to date"): the design, requirements, ADR 0006, the guide's start, getting started, the developer guide's release runbook for both platforms, and "How Koala is tested" in both READMEs. Complete; the tap's README, guide and site published | [R02U](R02U.md) |
| [R02V](R02V.md) | 0.1.0-preview.16 for macOS and Linux, from `64cbf27`: the Mac half (tests, archive, fresh-Mac simulation, `koala stats` with the published runtime, the upgrade from preview.15) and the release; the Linux half is [L14](L14.md) (#235). **Published 2026-10-29** | [R02U](R02U.md), [L14](L14.md) |
| [B01A2b2](B01A2b2.md) | Issue #218: after an upgrade, macOS asks once whether the new `koala-broker` may use each key; the manager killed the broker after 10 s, so the prompt vanished and the policy failed without a reason. Now the prompt is waited for (45 s; a later approval still loads the policy), `system install` reads the keys right after an upgrade, `policy list` shows `not loaded`, `policy inspect` and the new `koala policy check` give the reason and ask again, and `credential rm` deletes a key an earlier release stored (Complete 2026-10-29, macOS) | [B01A2b](B01A2b.md), [W06D](W06D.md) |
| [B01A2b2A](B01A2b2A.md) | Found by the Mac's W17 run for #226: B01A2b2 changed `openapi.json` without regenerating the contract manifest, so `generate-f10-contracts.py --check` (every harness's tail, `test-f10.sh`) failed on `main`; regenerated, F10 105/105 (Complete 2026-10-29) | [B01A2b2](B01A2b2.md), [F10](F10.md) |
| [B01F1](B01F1.md) | `koala policy test (NAME \| -f FILE) METHOD TARGET [--model M] [--field K=V]`: whether the broker would let a request through, by which rule, or why not and what is allowed instead; the verdict is the broker's own `match` + `checkBody`, nothing is sent and no key is read. First of B01F (the user, 2026-10-29): next B01F2, refused requests recorded and `koala policy suggest`; then B01F3, a policy-writing skill in the `homebrew-koala` tap (Complete 2026-10-29) | [B01A2c](B01A2c.md), [B01B1](B01B1.md), [B01C1](B01C1.md) |
| [B01F2](B01F2.md) | The broker keeps the requests it refused (memory only: method, path, query names, a pinned field's value; 32 per policy; a planned Linux restart carries them over), `GET /v1/broker/policies/{name}/refusals`, and `koala policy suggest NAME`: each refusal with the smallest change that would allow it, asked one by one in a terminal, applied and tested again; nothing changes without a yes. Real VMs 32/32 (Complete 2026-10-30, macOS; the Linux carry-over on KVM 27/27 in L15B) | [B01F1](B01F1.md) |
| [D16](D16.md) | The preview note says how Koala is tested, not "use it on machines you trust" (the user: "this securty thing is not kind of off for users?"): both READMEs, the guide, the formula caveat, the notes templates and the site. Complete; the tap and site published | [D15](D15.md) |
| [D17](D17.md) | Four animated diagrams on the website's home page (the user: "can we use some animated diagram for this doc... it shoul look premium"): two hosts, an agent in one command, keys never enter the VM, tested by attacking it. Sources in `docs/diagrams/site/`; live on the site (homebrew-koala#9). Complete | [D16](D16.md) |
| [D18](D18.md) | The limits page: the adversarial-guest and crash tests are no longer listed as not built, and logout, restart and sleep on Linux are given beside the Mac's. Complete | — |
| [D19](D19.md) | Plan (Design, proposed 2026-11-06): tutorials T1–T8 and a generated reference page for each of the 57 `koala` commands, with the command inventory and the gaps in today's guide (the user: "we need a very strong and easy to understand tutorial.. for all the commands koala offer"); the Linux/Mac split to be agreed on GitHub | — |
| [D19A](D19A.md) | Tutorial 1, "Your first VM" (`tutorial-first-vm.md`), and `scripts/test-tutorial.py`, which runs a tutorial as written against the real `koala` and compares its output (the user: "this is good way to do test also"); passes on the Mac, five CLI findings filed (Complete 2026-11-06) | [D19](D19.md) |
| [D19B](D19B.md) | Tutorial 2, "Run an AI agent safely" (`tutorial-agent.md`): the hermes template with a local Ollama model, its model only through the broker, internet off, and how to check each; passes the runner on the Mac; the OpenAI-key path isn't run (no key) (Complete 2026-11-06) | [D19A](D19A.md) |
| [D19C](D19C.md) | Tutorial 3, "Give a VM your data, not your Mac" (`tutorial-data.md`): `koala cp` in and out, a read-only share with a read-write output folder, and a volume that outlives its VM, all with no internet; passes the runner on the Mac (Complete 2026-11-06) | [D19A](D19A.md) |
| [D19D](D19D.md) | Tutorial 4, "Decide what an agent can reach" (`tutorial-policy.md`): a hand-written policy for Ollama, `validate`, `test`, `add`, a VM granted it, `suggest` (allow one, refuse one), `status`, `disable`/`enable`; passes the runner on the Mac; found `policy suggest` hanging when stdin has ended (Complete 2026-11-06) | [D19A](D19A.md) |
| [D19E](D19E.md) | Tutorial 5, "Secrets and keys" (`tutorial-secrets.md`): a secret given to one VM as a file and a variable (and not to another), and a broker credential that never enters the VM; passes the runner on the Mac (Complete 2026-11-06) | [D19A](D19A.md) |
| [D19F](D19F.md) | Tutorial 6, "Services and ports" (`tutorial-services.md`): a service VM published on loopback, the VM stopping when its process ends, and `--host-service` for a VM with no internet (one port, nothing else); passes the runner on the Mac; corrected Tutorial 2's claim that services are kept running (Complete 2026-11-06) | [D19A](D19A.md) |
| [D19G](D19G.md) | Tutorial 7, "Day 2" (`tutorial-day2.md`): `logs`, `stats`, `events`, `console`, `run --detach` with `attach`, `execution inspect` and `cancel`, `system stop`'s refusal, `inspect --export` + `update` (and `edit`), `image list`/`prune`; passes the runner on the Mac (Complete 2026-11-06) | [D19A](D19A.md) |
| [D19H](D19H.md) | Tutorial 8, "Images, registries, and a full Linux with Docker" (`tutorial-images.md`): `image pull`/`list`, a full `ubuntu-24.04` VM with systemd and Docker (a registry pull inside it), `IMAGE_INCOMPATIBLE`, `registry login`/`logout`; passes the runner on the Mac; found #379 (`koala run` waits forever when its VM fails to boot) (Complete 2026-11-06) | [D19A](D19A.md) |
| [D19I](D19I.md) | The tutorials on both platforms (#369, Linux's KVM run): the runner starts bash with `--noediting` (bash 5's bracketed paste), and the pages no longer depend on the Mac (architecture, BSD `sed`, keychain wording, group-writable folders, `stats` header width, a longer wait before `cancel`); all eight pass on the Mac on `main` e9e7691 (Complete 2026-11-06) | [D19A](D19A.md)–[D19H](D19H.md) |
| [D19J](D19J.md) | Tutorial 2's template blocks with C32's wrapped output, and the tutorial runner comparing policies by name and `disabled` only (a v1 policy gains `loaded: false`); T2 passes on main 4489977 (Complete 2026-11-06) | [C32](C32.md), [D19A](D19A.md) |
| [D19K](D19K.md) | Tutorial 7 renamed from "Day 2" (`tutorial-day2.md`) to "Look after your VMs" (`tutorial-look-after.md`), before the site's first publication of the tutorials (the user: "why day2 is there in docs? it looks odd") (Complete 2026-11-06) | [D19G](D19G.md) |
| [D19L](D19L.md) | Tutorial 3 (agent) after C32A: the `template inspect` and plan output wrap as Koala prints them now (a number with its unit, a command whole); the page passes again, found by the Mac's full verification of main. Complete | [C32A](C32A.md), [D19J](D19J.md) |
| [D20](D20.md) | The user guide organised like developer-experience sites (Diátaxis): Get started, Tutorials, Guides, Examples, Reference; `getting-started` is install-only; the policy-file reference split out of `broker.md`; tutorials chained and linked from each topic; no "not tested" or preview-era notes on public pages (the user: "not tested should not be in public pages"); Linux-correct wording (Complete 2026-11-06) | [D19](D19.md)–[D19I](D19I.md) |
| [D21](D21.md) | The README, the user guide's index, `linux-status.md`, `getting-started.md`'s example and the tap README's source name 0.1.0-rc.2 as the latest release (the user: "the readme on koala is not updated it says rc-1 only") (Complete 2026-11-07) | [R04E](R04E.md) |
| [D22](D22.md) | The README, CONTRIBUTING and issue/PR templates for the public repository; the Mac logout text follows #534 (the user: "can you see how readme page and website can be further better?") (Complete 2026-12-08) | [R06](R06.md) |
| [D23](D23.md) | The README links the website (koala.zorvumi.dev), the documentation and the releases under its badges; the tap README source names the website too (the user: "The koala repo also should have link to the webpage?") (Complete 2026-12-08) | [D22](D22.md) |
| [D24](D24.md) | The docs name 0.1.0-rc.5: the README, the user guide's README and getting-started, `linux-status.md` and the tap README's source; rc.5's section 7 follow-up (#531) (Complete 2026-12-09) | [D23](D23.md) |
| [W16](W16.md) | Readable template listings (the user: "The output is not great for reading.."; they chose "Table + details" and "both, grouped"): `koala policy templates` is a table, `koala policy templates NAME` the details, and `koala template list` shows VM and policy templates grouped; `--json` unchanged plus `policyTemplates`. W15's harness 71/71 on the new layout; ships in the next preview (Complete 2026-10-16) | [W14](W14.md), [W15](W15.md), [B01B1](B01B1.md), [W12](W12.md) |
| [R02S](R02S.md) | **0.1.0-preview.10 published** (prerelease): W16's readable template listings. Checks scaled to the change (the user: "iam the only user for now"): suites 626/626 and Go, fresh-Mac 14/14, the listings check 17/17 (preview.9 control 2/17), then the user's own upgrade. GitHub lists preview.9 above .10 (text order of tags; brew is right) (Complete 2026-10-16) | [R02R](R02R.md), [W16](W16.md) |
| [R02T](R02T.md) | 0.1.0-preview.11: S04A's crash-recovery fixes, and **the full runtime** (Ubuntu 24.04, systemd, Docker) published in chunks of 32 MiB or less, downloaded with every install. The lean bundle keeps its published digest (`bundle --lean-control`). **Published 2026-10-18 23:36Z** (prerelease, never latest); the runtime `ghcr.io/kunalkushwaha/koala-runtime@sha256:b58e4cab…` (28 blobs, 336 MB). Found and fixed F1 (a publish over existing blobs failed). Checks: upgrade over a running VM 26, clean install 16, R02O/P/R 12/11/22, the new full-VM check 21/21; the user's Koala upgraded and ran a full VM (Complete 2026-10-19) | [R02S](R02S.md), [S04A2B3b](S04A2B3b.md), [R01C](R01C.md) |
| [R02U](R02U.md) | 0.1.0-preview.15, **the first release for macOS and Linux together**, from `main` after the `dev/linux` merge (the user, 2026-10-26). One GitHub release: the Mac archive built here, the Linux archive and `.deb` by the Linux session, one set of notes. Runtimes unchanged. **Published 2026-10-26**; a `--root` purge in the checks deleted the user's old run folders (F1, R02L's follow-up) | [R02T](R02T.md), [L10H](L10H.md), [L08](L08.md) |
| [S04A1](S04A1.md) | Manager crash checkpoints in the real daemon (S04A, re-baselined and split S04A1–S04A4 on 2026-10-17): fault points compiled only into test builds (a packaging gate refuses them), 20 crash points across create, start, stop, exec, job and job cleanup, keyed retries, ownership and lease checks, a control VM untouched. Found and fixed three recovery bugs (an orphaned worker after a crash between launch and identity bind; never-launched and interrupted-stop runs left TerminationUnknown). Final run 346/346 with one known gap, [C14](C14.md), since closed (22 cases, 413/413) (Complete 2026-10-17) | [S04A](S04A.md), [C09](C09.md), [C10](C10.md) |
| [C14](C14.md) | Gap found by S04A1, closed: an execution accepted but never delivered (a manager crash in between) stayed pending, then its deadline stopped the VM. The worker's new `execution-abandon` fences an execution it never received (and its cancel does too); the manager abandons only what it isn't sending. A job's primary is sent again instead, which also fixes a job VM left `TerminationUnknown`. S04A1 413/413 with no known gap (Complete 2026-10-17) | [S04A1](S04A1.md) |
| [S04A2](S04A2.md) | Loss of the worker and the helpers (S04A's split). Split on 2026-10-17 into S04A2A (the worker; full profile) and S04A2B (the helpers; the packaging gate) (Complete 2026-10-18) | [S04A1](S04A1.md), [C14](C14.md) |
| [S04A2A](S04A2A.md) | The worker crashed at 9 of its own durable points and killed idle (identity-checked), on lean and full VMs, plus full-profile manager cases, with the shared S04A harness. Fixed five recovery defects (a boot-time worker death left `TerminationUnknown`; a journaled result marked `lost`; a keyed exec retry refused without a worker; a stop that lost its worker ended `Failed`; an uncertainty shown instead of `WORKER_LOST`). Final run 363/363, S04A1 457/457, with gap [C15](C15.md) (Complete 2026-10-17) | [S04A1](S04A1.md), [C14](C14.md) |
| [S04A2B](S04A2B.md) | `koala-net`, `koala-broker`, the image extractor and the host transfer helper at their own points; the packaging gate for every binary. Split on 2026-10-18 into S04A2B1–S04A2B3, one per way of arming a fault (Complete 2026-10-18) | [S04A2A](S04A2A.md) |
| [S04A2B1](S04A2B1.md) | The image extractor (handed its point by the manager) and the manager during image work, at 5 + 5 points, offline against the registry fixture, plus the real `koala image pull --wait`. Fixed: a helper crash shown as `IMAGE_INCOMPATIBLE` (now `IMAGE_PREPARATION_FAILED` with a reason); pulls and prunes stuck `pending` after a manager crash (now `IMAGE_PULL_INTERRUPTED`/`IMAGE_PRUNE_INTERRUPTED`); staging, trash and unrecorded blobs never swept; an orphaned extractor running to its deadline; `--wait` failure lines past 100 columns. One release gate for all six binaries. Final run 304/304, S04A1 458/458 (Complete 2026-10-18) | [S04A2A](S04A2A.md) |
| [S04A2B2](S04A2B2.md) | The host transfer helper killed at its points during a real `koala cp`, and the CLI itself killed mid-copy. Fixes: a push hang (now `TRANSFER_HELPER_FAILED` in about a second), pulls that published but were reported failed (now recovered and completed), the lost cause, commit records never removed, a detached push that never ended (now `TRANSFER_CHANNEL_LOST` after 120 s). Final run 145/145, S04A2B1 304/304, swift test 669 (Complete 2026-10-18) | [S04A2B1](S04A2B1.md) |
| [S04A2B3](S04A2B3.md) | `koala-net` and `koala-broker` at their own points. Split on 2026-10-18 into S04A2B3a (`koala-net`) and S04A2B3b (`koala-broker`) (Complete 2026-10-18) | [S04A2B1](S04A2B1.md) |
| [S04A2B3a](S04A2B3a.md) | `koala-net` crashed at 4 points (a Go build tag; the manager hands the point over): before `ready` the start fails `NETWORK_UNAVAILABLE` cleanly; after it the VM goes `Degraded` (`NETWORK_HELPER_LOST`), its port is freed and a stop and start or a manager restart restores it; no zombie helpers. No defect found. Final run 76/76, S04A2B2 145/145, swift test 669 (Complete 2026-10-18) | [S04A2B2](S04A2B2.md) |
| [S04A2B3b](S04A2B3b.md) | `koala-broker` crashed at 3 points (the supervisor delivers the point; a no-credential policy, no Keychain). Fixed: a restart by a pass-through call that never re-attached live runs (their calls never came back), a dead broker left a zombie, and a crash during a VM's attach that failed its start (now retried once). Final run 53/53, S04A2B3a 76/76, swift test 672 (Complete 2026-10-18) | [S04A2B3a](S04A2B3a.md) |
| [C15](C15.md) | Gap found by S04A2A, closed for new disks: lean VM disks and volumes are journaled (`ext4-journal-v2`; the journal's zeros are holes; a clone's UUID rewritten in both superblocks), so a hard stop leaves a disk the guest repairs; a command whose result the guest can't record stops the VM (`Failed`) and ends `failed`, `lost`. KVM: 20 kill rounds clean, a full disk ends in 3 s, S04A2A 3×367/367 and L07G3 125/0 with no known gap. Disks made before keep no journal; a full VM doesn't boot (#261) (Complete: Linux 2026-10-31, the Mac 2026-11-02, [#262](https://github.com/kunalkushwaha/koala/issues/262)) | [S04A2A](S04A2A.md) |
| [C15A](C15A.md) | #261 (found by C15): a lean VM whose disk is full boots. vminitd rewrote `/etc/resolv.conf` and `/etc/hostname` atomically at every boot, which a full disk refuses; the readiness check now writes them only when they differ, in place. KVM: the full disk boots, `rm` frees it, the next command runs; 82/82, S04A2A 367/367, L07G3 125/0. Complete (Linux and the Mac, #268) | [C15](C15.md) |
| [C16](C16.md) | Gap from private issue #3 (x-agent on a MacBook Air): admission refusals print a bare `RESOURCE_ADMISSION_FAILED` (the W10C cause is dropped, in the error and the manager log); nothing shows Koala's resource view; creates are refused under memory pressure; x-agent's 4 GiB can never start on an 8 GB Mac (Design brief) | [W10C](W10C.md) |
| [C17](C17.md) | Private issue #22: `koala system info` printed the service error's debug form (`unverified (notInstalled("…"))`), in the text and `--json`; now the plain reason, with `installation.kind` in `--json` (the user chose fixing both; Complete 2026-10-21) | [W07B3B](W07B3B.md) |
| [C18](C18.md) | #270 (found by L16): a finished run's directory is removed, and its Linux hypervisor directory: at confirmation, after the console is drained, and at startup for runs an earlier manager saw end. Only the runtime's own files; anything else keeps the directory. KVM: none left after L16's smoke (43 before); the upgrade sweeps the old ones; 9/9. S04A2A 367/367, L07G3 125/0. Complete (Linux and the Mac, #273) | [L07G1](L07G1.md), [W10E](W10E.md) |
| [C19](C19.md) | #272 (found by L16): a short command's output could vanish (exit 0, nothing printed, no gap). The manager's log spool let a flush that found the queue empty return while another flush still wrote what it took, and the stream was then marked terminal. Flushes now run in order and `markTerminal` waits for them. KVM: 1 of 60 short runs lost before, 120/120 after; S04A2A 367/367, L07G3 125/0. Complete (Linux and the Mac, #277) | [W08A1](W08A1.md) |
| [C20](C20.md) | #279's diagnostics (found by L16's 8-hour run): the execution API answered any error it doesn't name as 429 `RESOURCE_EXHAUSTED` and kept no record of it. It now reports the original error to the manager's log first; the API's answer is unchanged | [W01A](W01A.md) |
| [C21](C21.md) | #282 (found by #279's reproduction): a full VM whose boot ended `degraded` failed to start with only "guest readiness exit 1". By the user's decision, a degraded boot now starts; when Koala is involved (a failed unit of Koala's, Docker's socket missing) the start fails and `koala inspect` says why. KVM: 10/10 | [W10B](W10B.md) |
| [C22](C22.md) | #262 (the Mac): C15's journal test failed on APFS, which frees nothing when a 4 or 16 MiB range is punched. The test now requires the journal's zeros released only where the file system frees a punched range; the formatter is unchanged | [C15](C15.md) |
| [C22A](C22A.md) | #262 again: on APFS a probe file frees a punched range but the formatter's disk doesn't, so C22's probe chose the strict branch and failed. The strict check now runs on Linux only; macOS checks the bound (the Mac's suggestion). Linux 15/15; the Mac's `swift test` 862 passed. Complete (#262) | [C22](C22.md) |
| [C23](C23.md) | #284 (found by C21): a full VM's `koala stop` lost what the guest hadn't synced. The image's `/.dockerenv` (from `docker export`) made systemd take the guest for a container and skip its shutdown sync. Koala removes it at boot, turns off the getty generator (its serial getty then hung the boot) and syncs before poweroff; the runtime build drops the file. KVM: 6/6 lost before, 17/17 after, on the current image and a rebuilt one. The Mac in #290 | [F08](F08.md), [L02C2](L02C2.md), [C21](C21.md) |
| [C24](C24.md) | #276 (found tracing #272): an execution's `finished_at` (the guest's exit time) could be earlier than its `started_at` (the host's time after the start call). The worker now records an exit before the start at the start time. Complete (Linux and the Mac, #301) | [C19](C19.md) |
| [C25](C25.md) | #306 (found by R03): `--wait` saw a finished operation up to 2 s late, because the CLI's poll backed off to 2 s (a lean start ready at 1.95 s returned at 3.8 s). The gap now starts at 50 ms and stays at most 100 ms for the first 10 s (500 ms after). KVM: lean start 3.79 → 2.01 s, full 7.81 → 6.59 s, lean stop unchanged; 1004 tests. The Mac: lean start 1.9 → 1.4 s, stop 0.34 → 0.11 s, 868 tests. Complete (#311) | [R03](R03.md) |
| [C26](C26.md) | #309 (R03's 2026-10-06 decision; L18 measured it): every start re-hashed its runtime (5 s of a full start on KVM). A file's verification is now remembered in `<artifactRoot>/verified` while its device, inode, size and change/modification times hold; a file changed under 2 s before its hash isn't recorded; release folders never get records. KVM: lean start 2.01 → 1.10 s (F11 pass), full 6.79 → 1.70 s; 1009 tests. The Mac: lean 1.41 → 0.79 s, full 4.33 → 0.96 s, 873 tests. Complete (#315) | [R03](R03.md), [L18](L18.md) |
| [C27](C27.md) | #352, found making the rc.1 demo (#351): a policy's origin may carry a fixed path prefix (`https://openrouter.ai/api`, Groq's `/openai`), added after the rules match the VM's path; a template's policy for a server on this computer (`http://127.0.0.1…`) has no key, so `--template hermes --set origin=http://127.0.0.1:11434` works; the confined broker may `writev` (a plain-HTTP POST never worked on Linux); `http://[::1]` accepted on Linux. KVM: Hermes answered through the broker from Ollama; 1021 tests. Linux done; the Mac pending (#353) | — |
| [C28](C28.md) | #355, the user's direction: the code provides mechanisms, the policy file decides what is allowed, for any endpoint. Policy v2 (v1 still valid): `keys`, `add` (a key or fixed value in a header, query or path), header allow/deny lists, plain HTTP without a key to any host, limits as bounds, `mint` configured per policy, body checks by JSON pointer, WebSocket rules. Three rules stay in code: a key only where its policy says, never in cleartext over a network, an echoed key cut off and no redirect with a key. Steps C28A–C28E. Design, for review | [C27](C27.md) |
| [C28A](C28A.md) | Policy v2, the base of C28: `keys`, `add` (a key or a fixed value in a header or query, `{key:NAME}`, `|base64`), header `allow`/`deny` with v1's lists as defaults, `upstream.plainHTTP` for a keyless LAN server, limits as bounds with warnings, `koala policy convert`. v1 maps onto the same model (byte-identical requests); the engine sends additions, the echo guard covers every key. KVM: two v2 policies relayed (loopback with a key, the bridge address over plain HTTP); 1032 tests. Linux done; the Mac pending (#357) | [C28](C28.md) |
| [C28B](C28B.md) | `mint` in a v2 policy (kind `github-app`): the token request, its answer fields and reserved paths come from the file; `{mint:NAME}` places the token. v1 GitHub App policies are the same minter and now convert. Template format 2 with `options` (where `--app-id`, `--installation-id`, `--repo` go); the `github` template is format 2, v2. KVM: a VM relayed with a token minted from a pinned stand-in under `/api/v3`, the token path refused; 1041 tests. Linux done; the Mac pending | [C28A](C28A.md) |
| [C28F](C28F.md) | Version 2 only, the user's call (no users yet): v1 policies and format 1 templates removed (`parseV1`, auth schemes, `v1Mints`, `policy convert`); the five format 1 templates are format 2, v2, placing keys as before; `policy upgrade` moves a v1 policy made from a template; the manager serves a stored policy it can't parse; template KEY and usage from the template; `policy list --json` lists every credential. KVM: the user's `fs-openai` upgraded, openai (local, no key) and telegram (path key) relayed; 1042 tests. Linux done; the Mac pending | [C28B](C28B.md) |
| [C29](C29.md) | Findings from the C27–C28F Mac checks and the demos (#365): the Mac relay names neutral `accept-encoding`/`accept-language` and adds no cache header; `policy inspect` wraps beside its label (`allows`, `body` in MiB); one spelling of the key (`header authorization: Bearer`, `<key bot>` in paths); a missing policy is one line, and `enable`/`disable` of one no longer records it; `policy check` keeps the fix command whole; the plan drops empty and unused parameters; quiet reattach; readable `koala events`; `koala cp` on a terminal. 1045 tests; KVM with the real binary. Linux done; the Mac pending | [C28F](C28F.md) |
| [C30](C30.md) | `koala policy suggest` asks only when stdin is a terminal too (#378, D19D finding 1): with stdin redirected it lists, says nothing was changed and exits, instead of waiting on `/dev/tty`. 1046 tests; KVM with the real binary. Linux done; the Mac pending | [C29](C29.md) |
| [C32](C32.md) | CLI findings from the tutorials and the C29 check (#387): `execution cancel` works before a job starts and `--wait` returns once its VM is gone; a refused share, a full guest disk and stop/rm of a job's VM say why and what to run; profile defaults in `create`; tables for `policy status` (every refusal counted) and `volume list`; inspect, logs, templates, events and policy text. 1053 tests; KVM with the real binary; T1, T3, T7 pass. Linux done; the Mac pending | [C30](C30.md) |
| [C32A](C32A.md) | C32's wrapping keeps commands whole (`Fix:`/`See:` on their own line, the plan's command after `in the VM:`, `6144 MiB` together) and `koala cp`'s error starts on a cleared line (#388 A, B). 1057 tests; KVM with the real binary. Linux done; the Mac pending | [C32](C32.md) |
| [C33](C33.md) | `koala run` reports a job that fails before its command (#379, #350's wait): one line and exit 1 at once, the VM's own code (`BOOT_FAILED`) on the job, `execution inspect` answers from the job; `FROM scratch` images boot (the readiness script makes `/etc`). 1055 tests; KVM: hello-world runs, an arm64 image fails in 1.8 s. Linux done; the Mac pending | [C32](C32.md) |
| [C34](C34.md) | Two broker grants that set the same guest variable are refused (#366, the user: refuse at create): the broker's attach refuses with both names and the variable; `koala create`/`update` refuse first, in one line; a network refusal's reason reaches `koala start --wait`. 1056 tests; KVM with the real binary. Linux done; the Mac pending | [C33](C33.md) |
| [C35](C35.md) | rc.2's small fixes: `koala --help` leads with AI agents (#347); a start refused by a damaged, missing, untrusted or incompatible runtime says so (#320; no repair command yet, #398). 1059 tests; KVM: a kernel byte flipped and restored. Linux done; the Mac pending | [C34](C34.md) |
| [C36](C36.md) | `koala system install` checks the installed runtime's files and pulls a damaged one again; the importer replaces a damaged bundle from the verified release; `create` and `start` on a damaged runtime name `Fix: koala system install` (#398). Complete on Linux (KVM); Mac check filed | [C35](C35.md), [C26](C26.md) |
| [C36A](C36A.md) | The repair's refusal with VMs running says why and gives `Fix: koala system install --stop-vms`; install and uninstall errors wrap within 100 columns (the Mac's suggestion, #405). Complete on Linux (KVM); Mac check filed | [C36](C36.md) |
| [C38](C38.md) | A missed wake signal no longer leaves every VM connection refused: after 60 s of awake time without one, the host route monitor rescans and sessions resume; a late wake is still a wake; a slow route event is logged; every `manager.log` line carries its UTC time (#217). Complete on the Mac (a real lid cycle); Linux check pending | [S01C1](S01C1.md), [L06E](L06E.md) |
| [C39](C39.md) | `koala … \| head` no longer crashes: every CLI write goes through `OutputWriter`; a closed reader ends koala quietly with 141, another write failure says why (#415). Complete on Linux (KVM); Mac check filed | [L01C4](L01C4.md) |
| [C40](C40.md) | A journal `execution-started` that arrives after the direct response stored the result is the same start, not a refusal that stopped the run's journal and failed every later exec with 429 (#423). Complete on both platforms; also fixes #279 | [W01A](W01A.md), [W01D](W01D.md) |
| [C41](C41.md) | A job or VM uses a cached image without asking the registry (the user: as `docker run`; `koala image pull` refreshes a tag); a failed pull says why in the manager's log; the hint no longer asks whether the image is for this computer (#424). Complete on both platforms | [W07B1](W07B1.md), [S04A2B1](S04A2B1.md), [C33](C33.md) |
| [C41A](C41A.md) | C41 follow-ups from the Linux review: a cached image is kept for the operation only when it fits the spec, and a 401 log line says the image may not exist. Complete (Mac); Linux check pending (#414) | [C41](C41.md) |
| [C42](C42.md) | The manager logs the `ManagerError` behind every exec `GUEST_UNAVAILABLE`, and execs sent at once no longer get it when one ingest overtakes another (#426). Complete on Linux (KVM); Mac check filed | [C20](C20.md) |
| [C43A](C43A.md) | C43's journal release on APFS (#437): releases start at the file system's first data and keep the last 64 KiB, and the reader skips zeros APFS refilled; C43 as merged broke every Mac VM's journal within a few execs. Mac: 966 tests, 10,000 of 10,000 execs at 8 at a time, rate held 93%, at most 1.1 MB allocated. Complete (Mac); Linux check pending | [C43](C43.md) |
| [C43B](C43B.md) | C43A's journal tests build on Linux: `SEEK_DATA` through `firstData`, `SEEK_HOLE` as a per-platform constant (found in Linux's check of #447). Complete on Linux; Mac check on the pull request | [C43A](C43A.md) |
| [C43](C43.md) | A VM's run journal no longer fills: the manager releases the journal blocks it has stored, so a run takes any number of execs, and a start that can't be journaled fails at once instead of hanging (#427). Complete on Linux (KVM); Mac check filed | [C42](C42.md), [C15](C15.md), [L10C](L10C.md) |
| [C44](C44.md) | Execs no longer slow down as a run's execution count grows: a logs request and the log ingestor look up one execution's streams through the index, not every stream of the run (#435). Complete on Linux (KVM); Mac check filed | [C43](C43.md), [W08B1](W08B1.md) |
| [C45](C45.md) | Execs sent many at once no longer fail on a worker socket's full queue: the sockets listen with `SOMAXCONN`, a connect that wasn't accepted is retried for about a second, and a start without a receipt is logged with its cause (#441). Complete on Linux (KVM); Mac check filed | [C42](C42.md), [W01A](W01A.md) |
| [C46](C46.md) | A run's executions all end when it does: every confirmed termination closes the open ones `lost`, startup closes those earlier managers left (#422; 12 on the Mac), a worker's `stopped` stays confirmed when its journal can't be read, and an exec refused for that says to restart the VM (#451). Mac: 973 tests, mutation-checked; real VM stop and broken-journal checks. Linux KVM check pending. | [S04A2A](S04A2A.md), [C43A](C43A.md) |
| [C49](C49.md) | An attach refused for an unreadable journal stops at once and says why (#452): the refusal names the journal and isn't retryable; the client keeps `retryable`; the CLI stops at a non-retryable refusal. Mac 974; real VM: one line in 0 s instead of ~60 over 60 s. Linux KVM check pending. | [C46](C46.md), [W09A1](W09A1.md) |
| [C50](C50.md) | The API server never schedules on its event loops after they stop (#450): a gate every Swift task goes through; a stop drains requests up to 2 s, then fails what still waits while the loops run. Reproduced in SwiftNIO strict mode; Mac 970, mutation-checked; real manager: 23 stops, 0 messages. Linux check pending. | [C02A](C02A.md), [W08B1](W08B1.md), [W09A1](W09A1.md) |
| [C47](C47.md) | Network diagnostics files are kept only when they say something, and expire (#421): a clean close removes its helper's stderr file; startup removes kept ones older than the log retention. Mac 970, mutation-checked; real VM: 1,364 old files removed at start, a run leaves none. Linux KVM check pending. | [S01B2A](S01B2A.md) |
| [C48](C48.md) | The concurrent-flush test waits for the flush it races instead of 100 ms (#436): a test race, not a product bug; reproduced with a 150 ms start delay; still catches a broken flush order. Mac 966. Linux check pending. | [C19](C19.md) |
| [C51](C51.md) | `image prune` can remove images only ended operations still reference (#433): an ended operation's reference no longer protects; running operations, VMs, rollbacks and a missing operation still do. Mac 967, mutation-checked; this Mac's store copy: +6 prunable images (~12 GB), fs-trial's kept. Linux check pending. | [W01F](W01F.md) |
| [C64](C64.md) | Disks and shares are recognised without the device number (#521): a disk by inode and birth time on the storage root's filesystem, a share grant by inode and folder birth time (state v13; older grants by inode and path); the launch error names the disk and the reason. KVM: device numbers moved in a real store; rc.4 refuses, C64 starts and deletes. Linux 1208; Mac PASS (#525). | [C61](C61.md) |
| [C66](C66.md) | `koala template update` fetches over https on Linux (#519): Koala's Linux HTTP client (system trust, loopback-only http, HTTPS_PROXY, no redirects, bounded, Ctrl-C), readable connect failures, and the .deb Depends on ca-certificates. KVM host and clean Ubuntu containers: the real tap downloads and verifies. Linux 1207; Mac PASS (#526). | [W15](W15.md), [L06D3b](L06D3b.md) |
| [C62](C62.md) | `koala rm` on a VM that isn't stopped says what to do (#496), not a bare 409: what it is, "nothing was changed", and a fix the manager accepts in that state (starting, running, degraded, stopping, termination unknown, deleting). KVM: each state read as a user would. Linux 1174; Mac check pending. | [C32](C32.md) |
| [C63](C63.md) | A suspend or route change no longer kills the network helper: a `counters` report that crosses it is skipped like a flow event (#522, 0.1.0 blocker); and one reader of a session's lifecycle at a time, keeping a part-read line (found on KVM). KVM: 2000 route revisions, 0 violations. Linux 1202; Mac PASS (#524). | [W17](W17.md), [S01C3](S01C3.md) |
| [C61](C61.md) | Removing a VM whose disk file is already gone finishes (#488): nothing at the path → the deletion is recorded, with a manager.log line; a different file or a link is still refused. KVM: a stuck `Deleting` VM finishes on start. Linux 1169; Mac PASS. | [C59](C59.md) |
| [C60](C60.md) | A VM being deleted doesn't keep the manager from stopping (#489): one live-VM rule (`VMLiveness`) for `system stop`, its wait and the installer; `Deleting` has no worker. KVM: with a stuck `Deleting` VM, stop and install go ahead. Linux 1169; Mac PASS. | — |
| [C57](C57.md) | manager.log says why a network helper's diagnostics file was kept (#472): `network helper for run R ended by signal 9…; kept its diagnostics file F`; the helper's own words escaped (C0, C1, separators, bidi). KVM: a `kill -9`'d helper's line and file. Linux 1123; Mac check pending. | [C47](C47.md) |
| [C59](C59.md) | A deleted VM leaves no empty storage folder (#480): the deletion removes `vms/ID`; the start-up reconcile removes empty folders no live disk uses. KVM on this host: 184 empty folders cleared, the live VM's kept; create → rm leaves none. Linux 1122; Mac check pending. | — |
| [C58](C58.md) | The silent-guest statistics test doesn't depend on a loaded host's speed (#477): its 2 s bound becomes 15 s, still far below the 30 s call it must not wait for. A 20 s-deadline mutant fails it. Linux 1121; Mac check pending. | [C55](C55.md) |
| [C56](C56.md) | An image reference with a tag and a digest is the digest's (#432): `name:tag@sha256:…` pulls by the digest, as in Docker. KVM: create, start, exec from `alpine:3@sha256:…` (rc.2: `IMAGE_PREPARATION_FAILED`). Linux 1122; Mac check pending. | — |
| [C54](C54.md) | A lean guest's resolver and hostname files are readable by every user (#470): `koala_ensure` makes a regular file `0644` when it isn't (an image may ship them `0700`), and touches a `0644` file not at all (an overlay copy-up). KVM: `curlimages/curl` as its own user resolves and fetches, including a VM first booted on rc.2. Linux 1115; Mac check pending. | [C15A](C15A.md), [C33](C33.md) |
| [C53](C53.md) | Per-exec and per-tick queries don't scan the store's history (#466): state v12 adds four indexes and `audit_pending` (filled by triggers, drained by `projectAudit`); a VM's monitor and every exec read one run's recovery item. KVM, this host's 66.8k-exec store: 4-VM exec median 314 ms against 1-VM 321 ms (`main`: 1,152 against 607). Linux 1119; Mac check pending. | [W08A3](W08A3.md), [C44](C44.md) |
| [C52](C52.md) | A journal read overtaken by another request's release reads its boundary again: from the new boundary when it moved, nothing when the store holds the records, a fault when it didn't move (#463). Complete on Linux (KVM); Mac check on the pull request | [C43](C43.md), [C43A](C43A.md), [C42](C42.md) |
| [C55](C55.md) | Two timing tests don't depend on how fast a loaded host schedules them (#474): `connect` takes its retry window as a parameter (default unchanged); the slow-delivery test waits for its warning, not a fixed 400 ms. A simulated late scheduler fails the old tests as on the Mac and passes the new. Linux; Mac check pending. | [C45](C45.md), [C38](C38.md) |
| [C37](C37.md) | `koala operation inspect ID [--wait]`; without `--wait` the accepted line says how to follow it; a name whose create is running or failed says so instead of a bare 404; `events` names a failed create (#412, #413). Complete on Linux (KVM); Mac check filed | [C32](C32.md), [C36](C36.md) |
| [C31](C31.md) | `koala exec`, `run` and `attach` print only the command's output in a terminal, plus one line when it fails; `run --detach` prints `started; follow it with: koala attach ID`; piped output unchanged for scripts (the user, #383); tutorials updated (Complete on the Mac 2026-11-06; Linux pending) | — |
| [F06A](F06A.md) | Private issue #38 (found in L03B): F06's runner wrote network policy schema 1, which `koala-net` refuses since S01A1 (v2), so `test-f06.sh` could not pass; now schema 2: 31/31 checks, 29/29 probes on the Mac (Complete 2026-10-21) | [F06](F06.md), [S01A1](S01A1.md) |
| [R01D](R01D.md) | Private issue #84 (found in L05C's review): `build-runtime.sh` ran the licence step before `provenance.json` existed, so a fresh build stopped there; now provenance first. A fresh build passes the licence step and the R01A validator (Complete 2026-10-22) | [R01A](R01A.md), [R01B](R01B.md) |
| [W09B2A](W09B2A.md) | Issue #125 (found by L08B): W09B2's validator and `docs/journeys.md` still expected a `Degraded` VM after a manager restart; since C09F1 the network is rebuilt and the VM stays `Running` on its port | [W09B2](W09B2.md), [C09F1](C09F1.md) |
| [S01B2A1](S01B2A1.md) | Issue #129 (found by L08C1): S01B2A's validator and `docs/api.md` still expected a manager restart to degrade the VM; since C09F1 the network is rebuilt, the VM stays `Running`, and only the helper loss is `vm.degraded` | [S01B2A](S01B2A.md), [C09F1](C09F1.md) |
| [W13](W13.md) | Stopping a lean VM signals its workload first (SIGTERM, up to 10 s, then the stop), as `design.md` specifies; found by D07a (Complete 2026-10-14) | — |
| [W10](W10.md) | Agent-ready VMs (M3): the D06 gaps. [W10A](W10A.md) named image users and HOME (Complete 2026-10-13); [W10D](W10D.md) the primary monitor no longer refuses stop/exec (Complete 2026-10-13); [W10C](W10C.md) memory-pressure admission reads the live level (Complete 2026-10-13); [W10B](W10B.md) failed starts say why (Complete 2026-10-13); [W10E](W10E.md) serial output of short runs captured (Complete 2026-10-13); the Hermes guide update done in [B01A3](B01A3.md); [C09F1](C09F1.md) a manager crash no longer takes a running VM's network down (Complete 2026-10-13); [C09F2](C09F2.md) S02B4's orphan not reproduced; regression added (Complete 2026-10-13). **M3 is complete** (target 2026-10-23); W10 Complete 2026-10-13. Follow-up: network refusals (`GRANT_REQUIRED`, `NETWORK_UNAVAILABLE`) should carry W10B's `result.reason` | [D06](D06.md) |

## 6 — Linux host (ADR 0006)

**Accepted 2026-10-20** (D1–D7 as proposed). [ADR 0006](../decisions/0006-linux-host.md)
makes Koala run on Linux (KVM through Cloud Hypervisor) with the same CLI,
API, VM spec and security claims; the [Linux host design](../linux-host.md)
holds the mechanism. It amends R01, R18, R26 and R31, on `main` since the
merge. Per D1,
L01 ran first; D1 was changed on 2026-10-21 (user), so L02 onward run now, on `dev/linux`, alongside v0.1; v0.1's scope and
gates do not change.

All phase L work happens on the branch `dev/linux` (user, 2026-10-20), through
pull requests into it. It merged into `main` on 2026-10-26 (#204), after L08
was closed on the user's decision, for 0.1.0-preview.15 ([R02U](R02U.md)).

| Task | Outcome | Depends on |
| --- | --- | --- |
| [L01](L01.md) | Linux build and portability layer (no behavior change on macOS) | None |
| [L02](L02.md) | Feasibility: Cloud Hypervisor boot of the lean and full runtime | ADR 0006 accepted, KVM host |
| [L03](L03.md) | Feasibility: rootless guest networking through `koala-net` | [L02](L02.md) |
| [L04](L04.md) | Feasibility: per-run confinement (Landlock, seccomp, cgroup) | [L02](L02.md) |
| [L05](L05.md) | Signed runtime bundles for Linux hosts | [L02](L02.md), [L04](L04.md) |
| [L06](L06.md) | Linux platform adapters (install, secrets, storage, resources, observers) | [L01](L01.md) |
| [L07](L07.md) | Production Cloud Hypervisor worker | [L03](L03.md), [L04](L04.md), [L05](L05.md), [L06](L06.md) |
| [L08](L08.md) | Linux parity gate: existing suites unchanged on Linux (complete 2026-10-26, on the user's decision; S01C3 blocked on the user) | [L07](L07.md) |
| [L09](L09.md) | Linux distribution; [L09L](L09L.md) checks an upgrade from a published `.deb` (preview.14 → preview.15: 24/24) | [L08](L08.md) |
| [L10](L10.md) | Fixes from the 2026-10-25 security review: [L10A](L10A.md) Unix connects and nested namespaces, [L10B](L10B.md) the AppArmor profile names only the package's `koala-confine`, [L10C](L10C.md)–[L10G](L10G.md) the medium and low findings, [L10H](L10H.md) 0.1.0-preview.14 | [L09](L09.md) |
| [L11](L11.md) | W08D's audit trail on a KVM Linux host (#221): 47/47 through the installed manager, including a `koala system install` upgrade and the journal read as the user. Found and fixed: every journal line was empty (a Swift String passed to `%s`). Complete | [W08D](W08D.md), [L08](L08.md) |
| [L11A](L11A.md) | Only audit lines carry the `koala-audit` tag on Linux (#221, option 2): each line is the sink's own syslog datagram to `/dev/log`, and `openlog` is no longer called, so libdispatch's lines keep the manager's name. 51/51 on KVM; rsyslog-only host 5/5. Complete | [L11](L11.md) |
| [L12](L12.md) | W17's `koala stats` on a KVM Linux host (#226): 42/42 on #228's head after two findings fixed there (counters before `closed`; Apple's process named on Linux). Complete | [W17](W17.md), [L08](L08.md) |
| [L12A](L12A.md) | `koala stats` on Linux measures Koala's own processes (from `/proc`) and the VM itself (`usage.vm`: Cloud Hypervisor and virtiofsd), #226's two parts. The session helper is measured with its `koala-confine` supervisor (found in Test). W17 Linux 49/49 on KVM. Complete; the Mac's run on #226 found macOS unchanged (AC5) | [W17](W17.md), [L12](L12.md), [L07G1](L07G1.md) |
| [L12B](L12B.md) | A failed network rebuild never ends the worker (#226): any non-`WorkerError` from a backend's `reattachNetwork` becomes `WorkerError.backend`, so the VM stays running (Degraded). The real reattach passes on KVM. Complete | C09F1, [L07](L07.md) |
| [L12C](L12C.md) | L07D's lean check reads the console from the serial output: since L10E the relay releases `console.log`'s copied blocks, so the early lines were zeros. `test-l07d.sh` 7/7 on KVM. Complete | [L07D](L07D.md), [L10E](L10E.md) |
| [L13](L13.md) | W18's `koala system info` on a KVM Linux host (#221): 33/33, with journald stopped (5 lines dropped and counted, none after it came back); W17 42/42 and W08D 51/51 on the same tree (a validator race fixed). Complete | [W18](W18.md), [L11A](L11A.md) |
| [L14](L14.md) | preview.16's Linux half from `64cbf27`: packaging 9/9, `test-l09e` 25/25, the upgrade from preview.15 24/24, the clean machine 17/17 (now with `koala stats` and `system info` on the published runtime). Complete; publishing is the user's | R02U, [L13](L13.md) |
| [L15A](L15A.md) | #245 part 2: the release-download bound tests allow for Linux's socket buffers (the fake counts what the kernel took, up to `tcp_rmem` + `tcp_wmem`; the Mac's Docker failure was 158 pieces, its 10 MiB of buffers). Test code only. Under load 20/20; with the client's limits deleted, all three fail | [S02A2B1](S02A2B1.md), [L05A](L05A.md) |
| [L15B](L15B.md) | #245 part 1: B01F2's refusals across the broker's planned restart, on KVM (`scripts/test-b01f2-linux.sh`, the installed manager, the confined broker, a lean VM): kept, in order, through a restart Koala chooses; gone after a kill. Harness only, no product code | [B01F2](B01F2.md), [L06D3c](L06D3c.md), [L07G3](L07G3.md) |
| [L16](L16.md) | #257: S04B's endurance campaign on KVM. The 8-hour run (241/5, 242/4 re-validated) and selected scenarios since (the user's choice): 60 fault scenarios and 110 restarts, the last 20 on main's code 127/0. Found #270 (C18), #271 (L17), #272 (C19), #282 (C21), #284 (C23) and #279 (C20's diagnostics; not reproduced, open as a watch item, not blocking: the user). Complete | [S04B](S04B.md), [C15](C15.md), [L07G3](L07G3.md) |
| [L10G1](L10G1.md) | L9 (#251), macOS: a VM's share can no longer reach Koala's install root: `manager.json`, `versions/` (the manager's binary; a guest replaced it before the fix), `downloads/`, `logs/`, `install-state.json`. Real VMs 10/10 before and after; 832 tests. Complete | [L08F1](L08F1.md), [L10G](L10G.md) |
| [L10G2](L10G2.md) | L10 (#251), macOS: `koala system uninstall --purge --yes` also deletes the broker's API keys (`dev.koala.broker-credential.v1`) from the login keychain; the plan line and the guide say so. A test on a temporary keychain fails before and passes after; 833 tests. Complete | [R02D](R02D.md), [L10G](L10G.md) |
| [L10G3](L10G3.md) | L13 (#251), macOS: can a guest leave setuid files on the Mac through a share? No: on a real VM, `chmod` 4755/2755/6755, a file created 6755 and `chown` to root all end as 0755, owned by the user (VZ drops the bits). Probe kept as the check; no code change. Complete | [L07E2](L07E2.md), [L10G](L10G.md) |
| [L17](L17.md) | #271 (found by L16): a Linux logout without linger left every VM `TerminationUnknown` (the runtime root went with `/run/user/UID`), refused by `start` and `rm`. A bound run without its directory is now absent once no process has its worker's start identity; its hypervisor is reaped first; a live worker keeps it uncertain; macOS unchanged. KVM: L16's logout campaign passes | [S04A1](S04A1.md), [L07G1](L07G1.md) |
| [MAC01](MAC01.md) | macOS harnesses for the Linux session's shared fixes: `test-c15-mac.sh` (C15/C15A: an upgrade from preview.16, the resolver and hostname at boot, a full disk; 19 checks) and `test-c18-c19-mac.sh` (C18's run directories, C19's 60 short commands; 11 checks), each with a development manager, preview.16 then this build. Complete | [C15](C15.md), [C15A](C15A.md), [C18](C18.md), [C19](C19.md) |
| [MAC02](MAC02.md) | A macOS harness for C21 and C23 on a full VM (`test-c21-c23-mac.sh`): unsynced writes survive `koala stop` (3 rounds), no `/.dockerenv`; a guest's own failing unit still starts; a failing `koala-network.service` fails `BOOT_FAILED` with the reason. 11/11 on `main` `d15a13a`. Complete | [C21](C21.md), [C23](C23.md), [MAC01](MAC01.md) |
| [MAC03](MAC03.md) | The release tests' TLS helper stops without hanging the suite on macOS: `TLSServer.stop()` waited in `Process.waitUntilExit()` after the server had exited, stopping 3 of 6 full runs; now a bounded wait (`isRunning`, `waitpid` `WNOHANG`). Test code only; 50/50 and 3 full runs. Complete | — |
| [MAC04](MAC04.md) | W08C's validator expected the job's audit events to be pruned with its logs after the hour; since W08D1 audit rows follow `audit.retentionDays`. Now it checks they are still served (no `event-gap`, same sequences). A real W08C run on `main` `b728041`: 775 checks. Test code only. Complete | [W08C](W08C.md), [W08D1](W08D1.md) |
| [MAC05](MAC05.md) | C25's `--wait` on macOS (#311): `test-c25-mac.sh` times ten lean `start --wait`/`stop --wait` with release CLIs before and after C25 on one manager. Starts 1.89 → 1.39 s (median), stops 344 → 114 ms, starts at most 124 ms after `vm.started`; `swift test` 868. Test code only. Complete | [C25](C25.md) |
| [MAC06](MAC06.md) | The Mac runtime rebuilt from `main` `0ecab8a` with C23's packer (#294; R05A step 0): R01A validator 15/15, no `/.dockerenv` (the 2026-10-06 root had it), digests recorded as R05A's baseline. F1: the lean ext4 images aren't reproducible; the maintainer kept preview.11's Mac runtime for preview.17 (R05B brings the new one). Complete | [C23](C23.md), [R01A](R01A.md), [R05A](R05A.md) |
| [MAC07](MAC07.md) | C26's remembered runtime verification on macOS (#315): `test-c26-mac.sh`, the old and new manager on one state. Warm starts: full 4.33 → 0.96 s, lean 1.41 → 0.79 s (medians); `verified/` 0700, records 0600; a byte changed in place is refused, restored it starts. `swift test` 873. F1: the refusal's reason is generic. Test code only. Complete | [C26](C26.md), [MAC05](MAC05.md) |
| [MAC08](MAC08.md) | R05B1 on the Mac (#322): our own arm64 lean kernel, Linux 6.18.60 built Kata's way (`build-lean-kernel.sh arm64`, Kata's arm64 fragments, `kernel-lean-arm64.fragment` with the full kernel's mitigations and hardening; every fragment option checked). Reproducible `d3e12c72…`. On VZ vs Kata's 6.12: start 676 vs 702 ms (p50), kernel boot 94 vs 127 ms, functional pass; cache higher from 6.18's readahead (R05B2). Wired into `build-runtime.sh` (R01A 15/15). Complete | [R05B](R05B.md), [L18](L18.md), [MAC06](MAC06.md) |
| [MAC09](MAC09.md) | R05B2 on the Mac (#322): `koala-init` on Virtualization.framework. `VZWorkerMachine` uses the shared command line; the Mac's build writes `koala-init` into Apple's `vminit` image and declares protocol 1.1 (R01A 18/18). On VZ: lean readahead 8,192 → 128 KB, cache 127 → 51 MiB; full boots through it with Docker; a 1.0 runtime unchanged; `swift test` 879. Complete | [R05B2](R05B2.md), [MAC08](MAC08.md) |
| [MAC10](MAC10.md) | R05B4A on the Mac (#322): `ext4_normalize.py` on the Mac's four images in `build-runtime.sh` (the pinned Ubuntu image as the e2fsprogs runner). Two builds, the second without Docker's cache: every output byte-identical (lean init `d3d6fc72…`, full root `755ee6f0…`); boots lean and full on VZ (20/20). Closes MAC06's F1 for the Mac. Complete | [R05B4A](R05B4A.md), [MAC06](MAC06.md), [MAC09](MAC09.md) |
| [MAC11](MAC11.md) | R05B3 on the Mac (#322): the full kernel moves to Linux 6.18.60 (`prepare-f08-kernel.sh`, containerization's `config-arm64`), with 58 required mitigation, hardening and Docker options checked in the built config. Reproducible `d6e8ac11…` (F08's pins moved with it). None of 6.18.5's options lost; on VZ 20/20, full start 913 vs 896 ms p50. Complete | [R05B3](R05B3.md), [MAC09](MAC09.md) |
| [MAC13](MAC13.md) | The Mac runtime for 0.1.0-rc.1 (#294): `0.1.0-macos-arm64.1` built from `main` `6cfca7d` (R01A 18/18, reproduces MAC10/MAC11), Mac suites 20/20, 11/11, S04A2A 367/367; signed by the maintainer (`koala-release-1`), published `sha256:6226cf0c…`, pulled back identical. Complete | [MAC08](MAC08.md)–[MAC11](MAC11.md), [R05B4B](R05B4B.md) |
| [MAC14](MAC14.md) | Mac builds on Xcode 27.2 / Swift 6.4.2 (#445): the Mac pin moves there; packaging builds with SwiftPM's `native` build system, since the new default can't link `koala` and grows the sandboxed broker 1.2 → 10.8 MB; packaging refuses a broker with SwiftNIO in it; one fixture expression split. 963 tests; packaged build installs and runs a VM; every binary the same size as rc.2's or smaller. Complete (Mac) | [F01](F01.md), [R02A](R02A.md) |
| [MAC15](MAC15.md) | `template update` says which way a skipped template's format differs (#492 item 3): "written for an older koala … built-in vN is used" or "written for a newer koala … upgrade koala"; format constants shared with the parsers. Complete (Mac and Linux PASS, #506) | [W15](W15.md) |
| [MAC16](MAC16.md) | Chunked file reads don't keep every chunk (#507): hashing a prepared root disk took the manager to several GB (node:22 2.8 GB; 7.5 GB on the fresh Mac); `FileChunks` reads each chunk in its own autorelease pool. Mac and Linux PASS (#508) | — |
| [MAC17](MAC17.md) | W19B follow-ups (#485): koala-net says a refusal on stderr before its lifecycle closes; the platform checks run the public suffix table check, and every constant is compared; the hint names the refused suffix; inspect shows a stored spec's parser refusal. Mac and Linux PASS (#510) | — |
| [MAC18](MAC18.md) | The broker channel's loss test on Darwin (#491): not a timing flake; a Darwin datagram pair never wakes a blocked read on the peer's close, so the test now blocks the reader first and checks that `Connect` refuses at once. Mac and Linux PASS (#511) | — |
| [MAC19](MAC19.md) | `koala stop` on a VM in transition (#501): one line with what it is doing and what to run, not a bare 409; with `--wait`, a stop already under way is waited for. `--json` unchanged | — |

## Requirement traceability

The rows below identify owning work, not proof of completion. Each task must link actual evidence before closing. R05, R10, R11 and R13 are future capabilities: their v0.1 work is limited to reviewed extension contracts. R36/R38 enforce deferrals. R39 applies to every task.

| Requirement | Tasks |
| --- | --- |
| R01 | [F01](F01.md), [F02](F02.md), [C07](C07.md) |
| R02 | [W09](W09.md), [R04](R04.md) |
| R03 | [F08](F08.md), [W01](W01.md), [W03](W03.md), [W09](W09.md), [S03](S03.md), [R04](R04.md) |
| R04 | [F10](F10.md), [C02](C02.md), [W02](W02.md), [W07](W07.md), [W09](W09.md), [R02](R02.md), [R04](R04.md) |
| R05 | [F10](F10.md) |
| R06 | [F04](F04.md), [F07](F07.md), [F11](F11.md), [C08](C08.md), [S04](S04.md), [R03](R03.md) |
| R07 | [F02](F02.md), [F05](F05.md), [F07](F07.md), [F11](F11.md), [C04](C04.md), [R03](R03.md) |
| R08 | [F06](F06.md), [F09](F09.md), [S02](S02.md) |
| R09 | [F04](F04.md), [F05](F05.md), [F07](F07.md), [F11](F11.md), [C05](C05.md), [C08](C08.md), [S04](S04.md), [R03](R03.md) |
| R10 | [F10](F10.md), [C10](C10.md) |
| R11 | [F10](F10.md), [C10](C10.md) |
| R12 | [F11](F11.md), [R04](R04.md) |
| R13 | [F10](F10.md) |
| R14 | [F02](F02.md), [C07](C07.md) |
| R15 | [F02](F02.md), [F08](F08.md), [C03](C03.md), [C04](C04.md), [R01](R01.md) |
| R16 | [F06](F06.md), [C06](C06.md), [S01](S01.md) |
| R17 | [F06](F06.md), [F09](F09.md), [C02](C02.md), [C03](C03.md), [W05](W05.md), [W06](W06.md), [S01](S01.md), [S02](S02.md), [S03](S03.md) |
| R18 | [F01](F01.md) |
| R19 | [F01](F01.md), [F07](F07.md), [F09](F09.md), [F10](F10.md), [C06](C06.md), [R02](R02.md) |
| R20 | [F05](F05.md), [C01](C01.md), [C05](C05.md), [C09](C09.md), [W03](W03.md), [W08](W08.md), [W09](W09.md), [S04](S04.md) |
| R21 | [F03](F03.md), [F08](F08.md), [C01](C01.md), [C05](C05.md), [C07](C07.md), [C09](C09.md), [C10](C10.md), [W01](W01.md), [W07](W07.md), [S04](S04.md), [R02](R02.md) |
| R22 | [F02](F02.md), [F08](F08.md), [C07](C07.md), [W01](W01.md), [W02](W02.md), [W03](W03.md), [W08](W08.md), [W09](W09.md) |
| R23 | [F05](F05.md), [C01](C01.md), [C05](C05.md), [W09](W09.md), [S04](S04.md) |
| R24 | [W04](W04.md), [W09](W09.md) |
| R25 | [F09](F09.md), [W05](W05.md), [W09](W09.md) |
| R26 | [F01](F01.md), [C03](C03.md), [R01](R01.md) |
| R27 | [F03](F03.md), [F06](F06.md), [F09](F09.md), [C02](C02.md), [C04](C04.md), [C06](C06.md), [C09](C09.md), [W04](W04.md), [W05](W05.md), [W06](W06.md), [S01](S01.md), [S02](S02.md), [S03](S03.md), [R02](R02.md) |
| R28 | [F06](F06.md), [C06](C06.md), [S01](S01.md), [S03](S03.md) |
| R29 | [F06](F06.md), [C06](C06.md), [S01](S01.md), [S02](S02.md) |
| R30 | [F06](F06.md), [S01](S01.md) |
| R31 | [F01](F01.md), [C07](C07.md), [R02](R02.md) |
| R32 | [F08](F08.md), [C03](C03.md), [C04](C04.md), [W06](W06.md), [R01](R01.md) |
| R33 | [F04](F04.md), [F05](F05.md), [F07](F07.md), [F11](F11.md), [C05](C05.md), [C06](C06.md), [C08](C08.md), [W03](W03.md), [S04](S04.md), [R03](R03.md) |
| R34 | [F03](F03.md), [C01](C01.md), [C02](C02.md), [C08](C08.md), [C09](C09.md), [C10](C10.md), [W07](W07.md), [W08](W08.md), [W09](W09.md), [S04](S04.md), [R04](R04.md) |
| R35 | [F10](F10.md), [C02](C02.md), [W02](W02.md), [W07](W07.md), [W08](W08.md), [S02](S02.md), [R04](R04.md) |
| R36 | [R04](R04.md) |
| R37 | [F02](F02.md), [F08](F08.md), [F10](F10.md), [C07](C07.md), [W01](W01.md), [W07](W07.md), [R01](R01.md), [R04](R04.md) |
| R38 | [F06](F06.md), [F10](F10.md), [C06](C06.md), [W07](W07.md), [S01](S01.md), [R04](R04.md) |
| R39 | All tasks |

## Backlog planning review

Self-review of the planning artifacts checks scope, prerequisite ordering, unique IDs, requirement coverage and the presence of all five stage records. The dependency graph is acyclic, every dependency exists, and R04 transitively depends on every other task. These planning checks do not establish implementation behavior; completed tasks link their own runtime evidence.
