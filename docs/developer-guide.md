# Koala developer guide

For engineers who will build, test and change Koala. It explains where
things are and how the pieces fit, and links to the contracts rather than
repeating them:

- [design.md](design.md): architecture, lifecycle, security boundaries.
- [api.md](api.md): the local API and CLI contract.
- [guest-protocol.md](guest-protocol.md): worker ↔ guest control.
- [state-store.md](state-store.md): the SQLite store and recovery rules.
- [configuration.md](configuration.md): VM files and daemon settings.
- [journeys.md](journeys.md): worked CLI examples, each proven by a harness.
- [development.md](development.md) and [tasks/README.md](tasks/README.md):
  the mandatory task loop and the backlog.

This guide describes the repository as of task D03 (2026-10-06). Where the
code and an older document disagree, the code and the latest task record
win; the D03 record lists the known differences.

## Contents

1. [Before you start](#before-you-start)
2. [Repository layout](#repository-layout)
3. [Processes and how they talk](#processes-and-how-they-talk)
4. [Module map](#module-map)
5. [Building and signing](#building-and-signing)
6. [The guest side](#the-guest-side)
7. [State](#state)
8. [Testing](#testing)
9. [Linux host](#linux-host)
10. [The task loop and committing](#the-task-loop-and-committing)
11. [How-tos](#how-tos)

## Before you start

- **Host:** Apple silicon, macOS 26 or newer, for the macOS build.
  `scripts/check-integration.sh` refuses anything else. Linux builds and VM
  tests run in the pinned build image on an x86-64 KVM host: see
  [Linux host](#linux-host).
- **Pinned toolchains** ([config/toolchains.json](../config/toolchains.json)):
  Swift 6.4.2 (Xcode 27.2) on the Mac, Go 1.26.2, Python 3.9 or newer. Linux
  builds in its pinned Swift 6.3.3 image.
  `Package.swift` uses tools version 6.2.
- **On the Mac, build and test with `--build-system native`** (MAC14, #445).
  SwiftPM 6.4's default build system can't link `koala` here, and it links
  modules a product never uses: SwiftNIO and more into the sandboxed
  `koala-broker`, which grows from 1.2 MB to 10.8 MB. `package-release.sh`
  refuses a broker that contains SwiftNIO. Older harnesses that read
  `.build/arm64-apple-macosx/…` need the flag added when they are next run.
- **Pinned Swift dependencies** (exact versions in
  [Package.swift](../Package.swift) and `Package.resolved`):
  `apple/containerization` 0.47.0, `swift-nio` 2.103.0, `swift-system` 1.6.4.
- **Also used by the scripts:** Docker (guest helpers and the full guest
  root are built in `linux/arm64` containers), `openssl` (test registry
  certificates), `uv` (the F10 validator environment), `codesign`,
  `launchctl`, `curl`.
- **Everything generated goes under `.artifacts/`**, which is ignored by Git.

## Repository layout

| Path | What it holds |
| --- | --- |
| `Package.swift` | The one production Swift package: libraries, executables, fixtures and tests |
| `Sources/` | Swift targets (one directory each) and one C target, `KoalaSandboxSupport` |
| `Tests/` | Swift Testing suites, one per library (`Tests/<Target>Tests`) |
| `NetworkHelper/` | Go module `github.com/koala-vm/koala/networkhelper`: the `koala-net` helper and earlier prototypes |
| `Experiments/F02`…`F09`, `F11` | Phase-1 feasibility prototypes, each its own Swift package (F11 is a single file) |
| `Experiments/F08/Guest/` | Guest-side sources still in production use: the C helpers, systemd units and the full-root Dockerfile |
| `config/` | `toolchains.json`, `dependencies.lock.json`, `koala-worker.entitlements` |
| `Configuration/` | `koala-image-extractor.entitlements` |
| `scripts/` | Build, prepare, harness (`test-*.sh`) and validator (`validate_*.py`) scripts; `scripts/fixtures/` has test-only guest C programs |
| `tools/` | Pinned Python requirements for the F10 contract validator |
| `docs/` | Requirements, design, contracts, decisions, diagrams and task records |
| `docs/contracts/` | Frozen F10 contracts: `openapi.json`, JSON schemas, state SQL, fixtures and the generated manifest |

## Processes and how they talk

```text
koala (CLI) ──HTTP/1.1 over a Unix socket──▶ koala-manager (launchd agent)
                                              │  SQLite state, operations
                                              ├─ spawns ─▶ KoalaImageExtractor.app (App Sandbox, per extraction)
                                              ├─ spawns ─▶ koala-net (one per VM with a network)
                                              └─ spawns ─▶ koala-manager worker --run-dir DIR
                                                           (under sandbox-exec, one per running VM)
                                                             │ Virtualization.framework
                                                             ▼
                                                           Linux guest (vminitd + Koala helpers)
```

| Process | Binary | Started by | Notes |
| --- | --- | --- | --- |
| CLI | `koala` | the user | `--socket PATH` overrides the default socket |
| Manager | `koala-manager --config PATH` | launchd job `dev.koala.manager` | Owns state and every helper; serves the API |
| Worker | `koala-manager worker --run-dir DIR` | the manager, through `/usr/bin/sandbox-exec -f DIR/sandbox.sb` | Same signed executable as the manager; one per running VM |
| Network helper | `KoalaNet.app/Contents/MacOS/koala-net --production --packet-fd 3 --lifecycle-fd 4` | the manager | Go; one per VM session; App Sandbox (C06A) |
| Image extractor | `KoalaImageExtractor.app/Contents/MacOS/koala-image-extractor` | the manager | App Sandbox; no network or Keychain |
| Host copy helper | `koala-transfer` | the CLI (`koala cp`) | Found beside the real path of `koala`, or `--transfer-helper` |

### CLI ↔ manager

- HTTP/1.1 and WebSocket over a user-private Unix socket. The default is
  `<DARWIN_USER_TEMP_DIR>/koala/manager.sock` (`KoalaPaths.defaultSocket` in
  `Sources/KoalaClient/KoalaClient.swift`); the manager config's `socket`
  field changes it.
- Server: `LocalAPIServer` (SwiftNIO) in `KoalaAPI`. Client: `KoalaClient`.
- The contract (resources, errors, streams, operations) is
  [api.md](api.md) and [contracts/openapi.json](contracts/openapi.json).
- You can drive it directly, as the harnesses do:
  `curl --unix-socket "$SOCK" http://koala/v1/system`.

### launchd

- `koala system start` / `system stop` use `KoalaServiceController`
  (`Sources/KoalaClient/KoalaServiceController.swift`). It verifies the
  installed job `dev.koala.manager` at
  `~/Library/LaunchAgents/dev.koala.manager.plist` and signals it with
  `launchctl kickstart` and `launchctl kill SIGTERM`.
- **Installing the job is R02's and is not built yet.** Real-manager
  harnesses write a test plist themselves (`RunAtLoad` false,
  `KeepAlive` false, `AbandonProcessGroup` true, `ProcessType`
  Interactive), bootstrap it, and remove it in a trap. They refuse to run if
  a `dev.koala.manager` job or plist already exists.
- On SIGTERM the manager stops serving and exits; workers keep their VMs
  and the next manager re-adopts them (`KoalaManagerDaemon.swift`).

### Manager ↔ worker

`ProductionWorkerRuntime` (`Sources/KoalaRuntime`) prepares a per-run
directory under the configured `runtimeRoot` and spawns the worker with
`posix_spawn`. Files in the run directory (`RuntimeModels.swift`):

| File | Purpose |
| --- | --- |
| `plan.json`, `bootstrap.json` | The launch plan and the worker bootstrap (it binds the sandbox profile's SHA-256) |
| `reconnect.secret` | Secret for the HMAC proofs on every worker socket |
| `control.sock`, `execution.sock`, `stream.sock` | Owner-only listeners: lifecycle control, execution start/query, execution data streams |
| `events.jsonl` | The worker journal (see [State](#state)) |
| `serial.log`, `worker.stderr` | Diagnostics |
| `disk.lease`, `process.json`, `sandbox.sb`, `tmp/` | Disk lease lock, process identity record, Seatbelt profile, scratch |

- The worker inherits fixed descriptors: 3 bootstrap, 4 secret, 5 serial,
  6 journal, 7 control listener, 8 lease, 9 execution listener, 10 stream
  listener, 11 secret input (when the run has secrets), 12 network packet
  socket (when it has a network).
- The worker refuses to run unless it is sandboxed
  (`ProductionWorkerProcess.swift`).
- Wire formats: the frozen stream contract is
  [contracts/worker-stream.md](contracts/worker-stream.md); the IPC and
  execution schemas are `contracts/schemas/worker-ipc.schema.json` and
  `worker-execution.schema.json`.
- The manager side of these sockets is in `KoalaManager`
  (`WorkerControlClient`, `WorkerExecutionClient`, `WorkerStreamClient`,
  `WorkerJournalReader`).

### Worker ↔ guest

- The worker builds and runs the VM with Apple Containerization
  (`LinuxContainer`, `VZVirtualMachineManager`) in
  `Sources/KoalaWorker/ProductionVZWorker.swift`. Containerization talks to
  its `vminitd` agent in the guest over vsock.
- Koala's logical guest contract, and how it maps onto upstream
  `com.apple.containerization.sandbox.v3`, is
  [guest-protocol.md](guest-protocol.md).
- Executions, transfers and secret files run as guest processes through
  Koala's C helpers (see [The guest side](#the-guest-side)).

### Network helper

- The manager owns every helper (S01B2A): `DaemonNetworkSessions` →
  `NetworkSessionTable` → `DedicatedNetworkSessionProvider`, which spawns
  `koala-net` with an inherited packet socket and lifecycle descriptor.
- The worker receives only its run's packet endpoint (descriptor 12) and
  attaches it as the VM's Virtio network device.
- Policy is compiled host-side (`NetworkPolicyCompiler`) and enforced in the
  helper (`NetworkHelper/internal/policy`, `internal/session`).
- If `networkHelper` is absent from the manager config, VMs boot without a
  NIC and a spec with grants or publication is refused with
  `NETWORK_UNAVAILABLE`.
- Design background: [design.md, Networking and host access](design.md#networking-and-host-access)
  and [ADR 0001](decisions/0001-network-backend.md).

## Module map

Process: **M** manager, **W** worker (the same binary in worker mode),
**C** CLI, **X** image extractor, **T** host `koala-transfer`, **H** F01
harness. A library linked by the manager for shared types is listed under
the process where its main code runs.

### Product libraries and executables

| Target | Kind | Runs in | Purpose and main types |
| --- | --- | --- | --- |
| `KoalaCore` | library | M (types everywhere) | `StateStore` actor (the only SQLite connection), `SQLiteConnection`, `ManagerLock`, state models, share grants, log state, canonical JSON. Compiles in `Resources/state-v1.sql` … `state-v11.sql` (`StateMigrations.swift`; no resource bundle) |
| `KoalaAPI` | library | M | `LocalAPIServer` (NIO HTTP/1.1 and WebSocket on the Unix socket), `APIRouter`/`APIRoute`, `ControlAPI` (system and operation routes), `OperationService`, `StrictJSON`, `CursorCodec`, `BoundedCall` |
| `KoalaClient` | library | C | `KoalaClient` (socket client), CLI parsing (`CLISupport`), `ExecutionAttachClient`, `TransferStreamClient`, `KoalaServiceController`, `TransferHelperTrust`, `SecretInput` |
| `KoalaConfiguration` | library | C, M | VM file parser and loader for [configuration.md](configuration.md); `PortableVMExport` |
| `KoalaRuntimeBundle` | library | M | Runtime bundle and catalog stores, manifest parsing, compatibility checks |
| `KoalaRuntimeUpdate` | library | M | Stopped-VM runtime updates and rollback; `RuntimeUpdateRoutes` |
| `KoalaSecrets` | library | M | Named secrets in the login Keychain (`KeychainNamedSecretStore`), `NamedSecretRoutes` |
| `KoalaImage` | library | M, X | Registry client, content store, Keychain credential store, image preparation through the extractor, `ImageControlRoutes` |
| `KoalaStorage` | library | M | `DiskStorageService` (managed disks and volumes, ext4 through Containerization), `VolumeRoutes` |
| `KoalaNetwork` | library | M | Helper sessions (`DedicatedNetworkSessionProvider`, `NetworkSessionTable`), policy compiler, host route monitor |
| `KoalaWorker` | library | W | `ProductionVZWorker`, the worker's control/execution/stream servers, `WorkerJournal`, guest execution, transfer and secret I/O, `WorkerModels` |
| `KoalaResources` | library | M | Admission (`ResourceAdmissionController`), memory-pressure monitor, resource sampling and reports |
| `KoalaManager` | library | M | `LifecycleManager`, worker clients, `WorkerJournalReader`, `ExecutionReconciler`, guest secret resolution |
| `KoalaRuntime` | library | M, W | `ProductionWorkerRuntime` (spawn), `ProductionWorkerProcess` (worker-mode entry), `WorkerSandboxProfile`, launch-plan resolution, job cleanup, `HostPowerObserver` |
| `KoalaExecution` | library | M | `ExecutionService`, `ExecutionRoutes`, enforcement (deadlines, cancel), log ingestion, process resolution from image metadata |
| `KoalaJobs` | library | M | VM definitions and lifecycle services and `VMRoutes`; disposable jobs (`JobService`, `JobRoutes`, orchestration); wake recovery |
| `KoalaLogs` | library | M | Log spool, log and event ingestion, `LogRoutes`, `EventRoutes` |
| `KoalaTransfer` | library | M | Manager-side file transfer service, stream and routes |
| `KoalaTransferHost` | library | C | Host-side transfer codec and `SafeHostTransfer` |
| `KoalaSandboxSupport` | C library | W | `koala_sandbox_is_sandboxed`, a shim for a variadic libsystem_sandbox call Swift cannot make |
| `KoalaManagerDaemon` | executable `koala-manager` | M, W | Composes every service and route; `worker --run-dir` selects worker mode |
| `KoalaInstall` | library | C | `system install`/`uninstall` (R02A): `InstallPayload` (`install.json` checks), `Installer` (staging, re-signing, runtime pull and import, `manager.json`, LaunchAgent, rollback), `SystemInstallTools` |
| `KoalaCLI` | executable `koala` | C | `KoalaCommand` (command dispatch), `Attach`, `Copy`, `Credentials`, `Install` |
| `KoalaImageExtractor` | executable `koala-image-extractor` | X | Reads an extraction plan, writes only preopened outputs |
| `KoalaTransferHelper` | executable `koala-transfer` | T | Built from `Experiments/F08/Guest/koala-transfer.c`, the same source as the guest agent |
| `KoalaHarness` | executable `koala-harness` | H | F01 environment report and self-test |

### Fixture executables (test only)

Fixtures drive production code from harnesses. They are SwiftPM products
only so harnesses can build them; they are not part of a distribution.

| Product | Used by |
| --- | --- |
| `koala-state-fixture` | `test-c01.sh` |
| `koala-api-fixture` | `test-c02.sh` |
| `koala-configuration-fixture` | `validate_w07a.py` |
| `koala-runtime-bundle-fixture` | `test-c10a.sh` |
| `koala-secrets-fixture` | `test-w06a.sh`, `test-w09a3.sh` |
| `koala-image-fixture` | `test-c03.sh`, `test-c04.sh`, `test-w09a3.sh` |
| `koala-storage-fixture` | `test-c05.sh` |
| `koala-network-fixture` | `test-c06.sh`, `test-s01a2.sh`, `test-s01b1.sh`, `test-s01c1.sh`, `test-s01c3.sh` |
| `koala-worker-fixture` | `test-c07.sh` |
| `koala-resources-fixture` | `test-c08.sh` |
| `koala-log-spool-fixture` | `test-w08a1.sh`, `test-w08a2.sh` |
| `koala-lifecycle-state-fixture` | `test-c09a.sh` |
| `koala-manager-fixture` | `test-c09b.sh` |
| `koala-lifecycle-fixture` | `test-c09c.sh`, `arm-c09c-session.sh` |
| `koala-runtime-update-fixture` | `test-c10b.sh` |
| `koala-runtime-resolver-fixture` | `test-c10c.sh` |
| `koala-execution-fixture` | `test-w01a.sh`, `test-w01b.sh`, `test-w03a.sh` |
| `koala-guest-execution-fixture` | `test-w01c.sh` |
| `koala-stream-fixture` | `test-w02a.sh` |
| `koala-guest-stream-fixture` | `test-w02c.sh` |
| `koala-cleanup-fixture` | `test-w03b.sh` |
| `koala-job-ledger-fixture` | `test-w03c1.sh` |
| `koala-job-identity-fixture` | `test-w03c2a.sh` |
| `koala-job-backend-fixture` | `test-w03c2b.sh` |
| `koala-job-root-fixture` | `test-w03c2c1.sh` |
| `koala-catalog-root-fixture` | `test-w03c2c2a.sh` |
| `koala-volume-binding-fixture` | `test-w03c2c2b1.sh` |
| `koala-transfer-fixture` | `test-w04a1.sh` |
| `koala-guest-transfer-fixture` | `test-w04a2b1.sh`, `test-w04a2b2.sh`, `test-w04b2a.sh`, `test-w04b2b.sh` |
| `koala-share-grant-fixture` | `test-w05a1.sh` |
| `koala-secret-delivery-fixture` | `test-w06b1.sh`, `test-w06b2.sh`, `test-w06c1.sh`, `test-w06c2.sh` |
| `koala-job-volume-success-fixture` | Most later real-VM harnesses (C11, W03C2C2B2A onward, S01, W09), including every W09B journey |

`koala-job-volume-success-fixture prepare-manager …` is how real-manager
harnesses get a working installation: it registers signed lean and full
runtime bundles and the `fixture-full` catalog entry in a fresh state root,
and writes the manager's `--config` JSON (`Sources/KoalaManagerDaemon/ManagerConfiguration.swift`
lists every field).

## Building and signing

### The F01 baseline

```sh
scripts/check-portable.sh      # Go format and tests, validator syntax; no macOS claims
scripts/check-integration.sh   # Apple silicon + macOS 26 only: build.sh, then inspect the artifacts
```

`scripts/build.sh` runs `swift test` and builds `koala-harness` and the Go
stub into `.artifacts/f01` (override with `KOALA_F01_OUT`). It does not build
the production binaries.

### Production binaries

There is no single production build script yet (packaging is R02). The
harnesses build what they need, and this is the pattern to copy (from
`scripts/test-w09b3.sh`):

```sh
BUILD="$ROOT/.artifacts/w02c/build"   # shared scratch path; KOALA_<TASK>_BUILD overrides
swift build --build-system native --disable-sandbox --disable-automatic-resolution \
  --scratch-path "$BUILD" -c release --product koala-manager
REL="$BUILD/arm64-apple-macosx/release"

GOFLAGS=-mod=readonly go -C NetworkHelper build -trimpath -ldflags '-s -w' \
  -o "$RUN/koala-net" ./cmd/koala-net
```

### Ad-hoc signing

v0.1 ships ad-hoc signed (R02, decided 2026-10-05). Virtualization.framework
needs `com.apple.security.virtualization` on the process that runs VMs:

```sh
# Manager and worker (one binary). The identifier must equal the manager
# config's workerCodeIdentifier.
codesign --force --sign - --identifier dev.koala.manager \
  --entitlements config/koala-worker.entitlements "$RUN/koala-manager"

# Network helper (C06A): the provider refuses a helper that is not App
# Sandboxed, which needs a bundle. This moves the binary into KoalaNet.app
# and signs it with Configuration/koala-net.entitlements.
bash scripts/koala-net-app.sh "$RUN/koala-net" "$RUN/KoalaNet.app"
# The manager config's networkHelper is "$RUN/KoalaNet.app/Contents/MacOS/koala-net".

# Image extractor: wrapped in KoalaImageExtractor.app with an Info.plist
# (CFBundleIdentifier dev.koala.image-extractor), then signed with App Sandbox.
codesign --force --sign - --timestamp=none --identifier dev.koala.image-extractor \
  --entitlements Configuration/koala-image-extractor.entitlements "$APP"
```

- Fixtures that run VMs themselves are signed with the same worker
  entitlements (for example `dev.koala.job-volume-success-fixture`).
- Check the result with `codesign -d --entitlements :- BINARY` (the
  harnesses save it as evidence).
- Harnesses copy each fresh build out of the scratch path and sign the
  copy; sign again after every rebuild.

## The guest side

### Profiles

- **Lean:** the init/agent (Apple's `vminitd`, from the pinned `vminit`
  image) is PID 1 and starts workloads directly.
- **Full:** systemd is PID 1. Koala's agent runs as
  `koala-guest-agent.service`, and executions run in systemd's namespaces
  through the `koala-host-exec` broker (W01D).
- Background: [design.md, Guest profiles](design.md#guest-profiles) and
  [ADR 0002](decisions/0002-guest-profiles.md).

### Runtime artifacts

`scripts/build-runtime.sh [OUTPUT]` rebuilds every runtime file from pinned
inputs into one folder (default `.artifacts/runtime/<UTC>-<id>`) with a
`provenance.json` and content manifests ([R01A](tasks/R01A.md)). It needs
Docker and, on the first run, the network. It drives the scripts below.
How this build differs from Linux's (`scripts/build-runtime-linux.sh`), the
plan to bring the two together, and what Kata's kernel teaches us:
[runtime-build.md](runtime-build.md).

| Script | Produces | Inputs |
| --- | --- | --- |
| `scripts/prepare-f02.sh` | `.artifacts/f02/runtime`: `vmlinux.container`, `init.ext4`, `base.ext4`, `writable.ext4` | The Kata Containers 3.17.0 arm64 kernel (tarball and kernel SHA-256 pinned), or the kernel `KOALA_F02_KERNEL` names, and `vminit` and `alpine` pulled by digest (the F02 prototype's `prepare`). `build-runtime.sh` passes the lean kernel it builds (R05B1, MAC08: `Experiments/L02/build-lean-kernel.sh arm64`, checked against `LEAN_KERNEL_OUTPUT_SHA`); test harnesses keep Kata's |
| `scripts/prepare-f08-kernel.sh` | `.artifacts/f08/kernel/vmlinux-arm64` | Linux 6.18.60 (MAC11) with the pinned Containerization kernel config; every input digest is checked, the built config must have 58 required options on, and the output matches its pin (a cached 6.18.5 source or kernel is rebuilt) |
| `scripts/prepare-f08.sh` | `.artifacts/f08/runtime`: the full Ubuntu 24.04 root image (the fixture uses `root-8192.ext4`), `vmlinux.container`, `package-lock.txt` | `docker build` of [Experiments/F08/Guest/Dockerfile](../Experiments/F08/Guest/Dockerfile) from locked packages, exported and converted by the F08 prototype; skipped when the input digest is unchanged (`KOALA_F08_FORCE=1` rebuilds) |

- The fixture's `prepare-manager` turns these into signed runtime bundles:
  - lean: the F02 kernel, `init.ext4`, and a generated control filesystem
    holding busybox, `koala-exec-status` and any `KOALA_FIXTURE_LEAN_SBIN`
    agents;
  - full: the F08 kernel and root, plus the F02 control filesystems.
- **Releases** ([R01B](tasks/R01B.md)): `koala-runtime` (the maintainer's
  tool, not shipped to users) turns a runtime build into a signed release
  folder and imports it into a manager:
  - `koala-runtime key create --key-id ID`: once; the key lives only in your
    login keychain;
  - `koala-runtime bundle --runtime-build DIR --version V --key-id ID --output OUT`;
  - `koala-runtime verify --release OUT --trust FILE`;
  - `koala-runtime import --release OUT --trust FILE --artifact-root DIR --state-root DIR`,
    which prints the `manager.json` entries.

  `scripts/test-r01b.sh` runs it end to end with a throwaway keychain.
  Publishing is [R01C](tasks/R01C.md).
- **Packages are locked.** Every Ubuntu and Docker package the Dockerfile
  installs is listed in
  [runtime-packages.lock](../Experiments/F08/Guest/runtime-packages.lock)
  with its version and SHA-256:
  - `scripts/runtime_packages.py fetch` downloads them (archive, then
    Launchpad) into `.artifacts/runtime/deb-cache` and the git-ignored
    `Experiments/F08/Guest/debs/`;
  - the image build installs only those files, offline (`koala-apt`).

  To change packages, edit `packages-*.txt`, run
  `scripts/runtime_packages.py update-lock` and review the lock diff. A list
  entry that is not locked fails the build.
  - Pass `--snapshot YYYYMMDDTHHMMSSZ` to resolve against
    `snapshot.ubuntu.com` at that time. Without it, the live archive can
    break the version pins: `systemd=…8.17` no longer resolves once 8.18 is
    published (L02C2).
  - The Linux track also keeps an amd64 lock,
    `runtime-packages-amd64.lock`, made with `update-lock --arch amd64` and
    fetched with `fetch --arch amd64 DEST`. Use the same snapshot for both
    locks so that their versions match.
- **Guest tools:** harnesses read `busybox` and `koala-exec-status` from
  `KOALA_GUEST_TOOLS`, which defaults to `.artifacts/guest-tools/62e2810e33b6`.
  - To create them, run `build-runtime.sh` and point `KOALA_GUEST_TOOLS` at
    its `guest-tools/` folder. It holds busybox and all four helpers.
  - busybox is Ubuntu's `busybox-static` 1:1.36.1-6ubuntu3.1 (arm64), from
    the locked builder stage. It is byte-identical to the copy in that
    default directory.

### Guest C helpers (`Experiments/F08/Guest`)

They are built static for `linux/arm64` in the Dockerfile's
`subreaper-builder` stage. Harnesses copy them out with `docker create` and
`docker cp`.

| Helper | Role |
| --- | --- |
| `koala-exec-status` | Execution wrapper: applies identity, cwd and env, runs argv, records exactly one `v1 exit N` / `v1 signal N` result (see [guest-protocol.md](guest-protocol.md#pinned-v01-execution-status-mapping)) |
| `koala-host-exec` | Full profile: `server` (as `koala-host-exec.service`, socket `/run/koala-host-exec.sock`) and `client-v4`; runs executions in systemd's namespaces |
| `koala-transfer` | Guest side of the file-transfer protocol; also installs secret files |
| `koala-subreaper` | Marks `vminitd` a child subreaper in the full profile (`koala-agent-wrapper`) |

The worker chooses the helper path by profile (`ProductionVZWorker.swift`):
- lean: `/usr/local/sbin/…`, or `/run/koala-control/usr/local/sbin/…` when
  the control filesystem is mounted;
- full: `/bin/busybox chroot /host /usr/local/sbin/…`.

## State

- **SQLite:** `KoalaCore.StateStore` under the manager config's `stateRoot`.
  The manager is the only writer. Migrations are
  `Sources/KoalaCore/Resources/state-vN.sql`, and each must stay
  byte-identical to its frozen copy in `docs/contracts/` (`state.sql` is
  v1). Contract and rules: [state-store.md](state-store.md).
- **Adding a migration:** after adding `state-vN.sql`, run
  `scripts/embed-state-migrations.py`. It regenerates
  `Sources/KoalaCore/StateMigrations.swift`, which compiles the SQL into the
  binaries. Don't declare SwiftPM `resources:`: a resource bundle exists only
  on the build Mac, and the release gate (`release_payload.py
  self-contained`) refuses any binary that names one (R02K).
- **Worker journals:** each worker appends events to its run's
  `events.jsonl`. The manager reads them (`WorkerJournalReader`) and ingests
  them idempotently into `worker_events` by `(run_id, sequence)`.
- **Other roots** (all from the manager config): `storageRoot` (disks and
  volumes), `artifactRoot` (images, runtime bundles, catalog), `runtimeRoot`
  (run directories), `scratchRoot`, and the log spool under
  `<stateRoot>/logs`.
- **Remembered runtime verification** ([C26](tasks/C26.md)): the manager
  hashes a runtime's files once, at import or at its first start, and keeps
  a record per file in `<artifactRoot>/verified/` (owner-only). A start
  reuses it while the file's device, inode, size and change and
  modification times are unchanged; any change hashes the file again. A
  file changed less than 2 s before its hash is not recorded. To force every
  file to be hashed again (for example after a disk error), stop the
  manager and remove `<artifactRoot>/verified`. Release folders never get
  records (their files must match the signed index).
- **Secrets and registry logins** live in the user's login Keychain
  (services `dev.koala.guest-secret.v1` and `dev.koala.registry.v1`, W06D),
  never in SQLite.
- Real-manager harnesses copy the state root into their evidence; the
  validators (for example `validate_w09b3.py`) open `state/state.sqlite3` read-only
  (`sqlite3.connect("file:…?mode=ro", uri=True)`).

## Testing

Read [development.md](development.md) first: tests passing is not the same
as verification, and unavailable checks are blockers, never passes.

### Unit tests

```sh
swift test --build-system native --disable-sandbox --disable-automatic-resolution \
  --scratch-path .artifacts/w02c/build
swift test --build-system native --disable-sandbox --disable-automatic-resolution \
  --scratch-path .artifacts/w02c/build --filter KoalaSecretsTests
```

- All suites use Swift Testing (`import Testing`, `@Test`).
- Keychain code is unit-tested with temporary file keychains
  (`TemporaryKeychain`, the stores' `init(keychain:)`), never the login
  keychain.
- Go: `go test ./...` in `NetworkHelper/` (with `gofmt -l .` empty), as
  `check-portable.sh` does.

### Real-VM harnesses

Each task with runtime behavior has `scripts/test-<task>.sh` and an
independent `scripts/validate_<task>.py`. A harness typically:

1. creates `.artifacts/<task>/evidence/<UTC-stamp>-<uuid>/` and a private
   scratch directory under `/tmp`;
2. builds and signs the products it needs (above), builds guest helpers in
   Docker, and runs `prepare-f08.sh`;
3. prepares a manager installation with `prepare-manager`, and for
   real-manager journeys installs a temporary `dev.koala.manager` launchd
   job;
4. runs CLI and `curl` cases, saving each case's stdout, stderr and exit code;
5. cleans up in a `trap` (launchd job, processes, Keychain items);
6. runs the validator over the evidence directory;
7. unless in fast mode, runs the full `swift test` and saves its output.

Most validators take the evidence directory as their only argument, so
you can rerun one alone: `python3 scripts/validate_<task>.py EVIDENCE_DIR`
(the early F01–F04 ones differ; read their argument handling). The evidence path recorded
in a task's Test and Verify sections is the proof; cite it.

Common inputs: `KOALA_F02_ARTIFACTS`, `KOALA_F08_ARTIFACTS`,
`KOALA_GUEST_TOOLS`, and `KOALA_<TASK>_BUILD` (scratch path).

### Rules for real-VM runs

- **Fast mode while iterating, full mode once.** Long harnesses have
  `KOALA_<TASK>_FAST=1` (for example `KOALA_W08C_FAST`, `KOALA_W09B3_FAST`,
  `KOALA_W09B4_FAST`), which skips real-time waits or the trailing full
  `swift test`. Iterate in fast mode; the task's evidence is one full-mode
  run. A fast run records what it skipped (for example W08C's
  `expiry-skipped.txt`).
- **Wait for memory pressure level 1 before creating VMs.** Admission
  refuses new VMs under pressure. Harnesses poll
  `sysctl -n kern.memorystatus_vm_pressure_level` until it is `1`
  (`test-s01c3.sh`, `test-w09b4.sh`).
- **Whole-tree regressions need a quiescent tree.** A full `swift test`,
  release build or another task's harness compiles the whole working tree.
  Do not edit sources while one runs, including during a harness's build
  phase. Otherwise run it on an export of `HEAD` plus exactly the task's
  files (`git checkout-index -a -f --prefix=DIR/`), and record the export's
  hashes (`isolated-tree.txt`), as [W06C2](tasks/W06C2.md) did.
- **Do not edit a harness while it runs.** Bash reads scripts as it goes.
- **Keychain canaries.** Only the real-manager journeys may write to the
  login keychain, and only uniquely named, random canary items (a test
  secret, a registry login for the local test registry). Delete them in the
  cleanup trap and verify the deletion; a leftover item is a failure. All
  other tests use temporary file keychains. See [W06D](tasks/W06D.md) and
  [W09B4](tasks/W09B4.md).
- **Do not leave a manager installed.** Harnesses refuse to start if
  `dev.koala.manager` is present; a crashed run may need
  `launchctl bootout gui/$(id -u)/dev.koala.manager` and removal of the plist.

### Contract check (F10)

```sh
python3 scripts/generate-f10-contracts.py --check   # canonical JSON and an up-to-date manifest
python3 scripts/generate-f10-contracts.py --write   # after an intended contract change
scripts/prepare-f10.sh && scripts/test-f10.sh       # full schema/OpenAPI validation in a pinned venv
```

`--check` covers `openapi.json`, `performance-budgets.json`, the state SQL,
the schemas and fixtures under `docs/contracts/`, and
`generated/contract-manifest.json`. Run it whenever you touch a contract.

## Linux host

Linux work happens on `dev/linux` (see CLAUDE.md); the design and what was
built are in [linux-host.md](linux-host.md), with
[its architecture](diagrams/linux-architecture.svg) and
[confinement](diagrams/linux-confinement.svg) diagrams. Everything below runs
on an x86-64 Linux host with Docker and `/dev/kvm`. The build and test image is
pinned: `swift@sha256:c2f3ac2e…` (6.3.3, noble).

### Build and unit tests

```sh
docker run --rm -v "$PWD":/src -v koala-linux-build:/build -e KOALA_LINUX_BUILD=/build \
  swift@sha256:c2f3ac2eb806ce43f68859c3d52bd3bb1cfc88672fb3a948b76e136d98e39278 \
  bash -c 'cd /src && scripts/check-linux.sh'
```

`check-linux.sh` builds every ported target and runs the unit tests as an
unprivileged user, serially, then lists every skip and its reason. It is
build and unit tests only: no evidence about VMs. The build volume
`koala-linux-build` holds the build, the pinned Go and the package checkouts;
keep it (and the pinned Swift image) when cleaning Docker.

### VM tests: the system harness

`scripts/linux_system_harness.sh` (L07G2) is sourced by the `test-l0*.sh` and
`test-l09*.sh` suites. It starts a privileged container of the build image with
systemd as PID 1 and `/dev/kvm`, a lingering user in the KVM device's group, a
local TLS registry serving the signed Linux runtime and test images, and a
payload of the build with the pinned `cloud-hypervisor` and `virtiofsd`
(`Experiments/L02/.work`). Each suite prints one PASS or FAIL line per check and
a RESULT line, and keeps its evidence under `.artifacts/TASK/TIME/`.

- `LSH_RELEASE`: run against another signed release folder.
- `LSH_BUILD_DIR`: use another debug build in the volume (a worktree's).
- `LSH_EXTRACTOR`, `LSH_NET`, `LSH_BROKER`: other helper binaries.
- `lsh_user SCRIPT` runs as the user in a login's systemd session through
  `systemd-run`, which expands `${…}`: write scripts without braces, and with no
  single quote (the script is one single-quoted argument).

### The Mac's suites on Linux (L08)

- `scripts/l08_run_suite.sh SUITE [PROFILE]` runs a Mac suite in the harness,
  with its recorded translations (`scripts/l08-preludes/`, `l08-shims/`,
  `l08-helpers/`); `scripts/l08_run_host_suite.sh SUITE` runs a host-only suite
  unchanged in the build image. Each translation names its reason; the
  differences that remain are in [L08F](tasks/L08F.md).

### Namespaces and the AppArmor profile

On Ubuntu, unprivileged user namespaces need Koala's AppArmor profile
([`packaging/linux/apparmor/koala`](../packaging/linux/apparmor/koala)). For the
namespace suites (`test-l09f2.sh`) an administrator loads it on the test host:

```sh
sudo apparmor_parser -r -W packaging/linux/apparmor/koala   # remove: -R
```

Since L10B the profile names only `/usr/lib/koala/libexec/koala/koala-confine`.
The harness installs the build's `koala-confine` there in each suite's
container, as the `.deb` does (`LSH_NO_GATEWAY=1` leaves it out), and the
manager starts its helpers through it.

Never install the `apparmor` package in a container that can reach the host's
securityfs: its `postinst` reloads every profile it ships into the host's
kernel. As root in a privileged container, namespaces need no profile, so the
namespace unit tests (`NamespaceConfinementTests`, `NamespaceGatewayTests`
with `koala-confine` installed at the package path) run there too.

### Releasing (both platforms)

Since 0.1.0-preview.15 a release holds both platforms, built from one commit
on `main` ([R02U](tasks/R02U.md)):

1. **The release inputs** on `main`: `packaging/changes/V.md`, with a
   section for each platform's changes since its previous release. Its
   merge commit is the release commit.
2. **The Mac half,** on a Mac:
   - `scripts/package-release.sh --version V --runtime-reference … --trust
     packaging/trust/koala-release-1.json --release-repo
     kunalkushwaha/homebrew-koala --tap kunalkushwaha/koala --output DIR`;
   - then the checks: the packaging gate, the fresh-Mac simulation
     (`test-r02k.sh`), the upgrade from the published previous release
     (`test-r02j.sh`), `clean-account-check.sh` and the installed-release
     checks (R02O, R02P, R02R, R02T).

   Those checks end with `system uninstall --root … --purge`, which also
   deletes the shared `~/.koala/run` of every installation for the user
   (R02U's F1). Keep a copy of that folder's contents, with no VM running,
   and put it back afterwards.
3. **The Linux half,** on the Linux host, from the same commit: steps 2 and
   3 of "Releasing for Linux" below, and `test-l09l.sh` for an upgrade from
   the published previous `.deb`.
4. **One draft** on `homebrew-koala`, with the six files. Then
   `scripts/release-notes-common.sh` renders the notes for both platforms
   from the two halves' files; it refuses a `.sha256` that disagrees with
   its file. Set the notes on the draft.
5. **Publish** on the maintainer's go-ahead: a prerelease, not latest. Then
   update the formula, the guide (`scripts/export-user-guide.py`), the
   examples and the site's badge in `homebrew-koala`.

### Releasing for Linux

1. **The runtime** (when it changes): bundle a runtime build with
   `koala-runtime bundle … --key-id koala-release-2`, verify it, run the VM
   suites against it (`LSH_RELEASE`), then `koala-runtime publish` it to
   `ghcr.io/kunalkushwaha/koala-runtime` (a token with `write:packages` on
   stdin) and pull it back by digest ([L05D2](tasks/L05D2.md)).
   **A runtime and the Koala it needs ship together:** pin a runtime only in
   a package whose code boots it. `0.1.0-linux-amd64.4` needs C23
   (`systemd.getty_auto=0`; without it a full VM's boot times out), so a
   package that pins it must contain C23 ([C23](tasks/C23.md)).
   `0.1.0-linux-amd64.5` needs R05B's Koala as well (`koala-init`, the full
   kernel through PVH): `main` at `bf225db` or later
   ([R05B4B](tasks/R05B4B.md)). Record each such pairing in the release's
   `packaging/changes/V.md`.
2. **The archive and the `.deb`:** in the build image,
   `scripts/package-release-linux.sh --version V --runtime-reference
   ghcr.io/…@sha256:… --vm-tools Experiments/L02/.work --output DIR`. It
   checks the pins, the libraries every binary needs, and that no crash-test
   switch is built in, and writes the archive, the `.deb`, their `.sha256` and
   the notes ([L09C](tasks/L09C.md), [L09E](tasks/L09E.md)).
3. **Before publishing:** `scripts/test-l09e.sh` installs, upgrades and removes
   the `.deb` on a clean `ubuntu:24.04` system with systemd and KVM, and
   `scripts/test-l09h.sh DIR V` installs the release's own `.deb` there with no
   local registry: the runtime from ghcr.io, the guide's first example from
   Docker Hub, then uninstall and `apt-get purge`, leaving nothing
   ([L09H](tasks/L09H.md)).
4. **Publishing:** create the GitHub release as a draft on
   `kunalkushwaha/homebrew-koala`, marked pre-release and not latest, and check
   the asset names. GitHub turns `~` into `.`, so the `.deb` is named with the
   release version (`koala_0.1.0-preview.12_amd64.deb`), while the Debian
   version inside stays `0.1.0~preview.12`. Publish, download the assets and
   run `sha256sum -c`. Then the user guide goes to the docs site:
   `scripts/export-user-guide.py` into homebrew-koala, through a pull request
   whose merge deploys the site. Packaging is reproducible: the same commit
   gives the same sha256.

### Worktrees

A `git worktree` keeps a long test run's tree unchanged while you work on
another branch. Two things differ in one: the build image needs the main
repository's `.git` mounted at its host path (the worktree's `.git` file
points there), and `Experiments/L02/.work`, `.artifacts/release-linux` and
`.artifacts/runtime-linux` must be linked from the main checkout (they are not
in Git). Run a long chain of suites from a detached worktree at a fixed
commit, not from the tree you are editing: a suite reads its scripts as it
goes, so an edit in the middle changes the run.

## The task loop and committing

- Every change follows **design → implement → test → verify → review**
  ([AGENTS.md](../AGENTS.md), [development.md](development.md)).
- Before coding, create or update `docs/tasks/<ID>.md` with the sections in
  development.md. [W06D](tasks/W06D.md) is a compact example: short bullets,
  acceptance criteria mapped to evidence, and a review labelled
  "Self-review (no separate reviewer assigned)" when nobody else reviewed.
- Oversized tasks are split into children (for example W09B into
  W09B1–W09B5). Gaps found along the way get their own task (for example
  W06D, found in W09B4). Update [tasks/README.md](tasks/README.md) when a
  task's status changes.
- Documentation-only tasks get proportionate validation (links, examples,
  consistency) and are never runtime evidence.
- **Commit** only after Review passes and the task and backlog records are
  current, one completed task per commit, with the repository-local author
  email. Messages follow the log: `feat: … (TASK)`, `fix: … (TASK)`,
  `docs: … (TASK)`.
- **Commit with explicit paths** when other work is staged or in progress:
  check `git diff --cached --stat`, then `git commit -m "…" -- <paths>`.
  Never rewrite history without the maintainer's agreement.

## How-tos

### Add an API route

1. **Design.** Specify the route in [api.md](api.md) and
   [contracts/openapi.json](contracts/openapi.json) (and a schema under
   `contracts/schemas/` if needed): method, path, body limits, errors and
   whether it is an operation. Run `generate-f10-contracts.py --write`, then
   `--check`.
2. **Implement** in the owning module as a `make(...) -> [APIRoute]`
   factory, like `NamedSecretRoutes` (`Sources/KoalaSecrets`):
   - `APIRoute(method:pathPattern:bodyPolicy:)` with `{name}` path
     parameters;
   - reject unexpected query parameters;
   - map errors to the documented codes and statuses;
   - echo `X-Request-ID`.
3. **Wire it** into the route list in `Manager.run()`
   (`Sources/KoalaManagerDaemon/KoalaManagerDaemon.swift`).
4. **CLI:** add parsing in `KoalaClient/CLISupport.swift` and a case in
   `KoalaCLI/KoalaCommand.swift`.
5. **Test** the handler and error mapping in the module's test target. Add a
   real-manager case to a harness if the behavior depends on the manager,
   launchd or a VM.

### Add a guest operation

Guest-side behavior today is a guest process started by the worker through
the Containerization agent, using a Koala C helper. Follow the existing
helpers:

1. **Design.** Update [guest-protocol.md](guest-protocol.md), the
   `guest-control` schema and the lean/full transcripts under
   `contracts/fixtures/guest/` if the logical contract changes. Decide the
   behavior on both profiles.
2. **Guest code.** Add a subcommand to a helper in `Experiments/F08/Guest/`
   or a new helper. A new helper also needs:
   - a build line in the Dockerfile's `subreaper-builder` stage;
   - a `COPY` into the full root;
   - shipping in the lean control filesystem (harnesses pass agents with
     `KOALA_FIXTURE_LEAN_SBIN`).
3. **Worker code.** Invoke it from `ProductionVZWorker`, resolving the path
   per profile as `transferAgentCommand` does. Pass arguments as an argv
   array, never a shell string; keep secrets out of argv.
4. **Manager and API**, if it is user-visible: see the previous how-to.
5. **Test** on real lean and full VMs. Rebuilding the full root re-runs
   `prepare-f08.sh`, which detects changed inputs by digest.

### Publish the templates (at release)

`koala template update` (W15) reads `templates/` from the Homebrew tap's
`main` branch. A release that changes a template, or adds one, publishes the
tree with the release key:

```sh
scripts/templates-index.py OUT --serial N   # N above the tap's current serial
.build/release/koala-runtime sign --key-id koala-release-1 \
  --input OUT/templates/index.json --output OUT/templates/index.json.sig
```

- The tree holds `examples/NAME/template.json` as `templates/vm/NAME.json`,
  and `Configuration/broker-templates/NAME.json` as
  `templates/policy/NAME.json`, byte for byte.
- Raise a template's `version` whenever it changes. A koala uses a
  downloaded template only if its version is higher than its built-in one.
- Raise the serial with every publication. A koala refuses an index older
  than the one it has.
- Replace the tap's `templates/` with `OUT/templates/`, and commit it with
  the release. The tap must never link the private repository.
- Then check it from the release archive:
  `koala template update --source file:///path/to/the/tap/`.

### Add a harness

1. Copy the closest recent harness (`test-w09b3.sh` or `test-w09b4.sh` for
   real-manager journeys). Keep:
   - `set -euo pipefail` and `umask 077`;
   - the unique evidence directory and the cleanup `trap`;
   - the refusal when a manager is already installed.
2. Build into the shared scratch path with a `KOALA_<TASK>_BUILD` override,
   and sign as above.
3. Save every case's output, error and exit code under the evidence
   directory. Keep secret values out of evidence and out of `ps` arguments.
4. Add a `KOALA_<TASK>_FAST` mode if the harness waits in real time or is
   long.
5. Wait for memory pressure level 1 before creating VMs.
6. Write `scripts/validate_<task>.py`. It reads only the evidence directory,
   checks each acceptance criterion independently of the harness's own
   logic, counts its checks, and fails with a specific message.
7. In full mode, end with the full `swift test` (on a quiescent tree) and
   any relevant regressions. Record the commands and the evidence path in
   the task's Test and Verify sections.
