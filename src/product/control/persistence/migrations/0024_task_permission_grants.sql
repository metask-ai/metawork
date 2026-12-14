-- Remembered permission answers of a Task: MetaWork's own grants, which
-- replace AgentCore Session grants. Each row is one typed grant record; the
-- Task deletes its rows in the same transaction it deletes itself.
--
-- Also the identity of two task_ui_history payload changes: `answered_by`
-- gains `policy`, and a record may carry the `grant_id` it created or used.
-- An older binary refuses this database before decoding either.
CREATE TABLE task_permission_grants (
    task_id BLOB NOT NULL,
    grant_id BLOB NOT NULL,
    ordinal INTEGER NOT NULL,
    payload TEXT NOT NULL,
    PRIMARY KEY(task_id,grant_id),
    FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE NO ACTION ON UPDATE NO ACTION DEFERRABLE INITIALLY DEFERRED,
    CONSTRAINT task_permission_grants_task_id_type CHECK(typeof(task_id)='blob'),
    CONSTRAINT task_permission_grants_task_id_length CHECK(length(task_id)=8),
    CONSTRAINT task_permission_grants_grant_id_type CHECK(typeof(grant_id)='blob'),
    CONSTRAINT task_permission_grants_grant_id_length CHECK(length(grant_id)=8),
    CONSTRAINT task_permission_grants_grant_id_domain CHECK(grant_id<>X'0000000000000000'),
    CONSTRAINT task_permission_grants_ordinal_type CHECK(typeof(ordinal)='integer'),
    CONSTRAINT task_permission_grants_ordinal_domain CHECK(ordinal>=0),
    CONSTRAINT task_permission_grants_ordinal_max CHECK(ordinal<=4294967295),
    CONSTRAINT task_permission_grants_payload_type CHECK(typeof(payload)='text'),
    CONSTRAINT task_permission_grants_payload_json CHECK(json_valid(payload))
);

CREATE UNIQUE INDEX task_permission_grants_order ON task_permission_grants(task_id,ordinal);
