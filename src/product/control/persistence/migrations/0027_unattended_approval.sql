-- Scheduled Tasks meet approval requests without stopping.
--
-- A schedule in the auto-review mode delegates its Task's approvals to the
-- reviewer, so delegation no longer requires an interactive Task.
ALTER TABLE tasks DROP CONSTRAINT tasks_delegated_permission;
ALTER TABLE tasks ADD CONSTRAINT tasks_delegated_permission CHECK(permission_review_delegated=0 OR permission_profile='approval_required');
--
-- Two meanings change inside values this adds no column for:
-- - runs.permission_interaction is now each Run's own. In a Task a schedule
--   created, only the occurrence's Run is `noninteractive`; a Run the user
--   starts there is `interactive`. Its domain is unchanged, and every Run
--   written before (all of a scheduled Task's Runs `noninteractive`) stays
--   valid.
-- - task_ui_history.payload's `state` gains `unanswered`: nobody answered an
--   unattended Run's request in time, so the step was denied and the Run went
--   on. `answered_by` stays null.
-- An older binary refuses this database before decoding either.
