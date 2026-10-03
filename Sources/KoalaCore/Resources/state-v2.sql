-- Koala state migration v1 -> v2. The frozen v1 schema remains unchanged.
CREATE TABLE execution_intents (
    execution_id TEXT PRIMARY KEY REFERENCES executions(id),
    canonical_request_json TEXT NOT NULL CHECK (json_valid(canonical_request_json)),
    request_digest TEXT NOT NULL CHECK (
        length(request_digest) = 64
        AND request_digest NOT GLOB '*[^0-9a-f]*'
    ),
    created_at TEXT NOT NULL
);
CREATE UNIQUE INDEX one_primary_execution_per_run ON executions(run_id)
    WHERE kind = 'primary';
PRAGMA user_version = 2;
