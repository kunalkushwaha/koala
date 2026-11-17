# MAC16: chunked file reads don't keep every chunk (the manager's multi-GB peak)

Status: In review: Mac evidence below; shared code, so it needs the Linux check on the pull request
Phase: 5 — Distribution and acceptance
Design gate: Passed — 2026-11-17. #507, found in the fresh-Mac long run of published rc.3 (#499).
Dependencies: none
Requirements: R39 applies to every task.

Follow the mandatory [development loop](../development.md).

## Problem

The fresh Mac's manager peaked at a 7.5 GB footprint with one VM; afterwards it held 1.1 GB of freed `Malloc Small` regions. Around the same time, three `vm.start` were refused under macOS memory pressure (#507). On the dev Mac the peak follows the image's size (alpine 268 MB, python:3.12-slim 559 MB, node:22 2794 MB). It comes at the end of `create`, when the prepared root disk is hashed.

**Cause:** hashing loops of the form `while let data = try handle.read(upToCount: N), !data.isEmpty { hash.update(data: data) }`. On Darwin each chunk is autoreleased, and a Swift concurrency thread doesn't drain its pool until the task ends, so the loop keeps the whole file. A standalone test reading a 2 GiB file in 1 MiB chunks inside a `Task.detached` ends with a 2059 MB footprint; with a pool per read, 5 MB.

## Design

- **`KoalaSystem.FileChunks`:**
  - `forEach(handle, size:, body)` reads and hands each chunk to `body` inside its own autorelease pool, and returns the bytes read.
  - `next(handle, size:)` returns the next chunk the same way, for stream inputs.
  - On Linux, which has no autorelease pool, the loop is the same.
- **Used where a whole file is read in chunks:**
  - `ImagePreparation.inspectFile` (the prepared root disk, in `prepare` twice, `validatePrepared` and `prune`);
  - `ContentStore`'s blob hash (each downloaded layer);
  - `ReleaseSupport.sha256` (runtime files, during install and import);
  - `ReleaseOCI`'s compress and decompress inputs (the runtime's pull during `system install`).
- **Not changed:**
  - reads of one bounded block (`read(upToCount: limit + 1)` for templates, journals and config), which keep a single allocation;
  - the worker's `readabilityHandler`, which runs on a dispatch queue that drains per call (S04B's per-process worker trend is flat);
  - test fixtures.
- No behaviour changes: the same bytes in the same order, the same errors.

## Acceptance criteria

- [x] AC1: unit tests: every byte once and in order, an empty file, `next`, and an error from the body stopping the read.
- [x] AC2: regression test: reading a 512 MiB file in a `Task.detached` grows the footprint by less than 64 MiB. Without the pool the same test fails, at 514 MiB.
- [x] AC3: a packaged build creates a VM from node:22, and the manager's peak stays near its no-image baseline, not 2.8 GB.
- [x] AC4: the full `swift test` passes; packaging gate PASS.
- [ ] AC5: shared code: draft PR labelled `shared` and `needs-linux-check`.

## Evidence

Mac, 2026-11-17, `ee0f9fe`:
- **AC4:** `swift test --build-system native --no-parallel`: **1032 of 1032**. `package-release.sh --version 0.1.0-mac16.dev`: RESULT: PASS (6).
- **AC1, AC2:** the five `FileChunksTests` pass. With the pool removed from `FileChunks`, the regression test fails: `the footprint grew 514 MiB while reading 512 MiB`.
- **AC3:** the same check as #507's, from each archive in a temporary `--root`. The manager is restarted before each `create`, then its `phys_footprint` is read:

| image | published rc.3 | this build |
|---|---|---|
| alpine:3 | 268 MB | **13 MB** |
| node:22 | 2794 MB | **12 MB** |

## Review

Self-review:
- Bytes, order, counts and errors are unchanged. `ContentStore` now takes its byte count from `forEach`'s return, which the "every byte once" test covers.
- `next` hands back a chunk that the caller keeps, so only the pool's own reference is dropped early.
- On Linux the helper is a plain loop, so behaviour there is unchanged; the Linux check confirms it builds and passes.
- No findings left.
