-- The device-local mirror of one MetaTeam member's messages, per account
-- scope. Only a cache: rebuilt from MetaTeam whenever it cannot be trusted.

-- Which member a connection belonged to when last confirmed, so cached
-- history can show before the service answers again.
CREATE TABLE connection_owner (
    connection_id BLOB PRIMARY KEY,
    member_id TEXT NOT NULL
) STRICT;

CREATE TABLE sync_state (
    scope BLOB PRIMARY KEY,
    -- afterId cursor: the newest entry a global read committed.
    head_id TEXT,
    head_at_ms INTEGER,
    -- beforeId cursor: the oldest entry of the global range.
    tail_id TEXT,
    tail_at_ms INTEGER,
    history_complete INTEGER NOT NULL CHECK (history_complete IN (0, 1)),
    next_seq INTEGER NOT NULL,
    -- Never goes back, across a rebuild or a new store.
    revision INTEGER NOT NULL,
    -- Observations made before this revision are dropped at commit.
    reset_revision INTEGER NOT NULL,
    CHECK ((head_id IS NULL) = (head_at_ms IS NULL)),
    CHECK ((tail_id IS NULL) = (tail_at_ms IS NULL))
) STRICT;

CREATE TABLE messages (
    scope BLOB NOT NULL,
    message_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    sent_at_ms INTEGER NOT NULL,
    usable INTEGER NOT NULL CHECK (usable IN (0, 1)),
    unusable_reason TEXT CHECK (unusable_reason IN ('invalid', 'credential')),
    parser_version INTEGER NOT NULL,
    direction TEXT CHECK (direction IN ('in', 'out', 'self')),
    -- The sender as JSON, null for an unusable row.
    sender TEXT,
    body TEXT NOT NULL,
    truncated INTEGER NOT NULL CHECK (truncated IN (0, 1)),
    from_agent TEXT,
    -- JSON array of recipients and JSON object of read receipts by id.
    recipients TEXT NOT NULL,
    read_receipts TEXT NOT NULL,
    unread INTEGER NOT NULL CHECK (unread IN (0, 1)),
    related_ids TEXT NOT NULL,
    revision INTEGER NOT NULL,
    PRIMARY KEY (scope, message_id),
    CHECK ((usable = 1) = (unusable_reason IS NULL))
) STRICT;
CREATE INDEX messages_by_revision ON messages(scope, revision);
-- What is unread here, for clearing it against MetaTeam's count.
CREATE INDEX messages_unread ON messages(scope, revision) WHERE unread = 1;

CREATE TABLE conversation_messages (
    scope BLOB NOT NULL,
    peer_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    sent_at_ms INTEGER NOT NULL,
    seq INTEGER NOT NULL,
    PRIMARY KEY (scope, peer_id, message_id),
    FOREIGN KEY (scope, message_id) REFERENCES messages(scope, message_id)
) STRICT;
CREATE INDEX conversation_timeline ON conversation_messages(scope, peer_id, sent_at_ms, seq);
CREATE INDEX conversation_members ON conversation_messages(scope, message_id);

CREATE TABLE conversations (
    scope BLOB NOT NULL,
    peer_id TEXT NOT NULL,
    display_name TEXT NOT NULL,
    username TEXT,
    latest_id TEXT NOT NULL,
    latest_at_ms INTEGER NOT NULL,
    latest_seq INTEGER NOT NULL,
    history_complete INTEGER NOT NULL CHECK (history_complete IN (0, 1)),
    revision INTEGER NOT NULL,
    PRIMARY KEY (scope, peer_id)
) STRICT;
CREATE INDEX conversations_by_activity ON conversations(scope, latest_at_ms DESC, latest_seq DESC, peer_id);
