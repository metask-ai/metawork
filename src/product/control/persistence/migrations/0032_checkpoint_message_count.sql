-- How many messages a checkpoint's Conversation had when it was exported, in
-- the numbering `runs.conversation_position` is recorded in. The checkpoint
-- holds only what the last compaction kept, so the Session restored from it
-- counts fewer; the difference is what its own numbers are short of, and
-- without it a recorded position would name another turn's message.
ALTER TABLE tasks ADD COLUMN checkpoint_message_count BLOB;

-- ADD COLUMN cannot carry a CHECK, so the domain is enforced the way
-- migration 10 enforced its own. The count belongs to a checkpoint; a
-- checkpoint written before this migration has none.
CREATE TRIGGER tasks_checkpoint_message_count_insert BEFORE INSERT ON tasks
WHEN NEW.checkpoint_message_count IS NOT NULL AND
    (typeof(NEW.checkpoint_message_count)<>'blob' OR
     length(NEW.checkpoint_message_count)<>8 OR
     NEW.checkpoint_generation IS NULL)
BEGIN SELECT RAISE(ABORT, 'invalid checkpoint message count'); END;

CREATE TRIGGER tasks_checkpoint_message_count_update
BEFORE UPDATE OF checkpoint_message_count, checkpoint_generation ON tasks
WHEN NEW.checkpoint_message_count IS NOT NULL AND
    (typeof(NEW.checkpoint_message_count)<>'blob' OR
     length(NEW.checkpoint_message_count)<>8 OR
     NEW.checkpoint_generation IS NULL)
BEGIN SELECT RAISE(ABORT, 'invalid checkpoint message count'); END;

-- Nothing recorded whether a Run had compacted by itself before a restore,
-- so a position written until now may already name another turn. All of them
-- go, together with the boundary they were compared with: messages sent
-- before this migration can no longer be edited, and the ones sent after it
-- are numbered from what the restored checkpoint holds.
UPDATE runs SET conversation_position = NULL WHERE conversation_position IS NOT NULL;
UPDATE tasks SET compact_boundary = X'0000000000000000'
WHERE compact_boundary <> X'0000000000000000';
