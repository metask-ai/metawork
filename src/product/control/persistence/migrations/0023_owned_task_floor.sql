-- A history owns the blob directories of the Task numbers from its floor up.
-- Lower numbers belong to an earlier history of the same data directory, set
-- aside by recovery; cleanup and Task deletion leave them alone. A history
-- written before the floor existed owns every number, as it always did.
ALTER TABLE history_state ADD COLUMN owned_task_floor BLOB NOT NULL DEFAULT X'0000000000000001';
ALTER TABLE history_state ADD CONSTRAINT history_state_owned_task_floor_type CHECK(typeof(owned_task_floor)='blob');
ALTER TABLE history_state ADD CONSTRAINT history_state_owned_task_floor_length CHECK(length(owned_task_floor)=8);
ALTER TABLE history_state ADD CONSTRAINT history_state_owned_task_floor_domain CHECK(owned_task_floor<>X'0000000000000000');
