-- Koala state migration v3 -> v4. Preserve frozen v1-v3 history.
ALTER TABLE cleanup_intents ADD COLUMN attempt_count INTEGER NOT NULL DEFAULT 0
    CHECK (attempt_count >= 0);
PRAGMA user_version = 4;
