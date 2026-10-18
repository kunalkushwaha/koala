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
