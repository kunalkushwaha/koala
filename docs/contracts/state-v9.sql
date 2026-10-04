-- Koala state migration v8 -> v9. Preserve frozen v1-v8 history.
-- W08A2: producer source cursors and audit projection cursors.
ALTER TABLE log_streams ADD COLUMN source_cursor INTEGER NOT NULL DEFAULT 0
    CHECK (source_cursor >= 0);
CREATE TABLE audit_cursors (
    name TEXT PRIMARY KEY,
    position TEXT NOT NULL
);
PRAGMA user_version = 9;
