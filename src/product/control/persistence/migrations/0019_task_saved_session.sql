-- A Task created from this version on keeps its Conversation as an AgentCore
-- saved session, the record the MetaCodes CLI reads and continues too, and
-- names it here by AgentCore's id: 24 lowercase hexadecimal digits.
--
-- A Task without one predates this and is restored from its checkpoint, as
-- before. Nothing converts one kind into the other.
ALTER TABLE tasks ADD COLUMN saved_session_id TEXT;

-- ADD COLUMN cannot carry a CHECK, so the column's domain is enforced the way
-- migration 10 enforced its own.
CREATE TRIGGER tasks_saved_session_id_insert BEFORE INSERT ON tasks
WHEN NEW.saved_session_id IS NOT NULL AND
 (typeof(NEW.saved_session_id)<>'text' OR length(NEW.saved_session_id)<>24 OR
  NEW.saved_session_id GLOB '*[^0-9a-f]*')
BEGIN SELECT RAISE(ABORT, 'invalid saved session identity'); END;

CREATE TRIGGER tasks_saved_session_id_update BEFORE UPDATE OF saved_session_id ON tasks
WHEN NEW.saved_session_id IS NOT NULL AND
 (typeof(NEW.saved_session_id)<>'text' OR length(NEW.saved_session_id)<>24 OR
  NEW.saved_session_id GLOB '*[^0-9a-f]*')
BEGIN SELECT RAISE(ABORT, 'invalid saved session identity'); END;

-- The record of how far a Task's Conversation can be brought back used to be
-- a checkpoint blob or nothing. A saved-session Task has no blob: AgentCore
-- keeps the Conversation, and the record says how far the saved session was
-- confirmed to reach. So the blob's three columns may be absent, exactly when
-- the Task names a saved session and the record names the same one.
ALTER TABLE tasks DROP CONSTRAINT tasks_checkpoint_complete;
ALTER TABLE tasks ADD CONSTRAINT tasks_checkpoint_complete CHECK((checkpoint_generation IS NULL AND checkpoint_byte_size IS NULL AND checkpoint_digest IS NULL AND checkpoint_logical_session_id IS NULL AND checkpoint_last_run_id IS NULL AND checkpoint_last_compact_id IS NULL AND checkpoint_model IS NULL AND checkpoint_terminal_kind IS NULL AND checkpoint_terminal_id IS NULL AND checkpoint_binding_epoch IS NULL) OR (checkpoint_logical_session_id IS NOT NULL AND checkpoint_last_run_id IS NOT NULL AND checkpoint_last_compact_id IS NOT NULL AND checkpoint_model IS NOT NULL AND checkpoint_terminal_kind IS NOT NULL AND checkpoint_terminal_id IS NOT NULL AND checkpoint_binding_epoch IS NOT NULL AND ((saved_session_id IS NULL AND checkpoint_generation IS NOT NULL AND checkpoint_byte_size IS NOT NULL AND checkpoint_digest IS NOT NULL) OR (saved_session_id IS NOT NULL AND checkpoint_generation IS NULL AND checkpoint_byte_size IS NULL AND checkpoint_digest IS NULL AND checkpoint_logical_session_id=CAST(saved_session_id AS BLOB)))));
