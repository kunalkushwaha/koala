-- Koala state migration v2 -> v3. Preserve frozen v1/v2 history.
ALTER TABLE executions ADD COLUMN observed_exit_code INTEGER;
ALTER TABLE executions ADD COLUMN observed_signal INTEGER;
CREATE TABLE execution_enforcements (
    execution_id TEXT PRIMARY KEY REFERENCES executions(id),
    operation_id TEXT NOT NULL UNIQUE REFERENCES operations(id),
    reason TEXT NOT NULL CHECK (reason IN ('timed_out','cancelled')),
    checkpoint TEXT NOT NULL CHECK (checkpoint IN
        ('accepted','term-sent','kill-sent','vm-stopping','completed')),
    requested_at TEXT NOT NULL,
    completed_at TEXT
);
PRAGMA user_version = 3;
