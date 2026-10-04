-- Koala state migration v7 -> v8. Preserve frozen v1-v7 history.
-- W08A1: bounded log spool index, explicit gaps, unlink intents, audit rows.
CREATE TABLE log_streams (
    id TEXT PRIMARY KEY,
    vm_id TEXT NOT NULL REFERENCES vms(id),
    run_id TEXT NOT NULL REFERENCES runs(id),
    execution_id TEXT REFERENCES executions(id),
    channel TEXT NOT NULL CHECK (channel IN ('serial','stdout','stderr','pty')),
    next_sequence INTEGER NOT NULL DEFAULT 1 CHECK (next_sequence >= 1),
    first_retained_sequence INTEGER NOT NULL DEFAULT 1
        CHECK (first_retained_sequence >= 1 AND first_retained_sequence <= next_sequence),
    retained_bytes INTEGER NOT NULL DEFAULT 0 CHECK (retained_bytes >= 0),
    state TEXT NOT NULL CHECK (state IN ('open','terminal')),
    truncated INTEGER NOT NULL DEFAULT 0 CHECK (truncated IN (0,1)),
    created_at TEXT NOT NULL,
    terminal_at TEXT,
    retain_until TEXT,
    CHECK ((state = 'terminal') = (terminal_at IS NOT NULL))
);
CREATE UNIQUE INDEX log_streams_identity
    ON log_streams(run_id, ifnull(execution_id, ''), channel);
CREATE INDEX log_streams_vm ON log_streams(vm_id);
CREATE TABLE log_segments (
    stream_id TEXT NOT NULL REFERENCES log_streams(id),
    segment_index INTEGER NOT NULL CHECK (segment_index >= 0),
    file_name TEXT NOT NULL UNIQUE,
    first_sequence INTEGER NOT NULL CHECK (first_sequence >= 1),
    next_sequence INTEGER NOT NULL CHECK (next_sequence >= first_sequence),
    committed_bytes INTEGER NOT NULL DEFAULT 0 CHECK (committed_bytes >= 0),
    state TEXT NOT NULL CHECK (state IN ('active','sealed')),
    created_at TEXT NOT NULL,
    PRIMARY KEY (stream_id, segment_index)
);
CREATE UNIQUE INDEX log_segments_one_active
    ON log_segments(stream_id) WHERE state = 'active';
CREATE TABLE log_gaps (
    stream_id TEXT NOT NULL REFERENCES log_streams(id),
    first_sequence INTEGER NOT NULL CHECK (first_sequence >= 1),
    last_sequence INTEGER NOT NULL CHECK (last_sequence >= first_sequence),
    reason TEXT NOT NULL CHECK (reason IN ('dropped','quota','evicted','corrupt','missing')),
    byte_count INTEGER NOT NULL CHECK (byte_count >= 0),
    recorded_at TEXT NOT NULL,
    PRIMARY KEY (stream_id, first_sequence)
);
CREATE TABLE log_file_cleanup (
    file_name TEXT PRIMARY KEY,
    created_at TEXT NOT NULL
);
CREATE TABLE audit_events (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
    id TEXT NOT NULL UNIQUE,
    recorded_at TEXT NOT NULL,
    kind TEXT NOT NULL,
    operation_id TEXT,
    vm_id TEXT,
    run_id TEXT,
    execution_id TEXT,
    transition TEXT,
    error_code TEXT,
    grant_digest TEXT,
    count INTEGER CHECK (count IS NULL OR count >= 0),
    retain_until TEXT NOT NULL
);
CREATE INDEX audit_events_retention ON audit_events(retain_until);
PRAGMA user_version = 8;
