-- Koala state migration v5 -> v6. Preserve frozen v1-v5 history.
CREATE TABLE share_grants (
    vm_id TEXT NOT NULL,
    generation INTEGER NOT NULL,
    destination TEXT NOT NULL,
    source_path TEXT NOT NULL,
    read_only INTEGER NOT NULL CHECK (read_only IN (0,1)),
    device INTEGER NOT NULL,
    inode INTEGER NOT NULL,
    owner_uid INTEGER NOT NULL,
    mode INTEGER NOT NULL,
    authorized_at TEXT NOT NULL,
    PRIMARY KEY (vm_id, generation, destination),
    FOREIGN KEY (vm_id, generation) REFERENCES vm_specs(vm_id, generation)
);
PRAGMA user_version = 6;
