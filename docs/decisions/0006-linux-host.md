# ADR 0006 Linux hosts

## Status

**Accepted** by the user on 2026-10-20 (user, 2026-10-20: "Okay start", in reply to the proposals), with decisions D1–D7 as
proposed in the table at the end. The requirement changes below applied on
the `dev/linux` branch, and have applied on `main` since it merged there on
2026-10-26 (#204; see Branch).
Per D1 as accepted, L01 could start at once and L02 onward would wait for
v0.1's remaining tasks (S04, R03, R04). **D1 changed (user, 2026-10-21):**
"Yes let's change D1 and move to L02", after L01 finished on Linux. Phase L
continues now, on `dev/linux` only, alongside v0.1. **D3 changed (user,
2026-10-21):** "Raise the floor to kernel 6.12", after L04A showed the
sandbox needs Landlock ABI 6 ([why](../linux-host.md#why-the-kernel-floor-is-612)).
**D5 changed (user, 2026-10-21):** "Keyring, else 0600 files" — secrets use
Secret Service when present, otherwise owner-only files, not encrypted at rest
([Secrets](../linux-host.md#secrets)). **D5 refined (user, 2026-10-21):** the
files are encrypted ("AES-GCM, separate key file"), with a key kept outside
the data directory, and broker credentials always live in broker-only files
("Broker-only files"), so the broker never uses D-Bus.
Nothing here changes the v0.1 macOS release, its gates or
its security claims. The [Linux host design](../linux-host.md) holds the
mechanism and the [phase L task records](../tasks/README.md#6--linux-host-adr-0006)
the work.

**Branch (user, 2026-10-20).** While macOS security testing continues, all
Linux work lives on the long-lived branch `dev/linux`, not on `main`. Each
phase L task is a branch and pull request into `dev/linux`. `main` is merged
into `dev/linux` regularly so macOS fixes reach it. `dev/linux` merges into
`main` only once it passes: the L08 parity gate on Linux, with the macOS
suites unchanged. **Merged 2026-10-26** (#204), after L08 was closed on the
user's decision ([L08](../tasks/L08.md)), for the first release of both
platforms, 0.1.0-preview.15 ([R02U](../tasks/R02U.md)).

## Context

- **Koala is macOS-only by requirement.** R01 names Apple's Virtualization
  framework, R18 and R31 name Apple silicon and macOS 26, and R26 defers x86.
- **The user also runs Kagebox on Linux.** Kagebox is a separate tool
  (Bash and Python on multipass/QEMU) that does on Linux much of what Koala
  and its broker do on macOS: one agent per VM, credentials kept on the host,
  host-enforced egress. Two tools mean two configuration formats, two security
  stories and two sets of fixes.
- **Most of Koala does not depend on macOS.** The inventory in the
  [Linux host design](../linux-host.md#where-koala-depends-on-macos) found:
  - no `#if os(...)` guards anywhere in `Sources/`;
  - narrow protocol seams already in place for the VM backend
    (`VirtualMachineBackend`), networking (`NetworkSessionProvider`),
    installation (`InstallTools`), secrets (`NamedSecretStoring`,
    `RegistryCredentialStore`), host resources (`HostResourceSampling`) and
    worker identity and verification;
  - about 70 files that `import Darwin` only for libc;
  - real framework dependence confined to Virtualization, Security
    (Keychain, code signing, TLS pinning), IOKit (power), the private
    `sandbox_check` and APFS clone calls.
- **The pinned upstream already runs on Linux.** Containerization 0.47.0
  (`bc994b88df46…`, the exact commit Koala pins) ships
  `CHVirtualMachineManager`: one `cloud-hypervisor` process per VM on KVM,
  virtio-blk, virtio-fs through `virtiofsd`, TAP networking, and the same
  `vminitd` guest contract over hybrid vsock. It also ships
  `kernel/config-x86_64` beside `config-arm64`. TAP, bridge and NAT setup are
  left to the caller.
- **`koala-net` is portable.** It is pure Go (gVisor netstack,
  gvisor-tap-vsock), has no darwin build tags, and its packet contract is one
  Ethernet frame per datagram.

## Decision

1. **Koala becomes one product on two host platforms.** The common layer is
   Koala's existing Swift code: CLI, `/v1` API, VM spec, state store, jobs,
   exec, logs, transfer, image pipeline, runtime bundles, broker and policy
   templates. Host differences live only behind protocol seams, with one
   adapter per platform. The API, VM spec, CLI text and `--json` output are
   the same on both.
2. **Linux VMs run on KVM through Cloud Hypervisor,** using containerization's
   `CHVirtualMachineManager` behind Koala's `VirtualMachineBackend`. One
   `cloud-hypervisor` process per VM replaces the per-VM VZ worker as the
   process that touches guest input. Firecracker was considered and rejected
   because it has no virtio-fs, which Koala's shares need (see Alternatives).
3. **The same network enforcement on both platforms.** `koala-net`, the same
   Go policy engine, enforces every VM's network policy on Linux. No nftables
   rule set and no host bridge is the policy boundary.
4. **Every process that handles guest input is confined per run, and checks
   that it is.** On Linux this is Landlock (filesystem, and TCP where the
   kernel supports it), seccomp, `no_new_privs`, and a cgroup v2 leaf for
   limits, applied before the process can read guest input. The runtime
   manifest records a new worker mechanism, `landlock-seccomp-per-run`,
   beside `seatbelt-per-run`, and the parser accepts only the mechanism for
   the host's OS. A process that cannot confirm its own confinement refuses
   to run, as on macOS.
5. **No root after installation.** As on macOS, the manager and every helper
   run as the user. Any one-time privileged setup (KVM device access, TAP
   creation if L03 needs it) is a documented, explicit install step that
   `koala system install` checks and never performs silently.
6. **One runtime pipeline, one bundle per host architecture and VMM.** The
   same pinned kernel source, `vminitd`, guest tools and Ubuntu full root are
   built for each target. Bundles are signed under Koala's trust root
   (`packaging/trust/`) and selected by platform and device profile. Linux
   guests match the host architecture. There is no emulation.
   **Amended 2026-10-22 (user decision, L05):** Linux bundles are signed on
   the Linux build host with a second key, `koala-release-2`, which joins
   the trust root beside `koala-release-1` (the Mac's). So the release
   tool is ported to Linux (L05A).
7. **Feasibility first.** Phase L starts with three feasibility proofs (boot,
   rootless networking, confinement) on a real KVM host before any production
   code depends on them, as phase 1 did for macOS.

## Requirement changes

| ID | Today | Proposed |
| --- | --- | --- |
| R01 | Run on macOS using Apple's Virtualization framework. | Run on macOS using Apple's Virtualization framework, and on Linux using KVM through Cloud Hypervisor. |
| R18 | Target Apple silicon Macs running Linux guests. | Also target Linux hosts on x86_64 (first) and ARM64, each running guests of its own architecture. |
| R26 | Support native ARM64 Linux workloads initially; defer x86 compatibility. | Workloads are native to the host: ARM64 on Apple silicon and ARM64 Linux, x86_64 on x86_64 Linux. Cross-architecture emulation stays out of scope. |
| R31 | Require macOS 26 or newer. | On macOS, require macOS 26 or newer. On Linux, require the host baseline in decision D3. |

Requirements that name macOS mechanisms in passing (R13 GPU delegation to a
macOS host service, launchd and Keychain wording) keep their macOS meaning and
gain a Linux equivalent in the [Linux host design](../linux-host.md).

## Consequences

- One code base, one configuration and policy format, and one set of security
  tests serve both platforms. Kagebox's agent features can move into Koala
  later (a separate ADR); its runtime is then no longer needed.
- Containerization's Linux backend becomes a security-relevant dependency.
  Its own README says Linux runs only the cross-platform subset of its
  integration suite, so Koala's own tests must carry the Linux evidence.
- `cloud-hypervisor` and `virtiofsd` join the trusted computing base on
  Linux. Koala pins and verifies their versions as it does the kernel.
- Rootless networking is the main technical risk. Containerization expects a
  pre-staged TAP device, and creating one needs `CAP_NET_ADMIN`. L03 decides
  how Koala avoids that or contains it.
- Ubuntu 24.04 restricts unprivileged user namespaces through AppArmor
  (`kernel.apparmor_restrict_unprivileged_userns=1`). Any design that relies on
  them needs an AppArmor profile, which L03 and L04 must measure.
- CI needs a KVM-capable Linux runner for every gate that boots a VM.
  Documentation and unit tests on Linux do not establish VM behavior.
- `build-runtime.sh`'s ARM64 kernel path may stay macOS-only. Phase L adds
  a Linux build path for the Linux artifacts. Release signing is ported
  (amended 2026-10-22): `KoalaRelease` and `koala-runtime` run on Linux,
  with the key in an owner-only file (L05A).

## Alternatives

| Option | Why not chosen |
| --- | --- |
| Keep Kagebox and Koala separate; share only file formats | Leaves two runtimes, two security stories and two test suites. Still useful as an interim step for the agent layer. |
| Firecracker | No virtio-fs, so shares and the `cp` fast path would need a different design per platform. Its `jailer` is attractive; Koala reproduces it with Landlock, seccomp and cgroups. |
| QEMU (as multipass uses today) | Far larger device surface in C. VENOM (CVE-2015-3456) is the reference example of why the per-run confinement matters. |
| Rewrite the common layer in Go | Discards Koala's reviewed core, API and tests. Swift compiles natively on Linux, and swift-nio's primary platform is Linux. |
| nftables on a host bridge as the network boundary | Needs root, differs from macOS, and is not the reviewed `koala-net` policy engine. Acceptable only as defence in depth. |

## Decisions D1–D7

Accepted as proposed (user, 2026-10-20: "Okay start", in reply to the proposals). D4 and D5 are confirmed
or revisited with measurements in L03 and L06.

| # | Decision | Accepted |
| --- | --- | --- |
| D1 | Accept the scope change above, and when phase L runs relative to v0.1 (S04, R03, R04). | Accept. Run phase L **after** v0.1's remaining tasks, except L01 (portability, no behavior change), which may run now. **Changed 2026-10-21 (user):** phase L continues now, on `dev/linux` only, with v0.1's gates and claims unchanged. |
| D2 | First Linux architecture. | x86_64 first (the user's AMD hosts), ARM64 Linux second. |
| D3 | Linux host baseline. | Ubuntu 24.04 LTS or newer, kernel 6.8 or newer (Landlock ABI 4, cgroup v2, PSI), systemd user sessions, `/dev/kvm` access. Other distributions best effort. **Changed 2026-10-21 (user):** the kernel floor is **6.12 or newer (Landlock ABI 6)**. On Ubuntu 24.04 that means the HWE kernel; the original 6.8 is refused. See [Why the kernel floor is 6.12](../linux-host.md#why-the-kernel-floor-is-612). |
| D4 | Whether a one-time privileged setup step is acceptable if L03 finds no rootless network path. | Prefer rootless. Allow one documented `sudo` step at install, never at run time. |
| D5 | Linux secret store. | An owner-only encrypted file store under `$XDG_DATA_HOME/koala`, with Secret Service used when a session provides it. L06 decides from measurements. **Changed 2026-10-21 (user):** Secret Service when the session has one; otherwise owner-only files (0600 in a 0700 directory), protected by permissions and every helper's Landlock sandbox, and documented as **not encrypted at rest** there: an encryption key would sit on the same disk. **Refined 2026-10-21 (user):** the files are AES-GCM encrypted with a 0600 key kept outside the data directory (`~/.config/koala/secret.key`). This protects copies of the data directory and deleted items, not a process running as the user. Broker credentials always use broker-only files, never Secret Service. See [Secrets](../linux-host.md#secrets). |
| D6 | How `cloud-hypervisor` and `virtiofsd` are delivered. | Pinned, verified binaries shipped with Koala's Linux package, not taken from `PATH`. |
| D7 | Future of Kagebox. | Once Linux parity passes (L08), Kagebox's agent features move into Koala under a separate ADR, and Kagebox becomes a Koala template. |
