-- Version two payload changes for MetaWork's permission decisions on reads
-- and fetches. task_permission_grants.payload gains the kinds
-- `sensitive_read` (with the `place` it is in and the `access` it covers)
-- and `domain`; task_ui_history.payload gains `policy_basis` beside
-- `answered_by = policy`, and a review audit's cause gains
-- `sensitive_location` and `unverifiable_target`. Both live inside typed
-- JSON, so this adds no column and changes no constraint; an older binary
-- refuses this database before decoding either.
--
-- Version 24 wrote exactly two kinds of policy answer: one a grant answered
-- (it names `grant_id`) and one a hard limit denied (it names none). Each
-- gains that basis here, so strict decoding keeps every Task it wrote.
UPDATE task_ui_history
SET payload = json_set(payload, '$.policy_basis', CASE WHEN json_type(payload, '$.grant_id') = 'integer' THEN 'grant' ELSE 'hard_limit' END)
WHERE json_extract(payload, '$.answered_by') = 'policy'
  AND IFNULL(json_type(payload, '$.policy_basis'), 'null') = 'null';
