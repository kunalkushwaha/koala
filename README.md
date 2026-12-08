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

[![Latest release](https://img.shields.io/github/v/release/kunalkushwaha/homebrew-koala?include_prereleases&label=release)](https://github.com/kunalkushwaha/homebrew-koala/releases) [![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE) ![macOS on Apple silicon](https://img.shields.io/badge/macOS-26%2B%20·%20Apple%20silicon-black) ![Linux on x86-64 with KVM](https://img.shields.io/badge/Linux-x86--64%20·%20KVM-orange)

**[Website](https://koala.zorvumi.dev/) · [Documentation](https://kunalkushwaha.github.io/homebrew-koala/guide/) · [Releases](https://github.com/kunalkushwaha/homebrew-koala/releases)**

**Run AI agents and other Linux workloads, each in its own lightweight
virtual machine, on your Mac or on a Linux machine at home or in your lab.**

Koala is a command-line tool for hosting agents, services, jobs and
development environments in Linux VMs, whether you are a developer at your
desk or running agents on a home server or an on-premises lab machine. Each VM
has its own kernel, disk and network, and gets only the access you grant it.
With the broker, an agent's API keys stay outside its VM. The same `koala`
commands, VM specs and policies work on both hosts.

[![Watch the explainer: Koala - run agents with confidence (YouTube)](https://img.youtube.com/vi/1--kPBb8dOU/maxresdefault.jpg)](https://youtu.be/1--kPBb8dOU)

*Watch the explainer: [Koala - run agents with confidence](https://youtu.be/1--kPBb8dOU) (YouTube).*

> **Release candidate:** the latest release is `0.1.0-rc.4`, the fourth
> release candidate for Koala 0.1.0, for macOS and Linux together, on the
> [releases page](https://github.com/kunalkushwaha/homebrew-koala/releases).
> It is tested hard, on real VMs, on both platforms
> ([how](#how-koala-is-tested)).

## Install

On macOS:

```sh
brew install kunalkushwaha/koala/koala
koala system install
```

On Linux, download the `.deb` from the
[latest release](https://github.com/kunalkushwaha/homebrew-koala/releases/latest),
then:

```sh
sha256sum koala_VERSION_amd64.deb   # compare with the release notes
sudo apt install ./koala_VERSION_amd64.deb
koala system check                  # says what the host is missing, and how to fix it
koala system install
```

`koala system install` sets up the background manager, as you, and starts it.
On Linux, each user who runs Koala runs it once. To install from a release
archive, or to upgrade or uninstall, see
[install, upgrade and remove](docs/user-guide/getting-started.md) and
[Koala on Linux](docs/user-guide/linux.md).

## Quick start

Run a throwaway job:

```sh
koala run --image docker.io/library/alpine:3 -- /bin/sh -c 'echo hello from the guest; uname -m'
```

It prints `aarch64` on a Mac and `x86_64` on Linux. Create a VM that stays
up, and work in it:

```sh
koala create dev --image docker.io/library/alpine:3 --wait
koala start dev --wait
koala exec -it dev -- /bin/sh        # an interactive shell; type exit to leave
koala stop dev --wait
```

## Platforms

| | macOS | Linux |
| --- | --- | --- |
| Status | Release candidate: [0.1.0-rc.4](https://github.com/kunalkushwaha/homebrew-koala/releases/tag/v0.1.0-rc.4) | Release candidate: [0.1.0-rc.4](https://github.com/kunalkushwaha/homebrew-koala/releases/tag/v0.1.0-rc.4) ([what works](docs/linux-status.md)) |
| Host | Apple silicon, macOS 26 or newer | x86-64 Ubuntu 24.04, kernel 6.12 or newer ([why](docs/linux-host.md#why-the-kernel-floor-is-612)), access to `/dev/kvm` |
| Hypervisor | Apple's Virtualization framework | KVM, through Cloud Hypervisor |
| Images | `linux/arm64` | `linux/amd64` |
| Install | Homebrew | A Debian package, or a release archive |
| Background manager | A launchd agent | A systemd user service |
| Sandboxes | App Sandbox for the helpers, a Seatbelt profile per VM run | Landlock and seccomp, and namespaces where Koala's AppArmor profile is loaded |
| Secrets | The login Keychain | The desktop keyring (Secret Service), or encrypted files |

Both platforms share one code base: the same CLI, `/v1` API, VM specs,
policy templates and security model. Only the parts the host provides
differ. See the [Linux host design](docs/linux-host.md) and
[ADR 0006](docs/decisions/0006-linux-host.md).

## What you can do

- **Run a throwaway job:** a command in a fresh VM that is removed when the
  command ends.
- **Keep an environment or a service:** a VM that keeps running after your
  terminal closes. Run commands in it, open a shell, and copy files in and out.
- **Host agents at home or in a lab:** on a Linux server, Koala's manager
  is a systemd user service, and with lingering on your VMs keep running
  with nobody logged in (see
  [Koala on Linux](docs/user-guide/linux.md#logging-out)). Nothing starts by
  itself after the machine restarts: run `koala system start`, then
  `koala start` for each VM. On a Mac, VMs run while you are logged in.
- **Run an AI agent without giving it your keys:** the
  [broker](docs/user-guide/broker.md) adds your API key to the requests your
  policy allows, so the key never enters the VM.
- **Use the images you already have:** Docker-style (OCI) images from Docker
  Hub or a private registry.
- **Choose a profile:** *lean* VMs run one image with a minimal init; *full*
  VMs run a Linux distribution with systemd and Docker Engine.
- **Grant access explicitly:** share a host folder, publish a port, allow a
  service on your computer, or give a secret to one VM.
- **No `sudo`:** a background manager that runs as you keeps track of your VMs.

## What a VM can reach

By default, a VM gets:

- **Internet access**, which you can switch off.
- **No files from your computer**, except folders you share. Shares are
  read-only unless you ask for read-write.
- **No secrets**, except named secrets you give to that VM.
- **No access to services on your computer or to your LAN** unless you grant
  it, and none to other VMs.
- **Published ports on `127.0.0.1` only**, unless you ask for the LAN.

Koala treats everything inside a VM as untrusted, and trusts you, the
logged-in user. Nothing starts again by itself after a restart. On Linux,
VMs stop when you log out unless lingering is on. On a Mac, logging out
stops Koala's manager, but running VMs keep running, without network,
until `koala system start` takes them over again; stop your VMs before you
log out if you don't want that. See [limits](docs/user-guide/limits.md)
for the details.

## How a VM is confined

![How Koala starts and confines an AI agent: four nested layers, and every exit checked on your Mac](docs/diagrams/koala-security.svg)

Koala builds the cage before the workload exists, in this order:

1. The `koala` CLI asks the manager over a private socket. The manager reads
   any granted secrets from your secret store.
2. `koala-net` starts with the VM's compiled network policy, before any VM
   exists.
3. The manager clones the VM's disks and starts the worker in a sandbox of
   its own for this run: only this VM's files, and no network.
4. The worker boots the VM. Each virtual device ends at a check on your
   computer.
5. Linux boots. Only the worker opens the vsock channel to the guest agent,
   which can only answer.
6. Granted secrets land in a root-only in-memory file inside the guest.
7. The workload starts. Its traffic leaves only through `koala-net`: the
   internet is allowed, and your computer and LAN are blocked unless granted.
8. With the [broker](docs/user-guide/broker.md), the key never enters the
   VM: `koala-broker` checks your policy and adds the key to the requests
   you allow.

Each layer is built as if the one inside it had already failed. A compromised
workload can still use what you granted, within your limits, but it can't
take a broker key. For the animated walkthrough, open
[docs/diagrams/koala-security.html](docs/diagrams/koala-security.html) in a
browser: it plays once, and the arrow keys step through it.

The sandboxes are the host's own:
- **On a Mac:** the network helper, the image extractor and the broker run
  in the App Sandbox, and each VM's worker under a Seatbelt profile made for
  that run.
- **On Linux:** each helper runs under Landlock and seccomp and refuses to
  start unconfined. Each VM's worker, `cloud-hypervisor` and `virtiofsd` have
  their own narrower sandbox, and their Unix-socket connects are checked by a
  supervisor. Where Koala's AppArmor profile is loaded, each helper also gets
  its own namespaces, with a private `/proc` and, for the VM's processes, no
  network. See [how Koala confines a VM on Linux](docs/diagrams/linux-confinement.svg).

## How Koala is tested

Koala is tested by attacking it, on real VMs, on both platforms:

- **Root inside the VM, attacking the boundary** (test records [S02B](docs/tasks/S02B.md), [L08C4](docs/tasks/L08C4.md)). The hostile-guest suites
  run as root in a VM, with a healthy control VM beside it. They attack the
  guest channels (lengths, credits, order), the network (spoofing,
  fragments, floods under resource limits), storage and credentials, on
  lean and full VMs. On Linux, an escape probe runs under each production
  sandbox (the VM's process, the hypervisor, the shared-folder server, the
  network helper): every attempt is refused, while the same probe
  unconfined succeeds.
- **Fuzzing every parser that reads guest data** (test record [S02A3](docs/tasks/S02A3.md)). Each of more than 40 fuzz
  targets (Swift, Go and C) runs for at least 100,000 generated inputs and
  5 minutes, the Swift and C targets under AddressSanitizer and the C
  targets under UBSan too.
- **Crashing every process at chosen points** (test records [S04A](docs/tasks/S04A.md), [L08E](docs/tasks/L08E.md)). About 1,400 crash checks on
  each platform kill the manager, each VM's process and every helper (the
  image extractor, file transfer, the network helper and the broker) at
  chosen moments, on lean and full VMs. Each case checks that no VM is
  duplicated or lost, no process is left behind, the state store is
  intact, and the VM starts again.
- **Hunting for leaked keys** (test records [B01](docs/tasks/B01.md), [S03](docs/tasks/S03.md)). The broker's suites put a canary key on the
  host, then search the VM's disk, its volumes and the image for it. It
  must appear only on the upstream request.
- **The same suites on both platforms** (test record [L08](docs/tasks/L08.md)). The Mac's acceptance suites run
  unchanged on Linux with KVM: the CLI journeys, networking, the hostile
  guest, the broker and the crash campaign.
- **Every release, as a user gets it** (test record [R02U](docs/tasks/R02U.md)). A simulated fresh Mac that cannot
  see the build tree; an upgrade from the previous published release with
  a VM running, on a Mac and from the previous `.deb` on Linux; and a clean
  install and removal on each platform, on Linux on a clean Ubuntu machine.

## Documentation

The [user guide](docs/user-guide/README.md) is written for the Mac, and its
Linux page covers what differs on Linux:

- [Install, upgrade and remove](docs/user-guide/getting-started.md): install
  Koala, start the manager, and check it's ready.
- [Tutorials](docs/user-guide/README.md#tutorials): eight step-by-step
  tutorials, from a first VM to agents, data, keys and Docker, each tested by
  running it as written.
- [Koala on Linux](docs/user-guide/linux.md): what differs on Linux:
  requirements, installing, upgrading and removing.
- [Jobs and VMs](docs/user-guide/vms.md): jobs, services, environments and VM
  spec files.
- [Working inside a VM](docs/user-guide/working-in-vms.md): `exec`, terminals,
  `attach`, `cp`, logs and the console.
- [Images and private registries](docs/user-guide/images.md)
- [Secrets](docs/user-guide/secrets.md)
- [The broker](docs/user-guide/broker.md): API keys that never enter the VM.
- [Networking](docs/user-guide/networking.md): internet, host services, the
  LAN and published ports.
- [Shares, volumes and disks](docs/user-guide/storage.md)
- [Profiles: lean and full](docs/user-guide/profiles.md)
- [Limits and behaviour](docs/user-guide/limits.md)
- [Troubleshooting](docs/user-guide/troubleshooting.md)

It is also published on the [website](https://koala.zorvumi.dev/), under
[Docs](https://kunalkushwaha.github.io/homebrew-koala/guide/).
For how Koala is built, see the [design](docs/design.md), the
[Linux host design](docs/linux-host.md) and
[what works on Linux](docs/linux-status.md).

## Help and security

- **Questions:** start with the [user guide](docs/user-guide/README.md) and
  [troubleshooting](docs/user-guide/troubleshooting.md).
- **Bugs and requests:** [open an issue](https://github.com/kunalkushwaha/koala/issues/new/choose).
  Include `koala --version` and `koala system check`; the bug-report form
  asks for them.
- **Security problems:** please don't open a public issue. Report them
  privately, as the [security policy](SECURITY.md) describes.

## Contributing

Koala is written in Swift, with a network helper in Go and a small C
launcher on Linux. To build it, run the tests or change the design, start
with [CONTRIBUTING.md](CONTRIBUTING.md) and the
[developer guide](docs/developer-guide.md), which has a Linux section.

Bug reports, ideas and pull requests are welcome. For anything larger than
a small fix, open an issue first so we can agree on the approach.

## Credits

Koala is built on others' work:
- **[Apple's containerization](https://github.com/apple/containerization)**
  (Apache-2.0): the VM machinery on macOS, `vminitd` and `vmexec` inside
  every VM, and the full kernel's base configuration.
- **[Kata Containers](https://github.com/kata-containers/kata-containers)**
  (Apache-2.0): the lean kernel's configuration starts from Kata 3.17.0's
  kernel config fragments, and its approach to small, fast VM kernels guided
  ours.
- **[Cloud Hypervisor](https://github.com/cloud-hypervisor/cloud-hypervisor)**
  and **[virtiofsd](https://gitlab.com/virtio-fs/virtiofsd)**, which run
  the VMs on Linux and ship in the Linux package.
- **[The Linux kernel](https://kernel.org)**, **[Ubuntu](https://ubuntu.com)**,
  **[Alpine Linux](https://alpinelinux.org)** and
  **[busybox](https://busybox.net)**, whose software the runtimes contain.
  Their source code is in
  [koala-runtime](https://github.com/kunalkushwaha/koala-runtime).

## License

Koala is licensed under the [Apache License 2.0](LICENSE).
