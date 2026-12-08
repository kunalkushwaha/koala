# Contributing to Koala

Thanks for your interest in Koala. Bug reports, ideas, documentation fixes
and code are all welcome. If you only want to use Koala, start with the
[README](README.md) and the [user guide](docs/user-guide/README.md).

## Before you start

- **Bugs and requests:** [open an issue](https://github.com/kunalkushwaha/koala/issues/new/choose).
  The bug-report form asks for your host, the Koala version and the output
  of `koala system check`, which is usually what's needed to reproduce it.
- **Security problems:** don't open a public issue. Report them privately,
  as the [security policy](SECURITY.md) describes.
- **Larger changes:** open an issue first and describe what you want to
  change and why. A new feature, a new kind of access for VMs, or a change
  to the security model is easier to agree on before the code exists.
- **Small fixes** (typos, docs, an obvious bug with a test) can go straight
  to a pull request.

## How Koala is built

The manager, the CLI and the VM workers are written in Swift. Networking runs
in a Go helper, one per VM, and Linux adds a small C launcher. A per-user
manager keeps track of the VMs; each VM run has its own worker process and
network helper, each in its own sandbox.

![Koala architecture](docs/diagrams/architecture.svg)

The [developer guide](docs/developer-guide.md) is the detailed reference: the
repository layout, how the processes talk, the module map, building and
signing, the guest side, state, testing and how-tos.

## Build and test

### On a Mac

You need Apple silicon, macOS 26 or newer, and the pinned toolchains: Swift
6.4.2 (Xcode 27.2), Go 1.26.2 and Python 3.9 or newer
([config/toolchains.json](config/toolchains.json)).

```sh
scripts/check-portable.sh       # pinned configuration and the Go helper
scripts/check-integration.sh    # builds, signs and inspects the Swift harness and Go helper
swift test --build-system native --disable-sandbox --disable-automatic-resolution \
  --scratch-path .artifacts/w02c/build
```

Pass `--build-system native` to `swift build` and `swift test`: SwiftPM 6.4's
default build system can't link `koala`
([why](docs/developer-guide.md#before-you-start)).

### On Linux

Linux builds and unit tests run in the pinned Swift image, on any Docker
host:

```sh
docker run --rm -v "$PWD":/src -v koala-linux-build:/build -e KOALA_LINUX_BUILD=/build \
  swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278 \
  bash -c 'cd /src && scripts/check-linux.sh'
```

VM tests need an x86-64 machine with KVM: see
[Linux host](docs/developer-guide.md#linux-host) in the developer guide.

### Go helper

```sh
cd NetworkHelper && gofmt -l . && go test ./...
```

Everything generated goes under `.artifacts/`, which Git ignores. The
real-VM harnesses (`scripts/test-*.sh`) start real VMs and some need a person
at the keyboard; [testing](docs/developer-guide.md#testing) explains which.

## Pull requests

- **One change per pull request,** branched from `main`.
- **Say what changed and why,** and how you checked it: the commands you ran
  and what they printed. The pull request template has the list.
- **Tests:** a fix comes with a test that fails without it. Behaviour that
  needs a VM is shown with a real-VM run, not only unit tests.
- **Text a person reads** (`koala` output, errors) follows the rules in
  [AGENTS.md](AGENTS.md#human-readable-cli-output): aligned tables, one-line
  errors that say what to do, and `--json` unchanged.
- **Shared code is checked on both platforms.** `Sources/`, `Tests/`,
  `Package.swift` and `NetworkHelper/` build on macOS and Linux, so a change
  there is run on a Mac and on a Linux KVM host before it merges. If you can
  only test one, say so; the maintainers run the other.
- **Documentation:** if the change alters what a user sees, update the
  [user guide](docs/user-guide/README.md) page in the same pull request.

## Design documents

- [Requirements](docs/requirements.md)
- [Architecture and design](docs/design.md)
- [Local API and CLI contract](docs/api.md)
- [Configuration-file contract](docs/configuration.md)
- [Guest protocol](docs/guest-protocol.md)
- [State store and SQL schema](docs/state-store.md)
- [Decisions](docs/decisions/)
- [Developer journeys](docs/journeys.md): worked CLI examples, each proven by a
  test harness

## How the maintainers work

Each task has a record under [docs/tasks](docs/tasks/) with its design,
acceptance criteria and evidence, and follows **design → implement → test →
verify → review**. The [backlog](docs/tasks/README.md) lists every task. The
full rules are in the [development loop](docs/development.md) and the
[repository instructions](AGENTS.md). You don't need to write a task record
for a contribution; the maintainers add one when it's needed.

Releases ship through GitHub releases and the
[Homebrew tap](https://github.com/kunalkushwaha/homebrew-koala), one release
for both platforms: the Mac archive, and the Linux archive and Debian package.
The binaries are ad-hoc signed, without Developer ID signing or notarization
([R02](docs/tasks/R02.md)).

## License

By contributing, you agree that your contributions are licensed under the
[Apache License 2.0](LICENSE), the same as Koala.
