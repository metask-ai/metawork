-- Version one more ending of a permission request: task_ui_history.payload's
-- `state` gains `skipped_for_input`: the user inserted a message the model had
-- not seen yet, so the step was dropped and the Run went on. `answered_by`
-- stays null. It lives inside typed JSON, so this adds no column and changes no
-- constraint; an older binary refuses this database before decoding it.
SELECT 1;
