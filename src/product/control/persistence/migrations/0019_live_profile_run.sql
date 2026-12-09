ALTER TABLE tasks ADD COLUMN last_live_profile_run_id BLOB NOT NULL DEFAULT X'0000000000000000';

-- Pre-migration histories do not identify which selection changed the Core
-- profile. Only an uncovered later Run and a noninitial selection could
-- leave an older checkpoint with stale grants.
UPDATE tasks SET last_live_profile_run_id = (
    SELECT max(runs.id) FROM runs WHERE runs.task_id = tasks.id
      AND runs.id > tasks.checkpoint_last_run_id
) WHERE approval_revision > X'0000000000000001' AND EXISTS (
    SELECT 1 FROM runs WHERE runs.task_id = tasks.id
      AND runs.id > tasks.checkpoint_last_run_id
);

CREATE TRIGGER tasks_live_profile_run_insert BEFORE INSERT ON tasks
WHEN typeof(NEW.last_live_profile_run_id)<>'blob' OR length(NEW.last_live_profile_run_id)<>8
BEGIN SELECT RAISE(ABORT, 'invalid live profile run'); END;

CREATE TRIGGER tasks_live_profile_run_update BEFORE UPDATE OF last_live_profile_run_id ON tasks
WHEN typeof(NEW.last_live_profile_run_id)<>'blob' OR length(NEW.last_live_profile_run_id)<>8
BEGIN SELECT RAISE(ABORT, 'invalid live profile run'); END;
