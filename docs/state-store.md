# State store and recovery contract

The manager is the only writer to SQLite. [state.sql](contracts/state.sql) defines schema version 1 as a design artifact; it is not an installed database or runtime migration. Enable foreign keys, WAL and `synchronous=FULL`. Hold a separate exclusive manager lock. Bound transaction duration; never perform downloads, VZ calls or guest RPC within a transaction.

## Records and authority

| Table | Role |
| --- | --- |
| `vms` | Stable identity/name, canonical mode, current spec pointer, observed state and cleanup policy; retained tombstone after deletion |
| `vm_specs` | Immutable normalized spec generations including network, resource and runtime selection; sole configuration authority |
| `runs` | One boot attempt, recorded boot generation, owner instance, observed network-spec acknowledgement, termination evidence |
| `operations` | Durable imperative request, safe progress checkpoint, resource/result IDs and terminal error |
| `executions` | Primary/exec command result independent of VM cleanup; observed code and host enforcement reason |
| `artifacts`, `artifact_refs` | Verified content and explicit GC roots, including prior runtime rollback references |
| `disks`, `disk_attachments`, `leases` | Storage identity, logical capacity, durable references and exclusive live-use leases |
| `reservations` | Active RAM, preparation bytes and disk-growth headroom; amount and accounting kind remain separate |
| `cleanup_intents` | Durable, retryable job/removal cleanup, created with the VM rather than after success |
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
6. Cleanup waits for termination/leases, then deletes only Koala-owned disposable files using recorded file identity and no-follow traversal. Persist each checkpoint and retry failures. Named volumes and host shares are excluded. Mark VM Deleted only after cleanup completes; retain operation/execution tombstones for the configured retention window. Expiring metadata happens later and cannot cancel cleanup.

## Recovery and migration

On manager startup, acquire the manager lock, check schema version and integrity, discover authenticated live owners, ingest journals, then reconcile operations, staging artifacts and cleanup intents. If an owner is found, recover its recorded run without booting another VM. If evidence is incomplete, retain leases and report TerminationUnknown. Host reboot/session termination can establish that an old process instance cannot survive, but still requires storage and framework teardown checks before reuse. An explicit stopped-state observation does not erase a failed execution result.

Disk-pressure recovery must still be able to record teardown and cleanup. Reserve a small preallocated emergency metadata file that can be removed to recover write headroom; close admission before reaching that point. If SQLite cannot commit, fail new mutations and preserve existing ownership rather than pretending cleanup succeeded. Test WAL growth, database-full and disk-full independently.

Schema migrations run with exclusive manager ownership and a verified backup, and must preserve compatibility with any surviving worker journals. Refuse an unsupported downgrade. Schema constraints enforce identity and basic uniqueness; manager transactions enforce lifecycle transitions, immutable spec content, foreign artifact references, retention, and cleanup ordering. The feasibility suite must exercise these cross-table invariants and crashes after every durable checkpoint.
