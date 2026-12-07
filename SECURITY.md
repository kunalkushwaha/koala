# Security policy

Koala runs untrusted workloads, AI agents among them, in virtual machines on
your computer, so its isolation is the point of the project. Reports of a way
around it are very welcome.

## Reporting a vulnerability

**Please don't open a public issue for a security problem.** Report it
privately instead, with GitHub's
[private vulnerability reporting](https://github.com/kunalkushwaha/koala/security/advisories/new)
(the **Security** tab, then **Report a vulnerability**).

Please include:
- the Koala version (`koala --version`) and the host (macOS or Linux, and
  its version);
- what a guest, a local user or a network peer can do that it shouldn't;
- the steps to reproduce it, and a proof of concept if you have one.

You'll get a reply within a week. Once a fix is released, the release notes
describe the problem, and credit you if you want to be named.

## Supported versions

Koala is before its first stable release. Fixes go into the next release
only, so please test the latest one before reporting.

| Version | Supported |
|---|---|
| The latest release | Yes |
| Older releases | No |

## What's in scope

- **A guest getting out:** a process in a VM reaching the host, other VMs,
  host files it wasn't given, or the network against its policy.
- **The broker:** a guest obtaining a credential the broker holds for it, or
  using one beyond its policy.
- **The manager and the CLI:** another local user controlling your VMs, or
  privilege gained through Koala's files, sockets or install.
- **Releases:** anything that lets a runtime, template or package that
  Koala's release key didn't sign be installed or trusted.

Bugs in the hypervisor itself (Apple's Virtualization framework, KVM or Cloud
Hypervisor) should go to those projects. Please tell us as well if Koala
makes one reachable.

## Known limits

- **There is no way yet to revoke a release key.** An install keeps trusting
  a key a newer package drops ([#252](https://github.com/kunalkushwaha/koala/issues/252)).
