//! The Session's product-facing surface: the inputs, options, limits and
//! outcomes a caller names to open, restore, run and close a Session.
//!
//! Everything here is plain data. A value that retains a live Session or
//! Runtime belongs in `port.zig`, which states that boundary, or in the
//! implementation itself. Keeping these declarations out of the
//! implementation is what lets a caller name them without the AgentCore
//! archive; `contract.zig` states the rule.

const std = @import("std");
const sdk = @import("metask_agentcore");
const wire = sdk.types;
const control = @import("control.zig");
const multimodal = @import("multimodal.zig");
const image_generation = @import("../image_generation.zig");
const image_http = @import("agent_http_transport");
const catalog = @import("agent_catalog");
const mcp_catalog = @import("agent_mcp_catalog");
const checkpoint = @import("agent_checkpoint");
const checkpoint_restore = @import("agent_checkpoint_restore");
const model_binding = @import("agent_model_binding");

const ModelBinding = model_binding.ModelBinding;
const PermissionMode = control.PermissionMode;
const ShellPolicy = control.ShellPolicy;
const SessionState = control.SessionState;
const SessionDisposition = control.SessionDisposition;
const InputObservation = control.InputObservation;
const InputPart = multimodal.InputPart;
const CatalogLease = catalog.Lease;
const McpSelection = mcp_catalog.Selection;
const McpActivation = mcp_catalog.Activation;
const CheckpointLimits = checkpoint.Limits;
const CheckpointSource = checkpoint_restore.Source;
const CheckpointRestoreExpectation = checkpoint_restore.Expectation;

pub const ImageGenerationTestOptions = struct {
    transport: image_http.Transport,
    limits: image_generation.Limits = .{},
};
/// Binding bytes are borrowed only through preparation. Effect contexts remain
/// borrowed through Run quiescence and are retained by the Host execution owner.
pub const ImageGenerationRunInput = struct {
    binding: image_generation.BindingInput,
    transport: image_http.Transport,
};
/// Extra same-turn re-issues this Host grants a Run whose accepted stream
/// failed without an answer after it showed output: a stall, a stream that
/// ended before its stop report, or a dropped connection. It never covers a
/// server-declared error or a local decode failure, and it is additional to
/// the one re-issue every request already has of its own while it started no
/// tool call. Two matches the reference implementation's headless value; each
/// spend re-bills that request's whole input, so the Host stays deliberately
/// low until there is evidence about how often drops arrive consecutively.
pub const stream_retry_budget: u32 = 2;
pub const max_submitted_inputs: usize = @intCast(wire.MAX_SUBMITTED_INPUTS_V1);
pub const max_submitted_input_bytes: usize = @intCast(wire.MAX_SUBMITTED_INPUT_BYTES_V1);
pub const Protocol = @import("agent_protocol").Protocol;
pub const PermissionModeUpdate = struct {
    changed: bool,
    policy_generation: u64,
};

/// What `describe` reports about the Conversation: the numbering every rewind
/// position is expressed in.
///
/// Positions are 1-based over the full history, the compacted prefix
/// included, and a plain turn occupies two of them: the user message, then
/// the assistant reply. A caller about to submit a Run input therefore names
/// that input's own position as `message_count + 1` -- and must read this
/// again before the next submission rather than counting its own records,
/// because tool results and runtime text occupy positions too.
///
/// Measured against the real Core: a compaction leaves `message_count`
/// unchanged and only raises `compact_boundary`, so a position recorded once
/// stays valid for as long as its message is above the boundary.
pub const ConversationBounds = struct {
    message_count: u64,
    /// Positions at or below this have been summarized away. The invariant
    /// `compact_boundary <= message_count` is Core's, not ours.
    compact_boundary: u64,
};

/// Why a rewind was refused. Each of these means something different to the
/// caller, so none of them may be collapsed into one failure.
pub const RewindRefusal = enum {
    /// The position is zero: nothing names message zero.
    invalid_position,
    /// The position is past the end of the Conversation. Reaching this means
    /// the recorded position and Core's history disagree -- a restore from an
    /// older checkpoint, say -- not that the user asked for anything invalid.
    out_of_range,
    /// The position is at or below `compact_boundary`: its message was
    /// summarized away and can no longer be named. This one is by design and
    /// is the only refusal a caller may present to the user as such.
    compacted,
    /// The position names a message that is not a user message. A caller that
    /// records `message_count + 1` at submission can only reach this by
    /// having mapped a position wrongly, so it means *our* bug, and must stay
    /// reportable as one instead of being shown as an unsupported operation.
    not_user_message,
};

