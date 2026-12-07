-- Koala state migration v12 -> v13. Preserve frozen v1-v12 history.
-- C64 (#521): a share grant records its folder's birth time, as
-- '<seconds>:<nanoseconds>', so the folder is recognised by inode and birth
-- time after a reboot changes its device number. NULL for grants recorded
-- before v13, which are recognised by inode and path.
ALTER TABLE share_grants ADD COLUMN birth TEXT
    CHECK (birth IS NULL OR birth GLOB '-*:*' OR birth GLOB '[0-9]*:[0-9]*');
PRAGMA user_version = 13;
