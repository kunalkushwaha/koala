# ADR 0001 Network implementation and process placement

## Status

Accepted by the user on 2026-10-02. R19 keeps the CLI, manager and VM runtime in Swift, with an approved Go networking-backend exception. F06 passed the guest-root security feasibility gate and F07 selected one dedicated Go helper per VM as the v0.1 default. The stable provider interface remains placement-independent.

## Context

Guest-root-resistant network controls need a host-enforced packet/flow path. Implementing TCP/IP from scratch in Swift adds substantial correctness and security work. gVisor netstack provides a reusable userspace stack, but a Go runtime and per-stack state consume memory. The host process inventory must also include Apple Virtualization framework/XPC processes, whose count and attribution are measured on the target macOS build rather than assumed from Koala's executable count.

## Decision

Use a restricted Koala adapter around gVisor netstack, compiled as a Go helper, while keeping Swift VM management. Do not expose stock gvproxy's guest-facing administrative services. Authorization occurs before each actual host socket operation and uses a host-derived session identity.

If the Go backend fails the feasibility gates, review a Swift adapter around an existing C networking library with the same policy tests. A library's default NAT/loopback behavior is insufficient. A custom Swift TCP/IP stack is not the default fallback.

## Placement options

| Layout | Memory and throughput | Failure and security tradeoff |
| --- | --- | --- |
| One helper per VM | Repeats language-runtime and process baseline; natural per-VM limits | Parser/process crash affects one VM; simplest filesystem/process sandbox scope |
| One helper per user, one independent stack per VM | Shares runtime, code and allocator baseline; still pays per-stack/flow costs | One crash interrupts every attached VM; compromise exposes all network grants, though not disk or credential stores |
| Small bounded helper pool | Amortizes baseline across a limited group | Failure/compromise affects that group; requires explicit stable assignment and pool limits |

The shared mode is not a shared Ethernet bridge. Each VM retains its own connected packet socket, stack, virtual namespace, flow tables, quotas and immutable session policy. MAC/IP headers or guest payload IDs cannot select a different stack. Process failure disconnects all sessions it owns and fails closed; manager recovery must not silently change policy or attach a VM to the wrong session.

## Stable worker interface

The Swift worker depends on a `NetworkSessionProvider`, not helper process placement. Its protocol has these host-only operations:

- `OpenSession(vmId, runId, specGeneration, policyDigest, quotas)` creates an owner-bound session and returns an inherited/passed connected datagram FD plus an opaque session handle.
- `Activate(session, specGeneration)` permits guest packets only after policy validation and publishing binds succeed.
- `Observe(session)` reports counters, active flow counts, health and host-route revision.
- `SuspendEgress(session, reason)` closes/blocks flows during policy uncertainty or teardown.
- `CloseSession(session)` revokes authority, closes flows/listeners and acknowledges descriptor/resource release.

Packet FDs and lifecycle control travel over separate host-only channels. Bind a packet FD to one session for its entire lifetime; never multiplex untrusted frames using a guest-supplied VM tag. Control peers authenticate as the manager/worker through private descriptors and same-user credentials. Session IDs are stale after a run ends and cannot be reused by a later VM with the same name.

The session's user policy is supplied as a complete spec-generation snapshot. Supporting an optional live update later must be a negotiated capability, not a requirement for the base interface. Host route/interface revisions are operational observations and never override user permissions.

In per-VM mode the worker supervises its helper. In shared/pool mode the manager supervises helpers using the same crash-survival and session-cleanup rules as workers, and a worker disconnect revokes only its own session. A shared helper does not receive VM disk handles or Keychain access.

## Phase 1 selection gate

Measure idle and active memory, first-session latency, incremental memory per session, throughput/latency, flow churn, CPU, and cleanup at 1/4/8/16/32 VMs where RAM allows. Account for manager, workers, helpers and all attributable framework processes; separate shared and private memory to avoid double counting. Include full connection/buffer budgets rather than measuring only idle stacks.

Inject helper crashes, a hostile high-flow guest, quota exhaustion and malformed frames while unrelated VMs run. Verify per-session isolation, fair bounded processing and teardown with both dedicated and shared placement. Select and record a deployment default from measured results and accepted blast radius; the product API and VM configuration remain unchanged. A pool is considered only if neither extreme meets the cost/isolation target.

## Measured placement decision

F07 completed on 2026-10-02 on a 48 GB Apple-silicon Mac running macOS 26.4.1
build 25E253. The signed fixture booted real 256 MiB VZ guests at 1, 4, 8, 16
and 32 sessions for both layouts, with three repetitions at four sessions. Every
size passed the conservative configured-RAM-plus-overhead admission check. The
full report and independent 194-check validation are linked from
[`F07`](../tasks/F07.md).

At 32 sessions, dedicated helpers used 406.85 MiB idle and 622.15 MiB active
physical footprint in aggregate. The single shared helper used 22.66 MiB idle
and 43.86 MiB active. Apple Virtualization XPC processes dominated either layout
at roughly 2.8 GiB idle aggregate. Dedicated/shared request latency was
3.354/3.015 ms and measured bulk echo throughput was 461.70/486.37 Mbit/s in this
workload. These are single-host feasibility measurements, not release targets;
F11 owns final budgets and comparison conditions.

Malformed frames and one session's eight-flow quota were contained in both
layouts. Logical session close did not interrupt another stack, and every helper
and framework process was reaped at teardown. Killing a dedicated helper removed
networking from one VM. Killing the shared helper removed networking from all
three still-attached VMs while their VZ control channels remained responsive.
The shared process therefore saves substantial Go runtime memory but retains the
documented all-session failure and compromise radius.

**Decision:** v0.1 uses one dedicated network helper per VM. The 32-VM run shows
that the dedicated arrangement is feasible on the reference host, and its
one-VM failure/compromise boundary is preferable for malicious guest and agent
sandbox workloads. A bounded pool is not required. Production code continues to
depend on `NetworkSessionProvider` so a future measured product decision can add
shared or pooled placement without changing the VM or public API contract.

## Consequences

The design no longer promises a fixed number of host processes per VM. Network CPU/memory accounting reports session usage and shared baseline separately. A shared process trades a broader network failure domain for lower repeated overhead; it does not weaken per-VM destination policy when operating correctly, but its compromise impact must be acknowledged. Go is approved; record the measured placement decision before implementation proceeds beyond feasibility.