pub const RewindOutcome = union(enum) {
    /// Core dropped the named user message and everything after it. Only the
    /// Conversation changed: files and other effects of the dropped turns
    /// stay, which is the one thing a caller's confirmation step has to say.
    rewound,
    /// The Conversation already ends before the named position, so there was
    /// nothing to drop and Core was not called. A Run whose input never
    /// reached Core leaves its recorded position exactly here.
    unchanged,
    refused: struct {
        refusal: RewindRefusal,
        /// Where the refusal was decided. `host` is this Host's own check
        /// against the `describe` it just took; `core` means Core refused a
        /// position that check had admitted, so the two readings of the same
        /// history disagree -- as much our bug as `not_user_message` is.
        source: enum { host, core },
    },
};

pub const PermissionInteraction = enum {
    interactive,
    noninteractive,
};

/// The most text one user instruction document contributes, in UTF-8 bytes.
/// The caller reads and truncates at a code point boundary; the Agent only
/// checks the result.
pub const max_instruction_text_bytes: usize = 32 * 1024;
pub const max_instruction_path_bytes: usize = 4096;

/// A file of the user's own instructions, as the caller read it. The Agent
/// decides how it becomes a prompt section; the caller never names one.
pub const InstructionDocument = struct {
    /// Absolute path the text was read from, shown to the model as its source.
    path: []const u8,
    /// Non-empty UTF-8 with no NUL, at most `max_instruction_text_bytes`.
    text: []const u8,
    /// The file held more than `text`.
    truncated: bool,
};

/// The documents a Session's next Run is to carry. A missing one carries no
/// section, so an empty value restores the base profile.
pub const Instructions = struct {
    global: ?InstructionDocument = null,
    project: ?InstructionDocument = null,
};

/// Which supplied documents Core accepted. Core refuses a profile as a whole;
/// a document it would not take is left out rather than costing the other.
pub const InstructionsApplied = struct {
    global: bool = false,
    project: bool = false,
};

/// Whether `path` can be a document's source line: non-empty UTF-8 with no
/// control character, at most `max_instruction_path_bytes`. A caller asks
/// before reading, so a path this refuses costs only its own document.
pub fn validInstructionPath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_instruction_path_bytes or !std.unicode.utf8ValidateSlice(path))
        return false;
    // The path is one header line.
    for (path) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

pub fn validateInstructions(value: Instructions) error{InvalidInstructions}!void {
    for ([_]?InstructionDocument{ value.global, value.project }) |entry| {
        const document = entry orelse continue;
        if (!validInstructionPath(document.path)) return error.InvalidInstructions;
        if (document.text.len == 0 or document.text.len > max_instruction_text_bytes or
            !std.unicode.utf8ValidateSlice(document.text) or
            std.mem.indexOfScalar(u8, document.text, 0) != null)
            return error.InvalidInstructions;
    }
}

pub const McpActivationUnavailableReason = enum {
    refresh_failed,
    refresh_rejected,
    invalid_catalog,
    resource_limit,
    generation_mismatch,
    binding_mismatch,
    invalid_selection,
};

pub const McpConfigurationApplyOutcome = enum {
    applied,
    superseded,
    rejected,
};

pub const McpActivationOutcome = union(enum) {
    empty,
    activated: *McpActivation,
    unavailable: McpActivationUnavailableReason,
};

pub const BeginRunFailure = struct {
    err: Error,
    session_disposition: SessionDisposition,
};

pub const CloseOutcome = union(enum) {
    closed,
    failure: struct {
        err: Error,
        session_disposition: SessionDisposition,
    },

    /// A close that could not reach the Session is a failure, never a close:
    /// `closed` would tell the caller its Session is gone when it may still
    /// be running.
    pub const link_unreachable: std.meta.Tag(@This()) = .failure;
};

pub const WorkspaceTrust = union(enum) {
    temporary: []const u8,
    explicitly_trusted,
};

pub const WorkspaceInput = struct {
    canonical_root: []const u8,
    trust: WorkspaceTrust,
};

pub const SelectedSkill = multimodal.SelectedSkill;

pub const MultimodalInput = struct {
    /// Ordered borrowed blocks, copied/encoded before prepareRun returns.
    parts: []const InputPart,
    /// The Skill the user selected for this message, sent as the Run's one
    /// Host context block. Borrowed until prepareRun returns.
    selected_skill: ?SelectedSkill = null,
};

pub const RunInput = union(enum) {
    multimodal: MultimodalInput,
    text: []const u8,
    skill: struct {
        skill_id: []const u8,
        catalog_revision: []const u8,
        argument_values: []const []const u8,
    },
};

