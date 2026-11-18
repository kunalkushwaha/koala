# Koala local API and CLI contract

**Status:** frozen v0.1 semantic contract accompanying the
[architecture design](design.md). The machine-readable
[OpenAPI 3.1 document](contracts/openapi.json), component schemas and compatibility
fixtures are the F10 implementation baseline. C02 implements the private
Unix-socket HTTP transport, strict request routing, `/v1/system`, and durable
operation read/cancel infrastructure. The remaining resource and stream sections
specify behavior for their owning implementation tasks.

## Transport and access

Serve HTTP/1.1 over a user-private Unix-domain socket. The socket path is discovered through a stable CLI/runtime-directory convention and may be overridden explicitly. Its directory is mode `0700`, the socket is `0600`, and the server checks peer UID. Never listen on TCP or expose this API to a guest in v0.1. No browser cookies, browser-oriented endpoints, or unauthenticated localhost service are involved.

Use UTF-8 JSON for control messages. Reject duplicate keys and unknown request fields to catch misspelled security settings. Future clients use capability negotiation before sending new fields; response readers must tolerate unknown additive fields. Require `Content-Type: application/json` for JSON bodies. IDs are opaque UUIDs, times are UTC RFC 3339, sizes are explicit integers with units in field names, and command arguments are arrays.

The API major is `/v1`. `GET /v1/system` reports API version, server build, supported macOS/architecture, runtime bundle versions, and capabilities. Feature availability must not be inferred from an operating-system version alone. Future SDKs call this API; guest-agent RPC and internal worker IPC have separate versions and must not leak through public models.

Proposed protocol budgets: 1 MiB control body, 64 KiB individual binary I/O chunk, 256 KiB maximum text stream frame, 4 MiB pending buffer per active session, and bounded per-user/per-VM session counts. File content uses streaming endpoints rather than JSON/base64 bodies. Admission errors are explicit when connection or buffer budgets are exhausted. The implementation must bound decompressed size as well as wire size if compression is ever introduced; compression is disabled initially.

## Resources

| Resource | Identity and lifetime |
| --- | --- |
| VM | UUID plus unique user-visible name; persists until removed |
| Run | New UUID for every actual boot attempt; separates stale events and worker identities |
| Execution | UUID for the primary process or an `exec` session; result survives VM cleanup for its retention window |
| Operation | UUID for an asynchronous mutation; persisted before side effects |
| Image | Resolved manifest digest plus platform; tag is a user input, not stable identity |
| Volume | UUID/name and fixed capacity; survives VM deletion |
| Grant | Explicit typed permission attached to a VM specification generation |
| Secret | Name and opaque host credential reference; APIs never return its stored value |

## VM specification

Example of a proposed persistent OCI service. Values are examples, not tuned recommendations. This service explicitly receives one host directory, one volume, and one localhost port mapping; it receives no secrets or local-network grants.

```json
{
  "name": "web-dev",
  "mode": "service",
  "profile": "lean",
  "image": {
    "kind": "oci",
    "reference": "docker.io/library/nginx:stable",
    "platform": "linux/arm64"
  },
  "resources": {
    "vcpus": 2,
    "memoryMiB": 512,
    "diskMiB": 8192
  },
  "process": {
    "environment": {},
    "terminal": false
  },
  "network": {
    "internet": true,
    "allow": [],
    "publish": [
      {"protocol": "tcp", "hostAddress": "127.0.0.1", "hostPort": 8080, "guestPort": 80}
    ]
  },
  "shares": [
    {"source": "/Users/developer/project/public", "destination": "/usr/share/nginx/html", "readOnly": true}
  ],
  "volumes": [
    {"name": "web-cache", "destination": "/var/cache/nginx", "readOnly": false}
  ],
  "secrets": [],
  "labels": {"project": "example"}
}
```

`mode` is one of `job`, `service`, or `environment` in both API and CLI. Service and environment modes are persistent. The image kind is `oci` or `catalog`; a catalog reference resolves to a signed, versioned Koala profile and its immutable artifacts. Only `linux/arm64` is accepted initially. `process` fields omitted by the request use image defaults. An environment accepts later executions without automatically launching the OCI entrypoint.

