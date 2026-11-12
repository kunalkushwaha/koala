# Koala architecture and design

## Status and assumptions

**Status:** design incorporating the approved review decisions, updated to match the implementation. **Date:** 2026-10-02; implementation status updated 2026-10-26. The [requirements baseline](requirements.md) remains authoritative. v0.1 includes lean and full systemd/Docker guest profiles and an approved Go networking backend; live policy replacement and peer-VM grants are deferred. Phase 1 fixed the defaults and chose one dedicated network helper per VM ([F07](tasks/F07.md)). The manager, worker, network helper and CLI are implemented and proven on real VMs through phase 3 ([backlog](tasks/README.md)); boot and lifecycle are measured in [W09B3](tasks/W09B3.md). The hostile-guest and secret-free proofs are complete ([S02](tasks/S02.md), [S03](tasks/S03.md)); crash testing has run its checkpoints ([S04A](tasks/S04A.md)), while S04's endurance, pressure and density work is open. Previews ship for macOS and Linux ([R02U](tasks/R02U.md)); the v0.1 release work (R03, R04) is still open.

The threat model trusts the controlling developer and macOS, while treating guest root, guest kernels, OCI content, and guest messages as untrusted. Per-user services operate within a logged-in macOS session; continued execution across logout is outside v0.1. VM memory limits refer to guest physical RAM, CPU limits to vCPU count, and managed-disk limits to logical capacity. Host helper overhead and explicitly granted host resources are measured/accounted separately. Later snapshot/GPU capabilities have separate compatibility and security constraints.

Koala is a local developer runtime for macOS 26 or newer on Apple silicon. Each environment receives its own ARM64 Linux VM. A Swift CLI talks to a per-user manager, which owns durable state and supervises one Swift VM worker per running environment. A worker uses Apple's Virtualization framework directly. OCI images and curated Linux environments share the same image and storage pipeline. Since [ADR 0006](decisions/0006-linux-host.md), Koala also runs on x86-64 Linux hosts, where each environment is an x86-64 Linux VM on KVM and a worker uses Cloud Hypervisor ([Linux hosts](#linux-hosts)); this document describes the macOS host, and [linux-host.md](linux-host.md) what differs.

The main design decision is to keep lifecycle management, VM execution, and guest network processing in separate processes. This supports background workloads and limits the effect of a worker crash. It also places access controls outside the guest, where a compromised guest cannot simply disable them. Process separation alone is not a substitute for a host sandbox or a guarantee against VM escapes.

## Reading guide

- [Architecture diagram](diagrams/architecture.svg), also embedded below, shows the processes and trust boundary.
- [API contract](api.md) specifies resources, operations, errors, streaming, and CLI behavior.
- [Configuration](configuration.md), [guest protocol](guest-protocol.md), and [state store/schema](state-store.md) define the internal and external contracts.
- [Review resolution](review-resolution.md) maps the review comments to changes and accepted decisions.
- [Development workflow](development.md) requires design → implement → test → verify → review for every implementation task.
- The [user guide](user-guide/README.md) and [developer guide](developer-guide.md) describe using and working on the current implementation.
- [Diagram sources](diagrams/) contain the Mermaid files for every diagram below, extracted from this document; `python3 docs/diagrams/render_architecture.py --check` reports any drift.
- Sections below cover execution, images, disks, networking, secrets, limits, recovery, future capabilities, validation, and implementation order.

## Architecture

![Koala architecture showing the CLI, local manager, per-VM workers and network helpers, guest environments, and storage](diagrams/architecture.svg)

<!-- diagram: architecture.mmd -->
```mermaid
flowchart TB
    launchd[launchd LaunchAgent dev.koala.manager] -->|Runs on demand, AbandonProcessGroup| manager
    cli[koala CLI] -->|HTTP and WebSocket over a private Unix socket| manager[koala-manager: API, state, admission, supervision]
    cli -->|cp spawns| transfer[koala-transfer: host file I/O]
    sdk[Future SDKs] -.->|Same API| manager
    manager --> state[(SQLite state, disks, volumes, logs)]
    manager <-->|Named secrets and registry logins, bounded calls| keychain[(Login keychain)]
    registry[OCI registries] -->|Pulls over TLS at create| manager
    manager -->|Verified layers, preopened outputs| extractor[koala-image-extractor: App Sandbox, no network]
    extractor --> cache[(Prepared images and verified runtime bundles)]
    manager -->|Spawns one per run, compiled policy| net[koala-net: Go and gVisor, dedicated per VM]
    manager -->|sandbox-exec with a per-run profile, run sockets, secrets on a private pipe| worker[Worker: koala-manager worker, one VZ VM]
    net -->|Packet socket passed by the manager| worker
    cache -->|Per-run clones| worker
    state -->|Writable disk and volumes under lease| worker
    shares[Granted host directories] -->|VirtioFS| worker
    worker -->|Virtualization framework| guest
    subgraph guest[Untrusted ARM64 Linux guest]
        agent[Guest agent: vminitd, lean init or systemd unit]
        broker[koala-host-exec broker: full profile only]
        workload[Workload: secrets in tmpfs files or env]
        agent -->|Lean: exec wrapper| workload
        agent -->|Full: client-v4 over a root-only socket| broker
        broker -->|Wrapper in systemd namespaces| workload
    end
    worker <-->|Host-initiated vsock: control, I/O, secret delivery| agent
    guest <-->|Virtio-net frames| net
    net -->|Policy-checked host sockets| outside[Internet and granted LAN destinations]
    net -->|Host-service grant| hostsvc[Developer host service: a pattern, not a Koala component]
    hostsvc -->|Its own credentials| upstream[External service]
    manager -.->|Future capability grants| gpu[Future GPU host service]
```

Repeat the worker, dedicated network helper/stack, and guest for every running VM.
F07 selected one helper per VM for the v0.1 failure and compromise boundary; the
placement-independent provider interface preserves measured shared/pool options
for a future release. The manager and cache are shared within one macOS user
account. No common Ethernet bridge connects guests. Count attributable Apple
framework/XPC processes as well as Koala processes in overhead measurements. See
[ADR 0001](decisions/0001-network-backend.md).

### Components and authority

| Component | Implementation | Responsibilities | Authority |
| --- | --- | --- | --- |
| `koala` | Swift | Parse commands, display output, attach terminals, call local API | Same-user control API; local files explicitly selected for copy or mounts |
| `koalad` (binary `koala-manager`, launchd job `dev.koala.manager`) | Swift | Durable operations, VM specifications, policy, image references and registry fetches, admission, worker and network-helper supervision | State directory, credential references, spawning signed helpers; never executes guest commands on macOS |
| `koala-vm` (runs as `koala-manager worker --run-dir PATH`; there is no separate binary) | Swift | Own one `VZVirtualMachine`, device configuration, guest RPC, execution sessions, bounded log spool | This VM's disks, granted directories, per-VM sockets; no registry credentials |
| `koala-image` (binary `koala-image-extractor`, in an App Sandbox `.app`) | Swift with selected Apple libraries | Construct immutable Linux filesystem images from layers the manager has fetched and verified | Preopened staging/output files only; no network, no registry credentials, no VM control socket |
| `koala-net` | Dedicated Go helper using gVisor netstack | Per-VM Ethernet endpoint, TCP/UDP flows, DNS, publishing, host-side network policy | Network sockets and inherited per-VM control/packet descriptors; no VM disks or secrets |
| Linux guest agent | Lean: pinned Swift `vminitd` adapter; full: guest-control service under systemd | Mount/setup integration, processes, PTYs, file transfer, lifecycle | Guest root only; responses treated as untrusted by host |
| GPU broker | Deferred | Serve explicitly granted GPU operations | To be scoped separately; never an arbitrary host command executor |

The CLI, manager, and VM runtime remain Swift. [ADR 0001](decisions/0001-network-backend.md) records the Go network-backend decision, its approval status, and dedicated/shared/pool process alternatives. Stock `gvproxy` is not sufficient: it includes guest-reachable service endpoints and its existing forwarders do not implement Koala's complete policy. Use the stack behind a Koala-owned restricted adapter. The upstream [network project](https://github.com/containers/gvisor-tap-vsock) and [TCP forwarding implementation](https://github.com/containers/gvisor-tap-vsock/blob/main/pkg/services/forwarder/tcp.go) establish the available building blocks.

### Reuse and ownership

