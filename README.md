# Koala

Koala is a proposed developer microVM runtime for macOS 26 or newer on Apple silicon, using Apple's Virtualization framework. The initial scope includes ARM64 Linux guests, OCI and ready-to-use Linux images, disposable jobs, persistent environments, and explicit host-access grants.

This repository currently contains requirements and design documents. There is no runnable VM manager yet.

- [Agreed requirements](docs/requirements.md)
- [Full architecture and design](docs/design.md)
- [Local API and CLI contract](docs/api.md)
- [Configuration-file contract](docs/configuration.md)
- [Guest protocol](docs/guest-protocol.md)
- [State store and SQL schema](docs/state-store.md)
- [Review resolutions and accepted decisions](docs/review-resolution.md)
- [Mandatory development loop](docs/development.md) and [repository instructions](AGENTS.md)
- [Implementation backlog — 38 tasks with dependencies and acceptance criteria](docs/tasks/README.md)
- [Architecture diagram](docs/diagrams/architecture.svg)
- [Editable architecture, lifecycle, startup, exec/attach, network, and host-broker diagrams](docs/diagrams/)

![Koala architecture](docs/diagrams/architecture.svg)

The accepted design uses Swift for the manager, CLI and VM workers, with a Go networking backend whose process placement is selected through benchmarks. v0.1 includes lean workloads and a full systemd/Docker Linux profile. Network-policy edits require stop/restart; live edits and peer-VM grants are deferred alongside SDK delivery, GPU delegation, snapshots and cloning. Performance has not yet been measured.

Every implementation task follows **design → implement → test → verify → review**. Required gates and evidence must be complete before a task is marked done.

## Development baseline

F01 supplies the initial reproducible build and experiment harness. On the pinned Apple-silicon macOS 26 toolchain:

```sh
scripts/check-portable.sh
scripts/check-integration.sh
scripts/run-experiment.sh example .artifacts/f01/bin/koala-harness self-test
```

`check-portable.sh` validates pinned configuration and the Go stub without making macOS/VZ claims. `check-integration.sh` fails unless it is running on Apple silicon with macOS 26+, then builds, tests, ad-hoc signs and inspects the Swift host harness and Go helper stub. Build output goes to `.artifacts/f01`; experiment logs and result metadata go to unique directories under `.artifacts/experiments`. These generated paths are ignored by version control.

Ad-hoc signing verifies the local F01 path only. Developer ID signing, notarization and distribution packaging remain in task R02. The current harness loads Virtualization.framework and reports platform limits; it does not boot a VM. Start VM feasibility work with [F02](docs/tasks/F02.md) after reviewing the completed [F01 evidence](docs/tasks/F01.md).
