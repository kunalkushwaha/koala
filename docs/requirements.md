# Koala requirements

This document records the agreed v0.1 product scope for a general-purpose developer microVM management tool on macOS using Apple's Virtualization framework, and, since [ADR 0006](decisions/0006-linux-host.md), on Linux using KVM (R01, R18, R26 and R31 are amended). The feature scope, platform, implementation language, and security boundaries are agreed. Detailed behavior and numeric performance thresholds remain explicit follow-ups; they are not implied by approval of the feature scope. The [architecture proposal](design.md) and [API contract](api.md) resolve these details as proposed design decisions, without treating them as additional user-approved requirements. The implementation and its evidence are tracked in the [backlog](tasks/README.md).

## Product purpose

Developers should be able to run isolated workloads and build tools on top of the runtime. Representative workloads include AI agent sandboxes, CI jobs, and persistent services such as a Hermes agent. These are examples of intended use, not separate product editions or commitments to application-specific integrations.

Firecracker is the reference for low overhead, fast startup, isolation, and VM density. API compatibility, feature parity, and equivalent benchmark results have not been requested or established.

## Agreed release scope

| Area | Initial release | Later |
| --- | --- | --- |
| Platform | macOS 26 or newer on Apple silicon; ARM64 Linux workloads. Linux hosts (KVM, x86_64 first) in phase L per [ADR 0006](decisions/0006-linux-host.md) | Cross-architecture emulation |
| Images | Pull public and private OCI images; provide a ready-to-use Linux image | Build images from Dockerfiles |
| Guest profiles | Lean workloads plus a full Linux profile with systemd and Docker Engine | Additional profiles as separately scoped |
| Networking | Internet toggle, explicit host/LAN grants and publishing; policy edits require stop/restart | Live user-policy replacement and peer-VM grants |
| Workflows | Disposable jobs, persistent named VMs, background services, commands, shells, logs, exit codes, timeouts | Automatic service restart and host-reboot recovery |
| Storage | Persistent volumes, file copy, explicitly granted read-only or writable host-directory mounts | Snapshots and cloning |
| Resources | Per-VM CPU, memory, and disk limits | Advanced scheduling |
| Operations | Basic VM lifecycle, logs, resource usage, JSON output | Further operational capabilities as separately scoped |
| Extensibility | Define the API contract during design | SDK releases |
| GPU | Account for authorized delegation to a host service during design | GPU integration |

Later features are not v0.1 release dependencies. Their timing and detailed semantics remain to be determined.

## Confirmed requirements

