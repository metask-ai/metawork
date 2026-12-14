-- Where the data directory moved as a whole. Product Control writes a row in
-- the same transaction that moves the paths it recorded itself (Workspace
-- and Task roots, absolute file references, kept payloads) from old_root to
-- new_root. What history cannot rewrite, the conversation and AgentCore's
-- checkpoints, keeps the old paths; readers resolve those through these
-- rows. The repository's diffed tables never include this one.
CREATE TABLE data_root_relocations (
    sequence INTEGER PRIMARY KEY,
    old_root BLOB NOT NULL,
    new_root BLOB NOT NULL,
    CONSTRAINT data_root_relocations_old_root_type CHECK(typeof(old_root)='blob'),
    CONSTRAINT data_root_relocations_old_root_length CHECK(length(old_root) BETWEEN 2 AND 4096),
    CONSTRAINT data_root_relocations_new_root_type CHECK(typeof(new_root)='blob'),
    CONSTRAINT data_root_relocations_new_root_length CHECK(length(new_root) BETWEEN 2 AND 4096),
    CONSTRAINT data_root_relocations_distinct CHECK(old_root<>new_root)
);

CREATE UNIQUE INDEX data_root_relocations_pair ON data_root_relocations(old_root,new_root);
