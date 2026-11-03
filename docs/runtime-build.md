# How the guest runtime is built, on the Mac and on Linux

This page explains how Koala's guest runtime is built on each platform today,
how the two builds differ, and what was decided on 2026-11-02 about bringing
them together and moving them to their own repository. The task records hold
the detail and the evidence: [R01A](tasks/R01A.md) (the Mac build),
[L05C](tasks/L05C.md) (the Linux build), [R05A](tasks/R05A.md) (the move to
`koala-runtime`).

## What a runtime is

A runtime is every file Koala needs to boot a VM. One build writes all of
them into a single directory, with the same layout on both platforms:

| Folder | Files | Used for |
| --- | --- | --- |
| `lean/` | `vmlinux.container`, `init.ext4`, `base.ext4` (256 MiB), `writable.ext4` (128 MiB), `manifest.json` | The lean profile: Alpine, with containerization's `vminitd` as PID 1 |
| `full/` | `vmlinux-arm64` or `vmlinux-x86_64`, `root-8192.ext4`, `package-lock.txt` | The full profile: Ubuntu 24.04 with systemd and Docker |
| `guest-tools/` | `busybox`, `koala-exec-status`, `koala-transfer`, `koala-host-exec`, `koala-subreaper` | Koala's own helpers inside the guest |
| `content/` | the root's file list, package lists, licence inventories | Review and licences (R01B) |
| top level | `provenance.json`, `validator.txt` | Every input by digest, and the R01A validator's result |

`koala-runtime` then bundles, signs and publishes the directory to ghcr.io.
Signing with the release key is done by the maintainer, by hand.

## How each platform builds it

Each platform has one entry script:
- **Mac:** `scripts/build-runtime.sh`, on macOS on Apple silicon, for arm64
  and Apple's Virtualization framework.
- **Linux:** `scripts/build-runtime-linux.sh`, on x86_64 Linux, for amd64
  and Cloud Hypervisor on KVM.

Both need Docker and the network. Every input is pinned by digest or commit.

### What both builds share

- **The full root's recipe:** `Experiments/F08/Guest`, meaning its
  Dockerfile, units, package lists and helper sources. Each platform has
  its own package lock (arm64 and amd64), and every `.deb` is fetched and
  checked by SHA-256.
- **The guest helpers:** both are built from the same C sources, in the same
  Dockerfile stage (`subreaper-builder`).
- **The lean root:** the same pinned Alpine index
  (`ghcr.io/linuxcontainers/alpine@sha256:28a33e03…`), resolved to each
  platform's image.
- **The ext4 code:** both pack their disks with containerization's ext4
  writer.
- **The final steps:** a content list, provenance, licences and the
  validator.

### Where they differ

| Part | Mac | Linux |
| --- | --- | --- |
| Lean kernel | **Built from source since R05B1 (MAC08):** `build-lean-kernel.sh arm64`, Linux 6.18.60, Kata's fragments plus `kernel-lean-arm64.fragment`, the `Image`, pinned (`d3e12c72…`). Before: Kata 3.17.0's prebuilt binary, which test harnesses still use through `prepare-f02.sh` | **Built from source since R05B1:** `build-lean-kernel.sh x86_64`, the same recipe, an ELF for PVH, pinned |
| Lean init (`vminitd`, `vmexec`) | **Pulled:** Apple's published `vminit` image, by digest (`F02ArtifactPreparer.defaultVminit`) | **Built from source:** containerization 0.47.0 at a checked commit (`build-initfs.sh`). Apple publishes the image for arm64 only |
| Full kernel | Built in Docker: Linux 6.18.60 (R05B3, MAC11) with containerization's `config-arm64`, unchanged; 58 required mitigation, hardening and Docker options checked; pinned (`prepare-f08-kernel.sh`, `d6e8ac11…`) | Built: Linux 6.18.60 (R05B3) with containerization's `config-x86_64` plus Koala's `kernel-x86_64.fragment`, an ELF for PVH; checked against a pinned output digest (`build-kernel.sh`) |
| Full root disk | `docker build`, `docker export`, then F08's Swift packer writes `root-8192.ext4` (`prepare-f08.sh`) | The same steps for amd64, packed by RootPack (the same ext4 code) in a pinned Swift container (`build-full-root.sh`) |
| Recipe folders | `Experiments/F02` (lean), `Experiments/F08` (full) | `Experiments/L02` (kernel, init, root) |

