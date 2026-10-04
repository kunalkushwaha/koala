-- Koala state migration v6 -> v7. Preserve frozen v1-v6 history.
CREATE TABLE file_transfers (
    id TEXT PRIMARY KEY,
    operation_id TEXT NOT NULL UNIQUE REFERENCES operations(id),
    vm_id TEXT NOT NULL REFERENCES vms(id),
    run_id TEXT NOT NULL REFERENCES runs(id),
    direction TEXT NOT NULL CHECK (direction IN ('to-guest','from-guest')),
    guest_path TEXT NOT NULL,
    max_entries INTEGER NOT NULL CHECK (max_entries > 0),
    max_total_bytes INTEGER NOT NULL CHECK (max_total_bytes >= 0),
    max_entry_bytes INTEGER NOT NULL CHECK (max_entry_bytes >= 0),
    replacement TEXT NOT NULL CHECK (replacement IN ('fail-if-exists','replace')),
    state TEXT NOT NULL CHECK (state IN
        ('pending','streaming','committing','completed','cancelled','failed')),
    acknowledged_bytes INTEGER NOT NULL DEFAULT 0 CHECK (acknowledged_bytes >= 0),
    acknowledged_entries INTEGER NOT NULL DEFAULT 0 CHECK (acknowledged_entries >= 0),
    manifest_digest TEXT,
    error_code TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    finished_at TEXT,
    retain_until TEXT,
    CHECK ((state IN ('completed','cancelled','failed')) = (finished_at IS NOT NULL)),
    CHECK (state != 'completed' OR manifest_digest IS NOT NULL)
);
CREATE INDEX file_transfers_run ON file_transfers(run_id, state);
PRAGMA user_version = 7;
