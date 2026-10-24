# Koala

```text
⠀⢀⣤⠶⠞⠲⢦⣄⠀⠀⠀⠀⠀⠀⠀⠀⣠⡴⠖⠳⠶⣤⡀
⢀⡞⠁⠀⠀⠀⠀⠙⣧⣠⡤⠴⠦⢤⣄⣼⠋⠀⠀⠀⠀⠈⢳⡀
⢸⠁⠀⠠⠡⠡⢠⡾⠋⠀⠀⠀⠀⠀⠀⠙⢷⡤⠡⠡⠡⠀⠈⡇
⢸⡄⠀⠡⠡⢱⠏⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠹⡧⠡⠡⠁⢠⡇
⠀⢳⣄⠀⠁⣿⠀⠀⠀⠿⢀⣴⣦⡀⠿⠀⠀⠀⣷⠁⠁⣠⡞
⠀⠀⠉⠛⠶⢿⡀⠀⠀⠀⣾⣴⣿⣷⠀⠀⠀⢀⡿⠶⠛⠉
⠀⠀⠀⠀⠀⠈⢷⡀⠀⠀⠘⢿⡿⠃⠀⠀⢀⡾⠁
⠀⠀⠀⠀⠀⠀⣠⡿⠶⣤⣀⣀⣀⣀⣤⠶⢿⣄
⠀⠀⠀⠀⠀⣼⠏⠀⠈⡇⠉⡩⢉⠉⢸⠁⠀⠹⣧
⠀⠀⠀⠀⠀⢿⡄⠀⣠⠇⢊⠔⡡⢊⠸⣄⠀⢠⡿
⠀⠀⠀⠀⠀⣨⣿⢿⣁⡀⠁⠊⠔⠁⢀⣈⡿⣿⣅
⠀⠀⠀⠀⠈⠻⠷⠤⠬⠿⠛⠛⠛⠛⠿⠥⠤⠾⠟⠁
```

**Run Linux workloads, each in its own lightweight virtual machine: on your
Mac today, and on Linux hosts as a preview.**

Koala is a command-line tool for developers. It runs jobs, services and
development environments in Linux VMs. Each VM has its own kernel, disk and
network, and gets only the access you grant it.

