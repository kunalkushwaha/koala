# Development workflow

Every implementation task follows **design → implement → test → verify → review**. This is an explicit user requirement, recorded on 2026-10-02, and applies from phase-1 feasibility onward. The [repository instructions](../AGENTS.md) enforce it for coding agents.

The [implementation backlog](tasks/README.md) contains the initial task records and dependency order. The [developer guide](developer-guide.md) covers the code layout, builds, tests and real-VM harnesses. Existing planning briefs remain at Design until their detailed design gate passes; later stage sections must contain actual evidence before completion.

## Task record and gates

Before coding, create `docs/tasks/<task-id>.md`. Size the task so that its behavior and evidence can be reviewed together. Use these sections:

```markdown
# <Task ID>: <Outcome>

Status: Design | Implement | Test | Verify | Review | Complete | Blocked

## Design
- Problem, scope and affected requirement/ADR/contract links
- Intended behavior, interfaces, ownership and failure handling
- Acceptance criteria, with observable results
- Validation plan and dependencies

## Implement
- Changes made and any approved/design-recorded deviations

## Test
- Checks/commands, environment and actual results
- Regression and failure/adversarial coverage as applicable

## Verify
- Each acceptance criterion mapped to evidence
- Actual behavior/artifact inspection and remaining limitations
- For CLI output, the real binary's text, read as a user would ([AGENTS.md](../AGENTS.md#human-readable-cli-output))

## Review
- Reviewer identity or explicitly labelled self-review
- Final diff assessment, findings and resolutions
- Follow-up validation after fixes

## Completion
- Gate results and remaining nonblocking follow-ups
```

| Stage | Required work | Exit condition |
| --- | --- | --- |
| Design | Understand the requirement, inspect existing code/contracts, specify behavior and failure cases, choose an approach and validation plan | Task is concrete and testable; prerequisite product decisions are resolved |
| Implement | Make the smallest coherent change implementing that design, including observability needed to assess it | Implementation and task design agree; no unrelated work |
| Test | Run appropriate automated/manual tests and required repository checks; exercise affected failures and regressions | Actual results recorded; failures fixed or task marked Blocked |
| Verify | Compare observed behavior with every acceptance criterion using real artifacts/integration behavior where required | Evidence supports the stated outcome on the specified environment; required gaps are closed |
| Review | Inspect the final diff and evidence for correctness, security, compatibility, maintainability, scope and regression risks | Findings resolved and affected checks rerun; completion is justified |

Testing asks whether the checks pass. Verification asks whether those checks and direct observations establish the intended result. For example, a unit test of launch configuration does not verify worker survival: the launchd task also needs an actual manager-crash experiment. A mocked balloon response does not establish memory reclamation; a storage-size check does not establish behavior under host ENOSPC.

## Iteration and completion

A stage failure returns the task to the earliest affected stage. A behavior/interface change discovered during implementation or review returns to Design. A code fix requires affected tests and verification again before a fresh review of the final diff. Reuse still-valid evidence; do not rerun unrelated suites merely to satisfy a ritual.

Missing tools, unsupported hardware, unrun acceptance checks and unresolved failures remain explicit blockers. Do not label a task Complete with required validation deferred. A follow-up task may hold separately scoped future work, but cannot hide an unmet acceptance criterion. Any change to approved product scope must be visible and agreed rather than made solely to pass a test.

Review may be performed by the implementer as an explicit self-review unless another reviewer is assigned. Record who reviewed and what they inspected; do not claim independent review when none occurred. The loop does not impose a user-confirmation step for ordinary authorized work.

Pure documentation tasks use proportionate validation: check consistency with the requirements, examples, links, schemas and rendered diagrams as applicable, then review the final changes. Runtime claims still require runtime evidence. Feasibility prototypes use the complete implementation loop and produce measurements with host/OS versions, dependency digests, workloads and reproducible commands.
