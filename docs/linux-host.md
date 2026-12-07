# Linux host design

Status: **Accepted** with [ADR 0006](decisions/0006-linux-host.md) on
2026-10-20, and **built** through phase L
([tasks](tasks/README.md#6--linux-host-adr-0006)). The sections below are the
design; this first section says what was built and where it differs. Evidence
is in the task records, not here.

## As built (2026-10-25; on `main` since 2026-10-26, shipped in 0.1.0-preview.15)

![Koala on a Linux host: the CLI, the manager as a systemd user service, the
helpers, and each VM's processes in their own namespaces](diagrams/linux-architecture.svg)

- **Installs** from a `linux-amd64` archive or a `.deb` ([L09C](tasks/L09C.md),
  [L09E](tasks/L09E.md)). Release builds link the Swift runtime in; the
  pinned `cloud-hypervisor` v52.0 and `virtiofsd` v1.13.3 ship byte for byte
  ([`packaging/linux/vm-tools.json`](../packaging/linux/vm-tools.json)). Each
  user's `koala system install` copies the manager and helpers into
  `~/.local/share/koala/versions/V/` and runs a systemd user service.
- **The runtime** is published, signed with `koala-release-2`:
  `ghcr.io/kunalkushwaha/koala-runtime`, tag `0.1.0-linux-amd64.3`
  ([L05D2](tasks/L05D2.md)), which the released packages pin. Tag
  `0.1.0-linux-amd64.4` (`sha256:11f7e5bd…`, published 2026-11-02,
  [C23](tasks/C23.md)) drops the full image's `/.dockerenv`; it boots only
  with C23's Koala, so the next package pins it together with C23. Tag
  `0.1.0-linux-amd64.5` (`sha256:4b9073ee…`, published 2026-11-03,
  [R05B4B](tasks/R05B4B.md)) is R05B's runtime: our own 6.18.60 kernels,
  `koala-init` (guest protocol 1.1), the trimmed full image and reproducible
  images.
- **The Mac's acceptance suites pass on Linux** ([L08](tasks/L08.md)), with the
  recorded differences in [L08F](tasks/L08F.md). The gate was closed on the
  user's decision on 2026-10-26, with the developer-attended session (S01C3)
  and S02A2's installed-package checks not run.

### What differs from the design below

- **`koala-confine` launches the VM's processes** ([L07E2](tasks/L07E2.md),
  [L07E3](tasks/L07E3.md)). Linux has no sandbox applied from outside a
  process, as Seatbelt is, so a small C launcher confines itself with each
  program's profile (no_new_privs, Landlock, seccomp, a self-check) and execs
  it. It also stays as the program's supervisor: Landlock cannot restrict
  Unix-socket connects by path, so every `connect()` reaches it through a
  seccomp user notification, and it allows only sockets inside the run.
  Since [L10A](tasks/L10A.md) it resolves the path beneath the allowed
  directory with no symlink (`openat2`, `RESOLVE_BENEATH |
  RESOLVE_NO_SYMLINKS`), requires a socket, and connects to that descriptor.
  It refuses to run under a seccomp listener that is not Koala's.
- **Helpers that connect no Unix socket** ([L10A](tasks/L10A.md)): the broker
  and `koala-net`'s session are not supervised, so their filters refuse
  `socket(AF_UNIX)` and allow `socketpair` for stream pairs only. Every Koala
  filter refuses nested namespaces (`clone` and `unshare` with `CLONE_NEW*`,
  `setns`; `clone3` is ENOSYS).
- **Namespaces and a private `/proc`** ([L09F](tasks/L09F.md), from
  0.1.0-preview.13): where the host
  allows user namespaces, which Ubuntu does only for programs its AppArmor
  policy names, so the `.deb` installs `/etc/apparmor.d/koala`. Since
  [L10B](tasks/L10B.md) that profile names only the package's root-owned
  `koala-confine`, and the manager starts each namespaced helper through it
  (the gateway, `Namespaces.route`); before, it also named copies under
  each user's home, which any local user could write:
  - the broker, `koala-net`'s session and the image extractor each run in
    their own user, PID and mount namespaces, with a private `/proc`;
  - each VM's worker, `cloud-hypervisor`, `virtiofsd` and network device
    share their own user, PID, mount and network namespaces, with only
    loopback. The worker's supervisor is an inner `koala-confine` inside them
    and in the worker's Landlock domain, because Landlock lets a process read
    another's memory only within its own domain.

  Without the profile, the helpers run as before; `koala system check` says
  which.
- **Core dumps** ([L09D](tasks/L09D.md)): `RLIMIT_CORE` does not stop
  systemd-coredump. The manager, broker, extractor, `koala-net`'s session and
  the CLI are not dumpable at all. The VM's processes must stay dumpable for
  their supervisor, so they inherit `coredump_filter` 0: a core holds
  registers, never memory or the guest's RAM.
- **Spawned programs start with no signal blocked** ([L09G](tasks/L09G.md)).
  Before, a spawn from a Swift thread passed that thread's mask on.

![How Koala confines a VM on Linux](diagrams/linux-confinement.svg)

## Goal

Run Koala on Linux with the same CLI, `/v1` API, VM spec, policy templates,
broker and security claims as on macOS. The things that differ are the parts
the host has to provide: the hypervisor, the process sandbox, the service
manager, the secret store and the file system calls.

## Layers

```
┌──────────────────────────── common (one code base) ───────────────────────────┐
│ CLI · /v1 API · VM spec · state store · jobs, exec, logs, cp · image pipeline │
│ runtime bundles · broker and policy templates · admission                     │
├──────────────────────────────── protocol seams ───────────────────────────────┤
│ VirtualMachineBackend · NetworkSessionProvider · WorkerConfinement (new)      │
│ InstallTools / ManagerControl · NamedSecretStoring · RegistryCredentialStore  │
│ BrokerCredentialStoring (new) · HostResourceSampling · WorkerProcessIdentity  │
│ WorkerExecutableVerifying · DiskCloning (new) · HostEventObserving (new)      │
├────────────── macOS adapters ──────────────┬────────── Linux adapters ────────┤
│ VZ via VZVirtualMachineManager             │ KVM via CHVirtualMachineManager  │
│ Seatbelt per run + App Sandbox helpers     │ Landlock + seccomp + cgroup leaf │
│ launchd LaunchAgent                        │ systemd --user unit              │
│ login Keychain                             │ encrypted file / Secret Service  │
│ APFS clonefile, F_FULLFSYNC                │ FICLONE, copy_file_range, fsync  │
│ PF_ROUTE, IOKit power                      │ rtnetlink, logind PrepareForSleep│
│ code signature checks                      │ pinned SHA-256 executable checks │
├────────────────────────────────────────────┴──────────────────────────────────┤
│ shared: koala-net (Go, gVisor netstack), vminitd, guest tools, koala-transfer │
│ runtime bundles: one per (architecture, device profile), one trust root       │
└───────────────────────────────────────────────────────────────────────────────┘
```

## Process model on Linux

| macOS process | Linux process | Notes |
| --- | --- | --- |
| `koala-manager` (launchd LaunchAgent) | `koala-manager` (systemd `--user` unit `koala-manager.service`) | Same API socket, `0600`, peer UID checked with `SO_PEERCRED` instead of `getpeereid`. |
| Worker: `koala-manager worker`, owns the `VZVirtualMachine`, under `sandbox-exec` | Worker: `koala-manager worker`, drives one `cloud-hypervisor` child over its REST-on-UDS API | Both the worker and `cloud-hypervisor` are confined per run. `cloud-hypervisor` handles guest device input, so its confinement is the stricter one. |
| (inside VZ's XPC service) | `virtiofsd`, one per share | Started only when the VM has shares, confined to that share. |
| `koala-net` (App Sandbox, `KoalaNet.app`) | `koala-net` (Landlock + seccomp) | Same binary source and policy engine. |
| `koala-image-extractor` (App Sandbox, no network) | `koala-image-extractor` (Landlock, seccomp, no network) | |
| `koala-broker` (App Sandbox, Keychain) | `koala-broker` (Landlock, seccomp, its own secret store) | |
| `koala-transfer` | `koala-transfer` | `koala-transfer.c` already has `#ifdef __linux__` branches. |
| (none: Seatbelt is applied from outside) | `koala-confine`, one per VM, and one inside its namespaces | As built (L07E2, L09F2): confines each VM process before exec and supervises its Unix connects. |

The supervision tree, run directories, inherited descriptors and the bootstrap
handshake stay the same. Linux has no `POSIX_SPAWN_CLOEXEC_DEFAULT`, so the
spawn helper closes every descriptor except the listed ones with
`close_range(…, CLOSE_RANGE_CLOEXEC)` before `exec`.

**A worker's hypervisor processes do not die with it on Linux
([L07G1](tasks/L07G1.md)).** VZ's process ends with its worker; Cloud
Hypervisor, `virtiofsd` and the network device are separate processes.
A parent-death signal cannot tie them: it follows the spawning thread,
and Swift's pool threads come and go. Instead, the manager's runtime
reaps every process of the run before it confirms a worker absent. These
are this user's processes whose arguments name the run's hypervisor
directory, each pinned by a pidfd before it is killed. A run whose
processes cannot be reaped stays uncertain.

## Where Koala depends on macOS

From a code inventory on 2026-10-20 (line numbers at commit `161e58b`):

- **No platform guards anywhere.** There is no `#if os(...)` or `canImport`
  in `Sources/`. The only `#if` lines are `KOALA_FAULT_POINTS` and
  `arch(arm64)`.
- **Absent APIs.** The code never uses os_log, XPC, NSWorkspace,
  SystemConfiguration, Network.framework or kqueue.
- **CryptoKit** appears in about 40 files. swift-crypto's `Crypto` offers the
  same API on Linux.

| Area | macOS code | Seam today | Linux adapter |
| --- | --- | --- | --- |
| VM | `ContainerizationVZBackend` (`Sources/KoalaWorker/ProductionVZWorker.swift:122`), `WorkerVMM` (:76-92), balloon and command line via `WorkerDeviceExtension` (:53-74), static guest network (:94-120) | `VirtualMachineBackend` (:42-51) and capability protocols (`NetworkReattaching`, `GuestExecutionBackend`, `GuestTransferBackend`, `GuestSecretDelivering`) | `CHBackend` using `CHVirtualMachineManager`; balloon and command line go into the Cloud Hypervisor config. |
| Worker validation | Fixed checks for `seatbelt-per-run`, `linux/arm64` and the adapter commit (`ProductionVZWorker.swift:1200, 1222, 1230`) | none | Checked against the host's expected values, not literals. |
| Worker spawn | `/usr/bin/sandbox-exec` + `posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT` (`Sources/KoalaRuntime/ProductionWorkerRuntime.swift:188-195, 315-356`), `F_SETNOSIGPIPE` (:95) | none | New `WorkerConfinement` seam (see below); `close_range`; `MSG_NOSIGNAL`. |
| Process identity | `proc_pidinfo` (`ProcessIdentity.swift:5-20`) | `WorkerProcessIdentityReading` (`RuntimeModels.swift:97`) | **Done (L06B):** `BOOT_ID:STARTTIME`, from `/proc/sys/kernel/random/boot_id` and field 22 of `/proc/<pid>/stat`. No pidfd: the runtime never signals a worker by pid. |
| Executable verification | `SecStaticCode` (`ProcessIdentity.swift:23-61`) | `WorkerExecutableVerifying` | **Done (L06B):** the identifier is `sha256:<hex>` of the installed `koala-manager`, taken from the verified `install.json` (written into the configuration by L06F). The file checks match macOS's; the open descriptor is hashed (0.10 s for a 204 MB debug build). |
| Sandbox | Seatbelt profile (`WorkerSandboxProfile.swift:26-101`), private `sandbox_check` (`KoalaSandboxSupport`), manifest mechanism (`RuntimeManifestParser.swift:160-169`) | none | Landlock + seccomp + cgroup; self-check from `/proc/self/status` plus a refused probe. |
| Network | `DedicatedNetworkSessionProvider`: `socketpair(AF_UNIX, SOCK_DGRAM)` packets, spawns `koala-net` with fds 3-5 (:430-500); confinement check via code signature (`NetworkHelperConfinement.swift:20-54`) | `NetworkSessionProvider` (`NetworkModels.swift:239-255`) | Same provider; the attachment from Cloud Hypervisor to `koala-net` is L03's decision (see Networking). |
| Routes and sleep | `PF_ROUTE`, `sysctl NET_RT_DUMP` (`HostRoutes.swift:81-190`), IOKit power (`HostRouteMonitor.swift:169-221`) | none | New `HostEventObserving` seam: rtnetlink and logind `PrepareForSleep`. |
| Resources | `DarwinResourceSampler`, `DarwinMemoryPressureMonitor` | `HostResourceSampling` (`ResourceModels.swift:148`) | **Done (L06B):** `LinuxResourceSampler`, below. |
| Storage | `clonefile` / `copyfile(COPYFILE_DATA_SPARSE)` (`DiskStorageService.swift:458-535`), `renamex_np` (:155, 380, 431), `st_birthtimespec`, `F_FULLFSYNC` (`LogSpool.swift:399`) | none | New `DiskCloning` seam: `ioctl(FICLONE)`, else `copy_file_range` with `SEEK_DATA`/`SEEK_HOLE`; `renameat2(RENAME_NOREPLACE)`; `statx` birth time; `fsync`. |
| Secrets | `KeychainNamedSecretStore`, `KeychainCredentialStore` | `NamedSecretStoring` (`NamedSecret.swift:40`), `RegistryCredentialStore` (`CredentialStore.swift:30`) | Linux secret store (decision D5). |
| Broker | `BrokerCredential` uses `SecKeychainOpen`/`SecItem*` directly (`EchoGuard.swift:50-120`); `SecKey` RSA (`GitHubApp.swift:37-101`); `SecTrust` pinning (`Engine.swift:699` and three other sites) | none | New `BrokerCredentialStoring` seam; swift-crypto `_RSA`; pinning through NIOSSL / AsyncHTTPClient. |
| Install | `~/Library/...` paths, plist, `launchctl`, ad-hoc `codesign` (`Installer.swift:22-31, 294-420`); `KoalaServiceController` calls `launchctl` directly | `InstallTools` / `ManagerControl` (`Installer.swift:48, 66`); none in the client | systemd `--user` unit, `systemctl --user`, XDG paths; service controller moves behind `ManagerControl`. |
| HTTP streaming | `URLSession.AsyncBytes` (`BoundedHTTP.swift:58`) | none | **Done for the registry (L06C):** `RegistryTransport` on SwiftNIO and NIOSSL, not AsyncHTTPClient, which cannot attach a pin check to its own connections. See [Registry access](#registry-access). |
| libc | About 70 files `import Darwin` for sockets, `stat`, `flock`, `posix_spawn` | none | A small `KoalaSystem` module re-exporting Glibc or Darwin with shims for `getpeereid`, `SO_NOSIGPIPE`, `F_GETPATH`, `st_*timespec`, `renamex_np`. |

| Module | Linux status |
| --- | --- |
| KoalaCore, KoalaAPI, KoalaConfiguration, KoalaLogs, KoalaManager, KoalaExecution, KoalaJobs, KoalaTransfer, KoalaTransferHost, KoalaCLI | libc shim and swift-crypto only |
| KoalaRuntimeBundle, KoalaStorage | libc shim plus host-specific constants and calls |
| KoalaWorker, KoalaRuntime, KoalaNetwork, KoalaResources, KoalaSecrets, KoalaImage, KoalaBroker, KoalaInstall, KoalaClient | Linux adapter behind a seam |
| KoalaRelease, KoalaSandboxSupport, KoalaHarness | macOS-only; excluded from the Linux build |
| NetworkHelper (Go), `koala-transfer.c`, ContainerizationEXT4 and Archive | portable as they are |

## VM backend

- **Upstream.** `CHVirtualMachineManager` in the pinned containerization
  starts one `cloud-hypervisor` per VM and drives it through the
  `CloudHypervisor` Swift package over its REST-on-UDS API.
- **Devices.** virtio-blk for every ext4 disk, virtio-fs with one `virtiofsd`
  per share, virtio-net, hybrid vsock to `vminitd` on port 1024, serial to the
  boot log, and the balloon.
- **The guest side does not change.** The guest contract is the same
  `vminitd` protocol, so the guest protocol, the lean and full profiles,
  OverlayFS and the full profile's systemd and Docker behave as on macOS.
- **Device profile 2.** The new identity is
  `device-profile: 2 (cloud-hypervisor)`. It differs from profile 1 (VZ) in
  device enumeration, the kernel command line and the console device. Bundles
  name their profile, and the worker refuses a mismatch.
- **Upstream test gap.** Containerization runs only the cross-platform subset
  of its integration suite on Linux. L02 therefore proves boot, exec, stop,
  balloon, shares and Docker on a real KVM host before any production code
  depends on it.

**Built (L07D).** `ContainerizationBackend` runs on either hypervisor through
a `WorkerMachine`: VZ on macOS, and `CHWorkerMachine` on Linux. The Linux
machine provides:

- `CHVirtualMachineManager` with the pinned tools from the plan;
- the run's short runtime root (`…/c/<8 hex>`; Cloud Hypervisor's sockets
  must fit 108 bytes);
- the console in `console.log`, relayed to the serial output;
- the balloon device, and the full profile's writable root;
- a guest power-off detected through the API socket.

Lean and full VMs boot, run executions and transfers, and stop, under the
confined worker (`scripts/test-l07d.sh`).

## Networking

The policy engine does not change: `koala-net` with gVisor netstack, one
helper per VM, immutable session policy, host-derived identity and broker
grants. What changes is how guest frames reach it. Containerization expects a
TAP device that already exists, and creating one needs `CAP_NET_ADMIN`.

| Option | How | Privilege | Risk |
| --- | --- | --- | --- |
| A. vhost-user-net backend in `koala-net` | Cloud Hypervisor connects to a Unix socket owned by `koala-net`, which serves the virtio-net queues from shared memory | None | Needs a vhost-user implementation in Go and a new `CHInterface` conformance; most code, cleanest result. |
| B. Namespaced TAP passed by descriptor | A short-lived helper in a new user and network namespace creates a TAP, passes the descriptor to Cloud Hypervisor; a second TAP in the same namespace, bridged inside it, is passed to `koala-net` | Unprivileged user namespaces | Ubuntu 24.04 restricts unprivileged user namespaces through AppArmor, so this needs a shipped profile. The namespace's kernel stack sits in the packet path. |
| C. Pre-created user-owned TAP | `ip tuntap add mode tap user $USER` once at install, as root; `koala-net` and Cloud Hypervisor share it through a namespace with no route out | One documented `sudo` step | Breaks the macOS "never sudo" property; device count fixed at install. |

**Order of preference:** A, then B, then C. C is used only if the user
accepts D4. With any option, a VM's only route to anything is `koala-net`.
Each VM gets a fresh network namespace with no interface except the one
`koala-net` serves, so a mistake in TAP plumbing fails closed (no
connectivity) rather than open (host network).

**Measured ([L03A](tasks/L03A.md), 2026-10-21): Option A works with no
privilege.**

- Cloud Hypervisor and `koala-net` (a Go vhost-user-net backend in front of
  the unchanged session) both ran as the user with no capabilities, in a
  container with no `/dev/net/tun`.
- Guest policy, spoofing refusals and failing closed when `koala-net` dies
  all held.
- With vhost-user there is no TAP and no interface on the host at all. The
  hypervisor needs no network access, which L04 can enforce.
- Options B and C are not needed, so D4's `sudo` step is not needed for
  networking.

L03 also re-runs the F06 and S01 network policy suites unchanged against the
chosen attachment. The policy tests are the acceptance gate, not the plumbing.

**Built ([L07F1](tasks/L07F1.md), [L07F2](tasks/L07F2.md)).**

- **The manager's side is the macOS one.** It opens the session (`koala-net
  --production`) and passes the worker its end of the packet socketpair,
  one frame per datagram.
- **The worker starts the VM's device,** `koala-net --vhost-user`, as its
  own child under `koala-confine`.
  - Its profile names no path but its program and `/proc`, and allows no
    Unix connect and no TCP.
  - It inherits the listening socket, which the worker binds in the run's
    hypervisor directory; the packet socket; and a control socket.
- **Cloud Hypervisor connects** to the device as a vhost-user frontend. The
  guest gets `192.168.127.2/24` and MTU 1500, as on macOS. There is no TAP,
  so L02C3's MTU failure cannot happen.
- **Reattach replaces only the device's frames socket.** The VM and Cloud
  Hypervisor's connection are untouched, as VZ's NIC stays up.
- **When the session ends, the device detaches:** it drops frames, and
  never invents connectivity.

## Confinement

Every process that parses guest-controlled input runs inside a per-run
confinement that it verifies before it reads any guest input. Those processes
are `cloud-hypervisor`, `virtiofsd`, `koala-net`, the extractor and the
broker.

**Mechanisms:**

- **Filesystem (Landlock).** Read-only access to the kernel and read-only
  disks; read-write access to this run's writable disks, run directory and
  granted shares; `/dev/kvm`, `/dev/net/tun` only if option C is chosen.
  Nothing else in `$HOME`, so another VM's disks and the secret store are
  unreachable.
- **Network (Landlock TCP rules, and seccomp for every other socket).** No
  outbound network for `cloud-hypervisor`, `virtiofsd` and the worker.
  Landlock governs TCP only, so their seccomp filters also refuse
  `socket()` and `socketpair()` for any family but `AF_UNIX` (`EACCES`:
  no UDP, ICMP or netlink; built, L08F2, with the escape probe's UDP,
  ICMP and netlink attempts). There is no empty network namespace (a user
  namespace is needed for one, which Ubuntu's AppArmor restricts). Only
  `koala-net` and the broker reach the host network.
- **Syscalls (seccomp).** An allow-list per process, plus `no_new_privs`.
  (Built, L07E2: containerization starts Cloud Hypervisor with `--seccomp
  false`, so its built-in filters are off; Koala's per-VM list applies.)
- **Resources (cgroup v2).** One leaf per run under the user's systemd slice,
  with memory, PID and CPU limits. This is accounting and containment, not the
  security boundary.

**Measured ([L04A](tasks/L04A.md), 2026-10-21, for `cloud-hypervisor` and
`virtiofsd`).**

- **What was proven.** A launcher (`koala-confine`) applies all of this
  with no privilege, and the L02 workloads ran confined. An escape payload
  under each profile was refused every attempt: secrets, other disks,
  writes outside the run, TCP, Unix sockets including `docker.sock`,
  signals, `ptrace`, `mount`, user namespaces, `exec`, and setuid through a
  share.
- **What the design gains:**
  - **Supervised Unix connect.** Landlock (through ABI 8) does not cover
    `connect()` to a Unix socket path. The launcher supervises it with
    seccomp user notification, allowing only the run's directory.
  - **No io_uring.** io_uring is excluded, because its operations bypass
    seccomp.
  - **Allow-lists learned under the constraints enforcement adds.**
  - **`virtiofsd --inode-file-handles=never`.**
- **Landlock ABI 6 (kernel 6.12+) is required.** D3's floor was raised to
  match it: see [Why the kernel floor is 6.12](#why-the-kernel-floor-is-612).

**Swift helpers and `/proc` ([L04B2](tasks/L04B2.md)).** Koala's own Swift
programs need `/proc` readable: libdispatch reads `/proc/<thread id>/stat`
and crashes the process if it can't. Landlock's ptrace scoping still refuses
other processes' `environ`, `mem`, `maps` and `fd`. Their `cmdline`, `status`
and `stat` stay readable, which is what `ps` shows any user. macOS's sandbox
hides those too. This is a recorded Linux difference.

**Built (L07C–L07E3).**

- **The worker:** it runs under its per-run profile (L07C).
- **`cloud-hypervisor` and `virtiofsd`:** each runs under its own per-VM
  profile through `koala-confine`, inside the worker's (L07E2).
  - Cloud Hypervisor's Unix connects are supervised into its runtime root.
  - `virtiofsd` gets only its share, with the setuid filter and
    `--inode-file-handles=never`.
- **The worker's own Unix connects (L07E3):** `koala-confine` launches the
  worker under its profile and stays as its parent. It allows the worker's
  connects, and its children's, only into the run's hypervisor directory.
  The manager records `koala-confine`'s PID; signals to it reach the
  worker, and the worker dies with it.
- **Containers:** Docker's default seccomp profile refuses `pidfd_getfd`,
  so Koala's VMs need a host, or a container without that profile.

**Self-check.** The confined process reads `/proc/self/status` (`Seccomp: 2`,
`NoNewPrivs: 1`) and confirms its Landlock domain by trying a probe it must
be refused, such as opening the manager's state database. Any
failure stops it before reading guest input.

**Manifest.** The runtime manifest's `workerMechanism` becomes a per-OS
value:

- macOS accepts only `seatbelt-per-run`;
- Linux accepts only `landlock-seccomp-per-run`;
- a bundle for the wrong host is refused.

**Escape test.** L04 includes a test that simulates an escape: it runs a
payload inside the confined `cloud-hypervisor` and `virtiofsd` that tries to
read `~/.ssh`, the secret store and another VM's disk, and to connect out.
Every attempt must fail.

### Why the kernel floor is 6.12

**Decision (user, 2026-10-21; ADR 0006 D3):** Linux hosts need kernel 6.12
or newer. On Ubuntu 24.04 LTS that means the hardware-enablement kernel
(`linux-generic-hwe-24.04`), not the 6.8 kernel the release first shipped
with. On an older kernel Koala refuses to start VMs and says why. It never
runs them with a weaker sandbox.

**Why.** Every process that handles guest input (the hypervisor,
`virtiofsd`, `koala-net`, the extractor and the broker) is confined with
Landlock, as macOS confines them with its sandbox. That confinement is a
large part of Koala's security claims. Code running in a compromised
process must not be able to reach the user's files, other VMs, the
network, or the user's other processes. Three of the Landlock features
it uses arrived only with Landlock ABI 6, in kernel 6.12:

| Landlock feature | ABI | Kernel | Without it, a compromised hypervisor could |
| --- | --- | --- | --- |
| Abstract Unix socket scoping | 6 | 6.12 | talk to other programs' abstract sockets (desktop session services, agents) |
| Signal scoping | 6 | 6.12 | stop or kill the user's other processes |
| Device ioctl control (`IOCTL_DEV`) | 5 | 6.10 | issue ioctls on any device it can open, not only `/dev/kvm` |
| TCP bind and connect rules | 4 | 6.7 | (covered by 6.8 too) |

**Measured, not assumed.** L04A's escape test ran a hostile payload under
the real profiles on kernel 7.0. Every one of these attempts was refused.
Unconfined, the same attempts succeeded. On kernel 6.8 the first three
rows could not be enforced at all.

**Why not support 6.8 with a weaker sandbox?**

- It would split Koala's security claims by kernel version. A user could
  not tell from "Koala runs" whether their VMs are isolated the way the
  documentation says.
- Ubuntu 24.04's maintained HWE kernels already meet the floor. Moving to
  one is a supported package install, and Koala's preflight will name it.

**What a user sees.** The installer's preflight and `koala-confine` check
the Landlock ABI. On a kernel that is too old, both stop with a one-line
error naming the kernel found, the kernel needed, and the package to
install.

## Secrets

**Decision (user, 2026-10-21; ADR 0006 D5).** Named secrets, registry
credentials and broker credentials live in one of two places:

- **The session's Secret Service** (GNOME Keyring, KWallet) when one is
  present: encrypted by the keyring, unlocked with the user's login.
  L06D2 reaches it through libsecret, loaded at run time. The keyring keeps
  only the namespace and the name in plain form. Each call is bounded
  (30 s), and a locked keyring refuses as unavailable. The store is fixed
  in the configuration, never detected on each call.
- **Otherwise, owner-only files** under `$XDG_DATA_HOME/koala/secrets`: the
  directory 0700, each file 0600. This is the case on headless servers.
  - **Protection:** file permissions keep other users out, and every
    Koala helper's Landlock sandbox keeps a compromised helper out.
  - **Encrypted with a key kept apart (user, 2026-10-21).**
    - **The key:** 32 random bytes in a 0600 file in a 0700 directory
      outside the data directory, by default
      `$XDG_CONFIG_HOME/koala/secret.key`.
    - **Each item is sealed with AES-GCM.** Its namespace and name are
      authenticated, so a file moved to another name does not open.
    - **What this protects:** a copy of the data directory (a backup, a
      tarball, a disk image without the config directory) and deleted
      items read back from the disk.
    - **What it does not protect:** a process running as the user can read
      both the key and the items. The permissions and the helper sandboxes
      are what keep other users and the helpers out.
    - **The key is made only while the store is empty.** If it goes
      missing while items exist, the store refuses rather than making a
      key that cannot read them.
  - `koala system info` shows which store is in use (L06F).
- **Broker credentials always use broker-only files** (user, 2026-10-21),
  even where Secret Service runs (L06D3a). They have their own root
  (`$XDG_DATA_HOME/koala/broker-secrets`) and key
  (`$XDG_CONFIG_HOME/koala/broker/secret.key`), which are the only paths
  the broker's sandbox grants for them; it reaches them through `O_PATH`
  parents. The configuration refuses any layout where those directories
  would hold, or sit inside, the manager's store. The broker never uses D-Bus: the session bus
  would let it start programs outside its sandbox through `systemd --user`.

## The broker's network

L06D3c (user decision, 2026-10-21: "Ports from policies"). The broker's
Landlock rule allows TCP connections only to the ports its policies'
upstreams name: an origin's port, else 443 (https) or 80 (http, loopback
only). With no policies it has no TCP at all.

- The rule is fixed when the broker starts. A policy that names a new port
  makes the supervisor cancel every in-flight brokered request (503
  `policy_changed`) and restart the broker with the wider list. Live runs
  are attached again. Fewer ports need no restart.
- Landlock rules TCP by port, not by address. UDP (DNS) is not covered by
  this rule; the broker's seccomp list and filesystem rules still apply. It
  cannot connect a Unix socket at all: its filter refuses `socket(AF_UNIX)`
  (L10A).
- **Upstream requests (L06D3b)** use `HTTPExchange` (KoalaHTTPClient), a
  blocking HTTP/1.1 client on SwiftNIO run on the request's own thread. It
  holds the server's reads while the guest is slow, so a guest that stops
  reading blocks only its own request, until the idle limit. The pin is
  checked inside the handshake, and the system trust store is used
  otherwise. Redirects are never followed.
- **With upstream ports, the broker's sandbox can also read** name
  resolution (`/etc/hosts`, `nsswitch.conf`, `resolv.conf` and its symlink
  target, `host.conf`, `gai.conf`) and the trust store (`/etc/ssl/certs`,
  `/usr/share/ca-certificates`), read-only.
- **DNS over TCP is refused.** glibc falls back to it only for a reply too
  large for UDP, and port 53 is not a policy port.

## Registry access

L06C. On Linux, `RegistryHTTPClient` runs the macOS client's flow and rules
over `RegistryTransport`: one HTTPS/1.1 request per connection, on SwiftNIO
and NIOSSL.

- **Unpinned:** the system trust store (`/etc/ssl/certs`) and the
  registry's name are checked.
- **Pinned** (`registryLeafSHA256`): the SHA-256 of the leaf certificate's
  DER must equal the pin, checked inside the TLS handshake of every
  connection, redirects included. Nothing else is checked, as on macOS.
- **Byte limits** hold while a body arrives. The body is read with
  backpressure, and stopping it closes the connection.
- **Redirects** are followed by the client (up to 10):
  - never from https to http (`INSECURE_REDIRECT`);
  - `Authorization` goes only to the same origin.
- **Failures below HTTP** are `REGISTRY_ERROR`, with a one-line reason. They
  are a connection failure, a TLS failure, a 60 s silence, or a response
  that ends early.
- **Not yet:** proxies (`HTTPS_PROXY`) and connection reuse.

## Proxies

L06G2. Image pulls, the broker's relay and its token minting use the
manager's `HTTPS_PROXY` and `NO_PROXY`, as Linux tools do; macOS uses the
system's proxy settings. `koala template update` (C66) runs in the CLI, so
it reads them from your shell. Set them for the service with:

```
systemctl --user set-environment HTTPS_PROXY=http://proxy.corp:3128 NO_PROXY=.corp
systemctl --user restart koala-manager.service
```

- HTTPS goes through a `CONNECT` tunnel, with TLS (and any pin) checked
  end to end.
- Plain http is never proxied.
- The broker inherits only these two variables, and its TCP rule adds the
  proxy's port.

## Resources

`LinuxResourceSampler` (L06B) feeds admission:

- **Memory:** `MemTotal` and `MemAvailable` from `/proc/meminfo`, each
  capped by the smallest cgroup v2 `memory.max` from the manager's cgroup
  up to the root (available memory by that cgroup's `memory.max -
  memory.current`). A limited systemd unit or slice is Koala's budget.
- **Pressure, from PSI:** the worse of the manager's cgroup
  `memory.pressure` and the host's `/proc/pressure/memory`.

  | Level | When |
  | --- | --- |
  | `critical` | `full avg10 ≥ 10` (all tasks stalled on memory for 10 % of the last 10 s) |
  | `warning` | otherwise, `some avg10 ≥ 10` |
  | `normal` | otherwise |
  | `unavailable` | the host's PSI cannot be read (`psi=0`); admission treats it as unsafe |

  The thresholds are Koala's own choice. macOS uses the kernel's own levels.
  PSI is read on every sample, so there is no event monitor.
- **Disk:** `statvfs` and `stat` of the storage root.

## Storage

- **Same disk format.** Disks stay raw sparse ext4 built by
  `ContainerizationEXT4`, the same format on both platforms.
- **Cloning.** Writable disks and staged copies clone with `ioctl(FICLONE)`
  on btrfs and XFS. On ext4 and other file systems they fall back to a
  sparse-preserving copy (`copy_file_range` with `SEEK_DATA`/`SEEK_HOLE`).
  `system info` reports which path the data directory uses, because density
  differs. **Confirmed (user, 2026-10-21):** ext4 is supported through the
  copy fallback. The data directory is not required to be XFS or btrfs, and
  preflight states which mode applies.
  **Measured (L06A):** for the 8 GiB full root (0.69 GB of data), a clone on
  XFS takes 6 ms and shares the data. The copy on ext4 takes 0.4 s warm and
  0.6 s cold on NVMe, and writes the 0.69 GB again for every launch. The
  copy keeps holes, and the launch-plan resolver re-checks it as it does a
  clone (size, owner, mode, and the workload root's digest).
- **Disk identity** uses `statx` birth time where the file system records it,
  otherwise device, inode and size, as the existing `WorkerFileIdentity`
  already does.

## Installation and layout

| | macOS | Linux |
| --- | --- | --- |
| Data | `~/Library/Application Support/Koala/` | `$XDG_DATA_HOME/koala/` (default `~/.local/share/koala/`) |
| The CLI's state (downloaded templates, `koala cp` transfers) | `templates/` and `cli-transfers/` in the data folder | the same (L21). rc.3 used `~/Library/Application Support/Koala/` by mistake; `system uninstall --purge` removes it |
| Runtime sockets | `~/.koala/run` | `$XDG_RUNTIME_DIR/koala/` |
| Service | `~/Library/LaunchAgents/dev.koala.manager.plist`, `launchctl bootstrap gui/<uid>` | `~/.config/systemd/user/koala-manager.service` (L06F2), loaded with `systemctl --user daemon-reload` and started on demand (`systemctl --user start`), like the launchd job: no restart, `KillMode=process` so workers outlive the manager, `Delegate=yes` for per-VM cgroups |
| Preflight | arm64, macOS 26 | Host baseline (D3: kernel 6.12+, Landlock ABI 6+), read and write access to `/dev/kvm`, cgroup v2 delegation, and the chosen network option's requirements |
| Past logout | Out of scope for v0.1 | Out of scope; `loginctl enable-linger` is documented, not enabled by Koala |
| Distribution | Homebrew tap, darwin-arm64 tarball | Tarball first (`linux-amd64`), then `.deb`; includes pinned `cloud-hypervisor` and `virtiofsd` (D6) |

`koala system install` reports each failed preflight check in one line with
the command that fixes it, such as adding the user to the `kvm` group. It
never runs a privileged step itself.

## Runtime bundles

- **Build (L05C).** `scripts/build-runtime-linux.sh` builds the runtime on
  x86_64 Linux, in R01A's layout, from L02's recipes:
  - one kernel for both profiles: Linux 6.18.5 with containerization's
    `config-x86_64` and Koala's fragment, pinned to its output digest;
  - `vminitd` and `vmexec` built from containerization 0.47.0 (Apple
    publishes the `vminit` image for arm64 only), with a fixed build time;
  - the lean base: the Mac's pinned Alpine index, resolved to amd64;
  - the full root from F08's context and the amd64 package lock;
  - provenance, license inventories and the validator
    (`validate_r01a.py check-linux`).

  Two builds agree under R01A's rule. One difference is explained: Swift
  writes per-module hashes (`.swift_modhash`) anew on each build, so
  `vminitd` and `vmexec` are compared without that section and the build ID
  derived from it.
- **Bundle identities:**
  - `lean/x86_64-chv`
  - `full/x86_64-chv`
  - `full/arm64-vz` (today's)
  - later `*/arm64-chv`
- **Unchanged parts.** The guest tools, `vminitd`, the package lock and the
  provenance and license records are produced the same way.
- **Signing.** Linux bundles are signed on the Linux build host with
  `koala-release-2`, which joins the trust root beside `koala-release-1`
  (user decision, 2026-10-22).
- **Manifests (L05B).** A Linux bundle names `linux/amd64` (or
  `linux/arm64`), device profile 2 and `landlock-seccomp-per-run`; a Mac
  bundle names device profile 1 and `seatbelt-per-run`. Each host accepts
  only its own. Another host's bundle is refused as incompatible, naming
  the platform, device profile or worker confinement (`runtime-update`:
  `RUNTIME_INCOMPATIBLE`), never as corrupt. `cloud-hypervisor` and
  `virtiofsd` are not named in manifests: they are pinned with the Linux
  package (L09), as Virtualization.framework is part of macOS.
- **The Linux key (L05D).** `koala-release-2` was created on 2026-10-22 on
  the Linux build host, in `~/.local/share/koala-release-signing/` (owner-only);
  its public key is `packaging/trust/koala-release-2.json`. An install trusts
  both trust files. The key file must be backed up by its owner.
- **The release archive (L09C).** `scripts/package-release-linux.sh`, in
  the pinned Swift image, makes `koala-V-linux-amd64.tar.gz`: release
  builds with the Swift runtime and Foundation linked in
  (`--static-swift-stdlib`; a clean Ubuntu has no Swift libraries), debug
  information stripped; `cloud-hypervisor` and `virtiofsd` byte for byte as
  `packaging/linux/vm-tools.json` pins them; `install.json` trusting both
  keys. Every ELF file may need only the system libraries
  `packaging/linux/system-libraries.json` lists (each with its Ubuntu 24.04
  package, which the notes tell users to install) and no search path but
  `$ORIGIN`. NOTICE adds the Swift runtime, ICU, and the VM programs' Rust
  crates (`packaging/linux/vm-tools-NOTICE`, from `scripts/vm-tools-notice.sh`).
- **The release tool** (`koala-runtime`, L05A) runs on Linux. The signing
  key is an owner-only file, `~/.local/share/koala-release-signing/<id>.ed25519`
  (another directory with `--key-directory`), outside Koala's data so a
  purge never touches it. Chunks use zlib's raw DEFLATE, which Apple's
  Compression reads. The registry client is the NIO transport (pins, proxy
  and limits as for images).

## Validation

**Unit tests run on Linux from L01.** These prove the code builds and the
logic holds, nothing about VMs.

**Every gate that claims VM behavior runs on a KVM host.** L02 records which
runner or machine that is. A Linux CI job that only builds or runs unit tests
is labelled as such and never counts as VM evidence.

**Parity gate.** L08 ran the existing suites on Linux unchanged, and recorded
any difference as a finding, not as a skipped test. It was closed on
2026-10-26 by the user's decision ([L08](tasks/L08.md)). Its scope was:

- the W09 CLI journeys;
- the S01 and S02 network and malicious-guest suites;
- the S03 broker example;
- the C09 and C10 lifecycle and recovery suites.

## Outside this design

- Agent-layer features from Kagebox (spend budgets, egress profiles,
  time-boxed approvals, memory backup): a separate ADR after L08 (D7).
- GPU delegation on Linux, snapshots, and cross-architecture emulation.
- Windows hosts.
