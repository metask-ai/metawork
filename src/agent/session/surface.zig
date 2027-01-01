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
pub const permission_facts = @import("permission_facts.zig");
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
    /// Reads the pictures a call names; without it no call can send any.
    images: ?@import("../view_image.zig").Reader = null,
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
/// stays valid in this Session for as long as its message is above the
/// boundary. It does not outlive the Session: one restored from a checkpoint
/// holds what the last compaction kept, behind at most one summary message,
/// and counts from 1 again with nothing compacted.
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

/// What a rewind left on the disk. Core answers OK whether or not the shorter
/// Conversation was saved.
pub const RewindSaved = enum {
    /// The saved Conversation is the shorter one: what was dropped is gone.
    written,
    /// The save failed, or Core did not say. The disk has the whole
    /// Conversation from before, never a part of either. Core saves the shorter
    /// one again when the next Run ends, before it lets go of the Session and
    /// as the Session closes; until then whoever opens it finds the whole one.
    unwritten,
    /// Core keeps no Conversation of this Session on the disk.
    unkept,
};

pub const RewindOutcome = union(enum) {
    /// Core dropped the named user message and everything after it. Only the
    /// Conversation changed: files and other effects of the dropped turns
    /// stay, which is the one thing a caller's confirmation step has to say.
    rewound: RewindSaved,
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

/// The most text one user instruction document contributes, in UTF-8 bytes.
/// The caller reads and truncates at a code point boundary; the Agent only
/// checks the result.
pub const max_instruction_text_bytes: usize = 32 * 1024;
pub const max_instruction_path_bytes: usize = 4096;
/// The longest memory section a caller may supply (`Instructions.memory`).
pub const max_memory_section_bytes: usize = 24 * 1024;
/// The longest section on what the Run may search (`Instructions.knowledge`).
pub const max_knowledge_section_bytes: usize = 20 * 1024;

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

/// The reasoning effort a Session's later provider requests carry. Null
/// leaves the provider's default. AgentCore's `none` is never asked for.
pub const ReasoningEffort = enum { minimal, low, medium, high, xhigh, max };

/// The documents a Session's next Run is to carry. A missing one carries no
/// section, so an empty value restores the base profile.
pub const Instructions = struct {
    global: ?InstructionDocument = null,
    project: ?InstructionDocument = null,
    /// The next Run may meet approval requests nobody answers: it is a
    /// scheduled occurrence's Run. The profile then says so (Host text, not
    /// a document), so the model reports what it could not do.
    unattended: bool = false,
    /// The `host:memory` section the next Run carries, as the caller
    /// rendered it: non-empty UTF-8 with no NUL, at most
    /// `max_memory_section_bytes`. Null carries none.
    memory: ?[]const u8 = null,
    /// The `host:knowledge` section, under the same rules, at most
    /// `max_knowledge_section_bytes`.
    knowledge: ?[]const u8 = null,
};

/// Which supplied documents Core accepted. Core refuses a profile as a whole;
/// a document it would not take is left out rather than costing the other.
pub const InstructionsApplied = struct {
    global: bool = false,
    project: bool = false,
    memory: bool = false,
    knowledge: bool = false,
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
    for ([_]struct { ?[]const u8, usize }{ .{ value.memory, max_memory_section_bytes }, .{ value.knowledge, max_knowledge_section_bytes } }) |section| {
        const text = section[0] orelse continue;
        if (text.len == 0 or text.len > section[1] or
            !std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null)
            return error.InvalidInstructions;
    }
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
    /// A Run that continues a turn the Conversation lost (#701): the
    /// message the user sees, plus Product's account of that turn, sent as
    /// the Run's one Host context block. Product writes the note; nothing
    /// a Renderer sends can name a block (`recovery_note`).
    recovery: RecoveryInput,
    /// Asks the model again from the Conversation as it stands: Core's
    /// `RUN_INPUT_CONTINUE_HISTORY` (#701). It adds no message, so it carries
    /// nothing and takes no context block.
    continue_history,
    /// Works on toward this objective: Core's `RUN_INPUT_GOAL_CONTINUATION`,
    /// whose message Core writes from the goal it is given right before.
    goal: []const u8,
};

pub const RecoveryInput = struct {
    text: []const u8,
    note: []const u8,
};

/// The label of the one block a recovery Run carries.
pub const recovery_note_label = "MetaWork recovery";
/// Core's bound for one block's text (AGENTCORE_BINARY_ABI.md,
/// `RunOptionsV1.context_blocks`).
pub const max_recovery_note_bytes = 64 * 1024;

pub const RecoveryNoteError = error{InvalidRecoveryNote};

/// What Core accepts as a block's text: non-empty UTF-8 of at most 64 KiB
/// without a `<system-reminder` tag, opening or closing, in any case.
pub fn validateRecoveryNote(note: []const u8) RecoveryNoteError!void {
    if (note.len == 0 or note.len > max_recovery_note_bytes) return error.InvalidRecoveryNote;
    if (!std.unicode.utf8ValidateSlice(note)) return error.InvalidRecoveryNote;
    if (containsReservedTag(note)) return error.InvalidRecoveryNote;
}

/// Whether text holds `<system-reminder` or `</system-reminder`, in any case:
/// the tag Core wraps context blocks in and refuses inside one.
pub fn containsReservedTag(text: []const u8) bool {
    var index: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, index, '<')) |open| : (index = open + 1) {
        if (reservedTagLen(text[open..]) != 0) return true;
    }
    return false;
}

