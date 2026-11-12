# Release checklist

Copy this into the issue `Release V` (labelled `release`). The protocol is
in [CLAUDE.md](../CLAUDE.md) ("Releases"); the commands are in
[developer-guide.md](developer-guide.md) ("Releasing (both platforms)").
Tick each line with a link to its evidence.

## 1. Scope (Linux, lead)
- [ ] The user named the version: `V`
- [ ] Every pull request labelled `release-V` is merged, or moved out of V here
- [ ] No open `release-blocker`

## 2. Freeze (Linux)
- [ ] `packaging/changes/V.md` merged, with each platform's changes and the
      upgrade notes (schema migrations; what can't be undone)
- [ ] Release commit: `________`
- [ ] `FREEZE: V from COMMIT` posted here and on the coordination issue

## 3. Mac candidate checks (on the release commit)
- [ ] `scripts/package-release.sh`: the packaging gate passes
- [ ] Fresh-Mac simulation: `scripts/test-r02k.sh`
- [ ] Upgrade from the published previous release: `scripts/test-r02j.sh`
- [ ] `scripts/clean-account-check.sh` and the installed-release checks
- [ ] The tutorial pages: `scripts/test-tutorial.py`
- [ ] A short S04B, `scripts/test-s04b.sh` with a short schedule (exec latency
      and memory stay flat over the run)
- [ ] The logout/login check (the user at the keyboard)
- [ ] `PASS` or `FAIL` posted here, naming the commit

## 4. Linux candidate checks (on the release commit)
- [ ] `scripts/package-release-linux.sh`: the archive and the `.deb`
- [ ] `scripts/test-l09e.sh`, `scripts/test-l09h.sh`, `scripts/test-l09l.sh`
- [ ] The KVM suites
- [ ] `PASS` or `FAIL` posted here, naming the commit

## 5. Draft release
- [ ] One draft on `homebrew-koala` with both halves' files
- [ ] Notes from `scripts/release-notes-common.sh`
- [ ] Mac: downloaded the draft's files, sha256 verified
- [ ] Linux: downloaded the draft's files, sha256 verified

## 6. The user's steps (each with its exact command)
- [ ] Release-key signing
- [ ] Keychain or login prompts, if any
- [ ] **Go/no-go: publish** (both `PASS` on the current commit; no
      `release-blocker`; checksums verified)

## 7. After publishing
- [ ] Homebrew formula
- [ ] User guide export (`scripts/export-user-guide.py`)
- [ ] Examples and templates
- [ ] Site pages: badge, index, how-it-works
- [ ] The assistant skill (`skills/koala` in homebrew-koala): regenerate
      `reference/commands.md` with `scripts/skill-commands.py $(which koala)`,
      move what V released out of "Newer versions", and
      `scripts/test-skill.py $(which koala)` passes
- [ ] Mac: upgraded a real install from the previous release (Homebrew)
- [ ] Linux: upgraded a real install from the previous release (apt)
- [ ] `UNFREEZE: V` posted; this issue closes