pub const OperationIdFloor = struct {
    last_run_id: u64 = 0,
    last_compact_id: u64 = 0,
    last_ui_request_id: u64 = 0,
};

/// AgentCore's name for a saved session: 24 lowercase hexadecimal digits.
/// Anything else names no session, so an id never becomes part of a path.
pub const SavedSessionId = struct {
    bytes: [length]u8,

    pub const length = 24;

    pub fn parse(text: []const u8) ?SavedSessionId {
        if (text.len != length) return null;
        for (text) |byte| switch (byte) {
            '0'...'9', 'a'...'f' => {},
            else => return null,
        };
        return .{ .bytes = text[0..length].* };
    }

    pub fn slice(self: *const SavedSessionId) []const u8 {
        return &self.bytes;
    }

    pub fn eql(self: SavedSessionId, other: SavedSessionId) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }
};

/// Where a Session's Conversation lives between processes.
pub const SavedSession = union(enum) {
    /// Nowhere AgentCore reads back: only a checkpoint restores it.
    none,
    /// AgentCore saves it as a new session, in the place and format the
    /// MetaCodes CLI saves its own, so either can continue the other's.
    create,
    /// AgentCore opens this saved session and appends to it.
    open: SavedSessionId,
};

/// What AgentCore holds of a saved Session, read while it is idle.
///
/// AgentCore writes the saved session after every Run, compact and rewind,
/// and does not report a write that failed. A caller that needs to know the
/// saved session reaches the live Conversation compares the two sides.
pub const SavedSessionState = struct {
    session_id: SavedSessionId,
    /// Messages in the live Conversation; a compaction does not lower it.
    message_count: u64,
    /// Messages in the saved session; zero before its first write.
    saved_message_count: u64,
    /// How far the live Conversation has been summarized away.
    compact_boundary: u64,
    /// The same boundary as the saved session records it.
    saved_compact_boundary: u64,

    /// Both numbers, because a compaction moves only the boundary: a saved
    /// session with every message and an older boundary would be reopened
    /// uncompacted.
    pub fn reachesConversation(self: SavedSessionState) bool {
        return self.saved_message_count >= self.message_count and
            self.saved_compact_boundary >= self.compact_boundary;
    }
};

/// The agents whose saved session files AgentCore converts into a saved
/// session of its own. The names are AgentCore's.
pub const SavedSessionSource = enum {
    claude_code,
    codex,
    workbuddy,
    dsh,

    pub fn name(self: SavedSessionSource) []const u8 {
        return switch (self) {
            .claude_code => "claude-code",
            .codex => "codex",
            .workbuddy => "workbuddy",
            .dsh => "dsh",
        };
    }

    pub fn named(text: []const u8) ?SavedSessionSource {
        for (std.enums.values(SavedSessionSource)) |source| if (std.mem.eql(u8, source.name(), text)) return source;
        return null;
    }
};

/// One saved session of a Workspace as AgentCore lists it, whoever saved it:
/// MetaWork, the MetaCodes CLI, or an import.
pub const SavedSessionEntry = struct {
    session_id: SavedSessionId,
    /// AgentCore's title for it; may be empty.
    title: []const u8,
    message_count: u64,
    /// When it was last written, in milliseconds since the Unix epoch.
    modified_unix_ms: u64,
};

/// The most sessions one listing carries; the newest are kept.
pub const max_saved_session_entries: usize = 200;
/// The most bytes of a listed title that are kept.
pub const max_saved_session_title_bytes: usize = 256;

pub const SavedSessionList = struct {
    /// Newest first.
    sessions: []const SavedSessionEntry,
    /// The Workspace has more sessions than `sessions` holds.
    truncated: bool,
};

/// The most messages one read returns.
pub const max_saved_page_messages: u32 = 32;
/// The most blocks of one message that are kept.
pub const max_saved_message_blocks: usize = 64;
/// The most bytes of a text block that are kept. Messages are read to be
/// shown, so a block is cut rather than a page growing without bound.
pub const max_saved_text_bytes: usize = 16 * 1024;
/// The most bytes kept of a tool call's input and of its result.
pub const max_saved_tool_bytes: usize = 2 * 1024;

pub const SavedMessageRole = enum { user, assistant };

pub const SavedBlockKind = enum { text, tool_use, tool_result, image };