Three differences can't be removed:
- the CPU architecture;
- each CPU's base kernel config;
- the hypervisor that boots the result.

Everything else in the table is a choice.

### Where things stood on 2026-11-02

- **Linux:** runtime `0.1.0-linux-amd64.4` was rebuilt with C23's packer, so
  it has no `/.dockerenv` (#294).
- **Mac:** the runtime is the 2026-10-06 build, which still has `/.dockerenv`.
  Koala removes it at boot and syncs the disk on stop, so Mac VMs are safe,
  but the two runtimes no longer come from the same recipe.
- **The fix:** a Mac rebuild from `main` with C23's packer. That build is also
  the Mac baseline for R05A (below).

## Building from source, or downloading

The Mac downloads two parts that Linux builds. On 2026-11-02 the two
approaches were compared:

| | Building from source (Linux) | Downloading prebuilt files (Mac) |
| --- | --- | --- |
| Control of the content | Every byte comes from pinned source and a recipe in git; kernel options and fixes can be added (Linux already needed a fragment) | The file is whatever Kata or Apple built; changing an option means building it anyway |
| GPL (R05) | The exact kernel source is known, so it can be published with the binary | The source behind Kata's build has to be located and published as well |
| Repeatable | Rebuilt and checked against a pinned output digest | Can only be checked against its digest, not rebuilt |
| Outside dependencies | The source archives | Kata's and Apple's release downloads too |
| Kernels to maintain | One | Two (Kata's for lean, ours for full) |
| Build time | Longer (a kernel compile) | Shorter |
| Tuning | Has to show it boots the lean profile as fast | Kata's kernel is already tuned for small, fast VMs |
| Testing upstream | Ours | Apple's `vminit` is the one Apple tests with Virtualization.framework |

**Conclusion:** building from source is better for a released product. The
only real trade-off is the lean kernel's boot time and memory, and that has
to be measured, not assumed.

| Part | Choice | Why |
| --- | --- | --- |
| `vminitd` | Build from source on both | Same code at a pinned commit; Linux has no other option |
| Root packer | RootPack on both | Same ext4 code; one path to maintain |
| Kernel recipe | One recipe, a fragment for each CPU | The differences are written down, not spread over two scripts |
| Lean kernel | Build from source, **once measured** | A small kernel of our own, built the way Kata builds its kernel (see Learning from Kata); switch only if the lean profile keeps its boot-time and memory budgets (F11), otherwise keep Kata's on the Mac and record why |

## Bringing the Mac closer to Linux (proposed: R05B)

Linux can't adopt the Mac's approach, because no amd64 `vminit` image is
published. So the Mac moves towards Linux, one part at a time, each part
measured:

1. **`vminitd` from source on the Mac:** `build-initfs.sh` for arm64. First
   check which commit Apple's published image was built from.
2. **One root packer:** the Mac uses RootPack. Its root's file list must
   match the previous build's.
3. **One kernel recipe:** `build-kernel.sh ARCH`, with containerization's
   config for that CPU plus a Koala fragment for it. The full profile must
   pass its boot checks (C21).
4. **One entry script** with an `ARCH` option.
5. **The lean kernel last:** a small lean kernel of our own, built the way
   Kata builds its kernel (see Learning from Kata, item 1), replaces Kata's
   on the Mac, and serves Linux's lean profile too. It is adopted only
   after its boot time and memory have been measured against Kata's and
   found within F11's budgets.

**When:** after R05A step 3, in the `koala-runtime` repository.

- Step 3 must first show that the moved recipe builds exactly what Koala
  builds today.
- If the recipe changed during the move, a digest mismatch could come from
  either the move or the change.
- So the order is: move, prove the builds match, then converge.

## Learning from Kata

Kata Containers boots small VMs fast, and the Mac's lean profile already
boots Kata's kernel. On 2026-11-02 Kata 3.17.0's sources were read to find
how it does that. In this section:
- **(verified)** means checked in Kata's sources or in our own files;
- **(inferred)** means our reading, not yet measured.

Sources are listed at the end.

### What Kata does

- **The kernel config is built up from nothing** (verified).
  - `build-kernel.sh` merges small fragments onto `allnoconfig`
    (`merge_config.sh -n`), so every enabled option is in a fragment that
    says why.
  - There are no modules, and debugging and tracing are off.
  - The result is half the size of ours:

    | Kernel | Size | Options `=y` |
    | --- | --- | --- |
    | Kata 3.17.0 arm64 (Linux 6.12) | 14,750,208 bytes | 1,095 |
    | Ours, full profile (6.18.5, containerization's `config-arm64`) | 29,153,792 bytes | 1,687 |

  - Kata has these off, and ours has them on: `DEBUG_KERNEL`, `DEBUG_FS`,
    `NUMA`, `DRM`, `HID`, keyboards, `KVM`, `ZSWAP`, `KSM`, transparent huge
    pages, `WIREGUARD`, `SQUASHFS`.
- **Boot command line** (verified). It adds options that skip work at boot:
  - all hypervisors: `panic=1`, and `quiet` unless debugging;
  - Cloud Hypervisor also: `no_timer_check`, `noreplace-smp`;
  - QEMU on x86 also: `rcupdate.rcu_expedited=1`, `cryptomgr.notests`,
    `tsc=reliable`, `i8042.*`, `pci=lastbus=0`;
  - Firecracker: `random.trust_cpu=on`, `pci=off`, `acpi=off`.

  containerization's default line, which we use, is only `console=hvc0
  tsc=reliable` plus a panic option.
- **The init:** on the small guest, the agent is PID 1 and mounts only what
  it needs (verified). It is a static Rust binary built with link-time
  optimisation. Our lean profile already works this way, with
  `vminitd`.
- **systemd guests are trimmed** (verified).
  - These services are deleted: journald, udev, random-seed, timesyncd,
    tmpfiles-setup, update-utmp, coredump.
  - So are the fstab, getty and gpt-auto generators.
  - Its target starts only the agent, `/tmp`, chrony and D-Bus.
- **A read-only base, shared between VMs** (verified).
  - On Cloud Hypervisor the base image is attached as virtio-pmem, with
    writes discarded, and mounted `ro` with DAX.
  - The guest then keeps no page cache for it, and VMs share the host's
    pages.
- **Memory** (verified).
  - With `reclaim_guest_freed_memory`, Cloud Hypervisor's balloon reports
    pages the guest has freed back to the host.
  - Memory and vCPU hotplug, a pool of booted VMs (VM cache) and VM
    templates (QEMU only) are options, all off by default.
- **Kata's own regression limits** (verified; CI thresholds on one worker,
  not published benchmarks):
  - 0.39 s from launch to the workload on Cloud Hypervisor;
  - about 124 MiB of host memory per idle container (the VMM, virtiofsd and
    the shim), with 2 GiB configured.

### What Apple's Virtualization framework doesn't have

Checked in Apple's documentation (verified):
- no pmem or DAX device;
- no memory hotplug;
- the balloon device's documentation doesn't mention free-page reporting.

Two things are not checked: whether VZ boots an arm64 kernel without ACPI
or EFI, and whether its virtio-fs has a DAX window. So the shared read-only
base and free-page reporting apply to Cloud Hypervisor only.

### What Koala could take, by gain against effort

| # | Change | Applies to | Gain | Effort |
| --- | --- | --- | --- | --- |
| 1 | **A lean kernel of our own, built the Kata way:** `allnoconfig` plus our fragments, starting from Kata's arm64 and common fragments, moved to 6.18.5 and checked against what `vminitd` needs | Both | High: about half the size, fewer drivers starting at boot (inferred) | Medium |
| 2 | **Boot options:** `quiet`, `random.trust_cpu=on`, `cryptomgr.notests`, `rcupdate.rcu_expedited=1`; `cgroup_no_v1=all` on the full profile. First check that no readiness check reads the kernel console | Both | Small to medium (inferred) | Trivial |
| 3 | **Free-page reporting on Cloud Hypervisor's balloon:** our `BalloonConfig(size: 0, deflateOnOom: false)` leaves it off, and the Swift client already supports it | Linux | Medium for memory | Trivial |
| 4 | **Trim the full profile's systemd** as Kata does, one unit at a time, measured with `systemd-analyze` (C23 already removed the getty) | Both | Medium for full boot time | Low to medium |
| 5 | **A pool of booted VMs,** handed out on `koala run` | Both | High for start latency | Medium |
| 6 | **The lean base as read-only virtio-pmem with DAX** on Cloud Hypervisor; needs a pmem type in the Swift client and a 2 MiB-aligned image | Linux | High for density | Medium to high |
| 7 | **Start from a saved VM state** (VZ `saveMachineStateTo`, macOS 14+). Whether vsock and virtio-fs survive a restore is not verified, and shared state between VMs has side-channel risks that Kata itself warns about | Mac | High | High |

**Item 1 settles the lean-kernel question above.** We don't have to choose
between Kata's prebuilt kernel and our larger full kernel: we build a small
kernel ourselves, from source, with Kata's tuning. The full profile keeps
its larger kernel. Every item is measured before it is adopted: boot time
to the first command, and the host's memory per idle VM, against F11's
budgets.

### Measured on Linux (L18, 2026-11-02)

[L18](tasks/L18.md) measured items 1–4 on KVM ([#308](https://github.com/kunalkushwaha/koala/issues/308)), on top of
[C25](tasks/C25.md) and [C26](tasks/C26.md), which had taken a lean start from 3.8 to 1.1 s and
a full one from 7.8 to 1.7 s. The full numbers and every step are in the
task record; in short:

| # | Result | For R05B |
| --- | --- | --- |
| 1 | **Our own kernel (6.18.5, Kata's recipe) equals Kata's binary on start time** (lean 893 vs 894 ms, against 1,098 ms today) and boots faster (81 vs 86 ms). Its guest uses more host memory (178 vs 100 MiB; today's kernel 216) only because **6.18's boot disks read ahead 8 MB** (6.12: 128 KB): page cache, not the kernel | **Adopt:** our own kernel at the latest LTS, booted uncompressed (PVH), plus `read_ahead_kb` = 128 set by our guest init at boot |
| 2 | Lean: no gain. Full: ~100–200 ms, but nothing on top of item 4; `quiet` hides the kernel's boot lines | **Drop** |
| 3 | No effect: the guest's memory is shared (virtio-fs), and Cloud Hypervisor doesn't release reported pages of shared memory | **Drop** |
| 4 | Masking 12 units saves ~200 ms of a full start (1,706 → 1,507 ms); Docker and Koala's checks pass. The floor is then Docker's own start (~650 ms) | **Adopt:** remove those units from the full image |

What building our own kernel needed, beyond Kata's fragments:
- **PCI and CPU hotplug kept,** only memory hotplug left out: Cloud
  Hypervisor adds devices to a running guest. Without them the guest booted
  but never became ready.
- **`CONFIG_PVH`,** for Cloud Hypervisor to boot the uncompressed ELF (our
  current kernel lacks it and is a gzip bzImage: ~100 ms to decompress).
- Kata's fragments are written for 6.12: on 6.18 about 43 requested options
  no longer exist or changed (mostly legacy iptables); the build lists
  them for review.
- Boot a new kernel bare first (no disk): "cannot mount root" proves the
  kernel itself starts before Koala is involved.

### Sources

- Kata Containers 3.17.0:
  <https://github.com/kata-containers/kata-containers/tree/3.17.0>. Files read:
  - `tools/packaging/kernel/` (`build-kernel.sh`, `configs/fragments/`);
  - `src/runtime/virtcontainers/` (`clh.go`, `hypervisor.go`, `qemu*.go`,
    `fc.go`);
  - `src/runtime/config/configuration-{clh,qemu}.toml.in`;
  - `tools/osbuilder/` (`rootfs-builder/rootfs.sh`,
    `image-builder/image_builder.sh`);
  - `src/agent/` (`Cargo.toml`, `src/main.rs`, `src/mount.rs`);
  - `docs/design/architecture/README.md` (DAX);
  - `docs/how-to/` (VM templating, VM cache, memory agent);
  - `tests/metrics/cmd/checkmetrics/ci_worker/`.
- Kata 3.17.0's arm64 release: the kernel and its embedded config, measured
  from the copy in `.artifacts/f02/downloads/`.
- Linux `scripts/kconfig/merge_config.sh` (`-n` is `allnoconfig`).
- Arjan van de Ven, "An introduction to Clear Containers", LWN, 2015:
  <https://lwn.net/Articles/644675/>.
- Apple: `VZVirtualMachineConfiguration`,
  `VZVirtioTraditionalMemoryBalloonDeviceConfiguration`,
  `VZVirtualMachine.saveMachineStateTo(url:completionHandler:)`.
- Ours:
  - `Sources/KoalaWorker/CHWorkerMachine.swift` (the balloon);
  - containerization's `Kernel.swift` (the default command line);
  - the full arm64 kernel of the 2026-10-22 runtime build.

## Moving the build to `koala-runtime` (R05A)

Decided on 2026-11-02 (#292). The detail is in [R05A](tasks/R05A.md).

**Koala stays independent.**
- Koala builds and tests without the runtime repository.
- The runtime repository depends on a pinned Koala commit, for the guest
  helpers and the adapter pin.
- Koala never depends on the runtime repository.

**The steps, one pull request each:**

| Step | Where | What |
| --- | --- | --- |
| 0 | Koala | 0.1.0-rc.1 (planned as preview.17) as it is; the Mac runtime rebuilt from `main`, which becomes the Mac baseline |
| 1 | Koala | the guest helpers move to their own folder, with their own builder; F03–F07 and F09 are retired |
| 2 | Koala | a shim pulls a published runtime by digest and lays it out where `prepare-f02.sh` and `prepare-f08.sh` put it, so about 100 harnesses stay unchanged |
| 3 | koala-runtime | the first commit, after a secret scan and a review of every file, with `LICENSE` and `NOTICE`; Linux must match build-5's digests and the Mac step 0's |
| 4 | Koala | the published runtime becomes the suites' default |
| 5 | Koala | the moved files are deleted; docs are updated |
| 6 | koala-runtime | R05's GPL sources, then R06's checklist before going public |

Koala can build the runtime itself until step 5, so at no point is there no
working build.

**A helper change after the split** follows the same two-step flow as the
containerization fork today:

1. A Koala pull request, tested on a real VM with a runtime built from the
   local Koala tree (`KOALA_SRC`). Such a runtime is never publishable.
2. A runtime release that pins the merged Koala commit.
3. A Koala pull request that pins the new runtime's digest.

## Decisions so far

| Date | Decision | Source |
| --- | --- | --- |
| 2026-11-02 | Two runtimes, one for each CPU and hypervisor, are expected. They should come from one recipe at one commit, with no drift between them. | The user, in the Mac session |
| 2026-11-02 | Rebuild the Mac runtime with C23's packer the same night; it is also R05A's step 0 | The user: "do it today night" |
| 2026-11-02 | The runtime build moves to `koala-runtime` in the stepwise order above | The user: "great suggestion.. I want to go with it"; #292, PR #305 |
| — | **Proposed, not decided:** build from source is the direction, and the Mac converges on Linux's recipe after R05A step 3, with the lean kernel last and measured (R05B) | This page |
