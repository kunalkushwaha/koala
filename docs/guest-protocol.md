# Guest control protocol v1

Status: frozen logical Koala guest-adapter contract. The
[message schema](contracts/schemas/guest-control.schema.json) and normalized
[lean](contracts/fixtures/guest/lean/transcript.jsonl) and
[full](contracts/fixtures/guest/full/transcript.jsonl) transcripts are the F10
baseline. This does not claim that Apple's `vminitd` directly implements Koala's
wire format: each runtime manifest pins the reviewed mapping to upstream
`com.apple.containerization.sandbox.v3`. The lean profile uses direct init/agent
supervision; the full profile runs the guest-control agent as a systemd service.
Both implement the same host-facing contract.

## Transport and identity

The worker initiates a Virtio socket connection to the agent's fixed guest control port, 1024, after VZ starts. This is an internal device protocol, not TCP and not a published port. One control connection is bound to one `(vmId, runId)` by the owning worker. The guest cannot choose another VM identity or open host management endpoints. A handshake echoes a fresh host nonce to distinguish stale streams; this is correlation, not attestation against guest root.

Host sends `Hello` with protocol major/minor, run ID, nonce, supported features and frame limits. Guest returns its supported version range, agent/runtime identity, feature set and nonce. Host requires the selected major, essential features and pinned compatibility manifest before reporting ready. Major mismatch or missing required features fails boot. Minor additions are negotiated; do not silently ignore unknown required fields. Guest-supplied identity/version strings are diagnostic evidence, never authority to increase grants.

**Minor versions a runtime declares** (its signed manifest's
`koalaGuestProtocol`, minimum 1.0):

| Maximum | What the runtime adds | What Koala does with it |
| --- | --- | --- |
| 1.0 | the protocol as above | boots the profile's init directly |
| 1.1 ([R05B2](tasks/R05B2.md)) | `/sbin/koala-init` in the lean init file system and the full root: it sets every virtio disk's readahead to 128 KB, then runs the init named after `--` | boots `init=/sbin/koala-init` with the real init after `--` (Cloud Hypervisor; Virtualization.framework in #322) |

A Koala that speaks only 1.0 accepts a 1.0–1.1 runtime and boots it as 1.0;
`koala-init` is then present but unused.

## Framing and flow control

Every frame has a 4-byte unsigned big-endian length followed by a 1-byte frame kind, a 4-byte unsigned stream ID, and the payload. Length counts all bytes after the prefix, so the minimum is five. Validate length before allocation. Maximum control frame is 1 MiB; data payload is at most 64 KiB; total buffering per logical stream is at most 4 MiB. Compression is disabled.

Frame kinds: `0x01` control JSON, `0x02` stdin bytes, `0x03` stdout bytes, `0x04` stderr bytes, `0x05` file bytes, `0x06` window update, `0x07` stream close. Window updates carry a 4-byte unsigned byte credit with overflow checks. Stream close is empty. Stream 0 carries connection-level control only; the host allocates other stream IDs, never reuses them on a connection, and rejects data for unallocated/closed streams. A negotiated lower limit wins. Bound total streams and aggregate buffers per VM as well as per stream.

Each JSON envelope has `type`, `requestId`, `runId`, and a typed `body`. Responses reference the request ID; events use a monotonically increasing per-run `sequence`. Integers, string lengths, enum values and nested collections have explicit schema limits. The complete generated message schema is a phase-1 artifact implementing the operation table below. Use strict decoding with unknown required types rejected. No guest message names a host executable, host signal target, arbitrary socket, credential lookup or host filesystem path.

Reserve a control queue independent of data credit so shutdown/cancel is always serviceable. Stop reading an over-budget data stream, send a bounded error, and close it; repeated framing violations mark guest control Degraded. A malicious guest can lie or become unavailable. The host still enforces network policy, guest RAM/vCPU configuration and whole-VM stop.

## Operations

| Host request | Guest reply/events | Contract |
| --- | --- | --- |
| `Prepare` | `Prepared` or typed error | Supply guest-visible disk roles, mount tags, workload settings; no arbitrary host paths. Idempotent once per run. Agent verifies required mounts before readiness. |
| `ExecStart` | `ExecStarted`, output, `ExecExited` | Host execution UUID, argv arrays, env, cwd, UID/GID, terminal options and allocated I/O streams. Same execution UUID returns its existing result within this run; never launch it twice. |
| `ExecQuery` | `ExecStatus` | Resolve uncertain start/results after reconnection using execution UUID. Unknown execution is explicit. |
| `ExecInputEOF` | acknowledgement | Close stdin without cancelling the process. |
| `ExecResize` | acknowledgement/error | PTY only; validated dimensions 1–4096 and bounded frequency. |
| `ExecSignal` | acknowledgement/error | Execution UUID and allowlisted guest signal, not a host PID. Cancellation targets the execution group/cgroup. |
| `TransferOpen` | transfer stream allocation/error | Explicit direction, guest path, entry/byte budgets, host-created transfer UUID. |
| `TransferCommit` / `TransferCancel` | checksum/manifest or cancellation result | No successful completion before the final manifest is acknowledged. |
| `CollectStats` | timestamped guest observations | Optional; label guest data separately from host measurements. |
| `Shutdown` | acknowledgement and eventual disconnect | Request shutdown with a grace period; acknowledgement does not prove termination. |
| `Ping` | `Pong` | Health/latency observation only; not evidence that the workload is progressing. |

