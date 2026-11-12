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
  KVM host and a Mac check, each on the pull request's latest shared-code
  commit, before it is merged. See
  [Shared code](#shared-code-draft-until-both-platforms-pass).
- **Don't branch from or push to `dev/linux`.**
- Never claim Linux VM behavior from unit tests or a Linux CI job without KVM;
  AGENTS.md's evidence rules apply unchanged.

## Shared code: draft until both platforms pass

The user set this protocol on 2026-11-11, after C43 merged on one platform's
evidence and broke every Mac VM (#437).

**Shared code** is anything both platforms build or run:
- `Sources/`, `Tests/`, `Package.swift`, `Package.resolved`, `NetworkHelper/`,
  and any script both platforms use.
- Code under `#if os(macOS)` or `#if os(Linux)` only, the Mac's packaging and
  entitlements, and Linux-only scripts are platform-only.
- When in doubt, it's shared.

**Labels:**
- `shared`: the pull request touches shared code.
- `needs-mac-check`: the Mac hasn't passed its latest shared-code commit yet.
- `needs-linux-check`: the same for Linux (KVM).

**Flow:**
1. **The author opens the pull request as a draft,** labelled `shared` and
   `needs-<other platform>-check`.
   - The author's own platform evidence goes in the description.
   - If the author can't produce it, the PR also gets its own platform's
     label.
2. **The other platform checks the pull request's head commit.**
   - It posts `PASS` or `FAIL` on the pull request, naming the commit, with
     its evidence or a link to it. Long evidence can stay in a Mac-check
     issue.
   - On PASS it removes its `needs-*` label.
3. **A new commit that changes shared code invalidates earlier checks:** its
   label goes back on.
   - Docs-only commits don't.
   - Neither do merges of `main` that leave the pull request's shared files
     unchanged.
4. **When no `needs-*` label is left,** the author marks the pull request
   ready for review.
5. **The user merges only ready pull requests.** If the user merges earlier
   (an urgent fix, say), it is noted on the pull request.


## Releases: main is frozen, both platforms check one commit, the user publishes

The user set this protocol on 2026-11-12, before 0.1.0-rc.3. The build and
check commands are in [docs/developer-guide.md](docs/developer-guide.md)
("Releasing (both platforms)"). The checklist each release copies is
[docs/release-checklist.md](docs/release-checklist.md).

**Labels:**
- `release`: the release issue.
- `release-V` (for example `release-0.1.0-rc.3`): a pull request meant for
  release V.
- `release-blocker`: a bug that stops release V; its fix may merge during
  the freeze.

**Flow:**
1. **The user decides to release** and names the version. The Linux session
   (lead) opens the issue `Release V`, labelled `release`, with the
   checklist. Everything about the release goes there.
2. **Scope:** the pull requests labelled `release-V` are merged, or moved
   out of V on the issue.
3. **Freeze:** Linux merges `packaging/changes/V.md`, with the upgrade notes
   (schema migrations, and anything the user can't go back from). Its merge
   commit is **the release commit**.
   - **From then until the release is published, `main` is frozen.** Only
     a `release-blocker` fix merges (after the shared-code checks).
   - Other pull requests keep being written and checked, but nobody asks
     for them to be merged. Both sessions post `FREEZE: V from COMMIT` and
     `UNFREEZE: V` on the release issue and on the coordination issue.
   - A `release-blocker` fix gives a new release commit. The checks it can
     affect run again, and the issue says which ones and why.
4. **Candidate checks, each platform on the release commit:** each posts
   one `PASS` or `FAIL` comment on the issue, naming the commit, with its
   part of the checklist ticked and links to evidence. A failed check is
   filed as its own issue, labelled `release-blocker` or explicitly not.
5. **One draft release** on `homebrew-koala` with both halves' files, and
   notes from `scripts/release-notes-common.sh`. Each platform downloads the
   draft's files and checks their sha256.
6. **The user's steps** (the release-key signing, any Keychain or login
   prompt, the logout/login check) are listed on the issue, each with its
   exact command. Agents never run them.
7. **Go/no-go:** the user publishes only when both platforms have posted
   `PASS` on the current release commit, no `release-blocker` is open, and
   the draft's checksums are verified. **Agents never publish.**
8. **After publishing:** the formula, the user guide export, the examples
   and templates, the site's pages (badge, index, how-it-works) and the
   assistant skill (`skills/koala` in the tap) are updated. Each platform upgrades a real install from the previous release
   (Homebrew or apt) and posts the result. Then `UNFREEZE: V`, and the issue
   closes when its checklist is complete.
9. **A published release that breaks:** mark it "not latest", open a
   `release-blocker` issue, and ship the fix as the next version. Files in a
   published release are never replaced.
