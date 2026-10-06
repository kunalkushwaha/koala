# Getting started

[User guide](README.md) > Getting started

## Installation

Installation: to be completed in [R02](../tasks/R02.md).

Koala will be distributed as GitHub release binaries and through a Homebrew
tap. The repository and tap names, and the install, upgrade and uninstall
steps, are not published yet. There is no `koala system install` or
`koala system uninstall` command yet.

The commands below assume Koala is already installed: the `koala` command is
on your `PATH`, and the manager is installed as your user's launchd agent
(`~/Library/LaunchAgents/dev.koala.manager.plist`).

## Start the manager

```sh
koala system start
```

This starts the installed manager and waits until it answers (up to 600
seconds; change that with `--timeout S`). It prints `manager running`, or
`manager already running`.

Check the installation and the manager at any time:

```sh
koala system info
```

```text
installation: verified /path/to/koala-manager
manager: running BUILD
```

`installation: unverified (...)` means the launchd agent is missing or does
not pass Koala's checks (owner, permissions, signature). See
[troubleshooting](troubleshooting.md#the-manager-does-not-start).

## Run a first job

A job is a command in a throwaway VM. The VM is removed automatically when
the command ends.

```sh
koala run --image docker.io/library/alpine:3 -- /bin/sh -c 'echo hello from the guest; uname -m'
```

- Everything after `--` is the command, passed as-is (no host shell).
- The image is fetched on first use. See [images](images.md).
- `koala` stays attached and prints the command's output. Its exit status is
  the command's exit status.

## Create a first persistent VM

An *environment* VM stays up until you stop it, and you run commands in it
with `koala exec`:

```sh
koala create dev --image docker.io/library/alpine:3 --wait
koala start dev --wait
koala exec dev -- /bin/sh -c 'cat /etc/os-release'
koala exec -it dev -- /bin/sh        # an interactive shell; type exit to leave
```

See what you have:

```sh
koala list
koala inspect dev
```

## Clean up

```sh
koala stop dev --wait
koala rm dev --wait
```

## Stop the manager

```sh
koala system stop
```

This refuses while VMs are running, and names them. To stop those VMs first,
then the manager:

```sh
koala system stop --stop-vms
```

## Next steps

- [Jobs and VMs](vms.md): services, VM spec files and resources.
- [Working inside a VM](working-in-vms.md): `exec`, `cp`, logs.
- [Developer journeys](../journeys.md): complete, tested examples.
