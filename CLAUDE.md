# CLAUDE.md

@AGENTS.md

## Branches: all work goes to `main`

Since preview.15 (2026-10-26, R02U), Koala is one product for macOS and Linux,
released from one `main` commit. `dev/linux` was merged into `main` (#204) and
is frozen; the earlier rule that kept Linux work on `dev/linux` (ADR 0006,
2026-10-20) no longer applies.

- **Every task, Linux or macOS, branches from `main` and targets `main`:** one
  branch and one pull request per task. Each task still follows the full
  design → implement → test → verify → review loop in AGENTS.md.
- **The user merges pull requests to `main`.** Don't merge them yourself.
- **Keep a branch current** by merging `main` into it (a merge, not a rebase,
  and no force-push) when its pull request conflicts.
- **A change to shared code needs both platforms:** Linux evidence on a real
  KVM host, and a Mac check filed as a GitHub issue labelled `mac`.
- **Don't branch from or push to `dev/linux`.**
- Never claim Linux VM behavior from unit tests or a Linux CI job without KVM;
  AGENTS.md's evidence rules apply unchanged.
