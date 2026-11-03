# MAC11: R05B3 on the Mac — the full kernel on Linux 6.18.60

Status: Complete (2026-11-03)
Phase: R05B (#322), the Mac's counterpart of [R05B3](R05B3.md)'s full kernel
Design gate: Passed — 2026-11-03 (self-review; the user: "yes please do it"; 6.18.60 only, [r05b-kernel-version])
Dependencies: [R05B3](R05B3.md) (merged, #326), [MAC08](MAC08.md), [MAC09](MAC09.md), [MAC10](MAC10.md)
Requirements: R04, R31; R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Why

R05B3 moved Linux's full kernel to 6.18.60, the lean kernel's release. The
Mac's full kernel (`scripts/prepare-f08-kernel.sh`) is still Linux 6.18.5
with containerization's `config-arm64`, and nothing checks its options: a
new release could drop a mitigation silently, as Kata's 6.12 names did on
x86_64. R05B3's other half (the 12 masked units, the fixed `/etc/shadow`
day) comes with the shared Dockerfile and already runs on the Mac (MAC09,
MAC10: systemd `running`, Docker runs a container).

## Design

- **Source:** Linux 6.18.60 (`3c2f44ef…`, the lean kernel's), fetched again
  when the cached source is another release's (as Linux's `build-kernel.sh`).
  containerization's `config-arm64`, `build.sh`, `image/Dockerfile` and
  `sources.list` stay unchanged and digest-checked; the build is the raw
  arm64 `Image` as before. `LOCALVERSION` and the fixed build time stay.
- **The built config is kept and checked** (`config.built`, copied out of
  the builder after `build.sh`): the build fails unless every one of
  **58 options** is `=y` or `=m`:
  - the 6.18.5 full kernel's 29 CPU mitigations and hardening options
    (#322's list, `DEBUG_LIST` and `RANDOMIZE_MODULE_REGION_FULL` included,
    as that kernel has them);
  - what Docker and Koala need, as Linux's `build-kernel.sh` checks:
    cgroups and namespaces, seccomp, veth, bridge and its netfilter,
    conntrack, NAT, nftables, iptables, overlayfs, ext4, virtio block, net,
    vsock, balloon, virtio-fs, devtmpfs mounted.
- **Pinned:** `OUTPUT_SHA` is set from the first build; a second build from
  a clean work directory must give the same digest. The runtime build checks
  it as before (provenance `full-kernel-output`, the R01A validator).
- **Licences:** the Mac's full kernel's source line names 6.18.60.

## Acceptance criteria

- [x] AC1: the 6.18.60 full kernel builds with every required option on.
- [x] AC2: two builds give one digest; pinned.
- [x] AC3: the Mac's runtime build passes R01A with it.
- [x] AC4: on VZ, full VMs with it: starts, systemd `running`, Docker runs a
  container, measured against the 6.18.5 kernel on the same harness.

## Planned validation

The kernel twice; `build-runtime.sh`; `test-r05b1-mac.sh` (its full part,
ten starts) once with each full kernel. Results on #322.

## Implement

- `scripts/prepare-f08-kernel.sh`: 6.18.60's URL and digest; the source is
  fetched again when it's another release's; the builder's `.config` is
  copied out as `config.built`; 58 `REQUIRED_OPTIONS`; `OUTPUT_SHA`
  `d6e8ac11…`; `config.built` kept beside the kernel.
- `Experiments/F08/Sources/KoalaF08Core/Models.swift`:
  `F08Compatibility.kernelSourceSHA256` and `kernelSHA256` (F08's prepare
  refuses any other kernel: found by the first runtime build,
  `IMAGE_INCOMPATIBLE: full-profile kernel identity is incompatible`).
- `Experiments/F08/Sources/KoalaF08Core/Runner.swift`, `scripts/validate_f08.py`:
  the kernel release prefix `6.18.60-koala-f08-`.
- `scripts/runtime_licenses.py`: the Mac's full kernel's source line.
- `scripts/test-r05b1-mac.sh`, `validate_r05b1_mac.py`: the number of full
  starts (`KOALA_R05B1MAC_FULL_STARTS`), p95 for the full starts.
- `docs/runtime-build.md`, `docs/developer-guide.md`: the full kernel rows.

## Test

macOS 26.4.1, Apple silicon, on AC power, Docker Desktop 29.9.2, 2026-11-03,
worktree `koala-mac11` at `main` `bb4cb56` plus this change.

- **AC1/AC2, the kernel:**
  - first build: `F08 kernel: all 58 required options on (# Linux/arm64
    6.18.60 Kernel Configuration)`, digest `d6e8ac1101238970377ef57992b425393c6739706f1a57dbf5c6e192f55e9822`
    (29,350,400 bytes; 6.18.5's was 29,153,792), pinned;
  - second build from a clean work directory: the same kernel and the same
    config, byte for byte.
  - Against 6.18.5's config: 1,694 options on (1,685); **none that was on
    is off**; 9 new: `ARM64_ERRATUM_3821522`, `ARM64_ERRATUM_4118414`,
    `ARM64_WORKAROUND_BROKEN_AMU_CONSTCNT`, `CC_CAN_LINK`,
    `CRYPTO_CAMELLIA`, `CRYPTO_HASH_INFO`, `CRYPTO_KRB5`, `CRYPTO_KRB5ENC`,
    `HAVE_ARCH_GET_SECUREBOOT`.
  - F08's own tests (`Experiments/F08`, `swift test`): 7 passed with the new
    pins.
- **AC3:** `build-runtime.sh` with it: **R01A validation passed: 18 checks**
  (`20261103T032723Z-8755fe78`); `full/vmlinux-arm64` `d6e8ac11…`.
- **AC4, on VZ** (`test-r05b1-mac.sh`, the same lean files, full root and
  harness, protocol 1.1, ten full starts; only the full kernel differs):

  | Full | 6.18.5 (`e94c7bee…`) | 6.18.60 (`d6e8ac11…`) |
  | --- | --- | --- |
  | harness | 20/20 | 20/20 |
  | start p50 / p95 (n = 10) | 896 / 918 ms | 913 / 1,035 ms |
  | `/proc/cmdline` | `init=/sbin/koala-init … -- /sbin/init` | the same |
  | `read_ahead_kb` | 128 | 128 |
  | guest used (`free -m`) | 181 MiB | 179 MiB |
  | systemd, Docker | `running`, a container runs | the same |

  The medians are 17 ms apart, under `--wait`'s 100 ms poll; the p95's
  difference is one start of ten above 1 s.
- **After merging `main` (MAC10's normalization, #329):** a runtime build of
  the merged branch passes R01A 18/18 (`20261103T041512Z-4f7a1d2d`). Every
  file but the full kernel is byte-identical to MAC10's build B: the full
  root `755ee6f0…`, the lean `init`/`base`/`writable`, kernel and manifest.
  So the two changes compose, and the full kernel is the only difference.
- **Finding F1, the build depends on the caller's umask:** an earlier build
  of the merged branch ran in a shell where I had set `umask 077` (for the
  temporary git credentials file). Its full root (`c79dc555…`) differed from
  MAC10's in file modes only: the files the Dockerfile copies from the
  build context (`/etc/docker/daemon.json`, `/etc/containerd/config.toml`,
  `/etc/koala/resolv.conf`, Koala's systemd units, …) were `0600`, not
  `0644`. The build copies the context with the caller's umask, and
  Docker's `COPY` keeps those modes. A root like that would hide those
  files from non-root guest processes. Rebuilt with umask 022: identical to
  MAC10's (above). The fix belongs in both builds (set their own umask), in
  MAC12 with the shared `debugfs` check (#322).
- **Runs that didn't count:**
  - the first runtime build stopped at F08's kernel identity pin (fixed
    above);
  - the first VZ comparison was refused at admission (19 GiB free). I
    removed regenerable build intermediates in my older `koala-r02v`
    worktree to reach 24 GiB, and reran.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed: 58/58 required options on |
| AC2 | Passed: two builds, one digest `d6e8ac11…`, configs identical; pinned in the script and in F08 |
| AC3 | Passed: R01A 18/18 |
| AC4 | Passed: 20/20 with each kernel; start within the poll's resolution; Docker and systemd |

## Review (self-review)

- **What the guest booted:** each run's full kernel is the file in its
  F08 directory, by digest. The harness didn't read the full guest's
  `uname -r`, so the release name in the guest isn't in the evidence.
- **The option check is the new safeguard:** containerization's config is
  a full config, and `olddefconfig` on a new release can turn options off
  silently; the build now fails if any of the 58 goes.
- **Not changed:** `validate_r01b.py` and `validate_r02t.py` still name
  6.18.5. They check published releases and move with R05B4's release, as
  R05B3 noted for Linux. The `l18-*` experiment scripts keep 6.18.5.
- **Every worktree's cached 6.18.5 kernel is rebuilt once** on its next
  `prepare-f08.sh` (the source and output pins changed), about 10 minutes
  in Docker.
- **The full root here isn't normalized:** this branch is from `main`
  before MAC10 (#329); with it, the root is normalized as MAC10 showed.

## Completion

Complete. The Mac's full kernel is Linux 6.18.60 with containerization's
config, reproducible and pinned (`d6e8ac11…`). It keeps every mitigation and
hardening option of 6.18.5, and gains two new arm64 errata workarounds. It
boots full VMs on VZ through `koala-init` with Docker and systemd, at the
same start time.
