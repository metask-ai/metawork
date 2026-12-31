-- Whether Core compacted the Conversation by itself during a Run. Nothing
-- kept it before this migration, so every Run recorded until then says no.
ALTER TABLE runs ADD COLUMN context_compacted INTEGER NOT NULL DEFAULT 0;

-- ADD COLUMN cannot carry a CHECK, so the domain is enforced the way
-- migration 21 enforced its own.
CREATE TRIGGER runs_context_compacted_insert BEFORE INSERT ON runs
WHEN typeof(NEW.context_compacted)<>'integer' OR NEW.context_compacted NOT IN (0,1)
BEGIN SELECT RAISE(ABORT, 'invalid context compaction'); END;

CREATE TRIGGER runs_context_compacted_update BEFORE UPDATE OF context_compacted ON runs
WHEN typeof(NEW.context_compacted)<>'integer' OR NEW.context_compacted NOT IN (0,1)
BEGIN SELECT RAISE(ABORT, 'invalid context compaction'); END;
