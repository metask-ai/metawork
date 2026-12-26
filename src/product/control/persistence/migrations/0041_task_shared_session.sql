-- The saved session a Task shares with other products. A Task from before
-- this migration has none and is never given one. `share_state` says whether
-- there is a binding: `shared` has all of it, `none` and `detached_copy` have
-- nothing. `share_root` is the only place the shared directory's path is kept.
ALTER TABLE tasks ADD COLUMN share_state TEXT NOT NULL DEFAULT 'none';
ALTER TABLE tasks ADD COLUMN shared_session_id TEXT;
ALTER TABLE tasks ADD COLUMN share_origin TEXT;
ALTER TABLE tasks ADD COLUMN share_root BLOB;
-- Whether the shared directory was seen to hold the Conversation. The id is
-- saved before the session is made, so until then it may never have been.
ALTER TABLE tasks ADD COLUMN share_published INTEGER;
-- The user deleted the Task; its shared copy goes first and the Task last.
ALTER TABLE tasks ADD COLUMN share_deleting INTEGER;
-- What both sides last agreed on.
ALTER TABLE tasks ADD COLUMN synced_title BLOB;
ALTER TABLE tasks ADD COLUMN synced_archived INTEGER;
-- The shared copy as last confirmed: AgentCore's identity of that version,
-- how many messages it held and the SHA-256 of the last of them.
ALTER TABLE tasks ADD COLUMN own_content_id TEXT;
ALTER TABLE tasks ADD COLUMN own_count BLOB;
ALTER TABLE tasks ADD COLUMN own_tail_digest BLOB;
-- The last Run and compaction as AgentCore itself named them in the checkpoint,
-- where that is not `checkpoint_last_run_id` and `checkpoint_last_compact_id`:
-- it names none from before a Conversation was opened from the shared copy.
ALTER TABLE tasks ADD COLUMN checkpoint_told_run_id BLOB;
ALTER TABLE tasks ADD COLUMN checkpoint_told_compact_id BLOB;

-- `typeof` is never NULL, so no missing value passes by making a check NULL.
ALTER TABLE tasks ADD CONSTRAINT tasks_share_state_domain CHECK(share_state IN ('none','shared','detached_copy'));
ALTER TABLE tasks ADD CONSTRAINT tasks_share_binding CHECK(
    CASE WHEN share_state='shared' THEN
        typeof(shared_session_id)='text' AND length(shared_session_id)=24 AND
        shared_session_id NOT GLOB '*[^0-9a-f]*' AND
        typeof(share_origin)='text' AND share_origin IN ('metawork','metacodes') AND
        typeof(share_root)='blob' AND length(share_root)>0 AND
        typeof(share_published)='integer' AND share_published IN (0,1) AND
        typeof(share_deleting)='integer' AND share_deleting IN (0,1)
    ELSE
        shared_session_id IS NULL AND share_origin IS NULL AND share_root IS NULL AND
        share_published IS NULL AND share_deleting IS NULL AND
        synced_title IS NULL AND own_content_id IS NULL
    END);
ALTER TABLE tasks ADD CONSTRAINT tasks_share_synced CHECK(
    CASE WHEN synced_title IS NULL THEN synced_archived IS NULL
    ELSE typeof(synced_title)='blob' AND typeof(synced_archived)='integer' AND synced_archived IN (0,1) END);
ALTER TABLE tasks ADD CONSTRAINT tasks_share_own CHECK(
    CASE WHEN own_content_id IS NULL THEN own_count IS NULL AND own_tail_digest IS NULL
    ELSE typeof(own_content_id)='text' AND length(own_content_id) BETWEEN 1 AND 256 AND
        typeof(own_count)='blob' AND length(own_count)=8 AND
        (own_tail_digest IS NULL OR (typeof(own_tail_digest)='blob' AND length(own_tail_digest)=32))
    END);
ALTER TABLE tasks ADD CONSTRAINT tasks_checkpoint_told CHECK(
    CASE WHEN checkpoint_told_run_id IS NULL THEN checkpoint_told_compact_id IS NULL
    ELSE checkpoint_generation IS NOT NULL AND
        typeof(checkpoint_told_run_id)='blob' AND length(checkpoint_told_run_id)=8 AND
        typeof(checkpoint_told_compact_id)='blob' AND length(checkpoint_told_compact_id)=8
    END);

-- One session belongs to one Task.
CREATE UNIQUE INDEX tasks_shared_session_id ON tasks(shared_session_id) WHERE shared_session_id IS NOT NULL;

-- How a Run stands to the shared copy. Nothing says so of the Runs from before
-- this migration, and `unknown` never counts as saved.
ALTER TABLE runs ADD COLUMN shared_copy TEXT NOT NULL DEFAULT 'unknown';
ALTER TABLE runs ADD CONSTRAINT runs_shared_copy_domain CHECK(shared_copy IN ('unknown','saved','unsaved','left_out','rewound'));

-- Messages of the shared copy MetaWork did not write, by where they belong.
-- Their text stays in the shared copy.
CREATE TABLE task_foreign_segments (
    task_id BLOB NOT NULL,
    ordinal INTEGER NOT NULL,
    after_run_id BLOB,
    first_message BLOB NOT NULL,
    last_message BLOB NOT NULL,
    kind TEXT NOT NULL,
    PRIMARY KEY(task_id,ordinal),
    FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE NO ACTION ON UPDATE NO ACTION DEFERRABLE INITIALLY DEFERRED,
    CONSTRAINT task_foreign_segments_task_id_type CHECK(typeof(task_id)='blob'),
    CONSTRAINT task_foreign_segments_task_id_length CHECK(length(task_id)=8),
    CONSTRAINT task_foreign_segments_ordinal_type CHECK(typeof(ordinal)='integer'),
    CONSTRAINT task_foreign_segments_ordinal_domain CHECK(ordinal>=0),
    CONSTRAINT task_foreign_segments_ordinal_max CHECK(ordinal<=4294967295),
    CONSTRAINT task_foreign_segments_after_run_id CHECK(after_run_id IS NULL OR (typeof(after_run_id)='blob' AND length(after_run_id)=8 AND after_run_id<>X'0000000000000000')),
    CONSTRAINT task_foreign_segments_range CHECK(typeof(first_message)='blob' AND length(first_message)=8 AND typeof(last_message)='blob' AND length(last_message)=8 AND first_message<=last_message),
    CONSTRAINT task_foreign_segments_kind_domain CHECK(kind IN ('interrupted_run','metacodes','other'))
);
