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

**Run Linux workloads on your Mac, each in its own lightweight virtual machine.**

Koala is a command-line tool for macOS developers. It runs jobs, services and
development environments in ARM64 Linux VMs on Apple silicon, using Apple's
Virtualization framework. Each VM has its own kernel, disk and network, and
gets only the access you grant it.

[![Watch the explainer: Koala - run agents with confidence (YouTube)](https://img.youtube.com/vi/1--kPBb8dOU/maxresdefault.jpg)](https://youtu.be/1--kPBb8dOU)

*Watch the explainer: [Koala - run agents with confidence](https://youtu.be/1--kPBb8dOU) (YouTube).*

> **Preview:** `0.1.0-preview.11` is published, and v0.1 is in development. The
> [user guide](docs/user-guide/README.md) describes only what works today.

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

- A Mac with Apple silicon.
- macOS 26 or newer.
- Images built for `linux/arm64`. Intel (x86-64) images are not supported.

## Install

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
your Mac. See [limits](docs/user-guide/limits.md) for the details.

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

## License

Koala is licensed under the [Apache License 2.0](LICENSE).
