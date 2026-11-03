# MAC08: R05B1 on the Mac — our own arm64 lean kernel (6.18.60, Kata's way)

Status: Complete (2026-11-03)
Phase: R05B (#322), the Mac's counterpart of [R05B1](R05B.md)
Design gate: Passed — 2026-11-03 (self-review; the user's direction: our own kernel from source, built by our Kata-inspired script, 6.18.60 only, one source for both platforms; #322's steps)
Dependencies: [R05B](R05B.md) (R05B1, merged in #323), [L18](L18.md), [MAC06](MAC06.md)
Requirements: R04, R31; R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Why

The Mac's lean profile boots Kata 3.17.0's prebuilt arm64 kernel (Linux 6.12).
The maintainer's direction is one runtime base for both platforms with a
guest kernel we build ourselves from source, at 6.18.60, with Kata as the
recipe. R05B1 (#323) made `Experiments/L02/build-lean-kernel.sh` do this
for x86_64 and prepared it for arm64; this task adds arm64's inputs,
builds and pins it, measures it on Virtualization.framework against Kata's
kernel, and wires it into the Mac's runtime build.

## Design

**One recipe** (`build-lean-kernel.sh arm64`, unchanged in its steps):
Linux 6.18.60 (`3c2f44ef…`), `allnoconfig` merged with `merge_config.sh -n`:
Kata 3.17.0's `common` fragments not tagged `!arm64` less dax, pmem,
hotplug and debug; Kata's `arm64` fragments less hotplug (it has none);
then Koala's `kernel-lean-arm64.fragment`. The raw `Image`, which
Virtualization.framework boots.

- **Kata's arm64 fragments** (`arm64/*.conf`, 11 files) are copied from the
  same pinned commit `a897bce…` into `Experiments/L02/kernel/kata-3.17.0/arm64/`,
  byte for byte; `FRAGMENTS_SHA_arm64` pins the set as the script defines
  it. The README's note on what was copied is updated.
- **`kernel-lean-arm64.fragment`:**
  - **CPU mitigations:** `CPU_MITIGATIONS`, `UNMAP_KERNEL_AT_EL0` (KPTI),
    `MITIGATE_SPECTRE_BRANCH_HISTORY` (on in Kata's shipped kernel without
    being in its fragments; required here explicitly).
  - **Hardening at least as strong as today's arm64 full kernel** (its 29
    options, #322): pointer authentication (`ARM64_PTR_AUTH`,
    `ARM64_PTR_AUTH_KERNEL`), `ARM64_BTI`, `ARM64_MTE`, `ARM64_E0PD`,
    `ARM64_EPAN`, `ARM64_PAN`, `ARM64_GCS`, `ARM64_POE`,
    `ARM64_USE_LSE_ATOMICS`, `RANDOMIZE_BASE`, `RANDOMIZE_KSTACK_OFFSET`,
    `STACKPROTECTOR(_STRONG, _PER_TASK)`, `FORTIFY_SOURCE`,
    `SLAB_FREELIST_HARDENED`, `LIST_HARDENED`, `DEBUG_LIST`,
    `BUG_ON_DATA_CORRUPTION`, `STRICT_KERNEL_RWX`, `VMAP_STACK`, `SECCOMP`,
    `SECCOMP_FILTER`; plus `HARDENED_USERCOPY`, which R05B1's check requires
    and today's arm64 full kernel lacks, and `ARM64_TAGGED_ADDR_ABI`, which
    MTE depends on (found by the first build). Not carried:
    `INIT_STACK_NONE` (a choice, not hardening),
    `RANDOMIZE_MODULE_REGION_FULL` (no modules), and **`DEBUG_LIST`**: it
    needs `DEBUG_KERNEL`, which Kata's recipe and the x86_64 fragment keep
    off; `LIST_HARDENED` (its hardening part) and `BUG_ON_DATA_CORRUPTION`
    are on. The Linux session agreed on #322; turning `DEBUG_KERNEL` on for
    both is the maintainer's call. This is the one option of today's arm64
    full kernel the lean kernel doesn't have.
  - **CPU errata:** none beyond Kata's 10. The other 34 in today's full
    kernel are for other vendors' cores; the guest runs on Apple's.
  - **Devices:** what VZ attaches (virtio PCI, block, net, console, vsock,
    virtio-fs, balloon, entropy, PL011/PL031) — checked present, added only
    if Kata's set lacks one.
- **The script, two changes for arm64, x86_64 unchanged:**
  - the mitigation check: on arm64, **every option the fragment sets `=y`
    must be on** in the build (arm64's mitigations and hardening use other
    names than x86's `MITIGATION_*`); x86_64 keeps its check;
  - the final note's size uses `wc -c` (macOS has no `stat -c`).
- **Reproducible:** built twice; one digest, pinned as the arm64 lean
  kernel's output (`LEAN_KERNEL_OUTPUT_SHA` for arm64 in the Mac's
  `build-runtime.sh`).
- **Measured against Kata's kernel** on the same Mac, manager and runtime
  except the lean kernel (the test fixture's lean runtime, prepared with
  `KOALA_F02_KERNEL`): 20 warm lean `start --wait` (p50, p95); kernel boot
  time (the console's "Freeing unused kernel"); guest memory (`/proc/meminfo`
  at 30, 60 and 120 s, three boots) and the VM process's footprint;
  `read_ahead_kb` and `max_sectors_kb` of the boot disks; functional: exec,
  DNS, a TCP fetch, 4 MiB copied in and out byte for byte; what the guest
  reports for PAC/BTI/MTE (`/proc/cpuinfo`).
- **Wiring:** the Mac's `build-runtime.sh` builds the lean kernel with this
  script and checks it against the pin, instead of downloading Kata's; the
  provenance names it. Last, after the measurements; reported on #322.

**Not in this task:** R05B2's readahead (`koala-init`), the full kernel
(R05B3), reproducible ext4 images (R05B4, Linux first), signing.

## Acceptance criteria

- [x] AC1: Kata's arm64 fragments copied byte for byte from `a897bce…`; the
  set pinned.
- [x] AC2: `build-lean-kernel.sh arm64` passes every check, including every
  option the arm64 fragment sets; x86_64's path unchanged.
- [x] AC3: two builds give one digest.
- [x] AC4: a lean VM boots it on VZ and passes the functional check;
  measured against Kata's kernel (start, kernel boot, memory, readahead).
- [x] AC5: the Mac's runtime build uses it, pinned; the R01A validator passes.

## Planned validation

The script twice; a Mac harness on the fixture manager (as MAC05/MAC07) with
the two lean kernels; the runtime build; results on #322.

## Implement

- `Experiments/L02/kernel/kata-3.17.0/arm64/` (11 files, Kata's, unchanged)
  and the README's note; `FRAGMENTS_SHA_arm64` (`b0ad0b42…`).
- `Experiments/L02/kernel-lean-arm64.fragment`: 29 options `=y` (above).
- `Experiments/L02/build-lean-kernel.sh`: on arm64, every option the
  fragment sets `=y` must be on; the size note with `wc -c`. x86_64's
  commands and checks are unchanged (the diff touches only the arm64 branch
  and the note's size command).
- `scripts/build-runtime.sh`: builds the lean kernel with
  `build-lean-kernel.sh arm64`, checks it against `LEAN_KERNEL_OUTPUT_SHA`
  (`d3e12c72…`) and passes it to `prepare-f02.sh` (`KOALA_F02_KERNEL`).
- `scripts/runtime_provenance.py` (the Mac's `record`): `lean-kernel-source`,
  `lean-kernel-fragments`, `recipe-build-lean-kernel.sh`,
  `recipe-kernel-lean-arm64.fragment`, `lean-kernel-output`, the Linux
  record's names, in place of Kata's archive and binary.
- `scripts/validate_r01a.py` (the Mac's `check`): the lean kernel against
  `lean-kernel-output`; a build without it fails with a FAIL line.
- `scripts/runtime_licenses.py`: the Mac's lean inventory names our kernel.
- `scripts/test-r05b1-mac.sh`, `scripts/validate_r05b1_mac.py`: the
  measurement harness and its validator (per run, and `--compare`).
- `docs/runtime-build.md`, `docs/developer-guide.md`: the lean kernel rows.

## Test

macOS 26.4.1, Apple silicon, on AC power, Docker Desktop 29.9.2 (arm64),
2026-11-03, worktree `koala-mac08` at `main` `5bc0acc` plus this change.

- **AC1:** the 11 `arm64/*.conf` compare equal to Kata's `a897bce…` (`cmp`);
  the `common/` files are unchanged; the set's digest `b0ad0b42…` is pinned.
- **AC2/AC3, the kernel:**
  - first build: **2 options off** that the fragment asks for, caught by
    the new arm64 check: `ARM64_MTE` (needs `ARM64_TAGGED_ADDR_ABI`) and
    `DEBUG_LIST` (needs `DEBUG_KERNEL`). Fixed as above.
  - then **two builds, 28/28 each, byte-identical:** `Image-lean-arm64`
    sha256 `d3e12c7273eb564e7e5c0ccaee34f6dd2bb1ca70bce39738a58d8ec967c3c0d0`,
    15,516,160 bytes, 1,074 options `=y`. Kata's arm64 kernel is 14,750,208
    bytes.
  - `missing.txt`: 43 options Kata's fragments ask for that aren't on, all
    Kata's: 15 renamed or removed names, legacy `IP_NF_*`/`NETFILTER_XT_*`
    and ARP tables that `allnoconfig` can't reach without their parents,
    ACPI CPU/memory/PCI hotplug, `CRYPTO_FIPS`. None is a mitigation or ours.
- **AC4, on Virtualization.framework** (`test-r05b1-mac.sh`, the fixture
  manager, lean 1 vCPU / 256 MiB with the network on, Docker quit; the
  same harness and host for both kernels; the fourth run, each 15/15,
  compare 2/2):

  | Lean | Kata 3.17.0 (6.12) | Ours (6.18.60) |
  | --- | --- | --- |
  | `start --wait` p50 / p95, n = 20 | 702 / 814 ms | **676 / 706 ms** |
  | kernel boot ("Freeing unused kernel") p50 / p95 | 127 / 128 ms | **94 / 95 ms** |
  | guest used (MemTotal − MemAvailable), median of 9 | 22.7 MiB | 22.0 MiB |
  | `Cached`, median of 9 | 52.1 MiB | 127.0 MiB |
  | boot disks `read_ahead_kb` / `max_sectors_kb` | 128 / 1,280 | 8,192 / 4,096 |
  | functional: exec, DNS, TCP, 4 MiB in and out byte for byte | pass | pass |
  | CPU features the guest uses | no PAC/BTI | `paca pacg bti` |
  | `cpu/vulnerabilities` | `spec_store_bypass: Vulnerable` | the same; nothing worse |

  - The page cache difference is the 6.18 readahead, as on KVM (L18); R05B2's
    `koala-init` is its fix, and it applies on VZ (8,192 KB here).
  - `spec_store_bypass` is reported Vulnerable by both kernels: the CPU the
    guest sees has no SSBS, and a guest kernel can't mitigate it there.
- **AC5, the runtime build:** `build-runtime.sh` from this tree: **R01A
  validation passed: 15 checks** (`20261102T235102Z-4cdfcb8c`). The
  provenance has the five lean-kernel inputs. `lean/vmlinux.container`
  and the lean manifest's `kernelSHA256` are `d3e12c72…`. The lean licence
  inventory names Linux 6.18.60 and our fragment. Negative: the MAC06 build
  (Kata's lean kernel) now fails the validator with a FAIL line.
  - **Again after merging `main` `e0f8e63` (R05B2):** R01A 15/15
    (`20261102T235806Z-71f8b028`, the build kept as evidence). The full root
    has 6,053 entries, one more: R05B2's `/sbin/koala-init`, which compiles
    for arm64. The Mac doesn't use it yet; that's the Mac's R05B2 step. The
    first build's directory (`…235102Z-4cdfcb8c`) was removed for disk
    space after this one passed.
- **Runs that didn't count**, kept with the evidence:
  - run 1: `koala cp` failed on both kernels (`TRANSFER_AGENT_LOST`): the
    harness hadn't put the guest's `koala-transfer` in the fixture's lean
    runtime. Fixed (`KOALA_R05B1MAC_TRANSFER_AGENT`).
  - run 2: stopped before any VM: my rerun ran from zsh, which doesn't split
    `$common`, so the helper's path never arrived. Rerun from bash.
  - run 3: valid, but 2 of 20 starts with our kernel had no boot line when
    the console was read right after `start --wait`. Both were fast starts
    that succeeded; the other 18 read 93–95 ms. The harness now reads it 1 s
    later.
- **The validator changed after run 1** (recorded in its docstring): the
  "no Vulnerable" check excepts `spec_store_bypass` when the guest's CPU has
  no SSBS, and the compare requires ours to report nothing worse than Kata's.

## Verify

| AC | Result |
| --- | --- |
| AC1 | Passed: 11 files equal to Kata's; set pinned |
| AC2 | Passed: 28/28, every arm64 fragment option on; x86_64's path unchanged by diff (its run is on KVM) |
| AC3 | Passed: two builds, one digest `d3e12c72…` |
| AC4 | Passed: functional on VZ; ours ≤ Kata's start (676 vs 702 ms p50), kernel boot 94 vs 127 ms |
| AC5 | Passed: runtime build 15/15 with our pinned kernel; old build refused |

## Review (self-review)

- **One recipe:** the same script and Kata fragments as Linux. Only the
  architecture directory, the arm64 fragment and the output name differ.
- **Security:** the lean kernel now carries every mitigation and hardening
  option of today's arm64 full kernel, except `DEBUG_LIST` (above), plus
  `HARDENED_USERCOPY`. That's stronger than Kata's kernel, which lacked
  PAC/BTI/MTE and the slab/list hardening. The arm64 check makes a silently
  dropped option a build failure.
- **Not verified here:** the x86_64 build after the script change (the
  change is in the arm64 branch and the note's size command; Linux will
  rebuild); MTE in the guest (Apple's CPUs the guest sees don't report
  `mte`, so it is compiled in but unused); an endurance run on the new
  kernel (S04A2A/S04B on the Mac).
- **Test harnesses** keep Kata's kernel (`prepare-f02.sh` default) until
  R05A step 2's runtime shim; only the runtime build changes.
- **Next (#322):** R05B2 on the Mac (`koala-init` into the lean init image,
  VZ's kernel command line, protocol 1.1).

## Completion

Complete. The Mac's runtime build makes its lean kernel from Linux 6.18.60
with Kata's recipe, reproducibly (`d3e12c72…`). On Virtualization.framework
it starts as fast as or faster than Kata's prebuilt kernel, and boots its
kernel 33 ms quicker. It carries the full kernel's hardening, and passes
every functional check.
