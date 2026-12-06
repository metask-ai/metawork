-- A Task whose Conversation is an AgentCore saved session shares that session
-- with the MetaCodes CLI and with imports, so the saved session can hold
-- messages no Run of the Task produced. To tell them apart, a Run that was
-- confirmed into the saved session records the last Conversation position it
-- reaches; `conversation_position` already records its first. Positions
-- outside every Run's range belong to something else, and the Task shows them
-- from the saved session itself.
--
-- Null on a Run that was never confirmed into a saved session: every Run of a
-- Task restored from checkpoints, and a Run that ended without confirmation.
ALTER TABLE runs ADD COLUMN conversation_end BLOB;

-- ADD COLUMN cannot carry a CHECK, so the column's domain is enforced the way
-- migration 10 enforced its own. A Run cannot end before it began.
CREATE TRIGGER runs_conversation_end_insert BEFORE INSERT ON runs
WHEN NEW.conversation_end IS NOT NULL AND
 (typeof(NEW.conversation_end)<>'blob' OR length(NEW.conversation_end)<>8 OR
  NEW.conversation_position IS NULL OR NEW.conversation_end<NEW.conversation_position)
BEGIN SELECT RAISE(ABORT, 'invalid run conversation end'); END;

CREATE TRIGGER runs_conversation_end_update
BEFORE UPDATE OF conversation_end, conversation_position ON runs
WHEN NEW.conversation_end IS NOT NULL AND
 (typeof(NEW.conversation_end)<>'blob' OR length(NEW.conversation_end)<>8 OR
  NEW.conversation_position IS NULL OR NEW.conversation_end<NEW.conversation_position)
BEGIN SELECT RAISE(ABORT, 'invalid run conversation end'); END;
