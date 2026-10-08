# Koala

```text
⠀⠀⢀⣠⡴⠶⠶⢦⣄⡀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⣠⡴⠶⠶⢦⣄⡀
⠀⢠⠟⠁⠀⠀⠀⠀⠈⠻⡄⠀⠀⣀⣀⣀⣀⠀⠀⢠⠟⠁⠀⠀⠀⠀⠈⠻⡄
⢠⡏⠀⠀⠠⠠⠠⠀⠀⣀⡽⠞⠋⠉⠉⠉⠉⠙⠳⢯⣀⠀⠠⠠⠠⠀⠀⠀⢹⡄
⢸⡇⠀⠠⠡⠡⠡⢡⡽⠋⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠙⢧⡡⠡⠡⠡⠁⠀⢸⡇
⠘⣇⠀⠠⠡⠡⠡⡿⠁⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠈⢷⠡⠡⠡⠁⠀⣸⠃
⠀⠹⣆⠀⠁⠁⢹⡇⠀⠀⠀⢿⠇⢀⣤⣤⡀⠸⡿⠀⠀⠀⢸⡇⠁⠁⠀⣰⠏
⠀⠀⠈⠳⢦⣤⣼⡇⠀⠀⠀⠀⠀⣯⣨⣿⣿⠀⠀⠀⠀⠀⢸⣧⣤⡴⠞⠁
⠀⠀⠀⠀⠀⠀⠀⢷⡀⠀⠀⠀⠀⣿⣿⣿⣿⠀⠀⠀⠀⢀⡾
⠀⠀⠀⠀⠀⠀⠀⠈⢳⣄⠀⠀⠀⠘⠻⠟⠃⠀⠀⠀⣠⡞⠁
⠀⠀⠀⠀⠀⠀⠀⢀⣤⠟⠳⢦⣄⣀⣀⣀⣀⣠⡴⠞⠻⣤⡀
⠀⠀⠀⠀⠀⠀⢠⡿⠁⠀⠈⢷⠀⠉⢉⠉⡉⠀⡾⠁⠀⠈⢿⡄
⠀⠀⠀⠀⠀⠀⢸⡇⠀⠀⠀⣼⢀⠔⡡⢊⠔⡀⣧⠀⠀⠀⢸⡇
⠀⠀⠀⠀⠀⠀⠈⢿⣄⣤⠾⠁⠠⢊⠔⡡⢊⠄⠈⠷⣤⣠⡿⠁
⠀⠀⠀⠀⠀⠀⣴⣶⠛⠳⢦⣄⣀⣀⠈⠀⣁⣀⣠⡴⠞⠛⣶⣦
⠀⠀⠀⠀⠀⠀⠙⠛⠶⠶⠶⠾⠛⠉⠉⠉⠉⠛⠷⠶⠶⠶⠛⠋
```

Koala is a developer microVM runtime for macOS 26 or newer on Apple silicon, using Apple's Virtualization framework. The initial scope includes ARM64 Linux guests, OCI and ready-to-use Linux images, disposable jobs, persistent environments, and explicit host-access grants.

The manager, per-VM worker and network helper, and the `koala` CLI are
implemented and proven on real VMs for the developer workflows (phases 1–3).
Security proofs (S02–S04) and release packaging (R01–R04) are still open; see the
[backlog](docs/tasks/README.md) for current status.

- **Using Koala:** [user guide](docs/user-guide/README.md)
- **Working on Koala:** [developer guide](docs/developer-guide.md)

- [Agreed requirements](docs/requirements.md)
- [Full architecture and design](docs/design.md)
- [Local API and CLI contract](docs/api.md)
- [Configuration-file contract](docs/configuration.md)
- [Guest protocol](docs/guest-protocol.md)
- [State store and SQL schema](docs/state-store.md)
- [Review resolutions and accepted decisions](docs/review-resolution.md)
- [Mandatory development loop](docs/development.md) and [repository instructions](AGENTS.md)
- [Implementation backlog, with dependencies and acceptance criteria](docs/tasks/README.md)
- [Architecture diagram](docs/diagrams/architecture.svg)
- [Diagram sources](docs/diagrams/) (Mermaid, extracted from the design; `render_architecture.py --check` reports drift)

![Koala architecture](docs/diagrams/architecture.svg)

The accepted design uses Swift for the manager, CLI and VM workers, with a Go networking backend running as one dedicated helper per VM. v0.1 includes lean workloads and a full systemd/Docker Linux profile. Network-policy edits require stop/restart; live edits and peer-VM grants are deferred alongside SDK delivery, GPU delegation, snapshots and cloning. Phase 1 measured and froze the feasibility budgets; production acceptance remains tied to the requirements and task evidence.

Every implementation task follows **design → implement → test → verify → review**. Required gates and evidence must be complete before a task is marked done.

## Development baseline

F01 supplies the initial reproducible build and experiment harness. On the pinned Apple-silicon macOS 26 toolchain:

```sh
scripts/check-portable.sh
scripts/check-integration.sh
scripts/run-experiment.sh example .artifacts/f01/bin/koala-harness self-test
```

`check-portable.sh` validates pinned configuration and the Go stub without making macOS/VZ claims. `check-integration.sh` fails unless it is running on Apple silicon with macOS 26+, then builds, tests, ad-hoc signs and inspects the Swift host harness and Go helper stub. Build output goes to `.artifacts/f01`; experiment logs and result metadata go to unique directories under `.artifacts/experiments`. These generated paths are ignored by version control.

Ad-hoc signing is also the v0.1 release signing: binaries ship through GitHub
releases and a Homebrew tap without Developer ID signing or notarization
([R02](docs/tasks/R02.md)). Per-task status, evidence and the next task are in
the [backlog](docs/tasks/README.md); the
[developer guide](docs/developer-guide.md) covers building, testing and the
real-VM harnesses.