/// The length of the reserved tag `text` begins with, 0 when it does not.
pub fn reservedTagLen(text: []const u8) usize {
    const tag = "system-reminder";
    if (text.len == 0 or text[0] != '<') return 0;
    const start: usize = if (text.len > 1 and text[1] == '/') 2 else 1;
    if (text.len - start < tag.len or !std.ascii.eqlIgnoreCase(text[start..][0..tag.len], tag)) return 0;
    return start + tag.len;
}

test "a recovery note is refused when Core would refuse its block" {
    try validateRecoveryNote("The previous turn ended.");
    try std.testing.expectError(error.InvalidRecoveryNote, validateRecoveryNote(""));
    try std.testing.expectError(error.InvalidRecoveryNote, validateRecoveryNote("bad \xff"));
    try std.testing.expectError(error.InvalidRecoveryNote, validateRecoveryNote("x <System-Reminder> y"));
    try std.testing.expectError(error.InvalidRecoveryNote, validateRecoveryNote("x </SYSTEM-REMINDER"));
    try validateRecoveryNote("a < system-reminder is not the tag");
    const long = try std.testing.allocator.alloc(u8, max_recovery_note_bytes + 1);
    defer std.testing.allocator.free(long);
    @memset(long, 'a');
    try std.testing.expectError(error.InvalidRecoveryNote, validateRecoveryNote(long));
    try validateRecoveryNote(long[0..max_recovery_note_bytes]);
}

pub const OperationIdFloor = struct {
    last_run_id: u64 = 0,
    last_compact_id: u64 = 0,
    last_ui_request_id: u64 = 0,
};

pub const SessionOpenOptions = struct {
    pub const DurableBudget = struct {
        hard_bytes: u64,
        soft_bytes: u64,
        input_cap_bytes: u64,
        provider_request_cap_bytes: u64,
        provider_result_cap_bytes: u64,
        tool_result_cap_bytes: u64,
        mcp_result_cap_bytes: u64,
        audit_reserve_bytes: u64,
        terminal_reserve_bytes: u64,
    };

    durable_budget: ?DurableBudget = null,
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
    workspace: WorkspaceInput,
    canonical_user_home: []const u8 = "",
    workspace_epoch: []const u8 = "",
    skill_catalog: ?*CatalogLease = null,
    skill_policy: ?SkillPolicyInput = null,
    mcp_selection: ?*const McpSelection = null,
    /// Product history may contain operations intentionally excluded from the
    /// Conversation checkpoint. They still consume public operation ids.
    operation_id_floor: OperationIdFloor = .{},
    saved_session: SavedSession = .none,
    /// AgentCore refuses every change to a saved Session, and writes nothing
    /// to it, until `confirmSynced`.
    sync_gate: bool = false,
    /// Whether the Host knows of anything the shared directory was there for.
    /// Then a Session that is not saved yet is not begun where it is missing.
    shared_directory_used: bool = true,
};

