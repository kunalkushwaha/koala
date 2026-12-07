# State store and recovery contract

The manager is the only writer to SQLite. [state.sql](contracts/state.sql) is the
frozen F10 schema-version-1 contract; it is not an installed database or runtime
migration. Enable foreign keys, WAL and `synchronous=FULL`. Hold a separate
exclusive manager lock. Bound transaction duration; never perform downloads, VZ
calls or guest RPC within a transaction.

## Records and authority

| Table | Role |
| --- | --- |
| `vms` | Stable identity/name, canonical mode, current spec pointer, observed state and cleanup policy; retained tombstone after deletion |
| `vm_specs` | Immutable normalized spec generations including network, resource and runtime selection; sole configuration authority |
| `runs` | One boot attempt, recorded boot generation, owner instance, observed network-spec acknowledgement, termination evidence |
| `operations` | Durable imperative request, safe progress checkpoint, resource/result IDs and terminal error |
| `executions` | Primary/exec command result independent of VM cleanup; observed code and host enforcement reason |
| `execution_enforcements` | First-writer cancellation/timeout reason, operation identity and restart-safe escalation checkpoint |
| `artifacts`, `artifact_refs` | Verified content and explicit GC roots, including prior runtime rollback references |
| `disks`, `disk_attachments`, `leases` | Storage identity, logical capacity, durable references and exclusive live-use leases |
| `reservations` | Active RAM, preparation bytes and disk-growth headroom; amount and accounting kind remain separate |
| `cleanup_intents` | Durable, retryable job/removal cleanup, created with the VM rather than after success |
| `job_intents` | Durable outer job transaction, canonical request and preallocated VM/run/execution/internal identities |
| `worker_events` | Idempotent journal ingestion and bounded metadata event history |
| `idempotency_keys` | Optional non-secret request key to request fingerprint and original operation |

Credential values and reconnect secrets never enter this database. Specs may contain secret names only; command environments are developer-visible data and the CLI warns against using them as a secret transport. Artifact references and disk attachments are materialized indexes maintained in the same spec transaction. They cannot independently authorize grants. Boot reads one immutable spec snapshot and checks its indexes.

`vms.current_spec_generation` references the immutable spec history. There is no `desired_state`, independently writable network policy or second network generation. Network edits require a stopped VM. A run's `applied_network_spec_generation` acknowledges the same spec as its boot generation; the helper's route revision is a separate observation. Profile identity is fixed at creation, and runtime updates remain within its compatibility family.

## Transaction and side-effect boundaries

1. Accept a mutation under a per-VM operation lock. Validate a supplied ETag and idempotency key. Commit operation intent and, for job creation, its cleanup intent before creating files or spawning processes. VM and first spec insertion use deferred foreign keys in one transaction.
2. Prepare files in an operation-owned staging directory. Record reserved bytes and artifact references. Publish with atomic rename, synchronize required file/directory metadata, and record the resulting file identity. A crash between publication and the database commit leaves an identifiable operation-owned orphan, not an untracked arbitrary file.
3. For start, reserve configured memory plus overhead, acquire OS-backed disk locks/descriptors, create the run record and owner instance identity, and persist the start checkpoint before spawn. The worker receives that run ID and private descriptors. Record its authenticated ownership and observed events in later transactions. Database leases alone never prove a worker is dead.
4. Persist an execution start intent before sending it to the guest. Ingest worker records in sequence order, starting at 1, with a unique `(run_id, sequence)` and a durable per-run high-water mark; old replay remains harmless after event rows expire. A missing journal range is an explicit gap requiring state reconciliation, never guessed events. Store terminal results before releasing their diagnostics retention references. Secret delivery records contain metadata only.
5. For stop or failure, confirm teardown of the VZ owner and its attached resources before setting `termination_confirmed_at`, releasing RAM/disk leases or permitting restart. A missing heartbeat, dead CLI, manager crash or timeout is insufficient. Uncertainty keeps the VM in `TerminationUnknown` with reservations intact.
6. Cleanup waits for termination/leases, then deletes only Koala-owned disposable files using recorded file identity and no-follow traversal. Every confirmed termination (a stop, a failed boot, a worker loss, a `pressure-stop`) first applies what the worker journaled, then marks every execution of the run still `pending` or `running` `lost` in the same transaction (C46; before it, only a worker loss or `pressure-stop` did, and a normal stop left them open for good). An execution whose cancel or deadline is still being enforced is left to its enforcement. It then releases run ownership and advances disposable cleanup. The lost result has no fabricated exit code or signal. A timeout or uncertain control result cannot take this path. A worker that answered `stopped` has ended even when its journal can't be read: that termination is confirmed, and its unrecorded executions end `lost`. At startup the manager closes the same way, observed at each run's termination, any execution an earlier manager left open in an ended run. Persist each checkpoint and retry failures. Named volumes and host shares are excluded. Mark VM Deleted only after cleanup completes; retain operation/execution tombstones for the configured retention window. Expiring metadata happens later and cannot cancel cleanup.

