# Worker execution stream protocol v1

Status: frozen W02A manager/worker data-channel contract. It is carried only on
the owner-mode `stream.sock` Unix socket inherited by the worker as descriptor
10 (`stream-listener`). Lifecycle control and execution start/query use their
existing separate sockets.

Each connection begins with one 4-byte unsigned big-endian length and a canonical
JSON `stream-attach` body. The body is limited to 1 MiB and contains exactly:
`schemaVersion`, `type`, `runId`, `executionId`, nullable `afterSequence`,
`wantsWrite`, `nonce`, and `proof`. The HMAC-SHA256 input is:

```text
stream-v1\nattach\n<run-id>\n<execution-id>\n<cursor-or-null>\n<0-or-1>\n<nonce>
```

The worker verifies the peer UID, run and execution identity, one-use lowercase
hex nonce and proof before reserving a subscriber. It replies with one framed
canonical JSON `stream-attached` object containing the worker protocol 1.2,
worker/run/subscriber/execution identities, mode, writer grant, nonce and proof.
The response proof binds those values using the same field order prefixed by
`stream-v1\nresponse`. Authentication failure has no execution side effect.

After attach, every length-prefixed body uses this strict binary grammar. All
integers are unsigned big-endian. Version is `0x01`; unknown versions, types,
lengths, channel values and signal values close that session.

| Direction | Type | Body after version/type |
| --- | ---: | --- |
| Client `poll` | `0x01` | empty |
| Client `input` | `0x02` | channel `0x00` (stdin), then 1–65,536 bytes |
| Client `stdin_eof` | `0x03` | empty |
| Client `resize` | `0x04` | columns u16, rows u16; each 1–4096 |
| Client `signal` | `0x05` | `INT=1`, `TERM=2`, `HUP=3`, or `QUIT=4` |
| Client `detach` | `0x06` | empty |
| Server `output` | `0x81` | sequence u64, channel byte, 1–65,536 bytes |
| Server `gap` | `0x82` | first missing u64, last missing u64 |
| Server `result` | `0x83` | canonical `WorkerExecutionStatus` JSON |
| Server `ack` | `0x84` | acknowledged client type byte |

Pipe output channels are stdout `0x01` and stderr `0x02`; PTY output is `0x03`.
A poll returns up to 256 events and 4 MiB of payload, followed by a poll ack.
Frames keep their per-execution sequence order and terminal result follows all
available output. Eviction produces one exact gap before retained output.

One subscriber may hold the stdin writer lease; read-only subscribers can poll
concurrently. Detach or disconnect releases the lease without EOF, signal or
cancellation. Input is delivered once and never replayed. EOF is irreversible
and idempotent for its writer connection. Resize is PTY-only and token-bucket
limited to 10 per second with burst 10. Signals target only the attached
execution UUID.

The shared retained ring holds at most 4 MiB and 4,096 frames per execution, so
slow subscribers do not copy or backpressure output. Worker limits are eight
subscribers per execution and 32 per VM. The manager enforces the 64-per-user
aggregate across workers. A worker accepts at most 64 concurrent authenticated
or authenticating stream sessions so stalled same-UID clients cannot exhaust
unbounded resources.
