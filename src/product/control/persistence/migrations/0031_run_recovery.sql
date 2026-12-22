-- A Run that continues a turn the Conversation lost names that turn
-- (`recovery_source_run_id`), so a continuation that is lost in its turn
-- still leads back to what the user asked for. A Run the execution process
-- took with it keeps why the process went (`execution_loss`), read from the
-- loss when it happened, never from the process's state later. Whether Core
-- was handed the Run's input (`core_received_input`) is saved once the Agent
-- began the Run, or once a terminal proves it never did: a turn that never
-- reached Core has nothing to continue, and a Run from before this column,
-- or saved before the fact was known, says nothing and offers no continue. The
-- tools that never reported a result keep their names
-- (`unfinished_tool_names_json`) through every save after the restore that
-- dropped their records, for the account a continuation gives of the turn.
ALTER TABLE runs ADD COLUMN recovery_source_run_id BLOB;
ALTER TABLE runs ADD COLUMN execution_loss TEXT;
ALTER TABLE runs ADD COLUMN core_received_input INTEGER;
ALTER TABLE runs ADD COLUMN unfinished_tool_names_json TEXT;

-- ADD COLUMN cannot carry a CHECK, so the domain of each new column is
-- enforced the way migration 10 enforced its own. An execution loss
-- belongs only to a Run that ended interrupted because its Session closed,
-- the one rule restore and the Renderer hold as well.
CREATE TRIGGER runs_recovery_insert BEFORE INSERT ON runs
WHEN (NEW.recovery_source_run_id IS NOT NULL AND
        (typeof(NEW.recovery_source_run_id)<>'blob' OR
         length(NEW.recovery_source_run_id)<>8 OR
         NEW.recovery_source_run_id=X'0000000000000000' OR
         NEW.recovery_source_run_id>=NEW.id))
    OR (NEW.execution_loss IS NOT NULL AND
        (typeof(NEW.execution_loss)<>'text' OR
         NEW.execution_loss NOT IN ('resource_exhaustion','unexpected') OR
         NEW.outcome IS NOT 'interrupted' OR
         NEW.cause IS NOT 'session_close'))
    OR (NEW.core_received_input IS NOT NULL AND
        (typeof(NEW.core_received_input)<>'integer' OR
         NEW.core_received_input NOT IN (0,1)))
    OR (NEW.unfinished_tool_names_json IS NOT NULL AND
        (typeof(NEW.unfinished_tool_names_json)<>'text' OR
         CASE WHEN json_valid(NEW.unfinished_tool_names_json)
             THEN json_type(NEW.unfinished_tool_names_json)<>'array' OR
                  json_array_length(NEW.unfinished_tool_names_json) NOT BETWEEN 1 AND 32
             ELSE 1 END))
BEGIN SELECT RAISE(ABORT, 'invalid run recovery'); END;

CREATE TRIGGER runs_recovery_update
BEFORE UPDATE OF recovery_source_run_id, execution_loss, core_received_input,
    unfinished_tool_names_json, outcome, cause ON runs
WHEN (NEW.recovery_source_run_id IS NOT NULL AND
        (typeof(NEW.recovery_source_run_id)<>'blob' OR
         length(NEW.recovery_source_run_id)<>8 OR
         NEW.recovery_source_run_id=X'0000000000000000' OR
         NEW.recovery_source_run_id>=NEW.id))
    OR (NEW.execution_loss IS NOT NULL AND
        (typeof(NEW.execution_loss)<>'text' OR
         NEW.execution_loss NOT IN ('resource_exhaustion','unexpected') OR
         NEW.outcome IS NOT 'interrupted' OR
         NEW.cause IS NOT 'session_close'))
    OR (NEW.core_received_input IS NOT NULL AND
        (typeof(NEW.core_received_input)<>'integer' OR
         NEW.core_received_input NOT IN (0,1)))
    OR (NEW.unfinished_tool_names_json IS NOT NULL AND
        (typeof(NEW.unfinished_tool_names_json)<>'text' OR
         CASE WHEN json_valid(NEW.unfinished_tool_names_json)
             THEN json_type(NEW.unfinished_tool_names_json)<>'array' OR
                  json_array_length(NEW.unfinished_tool_names_json) NOT BETWEEN 1 AND 32
             ELSE 1 END))
BEGIN SELECT RAISE(ABORT, 'invalid run recovery'); END;