[![Watch the explainer: Koala - run agents with confidence (YouTube)](https://img.youtube.com/vi/1--kPBb8dOU/maxresdefault.jpg)](https://youtu.be/1--kPBb8dOU)

*Watch the explainer: [Koala - run agents with confidence](https://youtu.be/1--kPBb8dOU) (YouTube).*

> **Preview:** `0.1.0-preview.11` is published for macOS, and v0.1 is in
> development. The [user guide](docs/user-guide/README.md) describes only what
> works today, on macOS.

## Platforms

| | macOS | Linux |
| --- | --- | --- |
| Status | **Preview, available now** | **Preview, available now:** [0.1.0-preview.12](https://github.com/kunalkushwaha/homebrew-koala/releases/tag/v0.1.0-preview.12), x86_64 only; built from the `dev/linux` branch |
| Host | Apple silicon, macOS 26 or newer | x86_64 first, then ARM64; Ubuntu 24.04 LTS or newer, kernel 6.12 or newer ([why](docs/linux-host.md#why-the-kernel-floor-is-612)), access to `/dev/kvm` |
| Hypervisor | Apple's Virtualization framework | KVM, through Cloud Hypervisor |
| Workloads | `linux/arm64` images | Images native to the host (`linux/amd64` on x86_64) |
| Sandbox and service | Seatbelt, a launchd agent, the login Keychain | Landlock and seccomp, a systemd user unit, Secret Service or encrypted files |

Both platforms share one code base: the same CLI, `/v1` API, VM specs,
policy templates and security model. Only the parts the host provides
differ. See the [Linux host design](docs/linux-host.md) and
[ADR 0006](docs/decisions/0006-linux-host.md).

**Where Linux stands** (updated as each part lands; see the
[phase L tasks](docs/tasks/README.md#6--linux-host-adr-0006)). The first Linux
preview, [0.1.0-preview.12](https://github.com/kunalkushwaha/homebrew-koala/releases/tag/v0.1.0-preview.12), installs from its Debian package or
archive ([Koala on Linux](docs/user-guide/linux.md)). What works on Linux:

| Part | On Linux now |
| --- | --- |
| Storage | Disks and runtime files clone on XFS and btrfs, and are copied (holes kept) on ext4 |
| Images | `koala image pull` from registries, through the system trust store or a pinned certificate, and through `HTTPS_PROXY` when set. Images, specs and runtime bundles are the host's own architecture: `linux/amd64` on x86_64 |
| Secrets | `koala secret` and `koala registry login`: the desktop keyring (Secret Service) where there is one, otherwise AES-GCM-encrypted owner-only files with a separate key |
| Broker credentials | `koala credential`: the broker's own encrypted files; the broker never uses D-Bus |
| Broker requests | The broker relays a VM's request to its upstream with the credential injected: TLS through the system trust store or a policy's pin, streaming responses, the echo guard and every limit, and GitHub App token minting. Its sandbox allows only the TCP ports its policies name |
| Sandboxes | The image extractor, `koala-net`, the broker and the VM worker run under Landlock and seccomp, and refuse to start unconfined. Each VM's `cloud-hypervisor` and `virtiofsd` get their own narrower sandbox. The worker's, the hypervisor's and `virtiofsd`'s Unix-socket connects are limited to their own run, through a supervising parent. Where the host allows user namespaces (Koala's AppArmor profile, which the `.deb` installs), each helper also runs in its own user, PID and mount namespaces with a private `/proc` that hides the host's processes, and the worker, its hypervisor and `virtiofsd` in a network namespace with only loopback |
| Core dumps | The manager, broker, image extractor, `koala-net`'s session and the CLI leave no core dump. The worker, `cloud-hypervisor` and `virtiofsd` (which their supervisor must be able to inspect) leave one without their memory, so never the guest's RAM. Tested by crashing each |
| Resources | Admission uses `/proc/meminfo` capped by the cgroup's memory limit, PSI memory pressure and disk space |
| Install | `koala system install`, `uninstall`, `info`, `start` and `stop` run Koala as a systemd user service in the XDG directories, and check the manager's digest before acting. `koala system install` pulls the signed Linux runtime by digest, verifies it and imports it, as on the Mac, from ghcr.io. It stages `cloud-hypervisor`, `virtiofsd` and `koala-confine` beside the manager |
| Release archive and package | `scripts/package-release-linux.sh` makes `koala-V-linux-amd64.tar.gz` and `koala_V_amd64.deb`: release builds with the Swift runtime linked in, the pinned `cloud-hypervisor` and `virtiofsd`, NOTICE, `install.json` trusting both release keys, and notes marked preview. Its programs run on a plain Ubuntu 24.04 with the packages the notes list. Installed from the extracted archive, a VM starts and runs a command, and uninstall removes it all (in the harness). On a clean Ubuntu 24.04 system (a container with systemd and KVM), `apt install` of the `.deb`, `koala system install`, a VM, an upgrade to the next package with the VM on its manager, and uninstall with `apt remove` leave nothing behind. The user guide has a [Linux page](docs/user-guide/linux.md) |
| Readiness | `koala system check` says whether this host can run Koala: kernel 6.12+, Landlock, `/dev/kvm`, cgroup delegation, PSI, a systemd user session, storage mode and secret store, each failure with the command that fixes it |
| Host events | The manager watches IPv4 routes (rtnetlink) and logind's sleep and wake. A VM's network view is current, and is suspended across sleep |
| Releases (maintainers) | `koala-runtime` bundles, signs, verifies, publishes and pulls runtime releases on Linux. The signing key is an owner-only file. It pulls and checks the published macOS release from ghcr.io. A release made on Linux is a Linux release (device profile 2, Landlock and seccomp); each host refuses the other's bundles and says why |
| Runtime build | `scripts/build-runtime-linux.sh` builds the lean and full runtime for amd64 from pinned inputs, with provenance, licenses and a validator; two builds agree. The built kernel, init and roots boot on KVM in the L02 harnesses (Docker included) |
| Signed releases | Linux runtime releases are signed with their own key, `koala-release-2` (in `packaging/trust/`), made on the Linux build host. Updating a VM's runtime between two signed Linux releases, and rolling back, works |
| VMs (in progress) | `koala create`, `start`, `exec`, `stop`, `rm` and `koala run` work through the installed, systemd-managed manager, with the signed Linux runtime on KVM. The worker runs confined (Landlock, seccomp) and boots lean and full VMs with Cloud Hypervisor: executions, file transfer, shared folders (virtiofs) and systemd with Docker work. Each VM's hypervisor and shared-folder server have their own sandbox. Under each of a running VM's four sandboxes, an escape probe's every attempt is refused: the home directory and secret store, another VM's disk, the manager's socket and process, the network, privilege and the shared folder. Guest networking works: `koala-net`'s policy session reaches the guest through a vhost-user device (no TAP, no privilege), published ports included, and survives a session restart. Crash recovery matches the Mac's for lean VMs: the manager, the worker or `cloud-hypervisor` killed or crashed at each lifecycle checkpoint leaves the VM in the right state, with nothing left behind, and it starts again. `koala runtime update` moves a stopped VM to another signed runtime and back (`--rollback`), keeping its disk; a runtime that fails to boot leaves the reason. Now running the Mac's acceptance suites on Linux (L08). The CLI journeys pass with their scripts unchanged: run, exec, attach, PTY and Ctrl-C; file copies both ways; registry login and secrets; secrets delivered only where granted; the full profile with systemd and Docker; and restarts and recovery. The network and hostile-guest suites pass too: network sessions and their loss, published ports, a guest-root attack matrix on both profiles, floods under resource ceilings, guest-to-host channels, storage and credential isolation, and a Chromium VM with 128 connections at once. The broker suites pass, among them the Hermes agent walkthrough from the guide and from its template, the broker channel's checks without a VM (`koala-net` confined as in production), S03's reference broker on its own and in the secret-free agent journey with real VMs, and the broker engine's host-side suite, confined as in production; images of up to Koala's 96-layer limit now prepare on Linux (before, only up to 29). Recorded differences: checks the Mac must update (#129, #133, #141, and F10's API contract, #139), and the form in which a run's start time is stored. S02A's fuzzing passes on Linux (39 Swift, 5 Go and the C helper's targets, no finding). S04's whole crash campaign passes with its own driver: the manager, worker, extractor, file-transfer, `koala-net` and broker crash points, on lean and full VMs. The developer-attended network session (VPN, Wi-Fi, sleep on a bare host) is still to run |
| Published | [0.1.0-preview.13](https://github.com/kunalkushwaha/homebrew-koala/releases/tag/v0.1.0-preview.13), with helpers in their own namespaces where the profile is loaded (the first Linux preview was [0.1.0-preview.12](https://github.com/kunalkushwaha/homebrew-koala/releases/tag/v0.1.0-preview.12)): the archive and the `.deb`, with the runtime at `ghcr.io/kunalkushwaha/koala-runtime` (tag `0.1.0-linux-amd64.3`). On a clean Ubuntu 24.04 system the published `.deb` installs, pulls the runtime from ghcr.io, runs the guide's first example with Docker Hub's alpine, and uninstalls leaving nothing |
| Documentation | [linux-host.md](docs/linux-host.md) says what was built and where it differs from the design, with architecture and confinement diagrams; the developer guide's [Linux host](docs/developer-guide.md#linux-host) section covers the build, the VM harness, the Mac suites on Linux, the AppArmor profile for namespace tests and the release runbook |
| Not yet | The developer-attended network session on a bare host, a desktop login on a real machine |

Linux work merges into `main` only after the parity gate (L08) passes on a
real KVM host.

## What you can do

- **Run a throwaway job:** a command in a fresh VM that is removed when the
  command ends.
- **Keep an environment or a service:** a VM that keeps running after your
  terminal closes. Run commands in it, open a shell, and copy files in and out.
- **Use the images you already have:** Docker-style (OCI) images from Docker
  Hub or a private registry.
- **Choose a profile:** *lean* VMs run one image with a minimal init; *full*
  VMs run a Linux distribution with systemd and Docker Engine.
- **Grant access explicitly:** share a host folder, publish a port, allow a
  service on your Mac, or give a secret to one VM.
- **No `sudo`:** a background manager that runs as you keeps track of your VMs.

## Requirements

On macOS:

- A Mac with Apple silicon.
- macOS 26 or newer.
- Images built for `linux/arm64`. Intel (x86-64) images are not supported.

On Linux (preview): Ubuntu 24.04 on x86_64 with kernel 6.12 or newer and
`/dev/kvm`; see [Koala on Linux](docs/user-guide/linux.md) and the
[0.1.0-preview.12 release](https://github.com/kunalkushwaha/homebrew-koala/releases/tag/v0.1.0-preview.12).

## Install

On macOS:

```sh
brew install kunalkushwaha/koala/koala
koala system install
```

`koala system install` sets up the background manager and starts it. To
install from a release archive, or to upgrade or uninstall, see
[getting started](docs/user-guide/getting-started.md).

## Quick start

Run a throwaway job:

```sh
koala run --image docker.io/library/alpine:3 -- /bin/sh -c 'echo hello from the guest; uname -m'
```

Create a VM that stays up, and work in it:

```sh
koala create dev --image docker.io/library/alpine:3 --wait
koala start dev --wait
koala exec -it dev -- /bin/sh        # an interactive shell; type exit to leave
koala stop dev --wait
```

## What a VM can reach

By default, a VM gets:

- **Internet access**, which you can switch off.
- **No files from your Mac**, except folders you share. Shares are read-only
  unless you ask for read-write.
- **No secrets**, except named secrets you give to that VM.
- **No access to services on your Mac or to your LAN** unless you grant it,
  and none to other VMs.
- **Published ports on `127.0.0.1` only**, unless you ask for the LAN.

Koala treats everything inside a VM as untrusted, and trusts you, the
logged-in macOS user. VMs do not keep running after you log out or restart
your Mac. See [limits](docs/user-guide/limits.md) for the details. Linux
hosts are designed to give the same guarantees
([Linux host design](docs/linux-host.md)).

## How a VM is confined

![How Koala starts and confines an AI agent: four nested layers, and every exit checked on your Mac](docs/diagrams/koala-security.svg)

Koala builds the cage before the workload exists, in this order:

1. The `koala` CLI asks the manager over a private socket. The manager reads
   any granted secrets from your login Keychain.
2. `koala-net` starts with the VM's compiled network policy, before any VM
   exists.
3. The manager clones the VM's disks and starts the worker under a per-run
   Seatbelt sandbox: only this VM's files, and no network.
4. The worker boots the VM with Apple's Virtualization framework. Each
   virtual device ends at a check on your Mac.
5. Linux boots. Only the worker opens the vsock channel to the guest agent,
   which can only answer.
6. Granted secrets land in a root-only in-memory file inside the guest.
7. The workload starts. Its traffic leaves only through `koala-net`: the
   internet is allowed, and your Mac and LAN are blocked unless granted.
8. With the [broker](docs/user-guide/broker.md), the key never enters the
   VM: `koala-broker` checks your policy and adds the key to the requests
   you allow.

Each layer is built as if the one inside it had already failed. A compromised
workload can still use what you granted, within your limits, but it can't
take a broker key. For the animated walkthrough, open
[docs/diagrams/koala-security.html](docs/diagrams/koala-security.html) in a
browser: it plays once, and the arrow keys step through it.

## Documentation

The [user guide](docs/user-guide/README.md) covers:

- [Getting started](docs/user-guide/getting-started.md): install, start the
  manager, and run a first job and a first VM.
- [Jobs and VMs](docs/user-guide/vms.md): jobs, services, environments and VM
  spec files.
- [Working inside a VM](docs/user-guide/working-in-vms.md): `exec`, terminals,
  `attach`, `cp`, logs and the console.
- [Images and private registries](docs/user-guide/images.md)
- [Secrets](docs/user-guide/secrets.md)
- [Networking](docs/user-guide/networking.md): internet, host services, the
  LAN and published ports.
- [Shares, volumes and disks](docs/user-guide/storage.md)
- [Profiles: lean and full](docs/user-guide/profiles.md)
- [Limits and behaviour](docs/user-guide/limits.md)
- [Troubleshooting](docs/user-guide/troubleshooting.md)

## Contributing

Koala is written in Swift, with a network helper in Go. To build it, run the
tests or change the design, start with [CONTRIBUTING.md](CONTRIBUTING.md).

Linux work happens on the `dev/linux` branch, one pull request per task.
macOS fixes reach it through regular merges from `main`.
`scripts/check-linux.sh` builds Koala and runs its tests on Linux.

## License

Koala is licensed under the [Apache License 2.0](LICENSE).
