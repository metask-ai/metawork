-- The reasoning effort a person chose for the model of a Task's next Run:
-- its name, or `unset` when nobody chose one for this Task. What the rules
-- pick by themselves is never written. Every version from this migration on
-- writes one of the two; null is a Task an earlier version wrote, until the
-- start that gives it what was chosen for its model.
ALTER TABLE tasks ADD COLUMN reasoning_effort TEXT;

-- ADD COLUMN cannot carry a CHECK, so the domain is enforced the way
-- migration 10 enforced its own.
CREATE TRIGGER tasks_reasoning_effort_insert BEFORE INSERT ON tasks
WHEN NEW.reasoning_effort IS NOT NULL AND
    (typeof(NEW.reasoning_effort)<>'text' OR
     NEW.reasoning_effort NOT IN ('unset','minimal','low','medium','high','xhigh','max'))
BEGIN SELECT RAISE(ABORT, 'invalid task reasoning effort'); END;

CREATE TRIGGER tasks_reasoning_effort_update BEFORE UPDATE OF reasoning_effort ON tasks
WHEN NEW.reasoning_effort IS NOT NULL AND
    (typeof(NEW.reasoning_effort)<>'text' OR
     NEW.reasoning_effort NOT IN ('unset','minimal','low','medium','high','xhigh','max'))
BEGIN SELECT RAISE(ABORT, 'invalid task reasoning effort'); END;
