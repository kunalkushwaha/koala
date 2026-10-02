-- Koala design schema v1. No runtime database is created by this file.
PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;
PRAGMA synchronous = FULL;
PRAGMA user_version = 1;

CREATE TABLE vms (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    mode TEXT NOT NULL CHECK (mode IN ('job','service','environment')),
    current_spec_generation INTEGER NOT NULL CHECK (current_spec_generation > 0),
    observed_state TEXT NOT NULL CHECK (observed_state IN
        ('Creating','Stopped','Starting','Running','Degraded','Stopping',
         'TerminationUnknown','Failed','Deleting','Deleted')),
    cleanup_policy TEXT NOT NULL CHECK (cleanup_policy IN ('remove','retain')),
    created_at TEXT NOT NULL,
    deleted_at TEXT,
    CHECK (mode <> 'job' OR cleanup_policy = 'remove'),
    FOREIGN KEY (id, current_spec_generation) REFERENCES vm_specs(vm_id, generation)
        DEFERRABLE INITIALLY DEFERRED
);
CREATE UNIQUE INDEX vm_active_name ON vms(name) WHERE deleted_at IS NULL;

CREATE TABLE vm_specs (
    vm_id TEXT NOT NULL REFERENCES vms(id),
    generation INTEGER NOT NULL CHECK (generation > 0),
    normalized_json TEXT NOT NULL CHECK (json_valid(normalized_json)),
    image_digest TEXT NOT NULL,
    runtime_digest TEXT NOT NULL,
    profile_id TEXT NOT NULL,
    created_at TEXT NOT NULL,
    PRIMARY KEY (vm_id, generation)
);

CREATE TABLE runs (
    id TEXT PRIMARY KEY,
    vm_id TEXT NOT NULL REFERENCES vms(id),
    boot_spec_generation INTEGER NOT NULL,
    applied_network_spec_generation INTEGER,
    owner_instance_id TEXT NOT NULL,
    owner_pid INTEGER, -- observation only; never authorization
    owner_start_identity TEXT,
    started_at TEXT,
    termination_confirmed_at TEXT,
    termination_evidence TEXT,
    last_ingested_sequence INTEGER NOT NULL DEFAULT 0 CHECK (last_ingested_sequence >= 0),
    FOREIGN KEY (vm_id, boot_spec_generation) REFERENCES vm_specs(vm_id, generation),
    FOREIGN KEY (vm_id, applied_network_spec_generation) REFERENCES vm_specs(vm_id, generation)
);
CREATE UNIQUE INDEX one_unterminated_run ON runs(vm_id)
    WHERE termination_confirmed_at IS NULL;

CREATE TABLE operations (
    id TEXT PRIMARY KEY,
    vm_id TEXT REFERENCES vms(id),
    run_id TEXT REFERENCES runs(id),
    kind TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('pending','running','succeeded','failed','cancelled')),
    checkpoint TEXT NOT NULL,
    cancel_requested INTEGER NOT NULL DEFAULT 0 CHECK (cancel_requested IN (0,1)),
    result_json TEXT CHECK (result_json IS NULL OR json_valid(result_json)),
    error_code TEXT,
    created_at TEXT NOT NULL,
    completed_at TEXT
);

CREATE TABLE executions (
    id TEXT PRIMARY KEY,
    vm_id TEXT NOT NULL REFERENCES vms(id),
    run_id TEXT NOT NULL REFERENCES runs(id),
    operation_id TEXT NOT NULL REFERENCES operations(id),
    kind TEXT NOT NULL CHECK (kind IN ('primary','exec')),
    state TEXT NOT NULL CHECK (state IN ('pending','running','completed','failed')),
    reason TEXT CHECK (reason IN ('exited','signaled','timed_out','cancelled','lost','start_failed')),
    exit_code INTEGER,
    signal INTEGER,
    deadline_at TEXT,
    started_at TEXT,
    finished_at TEXT,
    logs_truncated INTEGER NOT NULL DEFAULT 0 CHECK (logs_truncated IN (0,1)),
    vm_stopped_for_enforcement INTEGER NOT NULL DEFAULT 0
        CHECK (vm_stopped_for_enforcement IN (0,1)),
    CHECK (
      (state IN ('pending','running') AND reason IS NULL AND finished_at IS NULL
       AND exit_code IS NULL AND signal IS NULL)
      OR
      (state = 'completed' AND reason IN ('exited','signaled') AND finished_at IS NOT NULL)
      OR
      (state = 'failed' AND reason IN ('timed_out','cancelled','lost','start_failed')
       AND finished_at IS NOT NULL)
    ),
    CHECK (reason = 'exited' OR exit_code IS NULL),
    CHECK (reason = 'signaled' OR signal IS NULL)
);

CREATE TABLE artifacts (
    digest TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    relative_path TEXT NOT NULL UNIQUE,
    logical_bytes INTEGER NOT NULL CHECK (logical_bytes >= 0),
    verified_at TEXT NOT NULL
);
CREATE TABLE artifact_refs (
    digest TEXT NOT NULL REFERENCES artifacts(digest),
    owner_kind TEXT NOT NULL CHECK (owner_kind IN ('vm_spec','run','operation','rollback')),
    owner_id TEXT NOT NULL,
    PRIMARY KEY (digest, owner_kind, owner_id)
);

