-- Version two fields and one outcome of the reviewer's audit of a permission
-- request. task_ui_history.payload's `review` gains `duration_ms`, how long
-- the request was under review, and `usage`, the tokens the reviewer's model
-- reported using; its `outcome` gains `superseded`, a request answered or
-- ended while the reviewer still held it. All three live inside typed JSON,
-- so this adds no column and changes no constraint; an older binary refuses
-- this database before decoding any of them. Records written before stay
-- valid: both fields are absent there.
SELECT 1;