Wrap `VZVirtualMachine` in a narrow `VirtualMachineBackend` interface. Keep Apple objects inside the worker; never expose them in public SDK types. All VZ access runs on its documented serial queue, with an explicit bridge from Swift concurrency. Actors alone do not establish execution on that queue. [Apple runtime documentation](https://developer.apple.com/documentation/virtualization/vzvirtualmachine)

Use pinned Apple Containerization components for OCI handling and ext4 generation where their behavior passes Koala's tests. Reuse its kernel configuration and `vminitd` as starting points. Its published package has separate OCI and ext4 libraries, and its guest agent uses vsock. Keep Koala's lifecycle semantics independent of the upstream high-level container abstraction. Pin a tested release or commit and record it in the software bill of materials; do not build releases against a floating branch. [Apple Containerization](https://github.com/apple/containerization), [package products](https://github.com/apple/containerization/blob/main/Package.swift)

Networking and guest integration are the largest feasibility risks. A failed dependency evaluation changes the adapter implementation or prompts a design revision; it must not silently weaken host/LAN isolation or remove an agreed feature.

## Process model and installation

`koalad` is a per-user LaunchAgent, started on demand. It runs without root and serves a Unix-domain socket owned by that user. The CLI explicitly offers service installation on first setup; it must not edit system-wide networking or launch a root daemon. Ordinary VM operations do not need `sudo` in this proposal. The VZ worker is signed with the virtualization entitlement. v0.1 ships ad-hoc signed binaries through GitHub releases and a Homebrew tap, without Developer ID signing or notarization ([R02](tasks/R02.md), user decision 2026-10-05). Entitlement and sandbox behavior must be verified in the first feasibility phase.

The manager launches workers with explicit executable paths, a minimal environment, and inherited private descriptors. The manager starts, activates and supervises each VM's dedicated network helper before the worker exists, and passes the worker only its packet socket ([S01B2A](tasks/S01B2A.md)); session teardown remains per VM. The guest-facing helpers must not inherit the manager's listener, credential handles, unrelated disk handles, or arbitrary host environment variables. Set close-on-exec on every descriptor except an explicit allowlist.

The manager socket is in a short per-user runtime directory under the OS-provided user temporary directory, with directory mode `0700` and socket mode `0600`. Check the actual `sockaddr_un` path limit rather than assuming long application-support paths fit. Verify peer UID on connection. Do not expose the control API over TCP in v0.1.

The worker survives an ordinary CLI disconnect. On an unexpected manager crash it continues already authorized workloads and records bounded local events. A restarted manager may authenticate and reattach to the existing worker; this is control-plane reconciliation, not automatic restarting of a failed service. No stopped workload is booted automatically after host reboot or worker failure.

Set `AbandonProcessGroup=true` for the manager LaunchAgent, so launchd does not kill its worker descendants solely because the manager exits. This transfers responsibility for child cleanup to Koala: every run has a durable ownership record, each per-VM network child monitors its worker control channel, and manager recovery inventories surviving runs. `system stop` drains or explicitly stops workers before unregistering the manager. Stale descendants are terminated only after identity checks; the software must never identify them by a reused PID alone. Separate launchd worker jobs remain an alternative if this ownership model fails the phase-1 crash tests.

Set `ProcessType=Interactive` for the user-requested VM service rather than the default/Background classification; Adaptive depends on XPC activity and does not automatically track this Unix-socket API. Use user-initiated QoS for active guest control/I/O and utility QoS for background preparation/GC. While an explicit workload runs, the worker holds an activity using `userInitiatedAllowingIdleSystemSleep`, released when idle, to avoid accidental App Nap without promising to keep the Mac awake. Verify effective scheduling, App Nap and inherited worker/helper behavior under actual launchd on a locked/idle desktop. These settings do not establish real-time CPU guarantees. The installed `launchd.plist` manual documents ProcessType and AbandonProcessGroup; [Apple service lifecycle documentation](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/Lifecycle.html) describes session shutdown.

**Logout ends v0.1 VM execution.** Workers attempt a bounded graceful stop when notified, but logout may terminate them before completion. On the next login, mark unfinished runs interrupted, preserve persistent disks, and resume disposable cleanup. Do not automatically restart services. “Background” means independent of the CLI/terminal during the user session; it does not mean surviving logout. Locking the screen is different from logout and must not stop VMs. A system daemon for unattended operation across logout is a separate product mode and privilege decision.

### Host sandbox target

Use App Sandbox for the dedicated network helper and image extractor. The network
helper has client-network authority and no general user-file or Keychain access;
the extractor has neither network nor Keychain authority and writes only exact
preopened outputs after a sandboxed validation pass. F09 found that App Sandbox
directory URLs cannot cross into the Virtualization XPC service through the
worker's `/dev/fd` namespace. The v0.1 worker therefore uses a mode-0600,
deny-default, per-run Seatbelt profile containing exact canonical VZ resources,
share roots and required bounded extension issuance. Packet and helper-lifecycle
authority remain inherited descriptors. The worker has the virtualization
entitlement and no outbound network permission. Because custom Seatbelt profiles
and `sandbox-exec` are deprecated, R02 must repeat this exact boundary with the
Developer ID signed, hardened and notarized package; failure reopens the worker
sandbox architecture before release.

Production adopts this in [W05A2](tasks/W05A2.md): the manager generates the
profile from the run's launch plan and revalidated share grants, binds its
SHA-256 into the worker bootstrap, and launches the worker through
`sandbox-exec`. The worker refuses to run unless it is sandboxed by exactly
that profile. Disk images get read access, `file-ioctl` and extension issuance
on their exact paths, plus in-place writes only for writable images; images can
never be created, renamed or unlinked. Containerization attaches a container
rootfs to VZ writable and remounts it read-only in the guest, so a shared,
content-addressed runtime image is never attached directly: each run boots from
its own APFS clone.

Production adopts the network helper's App Sandbox in [C06A](tasks/C06A.md):
- **Packaging:** `koala-net` ships as `KoalaNet.app` (a bare executable
  can't be App Sandboxed). It is signed with `app-sandbox`, `network.client`
  and `network.server`. Publication (S01B) listens on host addresses, which
  needs `network.server`. Listeners stay limited to the activation's
  requested addresses and ports.
- **The provider's check:** after the helper's `ready` event, and before
  the worker gets the packet path, the provider checks the running helper's
  code identity, its entitlements and the kernel's sandbox state. It refuses
  any other helper.
- **Residual, measured:** Apple's App Sandbox base profile lets every
  sandboxed process read and write `~/Library/Keychains`, so the helper can
  read the login keychain database file. Its items stay encrypted, and
  securityd's access control still guards them. The data-protection
  keychain is denied. A Seatbelt profile can't be stacked on the App
  Sandbox: App Sandbox setup traps in a process that is already sandboxed.

All processes still run as the controlling user. Until these sandbox profiles are validated, a same-UID process boundary provides crash containment but is not a proven filesystem security boundary after a host-process compromise. A sandbox incompatibility is a design gate, not grounds for describing an unsandboxed build as hardened. Protection against compromised macOS, its hypervisor, or the controlling developer is outside the agreed threat model.

## VM and workload model

A VM is an isolation and persistence unit, not necessarily the lifetime of a single CLI process. It has one pinned image, one kernel/runtime bundle, one private writable layer, resource limits, immutable-at-start grants, and zero or more explicitly attached volumes. It may run one primary workload and additional `exec` sessions.

| Mode | Primary process | On primary exit | On CLI disconnect |
| --- | --- | --- | --- |
| Disposable job | OCI entrypoint/command or explicit command | Record result, stop VM, remove disposable storage | Continue; a configured execution deadline still applies |
| Persistent service | Explicit or image default command | Record result and stop VM; preserve disks and definition | Continue in background |
| Persistent environment | Guest init remains active; commands run through `exec` | Ending an `exec` session does not stop the VM | Continue |

An OCI image provides the workload filesystem and process defaults, not the boot kernel. Koala supplies a controlled kernel/runtime bundle. Ready-to-use Linux environments use curated, versioned profiles. The supported Ubuntu LTS release and artifact digests are pinned in phase 1. Arbitrary installer ISOs and user-supplied kernels remain outside the initial image scope.

### Guest profiles

v0.1 ships both lean workloads and a full Linux environment with systemd and tested Docker Engine support, as approved in [ADR 0002](decisions/0002-guest-profiles.md). `profile` is explicit and independent of lifecycle mode. Raw OCI images default to lean; the curated Ubuntu environment defaults to full. Validate explicit profile/artifact pairings and keep a VM's profile immutable in v0.1. An OCI Ubuntu filesystem alone does not establish a working systemd environment.

In the lean profile, the Koala init/agent is PID 1 and starts workloads directly; `systemctl` is unavailable. In the full profile, systemd is PID 1 and Koala's guest agent runs as a dedicated service. Docker-in-VM requires a tested guest kernel, cgroup controllers, bridge/netfilter features and suitable container storage; it does not require nested hardware virtualization. Keep engine data on ext4-backed directories outside the OverlayFS upper/work directories and bind them into the full root before services start. Default engine data counts toward `diskMiB` and follows VM cleanup/persistence. Profile identity is explicit in catalog metadata, runtime compatibility and inspect output. Release acceptance requires both profiles to pass their respective tests and benchmarks.

Use the image's `Entrypoint`, `Cmd`, `Env`, `WorkingDir`, and `User` as documented defaults, with explicit CLI/API overrides. Arguments are arrays and never pass through a host shell. Resolve named users inside the guest filesystem. `EXPOSE` metadata never grants a host port; `Volumes` metadata never grants a host directory. Unsupported image architecture produces an error before boot. [OCI image configuration](https://github.com/opencontainers/image-spec/blob/main/config.md)

Default to image-defined process identity; if absent, guest UID 0 is permitted. Guest root remains untrusted. The guest agent manages process groups/cgroups for convenience, but host resource bounds and network controls cannot rely on those groups remaining intact after a guest kernel compromise.

### Minimal virtual hardware

Use a generic ARM64 platform with direct Linux boot, configured vCPU count and RAM, a serial console, entropy, one vsock device, one traditional Virtio memory-balloon device, Virtio block devices, and a Virtio network device only when networking or published ports are needed. Add VirtioFS only for explicit shares. No graphics, audio, USB, Rosetta, or nested virtualization in the initial device profile.

Include `VZVirtioTraditionalMemoryBalloonDeviceConfiguration` and a guest kernel with `CONFIG_VIRTIO_BALLOON` from device-profile version 1. Initially its target equals configured guest RAM; active reclamation is an independently gated policy, not a hardware retrofit. Exercise balloon inflation/deflation during phase 1, including a workload that fills and then frees page cache. Apple's `targetVirtualMachineMemorySize` requests memory transfer but the guest must service it, so it cannot be used as a security limit or as guaranteed admission credit. Measure free-page reporting if the selected guest/host negotiate it rather than assuming support. [Apple memory-balloon API](https://developer.apple.com/documentation/virtualization/vzvirtiotraditionalmemoryballoondevice)

Guest device assignment is deterministic for a configuration generation. The kernel must include the required Virtio, ext4, overlayfs, networking, cgroup, and PTY features. Pin kernel, init, filesystem builder, guest protocol, and device profile versions in the runtime bundle. Run `VZVirtualMachineConfiguration.validate()` before constructing the VM. [Apple VM configuration](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration)

### Lifecycle state machine

<!-- diagram: lifecycle.mmd -->
```mermaid
stateDiagram-v2
    [*] --> Creating
    Creating --> Stopped: storage prepared
    Stopped --> Starting: start admitted
    Starting --> Running: worker ready, primary started
    Starting --> Stopping: start cancelled
    Running --> Stopping: stop, primary exit or enforcement
    Stopping --> Stopped: termination confirmed
    Stopping --> Deleting: termination confirmed, job
    Stopped --> Deleting: remove, or a job that never ran
    Deleting --> Deleted: reservations released, disks removed
    Deleted --> [*]
```

Failures, recovery and job cleanup:

<!-- diagram: lifecycle-recovery.mmd -->
```mermaid
stateDiagram-v2
    state "Running or Degraded" as Live {
        Running --> Degraded: network session lost or worker degraded
        Degraded --> Running: manager recovery finds the worker ready
    }
    Creating --> Failed: preparation failed
    Creating --> Deleting: job cancelled or preparation failed
    Starting --> Failed: launch, network, boot or primary start failed
    Starting --> TerminationUnknown: boot timeout or launch outcome unknown
    Live --> Stopping: stop
    Live --> Failed: worker lost or stopped unexpectedly
    Live --> TerminationUnknown: recovery cannot confirm the owner
    Stopping --> Failed: primary failed to start
    Stopping --> TerminationUnknown: stop not confirmed
    TerminationUnknown --> Live: reattached, worker ready or degraded
    TerminationUnknown --> Failed: worker absent or stopped
    TerminationUnknown --> Stopping: explicit stop
    Failed --> Starting: start, persistent VM
    Failed --> Stopped: runtime update committed
    Failed --> Deleting: remove
    note right of Deleting
        A job VM goes to Deleting wherever a
        persistent VM would go to Stopped or Failed
    end note
```

Use an **imperative operation model with observed state**, not a desired-state scheduler. API operations request specific transitions; startup recovery reconciles recorded observations with live ownership, but never tries to converge a “desired running” field by rebooting a workload. Do not persist or expose a desired-state field.

States are not a direct serialization of Apple's enum. `Running` means the guest agent completed its handshake; application readiness is separate. `Degraded` means the VM is still owned/live but a service such as networking or guest control is unavailable. `Failed` means termination is confirmed and a failure result was recorded. `TerminationUnknown` means liveness or ownership is uncertain: retain resource reservations, disk leases and references, block restart/reuse, and reconcile until the verified owner can be stopped or its termination confirmed. A timeout alone cannot release resources. `Deleting` persists across cleanup retries.

Every job-mode VM carries a durable `cleanupPolicy=remove` intent from creation. Normal completion, cancellation, preparation failure, boot failure and confirmed worker failure all converge on `Deleting` automatically. Cleanup waits in `TerminationUnknown` when necessary, then runs without a further user command. Retain a separate execution/operation tombstone and bounded logs after VM/disk removal. Manager crash, logout, failed unlink or a full disk cannot erase the cleanup intent; recovery retries it. Persistent VMs retain their writable disks after failures unless explicitly removed. The approved automatic cleanup behavior therefore includes failed disposable jobs, not only successful ones.

Pause/resume are future state transitions; v0.1 exposes start and stop.

### Startup sequence

<!-- diagram: startup.mmd -->
```mermaid
sequenceDiagram
    participant C as CLI
    participant M as Manager
    participant K as Login keychain
    participant N as koala-net
    participant W as Worker
    participant G as Guest agent
    Note over C,M: Images are pulled and prepared at create, not at start
    C->>M: POST start with optional idempotency key
    M->>M: Persist the operation, then check state and generation
    M-->>C: 202 with the operation ID, the CLI polls it
    M->>M: Revalidate share grants
    opt The spec names secrets
        M->>K: Load each named secret, bounded wait
        K-->>M: Values, or GRANT_REQUIRED before any run exists
    end
    M->>M: Admit under memory pressure checks
    M->>M: One transaction records run, leases, reservations and Starting
    M->>N: Spawn the dedicated helper and activate the compiled policy
    N-->>M: Ready, before any worker exists
    M->>M: Verify the runtime bundle and clone per-run disks
    M->>W: sandbox-exec with the per-run profile, run sockets and packet socket
    M->>W: Secret bundle on a private pipe, when present
    W->>W: Check the sandbox profile digest, validate the VZ configuration
    W->>G: Boot, Containerization starts the agent over vsock
    W->>G: Readiness probe, the full profile also waits for systemd and Docker
    W->>G: Deliver secrets, files to guest tmpfs, env kept for executions
    W->>W: Journal ready
    M->>W: Poll status and ingest the journal
    W-->>M: Ready
    M->>M: Start the primary for a service or job, mark Running
    M-->>C: Operation succeeded
    Note over M,W: Before launch a failure leaves no run. After it, Failed or TerminationUnknown is recorded and clones and the network session are released.
```

If any step fails, unwind acquired resources in reverse order while preserving an operation result and bounded diagnostics. No guest network traffic leaves the helper before the initial policy is active.

### Execution semantics

An execution has its own UUID, process arguments, user, working directory, environment overrides, PTY choice, deadline, and terminal result. The default timeout is unlimited unless the caller sets one; boot and stop operations have separate deadlines. CLI `Ctrl-C` cancels an attached execution, while closing the client connection alone does not imply cancellation. Terminal detach is a documented escape sequence.

Signal the primary process with its configured stop signal (default `SIGTERM`), allow 10 seconds, request guest shutdown, then force-stop through VZ if it has not stopped within the overall 15-second budget. `--force` skips graceful shutdown. A hung VZ worker may be terminated by its supervisor only after checking its live identity. Forced shutdown records a dirty-disk marker and requires filesystem recovery checks.

Execution timeouts are measured by the host. First ask the guest agent to terminate the execution's whole cgroup, not only its parent PID. If the guest does not confirm completion within a short bounded grace period, force-stop the VM and mark the execution `timed_out`, possibly interrupting other sessions. This tradeoff enforces the timeout against an unresponsive guest. Timeouts do not revoke access to data the guest already received.

The external terminal result distinguishes `exited`, `signaled`, `timed_out`, `cancelled`, and `lost`. A transport disconnect never fabricates an exit code. Guest-reported exit codes and guest metrics are useful results, not attestations about malicious code.

### Exec and attach sequence

<!-- diagram: exec-attach.mmd -->
```mermaid
sequenceDiagram
    participant C as CLI or SDK
    participant M as Manager
    participant W as Worker
    participant G as Guest
    C->>M: POST execution with run ID and idempotency key
    M->>W: Status and journal ingestion, the worker must be ready
    M->>M: Persist execution, operation and key
    M->>W: Start over the authenticated execution socket
    W->>W: Register streams, journal the intent
    W->>G: Exec the koala-exec-status wrapper, env secrets in its environment
    Note over W,G: Full profile, through the broker as in the next diagram
    W-->>M: Execution status
    M-->>C: 202 with execution and operation IDs
    C->>M: WebSocket attach with run ID and cursor
    M->>W: Connect after the cursor, request the single writer lease
    W-->>C: Retained output or an explicit gap, then live output
    C->>W: Stdin and resize through the manager, writer only
    opt Client reconnects
        C->>M: Attach after the last sequence
        M-->>C: Retained bytes or a gap, no stdin replay
    end
    opt Cancel or host deadline
        M->>M: Durable enforcement checkpoint
        M->>W: Cancel
        W->>G: TERM to the wrapper, which signals the group
        W->>G: After the grace, USR2, the wrapper kills the group
        M->>M: No result observed, stop the VM and confirm termination
    end
    G-->>W: The wrapper writes the result record
    W->>W: Read the record, journal the result
    W-->>C: In-band result frame on the attach stream
    M->>W: Reconciler query and journal ingestion
    M->>M: Commit the durable result
    C->>M: GET the execution, exit with the durable result
    Note over M,W: Only a primary's end stops the VM, and a job's stop starts its cleanup
```

In the full profile the wrapper runs through the guest broker, so the workload shares systemd's PID, IPC, UTS and cgroup namespaces and keeps the control container's mounts ([guest protocol](guest-protocol.md), [W01D](tasks/W01D.md)):

<!-- diagram: full-exec.mmd -->
```mermaid
sequenceDiagram
    participant W as Worker
    participant A as Control container
    participant Cl as client-v4
    participant B as koala-host-exec broker
    participant X as Broker child
    participant S as koala-exec-status
    Note over B: A systemd service in systemd's namespaces
    W->>A: Exec through the guest agent, env secrets in the environment
    A->>Cl: busybox chroot /host, run client-v4 with ID, user, cwd, env and argv
    Cl->>B: KOA4 request on the root-only /run/koala-host-exec.sock
    Cl->>B: SCM_RIGHTS with stdin, stdout, stderr, mount namespace and root
    Cl->>B: Secret entries as bounded NAME=VALUE, never in argv
    B->>B: Validate five descriptors, a directory root and the entry limits
    B->>X: Fork, the child keeps systemd's PID, IPC, UTS and cgroup namespaces
    X->>X: Terminal mode, setsid and take the terminal
    X->>X: setns to the mount namespace, fchdir to the root, chroot
    X->>S: execve with only PATH and the secrets
    S->>S: Apply identity, cwd and env, run the workload, write the result record
    Cl->>B: Forward HUP, INT, QUIT, TERM and USR2
    B->>S: The same signals, USR2 if the client disconnects
    S-->>B: Exit status
    B-->>Cl: Exit status
    Cl-->>W: Exit status, the worker reads the result record
```

The guest operation/framing contract is in [guest-protocol.md](guest-protocol.md). Serial diagnostics bypass the guest agent and are exposed read-only through `koala console`; interactive shells use `exec`. SSH is an explicitly installed and published guest service, not an automatically provisioned access path.

## Image pipeline

1. Normalize the image reference and obtain registry authorization on the host. Resolve an index to `linux/arm64`; reject unsupported media types or architectures explicitly.
2. Fetch manifests/configuration and layer blobs over TLS, checking descriptor sizes and digests. Keep compressed blob digests distinct from uncompressed DiffIDs.
3. Enforce total download, expanded-size, entry-count, path-length, and preparation-time budgets. Do not execute image hooks, binaries, or shell commands on macOS.
4. Apply layers in a restricted preparation helper using OCI whiteout and ownership semantics. Construct an ext4 image without mounting untrusted Linux filesystems on the host.
5. Publish the immutable artifact with an exclusive same-filesystem link only after validation, then synchronize its directory and publish the cache-key record atomically. Its cache key includes image manifest digest, target architecture, filesystem-builder version, and output format version.
6. Pin the resolved image digest and runtime bundle in each VM definition. A mutable tag moving upstream never changes an existing VM implicitly.

Layer extraction must defend against traversal, absolute paths, symlink/hardlink escapes, malformed whiteouts, decompression bombs, and hostile special files. Preserve required guest metadata inside the disk image; never create guest device nodes on the host. An image requiring unsupported metadata fails explicitly rather than silently changing privilege semantics. v0.1 preparation supports uncompressed tar and single-member gzip layers, accepts at most 96 layers per image under macOS's default descriptor limit, and rejects zstd or trailing gzip content before publication. [OCI layer specification](https://github.com/opencontainers/image-spec/blob/main/layer.md)

Separate download authorization from extraction. Pass only short-lived scoped tokens to a download component; the App Sandbox extractor has no network entitlement and receives verified read-only layer descriptors, unlinked scratch descriptors, a staging output descriptor and bounded control descriptors. On redirects, strip authorization across origins unless the registry flow explicitly authorizes a scoped destination. Private cache data remains private to the macOS user. Registry content digests prove integrity against the selected manifest, not publisher trust. Curated Koala runtime/catalog artifacts additionally require a signed release manifest under a pinned verification key.

Concurrent pulls share a content lock and one successful publication. Abandoned staging artifacts are garbage-collected after operations no longer reference them. `image prune` deletes only artifacts with no durable or live lease, and never guest volumes. Offline starts work from fully prepared, verified cached artifacts. Missing content returns an actionable error; v0.1 does not build Dockerfiles.

## Storage and persistence

### Guest disk layout

| Disk | Host access | Guest use | Lifetime |
| --- | --- | --- | --- |
| Runtime/init bundle | Immutable | Trusted boot/init environment, not supplied by OCI image | Versioned cache |
| Image base ext4 | Read-only attachment | Workload root lower layer | Referenced cache artifact |
| Writable ext4 | One exclusive writer | Overlay upper/work directories and VM state | Deleted for disposable jobs; retained for persistent VMs |
| Named volume ext4 | Exclusive write attachment in v0.1 | Explicit guest mount path | Until explicit volume deletion |

OverlayFS presents a writable workload filesystem while keeping the base image immutable. The first design gate validates the selected kernel, init agent, and ext4 builder together. Do not reuse a writable disk across live VMs. Enforce leases by inode/file identity and supervisor-held descriptors as well as database records; path aliases must not bypass exclusion.

The writable disk has a fixed logical capacity. Attached named volumes have independent capacities. `diskMiB` limits the VM's private writable disk, not all data the workload can write everywhere. Explicit writable host shares are outside that disk limit; expose this in configuration and inspection. Disk admission uses actual filesystem free space, bounded imminent allocations, and growth headroom rather than reserving every disk's full logical capacity.

Maintain immutable, preformatted empty ext4 templates keyed by capacity, filesystem features and builder version. Create each writable disk with APFS `clonefile` on the same volume, then assign a unique filesystem UUID while unmounted using a validated filesystem tool. Never clone a template that any VM can write. On unsupported filesystems or cross-volume paths, use a sparse copy or format fallback and report the slower path. Atomic staging/publication and exclusive leases still apply. This is an internal blank-disk optimization, not the deferred user-facing VM cloning feature. APFS copy-on-write files share initial blocks but later writes can fail with ENOSPC; test both cloning speed and growth under pressure. The installed `clonefile(2)` manual documents these semantics.

Volume deletion is explicit and refused while attached or leased. Removing a VM does not remove named volumes or host directories. Persistent writable disks remain pinned to their base image digest; upgrading the image is an explicit future migration/recreate workflow, not replacing its lower layer in place.

### Kernel and runtime maintenance

Provide an explicit `runtime update` operation for a stopped VM, separate from changing its base image. The update selects a verified runtime bundle containing a compatible kernel, init/agent and device-profile manifest. Validate guest architecture, profile, filesystem features, guest protocol range and device compatibility, then transactionally advance the VM spec generation and runtime digest. Keep the previous bundle referenced as a rollback candidate. Existing writable disks and image identity do not change.

The next start is a normal boot with the selected runtime. A failed boot leaves the VM stopped/failed with diagnostics; rollback is explicit and also requires the VM stopped. Rolling back the bundle does not undo guest disk writes made under the new kernel, so compatibility is validated and a runtime update is not labelled risk-free. Check for available signed security updates in `system info`/`inspect`; do not silently hot-update a running VM. Future memory snapshots stay pinned to their original runtime/device profile and cannot be restored through an incompatible runtime change. The initial release therefore has a kernel-security maintenance path without implying base-image migration.

### Host directory grants and copying

Expose a host directory through `VZSharedDirectory` with its read-only flag set by the host grant. Guest remounting cannot turn a read-only attachment into an authorized writable one. Resolve and display the canonical source, record file identity, and reject any source tree that contains Koala's private state/runtime paths, including ancestor directories and aliases. A broad home-directory grant must not indirectly expose the manager socket, reconnect credentials, or other VMs' storage. Revalidate identity on start; a renamed/replaced source fails pending developer reauthorization. [Apple shared directory API](https://developer.apple.com/documentation/virtualization/vzshareddirectory)

Test cross-share links, symlink escapes, macOS case sensitivity, permissions, and host concurrent mutation. A writable grant deliberately permits the workload to modify that directory, including creating symlinks. A guest-created link to a path such as `~/.ssh` may be followed later by a host editor, build tool or backup program with the developer's authority. Koala's guest access boundary does not sandbox those host programs. Document writable shares as untrusted output, default example source-code mounts to read-only, and make Koala's own copy/GC/log tools use descriptor-relative no-follow traversal. Include a host-followed symlink attack fixture in security tests. Host-directory shares are not snapshotted or included in VM disk accounting.

`cp` uses framed file transfer through the guest agent. The host opens only the destination explicitly chosen by the developer, writes beneath a pre-opened directory, rejects escaping names, and uses temporary files plus atomic rename. Directory transfer supports regular files, directories, and safe relative symlinks; unsupported special files fail. Apply byte and entry budgets and support cancellation. Never extract a guest-produced archive directly into arbitrary host paths. Guest path checks are convenience; host destination checks are the security boundary.

### Durable state

```text
~/Library/Application Support/Koala/
  state.sqlite                 # manager-owned WAL database
  images/blobs/sha256/...       # verified content, owner-only permissions
  images/prepared/...          # immutable base filesystem artifacts
  runtime-bundles/<digest>/...  # kernel, init and protocol manifest
  vms/<uuid>/writable.ext4
  vms/<uuid>/spec.json          # diagnostic export; database is authoritative
  volumes/<uuid>/data.ext4
  runs/<run-uuid>/...           # bounded event and log spool
  staging/<operation-uuid>/...
```

All directories are owner-only. Credentials are in Keychain or short-lived memory, not JSON/database values. Runtime sockets and reconnect credentials live in a separate short, private runtime directory. Do not write secrets into process arguments.

SQLite stores VM specs/generations, executions, operations, grants, artifacts, volumes, attachments, reservations, and cleanup intents. Only the manager writes the database. Workers write per-run append-only journals with bounded records; the manager ingests records idempotently by `(run_id, sequence)`. The [state-store contract](state-store.md) and [SQL schema](contracts/state.sql) specify tables, ownership, crash checkpoints and retention.

Creating a VM uses a staged directory and durable operation intent. The manager commits the artifact references and spec only after file publication. Removing a VM first records a tombstone and releases live attachments, then deletes files, then marks the operation complete. Recovery reconciles file identities and operation intents; it never treats a stale PID as evidence of a live VM or successful termination. Migration requires a backup and exclusive manager lock; downgrade across an incompatible schema fails explicitly.

## Networking and host access

### Enforcement path

Use `VZFileHandleNetworkDeviceAttachment` with a connected `SOCK_DGRAM` pair to connect each guest NIC to its isolated network session. A shared helper still uses a separate packet descriptor and stack per VM. Apple documents this as a raw data-link attachment that does not require the vmnet networking entitlement. Socket-buffer sizing and MTU must follow the API contract. [Apple file-handle network attachment](https://developer.apple.com/documentation/virtualization/vzfilehandlenetworkdeviceattachment)

The Go helper uses gVisor's userspace network stack for Ethernet/IP/TCP/UDP handling, with Koala-owned forwarding callbacks. Guest traffic is converted into host socket operations only after checking the final destination. Avoid a direct VZ NAT attachment or shared bridge because those would provide a second path around the policy helper. Do not depend on guest iptables, environment proxy variables, or DNS filtering alone.

<!-- diagram: network-policy.mmd -->
```mermaid
flowchart LR
    guest[Untrusted guest frames] --> stack[koala-net gVisor stack, one per VM]
    stack --> policy{Authorize the final destination}
    policy -->|Routes uncertain or stale revision| drop[Deny and count]
    policy -->|Protected pool, IPv6 or other protocol| drop
    policy -->|Matching host-service grant| host[Fixed host address and port]
    policy -->|Matching LAN grant| lan[Granted LAN prefix and port]
    policy -->|Host address or prohibited prefix| drop
    policy -->|Internet disabled| drop
    policy -->|Global unicast, internet allowed| internet[Host TCP or UDP socket]
    spec[Stored VM spec] --> compiler[Manager compiles the policy at start]
    compiler -->|Fixed for the run| policy
    routes[Host route monitor] -->|Suspend, then resume at a newer revision| policy
    publish[Published ports] -->|Loopback by default, scope lan for others| stack
    guest -.->|No access| admin[Manager and helper control sockets]
```

VM identity comes from the private packet descriptor and run generation, not the source MAC/IP supplied by the guest. Separate stack instances prevent address spoofing from selecting another VM's policy. The virtual subnet can be reused across isolated guests; there is no L2 adjacency or peer channel in v0.1.

### Policy rules

1. Local DHCP/DNS/gateway functions are narrowly scoped infrastructure, not general host-service access. Disable guest-accessible management APIs, automatic host aliases, arbitrary Unix-socket forwarding, and configuration endpoints.
2. Default internet access permits supported TCP/UDP destinations outside prohibited ranges. Block loopback, unspecified, multicast, link-local/metadata, private and other non-global ranges, host-owned addresses, local connected prefixes, and managed guest ranges unless an applicable grant permits them.
3. Destination classification must consult current host interface addresses and local-route/VPN information, including LAN prefixes using public address space. Do not equate “public IP” with “internet.” Treat private VPN ranges as denied by default; separately identify local/on-link VPN networks. If classification is ambiguous, deny rather than falling back to NAT.
4. Validate the numeric address actually passed to the host socket after any alias/NAT translation and DNS resolution. For UDP, use connected sockets per authorized destination or check every send. No alternate DNS answer, redirect, IPv4-mapped IPv6 address, or rebinding may bypass final-address checks.
5. On interface or route changes, pause new flows until the classification revision is updated. Recheck affected existing flows and close those now denied. Close the packet path if policy synchronization is lost. User grant edits require stop/restart.
6. A grant belongs to a VM UUID and names a protocol, destination selector, and port range. Prefer fixed host service ports and narrow LAN selectors over broad CIDRs; peer-VM grants are unsupported. `internet=false` disables external internet flows while preserving separately granted local flows and necessary internal DHCP/DNS. With no local grants or publishing, the NIC can be omitted.

Parse both IPv4 and IPv6 destinations from the start. If the backend only supports IPv4 forwarding, reject guest IPv6 frames at the host boundary and advertise no IPv6 route. `system info` discloses tested forwarding capabilities. TCP and UDP are the initial workload protocols; raw Ethernet bridging and general external ICMP forwarding are outside v0.1.

Host-service grants receive controlled aliases in the reserved guest range `198.19.0.0/24`: the *n*-th distinct host-service address of a spec (in order of first appearance) is `host-n.koala.internal` at `198.19.0.n`, so a spec may name at most 254 host-service addresses. Aliases depend only on the spec, are shown by `inspect`, and translate to the granted final address, which the helper authorizes as usual. LAN grants create no alias.

DNS goes through a bounded helper resolver. Private answers are not automatically usable; connection policy remains authoritative. When internet access is disabled, no external DNS recursion is permitted. Explicit host-service aliases may still resolve locally; peer-VM aliases are not provided. A configured host DNS server is an infrastructure exception restricted to DNS transactions, not a grant to connect to arbitrary ports on that server.

Internet-enabled guests can communicate with internet services and can use an allowed remote relay. Koala cannot promise to prevent every indirect path to a private service that such a relay exposes. The policy enforces direct host-side connections. With the internet off, domain grants ([W19](tasks/W19.md)) allow named hosts: the helper resolves only granted names and relays a TCP connection only when it opens with TLS whose server name is granted and resolved to its address (plain HTTP is refused); a granted service can still carry data out.

### Publishing and cross-VM access

Publish only explicit TCP/UDP mappings. Bind the exact requested host address, defaulting to `127.0.0.1`; `::1` is a separate explicit or dual-loopback binding. Reject port collisions before VM readiness. Wildcard/LAN binding requires an explicit `scope: lan` on the entry and is visible in inspect output. The helper binds without sharing a port with any existing listener, in exact, wildcard or specific form. No API control port is ever published to a guest.

Cross-VM grants and live user-policy replacement are deferred beyond v0.1 under [ADR 0003](decisions/0003-release-scope.md). Reject VM-service grants and keep peer destinations blocked. Explicit host-service grants remain available for developer brokers; published peer ports receive no implicit access. Network-helper failure removes connectivity/listeners for its sessions and marks affected VMs Degraded; recovery never substitutes unrestricted networking. Future peer channels will bind destination UUID and service port through authenticated sessions.

There is one authoritative `specGeneration` for all user configuration, including networking. All user policy changes require stopped-VM spec replacement and take effect at the next explicit start; no live network-update endpoint is shipped. `bootSpecGeneration` and `appliedNetworkSpecGeneration` are read-only observations of the same snapshot throughout a run. To revoke access immediately, stop the VM before editing its policy. Host-route reclassification and closure of newly denied flows remain active during a run and never expand user permissions.

## Resource limits and admission

| Resource | Enforcement | What is not promised |
| --- | --- | --- |
| CPU | Fixed integer VZ vCPU count; no hot resize in v0.1 | Dedicated physical cores, a hard cap on total host-process CPU, or fairness between VMs |
| Memory | Fixed guest physical RAM bounded by VZ; conservative host admission reservation | Worker/helper/host-kernel overhead fitting inside guest RAM, or immunity to host OOM |
| Private disk | Fixed-capacity virtual block device; bounded staging and logs | Quotas on explicitly writable host shares or global host storage |
| Named volumes | Fixed per-volume capacity; exclusive writer | Space guarantees if unrelated host software fills the filesystem |
| Processes and sockets | Guest process limits for normal workloads; host-side connection, FD, buffer, and request budgets | Guest cgroups as protection against a compromised guest kernel |

Apple describes `memorySize` as guest physical memory, allocated on demand; it is not a total macOS process-footprint limit. Validate counts/sizes against runtime-supported VZ bounds. This resource interpretation must be reflected in CLI help and SDK fields. [Apple VM configuration](https://developer.apple.com/documentation/virtualization/vzvirtualmachineconfiguration)

The selected lean default is 1 vCPU, 256 MiB guest RAM and a 1 GiB writable
disk. The selected full default is 2 vCPUs, 1024 MiB guest RAM and an 8 GiB
writable disk. A caller may override these values within catalog and host bounds.
The full profile is the default for persistent environments that need systemd or
Docker; a persistent lean workload may request a larger disk explicitly.

The manager reserves configured RAM plus 192 MiB for each lean VM or 256 MiB
for each full VM before spawning. Keep a host reserve of at least
`max(4 GiB, 20% of physical RAM)`. Serialize reservation changes in SQLite; bound
concurrent starts and image preparation. Reject a start with a typed resource
error when reservations or a configurable concurrency ceiling are exceeded.
Ballooning is present, but no reservation is released based solely on a request
or guest-reported free memory. Long-lived page-cache growth and post-workload
reclamation must be measured. CPU counts may exceed physical cores across VMs;
report oversubscription and set a configurable aggregate budget without claiming
a host CPU quota.

For disk admission, use `filesystemAvailable - hostReserve - pendingPreparationBytes - activeGrowthHeadroom >= newInitialAllocation + newGrowthHeadroom`. Already allocated bytes are reflected in filesystem available space and must not be subtracted twice. Track per-file allocated bytes for telemetry, but do not sum clone block counts as if they were unique physical usage. Initial headroom is configurable, starting at 256 MiB per active lean job and 1 GiB per persistent VM; image expansion has its own bounded preparation reservation. A host reserve starts at `max(2 GiB, 2% of volume capacity)` and is validated on representative storage.

Re-evaluate actual available space at admission, during preparation, and periodically while running. At the low-water mark, stop admitting work and report pressure; at the critical threshold, stop admitting writes from new copy/preparation operations and request bounded shutdown of affected guests, reporting any forced stop and dirty-disk state. Never delete persistent data automatically. Logical capacity remains a guest limit, not a promise that every sparse disk can fill simultaneously. Host I/O failure retains disks and triggers filesystem checking before the next explicit start. Tests must exhaust actual APFS free space and concurrent clone growth, not only virtual ext4 capacity.

Expose host-observed worker/helper CPU and footprint, guest-configured RAM, guest-reported usage with an “untrusted” provenance field, disk logical/allocated sizes, and network counters separately. Do not sum overlapping macOS memory counters or report allocated RAM as runtime overhead.

## API and CLI

Use a versioned HTTP/JSON API over the private Unix socket, with an explicit protocol-major handshake and `/v1` resources. Long operations return an operation resource; terminal sessions and I/O use bounded WebSocket frames. Events use an ordered SSE stream with resumable cursors and a defined retention-gap response. Keep the API transport independent from the VZ and guest-agent transports.

The [API contract](api.md) specifies VM resources, endpoints, execution results, errors, idempotency, compatibility, CLI syntax and stream framing. SDKs use this contract.

Use VM UUIDs internally and human-readable unique names within one user store. Each start allocates a run UUID; each spec edit increments a generation. Spec/runtime replacements require an expected generation; lifecycle actions accept it optionally. Idempotency keys are optional and scoped to user, method and resource with a request fingerprint; reuse with different content returns a conflict. The CLI supplies keys for safe retries. Secret uploads use single-use upload identities without persisting secret hashes. Record an operation before external side effects. [Configuration files](configuration.md) are versioned inputs to these operations, not a reconciliation loop.

Host and guest protocols are separate. Only the host worker initiates administrative guest-agent RPC. Bind each connection to the worker's VM object and run ID; never trust a guest-asserted VM UUID. Validate message sizes, enums, sequence values, paths, and stream budgets. A compromised guest may lie, stop responding, or return malformed data, but must not acquire additional host grants through that protocol.

## Secrets and grants

Store registry credentials and named developer secrets in macOS Keychain under separate services. v0.1 uses the user's login keychain (W06D): the data-protection keychain needs a team-signed identity, and v0.1 is ad-hoc signed. Each item trusts the manager binary that created it, so after an upgrade macOS asks once per item; a request waiting on that prompt is bounded and fails with `KEYCHAIN_APPROVAL_PENDING` (retryable), and a refusal is `KEYCHAIN_ACCESS_DENIED`. A registry login authorizes image retrieval only. Guest secrets require an explicit per-VM grant naming the secret and destination. Prefer read-only files in guest tmpfs; environment-variable injection may be requested explicitly and carries normal process-environment exposure.

Do not persist secret values in VM specifications, image layers, worker argv, logs, or operation results. Resolve grants at start or at the explicitly authorized execution and pass bytes over a private bounded channel. Zeroing host buffers where possible does not imply perfect erasure from swap or crash dumps. Disable helper core dumps in distribution and redact known secret values best-effort without claiming arbitrary application logs cannot leak them.

Grants persist as references for persistent VMs and expire with disposable VM removal. File, volume and network grant edits require a stopped VM and take effect on next start. Revoking a secret or file grant prevents future access but cannot retract copies the guest already made. Future snapshots must exclude or require renewal of secret grants; they must not silently reproduce credentials.

### Agents with no credentials inside the VM

The additional agent scenario raised during design is supported by a **host service broker** pattern: keep provider tokens, SSH keys, cloud credentials, and login sessions on macOS, and give the VM permission to request specific operations. Secret injection is optional, not a prerequisite for running an agent. A VM in this workflow has an empty secret-grant list and no mounts that contain host credentials.

<!-- diagram: host-broker.mmd -->
```mermaid
flowchart LR
    hostapp[Trusted host application] -->|Published port, loopback by default| agent[Agent inside the VM]
    agent -->|Request an allowed operation| net[koala-net policy]
    net -->|Host-service grant, fixed address and port| service[Developer host service, not part of Koala]
    keys[Credentials the service keeps on macOS] -->|Host access only| service
    service -->|Adds credentials on the host| upstream[External API or service]
    upstream -->|Response| service
    service -->|Scoped result without credentials| net
    net --> agent
```

Two directions are distinct. A host application can send tasks to the guest agent through an explicitly published localhost service, or use `exec` and its streams. An agent can request host operations through an explicitly granted host service. A dedicated vsock adapter is another transport option during later broker integration; it is not necessary to expose the manager API or copy keys into the guest.

For example, the guest asks a model broker to generate a response. The broker selects an approved provider/model, adds its API credential, makes the upstream request, and streams the result back. A repository broker could expose read access to a specific repository or a narrowly scoped pull-request action instead of handing the agent an unrestricted Git credential. A host application may also handle all provider communication itself and use the VM only to execute generated commands, returning stdout/stderr to the host.

The existing v0.1 host-service grant can connect a VM to a developer-supplied broker over a dedicated loopback endpoint. A full Koala-managed broker/plugin framework, provider adapters, or transparent credential injection into arbitrary traffic is **not automatically added to v0.1 scope**. This document records the integration pattern now; packaged broker delivery remains a scope choice.

For the simple integration, use a broker instance/listener dedicated to that VM's allowed capability set. A shared managed broker must receive authenticated VM/run identity out of band from a host adapter over a private host channel. It must never authorize operations based on an `X-VM-ID`, URL, or token claim supplied by guest code. A loopback listener alone does not authenticate a macOS user; when cross-user isolation is needed, the broker needs private IPC or a host-side authentication adapter. No real provider credential needs to exist in the guest in either model.

Broker policy names allowed operations, fixed upstream origins, resource scopes, payload limits, request/concurrency budgets, and optional spend limits. It replaces guest authentication headers with host-selected credentials, validates redirects and final destinations, and rejects arbitrary URL fetching, signing requests, raw shell execution, and management endpoints. Do not inject credentials into an unrestricted HTTP tunnel. Filter response headers, error objects, and logs that could echo credentials; disable endpoints that return credentials or mint unrestricted replacement tokens.

The agent receives the results and data needed to do its job, which may themselves be sensitive. Keeping a key out of the VM prevents direct key theft, but a compromised guest can still exercise any broker capability granted to it. Host policy, rate limits, auditing, revocation, and fail-closed broker failure are therefore part of this integration. Other host files and direct internet access remain independently controlled; `internet=false` plus the explicit broker grant is a useful configuration when the broker should be the guest's only external service path.

Applications that support a configurable API base URL or tool interface can often use an adapter endpoint. Software that insists on holding real credentials or opening end-to-end authenticated sessions itself may require changes or a host-side component. The design does not promise transparent compatibility with every agent application. A post-v0.1 proposal for a built-in, policy-driven broker, with manager-bound VM identity and no host listener, was accepted on 2026-10-09: [ADR 0005](decisions/0005-credential-broker.md) ([B01](tasks/B01.md)).

## Failure handling and durability

| Failure | Required behavior |
| --- | --- |
| CLI exits or socket disconnects | VM continues; clients can reattach or query the operation/execution |
| Manager crashes | Workers continue authorized runs, bounded journals collect results; replacement manager authenticates live workers and reconciles |
| Worker crashes | Reconcile ownership/teardown; enter TerminationUnknown until confirmed, then record failure and automatically clean disposable storage; preserve persistent disks |
| Guest panics or agent hangs | Capture bounded serial diagnostics; mark live guests Degraded, then stop on deadline; Failed requires confirmed termination |
| Network helper crashes | Network fails closed; VM remains inspectable with degraded networking; no direct-NAT fallback |
| Image preparation fails | No partially published artifact; release staging reservations and retain an error result |
| Host reboots | Mark prior live runs interrupted; no automatic service restart; retain persistent disks and reconcile disposable cleanup |
| User logs out | End VM execution within the session; attempt bounded shutdown, mark unconfirmed runs interrupted on next login and resume automatic job cleanup |
| Host sleeps | No keep-awake assertion by default; upon wake revalidate routes, policy, leases, and elapsed deadlines before resuming new flows |
| Log consumer is slow | Bounded spool and backpressure; on quota exhaustion truncate oldest retained logs with an explicit gap marker, never block host control indefinitely |
| Delete crashes midway | Durable tombstone keeps cleanup retryable; named volumes and host shares are untouched |

Manager reconciliation verifies UID, code identity where available, run UUID, generation, socket peer credentials, and a one-use reconnect challenge protected in the owner-only runtime directory. PID numbers alone are never capabilities. The worker holds actual resource leases until its process exits; the manager does not reuse them while worker state is uncertain.

Execution deadlines use a host clock that includes elapsed system sleep; on wake an expired job is cancelled before new guest operations are admitted. A sleeping host cannot enforce wall-clock termination at the exact deadline while it is asleep; the CLI documentation must state this. Host restart produces `lost/interrupted` results, not guessed exit codes.

Bound logs by bytes and retention: a 16 MiB ring per run and a 256 MiB per-user default total, with 24-hour retention for completed disposable-job metadata. Expose truncation and configured retention through the API. Audit records include operation ID, VM/run IDs, grant changes, denied-flow counts, lifecycle transitions, and errors, without secret payloads. Rate-limit hostile log and denial floods.

## Future features without premature implementation

### Snapshots and clones

Use separate identities for a VM, runtime run, image base, writable disk generation, and volume attachment now. That leaves space for a snapshot manifest containing parent IDs, content digests, guest/runtime versions, device profile, host compatibility data, and consistency level.

A future disk snapshot must quiesce or stop the VM and coordinate all included writable disks. An APFS file clone of a disk being written is not automatically application-consistent. Clones receive new VM IDs, MAC addresses, run IDs, network grants, and independent writable storage. Shared volumes and host shares require explicit reattachment choices. Cloned guests must reseed randomness and regenerate intended machine identity.

Full machine-state snapshots are a separate capability. Apple's APIs require a supported configuration, save a paused VM, and constrain restore compatibility. The installed SDK explicitly documents host-bound encryption, same-host restore, and possible incompatibility after software updates. Consequently this design does not promise portable Firecracker-style memory snapshots across Macs or arbitrary macOS versions. Validate the actual device profile with `validateSaveRestoreSupport()` during a future feasibility study. [Apple save API](https://developer.apple.com/documentation/virtualization/vzvirtualmachine/savemachinestateto(url:completionhandler:)), [restore API](https://developer.apple.com/documentation/virtualization/vzvirtualmachine/restoremachinestatefrom(url:completionhandler:))

Live TCP connections, host mounts, in-flight file copies, GPU jobs, and secrets need explicit snapshot policies. Neither copying disk files nor saving VZ state captures all external resources. Reserve capability negotiation rather than implementing placeholder snapshot commands in v0.1.

### GPU delegation

Reserve a host-service capability model whose grants name service identity, operation families, payload limits, and concurrency limits. A future guest request reaches a per-VM worker adapter, which calls a separately scoped GPU service with host-derived VM identity. Do not mount a general host socket directory into the guest or expose arbitrary Metal shader execution by default.

The first GPU integration may use an existing local inference service or a dedicated broker, subject to a later workload decision. Model weights can be shared read-only by the service while per-request state and quotas remain isolated. GPU execution occurs outside the VM boundary and needs its own validation and cancellation model. A snapshot/clone must drop in-flight GPU work and reauthorize service access. No GPU component is shipped in v0.1.

### Linux hosts

Accepted in [ADR 0006](decisions/0006-linux-host.md) on 2026-10-20, built in
phase L, and on `main` since 2026-10-26 (#204). Linux hosts run the same common layer, with KVM through Cloud Hypervisor
behind `VirtualMachineBackend`, `koala-net` as the network boundary, and
Landlock plus seccomp as the per-run confinement. The mechanism is in the
[Linux host design](linux-host.md). This document's v0.1 scope and gates do
not change.

### SDKs and compatibility

Generate or implement Python/TypeScript/Go clients from the reviewed API schema after the CLI contract stabilizes. Preserve explicit operation polling, streaming, cancellation, timeouts, typed errors, and capability discovery. Keep image/kernel policy and authentication on the server. A client must not duplicate admission decisions or guess runtime state from local files.

## Validation and performance plan

The numeric release targets are frozen in
[`performance-budgets.json`](contracts/performance-budgets.json) from the phase-1
baseline and decision [ADR 0004](decisions/0004-phase-1-gate.md). Record macOS
build, Mac model, physical RAM, power mode, kernel/runtime/image digests, storage
medium, network backend version and workload command for every result. R03 owns
the full production acceptance sample counts; phase-1 observations remain linked
as feasibility evidence and are not relabelled as release percentiles.

| Question | Measurement | Conditions |
| --- | --- | --- |
| Startup | API acceptance to worker start, VZ start, agent ready, and first workload response | Separate cached-image cold boot, repeated boot, and uncached image preparation; report p50/p95/p99 |
| Memory | Idle manager, idle network helper, idle worker, guest-touched memory, total host footprint and pressure | Measure components and aggregate at 1, 4, 8, 16 VMs, extending only while host reserve holds |
| Density | Maximum admitted and successfully running VMs at a defined workload/SLO | Same hardware and guest RAM; compare against a documented full-VM baseline |
| Lifecycle | Start/stop/remove/exec latency and failure rate under concurrency | Include cancellation, conflicting requests, and manager crashes |
| I/O | Disk throughput, VirtioFS small-file operations, network throughput/latency | Measure policy-helper overhead and include connection churn |
| Resource safety | Admission failures, host pressure, ENOSPC, FD exhaustion | Confirm typed failures and no deletion of persistent data |

Use a minimal idle Linux workload, an HTTP service, a small CI build, and a dependency-install job. Report cached startup independently from network/download time. Do not compare an idle Koala guest against a busy traditional VM or attribute all RAM to the language runtime. The helper's Go runtime is explicitly included in overhead measurements.

Functional tests must cover OCI command defaults, named users, whiteouts, private registry auth, immutable tags/digests, persisted filesystem contents, copy traversal, mount read-only enforcement, volume leases, log truncation, stream reconnect, timeout escalation, and crash recovery. Test startup rollback at every side-effect boundary.

Security tests run attacker-controlled guest-root programs. Exercise raw frames, IP/MAC spoofing, IPv4 fragmentation, malformed and oversized packets, UDP rebinding, IPv6 and mapped addresses, DNS rebinding, gateway aliases, host public IPs, VPN/route changes, peer-VM isolation, port publication, and flow revocation. Test every path that can cause a host network dial, including DNS and image retrieval separately. Fuzz guest RPC, file-copy, layer parsing, and network-policy parsers. Passing normal `curl` tests is insufficient evidence of isolation.

For a host-broker integration, verify that provider credentials never appear in guest environment, files, packet captures of the guest channel, images, logs, or results. Test unauthorized operations/resources, forged VM identity, redirect-based credential leakage, response echo endpoints, budget exhaustion, revocation of active requests, and broker termination. Treat developer-supplied brokers as separately trusted host software, not as automatically audited parts of Koala.

### Feasibility gates

| Gate | Evidence required | Consequence if it fails |
| --- | --- | --- |
| launchd ownership and session lifetime | Actual LaunchAgent manager crash/relaunch, CLI exit, worker/helper crash, logout/login, lock/unlock, App Nap/QoS and explicit service-stop tests; no duplicate owner or leaked child | Rework as independent worker jobs or revise lifetime contract before persistent core |
| Balloon and long-running memory | Device present from profile 1; fill/free page cache, inflate/deflate, hostile guest refusal, host pressure and aggregate framework/helper accounting | Retain device; revise active reclamation/admission and measured density; no unearned RAM credit |
| Sparse storage and density | APFS blank-ext4 clone/fallback timings, actual allocation, image expansion, concurrent growth, ENOSPC, unique filesystem identity and cleanup recovery | Revise defaults/headroom/template path before high-density claims |
| Direct VZ plus guest integration | Boot the pinned kernel/init, create and exec OCI processes, persist/restart an overlay root, clean shutdown | Revise guest adapter before implementing full CLI |
| Both Linux profiles | Full: systemd service management, Docker pull/run/network/volume/build, cgroup limits, restart persistence and clean shutdown; lean: direct execution and separate overhead measurements | Block release until required profile behavior passes; scope reduction requires a new decision |
| Host-enforced network policy | All denied-target tests pass from guest root, including live route changes; no helper admin API reachable from guest | Block secure-runtime release; no permissive fallback |
| Network dependency and placement | Approved backend builds/signs; dedicated/shared sessions tested at equal flow budgets, including framework XPC overhead, helper failure and session isolation | Select topology from measurements or review alternative backend with measured tradeoff |
| Host sandbox and signing | Dynamic grants, VZ, vsock, private IPC, and helper isolation work in signed distribution | Revise process/sandbox design and state actual guarantees |
| Persistent storage | Corruption, lease, copy, read-only, full-disk and recovery tests pass | Block persistence claims |
| Resource semantics | VZ bounds, reservation logic and overhead measurement support documented CPU/RAM/disk behavior | Adjust defaults/admission; do not claim unsupported quotas |
| Performance budget | Agreed hardware/workload baseline and numeric targets are established and tested | Keep performance claims provisional |

Network enforcement, helper footprint, sandboxing, and guest integration are design risks requiring prototypes; they are not reasons to skip the approved requirements.

## Implementation phases

Every task in every phase follows the mandatory [design → implement → test → verify → review loop](development.md), with a task record and acceptance evidence before completion. Phase gates do not replace the per-task loop.

The [implementation backlog](tasks/README.md) breaks these phases into 38 dependency-linked tasks with acceptance criteria, validation plans and review focus. It begins with [F01](tasks/F01.md); production-core tasks depend on the [F11 feasibility gate](tasks/F11.md).

1. **Feasibility and contracts.** Apply the accepted decisions, pin dependencies and run the gates above. Prioritize actual launchd lifetime/QoS, balloon reclamation and APFS allocation/density; these precede persistent-core implementation. Compare dedicated/shared Go networking and account for Apple's framework processes. Validate both guest profiles, storage, restricted networking and signing/sandbox behavior. Freeze configuration/API/guest schemas, defaults and measured performance budgets.
2. **Persistent core.** Implement state store, operations, image preparation, per-VM worker, resource admission, disk leases, start/stop/list/inspect/remove, and restart reconciliation. Test crash consistency before expanding features.
3. **Developer workflows.** Add disposable runs, persistent environments/services, `exec`, PTYs, streams, logs, timeouts, file copy, volumes, and explicit shares.
4. **Security and networking completion.** Ship host/LAN grants, DNS, publishing, route-change handling, secret injection and the guest-root adversarial suite. Verify stopped-only policy changes and peer-grant rejection. Cross-VM channels and live policy changes remain deferred. Earlier phases remain development builds until this passes.
5. **Distribution and v0.1 acceptance.** Sign/notarize, package the LaunchAgent setup and uninstall flow, publish the curated image/runtime manifest, validate JSON/API compatibility, execute benchmark matrix, and document limitations.
6. **Later releases.** Deliver SDKs, then separately scoped GPU integration, snapshots/clones, advanced scheduling, image building, restart policies, and x86 compatibility in a reviewed order.

Proposed source layout: `Sources/KoalaCLI`, `KoalaDaemon`, `KoalaCore`, `KoalaVZ`, `KoalaImages`, `KoalaStore`, `KoalaPolicy`, and `KoalaGuestProtocol`; `NetworkHelper/` for Go networking; `Guest/` for pinned guest build integration; `Contracts/` for reviewed API/protocol schemas; and `Tests/` split into unit, integration, adversarial, and benchmark suites. This is a layout proposal, not scaffolding created by this design task.

## Alternatives and tradeoffs

| Alternative | Decision and reason |
| --- | --- |
| One process owns every VM | Avoid initially: one crash and broad authority would affect every guest; measure whether per-VM overhead meets density needs |
| Shared network helper with one stack per VM | Evaluate alongside dedicated helpers in phase 1; stable session interface supports either, trading lower repeated overhead for a broader network failure domain |
| Foreground CLI is the VM owner | Insufficient for agreed background services and durable management |
| Direct VZ NAT or a shared bridge | Does not by itself establish the required host/LAN/peer policy; use the controlled packet path |
| Guest firewall only | Guest root can modify it; not the security boundary |
| Implement a new Swift TCP/IP stack | Avoid: large correctness/security burden; isolate a tested stack behind a narrow adapter |
| Adopt Apple's complete container CLI | Does not define Koala's persistent-VM, grants, recovery, and external API semantics; reuse lower-level components selectively |
| One general-purpose Linux VM runs all workloads | Conflicts with the intended per-environment kernel isolation |
| Eager RAM overcommit or VM pools | Defer until measured; no hidden sharing or pool contamination in v0.1 |
| Expose remote HTTP administration | Out of initial local-developer scope; would require a separate authentication and multi-user threat model |

## Requirement coverage

| Requirements | Design location |
| --- | --- |
| R01–R04, R14, R18–R19, R26, R31 | Architecture, process model, VM model |
| R05, R35 | API contract and future SDKs |
| R06–R09, R33 | Resource limits, admission, security policy, validation and benchmarks |
| R10–R11 | Snapshot/clone extension and compatibility constraints |
| R12 | Design-only artifacts; no runtime implementation |
| R13 | Deferred host GPU capability model |
| R15, R32 | Image pipeline and curated Linux profile |
| R16–R17, R27–R30 | Host-enforced networking, explicit grants, secrets and threat model |
| R20–R22 | VM modes, lifecycle, executions, failure handling |
| R23–R25 | Persistent volumes, file transfer, explicit host shares |
| R34 | API/CLI, logs, metrics, durable operations |
| R36 | Release phases and scope exclusions |
| R37–R38 | Guest profiles, stopped-only network edits and deferred peer grants |
| R39 | Mandatory per-task development workflow |

The user approved both guest profiles, the Go backend exception, and deferral of live policy changes and peer-VM grants on 2026-10-02. Phase 1 selected the dedicated helper, curated guest/runtime identities, wire schemas, profile defaults and measurable release budgets. Distribution channel and license remain release decisions.