/// One block of a saved message, reduced to what a reader is shown. An
/// image's bytes and a model's thinking stay in AgentCore.
pub const SavedBlock = struct {
    kind: SavedBlockKind,
    /// The text; a tool call's input; a tool result's content. Empty for an
    /// image.
    text: []const u8 = "",
    /// The tool a `tool_use` calls. Empty otherwise.
    name: []const u8 = "",
    /// Whether a `tool_result` reports a failure.
    is_error: bool = false,
    /// `text` was cut to this read's bound.
    truncated: bool = false,
};

pub const SavedMessage = struct {
    /// The message's place in the Conversation, counted from zero. Position
    /// `index + 1` is what `rewind_to_user_message` and
    /// `ConversationBounds.message_count` count.
    index: u64,
    role: SavedMessageRole,
    /// Without the text AgentCore marks as added by a Host or the harness,
    /// so a message may have none.
    blocks: []const SavedBlock,
    /// The message has more blocks than `blocks` holds.
    truncated: bool = false,
};

/// Messages `[offset, offset + messages.len)` of a saved session.
pub const SavedSessionPage = struct {
    /// Messages in the saved session; a compaction does not lower it.
    total: u64,
    /// Messages below this index were summarized away for the model. They
    /// are still read.
    compact_boundary: u64,
    messages: []const SavedMessage,
};

/// What AgentCore wrote of a saved session into a directory, masked for
/// leaving the device: the transcript always, the rest when the session has
/// it. The file names are AgentCore's and are what a feedback report carries.
pub const SavedSessionExport = struct {
    transcript: ?File = null,
    meta: ?File = null,
    spans: ?File = null,

    pub const File = struct {
        bytes: u64,
        /// Lines in which AgentCore masked a secret.
        masked_lines: u64,
    };

    pub const Kind = enum {
        transcript,
        meta,
        spans,

        pub fn name(self: Kind) []const u8 {
            return switch (self) {
                .transcript => "transcript.jsonl",
                .meta => "meta.json",
                .spans => "spans.jsonl",
            };
        }

        pub fn named(text: []const u8) ?Kind {
            for (std.enums.values(Kind)) |kind| if (std.mem.eql(u8, kind.name(), text)) return kind;
            return null;
        }
    };

    pub fn slot(self: *SavedSessionExport, kind: Kind) *?File {
        return switch (kind) {
            .transcript => &self.transcript,
            .meta => &self.meta,
            .spans => &self.spans,
        };
    }

    pub fn file(self: SavedSessionExport, kind: Kind) ?File {
        return switch (kind) {
            .transcript => self.transcript,
            .meta => self.meta,
            .spans => self.spans,
        };
    }
};

/// A reported session AgentCore saved as a new session of a Workspace.
pub const SavedSessionImport = struct {
    session_id: SavedSessionId,
    message_count: u64,
};

pub const SessionOpenOptions = struct {
    /// Which Task this Session belongs to, and at which binding epoch.
    ///
    /// Product's own identity for the Session, given once at creation and
    /// restore and held for the Session's life. Neither is derivable here:
    /// the Agent names Sessions by its own route id, and a checkpoint's
    /// `logical_session_id` is AgentCore's and exists only once a checkpoint
    /// does.
    ///
    /// They are carried because a checkpoint the Agent stages *without being
    /// asked* -- after the caller is gone -- still has to be a record Product
    /// can accept, and `src/product/task/state.zig`'s
    /// `CheckpointExportContext` needs both. An export the caller asked for
    /// could carry them per call; one nobody asked for cannot, so they belong
    /// to the Session.
    ///
    /// Neither has a default on purpose. A zero would make a staged record
    /// with `binding_epoch = 0` indistinguishable from a real one, which is
    /// the acceptance path's one way to go wrong quietly -- so every caller
    /// says which Task it is opening a Session for, and the compiler asks.
    task_id: u64,
    binding_epoch: u64,
    model_binding: ModelBinding,
    permission_mode: PermissionMode,
    shell_policy: ShellPolicy,
    permission_interaction: PermissionInteraction = .interactive,
    workspace: WorkspaceInput,
    canonical_user_home: []const u8 = "",
    workspace_epoch: []const u8 = "",
    skill_catalog: ?*CatalogLease = null,
    skill_policy: ?SkillPolicyInput = null,
    mcp_selection: ?*const McpSelection = null,
    /// Product history may contain operations intentionally excluded from the
    /// Conversation checkpoint. They still consume public operation ids.
    operation_id_floor: OperationIdFloor = .{},
    /// A checkpoint restore accepts only `.none`: AgentCore restores the
    /// checkpoint's own state and saves no session for it.
    saved_session: SavedSession = .none,
};

pub const SkillPolicyInput = struct {
    granted_skill_ids: []const []const u8 = &.{},
};

