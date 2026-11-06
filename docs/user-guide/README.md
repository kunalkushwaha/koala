# Koala user guide

This guide is for developers who use the `koala` command line, on a Mac or
on a Linux machine. It explains how to run jobs, services, development
environments and AI agents in Koala VMs. The commands are the same on both;
the pages show a Mac, and [Koala on Linux](linux.md) covers what differs.<!-- source-only --> For how Koala is built, see the [design](../design.md) instead.<!-- /source-only -->

The latest release is `0.1.0-rc.1`, the release candidate for Koala 0.1.0.
This guide describes only what works today, and marks anything that is
planned but not built yet.

## What Koala is

Koala runs each of your Linux workloads in its own lightweight virtual
machine, on your Mac or on a Linux machine:

- **One VM per environment.** Each job, service or development environment
  gets its own Linux VM (ARM64 on a Mac, x86-64 on Linux), with its own
  kernel, disk and network stack.
  VMs do not share a network with each other.
- **A CLI and a background manager.** You type `koala` commands. A per-user
  manager (a launchd agent on a Mac, a systemd user service on Linux) keeps
  track of VMs and keeps them running after your terminal closes. No `sudo` is needed for everyday use.
- **Two guest profiles.** *Lean* VMs run one OCI image (a Docker-style
  image) with a minimal init. *Full* VMs run a Linux distribution with
  systemd and Docker Engine.
- **Agents with their keys outside the VM.** An AI agent's API keys can
  stay on your computer (in the login keychain on a Mac, in the broker's
  own encrypted files on Linux): the [broker](broker.md) adds a key only to the
  requests a policy allows, so the key never enters the VM. A
  [VM template](templates.md) sets an agent up in one command, as in
  `koala create hermes --template hermes`.

![How Koala fits together: the koala CLI talks to a per-user manager, which runs one VM per workload, each behind its own network helper](images/overview.svg)

Each VM has its own kernel and disk, and a network helper on the host that
checks every connection it makes.

## What Koala promises, and what it does not

Koala gives a workload **only the access you grant**:

- No host files, except directories you share explicitly. Shares are
  read-only unless you ask for read-write.
- No secrets, unless you grant a named secret to that VM.
- Internet access by default, but no access to your Mac's own services, your
  LAN or other VMs unless you grant it (internet can also be switched off).
- Published ports listen on `127.0.0.1` unless you ask for the LAN.

The VM, its guest kernel and everything running inside it are treated as
untrusted. Koala does **not** promise:

- To keep running after you log out of macOS, or across a reboot. See
  [limits](limits.md).
- To protect you from a compromised macOS, or from yourself: Koala trusts
  the logged-in user.
- That data the guest has already received can be taken back. Removing a
  secret or a share stops future access only.
- Dedicated CPU cores or a cap on total Mac memory use. See
  [limits](limits.md#memory-cpu-and-disk).

Koala is tested against a hostile guest ([S02](../tasks/S02.md)), its broker
against leaked keys ([S03](../tasks/S03.md)), and its manager, VM processes and
helpers by crashing them at chosen points ([S04A](../tasks/S04A.md)), on real
VMs on both platforms.

## Requirements

On a Mac:

- A Mac with Apple silicon.
- macOS 26 or newer.
- Images for `linux/arm64`. Intel (x86-64) images are not supported, and
  there is no Rosetta translation.

On Linux: Ubuntu 24.04 on x86-64 with kernel 6.12 or newer, access
to `/dev/kvm`, and images for `linux/amd64`. See
[Koala on Linux](linux.md#requirements).

## Tutorials

Step-by-step, with real commands and real output; each one leaves your Mac as it
found it, and each is tested by running it as written.

1. [Your first VM](tutorial-first-vm.md): run a command in a throwaway VM, make a VM
   that stays, work in it, and remove it (about five minutes).
2. [Run an AI agent safely](tutorial-agent.md): the Hermes agent from a template, its model
   through the broker, internet off; check what it can't reach (about fifteen minutes).
3. [Give a VM your data, not your Mac](tutorial-data.md): copy files in and out, share a
   folder read-only, and keep data on a volume, all with no internet (about ten minutes).
4. [Decide what an agent can reach](tutorial-policy.md): write a broker policy by hand,
   check and test it, allow one refused request and refuse another, switch it off and on
   (about fifteen minutes).
5. [Secrets and keys](tutorial-secrets.md): a secret the VM gets (as a file or a variable)
   and a key it never gets (a broker credential), side by side (about ten minutes).
6. [Services and ports](tutorial-services.md): a web server you open from your Mac, what
   happens when a service's process ends, and one Mac service for a VM with no internet
   (about ten minutes).
7. [Day 2](tutorial-day2.md): logs, stats, events and the console; detached jobs you
   attach to and cancel; changing a stopped VM; and tidying images (about fifteen minutes).
8. [Images, registries, and a full Linux with Docker](tutorial-images.md): pull images ahead of
   time, lean and full VMs, Docker without Docker Desktop, and a private registry's login
   (about fifteen minutes).

## Contents

1. [Getting started](getting-started.md): install, start the manager, and
   run a first job and a first VM.
2. [Jobs and VMs](vms.md): disposable jobs, persistent services and
   environments, VM spec files, and the VM lifecycle.
3. [Working inside a VM](working-in-vms.md): `exec`, terminals (`-it`),
   `attach`, `cp`, logs, the console, events and exit codes.
4. [Images and private registries](images.md): `image pull`, `registry
   login` and `logout`.
5. [Secrets](secrets.md): `secret set`, file and environment delivery, the
   login keychain and its approval prompt.
6. [Keys on your Mac (the broker)](broker.md): `credential`, `policy` and
   broker grants, so an agent's API keys never enter its VM.
7. [VM templates for agents](templates.md): `koala create --template`, an
   agent's VM, keys, volumes and setup in one command.
8. [Networking](networking.md): internet access, host services, the LAN and
   published ports.
9. [Shares, volumes and disks](storage.md): host directories, named
   volumes and disk sizes.
10. [Profiles: lean and full](profiles.md): systemd and Docker.
11. [Limits and behaviour](limits.md): logout, sleep, restarts, memory and
    disk, and what is not available yet.
12. [Troubleshooting](troubleshooting.md): error codes and what to do.
13. [Koala on Linux](linux.md): requirements, the Debian
    package, logging out, upgrading and removing on Linux.

### Examples

- [Run the Hermes agent](example-hermes.md): an AI agent's gateway from its
  official image, as a service VM with internet off, its model key on your
  Mac, and its data on a volume.
- [Run OpenClaw](example-openclaw.md) (tested on Linux and macOS): the OpenClaw
  gateway from its official image, with one script, internet off and its
  model key on your computer.
- [An X agent](example-x-agent.md): a normal browser in a VM that you sign
  in to through a live view, and an agent that reads X, drafts with a model
  (local Ollama or through the broker), and posts only what you approve.

<!-- source-only -->
Worked end-to-end examples, each run by a test harness against the real
manager, are in [developer journeys](../journeys.md).
<!-- /source-only -->

## Conventions in this guide

- `VM` is a VM's name or ID. A name must match exactly; if two VMs share a
  name, use the ID.
- Upper-case words such as `EXECUTION_ID` or `REGISTRY` are placeholders.
- Commands that change something accept `--wait`, so they return only when
  the change is finished. The examples use it. Without `--wait`, the command
  returns as soon as the manager has accepted the request.
- `--json` prints machine-readable output on stdout. Messages go to stderr.
