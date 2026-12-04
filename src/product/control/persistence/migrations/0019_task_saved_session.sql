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