`profile` is `lean` or `full`, independently of mode. Raw OCI images default to lean; a catalog entry supplies its profile when omitted. An explicit profile must be supported by the selected artifact, otherwise return `IMAGE_INCOMPATIBLE`. Omitted resources use the selected defaults for the resolved profile: lean is 1 vCPU, 256 MiB RAM and 1024 MiB disk; full is 2 vCPU, 1024 MiB RAM and 8192 MiB disk. A supplied resource object must contain all three values. Full provides systemd and a tested Docker Engine; lean provides direct workload supervision without those capabilities. Inspect/export always includes the resolved profile and resources. Profile is immutable for an existing VM in v0.1; runtime updates must remain compatible with it. See [guest profiles](design.md#guest-profiles).

An optional `runtime` object on creation selects `bundleDigest`; omission selects a compatible signed bundle from the chosen catalog/runtime profile. Inspect/export includes the resolved bundle digest and profile identity. `PUT /spec` must retain that runtime identity and the creation-time mode/cleanup policy; `POST /runtime-updates` accepts `{"bundleDigest":"sha256:<digest>"}` and performs compatibility checks before committing a new spec generation. The same operation can select the retained previous bundle for rollback. Base-image replacement remains unsupported on an existing writable layer.

Optional process fields are `entrypoint`, `arguments`, `environment`, `workingDirectory`, `user`, `terminal`, and `timeoutSeconds`. Missing `entrypoint`/`arguments` inherits image values; an explicitly empty entrypoint clears it, and a resulting empty command is invalid for job/service mode. Merge environment overrides by exact key. Never interpolate environment values or expand a shell command on the host. `timeoutSeconds: null` means no execution deadline; positive values establish a host-managed deadline.

An omitted `process` object means no process overrides. An omitted `network`
object, or omitted members within it, enables outbound internet with no local
grants or published ports. Omitted shares, volumes, secrets and labels normalize
to empty collections. Explicit empty values remain explicit where process
inheritance distinguishes them.

Each `publish` entry names `protocol`, `hostPort` (0 lets the kernel choose)
and `guestPort`. `hostAddress` is a numeric literal and defaults to
`127.0.0.1`; `scope` defaults to `loopback`. `::1` binds the IPv6 loopback
only. Any other address, including the wildcard `0.0.0.0`, requires an
explicit `"scope": "lan"`. Link-local, multicast, reserved and non-loopback
IPv6 addresses are refused, as are two entries that would contend for one host
port. The stored spec shows the resolved address and scope. Every listener is
bound before the VM is reported ready: a port collision fails the start and
leaves no listener. Inspect shows the actual bound ports. Publication grants
the guest no outbound access.

`readOnly` is required on share and volume attachments. Host shares require canonical absolute paths and explicit grants. Guest destinations must be absolute and may not shadow reserved init/control mounts. Reject duplicate or overlapping mount destinations where semantics would be ambiguous. A VM's `diskMiB` covers its private writable disk; named volumes and host shares are accounted separately.

Possible network grants are:

```json
[
  {"kind": "host-service", "address": "127.0.0.1", "protocol": "tcp", "ports": [5432]},
  {"kind": "lan", "cidr": "192.168.1.20/32", "protocol": "tcp", "ports": [443]},
  {"kind": "broker", "name": "anthropic", "policy": "anthropic-main", "limits": {"requestsPerMinute": 30}}
]
```

A `broker` grant (B01A2) gives the guest `NAME.broker.koala.internal` on TCP port 80, plain HTTP that never leaves the host. The network helper passes each connection to `koala-broker` over a channel the manager binds to the VM and run, so no host port is involved and nothing in the request identifies the VM. The broker adds the credential named by policy `policy` on the host. `name` follows `[A-Za-z0-9][A-Za-z0-9._-]{0,63}` and is unique per VM, and a VM may have at most 8 broker grants. Optional `limits` (`requestsPerMinute`, `concurrency`, `responseMiB`, `timeoutSeconds`, `idleSeconds`) may only tighten the policy's per-VM limits. A broker grant works with `internet: false`. Other ports and UDP to a broker alias are denied.

These examples are separate from the VM example above. Host-service grants map to controlled aliases rather than relying on the guest's loopback address. Peer-VM destinations are blocked and `vm-service` grants are rejected as unsupported in v0.1. Internet disablement does not erase explicit local grants. GPU grants are also rejected as unsupported, not accepted as no-ops.

`GET /v1/vms/{id}` reports the VM's network in `network`:

- `aliases`: the host-service aliases the guest sees, derived from the spec. A spec the compiler refuses, or a stored spec today's parser refuses (a public-suffix domain grant in a VM made before Koala refused them, say), reports `policyError` (`pointer`, `reason`) instead.
- `brokers`: present only with broker grants. One entry per grant: `name` (`NAME.broker.koala.internal`), `grant`, `guestAddress`, `port` (80), `policy` and `limits`.
- `attached`: true only while the live run has a network session in the running manager.
- `published`: while `attached`, the bound listeners (`protocol`, `scope`, `hostAddress`, `hostPort`, `guestPort`). A requested port `0` is shown as the port the host actually bound. Otherwise `published` is `[]`.

A helper loss marks the VM `Degraded`, closes its listeners and reports `attached: false` (the human `koala inspect` view says `not listening`). Restarting the VM restores networking. After a manager restart, the manager rebuilds each running VM's network ([C09F1](tasks/C09F1.md)): the VM stays `Running`, `attached` is true again and published ports keep their host ports. Only a failed rebuild leaves it `Degraded`.

Secret entries name an existing secret and a guest destination, for example `{"name":"build-token","destination":"/run/secrets/build-token","mode":"file"}`. Environment mode additionally names the variable. Secret values never appear in a VM response. API input for a secret value is a bounded binary stream from the trusted host client to Keychain, without request-body logging.

### Host broker integration without guest secrets

For an agent that must not receive credentials, use `secrets: []`, no credential-bearing host shares, and a grant to a dedicated host broker endpoint. `network.internet` may be false while that grant remains active. The guest calls the application's broker API; it never calls Koala's manager API to obtain a secret value. A host application can independently call the agent's explicitly published localhost port to submit tasks and receive results.

Example application-level request to a developer-supplied broker, **not a Koala control endpoint**:

```json
{
  "operation": "model.generate",
  "requestId": "00000000-0000-4000-8000-000000000040",
  "input": {"messages": [{"role": "user", "content": "Explain this build failure."}]}
}
```

There is no provider key, arbitrary upstream URL, or authoritative VM identity in this message. The broker's host configuration determines the provider, allowed model/operations, credentials, quotas and destination. Any VM identity used for authorization comes from a dedicated endpoint or a trusted host adapter, not from request fields. Broker-protocol schemas and provider adapters are outside the initial Koala API scope; the [design's broker section](design.md#agents-with-no-credentials-inside-the-vm) explains the security and integration boundaries.

## Endpoint contract

Responses use `200` for reads/completed updates, `201` for synchronous resource creation, `202` plus `Location` for asynchronous work, and `204` for completed no-body deletions. List responses contain `items` and an opaque `nextCursor`; sort order and page limits are stable within the server contract.

| Method and path | Purpose and completion semantics |
| --- | --- |
| `GET /v1/system` | Versions, capabilities, global admission and pressure summary, and retention: `retention.auditHours` (audit events) and `retention.completedLogHours` (completed runs' log segments), since W08D1 |
| `GET /v1/system/status` | W18: computed per request and read-only. `version` is the manager's release, from its `versions/<v>/` install path, or `dev`; `/v1/system` has it too. `admission`: `acceptingNewVMs`, `reason` (the words a refused start uses), `runningVMs`, `memory` (`physicalBytes`, `hostReserveBytes`, `reservedBytes`, `availableBytes` = physical − reserve − reserved, `pressure`, `pressureSource`, `leanOverheadBytes`, `fullOverheadBytes`) and `disk` (`capacityBytes`, `freeBytes`, `hostReserveBytes`, `promisedBytes`, `availableBytes` = free − reserve − promised), or `{available: false, reason}` when the host can't be measured. `auditCopy`: `destination`, `behind` (rows not yet copied), `droppedLines` (Linux; `null` on macOS, whose log reports no failures) |
| `POST /v1/images/pull` | Resolve/verify/prepare an image; returns operation |
| `GET /v1/images` | List cached image records and reference/lease status |
| `POST /v1/images/prune` | Remove unreferenced cached content; returns operation and bytes actually reclaimed |
| `POST /v1/registry-logins` | Accept registry/username metadata; return an owner-bound, single-use credential upload ID with 60-second expiry |
| `PUT /v1/credential-uploads/{id}` | Bounded binary credential upload; store in Keychain and return registry-login metadata only |
| `GET /v1/credential-uploads/{id}` | Owner-bound upload status and metadata-only result for recovery after a lost receipt |
| `DELETE /v1/registry-logins/{registryId}` | Forget host credential; does not revoke an already issued registry token |
| `POST /v1/vms` | Create definition and prepare storage without booting; returns operation with resulting VM ID |
| `POST /v1/jobs` | Convenience transaction: create job VM, boot, start primary execution; returns operation resolving to VM/execution IDs |
| `GET /v1/vms` | List observed state, active operation, spec generation, mode and current run ID; no desired-state field |
| `GET /v1/vms/{id}` | Inspect spec, digests, grants, resources, actual state, degradation and last result |
| `PUT /v1/vms/{id}/spec` | Replace stopped VM spec with generation precondition; base image immutable; runtime changes use the dedicated operation |
| `POST /v1/vms/{id}/runtime-updates` | Select verified compatible runtime digest on a stopped VM with generation precondition; returns operation; preserve previous digest for explicit rollback through the same endpoint |
| `POST /v1/vms/{id}/start` | Boot and wait for agent readiness; start primary process if job/service; returns operation |
| `POST /v1/vms/{id}/stop` | Graceful or force stop; returns operation only complete after termination is confirmed |
| `DELETE /v1/vms/{id}` | Remove stopped VM; optional explicit force for running VM; never delete named volumes; returns operation |
| `GET /v1/vms/{id}/stats` | What a VM reserves and uses ([Stats](#stats), W17): the manager's reservations for the live run (`host`, provenance `manager-reservations`), what the host observes (`usage`) and what the guest reports (`guest`, untrusted). `host` and `usage` are null without a live run |
| `GET /v1/stats` | `{sampledAt, vms}`: the same view for every VM with a live run, by name (W17A) |
| `POST /v1/vms/{id}/executions` | Start additional guest command in a running VM; returns execution ID |
| `GET /v1/executions/{id}` | Status and terminal result, independent of disposable VM retention |
| `POST /v1/executions/{id}/cancel` | Bounded cancellation and potential VM-stop escalation; returns operation |
| `GET /v1/executions/{id}/attach` | WebSocket upgrade for stdin/stdout/stderr/PTY and session events |
| `GET /v1/vms/{id}/logs` | Paginated logs; `follow=true` streams with sequence cursors and gap markers |
| `GET /v1/vms/{id}/console` | Read-only serial output over the same bounded stream contract; require expected run ID; works before guest-agent readiness. Until this route is served, `koala console` reads the same serial ring through `GET /v1/vms/{id}/logs` with the serial source (W08B1) |
| `POST /v1/vms/{id}/file-transfers` | Authorize transfer direction/path/limits; return transfer ID and stream endpoint |
| `GET /v1/file-transfers/{id}/stream` | WebSocket for bounded file chunks and entry metadata; completion and cancellation are explicit |
| `GET /v1/file-transfers/{id}` | Transfer progress and terminal result after stream disconnection |
| `POST /v1/file-transfers/{id}/cancel` | Cancel transfer and clean transfer-owned temporary files |
| `POST /v1/volumes` | Create named fixed-capacity volume; returns operation |
| `GET /v1/volumes` | Capacity, attachments and lease state |
| `DELETE /v1/volumes/{id}` | Explicit delete; reject any attachment/lease, including stopped VM references |
| `POST /v1/secrets/{name}` | Dedicated bounded binary secret-value upload; metadata-only response |
| `GET /v1/secrets/{name}` | Existence, version and update time only; never the value |
| `DELETE /v1/secrets/{name}` | Remove future availability; cannot retract previously injected guest copies |
| `POST /v1/broker/credentials/{name}` | Bounded binary key upload for `koala-broker`, which writes its own Keychain item; metadata-only response (B01A2b) |
| `GET /v1/broker/credentials/{name}` | `name` and `exists` only; never the value |
| `DELETE /v1/broker/credentials/{name}` | Delete the broker's Keychain item |
| `PUT /v1/broker/policies/{name}` | A policy document (JSON, at most 64 KiB), validated by the broker's parser, stored mode 0600 and pushed; a replaced policy cancels its in-flight requests (B01A2c) |
| `GET /v1/broker/policies` | `policies`: `name`, `disabled`, `error` for an invalid file, and `template` (`name`, `version`, `groups`) for a policy made from a template (B01B1); `credential`, the credential it uses; while the broker runs, `loaded` and, when not loaded, `reason` (B01A2b2) |
| `POST /v1/broker/check` | Read every policy's credential again, starting the broker if needed (macOS may ask whether `koala-broker` may use one), then answer as `GET /v1/broker/policies` with `loaded` and `reason` filled (B01A2b2) |
| `GET /v1/broker/policies/{name}` | The stored policy document |
| `GET /v1/broker/policies/{name}/refusals` | The requests the running broker refused under the policy (`not_allowed`, `query_not_allowed`, `field_not_allowed`), kept in its memory only: method, path, query parameter names, a pinned field's refused value, counts and times since `since`. `running: false` when the broker isn't running; reading doesn't start it (B01F2) |
| `DELETE /v1/broker/policies/{name}` | Remove; VMs using it lose access at once |
| `POST /v1/broker/policies/{name}/disable` | Disable, cancelling in-flight requests; persists across restarts |
| `POST /v1/broker/policies/{name}/enable` | Enable; persists across restarts |
| `GET /v1/broker/status` | Per-VM, per-grant request counters; no content |
| `GET /v1/operations/{id}` | Durable progress, result resource IDs or structured error |
| `POST /v1/operations/{id}/cancel` | Request cancellation at a safe boundary; already committed work is reported |
| `GET /v1/events` | SSE events; resume by cursor/Last-Event-ID |

Registry login is a JSON metadata handshake followed by a binary credential upload; never encode the credential into the path/query. A credential upload ID is bound to the host user and requested registry, expires after 60 seconds, and permits at most 64 KiB. Its successful result is retained for idempotent retries without returning secret bytes. Public registry URLs do not imply that credentials may be forwarded across unrelated origins.

A successful `image.pull` operation result pins the normalized reference,
manifest/config/layer digests, `linux/arm64` platform and compressed byte count.
Once preparation is enabled it also contains `prepared.cacheKey`,
`artifactDigest`, logical and allocated bytes, `builderVersion` and
`formatVersion`; success means both verified OCI provenance and the immutable
ext4 artifact are durable. Offline resolution rehashes both stores. A successful
`image.prune` result contains `artifactsRemoved` and
`allocatedBytesReclaimed`, where reclaimed bytes use the host allocation count
instead of sparse logical capacity. Operation, VM/run and rollback references
make an artifact ineligible for pruning.

S04A2B1: a pull whose image helper ends without a decision about the image (a
crash, a signal, an unexpected exit status, no result, or its own I/O
failure) fails with `IMAGE_PREPARATION_FAILED` and `result.reason`; only the
helper's own refusal of the image is `IMAGE_INCOMPATIBLE`. A pull or prune
interrupted by a manager restart fails at startup with
`IMAGE_PULL_INTERRUPTED` or `IMAGE_PRUNE_INTERRUPTED` and a reason, so a
keyed retry returns that failure; a new request starts afresh and reuses
verified content.

`Idempotency-Key` is optional. The CLI generates and preserves it for retryable mutations; SDKs should do the same. With no key, each accepted request is a new operation and callers must not automatically retry an uncertain job submission or command start. A supplied key covers the complete operation, including job creation through primary execution. Return an operation ID before long-running work and expose the original receipt on a keyed retry.

Require `If-Match` for replacement of a spec/network policy and for runtime updates, where a stale client could overwrite permissions or configuration. It is optional for lifecycle actions such as start, stop, cancel and remove. If supplied, check it; otherwise serialize the action against the current observed state under the VM operation lock. Starting an already running VM returns its current run instead of booting another worker. Conflicting transitions return `CONFLICT` with current state/generation.

Execution, console and file-transfer creation require the expected `runId`; reject requests referring to a previous boot rather than acting on a replacement guest. There is exactly one writable configuration generation: `specGeneration`, covering network, resources, mounts and runtime selection. `bootSpecGeneration` and `appliedNetworkSpecGeneration` are read-only observations pointing to versions of that same spec. A host-route revision is a separate environmental observation, not a policy version or source of user permissions.

All user network-policy edits use `PUT /spec` on a stopped VM and take effect at the next explicit start. There is no separate network mutation endpoint in v0.1. Boot and network observations refer to the same spec snapshot for the entire run. To revoke access immediately, stop the VM before editing its policy; a spec write alone never terminates active flows. Host route/VPN reclassification remains active during the run and closes newly denied flows without expanding user permissions.

Retain supplied idempotency keys for 24 hours after terminal completion; never evict pending records. The same key with a different request returns `IDEMPOTENCY_CONFLICT`. Clients must not assume exactly-once behavior beyond that window. Do not accept idempotency keys on raw secret/credential uploads. Registry credential upload IDs are single-use, with queryable metadata after a lost receipt. Named secret uploads atomically replace a Keychain value and return a new metadata version; an uncertain caller may inspect metadata or deliberately replace it again, never query secret bytes. Never persist credential payloads or payload hashes. This removes the secret-keyed-digest subsystem from v0.1.

## Operation and execution results

Example asynchronous receipt:

```json
{
  "operationId": "00000000-0000-4000-8000-000000000010",
  "state": "pending",
  "kind": "vm.start",
  "resourceId": "00000000-0000-4000-8000-000000000001"
}
```

Operation states are `pending`, `running`, `succeeded`, `failed`, and `cancelled`. An operation result can include `vmId`, `runId`, `executionId`, or reclaimed bytes. Progress stages are informative and may grow additively; clients rely on terminal state and result fields. Cancelling creation after storage was committed reports what was created and whether compensating deletion completed. VM states are `Creating`, `Stopped`, `Starting`, `Running`, `Degraded`, `Stopping`, `TerminationUnknown`, `Failed`, `Deleting`, and `Deleted`. A failed operation need not imply VM termination: expose its observed state and cleanup progress separately. Job cleanup is automatic after confirmed termination, including failed starts and cancellation; uncertainty retains leases and blocks reuse.

`POST /v1/jobs` accepts a VM spec whose mode is `job`. Its `202` receipt fixes
the outer operation, VM, run and primary-execution identities before preparation
begins:

```json
{
  "operationId": "00000000-0000-4000-8000-000000000030",
  "vmId": "00000000-0000-4000-8000-000000000031",
  "runId": "00000000-0000-4000-8000-000000000032",
  "executionId": "00000000-0000-4000-8000-000000000033",
  "state": "pending",
  "checkpoint": "accepted",
  "replayed": false
}
```

The outer `job.run` operation always carries a versioned result with those same
identities. `vmState`, `executionState`, `executionReason`, and `cleanupState`
are present as strings or explicit nulls. `infrastructureState` distinguishes
ordinary progress, termination uncertainty, cleanup retry and terminal
completion. A workload's nonzero exit or signal remains execution evidence and
does not by itself fail the outer operation. Preparation, boot and guest process
start failures fail the outer operation only after cleanup is durably complete.
While termination or cleanup is uncertain, the operation remains running and is
resumed from its SQLite checkpoint after manager restart.

```json
{
  "schemaVersion": 1,
  "vmId": "00000000-0000-4000-8000-000000000031",
  "runId": "00000000-0000-4000-8000-000000000032",
  "executionId": "00000000-0000-4000-8000-000000000033",
  "vmState": "Deleted",
  "executionState": "completed",
  "executionReason": "exited",
  "cleanupState": "done",
  "infrastructureState": "completed"
}
```

Example terminal execution result:

```json
{
  "executionId": "00000000-0000-4000-8000-000000000020",
  "vmId": "00000000-0000-4000-8000-000000000001",
  "runId": "00000000-0000-4000-8000-000000000002",
  "state": "completed",
  "reason": "exited",
  "exitCode": 0,
  "signal": null,
  "startedAt": "2026-10-02T01:00:00Z",
  "finishedAt": "2026-10-02T01:00:02Z",
  "logsTruncated": false,
  "vmStoppedForEnforcement": false
}
```

For `timed_out`, `cancelled`, or `lost`, preserve an observed exit code only if actually received and label the reason independently. Missing observations remain null. A successful API call that observes a command exiting nonzero is not an API error. A guest agent failing to start a process is `EXEC_START_FAILED`, not a fabricated workload exit status. An execution the manager accepted but never delivered to its VM (the manager stopped in between) ends `failed` with reason `start_failed` once the manager is back, and is never started later; a deadline or a cancel of such an execution ends it without stopping the VM. A job's primary execution in that state is delivered instead, because the job is still waiting for it (C14).

### Audit events

`GET /v1/events` sends one SSE event per audit row: `event:` is the kind,
`data:` a JSON object with `sequence`, `id`, `recordedAt`, `kind`, and any of
`vmId`, `runId`, `operationId`, `executionId`, `transition`, `errorCode`,
`grantDigest` and `count`. Every field has a closed grammar: no free text,
guest bytes or credential values.

| Kind | Meaning |
| --- | --- |
| `vm.created`, `vm.deleted` | A VM was created or removed. Since W08D2, `vm.created` carries `grantDigest`: the authority digest of its spec |
| `spec.updated` | A stopped VM's spec was replaced (W08D2). `grantDigest`: the new authority digest; `count`: the new spec generation; `transition`: `grants-changed` or `grants-unchanged`. The previous digest is the operation result's `previousAuthorityDigest` |
| `vm.started`, `vm.stopped`, `vm.failed`, `vm.degraded`, `vm.termination-unknown` | Lifecycle |
| `network.attached` | A run's network session started; `grantDigest`: the compiled policy's digest, `count`: published listeners |
| `flow.denied` | The network helper refused connections (W08D3). `transition`: `<protocol>.<port>.<reason>` (protocol `tcp`, `udp`, `dns` or `other`; `reason` the destination class, such as `host-address`, `prohibited-prefix`, `non-global-unicast`, `internet-disabled`); `count`: the denials it covers. At most one row per run and reason a minute, plus one when the session closes; every denial is counted |
| `execution.terminal` | An execution ended; `transition`: how, `count`: exit code or signal |
| `operation.failed`, `cleanup.completed` | Operations |
| `log.dropped`, `log.evicted`, `log.quota-exhausted`, `log.recovered` | Log spool accounting |

The **authority digest** (W08D2) is `sha256:` of the canonical JSON (sorted
keys) of the stored spec's `network`, `shares`, `volumes` and `secrets`
(`null` when absent). It changes with any grant, and not with resources, the
process or labels. `vm.create` and `vm.spec` operation results carry it as
`authorityDigest`.

Audit rows are kept for `retention.auditHours` (W08D1). Since W08D4 the
manager also copies each row to the unified log (subsystem `dev.koala`,
category `audit`) on macOS, and to syslog (identifier `koala-audit`, collected by the journal) on Linux.

### Stats

`GET /v1/vms/{id}/stats` (W09A2A, W17) keeps each figure with its source, and
never adds figures from different sources together. Counters are cumulative:
the API keeps nothing between requests, and a rate (CPU %) is the difference
between two samples of the same `currentRunId`, divided by the time between
their `sampledAt`.

| Key | Source | Contents |
| --- | --- | --- |
| `provenance`, `host` | The manager's admission | `manager-reservations`: `mode`, `startedAt`, `guestMemoryBytes`, `hostOverheadBytes`, `diskGrowthBytes` set aside for the live run |
| `usage.processes` | Host-observed | Koala's own processes for the run: `footprintBytes`, `cpuNanoseconds` (user + system), and `members` (`worker`, `network-helper`; on Linux also `network-device`, the run's `koala-net --vhost-user`). A process is measured only while its start identity matches the one recorded. On Linux, `worker` and `network-helper` include their supervisors (`koala-confine`), and `footprintBytes` is private memory (`RssAnon + VmSwap`), so the guest pages these processes map aren't counted here. `excludes` names what isn't counted: the VM's own memory and CPU, held by Apple's Virtualization process on macOS, and by Cloud Hypervisor and `virtiofsd` on Linux (see `usage.vm`). `available: false` with a `reason` when nothing could be measured |
| `usage.vm` | Host-observed, Linux only | The VM's own processes: `memoryBytes` (Cloud Hypervisor's resident memory, the guest's included, plus `virtiofsd`'s private memory), `cpuNanoseconds` (the vCPUs included), and `members` (`hypervisor`, `file-share`, and `other` for any other process under the worker). Absent on macOS, where Apple's Virtualization process isn't measured. `available: false` with a `reason` when nothing could be measured |
| `usage.disks` | Host-observed | The writable disk and attached volumes: `role`, `name` (volumes), `logicalBytes`, `allocatedBytes` (the file's blocks; a writable disk shares blocks with its image, so these aren't unique space and aren't summed across VMs) |
| `usage.network` | koala-net | `activeFlows`, `openedFlows`, `closedFlows`, `deniedFlows`, and the guest NIC's totals `guestSentBytes`, `guestReceivedBytes`, `guestSentPackets`, `guestReceivedPackets` (every frame at the virtual NIC, headers, ARP and DNS included; reported every 5 s while they change). `available: false` without a network session |
| `guest` | The guest (untrusted) | `provenance: "guest-reported"`, `trusted: false`, `scope` "the workload's cgroup": `memoryBytes`, `memoryLimitBytes` (absent when unlimited), `cpuMicroseconds`, `processes` and the guest's own `sampledAt`. A guest that doesn't answer within 2 s, or a worker that can't be asked, gives `available: false` and a `reason` |

The guest's figures come from vminitd through the worker's `statistics`
control operation (W17B, [worker-ipc.schema.json](contracts/schemas/worker-ipc.schema.json)):
only process, memory and CPU figures are asked for, so no guest-chosen text
reaches the manager. A VM started before an upgrade keeps its older worker,
which doesn't know the operation; restart the VM for guest figures.

## Errors and compatibility

```json
{
  "error": {
    "code": "RESOURCE_EXHAUSTED",
    "message": "Insufficient unreserved memory to start this VM.",
    "retryable": true,
    "requestId": "00000000-0000-4000-8000-000000000030",
    "details": {"resource": "memory", "requestedMiB": 512}
  }
}
```

| HTTP status | Stable error families |
| --- | --- |
| `400` | `INVALID_ARGUMENT`, `INVALID_SPEC`, `INVALID_FRAME` |
| `401/403` | `UNAUTHORIZED_PEER`, `PERMISSION_DENIED`, `GRANT_REQUIRED`, `KEYCHAIN_ACCESS_DENIED` |
| `404` | `NOT_FOUND` |
| `409/412` | `CONFLICT`, `INVALID_STATE`, `STALE_GENERATION`, `RESOURCE_BUSY`, `IDEMPOTENCY_CONFLICT` |
| `410` | `RETENTION_EXPIRED`, `EVENT_CURSOR_EXPIRED` |
| `413` | `PAYLOAD_TOO_LARGE` |
| `422` | `UNSUPPORTED_ARCHITECTURE`, `UNSUPPORTED_CAPABILITY`, `IMAGE_INCOMPATIBLE` |
| `429` | `RESOURCE_EXHAUSTED`, `RATE_LIMITED` |
| `500/502/503/504` | `INTERNAL`, `GUEST_UNAVAILABLE`, `WORKER_FAILED`, `DEADLINE_EXCEEDED`, `KEYCHAIN_APPROVAL_PENDING` |

A failed operation's result carries its own `code`. For runtime bundles and catalog entries these are:
- `RUNTIME_NOT_FOUND`: no installed bundle has that digest.
- `RUNTIME_CORRUPT`: an installed bundle's files no longer match its signed manifest. Reinstall the runtime.
- `RUNTIME_UNTRUSTED`: the bundle is not signed by a trusted release key.
- `RUNTIME_INCOMPATIBLE`: the bundle does not fit the VM's profile or image.
- `CATALOG_NOT_FOUND`, `CATALOG_CORRUPT` and `CATALOG_UNTRUSTED`: the same checks for catalog entries.

Error codes are machine contracts; human messages may change. Do not expose raw credentials, arbitrary host paths, backtraces, or guest-controlled terminal escapes in error formatting. `retryable` is guidance, never permission to blindly re-execute a job. Retrieve the operation under its original idempotency key after uncertain connection outcomes.

v0.1 remains a pre-stable contract. Additive response fields/capabilities are permitted within `/v1`; incompatible behavior requires a new API major or a documented pre-release migration. Separate the internal database version, public API version, worker IPC version, and guest protocol version. Mixed incompatible manager/worker binaries fail before a new VM starts; upgrades with active incompatible workers require drain or the explicitly supported coexistence path.

## Streams and terminal sessions

Execution attach is a WebSocket over the same Unix socket. Authenticate the connection as a host client, then bind it to the requested execution ID and current run. It is not a guest-reachable port. Client text frames are tagged JSON: `stdin_eof`, `resize`, `signal`, or `detach`. Binary stdin frames contain a channel byte followed by at most 64 KiB. Server binary frames contain channel byte, 64-bit big-endian sequence, and bytes; channels distinguish stdout and stderr. In PTY mode output is one terminal byte stream and resize is supported. The exact handshake, frame grammar, bounds and close behavior are frozen in the [execution WebSocket protocol](contracts/execution-stream-websocket.md).

Server text frames are `attached`, `gap`, `execution_result`, and `error`. Results are also durable and queryable over HTTP. A reconnect may request retained output after a sequence number; if bytes expired, send an explicit `gap` range before continuing. v0.1 permits one stdin writer per execution, with multiple read-only followers. stdin bytes are not replayed after reconnect because replay could duplicate input side effects. Disconnect does not automatically send EOF or cancel; the client chooses those actions explicitly.

Apply independent flow control to terminal I/O, file transfers, logs and API operations so a noisy guest cannot block control messages. Limit PTY dimensions, resize frequency, and signal set. Never send arbitrary host signals based on a guest-provided PID. Terminal output is intentionally raw only in interactive attach; structured logs and human status rendering escape control characters.

`koala console VM --follow` exposes the bounded read-only serial ring, including early boot and panic output when vsock is unavailable. Noninteractive output escapes terminal control characters. v0.1 does not enable an interactive serial login or install an SSH server. The supported shell is `koala exec -it`. Developers may install/configure guest SSH and publish port 22 explicitly; Koala neither copies their host private keys nor relaxes the network policy for it.

File transfers begin with an explicit host-authorized direction and guest path. A host destination/source is handled by the CLI and is not selected by guest metadata. Frame entry paths, type, size and checksum separately from content. Reject traversal, unsupported special files, excessive entry counts, and a total payload larger than the declared budget. Completion requires an acknowledged final manifest; cancellation removes only partial transfer-owned temporary files, not preexisting destination files.

## CLI proposal

Examples show intended syntax. Implemented so far (W07): `system info|start|stop [--stop-vms]`, `config validate -f FILE`, `create -f FILE` or `create NAME (--image REF | --image catalog:NAME | --catalog NAME) [--profile P] [--mode M] [--cpus N] [--memory MiB] [--disk MiB]`, `list`, `inspect [--json|--export]`, `start`, `stop`, `rm`, `image pull|list|prune` and `runtime update VM --bundle DIGEST [--rollback]`. Mutations accept `--wait [--timeout S]`; a wait survives a manager restart by polling the same operation until its deadline. Partial resource flags take 1 vCPU, 512 MiB and 1024 MiB disk for the unspecified values. W08 added `logs VM (--execution ID | --serial) [--run ID] [--follow] [--json]` and `events`. W09A1 added `exec [-it] [--user U] [--workdir DIR] [--env K=V]… [--timeout S] [--result-file PATH] VM -- ARGV…`, `run [--rm] [-it] --image REF [--profile P] [--cpus N] [--memory MiB] [--disk MiB] [--timeout S] [--detach] [--result-file PATH] -- ARGV…`, `attach [--no-stdin] [--cursor N] [--result-file PATH] EXECUTION` and `execution inspect|cancel EXECUTION`: workload stdout/stderr go to fd 1/2 byte for byte (a PTY is raw while attached to a terminal; `Ctrl-]` then `d` detaches), `--json` never shares stdout with workload bytes (use `--result-file` or `--detach`), Ctrl-C cancels once in pipes mode, and the shell exit is the durable result's: the exit code for `exited`, 128+signal for `signaled`, 124 for `timed_out`, 130 for `cancelled`, 125 when the outcome is unresolved. W09A2A added `volume create NAME --size <n>MiB|<n>GiB | list | rm NAME` (128 MiB to 1 TiB, the storage layer's bounds), `console [--follow] VM` (the serial ring), `stats VM` (since W17 `stats [VM] [--follow] [--json]`: without a VM, a table of the running VMs), and `create`'s repeatable `--publish [ADDR:]HOSTPORT:GUESTPORT[/tcp|/udp]`, `--volume NAME:/path[:ro|:rw]` and `--mount /host:/guest[:ro|:rw]`, which print the requested authority on stderr before submission. W09A2B added `cp [--replace] [--transfer-helper PATH] [--json] SRC DST`, with exactly one `VM:/absolute/path` side. It copies a directory tree or, since W04C, a single file in either direction. `DST` names the new entry exactly, and an existing one is refused (`TRANSFER_EXISTS`) unless `--replace` swaps it atomically. Host files are read and written only by the `koala-transfer` helper, either beside `koala` or given by `--transfer-helper`. The helper must be owned by the user or root and not writable by group or others, and the manager only ever sees the guest path. Ctrl-C cancels the transfer (exit 130), and a failure exits 1 with its `TRANSFER_*` code. W09A3 added `registry login REGISTRY --username U [--password-stdin] [--json]` (it prints the registry login ID that `image pull --registry-login` takes), `registry logout LOGIN_ID`, `secret set NAME [--value-stdin] [--json]`, `secret inspect NAME` and `secret rm NAME`. A password or secret value comes only from stdin with the flag, or otherwise from a no-echo prompt on the controlling terminal. It is never accepted in argv or printed. Values are capped at 64 KiB. `--password-stdin` and the prompt drop one trailing line end; `--value-stdin` keeps the bytes exactly. R02A added `system install [--stop-vms] [--root DIR] [--registry-leaf-sha256 HEX]`, `system uninstall [--stop-vms] [--purge --yes] [--root DIR]` and `koala --version`; failures exit 1 with an `INSTALL_*` code. Since R02B, `system stop --stop-vms` skips VMs that are already stopping and waits, within `--timeout`, until no VM is live. W09B2 added `update VM -f FILE [--wait]`, which replaces a stopped VM's spec through `PUT /v1/vms/{id}/spec` with `If-Match`, after printing the new spec's authority (`create -f` prints it too). `exec` now accepts a `Degraded` VM, as the API does. `koala logs VM` with neither `--execution` nor `--serial` reads the current run's primary process, which VM inspect now names as `primaryExecutionId` (null when there is none). W10B: a failed lifecycle operation can carry `result.reason` (why a VM's process did not start); `--wait` prints it after the code (wrapped two spaces in past 100 columns, since S04A2B1), a `Failed` VM's inspect view has `lastFailure: {code, reason?, operationId, at?}` from its newest failed operation, and `exec` reports an unresolvable process as `INVALID_ARGUMENT` with the reason in the message.

```sh
# Inspect support and install/start the user service through the setup flow.
koala system info
koala system start

# Fetch images and create a persistent development environment.
koala image pull docker.io/library/ubuntu:24.04
koala create dev --image catalog:ubuntu --mode environment --profile full
koala start dev
koala exec -it dev -- /bin/bash
# The full catalog profile supplies systemd and Docker Engine.
koala exec dev -- systemctl status docker
koala exec dev -- docker run --rm alpine:3 echo hello

# Run a disposable job with a host-managed deadline.
koala run --rm --image docker.io/library/alpine:3 \
  --timeout 60 -- /bin/sh -c 'printf "hello from the guest\n"'

# Create a background service with an explicit localhost publication.
koala create web --image docker.io/library/nginx:stable --mode service \
  --publish 127.0.0.1:8080:80/tcp
koala start web
koala logs --follow web

# Volumes, explicit shares, copying, and inspection.
koala volume create data --size 8GiB
koala create build --image catalog:ubuntu --mode environment \
  --volume data:/data:rw --mount "$PWD:/workspace:ro"
koala start build
koala cp ./input.txt build:/tmp/input.txt
koala cp build:/tmp/results ./results
koala inspect build --json
koala stats build --json
koala stop build
# Select a compatible kernel/init bundle independently of the base image.
koala runtime update build --bundle sha256:<verified-runtime-digest>
koala console build
koala rm build
# The named data volume still exists.
```

CLI names are resolved to UUIDs before mutations. `--json` emits documented schemas on stdout, with progress on stderr. For attached execution, stdout/stderr remain workload streams; use `--result-file` or `execution inspect --json` for metadata so binary workload output is never mixed with JSON. Human status output must render untrusted names safely.

For `run`/`exec`, propagate observed normal exit codes in the shell's range. Use documented mappings for timeout (`124`), Koala infrastructure failure (`125`), and signal termination (`128 + signal`); the structured execution reason disambiguates collisions with a workload that deliberately exits with those values. A CLI transport failure directs the caller to the execution/operation ID rather than implying the workload stopped.

All public mutation features pass through the manager. No CLI command edits the database or disk files while bypassing leases and policy. `system stop` refuses while VMs run unless the developer explicitly requests stopping them. `system uninstall` removes service registration/binaries separately from a separately explicit data-purge operation; persistent data is retained by default.

Versioned configuration files, validation, precedence and `koala create --file` are specified in [configuration.md](configuration.md). The internal guest protocol is specified separately in [guest-protocol.md](guest-protocol.md).
