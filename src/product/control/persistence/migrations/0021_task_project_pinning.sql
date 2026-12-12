ALTER TABLE tasks ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;
ALTER TABLE workspaces ADD COLUMN project_pinned INTEGER NOT NULL DEFAULT 0;

CREATE TRIGGER tasks_pinned_insert BEFORE INSERT ON tasks
WHEN typeof(NEW.pinned)<>'integer' OR NEW.pinned NOT IN (0,1)
BEGIN SELECT RAISE(ABORT, 'invalid task pin'); END;

CREATE TRIGGER tasks_pinned_update BEFORE UPDATE OF pinned ON tasks
WHEN typeof(NEW.pinned)<>'integer' OR NEW.pinned NOT IN (0,1)
BEGIN SELECT RAISE(ABORT, 'invalid task pin'); END;

-- A pin belongs to the project entry: an entry removed or never added
-- cannot keep one.
CREATE TRIGGER workspaces_project_pinned_insert BEFORE INSERT ON workspaces
WHEN typeof(NEW.project_pinned)<>'integer' OR NEW.project_pinned NOT IN (0,1)
 OR (NEW.project_pinned=1 AND NEW.project_entry<>1)
BEGIN SELECT RAISE(ABORT, 'invalid project pin'); END;

CREATE TRIGGER workspaces_project_pinned_update BEFORE UPDATE OF project_pinned,project_entry ON workspaces
WHEN typeof(NEW.project_pinned)<>'integer' OR NEW.project_pinned NOT IN (0,1)
 OR (NEW.project_pinned=1 AND NEW.project_entry<>1)
BEGIN SELECT RAISE(ABORT, 'invalid project pin'); END;
