# ADR 0004: Phase-1 feasibility gate and performance budgets

Status: Accepted on 2026-10-02

## Decision

Production-core work may begin. F01 through F10 have completed their runtime,
lifecycle, storage, network, guest-profile, sandbox and contract gates. The
machine-readable release ceilings and admission rules are frozen in
[`performance-budgets.json`](../contracts/performance-budgets.json).

Koala uses one dedicated network helper per running VM. Lean defaults are one
vCPU, 256 MiB guest RAM and a 1 GiB writable disk. Full defaults are two vCPUs,
1024 MiB guest RAM and an 8 GiB writable disk. Admission reserves configured RAM
plus 192 MiB per lean VM or 256 MiB per full VM, and retains the larger of 4 GiB
or 20 percent of physical host memory. Balloon requests and guest memory reports
never create admission credit.

Disk admission uses actual APFS availability, imminent allocation and a growth
allowance. It retains the larger of 2 GiB or 2 percent of volume capacity, plus
256 MiB for an active job or 1 GiB for a persistent VM. Logical virtual-disk
capacity remains a guest limit and is not pre-reserved on the host.

The budgets are release acceptance ceilings for the stated Apple M5 Pro baseline.
Phase-1 feasibility measurements establish that the design has sufficient margin
to proceed. R03 must measure the production implementation with 20 sequential
warm lean trials, 10 sequential warm full trials, the density workloads and the
documented conventional full-system comparison. Percentiles use nearest rank and
retain outliers unless a separately recorded fixture failure invalidates a run.

## Evidence and limits

The F11 gate report links and hashes every retained primary report and reruns its
independent validator. It keeps feasibility observations separate from R03's
required release samples; a single F07 boot or four F08 boots are not described
as a release p95. Direct guest GPU access remains outside v0.1. Host broker access
and the fail-closed network boundary remain required.

The reviewed signed F09 topology runs peaked at 166.36 MiB across the Swift
worker, dedicated Go helper and Apple virtualization XPC process. This disproved the
initial 128 MiB lean-overhead proposal. The selected 192 MiB envelope leaves
25.64 MiB of measured headroom, so a default lean VM reserves 448 MiB total.

The distribution-signing identity was unavailable during F09. F09 therefore
proved the sandbox topology with ad-hoc signed artifacts and preserves production
identity validation as an R02 release gate. This does not block core implementation
because the runtime authority and descriptor boundaries passed on the target OS.

## Consequences

C01 and its dependent production tasks may start. A later budget miss requires
optimization or an explicit revision to this decision. It cannot silently reduce
isolation, remove a guest profile, switch to permissive networking, count balloon
targets as reclaimed memory, or widen the supported hardware claim.
