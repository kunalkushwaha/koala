# MAC15: `template update` says which way a skipped template's format differs

Status: In review: Mac evidence below; shared code, so it needs the Linux check on the pull request (#492 item 3)
Phase: 5 — Distribution and acceptance
Design gate: Passed — 2026-11-17. #492 item 3, found in rc.3's Mac candidate checks (#486).
Dependencies: [W15](W15.md)
Requirements: R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Problem

`koala template update` skips a template it can't read, and said so like this:

```
  skipped policy openai v1: this koala can't read it (template.format: 2); a newer koala may
```

The tap's templates were serial 1, format 1: **older** than this koala, which reads only format 2 for policies. "A newer koala may" sent the user the wrong way.

## Design

- **The skip line compares the file's declared `format` with the one format this koala reads** for that kind: `VMTemplate.format` (1) and `PolicyTemplate.format` (2). Both are new constants, which the parsers' own format checks now use, so the two can't drift.
  - **Older:** `written for an older koala (format 1, not 2); built-in v2 is used`, or `it isn't used` when there's no built-in of that name.
  - **Newer:** `written for a newer koala (format 3, not 2); upgrade koala to use it`.
  - **Otherwise** (no whole-number `format`, or the same format with another problem): `this koala can't read it (REASON)`, as before, without the misleading tail.
- **The declared format** is read with `JSONDecoder` into `{format: Int}`, so `true`, `"2"`, an array or broken JSON give no format.
- **The text** is short enough that every built-in template's line fits in 100 columns (a first version wrapped six of them mid-phrase). It's `KoalaClient.TemplateText.skipped`: names and the reason are escaped, and lines wrap within 100 columns (`CLIHelp.wrapLine`, indent 4).
- **`--json` is unchanged:** `skipped[].reason` keeps the parser's reason.
- **Scope:** text only. No change to what is skipped or kept, or to the index checks.

## Acceptance criteria

- [x] AC1: unit tests, exact text: older with a built-in, newer, older with no built-in, another problem (escaped), and the declared-format reader.
- [x] AC2: the real binary, from a release archive, against the previously published serial-1 tree (signed by `koala-release-1`), prints "written for an older koala" for each policy template.
- [ ] AC3: shared code: draft PR labelled `shared` and `needs-linux-check`.

## Evidence

Mac, 2026-11-17, `0eb392d`:
- `swift test --build-system native --no-parallel`: **1032 of 1032**, including the five `TemplateTextTests`.
- `package-release.sh --version 0.1.0-mac15.dev`: packaging gate RESULT: PASS (6).
- **AC2, the packaged binary** against the tap's previous tree (serial 1, from homebrew-koala `08b8582`, signed by `koala-release-1`), in a temporary home:

```
updated the templates from /tmp/kold-…
serial 1, signed by koala-release-1
  vm hermes v1: same as built-in
  skipped policy anthropic v1: written for an older koala (format 1, not 2); built-in v2 is used
  skipped policy discord v1: written for an older koala (format 1, not 2); built-in v2 is used
  skipped policy github v1: written for an older koala (format 1, not 2); built-in v2 is used
  skipped policy openai v1: written for an older koala (format 1, not 2); built-in v2 is used
  skipped policy slack v1: written for an older koala (format 1, not 2); built-in v2 is used
  skipped policy telegram v1: written for an older koala (format 1, not 2); built-in v2 is used
```

  Every line is within 100 columns. `--json`'s `skipped[]` is unchanged (`"reason": "template.format: 2"`). The current tap (serial 2) then updates as before.

## Review

Self-review:
- The format constants are now the parsers' own checks, so the line can't disagree with what was refused.
- A file whose `format` matches but fails for another reason keeps the parser's reason, escaped.
- One finding, fixed: the first wording wrapped every line mid-phrase; it was shortened (`0eb392d`), and the tests and the package were run again on that commit.
