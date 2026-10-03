# Execution WebSocket protocol v1

Status: frozen W02B local client/manager stream contract. The endpoint is
`GET /v1/executions/{executionId}/attach` on Koala's owner-only Unix socket.
It is never exposed on TCP. The accepted Unix peer UID is authenticated before
HTTP parsing or route handling; headers, cookies and origins are not credentials.

The request must be an HTTP/1.1 WebSocket upgrade with RFC 6455 version 13,
exactly one valid key, no extension and no subprotocol. Its query contains
exactly:

| Name | Meaning |
| --- | --- |
| `runId` | Required current run identity for the durable execution |
| `write` | Required `true` for the sole stdin writer, or `false` for read-only |
| `cursor` | Optional last output sequence received, as an unsigned 64-bit integer |

Koala validates the execution, run and worker stream reservation before replying
with `101 Switching Protocols`. Invalid requests use the normal JSON error
envelope and an HTTP `400`, `404`, `409` or `429` response without upgrading.

Client frames are masked, final and unfragmented. RSV bits, extensions and
continuation frames are forbidden. Text frames are UTF-8 JSON objects no larger
than 256 KiB. Binary frames are one stdin channel byte `0x00` followed by 1 to
65,536 bytes. The accepted text objects contain exactly these fields:

| `type` | Additional fields |
| --- | --- |
| `stdin_eof` | none |
| `resize` | `columns` and `rows`, integers from 1 through 4096 |
| `signal` | `signal`: `interrupt`, `terminate`, `hangup`, or `quit` |
| `detach` | none |

Server binary frames contain an output channel byte, an unsigned 64-bit
big-endian sequence, then 1 to 65,536 bytes. Channels are stdout `0x01`, stderr
`0x02` and PTY `0x03`. Server text frames are canonical UTF-8 JSON:

| `type` | Fields |
| --- | --- |
| `attached` | `executionId`, `mode` (`pipes` or `pty`), `write` |
| `gap` | inclusive missing sequence range `from` and `through` |
| `execution_result` | durable-compatible worker result object in `result` |
| `error` | stable error details when an in-band failure can be reported |

Ping, pong and close control payloads are limited to 125 bytes. Close reasons
must be valid UTF-8 and close codes must be RFC-valid. Protocol errors close with
1002, invalid text with 1007, oversized messages with 1009, and internal stream
failures with 1011. A connection that remains unwritable for five seconds closes
with 1008. At most 16 client operations are pending per session and only one
worker poll is active.

Disconnect and `detach` release the worker reservation without sending EOF,
signalling or cancelling the execution. Reattach may replay retained output
after `cursor`; an expired range is reported by `gap`. Input is never replayed.