`ExecExited` contains execution UUID, observed exit code or signal, and agent timestamps. Host records its own receive time and enforcement reason. Missing results become `lost`, never fabricated exit codes. Guest deduplication improves benign recovery but is not trusted to prove a compromised guest's actions. The worker durably records start intent before sending it and result before acknowledging ingestion. Host receipt of `Prepared` establishes guest-control readiness; service-specific health checks are separate.

### Pinned v0.1 execution-status mapping

The Containerization 0.47.0 adapter uses a runtime-installed
`koala-exec-status` wrapper because upstream sandbox v3 reports a single integer
after process termination and does not preserve the distinction between exit
`128+n` and signal `n`. The worker passes execution UUID, numeric UID/GID, cwd,
environment count, argv count, environment entries and argv as separate process
arguments. It never constructs a shell command. The wrapper clears the inherited
environment, applies the requested identity and cwd, calls `execvpe`, observes
`waitpid`, and atomically writes exactly one bounded root-owned record:

```text
v1 exit <0..255>
v1 signal <1..64>
v1 start_failed <positive errno>
```

Records live at `/var/lib/koala/executions/<execution-uuid>.result` on the
writable guest filesystem. The lean adapter invokes the wrapper through the
vminitd-managed container.

The full adapter (W01D) runs the wrapper through the F08 root-only broker,
protocol v4, so the workload shares systemd's PID, IPC, UTS and cgroup
namespaces. A control container has its own namespaces, and a process cannot
join an ancestor PID namespace. From `/host` in the per-run control container,
`koala-host-exec client-v4` sends:

- the v3 header with magic `KOA4`, the terminal flag and a secret count;
- the same length-bounded fields;
- each secret variable named by its own `KOALA_SECRET_VARIABLES`, as a
  `NAME=VALUE` entry: at most 32, each at most 64 KiB and validly named.
  Secret values never appear in any argv;
- five descriptors with `SCM_RIGHTS`: stdin, stdout, stderr, the client's
  mount namespace, and its root directory.

The broker validates the descriptors as v3 does, and requires a directory for
the root. Its child:

- in terminal mode, starts a session and takes the terminal as its
  controlling terminal;
- joins the client's mount namespace and chroots to its root, so volumes and
  shares mounted in the control container stay visible;
- executes the wrapper with only `PATH`, the secret entries and
  `KOALA_SECRET_VARIABLES` in its environment.

The client forwards HUP, INT, QUIT, TERM and USR2 as control bytes. When the
client disconnects, the broker sends the wrapper USR2, so the workload group
is killed and its result still recorded. The broker unit uses
`KillMode=process`, so restarting it does not end running executions.

The broker also serves readiness and shutdown (the legacy request), and v2/v3
for the pinned feasibility transcript.

The host adapter attaches a bounded stdin source and bounded asynchronous output
pump to the outer Containerization process. Pipe mode keeps stdout and stderr
separate. PTY mode uses one merged output channel and the terminal flag. The
status wrapper places the target in its own process group and forwards the four
allowed signals to that group before persisting the target's exact result.

For cancellation, the host identifies only the execution UUID. The worker sends
TERM to that wrapper-owned group, waits the bounded host grace period, then sends
KILL if no terminal observation arrived. Concurrent or replayed host requests
share the execution identity and cannot select a guest PID. The worker journals
the TERM/KILL sequence without argv or environment data; if control is
unavailable, the manager stops the whole VM and waits for confirmed teardown.

File-entry metadata permits relative names, regular files, directories and bounded safe relative symlinks. Reject absolute paths, `..`, unsupported special files, conflicting entries, oversized totals and checksum mismatch. For guest-to-host copies, the host CLI owns destination traversal and no-follow checks; guest validation is insufficient. Secrets, when explicitly granted, use bounded memory-only setup streams and guest tmpfs destinations, excluded from replay journals and protocol logs. Broker-only guests receive no such streams.

## Reconnection and failure

The worker retains the host execution ledger and sequence high-water mark. A fresh connection repeats the handshake and asks for current execution states. It may replay only declared idempotent control operations; stdin and uncommitted file bytes are never automatically replayed. Missing output yields a gap marker. A restarted agent that lost its execution registry does not authorize replay of `ExecStart`; mark the execution uncertain/lost and stop the VM if needed to resolve a deadline.

Heartbeats default to five seconds with three missed responses before Degraded, subject to feasibility measurement. Host sleep suspends heartbeat decisions; on wake revalidate elapsed execution deadlines and network routes before admitting operations. Guest control failure cannot erase host ownership. Force-stop through VZ, then verify teardown before releasing disks or reporting Failed. Serial diagnostics use an independent VZ serial device and remain available when this protocol fails.

## Compatibility tests

Test version negotiation, missing features, malformed lengths and JSON, unsolicited streams, overflowed credits, duplicate requests/events, stale run IDs, output floods, slow readers, reconnect around process creation, partial transfers, agent death, and cancellation under blocked I/O. Include host-selected secret/broker isolation and guest-root attempts to request host authority. Freeze a captured handshake and execution transcript for each pinned runtime bundle before shipping it.