| ID | Requirement | Scope |
| --- | --- | --- |
| R01 | Run on macOS using Apple's Virtualization framework, and on Linux using KVM through Cloud Hypervisor ([ADR 0006](decisions/0006-linux-host.md), 2026-10-20). | Foundation; Linux in phase L |
| R02 | Serve developers as a general-purpose microVM management tool. | Foundation |
| R03 | Accommodate agent sandboxes, finite CI workloads, and persistent services. | Initial release |
| R04 | Provide a CLI as the initial user interface. | Initial release |
| R05 | Allow developers to build on the runtime through an SDK. | Later delivery; language pending; API contract covered by R35 |
| R06 | Minimize host memory overhead beyond memory actually required by the guest workload. | Core quality requirement; measurement and target pending |
| R07 | Start workloads quickly. | Core quality requirement; readiness definition and target pending |
| R08 | Provide a VM isolation boundary stronger than ordinary containers that share a kernel. | Core security requirement; see R27 for the agreed threat model |
| R09 | Support many concurrent VMs, with better density than traditional VM setups. | Core quality requirement; comparison baseline and target pending |
| R10 | Support snapshots in a later release and account for that requirement during design. | Later capability; snapshot semantics pending |
| R11 | Support cloning in a later release and account for that requirement during design. | Later capability; clone semantics pending |
| R12 | Complete requirements gathering before designing and implementing the system. | Development process |
| R13 | Enable VM workloads to delegate GPU work to a GPU-backed service on the macOS host, where technically feasible. Direct GPU access inside the guest is not required. | Later delivery; account for delegation during design; supported operations and feasibility pending |
| R14 | Support Linux guests only in the initial release. | Initial release |
| R15 | Support both OCI images and ready-to-use Linux images as starting points for workloads. | Initial release; registry support covered by R32; distribution and compatibility details pending |
| R16 | Enable outbound internet access by default. | Initial release; subject to the network boundaries in R28 through R30 |
| R17 | Require explicit grants for access to host files, credentials, GPU services, and inbound ports. | Initial access policy; applies to GPU services when available |
| R18 | Target Apple silicon Macs running Linux guests. Intel Mac support is outside the initial scope. Also target Linux hosts on x86_64 (first) and ARM64, each running guests of its own architecture (ADR 0006). | Initial release; Linux in phase L |
| R19 | Implement the CLI, manager and VM runtime in Swift; allow a Go networking backend subject to feasibility benchmarks and security tests. SDK languages and any Linux guest-agent language remain open. | Accepted implementation constraint; Go exception approved 2026-10-02 |
| R20 | Support disposable jobs with automatic cleanup. | Initial release; failure and retention policies pending |
| R21 | Support named persistent VMs that retain their disks across stops and starts, and can run services in the background. | Initial release |
| R22 | Run guest commands, open interactive shells, stream logs, return workload exit codes, and enforce execution timeouts through the CLI. | Initial release |
| R23 | Support persistent volumes for workload data. | Initial release; volume lifecycle details pending |
| R24 | Copy files into and out of VMs. | Initial release |
| R25 | Support explicitly granted host-directory mounts with read-only or writable access. | Initial release |
| R26 | Workloads are native to the host: ARM64 on Apple silicon and ARM64 Linux, x86_64 on x86_64 Linux. Cross-architecture emulation stays out of scope (ADR 0006). | Initial release boundary; Linux in phase L |
| R27 | Treat guest code as potentially malicious and protect the host and other VMs, while trusting the developer who controls Koala. | Initial threat model |
| R28 | Allow internet access to be disabled per VM. | Initial release |
| R29 | Require explicit permission for guest access to host network services and LAN devices. Block peer-VM destinations in v0.1; future peer access requires explicit grants. | Initial security boundary; peer-VM grants deferred |
| R30 | Bind published ports to localhost by default; require explicit configuration for broader exposure. | Initial release |
| R31 | On macOS, require macOS 26 or newer. On Linux, require Ubuntu 24.04 LTS or newer with kernel 6.12 or newer (ADR 0006, D3, changed 2026-10-21). | Initial release; Linux in phase L |
| R32 | Pull OCI images from public and private registries and provide a ready-to-use Linux image. | Initial release |
| R33 | Provide per-VM CPU, memory, and disk limits. | Initial release; limit semantics and defaults pending |
| R34 | Provide basic VM lifecycle commands, logs, resource-usage reporting, and JSON output. | Initial release; exact command and output contracts pending |
| R35 | Define the developer API contract during design so SDKs can be delivered later. | Initial design requirement; transport and compatibility policy pending |
| R36 | Defer Dockerfile image building, advanced scheduling, automatic service restart, and host-reboot recovery. | Later delivery |
| R37 | Ship both a lean workload profile and a full Linux profile with systemd and tested Docker Engine support; measure and test them separately. | Initial release; approved 2026-10-02 |
| R38 | Require a stopped VM to edit network policy, with changes applied on next start; defer live user-policy replacement and peer-VM grants. Retain host route/VPN revalidation and fail-closed enforcement. | Initial release boundary; approved 2026-10-02 |
| R39 | Every implementation task must complete design → implement → test → verify → review, with recorded acceptance criteria and evidence; failed gates loop back before completion. | Mandatory development process; all phases including feasibility |

These are desired outcomes, not verified properties of an implementation. The agreed access policies define which host resources and network destinations a workload may use; VM isolation and policy enforcement both need validation.

## Initial workflow acceptance criteria

- A developer can run a finite job in a disposable VM, observe its output, obtain its exit code, and have the disposable VM cleaned up automatically. Failure cleanup and diagnostic retention still need a policy.
- A developer can create a named VM, write data to its disk, stop it, and start it again with that data retained.
- A service can continue running in a VM after the launching CLI command returns. Automatic service restart and recovery after host reboot are deferred.
- A developer can run a command or open an interactive shell in a running VM. A command exceeding its configured timeout is terminated; descendant-process handling and the returned timeout status remain to be specified.
- Persistent volumes can retain workload data independently of an individual job. Attachment and deletion rules remain to be specified.
- A developer can copy files in both directions and explicitly share a host directory as read-only or writable. A read-only share must reject guest attempts to modify host files through that share.
- Without explicit grants, a guest cannot access host files or credentials, GPU services, host network services, LAN devices, or other VMs. Attempts must be tested from potentially malicious guest code, including code running as guest root.
- Disabling a VM's internet access prevents outbound internet communication. How this interacts with separately granted local connections remains to be specified.
- A published port is reachable through host loopback by default and is not exposed to the LAN unless the developer explicitly configures broader exposure.
- A developer can pull a public OCI image and an authorized private OCI image. Registry credentials must not become guest credentials merely because they were used to pull an image.
- A developer can select a lean profile for small workloads or a curated full Linux profile for systemd services and Docker Engine. Full-profile acceptance includes service management, Docker pull/run/build, container networking/limits, and persistent engine data across VM restarts.
- Network configuration changes require stop, spec replacement and explicit start. Peer-VM grants are rejected in v0.1; host-route changes must still close flows that become disallowed.
- A developer can set and inspect each VM's CPU, memory, and disk limits. Exact enforcement, accounting, and exhaustion behavior must be specified and tested before release.
- Lifecycle and inspection operations provide JSON output suitable for scripts, alongside logs and resource-usage reporting. Schema and error contracts remain design deliverables.

