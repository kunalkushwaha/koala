-- Koala state migration v11 -> v12. Preserve frozen v1-v11 history.
-- C53: per-exec and per-tick queries search indexes rather than scan every
-- execution and operation ever made.
CREATE INDEX operations_live ON operations(vm_id, kind)
    WHERE state IN ('pending','running');
CREATE INDEX operations_run ON operations(run_id, kind);
CREATE INDEX executions_run_state ON executions(run_id, state);
CREATE INDEX executions_live_deadline ON executions(deadline_at, id)
    WHERE state IN ('pending','running') AND deadline_at IS NOT NULL;
-- Finished rows not yet projected into audit rows. Triggers add a row when
-- its source finishes; projectAudit removes it with the audit_projected row,
-- which stays the exactly-once check (W08A3).
CREATE TABLE audit_pending (
    source TEXT NOT NULL CHECK (source IN ('operation','execution')),
    id TEXT NOT NULL,
    PRIMARY KEY (source, id)
) WITHOUT ROWID;
CREATE TRIGGER audit_pending_execution_insert AFTER INSERT ON executions
WHEN NEW.finished_at IS NOT NULL
 AND NOT EXISTS (SELECT 1 FROM audit_projected WHERE source='execution' AND id=NEW.id)
BEGIN
    INSERT OR IGNORE INTO audit_pending (source,id) VALUES ('execution',NEW.id);
END;
CREATE TRIGGER audit_pending_execution_finish AFTER UPDATE OF finished_at ON executions
WHEN NEW.finished_at IS NOT NULL
 AND NOT EXISTS (SELECT 1 FROM audit_projected WHERE source='execution' AND id=NEW.id)
BEGIN
    INSERT OR IGNORE INTO audit_pending (source,id) VALUES ('execution',NEW.id);
END;
CREATE TRIGGER audit_pending_operation_insert AFTER INSERT ON operations
WHEN NEW.completed_at IS NOT NULL AND NEW.state IN ('succeeded','failed','cancelled')
 AND NOT EXISTS (SELECT 1 FROM audit_projected WHERE source='operation' AND id=NEW.id)
BEGIN
    INSERT OR IGNORE INTO audit_pending (source,id) VALUES ('operation',NEW.id);
END;
CREATE TRIGGER audit_pending_operation_complete AFTER UPDATE OF state, completed_at ON operations
WHEN NEW.completed_at IS NOT NULL AND NEW.state IN ('succeeded','failed','cancelled')
 AND NOT EXISTS (SELECT 1 FROM audit_projected WHERE source='operation' AND id=NEW.id)
BEGIN
    INSERT OR IGNORE INTO audit_pending (source,id) VALUES ('operation',NEW.id);
END;
INSERT INTO audit_pending (source,id)
    SELECT 'execution', e.id FROM executions e
    WHERE e.finished_at IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM audit_projected p WHERE p.source='execution' AND p.id=e.id);
INSERT INTO audit_pending (source,id)
    SELECT 'operation', o.id FROM operations o
    WHERE o.completed_at IS NOT NULL AND o.state IN ('succeeded','failed','cancelled')
      AND NOT EXISTS (SELECT 1 FROM audit_projected p WHERE p.source='operation' AND p.id=o.id);
PRAGMA user_version = 12;
