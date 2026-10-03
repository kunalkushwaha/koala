-- Koala state migration v4 -> v5. Preserve frozen v1-v4 history.
CREATE TABLE job_intents (
    operation_id TEXT PRIMARY KEY REFERENCES operations(id),
    vm_id TEXT NOT NULL UNIQUE,
    run_id TEXT NOT NULL UNIQUE,
    create_operation_id TEXT NOT NULL UNIQUE,
    start_operation_id TEXT NOT NULL UNIQUE,
    execution_id TEXT NOT NULL UNIQUE,
    execution_operation_id TEXT NOT NULL UNIQUE,
    writable_disk_id TEXT NOT NULL UNIQUE,
    canonical_spec_json TEXT NOT NULL CHECK (json_valid(canonical_spec_json)),
    request_digest TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('accepted','running','done')),
    checkpoint TEXT NOT NULL,
    retry_after TEXT,
    last_error TEXT,
    attempt_count INTEGER NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);
CREATE INDEX job_intents_pending ON job_intents(state,retry_after,created_at);
PRAGMA user_version = 5;
