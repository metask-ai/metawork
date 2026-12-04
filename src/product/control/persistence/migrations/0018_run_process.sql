ALTER TABLE run_tools ADD COLUMN after_output_count INTEGER;

CREATE TRIGGER run_tools_anchor_insert BEFORE INSERT ON run_tools
WHEN NEW.after_output_count IS NOT NULL AND
    (typeof(NEW.after_output_count)<>'integer' OR NEW.after_output_count NOT BETWEEN 0 AND 4294967295)
BEGIN SELECT RAISE(ABORT, 'invalid tool anchor'); END;

CREATE TRIGGER run_tools_anchor_update BEFORE UPDATE OF after_output_count ON run_tools
WHEN NEW.after_output_count IS NOT NULL AND
    (typeof(NEW.after_output_count)<>'integer' OR NEW.after_output_count NOT BETWEEN 0 AND 4294967295)
BEGIN SELECT RAISE(ABORT, 'invalid tool anchor'); END;

CREATE TABLE run_thinking (
    task_id BLOB NOT NULL CHECK(typeof(task_id)='blob' AND length(task_id)=8 AND task_id<>X'0000000000000000'),
    run_id BLOB NOT NULL CHECK(typeof(run_id)='blob' AND length(run_id)=8 AND run_id<>X'0000000000000000'),
    activity_order BLOB NOT NULL CHECK(typeof(activity_order)='blob' AND length(activity_order)=8 AND activity_order<>X'0000000000000000'),
    ordinal INTEGER NOT NULL CHECK(typeof(ordinal)='integer' AND ordinal BETWEEN 0 AND 4294967295),
    after_output_count INTEGER NOT NULL CHECK(typeof(after_output_count)='integer' AND after_output_count BETWEEN 0 AND 4294967295),
    text BLOB NOT NULL CHECK(typeof(text)='blob' AND length(text)<=262144),
    redacted INTEGER NOT NULL CHECK(redacted IN (0,1)),
    truncated INTEGER NOT NULL CHECK(truncated IN (0,1)),
    elapsed_ms BLOB CHECK(elapsed_ms IS NULL OR (typeof(elapsed_ms)='blob' AND length(elapsed_ms)=8)),
    bytes BLOB NOT NULL CHECK(typeof(bytes)='blob' AND length(bytes)=8 AND bytes<>X'0000000000000000'),
    PRIMARY KEY(task_id,run_id,activity_order),
    UNIQUE(task_id,run_id,ordinal),
    FOREIGN KEY(task_id,run_id) REFERENCES runs(task_id,id) DEFERRABLE INITIALLY DEFERRED
);
