-- Koala state migration v10 -> v11. Preserve frozen v1-v10 history.
-- S01B2A: the network session a run was started with. Written after the
-- helper accepted the activation and before the worker launch; read on
-- recovery (a running run with a row but no live session is Degraded) and
-- by inspect. Rows stay with their run as history.
CREATE TABLE run_networks (
    run_id TEXT PRIMARY KEY REFERENCES runs(id),
    policy_digest TEXT NOT NULL CHECK (policy_digest GLOB 'sha256:*'),
    published_json TEXT NOT NULL,
    attached_at TEXT NOT NULL
);
PRAGMA user_version = 11;