/// Whether AgentCore also saves the Conversation in the shared sessions
/// directory, where another product can continue it.
pub const SavedSession = union(enum) {
    none,
    /// A new saved Session under an id its caller made and recorded first.
    create: [24]u8,
    /// The saved Session under this id, as it is on disk.
    open: [24]u8,
    /// Only with a checkpoint: the checkpoint, saving to the Session it names.
    /// Refused as `CheckpointSuperseded` when somebody else wrote since.
    resume_checkpoint: enum {
        /// It was saved there before. One that is missing is not made again.
        saved_before,
        /// Nothing was ever saved there, so it need not be.
        never_saved,
    },
};

/// What `confirmSynced` found.
pub const SyncConfirmation = union(enum) {
    /// The caller showed what is on disk. What waited is written, and the
    /// Session is open for changes.
    synced: struct {
        /// The version now on disk.
        content_id: ContentId,
        wrote: Wrote,
    },
    /// Somebody wrote since the caller read. It reads and confirms again.
    changed_elsewhere,

    pub const Wrote = enum { none, repaired, appended_own, initial };

    pub const ContentId = checkpoint.ContentId;
};

/// Where the turns of a saved Conversation begin, all of one version.
pub const SavedTurns = struct {
    content_id: SyncConfirmation.ContentId,
    count: u64,
    /// `saved_session.messageDigest` of message `from - 1` and of the last
    /// one. Null when there is no such message.
    before_digest: ?[32]u8,
    last_digest: ?[32]u8,
    turns: []const Turn,
    /// `saved_session.inputUnclear` of message `from`: whose it is cannot be told
    /// by its text.
    first_unclear: bool = false,

    /// A message somebody typed. `input` is `saved_session.inputDigest`, null
    /// where that cannot be told (`saved_session.inputUnclear`).
    pub const Turn = struct { at: u64, input: ?[32]u8 };

    /// Of a Conversation that was never saved.
    pub const none: SavedTurns = .{ .content_id = ContentId.from("none").?, .count = 0, .before_digest = null, .last_digest = null, .turns = &.{} };
    const ContentId = SyncConfirmation.ContentId;

    pub fn deinit(self: *SavedTurns, allocator: std.mem.Allocator) void {
        allocator.free(self.turns);
        self.* = undefined;
    }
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

pub const PermissionFacts = permission_facts.Facts;

pub const PendingUiRequest = struct {
    session_id: u64,
    run_id: u64,
    request_id: u64,
    input_adopted_count: u32 = 0,
    json: []u8,
    /// What the Agent established about the request's target while it waits.
    facts: PermissionFacts = .{},
    allocator: std.mem.Allocator,

    pub fn deinit(self: *PendingUiRequest) void {
        self.allocator.free(self.json);
        self.facts.deinit(self.allocator);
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
    /// A status this build does not know, to a saved Session that was to be
    /// opened. It is treated as one somebody else has: `saved_session.refusalOf`.
    SavedSessionAnswerUnknown,
    /// The saved Session is being handed over; see `saved_session.Refusal`.
    SessionHandoffInProgress,
    /// The saved conversation is not the one the checkpoint was taken from.
    CheckpointSuperseded,
    /// A newer product saved the Session in a format this build cannot read.
    TranscriptFormatUnsupported,
    /// Nothing can be saved in the shared sessions directory, or this Runtime
    /// was given none. The same Session opens without being saved.
    SavedSessionUnavailable,
    /// AgentCore would not make a Session under this id. A Conversation is
    /// already saved under it, or the rest of the options are wrong. Or the
    /// saved Conversation a checkpoint is to go on with is not there.
    SavedSessionRefused,
    /// Somebody deleted the saved Session. Opening it would bring it back.
    SavedSessionDeleted,
    /// The shared directory was used and is not there, or cannot be told. The
    /// Session was not begun in its place.
    SharedDirectoryMissing,
};