## Details to resolve before implementation

These details refine the agreed scope. Resolve them in the design and acceptance specification; changes that add features or weaken the agreed security boundaries require a scope decision.

### Images and workload execution

- Supported ready-to-use Linux distributions and how images are obtained, updated, and verified.
- Private registry authentication and credential storage, supported registry behavior, and whether local image imports are needed.
- Expected OCI image behavior: entrypoint and command, environment, working directory, user, and handling of images without an ARM64 variant.
- Execution options: working directories, environment variables, user identity, cancellation, descendant-process handling, and timeout status.
- Whether serial console or SSH access is required in addition to the agreed interactive shell.
- Cleanup of disposable jobs after failure or cancellation, diagnostic retention, and separation from persistent volumes.
- Host sleep/wake behavior and handling of interrupted operations. Automatic service restart and host-reboot recovery are later work.

### VM lifecycle and resource management

- Exact basic lifecycle command set and state transitions; whether pause/resume belongs in the initial release.
- CPU, memory, and disk limit semantics and defaults; concurrent VM admission, overcommit, and behavior when host resources are exhausted.
- Startup, shutdown, and operation timeout behavior.
- Whether batch creation or multi-VM groups belong in the initial release.

### Storage and host integration

- Persistent volume attachment, ownership, explicit deletion, and concurrent access rules.
- Disposable disk cleanup, disk size limits, and host disk exhaustion behavior.
- File-copy behavior and host-directory mount semantics, including permissions and symbolic links.
- Required host-to-guest communication and guest agent capabilities.
- Secrets delivery, exposure, and lifetime.

### Networking and security

- Any finer-grained internet egress restrictions, such as destination allowlists. (Named-host allowlists with the internet off: [W19](tasks/W19.md).)
- Interaction between disabled internet access and explicitly granted local connections.
- Port publishing protocols, address selection, and collision behavior.
- Grant configuration, scope, persistence, and revocation for host files, credentials, GPU services, and inbound ports.
- Privilege requirements for installation and routine use.
- Detailed isolation tests and the approach to security validation, including resistance to guest-root attempts to bypass network and host-resource policies.

### Developer interfaces and operations

- Developer API operations, transport, access control, and compatibility contract; SDK languages can be selected for later delivery.
- JSON schemas, stable error codes, log retention, resource-usage definitions, and any need for event streaming.
- Configuration format, versioning, compatibility policy, installation, upgrades, and distribution.
- Open-source licensing and supported extension points.

## Later feature details

### Snapshots and clones

- Disk-only snapshots versus full machine state, including memory.
- Whether snapshot operations may pause a running workload.
- Same-host restore versus portability across Macs and macOS versions.
- Clone identity, network identity, disk independence, and treatment of secrets.

Framework support and constraints must be investigated during design before making snapshot or portability guarantees.

### GPU access

GPU integration is deferred beyond v0.1, with delegation to a GPU-backed service on the macOS host accepted as the access model. Workloads remain in the VM and request GPU operations from the host service. Direct GPU access inside the guest is not required. Initial design must account for this extension; its transport, service implementation, and supported operations remain open.

- Intended workloads: AI inference, model training, general-purpose GPU compute, graphics, or a combination.
- Whether Koala supplies the GPU service, integrates with existing host services, or supports both.
- Granularity of explicit GPU service grants and the operations each VM may request.
- Required libraries and APIs, and whether application changes are acceptable.
- Desired behavior when acceleration is unavailable.
- Concurrent GPU use, resource limits, cancellation, and isolation between workloads.
- Effects on snapshot and clone semantics for active GPU workloads.

