# CLAUDE.md

@AGENTS.md

## Branches: Linux work stays on `dev/linux`

User decision, 2026-10-20 ([ADR 0006](docs/decisions/0006-linux-host.md)).
macOS security testing continues on `main`, so Linux support is kept apart
until it is proven.

- **All Linux host work goes to `dev/linux`, never to `main`.** That covers
  ADR 0006, [linux-host.md](docs/linux-host.md), phase L tasks (L01–L09), and
  any portability, Cloud Hypervisor, Landlock/seccomp, systemd or Linux
  packaging change.
- **One branch and one pull request per task,** branched from `dev/linux` and
  targeting `dev/linux`. Each task still follows the full
  design → implement → test → verify → review loop in AGENTS.md.
- **Keep `dev/linux` current:** merge `main` into it regularly (a merge, not a
  rebase) so macOS fixes reach the Linux work. Resolve conflicts on the
  `dev/linux` side.
- **`dev/linux` merges into `main` only after it passes:** the L08 parity gate
  on a real KVM Linux host, with the macOS suites unchanged. Do not merge
  earlier, and do not cherry-pick Linux changes onto `main`.
- **macOS work stays on `main`** as before. A fix needed by both platforms
  lands on `main` first and reaches `dev/linux` through the regular merge.
- Never claim Linux VM behavior from unit tests or a Linux CI job without KVM;
  AGENTS.md's evidence rules apply unchanged.