pub const SessionRestoreOptions = struct {
    session: SessionOpenOptions,
    checkpoint_limits: CheckpointLimits,
    source: CheckpointSource,
    expectation: CheckpointRestoreExpectation,
};

pub const SessionSnapshot = struct {
    session_id: u64,
    state: SessionState,
    workspace_root: []const u8,
    active_run_id: u64,
    active_compact_id: u64,
    pending_ui_request_id: ?u64,
    input: InputObservation = .{},
};

pub const PendingUiRequest = struct {
    session_id: u64,
    run_id: u64,
    request_id: u64,
    input_adopted_count: u32 = 0,
    json: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *PendingUiRequest) void {
        self.allocator.free(self.json);
        self.* = undefined;
    }
};

pub const Error = error{
    InvalidLimits,
    InvalidWorkspace,
    WorkspaceNotTrusted,
    InvalidCatalogQuery,
    InvalidCatalogDescriptor,
    DuplicateCatalogIdentity,
    SkillCatalogInvalid,
    SkillCatalogIncomplete,
    CatalogResourceLimit,
    CatalogReleaseFailed,
    CatalogLeasesOutstanding,
    CatalogBindingMismatch,
    InvalidSkillPolicy,
    CatalogRefreshFailed,
    McpRefreshFailed,
    McpRefreshRejected,
    InvalidMcpCatalogDescriptor,
    McpCatalogResourceLimit,
    McpCatalogGenerationMismatch,
    McpCatalogBindingMismatch,
    InvalidMcpSelection,
    StaleMcpSelection,
    McpRestoreSourceChanged,
    McpRefreshInProgress,
    McpConfigurationApplyFailed,
    McpConfigurationApplyUncertain,
    McpConfigurationApplyLimit,
    McpNotRefreshed,
    McpCheckpointBudgetRequired,
    McpSelectionUpdateFailed,
    McpRuntimeIdentityExhausted,
    RuntimeShuttingDown,
    SessionCapacity,
    UnknownSession,
    SessionNotClosed,
    CoreCallFailed,
    PermissionModeUpdateFailed,
    PermissionModeBudgetRequired,
    RewindFailed,
    /// No saved session has this id for the Session's Workspace.
    SavedSessionNotFound,
    /// AgentCore has no state root to keep saved sessions under.
    SavedSessionStoreUnavailable,
    /// The Session keeps no saved session, or what AgentCore reported of it
    /// could not be read. The Session stays as it was.
    SavedSessionStateUnavailable,
    /// What the file holds is not a session AgentCore can save: retrying with
    /// the same file cannot succeed.
    SavedSessionSourceRejected,
    /// AgentCore could not read the file a session was to be saved from.
    SavedSessionSourceUnreadable,
    /// AgentCore answered a saved-session call with nothing MetaWork can use.
    SavedSessionCallFailed,
    /// A caller's instruction document broke `validateInstructions`.
    InvalidInstructions,
    /// No instruction profile could be installed; the previous one stays and
    /// the Session remains usable. A Session lost on the way says
    /// `SessionPoisoned` instead.
    InstructionsUpdateFailed,
    /// The half that performs this call cannot be reached.
    ///
    /// No other member means it. Reusing one would assert something false --
    /// `SessionClosing` would tell the caller its Session is winding down,
    /// `CoreCallFailed` that Core was reached and failed -- and a caller
    /// acting on either would be acting on a fact nobody established. The
    /// execution link numbers this in `error_code.zig`; in process nothing
    /// produces it, because in process there is no other half to lose.
    DependencyUnreachable,
    QueueFull,
    SessionNotIdle,
    SessionPoisoned,
    SessionClosing,
    InvalidRunInput,
    InvalidCredential,
    CredentialUpdateFailed,
    CredentialUpdateResourceLimit,
    CredentialUpdateContract,
    RunInputTooLarge,
    RunInputBudgetExceeded,
    RunIdExhausted,
    RunGenerationExhausted,
    CompactIdExhausted,
    SessionIdExhausted,
    NoSuchRun,
    NoSuchCompact,
    NoPendingUiRequest,
    StaleUiResponse,
    InvalidUiResponse,
    StateNotReached,
    SessionDestroyFailed,
    RuntimeDestroyFailed,
    RestoreInvalid,
    RestoreBusy,
    RestoreFailed,
    RestoreCancelled,
    RestoreIoFailed,
    RestoreContractFailed,
    CheckpointCorrupt,
    CheckpointUnsupported,
    CheckpointIncompatible,
    LogicalSessionConflict,
};