## Recovery and migration

On manager startup, acquire the manager lock, check schema version and integrity, discover authenticated live owners, ingest journals, then reconcile operations, staging artifacts and cleanup intents. A lifecycle reconciliation may run while the durable outer job or execution operation remains active; only another live lifecycle mutation blocks it. If an owner is found, recover its recorded run without booting another VM. If evidence is incomplete, retain leases and report TerminationUnknown. Host reboot/session termination can establish that an old process instance cannot survive, but still requires storage and framework teardown checks before reuse. An explicit stopped-state observation does not erase a failed execution result.

Disk-pressure recovery must still be able to record teardown and cleanup. Reserve a small preallocated emergency metadata file that can be removed to recover write headroom; close admission before reaching that point. If SQLite cannot commit, fail new mutations and preserve existing ownership rather than pretending cleanup succeeded. Test WAL growth, database-full and disk-full independently.

Schema migrations run with exclusive manager ownership and a verified backup, and must preserve compatibility with any surviving worker journals. Refuse an unsupported downgrade. Schema constraints enforce identity and basic uniqueness; manager transactions enforce lifecycle transitions, immutable spec content, foreign artifact references, retention, and cleanup ordering. The feasibility suite must exercise these cross-table invariants and crashes after every durable checkpoint.

## Installed schema migrations

`KoalaCore.StateStore` implements this contract as an actor that owns the only
SQLite connection. It exposes typed lifecycle mutations and read snapshots; the
SQLite handle and unrestricted SQL remain internal. The version-1 migration is
`state-v1.sql`, compiled into the binary (R02K), and tests require it to remain byte-identical to the
frozen contract in this directory. Additive `state-v2.sql` stores durable
execution intents. Additive `state-v3.sql` separates guest-observed terminal
evidence from a winning host cancellation/timeout reason and stores enforcement
operations and checkpoints. Additive `state-v4.sql` adds the durable bounded
retry counter for disposable cleanup. Additive `state-v5.sql` stores the outer
disposable-job intent, stable child identities and restartable orchestration
checkpoint. Additive `state-v6.sql` adds `share_grants`, the immutable host
identity (path, device, inode, owner, mode, access) authorized for each share
of each spec generation. A spec generation is stored only with grants exactly
matching its shares, and start revalidates them before any run exists.
Additive `state-v7.sql` adds `file_transfers`, the durable copy ledger
([W04A1](tasks/W04A1.md)). `state-v8.sql` adds the bounded log spool index,
gaps, unlink intents and audit rows ([W08A1](tasks/W08A1.md)); `state-v9.sql`
adds producer source cursors ([W08A2](tasks/W08A2.md)); `state-v10.sql` keys
the audit projection by source row ([W08A3](tasks/W08A3.md)). `state-v11.sql`
adds `run_networks`, the network session each run started with
([S01B2A](tasks/S01B2A.md)). `state-v12.sql` adds the indexes and
`audit_pending` table that keep per-exec queries off the store's history
([C53](tasks/C53.md)). `state-v13.sql` adds `share_grants.birth`, the shared
folder's birth time ([C64](tasks/C64.md)): start recognises a folder by its
canonical path, inode, owner and birth time, not its device number, which
isn't stable across boots; grants from before v13 have no birth time and are
recognised by path, inode and owner. Disks are recognised the same way (inode
and birth time from their recorded identity, on the storage root's
filesystem), with no schema change. The generated contract manifest covers
all thirteen migration files. `audit_cursors` (from `state-v9.sql`, unused by W08A3) holds
one row since [W08D4](tasks/W08D4.md): `unified-log`, the last audit sequence
the manager copied to the unified log (syslog on Linux). No migration was
needed.

The store root is an owned directory with mode `0700`. The database, manager
lock, emergency reserve and migration backups use mode `0600`; symbolic links in
these paths are rejected. Startup acquires a nonblocking BSD file lock, checks
the schema version before enabling WAL, rejects newer schemas without changing
them, and creates a verified SQLite backup before migrating a pre-existing
version-0 database. Migrations commit atomically with their `user_version`.

The `koala-state-fixture` executable is a test tool for crash injection, lock
contention, migration rollback and bounded database-full checks. It is excluded
from a future runtime distribution even though SwiftPM exposes it to the local
test harness.
