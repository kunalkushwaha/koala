# Design review resolution

Updated 2026-10-02. This records documentation changes and validation plans, not completed runtime experiments. The project remains in requirements/design; phase-1 feasibility implementation has not started.

| Review item | Resolution | Status / evidence location |
| --- | --- | --- |
| 1. launchd lifetime | Explicit AbandonProcessGroup ownership/cleanup, Interactive ProcessType and activity/QoS policy; logout ends execution, lock does not; independent worker jobs are the fallback | Design fixed; actual launchd/session tests are a phase-1 gate in [process model](design.md#process-model-and-installation) |
| 2. Memory reclamation | Balloon in device profile 1 and guest kernel; initial target at configured RAM; long-running cache/reclamation tests; guest cooperation earns no automatic admission credit | Design fixed; measurement pending in [virtual hardware](design.md#minimal-virtual-hardware) |
| 3. Disk density | Available-space admission plus preparation/growth headroom; 1 GiB lean job disk; clone immutable preformatted ext4 templates on APFS; fallbacks and ENOSPC behavior explicit | Design fixed; phase-1 storage/density gate in [storage](design.md#guest-disk-layout) and [admission](design.md#resource-limits-and-admission) |
| 4. Network process overhead | Stable session-provider interface, dedicated/shared/pool alternatives; count attributable Apple framework processes; choose topology after measurements | [ADR 0001](decisions/0001-network-backend.md); Go approved, placement remains a phase-1 measurement |
| 5. Lifecycle gaps | Degraded and TerminationUnknown states; cancellation during create/start; automatic cleanup for failed jobs; retain leases until confirmed termination | [Lifecycle](design.md#lifecycle-state-machine), [diagram](diagrams/lifecycle.mmd), [state store](state-store.md) |
| 6. Init/systemd/Docker | Ship lean and full systemd/Docker profiles with separate kernel/storage acceptance and benchmarks | **Accepted:** [ADR 0002](decisions/0002-guest-profiles.md) |
| 7. Kernel maintenance | Explicit compatible runtime-bundle update on stopped VMs, separate from immutable base-image identity, with prior bundle retained for rollback | [Runtime maintenance](design.md#kernel-and-runtime-maintenance), [API](api.md) |
| Network authority | One spec generation; applied network and boot generations are observations of that history, with no independent policy source | [API generation contract](api.md#endpoint-contract), [schema](contracts/state.sql) |
| Imperative vs desired state | Imperative durable operations with observed state; recovery never reboots to satisfy a desired-state field | [Lifecycle](design.md#lifecycle-state-machine) |
| Strict headers | Optional lifecycle If-Match and optional idempotency; replacements retain mandatory concurrency checks; CLI handles retry keys | [API](api.md#endpoint-contract) |
| Mode naming | Canonical `job`, `service`, `environment` in API, config and CLI | [API spec](api.md#vm-specification) |
| Writable-share symlinks | Host-followed link attack documented; RO source examples; descriptor-relative no-follow host tools and adversarial fixture required | [Shares and copying](design.md#host-directory-grants-and-copying) |
| Configuration format/version | Strict versioned JSON; defaults, no interpolation, no implicit grant merging, explicit update semantics | [Configuration](configuration.md) |
| Guest protocol | Transport, version negotiation, framing, identity, operations, flow control, failure/reconnect and adversarial checks specified; upstream mapping is an explicit phase-1 task | [Guest protocol](guest-protocol.md) |
| Database schema | SQL tables, single spec authority, leases, durable cleanup, operations/results and journal deduplication; crash checkpoints documented | [State store](state-store.md), [SQL](contracts/state.sql) |
| Exec/attach sequence | Creation, attach, replay gaps, cancellation and durable result flow | [Sequence](design.md#exec-and-attach-sequence), [Mermaid](diagrams/exec-attach.mmd) |
| Serial/SSH access | Read-only bounded serial diagnostics exposed; interactive shell through exec; SSH requires explicit guest setup/publication | [Streams and console](api.md#streams-and-terminal-sessions) |
| Go language exception | Approved Go backend exception, independent from process placement | **Accepted:** [ADR 0001](decisions/0001-network-backend.md) |
| Release scope | Stopped-only policy changes and deferred VM channels; route/VPN safety remains; remove secret keyed-digest subsystem and simplify request headers | **Accepted:** [ADR 0003](decisions/0003-release-scope.md) |
| Readability | Central status/assumptions; contracts moved into focused documents; actual behavioral limits stay near their relevant operations | [Design reading guide](design.md#reading-guide) |

## Accepted product choices

1. Guest profiles: lean plus full systemd/Docker support in v0.1.
2. Network implementation: allow the Go backend exception, subject to security and performance validation.
3. Release scope: defer live user-policy replacement and peer-VM grants.

The user approved all three on 2026-10-02. Requirements, design, API, configuration and diagrams now reflect them. Helper placement follows the phase-1 benchmark. The user additionally required every implementation task to follow design → implement → test → verify → review; [development.md](development.md) and [AGENTS.md](../AGENTS.md) make that process mandatory.

## Documentation verification

All six Mermaid diagrams rendered successfully. The standalone architecture SVG/PNG was regenerated and visually inspected. Local file/section links, Markdown fences and eight JSON examples passed validation. The SQL schema loaded in SQLite with foreign-key/integrity checks; small transactions exercised deferred VM/spec references, duplicate live-run and disk-lease rejection, and the mandatory job cleanup policy. These checks validate design artifacts only; launchd, VZ, balloon, storage-pressure and guest compatibility tests remain phase-1 work.

After the approvals, repeated document/link/JSON checks and all six diagram renders passed. Verified R01–R39 coverage, removal of the live network endpoint, explicit profile selection and absence of stale pending-decision language. Self-review checked the changed requirements, ADRs, API, architecture and workflow instructions for consistency. The full-profile example now uses catalog resource defaults rather than the lean 512 MiB setting, and deferred peer grants no longer appear as supported API examples. No runtime code changed; no runtime validation is claimed.
