-- The Task and the turn in it that started this one, as JSON; null where the
-- user or a schedule did. It is what lets that Task read this one. From here on
-- a message may also quote the brief a Task was started with.
ALTER TABLE tasks ADD COLUMN started_by_json TEXT;
ALTER TABLE tasks ADD CONSTRAINT tasks_started_by_valid CHECK(started_by_json IS NULL OR json_valid(started_by_json));