Initial feasibility check on 2026-10-02: Apple's [Linux Virtio graphics configuration](https://developer.apple.com/documentation/virtualization/vzvirtiographicsdeviceconfiguration) and installed SDK headers describe a virtual graphics device with display scanouts. This does not establish support for general-purpose GPU compute or GPU passthrough into Linux guests. The reviewed public interface did not establish a supported direct compute path; feasibility remains open. Apple's container project also has a [GPU passthrough discussion](https://github.com/apple/container/discussions/62), including a maintainer statement from June 2025 that its project did not support passthrough at that time; that statement is historical and does not by itself prove current framework limitations.

The accepted delegation model places GPU execution outside the guest's VM isolation boundary. The service's access controls, request handling, data separation, and resource limits must be assessed against the agreed threat model. Transparent compatibility for arbitrary GPU applications inside a VM is not an agreed requirement.

## Performance acceptance criteria to define

| Outcome | Measurement to agree before setting a target |
| --- | --- |
| Fast startup | Report process launch, guest boot, and workload-ready latency separately; distinguish cold and warm image caches. |
| Low memory overhead | Separate configured guest RAM, idle guest consumption, runtime overhead, and total host memory pressure. |
| High VM density | Specify Mac model, host RAM, per-VM resources, workload, and acceptable performance under load. |
| Responsive lifecycle | Measure creation, execution, shutdown, and cleanup under concurrent use. |
| Strong isolation | Define protected resources, allowed access, and explicit negative tests against the agreed threat model. |

No numeric performance targets are agreed yet. Benchmark hardware, guest image, workload, and comparison baseline must be recorded with results.

## Current scope boundaries

- Snapshots and cloning are future capabilities that must influence design; they are not initial-release commitments.
- GPU delegation to a host service is accepted for later delivery; direct guest GPU access is not required. GPU workload scope remains open.
- Initial guests are Linux only, with OCI images and ready-to-use Linux images supported as starting points. User-supplied kernel and root filesystem support is outside the agreed initial image scope.
- The full Linux profile supports a tested Docker Engine inside the guest. Koala-native Docker API compatibility, Docker Compose integration and a Koala Dockerfile build API remain outside v0.1; running Docker builds inside the guest is supported.
- Initial hosts are Apple silicon Macs with native ARM64 Linux workloads. Intel Mac support is outside the initial scope; x86 compatibility is deferred. ADR 0006 adds x86-64 Linux hosts, with native x86-64 Linux workloads.
- The controlling developer is trusted; protection from a malicious Koala administrator or a compromised host is outside the agreed initial threat model.
- Swift is selected for the CLI, manager and VM runtime, with an approved Go networking-backend exception. Dedicated versus shared network-helper placement is selected after phase-1 measurements; SDK languages remain open.
- Both lean and full Linux profiles are in v0.1. The full profile supplies systemd and tested Docker support; an arbitrary OCI Ubuntu image does not imply those capabilities.
- Live network-policy replacement and peer-VM grants are deferred. Explicit host-service grants, including access to a developer-supplied credential broker, remain in v0.1.
- A GUI, cloud orchestration, and Firecracker API compatibility have not been requested; their inclusion would require a scope decision.

## Requirements status

On 2026-10-02 the user approved all three review decisions: both guest profiles, the Go networking exception, and deferral of live policy updates and peer-VM access. [ADR 0001](decisions/0001-network-backend.md), [ADR 0002](decisions/0002-guest-profiles.md), and [ADR 0003](decisions/0003-release-scope.md) record the accepted choices. Phase-1 feasibility remains required.

The initial product scope is agreed and provides the baseline for an architecture proposal. The design must specify lifecycle behavior, resource enforcement, image compatibility, storage ownership, network policy enforcement, API contracts, and failure handling against this baseline. Numeric performance thresholds and benchmark conditions remain unagreed and must be established before performance acceptance can be claimed. This document does not claim that every detailed requirement is frozen or that feasibility has been demonstrated.

## Additional scenario raised during design

The user asked whether an agent can run inside Koala without receiving host credentials, while a host application communicates with the guest service and mediates access to external services. The design includes this pattern using explicit host-service grants and a credential-holding host broker, plus localhost publication for host-to-guest requests. This does not require a grant to copy secrets into the VM. Delivery of a built-in Koala broker or provider-specific integrations has not been added to the approved v0.1 scope; developer-supplied host services can use the agreed communication primitives.
