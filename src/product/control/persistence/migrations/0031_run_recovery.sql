-- A Run that continues a turn the Conversation lost names that turn
-- (`recovery_source_run_id`), so a continuation that is lost in its turn
-- still leads back to what the user asked for. A Run the execution process
-- took with it keeps why the process went (`execution_loss`), read from the
-- loss when it happened, never from the process's state later.
ALTER TABLE runs ADD COLUMN recovery_source_run_id BLOB;
ALTER TABLE runs ADD COLUMN execution_loss TEXT;

-- ADD COLUMN cannot carry a CHECK, so the domain of each new column is
-- enforced the way migration 10 enforced its own.
CREATE TRIGGER runs_recovery_insert BEFORE INSERT ON runs
WHEN (NEW.recovery_source_run_id IS NOT NULL AND
        (typeof(NEW.recovery_source_run_id)<>'blob' OR
         length(NEW.recovery_source_run_id)<>8 OR
         NEW.recovery_source_run_id=X'0000000000000000' OR
         NEW.recovery_source_run_id>=NEW.id))
    OR (NEW.execution_loss IS NOT NULL AND
        (typeof(NEW.execution_loss)<>'text' OR
         NEW.execution_loss NOT IN ('resource_exhaustion','unexpected') OR
         NEW.cause IS NOT 'session_close'))
BEGIN SELECT RAISE(ABORT, 'invalid run recovery'); END;

CREATE TRIGGER runs_recovery_update
BEFORE UPDATE OF recovery_source_run_id, execution_loss, cause ON runs
WHEN (NEW.recovery_source_run_id IS NOT NULL AND
        (typeof(NEW.recovery_source_run_id)<>'blob' OR
         length(NEW.recovery_source_run_id)<>8 OR
         NEW.recovery_source_run_id=X'0000000000000000' OR
         NEW.recovery_source_run_id>=NEW.id))
    OR (NEW.execution_loss IS NOT NULL AND
        (typeof(NEW.execution_loss)<>'text' OR
         NEW.execution_loss NOT IN ('resource_exhaustion','unexpected') OR
         NEW.cause IS NOT 'session_close'))
BEGIN SELECT RAISE(ABORT, 'invalid run recovery'); END;
