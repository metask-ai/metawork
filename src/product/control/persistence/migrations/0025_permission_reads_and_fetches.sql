-- Version two payload changes for MetaWork's permission decisions on reads
-- and fetches. task_permission_grants.payload gains the kinds
-- `sensitive_read` (with the `place` it is in) and `domain`;
-- task_ui_history.payload gains `policy_basis` beside `answered_by = policy`,
-- and a review audit's cause gains `sensitive_location` and
-- `unverifiable_target`. Both live inside typed JSON, so this adds no column
-- and changes no constraint; an older binary refuses this database before
-- decoding either.
SELECT 1;
