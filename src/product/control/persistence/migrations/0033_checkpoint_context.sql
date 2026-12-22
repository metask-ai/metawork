-- How much of its model's window a checkpoint's Conversation took up, as Core
-- last measured it, so a Task can show it before a Session is restored. The
-- source goes with it because `checkpoint_model` alone does not say whose
-- model it was.
ALTER TABLE tasks ADD COLUMN checkpoint_context_source_id BLOB;
ALTER TABLE tasks ADD COLUMN checkpoint_context_used_tokens BLOB;
ALTER TABLE tasks ADD COLUMN checkpoint_context_window_tokens BLOB;

-- ADD COLUMN cannot carry a CHECK, so the domain is enforced the way
-- migration 10 enforced its own. The three are one reading of one
-- checkpoint: all there or none, and none without it. A checkpoint written
-- before this migration has none.
CREATE TRIGGER tasks_checkpoint_context_insert BEFORE INSERT ON tasks
WHEN (NEW.checkpoint_context_source_id IS NOT NULL OR
      NEW.checkpoint_context_used_tokens IS NOT NULL OR
      NEW.checkpoint_context_window_tokens IS NOT NULL) AND
    (typeof(NEW.checkpoint_context_source_id)<>'blob' OR
     length(NEW.checkpoint_context_source_id)=0 OR
     typeof(NEW.checkpoint_context_used_tokens)<>'blob' OR
     length(NEW.checkpoint_context_used_tokens)<>8 OR
     typeof(NEW.checkpoint_context_window_tokens)<>'blob' OR
     length(NEW.checkpoint_context_window_tokens)<>8 OR
     NEW.checkpoint_context_window_tokens=X'0000000000000000' OR
     NEW.checkpoint_generation IS NULL)
BEGIN SELECT RAISE(ABORT, 'invalid checkpoint context'); END;

CREATE TRIGGER tasks_checkpoint_context_update
BEFORE UPDATE OF checkpoint_context_source_id, checkpoint_context_used_tokens,
    checkpoint_context_window_tokens, checkpoint_generation ON tasks
WHEN (NEW.checkpoint_context_source_id IS NOT NULL OR
      NEW.checkpoint_context_used_tokens IS NOT NULL OR
      NEW.checkpoint_context_window_tokens IS NOT NULL) AND
    (typeof(NEW.checkpoint_context_source_id)<>'blob' OR
     length(NEW.checkpoint_context_source_id)=0 OR
     typeof(NEW.checkpoint_context_used_tokens)<>'blob' OR
     length(NEW.checkpoint_context_used_tokens)<>8 OR
     typeof(NEW.checkpoint_context_window_tokens)<>'blob' OR
     length(NEW.checkpoint_context_window_tokens)<>8 OR
     NEW.checkpoint_context_window_tokens=X'0000000000000000' OR
     NEW.checkpoint_generation IS NULL)
BEGIN SELECT RAISE(ABORT, 'invalid checkpoint context'); END;
