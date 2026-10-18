# File-transfer WebSocket protocol v1

Status: W04A2B2 local client/manager stream contract. The endpoint is
`GET /v1/file-transfers/{transferId}/stream?runId=…` on Koala's owner-only Unix
socket. It is never exposed on TCP, and the peer UID is authenticated before
HTTP parsing. Create a transfer first with `POST /v1/vms/{id}/file-transfers`.

## Upgrade

The upgrade rules are those of the execution stream: HTTP/1.1 with RFC 6455
version 13, exactly one valid key, and no extension or subprotocol. The query
contains exactly `runId`, which must be the transfer's run. Koala validates
the request before replying `101 Switching Protocols`; otherwise it returns the
JSON error envelope:

| Status | Code | Meaning |
| --- | --- | --- |
| 400 | `INVALID_ARGUMENT` | Bad path, method or query |
| 404 | `NOT_FOUND` | Unknown transfer |
| 409 | `STALE_RUN` | `runId` is not the transfer's run |
| 409 | `TRANSFER_TERMINAL` | The transfer has already ended |
| 409 | `TRANSFER_ATTACHED` | Another client holds this transfer's stream |
| 409 | `TRANSFER_CHANNEL_LOST` | The worker channel could not be opened |
| 410 | `TRANSFER_EXPIRED` | The transfer's retention has expired |
| 429 | `TRANSFER_BUSY` | Stream or worker capacity is exhausted; retryable |

## Frames

Client frames must be masked, final and unfragmented. Text frames are UTF-8
JSON objects of at most 256 KiB. Every text object has a `kind`:

- **Metadata objects** (`entry`, `manifest`, `ack`, `manifest-ack`, `error`)
  use the strict W04A1 encoding.
- **Content** is a binary frame: transfer offset (u64 BE), entry offset
  (u64 BE), then 1–65 536 bytes, for at most 65 552 bytes in total.

### Roots

A transfer copies either a directory tree or a single file. The guest path
(and the host side the client chooses) names the root.

- **Tree root.** Entries are relative paths beneath the root. The root
  itself has no entry and is published with mode 0755.
- **File root (W04C).** The stream carries exactly one `regular` entry
  with the empty path `""`, its content and the manifest. The empty path
  is valid only as the first and only entry, and only for a regular file;
  otherwise it fails with `TRANSFER_INVALID_PATH`. The file is published
  with its declared mode. A symlink root is `TRANSFER_INVALID_PATH`; a
  FIFO, socket, device or multiply-linked root is
  `TRANSFER_INVALID_ENTRY`.
- **Replacement.** `fail-if-exists` refuses any existing destination.
  `replace` atomically swaps whatever exists for the new root, whatever its
  type.

The first server frame is always:

```json
{"kind":"attached","transferId":"…","direction":"to-guest|from-guest",
 "acknowledgedBytes":0,"acknowledgedEntries":0,
 "openEntryPath":null,"openEntryOffset":null}
```

### To guest

1. The client sends `entry` and `manifest` text frames and binary content in
   W04A1 order: parent-first, with contiguous offsets.
2. The server sends `{"kind":"ack","bytes":…,"entries":…}` whenever durable
   receiver progress changes.
3. The stream ends with `{"kind":"completed","manifestDigest":"sha256:…"}` or
   `{"kind":"error","code":"TRANSFER_…"}`, followed by a normal close (1000).
4. Completion is reported only after the guest agent has published the root
   and acknowledged the manifest.

On reconnect, `attached` carries the resume point: the acknowledged totals
and, when a file is open, its path and in-entry offset. The client continues
from exactly there; any other offset fails the transfer with
`TRANSFER_OFFSET`.

### From guest

1. The server sends `entry`/`manifest` text frames and binary content.
2. The client acknowledges materialized progress with `ack` frames and the
   final root with `{"kind":"manifest-ack","digest":…}`.
3. The server answers with `completed` or `error` and closes.

## Bounds and disconnects

- Client frames are applied one at a time in arrival order. Each content
  push waits for the receiver's credit, at most 4 MiB unacknowledged.
- When 16 client operations are pending, the server stops reading the socket
  and resumes below 8. A fast client is backpressured rather than closed;
  this differs from the execution stream's 1008-at-16 rule. Frames already
  decoded may still arrive, up to 64 pending; beyond that the stream closes
  with 1008.
- From-guest `ack` frames are coalesced. Only the latest progress is
  recorded.
- A client whose socket stays unwritable for 5 s is closed with 1008.
- A malformed or out-of-order frame fails the transfer durably
  (`TRANSFER_PROTOCOL`, `TRANSFER_OFFSET`, `TRANSFER_CHECKSUM`, …). The error
  is reported on the stream.
- On a to-guest disconnect, the transfer is kept for a resuming reattach. If
  no stream attaches within 120 s and the transfer is still `streaming`, it
  fails with `TRANSFER_CHANNEL_LOST` and the guest removes its staging
  (S04A2B2); a `committing` one settles with the guest. On a from-guest
  disconnect, the transfer fails with `TRANSFER_CHANNEL_LOST`; v1 has no
  from-guest resume.
- The server holds at most one attachment per transfer and 8 transfer streams
  in total, independent of execution streams.

## Manager restart

When a manager stops while transfers are in flight, its replacement settles
them before it serves:

- A to-guest transfer that was `committing` is reconciled with the guest.
  The guest proves publication by finding its prepared root at the
  destination. The transfer then reports `completed` with the manifest
  digest, or `failed` with `TRANSFER_INTERRUPTED` if nothing was published.
  Status therefore always matches the guest destination.
- Every other in-flight transfer fails with `TRANSFER_INTERRUPTED`.
- From-guest outcomes on the host are reported by the client's own helper.
  The server never reports completion without the client's exact
  `manifest-ack`.
