-- Koala state migration v9 -> v10. Preserve frozen v1-v9 history.
-- W08A3: audit projection keyed by source row. A time cursor could skip a
-- row committed after a later-stamped one; v9's audit_cursors is unused.
CREATE TABLE audit_projected (
    source TEXT NOT NULL CHECK (source IN ('operation','execution')),
    id TEXT NOT NULL,
    PRIMARY KEY (source, id)
);
PRAGMA user_version = 10;