CREATE TABLE disks (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL CHECK (kind IN ('writable','volume')),
    name TEXT,
    vm_id TEXT REFERENCES vms(id),
    relative_path TEXT NOT NULL UNIQUE,
    file_identity TEXT,
    capacity_bytes INTEGER NOT NULL CHECK (capacity_bytes > 0),
    state TEXT NOT NULL CHECK (state IN ('preparing','ready','deleting','deleted')),
    CHECK ((kind = 'writable' AND vm_id IS NOT NULL) OR
           (kind = 'volume' AND vm_id IS NULL AND name IS NOT NULL))
);
CREATE UNIQUE INDEX disk_active_volume_name ON disks(name)
    WHERE kind = 'volume' AND state <> 'deleted';
CREATE TABLE disk_attachments (
    disk_id TEXT NOT NULL REFERENCES disks(id),
    vm_id TEXT NOT NULL REFERENCES vms(id),
    destination TEXT NOT NULL,
    read_only INTEGER NOT NULL CHECK (read_only IN (0,1)),
    PRIMARY KEY (disk_id, vm_id),
    UNIQUE (vm_id, destination)
);
CREATE TABLE leases (
    id TEXT PRIMARY KEY,
    disk_id TEXT NOT NULL REFERENCES disks(id),
    run_id TEXT REFERENCES runs(id),
    operation_id TEXT REFERENCES operations(id),
    owner_instance_id TEXT NOT NULL,
    acquired_at TEXT NOT NULL,
    released_at TEXT,
    CHECK ((run_id IS NOT NULL) <> (operation_id IS NOT NULL))
);
-- v0.1 takes an exclusive live lease even for a read-only named volume.
CREATE UNIQUE INDEX one_live_disk_lease ON leases(disk_id) WHERE released_at IS NULL;

CREATE TABLE reservations (
    id TEXT PRIMARY KEY,
    vm_id TEXT REFERENCES vms(id),
    run_id TEXT REFERENCES runs(id),
    operation_id TEXT REFERENCES operations(id),
    kind TEXT NOT NULL CHECK (kind IN ('guest_memory','host_overhead','preparation','disk_growth')),
    bytes INTEGER NOT NULL CHECK (bytes >= 0),
    released_at TEXT,
    CHECK ((run_id IS NOT NULL) <> (operation_id IS NOT NULL)),
    CHECK ((run_id IS NULL OR kind IN ('guest_memory','host_overhead','disk_growth')) AND
           (operation_id IS NULL OR kind IN ('preparation','disk_growth')))
);
CREATE TRIGGER reservation_vm_insert BEFORE INSERT ON reservations
BEGIN
  SELECT CASE
    WHEN NEW.run_id IS NOT NULL AND
         (SELECT vm_id FROM runs WHERE id = NEW.run_id) IS NOT NEW.vm_id
      THEN RAISE(ABORT, 'reservation vm does not match run')
    WHEN NEW.operation_id IS NOT NULL AND
         (SELECT vm_id FROM operations WHERE id = NEW.operation_id) IS NOT NEW.vm_id
      THEN RAISE(ABORT, 'reservation vm does not match operation')
  END;
END;
CREATE TRIGGER reservation_vm_update BEFORE UPDATE ON reservations
BEGIN
  SELECT CASE
    WHEN NEW.run_id IS NOT NULL AND
         (SELECT vm_id FROM runs WHERE id = NEW.run_id) IS NOT NEW.vm_id
      THEN RAISE(ABORT, 'reservation vm does not match run')
    WHEN NEW.operation_id IS NOT NULL AND
         (SELECT vm_id FROM operations WHERE id = NEW.operation_id) IS NOT NEW.vm_id
      THEN RAISE(ABORT, 'reservation vm does not match operation')
  END;
END;
CREATE TABLE cleanup_intents (
    vm_id TEXT PRIMARY KEY REFERENCES vms(id),
    operation_id TEXT REFERENCES operations(id),
    state TEXT NOT NULL CHECK (state IN ('armed','waiting_termination','removing','done')),
    checkpoint TEXT NOT NULL,
    retry_after TEXT,
    last_error TEXT
);
CREATE TABLE worker_events (
    run_id TEXT NOT NULL REFERENCES runs(id),
    sequence INTEGER NOT NULL CHECK (sequence > 0),
    type TEXT NOT NULL,
    metadata_json TEXT NOT NULL CHECK (json_valid(metadata_json)),
    received_at TEXT NOT NULL,
    PRIMARY KEY (run_id, sequence)
);
CREATE TABLE idempotency_keys (
    scope TEXT NOT NULL,
    key TEXT NOT NULL,
    request_digest TEXT NOT NULL, -- canonical non-secret request only
    operation_id TEXT NOT NULL REFERENCES operations(id),
    expires_at TEXT, -- NULL while pending; terminal completion sets retention
    PRIMARY KEY (scope, key)
);
