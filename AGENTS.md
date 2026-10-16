# Koala development instructions

## Mandatory implementation loop

The user requires every implementation task to follow **design → implement → test → verify → review**, in that order. This applies to runtime features, fixes, refactors, build/distribution changes, and feasibility prototypes. A prototype may be small, but it does not bypass the loop.

Follow [docs/development.md](docs/development.md). Before changing implementation, create or update a task record under `docs/tasks/` with the design, affected requirements/contracts, scope, acceptance criteria, and planned validation. Keep work bounded enough that all five stages can be completed and reviewed together.

- **Design:** resolve the task's behavior, boundaries and failure cases before coding. Update relevant architecture/API/decision documents when needed. Stay within approved scope; request missing product decisions only when necessary.
- **Implement:** implement the recorded design without unrelated work. If implementation reveals a design gap, return to Design and update the record before continuing.
- **Test:** run meaningful checks appropriate to the change. Include regression, failure-path and adversarial coverage where affected; do not substitute implementation-mirroring assertions for behavioral tests.
- **Verify:** independently compare results with the acceptance criteria. Inspect actual behavior/artifacts and record environment, commands and evidence. Passing tests alone does not establish completion. Unavailable required checks are recorded as blockers, never as passes.
- **Review:** inspect the final diff against the design, requirements, security boundaries, maintainability and regression risks. Record findings and their resolution. Fixes loop back through the affected earlier stages and invalidate obsolete evidence. Complete only after all required gates pass and review findings are resolved.

Do not claim work is tested, verified or reviewed without performing that stage. Do not silently skip stages or defer required validation to a later task. Self-review is acceptable when no separate reviewer is assigned, and must be labelled as such. The loop does not itself require additional user approval or authorize spawning agents.

After a task passes Review and its task/backlog records are current, commit the completed task to the local Git repository. Use the repository-local author email `kunal.kushwaha@gmail.com`. Do not combine an incomplete next task into that checkpoint.

Keep documentation changes distinct from runtime implementation and do not represent documentation validation as evidence that VZ, launchd, guest profiles, security or performance work in practice. Feasibility prototypes prove only the behavior captured by their task evidence.

## Human-readable CLI output

The user requires every human-facing output of `koala` to be easy for a person to read (2026-10-16: "CLI ... output should be easy to understand the human"). `--json` is the machine form; the text form is for people.

- **Lists are aligned tables:** an upper-case header, one row per item, columns two spaces apart, as `koala list` and `koala policy templates` print them. Keep rows short. Long text (descriptions, every group or option) belongs in a details view, not in the list.
- **One item's details use the labelled layout** (`InspectRenderer.labeled`): a title line, then aligned labels and values.
- **Point to the next command** where it helps (`Details: koala policy templates NAME`), and write it in full.
- **Different kinds of things are grouped,** under a heading that names the command each is used with.
- **Lines stay within 100 columns;** long text wraps under its own column.
- **Errors and refusals** are one line: what happened, what changed (or "nothing was changed"), and the command that fixes it.
- **Every value from outside the code is escaped** (`TerminalText.escape`).
- **Changing the text never changes `--json`.**
- **Verify output as a user would:** when a task adds or changes output, run the real binary and read what it prints. Put that output in the task's evidence. Test the text exactly in unit tests. Validators that only need facts should read `--json` or a details view, so that a layout change doesn't break them.
- **Harnesses and validators print one PASS or FAIL line per check,** and a final RESULT line with the counts.
