# Contributing to Koala

This page is for engineers who build, test or change Koala. If you only want to
use it, see the [README](README.md) and the
[user guide](docs/user-guide/README.md).

The [developer guide](docs/developer-guide.md) is the detailed reference: the
repository layout, how the processes talk, the module map, building and signing,
the guest side, state, testing and how-tos.

## Project status

The manager, the per-VM worker and network helper, and the `koala` CLI are
implemented and proven on real VMs for the developer workflows (phases 1–3).

The input-hardening and malicious-guest isolation proofs
([S02A](docs/tasks/S02A.md), [S02B](docs/tasks/S02B.md)) are complete, and so
is the secret-free host-broker example ([S03](docs/tasks/S03.md),
[docs/examples/host-broker.md](docs/examples/host-broker.md)). Still open:

- multi-VM endurance and final reconciliation ([S04](docs/tasks/S04.md));
- release packaging ([R01](docs/tasks/R01.md)–[R04](docs/tasks/R04.md)).

The [backlog](docs/tasks/README.md) has each task's status, dependencies,
acceptance criteria and evidence.

## How Koala is built

The manager, the CLI and the VM workers are written in Swift. Networking runs
in a Go helper, one per VM. v0.1 includes lean workloads and a full
systemd/Docker Linux profile. Network-policy edits need a stop and restart.
Live edits, peer-VM grants, the SDK, GPU delegation, snapshots and cloning are
deferred. Phase 1 measured and froze the feasibility budgets; production
acceptance is tied to the requirements and to task evidence.

![Koala architecture](docs/diagrams/architecture.svg)

The diagram sources are Mermaid, in [docs/diagrams](docs/diagrams/), and are
extracted from the design. `render_architecture.py --check` reports drift.

## Design documents

- [Requirements](docs/requirements.md)
- [Architecture and design](docs/design.md)
- [Local API and CLI contract](docs/api.md)
- [Configuration-file contract](docs/configuration.md)
- [Guest protocol](docs/guest-protocol.md)
- [State store and SQL schema](docs/state-store.md)
- [Review resolutions and accepted decisions](docs/review-resolution.md)
- [Developer journeys](docs/journeys.md): worked CLI examples, each proven by a
  test harness

## How we work

Every implementation task follows **design → implement → test → verify →
review**, in that order. Before you change code, create or update the task's
record under [docs/tasks](docs/tasks/). A task is done only when its required
gates and evidence are complete. The full rules are in the
[development loop](docs/development.md) and the
[repository instructions](AGENTS.md).

## Build and test

On Apple silicon with macOS 26 or newer, and the pinned toolchains
(Swift 6.4.2 from Xcode 27.2 on the Mac, Go 1.26.2; see
[config/toolchains.json](config/toolchains.json)):

```sh
scripts/check-portable.sh
scripts/check-integration.sh
scripts/run-experiment.sh example .artifacts/f01/bin/koala-harness self-test
```

- `check-portable.sh` validates the pinned configuration and the Go stub
  without making any macOS or Virtualization framework claims.
- `check-integration.sh` refuses to run unless the host is Apple silicon with
  macOS 26 or newer. It then builds, tests, ad-hoc signs and inspects the Swift
  host harness and the Go helper stub.

On the Mac, pass `--build-system native` to `swift build` and `swift test`.
SwiftPM 6.4's default build system can't link `koala` and makes the binaries
larger ([developer guide](docs/developer-guide.md#before-you-start)).

Everything generated goes under `.artifacts/`, which Git ignores. For the
production binaries, the test suites and the real-VM harnesses, see
[building and signing](docs/developer-guide.md#building-and-signing) and
[testing](docs/developer-guide.md#testing) in the developer guide.

## Releases

Releases are ad-hoc signed, which is also the v0.1 release signing: binaries
ship through GitHub releases and a Homebrew tap, without Developer ID signing
or notarization ([R02](docs/tasks/R02.md)). Since 0.1.0-preview.15 one release
holds both platforms: the Mac archive, and the Linux archive and Debian
package ([R02U](docs/tasks/R02U.md)).
