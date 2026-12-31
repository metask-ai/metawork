//! Concrete Renderer command boundary. This module owns command registration,
//! authority checks, connection/grant state, payload decoding, response
//! encoding, and the only Bridge -> Product Control calls.

const std = @import("std");
const log = @import("metawork_log_contract");
const renderer_errors = @import("renderer_errors.zig");
const inbox = @import("metawork_product_inbox");
const knowledge = @import("metawork_product_knowledge");
const feedback = @import("metawork_product_feedback");
const drafts = @import("metawork_product_drafts");
const config_file = @import("config_file");
const native_sdk = @import("native_sdk");
const account_contract = @import("metawork_account_contract");
const models_contract = @import("metawork_product_models_contract");
const product_control = @import("metawork_product_control");
const mcp_configuration = @import("metawork_product_mcp").contract;
const skill_management = @import("metawork_product_skill").management;
const skill_runtime = @import("metawork_product_skill").runtime;
const commands = @import("commands.zig");
const handlers = @import("handlers.zig");
const callback_gate = @import("callback_gate.zig");
const product_delivery = @import("product_delivery.zig");
const workspace_grant = @import("workspace_grant.zig");
const skill_grant = @import("skill_grant.zig");
const attachment_grant = @import("attachment_grant.zig");
const notification_text = @import("notification_text.zig");
const web_page = @import("web_page.zig");

const product_handler_count = commands.product.len;
const async_product_handler_count = 51;
const file_action_timer_id: u64 = 0x4d574f55;
const renderer_errors_timer_id: u64 = 0x4d575245;
const preview_timer_id: u64 = 0x4d574950;
const sync_product_handler_count = product_handler_count - async_product_handler_count;
/// The identity fields and the success envelope fit in the remainder.
const run_process_page_bytes: usize = native_sdk.bridge.max_result_bytes - 4 * 1024;
/// One page of a Task's file changes: several hundred records of ordinary
/// paths, and always the longest one.
const file_changes_page_bytes: usize = 256 * 1024;
const max_preview_in_flight: usize = 8;
const max_diff_in_flight: usize = 8;
const max_attachment_in_flight: usize = 4;
pub const attachment_chunk_bytes = 128 * 1024;
const workspace_path_capacity = workspace_grant.max_path_bytes;
const event_name = "metawork:host-signal";
const max_external_link_url_bytes: usize = 4096;

pub const WindowChromePlatformEnvironment = struct {
    top: f64,
    left: f64,
    bottom: f64,
    right: f64,
    buttons_x: f64,
    buttons_y: f64,
    buttons_width: f64,
    buttons_height: f64,
    renderer_controls: bool,
    maximized: bool,
};

pub const WindowChromeControlAction = enum {
    minimize,
    toggle_maximize,
    close,
};

/// Application outcome of opening a canonical Workspace root. The payload is
/// the failing step's error, kept only for path-free Host diagnostics.
pub const DirectoryOpenResult = union(enum) {
    opened,
    /// The root no longer canonicalizes to the same existing directory.
    directory_unavailable: anyerror,
    /// The system handoff could not be requested.
    system_open_failed: anyerror,
};

fn unavailableDialog(_: ?*anyopaque, _: u64, _: u64, _: product_control.NativeDialog.Options, _: *const product_control.NativeDialog.Completion) anyerror!u64 {
    return error.UnsupportedService;
}
/// A composition without a window system has no banner to label.
fn ignoreNotificationText(_: ?*anyopaque, _: *const notification_text.Table) void {}

fn settingsChange(wire: handlers.SettingsChange) !SettingsChange {
    return .{
        .display_language = if (wire.displayLanguage) |text|
            std.meta.stringToEnum(notification_text.Locale, text) orelse return error.InvalidBridgePayload
        else
            null,
        .automatic_error_reports = wire.automaticErrorReports,
        .model_setup_introduced = wire.modelSetupIntroduced,
        .share_new_tasks = wire.shareNewTasks,
    };
}

fn writeConfigs(output: []u8, configs: std.EnumSet(config_file.Config)) ![]const u8 {
    var writer: std.Io.Writer = .fixed(output);
    try writer.writeAll("{\"configs\":[");
    var entries = configs.iterator();
    var first = true;
    while (entries.next()) |config| : (first = false) try writer.print("{s}\"{t}\"", .{ if (first) "" else ",", config });
    try writer.writeAll("]}");
    return writer.buffered();
}

fn writeSettingsView(output: []u8, view: SettingsView) ![]const u8 {
    return std.fmt.bufPrint(output, "{{\"displayLanguage\":{s},\"automaticErrorReports\":{},\"modelSetupIntroduced\":{},\"available\":{}}}", .{
        if (view.display_language) |language| switch (language) {
            .@"en-US" => "\"en-US\"",
            .@"zh-CN" => "\"zh-CN\"",
            .pseudo => "\"pseudo\"",
        } else "null",
        view.automatic_error_reports,
        view.model_setup_introduced,
        view.available,
    });
}

fn writeSettingsResult(output: []u8, accepted: bool, view: SettingsView) ![]const u8 {
    const head = try std.fmt.bufPrint(output, "{{\"accepted\":{},\"settings\":", .{accepted});
    const body = try writeSettingsView(output[head.len..], view);
    if (head.len + body.len >= output.len) return error.NoSpaceLeft;
    output[head.len + body.len] = '}';
    return output[0 .. head.len + body.len + 1];
}
fn cancelUnavailableDialog(_: ?*anyopaque, _: u64) void {}

pub const Platform = struct {
    attachment_input: enum { native_paths, file_bytes } = .native_paths,
    context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    emit_fn: *const fn (
        ?*anyopaque,
        native_sdk.platform.WindowId,
        []const u8,
        []const u8,
    ) anyerror!void,
    start_timer_fn: *const fn (?*anyopaque, u64, u64, bool) anyerror!void,
    cancel_timer_fn: *const fn (?*anyopaque, u64) anyerror!void,
    request_dialog_fn: *const fn (?*anyopaque, u64, u64, product_control.NativeDialog.Options, *const product_control.NativeDialog.Completion) anyerror!u64 = unavailableDialog,
    cancel_dialog_fn: *const fn (?*anyopaque, u64) void = cancelUnavailableDialog,

    canonicalize_directory_fn: *const fn (
        ?*anyopaque,
        []const u8,
        []u8,
    ) anyerror![]const u8,
    random_fn: *const fn (?*anyopaque, []u8) bool = unavailableRandom,
    window_chrome_connect_fn: *const fn (
        ?*anyopaque,
        native_sdk.platform.WindowId,
    ) anyerror!WindowChromePlatformEnvironment,
    window_chrome_refresh_fn: *const fn (
        ?*anyopaque,
        native_sdk.platform.WindowId,
    ) anyerror!WindowChromePlatformEnvironment,
    window_chrome_control_fn: *const fn (
        ?*anyopaque,
        native_sdk.platform.WindowId,
        WindowChromeControlAction,
    ) anyerror!void,
    /// Installs the Renderer's localized system-notification strings. The
    /// table is bounded and owned by value, so nothing of the Renderer's
    /// request outlives this call.
    register_notification_text_fn: *const fn (
        ?*anyopaque,
        *const notification_text.Table,
    ) void = ignoreNotificationText,
    display_language_fn: ?*const fn (?*anyopaque, notification_text.Locale) void = null,
    open_external_url_fn: *const fn (
        ?*anyopaque,
        []const u8,
    ) anyerror!void = unavailableExternalUrl,
    open_directory_fn: *const fn (?*anyopaque, []const u8) DirectoryOpenResult = unavailableDirectoryOpen,
    now_fn: *const fn (?*anyopaque) u64,
    on_main_thread_fn: *const fn (?*anyopaque) bool,
};

pub const AutomationAuthority = struct {
    context: ?*anyopaque = null,
    active_fn: *const fn (?*anyopaque) bool = inactive,
    workspace_root_fn: *const fn (?*anyopaque) ?[]const u8 = noAutomationWorkspace,
    attachment_paths_fn: *const fn (?*anyopaque) ?[]const u8 = noAutomationAttachments,

    fn active(self: AutomationAuthority) bool {
        return self.active_fn(self.context);
    }

    fn workspaceRoot(self: AutomationAuthority) ?[]const u8 {
        return self.workspace_root_fn(self.context);
    }

    fn attachmentPaths(self: AutomationAuthority) ?[]const u8 {
        return self.attachment_paths_fn(self.context);
    }
};

pub const McpHostOutcome = product_control.McpHostOutcome;
pub const McpApproval = product_control.McpApproval;

pub const McpAuthorizationStartOutcome = union(enum) {
    started: []const u8,
    rejected,
    stale_generation,
    capability_unavailable,
};

pub const McpConnectionTestStartOutcome = enum {
    started,
    busy,
    stale_generation,
    needs_authentication,
    rejected,
    unavailable,
};

pub const McpConfigurationApplyStartOutcome = enum {
    started,
    busy,
    rejected,
    unavailable,
};

pub const McpSecretSlot = union(enum) {
    stdio_environment: []const u8,
    http_header: []const u8,
    oauth_client_secret,
    installation_credential: []const u8,
};

/// Application-owned MetaTeam inbox effects. The coordinator answers the
/// asynchronous reads itself, on the main thread, once its request finishes.
pub const InboxHost = struct {
    context: *anyopaque,
    /// The user's retry: every delay goes and MetaTeam is asked at once.
    retry_fn: *const fn (*anyopaque, u64) inbox.CommandOutcome,
    load_earlier_fn: *const fn (*anyopaque, u64) inbox.CommandOutcome,
    /// What the user saw in one conversation; the Host marks it read on
    /// MetaTeam when it decides to.
    mark_read_fn: *const fn (*anyopaque, u64, []const u8, []const u8) inbox.CommandOutcome,
    /// The Renderer connection ended: answer every pending read now.
    cancel_fn: *const fn (*anyopaque) void,
    read_conversation_fn: *const fn (*anyopaque, native_sdk.bridge.AsyncResponder, []const u8, inbox.ConversationRequest) bool,
    read_task_fn: *const fn (*anyopaque, native_sdk.bridge.AsyncResponder, []const u8, inbox.TaskRequest) bool,
    /// Opens a shared file's download in the system browser; the address
    /// stays in the Host.
    open_file_fn: *const fn (*anyopaque, native_sdk.bridge.AsyncResponder, []const u8, inbox.FileOpenRequest) bool,
    /// Sends one message; the Host answers once MetaTeam did.
    send_fn: *const fn (*anyopaque, native_sdk.bridge.AsyncResponder, []const u8, inbox.SendRequest) bool,
    /// Lists the members a new conversation can start with.
    list_people_fn: *const fn (*anyopaque, native_sdk.bridge.AsyncResponder, []const u8, inbox.PeopleRequest) bool,
};

/// Application-owned knowledge service effects. The coordinator answers each
/// request itself, on the main thread.
pub const KnowledgeHost = struct {
    context: *anyopaque,
    start_fn: *const fn (*anyopaque, account: []const u8) KnowledgeStartOutcome,
    ask_fn: *const fn (*anyopaque, native_sdk.bridge.AsyncResponder, []const u8, u64, account: []const u8, KnowledgeAsk) bool,
    /// The Renderer connection ended: answer everything pending now, and send
    /// nothing more.
    cancel_fn: *const fn (*anyopaque) void,
};

pub const KnowledgeAsk = union(enum) {
    service: knowledge.Request,
    /// What was dropped, or files or a folder from the system's dialog.
    pick: struct { folder: bool, dropped: []const []const u8, more: bool },
    begin_upload: struct { space: knowledge.service.Id, picks: []const u64, links: []const []const u8 },
    read_upload,
    stop_upload,
};

pub const KnowledgeStartOutcome = enum { started, account_changed, unavailable };

/// Application-owned feedback effects. The coordinator answers a report
/// itself, on the main thread, once the upload or the archive finished.
pub const FeedbackHost = struct {
    context: *anyopaque,
    submit_fn: *const fn (*anyopaque, native_sdk.bridge.AsyncResponder, []const u8, feedback.Submission) bool,
    /// Fails with why a part was not staged, which the command's failure
    /// records.
    stage_fn: *const fn (*anyopaque, []const u8, u64, []const u8) anyerror!u64,
    describe_fn: *const fn (*anyopaque) FeedbackDescription,
};

pub const FeedbackDescription = struct {
    /// Whether the logs a report carries include detailed diagnostics.
    detail_logs: bool,
    /// Whether this build sends automatic reports at all.
    automatic_reports: bool,
};

/// The settings the user decides, which Application keeps
/// (src/app/settings.zig). The Renderer only reads and changes them.
pub const SettingsHost = struct {
    context: *anyopaque,
    describe_fn: *const fn (*anyopaque) SettingsView,
    /// Records one change; false when it could not be recorded.
    update_fn: *const fn (*anyopaque, SettingsChange) bool,
    /// Transition T6 (src/app/legacy_preferences_import.zig): fills only
    /// what the user has not decided; false when nothing could be recorded.
    import_legacy_fn: *const fn (*anyopaque, SettingsChange) bool,
};

/// The damaged configuration files that were set aside and that the user was
/// not told about yet (src/app/config_files.zig).
pub const ConfigRecoveryHost = struct {
    context: *anyopaque,
    pending_fn: *const fn (*anyopaque) std.EnumSet(config_file.Config),
    acknowledge_fn: *const fn (*anyopaque, std.EnumSet(config_file.Config)) void,
};

/// Transition T4 (src/app/identity_migration/legacy_import.zig): the old
/// credentials the identity migration left for the user. Only a release
/// build of the release identity on macOS sets a host; without one there is
/// nothing to import.
pub const LegacyCredentialsHost = struct {
    context: *anyopaque,
    /// Null when the answer could not be read or recorded.
    run_fn: *const fn (*anyopaque, LegacyCredentialsAction) ?LegacyCredentialsView,
};

pub const LegacyCredentialsAction = enum { describe, request, dismiss };

pub const LegacyCredentialsView = struct {
    /// Old values that wait for the user's consent.
    items: u32 = 0,
    /// The one-time notice is still to be shown.
    notice: bool = false,
    /// The import is arranged for the next launch.
    requested: bool = false,
    /// Signing in was left behind and not replaced yet.
    sign_in: bool = false,
};

pub const SettingsView = struct {
    /// Null follows the system's languages.
    display_language: ?notification_text.Locale,
    automatic_error_reports: bool,
    model_setup_introduced: bool,
    /// False while changes cannot be recorded.
    available: bool,
};

pub const SettingsChange = struct {
    display_language: ?notification_text.Locale = null,
    automatic_error_reports: ?bool = null,
    model_setup_introduced: ?bool = null,
    /// What comes of it is in the view, not among the settings.
    share_new_tasks: ?bool = null,

    fn count(self: SettingsChange) usize {
        return @as(usize, @intFromBool(self.display_language != null)) +
            @intFromBool(self.automatic_error_reports != null) +
            @intFromBool(self.model_setup_introduced != null) +
            @intFromBool(self.share_new_tasks != null);
    }
};

/// Product Control's drafts, which Application runs on a thread of its own
/// (src/app/drafts_coordinator.zig). Reads and writes are answered there.
pub const DraftsHost = struct {
    context: *anyopaque,
    describe_fn: *const fn (*anyopaque, []u8) anyerror![]const u8,
    read_fn: *const fn (*anyopaque, native_sdk.bridge.AsyncResponder, []const u8, u64, drafts.Slot) bool,
    /// A null value removes the draft.
    write_fn: *const fn (*anyopaque, native_sdk.bridge.AsyncResponder, []const u8, u64, drafts.Slot, ?drafts.Value) bool,
    /// Transition: see src/product/drafts/legacy_handoff_import.zig.
    import_legacy_fn: *const fn (*anyopaque, native_sdk.bridge.AsyncResponder, []const u8, u64, []const drafts.legacy_handoff_import.Item) bool,
};

fn draftSlot(wire: handlers.DraftSlot) !drafts.Slot {
    const kind = std.meta.stringToEnum(enum { task, new, new_handoff, handoff }, wire.kind) orelse return error.InvalidBridgePayload;
    const ids = @as(u2, @intFromBool(wire.taskId != null)) + @intFromBool(wire.project != null) + @intFromBool(wire.operationId != null);
    if (ids != 1) return error.InvalidBridgePayload;
    return switch (kind) {
        .task => .{ .task = drafts.format.parseId(wire.taskId orelse return error.InvalidBridgePayload) orelse return error.InvalidBridgePayload },
        .new => .{ .new = if (std.mem.eql(u8, wire.project orelse return error.InvalidBridgePayload, "unscoped"))
            .unscoped
        else
            .{ .workspace = drafts.format.parseId(wire.project.?) orelse return error.InvalidBridgePayload } },
        .new_handoff => .{ .new = .{ .handoff = drafts.format.parseOperation(wire.operationId orelse return error.InvalidBridgePayload) orelse return error.InvalidBridgePayload } },
        .handoff => .{ .handoff = drafts.format.parseOperation(wire.operationId orelse return error.InvalidBridgePayload) orelse return error.InvalidBridgePayload },
    };
}

pub const ModelsHost = struct {
    context: *anyopaque,
    refresh_catalog_fn: *const fn (*anyopaque) models_contract.CommandResult,
    /// Each answers its newest read once, at once or later; one it replaces
    /// is the caller's to settle.
    read_load_fn: *const fn (*anyopaque, models_contract.MenuSink(.load)) void,
    read_ratios_fn: *const fn (*anyopaque, models_contract.MenuSink(.ratio)) void,

    fn refreshCatalog(self: ModelsHost) models_contract.CommandResult {
        return self.refresh_catalog_fn(self.context);
    }
};

/// Narrow Application effect port. It grants only the MCP management
/// sequences owned by the Application coordinator, never platform authority.
pub const McpManagementHost = struct {
    context: *anyopaque,
    probe_http_draft_fn: *const fn (*anyopaque, *const mcp_configuration.Preparation, *anyopaque, *const fn (*anyopaque, mcp_configuration.HttpDraftDetection) void) anyerror!bool,
    verify_http_draft_fn: *const fn (*anyopaque, *mcp_configuration.MutationPreparation, u64, *anyopaque, *const fn (*anyopaque) bool, *const fn (*anyopaque, ?mcp_configuration.CreateResult) void) anyerror!bool,
    test_fn: *const fn (*anyopaque, u64, []const u8) anyerror!McpConnectionTestStartOutcome,
    begin_approval_fn: *const fn (*anyopaque, u64, u64, []const u8, *const McpApproval.Completion) anyerror!McpApproval.Start,
    cancel_approval_fn: *const fn (*anyopaque, u64) void,
    map_approval_fn: *const fn (*anyopaque, mcp_configuration.ManagementOutcome) McpHostOutcome,
    capture_fn: *const fn (*anyopaque, u64, []const u8, McpSecretSlot, []const u8) anyerror!McpHostOutcome,
    authorize_fn: *const fn (*anyopaque, u64, []const u8) anyerror!McpAuthorizationStartOutcome,
    cancel_fn: *const fn (*anyopaque, []const u8) McpHostOutcome,
    apply_fn: *const fn (*anyopaque, mcp_configuration.RuntimeApplyIntent) anyerror!McpConfigurationApplyStartOutcome,
};

const Dialog = product_control.NativeDialog;
const DialogContinuation = union(enum) {
    workspace: bool,
    root: u64,
    skill_import: struct { kind: product_control.SkillImportSourceKind, target: product_control.SkillImportTarget },
    skill_export: skill_management.InstallId,
    attachments,
    mcp_approval: struct { generation: u64, server: []u8 },
};
const PendingDialog = struct {
    active: bool = false,
    id: u64 = 0,
    handle: u64 = 0,
    generation: u64 = 0,
    window: u64 = 0,
    responder: native_sdk.bridge.AsyncResponder = undefined,
    request: [native_sdk.bridge.max_id_bytes]u8 = undefined,
    request_len: usize = 0,
    continuation: DialogContinuation = undefined,
    command: commands.Name = undefined,
};
const PendingReply = struct {
    responder: native_sdk.bridge.AsyncResponder,
    request_id: [native_sdk.bridge.max_id_bytes]u8 = undefined,
    request_len: usize,

    fn init(responder: native_sdk.bridge.AsyncResponder, id: []const u8) PendingReply {
        var reply: PendingReply = .{ .responder = responder, .request_len = id.len };
        @memcpy(reply.request_id[0..id.len], id);
        return reply;
    }

    fn success(self: *const PendingReply, response: []const u8) void {
        self.responder.success(self.request_id[0..self.request_len], response) catch {};
    }
};

const ModelChoiceCommand = enum {
    select,
    effort,

    fn name(self: ModelChoiceCommand) commands.Name {
        return switch (self) {
            .select => @field(commands.Name, commands.select_task_model),
            .effort => @field(commands.Name, commands.set_task_reasoning_effort),
        };
    }
};
const PendingModelChoice = struct { ticket: u64, task_id: u64, command: ModelChoiceCommand, reply: PendingReply };

const MenuReadState = enum { ready, superseded, unavailable };

/// A read for the model menu the Renderer is waiting on.
fn PendingMenuRead(comptime fact: models_contract.MenuFact) type {
    return struct {
        reply: PendingReply,
        request_id: u64,

        const command = switch (fact) {
            .load => commands.models_read_load,
            .ratio => commands.models_read_ratios,
        };

        fn write(self: *const @This(), writer: *std.Io.Writer, state: MenuReadState, models: []const fact.Model()) std.Io.Writer.Error!void {
            var json: std.json.Stringify = .{ .writer = writer };
            try json.beginObject();
            try json.objectField("requestId");
            try json.print("\"{d}\"", .{self.request_id});
            try json.objectField("state");
            try json.write(state);
            try json.objectField("models");
            try json.beginArray();
            for (models) |model| switch (fact) {
                .load => try json.write(.{ .modelId = model.model_id, .level = model.level }),
                .ratio => {
                    try json.beginObject();
                    try json.objectField("modelId");
                    try json.write(model.model_id);
                    // The shortest digits that read back as this number.
                    try json.objectField("ratio");
                    try json.print("{d}", .{model.ratio});
                    try json.endObject();
                },
            };
            try json.endArray();
            try json.endObject();
        }
    };
}

pub const Dispatcher = struct {
    const PreviewRelease = struct {
        responder: native_sdk.bridge.AsyncResponder,
        request_id: [native_sdk.bridge.max_id_bytes]u8 = undefined,
        request_len: usize,
    };
    const PreviewGrant = struct {
        token: [48]u8,
        media: product_control.FilePreviewMedia,
        generation: u64,
        window_id: native_sdk.platform.WindowId,
        preview_id: u64,
    };
    const PreviewMedia = struct { token: []const u8, media: product_control.FilePreviewMedia };
    const PreviewInFlight = struct {
        answer: enum { preview, directory, description, thumbnail } = .preview,
        active: bool = false,
        generation: u64 = 0,
        window_id: native_sdk.platform.WindowId = 0,
        preview_id: u64 = 0,
        cancelled: bool = false,
        release_waiter: ?PreviewRelease = null,
        completion_id: u64 = 0,
        responder: native_sdk.bridge.AsyncResponder = undefined,
        request_id_storage: [native_sdk.bridge.max_id_bytes]u8 = undefined,
        request_id_len: usize = 0,
    };
    const FileActionInFlight = struct {
        dialog_handle: u64 = 0,
        completion_id: u64,
        generation: u64,
        operation_id: u64,
        window_id: native_sdk.platform.WindowId,
        /// The web page the file is to be shown in; zero for the others.
        page: u64 = 0,
        cancelled: bool = false,
        responder: native_sdk.bridge.AsyncResponder,
        request_id: [native_sdk.bridge.max_id_bytes]u8,
        request_len: usize,
    };
    const DiffInFlight = struct {
        active: bool = false,
        completion_id: u64 = 0,
        responder: native_sdk.bridge.AsyncResponder = undefined,
        request_id_storage: [native_sdk.bridge.max_id_bytes]u8 = undefined,
        request_id_len: usize = 0,
    };
    const AttachmentInFlight = struct {
        dialog_handle: u64 = 0,
        max_files: usize = attachment_grant.max_batch_files,
        batch_id: ?u64 = null,
        active: bool = false,
        completion_id: u64 = 0,
        generation: u64 = 0,
        window_id: native_sdk.platform.WindowId = 0,
        responder: native_sdk.bridge.AsyncResponder = undefined,
        request_id_storage: [native_sdk.bridge.max_id_bytes]u8 = undefined,
        request_id_len: usize = 0,
    };
    const AddCancel = struct {
        generation: u64,
        window_id: native_sdk.platform.WindowId,
        batch_id: u64,
        responder: native_sdk.bridge.AsyncResponder,
        request_id: [native_sdk.bridge.max_id_bytes]u8,
        request_len: usize,
    };
    const AddDebt = struct { generation: u64, window_id: native_sdk.platform.WindowId, batch_id: u64, product_id: ?u64 = null, attachment_id: ?u64 = null };
    const AttachmentGrantAcceptance = struct {
        dispatcher: *Dispatcher,
        tokens: []const []const u8,
        generation: u64,
        window_id: native_sdk.platform.WindowId,
    };

    control: ?*product_control.Runtime,
    account_commands: account_contract.AccountCommandSink,
    allocator: std.mem.Allocator,
    approval_completion: McpApproval.Completion = undefined,
    dialogs: [native_sdk.runtime.max_dialog_requests]PendingDialog = @splat(.{}),
    next_dialog_id: u64 = 1,
    dialog_completion: Dialog.Completion = undefined,
    attachment_dialog_completion: Dialog.Completion = undefined,
    custom_provider_commands: models_contract.CommandSink,
    platform: Platform,
    automation: AutomationAuthority,
    mcp_management_host: ?McpManagementHost = null,
    mcp_draft_probe: ?PendingReply = null,
    mcp_draft_add: ?PendingReply = null,
    /// The Renderer waits for these; Product Control has the choices.
    model_choices: std.ArrayList(PendingModelChoice) = .empty,
    models_host: ?ModelsHost = null,
    menu_reads: struct {
        load: ?PendingMenuRead(.load) = null,
        ratio: ?PendingMenuRead(.ratio) = null,
    } = .{},
    inbox_host: ?InboxHost = null,
    knowledge_host: ?KnowledgeHost = null,
    feedback_host: ?FeedbackHost = null,
    settings_host: ?SettingsHost = null,
    config_recovery_host: ?ConfigRecoveryHost = null,
    web_page_host: ?web_page.Host = null,
    legacy_credentials_host: ?LegacyCredentialsHost = null,
    drafts_host: ?DraftsHost = null,
    bootstrap_window_id: native_sdk.platform.WindowId,
    delivery: product_delivery.Delivery,
    pending_notification_task: ?u64 = null,
    last_media_scope_task: ?u64 = null,
    callbacks: callback_gate.State = .{},
    grants: workspace_grant.State = .{},
    skill_grants: skill_grant.State = .{},
    attachment_grants: attachment_grant.State = .{},
    receive_high_water: u64 = 0,
    receive_active: ?struct { batch_id: u64, product_id: u64, unified: bool = false, bytes: bool = true } = null,
    add_cancel: ?AddCancel = null,
    add_debt: [attachment_grant.capacity]?AddDebt = @splat(null),
    window_chrome_generation: u64 = 0,
    window_chrome_connected: bool = false,
    sequence: u64 = 0,
    acknowledged_sequence: u64 = 0,
    registered_handlers: [sync_product_handler_count]native_sdk.bridge.Handler = undefined,
    registered_async_handlers: [async_product_handler_count]native_sdk.bridge.AsyncHandler = undefined,
    preview_in_flight: [max_preview_in_flight]PreviewInFlight = @splat(.{}),
    next_preview_completion_id: u64 = 1,
    log_sink: ?log.Sink = null,
    renderer_error_window: renderer_errors.Window = .{},
    renderer_locale: ?notification_text.Locale = null,
    preview_high_water: u64 = 0,
    preview_grants: [product_control.max_file_preview_media]?PreviewGrant = @splat(null),
    /// What the address of a preview's copy starts with, once Application
    /// answers the requests made for one.
    preview_address_base: ?[]const u8 = null,
    preview_timer_armed: bool = false,
    file_action_timer_armed: bool = false,
    file_actions_in_flight: [2]?FileActionInFlight = @splat(null),
    file_save_completion: product_control.FileSavePort.Completion = undefined,
    file_action_high_water: u64 = 0,
    next_file_action_completion_id: u64 = 1,
    diff_in_flight: [max_diff_in_flight]DiffInFlight = @splat(.{}),
    next_diff_completion_id: u64 = 1,
    attachment_in_flight: [max_attachment_in_flight]AttachmentInFlight = @splat(.{}),
    next_attachment_completion_id: u64 = 1,

    pub fn init(
        allocator: std.mem.Allocator,
        control: *product_control.Runtime,
        account_commands: account_contract.AccountCommandSink,
        custom_provider_commands: models_contract.CommandSink,
        platform: Platform,
        automation: AutomationAuthority,
        bootstrap_window_id: native_sdk.platform.WindowId,
    ) std.mem.Allocator.Error!Dispatcher {
        std.debug.assert(bootstrap_window_id != 0);
        return .{
            .allocator = allocator,
            .control = control,
            .account_commands = account_commands,
            .custom_provider_commands = custom_provider_commands,
            .platform = platform,
            .automation = automation,
            .bootstrap_window_id = bootstrap_window_id,
            .delivery = .init(),
        };
    }

    pub fn deinit(self: *Dispatcher) void {
        self.stopIngress();
        self.callbacks.assertQuiescent();
        self.cancelPreviewConnection();
        self.disconnectDelivery();
        self.grants.invalidate();
        self.invalidateSkillPreparation();
        self.releaseAllAttachmentGrants();
        self.window_chrome_connected = false;
        self.control = null;
        self.delivery.deinitOwnedBuffers();
        self.model_choices.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn setModelsHost(self: *Dispatcher, host: ?ModelsHost) void {
        self.models_host = host;
    }

    pub fn setInboxHost(self: *Dispatcher, host: ?InboxHost) void {
        self.inbox_host = host;
    }

    pub fn setKnowledgeHost(self: *Dispatcher, host: ?KnowledgeHost) void {
        self.knowledge_host = host;
    }

    pub fn setFeedbackHost(self: *Dispatcher, host: ?FeedbackHost) void {
        self.feedback_host = host;
    }

    pub fn setConfigRecoveryHost(self: *Dispatcher, host: ?ConfigRecoveryHost) void {
        self.config_recovery_host = host;
    }

    pub fn setWebPageHost(self: *Dispatcher, host: ?web_page.Host) void {
        self.web_page_host = host;
    }

    pub fn setSettingsHost(self: *Dispatcher, host: ?SettingsHost) void {
        self.settings_host = host;
    }

    pub fn setLegacyCredentialsHost(self: *Dispatcher, host: ?LegacyCredentialsHost) void {
        self.legacy_credentials_host = host;
    }

    pub fn setDraftsHost(self: *Dispatcher, host: ?DraftsHost) void {
        self.drafts_host = host;
    }

    fn recordCommandFailure(self: *Dispatcher, name: commands.Name, err: anyerror) void {
        const sink = self.log_sink orelse return;
        sink.record(.@"error", .@"bridge.command_failed", .{
            .origin = commandFailureOrigin(name, err) orelse return,
            .command = name,
            .@"error" = err,
        });
    }

    fn syncHandler(comptime name: commands.Name, comptime handler: native_sdk.bridge.HandlerFn) native_sdk.bridge.HandlerFn {
        return struct {
            fn invoke(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
                return handler(context, invocation, output) catch |err| {
                    const self: *Dispatcher = @ptrCast(@alignCast(context));
                    self.recordCommandFailure(name, err);
                    return err;
                };
            }
        }.invoke;
    }

    fn failAsync(self: *Dispatcher, name: commands.Name, responder: native_sdk.bridge.AsyncResponder, id: []const u8, err: anyerror, message: ?[]const u8) void {
        self.recordCommandFailure(name, err);
        responder.fail(id, .handler_failed, message orelse @errorName(err)) catch {};
    }

    // Keep the public rejection text while recording the underlying Zig error.
    fn asyncHandler(self: *Dispatcher, comptime name: []const u8, comptime handler: anytype, comptime message: ?[]const u8) native_sdk.bridge.AsyncHandler {
        return .{ .name = name, .context = self, .invoke_fn = struct {
            fn invoke(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) anyerror!void {
                const dispatcher: *Dispatcher = @ptrCast(@alignCast(context));
                handler(dispatcher, invocation, responder) catch |err|
                    dispatcher.failAsync(@field(commands.Name, name), responder, invocation.request.id, err, message);
            }
        }.invoke };
    }

    /// Registers the complete product command table. Automation may change
    /// authority in controlled builds, but it does not add a parallel protocol.
    pub fn register(
        self: *Dispatcher,
        policy: native_sdk.BridgePolicy,
    ) native_sdk.BridgeDispatcher {
        const product_specs = [_]struct {
            name: []const u8,
            function: native_sdk.bridge.HandlerFn,
        }{
            .{ .name = commands.ping, .function = ping },
            .{ .name = commands.ping_ack, .function = acknowledgeEvent },
            .{ .name = commands.report_renderer_error, .function = reportRendererError },
            .{ .name = commands.feedback_describe, .function = describeFeedback },
            .{ .name = commands.feedback_stage, .function = stageFeedback },
            .{ .name = commands.settings_describe, .function = describeSettings },
            .{ .name = commands.settings_update, .function = updateSettings },
            .{ .name = commands.settings_import_legacy, .function = importLegacySettings },
            .{ .name = commands.knowledge_start, .function = startKnowledge },
            .{ .name = commands.config_recovery_describe, .function = describeConfigRecovery },
            .{ .name = commands.config_recovery_acknowledge, .function = acknowledgeConfigRecovery },
            .{ .name = commands.identity_legacy_credentials, .function = legacyCredentials },
            .{ .name = commands.drafts_describe, .function = describeDrafts },
            .{ .name = commands.connect, .function = connectEvents },
            .{ .name = commands.disconnect, .function = disconnectEvents },
            .{ .name = commands.window_chrome_connect, .function = connectWindowChrome },
            .{ .name = commands.window_chrome_refresh, .function = refreshWindowChrome },
            .{ .name = commands.window_chrome_control, .function = controlWindowChrome },
            .{ .name = commands.window_chrome_disconnect, .function = disconnectWindowChrome },
            .{ .name = commands.open_external_link, .function = openExternalLink },
            .{ .name = commands.web_page_open, .function = openWebPage },
            .{ .name = commands.web_page_place, .function = placeWebPage },
            .{ .name = commands.web_page_act, .function = actOnWebPage },
            .{ .name = commands.web_page_close, .function = closeWebPage },
            .{ .name = commands.register_notification_text, .function = registerNotificationText },
            .{ .name = commands.inbox_retry, .function = retryInbox },
            .{ .name = commands.inbox_load_earlier, .function = loadEarlierInbox },
            .{ .name = commands.inbox_mark_read, .function = markInboxRead },
            .{ .name = commands.cancel_file_action, .function = cancelFileAction },
            .{ .name = commands.file_changes, .function = listFileChanges },
            .{ .name = commands.remove_workspace, .function = removeWorkspace },
            .{ .name = commands.remove_project, .function = removeProject },
            .{ .name = commands.set_project_pinned, .function = setProjectPinned },
            .{ .name = commands.open_workspace, .function = openWorkspaceDirectory },
            .{ .name = commands.reset_automatic_workspace_root, .function = resetAutomaticWorkspaceRoot },
            .{ .name = commands.retry_automatic_workspace_root, .function = retryAutomaticWorkspaceRoot },
            .{ .name = commands.read_global_instructions, .function = readGlobalInstructions },
            .{ .name = commands.save_global_instructions, .function = saveGlobalInstructions },
            .{ .name = commands.read_memory, .function = readMemory },
            .{ .name = commands.set_memory_enabled, .function = setMemoryEnabled },
            .{ .name = commands.read_skill_scope, .function = readSkillScope },
            .{ .name = commands.refresh_workspace_skill_catalog, .function = refreshWorkspaceSkillCatalog },
            .{ .name = commands.refresh_skill_catalog, .function = refreshSkillCatalog },
            .{ .name = commands.set_skill_enabled, .function = setSkillEnabled },
            .{ .name = commands.prepare_skill_import, .function = prepareSkillImport },
            .{ .name = commands.install_skill, .function = installSkill },
            .{ .name = commands.reimport_skill, .function = reimportSkill },
            .{ .name = commands.uninstall_skill, .function = uninstallSkill },
            .{ .name = commands.uninstall_external_skill, .function = uninstallExternalSkill },
            .{ .name = commands.retry_skill, .function = retrySkill },
            .{ .name = commands.skill_detail, .function = skillDetail },
            .{ .name = commands.mcp_cancel_installation, .function = cancelMcpInstallation },
            .{ .name = commands.office_answer_request, .function = answerOfficeRequest },
            .{ .name = commands.mcp_create_stdio_server, .function = createMcpStdioServer },
            .{ .name = commands.mcp_create_http_server, .function = createMcpHttpServer },
            .{ .name = commands.mcp_update_stdio_connection, .function = updateMcpStdioConnection },
            .{ .name = commands.mcp_update_http_connection, .function = updateMcpHttpConnection },
            .{ .name = commands.mcp_rename_server, .function = renameMcpServer },
            .{ .name = commands.mcp_capture_secret, .function = captureMcpSecret },
            .{ .name = commands.mcp_authorize_oauth, .function = authorizeMcpOauth },
            .{ .name = commands.mcp_cancel_authorization, .function = cancelMcpAuthorization },
            .{ .name = commands.mcp_set_server_enabled, .function = setMcpServerEnabled },
            .{ .name = commands.mcp_set_allowed_tools, .function = setMcpAllowedTools },
            .{ .name = commands.mcp_remove_server, .function = removeMcpServer },
            .{ .name = commands.mcp_test_connection, .function = testMcpConnection },
            .{ .name = commands.mcp_apply_configuration, .function = applyMcpConfiguration },
            .{ .name = commands.mcp_refresh_catalog, .function = refreshMcpCatalog },
            .{ .name = commands.snapshot, .function = beginSnapshot },
            .{ .name = commands.snapshot_chunk, .function = fetchSnapshotChunk },
            .{ .name = commands.account_begin_login, .function = accountBeginLogin },
            .{ .name = commands.account_cancel_operation, .function = accountCancelOperation },
            .{ .name = commands.account_retry_refresh, .function = accountRetryRefresh },
            .{ .name = commands.account_refresh_summary, .function = accountRefreshSummary },
            .{ .name = commands.account_open_recharge, .function = accountOpenRecharge },
            .{ .name = commands.account_open_account_page, .function = accountOpenAccountPage },
            .{ .name = commands.account_open_membership, .function = accountOpenMembership },
            .{ .name = commands.models_refresh_catalog, .function = modelsRefreshCatalog },
            .{ .name = commands.models_set_reasoning_effort, .function = modelsSetReasoningEffort },
            .{ .name = commands.custom_provider_create, .function = customProviderCreate },
            .{ .name = commands.builtin_provider_create, .function = builtinProviderCreate },
            .{ .name = commands.builtin_provider_update_base_url, .function = builtinProviderUpdateBaseUrl },
            .{ .name = commands.custom_provider_update, .function = customProviderUpdate },
            .{ .name = commands.custom_provider_replace_credential, .function = customProviderReplaceCredential },
            .{ .name = commands.custom_provider_remove, .function = customProviderRemove },
            .{ .name = commands.custom_model_test, .function = customModelTest },
            .{ .name = commands.custom_model_add, .function = customModelAdd },
            .{ .name = commands.custom_model_replace, .function = customModelReplace },
            .{ .name = commands.custom_model_remove, .function = customModelRemove },
            .{ .name = commands.account_logout, .function = accountLogout },
            .{ .name = commands.create_task, .function = createTask },
            .{ .name = commands.task_handoff, .function = taskHandoff },
            .{ .name = commands.run, .function = runTask },
            .{ .name = commands.send_input, .function = sendInput },
            .{ .name = commands.retry_input, .function = retryInput },
            .{ .name = commands.edit_input, .function = editInput },
            .{ .name = commands.discard_input_retry, .function = discardInputRetry },
            .{ .name = commands.insert_input, .function = insertInput },
            .{ .name = commands.interrupt_with_input, .function = interruptWithInput },
            .{ .name = commands.withdraw_input, .function = withdrawInput },
            .{ .name = commands.stop_input, .function = stopInput },
            .{ .name = commands.answer_turn_start, .function = answerTurnStart },
            .{ .name = commands.delete_input, .function = deleteInput },
            .{ .name = commands.recover_run, .function = recoverRun },
            .{ .name = commands.restart_execution, .function = restartExecution },
            .{ .name = commands.stop, .function = stopTask },
            .{ .name = commands.control_goal, .function = controlGoal },
            .{ .name = commands.release_attachment, .function = releaseAttachment },
            .{ .name = commands.begin_attachment_receive, .function = beginAttachmentReceive },
            .{ .name = commands.append_attachment_receive, .function = appendAttachmentReceive },
            .{ .name = commands.finish_attachment_receive, .function = finishAttachmentReceive },
            .{ .name = commands.cancel_attachment_receive, .function = cancelAttachmentReceive },
            .{ .name = commands.set_approval_mode, .function = setApprovalMode },
            .{ .name = commands.restore_task, .function = restoreTask },
            .{ .name = commands.retry_session_close, .function = retrySessionClose },
            .{ .name = commands.compact, .function = compactTask },
            .{ .name = commands.cancel_compact, .function = cancelCompact },
            .{ .name = commands.refresh_task_skill_catalog, .function = refreshTaskSkillCatalog },
            .{ .name = commands.cancel, .function = cancelTask },
            .{ .name = commands.respond_ui, .function = respondUi },
            .{ .name = commands.rename_task, .function = renameTask },
            .{ .name = commands.set_task_project, .function = setTaskProject },
            .{ .name = commands.set_task_pinned, .function = setTaskPinned },
            .{ .name = commands.archive_task, .function = archiveTask },
            .{ .name = commands.mark_task_completion_seen, .function = markTaskCompletionSeen },
            .{ .name = commands.watch_shared_tasks, .function = watchSharedTasks },
            .{ .name = commands.act_on_shared_task, .function = actOnSharedTask },
            .{ .name = commands.delete_task, .function = deleteTask },
            .{ .name = commands.retry_shared_deletion, .function = retrySharedDeletion },
            .{ .name = commands.keep_task_unshared, .function = keepTaskUnshared },
            .{ .name = commands.recover_task_history, .function = recoverTaskHistory },
            .{ .name = commands.create_scheduled_task, .function = createScheduledTask },
            .{ .name = commands.update_scheduled_task, .function = updateScheduledTask },
            .{ .name = commands.set_scheduled_task_enabled, .function = setScheduledTaskEnabled },
            .{ .name = commands.run_scheduled_task_now, .function = runScheduledTaskNow },
            .{ .name = commands.delete_scheduled_task, .function = deleteScheduledTask },
            .{ .name = commands.recover_scheduled_task_store, .function = recoverScheduledTaskStore },
        };
        comptime std.debug.assert(product_specs.len == sync_product_handler_count);
        inline for (product_specs, 0..) |spec, index| self.registered_handlers[index] = .{
            .name = spec.name,
            .context = self,
            .invoke_fn = syncHandler(@field(commands.Name, spec.name), spec.function),
        };
        self.registered_async_handlers[0] = .{
            .name = commands.preview_file,
            .context = self,
            .invoke_fn = previewFile,
        };
        self.registered_async_handlers[1] = .{
            .name = commands.diff_file,
            .context = self,
            .invoke_fn = diffFile,
        };
        self.registered_async_handlers[2] = self.asyncHandler(commands.choose_attachments, chooseAttachmentsChecked, null);
        self.registered_async_handlers[3] = .{
            .name = commands.add_dropped_attachments,
            .context = self,
            .invoke_fn = addDroppedAttachments,
        };
        self.registered_async_handlers[4] = self.asyncHandler(commands.begin_attachment_add, beginAttachmentAddChecked, null);
        self.registered_async_handlers[5] = self.asyncHandler(commands.append_attachment_add, appendAttachmentAddChecked, null);
        self.registered_async_handlers[6] = self.asyncHandler(commands.finish_attachment_add, finishAttachmentAddChecked, null);
        self.registered_async_handlers[7] = self.asyncHandler(commands.cancel_attachment_add, cancelAttachmentAddChecked, null);
        self.registered_async_handlers[8] = self.asyncHandler(commands.release_preview, releasePreviewChecked, "Invalid preview release");
        self.registered_async_handlers[9] = self.asyncHandler(commands.file_action, beginFileAction, "File action rejected");
        self.registered_async_handlers[26] = self.asyncHandler(commands.register_output, beginOutputRegistration, "Output registration rejected");
        self.registered_async_handlers[27] = .{ .name = commands.describe_file, .context = self, .invoke_fn = describeFile };
        self.registered_async_handlers[10] = .{ .name = commands.list_directory, .context = self, .invoke_fn = listDirectory };
        self.registered_async_handlers[12] = self.asyncHandler(commands.choose_workspace, chooseWorkspaceChecked, null);
        self.registered_async_handlers[13] = self.asyncHandler(commands.choose_automatic_workspace_root, chooseAutomaticRootChecked, null);
        self.registered_async_handlers[14] = self.asyncHandler(commands.choose_skill_import, chooseSkillImportChecked, null);
        self.registered_async_handlers[15] = self.asyncHandler(commands.export_skill, exportSkillChecked, null);
        self.registered_async_handlers[16] = self.asyncHandler(commands.mcp_approve_connection, beginMcpApproval, null);
        self.registered_async_handlers[17] = self.asyncHandler(commands.mcp_probe_http_draft, beginMcpHttpDraft, null);
        self.registered_async_handlers[18] = self.asyncHandler(commands.mcp_verify_add_http_draft, beginMcpDraftAdd, null);
        self.registered_async_handlers[19] = .{ .name = commands.media_preview, .context = self, .invoke_fn = mediaPreview };
        self.registered_async_handlers[20] = self.asyncHandler(commands.add_project, chooseWorkspaceChecked, null);
        self.registered_async_handlers[21] = self.asyncHandler(commands.read_run_process, respondRunProcess, "Process records are unavailable");
        self.registered_async_handlers[22] = self.asyncHandler(commands.inbox_read_conversation, beginInboxConversation, "Inbox messages are unavailable");
        self.registered_async_handlers[23] = self.asyncHandler(commands.inbox_read_task, beginInboxTask, "Inbox task details are unavailable");
        self.registered_async_handlers[24] = self.asyncHandler(commands.inbox_open_file, beginInboxFileOpen, "Inbox files are unavailable");
        self.registered_async_handlers[25] = self.asyncHandler(commands.inbox_send, beginInboxSend, "Inbox message was not sent");
        self.registered_async_handlers[11] = self.asyncHandler(commands.inbox_list_people, beginInboxPeople, "Inbox members are unavailable");
        self.registered_async_handlers[28] = self.asyncHandler(commands.feedback_submit, beginFeedback, "Feedback was not sent");
        self.registered_async_handlers[29] = self.asyncHandler(commands.drafts_read, beginDraftRead, "Drafts are unavailable");
        self.registered_async_handlers[30] = self.asyncHandler(commands.drafts_write, beginDraftWrite, "Drafts are unavailable");
        self.registered_async_handlers[31] = self.asyncHandler(commands.drafts_import_legacy, beginDraftImport, "Drafts are unavailable");
        self.registered_async_handlers[32] = self.asyncHandler(commands.media_thumbnail, beginMediaThumbnail, "Thumbnail rejected");
        self.registered_async_handlers[33] = self.asyncHandler(commands.models_read_load, MenuReader(.load).begin, "Model load is unavailable");
        self.registered_async_handlers[34] = self.asyncHandler(commands.models_read_ratios, MenuReader(.ratio).begin, "Model ratios are unavailable");
        self.registered_async_handlers[35] = self.asyncHandler(commands.web_page_open_file, openFilePage, "File page rejected");
        self.registered_async_handlers[36] = self.asyncHandler(commands.read_shared_messages, respondSharedMessages, "Shared messages are unavailable");
        self.registered_async_handlers[37] = self.asyncHandler(commands.select_task_model, selectTaskModel, null);
        self.registered_async_handlers[38] = self.asyncHandler(commands.set_task_reasoning_effort, setTaskReasoningEffort, null);
        self.registered_async_handlers[39] = self.asyncHandler(commands.knowledge_list_spaces, KnowledgeHandler(.spaces).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[40] = self.asyncHandler(commands.knowledge_read_measures, KnowledgeHandler(.measures).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[41] = self.asyncHandler(commands.knowledge_list_files, KnowledgeHandler(.files).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[42] = self.asyncHandler(commands.knowledge_read_file, KnowledgeHandler(.file).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[43] = self.asyncHandler(commands.knowledge_create, KnowledgeHandler(.create).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[44] = self.asyncHandler(commands.knowledge_edit, KnowledgeHandler(.edit).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[45] = self.asyncHandler(commands.knowledge_remove, KnowledgeHandler(.remove).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[46] = self.asyncHandler(commands.knowledge_remove_material, KnowledgeHandler(.remove_material).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[47] = self.asyncHandler(commands.knowledge_pick_materials, KnowledgeHandler(.pick).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[48] = self.asyncHandler(commands.knowledge_begin_upload, KnowledgeHandler(.begin_upload).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[49] = self.asyncHandler(commands.knowledge_read_upload, KnowledgeHandler(.read_upload).begin, "Knowledge spaces are unavailable");
        self.registered_async_handlers[50] = self.asyncHandler(commands.knowledge_stop_upload, KnowledgeHandler(.stop_upload).begin, "Knowledge spaces are unavailable");
        return .{
            .policy = policy,
            .registry = .{ .handlers = &self.registered_handlers },
            .async_registry = .{ .handlers = &self.registered_async_handlers },
        };
    }

    pub fn stopIngress(self: *Dispatcher) void {
        self.callbacks.stopIngress();
        if (self.renderer_error_window.len != 0) {
            self.platform.cancel_timer_fn(self.platform.context, renderer_errors_timer_id) catch {};
            self.renderer_error_window.flush(self.log_sink.?);
        }
        self.finishMcpHttpDraft("unavailable");
        self.cancelMcpDraftAdd();
        self.settleModelChoices();
        self.settleMenuReads();
        self.settleDialogs();
    }

    /// App closes the freshly constructed dispatcher until all startup product
    /// state has been committed, then opens it exactly once before the Native
    /// Runtime loads the first Renderer window.
    pub fn startIngress(self: *Dispatcher) void {
        self.callbacks.startIngress();
    }

    pub fn assertQuiescent(self: *Dispatcher) void {
        self.callbacks.assertQuiescent();
        std.debug.assert(self.mcp_draft_probe == null and self.mcp_draft_add == null and self.menu_reads.load == null and self.menu_reads.ratio == null);
        std.debug.assert(self.model_choices.items.len == 0);
        for (self.dialogs) |entry| std.debug.assert(!entry.active);
    }

    pub fn detachProductControl(self: *Dispatcher) void {
        if (self.control) |control| control.clearSkillReaders();
        if (self.control) |control| control.cancelSnapshot();
        self.mcp_management_host = null;
        self.control = null;
    }

    pub fn attachMcpManagementHost(
        self: *Dispatcher,
        host: McpManagementHost,
    ) void {
        std.debug.assert(self.control != null);
        std.debug.assert(self.mcp_management_host == null);
        self.mcp_management_host = host;
    }

    fn recordDisconnect(self: *Dispatcher, generation: u64, window: native_sdk.platform.WindowId) void {
        if (self.log_sink) |sink| sink.record(.info, .@"bridge.disconnected", .{
            .window_id = window,
            .generation = generation,
            .outcome = .disconnected,
        });
    }

    fn disconnectDelivery(self: *Dispatcher) void {
        if (self.control) |control| control.clearSkillReaders();
        if (self.delivery.connectedGeneration()) |generation|
            self.recordDisconnect(generation, self.delivery.connectedWindow().?);
        self.delivery.breakConnection(self.transport());
    }

    pub fn breakConnection(self: *Dispatcher) void {
        self.last_media_scope_task = null;
        self.finishMcpHttpDraft("unavailable");
        self.cancelMcpDraftAdd();
        self.closeWebPages();
        self.settleModelChoices();
        self.settleMenuReads();
        self.settleDialogs();
        if (self.inbox_host) |host| host.cancel_fn(host.context);
        if (self.knowledge_host) |host| host.cancel_fn(host.context);
        self.cancelFileActionConnection();
        self.cancelPreviewConnection();
        if (self.control) |control| control.cancelSnapshot();
        self.disconnectDelivery();
        self.grants.invalidate();
        self.invalidateSkillPreparation();
        self.releaseAllAttachmentGrants();
    }

    fn releaseAllAttachmentGrants(self: *Dispatcher) void {
        if (self.control) |control| for (self.attachment_in_flight) |slot| {
            if (slot.active) {
                if (slot.dialog_handle != 0) {
                    self.platform.cancel_dialog_fn(self.platform.context, slot.dialog_handle);
                    self.completeAttachmentStaging(slot.completion_id, .cancelled);
                } else _ = control.cancelAttachmentStaging(slot.completion_id);
            }
        };
        if (self.receive_active) |receive| {
            if (self.control) |control| {
                if (!control.attachmentWriterActive()) {
                    _ = control.cancelAttachmentPreparation(receive.product_id);
                    _ = control.cancelAttachmentReceive(receive.product_id);
                }
            }
        }
        self.receive_active = null;
        self.receive_high_water = 0;
        var ids: [attachment_grant.capacity]u64 = undefined;
        const taken = self.attachment_grants.takeAll(&ids);
        const control = self.control orelse return;
        for (taken) |id| _ = control.releaseAttachment(id);
    }

    fn releaseAttachmentDescriptors(
        self: *Dispatcher,
        descriptors: []const product_control.AttachmentDescriptor,
    ) void {
        const control = self.control orelse return;
        for (descriptors) |descriptor| _ = control.releaseAttachment(descriptor.id);
    }

    pub fn connectedWindow(self: *const Dispatcher) ?native_sdk.platform.WindowId {
        return self.delivery.connectedWindow();
    }

    pub fn productDelivery(self: *Dispatcher) *product_delivery.Delivery {
        return &self.delivery;
    }

    pub fn onTimer(self: *Dispatcher, timer_id: u64) bool {
        if (timer_id == renderer_errors_timer_id) {
            const window = &self.renderer_error_window;
            if (window.len != 0) {
                const remaining = window.deadline_ns -| self.now();
                if (remaining == 0) window.flush(self.log_sink.?) else self.platform.start_timer_fn(self.platform.context, timer_id, remaining, false) catch {};
            }
            // The caller publishes Product changes only for timers that need it.
            return false;
        }
        if (timer_id == file_action_timer_id) {
            if (self.control) |control| control.drainFileActions(self.fileActionSink());
            self.updateFileActionTimer();
            return true;
        }
        if (timer_id == preview_timer_id) {
            if (self.control) |control| {
                control.drainFilePreviewCompletions(self.filePreviewSink());
                self.dropEndedPreviews(control);
            }
            self.updatePreviewTimer();
            return true;
        }
        return self.delivery.onTimer(timer_id);
    }

    pub fn emitProductChanged(self: *Dispatcher) !void {
        self.deliverNotificationTask() catch {};
        const control = self.control orelse return;
        const revision = control.currentRevision();
        _ = self.delivery.deliverRevision(
            revision,
            control.projectionSecurityEpoch(),
            self.now(),
            self.transport(),
        ) catch |err| switch (err) {
            error.RevisionRetryExhausted, error.RevisionRetryUnavailable => {
                const revision_decision = product_control.decideTransportFailure(.{
                    .stage = .revision_delivery,
                });
                const connection_decision = product_control.decideTransportFailure(.{
                    .stage = .connection_generation,
                });
                std.debug.assert(revision_decision == .retry);
                std.debug.assert(connection_decision == .detach_renderer);
                self.breakConnection();
                return error.RuntimeRevisionDeliveryUnavailable;
            },
            else => return err,
        };
    }

    pub fn openTaskFromNotification(self: *Dispatcher, task_id: u64) !void {
        const control = self.control orelse return;
        _ = control.taskWorkspaceId(task_id) catch return;
        self.pending_notification_task = task_id;
        try self.deliverNotificationTask();
    }

    fn deliverNotificationTask(self: *Dispatcher) !void {
        const task_id = self.pending_notification_task orelse return;
        const window_id = self.delivery.connectedWindow() orelse return;
        const generation = self.delivery.connectedGeneration() orelse return;
        const control = self.control orelse return;
        _ = control.taskWorkspaceId(task_id) catch {
            self.pending_notification_task = null;
            return;
        };
        var buffer: [128]u8 = undefined;
        const detail = try std.fmt.bufPrint(&buffer, "{{\"generation\":\"{d}\",\"taskId\":\"{d}\"}}", .{ generation, task_id });
        try self.platform.emit_fn(self.platform.context, window_id, "metawork:open-task", detail);
        self.pending_notification_task = null;
    }

    fn ping(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        self.sequence += 1;
        const on_main_thread = self.platform.on_main_thread_fn(self.platform.context);
        var detail_buffer: [512]u8 = undefined;
        const detail = try std.fmt.bufPrint(
            &detail_buffer,
            "{{\"sequence\":{d},\"transport\":\"Runtime.emitWindowEvent\",\"origin\":\"{s}\",\"onMainThread\":{},\"requestBytes\":{d}}}",
            .{ self.sequence, invocation.source.origin, on_main_thread, invocation.request.payload.len },
        );
        try self.platform.emit_fn(
            self.platform.context,
            invocation.source.window_id,
            event_name,
            detail,
        );
        return std.fmt.bufPrint(
            output,
            "{{\"sequence\":{d},\"transport\":\"BridgeDispatcher.response\",\"origin\":\"{s}\",\"onMainThread\":{}}}",
            .{ self.sequence, invocation.source.origin, on_main_thread },
        );
    }

    fn acknowledgeEvent(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        const acknowledged = try handlers.acknowledgementSequence(invocation.request.payload);
        if (acknowledged == 0 or acknowledged > self.sequence) return error.SequenceMismatch;
        self.acknowledged_sequence = @max(self.acknowledged_sequence, acknowledged);
        const on_main_thread = self.platform.on_main_thread_fn(self.platform.context);
        std.debug.print("metawork.smoke.event_ack sequence={d} origin={s} main_thread={}\n", .{
            acknowledged,
            invocation.source.origin,
            on_main_thread,
        });
        return std.fmt.bufPrint(
            output,
            "{{\"sequence\":{d},\"transport\":\"React.eventAck\",\"origin\":\"{s}\",\"onMainThread\":{}}}",
            .{
                acknowledged,
                invocation.source.origin,
                on_main_thread,
            },
        );
    }

    fn reportRendererError(context: *anyopaque, invocation: native_sdk.bridge.Invocation, _: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireBootstrapWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayload(renderer_errors.Report, invocation.request.payload);
        defer parsed.deinit();
        try parsed.value.validate();
        const task_id = if (parsed.value.taskId) |id| try handlers.parseWireId(id) else null;
        if (self.log_sink) |sink| {
            const now_ns = self.now();
            const window = &self.renderer_error_window;
            if (window.len != 0 and now_ns >= window.deadline_ns) window.flush(sink);
            if (window.len == 0) {
                const interval = std.time.ns_per_min;
                window.deadline_ns = now_ns +| interval;
                // Arrival of the next report and shutdown also drain an expired
                // window if the platform cannot schedule its one-shot timer.
                self.platform.start_timer_fn(self.platform.context, renderer_errors_timer_id, interval, false) catch {};
            }
            window.add(sink, parsed.value, task_id);
        }
        return "{}";
    }

    fn recordConnectMismatch(self: *Dispatcher, window: native_sdk.platform.WindowId, outcome: enum { identity_mismatch, revision_mismatch }) void {
        if (self.log_sink) |sink| sink.record(.@"error", .@"bridge.connected", .{
            .origin = log.Origin.internal,
            .window_id = window,
            .generation = @as(?u64, null),
            .outcome = outcome,
        });
    }

    fn connectEvents(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireBootstrapWindow(invocation.source.window_id);
        if (self.delivery.connectedWindow()) |window_id|
            if (window_id != invocation.source.window_id) return error.EventWindowMismatch;
        errdefer self.breakConnection();
        var parsed = try handlers.parsePayload(
            handlers.RendererBridgeConnect,
            invocation.request.payload,
        );
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value.contractId, commands.contract_id)) {
            self.breakConnection();
            self.recordConnectMismatch(invocation.source.window_id, .identity_mismatch);
            return std.fmt.bufPrint(
                output,
                "{{\"accepted\":false,\"contractId\":\"{s}\",\"contractRevision\":{d},\"generation\":null,\"error\":\"identity_mismatch\"}}",
                .{ commands.contract_id, commands.contract_revision },
            );
        }
        if (parsed.value.contractRevision != commands.contract_revision) {
            self.breakConnection();
            self.recordConnectMismatch(invocation.source.window_id, .revision_mismatch);
            return std.fmt.bufPrint(
                output,
                "{{\"accepted\":false,\"contractId\":\"{s}\",\"contractRevision\":{d},\"generation\":null,\"error\":\"revision_mismatch\"}}",
                .{ commands.contract_id, commands.contract_revision },
            );
        }
        if (self.control) |control| control.cancelSnapshot();
        self.closeWebPages();
        self.cancelPreviewConnection();
        if (self.inbox_host) |host| host.cancel_fn(host.context);
        if (self.knowledge_host) |host| host.cancel_fn(host.context);
        self.settleMenuReads();
        self.settleDialogs();
        self.cancelFileActionConnection();
        const previous = self.delivery.connectedGeneration();
        if (self.control) |control| control.clearSkillReaders();
        const generation = try self.delivery.connect(invocation.source.window_id, self.transport());
        if (previous) |old| self.recordDisconnect(old, invocation.source.window_id);
        self.deliverNotificationTask() catch {};
        self.preview_high_water = 0;
        self.file_action_high_water = 0;
        self.grants.invalidate();
        self.invalidateSkillPreparation();
        self.releaseAllAttachmentGrants();
        try self.platform.wake_fn(self.platform.context);
        const response = try std.fmt.bufPrint(
            output,
            "{{\"accepted\":true,\"contractId\":\"{s}\",\"contractRevision\":{d},\"generation\":\"{d}\",\"error\":null,\"attachmentInput\":{{\"mode\":\"{s}\",\"maxChunkBytes\":\"{d}\"}}}}",
            .{ commands.contract_id, commands.contract_revision, generation, @tagName(self.platform.attachment_input), attachment_chunk_bytes },
        );
        if (self.log_sink) |sink| sink.record(.info, .@"bridge.connected", .{ .window_id = invocation.source.window_id, .generation = generation, .outcome = .connected });
        // Notification texts can arrive during bootstrap, before this connection.
        if (self.renderer_locale) |locale| self.reportDisplayLanguage(locale);
        return response;
    }

    fn disconnectEvents(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.EventDisconnect, invocation.request.payload);
        defer parsed.deinit();
        const generation = try handlers.parseWireId(parsed.value.generation);
        try self.delivery.validateConnection(generation, invocation.source.window_id);
        defer self.grants.invalidate();
        defer self.invalidateSkillPreparation();
        defer self.breakConnection();
        return std.fmt.bufPrint(output, "{{\"generation\":\"{d}\",\"detached\":true}}", .{generation});
    }

    fn connectWindowChrome(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireBootstrapWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context))
            return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayload(handlers.Empty, invocation.request.payload);
        defer parsed.deinit();
        // The first request of a new document: one that was reloaded in
        // place told nobody, and its pages are still on the window.
        self.closeWebPages();
        self.window_chrome_connected = false;
        self.window_chrome_generation +%= 1;
        if (self.window_chrome_generation == 0) self.window_chrome_generation = 1;
        const environment = try self.platform.window_chrome_connect_fn(
            self.platform.context,
            invocation.source.window_id,
        );
        self.window_chrome_connected = true;
        return encodeWindowChromeEnvironment(
            output,
            self.window_chrome_generation,
            environment,
        );
    }

    fn refreshWindowChrome(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireBootstrapWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context))
            return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayload(handlers.WindowChromeRefresh, invocation.request.payload);
        defer parsed.deinit();
        const generation = try handlers.parseWireId(parsed.value.generation);
        try self.validateWindowChromeSession(invocation.source.window_id, generation);
        const environment = try self.platform.window_chrome_refresh_fn(
            self.platform.context,
            invocation.source.window_id,
        );
        return encodeWindowChromeEnvironment(output, generation, environment);
    }

    fn disconnectWindowChrome(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireBootstrapWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context))
            return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayload(handlers.WindowChromeDisconnect, invocation.request.payload);
        defer parsed.deinit();
        const generation = try handlers.parseWireId(parsed.value.generation);
        try self.validateWindowChromeSession(invocation.source.window_id, generation);
        self.window_chrome_connected = false;
        return std.fmt.bufPrint(output, "{{\"generation\":\"{d}\",\"detached\":true}}", .{generation});
    }

    fn controlWindowChrome(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireBootstrapWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context))
            return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayload(handlers.WindowChromeControl, invocation.request.payload);
        defer parsed.deinit();
        const action: WindowChromeControlAction = if (std.mem.eql(u8, parsed.value.action, "minimize"))
            .minimize
        else if (std.mem.eql(u8, parsed.value.action, "toggle_maximize"))
            .toggle_maximize
        else if (std.mem.eql(u8, parsed.value.action, "close"))
            .close
        else
            return error.InvalidBridgePayload;
        const generation = try handlers.parseWireId(parsed.value.generation);
        try self.validateWindowChromeSession(invocation.source.window_id, generation);
        try self.platform.window_chrome_control_fn(
            self.platform.context,
            invocation.source.window_id,
            action,
        );
        return encodeWindowChromeHandled(output, generation);
    }

    fn validateWindowChromeSession(
        self: *const Dispatcher,
        window_id: native_sdk.platform.WindowId,
        generation: u64,
    ) !void {
        if (!self.window_chrome_connected or
            window_id != self.bootstrap_window_id or
            generation == 0 or
            generation != self.window_chrome_generation)
            return error.StaleWindowChromeDocument;
    }

    fn beginFeedback(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayloadWithLimit(handlers.FeedbackSubmit, invocation.request.payload, 512 * 1024);
        defer parsed.deinit();
        const value = parsed.value;
        // A connection failure is reported from the startup window before
        // any App connection exists, and then without a session.
        if (value.generation) |generation| {
            try self.requireManagementAuthority(invocation.source.window_id);
            try self.delivery.validateConnection(try handlers.parseWireId(generation), invocation.source.window_id);
        } else {
            try self.requireBootstrapWindow(invocation.source.window_id);
            if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
            if (value.transcriptBytes != null) return error.InvalidBridgePayload;
        }
        const request_id = try handlers.parseWireId(value.requestId);
        if (request_id == 0) return error.InvalidBridgePayload;
        const host = self.feedback_host orelse return error.InvalidBridgePayload;
        const diagnostics: ?feedback.Diagnostics = if (value.diagnostics) |input| .{
            // A crash or an abnormal exit is the Host's own report, never the Renderer's.
            .source = switch (std.meta.stringToEnum(feedback.Source, input.source) orelse return error.InvalidBridgePayload) {
                .run, .connection => |source| source,
                .crash, .abnormal_exit => return error.InvalidBridgePayload,
            },
            .category = input.category,
            .code = input.code,
            .http_status = input.httpStatus,
            .request_id = input.requestId,
            .attempts = if (input.attempts) |text| std.math.cast(u32, try handlers.parseWireId(text)) orelse return error.InvalidBridgePayload else null,
        } else null;
        const submission: feedback.Submission = .{
            .delivery = std.meta.stringToEnum(feedback.Delivery, value.delivery) orelse return error.InvalidBridgePayload,
            .request_id = request_id,
            .kind = std.meta.stringToEnum(feedback.Kind, value.kind) orelse return error.InvalidBridgePayload,
            .description = value.description,
            .model = value.model,
            .diagnostics = diagnostics,
            .key = value.key,
            .transcript_bytes = if (value.transcriptBytes) |text| try handlers.parseWireId(text) else null,
            .automatic = value.automatic,
            .task_id = if (value.taskId) |text| try handlers.parseWireId(text) else null,
            .run_id = if (value.runId) |text| try handlers.parseWireId(text) else null,
        };
        if (!host.submit_fn(host.context, responder, invocation.request.id, submission)) return error.InvalidBridgePayload;
    }

    fn describeFeedback(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireBootstrapWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayload(handlers.Empty, invocation.request.payload);
        defer parsed.deinit();
        const description: FeedbackDescription = if (self.feedback_host) |host| host.describe_fn(host.context) else .{ .detail_logs = false, .automatic_reports = false };
        return std.fmt.bufPrint(output, "{{\"detailLogs\":{},\"automaticReports\":{}}}", .{ description.detail_logs, description.automatic_reports });
    }

    fn describeSettings(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.Empty, invocation.request.payload);
        defer parsed.deinit();
        const host = self.settings_host orelse return error.InvalidBridgePayload;
        return writeSettingsView(output, host.describe_fn(host.context));
    }

    /// One change at a time; the reply carries the settings as recorded.
    fn updateSettings(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.SettingsChange, invocation.request.payload);
        defer parsed.deinit();
        const change = try settingsChange(parsed.value);
        if (change.count() != 1) return error.InvalidBridgePayload;
        const host = self.settings_host orelse return error.InvalidBridgePayload;
        return writeSettingsResult(output, host.update_fn(host.context, change), host.describe_fn(host.context));
    }

    /// Transition T6: the values an older release kept in the Renderer.
    fn importLegacySettings(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.SettingsChange, invocation.request.payload);
        defer parsed.deinit();
        const change = try settingsChange(parsed.value);
        // No older release kept whether new Tasks are shared.
        if (change.count() == 0 or change.share_new_tasks != null) return error.InvalidBridgePayload;
        const host = self.settings_host orelse return error.InvalidBridgePayload;
        return writeSettingsResult(output, host.import_legacy_fn(host.context, change), host.describe_fn(host.context));
    }

    fn describeConfigRecovery(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.Empty, invocation.request.payload);
        defer parsed.deinit();
        const host = self.config_recovery_host orelse return error.InvalidBridgePayload;
        return writeConfigs(output, host.pending_fn(host.context));
    }

    /// The reply carries what is still to be shown.
    fn acknowledgeConfigRecovery(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.ConfigRecoveryAcknowledge, invocation.request.payload);
        defer parsed.deinit();
        var seen: std.EnumSet(config_file.Config) = .empty;
        for (parsed.value.configs) |name|
            seen.insert(std.meta.stringToEnum(config_file.Config, name) orelse return error.InvalidBridgePayload);
        const host = self.config_recovery_host orelse return error.InvalidBridgePayload;
        host.acknowledge_fn(host.context, seen);
        return writeConfigs(output, host.pending_fn(host.context));
    }

    /// Transition T4: describes the old credentials left for the user, or
    /// records the user's answer about them.
    fn legacyCredentials(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.LegacyCredentials, invocation.request.payload);
        defer parsed.deinit();
        const action = std.meta.stringToEnum(LegacyCredentialsAction, parsed.value.action) orelse return error.InvalidBridgePayload;
        const view: LegacyCredentialsView = if (self.legacy_credentials_host) |host|
            host.run_fn(host.context, action) orelse return error.LegacyCredentialsUnavailable
        else
            .{};
        return std.fmt.bufPrint(output, "{{\"items\":{d},\"notice\":{},\"requested\":{},\"signIn\":{}}}", .{ view.items, view.notice, view.requested, view.sign_in });
    }

    fn describeDrafts(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.Empty, invocation.request.payload);
        defer parsed.deinit();
        const host = self.drafts_host orelse
            return std.fmt.bufPrint(output, "{{\"available\":false,\"store\":null,\"tasks\":[],\"projects\":[],\"handoffs\":[]}}", .{});
        return host.describe_fn(host.context, output);
    }

    /// The request's connection and id; drafts answer only the current one.
    fn draftRequest(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, generation: []const u8, request_id: []const u8) !u64 {
        try self.requireManagementAuthority(invocation.source.window_id);
        try self.delivery.validateConnection(try handlers.parseWireId(generation), invocation.source.window_id);
        const id = try handlers.parseWireId(request_id);
        if (id == 0) return error.InvalidBridgePayload;
        return id;
    }

    fn beginDraftRead(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.DraftRead, invocation.request.payload);
        defer parsed.deinit();
        const request_id = try self.draftRequest(invocation, parsed.value.generation, parsed.value.requestId);
        const slot = try draftSlot(parsed.value.slot);
        const host = self.drafts_host orelse return error.InvalidBridgePayload;
        if (!host.read_fn(host.context, responder, invocation.request.id, request_id, slot)) return error.InvalidBridgePayload;
    }

    fn beginDraftWrite(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayloadWithLimit(handlers.DraftWrite, invocation.request.payload, native_sdk.bridge.max_message_bytes);
        defer parsed.deinit();
        const request_id = try self.draftRequest(invocation, parsed.value.generation, parsed.value.requestId);
        const slot = try draftSlot(parsed.value.slot);
        const value: ?drafts.Value = if (parsed.value.value == .null) null else drafts.format.decodeWire(parsed.arena.allocator(), slot, parsed.value.value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidDraft => return error.InvalidBridgePayload,
        };
        const host = self.drafts_host orelse return error.InvalidBridgePayload;
        if (!host.write_fn(host.context, responder, invocation.request.id, request_id, slot, value)) return error.InvalidBridgePayload;
    }

    /// Transition: see src/product/drafts/legacy_handoff_import.zig. Items
    /// that do not decode are left out; the answer lists the rest.
    fn beginDraftImport(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayloadWithLimit(handlers.DraftImport, invocation.request.payload, native_sdk.bridge.max_message_bytes);
        defer parsed.deinit();
        const request_id = try self.draftRequest(invocation, parsed.value.generation, parsed.value.requestId);
        if (parsed.value.items.len == 0 or parsed.value.items.len > drafts.format.max_handoffs) return error.InvalidBridgePayload;
        const arena = parsed.arena.allocator();
        var items: std.ArrayList(drafts.legacy_handoff_import.Item) = .empty;
        for (parsed.value.items) |wire| {
            const operation = drafts.format.parseOperation(wire.operationId) orelse continue;
            const record = drafts.format.decodeWire(arena, .{ .handoff = operation }, wire.record) catch continue;
            const content: ?drafts.format.NewDraft = if (wire.content == .null) null else (drafts.format.decodeWire(arena, .{ .new = .{ .handoff = operation } }, wire.content) catch continue).new;
            try items.append(arena, .{ .operation = operation, .record = record.handoff, .content = content });
        }
        const host = self.drafts_host orelse return error.InvalidBridgePayload;
        if (!host.import_legacy_fn(host.context, responder, invocation.request.id, request_id, items.items)) return error.InvalidBridgePayload;
    }

    fn stageFeedback(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(handlers.FeedbackStage, invocation.request.payload, native_sdk.bridge.max_message_bytes);
        defer parsed.deinit();
        try self.delivery.validateConnection(try handlers.parseWireId(parsed.value.generation), invocation.source.window_id);
        const offset = try handlers.parseWireId(parsed.value.offset);
        const host = self.feedback_host orelse return error.InvalidBridgePayload;
        const staged = try host.stage_fn(host.context, parsed.value.key, offset, parsed.value.text);
        return std.fmt.bufPrint(output, "{{\"stagedBytes\":\"{d}\"}}", .{staged});
    }

    fn retryInbox(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        return self.inboxCommand(invocation, output, .retry);
    }

    fn loadEarlierInbox(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        return self.inboxCommand(invocation, output, .earlier);
    }

    fn markInboxRead(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        return self.inboxCommand(invocation, output, .mark_read);
    }

    fn inboxCommand(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, output: []u8, comptime kind: enum { retry, earlier, mark_read }) anyerror![]const u8 {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        const result: inbox.CommandOutcome = switch (kind) {
            .retry => retry: {
                var parsed = try handlers.parsePayload(handlers.InboxBinding, invocation.request.payload);
                defer parsed.deinit();
                const binding = try handlers.parseWireId(parsed.value.binding);
                const host = self.inbox_host orelse break :retry .unavailable;
                break :retry host.retry_fn(host.context, binding);
            },
            .earlier => earlier: {
                var parsed = try handlers.parsePayload(handlers.InboxBinding, invocation.request.payload);
                defer parsed.deinit();
                const binding = try handlers.parseWireId(parsed.value.binding);
                const host = self.inbox_host orelse break :earlier .unavailable;
                break :earlier host.load_earlier_fn(host.context, binding);
            },
            .mark_read => mark: {
                var parsed = try handlers.parsePayload(handlers.InboxMarkRead, invocation.request.payload);
                defer parsed.deinit();
                const binding = try handlers.parseWireId(parsed.value.binding);
                const host = self.inbox_host orelse break :mark .unavailable;
                break :mark host.mark_read_fn(host.context, binding, parsed.value.peerId, parsed.value.upToId);
            },
        };
        return std.fmt.bufPrint(output, "{{\"outcome\":\"{s}\"}}", .{@tagName(result)});
    }

    fn beginInboxConversation(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayload(handlers.InboxConversationRead, invocation.request.payload);
        defer parsed.deinit();
        // Answers belong to the connection that asked, like Tool pages.
        try self.delivery.validateConnection(try handlers.parseWireId(parsed.value.generation), invocation.source.window_id);
        const request_id = try handlers.parseWireId(parsed.value.requestId);
        if (request_id == 0) return error.InvalidBridgePayload;
        const host = self.inbox_host orelse return error.InvalidBridgePayload;
        const kind = std.meta.stringToEnum(inbox.PageKind, parsed.value.page) orelse return error.InvalidBridgePayload;
        if ((kind == .before) != (parsed.value.anchorId != null)) return error.InvalidBridgePayload;
        if ((kind == .changes) != (parsed.value.sinceRevision != null)) return error.InvalidBridgePayload;
        const request: inbox.ConversationRequest = .{
            .binding = try handlers.parseWireId(parsed.value.binding),
            .request_id = request_id,
            .peer = parsed.value.peerId,
            .kind = kind,
            .anchor = parsed.value.anchorId,
            .since = if (parsed.value.sinceRevision) |since| try handlers.parseWireId(since) else null,
        };
        if (!host.read_conversation_fn(host.context, responder, invocation.request.id, request)) return error.InvalidBridgePayload;
    }

    fn startKnowledge(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.KnowledgeStart, invocation.request.payload);
        defer parsed.deinit();
        const host = self.knowledge_host orelse return error.InvalidBridgePayload;
        const account = parsed.value.accountId.value;
        if (account.len == 0) return error.InvalidBridgePayload;
        return std.fmt.bufPrint(output, "{{\"outcome\":\"{t}\"}}", .{host.start_fn(host.context, account)});
    }

    const KnowledgeCommand = enum { spaces, measures, files, file, create, edit, remove, remove_material, pick, begin_upload, read_upload, stop_upload };

    fn KnowledgeHandler(comptime command: KnowledgeCommand) type {
        return struct {
            const Wire = switch (command) {
                .spaces => handlers.KnowledgeSpacesList,
                .measures => handlers.KnowledgeMeasuresRead,
                .files => handlers.KnowledgeFilesList,
                .file => handlers.KnowledgeFileRead,
                .create => handlers.KnowledgeCreate,
                .edit => handlers.KnowledgeEdit,
                .remove => handlers.KnowledgeRemove,
                .remove_material => handlers.KnowledgeMaterialRemove,
                .pick => handlers.KnowledgeMaterialsPick,
                .begin_upload => handlers.KnowledgeUploadBegin,
                .read_upload, .stop_upload => handlers.KnowledgeUpload,
            };

            fn begin(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
                var callback = try self.callbacks.enter();
                defer callback.deinit();
                try self.requireManagementAuthority(invocation.source.window_id);
                var parsed = try handlers.parsePayloadWithLimit(Wire, invocation.request.payload, 64 * 1024);
                defer parsed.deinit();
                const value = parsed.value;
                try self.delivery.validateConnection(value.generation.value, invocation.source.window_id);
                const request_id = value.requestId.value;
                const account = value.accountId.value;
                if (request_id == 0 or account.len == 0) return error.InvalidBridgePayload;
                const host = self.knowledge_host orelse return error.InvalidBridgePayload;
                const space: knowledge.service.Id = if (@hasField(Wire, "spaceId")) knowledge.service.parseId(value.spaceId.value) orelse return error.InvalidBridgePayload else undefined;
                const allocator = parsed.arena.allocator();
                const asked: KnowledgeAsk = switch (command) {
                    .spaces => .{ .service = .{ .spaces = .{ .fresh = value.fresh } } },
                    .measures => .{ .service = .measures },
                    .files => .{ .service = .{ .files = space } },
                    .file => .{ .service = .{ .file = .{ .space = space, .path = try materialPath(value.name) } } },
                    .create => .{ .service = .{ .create = .{ .name = value.name.value, .description = value.description.value } } },
                    .edit => .{ .service = .{ .edit = .{ .space = space, .draft = .{ .name = value.name.value, .description = value.description.value } } } },
                    .remove => .{ .service = .{ .remove = .{ .space = space, .confirmation = if (value.confirmation) |confirmation| confirmation.value else null } } },
                    .remove_material => .{ .service = .{ .remove_material = .{ .space = space, .path = try materialPath(value.path), .folder = value.folder } } },
                    .pick => .{ .pick = .{ .folder = value.folder, .dropped = try values([]const u8, allocator, value.dropped), .more = value.more } },
                    .begin_upload => .{ .begin_upload = .{
                        .space = space,
                        .picks = try values(u64, allocator, value.picks),
                        .links = try values([]const u8, allocator, value.links),
                    } },
                    .read_upload => .read_upload,
                    .stop_upload => .stop_upload,
                };
                if (asked == .pick and asked.pick.dropped.len != 0 and self.platform.attachment_input != .native_paths) return error.InvalidBridgePayload;
                if (!host.ask_fn(host.context, responder, invocation.request.id, request_id, account, asked)) return error.InvalidBridgePayload;
            }

            fn materialPath(name: handlers.WireText) ![]const u8 {
                if (name.value.len == 0 or name.value.len > knowledge.service.Limits.path_bytes) return error.InvalidBridgePayload;
                return name.value;
            }
            fn values(comptime T: type, allocator: std.mem.Allocator, wire: anytype) ![]const T {
                const result = try allocator.alloc(T, wire.len);
                for (wire, result) |item, *value| value.* = item.value;
                return result;
            }
        };
    }

    fn beginInboxTask(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayload(handlers.InboxTaskRead, invocation.request.payload);
        defer parsed.deinit();
        try self.delivery.validateConnection(try handlers.parseWireId(parsed.value.generation), invocation.source.window_id);
        const request_id = try handlers.parseWireId(parsed.value.requestId);
        if (request_id == 0) return error.InvalidBridgePayload;
        const host = self.inbox_host orelse return error.InvalidBridgePayload;
        const request: inbox.TaskRequest = .{
            .binding = try handlers.parseWireId(parsed.value.binding),
            .request_id = request_id,
            .task = parsed.value.taskId,
        };
        if (!host.read_task_fn(host.context, responder, invocation.request.id, request)) return error.InvalidBridgePayload;
    }

    fn beginInboxSend(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        // The text is bounded by the Bridge message itself, not by a cap of
        // its own.
        var parsed = try handlers.parsePayloadWithLimit(handlers.InboxSend, invocation.request.payload, native_sdk.bridge.max_message_bytes);
        defer parsed.deinit();
        try self.delivery.validateConnection(try handlers.parseWireId(parsed.value.generation), invocation.source.window_id);
        const request_id = try handlers.parseWireId(parsed.value.requestId);
        if (request_id == 0) return error.InvalidBridgePayload;
        const host = self.inbox_host orelse return error.InvalidBridgePayload;
        const request: inbox.SendRequest = .{
            .binding = try handlers.parseWireId(parsed.value.binding),
            .request_id = request_id,
            .peer = parsed.value.peerId,
            .text = parsed.value.text,
            .request_key = parsed.value.requestKey,
        };
        if (!host.send_fn(host.context, responder, invocation.request.id, request)) return error.InvalidBridgePayload;
    }

    fn beginInboxPeople(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayload(handlers.InboxPeopleRead, invocation.request.payload);
        defer parsed.deinit();
        try self.delivery.validateConnection(try handlers.parseWireId(parsed.value.generation), invocation.source.window_id);
        const request_id = try handlers.parseWireId(parsed.value.requestId);
        if (request_id == 0) return error.InvalidBridgePayload;
        const host = self.inbox_host orelse return error.InvalidBridgePayload;
        const request: inbox.PeopleRequest = .{ .binding = try handlers.parseWireId(parsed.value.binding), .request_id = request_id };
        if (!host.list_people_fn(host.context, responder, invocation.request.id, request)) return error.InvalidBridgePayload;
    }

    fn beginInboxFileOpen(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayload(handlers.InboxFileOpen, invocation.request.payload);
        defer parsed.deinit();
        try self.delivery.validateConnection(try handlers.parseWireId(parsed.value.generation), invocation.source.window_id);
        const request_id = try handlers.parseWireId(parsed.value.requestId);
        if (request_id == 0) return error.InvalidBridgePayload;
        const host = self.inbox_host orelse return error.InvalidBridgePayload;
        const request: inbox.FileOpenRequest = .{
            .binding = try handlers.parseWireId(parsed.value.binding),
            .request_id = request_id,
            .file = parsed.value.fileId,
        };
        if (!host.open_file_fn(host.context, responder, invocation.request.id, request)) return error.InvalidBridgePayload;
    }

    fn openExternalLink(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.ExternalLinkOpen,
            invocation.request.payload,
            32 * 1024,
        );
        defer parsed.deinit();
        if (!validExternalLink(parsed.value.url))
            return encodeExternalLinkOutcome(output, "rejected");
        self.platform.open_external_url_fn(
            self.platform.context,
            parsed.value.url,
        ) catch |err| {
            // The command answers `unavailable`; the record says why, never
            // the address.
            if (self.log_sink) |sink| sink.record(.@"error", .@"bridge.command_failed", .{
                .origin = switch (err) {
                    error.WrongThread, error.RuntimeUnavailable => log.Origin.internal,
                    else => .environment,
                },
                .command = @field(commands.Name, commands.open_external_link),
                .@"error" = err,
            });
            return encodeExternalLinkOutcome(output, "unavailable");
        };
        return encodeExternalLinkOutcome(output, "opened");
    }

    /// The pages belong to the interface that opened them: a connection that
    /// ends or is replaced leaves none on the window.
    fn closeWebPages(self: *Dispatcher) void {
        if (self.web_page_host) |host| host.reset_fn(host.context);
    }

    /// Tells the connected Renderer what became of one of its pages.
    pub fn emitWebPage(self: *Dispatcher, page: u64, event: web_page.Event) void {
        const window_id = self.delivery.connectedWindow() orelse return;
        const generation = self.delivery.connectedGeneration() orelse return;
        var buffer: [native_sdk.platform.max_window_event_detail_bytes]u8 = undefined;
        const detail = web_page.encodeEvent(&buffer, generation, page, event) catch return;
        // A window that cannot take the event has no interface to tell.
        self.platform.emit_fn(self.platform.context, window_id, web_page.event_name, detail) catch {};
    }

    /// The page a request names, on the connection it was sent on.
    fn webPage(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, request: anytype) !u64 {
        try self.delivery.validateConnection(try handlers.parseWireId(request.generation), invocation.source.window_id);
        const page = try handlers.parseWireId(request.pageId);
        if (page == 0) return error.InvalidBridgePayload;
        return page;
    }

    /// The record of a failure says why, never the address.
    fn encodeWebPageOutcome(self: *Dispatcher, comptime name: []const u8, output: []u8, result: anyerror!web_page.Outcome) ![]const u8 {
        const outcome: web_page.Outcome = result catch |err| failed: {
            if (self.log_sink) |sink| sink.record(.@"error", .@"bridge.command_failed", .{
                .origin = switch (err) {
                    error.RuntimeUnavailable, error.WindowNotFound => log.Origin.internal,
                    else => .environment,
                },
                .command = @field(commands.Name, name),
                .@"error" = err,
            });
            break :failed .unavailable;
        };
        return std.fmt.bufPrint(output, "{{\"outcome\":\"{s}\"}}", .{@tagName(outcome)});
    }

    fn openWebPage(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(handlers.WebPageOpen, invocation.request.payload, 32 * 1024);
        defer parsed.deinit();
        const page = try self.webPage(invocation, parsed.value);
        const bounds = try web_page.parseBounds(parsed.value.bounds);
        const host = self.web_page_host orelse return error.InvalidBridgePayload;
        if (!validWebAddress(parsed.value.url)) return self.encodeWebPageOutcome(commands.web_page_open, output, .rejected);
        self.cancelFilePage(page);
        return self.encodeWebPageOutcome(commands.web_page_open, output, host.open_fn(host.context, page, parsed.value.url, bounds));
    }

    /// Shows a Workspace file in a page. The Renderer names the file; who may
    /// read it is Product's to say, and where it is served from is
    /// Application's. It is a file operation, answered and cancelled as one.
    fn openFilePage(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.WebPageOpenFile, invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        const page = request.pageId.value;
        if (page == 0) return error.InvalidBridgePayload;
        const bounds = try web_page.parseBounds(request.bounds);
        const control = try self.requireProductControl();
        const completion = try self.reserveFileAction(invocation, responder, request.generation.value, request.operationId.value) orelse return;
        self.cancelFilePage(page);
        self.fileActionSlot(completion).?.page = page;
        self.adoptFileAction(completion, control.beginFilePage(completion, request.target.value, .{ .id = page, .bounds = bounds }));
    }

    /// The page closes, or is to show something else: a file still on its
    /// way to it is not shown.
    fn cancelFilePage(self: *Dispatcher, page: u64) void {
        for (self.file_actions_in_flight) |entry| if (entry) |slot| {
            if (slot.page == page) self.cancelFileOperation(slot.completion_id);
        };
    }

    fn placeWebPage(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.WebPagePlace, invocation.request.payload);
        defer parsed.deinit();
        const page = try self.webPage(invocation, parsed.value);
        const bounds = if (parsed.value.bounds) |wire| try web_page.parseBounds(wire) else null;
        const host = self.web_page_host orelse return error.InvalidBridgePayload;
        return self.encodeWebPageOutcome(commands.web_page_place, output, host.place_fn(host.context, page, bounds));
    }

    fn actOnWebPage(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.WebPageAct, invocation.request.payload);
        defer parsed.deinit();
        const page = try self.webPage(invocation, parsed.value);
        const action = std.meta.stringToEnum(web_page.Action, parsed.value.action) orelse return error.InvalidBridgePayload;
        const host = self.web_page_host orelse return error.InvalidBridgePayload;
        return self.encodeWebPageOutcome(commands.web_page_act, output, host.act_fn(host.context, page, action));
    }

    fn closeWebPage(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.WebPageClose, invocation.request.payload);
        defer parsed.deinit();
        const page = try self.webPage(invocation, parsed.value);
        const host = self.web_page_host orelse return error.InvalidBridgePayload;
        self.cancelFilePage(page);
        host.close_fn(host.context, page);
        return self.encodeWebPageOutcome(commands.web_page_close, output, .accepted);
    }

    /// Installs the Renderer's localized notification strings. Admitted on
    /// the bootstrap window like the other presentation bindings: the Host
    /// must be able to label a banner before the Product event stream opens.
    fn reportDisplayLanguage(self: *Dispatcher, locale: notification_text.Locale) void {
        if (self.platform.display_language_fn) |report| report(self.platform.context, locale);
    }

    fn registerNotificationText(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireBootstrapWindow(invocation.source.window_id);
        // The Application reads the table while raising a notification, which
        // only ever happens on the main thread.
        if (!self.platform.on_main_thread_fn(self.platform.context))
            return error.InvalidBridgeThread;
        var parsed = try handlers.parsePayloadWithLimit(
            notification_text.Registration,
            invocation.request.payload,
            notification_text.Slot.count * (notification_text.max_slot_bytes + 64),
        );
        defer parsed.deinit();
        // A registration missing a slot never decodes, so a partial table
        // cannot reach the Application and leave one banner wordless.
        const table = notification_text.decode(parsed.value) orelse
            return error.InvalidBridgePayload;
        self.platform.register_notification_text_fn(self.platform.context, &table);
        if (table.locale) |locale| {
            if (locale != self.renderer_locale) {
                self.renderer_locale = locale;
                if (self.delivery.connectedWindow() == invocation.source.window_id) self.reportDisplayLanguage(locale);
            }
        }
        return std.fmt.bufPrint(output, "{{\"registered\":{d}}}", .{notification_text.Slot.count});
    }

    fn encodeExternalLinkOutcome(output: []u8, outcome: []const u8) ![]const u8 {
        return std.fmt.bufPrint(output, "{{\"outcome\":\"{s}\"}}", .{outcome});
    }

    fn encodeWindowChromeHandled(output: []u8, generation: u64) ![]const u8 {
        return std.fmt.bufPrint(output, "{{\"generation\":\"{d}\",\"handled\":true}}", .{generation});
    }

    fn encodeWindowChromeEnvironment(
        output: []u8,
        generation: u64,
        value: WindowChromePlatformEnvironment,
    ) ![]const u8 {
        return std.fmt.bufPrint(
            output,
            "{{\"generation\":\"{d}\",\"insets\":{{\"top\":{d},\"left\":{d},\"bottom\":{d},\"right\":{d}}},\"buttons\":{{\"x\":{d},\"y\":{d},\"width\":{d},\"height\":{d}}},\"rendererControls\":{},\"maximized\":{}}}",
            .{
                generation,
                value.top,
                value.left,
                value.bottom,
                value.right,
                value.buttons_x,
                value.buttons_y,
                value.buttons_width,
                value.buttons_height,
                value.renderer_controls,
                value.maximized,
            },
        );
    }

    fn beginSnapshot(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (invocation.request.payload.len > 16 * 1024) return error.InvalidPayload;
        var envelope = try std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, invocation.request.payload, .{});
        defer envelope.deinit();
        if (envelope.value == .object and envelope.value.object.contains("preparingSnapshotId")) {
            var continuation = try handlers.parsePayload(handlers.ProductSnapshotContinue, invocation.request.payload);
            defer continuation.deinit();
            const control = try self.requireProductControl();
            const descriptor = try self.delivery.prepareSnapshot(invocation.source.window_id, control.projectionSecurityEpoch(), continuation.value.preparingSnapshotId.value, .{ .context = control, .prepare_fn = continueSnapshot });
            return encodeSnapshotDescriptor(output, descriptor);
        }
        var parsed = try handlers.parsePayloadWithLimit(handlers.ProductViewRequest, invocation.request.payload, 16 * 1024);
        defer parsed.deinit();
        var receipt_queries: [64]product_control.ViewReceiptQuery = undefined;
        var view = ViewWriteContext{ .control = try self.requireProductControl(), .request = try parsed.value.product(&receipt_queries) };
        if (view.request.task_id != self.last_media_scope_task) {
            self.last_media_scope_task = view.request.task_id;
            if (view.request.task_id) |task_id| view.control.attendMediaWorkspace(task_id);
        }
        const descriptor = self.delivery.publishSnapshot(
            invocation.source.window_id,
            view.control.projectionSecurityEpoch(),
            .{ .context = &view, .write_fn = writeSnapshot, .cancellation = .{ .context = view.control, .cancel_fn = cancelSnapshotRead } },
        ) catch |err| {
            std.debug.assert(product_control.decideTransportFailure(.{
                .stage = .snapshot_transport,
            }) == .retry);
            return err;
        };
        return encodeSnapshotDescriptor(output, descriptor);
    }

    fn cancelSnapshotRead(context: *anyopaque, read_id: u64) void {
        const control: *product_control.Runtime = @ptrCast(@alignCast(context));
        control.cancelSnapshotRead(read_id);
    }

    fn encodeSnapshotDescriptor(output: []u8, descriptor: product_delivery.SnapshotDescriptor) ![]const u8 {
        var writer = std.Io.Writer.fixed(output);
        if (descriptor.bytes == 0) {
            try std.json.Stringify.value(@import("snapshot_contract.zig").SnapshotPreparing{ .snapshotId = .{ .value = descriptor.id } }, .{}, &writer);
        } else {
            try std.json.Stringify.value(@import("snapshot_contract.zig").SnapshotDescriptor{
                .snapshotId = .{ .value = descriptor.id },
                .bytes = .{ .value = descriptor.bytes },
                .chunkBytes = .{ .value = product_delivery.snapshot_chunk_bytes },
            }, .{}, &writer);
        }
        return writer.buffered();
    }

    fn fetchSnapshotChunk(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        comptime {
            if (product_delivery.snapshot_chunk_bytes > product_control.projection_step_bytes) @compileError("Snapshot transport chunk exceeds the Product encoding step budget");
        }
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.ProductSnapshotChunk,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const snapshot_id = parsed.value.snapshotId.value;
        const offset = std.math.cast(usize, parsed.value.offset.value) orelse return error.InvalidBridgePayload;
        const chunk = self.delivery.snapshotChunk(
            invocation.source.window_id,
            (try self.requireProductControl()).projectionSecurityEpoch(),
            snapshot_id,
            offset,
            .{ .context = try self.requireProductControl(), .write_fn = materializeSnapshot },
        ) catch |err| switch (err) {
            error.InvalidOffset => return error.InvalidBridgePayload,
            else => return err,
        };
        var writer = std.Io.Writer.fixed(output);
        writer.print(
            "{{\"snapshotId\":\"{d}\",\"offset\":{d},\"bytes\":{d},\"data\":\"",
            .{ snapshot_id, offset, chunk.len },
        ) catch return error.NoSpaceLeft;
        std.base64.standard.Encoder.encodeWriter(&writer, chunk) catch return error.NoSpaceLeft;
        writer.writeAll("\"}") catch return error.NoSpaceLeft;
        return writer.buffered();
    }

    fn requireFileActionConnection(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, generation: u64, operation: u64) !void {
        try self.requireWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        if (generation == 0 or operation == 0) return error.InvalidBridgeId;
        try self.delivery.validateConnection(generation, invocation.source.window_id);
    }

    fn beginFileAction(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.FileActionRequest, invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        const target = request.target.value;
        const action = request.action.value;
        if (!action.accepts(target)) return error.InvalidBridgePayload;
        const control = try self.requireProductControl();
        const completion = try self.reserveFileAction(invocation, responder, request.generation.value, request.operationId.value) orelse return;
        self.adoptFileAction(completion, control.beginFileAction(completion, target, action));
    }

    /// Registering a change as an output is not an action on an identity that
    /// exists yet, so it has its own request; it shares everything after that.
    fn beginOutputRegistration(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.OutputRegisterRequest, invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        const change_id = request.changeId.value;
        if (request.taskId.value == 0 or request.runId.value == 0 or change_id.len == 0 or change_id.len > 128) return error.InvalidBridgeId;
        const control = try self.requireProductControl();
        const completion = try self.reserveFileAction(invocation, responder, request.generation.value, request.operationId.value) orelse return;
        self.adoptFileAction(completion, control.beginOutputRegistration(completion, request.taskId.value, request.runId.value, change_id));
    }

    /// Admits one operation id on this connection and gives it a slot. Null has
    /// already answered `busy`.
    fn reserveFileAction(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder, generation: u64, operation: u64) !?u64 {
        try self.requireFileActionConnection(invocation, generation, operation);
        if (operation <= self.file_action_high_water) return error.InvalidBridgeId;
        self.file_action_high_water = operation;
        const vacant = for (&self.file_actions_in_flight) |*slot| {
            if (slot.* == null) break slot;
        } else {
            respondFileAction(responder, invocation.request.id, generation, operation, .busy);
            return null;
        };
        if (self.next_file_action_completion_id == std.math.maxInt(u64)) return error.Capacity;
        const completion = self.next_file_action_completion_id;
        self.next_file_action_completion_id += 1;
        vacant.* = .{ .completion_id = completion, .generation = generation, .operation_id = operation, .window_id = invocation.source.window_id, .responder = responder, .request_len = invocation.request.id.len, .request_id = undefined };
        @memcpy(vacant.*.?.request_id[0..invocation.request.id.len], invocation.request.id);
        return completion;
    }

    fn adoptFileAction(self: *Dispatcher, id: u64, admission: product_control.Runtime.FileActionAdmission) void {
        const control = self.control orelse return;
        switch (admission) {
            .choosing => {
                const slot = self.fileActionSlot(id) orelse {
                    _ = control.cancelFileAction(id);
                    return;
                };
                self.file_save_completion = .{ .context = self, .borrow_source_fn = borrowFileSave, .complete_fn = fileSaveCompleted };
                slot.dialog_handle = control.requestFileSave(id, slot.window_id, &self.file_save_completion) catch |err| {
                    fileSaveCompleted(self, id, .{ .failed = err });
                    return;
                };
            },
            .queued => {
                if (!fileActionActive(self, id)) self.cancelFileOperation(id);
                self.updateFileActionTimer();
            },
            .immediate => |state| self.completeFileAction(.{ .completion_id = id, .state = state }),
        }
    }
    fn fileActionSlot(self: *Dispatcher, id: u64) ?*FileActionInFlight {
        for (&self.file_actions_in_flight) |*entry| if (entry.*) |*slot| {
            if (slot.completion_id == id) return slot;
        };
        return null;
    }
    fn borrowFileSave(context: *anyopaque, id: u64) !@import("metawork_product_control").FileSaveInput {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        if (!fileActionActive(self, id)) return error.UnknownFile;
        return (try self.requireProductControl()).borrowFileSaveSource(id);
    }
    fn fileSaveCompleted(context: *anyopaque, id: u64, result: product_control.FileSavePort.Result) void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        const slot = self.fileActionSlot(id) orelse {
            if (result == .selected) {
                var effect = result.selected;
                effect.deinit();
            }
            return;
        };
        slot.dialog_handle = 0;
        if (self.control) |control| self.adoptFileAction(id, control.completeFileSave(id, result)) else {
            if (result == .selected) {
                var effect = result.selected;
                effect.deinit();
            }
            self.completeFileAction(.{ .completion_id = id, .state = .cancelled });
        }
    }
    fn cancelFileOperation(self: *Dispatcher, id: u64) void {
        const slot = self.fileActionSlot(id) orelse return;
        const control = self.control orelse {
            self.completeFileAction(.{ .completion_id = id, .state = .cancelled });
            return;
        };
        const outcome = control.cancelFileAction(id);
        if (outcome == .committed) return;
        slot.cancelled = true;
        if (outcome == .pending_cancelled or outcome == .not_found) {
            const handle = slot.dialog_handle;
            slot.dialog_handle = 0;
            control.cancelFileSaveDialog(handle);
            self.completeFileAction(.{ .completion_id = id, .state = .cancelled });
        }
    }

    pub fn fileActionSink(self: *Dispatcher) product_control.FileActionSink {
        return .{ .context = self, .request_active_fn = fileActionActive, .complete_fn = completeFileActionFromSink };
    }

    fn fileActionActive(context: *anyopaque, completion_id: u64) bool {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        for (self.file_actions_in_flight) |entry| if (entry) |slot| {
            if (slot.completion_id != completion_id) continue;
            if (slot.cancelled) return false;
            self.delivery.validateConnection(slot.generation, slot.window_id) catch return false;
            return true;
        };
        return false;
    }

    fn completeFileActionFromSink(context: *anyopaque, result: product_control.FileActionResult) void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.completeFileAction(result);
    }

    fn completeFileAction(self: *Dispatcher, result: product_control.FileActionResult) void {
        for (&self.file_actions_in_flight) |*entry| if (entry.*) |slot| {
            if (slot.completion_id != result.completion_id) continue;
            const active = fileActionActive(self, result.completion_id);
            entry.* = null;
            respondFileAction(slot.responder, slot.request_id[0..slot.request_len], slot.generation, slot.operation_id, if (active or result.committed or result.state == .cleanup_failed) result.state else .cancelled);
            self.updateFileActionTimer();
            return;
        };
    }

    fn respondFileAction(responder: native_sdk.bridge.AsyncResponder, request_id: []const u8, generation: u64, operation: u64, state: product_control.FileActionState) void {
        var buffer: [256]u8 = undefined;
        const result = std.fmt.bufPrint(&buffer, "{{\"generation\":\"{d}\",\"operationId\":\"{d}\",\"state\":\"{s}\"}}", .{ generation, operation, @tagName(state) }) catch unreachable;
        responder.success(request_id, result) catch {};
    }

    fn cancelFileAction(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.FileActionCancel, invocation.request.payload);
        defer parsed.deinit();
        const generation = parsed.value.generation.value;
        const operation = parsed.value.operationId.value;
        try self.requireFileActionConnection(invocation, generation, operation);
        var cancelled = false;
        for (self.file_actions_in_flight) |entry| if (entry) |slot| {
            if (slot.generation != generation or slot.operation_id != operation or slot.window_id != invocation.source.window_id) continue;
            if (self.control) |control| {
                if (control.fileSaveCommitted(slot.completion_id)) break;
            }
            self.cancelFileOperation(slot.completion_id);
            cancelled = true;
            break;
        };
        return std.fmt.bufPrint(output, "{{\"generation\":\"{d}\",\"operationId\":\"{d}\",\"cancelled\":{}}}", .{ generation, operation, cancelled });
    }

    /// What a Task's Runs changed, a page at a time: names and sizes, never
    /// what is in the files.
    fn listFileChanges(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.FileChangesRequest, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        if (task_id == 0) return error.InvalidBridgeId;
        const after: product_control.FileChangeCursor = if (parsed.value.after) |after| .{
            .run_id = try handlers.parseWireId(after.runId),
            .order = try handlers.parseWireId(after.order),
        } else .{};
        if (parsed.value.after != null and (after.run_id == 0 or after.order == 0)) return error.InvalidBridgeId;
        const page_buffer = try self.allocator.alloc(u8, file_changes_page_bytes);
        defer self.allocator.free(page_buffer);
        const page = try (try self.requireProductControl()).writeFileChangesPage(page_buffer, task_id, after);
        var writer = std.Io.Writer.fixed(output);
        try writer.print("{{\"runs\":{s},\"next\":", .{page.json});
        if (page.next) |next|
            try writer.print("{{\"runId\":\"{d}\",\"order\":\"{d}\"}}}}", .{ next.run_id, next.order })
        else
            try writer.writeAll("null}");
        return writer.buffered();
    }

    fn updateFileActionTimer(self: *Dispatcher) void {
        const active = if (self.control) |control| control.hasFileActions() else false;
        if (active and !self.file_action_timer_armed) {
            self.platform.start_timer_fn(self.platform.context, file_action_timer_id, 250 * std.time.ns_per_ms, true) catch {
                self.cancelFileActionConnection();
                return;
            };
            self.file_action_timer_armed = true;
        } else if (!active and self.file_action_timer_armed) {
            self.platform.cancel_timer_fn(self.platform.context, file_action_timer_id) catch {};
            self.file_action_timer_armed = false;
        }
    }

    fn cancelFileActionConnection(self: *Dispatcher) void {
        for (self.file_actions_in_flight) |entry| if (entry) |slot| {
            self.cancelFileOperation(slot.completion_id);
        };
    }

    pub fn settleFileActionsForShutdown(self: *Dispatcher) void {
        if (self.file_action_timer_armed) self.platform.cancel_timer_fn(self.platform.context, file_action_timer_id) catch {};
        self.file_action_timer_armed = false;
        for (&self.file_actions_in_flight) |*entry| if (entry.*) |slot| {
            if (self.control) |control| if (slot.dialog_handle != 0) control.cancelFileSaveDialog(slot.dialog_handle);
            entry.* = null;
            respondFileAction(slot.responder, slot.request_id[0..slot.request_len], slot.generation, slot.operation_id, .cancelled);
        };
    }

    fn requirePreviewKey(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, generation_text: []const u8, preview_text: []const u8) !struct { generation: u64, preview_id: u64 } {
        try self.requireWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        const generation = try handlers.parseWireId(generation_text);
        const preview_id = try handlers.parseWireId(preview_text);
        if (preview_id == 0) return error.InvalidBridgeId;
        try self.delivery.validateConnection(generation, invocation.source.window_id);
        return .{ .generation = generation, .preview_id = preview_id };
    }

    /// One page is formatted synchronously and bounded by its source budget;
    /// the encoded page leaves room for the identity fields and the envelope.
    fn respondRunProcess(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.RunProcessRequest, invocation.request.payload);
        defer parsed.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        const generation = try handlers.parseWireId(parsed.value.generation);
        const request_id = try handlers.parseWireId(parsed.value.requestId);
        // The identity only pairs a response with its request: a read is
        // idempotent, and callers sharing a connection keep their own count.
        if (request_id == 0) return error.InvalidBridgePayload;
        try self.delivery.validateConnection(generation, invocation.source.window_id);
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const run_id = try handlers.parseWireId(parsed.value.runId);
        const after_order = try handlers.parseWireId(parsed.value.afterOrder);
        const through_order: ?u64 = if (parsed.value.throughOrder) |raw| try handlers.parseWireId(raw) else null;
        if (task_id == 0 or run_id == 0) return error.InvalidBridgePayload;
        if (through_order) |end| if (end <= after_order) return error.InvalidBridgePayload;
        const control = try self.requireProductControl();
        const page_buffer = try self.allocator.alloc(u8, run_process_page_bytes);
        defer self.allocator.free(page_buffer);
        const page = try control.writeProcessPage(page_buffer, task_id, run_id, after_order, through_order);
        const result = try self.allocator.alloc(u8, native_sdk.bridge.max_result_bytes);
        defer self.allocator.free(result);
        var writer = std.Io.Writer.fixed(result);
        try writer.print("{{\"generation\":\"{d}\",\"requestId\":\"{d}\",\"state\":\"{s}\",\"securityEpoch\":\"{d}\",\"revision\":\"{d}\",\"total\":\"{d}\",\"entries\":", .{
            generation,
            request_id,
            @tagName(page.state),
            control.projectionSecurityEpoch(),
            page.revision,
            page.total,
        });
        try writer.writeAll(if (page.state == .ready) page.json else "[]");
        if (page.next_after_order) |order|
            try writer.print(",\"nextAfterOrder\":\"{d}\"}}", .{order})
        else
            try writer.writeAll(",\"nextAfterOrder\":null}");
        try responder.success(invocation.request.id, writer.buffered());
    }

    fn respondSharedMessages(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.SharedMessagesRequest, invocation.request.payload);
        defer parsed.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        const generation = try handlers.parseWireId(parsed.value.generation);
        const request_id = try handlers.parseWireId(parsed.value.requestId);
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        if (request_id == 0 or task_id == 0) return error.InvalidBridgePayload;
        try self.delivery.validateConnection(generation, invocation.source.window_id);
        const control = try self.requireProductControl();
        const page_buffer = try self.allocator.alloc(u8, run_process_page_bytes);
        defer self.allocator.free(page_buffer);
        const page = try control.writeSharedPage(page_buffer, task_id, parsed.value.version, parsed.value.from);
        const result = try self.allocator.alloc(u8, native_sdk.bridge.max_result_bytes);
        defer self.allocator.free(result);
        var writer = std.Io.Writer.fixed(result);
        try writer.print("{{\"generation\":\"{d}\",\"requestId\":\"{d}\",\"state\":\"{s}\",\"securityEpoch\":\"{d}\",\"first\":{d},\"messages\":{s},\"next\":", .{
            generation, request_id, @tagName(page.state), control.projectionSecurityEpoch(), page.first, page.json,
        });
        if (page.next) |next| try writer.print("{d}}}", .{next}) else try writer.writeAll("null}");
        try responder.success(invocation.request.id, writer.buffered());
    }

    fn previewFile(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.beginPreview(invocation, responder) catch |err| {
            // An error here is the Bridge's own; Product records what it refuses.
            self.recordCommandFailure(@field(commands.Name, commands.preview_file), err);
            _ = respondFilePreview(null, responder, invocation.request.id, .failed, "", false, false, null);
        };
    }
    fn beginPreview(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.FilePreviewRequest, invocation.request.payload);
        defer parsed.deinit();
        const key = try self.requirePreviewKey(invocation, parsed.value.generation, parsed.value.previewId);
        // A preview released or replaced before its open arrived.
        if (key.preview_id <= self.preview_high_water) return error.StalePreviewRequest;
        self.preview_high_water = key.preview_id;
        const control = try self.requireProductControl();
        const id = self.reserveFilePreview(responder, invocation.request.id) orelse {
            _ = respondFilePreview(null, responder, invocation.request.id, .busy, "", false, false, null);
            return;
        };
        for (&self.preview_in_flight) |*slot| if (slot.active and slot.completion_id == id) {
            slot.generation = key.generation;
            slot.preview_id = key.preview_id;
            slot.window_id = invocation.source.window_id;
            break;
        };
        switch (control.beginFilePreview(id, parsed.value.target.value)) {
            .queued => self.updatePreviewTimer(),
            .immediate => |state| self.completeFilePreview(.{ .completion_id = id, .state = state, .content = "", .truncated = false, .redacted = false }),
        }
    }
    fn describeFile(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.beginDescription(invocation, responder) catch |err| {
            // An error here is the Bridge's own; Product records what it refuses.
            self.recordCommandFailure(@field(commands.Name, commands.describe_file), err);
            respondFileDescription(responder, invocation.request.id, .failed, null);
        };
    }
    fn beginDescription(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.FilePreviewRequest, invocation.request.payload);
        defer parsed.deinit();
        const key = try self.requirePreviewKey(invocation, parsed.value.generation, parsed.value.previewId);
        // A preview released or replaced before its open arrived.
        if (key.preview_id <= self.preview_high_water) return error.StalePreviewRequest;
        self.preview_high_water = key.preview_id;
        const control = try self.requireProductControl();
        const id = self.reserveFilePreview(responder, invocation.request.id) orelse {
            respondFileDescription(responder, invocation.request.id, .busy, null);
            return;
        };
        for (&self.preview_in_flight) |*slot| if (slot.active and slot.completion_id == id) {
            slot.generation = key.generation;
            slot.preview_id = key.preview_id;
            slot.window_id = invocation.source.window_id;
            slot.answer = .description;
            break;
        };
        switch (control.beginFileDescription(id, parsed.value.target.value)) {
            .queued => self.updatePreviewTimer(),
            .immediate => |state| self.completeFilePreview(.{ .completion_id = id, .state = state, .content = "", .truncated = false, .redacted = false }),
        }
    }
    fn listDirectory(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.beginListDirectory(invocation, responder) catch |err| {
            // An error here is the Bridge's own; Product records what it refuses.
            self.recordCommandFailure(@field(commands.Name, commands.list_directory), err);
            respondDirectory(responder, invocation.request.id, .failed, &.{}, false, false);
        };
    }
    fn beginListDirectory(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.ListDirectoryRequest, invocation.request.payload);
        defer parsed.deinit();
        const key = try self.requirePreviewKey(invocation, parsed.value.generation, parsed.value.previewId);
        if (key.preview_id <= self.preview_high_water) return error.StalePreviewRequest;
        if (parsed.value.path.len > product_control.max_file_target_path_bytes) return error.InvalidBridgePayload;
        self.preview_high_water = key.preview_id;
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        if (task_id == 0) return error.InvalidBridgePayload;
        const workspace_id = try handlers.parseWireId(parsed.value.workspaceId);
        const workspace_epoch = try handlers.parseWireId(parsed.value.workspaceEpoch);
        const control = try self.requireProductControl();
        const id = self.reserveFilePreview(responder, invocation.request.id) orelse {
            respondDirectory(responder, invocation.request.id, .busy, &.{}, false, false);
            return;
        };
        for (&self.preview_in_flight) |*slot| if (slot.active and slot.completion_id == id) {
            slot.generation = key.generation;
            slot.preview_id = key.preview_id;
            slot.window_id = invocation.source.window_id;
            slot.answer = .directory;
            break;
        };
        switch (control.beginDirectory(id, .{ .task_id = task_id, .workspace_id = workspace_id, .workspace_epoch = workspace_epoch, .path = parsed.value.path })) {
            .queued => self.updatePreviewTimer(),
            .immediate => |state| self.completeFilePreview(.{ .completion_id = id, .state = state, .content = "", .truncated = false, .redacted = false }),
        }
    }
    fn reserveFilePreview(self: *Dispatcher, responder: native_sdk.bridge.AsyncResponder, request_id: []const u8) ?u64 {
        if (self.next_preview_completion_id == std.math.maxInt(u64)) return null;
        for (&self.preview_in_flight) |*slot| {
            if (slot.active) continue;
            const id = self.next_preview_completion_id;
            self.next_preview_completion_id += 1;
            slot.* = .{ .active = true, .completion_id = id, .responder = responder, .request_id_len = request_id.len };
            @memcpy(slot.request_id_storage[0..request_id.len], request_id);
            return id;
        }
        return null;
    }
    pub fn filePreviewSink(self: *Dispatcher) product_control.FilePreviewSink {
        return .{ .context = self, .complete_fn = completeFilePreviewFromSink };
    }
    fn completeFilePreviewFromSink(context: *anyopaque, result: product_control.FilePreviewResult) void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.completeFilePreview(result);
    }
    fn completeFilePreview(self: *Dispatcher, result: product_control.FilePreviewResult) void {
        for (&self.preview_in_flight) |*slot| {
            if (!slot.active or slot.completion_id != result.completion_id) continue;
            const pending = slot.*;
            slot.* = .{};
            var state = result.state;
            const connected = if (self.delivery.validateConnection(pending.generation, pending.window_id)) |_| true else |_| false;
            if (pending.cancelled or !connected) state = .failed;
            var descriptor: ?PreviewMedia = null;
            if (result.media) |media| {
                if (state == .ready) {
                    if (self.control) |control| self.dropEndedPreviews(control);
                    const vacant = for (&self.preview_grants) |*entry| {
                        if (entry.* == null) break entry;
                    } else null;
                    var random: [24]u8 = undefined;
                    if (vacant != null and self.platform.random_fn(self.platform.context, &random)) {
                        vacant.?.* = .{ .token = std.fmt.bytesToHex(random, .lower), .media = media, .generation = pending.generation, .window_id = pending.window_id, .preview_id = pending.preview_id };
                        descriptor = .{ .token = &vacant.?.*.?.token, .media = media };
                    } else state = .failed;
                }
                if (descriptor == null) if (self.control) |control| {
                    _ = control.releaseFilePreview(media.id);
                };
            }
            // What the interface was never told of is not kept for it.
            if (!self.answerPreview(&pending, state, result, descriptor)) if (descriptor) |handed| {
                for (&self.preview_grants) |*entry| if (entry.*) |grant| {
                    if (grant.media.id == handed.media.id) entry.* = null;
                };
                if (self.control) |control| _ = control.releaseFilePreview(handed.media.id);
            };
            if (pending.release_waiter) |waiter| respondPreviewRelease(waiter.responder, waiter.request_id[0..waiter.request_len], pending.generation, pending.preview_id);
            self.updatePreviewTimer();
            return;
        }
        if (result.media) |media| if (self.control) |control| {
            _ = control.releaseFilePreview(media.id);
        };
    }
    /// Forgets the grants whose preview Product ended.
    fn dropEndedPreviews(self: *Dispatcher, control: *product_control.Runtime) void {
        for (&self.preview_grants) |*entry| if (entry.*) |grant| {
            if (!control.hasFilePreviewMedia(grant.media.id)) entry.* = null;
        };
    }

    /// Application answers requests for what a preview hands over at
    /// addresses that start with `base`, which outlives this Dispatcher.
    pub fn setPreviewAddresses(self: *Dispatcher, base: []const u8) void {
        self.preview_address_base = base;
    }

    /// What the address ending in `token` stands for now, for a load the main
    /// WebView of `window_id` makes. Null where it stands for nothing, or no
    /// longer may be shown.
    pub fn previewCopy(self: *Dispatcher, window_id: native_sdk.platform.WindowId, token: []const u8, path_buffer: []u8) ?product_control.FilePreviewCopy {
        const control = self.control orelse return null;
        for (&self.preview_grants) |*entry| if (entry.*) |grant| {
            if (!std.mem.eql(u8, &grant.token, token)) continue;
            self.delivery.validateConnection(grant.generation, window_id) catch return null;
            if (grant.window_id != window_id) return null;
            return control.filePreviewCopy(grant.media.id, path_buffer) catch {
                _ = control.releaseFilePreview(grant.media.id);
                entry.* = null;
                return null;
            };
        };
        return null;
    }

    /// One request, one answer, in the shape it asked for. Whether a preview's
    /// answer went out.
    fn answerPreview(self: *const Dispatcher, pending: *const PreviewInFlight, state: product_control.FilePreviewState, result: product_control.FilePreviewResult, media: ?PreviewMedia) bool {
        const request_id = pending.request_id_storage[0..pending.request_id_len];
        switch (pending.answer) {
            .preview => return respondFilePreview(self.preview_address_base, pending.responder, request_id, state, result.content, result.truncated, result.redacted, media),
            .directory => respondDirectory(pending.responder, request_id, state, result.entries, result.truncated, result.redacted),
            .description => respondFileDescription(pending.responder, request_id, state, result.description),
            .thumbnail => respondThumbnail(pending.responder, request_id, state, result.thumbnail),
        }
        return true;
    }
    fn respondPreviewRelease(responder: native_sdk.bridge.AsyncResponder, id: []const u8, generation: u64, preview_id: u64) void {
        var buffer: [180]u8 = undefined;
        const response = std.fmt.bufPrint(&buffer, "{{\"generation\":\"{d}\",\"previewId\":\"{d}\",\"released\":true}}", .{ generation, preview_id }) catch unreachable;
        responder.success(id, response) catch {};
    }
    fn releasePreviewChecked(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.FilePreviewKey, invocation.request.payload);
        defer parsed.deinit();
        const key = try self.requirePreviewKey(invocation, parsed.value.generation, parsed.value.previewId);
        self.preview_high_water = @max(self.preview_high_water, key.preview_id);
        for (&self.preview_in_flight) |*slot| {
            if (!slot.active or slot.generation != key.generation or slot.preview_id != key.preview_id) continue;
            if (slot.release_waiter != null) return error.InvalidBridgePayload;
            slot.cancelled = true;
            var waiter: PreviewRelease = .{ .responder = responder, .request_len = invocation.request.id.len };
            @memcpy(waiter.request_id[0..waiter.request_len], invocation.request.id);
            slot.release_waiter = waiter;
            _ = (try self.requireProductControl()).releaseFilePreview(slot.completion_id);
            return;
        }
        for (&self.preview_grants) |*entry| if (entry.*) |grant| {
            if (grant.generation != key.generation or grant.preview_id != key.preview_id) continue;
            _ = (try self.requireProductControl()).releaseFilePreview(grant.media.id);
            entry.* = null;
            break;
        };
        respondPreviewRelease(responder, invocation.request.id, key.generation, key.preview_id);
        self.updatePreviewTimer();
    }
    const MediaTargetResolution = union(enum) {
        /// A registered target this connection and window may ask for.
        target: product_control.MediaTarget,
        /// The target decoded, but this connection no longer holds that grant.
        missing,
    };

    /// A registered target resolves against the authority its kind declares.
    /// A malformed token or an unregistered kind fails closed as a payload
    /// error; a grant this connection does not hold is an ordinary `missing`,
    /// because a draft that was sent or removed is not a protocol violation.
    fn resolveMediaTarget(
        self: *Dispatcher,
        generation: u64,
        window_id: native_sdk.platform.WindowId,
        target: handlers.MediaTarget,
    ) !MediaTargetResolution {
        switch (target) {
            .draft_attachment => |draft| {
                if (!handlers.validAttachmentToken(draft.token)) return error.InvalidBridgePayload;
                var ids: [1]u64 = undefined;
                const resolved = self.attachment_grants.resolve(
                    &.{draft.token},
                    generation,
                    window_id,
                    &ids,
                ) catch return .missing;
                return .{ .target = .{ .draft_attachment = resolved[0] } };
            },
            // A Task-owned target needs no grant: its authority is that this
            // window may read that Task, which the connection check above
            // already establishes, and that Product still holds the identity
            // its message persisted. Product decides the latter, so a target
            // that names nothing is an ordinary `missing` from there.
            .message_attachment => return .{ .target = target.product().? },
            // The picture the Account projection named: Product asks Account
            // whether that revision is still the one shown.
            .account_avatar => return .{ .target = target.product().? },
        }
    }

    /// The thumbnail tier answers once, with the whole image: no grant, no
    /// chunk reader, and nothing held once the answer is written. An
    /// attachment's chip was derived when it was staged and is answered at
    /// once. A Workspace file's thumbnail is derived from its current content
    /// on the File Preview lane, which it shares with previews and
    /// descriptions: the same in-flight table, ids, release and deadline.
    fn beginMediaThumbnail(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.MediaThumbnailRequest, invocation.request.payload);
        defer parsed.deinit();
        const key = try self.requirePreviewKey(invocation, parsed.value.generation, parsed.value.previewId);
        // A thumbnail released or replaced before its request arrived.
        if (key.preview_id <= self.preview_high_water) return error.StalePreviewRequest;
        self.preview_high_water = key.preview_id;
        const control = try self.requireProductControl();
        switch (parsed.value.target) {
            .media => |media| {
                const resolution = try self.resolveMediaTarget(key.generation, invocation.source.window_id, media);
                const target = switch (resolution) {
                    .target => |value| value,
                    .missing => return respondThumbnail(responder, invocation.request.id, .missing, null),
                };
                // A Task-owned chip is one bounded read of an already derived
                // item; this frame lends that read its buffer.
                var derivative: [product_control.max_attachment_thumbnail_bytes]u8 = undefined;
                switch (control.mediaThumbnail(target, &derivative)) {
                    .ready => |thumbnail| respondThumbnail(responder, invocation.request.id, .ready, thumbnail),
                    .unavailable => |state| respondThumbnail(responder, invocation.request.id, state, null),
                }
            },
            .file => |target| {
                const id = self.reserveFilePreview(responder, invocation.request.id) orelse
                    return respondThumbnail(responder, invocation.request.id, .busy, null);
                for (&self.preview_in_flight) |*slot| if (slot.active and slot.completion_id == id) {
                    slot.generation = key.generation;
                    slot.preview_id = key.preview_id;
                    slot.window_id = invocation.source.window_id;
                    slot.answer = .thumbnail;
                    break;
                };
                switch (control.beginFileThumbnail(id, target)) {
                    .queued => self.updatePreviewTimer(),
                    .immediate => |state| self.completeFilePreview(.{ .completion_id = id, .state = state, .content = "", .truncated = false, .redacted = false }),
                }
            },
        }
    }

    /// `ready` carries the image whole; every other answer is its state, and
    /// an image past the limits a Host decodes also says why.
    fn respondThumbnail(responder: native_sdk.bridge.AsyncResponder, request_id: []const u8, state: product_control.FilePreviewState, thumbnail: ?product_control.MediaThumbnail) void {
        var buffer: [native_sdk.bridge.max_result_bytes]u8 = undefined;
        const response = writeMediaThumbnail(&buffer, state, thumbnail) catch {
            responder.fail(request_id, .internal_error, "Thumbnail encoding failed") catch {};
            return;
        };
        responder.success(request_id, response) catch {};
    }

    fn writeMediaThumbnail(output: []u8, state: product_control.FilePreviewState, thumbnail: ?product_control.MediaThumbnail) ![]const u8 {
        const ready = if (state == .ready) thumbnail else null;
        const value = ready orelse return switch (state) {
            .image_limit, .animated_image => std.fmt.bufPrint(output, "{{\"state\":\"unsupported\",\"reason\":\"{s}\"}}", .{@tagName(state)}),
            else => std.fmt.bufPrint(output, "{{\"state\":\"{s}\"}}", .{thumbnailStateName(if (state == .ready) .failed else state)}),
        };
        var writer = std.Io.Writer.fixed(output);
        try writer.print("{{\"state\":\"ready\",\"thumbnail\":{{\"mediaType\":\"{s}\",\"sizeBytes\":\"{d}\",\"width\":{d},\"height\":{d},", .{ value.media_type, value.bytes.len, value.width, value.height });
        if (value.source) |source|
            try writer.print("\"sourceWidth\":{d},\"sourceHeight\":{d},", .{ source.width, source.height })
        else
            try writer.writeAll("\"sourceWidth\":null,\"sourceHeight\":null,");
        try writer.print("\"securityEpoch\":\"{d}\",\"dataBase64\":\"", .{value.security_epoch});
        const prefix = writer.buffered().len;
        const suffix = "\"}}";
        const encoded_len = std.base64.standard.Encoder.calcSize(value.bytes.len);
        if (encoded_len > output.len - prefix - suffix.len) return error.InvalidBridgePayload;
        const encoded = std.base64.standard.Encoder.encode(output[prefix..][0..encoded_len], value.bytes);
        @memcpy(output[prefix + encoded.len ..][0..suffix.len], suffix);
        return output[0 .. prefix + encoded.len + suffix.len];
    }

    /// A thumbnail has no grant to re-authorize, so a stale security epoch is
    /// an error like any other the Renderer asks again after.
    fn thumbnailStateName(state: product_control.FilePreviewState) []const u8 {
        return switch (state) {
            .ready => "ready",
            .busy => "busy",
            .missing => "missing",
            .restricted => "restricted",
            .unsupported, .image_limit, .animated_image, .document_limit => "unsupported",
            .changing => "changing",
            .stale_security, .capacity, .failed => "error",
        };
    }

    fn mediaPreview(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.beginMediaPreview(invocation, responder) catch |err| {
            // An error here is the Bridge's own; Product records what it refuses.
            self.recordCommandFailure(@field(commands.Name, commands.media_preview), err);
            _ = respondFilePreview(null, responder, invocation.request.id, .failed, "", false, false, null);
        };
    }

    /// The viewer tier for a registered target. It shares the File Preview
    /// in-flight table, grant issuance, chunk reader and release command; only
    /// the target's authority and byte source differ.
    fn beginMediaPreview(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.MediaPreviewRequest, invocation.request.payload);
        defer parsed.deinit();
        const key = try self.requirePreviewKey(invocation, parsed.value.generation, parsed.value.previewId);
        // The viewer tier takes the two attachment targets only.
        if (parsed.value.target == .account_avatar) return error.InvalidBridgePayload;
        // A preview released or replaced before its open arrived.
        if (key.preview_id <= self.preview_high_water) return error.StalePreviewRequest;
        self.preview_high_water = key.preview_id;
        const control = try self.requireProductControl();
        const resolution = try self.resolveMediaTarget(key.generation, invocation.source.window_id, parsed.value.target);
        const target = switch (resolution) {
            .target => |value| value,
            .missing => {
                _ = respondFilePreview(null, responder, invocation.request.id, .missing, "", false, false, null);
                return;
            },
        };
        const id = self.reserveFilePreview(responder, invocation.request.id) orelse {
            _ = respondFilePreview(null, responder, invocation.request.id, .busy, "", false, false, null);
            return;
        };
        for (&self.preview_in_flight) |*slot| if (slot.active and slot.completion_id == id) {
            slot.generation = key.generation;
            slot.preview_id = key.preview_id;
            slot.window_id = invocation.source.window_id;
            break;
        };
        switch (control.beginMediaPreview(id, target)) {
            .queued => self.updatePreviewTimer(),
            .immediate => |state| self.completeFilePreview(.{ .completion_id = id, .state = state, .content = "", .truncated = false, .redacted = false }),
        }
    }

    /// What a preview hands over, as its answer names it.
    const PreviewMediaKind = enum {
        image,
        video,
        audio,
        document,

        fn of(media_type: []const u8) PreviewMediaKind {
            if (std.mem.startsWith(u8, media_type, "video/")) return .video;
            if (std.mem.startsWith(u8, media_type, "application/")) return .document;
            return if (std.mem.startsWith(u8, media_type, "audio/")) .audio else .image;
        }
    };

    fn updatePreviewTimer(self: *Dispatcher) void {
        const active = if (self.control) |control| control.hasFilePreviews() else false;
        if (active and !self.preview_timer_armed) {
            self.platform.start_timer_fn(self.platform.context, preview_timer_id, 250 * std.time.ns_per_ms, true) catch {
                self.cancelPreviewConnection();
                return;
            };
            self.preview_timer_armed = true;
        } else if (!active and self.preview_timer_armed) {
            self.platform.cancel_timer_fn(self.platform.context, preview_timer_id) catch {};
            self.preview_timer_armed = false;
        }
    }
    fn cancelPreviewConnection(self: *Dispatcher) void {
        if (self.control) |control| {
            for (&self.preview_in_flight) |*slot| if (slot.active) {
                slot.cancelled = true;
                _ = control.releaseFilePreview(slot.completion_id);
            };
            for (&self.preview_grants) |*entry| if (entry.*) |grant| {
                _ = control.releaseFilePreview(grant.media.id);
                entry.* = null;
            };
        }
        if (self.preview_timer_armed) self.platform.cancel_timer_fn(self.platform.context, preview_timer_id) catch {};
        self.preview_timer_armed = false;
    }
    pub fn settleFilePreviewsForShutdown(self: *Dispatcher) void {
        self.cancelPreviewConnection();
        for (&self.preview_in_flight) |*slot| {
            if (!slot.active) continue;
            const pending = slot.*;
            slot.* = .{};
            _ = self.answerPreview(&pending, .failed, .{ .completion_id = pending.completion_id, .state = .failed, .content = "", .truncated = false, .redacted = false }, null);
            if (pending.release_waiter) |waiter| respondPreviewRelease(waiter.responder, waiter.request_id[0..waiter.request_len], pending.generation, pending.preview_id);
        }
    }
    fn respondDirectory(responder: native_sdk.bridge.AsyncResponder, request_id: []const u8, state: product_control.FilePreviewState, entries: []const product_control.DirectoryEntry, truncated: bool, redacted: bool) void {
        var buffer: [native_sdk.bridge.max_result_bytes]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        const label: []const u8 = switch (state) {
            .ready => "ready",
            .busy => "busy",
            .missing => "missing",
            .restricted => "restricted",
            else => "error",
        };
        writer.print("{{\"state\":\"{s}\",\"entries\":", .{label}) catch unreachable;
        std.json.Stringify.value(if (state == .ready) entries else &.{}, .{}, &writer) catch {
            responder.fail(request_id, .internal_error, "Directory encoding failed") catch {};
            return;
        };
        writer.print(",\"truncated\":{},\"redacted\":{}}}", .{ state == .ready and truncated, state == .ready and redacted }) catch {
            responder.fail(request_id, .internal_error, "Directory encoding failed") catch {};
            return;
        };
        responder.success(request_id, writer.buffered()) catch {};
    }
    fn filePreviewStateName(state: product_control.FilePreviewState) []const u8 {
        return switch (state) {
            .ready => "ready",
            .busy => "busy",
            .stale_security => "stale_security",
            .missing => "missing",
            .restricted => "restricted",
            .unsupported, .image_limit, .animated_image, .document_limit => "unsupported",
            .changing => "changing",
            .capacity, .failed => "error",
        };
    }

    /// `ready` is the only state with a file, and the file carries no content,
    /// path or digest.
    fn respondFileDescription(responder: native_sdk.bridge.AsyncResponder, request_id: []const u8, state: product_control.FilePreviewState, description: ?product_control.FileDescription) void {
        var buffer: [256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        const described = if (state == .ready) description else null;
        writeFileDescription(&writer, if (state == .ready and described == null) .failed else state, described) catch unreachable;
        responder.success(request_id, writer.buffered()) catch {};
    }

    fn writeFileDescription(writer: *std.Io.Writer, state: product_control.FilePreviewState, description: ?product_control.FileDescription) !void {
        try writer.print("{{\"state\":\"{s}\",\"file\":", .{fileDescriptionStateName(state)});
        if (description) |file| {
            try writer.print("{{\"kind\":\"{s}\",\"sizeBytes\":\"{d}\"", .{ @tagName(file.kind), file.size_bytes });
            switch (file.kind) {
                .image => |image| try writer.print(",\"width\":{d},\"height\":{d}", .{ image.width, image.height }),
                .video, .audio => {},
                .file => |value| try writer.print(",\"previewable\":{}", .{value.previewable}),
            }
            try writer.writeAll("}}");
        } else try writer.writeAll("null}");
    }

    /// Every content outcome is a ready description, so the states left are
    /// about reaching the file.
    fn fileDescriptionStateName(state: product_control.FilePreviewState) []const u8 {
        return switch (state) {
            .ready => "ready",
            .busy => "busy",
            .missing => "missing",
            .restricted, .unsupported, .image_limit, .animated_image, .document_limit => "restricted",
            .changing => "changing",
            .stale_security, .capacity, .failed => "error",
        };
    }

    /// Whether the answer went out.
    fn respondFilePreview(address_base: ?[]const u8, responder: native_sdk.bridge.AsyncResponder, request_id: []const u8, state: product_control.FilePreviewState, content: []const u8, truncated: bool, redacted: bool, media: ?PreviewMedia) bool {
        var buffer: [native_sdk.bridge.max_result_bytes]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writeFilePreview(address_base, &writer, state, content, truncated, redacted, media) catch {
            responder.fail(request_id, .internal_error, "Preview encoding failed") catch {};
            return false;
        };
        responder.success(request_id, writer.buffered()) catch return false;
        return true;
    }

    fn writeFilePreview(address_base: ?[]const u8, writer: *std.Io.Writer, state: product_control.FilePreviewState, content: []const u8, truncated: bool, redacted: bool, media: ?PreviewMedia) !void {
        try writer.print("{{\"state\":\"{s}\",\"content\":", .{filePreviewStateName(state)});
        try std.json.Stringify.value(if (state == .ready) content else "", .{}, writer);
        switch (state) {
            .image_limit, .animated_image, .document_limit, .capacity => try writer.print(",\"reason\":\"{s}\"", .{@tagName(state)}),
            else => {},
        }
        if (state == .ready) if (media) |descriptor| try writePreviewMedia(address_base, writer, descriptor);
        try writer.print(",\"truncated\":{},\"redacted\":{}}}", .{ state == .ready and truncated, state == .ready and redacted });
    }

    fn writePreviewMedia(address_base: ?[]const u8, writer: *std.Io.Writer, descriptor: PreviewMedia) !void {
        const info = descriptor.media;
        const kind = PreviewMediaKind.of(info.media_type);
        const base = address_base orelse return error.PreviewAddressUnavailable;
        try writer.print(",\"{s}\":{{\"address\":\"{s}{s}\",\"mediaType\":\"{s}\",\"sizeBytes\":\"{d}\",\"version\":\"{x:0>16}\",\"securityEpoch\":\"{d}\"", .{ @tagName(kind), base, descriptor.token, info.media_type, info.size_bytes, info.version, info.security_epoch });
        if (kind == .image) {
            try writer.print(",\"width\":{d},\"height\":{d},\"original\":", .{ info.width, info.height });
            if (info.original) |original|
                try writer.print("{{\"width\":{d},\"height\":{d}}}", .{ original.width, original.height })
            else
                try writer.writeAll("null");
        }
        try writer.writeByte('}');
    }

    fn requireReceiveKey(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, generation_text: []const u8, batch_text: []const u8) !struct { generation: u64, batch_id: u64 } {
        try self.requireBootstrapWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        if (self.platform.attachment_input != .file_bytes) return error.InvalidBridgePayload;
        const generation = try handlers.parseWireId(generation_text);
        const batch_id = try handlers.parseWireId(batch_text);
        if (batch_id == 0) return error.InvalidBridgeId;
        try self.delivery.validateConnection(generation, invocation.source.window_id);
        return .{ .generation = generation, .batch_id = batch_id };
    }

    fn receiveRejected(output: []u8, err: anyerror) ![]const u8 {
        const reason: []const u8 = switch (err) {
            error.FileTooLarge => "file_too_large",
            error.TooManyFiles => "too_many_files",
            error.StagingCapacity, error.InputBusy, error.OutOfMemory, error.IdentityExhausted => "staging_capacity",
            error.ExecutorShuttingDown => "shutting_down",
            error.StaleTransfer => "stale_transfer",
            error.EmptyFile, error.InvalidDisplayName, error.ReadFailed, error.WriteFailed => "read_failed",
            error.FileChanged => "file_changed",
            error.UnsupportedType => "unsupported_type",
            else => "invalid_transfer",
        };
        return std.fmt.bufPrint(output, "{{\"status\":\"rejected\",\"reason\":\"{s}\"}}", .{reason});
    }

    fn beginAttachmentReceive(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayloadWithLimit(handlers.AttachmentReceiveBegin, invocation.request.payload, 32 * 1024);
        defer parsed.deinit();
        const key = try self.requireReceiveKey(invocation, parsed.value.generation, parsed.value.batchId);
        if (key.batch_id <= self.receive_high_water) return receiveRejected(output, error.StaleTransfer);
        self.receive_high_water = key.batch_id;
        if (self.receive_active != null) return receiveRejected(output, error.StagingCapacity);
        var files: [attachment_grant.max_batch_files]product_control.AttachmentReceiveFile = undefined;
        if (parsed.value.files.len == 0 or parsed.value.files.len > files.len) return receiveRejected(output, error.TooManyFiles);
        for (parsed.value.files, 0..) |file, index| {
            const size = handlers.parseWireId(file.sizeBytes) catch return receiveRejected(output, error.InvalidTransfer);
            files[index] = .{ .display_name = file.name, .size_bytes = std.math.cast(usize, size) orelse return receiveRejected(output, error.FileTooLarge) };
        }
        const control = try self.requireProductControl();
        const id = control.beginAttachmentReceive(files[0..parsed.value.files.len]) catch |err| return receiveRejected(output, err);
        self.receive_active = .{ .batch_id = key.batch_id, .product_id = id };
        return "{\"status\":\"accepted\"}";
    }

    fn appendAttachmentReceive(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayloadWithLimit(handlers.AttachmentReceiveAppend, invocation.request.payload, 192 * 1024);
        defer parsed.deinit();
        const key = try self.requireReceiveKey(invocation, parsed.value.generation, parsed.value.batchId);
        const active = self.receive_active orelse return receiveRejected(output, error.StaleTransfer);
        if (active.unified) return receiveRejected(output, error.InvalidTransfer);
        if (active.batch_id != key.batch_id) return receiveRejected(output, error.StaleTransfer);
        const offset = handlers.parseWireId(parsed.value.offset) catch return receiveRejected(output, error.InvalidTransfer);
        var bytes: [attachment_chunk_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &bytes);
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(parsed.value.dataBase64) catch return receiveRejected(output, error.InvalidTransfer);
        if (size == 0 or size > bytes.len) return receiveRejected(output, error.InvalidTransfer);
        decoder.decode(bytes[0..size], parsed.value.dataBase64) catch return receiveRejected(output, error.InvalidTransfer);
        const control = try self.requireProductControl();
        control.appendAttachmentReceive(active.product_id, parsed.value.fileIndex, std.math.cast(usize, offset) orelse return receiveRejected(output, error.InvalidTransfer), bytes[0..size]) catch |err| return receiveRejected(output, err);
        return "{\"status\":\"accepted\"}";
    }

    fn finishAttachmentReceive(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.AttachmentReceiveKey, invocation.request.payload);
        defer parsed.deinit();
        const key = try self.requireReceiveKey(invocation, parsed.value.generation, parsed.value.batchId);
        const active = self.receive_active orelse return receiveRejected(output, error.StaleTransfer);
        if (active.unified) return receiveRejected(output, error.InvalidTransfer);
        if (active.batch_id != key.batch_id) return receiveRejected(output, error.StaleTransfer);
        const control = try self.requireProductControl();
        var descriptors: [attachment_grant.max_batch_files]product_control.AttachmentDescriptor = undefined;
        const ready = control.finishAttachmentReceive(active.product_id, &descriptors) catch |err| {
            _ = control.cancelAttachmentReceive(active.product_id);
            self.receive_active = null;
            return receiveRejected(output, err);
        };
        var ids: [attachment_grant.max_batch_files]u64 = undefined;
        for (ready, 0..) |descriptor, index| ids[index] = descriptor.id;
        var issued_storage: [attachment_grant.max_batch_files]attachment_grant.Issued = undefined;
        const issued = self.attachment_grants.issueBatch(key.generation, invocation.source.window_id, ids[0..ready.len], &issued_storage, self.platform.context, self.platform.random_fn) catch {
            self.releaseAttachmentDescriptors(ready);
            if (control.attachmentCleanupPending(active.product_id, null)) {
                try self.rememberAddDebt(.{ .generation = key.generation, .window_id = invocation.source.window_id, .batch_id = key.batch_id, .product_id = active.product_id });
                self.receive_active = null;
                return error.CleanupFailed;
            }
            self.receive_active = null;
            return receiveRejected(output, error.StagingCapacity);
        };
        self.receive_active = null;
        self.attachment_grants.tagReceiveBatch(ids[0..ready.len], key.batch_id);
        errdefer _ = self.cancelReceiveBatch(key.generation, invocation.source.window_id, key.batch_id) catch {};
        return encodeAttachmentsReady(output, ready, issued);
    }

    fn cancelReceiveBatch(self: *Dispatcher, generation: u64, window_id: native_sdk.platform.WindowId, batch_id: u64) !bool {
        const control = self.control orelse return false;
        var released = false;
        var failed = false;
        if (self.receive_active) |active| if (active.batch_id == batch_id) {
            if (active.unified) return error.InvalidTransfer;
            released = control.cancelAttachmentReceiveChecked(active.product_id) catch cleanup: {
                failed = true;
                try self.rememberAddDebt(.{ .generation = generation, .window_id = window_id, .batch_id = batch_id, .product_id = active.product_id });
                break :cleanup false;
            };
            self.receive_active = null;
        };
        var ids: [attachment_grant.max_batch_files]u64 = undefined;
        for (self.attachment_grants.receiveBatchIds(generation, window_id, batch_id, &ids)) |id| {
            released = (control.releaseAttachmentChecked(id) catch cleanup: {
                failed = true;
                try self.rememberAddDebt(.{ .generation = generation, .window_id = window_id, .batch_id = batch_id, .attachment_id = id });
                break :cleanup false;
            }) or released;
            self.attachment_grants.discard(id);
        }
        self.receive_high_water = @max(self.receive_high_water, batch_id);
        if (failed or self.hasAddDebt(generation, window_id, batch_id)) return error.CleanupFailed;
        return released;
    }

    fn cancelAttachmentReceive(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.AttachmentReceiveKey, invocation.request.payload);
        defer parsed.deinit();
        const key = try self.requireReceiveKey(invocation, parsed.value.generation, parsed.value.batchId);
        return std.fmt.bufPrint(output, "{{\"released\":{}}}", .{try self.cancelReceiveBatch(key.generation, invocation.source.window_id, key.batch_id)});
    }

    fn requireAddKey(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, generation_text: []const u8, batch_text: []const u8) !struct { generation: u64, batch_id: u64 } {
        try self.requireBootstrapWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        const generation = try handlers.parseWireId(generation_text);
        const batch_id = try handlers.parseWireId(batch_text);
        if (generation == 0 or batch_id == 0) return error.InvalidBridgeId;
        try self.delivery.validateConnection(generation, invocation.source.window_id);
        return .{ .generation = generation, .batch_id = batch_id };
    }
    /// Answers an add with a reason. Product decides what its own errors mean
    /// (`refuseAttachmentAdd`); the Bridge only names the transfers it
    /// refuses itself.
    fn respondAddRejection(responder: native_sdk.bridge.AsyncResponder, request_id: []const u8, reason: product_control.AttachmentStagingRejection) void {
        var buffer: [256]u8 = undefined;
        const value = std.fmt.bufPrint(&buffer, "{{\"status\":\"rejected\",\"reason\":\"{s}\"}}", .{@tagName(reason)}) catch unreachable;
        responder.success(request_id, value) catch {};
    }
    fn addSlot(self: *Dispatcher, responder: native_sdk.bridge.AsyncResponder, request_id: []const u8, generation: u64, window: native_sdk.platform.WindowId, batch: u64) ?u64 {
        const id = self.reserveAttachmentStaging(responder, request_id, generation, window) orelse return null;
        for (&self.attachment_in_flight) |*slot| if (slot.active and slot.completion_id == id) {
            slot.batch_id = batch;
            break;
        };
        return id;
    }
    fn addPaths(paths: []const []const u8, output: []u8) ![]const u8 {
        if (paths.len == 0 or paths.len > attachment_grant.max_batch_files) return error.TooManyFiles;
        var used: usize = 0;
        for (paths, 0..) |path, index| {
            if (path.len == 0 or !std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, '\n') != null) return error.InvalidBridgePayload;
            if (index != 0) {
                if (used == output.len) return error.InvalidBridgePayload;
                output[used] = '\n';
                used += 1;
            }
            if (path.len > output.len - used) return error.InvalidBridgePayload;
            @memcpy(output[used..][0..path.len], path);
            used += path.len;
        }
        return output[0..used];
    }
    fn beginAttachmentAddChecked(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayloadWithLimit(handlers.AttachmentAddBegin, invocation.request.payload, native_sdk.platform.max_drop_paths_bytes * 2);
        defer parsed.deinit();
        const value = parsed.value;
        const key = try self.requireAddKey(invocation, value.generation, value.batchId);
        const source = value.source;
        if (source == .native_paths and self.platform.attachment_input != .native_paths) return error.InvalidBridgePayload;
        if (key.batch_id <= self.receive_high_water) {
            respondAddRejection(responder, invocation.request.id, .stale_transfer);
            return;
        }
        self.receive_high_water = key.batch_id;
        if (self.receive_active != null or self.add_cancel != null) {
            respondAddRejection(responder, invocation.request.id, .input_busy);
            return;
        }
        const max_files = @min(attachment_grant.max_batch_files, value.remainingFiles.value);
        if (max_files == 0 or (source == .native_paths and source.native_paths.len > max_files)) {
            respondAddRejection(responder, invocation.request.id, .too_many_files);
            return;
        }
        const control = try self.requireProductControl();
        if (source == .file_bytes) {
            const files = source.file_bytes;
            if (files.len == 0 or files.len > max_files) {
                respondAddRejection(responder, invocation.request.id, .too_many_files);
                return;
            }
            var metadata: [attachment_grant.max_batch_files]product_control.AttachmentReceiveFile = undefined;
            for (files, 0..) |file, index| {
                const size = try handlers.parseWireId(file.sizeBytes);
                metadata[index] = .{ .display_name = file.name, .size_bytes = std.math.cast(usize, size) orelse {
                    respondAddRejection(responder, invocation.request.id, .file_too_large);
                    return;
                } };
            }
            const product_id = control.prepareAttachmentAdd() catch |err| {
                respondAddRejection(responder, invocation.request.id, control.refuseAttachmentAdd(null, .admission, err));
                return;
            };
            const completion = self.addSlot(responder, invocation.request.id, key.generation, invocation.source.window_id, key.batch_id) orelse {
                _ = control.cancelAttachmentPreparation(product_id);
                respondAddRejection(responder, invocation.request.id, .input_busy);
                return;
            };
            self.receive_active = .{ .batch_id = key.batch_id, .product_id = product_id, .unified = true, .bytes = true };
            control.beginPreparedAttachmentBytes(completion, product_id, metadata[0..files.len]) catch |err| {
                self.completeAttachmentStaging(completion, .{ .rejected = control.refuseAttachmentAdd(completion, .admission, err) });
                return;
            };
            return;
        }
        var path_storage: [native_sdk.platform.max_drop_paths_bytes]u8 = undefined;
        const paths = if (source == .native_paths) addPaths(source.native_paths, &path_storage) catch |err| {
            if (err != error.TooManyFiles) return err;
            respondAddRejection(responder, invocation.request.id, .too_many_files);
            return;
        } else &.{};
        const product_id = control.prepareAttachmentAdd() catch |err| {
            respondAddRejection(responder, invocation.request.id, control.refuseAttachmentAdd(null, .admission, err));
            return;
        };
        const completion = self.addSlot(responder, invocation.request.id, key.generation, invocation.source.window_id, key.batch_id) orelse {
            _ = control.cancelAttachmentPreparation(product_id);
            respondAddRejection(responder, invocation.request.id, .input_busy);
            return;
        };
        self.receive_active = .{ .batch_id = key.batch_id, .product_id = product_id, .unified = true, .bytes = false };
        for (&self.attachment_in_flight) |*slot| if (slot.active and slot.completion_id == completion) {
            slot.max_files = max_files;
        };
        if (source == .workspace_file or source == .message_file) {
            control.beginAttachmentReference(completion, product_id, if (source == .workspace_file) .{ .file = source.workspace_file } else .{ .message = source.message_file }) catch |err| {
                _ = control.cancelAttachmentPreparation(product_id);
                self.completeAttachmentStaging(completion, .{ .rejected = control.refuseAttachmentAdd(completion, .admission, err) });
            };
        } else if (source == .native_paths) {
            self.attachmentDialogResult(completion, .{ .files = .{ .paths = paths, .count = source.native_paths.len } }, error.DialogFailed);
        } else if (self.automation.active()) {
            const selected_paths = self.automation.attachmentPaths() orelse {
                self.attachmentDialogResult(completion, .failed, error.AutomationPathsUnavailable);
                return;
            };
            const count = countAutomationAttachmentPaths(selected_paths) orelse {
                self.attachmentDialogResult(completion, .failed, error.AutomationPathsUnavailable);
                return;
            };
            self.attachmentDialogResult(completion, .{ .files = .{ .paths = selected_paths, .count = count } }, error.DialogFailed);
        } else {
            self.attachment_dialog_completion = .{ .context = self, .result_fn = attachmentDialogCallback };
            const handle = self.platform.request_dialog_fn(self.platform.context, completion, invocation.source.window_id, .{ .open = .{ .title = "Choose files", .allow_multiple = true } }, &self.attachment_dialog_completion) catch |err| {
                self.attachmentDialogResult(completion, .failed, err);
                return;
            };
            for (&self.attachment_in_flight) |*slot| if (slot.active and slot.completion_id == completion) {
                slot.dialog_handle = handle;
            };
        }
    }

    fn attachmentDialogCallback(context: *anyopaque, id: u64, result: Dialog.Result) void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.attachmentDialogResult(id, result, error.DialogFailed);
    }

    /// `dialog_error` is what a `.failed` dialog returned, if it said; a
    /// dialog that answered `.failed` itself said nothing more.
    fn attachmentDialogResult(self: *Dispatcher, id: u64, result: Dialog.Result, dialog_error: anyerror) void {
        const slot = for (&self.attachment_in_flight) |*item| {
            if (item.active and item.completion_id == id) break item;
        } else return;
        slot.dialog_handle = 0;
        const active = self.receive_active orelse {
            self.completeAttachmentStaging(id, .cancelled);
            return;
        };
        const control = self.control orelse {
            self.completeAttachmentStaging(id, .cancelled);
            return;
        };
        self.delivery.validateConnection(slot.generation, slot.window_id) catch {
            _ = control.cancelAttachmentPreparation(active.product_id);
            self.completeAttachmentStaging(id, .cancelled);
            return;
        };
        const selected = switch (result) {
            .files => |files| files,
            else => {
                _ = control.cancelAttachmentPreparation(active.product_id);
                self.completeAttachmentStaging(id, if (result == .cancelled) .cancelled else .{ .rejected = control.refuseAttachmentAdd(id, .dialog, dialog_error) });
                return;
            },
        };
        if (selected.count == 0 or selected.count > slot.max_files) {
            _ = control.cancelAttachmentPreparation(active.product_id);
            self.completeAttachmentStaging(id, .{ .rejected = .too_many_files });
            return;
        }
        control.beginPreparedAttachmentStaging(id, active.product_id, selected.count, selected.paths) catch |err| {
            _ = control.cancelAttachmentPreparation(active.product_id);
            self.completeAttachmentStaging(id, .{ .rejected = control.refuseAttachmentAdd(id, .admission, err) });
        };
    }
    fn appendAttachmentAddChecked(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayloadWithLimit(handlers.AttachmentReceiveAppend, invocation.request.payload, 192 * 1024);
        defer parsed.deinit();
        const value = parsed.value;
        const key = try self.requireAddKey(invocation, value.generation, value.batchId);
        const active = self.receive_active orelse {
            respondAddRejection(responder, invocation.request.id, .stale_transfer);
            return;
        };
        if (!active.unified or !active.bytes or active.batch_id != key.batch_id) {
            respondAddRejection(responder, invocation.request.id, .invalid_transfer);
            return;
        }
        if (self.add_cancel != null) {
            respondAttachmentCancelled(responder, invocation.request.id);
            return;
        }
        var bytes: [attachment_chunk_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &bytes);
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(value.dataBase64) catch {
            respondAddRejection(responder, invocation.request.id, .invalid_transfer);
            return;
        };
        if (size == 0 or size > bytes.len) {
            respondAddRejection(responder, invocation.request.id, .invalid_transfer);
            return;
        }
        decoder.decode(bytes[0..size], value.dataBase64) catch {
            respondAddRejection(responder, invocation.request.id, .invalid_transfer);
            return;
        };
        const offset = std.math.cast(usize, try handlers.parseWireId(value.offset)) orelse {
            respondAddRejection(responder, invocation.request.id, .invalid_transfer);
            return;
        };
        const completion = self.addSlot(responder, invocation.request.id, key.generation, invocation.source.window_id, key.batch_id) orelse {
            respondAddRejection(responder, invocation.request.id, .input_busy);
            return;
        };
        const control = try self.requireProductControl();
        control.appendAttachmentBytes(completion, active.product_id, value.fileIndex, offset, bytes[0..size]) catch |err| {
            self.completeAttachmentStaging(completion, .{ .rejected = control.refuseAttachmentAdd(completion, .admission, err) });
        };
    }
    fn finishAttachmentAddChecked(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.AttachmentReceiveKey, invocation.request.payload);
        defer parsed.deinit();
        const key = try self.requireAddKey(invocation, parsed.value.generation, parsed.value.batchId);
        const active = self.receive_active orelse {
            respondAddRejection(responder, invocation.request.id, .stale_transfer);
            return;
        };
        if (!active.unified or !active.bytes or active.batch_id != key.batch_id) {
            respondAddRejection(responder, invocation.request.id, .invalid_transfer);
            return;
        }
        if (self.add_cancel != null) {
            respondAttachmentCancelled(responder, invocation.request.id);
            return;
        }
        const completion = self.addSlot(responder, invocation.request.id, key.generation, invocation.source.window_id, key.batch_id) orelse {
            respondAddRejection(responder, invocation.request.id, .input_busy);
            return;
        };
        const control = try self.requireProductControl();
        control.finishAttachmentBytes(completion, active.product_id) catch |err| {
            self.completeAttachmentStaging(completion, .{ .rejected = control.refuseAttachmentAdd(completion, .admission, err) });
        };
    }
    // A failed unpublished batch owns records that have no grants. Once a
    // batch publishes grants, cancellation tracks its distinct attachment IDs
    // instead. These paths cannot overlap, so each live debt accounts for at
    // least one distinct Product record. Still fail explicitly if saturated.
    fn rememberAddDebt(self: *Dispatcher, debt: AddDebt) error{CleanupFailed}!void {
        for (self.add_debt) |slot| if (slot) |existing| {
            if (std.meta.eql(existing, debt)) return;
        };
        if (self.control) |control| for (&self.add_debt) |*slot| if (slot.*) |existing| {
            if (!control.attachmentCleanupPending(existing.product_id, existing.attachment_id)) slot.* = null;
        };
        for (&self.add_debt) |*slot| if (slot.* == null) {
            slot.* = debt;
            return;
        };
        // Saturation must preserve the caller's batch/grant association.
        return error.CleanupFailed;
    }
    fn cleanAdd(self: *Dispatcher, generation: u64, window: native_sdk.platform.WindowId, batch: u64) !bool {
        const control = try self.requireProductControl();
        var released = false;
        var failed = false;
        if (self.receive_active) |active| if (active.unified and active.batch_id == batch) {
            released = control.cancelAttachmentPreparation(active.product_id);
            released = (control.cancelAttachmentReceiveChecked(active.product_id) catch debt_failed: {
                try self.rememberAddDebt(.{ .generation = generation, .window_id = window, .batch_id = batch, .product_id = active.product_id });
                failed = true;
                break :debt_failed false;
            }) or released;
            self.receive_active = null;
        };
        var ids: [attachment_grant.max_batch_files]u64 = undefined;
        for (self.attachment_grants.receiveBatchIds(generation, window, batch, &ids)) |id| {
            released = (control.releaseAttachmentChecked(id) catch debt_failed: {
                try self.rememberAddDebt(.{ .generation = generation, .window_id = window, .batch_id = batch, .attachment_id = id });
                failed = true;
                break :debt_failed false;
            }) or released;
            self.attachment_grants.discard(id);
        }
        for (&self.add_debt) |*slot| if (slot.*) |debt| {
            if (!control.attachmentCleanupPending(debt.product_id, debt.attachment_id)) {
                slot.* = null;
                continue;
            }
            if (debt.generation == generation and debt.window_id == window and debt.batch_id == batch) failed = true;
        };
        if (failed) return error.CleanupFailed;
        return released;
    }
    fn respondAddCancel(responder: native_sdk.bridge.AsyncResponder, id: []const u8, cleaned: bool, released: bool) void {
        if (!cleaned) {
            responder.success(id, "{\"status\":\"cleanup_failed\"}") catch {};
            return;
        }
        var buffer: [64]u8 = undefined;
        const value = std.fmt.bufPrint(&buffer, "{{\"status\":\"cleaned\",\"released\":{}}}", .{released}) catch unreachable;
        responder.success(id, value) catch {};
    }
    fn cancelAttachmentAddChecked(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        var parsed = try handlers.parsePayload(handlers.AttachmentReceiveKey, invocation.request.payload);
        defer parsed.deinit();
        const key = try self.requireAddKey(invocation, parsed.value.generation, parsed.value.batchId);
        self.receive_high_water = @max(self.receive_high_water, key.batch_id);
        if (self.add_cancel) |pending| {
            if (pending.generation == key.generation and pending.window_id == invocation.source.window_id and pending.batch_id == key.batch_id) return error.AttachmentCancelBusy;
        }
        for (self.attachment_in_flight) |slot| if (slot.active and slot.batch_id == key.batch_id and slot.generation == key.generation and slot.window_id == invocation.source.window_id) {
            if ((try self.requireProductControl()).cancelAttachmentStaging(slot.completion_id)) {
                var cancel: AddCancel = .{ .generation = key.generation, .window_id = invocation.source.window_id, .batch_id = key.batch_id, .responder = responder, .request_id = undefined, .request_len = invocation.request.id.len };
                @memcpy(cancel.request_id[0..cancel.request_len], invocation.request.id);
                self.add_cancel = cancel;
                return;
            }
            // Native picker may still be open; abandon its authority now, and
            // ignore the modal result when its handler resumes.
            self.completeAttachmentStaging(slot.completion_id, .cancelled);
        };
        const released = self.cleanAdd(key.generation, invocation.source.window_id, key.batch_id) catch {
            respondAddCancel(responder, invocation.request.id, false, false);
            return;
        };
        respondAddCancel(responder, invocation.request.id, true, released);
    }

    fn chooseAttachmentsChecked(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var parsed = try handlers.parsePayload(handlers.Empty, invocation.request.payload);
        defer parsed.deinit();
        try self.beginDialog(invocation, responder, .attachments, .{ .open = .{ .title = "Choose files", .allow_multiple = true } });
    }

    fn addDroppedAttachments(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        responder: native_sdk.bridge.AsyncResponder,
    ) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = self.callbacks.enter() catch |err| {
            self.recordCommandFailure(@field(commands.Name, commands.add_dropped_attachments), err);
            respondAttachmentRejected(responder, invocation.request.id, .shutting_down);
            return;
        };
        defer callback.deinit();
        self.requireWindow(invocation.source.window_id) catch |err| {
            self.recordCommandFailure(@field(commands.Name, commands.add_dropped_attachments), err);
            respondAttachmentRejected(responder, invocation.request.id, .shutting_down);
            return;
        };
        var parsed = handlers.parsePayloadWithLimit(
            handlers.AttachmentPaths,
            invocation.request.payload,
            native_sdk.platform.max_drop_paths_bytes * 2,
        ) catch |err| {
            self.recordCommandFailure(@field(commands.Name, commands.add_dropped_attachments), err);
            respondAttachmentRejected(responder, invocation.request.id, .read_failed);
            return;
        };
        defer parsed.deinit();
        if (parsed.value.paths.len == 0 or parsed.value.paths.len > attachment_grant.max_batch_files) {
            respondAttachmentRejected(responder, invocation.request.id, .too_many_files);
            return;
        }
        var path_storage: [native_sdk.platform.max_drop_paths_bytes]u8 = undefined;
        var used: usize = 0;
        for (parsed.value.paths, 0..) |path, index| {
            if (path.len == 0 or !std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, '\n') != null) {
                respondAttachmentRejected(responder, invocation.request.id, .read_failed);
                return;
            }
            if (index != 0) {
                if (used == path_storage.len) {
                    respondAttachmentRejected(responder, invocation.request.id, .read_failed);
                    return;
                }
                path_storage[used] = '\n';
                used += 1;
            }
            if (path.len > path_storage.len - used) {
                respondAttachmentRejected(responder, invocation.request.id, .read_failed);
                return;
            }
            @memcpy(path_storage[used..][0..path.len], path);
            used += path.len;
        }
        const generation = self.delivery.connectedGeneration() orelse {
            respondAttachmentRejected(responder, invocation.request.id, .shutting_down);
            return;
        };
        self.beginAttachmentStaging(
            responder,
            invocation.request.id,
            generation,
            invocation.source.window_id,
            parsed.value.paths.len,
            path_storage[0..used],
        );
    }

    fn beginAttachmentStaging(
        self: *Dispatcher,
        responder: native_sdk.bridge.AsyncResponder,
        request_id: []const u8,
        generation: u64,
        window_id: native_sdk.platform.WindowId,
        path_count: usize,
        paths: []const u8,
    ) void {
        const completion_id = self.reserveAttachmentStaging(
            responder,
            request_id,
            generation,
            window_id,
        ) orelse {
            respondAttachmentRejected(responder, request_id, .staging_capacity);
            return;
        };
        const control = self.requireProductControl() catch {
            self.completeAttachmentRejected(completion_id, .shutting_down);
            return;
        };
        control.beginAttachmentStaging(completion_id, path_count, paths) catch |err| {
            self.completeAttachmentRejected(completion_id, control.refuseAttachmentAdd(completion_id, .admission, err));
        };
    }

    fn reserveAttachmentStaging(
        self: *Dispatcher,
        responder: native_sdk.bridge.AsyncResponder,
        request_id: []const u8,
        generation: u64,
        window_id: native_sdk.platform.WindowId,
    ) ?u64 {
        if (self.next_attachment_completion_id == std.math.maxInt(u64)) return null;
        for (&self.attachment_in_flight) |*slot| {
            if (slot.active) continue;
            const completion_id = self.next_attachment_completion_id;
            self.next_attachment_completion_id += 1;
            @memcpy(slot.request_id_storage[0..request_id.len], request_id);
            slot.* = .{
                .active = true,
                .completion_id = completion_id,
                .generation = generation,
                .window_id = window_id,
                .responder = responder,
                .request_id_storage = slot.request_id_storage,
                .request_id_len = request_id.len,
            };
            return completion_id;
        }
        return null;
    }

    pub fn attachmentStagingSink(self: *Dispatcher) product_control.AttachmentStagingSink {
        return .{ .context = self, .complete_fn = completeAttachmentStagingFromSink };
    }

    fn completeAttachmentStagingFromSink(
        context: *anyopaque,
        completion_id: u64,
        result: product_control.AttachmentStagingResult,
    ) void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.completeAttachmentStaging(completion_id, result);
    }

    fn completeAttachmentStaging(self: *Dispatcher, completion_id: u64, result: product_control.AttachmentStagingResult) void {
        for (&self.attachment_in_flight) |*slot| {
            if (!slot.active or slot.completion_id != completion_id) continue;
            const responder = slot.responder;
            const generation = slot.generation;
            const window_id = slot.window_id;
            if (slot.dialog_handle != 0) self.platform.cancel_dialog_fn(self.platform.context, slot.dialog_handle);
            const batch_id = slot.batch_id;
            var request_id_storage: [native_sdk.bridge.max_id_bytes]u8 = undefined;
            @memcpy(request_id_storage[0..slot.request_id_len], slot.request_id_storage[0..slot.request_id_len]);
            const request_id = request_id_storage[0..slot.request_id_len];
            slot.* = .{};
            const cancel = if (self.add_cancel) |value| if (value.batch_id == batch_id and value.generation == generation and value.window_id == window_id) value else null else null;
            if (cancel) |pending| {
                self.add_cancel = null;
                const cleaned = (result != .rejected or result.rejected != .cleanup_failed);
                const released = self.cleanAdd(generation, window_id, batch_id.?) catch {
                    respondAttachmentCancelled(responder, request_id);
                    respondAddCancel(pending.responder, pending.request_id[0..pending.request_len], false, false);
                    return;
                };
                respondAttachmentCancelled(responder, request_id);
                respondAddCancel(pending.responder, pending.request_id[0..pending.request_len], cleaned and !self.hasAddDebt(generation, window_id, batch_id.?), released or cleaned);
                return;
            }
            switch (result) {
                .accepted => responder.success(request_id, "{\"status\":\"accepted\"}") catch {},
                .cancelled => {
                    if (batch_id) |batch| {
                        _ = self.cleanAdd(generation, window_id, batch) catch {
                            respondAddRejection(responder, request_id, .cleanup_failed);
                            return;
                        };
                    }
                    respondAttachmentCancelled(responder, request_id);
                },
                .rejected => |reason| {
                    if (batch_id != null) {
                        var buffer: [256]u8 = undefined;
                        const encoded = std.fmt.bufPrint(&buffer, "{{\"status\":\"rejected\",\"reason\":\"{s}\"}}", .{@tagName(reason)}) catch unreachable;
                        responder.success(request_id, encoded) catch {};
                    } else respondAttachmentRejected(responder, request_id, reason);
                },
                .ready => |descriptors| {
                    if (self.delivery.connectedGeneration() != generation or self.delivery.connectedWindow() != window_id) {
                        self.releaseAttachmentDescriptors(descriptors);
                        respondAttachmentCancelled(responder, request_id);
                        return;
                    }
                    var ids: [attachment_grant.max_batch_files]u64 = undefined;
                    for (descriptors, 0..) |descriptor, index| ids[index] = descriptor.id;
                    var issued_storage: [attachment_grant.max_batch_files]attachment_grant.Issued = undefined;
                    const issued = self.attachment_grants.issueBatch(generation, window_id, ids[0..descriptors.len], &issued_storage, self.platform.context, self.platform.random_fn) catch {
                        self.releaseAttachmentDescriptors(descriptors);
                        if (batch_id) |batch| {
                            _ = self.cleanAdd(generation, window_id, batch) catch {
                                respondAddRejection(responder, request_id, .cleanup_failed);
                                return;
                            };
                        }
                        respondAttachmentRejected(responder, request_id, .staging_capacity);
                        return;
                    };
                    if (batch_id) |batch| self.attachment_grants.tagReceiveBatch(ids[0..descriptors.len], batch);
                    var buffer: [native_sdk.bridge.max_result_bytes]u8 = undefined;
                    const encoded = encodeAttachmentsReady(&buffer, descriptors, issued) catch {
                        if (batch_id) |batch| {
                            _ = self.cleanAdd(generation, window_id, batch) catch {};
                        } else {
                            for (issued) |grant| _ = self.attachment_grants.release(grant.token, generation, window_id);
                            self.releaseAttachmentDescriptors(descriptors);
                        }
                        responderEncodingFailure(responder, request_id);
                        return;
                    };
                    if (batch_id != null) self.receive_active = null;
                    responder.success(request_id, encoded) catch {
                        if (batch_id) |batch| {
                            _ = self.cleanAdd(generation, window_id, batch) catch {};
                        } else {
                            for (issued) |grant| _ = self.attachment_grants.release(grant.token, generation, window_id);
                            self.releaseAttachmentDescriptors(descriptors);
                        }
                    };
                },
            }
            return;
        }
        if (result == .ready) self.releaseAttachmentDescriptors(result.ready);
    }
    fn hasAddDebt(self: *Dispatcher, generation: u64, window: native_sdk.platform.WindowId, batch: u64) bool {
        const control = self.control orelse return false;
        for (self.add_debt) |slot| if (slot) |debt| {
            if (debt.generation == generation and debt.window_id == window and debt.batch_id == batch and control.attachmentCleanupPending(debt.product_id, debt.attachment_id)) return true;
        };
        return false;
    }

    fn completeAttachmentRejected(
        self: *Dispatcher,
        completion_id: u64,
        reason: product_control.AttachmentStagingRejection,
    ) void {
        self.completeAttachmentStaging(completion_id, .{ .rejected = reason });
    }

    pub fn settleAttachmentStagingForShutdown(self: *Dispatcher) void {
        for (&self.attachment_in_flight) |*slot| {
            if (!slot.active) continue;
            if (slot.dialog_handle != 0) self.platform.cancel_dialog_fn(self.platform.context, slot.dialog_handle);
            const responder = slot.responder;
            var request_id_storage: [native_sdk.bridge.max_id_bytes]u8 = undefined;
            @memcpy(request_id_storage[0..slot.request_id_len], slot.request_id_storage[0..slot.request_id_len]);
            const request_id = request_id_storage[0..slot.request_id_len];
            slot.* = .{};
            respondAttachmentRejected(responder, request_id, .shutting_down);
        }
    }

    fn respondAttachmentCancelled(
        responder: native_sdk.bridge.AsyncResponder,
        request_id: []const u8,
    ) void {
        responder.success(request_id, "{\"status\":\"cancelled\"}") catch {};
    }

    fn respondAttachmentRejected(
        responder: native_sdk.bridge.AsyncResponder,
        request_id: []const u8,
        reason: product_control.AttachmentStagingRejection,
    ) void {
        if (reason == .cleanup_failed) {
            responder.fail(request_id, .internal_error, "Attachment cleanup failed") catch {};
            return;
        }
        const name = if (reason == .input_busy) "staging_capacity" else @tagName(reason);
        var buffer: [256]u8 = undefined;
        const value = std.fmt.bufPrint(&buffer, "{{\"status\":\"rejected\",\"reason\":\"{s}\"}}", .{name}) catch {
            responder.fail(request_id, .internal_error, "Attachment result encoding failed") catch {};
            return;
        };
        responder.success(request_id, value) catch {};
    }

    fn respondAttachmentsReady(
        responder: native_sdk.bridge.AsyncResponder,
        request_id: []const u8,
        descriptors: []const product_control.AttachmentDescriptor,
        issued: []const attachment_grant.Issued,
    ) void {
        var buffer: [native_sdk.bridge.max_result_bytes]u8 = undefined;
        const encoded = encodeAttachmentsReady(&buffer, descriptors, issued) catch return responderEncodingFailure(responder, request_id);
        responder.success(request_id, encoded) catch {};
    }

    fn encodeAttachmentsReady(output: []u8, descriptors: []const product_control.AttachmentDescriptor, issued: []const attachment_grant.Issued) ![]const u8 {
        var writer = std.Io.Writer.fixed(output);
        try writer.writeAll("{\"status\":\"ready\",\"attachments\":[");
        for (descriptors, issued, 0..) |descriptor, grant, index| {
            if (index != 0) try writer.writeByte(',');
            try writer.print("{{\"token\":\"{s}\",\"kind\":\"{s}\"", .{
                grant.token,
                @tagName(descriptor.kind),
            });
            if (descriptor.format) |format|
                try writer.print(",\"format\":\"{s}\"", .{@tagName(format)});
            try writer.writeAll(",\"displayName\":");
            try std.json.Stringify.value(descriptor.display_name, .{}, &writer);
            try writer.print(",\"sizeBytes\":\"{d}\"}}", .{descriptor.size_bytes});
        }
        try writer.writeAll("]}");
        return writer.buffered();
    }

    fn responderEncodingFailure(
        responder: native_sdk.bridge.AsyncResponder,
        request_id: []const u8,
    ) void {
        responder.fail(request_id, .internal_error, "Attachment result encoding failed") catch {};
    }

    fn diffFile(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        responder: native_sdk.bridge.AsyncResponder,
    ) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = self.callbacks.enter() catch |err| {
            self.recordCommandFailure(@field(commands.Name, commands.diff_file), err);
            respondFileChangeDiffUnavailable(responder, invocation.request.id, .capacity);
            return;
        };
        defer callback.deinit();
        self.requireWindow(invocation.source.window_id) catch |err| {
            self.recordCommandFailure(@field(commands.Name, commands.diff_file), err);
            respondFileChangeDiffUnavailable(responder, invocation.request.id, .not_recorded);
            return;
        };
        var parsed = handlers.parsePayload(
            handlers.FileChangeDiffRequest,
            invocation.request.payload,
        ) catch |err| {
            self.recordCommandFailure(@field(commands.Name, commands.diff_file), err);
            respondFileChangeDiffUnavailable(responder, invocation.request.id, .not_recorded);
            return;
        };
        defer parsed.deinit();
        if (parsed.value.fileChangeId.len == 0 or parsed.value.fileChangeId.len > 128) {
            respondFileChangeDiffUnavailable(responder, invocation.request.id, .not_recorded);
            return;
        }
        const task_id = handlers.parseWireId(parsed.value.taskId) catch |err| {
            self.recordCommandFailure(@field(commands.Name, commands.diff_file), err);
            respondFileChangeDiffUnavailable(responder, invocation.request.id, .not_recorded);
            return;
        };
        const run_id = handlers.parseWireId(parsed.value.runId) catch |err| {
            self.recordCommandFailure(@field(commands.Name, commands.diff_file), err);
            respondFileChangeDiffUnavailable(responder, invocation.request.id, .not_recorded);
            return;
        };
        const control = self.requireProductControl() catch |err| {
            self.recordCommandFailure(@field(commands.Name, commands.diff_file), err);
            respondFileChangeDiffUnavailable(responder, invocation.request.id, .capacity);
            return;
        };
        const completion_id = self.reserveFileChangeDiff(
            responder,
            invocation.request.id,
        ) orelse {
            respondFileChangeDiffUnavailable(responder, invocation.request.id, .capacity);
            return;
        };
        switch (control.beginFileChangeDiff(
            completion_id,
            task_id,
            run_id,
            parsed.value.fileChangeId,
        )) {
            .queued => {},
            .immediate => |reason| self.completeFileChangeDiff(.{ .unavailable = .{
                .completion_id = completion_id,
                .reason = reason,
            } }),
        }
    }

    fn reserveFileChangeDiff(
        self: *Dispatcher,
        responder: native_sdk.bridge.AsyncResponder,
        request_id: []const u8,
    ) ?u64 {
        if (self.next_diff_completion_id == std.math.maxInt(u64)) return null;
        for (&self.diff_in_flight) |*slot| {
            if (slot.active) continue;
            const completion_id = self.next_diff_completion_id;
            self.next_diff_completion_id += 1;
            @memcpy(slot.request_id_storage[0..request_id.len], request_id);
            slot.active = true;
            slot.completion_id = completion_id;
            slot.responder = responder;
            slot.request_id_len = request_id.len;
            return completion_id;
        }
        return null;
    }

    pub fn fileChangeDiffSink(self: *Dispatcher) product_control.FileChangeDiffSink {
        return .{ .context = self, .complete_fn = completeFileChangeDiffFromSink };
    }

    fn completeFileChangeDiffFromSink(
        context: *anyopaque,
        result: product_control.FileChangeDiffResult,
    ) void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.completeFileChangeDiff(result);
    }

    fn completeFileChangeDiff(
        self: *Dispatcher,
        result: product_control.FileChangeDiffResult,
    ) void {
        const completion_id = switch (result) {
            .ready => |ready| ready.completion_id,
            .unavailable => |unavailable| unavailable.completion_id,
        };
        for (&self.diff_in_flight) |*slot| {
            if (!slot.active or slot.completion_id != completion_id) continue;
            const responder = slot.responder;
            var request_id_storage: [native_sdk.bridge.max_id_bytes]u8 = undefined;
            @memcpy(
                request_id_storage[0..slot.request_id_len],
                slot.request_id_storage[0..slot.request_id_len],
            );
            const request_id = request_id_storage[0..slot.request_id_len];
            slot.* = .{};
            respondFileChangeDiff(responder, request_id, result);
            return;
        }
    }

    pub fn settleFileChangeDiffsForShutdown(self: *Dispatcher) void {
        for (&self.diff_in_flight) |*slot| {
            if (!slot.active) continue;
            const responder = slot.responder;
            var request_id_storage: [native_sdk.bridge.max_id_bytes]u8 = undefined;
            @memcpy(
                request_id_storage[0..slot.request_id_len],
                slot.request_id_storage[0..slot.request_id_len],
            );
            const request_id = request_id_storage[0..slot.request_id_len];
            slot.* = .{};
            respondFileChangeDiffUnavailable(responder, request_id, .capacity);
        }
    }

    fn respondFileChangeDiff(
        responder: native_sdk.bridge.AsyncResponder,
        request_id: []const u8,
        result: product_control.FileChangeDiffResult,
    ) void {
        var result_buffer: [native_sdk.bridge.max_result_bytes]u8 = undefined;
        var writer = std.Io.Writer.fixed(&result_buffer);
        switch (result) {
            .ready => |ready| {
                writer.writeAll("{\"status\":\"ready\",\"content\":") catch
                    return respondFileChangeDiffEncodingFailure(responder, request_id);
                std.json.Stringify.value(ready.content, .{}, &writer) catch
                    return respondFileChangeDiffEncodingFailure(responder, request_id);
                writer.print(",\"complete\":{},\"redacted\":{}}}", .{
                    ready.complete,
                    ready.redacted,
                }) catch return respondFileChangeDiffEncodingFailure(responder, request_id);
            },
            .unavailable => |unavailable| {
                writer.print(
                    "{{\"status\":\"unavailable\",\"reason\":\"{s}\",\"content\":\"\"}}",
                    .{@tagName(unavailable.reason)},
                ) catch return respondFileChangeDiffEncodingFailure(responder, request_id);
            },
        }
        responder.success(request_id, writer.buffered()) catch {};
    }

    fn respondFileChangeDiffUnavailable(
        responder: native_sdk.bridge.AsyncResponder,
        request_id: []const u8,
        reason: product_control.FileChangeDiffReason,
    ) void {
        respondFileChangeDiff(responder, request_id, .{ .unavailable = .{
            .completion_id = 0,
            .reason = reason,
        } });
    }

    fn respondFileChangeDiffEncodingFailure(
        responder: native_sdk.bridge.AsyncResponder,
        request_id: []const u8,
    ) void {
        responder.fail(request_id, .internal_error, "File change diff encoding failed") catch {};
    }

    fn accountBeginLogin(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return submitEmptyAccountCommand(
            context,
            invocation,
            output,
            .begin_login,
        );
    }

    fn accountCancelOperation(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return submitEmptyAccountCommand(
            context,
            invocation,
            output,
            .cancel_operation,
        );
    }

    fn accountRetryRefresh(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return submitEmptyAccountCommand(
            context,
            invocation,
            output,
            .retry_refresh,
        );
    }

    fn accountRefreshSummary(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return submitEmptyAccountCommand(
            context,
            invocation,
            output,
            .refresh_summary,
        );
    }

    fn accountOpenRecharge(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return submitEmptyAccountCommand(
            context,
            invocation,
            output,
            .open_recharge,
        );
    }

    fn accountOpenAccountPage(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return submitEmptyAccountCommand(
            context,
            invocation,
            output,
            .open_account_page,
        );
    }

    fn accountOpenMembership(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return submitEmptyAccountCommand(
            context,
            invocation,
            output,
            .open_membership,
        );
    }

    fn accountLogout(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return submitEmptyAccountCommand(
            context,
            invocation,
            output,
            .logout,
        );
    }

    fn submitEmptyAccountCommand(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
        command: account_contract.AccountCommand,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.Empty,
            invocation.request.payload,
        );
        defer parsed.deinit();
        return encodeAccountResult(
            output,
            self.account_commands.submit(command),
        );
    }

    fn modelsRefreshCatalog(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.Empty, invocation.request.payload);
        defer parsed.deinit();
        const host = self.models_host orelse
            return encodeExecutionResult(output, .rejected(.catalog_unavailable));
        return encodeExecutionResult(output, host.refreshCatalog());
    }

    /// The two reads of the model menu, each with its own command and answer.
    fn MenuReader(comptime fact: models_contract.MenuFact) type {
        return struct {
            fn begin(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
                var callback = try self.callbacks.enter();
                defer callback.deinit();
                try self.requireManagementAuthority(invocation.source.window_id);
                var parsed = try handlers.parsePayload(handlers.ModelsMenuRead, invocation.request.payload);
                defer parsed.deinit();
                try self.delivery.validateConnection(try handlers.parseWireId(parsed.value.generation), invocation.source.window_id);
                const request_id = try handlers.parseWireId(parsed.value.requestId);
                if (request_id == 0) return error.InvalidBridgePayload;
                finish(self, .superseded, &.{});
                @field(self.menu_reads, @tagName(fact)) = .{ .reply = .init(responder, invocation.request.id), .request_id = request_id };
                const host = self.models_host orelse return finish(self, .unavailable, &.{});
                const read = switch (fact) {
                    .load => host.read_load_fn,
                    .ratio => host.read_ratios_fn,
                };
                read(host.context, .{ .context = self, .answer_fn = answer });
            }

            fn answer(context: *anyopaque, models: ?[]const fact.Model()) void {
                finish(@ptrCast(@alignCast(context)), if (models == null) .unavailable else .ready, models orelse &.{});
            }

            fn finish(self: *Dispatcher, state: MenuReadState, models: []const fact.Model()) void {
                const slot = &@field(self.menu_reads, @tagName(fact));
                const read = slot.* orelse return;
                slot.* = null;
                var response: std.Io.Writer.Allocating = .init(self.allocator);
                defer response.deinit();
                if (read.write(&response.writer, state, models)) |_| return read.reply.success(response.written()) else |err| {
                    self.recordCommandFailure(@field(commands.Name, @TypeOf(read).command), err);
                }
                var buffer: [128]u8 = undefined;
                var fixed: std.Io.Writer = .fixed(&buffer);
                read.write(&fixed, .unavailable, &.{}) catch unreachable;
                read.reply.success(fixed.buffered());
            }
        };
    }

    /// Nobody can answer a read of the model menu any more.
    fn settleMenuReads(self: *Dispatcher) void {
        inline for (comptime std.enums.values(models_contract.MenuFact)) |fact| MenuReader(fact).finish(self, .unavailable, &.{});
    }

    fn modelsSetReasoningEffort(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.ModelsSetReasoningEffort, invocation.request.payload);
        defer parsed.deinit();
        const target: models_contract.ModelRef = .{
            .source_id = parsed.value.modelRef.sourceId,
            .model_id = parsed.value.modelRef.modelId,
        };
        if (!target.valid()) return error.InvalidBridgePayload;
        const control = try self.requireProductControl();
        const error_code: []const u8 = switch (control.setModelReasoningEffort(target, parsed.value.reasoningEffort)) {
            .accepted => "none",
            .unavailable => "unavailable",
            .read_failed => "read_failed",
            .persistence_failed => "persistence_failed",
        };
        var writer = std.Io.Writer.fixed(output);
        writer.print("{{\"accepted\":{},\"errorCode\":\"{s}\"}}", .{ std.mem.eql(u8, error_code, "none"), error_code }) catch return error.NoSpaceLeft;
        return writer.buffered();
    }

    fn customProviderCreate(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.CustomProviderCreate, invocation.request.payload);
        defer parsed.deinit();
        const protocol = parseProtocol(parsed.value.protocol) orelse
            return error.InvalidBridgePayload;
        const normalized_base_url = models_contract.normalizeCustomProviderEndpointAlloc(
            std.heap.c_allocator,
            protocol,
            parsed.value.normalizedBaseUrl,
        ) catch return error.InvalidBridgePayload;
        defer std.heap.c_allocator.free(normalized_base_url);
        if (parsed.value.displayName.len == 0 or
            parsed.value.displayName.len > models_contract.Limits.display_name_bytes or
            parsed.value.normalizedBaseUrl.len == 0 or
            parsed.value.normalizedBaseUrl.len > models_contract.Limits.base_url_bytes or
            parsed.value.apiKey.len == 0 or
            parsed.value.apiKey.len > models_contract.Limits.credential_bytes)
            return error.InvalidBridgePayload;
        const spec: models_contract.CustomProviderSpec = .{
            .display_name = parsed.value.displayName,
            .protocol = protocol,
            .normalized_base_url = normalized_base_url,
            .initial_model = if (parsed.value.model) |model| try parseCustomModel(model) else null,
        };
        models_contract.validateCustomProviderSpec(spec) catch
            return error.InvalidBridgePayload;
        const control = try self.requireProductControl();
        const result = control.createCustomProviderWithCredential(parsed.value.apiKey, spec);
        // Read after Control published the create, in this same call.
        return encodeProviderCreateResult(output, result, control.projectionSecurityEpoch());
    }

    fn builtinProviderCreate(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.BuiltinProviderCreate,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const provider_id = std.meta.stringToEnum(
            models_contract.BuiltinProviderId,
            parsed.value.providerId,
        ) orelse return error.InvalidBridgePayload;
        if (parsed.value.apiKey.len == 0 or
            parsed.value.apiKey.len > models_contract.Limits.credential_bytes or
            !models_contract.validProviderBaseUrl(parsed.value.baseUrl))
            return error.InvalidBridgePayload;
        const control = try self.requireProductControl();
        const result = control.createBuiltinProviderWithCredential(
            parsed.value.apiKey,
            provider_id,
            parsed.value.baseUrl,
            if (parsed.value.model) |model| try parseCustomModel(model) else null,
        );
        // Read after Control published the create, in this same call.
        return encodeProviderCreateResult(output, result, control.projectionSecurityEpoch());
    }

    fn builtinProviderUpdateBaseUrl(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.BuiltinProviderBaseUrlUpdate,
            invocation.request.payload,
        );
        defer parsed.deinit();
        if (parsed.value.providerId.len == 0 or
            parsed.value.providerId.len > models_contract.Limits.instance_id_bytes or
            !models_contract.validProviderBaseUrl(parsed.value.baseUrl))
            return error.InvalidBridgePayload;
        const control = try self.requireProductControl();
        return encodeExecutionResult(
            output,
            control.updateBuiltinProviderBaseUrl(.{
                .source_id = parsed.value.providerId,
                .expected_provider_revision = try handlers.parseWireId(
                    parsed.value.expectedProviderRevision,
                ),
            }, parsed.value.baseUrl),
        );
    }

    fn customProviderUpdate(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.CustomProviderUpdate, invocation.request.payload);
        defer parsed.deinit();
        const protocol = parseProtocol(parsed.value.protocol) orelse
            return error.InvalidBridgePayload;
        const normalized_base_url = models_contract.normalizeCustomProviderEndpointAlloc(
            std.heap.c_allocator,
            protocol,
            parsed.value.normalizedBaseUrl,
        ) catch return error.InvalidBridgePayload;
        defer std.heap.c_allocator.free(normalized_base_url);
        const spec: models_contract.CustomProviderSpec = .{
            .display_name = parsed.value.displayName,
            .protocol = protocol,
            .normalized_base_url = normalized_base_url,
        };
        models_contract.validateCustomProviderSpec(spec) catch
            return error.InvalidBridgePayload;
        return encodeExecutionResult(output, self.custom_provider_commands.submit(.{
            .update = .{
                .selection = .{
                    .source_id = parsed.value.providerId,
                    .expected_provider_revision = try handlers.parseWireId(
                        parsed.value.expectedProviderRevision,
                    ),
                },
                .spec = spec,
            },
        }));
    }

    fn customProviderReplaceCredential(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.CustomProviderCredentialReplace,
            invocation.request.payload,
        );
        defer parsed.deinit();
        if (parsed.value.providerId.len == 0 or
            parsed.value.providerId.len > models_contract.Limits.instance_id_bytes or
            parsed.value.apiKey.len == 0 or
            parsed.value.apiKey.len > models_contract.Limits.credential_bytes)
            return error.InvalidBridgePayload;
        const control = try self.requireProductControl();
        return encodeExecutionResult(
            output,
            control.replaceCustomProviderCredential(parsed.value.apiKey, .{
                .source_id = parsed.value.providerId,
                .expected_provider_revision = try handlers.parseWireId(
                    parsed.value.expectedProviderRevision,
                ),
            }),
        );
    }

    fn customProviderRemove(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.CustomProviderSelection, invocation.request.payload);
        defer parsed.deinit();
        return encodeExecutionResult(output, self.custom_provider_commands.submit(.{
            .remove = .{
                .source_id = parsed.value.providerId,
                .expected_provider_revision = try handlers.parseWireId(parsed.value.expectedProviderRevision),
            },
        }));
    }

    fn customModelTest(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.CustomModelTest, invocation.request.payload);
        defer parsed.deinit();
        return encodeExecutionResult(output, self.custom_provider_commands.submit(.{
            .test_model = .{
                .model = .{
                    .source_id = parsed.value.model.sourceId,
                    .model_id = parsed.value.model.modelId,
                },
                .expected_provider_revision = try handlers.parseWireId(
                    parsed.value.expectedProviderRevision,
                ),
                .expected_source_generation = try handlers.parseWireId(
                    parsed.value.expectedSourceGeneration,
                ),
                .expected_catalog_generation = try handlers.parseWireId(
                    parsed.value.expectedCatalogGeneration,
                ),
            },
        }));
    }

    fn customModelAdd(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.CustomModelAdd, invocation.request.payload);
        defer parsed.deinit();
        return encodeExecutionResult(output, self.custom_provider_commands.submit(.{
            .add_custom_model = .{
                .source_id = parsed.value.providerId,
                .expected_provider_revision = try handlers.parseWireId(
                    parsed.value.expectedProviderRevision,
                ),
                .expected_catalog_generation = try handlers.parseWireId(
                    parsed.value.expectedCatalogGeneration,
                ),
                .model = try parseCustomModel(parsed.value.model),
            },
        }));
    }

    fn customModelReplace(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.CustomModelReplace, invocation.request.payload);
        defer parsed.deinit();
        return encodeExecutionResult(output, self.custom_provider_commands.submit(.{
            .replace_custom_model = .{
                .selection = .{
                    .source_id = parsed.value.selection.sourceId,
                    .model_id = parsed.value.selection.modelId,
                },
                .expected_provider_revision = try handlers.parseWireId(
                    parsed.value.expectedProviderRevision,
                ),
                .expected_catalog_generation = try handlers.parseWireId(
                    parsed.value.expectedCatalogGeneration,
                ),
                .replacement = try parseCustomModel(parsed.value.replacement),
            },
        }));
    }

    fn customModelRemove(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireManagementAuthority(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.CustomModelRemove, invocation.request.payload);
        defer parsed.deinit();
        return encodeExecutionResult(output, self.custom_provider_commands.submit(.{
            .remove_custom_model = .{
                .selection = .{
                    .source_id = parsed.value.selection.sourceId,
                    .model_id = parsed.value.selection.modelId,
                },
                .expected_provider_revision = try handlers.parseWireId(
                    parsed.value.expectedProviderRevision,
                ),
                .expected_catalog_generation = try handlers.parseWireId(
                    parsed.value.expectedCatalogGeneration,
                ),
            },
        }));
    }

    fn parseCustomModel(value: handlers.CustomModel) !models_contract.CustomModelInput {
        const model: models_contract.CustomModelInput = .{
            .id = value.id,
            .display_name = value.displayName,
            .metadata = .{
                .max_input_tokens = if (value.metadata.maxInputTokens) |token_count|
                    try handlers.parseWireId(token_count)
                else
                    null,
                .max_output_tokens = if (value.metadata.maxOutputTokens) |token_count|
                    try handlers.parseWireId(token_count)
                else
                    null,
                .capabilities = .{
                    .text_input = value.metadata.capabilities.textInput,
                    .audio_input = value.metadata.capabilities.audioInput,
                    .video_input = value.metadata.capabilities.videoInput,
                    .output = value.metadata.capabilities.output,
                    .image_input = value.metadata.capabilities.imageInput,
                    .pdf_input = value.metadata.capabilities.pdfInput,
                    .batch = value.metadata.capabilities.batch,
                    .citations = value.metadata.capabilities.citations,
                    .code_execution = value.metadata.capabilities.codeExecution,
                    .structured_outputs = value.metadata.capabilities.structuredOutputs,
                    .thinking = .{
                        .supported = value.metadata.capabilities.thinking.supported,
                        .adaptive = value.metadata.capabilities.thinking.adaptive,
                        .enabled = value.metadata.capabilities.thinking.enabled,
                    },
                    .effort = .{
                        .supported = value.metadata.capabilities.effort.supported,
                        .low = value.metadata.capabilities.effort.low,
                        .medium = value.metadata.capabilities.effort.medium,
                        .high = value.metadata.capabilities.effort.high,
                        .max = value.metadata.capabilities.effort.max,
                    },
                    .context_management = .{
                        .supported = value.metadata.capabilities.contextManagement.supported,
                        .clear_thinking_20251015 = value.metadata.capabilities.contextManagement.clearThinking20251015,
                        .clear_tool_uses_20250919 = value.metadata.capabilities.contextManagement.clearToolUses20250919,
                        .compact_20260112 = value.metadata.capabilities.contextManagement.compact20260112,
                    },
                },
            },
        };
        models_contract.validateCustomModelInput(model) catch
            return error.InvalidBridgePayload;
        return model;
    }

    fn parseProtocol(value: []const u8) ?models_contract.Protocol {
        return std.meta.stringToEnum(models_contract.Protocol, value);
    }

    fn beginDialog(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder, continuation: DialogContinuation, options: Dialog.Options) !void {
        const entry = try self.reserveDialog(invocation, responder, continuation);
        errdefer entry.active = false;
        self.dialog_completion = .{ .context = self, .result_fn = dialogResult };
        if (self.automation.active() and (continuation == .workspace or continuation == .attachments)) {
            const path = if (continuation == .workspace) self.automation.workspaceRoot() orelse return error.AutomationWorkspaceUnavailable else self.automation.attachmentPaths() orelse return error.AutomationAttachmentUnavailable;
            const count = if (continuation == .workspace) 1 else countAutomationAttachmentPaths(path) orelse return error.InvalidBridgePayload;
            dialogResult(self, entry.id, .{ .files = .{ .paths = path, .count = count } });
            return;
        }
        entry.handle = try self.platform.request_dialog_fn(self.platform.context, entry.id, entry.window, options, &self.dialog_completion);
    }

    fn reserveDialog(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder, continuation: DialogContinuation) !*PendingDialog {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context)) return error.InvalidBridgeThread;
        const generation = self.delivery.connectedGeneration() orelse return error.NoConnection;
        if (self.next_dialog_id == std.math.maxInt(u64)) return error.Capacity;
        const entry = for (&self.dialogs) |*slot| {
            if (!slot.active) break slot;
        } else return error.DialogQueueFull;
        entry.* = .{ .active = true, .id = self.next_dialog_id, .window = invocation.source.window_id, .generation = generation, .responder = responder, .request_len = invocation.request.id.len, .command = std.meta.stringToEnum(commands.Name, invocation.request.command).?, .continuation = continuation };
        self.next_dialog_id += 1;
        @memcpy(entry.request[0..entry.request_len], invocation.request.id);
        return entry;
    }
    fn releaseDialogInput(self: *Dispatcher, entry: PendingDialog) void {
        if (entry.continuation == .mcp_approval) self.allocator.free(entry.continuation.mcp_approval.server);
    }

    fn pendingDialog(self: *Dispatcher, id: u64) ?*PendingDialog {
        for (&self.dialogs) |*entry| if (entry.active and entry.id == id) return entry;
        return null;
    }

    fn dialogResult(context: *anyopaque, id: u64, result: Dialog.Result) void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.finishDialogChecked(id, result) catch |err| {
            const entry = self.pendingDialog(id) orelse return;
            const owned = entry.*;
            entry.active = false;
            defer self.releaseDialogInput(owned);
            self.failAsync(owned.command, owned.responder, owned.request[0..owned.request_len], err, null);
        };
    }

    pub fn settleDialogs(self: *Dispatcher) void {
        for (&self.dialogs) |*entry| {
            if (!entry.active) continue;
            const owned = entry.*;
            entry.active = false;
            if (owned.continuation == .mcp_approval) {
                if (self.mcp_management_host) |host| host.cancel_approval_fn(host.context, owned.handle);
            } else self.platform.cancel_dialog_fn(self.platform.context, owned.handle);
            self.releaseDialogInput(owned);
            // Teardown intentionally cancels outstanding requests.
            owned.responder.fail(owned.request[0..owned.request_len], .handler_failed, "DialogCancelled") catch {};
        }
    }

    fn finishDialogChecked(self: *Dispatcher, id: u64, result: Dialog.Result) !void {
        const entry = self.pendingDialog(id) orelse return;
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.delivery.validateConnection(entry.generation, entry.window);
        const owned = entry.*;
        const cancelled = result == .cancelled;
        if (result == .failed) return error.DialogFailed;
        const selected: Dialog.Files = switch (result) {
            .files => |files| files,
            .cancelled => .{ .count = 0, .paths = "" },
            else => return error.InvalidDialogResult,
        };
        if (!cancelled and (selected.count == 0 or selected.paths.len == 0)) return error.InvalidDialogResult;
        var output: [native_sdk.bridge.max_response_bytes]u8 = undefined;
        const encoded: []const u8 = switch (owned.continuation) {
            .workspace => |add_project| workspace: {
                if (cancelled) break :workspace "{\"selected\":false}";
                if (selected.count != 1 or selected.paths.len > workspace_path_capacity) return error.InvalidWorkspace;
                const token = try self.grants.issue(owned.generation, owned.window, selected.paths);
                var storage: [workspace_path_capacity]u8 = undefined;
                const path = try self.grants.consume(token, owned.window, owned.generation, &storage);
                const workspace = try (try self.requireProductControl()).openWorkspace(.{ .workspace_root = path, .intent = if (add_project) .project else .directory, .trust = if (self.automation.active()) .{ .temporary = path } else .explicitly_trusted });
                self.notifyCommitted();
                break :workspace try std.fmt.bufPrint(&output, "{{\"selected\":true,\"workspaceId\":\"{d}\"}}", .{workspace});
            },
            .root => |expected| root: {
                if (cancelled) break :root "{\"outcome\":\"cancelled\"}";
                if (selected.count != 1 or selected.paths.len > workspace_path_capacity) return error.InvalidWorkspace;
                var storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const path = try self.platform.canonicalize_directory_fn(self.platform.context, selected.paths, &storage);
                try (try self.requireProductControl()).chooseAutomaticWorkspaceRoot(expected, path);
                self.notifyCommitted();
                break :root "{\"outcome\":\"applied\"}";
            },
            .skill_import => |input| skill: {
                if (cancelled) break :skill "{\"status\":\"cancelled\"}";
                if (selected.count != 1 or selected.paths.len > skill_grant.max_path_bytes) return error.InvalidBridgePayload;
                const control = try self.requireProductControl();
                const preparation = control.prepareSkillImport(selected.paths, input.kind, input.target) catch |err| {
                    self.notifyCommitted();
                    break :skill try encodeSkillImportRejection(&output, product_control.skillImportReason(err));
                };
                const token = self.skill_grants.issue(owned.generation, owned.window, self.now(), .{ .id = preparation.id, .revision = preparation.revision }) catch |err| {
                    control.discardSkillImport(preparation.id);
                    return err;
                };
                self.notifyCommitted();
                break :skill encodeSkillImportPreparation(&output, token, preparation) catch {
                    self.invalidateSkillPreparation();
                    break :skill try encodeSkillImportRejection(&output, .too_large);
                };
            },
            .skill_export => |install_id| skill: {
                if (cancelled) break :skill "{\"exported\":false,\"fileName\":null,\"reason\":\"cancelled\"}";
                if (selected.count != 1 or selected.paths.len > skill_grant.max_path_bytes) return error.InvalidBridgePayload;
                const exported = (try self.requireProductControl()).exportSkill(install_id, selected.paths) catch |err| break :skill try encodeSkillExportResult(&output, false, null, @tagName(product_control.skillImportReason(err)));
                break :skill try encodeSkillExportResult(&output, true, exported.fileName(), null);
            },
            .mcp_approval => return error.InvalidDialogResult,
            .attachments => {
                entry.active = false;
                if (cancelled) {
                    respondAttachmentCancelled(owned.responder, owned.request[0..owned.request_len]);
                    return;
                }
                if (selected.count > attachment_grant.max_batch_files) {
                    respondAttachmentRejected(owned.responder, owned.request[0..owned.request_len], .too_many_files);
                    return;
                }
                self.beginAttachmentStaging(owned.responder, owned.request[0..owned.request_len], owned.generation, owned.window, selected.count, selected.paths);
                return;
            },
        };
        entry.active = false;
        owned.responder.success(owned.request[0..owned.request_len], encoded) catch {};
    }

    fn chooseWorkspaceChecked(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        try self.requireWindow(invocation.source.window_id);
        self.grants.invalidate();
        var parsed = try handlers.parsePayload(struct {}, invocation.request.payload);
        defer parsed.deinit();
        const add_project = std.mem.eql(u8, invocation.request.command, commands.add_project);
        try self.beginDialog(invocation, responder, .{ .workspace = add_project }, .{ .open = .{ .title = if (add_project) "Add a project" else "Choose a working directory", .allow_directories = true } });
    }

    fn openWorkspaceDirectory(context: *anyopaque, invocation: native_sdk.bridge.Invocation, _: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.WorkspaceIdentity, invocation.request.payload);
        defer parsed.deinit();
        const workspace_id = try handlers.parseWireId(parsed.value.workspaceId);
        const expected_epoch = try handlers.parseWireId(parsed.value.expectedWorkspaceEpoch);
        if (workspace_id == 0 or expected_epoch == 0) return error.InvalidBridgeId;
        const control = try self.requireProductControl();
        const directory = control.workspaceDirectoryForOpen(workspace_id, expected_epoch) catch |err| switch (err) {
            error.UnknownWorkspace, error.WorkspaceEpochMismatch, error.ExecutorShuttingDown, error.WorkspaceUnavailable => return "{\"opened\":false,\"reason\":\"workspace_unavailable\"}",
            else => return err,
        };
        return switch (self.platform.open_directory_fn(self.platform.context, directory)) {
            .opened => "{\"opened\":true}",
            .directory_unavailable => |err| self.workspaceOpenFailed("directory_unavailable", directory, err),
            .system_open_failed => |err| self.workspaceOpenFailed("system_open_failed", directory, err),
        };
    }

    fn workspaceOpenFailed(self: *Dispatcher, comptime reason: []const u8, directory: []const u8, err: anyerror) []const u8 {
        if (self.log_sink) |sink| sink.record(.@"error", .@"workspace.open_failed", .{
            // The Host had no runtime or was asked off its thread; anything else
            // is the folder or the system that opens it.
            .origin = switch (err) {
                error.WrongThread, error.RuntimeUnavailable => log.Origin.internal,
                else => .environment,
            },
            .reason = log.literal(reason),
            .@"error" = err,
            .path = log.PathFeatures.init(directory, .workspace, directory.len >= std.Io.Dir.max_path_bytes),
        });
        return "{\"opened\":false,\"reason\":\"" ++ reason ++ "\"}";
    }

    fn removeProject(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.WorkspaceIdentity, invocation.request.payload);
        defer parsed.deinit();
        const workspace_id = try handlers.parseWireId(parsed.value.workspaceId);
        const expected_epoch = try handlers.parseWireId(parsed.value.expectedWorkspaceEpoch);
        if (workspace_id == 0 or expected_epoch == 0) return error.InvalidBridgeId;
        const control = try self.requireProductControl();
        control.removeProjectAtEpoch(workspace_id, expected_epoch) catch |err| {
            const reason: []const u8 = switch (err) {
                error.UnknownWorkspace => "workspace_unavailable",
                error.WorkspaceEpochMismatch => "workspace_changed",
                error.WorkspaceRemovalInProgress => "workspace_removing",
                error.ProjectionCapacity => "capacity_reached",
                else => return err,
            };
            return std.fmt.bufPrint(output, "{{\"accepted\":false,\"workspaceId\":\"{d}\",\"reason\":\"{s}\"}}", .{ workspace_id, reason });
        };
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"accepted\":true,\"workspaceId\":\"{d}\",\"reason\":null}}", .{workspace_id});
    }

    fn setProjectPinned(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.WorkspaceProjectPin, invocation.request.payload);
        defer parsed.deinit();
        const workspace_id = try handlers.parseWireId(parsed.value.workspaceId);
        const expected_epoch = try handlers.parseWireId(parsed.value.expectedWorkspaceEpoch);
        if (workspace_id == 0 or expected_epoch == 0) return error.InvalidBridgeId;
        const control = try self.requireProductControl();
        control.setProjectPinnedAtEpoch(workspace_id, expected_epoch, parsed.value.pinned) catch |err| {
            const reason: []const u8 = switch (err) {
                error.UnknownWorkspace => "workspace_unavailable",
                error.WorkspaceEpochMismatch => "workspace_changed",
                error.WorkspaceRemovalInProgress => "workspace_removing",
                error.ProjectionCapacity => "capacity_reached",
                else => return err,
            };
            return std.fmt.bufPrint(output, "{{\"accepted\":false,\"workspaceId\":\"{d}\",\"reason\":\"{s}\"}}", .{ workspace_id, reason });
        };
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"accepted\":true,\"workspaceId\":\"{d}\",\"reason\":null}}", .{workspace_id});
    }

    fn removeWorkspace(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.WorkspaceIdentity, invocation.request.payload);
        defer parsed.deinit();
        const workspace_id = try handlers.parseWireId(parsed.value.workspaceId);
        const expected_epoch = try handlers.parseWireId(parsed.value.expectedWorkspaceEpoch);
        if (workspace_id == 0 or expected_epoch == 0) return error.InvalidBridgeId;
        const control = try self.requireProductControl();
        // Session close can fail after the Product has already changed state.
        defer self.notifyCommitted();
        control.removeWorkspaceAtEpoch(workspace_id, expected_epoch) catch |err| {
            const reason: []const u8 = switch (err) {
                error.UnknownWorkspace => "workspace_unavailable",
                error.WorkspaceEpochMismatch => "workspace_changed",
                error.WorkspaceRemovalInProgress => "workspace_removing",
                error.TaskClosing => "task_close_failed",
                error.WorkspaceEpochExhausted, error.ProjectionCapacity => "capacity_reached",
                else => return err,
            };
            return std.fmt.bufPrint(output, "{{\"accepted\":false,\"workspaceId\":\"{d}\",\"reason\":\"{s}\"}}", .{ workspace_id, reason });
        };
        return std.fmt.bufPrint(output, "{{\"accepted\":true,\"workspaceId\":\"{d}\",\"reason\":null}}", .{workspace_id});
    }

    fn chooseAutomaticRootChecked(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const expected = try parseAutomaticWorkspaceRootMutation(invocation.request.payload);
        const root = (try self.requireProductControl()).automaticWorkspaceRootConfiguration();
        try self.beginDialog(invocation, responder, .{ .root = expected }, .{ .open = .{ .title = "Choose the Automatic Workspace location", .default_path = root.canonical_root orelse "", .allow_directories = true } });
    }

    fn resetAutomaticWorkspaceRoot(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        _: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        const expected_generation = try parseAutomaticWorkspaceRootMutation(
            invocation.request.payload,
        );
        try (try self.requireProductControl()).resetAutomaticWorkspaceRoot(
            expected_generation,
        );
        self.notifyCommitted();
        return "{\"outcome\":\"applied\"}";
    }

    fn retryAutomaticWorkspaceRoot(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        _: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        const expected_generation = try parseAutomaticWorkspaceRootMutation(
            invocation.request.payload,
        );
        try (try self.requireProductControl()).retryAutomaticWorkspaceRoot(
            expected_generation,
        );
        self.notifyCommitted();
        return "{\"outcome\":\"applied\"}";
    }

    /// The global instructions file for the Settings editor. Its text crosses
    /// only here, never in a snapshot, and only once the Host found no known
    /// credential in it.
    fn readGlobalInstructions(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.GlobalInstructionsRead, invocation.request.payload);
        parsed.deinit();
        const control = try self.requireProductControl();
        var current = try control.readGlobalInstructions();
        defer current.deinit(control.allocator);
        const loaded = current.loaded;
        // Only a file the editor may replace has a revision to save against:
        // one it shows, or none at all.
        const editable = current.path != null and (loaded.state == .ready or loaded.state == .absent);
        var revision_storage: [64]u8 = undefined;
        var length_storage: [24]u8 = undefined;
        var writer = std.Io.Writer.fixed(output);
        try std.json.Stringify.value(.{
            .path = current.path,
            .state = if (current.path == null) "unavailable" else @tagName(loaded.state),
            .text = loaded.text,
            .revision = if (editable) loaded.revision.slice(&revision_storage) else null,
            .byteLength = if (loaded.byte_length) |length| std.fmt.bufPrint(&length_storage, "{d}", .{length}) catch unreachable else null,
            .reason = if (loaded.reason) |reason| @tagName(reason) else null,
            .limitBytes = product_control.instructions_file.max_text_bytes,
        }, .{}, &writer);
        return writer.buffered();
    }

    fn saveGlobalInstructions(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.GlobalInstructionsSave,
            invocation.request.payload,
            handlers.max_global_instructions_save_payload_bytes,
        );
        defer parsed.deinit();
        const expected = product_control.instructions_file.Revision.parse(parsed.value.expectedRevision) orelse
            return error.InvalidBridgePayload;
        const control = try self.requireProductControl();
        const outcome = (try control.saveGlobalInstructions(expected, parsed.value.text)) orelse
            return "{\"outcome\":\"unavailable\",\"revision\":null}";
        var revision_storage: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(output);
        switch (outcome) {
            .saved, .conflict => |revision| try writer.print("{{\"outcome\":\"{s}\",\"revision\":\"{s}\"}}", .{
                @tagName(outcome),
                revision.slice(&revision_storage),
            }),
            else => try writer.print("{{\"outcome\":\"{s}\",\"revision\":null}}", .{@tagName(outcome)}),
        }
        return writer.buffered();
    }

    /// Whether memory is on, for Settings' switch. No note crosses here:
    /// the person reviews and changes notes by telling MetaWork in a Task.
    fn readMemory(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.MemoryRead, invocation.request.payload);
        parsed.deinit();
        const control = try self.requireProductControl();
        var writer = std.Io.Writer.fixed(output);
        try writeMemorySwitch(&writer, control.memoryEnabled());
        return writer.buffered();
    }

    fn setMemoryEnabled(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.MemorySetEnabled, invocation.request.payload);
        defer parsed.deinit();
        const control = try self.requireProductControl();
        const outcome = try control.setMemoryEnabled(parsed.value.enabled);
        var writer = std.Io.Writer.fixed(output);
        try writer.print("{{\"outcome\":\"{s}\"}}", .{@tagName(outcome)});
        return writer.buffered();
    }

    fn parseAutomaticWorkspaceRootMutation(payload: []const u8) !u64 {
        var parsed = try handlers.parsePayload(
            handlers.AutomaticWorkspaceRootMutation,
            payload,
        );
        defer parsed.deinit();
        const generation = try handlers.parseWireId(parsed.value.expectedGeneration);
        if (generation == 0) return error.InvalidBridgeId;
        return generation;
    }

    fn taskHandoff(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        const control = try self.requireProductControl();
        const Payload = struct {
            action: enum { list, reconcile, link, prefer, unlink },
            binding: handlers.WireId,
            account: handlers.WireText,
            referenced: handlers.WireText,
            canonical: ?handlers.WireText = null,
            taskId: ?handlers.WireId = null,
            operationId: ?handlers.WireText = null,
            storeId: ?handlers.WireText = null,
        };
        var parsed = try handlers.parsePayload(Payload, invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        if (request.binding.value == 0 or request.account.value.len != 64 or request.referenced.value.len == 0 or request.referenced.value.len > 128)
            return error.InvalidBridgePayload;
        var writer = std.Io.Writer.fixed(output);
        switch (request.action) {
            .list => {
                if (request.operationId != null or request.storeId != null or request.taskId != null or request.canonical != null) return error.InvalidBridgePayload;
                const sessions = try control.listHandoff(self.allocator, request.binding.value, request.account.value, request.referenced.value);
                defer self.allocator.free(sessions);
                const instance = try control.handoffInstance();
                try std.json.Stringify.value(.{ .sessions = sessions, .storeId = @as([]const u8, &instance) }, .{}, &writer);
            },
            .reconcile => {
                const operation = request.operationId orelse return error.InvalidBridgePayload;
                const instance = request.storeId orelse return error.InvalidBridgePayload;
                if (request.taskId != null or request.canonical != null) return error.InvalidBridgePayload;
                try handlers.validateInputOperationId(operation.value);
                if (try control.lookupHandoffReceipt(request.binding.value, request.account.value, instance.value, operation.value)) |id|
                    try writer.print("{{\"taskId\":\"{d}\"}}", .{id})
                else
                    try writer.writeAll("{\"taskId\":null}");
            },
            .link, .prefer, .unlink => {
                const current = request.canonical orelse return error.InvalidBridgePayload;
                const target = request.taskId orelse return error.InvalidBridgePayload;
                const expected_store = request.storeId orelse return error.InvalidBridgePayload;
                if (request.operationId != null or target.value == 0) return error.InvalidBridgePayload;
                const actual_store = try control.handoffInstance();
                if (!std.mem.eql(u8, expected_store.value, &actual_store)) return error.TaskPersistenceUnavailable;
                const action: product_control.HandoffAction = switch (request.action) {
                    .link => .link,
                    .prefer => .prefer,
                    .unlink => .unlink,
                    else => unreachable,
                };
                try control.changeHandoff(.{ .binding = request.binding.value, .account = request.account.value, .referenced = request.referenced.value, .canonical = current.value }, action, target.value);
                self.notifyCommitted();
                try writer.writeAll("{\"saved\":true}");
            },
        }
        return writer.buffered();
    }

    fn createTask(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskCreate, invocation.request.payload);
        defer parsed.deinit();
        const workspace_request: product_control.TaskWorkspaceRequest = if (std.mem.eql(
            u8,
            parsed.value.workspace.kind,
            "automatic",
        )) automatic: {
            if (parsed.value.workspace.workspaceId != null or
                parsed.value.workspace.expectedWorkspaceEpoch != null or
                parsed.value.workspace.ensureProjectEntry)
                return error.InvalidBridgePayload;
            break :automatic .automatic;
        } else if (std.mem.eql(u8, parsed.value.workspace.kind, "manual")) manual: {
            const workspace_id = try handlers.parseWireId(
                parsed.value.workspace.workspaceId orelse return error.InvalidBridgePayload,
            );
            const workspace_epoch = try handlers.parseWireId(
                parsed.value.workspace.expectedWorkspaceEpoch orelse return error.InvalidBridgePayload,
            );
            break :manual .{ .manual = .{
                .workspace_id = workspace_id,
                .expected_epoch = workspace_epoch,
                .ensure_project_entry = parsed.value.workspace.ensureProjectEntry,
            } };
        } else return error.InvalidBridgePayload;
        const selection = parsed.value.modelSelection;
        const model_selection: product_control.NewTaskModelSelectionInput = .{
            .target = .{ .source_id = selection.targetModelRef.sourceId, .model_id = selection.targetModelRef.modelId },
            .expected_source_generation = try handlers.parseWireId(selection.expectedSourceGeneration),
            .expected_catalog_generation = try handlers.parseWireId(selection.expectedCatalogGeneration),
        };
        if (parsed.value.expectedSkillCatalogRevision) |revision|
            if (revision.len == 0) return error.InvalidBridgePayload;
        if ((parsed.value.expectedSkillCatalogRevision == null) !=
            (parsed.value.expectedSkillSelectionRevision == null))
            return error.InvalidBridgePayload;
        const skill_selection_revision = if (parsed.value.expectedSkillSelectionRevision) |revision|
            try handlers.parseWireId(revision)
        else
            null;
        const control = try self.requireProductControl();
        const approval_mode = handlers.approvalMode(
            parsed.value.approvalMode,
        ) orelse return error.InvalidBridgePayload;
        const project_id = if (parsed.value.projectId) |id| try handlers.parseWireId(id) else null;
        if (project_id == 0) return error.InvalidBridgeId;
        if (parsed.value.workspace.ensureProjectEntry and project_id != null)
            return error.InvalidBridgePayload;
        var existing = false;
        const creation = if (parsed.value.handoff) |request| block: {
            try handlers.validateInputOperationId(request.operationId.value);
            const result = control.createHandoffTask(request.source.source(), request.storeId.value, request.operationId.value, workspace_request, project_id, model_selection, parsed.value.expectedSkillCatalogRevision, skill_selection_revision, approval_mode) catch |err| break :block @as(product_control.Error!u64, err);
            existing = result.existing;
            break :block @as(product_control.Error!u64, result.id);
        } else control.createTaskForWorkspace(workspace_request, project_id, model_selection, parsed.value.expectedSkillCatalogRevision, skill_selection_revision, .{ .interactive = approval_mode });
        const task_id = creation catch |err| {
            if (err == error.TaskBusy and parsed.value.handoff != null) return encodeTaskCreateResult(output, false, null, null, null, "history_unavailable", null, null);
            if (product_control.taskCreateRejection(err)) |reason|
                return encodeTaskCreateResult(output, false, null, null, null, reason, if (err == error.SessionReleaseFailed) control.sessionReleaseFailureTaskId() else null, null);
            return err;
        };
        const binding_epoch = try control.taskBindingEpoch(task_id);
        const mcp_authority = try control.taskMcpAuthority(task_id);
        const actual_project_id = try control.taskProjectId(task_id);
        self.notifyCommitted();
        const result = try encodeTaskCreateResult(output, true, task_id, binding_epoch, mcp_authority, null, null, actual_project_id);
        if (!existing) return result;
        var writer = std.Io.Writer.fixed(output[result.len - 1 ..]);
        try writer.writeAll(",\"existing\":true}");
        return output[0 .. result.len - 1 + writer.buffered().len];
    }

    fn runTask(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.TaskRun,
            invocation.request.payload,
            native_sdk.bridge.max_message_bytes,
        );
        defer parsed.deinit();
        var input = try handlers.parseTaskRunInput(parsed.value.input);
        defer input.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const binding_epoch = try handlers.parseWireId(parsed.value.expectedBindingEpoch);
        const generation = self.delivery.connectedGeneration() orelse return error.NoConnection;
        var attachment_ids: [attachment_grant.max_batch_files]u64 = undefined;
        var attachment_acceptance: AttachmentGrantAcceptance = undefined;
        var quoted: [1]product_control.quote.Message = undefined;
        const control_input: product_control.TaskRunInput = switch (input.value) {
            .text => |text| text_input: {
                if (text.len == 0) return error.EmptyPrompt;
                if (input.quotes.len == 0) break :text_input .{ .text = text };
                quoted[0] = .{ .text = text, .quotes = input.quotes };
                break :text_input .{ .quoted = &quoted };
            },
            .skill => |skill| skill_input: {
                if (skill.skill_id.len == 0 or skill.catalog_revision.len == 0)
                    return error.InvalidBridgePayload;
                break :skill_input .{ .skill = .{
                    .skill_id = skill.skill_id,
                    .catalog_revision = skill.catalog_revision,
                    .selection_revision = skill.selection_revision,
                    .argument_values = skill.argument_values,
                    .quotes = input.quotes,
                } };
            },
            .multimodal => |multimodal| multimodal_input: {
                if (multimodal.text.len > (product_control.Limits{}).max_user_message_bytes)
                    return error.InvalidBridgePayload;
                const ids = self.attachment_grants.resolve(
                    multimodal.attachment_tokens,
                    generation,
                    invocation.source.window_id,
                    &attachment_ids,
                ) catch return error.InvalidBridgePayload;
                attachment_acceptance = .{
                    .dispatcher = self,
                    .tokens = multimodal.attachment_tokens,
                    .generation = generation,
                    .window_id = invocation.source.window_id,
                };
                break :multimodal_input .{ .multimodal = .{
                    .text = multimodal.text,
                    .attachment_ids = ids,
                    .skill = if (multimodal.skill) |skill| .{
                        .skill_id = skill.skill_id,
                        .catalog_revision = skill.catalog_revision,
                        .selection_revision = skill.selection_revision,
                    } else null,
                    .quotes = input.quotes,
                    .acceptance = .{
                        .context = &attachment_acceptance,
                        .accept_fn = acceptAttachmentGrants,
                    },
                } };
            },
        };
        const run_id = (try self.requireProductControl()).runTaskAtBinding(
            task_id,
            binding_epoch,
            control_input,
        ) catch |err| {
            if (product_control.taskRunRejection(err)) |reason|
                return encodeTaskRunResult(output, false, task_id, null, reason);
            return err;
        };
        self.notifyCommitted();
        return encodeTaskRunResult(
            output,
            true,
            task_id,
            run_id,
            null,
        );
    }

    fn sendInput(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.TaskSendInput,
            invocation.request.payload,
            native_sdk.bridge.max_message_bytes,
        );
        defer parsed.deinit();
        try handlers.validateInputOperationId(parsed.value.operationId);
        var input = try handlers.parseTaskRunInput(parsed.value.input);
        defer input.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        if (task_id == 0) return error.InvalidBridgePayload;
        const generation = self.delivery.connectedGeneration() orelse return error.NoConnection;
        var attachment_ids: [attachment_grant.max_batch_files]u64 = undefined;
        var attachment_acceptance: AttachmentGrantAcceptance = undefined;
        var quoted: [1]product_control.quote.Message = undefined;
        const control_input: product_control.TaskRunInput = switch (input.value) {
            .text => |text| text_input: {
                if (text.len == 0) return error.EmptyPrompt;
                if (input.quotes.len == 0) break :text_input .{ .text = text };
                quoted[0] = .{ .text = text, .quotes = input.quotes };
                break :text_input .{ .quoted = &quoted };
            },
            .skill => |skill| skill_input: {
                if (skill.skill_id.len == 0 or skill.catalog_revision.len == 0)
                    return error.InvalidBridgePayload;
                break :skill_input .{ .skill = .{
                    .skill_id = skill.skill_id,
                    .catalog_revision = skill.catalog_revision,
                    .selection_revision = skill.selection_revision,
                    .argument_values = skill.argument_values,
                    .quotes = input.quotes,
                } };
            },
            .multimodal => |multimodal| multimodal_input: {
                if (multimodal.text.len > (product_control.Limits{}).max_user_message_bytes)
                    return error.InvalidBridgePayload;
                const ids = self.attachment_grants.resolve(
                    multimodal.attachment_tokens,
                    generation,
                    invocation.source.window_id,
                    &attachment_ids,
                ) catch return error.InvalidBridgePayload;
                attachment_acceptance = .{
                    .dispatcher = self,
                    .tokens = multimodal.attachment_tokens,
                    .generation = generation,
                    .window_id = invocation.source.window_id,
                };
                break :multimodal_input .{ .multimodal = .{
                    .text = multimodal.text,
                    .attachment_ids = ids,
                    .skill = if (multimodal.skill) |skill| .{
                        .skill_id = skill.skill_id,
                        .catalog_revision = skill.catalog_revision,
                        .selection_revision = skill.selection_revision,
                    } else null,
                    .quotes = input.quotes,
                    .acceptance = .{
                        .context = &attachment_acceptance,
                        .accept_fn = acceptAttachmentGrants,
                    },
                } };
            },
        };
        const control = try self.requireProductControl();
        const result = control.sendInput(parsed.value.operationId, task_id, control_input) catch |err| {
            if (err == error.InvalidInput) return error.InvalidBridgePayload;
            if (err == error.UnknownTask) {
                var rejected: product_control.SendInputResult = .{ .task_id = task_id, .operation_id_len = @intCast(parsed.value.operationId.len), .reason = .task_unavailable };
                @memcpy(rejected.operation_id[0..rejected.operation_id_len], parsed.value.operationId);
                return encodeSendInputResult(output, control, rejected);
            }
            return err;
        };
        // Sending and inserting at once is the insert command right after
        // acceptance. An insert the Run cannot take leaves the message
        // queued; the send itself stands either way.
        if (parsed.value.delivery == .current_run and result.outcome == .accepted)
            _ = control.insertTaskInput(task_id, parsed.value.operationId);
        self.notifyCommitted();
        return encodeSendInputResult(output, control, result);
    }

    /// Replaces one earlier message and reruns the conversation from it. The
    /// text comes from Product's own record of that input, edited by the user:
    /// Core stores a user message wrapped in the Host context block, so what
    /// sits at a Conversation position is not what MetaWork sent, and nothing
    /// here reads it back.
    fn editInput(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.TaskEditInput,
            invocation.request.payload,
            native_sdk.bridge.max_message_bytes,
        );
        defer parsed.deinit();
        try handlers.validateInputOperationId(parsed.value.operationId);
        var input = try handlers.parseTaskRunInput(parsed.value.input);
        defer input.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const run_id = try handlers.parseWireId(parsed.value.runId);
        if (task_id == 0 or run_id == 0) return error.InvalidBridgePayload;
        const generation = self.delivery.connectedGeneration() orelse return error.NoConnection;
        var attachment_ids: [attachment_grant.max_batch_files]u64 = undefined;
        var attachment_acceptance: AttachmentGrantAcceptance = undefined;
        var quoted: [1]product_control.quote.Message = undefined;
        const control_input: product_control.TaskRunInput = switch (input.value) {
            .text => |text| text_input: {
                if (text.len == 0) return error.EmptyPrompt;
                if (input.quotes.len == 0) break :text_input .{ .text = text };
                quoted[0] = .{ .text = text, .quotes = input.quotes };
                break :text_input .{ .quoted = &quoted };
            },
            // A Skill invocation is not free text, so there is nothing to edit
            // in it; the entry is never offered for one, with or without
            // attachments.
            .skill => return error.InvalidBridgePayload,
            .multimodal => |multimodal| multimodal_input: {
                if (multimodal.skill != null) return error.InvalidBridgePayload;
                if (multimodal.text.len > (product_control.Limits{}).max_user_message_bytes)
                    return error.InvalidBridgePayload;
                const ids = self.attachment_grants.resolve(
                    multimodal.attachment_tokens,
                    generation,
                    invocation.source.window_id,
                    &attachment_ids,
                ) catch return error.InvalidBridgePayload;
                attachment_acceptance = .{
                    .dispatcher = self,
                    .tokens = multimodal.attachment_tokens,
                    .generation = generation,
                    .window_id = invocation.source.window_id,
                };
                break :multimodal_input .{ .multimodal = .{
                    .text = multimodal.text,
                    .attachment_ids = ids,
                    .skill = if (multimodal.skill) |skill| .{
                        .skill_id = skill.skill_id,
                        .catalog_revision = skill.catalog_revision,
                        .selection_revision = skill.selection_revision,
                    } else null,
                    .quotes = input.quotes,
                    .acceptance = .{
                        .context = &attachment_acceptance,
                        .accept_fn = acceptAttachmentGrants,
                    },
                } };
            },
        };
        const control = try self.requireProductControl();
        const result = control.editTaskInput(
            parsed.value.operationId,
            task_id,
            run_id,
            control_input,
        ) catch |err| {
            if (err == error.InvalidInput) return error.InvalidBridgePayload;
            if (err == error.UnknownTask) {
                var rejected: product_control.SendInputResult = .{ .task_id = task_id, .operation_id_len = @intCast(parsed.value.operationId.len), .reason = .task_unavailable };
                @memcpy(rejected.operation_id[0..rejected.operation_id_len], parsed.value.operationId);
                return encodeSendInputResult(output, control, rejected);
            }
            return err;
        };
        self.notifyCommitted();
        return encodeSendInputResult(output, control, result);
    }

    fn retryInput(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskRetryInput, invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        const task_id = try handlers.parseWireId(request.taskId);
        if (task_id == 0) return error.InvalidBridgePayload;
        try handlers.validateInputOperationId(request.operationId);
        try handlers.validateInputOperationId(request.originalOperationId);
        const control = try self.requireProductControl();
        const result = control.retryTaskInput(task_id, request.originalOperationId, request.operationId) catch |err| switch (err) {
            error.InvalidInput => return error.InvalidBridgePayload,
            else => return err,
        };
        self.notifyCommitted();
        return encodeSendInputResult(output, control, result);
    }

    fn insertInput(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskQueuedInput, invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        const task_id = try handlers.parseWireId(request.taskId);
        if (task_id == 0) return error.InvalidBridgePayload;
        try handlers.validateInputOperationId(request.operationId);
        const control = try self.requireProductControl();
        const reason: ?[]const u8 = switch (control.insertTaskInput(task_id, request.operationId)) {
            .accepted => null,
            .blocked => |blocker| @tagName(blocker),
            .task_unavailable => "task_unavailable",
        };
        self.notifyCommitted();
        return encodeQueuedInputResult(output, task_id, request.operationId, "accepted", reason);
    }

    fn interruptWithInput(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskInterruptInput, invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        const task_id = try handlers.parseWireId(request.taskId);
        const run_id = try handlers.parseWireId(request.runId);
        if (task_id == 0 or run_id == 0) return error.InvalidBridgePayload;
        try handlers.validateInputOperationId(request.operationId);
        const control = try self.requireProductControl();
        const reason = interruptReason(try control.interruptWithTaskInput(task_id, run_id, request.operationId));
        self.notifyCommitted();
        return encodeQueuedInputResult(output, task_id, request.operationId, "accepted", reason);
    }

    fn withdrawInput(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskQueuedInput, invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        const task_id = try handlers.parseWireId(request.taskId);
        if (task_id == 0) return error.InvalidBridgePayload;
        try handlers.validateInputOperationId(request.operationId);
        const control = try self.requireProductControl();
        const outcome = control.withdrawTaskInput(task_id, request.operationId);
        self.notifyCommitted();
        return encodeQueuedInputResult(output, task_id, request.operationId, "withdrawn", if (outcome == .withdrawn) null else @tagName(outcome));
    }

    fn stopInput(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskInputRef, invocation.request.payload);
        defer parsed.deinit();
        const task_text = parsed.value.taskId.value;
        const operation_id = parsed.value.operationId.value;
        const task_id = try handlers.parseWireId(task_text);
        if (task_id == 0) return error.InvalidBridgePayload;
        try handlers.validateInputOperationId(operation_id);
        const control = try self.requireProductControl();
        const outcome = control.stopTaskInput(task_id, operation_id);
        self.notifyCommitted();
        return encodeQueuedInputResult(output, task_id, operation_id, "stopped", if (outcome == .stopped) null else @tagName(outcome));
    }

    fn answerTurnStart(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskTurnStartAnswer, invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        const task_id = try handlers.parseWireId(request.taskId);
        const revision = try handlers.parseWireId(request.revision);
        if (task_id == 0 or revision == 0) return error.InvalidBridgePayload;
        try handlers.validateInputOperationId(request.operationId);
        const answer: product_control.Runtime.TurnStartAnswer = if (std.mem.eql(u8, request.answer, "retry"))
            .retry
        else if (std.mem.eql(u8, request.answer, "continue_without"))
            .continue_without
        else
            return error.InvalidBridgePayload;
        const control = try self.requireProductControl();
        const accepted = control.answerTurnStart(task_id, request.operationId, revision, answer);
        if (accepted) self.notifyCommitted();
        return encodeQueuedInputResult(output, task_id, request.operationId, "answered", if (accepted) null else "stale");
    }

    fn deleteInput(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskDeleteInput, invocation.request.payload);
        defer parsed.deinit();
        const task_text = parsed.value.taskId.value;
        const operation_id = parsed.value.operationId.value;
        const task_id = try handlers.parseWireId(task_text);
        if (task_id == 0) return error.InvalidBridgePayload;
        try handlers.validateInputOperationId(operation_id);
        const control = try self.requireProductControl();
        const outcome = if (parsed.value.returnedToDraft)
            control.deleteReturnedTaskInput(task_id, operation_id)
        else
            control.deleteTaskInput(task_id, operation_id);
        self.notifyCommitted();
        return encodeQueuedInputResult(output, task_id, operation_id, "deleted", if (outcome == .deleted) null else @tagName(outcome));
    }

    fn recoverRun(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        _ = self.delivery.connectedGeneration() orelse return error.NoConnection;
        var parsed = try handlers.parseTaskRecover(invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        const task_id = try handlers.parseWireId(request.taskId.value);
        const source_run_id = try handlers.parseWireId(request.sourceRunId.value);
        if (task_id == 0 or source_run_id == 0) return error.InvalidBridgePayload;
        // The parser takes a message with a continue and none with a retry.
        const pressed: product_control.RecoveryRequest = if (request.text) |text| .{ .@"continue" = text.value } else .retry;
        const control = try self.requireProductControl();
        const result = control.recoverTaskRun(task_id, source_run_id, request.operationId.value, pressed) catch |err| switch (err) {
            error.InvalidInput => return error.InvalidBridgePayload,
            else => return err,
        };
        self.notifyCommitted();
        return encodeSendInputResult(output, control, result);
    }

    fn restartExecution(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.Empty, invocation.request.payload);
        defer parsed.deinit();
        const outcome = (try self.requireProductControl()).restartExecution();
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"outcome\":\"{s}\"}}", .{@tagName(outcome)});
    }

    fn discardInputRetry(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskDiscardInputRetry, invocation.request.payload);
        defer parsed.deinit();
        const request = parsed.value;
        const task_id = try handlers.parseWireId(request.taskId);
        if (task_id == 0) return error.InvalidBridgePayload;
        try handlers.validateInputOperationId(request.originalOperationId);
        const control = try self.requireProductControl();
        const discarded = control.discardTaskInputRetry(task_id, request.originalOperationId);
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"discarded\":{}}}", .{discarded});
    }

    fn acceptAttachmentGrants(context: ?*anyopaque) void {
        const acceptance: *AttachmentGrantAcceptance = @ptrCast(@alignCast(context.?));
        acceptance.dispatcher.attachment_grants.consume(
            acceptance.tokens,
            acceptance.generation,
            acceptance.window_id,
        );
    }

    fn releaseAttachment(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.AttachmentRelease,
            invocation.request.payload,
        );
        defer parsed.deinit();
        if (!handlers.validAttachmentToken(parsed.value.token))
            return error.InvalidBridgePayload;
        const generation = self.delivery.connectedGeneration() orelse return error.NoConnection;
        const id = self.attachment_grants.release(
            parsed.value.token,
            generation,
            invocation.source.window_id,
        );
        const released = if (id) |attachment_id|
            try (try self.requireProductControl()).releaseAttachmentChecked(attachment_id)
        else
            false;
        return std.fmt.bufPrint(output, "{{\"released\":{}}}", .{released});
    }

    fn setApprovalMode(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskApprovalMode, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const epoch = try handlers.parseWireId(parsed.value.expectedBindingEpoch);
        const expected_revision = try handlers.parseWireId(parsed.value.expectedApprovalRevision);
        if (task_id == 0 or epoch == 0 or expected_revision == 0) return error.InvalidBridgeId;
        const revision = (try self.requireProductControl()).setApprovalMode(task_id, parsed.value.targetMode, epoch, expected_revision) catch |err| {
            if (product_control.taskApprovalModeRejection(err)) |reason|
                return encodeTaskApprovalModeResult(output, task_id, null, reason);
            return err;
        };
        self.notifyCommitted();
        return encodeTaskApprovalModeResult(output, task_id, revision, null);
    }

    /// One of a Task's own model or effort, answered once it counts. While the
    /// history is being written that is a moment later (`deliverModelChoices`).
    fn selectTaskModel(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.TaskModelSelection,
            invocation.request.payload,
        );
        defer parsed.deinit();
        if (parsed.value.targetModelRef.sourceId.len == 0 or
            parsed.value.targetModelRef.sourceId.len > models_contract.Limits.provider_id_bytes or
            !std.unicode.utf8ValidateSlice(parsed.value.targetModelRef.sourceId) or
            parsed.value.targetModelRef.modelId.len == 0 or
            parsed.value.targetModelRef.modelId.len > models_contract.Limits.model_id_bytes or
            !std.unicode.utf8ValidateSlice(parsed.value.targetModelRef.modelId))
            return error.InvalidBridgePayload;
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const selection_revision = try handlers.parseWireId(
            parsed.value.expectedSelectionRevision,
        );
        const source_generation = try handlers.parseWireId(
            parsed.value.expectedSourceGeneration,
        );
        const catalog_generation = try handlers.parseWireId(
            parsed.value.expectedCatalogGeneration,
        );
        if (task_id == 0 or source_generation == 0 or
            catalog_generation == 0)
            return error.InvalidBridgePayload;
        return self.chooseTaskModel(.select, .init(responder, invocation.request.id), task_id, .{ .model = .{
            .expected_selection_revision = selection_revision,
            .target = .{
                .source_id = parsed.value.targetModelRef.sourceId,
                .model_id = parsed.value.targetModelRef.modelId,
            },
            .expected_source_generation = source_generation,
            .expected_catalog_generation = catalog_generation,
        } });
    }

    fn setTaskReasoningEffort(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskReasoningEffort, invocation.request.payload);
        defer parsed.deinit();
        const task_id = parsed.value.taskId.value;
        const target: models_contract.ModelRef = .{
            .source_id = parsed.value.modelRef.sourceId.value,
            .model_id = parsed.value.modelRef.modelId.value,
        };
        if (task_id == 0 or !target.valid()) return error.InvalidBridgePayload;
        return self.chooseTaskModel(.effort, .init(responder, invocation.request.id), task_id, .{ .effort = .{ .target = target, .effort = parsed.value.reasoningEffort } });
    }

    fn chooseTaskModel(self: *Dispatcher, command: ModelChoiceCommand, reply: PendingReply, task_id: u64, choice: product_control.ModelChoice) !void {
        const control = try self.requireProductControl();
        // Room first: nobody else can be told of a choice that waits.
        try self.model_choices.ensureUnusedCapacity(self.allocator, 1);
        const outcome = control.chooseTaskModel(task_id, choice) catch |err|
            return self.answerModelChoice(command, &reply, task_id, err);
        switch (outcome) {
            .done => |revision| try self.answerModelChoice(command, &reply, task_id, revision),
            .waiting => |ticket| self.model_choices.appendAssumeCapacity(.{ .ticket = ticket, .task_id = task_id, .command = command, .reply = reply }),
        }
    }

    fn answerModelChoice(self: *Dispatcher, command: ModelChoiceCommand, reply: *const PendingReply, task_id: u64, result: product_control.Error!u64) !void {
        const revision: ?u64 = result catch |err| refused: {
            if (product_control.taskModelSelectionRejection(err) == null) return err;
            break :refused null;
        };
        const reason = if (result) |_| null else |err| product_control.taskModelSelectionRejection(err).?;
        self.notifyCommitted();
        var output: [512]u8 = undefined;
        reply.success(switch (command) {
            .select => try encodeTaskModelSelectionResult(&output, reason == null, task_id, revision, reason),
            .effort => try encodeEffortResult(&output, task_id, reason),
        });
    }

    /// Answers what waited and is over now. After Product Control's pass.
    pub fn deliverModelChoices(self: *Dispatcher) void {
        const control = self.control orelse return;
        while (control.takeModelChoiceAnswer()) |answer| {
            // Nobody waits for it any more: the view tells it.
            const index = for (self.model_choices.items, 0..) |*pending, index| {
                if (pending.ticket == answer.ticket) break index;
            } else continue;
            const pending = self.model_choices.orderedRemove(index);
            self.answerModelChoice(pending.command, &pending.reply, answer.task_id, answer.result) catch |err|
                self.failAsync(pending.command.name(), pending.reply.responder, pending.reply.request_id[0..pending.reply.request_len], err, null);
        }
    }

    /// Whoever asked goes away. The choices go on: a view that comes back shows
    /// what became of them.
    fn settleModelChoices(self: *Dispatcher) void {
        for (self.model_choices.items) |*pending|
            self.answerModelChoice(pending.command, &pending.reply, pending.task_id, error.ExecutorShuttingDown) catch {};
        self.model_choices.clearRetainingCapacity();
    }

    fn compactTask(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.TaskCompact,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const binding_epoch = try handlers.parseWireId(
            parsed.value.expectedBindingEpoch,
        );
        const operation_id = (try self.requireProductControl()).compactTaskAtBinding(
            task_id,
            binding_epoch,
        ) catch |err| {
            if (product_control.taskCompactRejection(err)) |reason|
                return encodeTaskCompactResult(
                    output,
                    false,
                    task_id,
                    null,
                    reason,
                );
            return err;
        };
        self.notifyCommitted();
        return encodeTaskCompactResult(
            output,
            true,
            task_id,
            operation_id,
            null,
        );
    }

    fn restoreTask(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.TaskRestore,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const binding_epoch = try handlers.parseWireId(
            parsed.value.expectedBindingEpoch,
        );
        const control = try self.requireProductControl();
        const attempt_id = control.restoreTaskConversation(
            task_id,
            binding_epoch,
        ) catch |err| {
            if (product_control.taskRestoreRejection(err)) |reason|
                return encodeTaskRestoreResult(
                    output,
                    false,
                    task_id,
                    null,
                    reason,
                    if (err == error.SessionReleaseFailed) control.sessionReleaseFailureTaskId() else null,
                );
            return err;
        };
        self.notifyCommitted();
        return encodeTaskRestoreResult(
            output,
            true,
            task_id,
            attempt_id,
            null,
            null,
        );
    }

    fn retrySessionClose(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskRestore, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const epoch = try handlers.parseWireId(parsed.value.expectedBindingEpoch);
        if (task_id == 0 or epoch == 0) return error.InvalidBridgePayload;
        const control = try self.requireProductControl();
        const accepted = try control.retryTaskSessionClose(task_id, epoch);
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"accepted\":{}}}", .{accepted});
    }

    fn cancelCompact(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.TaskCompactIdentity,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const operation_id = try handlers.parseWireId(parsed.value.operationId);
        try (try self.requireProductControl()).cancelCompact(task_id, operation_id);
        self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"taskId\":\"{d}\",\"operationId\":\"{d}\",\"cancelRequested\":true}}",
            .{ task_id, operation_id },
        );
    }

    fn readSkillScope(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        const Payload = struct {
            generation: []const u8,
            securityEpoch: []const u8,
            reader: product_control.Runtime.SkillReader,
            scope: enum { personal, workspace, closed },
            workspaceId: ?[]const u8,
            expectedWorkspaceEpoch: ?[]const u8,
        };
        var parsed = try handlers.parsePayload(Payload, invocation.request.payload);
        defer parsed.deinit();
        const p = parsed.value;
        try self.delivery.validateConnection(try handlers.parseWireId(p.generation), invocation.source.window_id);
        const control = try self.requireProductControl();
        const epoch = try handlers.parseWireId(p.securityEpoch);
        if (epoch == 0) return error.InvalidBridgePayload;
        if ((p.scope == .workspace) != (p.workspaceId != null) or (p.workspaceId == null) != (p.expectedWorkspaceEpoch == null)) return error.InvalidBridgePayload;
        if (p.scope == .closed) {
            control.closeSkillReader(p.reader, epoch);
            return "null";
        }
        if (epoch != control.projectionSecurityEpoch()) return error.InvalidBridgePayload;
        return control.readSkillScope(p.reader, switch (p.scope) {
            .closed => unreachable,
            .personal => .personal,
            .workspace => .{ .project = .{ .workspace_id = try handlers.parseWireId(p.workspaceId.?), .workspace_epoch = try handlers.parseWireId(p.expectedWorkspaceEpoch.?) } },
        }, output);
    }

    fn refreshWorkspaceSkillCatalog(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.WorkspaceIdentity,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const workspace_id = try handlers.parseWireId(parsed.value.workspaceId);
        const expected_epoch = try handlers.parseWireId(
            parsed.value.expectedWorkspaceEpoch,
        );
        const control = try self.requireProductControl();
        control.refreshWorkspaceCatalog(
            workspace_id,
            expected_epoch,
        ) catch |err| {
            if (catalogRefreshRejection(err)) |reason|
                return encodeCatalogRefreshResult(
                    output,
                    false,
                    "workspaceId",
                    workspace_id,
                    reason,
                );
            return err;
        };
        self.notifyCommitted();
        return encodeCatalogRefreshResult(
            output,
            true,
            "workspaceId",
            workspace_id,
            null,
        );
    }

    fn refreshSkillCatalog(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.Empty,
            invocation.request.payload,
        );
        defer parsed.deinit();
        (try self.requireProductControl()).refreshSkillCatalog() catch |err| {
            if (catalogRefreshRejection(err)) |reason|
                return encodeSkillCatalogRefreshResult(output, false, reason);
            return err;
        };
        self.notifyCommitted();
        return encodeSkillCatalogRefreshResult(output, true, null);
    }

    fn setSkillEnabled(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.SkillSetEnabled,
            invocation.request.payload,
        );
        defer parsed.deinit();
        if (parsed.value.skillPolicyKey.len == 0 or
            parsed.value.expectedCatalogRevision.len == 0)
            return error.InvalidBridgePayload;
        const state: product_control.SkillEnablementState =
            if (std.mem.eql(u8, parsed.value.state, "enabled"))
                .enabled
            else if (std.mem.eql(u8, parsed.value.state, "disabled"))
                .disabled
            else if (std.mem.eql(u8, parsed.value.state, "inherit"))
                .inherit
            else
                return error.InvalidBridgePayload;
        const scope: product_control.SkillEnablementScope =
            if (std.mem.eql(u8, parsed.value.scope, "personal")) personal: {
                if (parsed.value.workspaceId != null or
                    parsed.value.expectedWorkspaceEpoch != null or
                    state == .inherit)
                    return error.InvalidBridgePayload;
                break :personal .personal;
            } else if (std.mem.eql(u8, parsed.value.scope, "project")) project: {
                const workspace_id = parsed.value.workspaceId orelse
                    return error.InvalidBridgePayload;
                const workspace_epoch = parsed.value.expectedWorkspaceEpoch orelse
                    return error.InvalidBridgePayload;
                break :project .{ .project = .{
                    .workspace_id = try handlers.parseWireId(workspace_id),
                    .expected_workspace_epoch = try handlers.parseWireId(workspace_epoch),
                } };
            } else return error.InvalidBridgePayload;
        const next_revision = (try self.requireProductControl()).setSkillEnabled(.{
            .scope = scope,
            .skill_policy_key = parsed.value.skillPolicyKey,
            .state = state,
            .expected_catalog_revision = parsed.value.expectedCatalogRevision,
            .expected_selection_revision = try handlers.parseWireId(
                parsed.value.expectedSelectionRevision,
            ),
        }) catch |err| {
            const reason = product_control.skillMutationReason(err) orelse return err;
            return std.fmt.bufPrint(
                output,
                "{{\"applied\":false,\"selectionRevision\":null,\"reason\":\"{s}\"}}",
                .{@tagName(reason)},
            );
        };
        self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"applied\":true,\"selectionRevision\":\"{d}\",\"reason\":null}}",
            .{next_revision},
        );
    }

    fn invalidateSkillPreparation(self: *Dispatcher) void {
        if (self.skill_grants.invalidate()) |preparation| {
            if (self.control) |control| control.discardSkillImport(preparation.id);
        }
    }

    fn chooseSkillImportChecked(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.SkillImportChoice, invocation.request.payload);
        defer parsed.deinit();
        const kind: product_control.SkillImportSourceKind = if (std.mem.eql(u8, parsed.value.kind, "package")) .local_package else if (std.mem.eql(u8, parsed.value.kind, "directory")) .local_directory else return error.InvalidBridgePayload;
        const target = try parseSkillImportTarget(parsed.value.target);
        self.invalidateSkillPreparation();
        try self.beginDialog(invocation, responder, .{ .skill_import = .{ .kind = kind, .target = target } }, .{ .open = .{
            .title = if (kind == .local_package) "Choose a Skill package" else "Choose a Skill folder",
            .filters = if (kind == .local_package) &.{.{ .name = "Skill packages", .extensions = &.{ "skill", "zip" } }} else &.{},
            .allow_directories = kind == .local_directory,
        } });
    }

    fn prepareSkillImport(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.SkillPrepareImport, invocation.request.payload);
        defer parsed.deinit();
        const token = try handlers.parseWireId(parsed.value.previewId);
        const revision = try handlers.parseWireId(parsed.value.preparationRevision);
        const preparation = self.skill_grants.check(token, revision, invocation.source.window_id, self.delivery.connectedGeneration() orelse return error.NoConnection, self.now()) catch return encodeSkillImportRejection(output, .invalid_preview);
        if (parsed.value.target == null) {
            self.invalidateSkillPreparation();
            self.notifyCommitted();
            return "{\"status\":\"cancelled\"}";
        }
        const target = try parseSkillImportTarget(parsed.value.target.?);
        const result = (try self.requireProductControl()).retargetSkillImport(preparation.id, revision, target) catch |err| {
            self.notifyCommitted();
            return encodeSkillImportRejection(output, product_control.skillImportReason(err));
        };
        self.skill_grants.retarget(.{ .id = result.id, .revision = result.revision });
        self.notifyCommitted();
        return encodeSkillImportPreparation(output, token, result) catch {
            self.invalidateSkillPreparation();
            return encodeSkillImportRejection(output, .too_large);
        };
    }

    fn installSkill(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        return commitSkillImport(context, invocation, output, false);
    }

    fn reimportSkill(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        return commitSkillImport(context, invocation, output, true);
    }

    fn commitSkillImport(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8, reimport_only: bool) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.SkillInstall, invocation.request.payload);
        defer parsed.deinit();
        const token = try handlers.parseWireId(parsed.value.previewId);
        const revision = try handlers.parseWireId(parsed.value.preparationRevision);
        const confirmation = std.meta.stringToEnum(product_control.SkillImportEffect, parsed.value.confirmation) orelse return error.InvalidBridgePayload;
        if (reimport_only and confirmation != .update) return error.InvalidBridgePayload;
        const generation = self.delivery.connectedGeneration() orelse return error.NoConnection;
        const preparation = self.skill_grants.check(token, revision, invocation.source.window_id, generation, self.now()) catch return encodeSkillMutationResult(output, false, null, false, "invalid_preview");
        const control = try self.requireProductControl();
        control.preflightSkillImport(preparation.id, revision, confirmation) catch |err| {
            self.notifyCommitted();
            return encodeSkillMutationResult(output, false, null, false, @tagName(product_control.skillImportReason(err)));
        };
        _ = self.skill_grants.consume(token, revision, invocation.source.window_id, generation, self.now()) catch {
            self.invalidateSkillPreparation();
            control.discardSkillImport(preparation.id);
            self.notifyCommitted();
            return encodeSkillMutationResult(output, false, null, false, "invalid_preview");
        };
        const result = control.commitSkillImport(preparation.id, revision, confirmation) catch |err| {
            self.notifyCommitted();
            return encodeSkillMutationResult(output, false, null, false, @tagName(product_control.skillImportReason(err)));
        };
        self.notifyCommitted();
        return encodeSkillMutationResult(output, true, result.install_id, result.verification_pending, null);
    }

    fn uninstallSkill(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return mutateExistingSkill(context, invocation, output, .uninstall);
    }

    fn retrySkill(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return mutateExistingSkill(context, invocation, output, .retry);
    }

    fn uninstallExternalSkill(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        return mutateExistingSkill(context, invocation, output, .uninstall_external);
    }

    const ExistingSkillMutation = enum { uninstall, uninstall_external, retry };

    fn mutateExistingSkill(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
        operation: ExistingSkillMutation,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        const control = try self.requireProductControl();
        const result = switch (operation) {
            .uninstall_external => external: {
                var parsed = try handlers.parsePayload(handlers.ExternalSkillUninstall, invocation.request.payload);
                defer parsed.deinit();
                if (parsed.value.skillId.len == 0 or parsed.value.expectedCatalogRevision.len == 0)
                    return error.InvalidBridgePayload;
                break :external control.uninstallExternalSkill(parsed.value.skillId, parsed.value.expectedCatalogRevision);
            },
            .uninstall, .retry => managed: {
                var parsed = try handlers.parsePayload(handlers.SkillIdentity, invocation.request.payload);
                defer parsed.deinit();
                const install_id = parseSkillInstallId(parsed.value.installId) catch
                    return encodeSkillMutationResult(output, false, null, false, "asset_unavailable");
                break :managed if (operation == .uninstall)
                    control.uninstallSkill(install_id)
                else
                    control.retrySkillVerification(install_id);
            },
        } catch |err| {
            if (product_control.skillMutationReason(err)) |reason| {
                if (product_control.skillMutationMayHaveCommitted(err)) self.notifyCommitted();
                return encodeSkillMutationResult(
                    output,
                    false,
                    null,
                    false,
                    @tagName(reason),
                );
            }
            return err;
        };
        self.notifyCommitted();
        return encodeSkillMutationResult(
            output,
            true,
            result.install_id,
            result.verification_pending,
            null,
        );
    }

    fn exportSkillChecked(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var parsed = try handlers.parsePayload(handlers.SkillIdentity, invocation.request.payload);
        defer parsed.deinit();
        const id = parseSkillInstallId(parsed.value.installId) catch {
            var output: [256]u8 = undefined;
            try responder.success(invocation.request.id, try encodeSkillExportResult(&output, false, null, "asset_unavailable"));
            return;
        };
        try self.beginDialog(invocation, responder, .{ .skill_export = id }, .{ .open = .{ .title = "Export Skill package", .allow_directories = true } });
    }

    fn skillDetail(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.SkillIdentity,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const install_id = parseSkillInstallId(parsed.value.installId) catch
            return encodeSkillDetailUnavailable(output, "asset_unavailable");
        var detail = (try self.requireProductControl()).readSkillDefinition(
            install_id,
        ) catch |err| return encodeSkillDetailUnavailable(
            output,
            @tagName(product_control.skillDetailReason(err)),
        );
        defer detail.deinit();
        return encodeSkillDetail(output, &detail);
    }

    fn cancelMcpInstallation(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.McpInstallationIdentity, invocation.request.payload);
        defer parsed.deinit();
        const revision = try handlers.parseWireId(parsed.value.installationRevision);
        const control = try self.requireProductControl();
        return self.finishMcpMutation(control, output, try control.cancelMcpInstallation(parsed.value.serverId, revision));
    }

    /// The Office card's answer. The continuation's sentence is the
    /// Renderer's, in the interface language; the Host checks it as a sent
    /// message, never its words.
    fn answerOfficeRequest(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        _ = self.delivery.connectedGeneration() orelse return error.NoConnection;
        var parsed = try handlers.parsePayload(handlers.OfficeAnswerRequest, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const run_id = try handlers.parseWireId(parsed.value.runId);
        const action = std.meta.stringToEnum(product_control.Runtime.OfficeAction, parsed.value.action) orelse return error.InvalidBridgePayload;
        if (task_id == 0 or run_id == 0 or (action == .@"continue") != (parsed.value.text != null)) return error.InvalidBridgePayload;
        if (parsed.value.text) |text| if (text.len == 0 or text.len > 1024) return error.InvalidBridgePayload;
        const accepted = try (try self.requireProductControl()).answerOfficeRequest(task_id, run_id, parsed.value.revision, action, parsed.value.text);
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"accepted\":{}}}", .{accepted});
    }

    fn createMcpStdioServer(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.McpCreateStdioServer,
            invocation.request.payload,
            256 * 1024,
        );
        defer parsed.deinit();
        try validateMcpConnectionFields(
            parsed.value.negotiation,
            parsed.value.timeoutMs,
            parsed.value.arguments,
            parsed.value.environmentNames,
        );
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        const outcome = try control.createMcpStdioServer(expected, .{
            .display_name = parsed.value.displayName,
            .negotiation = parsed.value.negotiation,
            .timeout_ms = parsed.value.timeoutMs,
            .command = parsed.value.command,
            .arguments = parsed.value.arguments,
            .cwd = parsed.value.cwd,
            .auth_mode = if (parsed.value.environmentNames.len == 0) .none else .static,
            .environment_names = parsed.value.environmentNames,
        });
        return self.finishMcpCreate(control, output, outcome);
    }

    fn createMcpHttpServer(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (invocation.request.payload.len > 256 * 1024) return error.InvalidBridgePayload;
        var parsed = std.json.parseFromSlice(
            handlers.McpCreateHttpServer,
            std.heap.c_allocator,
            invocation.request.payload,
            .{ .ignore_unknown_fields = false, .allocate = .alloc_always },
        ) catch return error.InvalidBridgePayload;
        defer parsed.deinit();
        defer if (parsed.value.sensitiveEndpoint) std.crypto.secureZero(u8, @constCast(parsed.value.endpoint));
        try validateMcpConnectionFields(
            parsed.value.negotiation,
            parsed.value.timeoutMs,
            &.{},
            parsed.value.headerNames,
        );
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        const outcome = if (std.mem.eql(u8, parsed.value.authMode, "oauth")) oauth: {
            if (parsed.value.headerNames.len != 0) return error.InvalidBridgePayload;
            break :oauth try control.createMcpOauthHttpServer(expected, .{
                .display_name = parsed.value.displayName,
                .negotiation = parsed.value.negotiation,
                .timeout_ms = parsed.value.timeoutMs,
                .url = parsed.value.endpoint,
                .sensitive_endpoint = parsed.value.sensitiveEndpoint,
                .client = try mcpOauthClientPlan(parsed.value.registration),
            });
        } else try control.createMcpHttpServer(expected, .{
            .display_name = parsed.value.displayName,
            .negotiation = parsed.value.negotiation,
            .timeout_ms = parsed.value.timeoutMs,
            .url = parsed.value.endpoint,
            .sensitive_endpoint = parsed.value.sensitiveEndpoint,
            .auth_mode = try mcpStaticAuthMode(
                parsed.value.authMode,
                parsed.value.registration,
                parsed.value.headerNames,
            ),
            .header_names = parsed.value.headerNames,
        });
        return self.finishMcpCreate(control, output, outcome);
    }

    fn beginMcpHttpDraft(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        const id = invocation.request.id;
        if (self.mcp_draft_probe != null) return responder.success(id, "{\"outcome\":\"busy\"}");
        const host = self.mcp_management_host orelse return responder.success(id, "{\"outcome\":\"unavailable\"}");
        var parsed = try handlers.parsePayloadWithLimit(handlers.McpHttpDraft, invocation.request.payload, 32 * 1024);
        defer parsed.deinit();
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        var preparation = (try control.prepareMcpHttpDraft(expected, parsed.value.displayName, parsed.value.endpoint)) orelse
            return responder.success(id, "{\"outcome\":\"rejected\"}");
        defer preparation.deinit();
        self.mcp_draft_probe = PendingReply.init(responder, id);
        errdefer self.mcp_draft_probe = null;
        if (!try host.probe_http_draft_fn(host.context, &preparation, self, mcpHttpDraftFinished))
            self.finishMcpHttpDraft("unavailable");
    }

    fn mcpHttpDraftFinished(context: *anyopaque, result: mcp_configuration.HttpDraftDetection) void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        if (result != .redirected) return self.finishMcpHttpDraft(@tagName(result));
        const control = self.control orelse return self.finishMcpHttpDraft("unavailable");
        if (!control.canPublishMcpDraftRedirect(result.redirected)) return self.finishMcpHttpDraft("failed");
        const pending = self.mcp_draft_probe orelse return;
        var buffer: [32 * 1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        std.json.Stringify.value(.{ .outcome = "redirected", .endpoint = result.redirected }, .{}, &writer) catch |err| {
            // The probe itself is recorded with its result; answering it
            // failed here.
            self.recordCommandFailure(@field(commands.Name, commands.mcp_probe_http_draft), err);
            return self.finishMcpHttpDraft("failed");
        };
        self.mcp_draft_probe = null;
        pending.success(writer.buffered());
    }

    fn finishMcpHttpDraft(self: *Dispatcher, outcome: []const u8) void {
        const pending = self.mcp_draft_probe orelse return;
        self.mcp_draft_probe = null;
        var buffer: [64]u8 = undefined;
        const response = std.fmt.bufPrint(&buffer, "{{\"outcome\":\"{s}\"}}", .{outcome}) catch unreachable;
        pending.success(response);
    }

    fn beginMcpDraftAdd(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        const id = invocation.request.id;
        if (self.mcp_draft_add != null) return responder.success(id, "{\"outcome\":\"busy\"}");
        const host = self.mcp_management_host orelse return responder.success(id, "{\"outcome\":\"unavailable\"}");
        if (invocation.request.payload.len > 128 * 1024) return error.InvalidBridgePayload;
        var parsed = std.json.parseFromSlice(handlers.McpHttpDraftCreate, std.heap.c_allocator, invocation.request.payload, .{ .allocate = .alloc_always, .ignore_unknown_fields = false }) catch return error.InvalidBridgePayload;
        defer parsed.deinit();
        defer for (parsed.value.headers) |header| std.crypto.secureZero(u8, @constCast(header.value));
        const generation = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        var mutation = try control.prepareMcpHttpDraftCreate(generation, parsed.value.displayName, parsed.value.endpoint, parsed.value.headers);
        defer mutation.deinit();
        if (mutation != .prepared) {
            var buffer: [256]u8 = undefined;
            return responder.success(id, try self.finishMcpCreate(control, &buffer, .{ .outcome = .rejected }));
        }
        self.mcp_draft_add = PendingReply.init(responder, id);
        errdefer self.mcp_draft_add = null;
        if (!try host.verify_http_draft_fn(host.context, &mutation, generation, self, mcpDraftAddActive, mcpDraftAddFinished))
            self.cancelMcpDraftAdd();
    }

    fn mcpDraftAddActive(context: *anyopaque) bool {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        return self.mcp_draft_add != null and self.control != null;
    }

    fn mcpDraftAddFinished(context: *anyopaque, result: ?mcp_configuration.CreateResult) void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        const reply = self.mcp_draft_add orelse return;
        self.mcp_draft_add = null;
        const saved = result orelse return reply.success("{\"outcome\":\"failed\"}");
        const control = self.control orelse return reply.success("{\"outcome\":\"unavailable\"}");
        var buffer: [256]u8 = undefined;
        const response = self.finishMcpCreate(control, &buffer, saved) catch |err| {
            self.recordCommandFailure(@field(commands.Name, commands.mcp_verify_add_http_draft), err);
            return reply.success("{\"outcome\":\"unavailable\"}");
        };
        reply.success(response);
    }

    fn cancelMcpDraftAdd(self: *Dispatcher) void {
        const reply = self.mcp_draft_add orelse return;
        self.mcp_draft_add = null;
        reply.success("{\"outcome\":\"unavailable\"}");
    }

    fn updateMcpStdioConnection(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.McpUpdateStdioConnection,
            invocation.request.payload,
            256 * 1024,
        );
        defer parsed.deinit();
        try validateMcpConnectionFields(
            parsed.value.negotiation,
            parsed.value.timeoutMs,
            parsed.value.arguments,
            parsed.value.environmentNames,
        );
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        if (control.mcpServerOperationBusy(parsed.value.serverId))
            return encodeMcpTypedOutcome(output, "busy", null);
        const outcome = try control.updateMcpStdioConnection(expected, .{
            .server_id = parsed.value.serverId,
            .display_name = parsed.value.displayName,
            .negotiation = parsed.value.negotiation,
            .timeout_ms = parsed.value.timeoutMs,
            .command = parsed.value.command,
            .arguments = parsed.value.arguments,
            .cwd = parsed.value.cwd,
            .auth_mode = if (parsed.value.environmentNames.len == 0) .none else .static,
            .environment_names = parsed.value.environmentNames,
        });
        return self.finishMcpMutation(control, output, outcome);
    }

    fn updateMcpHttpConnection(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        if (invocation.request.payload.len > 256 * 1024) return error.InvalidBridgePayload;
        var parsed = std.json.parseFromSlice(
            handlers.McpUpdateHttpConnection,
            std.heap.c_allocator,
            invocation.request.payload,
            .{ .ignore_unknown_fields = false, .allocate = .alloc_always },
        ) catch return error.InvalidBridgePayload;
        defer parsed.deinit();
        defer if (parsed.value.sensitiveEndpoint) std.crypto.secureZero(u8, @constCast(parsed.value.endpoint));
        try validateMcpConnectionFields(
            parsed.value.negotiation,
            parsed.value.timeoutMs,
            &.{},
            parsed.value.headerNames,
        );
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        if (control.mcpServerOperationBusy(parsed.value.serverId))
            return encodeMcpTypedOutcome(output, "busy", null);
        const outcome = if (std.mem.eql(u8, parsed.value.authMode, "oauth")) oauth: {
            if (parsed.value.headerNames.len != 0) return error.InvalidBridgePayload;
            break :oauth try control.updateMcpOauthHttpConnection(expected, .{
                .server_id = parsed.value.serverId,
                .display_name = parsed.value.displayName,
                .negotiation = parsed.value.negotiation,
                .timeout_ms = parsed.value.timeoutMs,
                .url = parsed.value.endpoint,
                .sensitive_endpoint = parsed.value.sensitiveEndpoint,
                .client = try mcpOauthClientPlan(parsed.value.registration),
            });
        } else try control.updateMcpHttpConnection(expected, .{
            .server_id = parsed.value.serverId,
            .display_name = parsed.value.displayName,
            .negotiation = parsed.value.negotiation,
            .timeout_ms = parsed.value.timeoutMs,
            .url = parsed.value.endpoint,
            .sensitive_endpoint = parsed.value.sensitiveEndpoint,
            .auth_mode = try mcpStaticAuthMode(
                parsed.value.authMode,
                parsed.value.registration,
                parsed.value.headerNames,
            ),
            .header_names = parsed.value.headerNames,
        });
        return self.finishMcpMutation(control, output, outcome);
    }

    fn renameMcpServer(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.McpServerRename,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        if (control.mcpServerOperationBusy(parsed.value.serverId))
            return encodeMcpTypedOutcome(output, "busy", null);
        const outcome = try control.renameMcpServer(expected, .{
            .server_id = parsed.value.serverId,
            .display_name = parsed.value.displayName,
        });
        return self.finishMcpMutation(control, output, outcome);
    }

    fn beginMcpApproval(self: *Dispatcher, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.McpServerIdentity, invocation.request.payload);
        defer parsed.deinit();
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        const host = self.mcp_management_host orelse {
            var output: [256]u8 = undefined;
            try responder.success(invocation.request.id, try self.finishMcpHostMutation(control, &output, .capability_unavailable));
            return;
        };
        if (control.mcpServerOperationBusy(parsed.value.serverId)) {
            var output: [256]u8 = undefined;
            try responder.success(invocation.request.id, try encodeMcpTypedOutcome(&output, "busy", null));
            return;
        }
        const server = try self.allocator.dupe(u8, parsed.value.serverId);
        errdefer self.allocator.free(server);
        const entry = try self.reserveDialog(invocation, responder, .{ .mcp_approval = .{ .generation = expected, .server = server } });
        errdefer entry.active = false;
        self.approval_completion = .{ .context = self, .complete_fn = approvalResult };
        switch (try host.begin_approval_fn(host.context, entry.id, expected, server, &self.approval_completion)) {
            .started => |handle| entry.handle = handle,
            .immediate => |outcome| approvalResult(self, entry.id, .{ .outcome = outcome }),
        }
    }
    fn approvalResult(context: *anyopaque, id: u64, result: McpApproval.Result) void {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        self.approvalResultChecked(id, result) catch |err| {
            const entry = self.pendingDialog(id) orelse return;
            const owned = entry.*;
            entry.active = false;
            defer self.releaseDialogInput(owned);
            self.failAsync(owned.command, owned.responder, owned.request[0..owned.request_len], err, null);
        };
    }
    fn approvalResultChecked(self: *Dispatcher, id: u64, result: McpApproval.Result) !void {
        const entry = self.pendingDialog(id) orelse return;
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.delivery.validateConnection(entry.generation, entry.window);
        const input = entry.continuation.mcp_approval;
        const control = try self.requireProductControl();
        const host = self.mcp_management_host orelse return error.HostUnavailable;
        const outcome: McpHostOutcome = switch (result) {
            .failed => |err| return err,
            .outcome => |value| value,
            .confirmed => if (control.mcpServerOperationBusy(input.server)) .rejected else host.map_approval_fn(host.context, try control.approveMcpConnection(input.generation, .{ .server_id = input.server })),
        };
        var output: [256]u8 = undefined;
        const encoded = try self.finishMcpHostMutation(control, &output, outcome);
        const owned = entry.*;
        entry.active = false;
        defer self.releaseDialogInput(owned);
        owned.responder.success(owned.request[0..owned.request_len], encoded) catch {};
    }

    fn captureMcpSecret(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.McpCaptureSecret,
            invocation.request.payload,
            native_sdk.platform.max_credential_secret_bytes * 6 + 8 * 1024,
        );
        defer parsed.deinit();
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        if (control.mcpServerOperationBusy(parsed.value.serverId))
            return encodeMcpTypedOutcome(output, "busy", null);
        const slot: McpSecretSlot = if (std.mem.eql(u8, parsed.value.slot.kind, "stdio_environment"))
            .{ .stdio_environment = parsed.value.slot.name orelse return error.InvalidBridgePayload }
        else if (std.mem.eql(u8, parsed.value.slot.kind, "http_header"))
            .{ .http_header = parsed.value.slot.name orelse return error.InvalidBridgePayload }
        else if (std.mem.eql(u8, parsed.value.slot.kind, "installation_credential"))
            .{ .installation_credential = parsed.value.slot.name orelse return error.InvalidBridgePayload }
        else if (std.mem.eql(u8, parsed.value.slot.kind, "oauth_client_secret") and
            parsed.value.slot.name == null)
            .oauth_client_secret
        else
            return error.InvalidBridgePayload;
        const host = self.mcp_management_host orelse
            return self.finishMcpHostMutation(control, output, .capability_unavailable);
        if (parsed.value.secret.len == 0 or
            parsed.value.secret.len > native_sdk.platform.max_credential_secret_bytes)
            return error.InvalidBridgePayload;
        const outcome = try host.capture_fn(
            host.context,
            expected,
            parsed.value.serverId,
            slot,
            parsed.value.secret,
        );
        return self.finishMcpHostMutation(control, output, outcome);
    }

    fn authorizeMcpOauth(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.McpServerIdentity, invocation.request.payload);
        defer parsed.deinit();
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        if (control.mcpServerOperationBusy(parsed.value.serverId)) return std.fmt.bufPrint(
            output,
            "{{\"outcome\":\"busy\",\"operationId\":null}}",
            .{},
        );
        const host = self.mcp_management_host orelse return std.fmt.bufPrint(
            output,
            "{{\"outcome\":\"capability_unavailable\",\"operationId\":null}}",
            .{},
        );
        return switch (try host.authorize_fn(host.context, expected, parsed.value.serverId)) {
            .started => |operation_id| started: {
                self.notifyCommitted();
                break :started std.fmt.bufPrint(
                    output,
                    "{{\"outcome\":\"started\",\"operationId\":{f}}}",
                    .{std.json.fmt(operation_id, .{})},
                );
            },
            .rejected => std.fmt.bufPrint(output, "{{\"outcome\":\"rejected\",\"operationId\":null}}", .{}),
            .stale_generation => std.fmt.bufPrint(output, "{{\"outcome\":\"stale_generation\",\"operationId\":null}}", .{}),
            .capability_unavailable => std.fmt.bufPrint(output, "{{\"outcome\":\"capability_unavailable\",\"operationId\":null}}", .{}),
        };
    }

    fn cancelMcpAuthorization(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.McpCancelAuthorization,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const host = self.mcp_management_host orelse return std.fmt.bufPrint(
            output,
            "{{\"outcome\":\"capability_unavailable\"}}",
            .{},
        );
        const outcome = host.cancel_fn(host.context, parsed.value.operationId);
        if (outcome == .cancelled or outcome == .saved or
            outcome == .saved_recovery_required or outcome == .indeterminate)
            self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"outcome\":\"{s}\"}}", .{@tagName(outcome)});
    }

    fn setMcpServerEnabled(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.McpServerEnable,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        if (control.mcpServerOperationBusy(parsed.value.serverId))
            return encodeMcpTypedOutcome(output, "busy", null);
        const outcome = try control.setMcpServerEnabled(expected, .{
            .server_id = parsed.value.serverId,
            .enabled = parsed.value.enabled,
        });
        return self.finishMcpMutation(control, output, outcome);
    }

    fn setMcpAllowedTools(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.McpAllowedTools,
            invocation.request.payload,
            256 * 1024,
        );
        defer parsed.deinit();
        try validateMcpToolNames(parsed.value.toolNames);
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        if (control.mcpServerOperationBusy(parsed.value.serverId))
            return encodeMcpTypedOutcome(output, "busy", null);
        const outcome = try control.setMcpAllowedTools(expected, .{
            .server_id = parsed.value.serverId,
            .tools = parsed.value.toolNames,
        });
        return self.finishMcpMutation(control, output, outcome);
    }

    fn removeMcpServer(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.McpServerIdentity,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const control = try self.requireProductControl();
        if (control.mcpServerOperationBusy(parsed.value.serverId))
            return encodeMcpTypedOutcome(output, "busy", null);
        const outcome = try control.removeMcpServer(expected, parsed.value.serverId);
        return self.finishMcpMutation(control, output, outcome);
    }

    fn refreshMcpCatalog(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.Empty, invocation.request.payload);
        defer parsed.deinit();
        const control = try self.requireProductControl();
        control.refreshMcpCatalog() catch |err| {
            const outcome: ?[]const u8 = if (err == error.CatalogLoading)
                "busy"
            else if (err == error.CatalogUnavailable)
                "unavailable"
            else if (err == error.ExecutorShuttingDown)
                "shutting_down"
            else if (err == error.CatalogRequestGenerationExhausted)
                "rejected"
            else if (err == error.McpManagementUnavailable)
                "rejected"
            else
                null;
            if (outcome) |value|
                return std.fmt.bufPrint(output, "{{\"outcome\":\"{s}\"}}", .{value});
            return err;
        };
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"outcome\":\"started\"}}", .{});
    }

    fn testMcpConnection(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.McpServerIdentity,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const expected = try handlers.parseWireId(parsed.value.expectedDesiredGeneration);
        const host = self.mcp_management_host orelse
            return std.fmt.bufPrint(output, "{{\"outcome\":\"unavailable\"}}", .{});
        const outcome = try host.test_fn(host.context, expected, parsed.value.serverId);
        if (outcome == .started) self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"outcome\":\"{s}\"}}", .{@tagName(outcome)});
    }

    fn applyMcpConfiguration(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.McpApplyConfiguration, invocation.request.payload);
        defer parsed.deinit();
        const host = self.mcp_management_host orelse
            return std.fmt.bufPrint(output, "{{\"outcome\":\"unavailable\"}}", .{});
        if (parsed.value.serverId) |id| {
            if (id.len == 0 or id.len > 128) return error.InvalidBridgePayload;
        }
        const intent: mcp_configuration.RuntimeApplyIntent = if (parsed.value.serverId) |id| .{ .retry_server = id } else .retry_all;
        const outcome = try host.apply_fn(host.context, intent);
        if (outcome == .started) self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"outcome\":\"{s}\"}}", .{@tagName(outcome)});
    }

    fn finishMcpCreate(self: *Dispatcher, control: *product_control.Runtime, output: []u8, result: mcp_configuration.CreateResult) ![]const u8 {
        const base = try self.finishMcpMutation(control, output, result.outcome);
        const suffix = if (result.server_id) |id|
            try std.fmt.bufPrint(output[base.len - 1 ..], ",\"serverId\":\"{s}\"}}", .{id})
        else
            try std.fmt.bufPrint(output[base.len - 1 ..], ",\"serverId\":null}}", .{});
        return output[0 .. base.len - 1 + suffix.len];
    }

    fn finishMcpMutation(
        self: *Dispatcher,
        control: *product_control.Runtime,
        output: []u8,
        outcome: mcp_configuration.ManagementOutcome,
    ) ![]const u8 {
        if (outcome == .saved or outcome == .saved_recovery_required)
            self.startMcpConfigurationApplyIfNeeded(control);
        if (outcome != .unchanged and outcome != .stale_generation)
            self.notifyCommitted();
        const inspection = control.inspectMcpDesiredConfiguration();
        const generation: ?u64 = if (outcome == .indeterminate)
            null
        else if (inspection) |value|
            if (value.health == .outcome_unknown)
                null
            else if (value.desired_generation) |current|
                current
            else if (value.health == .ready)
                0
            else
                null
        else
            null;
        if (generation) |current| return std.fmt.bufPrint(
            output,
            "{{\"outcome\":\"{s}\",\"desiredGeneration\":\"{d}\"}}",
            .{ @tagName(outcome), current },
        );
        return std.fmt.bufPrint(
            output,
            "{{\"outcome\":\"{s}\",\"desiredGeneration\":null}}",
            .{@tagName(outcome)},
        );
    }

    fn finishMcpHostMutation(
        self: *Dispatcher,
        control: *product_control.Runtime,
        output: []u8,
        outcome: McpHostOutcome,
    ) ![]const u8 {
        if (outcome == .saved or outcome == .saved_recovery_required)
            self.startMcpConfigurationApplyIfNeeded(control);
        if (outcome == .saved or outcome == .saved_recovery_required or
            outcome == .indeterminate)
            self.notifyCommitted();
        const inspection = control.inspectMcpDesiredConfiguration();
        const generation: ?u64 = if (outcome == .indeterminate)
            null
        else if (inspection) |value|
            if (value.health == .outcome_unknown)
                null
            else
                value.desired_generation orelse if (value.health == .ready) 0 else null
        else
            null;
        return encodeMcpTypedOutcome(output, @tagName(outcome), generation);
    }

    fn startMcpConfigurationApplyIfNeeded(
        self: *Dispatcher,
        control: *product_control.Runtime,
    ) void {
        const inspection = control.inspectMcpDesiredConfiguration() orelse return;
        if (inspection.health != .ready or
            inspection.runtime_alignment != .restart_required)
            return;
        const host = self.mcp_management_host orelse return;
        _ = host.apply_fn(host.context, .automatic) catch return;
    }

    fn encodeMcpTypedOutcome(
        output: []u8,
        outcome: []const u8,
        generation: ?u64,
    ) ![]const u8 {
        if (generation) |value| return std.fmt.bufPrint(
            output,
            "{{\"outcome\":\"{s}\",\"desiredGeneration\":\"{d}\"}}",
            .{ outcome, value },
        );
        return std.fmt.bufPrint(
            output,
            "{{\"outcome\":\"{s}\",\"desiredGeneration\":null}}",
            .{outcome},
        );
    }

    fn mcpStaticAuthMode(
        value: []const u8,
        registration: ?handlers.McpOauthRegistration,
        slot_names: []const []const u8,
    ) !mcp_configuration.StaticAuthMode {
        if (registration != null) return error.InvalidBridgePayload;
        if (std.mem.eql(u8, value, "none")) {
            if (slot_names.len != 0) return error.InvalidBridgePayload;
            return .none;
        }
        if (std.mem.eql(u8, value, "static")) {
            if (slot_names.len == 0) return error.InvalidBridgePayload;
            return .static;
        }
        return error.InvalidBridgePayload;
    }

    fn mcpOauthClientPlan(
        registration: ?handlers.McpOauthRegistration,
    ) !mcp_configuration.OauthClientPlan {
        const value = registration orelse return error.InvalidBridgePayload;
        if (std.mem.eql(u8, value.kind, "automatic")) {
            if (value.clientId != null or value.tokenEndpointAuthMethod != null)
                return error.InvalidBridgePayload;
            return .dynamic_registration;
        }
        if (!std.mem.eql(u8, value.kind, "pre_registered"))
            return error.InvalidBridgePayload;
        const client_id = value.clientId orelse return error.InvalidBridgePayload;
        if (client_id.len == 0) return error.InvalidBridgePayload;
        const method = value.tokenEndpointAuthMethod orelse
            return error.InvalidBridgePayload;
        if (!std.mem.eql(u8, method, "none") and
            !std.mem.eql(u8, method, "client_secret_basic") and
            !std.mem.eql(u8, method, "client_secret_post"))
            return error.InvalidBridgePayload;
        return .{ .pre_registered = .{
            .client_id = client_id,
            .token_endpoint_auth_method = method,
        } };
    }

    fn validateMcpConnectionFields(
        negotiation: []const u8,
        timeout_ms: u32,
        arguments: []const []const u8,
        slot_names: []const []const u8,
    ) !void {
        if ((!std.mem.eql(u8, negotiation, "automatic") and
            !std.mem.eql(u8, negotiation, "modern_only") and
            !std.mem.eql(u8, negotiation, "compat_only")) or timeout_ms == 0 or
            arguments.len > 256 or slot_names.len > 256)
            return error.InvalidBridgePayload;
        for (arguments) |argument| if (argument.len > 4096 or
            !std.unicode.utf8ValidateSlice(argument)) return error.InvalidBridgePayload;
        for (slot_names, 0..) |name, index| {
            if (name.len == 0 or name.len > 256 or !std.unicode.utf8ValidateSlice(name))
                return error.InvalidBridgePayload;
            for (slot_names[0..index]) |previous|
                if (std.ascii.eqlIgnoreCase(previous, name)) return error.InvalidBridgePayload;
        }
    }

    fn validateMcpToolNames(names: []const []const u8) !void {
        if (names.len > 1024) return error.InvalidBridgePayload;
        for (names, 0..) |name, index| {
            if (name.len == 0 or name.len > 256 or !std.unicode.utf8ValidateSlice(name))
                return error.InvalidBridgePayload;
            for (name) |byte| if (byte < 0x20 or byte == 0x7f)
                return error.InvalidBridgePayload;
            for (names[0..index]) |previous|
                if (std.mem.eql(u8, previous, name)) return error.InvalidBridgePayload;
        }
    }

    fn refreshTaskSkillCatalog(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.TaskCatalogRefresh,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const expected_binding_epoch = try handlers.parseWireId(
            parsed.value.expectedBindingEpoch,
        );
        (try self.requireProductControl()).refreshTaskCatalog(
            task_id,
            expected_binding_epoch,
        ) catch |err| {
            if (catalogRefreshRejection(err)) |reason|
                return encodeCatalogRefreshResult(
                    output,
                    false,
                    "taskId",
                    task_id,
                    reason,
                );
            return err;
        };
        self.notifyCommitted();
        return encodeCatalogRefreshResult(
            output,
            true,
            "taskId",
            task_id,
            null,
        );
    }

    fn stopTask(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        _ = self.delivery.connectedGeneration() orelse return error.NoConnection;
        var parsed = try handlers.parseTaskStop(invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId.value);
        if (task_id == 0) return error.InvalidBridgePayload;
        try (try self.requireProductControl()).stopTask(task_id);
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"taskId\":\"{d}\",\"stopRequested\":true}}", .{task_id});
    }

    fn controlGoal(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        _ = self.delivery.connectedGeneration() orelse return error.NoConnection;
        var parsed = try handlers.parseTaskGoalControl(invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId.value);
        if (task_id == 0) return error.InvalidBridgePayload;
        const accepted = (try self.requireProductControl()).controlTaskGoal(task_id, switch (parsed.value.action) {
            .@"resume" => .@"resume",
            .end => .end,
        });
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"taskId\":\"{d}\",\"accepted\":{}}}", .{ task_id, accepted });
    }

    fn cancelTask(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskIdentity, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const run_id = try handlers.parseWireId(parsed.value.runId);
        try (try self.requireProductControl()).cancel(task_id, run_id);
        self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"taskId\":\"{d}\",\"runId\":\"{d}\",\"cancelRequested\":true}}",
            .{ task_id, run_id },
        );
    }

    fn respondUi(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.UiResponseRequest,
            invocation.request.payload,
            256 * 1024,
        );
        defer parsed.deinit();
        const request = parsed.value;
        const task_id = try handlers.parseWireId(request.taskId);
        const run_id = try handlers.parseWireId(request.runId);
        const request_id = try handlers.parseWireId(request.requestId);
        const response = try decodeUiResponse(request);
        try (try self.requireProductControl()).respondUi(task_id, run_id, request_id, response);
        self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"taskId\":\"{d}\",\"runId\":\"{d}\",\"requestId\":\"{d}\",\"answered\":true}}",
            .{ task_id, run_id, request_id },
        );
    }

    fn setTaskProject(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskSetProject, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const project_id = if (parsed.value.projectId) |id| try handlers.parseWireId(id) else null;
        if (task_id == 0 or project_id == 0) return error.InvalidBridgeId;
        const control = try self.requireProductControl();
        control.setTaskProject(task_id, project_id) catch |err| {
            const reason: []const u8 = switch (err) {
                error.UnknownTask => "task_missing",
                error.ProjectUnavailable => "project_unavailable",
                error.ExecutorShuttingDown => "shutting_down",
                error.TaskReadOnly, error.TaskBusy, error.TaskClosing => "task_unavailable",
                else => return err,
            };
            return std.fmt.bufPrint(output, "{{\"applied\":false,\"taskId\":\"{d}\",\"projectId\":null,\"reason\":\"{s}\"}}", .{ task_id, reason });
        };
        self.notifyCommitted();
        var project_buffer: [32]u8 = undefined;
        const project = if (try control.taskProjectId(task_id)) |id| try std.fmt.bufPrint(&project_buffer, "\"{d}\"", .{id}) else "null";
        return std.fmt.bufPrint(output, "{{\"applied\":true,\"taskId\":\"{d}\",\"projectId\":{s},\"reason\":null}}", .{ task_id, project });
    }

    fn setTaskPinned(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskSetPinned, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        if (task_id == 0) return error.InvalidBridgeId;
        const control = try self.requireProductControl();
        control.setTaskPinned(task_id, parsed.value.pinned) catch |err| {
            const reason: []const u8 = switch (err) {
                error.UnknownTask => "task_missing",
                error.ExecutorShuttingDown => "shutting_down",
                error.TaskReadOnly, error.TaskBusy, error.TaskClosing => "task_unavailable",
                else => return err,
            };
            return std.fmt.bufPrint(output, "{{\"applied\":false,\"taskId\":\"{d}\",\"pinned\":null,\"reason\":\"{s}\"}}", .{ task_id, reason });
        };
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"applied\":true,\"taskId\":\"{d}\",\"pinned\":{},\"reason\":null}}", .{ task_id, try control.taskPinned(task_id) });
    }

    fn renameTask(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskRename, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        try (try self.requireProductControl()).renameTask(task_id, parsed.value.title);
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"taskId\":\"{d}\",\"renamed\":true}}", .{task_id});
    }

    fn archiveTask(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskArchive, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        // A shared Task follows its copy, in a later view.
        try (try self.requireProductControl()).setTaskArchived(task_id, parsed.value.archived);
        self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"taskId\":\"{d}\",\"archived\":{}}}",
            .{ task_id, parsed.value.archived },
        );
    }

    fn markTaskCompletionSeen(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskIdentity, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const run_id = try handlers.parseWireId(parsed.value.runId);
        if (task_id == 0 or run_id == 0) return error.InvalidBridgeId;
        const marked = (try self.requireProductControl()).markTaskCompletionSeen(task_id, run_id);
        if (marked) self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"taskId\":\"{d}\",\"runId\":\"{d}\",\"marked\":{}}}",
            .{ task_id, run_id, marked },
        );
    }

    fn watchSharedTasks(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(handlers.SharedAttention, invocation.request.payload, 8 * 1024);
        defer parsed.deinit();
        const screen: ?u64 = if (parsed.value.taskId) |text| try handlers.parseWireId(text) else null;
        if (screen == 0) return error.InvalidBridgeId;
        var rows: [handlers.max_shared_rows]u64 = undefined;
        if (parsed.value.rows.len > rows.len) return error.InvalidBridgePayload;
        for (parsed.value.rows, rows[0..parsed.value.rows.len]) |text, *row| {
            row.* = try handlers.parseWireId(text);
            if (row.* == 0) return error.InvalidBridgeId;
        }
        const control = try self.requireProductControl();
        const revision = control.revision;
        try control.watchShared(screen, rows[0..parsed.value.rows.len]);
        if (control.revision != revision) self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"watching\":true}}", .{});
    }

    fn actOnSharedTask(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.SharedTaskAction, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        if (task_id == 0) return error.InvalidBridgeId;
        const accepted = (try self.requireProductControl()).actOnShared(task_id, switch (parsed.value.action) {
            .take_over => .take_over,
            .confirm => .confirm,
            .cancel => .cancel,
            .retry => .retry,
            .open_from_copy => .open_from_copy,
            .dismiss => .dismiss,
        });
        if (accepted) self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"taskId\":\"{d}\",\"accepted\":{}}}", .{ task_id, accepted });
    }

    fn deleteTask(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskDelete, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        try (try self.requireProductControl()).deleteTask(task_id);
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"taskId\":\"{d}\",\"deleting\":true}}", .{task_id});
    }

    fn retrySharedDeletion(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskDelete, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        try (try self.requireProductControl()).retrySharedDeletion(task_id);
        self.notifyCommitted();
        return std.fmt.bufPrint(output, "{{\"taskId\":\"{d}\",\"retried\":true}}", .{task_id});
    }

    fn keepTaskUnshared(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(handlers.TaskDelete, invocation.request.payload);
        defer parsed.deinit();
        const task_id = try handlers.parseWireId(parsed.value.taskId);
        const kept = (try self.requireProductControl()).keepTaskUnshared(task_id);
        // One that is refused may have found why, which the next view says.
        self.notifyCommitted();
        try kept;
        return std.fmt.bufPrint(output, "{{\"taskId\":\"{d}\",\"kept\":true}}", .{task_id});
    }

    fn recoverTaskHistory(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.PersistenceRecovery,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const expected_revision = try handlers.parseWireId(
            parsed.value.expectedRevision,
        );
        const outcome = (try self.requireProductControl()).recoverTaskHistory(
            expected_revision,
        );
        self.notifyCommitted();
        return encodePersistenceRecoveryOutcome(output, outcome);
    }

    fn createScheduledTask(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.ScheduledTaskMutation,
            invocation.request.payload,
            128 * 1024,
        );
        defer parsed.deinit();
        const instruction = try handlers.parseScheduledTaskInstruction(
            parsed.value.input,
        );
        const definition = try scheduledTaskDefinition(
            parsed.value.title,
            parsed.value.modelSelection,
            parsed.value.reasoningEffort,
            parsed.value.approvalMode,
            instruction,
            parsed.value.recurrence,
        );
        const control = try self.requireProductControl();
        const scheduled_task_id = try control.createScheduledTask(definition);
        const epoch = try control.scheduledTaskEpoch(scheduled_task_id);
        self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"scheduledTaskId\":\"{d}\",\"epoch\":\"{d}\",\"accepted\":true}}",
            .{ scheduled_task_id, epoch },
        );
    }

    fn updateScheduledTask(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayloadWithLimit(
            handlers.ScheduledTaskUpdate,
            invocation.request.payload,
            128 * 1024,
        );
        defer parsed.deinit();
        const instruction = try handlers.parseScheduledTaskInstruction(
            parsed.value.input,
        );
        const scheduled_task_id =
            try handlers.parseWireId(parsed.value.scheduledTaskId);
        const expected_epoch = try handlers.parseWireId(parsed.value.expectedEpoch);
        const definition = try scheduledTaskDefinition(
            parsed.value.title,
            parsed.value.modelSelection,
            parsed.value.reasoningEffort,
            parsed.value.approvalMode,
            instruction,
            parsed.value.recurrence,
        );
        const control = try self.requireProductControl();
        try control.updateScheduledTask(
            scheduled_task_id,
            expected_epoch,
            definition,
        );
        const epoch = try control.scheduledTaskEpoch(scheduled_task_id);
        self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"scheduledTaskId\":\"{d}\",\"epoch\":\"{d}\",\"accepted\":true}}",
            .{ scheduled_task_id, epoch },
        );
    }

    fn setScheduledTaskEnabled(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.ScheduledTaskEnable,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const id = try handlers.parseWireId(parsed.value.scheduledTaskId);
        const epoch = try handlers.parseWireId(parsed.value.expectedEpoch);
        const control = try self.requireProductControl();
        const enabled = try control.setScheduledTaskEnabled(id, epoch, parsed.value.enabled);
        const next_epoch = try control.scheduledTaskEpoch(id);
        self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"scheduledTaskId\":\"{d}\",\"epoch\":\"{d}\",\"enabled\":{}}}",
            .{ id, next_epoch, enabled },
        );
    }

    fn runScheduledTaskNow(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.ScheduledTaskIdentity,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const id = try handlers.parseWireId(parsed.value.scheduledTaskId);
        const epoch = try handlers.parseWireId(parsed.value.expectedEpoch);
        const control = try self.requireProductControl();
        const task_id = try control.runScheduledTaskNow(
            id,
            epoch,
        );
        self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"scheduledTaskId\":\"{d}\",\"taskId\":\"{d}\",\"accepted\":true}}",
            .{ id, task_id },
        );
    }

    fn deleteScheduledTask(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.ScheduledTaskIdentity,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const id = try handlers.parseWireId(parsed.value.scheduledTaskId);
        const epoch = try handlers.parseWireId(parsed.value.expectedEpoch);
        const control = try self.requireProductControl();
        try control.deleteScheduledTask(id, epoch);
        self.notifyCommitted();
        return std.fmt.bufPrint(
            output,
            "{{\"scheduledTaskId\":\"{d}\",\"deleted\":true}}",
            .{id},
        );
    }

    fn recoverScheduledTaskStore(
        context: *anyopaque,
        invocation: native_sdk.bridge.Invocation,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Dispatcher = @ptrCast(@alignCast(context));
        var callback = try self.callbacks.enter();
        defer callback.deinit();
        try self.requireWindow(invocation.source.window_id);
        var parsed = try handlers.parsePayload(
            handlers.PersistenceRecovery,
            invocation.request.payload,
        );
        defer parsed.deinit();
        const expected_revision = try handlers.parseWireId(
            parsed.value.expectedRevision,
        );
        const outcome = (try self.requireProductControl()).recoverScheduledTaskStore(
            expected_revision,
        );
        self.notifyCommitted();
        return encodePersistenceRecoveryOutcome(output, outcome);
    }

    fn encodePersistenceRecoveryOutcome(
        output: []u8,
        outcome: product_control.PersistenceRecoveryOutcome,
    ) ![]const u8 {
        return std.fmt.bufPrint(
            output,
            "{{\"outcome\":\"{s}\"}}",
            .{@tagName(outcome)},
        );
    }

    fn requireWindow(self: *const Dispatcher, window_id: native_sdk.platform.WindowId) !void {
        _ = try self.delivery.requireWindow(window_id);
    }

    fn requireBootstrapWindow(
        self: *const Dispatcher,
        window_id: native_sdk.platform.WindowId,
    ) !void {
        if (window_id == 0 or window_id != self.bootstrap_window_id)
            return error.EventWindowMismatch;
    }

    fn requireManagementAuthority(
        self: *const Dispatcher,
        window_id: native_sdk.platform.WindowId,
    ) !void {
        try self.requireWindow(window_id);
        if (!self.platform.on_main_thread_fn(self.platform.context))
            return error.InvalidBridgeThread;
    }

    fn requireProductControl(self: *Dispatcher) !*product_control.Runtime {
        return self.control orelse error.RuntimeUnavailable;
    }

    fn notifyCommitted(self: *Dispatcher) void {
        self.platform.wake_fn(self.platform.context) catch |err| {
            if (self.log_sink) |sink| sink.record(.@"error", .@"bridge.wake_schedule_failed", .{ .origin = log.Origin.internal, .@"error" = err });
        };
    }

    fn now(self: *const Dispatcher) u64 {
        return self.platform.now_fn(self.platform.context);
    }

    fn transport(self: *Dispatcher) product_delivery.Transport {
        return .{
            .context = self,
            .emit_fn = emitProductEvent,
            .start_timer_fn = startProductTimer,
            .cancel_timer_fn = cancelProductTimer,
        };
    }

    fn emitProductEvent(
        context: ?*anyopaque,
        window_id: native_sdk.platform.WindowId,
        name: []const u8,
        detail: []const u8,
    ) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context.?));
        return self.platform.emit_fn(self.platform.context, window_id, name, detail);
    }

    fn startProductTimer(
        context: ?*anyopaque,
        timer_id: u64,
        interval_ns: u64,
        repeats: bool,
    ) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context.?));
        return self.platform.start_timer_fn(
            self.platform.context,
            timer_id,
            interval_ns,
            repeats,
        );
    }

    fn cancelProductTimer(context: ?*anyopaque, timer_id: u64) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(context.?));
        return self.platform.cancel_timer_fn(self.platform.context, timer_id);
    }

    const ViewWriteContext = struct {
        control: *product_control.Runtime,
        request: product_control.ViewRequest,
    };

    fn writeSnapshot(context: ?*anyopaque, output: []u8) anyerror!product_delivery.SnapshotStart {
        const view: *const ViewWriteContext = @ptrCast(@alignCast(context.?));
        const read = try view.control.writeSnapshot(output, view.request);
        return .{ .read_id = read.id, .bytes = read.bytes, .scratch_bytes = read.scratch_bytes };
    }
    fn continueSnapshot(context: ?*anyopaque, read_id: u64, output: []u8) anyerror!product_delivery.SnapshotStart {
        const control: *product_control.Runtime = @ptrCast(@alignCast(context.?));
        const read = try control.continueSnapshot(read_id, output);
        return .{ .read_id = read.id, .bytes = read.bytes, .scratch_bytes = read.scratch_bytes };
    }
    fn materializeSnapshot(context: ?*anyopaque, read_id: u64, output: []u8, offset: usize, length: usize) anyerror!void {
        const control: *product_control.Runtime = @ptrCast(@alignCast(context.?));
        try control.writeSnapshotRange(read_id, output, offset, length);
    }
};

fn encodeAccountResult(
    output: []u8,
    result: account_contract.AccountCommandResult,
) ![]const u8 {
    if (result.accepted != (result.error_code == .none) or
        (!result.accepted and result.attempt_id != null) or
        result.attempt_id == 0)
        return error.InvalidAccountCommandResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print(
        "{{\"accepted\":{},\"errorCode\":\"{s}\",\"attemptId\":",
        .{ result.accepted, @tagName(result.error_code) },
    ) catch return error.NoSpaceLeft;
    if (result.attempt_id) |attempt_id|
        writer.print("\"{d}\"", .{attempt_id}) catch
            return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeExecutionResult(
    output: []u8,
    result: models_contract.CommandResult,
) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    writer.print(
        "{{\"accepted\":{},\"errorCode\":\"{s}\",\"attemptId\":null}}",
        .{ result.accepted, executionErrorCode(result) },
    ) catch return error.NoSpaceLeft;
    return writer.buffered();
}

/// A provider create's receipt: the Execution command result, the source an
/// accepted create committed (null otherwise), and the security epoch the
/// projection is in once Control has published the command.
fn encodeProviderCreateResult(
    output: []u8,
    result: models_contract.CommandResult,
    security_epoch: u64,
) ![]const u8 {
    if (result.accepted != (result.created != null) or security_epoch == 0)
        return error.InvalidModelsCommandResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print(
        "{{\"accepted\":{},\"errorCode\":\"{s}\",\"attemptId\":null,\"provider\":",
        .{ result.accepted, executionErrorCode(result) },
    ) catch return error.NoSpaceLeft;
    if (result.created) |*created| {
        writer.writeAll("{\"id\":") catch return error.NoSpaceLeft;
        std.json.Stringify.value(created.id(), .{}, &writer) catch return error.NoSpaceLeft;
        writer.print(
            ",\"providerRevision\":\"{d}\",\"sourceGeneration\":\"{d}\",\"catalogGeneration\":\"{d}\"}}",
            .{ created.provider_revision, created.source_generation, created.catalog_generation },
        ) catch return error.NoSpaceLeft;
    } else writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.print(",\"securityEpoch\":\"{d}\"}}", .{security_epoch}) catch
        return error.NoSpaceLeft;
    return writer.buffered();
}

fn executionErrorCode(result: models_contract.CommandResult) []const u8 {
    return if (result.accepted)
        "none"
    else switch (result.error_code.?) {
        .authorization_unavailable => "authorization_unavailable",
        .catalog_unavailable => "catalog_unavailable",
        .invalid_provider => "custom_provider_invalid",
        .provider_not_found => "custom_provider_not_found",
        .generation_mismatch => "generation_mismatch",
        .model_not_found => "no_models",
        .capacity, .local_resource_exhausted => "local_resource_exhausted",
        .persistence_unavailable => "custom_provider_persistence_unavailable",
        .capture_unavailable => "custom_provider_capture_unavailable",
        .test_unavailable => "custom_model_test_unavailable",
        .credential_write_failed => "credential_store_write_failed",
        .operation_in_progress => "operation_in_progress",
        .user_cancelled => "user_cancelled",
    };
}

/// Some public commands deliver domain outcomes through the SDK's
/// handler_failed envelope. Classify those at the boundary that owns the mapping.
fn commandFailureOrigin(name: commands.Name, err: anyerror) ?log.Origin {
    switch (err) {
        error.BridgeStopping, error.ExecutorShuttingDown, error.DialogCancelled => return null,
        error.AccessDenied,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        error.DiskQuota,
        error.FileNotFound,
        error.NotDir,
        error.SymLinkLoop,
        error.NameTooLong,
        error.DeviceBusy,
        error.InputOutput,
        error.SystemResources,
        => return .environment,
        else => {},
    }
    return switch (name) {
        @field(commands.Name, commands.run_scheduled_task_now) => switch (err) {
            error.TaskBusy,
            error.ExecutionUnavailable,
            error.ExecutionGenerationMismatch,
            error.ModelSelectionChanged,
            error.BindingEpochMismatch,
            error.BridgeCallbackCapacity,
            error.ScheduledOccurrenceCapacity,
            error.TaskCapacity,
            error.WorkspaceCapacity,
            error.SessionCapacity,
            error.RunCapacity,
            error.WorkspaceUnavailable,
            error.InvalidWorkspace,
            error.UnknownWorkspace,
            error.WorkspaceIdentityUntrusted,
            error.WorkspaceRemovalInProgress,
            error.ScheduledTaskPersistenceUnavailable,
            error.TaskPersistenceUnavailable,
            error.ScheduledTaskEpochMismatch,
            error.UnknownScheduledTask,
            error.ScheduledTaskNeedsAttention,
            => null,
            // The Host clock the schedule reads was not there: the run the
            // person asked for could not start.
            error.ScheduleTimerUnavailable => .environment,
            else => .internal,
        },
        // Product records a Task deletion that failed, with where it stopped
        // and why; these are the names the command answers it with.
        @field(commands.Name, commands.delete_task) => switch (err) {
            error.TaskPersistenceFailed, error.TaskPersistenceOutcomeUnknown => null,
            else => .internal,
        },
        @field(commands.Name, commands.feedback_stage) => switch (err) {
            // A session too large to send is the person's own.
            error.FeedbackTooLarge => null,
            // The Renderer named a key or an offset the Host did not give it.
            else => .internal,
        },
        @field(commands.Name, commands.choose_workspace), @field(commands.Name, commands.add_project) => switch (err) {
            error.WorkspaceDirectoryCapacity, error.WorkspaceCapacity, error.ProjectionCapacity, error.WorkspaceRemovalInProgress => null,
            // Product maps an inaccessible or disappeared selection to InvalidWorkspace.
            error.InvalidWorkspace, error.DirectoryUnavailable, error.DialogFailed => .environment,
            else => .internal,
        },
        @field(commands.Name, commands.update_scheduled_task), @field(commands.Name, commands.delete_scheduled_task), @field(commands.Name, commands.set_scheduled_task_enabled) => switch (err) {
            error.ScheduledTaskEpochMismatch, error.UnknownScheduledTask, error.ScheduledTaskNeedsAttention => null,
            // A schedule the person wrote that does not validate.
            error.InvalidSchedule, error.InvalidScheduledTaskInput => .user,
            else => .internal,
        },
        @field(commands.Name, commands.create_scheduled_task) => switch (err) {
            error.InvalidSchedule, error.InvalidScheduledTaskInput => .user,
            else => .internal,
        },
        // The Task or Run the person acted on has ended or moved on.
        @field(commands.Name, commands.stop), @field(commands.Name, commands.cancel), @field(commands.Name, commands.interrupt_with_input) => switch (err) {
            error.UnknownTask, error.TaskClosing, error.NoSuchRun => null,
            else => .internal,
        },
        @field(commands.Name, commands.respond_ui) => switch (err) {
            // The request was answered, withdrawn or replaced meanwhile.
            error.UnknownTask, error.TaskClosing, error.NoSuchRun, error.NoPendingUiRequest, error.StaleUiResponse => null,
            else => .internal,
        },
        @field(commands.Name, commands.cancel_compact) => switch (err) {
            error.UnknownTask, error.NoSuchCompact => null,
            else => .internal,
        },
        // Without a reason of their own, these still answer the request:
        // a restore or a renewal under way, history whose last write is
        // not known yet, or a Session still closing or none free.
        @field(commands.Name, commands.run), @field(commands.Name, commands.restore_task) => switch (err) {
            error.RestoreBusy,
            error.TaskPersistenceOutcomeUnknown,
            error.RecoveryUnavailable,
            error.SessionReleasing,
            error.SessionCapacity,
            error.TaskClosing,
            => null,
            else => .internal,
        },
        @field(commands.Name, commands.cancel_attachment_add) => switch (err) {
            // The add is between steps; the Renderer asks again.
            error.AttachmentCancelBusy => null,
            else => .internal,
        },
        // Attachments records a staged file it could not remove where the
        // removal failed.
        @field(commands.Name, commands.release_attachment), @field(commands.Name, commands.cancel_attachment_receive), @field(commands.Name, commands.finish_attachment_receive) => switch (err) {
            error.CleanupFailed => null,
            else => .internal,
        },
        @field(commands.Name, commands.choose_automatic_workspace_root), @field(commands.Name, commands.reset_automatic_workspace_root), @field(commands.Name, commands.retry_automatic_workspace_root) => switch (err) {
            // Another change of the root came first.
            error.AutomaticWorkspaceRootGenerationMismatch => null,
            else => .internal,
        },
        @field(commands.Name, commands.preview_file), @field(commands.Name, commands.describe_file), @field(commands.Name, commands.list_directory), @field(commands.Name, commands.media_preview), @field(commands.Name, commands.media_thumbnail) => switch (err) {
            // A preview released or replaced before its open arrived.
            error.StalePreviewRequest => null,
            else => .internal,
        },
        @field(commands.Name, commands.window_chrome_refresh), @field(commands.Name, commands.window_chrome_control), @field(commands.Name, commands.window_chrome_disconnect) => switch (err) {
            // The page asked for a document the window has since replaced.
            error.StaleWindowChromeDocument => null,
            else => .internal,
        },
        @field(commands.Name, commands.read_run_process), @field(commands.Name, commands.read_shared_messages) => switch (err) {
            // Read before the first projection was published.
            error.InvalidViewRequest => null,
            else => .internal,
        },
        @field(commands.Name, commands.snapshot) => switch (err) {
            // Read before the first projection was published, or while what it
            // reads was replaced: the Renderer reads again.
            error.InvalidViewRequest, error.StaleSnapshot => null,
            else => .internal,
        },
        @field(commands.Name, commands.identity_legacy_credentials), @field(commands.Name, commands.settings_describe), @field(commands.Name, commands.config_recovery_describe), @field(commands.Name, commands.read_global_instructions) => switch (err) {
            // A reloaded page asks once before it connects again.
            error.NoConnection => null,
            else => .internal,
        },
        else => .internal,
    };
}

fn catalogRefreshRejection(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.WorkspaceEpochMismatch => "workspace_changed",
        error.BindingEpochMismatch => "binding_changed",
        error.UnknownWorkspace, error.WorkspaceUnavailable, error.WorkspaceIdentityUntrusted => "workspace_unavailable",
        error.UnknownTask, error.TaskClosing => "task_unavailable",
        error.WorkspaceRemovalInProgress => "workspace_removing",
        error.TaskBusy => "task_busy",
        error.CatalogLoading => "catalog_loading",
        error.CatalogUnavailable => "catalog_unavailable",
        error.CatalogRequestGenerationExhausted,
        error.ProjectionCapacity,
        error.QueueFull,
        => "capacity_reached",
        error.ExecutorShuttingDown => "shutting_down",
        else => null,
    };
}

fn parseSkillImportTarget(value: handlers.SkillImportTarget) !product_control.SkillImportTarget {
    if (std.mem.eql(u8, value.kind, "reimport")) {
        if (value.workspaceId != null or value.expectedWorkspaceEpoch != null or value.installId == null) return error.InvalidBridgePayload;
        return .{ .reimport = try parseSkillInstallId(value.installId.?) };
    }
    if (value.installId != null) return error.InvalidBridgePayload;
    return .{ .scope = try parseSkillScope(value.kind, value.workspaceId, value.expectedWorkspaceEpoch) };
}

fn encodeSkillImportRejection(output: []u8, reason: skill_runtime.ImportReason) ![]const u8 {
    return std.fmt.bufPrint(output, "{{\"status\":\"rejected\",\"reason\":\"{s}\"}}", .{@tagName(reason)});
}

fn encodeSkillImportPreparation(output: []u8, token: u64, preparation: product_control.SkillImportPreparation) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"status\":\"prepared\",\"previewId\":\"{d}\",\"operationId\":\"{d}\",\"preparationRevision\":\"{d}\",\"sourceKind\":\"{s}\",\"effect\":\"{s}\",\"installId\":", .{ token, preparation.id, preparation.revision, @tagName(preparation.source_kind), @tagName(preparation.effect) }) catch return error.NoSpaceLeft;
    if (preparation.install_id) |id| {
        const hex = std.fmt.bytesToHex(id, .lower);
        writer.print("\"{s}\"", .{&hex}) catch return error.NoSpaceLeft;
    } else writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"scope\":") catch return error.NoSpaceLeft;
    try writeSkillImportScope(&writer, preparation.scope);
    inline for (.{ .{ "invocationName", preparation.invocation_name }, .{ "displayName", preparation.invocation_name }, .{ "description", preparation.description }, .{ "definition", preparation.definition } }) |field| {
        writer.print(",\"{s}\":", .{field[0]}) catch return error.NoSpaceLeft;
        std.json.Stringify.value(field[1], .{}, &writer) catch return error.NoSpaceLeft;
    }
    writer.print(",\"fileCount\":{d},\"totalBytes\":{d},\"blocker\":", .{ preparation.file_count, preparation.total_bytes }) catch return error.NoSpaceLeft;
    if (preparation.blocker) |reason| writer.print("\"{s}\"", .{@tagName(reason)}) catch return error.NoSpaceLeft else writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn writeSkillImportScope(writer: *std.Io.Writer, scope: skill_management.Scope) !void {
    switch (scope) {
        .personal => try writer.writeAll("{\"kind\":\"personal\",\"workspaceId\":null,\"workspaceEpoch\":null}"),
        .project => |project| try writer.print("{{\"kind\":\"project\",\"workspaceId\":\"{d}\",\"workspaceEpoch\":\"{d}\"}}", .{ project.workspace_id, project.workspace_epoch }),
    }
}

fn parseSkillScope(
    kind: []const u8,
    workspace_id: ?[]const u8,
    workspace_epoch: ?[]const u8,
) !skill_management.Scope {
    if (std.mem.eql(u8, kind, "personal")) {
        if (workspace_id != null or workspace_epoch != null)
            return error.InvalidBridgePayload;
        return .personal;
    }
    if (!std.mem.eql(u8, kind, "project") or
        workspace_id == null or workspace_epoch == null)
        return error.InvalidBridgePayload;
    return .{ .project = .{
        .workspace_id = try handlers.parseWireId(workspace_id.?),
        .workspace_epoch = try handlers.parseWireId(workspace_epoch.?),
    } };
}

fn parseSkillInstallId(value: []const u8) !skill_management.InstallId {
    if (value.len != @sizeOf(skill_management.InstallId) * 2)
        return error.InvalidBridgePayload;
    var result: skill_management.InstallId = undefined;
    _ = std.fmt.hexToBytes(&result, value) catch
        return error.InvalidBridgePayload;
    return result;
}

fn validSessionBlocker(accepted: bool, reason: ?[]const u8, task_id: ?u64) bool {
    const failed = if (reason) |value| std.mem.eql(u8, value, "session_close_failed") else false;
    return if (failed) !accepted and task_id != null and task_id.? != 0 else task_id == null;
}

/// An accepted Task may have no MCP authority yet: one that shares its
/// conversation gets its Session with its first message, and one from before a
/// restart with its next. Null says that nothing is known, as the Task's view
/// does.
fn encodeTaskCreateResult(
    output: []u8,
    accepted: bool,
    task_id: ?u64,
    binding_epoch: ?u64,
    mcp_authority: ?product_control.TaskMcpAuthority,
    reason: ?[]const u8,
    blocking_task_id: ?u64,
    project_id: ?u64,
) ![]const u8 {
    const valid = if (accepted)
        task_id != null and task_id.? != 0 and
            binding_epoch != null and binding_epoch.? != 0 and reason == null
    else
        project_id == null and task_id == null and binding_epoch == null and
            mcp_authority == null and reason != null;
    if (!valid)
        return error.InvalidTaskCreateResult;
    if (!validSessionBlocker(accepted, reason, blocking_task_id)) return error.InvalidSessionPressureResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"accepted\":{},\"taskId\":", .{accepted}) catch
        return error.NoSpaceLeft;
    if (task_id) |value|
        writer.print("\"{d}\"", .{value}) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"projectId\":") catch return error.NoSpaceLeft;
    if (project_id) |value| writer.print("\"{d}\"", .{value}) catch return error.NoSpaceLeft else writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"bindingEpoch\":") catch return error.NoSpaceLeft;
    if (binding_epoch) |value|
        writer.print("\"{d}\"", .{value}) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"mcpAuthority\":") catch return error.NoSpaceLeft;
    if (mcp_authority) |authority| switch (authority) {
        .ready_with_selection => writer.writeAll(
            "{\"kind\":\"ready\",\"selection\":\"selected\"}",
        ) catch return error.NoSpaceLeft,
        .ready_without_selection => writer.writeAll(
            "{\"kind\":\"ready\",\"selection\":\"none\"}",
        ) catch return error.NoSpaceLeft,
        .unavailable => writer.writeAll(
            "{\"kind\":\"unavailable\",\"selection\":null}",
        ) catch return error.NoSpaceLeft,
    } else writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"reason\":") catch return error.NoSpaceLeft;
    if (reason) |value|
        std.json.Stringify.value(value, .{}, &writer) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    if (blocking_task_id) |id| writer.print(",\"blockingTaskId\":\"{d}\"", .{id}) catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn scheduledTaskDefinition(
    title: []const u8,
    selection: ?handlers.NewTaskModelSelection,
    reasoning_effort: ?models_contract.ReasoningEffort,
    approval_mode_wire: []const u8,
    instruction: []const u8,
    recurrence_value: std.json.Value,
) !product_control.ScheduledTaskDefinitionInput {
    const timing = try handlers.parseScheduledTaskRecurrence(recurrence_value);
    return .{
        .title = title,
        .model_selection = if (selection) |value| .{
            .target = .{ .source_id = value.targetModelRef.sourceId, .model_id = value.targetModelRef.modelId },
            .expected_source_generation = try handlers.parseWireId(value.expectedSourceGeneration),
            .expected_catalog_generation = try handlers.parseWireId(value.expectedCatalogGeneration),
        } else null,
        .reasoning_effort = if (reasoning_effort) |effort| .{ .picked = effort } else .unsaid,
        .approval_mode = handlers.approvalMode(approval_mode_wire) orelse
            return error.InvalidBridgePayload,
        .input = instruction,
        .recurrence = if (timing == .absolute) timing.absolute else null,
        .local_recurrence = if (timing == .local) timing.local else null,
    };
}

/// `{ taskId, operationId, <done>, reason }`: what an insert or withdraw
/// command did with a queued message, and why not when it did nothing.
fn encodeQueuedInputResult(output: []u8, task_id: u64, operation_id: []const u8, done: []const u8, reason: ?[]const u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    try writer.print("{{\"taskId\":\"{d}\",\"operationId\":", .{task_id});
    try std.json.Stringify.value(operation_id, .{}, &writer);
    try writer.print(",\"{s}\":{},\"reason\":", .{ done, reason == null });
    if (reason) |value| try writer.print("\"{s}\"", .{value}) else try writer.writeAll("null");
    try writer.writeByte('}');
    return writer.buffered();
}

fn encodeSendInputResult(output: []u8, control: *const product_control.Runtime, result: product_control.SendInputResult) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    try control.writeSendInputResult(&writer, result);
    return writer.buffered();
}

fn encodeTaskRunResult(
    output: []u8,
    accepted: bool,
    task_id: u64,
    run_id: ?u64,
    reason: ?[]const u8,
) ![]const u8 {
    const valid = task_id != 0 and if (accepted)
        run_id != null and run_id.? != 0 and reason == null
    else
        run_id == null and reason != null;
    if (!valid)
        return error.InvalidTaskRunResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"accepted\":{},\"taskId\":\"{d}\",\"runId\":", .{
        accepted,
        task_id,
    }) catch return error.NoSpaceLeft;
    if (run_id) |value|
        writer.print("\"{d}\"", .{value}) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"reason\":") catch return error.NoSpaceLeft;
    if (reason) |value|
        std.json.Stringify.value(value, .{}, &writer) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeTaskApprovalModeResult(output: []u8, task_id: u64, revision: ?u64, reason: ?[]const u8) ![]const u8 {
    if (task_id == 0 or (revision != null) == (reason != null) or (revision != null and revision.? == 0))
        return error.InvalidTaskApprovalModeResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"accepted\":{},\"taskId\":\"{d}\",\"approvalRevision\":", .{ revision != null, task_id }) catch return error.NoSpaceLeft;
    if (revision) |value| writer.print("\"{d}\"", .{value}) catch return error.NoSpaceLeft else writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"reason\":") catch return error.NoSpaceLeft;
    if (reason) |value| std.json.Stringify.value(value, .{}, &writer) catch return error.NoSpaceLeft else writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn interruptReason(outcome: product_control.Runtime.InterruptOutcome) ?[]const u8 {
    return switch (outcome) {
        .accepted => null,
        .blocked => |blocker| @tagName(blocker),
        .run_changed => "run_changed",
        .history_unconfirmed => "history_unconfirmed",
        .task_unavailable => "task_unavailable",
    };
}

fn encodeEffortResult(output: []u8, task_id: u64, reason: ?[]const u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"accepted\":{},\"taskId\":\"{d}\",\"reason\":", .{ reason == null, task_id }) catch return error.NoSpaceLeft;
    std.json.Stringify.value(reason, .{}, &writer) catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeTaskModelSelectionResult(
    output: []u8,
    accepted: bool,
    task_id: u64,
    revision: ?u64,
    reason: ?[]const u8,
) ![]const u8 {
    const valid = task_id != 0 and if (accepted)
        revision != null and revision.? != 0 and reason == null
    else
        revision == null and reason != null;
    if (!valid) return error.InvalidTaskModelSelectionResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"accepted\":{},\"taskId\":\"{d}\",\"selectionRevision\":", .{
        accepted,
        task_id,
    }) catch return error.NoSpaceLeft;
    if (revision) |value|
        writer.print("\"{d}\"", .{value}) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"reason\":") catch return error.NoSpaceLeft;
    if (reason) |value|
        std.json.Stringify.value(value, .{}, &writer) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeTaskCompactResult(
    output: []u8,
    accepted: bool,
    task_id: u64,
    operation_id: ?u64,
    reason: ?[]const u8,
) ![]const u8 {
    const valid = task_id != 0 and if (accepted)
        operation_id != null and operation_id.? != 0 and reason == null
    else
        operation_id == null and reason != null;
    if (!valid) return error.InvalidTaskCompactResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"accepted\":{},\"taskId\":\"{d}\",\"operationId\":", .{
        accepted,
        task_id,
    }) catch return error.NoSpaceLeft;
    if (operation_id) |value|
        writer.print("\"{d}\"", .{value}) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"reason\":") catch return error.NoSpaceLeft;
    if (reason) |value|
        std.json.Stringify.value(value, .{}, &writer) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeTaskRestoreResult(
    output: []u8,
    accepted: bool,
    task_id: u64,
    attempt_id: ?u64,
    reason: ?[]const u8,
    blocking_task_id: ?u64,
) ![]const u8 {
    const valid = task_id != 0 and if (accepted)
        attempt_id != null and attempt_id.? != 0 and reason == null
    else
        attempt_id == null and reason != null;
    if (!valid) return error.InvalidTaskRestoreResult;
    if (!validSessionBlocker(accepted, reason, blocking_task_id)) return error.InvalidSessionPressureResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"accepted\":{},\"taskId\":\"{d}\",\"attemptId\":", .{
        accepted,
        task_id,
    }) catch return error.NoSpaceLeft;
    if (attempt_id) |value|
        writer.print("\"{d}\"", .{value}) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"reason\":") catch return error.NoSpaceLeft;
    if (reason) |value|
        std.json.Stringify.value(value, .{}, &writer) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    if (blocking_task_id) |id| writer.print(",\"blockingTaskId\":\"{d}\"", .{id}) catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeCatalogRefreshResult(
    output: []u8,
    accepted: bool,
    identity_name: []const u8,
    identity: u64,
    reason: ?[]const u8,
) ![]const u8 {
    if (identity == 0 or accepted != (reason == null))
        return error.InvalidCatalogRefreshResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"accepted\":{},\"{s}\":\"{d}\",\"reason\":", .{
        accepted,
        identity_name,
        identity,
    }) catch return error.NoSpaceLeft;
    if (reason) |value|
        std.json.Stringify.value(value, .{}, &writer) catch
            return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeSkillCatalogRefreshResult(
    output: []u8,
    accepted: bool,
    reason: ?[]const u8,
) ![]const u8 {
    if (accepted != (reason == null))
        return error.InvalidCatalogRefreshResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"accepted\":{},\"reason\":", .{accepted}) catch
        return error.NoSpaceLeft;
    if (reason) |value|
        std.json.Stringify.value(value, .{}, &writer) catch
            return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeSkillMutationResult(
    output: []u8,
    accepted: bool,
    install_id: ?skill_management.InstallId,
    verification_pending: bool,
    reason: ?[]const u8,
) ![]const u8 {
    const valid = if (accepted)
        install_id != null and reason == null
    else
        install_id == null and !verification_pending and reason != null;
    if (!valid) return error.InvalidSkillMutationResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"accepted\":{},\"installId\":", .{accepted}) catch
        return error.NoSpaceLeft;
    if (install_id) |value| {
        const hex = std.fmt.bytesToHex(value, .lower);
        writer.print("\"{s}\"", .{&hex}) catch return error.NoSpaceLeft;
    } else writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.print(",\"verificationPending\":{},\"reason\":", .{verification_pending}) catch
        return error.NoSpaceLeft;
    if (reason) |value|
        std.json.Stringify.value(value, .{}, &writer) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeSkillExportResult(
    output: []u8,
    exported: bool,
    file_name: ?[]const u8,
    reason: ?[]const u8,
) ![]const u8 {
    if (exported != (file_name != null and reason == null))
        return error.InvalidSkillExportResult;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"exported\":{},\"fileName\":", .{exported}) catch
        return error.NoSpaceLeft;
    if (file_name) |value|
        std.json.Stringify.value(value, .{}, &writer) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeAll(",\"reason\":") catch return error.NoSpaceLeft;
    if (reason) |value|
        std.json.Stringify.value(value, .{}, &writer) catch return error.NoSpaceLeft
    else
        writer.writeAll("null") catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeSkillDetail(output: []u8, detail: *const skill_runtime.Preview) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    writer.writeAll("{\"available\":true,\"definition\":") catch return error.NoSpaceLeft;
    std.json.Stringify.value(detail.authorBody(), .{}, &writer) catch return error.NoSpaceLeft;
    writer.print(",\"fileCount\":{d},\"totalBytes\":{d},\"reason\":null}}", .{
        detail.file_count,
        detail.total_bytes,
    }) catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn encodeSkillDetailUnavailable(output: []u8, reason: []const u8) ![]const u8 {
    if (reason.len == 0) return error.InvalidSkillDetailResult;
    var writer = std.Io.Writer.fixed(output);
    writer.writeAll("{\"available\":false,\"definition\":null,\"fileCount\":0,\"totalBytes\":0,\"reason\":") catch
        return error.NoSpaceLeft;
    std.json.Stringify.value(reason, .{}, &writer) catch return error.NoSpaceLeft;
    writer.writeByte('}') catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn decodeUiResponse(request: handlers.UiResponseRequest) !product_control.UiResponse {
    if (std.mem.eql(u8, request.kind, "permission")) {
        if (request.permission == null) return error.InvalidUiResponse;
        const choice = handlers.permissionChoice(request.permission.?) orelse
            return error.InvalidUiResponse;
        return .{ .permission = switch (choice) {
            .allow_once => .allow_once,
            .allow_session => .allow_session,
            .deny_once => .deny_once,
            .deny_session => .deny_session,
        } };
    }
    return error.InvalidUiResponse;
}

test "MCP Bridge create rejection shares the strict Renderer receipt fixture" {
    const Host = struct {
        fn wake(_: ?*anyopaque) !void {}
    };
    // This boundary only needs the management inspection and notification port.
    var control: product_control.Runtime = undefined;
    control.mcp = null;
    var boundary: Dispatcher = undefined;
    boundary.platform.context = null;
    boundary.platform.wake_fn = Host.wake;
    var output: [256]u8 = undefined;
    const result = try boundary.finishMcpCreate(&control, &output, .{ .outcome = .rejected });
    try std.testing.expectEqualStrings(std.mem.trim(u8, @embedFile("testdata/mcp-create-rejected.json"), "\r\n"), result);
}

test "MCP Bridge keeps OAuth client authentication explicit and bounded" {
    try std.testing.expectError(
        error.InvalidBridgePayload,
        Dispatcher.mcpOauthClientPlan(.{
            .kind = "automatic",
            .clientId = "renderer-must-not-supply-this",
        }),
    );
    try std.testing.expectError(
        error.InvalidBridgePayload,
        Dispatcher.mcpOauthClientPlan(.{
            .kind = "pre_registered",
            .clientId = "client-1",
        }),
    );
    try std.testing.expectError(
        error.InvalidBridgePayload,
        Dispatcher.mcpOauthClientPlan(.{
            .kind = "pre_registered",
            .clientId = "client-1",
            .tokenEndpointAuthMethod = "guess",
        }),
    );
    const basic = try Dispatcher.mcpOauthClientPlan(.{
        .kind = "pre_registered",
        .clientId = "client-1",
        .tokenEndpointAuthMethod = "client_secret_basic",
    });
    switch (basic) {
        .pre_registered => |client| {
            try std.testing.expectEqualStrings("client-1", client.client_id);
            try std.testing.expectEqualStrings(
                "client_secret_basic",
                client.token_endpoint_auth_method,
            );
        },
        .dynamic_registration => return error.TestUnexpectedResult,
    }
    try std.testing.expectError(
        error.InvalidBridgePayload,
        Dispatcher.validateMcpConnectionFields(
            "automatic",
            30_000,
            &.{},
            &.{ "Authorization", "authorization" },
        ),
    );
}

test "permission command ingress accepts AgentCore Session choices" {
    const allow_once = try decodeUiResponse(.{
        .taskId = "1",
        .runId = "2",
        .requestId = "3",
        .kind = "permission",
        .permission = "allow_once",
    });
    try std.testing.expectEqual(
        product_control.PermissionChoice.allow_once,
        allow_once.permission,
    );

    const allow_session = try decodeUiResponse(.{
        .taskId = "1",
        .runId = "2",
        .requestId = "3",
        .kind = "permission",
        .permission = "allow_session",
    });
    try std.testing.expectEqual(
        product_control.PermissionChoice.allow_session,
        allow_session.permission,
    );

    const deny_once = try decodeUiResponse(.{
        .taskId = "1",
        .runId = "2",
        .requestId = "3",
        .kind = "permission",
        .permission = "deny_once",
    });
    try std.testing.expectEqual(
        product_control.PermissionChoice.deny_once,
        deny_once.permission,
    );

    const deny_session = try decodeUiResponse(.{
        .taskId = "1",
        .runId = "2",
        .requestId = "3",
        .kind = "permission",
        .permission = "deny_session",
    });
    try std.testing.expectEqual(
        product_control.PermissionChoice.deny_session,
        deny_session.permission,
    );

    for ([_][]const u8{
        "full_access",
    }) |permission| {
        try std.testing.expectError(error.InvalidUiResponse, decodeUiResponse(.{
            .taskId = "1",
            .runId = "2",
            .requestId = "3",
            .kind = "permission",
            .permission = permission,
        }));
    }
}

test "attachment media commands bind the draft grant to this connection and window" {
    const Host = struct {
        fn wake(_: ?*anyopaque) !void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, bytes: []u8) bool {
            @memset(bytes, 9);
            return true;
        }
    };
    const Capture = struct {
        response: ?[]u8 = null,
        calls: usize = 0,
        control: *product_control.Runtime,
        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.response) |old| std.testing.allocator.free(old);
            self.response = try std.testing.allocator.dupe(u8, bytes);
            self.calls += 1;
        }
        fn deinit(self: *@This()) void {
            if (self.response) |bytes| std.testing.allocator.free(bytes);
        }
        fn invoke(self: *@This(), native: native_sdk.bridge.Dispatcher, command: []const u8, payload: []const u8) !void {
            const handler = native.async_registry.find(command).?;
            const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = "media-test", .command = command, .payload = payload }, .source = source }, .{ .context = self, .source = source, .respond_fn = receive });
        }
        fn wait(self: *@This(), boundary: *Dispatcher, count: usize) !void {
            for (0..5000) |_| {
                self.control.drainFilePreviewCompletions(boundary.filePreviewSink());
                if (self.calls >= count) return;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            return error.PreviewDidNotComplete;
        }
    };
    const jpeg = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00" ++ "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var store = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, root);
    defer store.deinit();
    var copies: product_control.TestSupport.PreviewCopyDirectory = undefined;
    try copies.init();
    defer copies.deinit();
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.attachmentMediaFixture(control, &store);
    defer control.deinit();
    product_control.TestSupport.setPreviewCopies(control, copies.copies());
    var boundary = try Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer boundary.deinit();
    boundary.setPreviewAddresses("https://native-sdk-app.localhost/preview/");
    _ = try boundary.delivery.connect(3, boundary.transport());
    const native = boundary.register(@import("policy.zig").product(.release));

    var staged: [1]product_control.AttachmentDescriptor = undefined;
    const ready = try control.stageAttachments(&.{.{ .display_name = "shot.jpg", .bytes = jpeg }}, &staged);
    var issued: [1]attachment_grant.Issued = undefined;
    const grants = try boundary.attachment_grants.issueBatch(1, 3, &.{ready[0].id}, &issued, null, Host.random);
    // An issued token is borrowed from the grant table, so keep an owned copy:
    // this test still formats requests after the grant is consumed.
    var token_storage: [attachment_grant.token_text_bytes]u8 = undefined;
    @memcpy(&token_storage, grants[0].token);
    const token: []const u8 = &token_storage;

    // The thumbnail tier is asynchronous like the viewer tier and shares its
    // preview ids; an attachment's chip is answered within the request.
    var thumbs: Capture = .{ .control = control };
    defer thumbs.deinit();
    const Answer = struct {
        fn of(capture: *Capture) !std.json.Parsed(std.json.Value) {
            return std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
        }
        fn state(capture: *Capture) ![]const u8 {
            var parsed = try of(capture);
            defer parsed.deinit();
            const result = parsed.value.object.get("result") orelse return "rejected";
            const value = result.object.get("state").?.string;
            inline for (.{ "ready", "missing", "error", "unsupported" }) |name| if (std.mem.eql(u8, value, name)) return name;
            return error.TestUnexpectedResult;
        }
        fn foreign(native_value: native_sdk.bridge.Dispatcher, capture: *Capture, payload_text: []const u8) !void {
            const handler = native_value.async_registry.find(commands.media_thumbnail).?;
            const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 4 };
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = "thumb", .command = commands.media_thumbnail, .payload = payload_text }, .source = source }, .{ .context = capture, .source = source, .respond_fn = Capture.receive });
        }
    };
    try std.testing.expect(native.registry.find(commands.media_thumbnail) == null);
    const payload = try std.fmt.allocPrint(std.testing.allocator, "{{\"generation\":\"1\",\"previewId\":\"10\",\"target\":{{\"kind\":\"draftAttachment\",\"token\":\"{s}\"}}}}", .{token});
    defer std.testing.allocator.free(payload);
    try Answer.foreign(native, &thumbs, payload);
    try std.testing.expectEqualStrings("rejected", try Answer.state(&thumbs));
    const before = thumbs.calls;
    try thumbs.invoke(native, commands.media_thumbnail, "{\"generation\":\"1\",\"previewId\":\"11\",\"target\":{\"kind\":\"draftAttachment\",\"token\":\"" ++ "b" ** 48 ++ "\"}}");
    try std.testing.expectEqual(before + 1, thumbs.calls);
    try std.testing.expectEqualStrings("missing", try Answer.state(&thumbs));
    const draft_payload = try std.fmt.allocPrint(std.testing.allocator, "{{\"generation\":\"1\",\"previewId\":\"12\",\"target\":{{\"kind\":\"draftAttachment\",\"token\":\"{s}\"}}}}", .{token});
    defer std.testing.allocator.free(draft_payload);
    try thumbs.invoke(native, commands.media_thumbnail, draft_payload);
    {
        var decoded_result = try Answer.of(&thumbs);
        defer decoded_result.deinit();
        const result = decoded_result.value.object.get("result").?.object;
        const item = result.get("thumbnail").?.object;
        try std.testing.expectEqualStrings("ready", result.get("state").?.string);
        try std.testing.expectEqualStrings("image/png", item.get("mediaType").?.string);
        try std.testing.expectEqual(@as(i64, 3), item.get("width").?.integer);
        try std.testing.expectEqual(@as(i64, 2), item.get("height").?.integer);
        // A chip's derivative does not record the original's size.
        try std.testing.expect(item.get("sourceWidth").? == .null and item.get("sourceHeight").? == .null);
        const encoded = item.get("dataBase64").?.string;
        const decoded = try std.testing.allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
        defer std.testing.allocator.free(decoded);
        try std.base64.standard.Decoder.decode(decoded, encoded);
        // The chip receives the derived PNG, never the staged original's identity.
        try std.testing.expect(std.mem.startsWith(u8, decoded, "\x89PNG\r\n\x1a\n"));
    }
    // An id at or below the last one seen is a request already released.
    try thumbs.invoke(native, commands.media_thumbnail, draft_payload);
    try std.testing.expectEqualStrings("rejected", try Answer.state(&thumbs));

    // An unregistered kind or a malformed token fails closed.
    for ([_][]const u8{
        "{\"generation\":\"1\",\"previewId\":\"20\",\"target\":{\"kind\":\"inputAttachment\",\"token\":\"" ++ "a" ** 48 ++ "\"}}",
        "{\"generation\":\"1\",\"previewId\":\"21\",\"target\":{\"kind\":\"draftAttachment\",\"token\":\"nothex\"}}",
        "{\"generation\":\"1\",\"previewId\":\"22\",\"target\":{\"kind\":\"messageAttachment\",\"taskId\":\"0\",\"message\":{\"kind\":\"run\",\"runId\":\"7\"},\"index\":0}}",
        "{\"generation\":\"1\",\"previewId\":\"23\",\"target\":{\"kind\":\"messageAttachment\",\"taskId\":\"3\",\"message\":{\"kind\":\"submission\",\"operationId\":\"\"},\"index\":0}}",
    }) |invalid| {
        try thumbs.invoke(native, commands.media_thumbnail, invalid);
        try std.testing.expectEqualStrings("rejected", try Answer.state(&thumbs));
    }

    // A Task-owned target needs no grant: the Bridge proves the shape and the
    // window, and Product answers for the message. This Task's message has no
    // image attachment, so it is an ordinary missing state rather than an
    // error, and another window cannot ask at all.
    try thumbs.invoke(native, commands.media_thumbnail, "{\"generation\":\"1\",\"previewId\":\"30\",\"target\":{\"kind\":\"messageAttachment\",\"taskId\":\"3\",\"message\":{\"kind\":\"run\",\"runId\":\"7\"},\"index\":0}}");
    try std.testing.expectEqualStrings("missing", try Answer.state(&thumbs));
    try Answer.foreign(native, &thumbs, "{\"generation\":\"1\",\"previewId\":\"31\",\"target\":{\"kind\":\"messageAttachment\",\"taskId\":\"3\",\"message\":{\"kind\":\"run\",\"runId\":\"7\"},\"index\":0}}");
    try std.testing.expectEqualStrings("rejected", try Answer.state(&thumbs));

    // The viewer tier shares the File Preview address and release.
    var opened: Capture = .{ .control = control };
    defer opened.deinit();
    const preview_payload = try std.fmt.allocPrint(std.testing.allocator, "{{\"generation\":\"1\",\"previewId\":\"40\",\"target\":{{\"kind\":\"draftAttachment\",\"token\":\"{s}\"}}}}", .{token});
    defer std.testing.allocator.free(preview_payload);
    try opened.invoke(native, commands.media_preview, preview_payload);
    try opened.wait(&boundary, 1);
    var response = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, opened.response.?, .{});
    defer response.deinit();
    const image = response.value.object.get("result").?.object.get("image").?.object;
    try std.testing.expectEqualStrings("image/jpeg", image.get("mediaType").?.string);
    // Within the WebView limits the viewer gets the original itself.
    try std.testing.expect(image.get("original").? == .null);
    const address = image.get("address").?.string;
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const copy = boundary.previewCopy(3, address[address.len - 48 ..], &path).?;
    try std.testing.expectEqualStrings("image/jpeg", copy.media_type);
    const original = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, copy.path, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(original);
    try std.testing.expectEqualStrings(jpeg, original);
    var released: Capture = .{ .control = control };
    defer released.deinit();
    try released.invoke(native, commands.release_preview, "{\"generation\":\"1\",\"previewId\":\"40\"}");
    try std.testing.expect(!control.hasFilePreviews());

    // A consumed grant takes both tiers with it: the draft no longer owns it.
    boundary.attachment_grants.consume(&.{token}, 1, 3);
    const consumed_payload = try std.fmt.allocPrint(std.testing.allocator, "{{\"generation\":\"1\",\"previewId\":\"41\",\"target\":{{\"kind\":\"draftAttachment\",\"token\":\"{s}\"}}}}", .{token});
    defer std.testing.allocator.free(consumed_payload);
    try thumbs.invoke(native, commands.media_thumbnail, consumed_payload);
    try std.testing.expectEqualStrings("missing", try Answer.state(&thumbs));
    const retry_payload = try std.fmt.allocPrint(std.testing.allocator, "{{\"generation\":\"1\",\"previewId\":\"42\",\"target\":{{\"kind\":\"draftAttachment\",\"token\":\"{s}\"}}}}", .{token});
    defer std.testing.allocator.free(retry_payload);
    try opened.invoke(native, commands.media_preview, retry_payload);
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "\"state\":\"missing\"") != null);
    try std.testing.expect(control.releaseAttachment(ready[0].id));
}

test "file preview addresses name one copy for the window that asked, until it is released or the answer is lost" {
    const Host = struct {
        var next: u8 = 1;
        fn wake(_: ?*anyopaque) !void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, bytes: []u8) bool {
            @memset(bytes, next);
            next += 1;
            return true;
        }
    };
    const Capture = struct {
        response: ?[]u8 = null,
        lose: bool = false,
        calls: usize = 0,

        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            if (self.lose) return error.WindowNotFound;
            if (self.response) |old| std.testing.allocator.free(old);
            self.response = try std.testing.allocator.dupe(u8, bytes);
        }
        fn open(self: *@This(), native: native_sdk.bridge.Dispatcher, boundary: *Dispatcher, id: []const u8) !void {
            const handler = native.async_registry.find(commands.preview_file).?;
            const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
            var payload: [256]u8 = undefined;
            const before = self.calls;
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = "open", .command = commands.preview_file, .payload = try std.fmt.bufPrint(&payload, "{{\"generation\":\"1\",\"previewId\":\"{s}\",\"target\":{{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"7\",\"fileReferenceId\":\"file-3-1-1-1\"}}}}", .{id}) }, .source = source }, .{ .context = self, .source = source, .respond_fn = receive });
            for (0..5000) |_| {
                boundary.control.?.drainFilePreviewCompletions(boundary.filePreviewSink());
                if (self.calls != before) return;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            return error.PreviewDidNotComplete;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const jpeg = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00" ++ "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "image.jpg", .data = jpeg });
    var copies: product_control.TestSupport.PreviewCopyDirectory = undefined;
    try copies.init();
    defer copies.deinit();
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.filePreviewFixture(control, root);
    defer control.deinit();
    product_control.TestSupport.setPreviewCopies(control, copies.copies());
    var boundary = try Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer boundary.deinit();
    _ = try boundary.delivery.connect(3, boundary.transport());
    const native = boundary.register(@import("policy.zig").product(.release));
    var opened: Capture = .{};
    defer if (opened.response) |bytes| std.testing.allocator.free(bytes);

    // Where nobody answers for an address, none is given and nothing kept.
    try opened.open(native, &boundary, "1");
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "image.jpg") == null);
    try std.testing.expectEqual(@as(usize, 0), try copies.count());
    boundary.setPreviewAddresses("zero://app/preview/");

    try opened.open(native, &boundary, "2");
    var answer = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, opened.response.?, .{});
    defer answer.deinit();
    const image = answer.value.object.get("result").?.object.get("image").?.object;
    try std.testing.expectEqual(@as(usize, 16), image.get("version").?.string.len);
    const address = image.get("address").?.string;
    try std.testing.expect(std.mem.startsWith(u8, address, "zero://app/preview/"));
    const token = address["zero://app/preview/".len..];
    try std.testing.expectEqual(@as(usize, 48), token.len);
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const copy = boundary.previewCopy(3, token, &path).?;
    try std.testing.expectEqualStrings("image/jpeg", copy.media_type);
    // Another window's page, another token and a longer one name nothing.
    try std.testing.expect(boundary.previewCopy(4, token, &path) == null);
    try std.testing.expect(boundary.previewCopy(3, "0" ** 48, &path) == null);
    try std.testing.expect(boundary.previewCopy(3, address, &path) == null);
    try std.testing.expect(boundary.previewCopy(3, token, &path) != null);

    // The answer that never reached the interface gives its copy back.
    opened.lose = true;
    try opened.open(native, &boundary, "3");
    opened.lose = false;
    try std.testing.expectEqual(@as(usize, 1), try copies.count());

    // A new connection ends every address of the last one.
    _ = try boundary.delivery.connect(3, boundary.transport());
    try std.testing.expect(boundary.previewCopy(3, token, &path) == null);
    boundary.settleFilePreviewsForShutdown();
    try std.testing.expectEqual(@as(usize, 0), try copies.count());
}

test "file preview native grants bind authority and cancellation and expire without trapping capacity" {
    const Host = struct {
        fn wake(_: ?*anyopaque) !void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, bytes: []u8) bool {
            @memset(bytes, 7);
            return true;
        }
    };
    const Capture = struct {
        response: ?[]u8 = null,
        calls: usize = 0,
        control: *product_control.Runtime,
        released_check: bool = false,
        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.released_check and std.mem.indexOf(u8, bytes, "\"released\":true") != null)
                try std.testing.expect(!self.control.hasFilePreviews());
            if (self.response) |old| std.testing.allocator.free(old);
            self.response = try std.testing.allocator.dupe(u8, bytes);
            self.calls += 1;
        }
        fn deinit(self: *@This()) void {
            if (self.response) |bytes| std.testing.allocator.free(bytes);
        }
        fn invoke(self: *@This(), native: native_sdk.bridge.Dispatcher, command: []const u8, payload: []const u8) !void {
            const handler = native.async_registry.find(command).?;
            const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = "preview-test", .command = command, .payload = payload }, .source = source }, .{ .context = self, .source = source, .respond_fn = receive });
        }
        fn wait(self: *@This(), boundary: *Dispatcher, count: usize) !void {
            for (0..5000) |_| {
                self.control.drainFilePreviewCompletions(boundary.filePreviewSink());
                if (self.calls >= count) return;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            return error.PreviewDidNotComplete;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const jpeg = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00" ++ "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "image.jpg", .data = jpeg });
    var copies: product_control.TestSupport.PreviewCopyDirectory = undefined;
    try copies.init();
    defer copies.deinit();
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.filePreviewFixture(control, root);
    defer control.deinit();
    product_control.TestSupport.setPreviewCopies(control, copies.copies());
    var boundary = try Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer boundary.deinit();
    boundary.setPreviewAddresses("https://native-sdk-app.localhost/preview/");
    _ = try boundary.delivery.connect(3, boundary.transport());
    const native = boundary.register(@import("policy.zig").product(.release));
    var opened: Capture = .{ .control = control };
    defer opened.deinit();
    var released: Capture = .{ .control = control, .released_check = true };
    defer released.deinit();
    try released.invoke(native, commands.release_preview, "{\"generation\":\"1\",\"previewId\":\"1\"}");
    // A preview released before its open is answered, and is not a failure;
    // a request the Bridge cannot read is recorded.
    var records: log.testing.Records = .{ .only = .@"bridge.command_failed" };
    boundary.log_sink = records.sink();
    try opened.invoke(native, commands.preview_file, "{\"generation\":\"1\",\"previewId\":\"1\",\"target\":{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"7\",\"fileReferenceId\":\"file-3-1-1-1\"}}");
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "\"state\":\"error\"") != null);
    try std.testing.expectEqual(@as(usize, 0), records.count);
    var malformed: Capture = .{ .control = control };
    defer malformed.deinit();
    try malformed.invoke(native, commands.preview_file, "{}");
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"bridge.command_failed", .@"error", .{ .origin = "internal", .command = commands.preview_file, .@"error" = "InvalidBridgePayload" });
    boundary.log_sink = null;
    try std.testing.expect(!control.hasFilePreviews());
    try opened.invoke(native, commands.preview_file, "{\"generation\":\"1\",\"previewId\":\"2\",\"target\":{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"7\",\"fileReferenceId\":\"file-3-1-1-1\"}}");
    try opened.wait(&boundary, 2);
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "\"image\"") != null);
    try released.invoke(native, commands.release_preview, "{\"generation\":\"1\",\"previewId\":\"2\"}");
    try std.testing.expect(!control.hasFilePreviews());
    try opened.invoke(native, commands.preview_file, "{\"generation\":\"1\",\"previewId\":\"3\",\"target\":{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"7\",\"fileReferenceId\":\"file-3-1-1-1\"}}");
    try released.invoke(native, commands.release_preview, "{\"generation\":\"1\",\"previewId\":\"3\"}");
    try opened.wait(&boundary, 3);
    try std.testing.expectEqual(@as(usize, 3), released.calls);
    try std.testing.expect(!control.hasFilePreviews());
    try opened.invoke(native, commands.preview_file, "{\"generation\":\"1\",\"previewId\":\"4\",\"target\":{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"7\",\"fileReferenceId\":\"file-3-1-1-1\"}}");
    try opened.wait(&boundary, 4);
    product_control.TestSupport.expirePreview(control, boundary.preview_grants[0].?.media.id);
    try std.testing.expect(boundary.onTimer(preview_timer_id));
    try std.testing.expect(!control.hasFilePreviews());
    for (boundary.preview_grants) |entry| try std.testing.expect(entry == null);
    try opened.invoke(native, commands.preview_file, "{\"generation\":\"1\",\"previewId\":\"5\",\"target\":{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"7\",\"fileReferenceId\":\"file-3-1-1-1\"}}");
    try opened.wait(&boundary, 5);
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "\"image\"") != null);
    boundary.breakConnection();
    try std.testing.expect(!control.hasFilePreviews());
    _ = try boundary.delivery.connect(3, boundary.transport());
    try opened.invoke(native, commands.preview_file, "{\"generation\":\"2\",\"previewId\":\"6\",\"target\":{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"7\",\"fileReferenceId\":\"file-3-1-1-1\"}}");
    try opened.wait(&boundary, 6);
    try opened.invoke(native, commands.list_directory, "{\"generation\":\"2\",\"previewId\":\"7\",\"taskId\":\"3\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"\"}");
    try opened.wait(&boundary, 7);
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "\"entries\":[{\"name\":\"image.jpg\",\"kind\":\"file\"}]") != null);
    try opened.invoke(native, commands.preview_file, "{\"generation\":\"2\",\"previewId\":\"8\",\"target\":{\"kind\":\"workspace\",\"taskId\":\"3\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"image.jpg\"}}");
    try opened.wait(&boundary, 8);
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "\"image\"") != null);
    try released.invoke(native, commands.release_preview, "{\"generation\":\"2\",\"previewId\":\"8\"}");
    // A description shares the id space and the lane, and holds no grant: the
    // one still open here is the preview before it.
    try released.invoke(native, commands.release_preview, "{\"generation\":\"2\",\"previewId\":\"6\"}");
    try std.testing.expect(!control.hasFilePreviews());
    const describe = "{\"generation\":\"2\",\"previewId\":\"10\",\"target\":{\"kind\":\"workspace\",\"taskId\":\"3\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"image.jpg\"}}";
    try opened.invoke(native, commands.describe_file, describe);
    try opened.wait(&boundary, 9);
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "\"file\":{\"kind\":\"image\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "token") == null and std.mem.indexOf(u8, opened.response.?, "image.jpg") == null);
    try std.testing.expect(!control.hasFilePreviews());
    for (boundary.preview_grants) |entry| try std.testing.expect(entry == null);
    try opened.invoke(native, commands.describe_file, describe);
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "\"state\":\"error\",\"file\":null") != null);
    try opened.invoke(native, commands.preview_file, "{\"generation\":\"2\",\"previewId\":\"11\",\"target\":{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"7\",\"fileReferenceId\":\"file-3-1-1-1\"}}");
    control.beginShutdown();
    boundary.stopIngress();
    control.shutdownFilePreviewExecutor();
    control.drainFilePreviewCompletions(boundary.filePreviewSink());
    boundary.settleFilePreviewsForShutdown();
    try std.testing.expectEqual(@as(usize, 11), opened.calls);
    try std.testing.expect(!control.hasFilePreviews());
    boundary.assertQuiescent();
}

test "Tool page command answers the bound connection with one bounded page" {
    const Host = struct {
        fn wake(_: ?*anyopaque) !void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, bytes: []u8) bool {
            @memset(bytes, 7);
            return true;
        }
    };
    const Capture = struct {
        response: ?[]u8 = null,
        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.response) |old| std.testing.allocator.free(old);
            self.response = try std.testing.allocator.dupe(u8, bytes);
        }
        fn deinit(self: *@This()) void {
            if (self.response) |bytes| std.testing.allocator.free(bytes);
        }
        fn invoke(self: *@This(), native: native_sdk.bridge.Dispatcher, payload: []const u8, window_id: u64) !void {
            const handler = native.async_registry.find(commands.read_run_process).?;
            const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = window_id };
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = "tools-test", .command = commands.read_run_process, .payload = payload }, .source = source }, .{ .context = self, .source = source, .respond_fn = receive });
        }
        fn result(self: *@This()) !std.json.Parsed(std.json.Value) {
            return std.json.parseFromSlice(std.json.Value, std.testing.allocator, self.response.?, .{});
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.filePreviewFixture(control, root);
    defer control.deinit();
    var boundary = try Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer boundary.deinit();
    _ = try boundary.delivery.connect(3, boundary.transport());
    const native = boundary.register(@import("policy.zig").product(.release));
    var capture: Capture = .{};
    defer capture.deinit();

    try capture.invoke(native, "{\"generation\":\"1\",\"requestId\":\"1\",\"taskId\":\"3\",\"runId\":\"7\",\"afterOrder\":\"0\"}", 3);
    {
        var parsed = try capture.result();
        defer parsed.deinit();
        const value = parsed.value.object.get("result").?.object;
        try std.testing.expectEqual(@as(usize, 8), value.count());
        try std.testing.expectEqualStrings("1", value.get("generation").?.string);
        try std.testing.expectEqualStrings("1", value.get("requestId").?.string);
        try std.testing.expectEqualStrings("ready", value.get("state").?.string);
        var epoch: [20]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&epoch, "{d}", .{control.projectionSecurityEpoch()}), value.get("securityEpoch").?.string);
        try std.testing.expectEqualStrings("1", value.get("total").?.string);
        try std.testing.expect(value.get("nextAfterOrder").? == .null);
        const tools = value.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), tools.len);
        try std.testing.expectEqualStrings("file-3-1-1-1", tools[0].object.get("fileRefs").?.array.items[0].object.get("id").?.string);
    }
    // Another caller on the same connection keeps its own count: the same
    // identity reads again and is echoed back, and zero is never one.
    try capture.invoke(native, "{\"generation\":\"1\",\"requestId\":\"1\",\"taskId\":\"3\",\"runId\":\"7\",\"afterOrder\":\"0\"}", 3);
    {
        var parsed = try capture.result();
        defer parsed.deinit();
        const value = parsed.value.object.get("result").?.object;
        try std.testing.expectEqualStrings("1", value.get("requestId").?.string);
        try std.testing.expectEqualStrings("ready", value.get("state").?.string);
    }
    try capture.invoke(native, "{\"generation\":\"1\",\"requestId\":\"0\",\"taskId\":\"3\",\"runId\":\"7\",\"afterOrder\":\"0\"}", 3);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"ok\":false") != null);
    // A Run outside this Task reveals nothing but that it is missing.
    try capture.invoke(native, "{\"generation\":\"1\",\"requestId\":\"2\",\"taskId\":\"3\",\"runId\":\"8\",\"afterOrder\":\"0\"}", 3);
    {
        var parsed = try capture.result();
        defer parsed.deinit();
        const value = parsed.value.object.get("result").?.object;
        try std.testing.expectEqualStrings("missing", value.get("state").?.string);
        try std.testing.expectEqual(@as(usize, 0), value.get("entries").?.array.items.len);
    }
    // Another window or a stale generation is not the bound connection.
    try capture.invoke(native, "{\"generation\":\"1\",\"requestId\":\"3\",\"taskId\":\"3\",\"runId\":\"7\",\"afterOrder\":\"0\"}", 4);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"ok\":false") != null);
    try capture.invoke(native, "{\"generation\":\"2\",\"requestId\":\"4\",\"taskId\":\"3\",\"runId\":\"7\",\"afterOrder\":\"0\"}", 3);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"ok\":false") != null);
    try capture.invoke(native, "{\"generation\":\"1\",\"requestId\":\"5\",\"taskId\":\"3\",\"runId\":\"7\",\"afterOrder\":\"x\"}", 3);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"ok\":false") != null);
}

test "file preview async response preserves the exact bounded wire shape" {
    const Capture = struct {
        allocator: std.mem.Allocator,
        response: ?[]u8 = null,
        calls: usize = 0,

        fn receive(
            context: *anyopaque,
            _: native_sdk.bridge.Source,
            response: []const u8,
        ) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.response) |previous| self.allocator.free(previous);
            self.response = try self.allocator.dupe(u8, response);
            self.calls += 1;
        }

        fn reset(self: *@This()) void {
            if (self.response) |response| self.allocator.free(response);
            self.response = null;
            self.calls = 0;
        }
    };
    var capture = Capture{ .allocator = std.testing.allocator };
    defer capture.reset();
    const responder: native_sdk.bridge.AsyncResponder = .{
        .context = &capture,
        .source = .{ .origin = "zero://app", .window_id = 3 },
        .respond_fn = Capture.receive,
    };

    _ = Dispatcher.respondFilePreview(
        null,
        responder,
        "preview-1",
        .ready,
        "line 1\nline 2",
        true,
        true,
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    var ready = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        capture.response.?,
        .{},
    );
    defer ready.deinit();
    const ready_result = ready.value.object.get("result").?.object;
    try std.testing.expectEqualStrings(
        "ready",
        ready_result.get("state").?.string,
    );
    try std.testing.expectEqualStrings(
        "line 1\nline 2",
        ready_result.get("content").?.string,
    );
    try std.testing.expect(ready_result.get("truncated").?.bool);
    try std.testing.expect(ready_result.get("redacted").?.bool);

    capture.reset();
    _ = Dispatcher.respondFilePreview(
        null,
        responder,
        "preview-2",
        .restricted,
        "must not cross the Bridge",
        true,
        true,
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    var restricted = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        capture.response.?,
        .{},
    );
    defer restricted.deinit();
    const restricted_result = restricted.value.object.get("result").?.object;
    try std.testing.expectEqualStrings(
        "restricted",
        restricted_result.get("state").?.string,
    );
    try std.testing.expectEqualStrings(
        "",
        restricted_result.get("content").?.string,
    );
    try std.testing.expect(!restricted_result.get("truncated").?.bool);
    try std.testing.expect(!restricted_result.get("redacted").?.bool);
    const preview_base = "https://native-sdk-app.localhost/preview/";
    const descriptor: Dispatcher.PreviewMedia = .{ .token = "000000000000000000000000000000000000000000000000", .media = .{ .id = 1, .size_bytes = 10 * 1024 * 1024, .width = 1600, .height = 1600, .media_type = "image/png", .security_epoch = 1, .version = 0xa1 } };
    capture.reset();
    _ = Dispatcher.respondFilePreview(preview_base, responder, "preview-image", .ready, "", false, false, descriptor);
    var image = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
    defer image.deinit();
    const result = image.value.object.get("result").?.object;
    try std.testing.expectEqualStrings("10485760", result.get("image").?.object.get("sizeBytes").?.string);
    try std.testing.expectEqualStrings("image/png", result.get("image").?.object.get("mediaType").?.string);
    try std.testing.expectEqualStrings("", result.get("content").?.string);
    try std.testing.expect(result.get("image").?.object.get("dataBase64") == null);
    const image_encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, image.value.object.get("result").?, .{});
    defer std.testing.allocator.free(image_encoded);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, @embedFile("file_preview_image.fixture"), "\r\n"), image_encoded);
    try std.testing.expect(capture.response.?.len < native_sdk.bridge.max_result_bytes);
    // An original past the WebView limits is delivered as the Host's fit of
    // it, and says the original's size.
    capture.reset();
    var fitted_descriptor = descriptor;
    fitted_descriptor.media = .{ .id = 3, .size_bytes = 1024 * 1024, .width = 2880, .height = 2880, .media_type = "image/jpeg", .security_epoch = 1, .version = 0xa2, .original = .{ .width = 6016, .height = 6016 } };
    _ = Dispatcher.respondFilePreview(preview_base, responder, "preview-fitted", .ready, "", false, false, fitted_descriptor);
    var fitted = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
    defer fitted.deinit();
    const fitted_encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, fitted.value.object.get("result").?, .{});
    defer std.testing.allocator.free(fitted_encoded);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, @embedFile("file_preview_fitted.fixture"), "\r\n"), fitted_encoded);
    // A thumbnail arrives whole in its answer, in the shape the Renderer
    // decodes; past the derivation limits it says why it is a file.
    var thumbnail_output: [512]u8 = undefined;
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, @embedFile("media_thumbnail.fixture"), "\r\n"), try Dispatcher.writeMediaThumbnail(&thumbnail_output, .ready, .{ .bytes = "\x00\x00\x00", .width = 1024, .height = 576, .media_type = "image/jpeg", .security_epoch = 1, .source = .{ .width = 3840, .height = 2160 } }));
    try std.testing.expectEqualStrings("{\"state\":\"unsupported\",\"reason\":\"image_limit\"}", try Dispatcher.writeMediaThumbnail(&thumbnail_output, .image_limit, null));
    try std.testing.expectEqualStrings("{\"state\":\"error\"}", try Dispatcher.writeMediaThumbnail(&thumbnail_output, .stale_security, null));
    try std.testing.expectEqualStrings("{\"state\":\"error\"}", try Dispatcher.writeMediaThumbnail(&thumbnail_output, .ready, null));
    capture.reset();
    _ = Dispatcher.respondFilePreview(null, responder, "preview-busy", .busy, "must not appear", true, true, descriptor);
    var busy = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
    defer busy.deinit();
    const busy_result = busy.value.object.get("result").?.object;
    try std.testing.expectEqualStrings("busy", busy_result.get("state").?.string);
    try std.testing.expect(busy_result.get("image") == null);
    try std.testing.expectEqualStrings("", busy_result.get("content").?.string);
    capture.reset();
    const video_descriptor: Dispatcher.PreviewMedia = .{ .token = descriptor.token, .media = .{ .id = 2, .size_bytes = 1546, .media_type = "video/mp4", .security_epoch = 1, .version = 0xa3 } };
    _ = Dispatcher.respondFilePreview(preview_base, responder, "preview-video", .ready, "", false, false, video_descriptor);
    var video = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
    defer video.deinit();
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, video.value.object.get("result").?, .{});
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, @embedFile("file_preview_video.fixture"), "\r\n"), encoded);
    capture.reset();
    _ = Dispatcher.respondFilePreview(preview_base, responder, "preview-audio", .ready, "", false, false, .{ .token = descriptor.token, .media = .{ .id = 4, .size_bytes = 417, .media_type = "audio/mpeg", .security_epoch = 1, .version = 0xa4 } });
    var audio = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
    defer audio.deinit();
    const audio_encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, audio.value.object.get("result").?, .{});
    defer std.testing.allocator.free(audio_encoded);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, @embedFile("file_preview_audio.fixture"), "\r\n"), audio_encoded);
    capture.reset();
    _ = Dispatcher.respondFilePreview(preview_base, responder, "preview-document", .ready, "", false, false, .{ .token = descriptor.token, .media = .{ .id = 5, .size_bytes = 51712, .media_type = "application/vnd.openxmlformats-officedocument.wordprocessingml.document", .security_epoch = 1, .version = 0xa5 } });
    var document = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
    defer document.deinit();
    const document_encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, document.value.object.get("result").?, .{});
    defer std.testing.allocator.free(document_encoded);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, @embedFile("file_preview_document.fixture"), "\r\n"), document_encoded);
    // One too large is a file, with its reason and nothing of it.
    capture.reset();
    _ = Dispatcher.respondFilePreview(preview_base, responder, "preview-large", .document_limit, "", false, false, null);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "{\"state\":\"unsupported\",\"content\":\"\",\"reason\":\"document_limit\",\"truncated\":false,\"redacted\":false}") != null);

    const described = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("file_description.fixture"), .{});
    defer described.deinit();
    const Description = product_control.FileDescription;
    const Described = struct { name: []const u8, state: product_control.FilePreviewState, description: ?Description = null };
    for ([_]Described{
        .{ .name = "image", .state = .ready, .description = .{ .size_bytes = 10 * 1024 * 1024, .kind = .{ .image = .{ .width = 1600, .height = 1200 } } } },
        .{ .name = "video", .state = .ready, .description = .{ .size_bytes = 1546, .kind = .video } },
        .{ .name = "audio", .state = .ready, .description = .{ .size_bytes = 417, .kind = .audio } },
        .{ .name = "text", .state = .ready, .description = .{ .size_bytes = 0, .kind = .{ .file = .{ .previewable = true } } } },
        .{ .name = "opaque", .state = .ready, .description = .{ .size_bytes = std.math.maxInt(u64), .kind = .{ .file = .{ .previewable = false } } } },
        // Only a ready answer carries a file, whatever came with another one.
        .{ .name = "busy", .state = .busy, .description = .{ .size_bytes = 1, .kind = .video } },
        .{ .name = "missing", .state = .missing },
        .{ .name = "restricted", .state = .restricted },
        .{ .name = "restricted", .state = .unsupported },
        .{ .name = "changing", .state = .changing },
        .{ .name = "error", .state = .failed },
        .{ .name = "error", .state = .stale_security },
        .{ .name = "error", .state = .ready },
    }) |case| {
        capture.reset();
        Dispatcher.respondFileDescription(responder, "describe", case.state, case.description);
        var answer = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
        defer answer.deinit();
        const actual = try std.json.Stringify.valueAlloc(std.testing.allocator, answer.value.object.get("result").?, .{});
        defer std.testing.allocator.free(actual);
        const expected = try std.json.Stringify.valueAlloc(std.testing.allocator, described.value.object.get(case.name).?, .{});
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "file preview workspace directory response matches the cross language fixture" {
    const Capture = struct {
        bytes: ?[]u8 = null,
        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, response: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.bytes = try std.testing.allocator.dupe(u8, response);
        }
    };
    var capture = Capture{};
    defer if (capture.bytes) |bytes| std.testing.allocator.free(bytes);
    const responder: native_sdk.bridge.AsyncResponder = .{ .context = &capture, .source = .{ .window_id = 1, .origin = "zero://app" }, .respond_fn = Capture.receive };
    Dispatcher.respondDirectory(responder, "directory", .ready, &.{ .{ .name = "docs", .kind = .directory }, .{ .name = "readme.md", .kind = .file } }, false, false);
    var response = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.bytes.?, .{});
    defer response.deinit();
    const result = try std.json.Stringify.valueAlloc(std.testing.allocator, response.value.object.get("result").?, .{});
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings(std.mem.trim(u8, @embedFile("workspace_directory.fixture"), "\r\n"), result);
}

test "file change diff async response preserves the strict wire variants" {
    const Capture = struct {
        allocator: std.mem.Allocator,
        response: ?[]u8 = null,

        fn receive(
            context: *anyopaque,
            _: native_sdk.bridge.Source,
            response: []const u8,
        ) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.response) |previous| self.allocator.free(previous);
            self.response = try self.allocator.dupe(u8, response);
        }

        fn reset(self: *@This()) void {
            if (self.response) |response| self.allocator.free(response);
            self.response = null;
        }
    };
    var capture = Capture{ .allocator = std.testing.allocator };
    defer capture.reset();
    const responder: native_sdk.bridge.AsyncResponder = .{
        .context = &capture,
        .source = .{ .origin = "zero://app", .window_id = 3 },
        .respond_fn = Capture.receive,
    };

    Dispatcher.respondFileChangeDiff(responder, "diff-1", .{ .ready = .{
        .completion_id = 1,
        .content = "@@ -1 +1 @@\n-old\n+new\n",
        .complete = false,
        .redacted = true,
    } });
    var ready = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        capture.response.?,
        .{},
    );
    defer ready.deinit();
    const ready_result = ready.value.object.get("result").?.object;
    try std.testing.expectEqual(@as(usize, 4), ready_result.count());
    try std.testing.expectEqualStrings("ready", ready_result.get("status").?.string);
    try std.testing.expectEqualStrings(
        "@@ -1 +1 @@\n-old\n+new\n",
        ready_result.get("content").?.string,
    );
    try std.testing.expect(!ready_result.get("complete").?.bool);
    try std.testing.expect(ready_result.get("redacted").?.bool);

    capture.reset();
    Dispatcher.respondFileChangeDiff(responder, "diff-2", .{ .unavailable = .{
        .completion_id = 2,
        .reason = .missing,
    } });
    var unavailable = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        capture.response.?,
        .{},
    );
    defer unavailable.deinit();
    const unavailable_result = unavailable.value.object.get("result").?.object;
    try std.testing.expectEqual(@as(usize, 3), unavailable_result.count());
    try std.testing.expectEqualStrings(
        "unavailable",
        unavailable_result.get("status").?.string,
    );
    try std.testing.expectEqualStrings("missing", unavailable_result.get("reason").?.string);
    try std.testing.expectEqualStrings("", unavailable_result.get("content").?.string);
}

test "Account command response encoding rejects inconsistent attempt metadata" {
    var output: [256]u8 = undefined;
    try std.testing.expectError(
        error.InvalidAccountCommandResult,
        encodeAccountResult(&output, .{
            .accepted = true,
            .error_code = .invalid_state,
        }),
    );
    try std.testing.expectError(
        error.InvalidAccountCommandResult,
        encodeAccountResult(&output, .{
            .accepted = false,
            .error_code = .invalid_state,
            .attempt_id = 7,
        }),
    );
    try std.testing.expectError(
        error.InvalidAccountCommandResult,
        encodeAccountResult(&output, .{
            .accepted = true,
            .error_code = .none,
            .attempt_id = 0,
        }),
    );
}

test "a provider create's receipt names the committed source only when accepted" {
    var output: [512]u8 = undefined;
    const created: models_contract.CreatedProvider = .of(.{
        .id = "custom-provider-0123456789abcdef0123456789abcdef",
        .display_name = "Provider",
        .protocol = .openai_chat_completions,
        .normalized_base_url = "https://example.com/v1/chat/completions",
        .state = .configuring,
        .credential_status = .ready,
        .enabled = true,
        .provider_revision = 7,
        .source_generation = 11,
        .catalog_generation = 13,
    });
    try std.testing.expectEqualStrings(
        std.mem.trimEnd(u8, @embedFile("provider_create.fixture"), "\r\n"),
        try encodeProviderCreateResult(&output, .{ .accepted = true, .created = created }, 2),
    );
    // A refusal names no source, and still says which epoch it answered in.
    try std.testing.expectEqualStrings(
        "{\"accepted\":false,\"errorCode\":\"custom_provider_persistence_unavailable\",\"attemptId\":null,\"provider\":null,\"securityEpoch\":\"3\"}",
        try encodeProviderCreateResult(&output, .rejected(.persistence_unavailable), 3),
    );
    // Neither half a receipt nor one without an epoch goes out.
    var named_refusal: models_contract.CommandResult = .rejected(.invalid_provider);
    named_refusal.created = created;
    try std.testing.expectError(error.InvalidModelsCommandResult, encodeProviderCreateResult(&output, named_refusal, 3));
    try std.testing.expectError(error.InvalidModelsCommandResult, encodeProviderCreateResult(&output, .acceptedResult(), 3));
    try std.testing.expectError(error.InvalidModelsCommandResult, encodeProviderCreateResult(&output, .{ .accepted = true, .created = created }, 0));
}

test "a provider create answers with the source it committed and the epoch Control published it in" {
    const fixture = @import("lifecycle_fixture");
    const Host = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn dispatch(n: native_sdk.bridge.Dispatcher, output: []u8, command: []const u8, payload: []const u8) []const u8 {
            var bytes: [2048]u8 = undefined;
            const request = std.fmt.bufPrint(&bytes, "{{\"id\":\"q\",\"command\":\"{s}\",\"payload\":{s}}}", .{ command, payload }) catch unreachable;
            return n.dispatch(request, .{ .origin = "zero://app", .window_id = 3 }, output);
        }
    };
    // Each create gets its own slot; keys are kept per slot.
    const Vault = struct {
        const prefix = "custom-provider-" ++ "0" ** 31;
        slots: u8 = 0,
        secrets: [4][64]u8 = undefined,
        lengths: [4]usize = @splat(0),

        fn index(slot: []const u8) usize {
            return slot[slot.len - 1] - '0';
        }
        fn generate(context: *anyopaque, output: *[fixture.models_ports.credential_slot_bytes]u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            @memcpy(output[0..prefix.len], prefix);
            output[output.len - 1] = '0' + self.slots;
            self.slots += 1;
        }
        fn store(context: *anyopaque, slot: []const u8, value: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            @memcpy(self.secrets[index(slot)][0..value.len], value);
            self.lengths[index(slot)] = value.len;
        }
        fn get(context: *anyopaque, slot: []const u8, output: []u8) anyerror!?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            const len = self.lengths[index(slot)];
            if (len == 0) return null;
            @memcpy(output[0..len], self.secrets[index(slot)][0..len]);
            return output[0..len];
        }
        fn delete(context: *anyopaque, slot: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.lengths[index(slot)] = 0;
        }
        fn port(self: *@This()) fixture.models_ports.CredentialVault {
            return .{ .context = self, .generate_slot_fn = generate, .store_fn = store, .get_fn = get, .delete_fn = delete };
        }
    };
    var control = try product_control.TestSupport.viewFixture();
    defer control.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var vault: Vault = .{};
    control.stopCustomProviders();
    try control.startCustomProviders(fixture.models_ports.testing.files(root[0..try tmp.dir.realPath(std.testing.io, &root)]), vault.port());
    defer control.stopCustomProviders();
    var dispatcher = try Dispatcher.init(std.testing.allocator, &control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer dispatcher.deinit();
    const native = dispatcher.register(@import("policy.zig").product(.release));
    var output: [4096]u8 = undefined;
    _ = Host.dispatch(native, &output, commands.connect, "{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}");

    const Receipt = struct {
        fn expect(owner: *product_control.Runtime, response: []const u8, index: usize, epoch: u64) !void {
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
            defer parsed.deinit();
            const result = parsed.value.object.get("result").?.object;
            try std.testing.expect(result.get("accepted").?.bool);
            const provider = result.get("provider").?.object;
            const source = owner.modelsView().custom_providers[index];
            var digits: [20]u8 = undefined;
            try std.testing.expectEqualStrings(source.id, provider.get("id").?.string);
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&digits, "{d}", .{source.provider_revision}), provider.get("providerRevision").?.string);
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&digits, "{d}", .{source.source_generation}), provider.get("sourceGeneration").?.string);
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&digits, "{d}", .{source.catalog_generation}), provider.get("catalogGeneration").?.string);
            try std.testing.expectEqual(epoch, owner.projectionSecurityEpoch());
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&digits, "{d}", .{epoch}), result.get("securityEpoch").?.string);
        }
    };
    // A key nothing knew advances the epoch inside the create: the receipt
    // carries the advanced one.
    const first = control.projectionSecurityEpoch();
    try Receipt.expect(&control, Host.dispatch(native, &output, commands.custom_provider_create, "{\"displayName\":\"Local\",\"protocol\":\"openai_chat_completions\",\"normalizedBaseUrl\":\"http://127.0.0.1:11434/v1/chat/completions\",\"apiKey\":\"first-configured-key-0001\",\"model\":{\"id\":\"model-a\"}}"), 0, first + 1);
    // A placeholder key is never held, so the epoch stays.
    try Receipt.expect(&control, Host.dispatch(native, &output, commands.builtin_provider_create, "{\"providerId\":\"deepseek\",\"baseUrl\":\"https://api.deepseek.com\",\"apiKey\":\"ollama\",\"model\":{\"id\":\"deepseek-flash\"}}"), 1, first + 1);
    // A refusal names no source and answers in the epoch it was refused in.
    control.stopCustomProviders();
    var refused = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, Host.dispatch(native, &output, commands.custom_provider_create, "{\"displayName\":\"Local\",\"protocol\":\"openai_chat_completions\",\"normalizedBaseUrl\":\"http://127.0.0.1:11434/v1/chat/completions\",\"apiKey\":\"second-configured-key-02\"}"), .{});
    defer refused.deinit();
    const result = refused.value.object.get("result").?.object;
    try std.testing.expect(!result.get("accepted").?.bool);
    try std.testing.expect(result.get("provider").? == .null);
    var digits: [20]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&digits, "{d}", .{control.projectionSecurityEpoch()}), result.get("securityEpoch").?.string);
}

test "Execution command responses preserve the existing Bridge error vocabulary" {
    var output: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"accepted\":true,\"errorCode\":\"none\",\"attemptId\":null}",
        try encodeExecutionResult(&output, .acceptedResult()),
    );
    inline for (.{
        .{ models_contract.ManagementError.invalid_provider, "custom_provider_invalid" },
        .{ models_contract.ManagementError.provider_not_found, "custom_provider_not_found" },
        .{ models_contract.ManagementError.generation_mismatch, "generation_mismatch" },
        .{ models_contract.ManagementError.model_not_found, "no_models" },
        .{ models_contract.ManagementError.capacity, "local_resource_exhausted" },
        .{ models_contract.ManagementError.persistence_unavailable, "custom_provider_persistence_unavailable" },
        .{ models_contract.ManagementError.capture_unavailable, "custom_provider_capture_unavailable" },
        .{ models_contract.ManagementError.credential_write_failed, "credential_store_write_failed" },
        .{ models_contract.ManagementError.operation_in_progress, "operation_in_progress" },
        .{ models_contract.ManagementError.test_unavailable, "custom_model_test_unavailable" },
        .{ models_contract.ManagementError.user_cancelled, "user_cancelled" },
        .{ models_contract.ManagementError.local_resource_exhausted, "local_resource_exhausted" },
    }) |case| {
        const encoded = try encodeExecutionResult(&output, .rejected(case[0]));
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            encoded,
            .{},
        );
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.object.get("accepted").?.bool);
        try std.testing.expectEqualStrings(
            case[1],
            parsed.value.object.get("errorCode").?.string,
        );
        try std.testing.expect(parsed.value.object.get("attemptId").? == .null);
    }
}

test "Task model selection result acknowledges intent revision and preserves typed save failures" {
    var output: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"accepted\":true,\"taskId\":\"3\",\"selectionRevision\":\"7\",\"reason\":null}",
        try encodeTaskModelSelectionResult(&output, true, 3, 7, null),
    );
    try std.testing.expectEqualStrings(
        "{\"accepted\":false,\"taskId\":\"3\",\"selectionRevision\":null,\"reason\":\"persistence_outcome_unknown\"}",
        try encodeTaskModelSelectionResult(&output, false, 3, null, product_control.taskModelSelectionRejection(error.TaskPersistenceOutcomeUnknown)),
    );
    // A choice the model list no longer offers reads as a changed list.
    for ([_]anyerror{ error.ModelSelectionChanged, error.InvalidTaskModel }) |err| try std.testing.expectEqualStrings("model_selection_changed", product_control.taskModelSelectionRejection(err).?);
    try std.testing.expectError(error.InvalidTaskModelSelectionResult, encodeTaskModelSelectionResult(&output, true, 0, 7, null));
    try std.testing.expectError(error.InvalidTaskModelSelectionResult, encodeTaskModelSelectionResult(&output, true, 3, 0, null));
    try std.testing.expectError(error.InvalidTaskModelSelectionResult, encodeTaskModelSelectionResult(&output, false, 3, 7, "persistence_failed"));
}

test "what is refused while the history or the approval mode is in the way is told as the independent Renderer fixture has it" {
    var storage: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    var output: [512]u8 = undefined;
    const refusals = [_]anyerror{ error.HistoryBusy, error.HistoryUnconfirmed, error.ApprovalModeChanging };
    try writer.writeAll("{\"model\":[");
    for (refusals, 0..) |err, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll(try encodeTaskModelSelectionResult(&output, false, 3, null, product_control.taskModelSelectionRejection(err).?));
    }
    try writer.writeAll("],\"effort\":[");
    for (refusals, 0..) |err, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll(try encodeEffortResult(&output, 3, product_control.taskModelSelectionRejection(err).?));
    }
    try writer.print("],\"interrupt\":{s}}}", .{try encodeQueuedInputResult(&output, 3, "queued-2", "accepted", interruptReason(.history_unconfirmed))});
    try std.testing.expectEqualStrings(std.mem.trim(u8, @import("contract_fixture").refused_meanwhile, "\r\n"), writer.buffered());
}

test "mutation response encoders reject every inconsistent success and rejection shape" {
    var output: [256]u8 = undefined;
    try std.testing.expectError(
        error.InvalidTaskCreateResult,
        encodeTaskCreateResult(&output, false, 1, null, null, "task_unavailable", null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskCreateResult,
        encodeTaskCreateResult(&output, false, null, null, null, null, null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskCreateResult,
        encodeTaskCreateResult(&output, true, 1, 1, .ready_without_selection, "unexpected", null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskCreateResult,
        encodeTaskCreateResult(&output, true, 0, 1, .ready_without_selection, null, null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskCreateResult,
        encodeTaskCreateResult(&output, true, 1, 0, .ready_without_selection, null, null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskCreateResult,
        encodeTaskCreateResult(&output, true, null, 1, null, null, null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskCreateResult,
        encodeTaskCreateResult(&output, true, 1, null, null, null, null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskCreateResult,
        encodeTaskCreateResult(&output, true, 1, 1, null, "unexpected", null, null),
    );
    // Nothing is known of the MCP servers of a Task without a Session.
    try std.testing.expectEqualStrings(
        "{\"accepted\":true,\"taskId\":\"1\",\"projectId\":null,\"bindingEpoch\":\"1\",\"mcpAuthority\":null,\"reason\":null}",
        try encodeTaskCreateResult(&output, true, 1, 1, null, null, null, null),
    );
    const task_create = try encodeTaskCreateResult(&output, true, 1, 1, .unavailable, null, null, null);
    try std.testing.expectEqualStrings(
        "{\"accepted\":true,\"taskId\":\"1\",\"projectId\":null,\"bindingEpoch\":\"1\",\"mcpAuthority\":{\"kind\":\"unavailable\",\"selection\":null},\"reason\":null}",
        task_create,
    );
    try std.testing.expectError(
        error.InvalidTaskRunResult,
        encodeTaskRunResult(&output, false, 1, 9, "task_busy"),
    );
    try std.testing.expectError(
        error.InvalidTaskRunResult,
        encodeTaskRunResult(&output, false, 1, null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskRunResult,
        encodeTaskRunResult(&output, true, 0, 9, null),
    );
    try std.testing.expectError(
        error.InvalidTaskRunResult,
        encodeTaskRunResult(&output, true, 1, 0, null),
    );
    try std.testing.expectError(
        error.InvalidTaskCompactResult,
        encodeTaskCompactResult(&output, false, 1, 9, "task_busy"),
    );
    try std.testing.expectError(
        error.InvalidTaskCompactResult,
        encodeTaskCompactResult(&output, false, 1, null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskCompactResult,
        encodeTaskCompactResult(&output, true, 0, 9, null),
    );
    try std.testing.expectError(
        error.InvalidTaskCompactResult,
        encodeTaskCompactResult(&output, true, 1, 0, null),
    );
    try std.testing.expectError(
        error.InvalidTaskRestoreResult,
        encodeTaskRestoreResult(&output, false, 1, 9, "recovery_unavailable", null),
    );
    try std.testing.expectError(
        error.InvalidTaskRestoreResult,
        encodeTaskRestoreResult(&output, false, 1, null, null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskRestoreResult,
        encodeTaskRestoreResult(&output, true, 0, 9, null, null),
    );
    try std.testing.expectError(
        error.InvalidTaskRestoreResult,
        encodeTaskRestoreResult(&output, true, 1, 0, null, null),
    );
}

fn inactive(_: ?*anyopaque) bool {
    return false;
}

fn unavailableExternalUrl(_: ?*anyopaque, _: []const u8) anyerror!void {
    return error.ExternalLinkUnavailable;
}

fn unavailableDirectoryOpen(_: ?*anyopaque, _: []const u8) DirectoryOpenResult {
    return .{ .system_open_failed = error.UnsupportedService };
}

fn validExternalLink(value: []const u8) bool {
    if (value.len == 0 or value.len > max_external_link_url_bytes or
        !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| if (byte <= 0x20 or byte == 0x7f or byte == '\\')
        return false;
    const uri = std.Uri.parse(value) catch return false;
    if (isWebScheme(uri.scheme))
        return uri.host != null and !uri.host.?.isEmpty() and
            uri.user == null and uri.password == null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "mailto")) return false;
    if (uri.host != null or uri.user != null or uri.password != null or
        uri.port != null or uri.path.isEmpty() or uri.fragment != null)
        return false;
    return std.ascii.indexOfIgnoreCase(value, "%0d") == null and
        std.ascii.indexOfIgnoreCase(value, "%0a") == null;
}

fn isWebScheme(scheme: []const u8) bool {
    return std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https");
}

/// An address a page in the Task panel may open: an external link that is
/// not mail.
pub fn validWebAddress(value: []const u8) bool {
    if (!validExternalLink(value)) return false;
    const uri = std.Uri.parse(value) catch return false;
    return isWebScheme(uri.scheme);
}

test "external link validation accepts only bounded credential-free web and mail targets" {
    for ([_][]const u8{
        "https://example.com/path?q=1#result",
        "HTTP://localhost:3000/",
        "mailto:test@example.com?subject=MetaWork",
    }) |value| try std.testing.expect(validExternalLink(value));

    for ([_][]const u8{
        "",
        "docs/help",
        "//example.com",
        "https:example.com",
        "https://user:secret@example.com",
        "https://example.com\\redirect",
        "file:///tmp/report.txt",
        "metawork://settings",
        "mailto:",
        "mailto:test@example.com?subject=a%0d%0abcc:x",
    }) |value| try std.testing.expect(!validExternalLink(value));

    var oversized: [max_external_link_url_bytes + 1]u8 = undefined;
    @memset(&oversized, 'a');
    try std.testing.expect(!validExternalLink(&oversized));
}

fn unavailableRandom(_: ?*anyopaque, _: []u8) bool {
    return false;
}

fn noAutomationWorkspace(_: ?*anyopaque) ?[]const u8 {
    return null;
}

fn noAutomationAttachments(_: ?*anyopaque) ?[]const u8 {
    return null;
}

fn countAutomationAttachmentPaths(paths: []const u8) ?usize {
    if (paths.len == 0) return null;
    var count: usize = 0;
    var split = std.mem.splitScalar(u8, paths, '\n');
    while (split.next()) |path| {
        if (path.len == 0) return null;
        count += 1;
    }
    return count;
}

test "automation attachment path batches preserve platform selection cardinality" {
    try std.testing.expectEqual(
        @as(?usize, 2),
        countAutomationAttachmentPaths("/tmp/one.png\n/tmp/two.jpg"),
    );
    try std.testing.expectEqual(@as(?usize, 1), countAutomationAttachmentPaths("/tmp/one.png"));
    try std.testing.expectEqual(@as(?usize, null), countAutomationAttachmentPaths(""));
    try std.testing.expectEqual(@as(?usize, null), countAutomationAttachmentPaths("/tmp/one.png\n"));
    try std.testing.expectEqual(@as(?usize, null), countAutomationAttachmentPaths("\n/tmp/two.jpg"));
}

test "file receive dispatch scopes cancellation, response loss and generation cleanup" {
    const fixture = @import("lifecycle_fixture");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    var store = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, path_buffer[0..path_len]);
    defer store.deinit();
    var wire = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("attachment_receive.fixture"), .{});
    defer wire.deinit();
    var fixture_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer fixture_arena.deinit();
    const Host = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            @memset(out, 7);
            return true;
        }
    };
    fixture.fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    var configuration = fixture.productControlConfiguration();
    configuration.attachment_store = &store;
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
    var dispatcher = try Dispatcher.init(std.testing.allocator, &control, undefined, undefined, .{
        .attachment_input = .file_bytes,
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        // This test dispatches only the byte-input commands, never OS effects.
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer {
        dispatcher.deinit();
        control.shutdownExecutor();
        runtime.shutdown() catch unreachable;
        control.deinit();
        runtime.deinit();
    }
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [16 * 1024]u8 = undefined;
    const connect_request = "{\"id\":\"c\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}";
    const connected = native.dispatch(connect_request, source, &output);
    const expected_connect = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), wire.value.object.get("connect").?, .{});
    try std.testing.expect(std.mem.indexOf(u8, connected, expected_connect) != null);
    const Driver = struct {
        fn run(n: native_sdk.bridge.Dispatcher, s: native_sdk.bridge.Source, out: []u8, command: []const u8, payload: []const u8, expected: []const u8) !void {
            var request_buffer: [2048]u8 = undefined;
            const request = try std.fmt.bufPrint(&request_buffer, "{{\"id\":\"r\",\"command\":\"metawork.attachments.{s}\",\"payload\":{s}}}", .{ command, payload });
            const result = n.dispatch(request, s, out);
            try std.testing.expect(std.mem.indexOf(u8, result, expected) != null);
        }
    };
    const key = "{\"generation\":\"1\",\"batchId\":\"1\"}";
    const begin = "{\"generation\":\"1\",\"batchId\":\"1\",\"files\":[{\"name\":\"a.txt\",\"sizeBytes\":\"3\"}]}";
    try Driver.run(native, source, &output, "cancelReceive", key, "\"released\":false");
    try Driver.run(native, source, &output, "beginReceive", begin, "stale_transfer");
    const begin2 = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), wire.value.object.get("begin").?, .{});
    try Driver.run(native, source, &output, "beginReceive", begin2, "accepted");
    try std.testing.expectEqual(@as(usize, 3), control.attachments.used_bytes);
    try Driver.run(native, .{ .origin = "zero://app", .window_id = 4 }, &output, "cancelReceive", "{\"generation\":\"1\",\"batchId\":\"2\"}", "handler_failed");
    try Driver.run(native, source, &output, "appendReceive", "{\"generation\":\"1\",\"batchId\":\"2\",\"fileIndex\":0,\"offset\":\"1\",\"dataBase64\":\"YWJj\"}", "invalid_transfer");
    try Driver.run(native, source, &output, "appendReceive", "{\"generation\":\"1\",\"batchId\":\"2\",\"fileIndex\":0,\"offset\":\"0\",\"dataBase64\":\"?\"}", "invalid_transfer");
    const append = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), wire.value.object.get("append").?, .{});
    try Driver.run(native, source, &output, "appendReceive", append, "accepted");
    const key2 = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), wire.value.object.get("key").?, .{});
    // Ignore the finish response, as if transport delivery was lost.
    const expected_ready = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), wire.value.object.get("ready").?, .{});
    try Driver.run(native, source, &output, "finishReceive", key2, expected_ready);
    try Driver.run(native, source, &output, "finishReceive", key2, "stale_transfer");
    try Driver.run(native, source, &output, "cancelReceive", key2, "\"released\":true");
    try std.testing.expectEqual(@as(usize, 0), control.attachments.used_bytes);
    try Driver.run(native, source, &output, "beginReceive", "{\"generation\":\"1\",\"batchId\":\"3\",\"files\":[{\"name\":\"a\",\"sizeBytes\":\"3\"}]}", "accepted");
    _ = native.dispatch(connect_request, source, &output);
    try std.testing.expectEqual(@as(usize, 0), control.attachments.used_bytes);
    try Driver.run(native, source, &output, "beginReceive", "{\"generation\":\"2\",\"batchId\":\"1\",\"files\":[{\"name\":\"a\",\"sizeBytes\":\"3\"}]}", "accepted");
    try Driver.run(native, source, &output, "cancelReceive", key, "handler_failed");
    try std.testing.expectEqual(@as(usize, 3), control.attachments.used_bytes);
    dispatcher.breakConnection();
    try std.testing.expectEqual(@as(usize, 0), control.attachments.used_bytes);
}

const DialogTestDispatch = struct {
    output: []u8,
    len: usize = 0,
    fn receive(raw: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (bytes.len > self.output.len) return error.NoSpaceLeft;
        @memcpy(self.output[0..bytes.len], bytes);
        self.len = bytes.len;
    }
    fn run(host: anytype, native: native_sdk.bridge.Dispatcher, request: []const u8, source: native_sdk.bridge.Source, output: []u8) ![]const u8 {
        var parsed = try std.json.parseFromSlice(struct { id: []const u8, command: []const u8, payload: std.json.Value }, std.testing.allocator, request, .{});
        defer parsed.deinit();
        const handler = native.async_registry.find(parsed.value.command) orelse return native.dispatch(request, source, output);
        const payload = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value.payload, .{});
        defer std.testing.allocator.free(payload);
        var capture: @This() = .{ .output = output };
        try handler.invoke_fn(handler.context, .{ .request = .{ .id = parsed.value.id, .command = parsed.value.command, .payload = payload }, .source = source }, .{ .context = &capture, .source = source, .respond_fn = receive });
        host.finish();
        try std.testing.expect(capture.len != 0);
        return output[0..capture.len];
    }
};

test "a model or an effort chosen while the history is being written is answered once it counts, or when the connection ends" {
    const fixture = @import("lifecycle_fixture");
    const Lane = struct {
        released: std.Io.Event = .unset,
        main_thread: std.Thread.Id,

        fn commit(_: ?*anyopaque, _: *fixture.product_task.history.Candidate) fixture.product_task.history.Commit {
            return .committed;
        }
        /// What the approval lane writes does not come back before `released`.
        fn confirm(context: ?*anyopaque, _: *fixture.product_task.history.Candidate) fixture.product_task.history.Commit {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (std.Thread.getCurrentId() != self.main_thread) self.released.waitUncancelable(std.testing.io);
            return .committed;
        }
    };
    const Host = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            @memset(out, 7);
            return true;
        }
    };
    // The Renderer's end of one command.
    const Asked = struct {
        bytes: [1024]u8 = undefined,
        len: usize = 0,
        answers: usize = 0,

        fn receive(raw: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (bytes.len > self.bytes.len) return error.NoSpaceLeft;
            @memcpy(self.bytes[0..bytes.len], bytes);
            self.len = bytes.len;
            self.answers += 1;
        }
        fn ask(self: *@This(), native: native_sdk.bridge.Dispatcher, command: []const u8, payload: []const u8) !void {
            const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
            const handler = native.async_registry.find(command).?;
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = "choose", .command = command, .payload = payload }, .source = source }, .{ .context = self, .source = source, .respond_fn = receive });
        }
        fn expect(self: *const @This(), expected: []const u8) !void {
            try std.testing.expectEqual(@as(usize, 1), self.answers);
            errdefer std.debug.print("answered: {s}\n", .{self.bytes[0..self.len]});
            try std.testing.expect(std.mem.indexOf(u8, self.bytes[0..self.len], expected) != null);
        }
    };
    for ([_]bool{ false, true }) |connection_ends| {
        errdefer std.debug.print("the connection ends: {}\n", .{connection_ends});
        fixture.fake_core.reset();
        const runtime = try fixture.createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            fixture.shutdownTestComposition(runtime) catch unreachable;
            fixture.deinitTestComposition(runtime);
        }
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, fixture.productControlConfiguration());
        defer control.deinit();
        var lane: Lane = .{ .main_thread = std.Thread.getCurrentId() };
        defer lane.released.set(std.testing.io);
        try fixture.installProductControlExecution(&control);
        try product_control.TestSupport.replaceMetaskCatalog(&control, &.{
            .{ .id = "fixture-model", .display_name = "Fixture model" },
            .{ .id = "fixture-model-2", .display_name = "Fixture model 2" },
        }, "fixture-model");
        const task_id = try control.createTask(fixture.productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
        var dispatcher = try Dispatcher.init(std.testing.allocator, &control, undefined, undefined, .{
            .context = null,
            .wake_fn = Host.wake,
            .emit_fn = Host.emit,
            .start_timer_fn = Host.timer,
            .cancel_timer_fn = Host.cancel,
            .random_fn = Host.random,
            .now_fn = Host.now,
            .on_main_thread_fn = Host.main,
            .canonicalize_directory_fn = undefined,
            .window_chrome_connect_fn = undefined,
            .window_chrome_refresh_fn = undefined,
            .window_chrome_control_fn = undefined,
        }, .{}, 3);
        defer dispatcher.deinit();
        const native = dispatcher.register(@import("policy.zig").product(.release));
        var output: [4096]u8 = undefined;
        _ = native.dispatch("{\"id\":\"connect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", .{ .origin = "zero://app", .window_id = 3 }, &output);

        var wait = fixture.beginControlWait(&control);
        while (control.task_runtime.approvalHistoryWorkerActive()) : (try wait.next()) control.syncLifecycle();
        control.task_persistence = .{ .context = &lane, .enabled = true, .commit_fn = Lane.commit, .confirmed_commit_fn = Lane.confirm };
        control.history_writer.health = .ready;
        control.history_writer.noteDurableChange();
        control.syncLifecycle();
        try std.testing.expect(control.task_runtime.approvalHistoryWorkerActive());

        const provider = control.modelsView().providers[0];
        var payload_storage: [512]u8 = undefined;
        var first: Asked = .{};
        const payload = try std.fmt.bufPrint(&payload_storage, "{{\"taskId\":\"{d}\",\"expectedSelectionRevision\":\"1\",\"targetModelRef\":{{\"sourceId\":\"metask\",\"modelId\":\"fixture-model-2\"}},\"expectedSourceGeneration\":\"{d}\",\"expectedCatalogGeneration\":\"{d}\"}}", .{ task_id, provider.source_generation, provider.catalog_generation });
        try first.ask(native, commands.select_task_model, payload);
        dispatcher.deliverModelChoices();
        try std.testing.expectEqual(@as(usize, 0), first.answers);
        if (connection_ends) {
            dispatcher.breakConnection();
            try first.expect("\"accepted\":false");
            try first.expect("\"reason\":\"shutting_down\"");
            try std.testing.expectEqual(@as(usize, 0), dispatcher.model_choices.items.len);
        }
        lane.released.set(std.testing.io);
        wait = fixture.beginControlWait(&control);
        while (std.mem.eql(u8, control.testTask(task_id).?.durable.model_intent.?.model_id, "fixture-model")) : (try wait.next()) control.syncLifecycle();
        dispatcher.deliverModelChoices();
        if (connection_ends) {
            // The choice went on. Nobody is told a second time.
            try std.testing.expectEqual(@as(usize, 1), first.answers);
            try std.testing.expect(control.takeModelChoiceAnswer() == null);
            continue;
        }
        try first.expect("\"accepted\":true");
        try first.expect("\"selectionRevision\":\"2\"");
        // The effort goes the same way. The model just left has none to set.
        var effort: Asked = .{};
        try effort.ask(native, commands.set_task_reasoning_effort, try std.fmt.bufPrint(&payload_storage, "{{\"taskId\":\"{d}\",\"modelRef\":{{\"sourceId\":\"metask\",\"modelId\":\"fixture-model\"}},\"reasoningEffort\":\"high\"}}", .{task_id}));
        wait = fixture.beginControlWait(&control);
        while (effort.answers == 0) : (try wait.next()) {
            control.syncLifecycle();
            dispatcher.deliverModelChoices();
        }
        try effort.expect("\"accepted\":false");
        try effort.expect("\"reason\":\"model_changed\"");
        try std.testing.expectEqual(@as(usize, 0), dispatcher.model_choices.items.len);
    }
}

test "global instructions cross the Bridge only as the editor's own load and revision-bound save" {
    const fixture = @import("lifecycle_fixture");
    const Harness = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn startTimer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancelTimer(_: ?*anyopaque, _: u64) anyerror!void {}
        fn request(_: ?*anyopaque, _: u64, _: u64, _: Dialog.Options, _: *const Dialog.Completion) !u64 {
            return error.UnexpectedDialog;
        }
        fn canonicalizeDirectory(_: ?*anyopaque, path: []const u8, output: []u8) anyerror![]const u8 {
            @memcpy(output[0..path.len], path);
            return output[0..path.len];
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn onMainThread(_: ?*anyopaque) bool {
            return true;
        }
        fn finish(_: *@This()) void {}
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);

    fixture.fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    var configuration = fixture.productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{ .max_tasks = 1, .max_runs_per_task = 1 },
        configuration,
    );
    var harness: Harness = .{};
    var dispatcher = try Dispatcher.init(
        std.testing.allocator,
        &control,
        undefined,
        undefined,
        .{
            .context = &harness,
            .wake_fn = Harness.wake,
            .emit_fn = Harness.emit,
            .start_timer_fn = Harness.startTimer,
            .cancel_timer_fn = Harness.cancelTimer,
            .request_dialog_fn = Harness.request,
            .canonicalize_directory_fn = Harness.canonicalizeDirectory,
            .window_chrome_connect_fn = undefined,
            .window_chrome_refresh_fn = undefined,
            .window_chrome_control_fn = undefined,
            .now_fn = Harness.now,
            .on_main_thread_fn = Harness.onMainThread,
        },
        .{},
        3,
    );
    defer {
        dispatcher.deinit();
        control.shutdownExecutor();
        runtime.shutdown() catch unreachable;
        control.deinit();
        runtime.deinit();
    }
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [8192]u8 = undefined;
    _ = try DialogTestDispatch.run(&harness, native, "{\"id\":\"connect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, &output);

    // Loading creates nothing; a missing file is editable against `absent`.
    const absent = try DialogTestDispatch.run(&harness, native, "{\"id\":\"read\",\"command\":\"metawork.instructions.readGlobal\",\"payload\":{}}", source, &output);
    try std.testing.expect(std.mem.indexOf(u8, absent, "\"state\":\"absent\",\"text\":null,\"revision\":\"absent\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, absent, "\"limitBytes\":32768") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, ".metawork", .{}));

    const saved = try DialogTestDispatch.run(&harness, native, "{\"id\":\"save\",\"command\":\"metawork.instructions.saveGlobal\",\"payload\":{\"expectedRevision\":\"absent\",\"text\":\"Use tabs.\"}}", source, &output);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"outcome\":\"saved\",\"revision\":\"") != null);
    const ready = try DialogTestDispatch.run(&harness, native, "{\"id\":\"read-again\",\"command\":\"metawork.instructions.readGlobal\",\"payload\":{}}", source, &output);
    try std.testing.expect(std.mem.indexOf(u8, ready, "\"state\":\"ready\",\"text\":\"Use tabs.\"") != null);

    // A save naming the revision before that one conflicts and writes nothing.
    const stale = try DialogTestDispatch.run(&harness, native, "{\"id\":\"stale\",\"command\":\"metawork.instructions.saveGlobal\",\"payload\":{\"expectedRevision\":\"absent\",\"text\":\"Other.\"}}", source, &output);
    try std.testing.expect(std.mem.indexOf(u8, stale, "\"outcome\":\"conflict\"") != null);
    const unchanged = try tmp.dir.readFileAlloc(std.testing.io, ".metawork" ++ std.fs.path.sep_str ++ "AGENTS.md", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqualStrings("Use tabs.", unchanged);

    // The Renderer names no path, and a malformed revision is refused.
    for ([_][]const u8{
        "{\"id\":\"bad-read\",\"command\":\"metawork.instructions.readGlobal\",\"payload\":{\"path\":\"/tmp/leak\"}}",
        "{\"id\":\"bad-save\",\"command\":\"metawork.instructions.saveGlobal\",\"payload\":{\"expectedRevision\":\"latest\",\"text\":\"x\"}}",
        "{\"id\":\"bad-extra\",\"command\":\"metawork.instructions.saveGlobal\",\"payload\":{\"expectedRevision\":\"absent\",\"text\":\"x\",\"path\":\"/tmp/leak\"}}",
    }) |request| {
        const response = try DialogTestDispatch.run(&harness, native, request, source, &output);
        try std.testing.expect(std.mem.indexOf(u8, response, "handler_failed") != null);
    }

    // Text over the limit fits the payload but not the file.
    const over = try std.testing.allocator.alloc(u8, product_control.instructions_file.max_text_bytes + 1);
    defer std.testing.allocator.free(over);
    @memset(over, 'a');
    const large = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":\"large\",\"command\":\"metawork.instructions.saveGlobal\",\"payload\":{{\"expectedRevision\":\"absent\",\"text\":\"{s}\"}}}}", .{over});
    defer std.testing.allocator.free(large);
    const too_large = try DialogTestDispatch.run(&harness, native, large, source, &output);
    try std.testing.expect(std.mem.indexOf(u8, too_large, "\"outcome\":\"too_large\",\"revision\":null") != null);
}

test "Automatic Workspace root Bridge keeps paths Host-only and mutates by generation" {
    const fixture = @import("lifecycle_fixture");
    const Harness = struct {
        selected_path: []const u8,
        expected_default_path: []const u8,
        cancel_next: bool = false,

        completion: ?*const Dialog.Completion = null,
        token: u64 = 0,

        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn startTimer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancelTimer(_: ?*anyopaque, _: u64) anyerror!void {}
        fn request(context: ?*anyopaque, token: u64, _: u64, options: Dialog.Options, completion: *const Dialog.Completion) !u64 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expect(options.open.allow_directories);
            try std.testing.expect(!options.open.allow_multiple);
            try std.testing.expectEqualStrings(self.expected_default_path, options.open.default_path);
            self.completion = completion;
            self.token = token;
            return token;
        }
        fn finish(self: *@This()) void {
            const completion = self.completion orelse return;
            self.completion = null;
            const cancelled = self.cancel_next;
            self.cancel_next = false;
            completion.result_fn(completion.context, self.token, if (cancelled) .cancelled else .{ .files = .{ .paths = self.selected_path, .count = 1 } });
        }
        fn canonicalizeDirectory(
            _: ?*anyopaque,
            path: []const u8,
            output: []u8,
        ) anyerror![]const u8 {
            @memcpy(output[0..path.len], path);
            return output[0..path.len];
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn onMainThread(_: ?*anyopaque) bool {
            return true;
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "default", .default_dir);
    try tmp.dir.createDir(std.testing.io, "custom", .default_dir);
    var default_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var custom_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const default_len = try tmp.dir.realPathFile(std.testing.io, "default", &default_storage);
    const custom_len = try tmp.dir.realPathFile(std.testing.io, "custom", &custom_storage);
    const default_root = default_storage[0..default_len];
    const custom_root = custom_storage[0..custom_len];
    const store_path: config_file.testing.Directory = try .of(tmp.dir);
    var store: product_control.AutomaticWorkspaceRootConfigurationFileStore = .{ .file = store_path.file(.automatic_workspaces) };

    fixture.fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    var configuration = fixture.productControlConfiguration();
    configuration.directories = .{
        .automatic_workspace_system_root = default_root,
        .automatic_workspace_configuration_store = &store,
    };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{ .max_tasks = 1, .max_runs_per_task = 1 },
        configuration,
    );
    var harness: Harness = .{
        .selected_path = custom_root,
        .expected_default_path = default_root,
    };
    var dispatcher = try Dispatcher.init(
        std.testing.allocator,
        &control,
        undefined,
        undefined,
        .{
            .context = &harness,
            .wake_fn = Harness.wake,
            .emit_fn = Harness.emit,
            .start_timer_fn = Harness.startTimer,
            .cancel_timer_fn = Harness.cancelTimer,
            .request_dialog_fn = Harness.request,
            .canonicalize_directory_fn = Harness.canonicalizeDirectory,
            .window_chrome_connect_fn = undefined,
            .window_chrome_refresh_fn = undefined,
            .window_chrome_control_fn = undefined,
            .now_fn = Harness.now,
            .on_main_thread_fn = Harness.onMainThread,
        },
        .{},
        3,
    );
    defer {
        dispatcher.deinit();
        control.shutdownExecutor();
        runtime.shutdown() catch unreachable;
        control.deinit();
        runtime.deinit();
    }
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [4096]u8 = undefined;
    const connected = try DialogTestDispatch.run(
        &harness,
        native,
        "{\"id\":\"connect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}",
        source,
        &output,
    );
    try std.testing.expect(std.mem.indexOf(u8, connected, "\"generation\":\"1\"") != null);

    for ([_][]const u8{
        "{\"id\":\"bad-choose\",\"command\":\"metawork.workspaces.chooseAutomaticRoot\",\"payload\":{\"expectedGeneration\":\"1\",\"path\":\"/tmp/leak\"}}",
        "{\"id\":\"bad-reset\",\"command\":\"metawork.workspaces.resetAutomaticRoot\",\"payload\":{\"expectedGeneration\":\"0\"}}",
        "{\"id\":\"bad-retry\",\"command\":\"metawork.workspaces.retryAutomaticRoot\",\"payload\":{\"expectedGeneration\":\"1\",\"extra\":true}}",
    }) |request| {
        const response = try DialogTestDispatch.run(&harness, native, request, source, &output);
        try std.testing.expect(std.mem.indexOf(u8, response, "handler_failed") != null);
    }
    try std.testing.expectEqual(@as(u64, 1), control.automaticWorkspaceRootConfiguration().generation);

    harness.cancel_next = true;
    const cancelled = try DialogTestDispatch.run(
        &harness,
        native,
        "{\"id\":\"cancel\",\"command\":\"metawork.workspaces.chooseAutomaticRoot\",\"payload\":{\"expectedGeneration\":\"1\"}}",
        source,
        &output,
    );
    try std.testing.expect(std.mem.indexOf(u8, cancelled, "\"outcome\":\"cancelled\"") != null);
    try std.testing.expectEqual(@as(u64, 1), control.automaticWorkspaceRootConfiguration().generation);

    const chosen = try DialogTestDispatch.run(
        &harness,
        native,
        "{\"id\":\"choose\",\"command\":\"metawork.workspaces.chooseAutomaticRoot\",\"payload\":{\"expectedGeneration\":\"1\"}}",
        source,
        &output,
    );
    try std.testing.expect(std.mem.indexOf(u8, chosen, "\"outcome\":\"applied\"") != null);
    const custom_view = control.automaticWorkspaceRootConfiguration();
    try std.testing.expectEqualStrings(custom_root, custom_view.canonical_root.?);
    try std.testing.expectEqual(product_control.AutomaticWorkspaceRootConfigurationMode.custom, custom_view.mode.?);

    harness.expected_default_path = custom_root;
    harness.cancel_next = true;
    var cancel_custom_request_storage: [256]u8 = undefined;
    const cancel_custom_request = try std.fmt.bufPrint(
        &cancel_custom_request_storage,
        "{{\"id\":\"cancel-custom\",\"command\":\"metawork.workspaces.chooseAutomaticRoot\",\"payload\":{{\"expectedGeneration\":\"{d}\"}}}}",
        .{custom_view.generation},
    );
    const cancelled_custom = try DialogTestDispatch.run(&harness, native, cancel_custom_request, source, &output);
    try std.testing.expect(std.mem.indexOf(u8, cancelled_custom, "\"outcome\":\"cancelled\"") != null);
    try std.testing.expectEqual(
        custom_view.generation,
        control.automaticWorkspaceRootConfiguration().generation,
    );

    var reset_request_storage: [256]u8 = undefined;
    const reset_request = try std.fmt.bufPrint(
        &reset_request_storage,
        "{{\"id\":\"reset\",\"command\":\"metawork.workspaces.resetAutomaticRoot\",\"payload\":{{\"expectedGeneration\":\"{d}\"}}}}",
        .{custom_view.generation},
    );
    const reset = try DialogTestDispatch.run(&harness, native, reset_request, source, &output);
    try std.testing.expect(std.mem.indexOf(u8, reset, "\"outcome\":\"applied\"") != null);
    const reset_view = control.automaticWorkspaceRootConfiguration();
    try std.testing.expectEqualStrings(default_root, reset_view.canonical_root.?);
    try std.testing.expectEqual(product_control.AutomaticWorkspaceRootConfigurationMode.system_default, reset_view.mode.?);
}

test "Dispatcher validates authority before domain calls and preserves committed state on response loss" {
    const fixture = @import("lifecycle_fixture");
    const Harness = struct {
        workspace_path: []const u8,
        inbox_calls: usize = 0,
        inbox_cancels: usize = 0,
        inbox_retries: usize = 0,
        inbox_marked: usize = 0,
        inbox_kind: ?inbox.PageKind = null,
        inbox_anchor_present: bool = false,
        wake_calls: usize = 0,
        account_calls: usize = 0,
        models_calls: usize = 0,
        chrome_connect_calls: usize = 0,
        chrome_refresh_calls: usize = 0,
        chrome_control_calls: usize = 0,
        notification_text_calls: usize = 0,
        reported_locales: std.ArrayList(notification_text.Locale) = .empty,
        notification_text: ?notification_text.Table = null,
        external_link_calls: usize = 0,
        external_link_error: ?anyerror = null,
        chrome_error: ?anyerror = null,
        on_main_thread: bool = true,
        account_result: account_contract.AccountCommandResult =
            .acceptedAttempt(41),
        models_result: models_contract.CommandResult = .acceptedResult(),

        completion: ?*const Dialog.Completion = null,
        token: u64 = 0,

        fn retryInbox(context: *anyopaque, binding: u64) inbox.CommandOutcome {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.inbox_calls += 1;
            self.inbox_retries += 1;
            return if (binding == 4) .accepted else .rejected;
        }
        fn loadEarlierInbox(context: *anyopaque, binding: u64) inbox.CommandOutcome {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.inbox_calls += 1;
            return if (binding == 4) .accepted else .rejected;
        }
        fn markInboxRead(context: *anyopaque, binding: u64, peer: []const u8, up_to: []const u8) inbox.CommandOutcome {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.inbox_calls += 1;
            if (binding != 4 or !std.mem.eql(u8, peer, "ann") or !std.mem.eql(u8, up_to, "12")) return .rejected;
            self.inbox_marked += 1;
            return .accepted;
        }
        fn cancelInbox(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.inbox_cancels += 1;
        }
        fn readInboxConversation(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, id: []const u8, read: inbox.ConversationRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.inbox_calls += 1;
            self.inbox_kind = read.kind;
            self.inbox_anchor_present = read.anchor != null;
            if (read.binding != 4 or read.request_id != 9 or !std.mem.eql(u8, read.peer, "ann")) return false;
            responder.success(id, "{\"answered\":true}") catch {};
            return true;
        }
        fn readInboxTask(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, id: []const u8, read: inbox.TaskRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.inbox_calls += 1;
            if (!std.mem.eql(u8, read.task, "13066")) return false;
            responder.success(id, "{\"answered\":true}") catch {};
            return true;
        }
        fn openInboxFile(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, id: []const u8, read: inbox.FileOpenRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.inbox_calls += 1;
            if (read.binding != 4 or !std.mem.eql(u8, read.file, "9830")) return false;
            responder.success(id, "{\"answered\":true}") catch {};
            return true;
        }
        fn submitFeedback(_: *anyopaque, responder: native_sdk.bridge.AsyncResponder, id: []const u8, submission: feedback.Submission) bool {
            if (!std.mem.eql(u8, submission.key, "11111111-2222-4333-8444-555555555555")) return false;
            // The wire's Task, Run and automatic marks reach the Host as sent.
            if (submission.task_id) |task| if (task != 3 or submission.run_id != 7) return false;
            if (submission.automatic and submission.diagnostics == null) return false;
            responder.success(id, "{\"answered\":true}") catch {};
            return true;
        }
        fn stageFeedback(_: *anyopaque, _: []const u8, offset: u64, text: []const u8) anyerror!u64 {
            return offset + text.len;
        }
        fn describeFeedback(_: *anyopaque) FeedbackDescription {
            return .{ .detail_logs = false, .automatic_reports = true };
        }
        fn sendInbox(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, id: []const u8, send: inbox.SendRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.inbox_calls += 1;
            const addressed = std.mem.eql(u8, send.peer, "ann");
            if (send.binding != 4 or !addressed or !std.mem.eql(u8, send.request_key, "11111111-2222-4333-8444-555555555555")) return false;
            responder.success(id, "{\"answered\":true}") catch {};
            return true;
        }
        fn listInboxPeople(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, id: []const u8, read: inbox.PeopleRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.inbox_calls += 1;
            if (read.binding != 4) return false;
            responder.success(id, "{\"answered\":true}") catch {};
            return true;
        }
        fn wake(context: ?*anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.wake_calls += 1;
        }

        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn startTimer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancelTimer(_: ?*anyopaque, _: u64) anyerror!void {}

        fn request(context: ?*anyopaque, token: u64, _: u64, _: Dialog.Options, completion: *const Dialog.Completion) !u64 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.completion = completion;
            self.token = token;
            return token;
        }
        fn finish(self: *@This()) void {
            const completion = self.completion orelse return;
            self.completion = null;
            completion.result_fn(completion.context, self.token, .{ .files = .{ .paths = self.workspace_path, .count = 1 } });
        }
        fn canonicalizeDirectory(
            _: ?*anyopaque,
            path: []const u8,
            output: []u8,
        ) anyerror![]const u8 {
            @memcpy(output[0..path.len], path);
            return output[0..path.len];
        }

        fn chromeEnvironment() WindowChromePlatformEnvironment {
            return .{
                .top = 52,
                .left = 0,
                .bottom = 0,
                .right = 138,
                .buttons_x = 662,
                .buttons_y = 0,
                .buttons_width = 138,
                .buttons_height = 52,
                .renderer_controls = true,
                .maximized = false,
            };
        }

        fn connectWindowChrome(
            context: ?*anyopaque,
            window_id: native_sdk.platform.WindowId,
        ) anyerror!WindowChromePlatformEnvironment {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expectEqual(@as(native_sdk.platform.WindowId, 3), window_id);
            if (self.chrome_error) |err| return err;
            self.chrome_connect_calls += 1;
            return chromeEnvironment();
        }

        fn refreshWindowChrome(
            context: ?*anyopaque,
            window_id: native_sdk.platform.WindowId,
        ) anyerror!WindowChromePlatformEnvironment {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expectEqual(@as(native_sdk.platform.WindowId, 3), window_id);
            if (self.chrome_error) |err| return err;
            self.chrome_refresh_calls += 1;
            return chromeEnvironment();
        }

        fn reportLanguage(context: ?*anyopaque, locale: notification_text.Locale) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.reported_locales.append(std.testing.allocator, locale) catch unreachable;
        }

        fn registerNotificationText(
            context: ?*anyopaque,
            table: *const notification_text.Table,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.notification_text_calls += 1;
            self.notification_text = table.*;
        }

        fn controlWindowChrome(
            context: ?*anyopaque,
            window_id: native_sdk.platform.WindowId,
            action: WindowChromeControlAction,
        ) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expectEqual(@as(native_sdk.platform.WindowId, 3), window_id);
            try std.testing.expectEqual(WindowChromeControlAction.toggle_maximize, action);
            self.chrome_control_calls += 1;
        }

        fn openExternalUrl(context: ?*anyopaque, url: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expect(validExternalLink(url));
            self.external_link_calls += 1;
            if (self.external_link_error) |err| return err;
        }

        fn now(_: ?*anyopaque) u64 {
            return 7;
        }

        fn onMainThread(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return self.on_main_thread;
        }

        fn submitAccount(
            context: *anyopaque,
            command: account_contract.AccountCommand,
        ) account_contract.AccountCommandResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.account_calls += 1;
            switch (command) {
                .begin_login,
                .cancel_operation,
                .retry_refresh,
                .refresh_summary,
                .open_recharge,
                .open_account_page,
                .open_membership,
                .logout,
                => {},
            }
            return self.account_result;
        }

        fn submitCustomProvider(
            context: *anyopaque,
            _: models_contract.CustomProviderCommand,
        ) models_contract.CommandResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.account_calls += 1;
            return if (self.account_result.accepted)
                .acceptedResult()
            else
                .rejected(.invalid_provider);
        }

        fn refreshModels(context: *anyopaque) models_contract.CommandResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.models_calls += 1;
            return self.models_result;
        }

        fn readModelLoad(_: *anyopaque, _: models_contract.MenuSink(.load)) void {
            unreachable;
        }
        fn readModelRatios(_: *anyopaque, _: models_contract.MenuSink(.ratio)) void {
            unreachable;
        }
    };

    fixture.fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{ .max_tasks = 1, .max_runs_per_task = 1 },
        fixture.productControlConfiguration(),
    );
    try fixture.installProductControlExecution(&control);
    const initial_revision = control.currentRevision();
    var workspace_tmp = std.testing.tmpDir(.{});
    defer workspace_tmp.cleanup();
    const workspace_path = try workspace_tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(workspace_path);
    var harness: Harness = .{ .workspace_path = workspace_path };
    var dispatcher = try Dispatcher.init(
        std.testing.allocator,
        &control,
        .{
            .context = &harness,
            .submit_fn = Harness.submitAccount,
        },
        .{
            .context = &harness,
            .submit_fn = Harness.submitCustomProvider,
        },
        .{
            .context = &harness,
            .wake_fn = Harness.wake,
            .emit_fn = Harness.emit,
            .start_timer_fn = Harness.startTimer,
            .cancel_timer_fn = Harness.cancelTimer,
            .request_dialog_fn = Harness.request,
            .canonicalize_directory_fn = Harness.canonicalizeDirectory,
            .window_chrome_connect_fn = Harness.connectWindowChrome,
            .window_chrome_refresh_fn = Harness.refreshWindowChrome,
            .window_chrome_control_fn = Harness.controlWindowChrome,
            .register_notification_text_fn = Harness.registerNotificationText,
            .display_language_fn = Harness.reportLanguage,
            .open_external_url_fn = Harness.openExternalUrl,
            .now_fn = Harness.now,
            .on_main_thread_fn = Harness.onMainThread,
        },
        .{},
        3,
    );
    defer {
        dispatcher.deinit();
        control.shutdownExecutor();
        runtime.shutdown() catch unreachable;
        control.deinit();
        runtime.deinit();
    }
    dispatcher.setModelsHost(.{
        .context = &harness,
        .refresh_catalog_fn = Harness.refreshModels,
        .read_load_fn = Harness.readModelLoad,
        .read_ratios_fn = Harness.readModelRatios,
    });
    dispatcher.setFeedbackHost(.{ .context = &harness, .submit_fn = Harness.submitFeedback, .stage_fn = Harness.stageFeedback, .describe_fn = Harness.describeFeedback });
    dispatcher.setInboxHost(.{ .context = &harness, .retry_fn = Harness.retryInbox, .load_earlier_fn = Harness.loadEarlierInbox, .mark_read_fn = Harness.markInboxRead, .read_conversation_fn = Harness.readInboxConversation, .read_task_fn = Harness.readInboxTask, .open_file_fn = Harness.openInboxFile, .send_fn = Harness.sendInbox, .list_people_fn = Harness.listInboxPeople, .cancel_fn = Harness.cancelInbox });
    const native_dispatcher = dispatcher.register(
        @import("policy.zig").product(.release),
    );
    // Every published command must resolve exactly once, including async-only
    // commands whose sync lookup must safely traverse the entire table.
    for (commands.product) |command| {
        const sync_handler = native_dispatcher.registry.find(command);
        const async_handler = native_dispatcher.async_registry.find(command);
        try std.testing.expect((sync_handler != null) != (async_handler != null));
    }
    try std.testing.expect(native_dispatcher.registry.find(commands.preview_file) == null);
    try std.testing.expect(native_dispatcher.async_registry.find(commands.preview_file) != null);
    try std.testing.expect(native_dispatcher.registry.find(commands.diff_file) == null);
    try std.testing.expect(native_dispatcher.async_registry.find(commands.diff_file) != null);
    const source = native_sdk.bridge.Source{ .origin = "zero://app", .window_id = 3 };
    var response: [4096]u8 = undefined;

    for ([_][]const u8{
        "{\"id\":\"snapshot-before-contract\",\"command\":\"metawork.app.snapshot\",\"payload\":{}}",
        "{\"id\":\"account-before-contract\",\"command\":\"metawork.account.beginLogin\",\"payload\":{}}",
        "{\"id\":\"task-before-contract\",\"command\":\"metawork.tasks.create\",\"payload\":{\"workspaceGrant\":\"1\"}}",
        "{\"id\":\"link-before-contract\",\"command\":\"metawork.host.links.openExternal\",\"payload\":{\"url\":\"https://example.com\"}}",
    }) |request| {
        const before_contract = native_dispatcher.dispatch(request, source, &response);
        try std.testing.expect(std.mem.indexOf(u8, before_contract, "\"handler_failed\"") != null);
    }
    try std.testing.expectEqual(@as(usize, 0), harness.account_calls);
    try std.testing.expectEqual(@as(usize, 0), harness.external_link_calls);
    try std.testing.expectEqual(initial_revision, control.currentRevision());

    const chrome_connect = native_dispatcher.dispatch(
        "{\"id\":\"chrome-connect\",\"command\":\"metawork.host.windowChrome.connect\",\"payload\":{}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, chrome_connect, "\"generation\":\"1\"") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.chrome_connect_calls);
    const chrome_refresh = native_dispatcher.dispatch(
        "{\"id\":\"chrome-refresh\",\"command\":\"metawork.host.windowChrome.refresh\",\"payload\":{\"generation\":\"1\"}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, chrome_refresh, "\"right\":138") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.chrome_refresh_calls);
    const retired_gesture = native_dispatcher.dispatch(
        "{\"id\":\"retired-gesture\",\"command\":\"metawork.host.windowChrome.gesture\",\"payload\":{\"generation\":\"1\",\"action\":\"start_drag\",\"x\":200,\"y\":20}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, retired_gesture, "\"handled\":true") == null);
    const chrome_control = native_dispatcher.dispatch(
        "{\"id\":\"chrome-control\",\"command\":\"metawork.host.windowChrome.control\",\"payload\":{\"generation\":\"1\",\"action\":\"toggle_maximize\"}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, chrome_control, "\"handled\":true") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.chrome_control_calls);

    // Notification text is a presentation binding like window chrome: a
    // complete table installs, and the Host answers with the slot count it
    // now holds.
    defer harness.reported_locales.deinit(std.testing.allocator);
    const registration_prefix = "{\"id\":\"notification-text\",\"command\":\"metawork.host.notifications.registerText\",\"payload\":{\"locale\":\"";
    const registration_slots = "\",\"scheduleCompleted\":\"已完成\",\"scheduleCompletedUnapproved\":\"已完成，有步骤未获批准\",\"scheduleFailed\":\"失败\",\"scheduleSkipped\":\"已跳过\",\"scheduleModelUnavailable\":\"模型不可用\",\"scheduleNeedsAttention\":\"需要处理\",\"runCompleted\":\"任务已完成\",\"runFailed\":\"任务失败\",\"runNeedsApproval\":\"等待确认\"}}";
    const registered = native_dispatcher.dispatch(registration_prefix ++ "zh-CN" ++ registration_slots, source, &response);
    try std.testing.expectEqual(0, harness.reported_locales.items.len);
    try std.testing.expect(std.mem.indexOf(u8, registered, "\"registered\":9") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.notification_text_calls);
    try std.testing.expectEqualStrings("任务已完成", harness.notification_text.?.get(.run_completed));
    try std.testing.expectEqualStrings("等待确认", harness.notification_text.?.get(.run_needs_approval));
    // A registration missing a slot is refused whole, so the Host keeps the
    // table it already had rather than losing one banner's words.
    for ([_][]const u8{
        "{\"id\":\"missing-slot\",\"command\":\"metawork.host.notifications.registerText\",\"payload\":{\"scheduleCompleted\":\"a\"}}",
        "{\"id\":\"empty-slot\",\"command\":\"metawork.host.notifications.registerText\",\"payload\":{\"scheduleCompleted\":\"已完成\",\"scheduleCompletedUnapproved\":\"已完成，有步骤未获批准\",\"scheduleFailed\":\"失败\",\"scheduleSkipped\":\"已跳过\",\"scheduleModelUnavailable\":\"模型不可用\",\"scheduleNeedsAttention\":\"需要处理\",\"runCompleted\":\"任务已完成\",\"runFailed\":\"任务失败\",\"runNeedsApproval\":\"\"}}",
        "{\"id\":\"unknown-slot\",\"command\":\"metawork.host.notifications.registerText\",\"payload\":{\"scheduleCompleted\":\"已完成\",\"scheduleCompletedUnapproved\":\"已完成，有步骤未获批准\",\"scheduleFailed\":\"失败\",\"scheduleSkipped\":\"已跳过\",\"scheduleModelUnavailable\":\"模型不可用\",\"scheduleNeedsAttention\":\"需要处理\",\"runCompleted\":\"任务已完成\",\"runFailed\":\"任务失败\",\"runNeedsApproval\":\"等待确认\",\"runPaused\":\"x\"}}",
    }) |request| {
        const refused = native_dispatcher.dispatch(request, source, &response);
        try std.testing.expect(std.mem.indexOf(u8, refused, "\"handler_failed\"") != null);
    }
    try std.testing.expectEqual(@as(usize, 1), harness.notification_text_calls);
    // A window that is not the bootstrap window cannot relabel its banners.
    const foreign_notification_text = native_dispatcher.dispatch(
        "{\"id\":\"foreign-notification-text\",\"command\":\"metawork.host.notifications.registerText\",\"payload\":{\"scheduleCompleted\":\"已完成\",\"scheduleCompletedUnapproved\":\"已完成，有步骤未获批准\",\"scheduleFailed\":\"失败\",\"scheduleSkipped\":\"已跳过\",\"scheduleModelUnavailable\":\"模型不可用\",\"scheduleNeedsAttention\":\"需要处理\",\"runCompleted\":\"任务已完成\",\"runFailed\":\"任务失败\",\"runNeedsApproval\":\"等待确认\"}}",
        native_sdk.bridge.Source{ .origin = source.origin, .window_id = source.window_id + 1 },
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, foreign_notification_text, "\"handler_failed\"") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.notification_text_calls);
    const foreign_bootstrap_window = native_sdk.bridge.Source{
        .origin = source.origin,
        .window_id = source.window_id + 1,
    };
    const denied_bootstrap_connect = native_dispatcher.dispatch(
        "{\"id\":\"wrong-bootstrap-window\",\"command\":\"metawork.host.windowChrome.connect\",\"payload\":{}}",
        foreign_bootstrap_window,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, denied_bootstrap_connect, "\"handler_failed\"") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.chrome_connect_calls);
    harness.on_main_thread = false;
    const off_thread_refresh = native_dispatcher.dispatch(
        "{\"id\":\"off-thread-sync\",\"command\":\"metawork.host.windowChrome.refresh\",\"payload\":{\"generation\":\"1\"}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, off_thread_refresh, "\"handler_failed\"") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.chrome_refresh_calls);
    harness.on_main_thread = true;
    const invalid_refresh = native_dispatcher.dispatch(
        "{\"id\":\"invalid-window-chrome\",\"command\":\"metawork.host.windowChrome.refresh\",\"payload\":{\"generation\":\"1\",\"regions\":[]}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, invalid_refresh, "\"handler_failed\"") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.chrome_refresh_calls);
    const chrome_disconnect = native_dispatcher.dispatch(
        "{\"id\":\"chrome-disconnect\",\"command\":\"metawork.host.windowChrome.disconnect\",\"payload\":{\"generation\":\"1\"}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, chrome_disconnect, "\"detached\":true") != null);
    const stale_after_disconnect = native_dispatcher.dispatch(
        "{\"id\":\"stale-after-disconnect\",\"command\":\"metawork.host.windowChrome.refresh\",\"payload\":{\"generation\":\"1\"}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, stale_after_disconnect, "\"handler_failed\"") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.chrome_refresh_calls);
    const replacement_connect = native_dispatcher.dispatch(
        "{\"id\":\"replacement-connect\",\"command\":\"metawork.host.windowChrome.connect\",\"payload\":{}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, replacement_connect, "\"generation\":\"2\"") != null);
    const stale_replacement_refresh = native_dispatcher.dispatch(
        "{\"id\":\"stale-replacement-sync\",\"command\":\"metawork.host.windowChrome.refresh\",\"payload\":{\"generation\":\"1\"}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, stale_replacement_refresh, "\"handler_failed\"") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.chrome_refresh_calls);

    const current_refresh = "{\"id\":\"current-refresh\",\"command\":\"metawork.host.windowChrome.refresh\",\"payload\":{\"generation\":\"2\"}}";
    harness.chrome_error = error.WindowUnavailable;
    const failed_refresh = native_dispatcher.dispatch(current_refresh, source, &response);
    try std.testing.expect(std.mem.indexOf(u8, failed_refresh, "WindowUnavailable") != null);
    try std.testing.expect(dispatcher.window_chrome_connected);
    try std.testing.expectEqual(@as(u64, 2), dispatcher.window_chrome_generation);
    harness.chrome_error = null;
    const recovered_refresh = native_dispatcher.dispatch(current_refresh, source, &response);
    try std.testing.expect(std.mem.indexOf(u8, recovered_refresh, "\"generation\":\"2\"") != null);

    harness.chrome_error = error.WindowUnavailable;
    const failed_connect = native_dispatcher.dispatch(
        "{\"id\":\"failed-connect\",\"command\":\"metawork.host.windowChrome.connect\",\"payload\":{}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, failed_connect, "WindowUnavailable") != null);
    try std.testing.expect(!dispatcher.window_chrome_connected);
    try std.testing.expectEqual(@as(u64, 3), dispatcher.window_chrome_generation);
    harness.chrome_error = null;

    const mismatch = native_dispatcher.dispatch(
        "{\"id\":\"mismatch\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":2}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, mismatch, "\"accepted\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, mismatch, "\"revision_mismatch\"") != null);
    try std.testing.expect(dispatcher.connectedWindow() == null);
    const identity_mismatch = native_dispatcher.dispatch(
        "{\"id\":\"identity-mismatch\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"other.renderer-bridge\",\"contractRevision\":1}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, identity_mismatch, "\"identity_mismatch\"") != null);
    try std.testing.expect(dispatcher.connectedWindow() == null);

    const invalid = native_dispatcher.dispatch(
        "{\"id\":\"bad\",\"command\":\"metawork.tasks.create\",\"payload\":{\"workspaceGrant\":\"1\",\"extra\":true}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, invalid, "\"handler_failed\"") != null);
    try std.testing.expectEqual(initial_revision, control.currentRevision());

    _ = native_dispatcher.dispatch(
        "{\"id\":\"connect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}",
        source,
        &response,
    );
    try std.testing.expect(dispatcher.connectedWindow() == source.window_id);
    try std.testing.expectEqualSlices(notification_text.Locale, &.{.@"zh-CN"}, harness.reported_locales.items);
    for ([_][]const u8{ registration_prefix ++ "zh-CN" ++ registration_slots, registration_prefix ++ "en-US" ++ registration_slots, registration_prefix ++ "en-US" ++ registration_slots }) |request|
        _ = native_dispatcher.dispatch(request, source, &response);
    try std.testing.expectEqualSlices(notification_text.Locale, &.{ .@"zh-CN", .@"en-US" }, harness.reported_locales.items);

    _ = native_dispatcher.dispatch(
        "{\"id\":\"reload-mismatch\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":2}}",
        source,
        &response,
    );
    try std.testing.expect(dispatcher.connectedWindow() == null);
    const gated_after_mismatch = native_dispatcher.dispatch(
        "{\"id\":\"account-after-mismatch\",\"command\":\"metawork.account.beginLogin\",\"payload\":{}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, gated_after_mismatch, "\"handler_failed\"") != null);
    try std.testing.expectEqual(@as(usize, 0), harness.account_calls);
    _ = native_dispatcher.dispatch(
        "{\"id\":\"reconnect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}",
        source,
        &response,
    );
    try std.testing.expectEqualSlices(notification_text.Locale, &.{ .@"zh-CN", .@"en-US", .@"en-US" }, harness.reported_locales.items);

    // Inbox commands carry identities only: a binding, a request, a member
    // or a task. Anything else in the payload is refused before the Host.
    for ([_][]const u8{
        "{\"id\":\"inbox-extra\",\"command\":\"metawork.inbox.retry\",\"payload\":{\"binding\":\"4\",\"url\":\"http://evil.test\"}}",
        "{\"id\":\"inbox-number\",\"command\":\"metawork.inbox.retry\",\"payload\":{\"binding\":4}}",
        "{\"id\":\"inbox-old-intent\",\"command\":\"metawork.inbox.retry\",\"payload\":{\"binding\":\"4\",\"explicit\":true}}",
        "{\"id\":\"inbox-earlier-empty\",\"command\":\"metawork.inbox.loadEarlier\",\"payload\":{}}",
        "{\"id\":\"inbox-mark-extra\",\"command\":\"metawork.inbox.markRead\",\"payload\":{\"binding\":\"4\",\"peerId\":\"ann\",\"upToId\":\"12\",\"all\":true}}",
        "{\"id\":\"inbox-mark-missing\",\"command\":\"metawork.inbox.markRead\",\"payload\":{\"binding\":\"4\",\"peerId\":\"ann\"}}",
    }) |request| {
        const denied = native_dispatcher.dispatch(request, source, &response);
        try std.testing.expect(std.mem.indexOf(u8, denied, "\"handler_failed\"") != null);
    }
    try std.testing.expectEqual(@as(usize, 0), harness.inbox_calls);
    const inbox_retry = native_dispatcher.dispatch("{\"id\":\"inbox-retry\",\"command\":\"metawork.inbox.retry\",\"payload\":{\"binding\":\"4\"}}", source, &response);
    try std.testing.expect(std.mem.indexOf(u8, inbox_retry, "\"outcome\":\"accepted\"") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.inbox_retries);
    const inbox_mark = native_dispatcher.dispatch("{\"id\":\"inbox-mark\",\"command\":\"metawork.inbox.markRead\",\"payload\":{\"binding\":\"4\",\"peerId\":\"ann\",\"upToId\":\"12\"}}", source, &response);
    try std.testing.expect(std.mem.indexOf(u8, inbox_mark, "\"outcome\":\"accepted\"") != null);
    try std.testing.expectEqual(@as(usize, 1), harness.inbox_marked);
    const inbox_stale = native_dispatcher.dispatch("{\"id\":\"inbox-earlier\",\"command\":\"metawork.inbox.loadEarlier\",\"payload\":{\"binding\":\"5\"}}", source, &response);
    try std.testing.expect(std.mem.indexOf(u8, inbox_stale, "\"outcome\":\"rejected\"") != null);
    {
        const InboxCapture = struct {
            response: ?[]u8 = null,
            fn receive(context: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) !void {
                const self: *@This() = @ptrCast(@alignCast(context));
                if (self.response) |old| std.testing.allocator.free(old);
                self.response = try std.testing.allocator.dupe(u8, bytes);
            }
        };
        var capture: InboxCapture = .{};
        defer if (capture.response) |bytes| std.testing.allocator.free(bytes);
        // A new connection settles pending inbox reads and is the one later
        // reads must name.
        const inbox_cancels = harness.inbox_cancels;
        const connected = native_dispatcher.dispatch("{\"id\":\"inbox-connect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, &response);
        try std.testing.expectEqual(inbox_cancels + 1, harness.inbox_cancels);
        const marker = "\"generation\":\"";
        const generation_start = (std.mem.indexOf(u8, connected, marker) orelse return error.TestUnexpectedResult) + marker.len;
        const generation_len = std.mem.indexOfScalar(u8, connected[generation_start..], '"') orelse return error.TestUnexpectedResult;
        var generation_storage: [32]u8 = undefined;
        @memcpy(generation_storage[0..generation_len], connected[generation_start..][0..generation_len]);
        const generation = generation_storage[0..generation_len];
        const conversation = native_dispatcher.async_registry.find(commands.inbox_read_conversation).?;
        const task = native_dispatcher.async_registry.find(commands.inbox_read_task).?;
        const responder: native_sdk.bridge.AsyncResponder = .{ .context = &capture, .source = source, .respond_fn = InboxCapture.receive };
        for ([_]struct { []const u8, bool }{
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"page\":\"before\",\"anchorId\":\"12\",\"sinceRevision\":null}", true },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"page\":\"changes\",\"anchorId\":null,\"sinceRevision\":\"3\"}", true },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"page\":\"latest\",\"anchorId\":null,\"sinceRevision\":null}", true },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"page\":\"latest\",\"anchorId\":\"12\",\"sinceRevision\":null}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"page\":\"before\",\"anchorId\":null,\"sinceRevision\":null}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"page\":\"changes\",\"anchorId\":null,\"sinceRevision\":\"x\"}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"username\":\"ann\",\"page\":\"latest\",\"anchorId\":null,\"sinceRevision\":null}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"username\":\"ann\",\"page\":\"latest\",\"anchorId\":null,\"sinceRevision\":null}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"0\",\"peerId\":\"ann\",\"page\":\"latest\",\"anchorId\":null,\"sinceRevision\":null}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"page\":\"refresh\",\"anchorId\":null,\"sinceRevision\":null}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"page\":\"latest\",\"anchorId\":null}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"bob\",\"page\":\"latest\",\"anchorId\":null,\"sinceRevision\":null}", false },
            .{ "{\"generation\":\"999\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"page\":\"latest\",\"anchorId\":null,\"sinceRevision\":null}", false },
        }) |case| {
            const payload = try std.mem.replaceOwned(u8, std.testing.allocator, case[0], "GEN", generation);
            defer std.testing.allocator.free(payload);
            try conversation.invoke_fn(conversation.context, .{ .request = .{ .id = "inbox-read", .command = commands.inbox_read_conversation, .payload = payload }, .source = source }, responder);
            const answered = std.mem.indexOf(u8, capture.response.?, "\"answered\":true") != null;
            try std.testing.expectEqual(case[1], answered);
            if (!case[1]) try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"handler_failed\"") != null);
        }
        try std.testing.expectEqual(inbox.PageKind.latest, harness.inbox_kind.?);
        for ([_]struct { []const u8, bool }{
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"taskId\":\"13066\"}", true },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"taskId\":\"13066\",\"url\":\"x\"}", false },
            .{ "{\"generation\":\"999\",\"binding\":\"4\",\"requestId\":\"9\",\"taskId\":\"13066\"}", false },
        }) |case| {
            const payload = try std.mem.replaceOwned(u8, std.testing.allocator, case[0], "GEN", generation);
            defer std.testing.allocator.free(payload);
            try task.invoke_fn(task.context, .{ .request = .{ .id = "inbox-task", .command = commands.inbox_read_task, .payload = payload }, .source = source }, responder);
            try std.testing.expectEqual(case[1], std.mem.indexOf(u8, capture.response.?, "\"answered\":true") != null);
        }
        // A file is named by its id only; the Renderer never supplies an address.
        const file = native_dispatcher.async_registry.find(commands.inbox_open_file).?;
        for ([_]struct { []const u8, bool }{
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"fileId\":\"9830\"}", true },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"fileId\":\"9830\",\"downloadUrl\":\"http://evil.test\"}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"0\",\"fileId\":\"9830\"}", false },
            .{ "{\"generation\":\"999\",\"binding\":\"4\",\"requestId\":\"9\",\"fileId\":\"9830\"}", false },
        }) |case| {
            const payload = try std.mem.replaceOwned(u8, std.testing.allocator, case[0], "GEN", generation);
            defer std.testing.allocator.free(payload);
            try file.invoke_fn(file.context, .{ .request = .{ .id = "inbox-file", .command = commands.inbox_open_file, .payload = payload }, .source = source }, responder);
            try std.testing.expectEqual(case[1], std.mem.indexOf(u8, capture.response.?, "\"answered\":true") != null);
        }
        // A message names its conversation, never an address or a URL; a
        // long text is bounded by the Bridge message alone.
        const send = native_dispatcher.async_registry.find(commands.inbox_send).?;
        const long_text = try std.testing.allocator.alloc(u8, 64 * 1024);
        defer std.testing.allocator.free(long_text);
        @memset(long_text, 'x');
        const long_payload = try std.fmt.allocPrint(std.testing.allocator, "{{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"text\":\"{s}\",\"requestKey\":\"11111111-2222-4333-8444-555555555555\"}}", .{long_text});
        defer std.testing.allocator.free(long_payload);
        for ([_]struct { []const u8, bool }{
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"text\":\"hi\",\"requestKey\":\"11111111-2222-4333-8444-555555555555\"}", true },
            .{ long_payload, true },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"bob\",\"text\":\"hi\",\"requestKey\":\"11111111-2222-4333-8444-555555555555\"}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":null,\"text\":\"hi\",\"requestKey\":\"11111111-2222-4333-8444-555555555555\"}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"username\":\"bob\",\"text\":\"hi\",\"requestKey\":\"11111111-2222-4333-8444-555555555555\"}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"text\":\"hi\",\"requestKey\":\"11111111-2222-4333-8444-555555555555\",\"to\":[\"x\"]}", false },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"text\":\"hi\"}", false },
            .{ "{\"generation\":\"999\",\"binding\":\"4\",\"requestId\":\"9\",\"peerId\":\"ann\",\"text\":\"hi\",\"requestKey\":\"11111111-2222-4333-8444-555555555555\"}", false },
        }) |case| {
            const payload = try std.mem.replaceOwned(u8, std.testing.allocator, case[0], "GEN", generation);
            defer std.testing.allocator.free(payload);
            try send.invoke_fn(send.context, .{ .request = .{ .id = "inbox-send", .command = commands.inbox_send, .payload = payload }, .source = source }, responder);
            try std.testing.expectEqual(case[1], std.mem.indexOf(u8, capture.response.?, "\"answered\":true") != null);
        }
        // A connection failure is reported from the startup window with no
        // App generation, and then never with a session; a session is
        // staged and submitted on the current connection only.
        const submit = native_dispatcher.async_registry.find(commands.feedback_submit).?;
        for ([_]struct { []const u8, native_sdk.platform.WindowId, bool }{
            .{ "{\"requestId\":\"1\",\"delivery\":\"upload\",\"kind\":\"error\",\"description\":\"\",\"key\":\"11111111-2222-4333-8444-555555555555\",\"diagnostics\":{\"source\":\"connection\",\"code\":\"connection.failed\"}}", 3, true },
            .{ "{\"requestId\":\"1\",\"delivery\":\"upload\",\"kind\":\"error\",\"description\":\"\",\"key\":\"11111111-2222-4333-8444-555555555555\"}", 4, false },
            .{ "{\"requestId\":\"1\",\"delivery\":\"upload\",\"kind\":\"bug\",\"description\":\"x\",\"key\":\"11111111-2222-4333-8444-555555555555\",\"transcriptBytes\":\"5\"}", 3, false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"delivery\":\"archive\",\"kind\":\"bug\",\"description\":\"x\",\"key\":\"11111111-2222-4333-8444-555555555555\",\"transcriptBytes\":\"5\"}", 3, true },
            .{ "{\"generation\":\"999\",\"requestId\":\"1\",\"delivery\":\"upload\",\"kind\":\"bug\",\"description\":\"x\",\"key\":\"11111111-2222-4333-8444-555555555555\"}", 3, false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"delivery\":\"upload\",\"kind\":\"bug\",\"description\":\"x\",\"key\":\"11111111-2222-4333-8444-555555555555\",\"transcript\":\"raw\"}", 3, false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"delivery\":\"upload\",\"kind\":\"bug\",\"description\":\"x\",\"key\":\"11111111-2222-4333-8444-555555555555\",\"taskId\":\"3\",\"runId\":\"7\"}", 3, true },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"delivery\":\"upload\",\"kind\":\"bug\",\"description\":\"x\",\"key\":\"11111111-2222-4333-8444-555555555555\",\"taskId\":\"three\"}", 3, false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"delivery\":\"upload\",\"kind\":\"error\",\"description\":\"\",\"key\":\"11111111-2222-4333-8444-555555555555\",\"automatic\":true,\"diagnostics\":{\"source\":\"run\",\"category\":\"server_error\"}}", 3, true },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"delivery\":\"upload\",\"kind\":\"error\",\"description\":\"\",\"key\":\"11111111-2222-4333-8444-555555555555\",\"automatic\":true,\"diagnostics\":{\"source\":\"crash\"}}", 3, false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"delivery\":\"upload\",\"kind\":\"error\",\"description\":\"\",\"key\":\"11111111-2222-4333-8444-555555555555\",\"diagnostics\":{\"source\":\"abnormal_exit\"}}", 3, false },
        }) |case| {
            const payload = try std.mem.replaceOwned(u8, std.testing.allocator, case[0], "GEN", generation);
            defer std.testing.allocator.free(payload);
            try submit.invoke_fn(submit.context, .{ .request = .{ .id = "feedback", .command = commands.feedback_submit, .payload = payload }, .source = .{ .origin = "zero://app", .window_id = case[1] } }, responder);
            try std.testing.expectEqual(case[2], std.mem.indexOf(u8, capture.response.?, "\"answered\":true") != null);
        }
        const staged_payload = try std.fmt.allocPrint(std.testing.allocator, "{{\"generation\":\"{s}\",\"key\":\"11111111-2222-4333-8444-555555555555\",\"offset\":\"0\",\"text\":\"hello\"}}", .{generation});
        defer std.testing.allocator.free(staged_payload);
        const staged_request = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":\"stage\",\"command\":\"metawork.feedback.stage\",\"payload\":{s}}}", .{staged_payload});
        defer std.testing.allocator.free(staged_request);
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch(staged_request, source, &response), "\"stagedBytes\":\"5\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"stage\",\"command\":\"metawork.feedback.stage\",\"payload\":{\"generation\":\"999\",\"key\":\"k\",\"offset\":\"0\",\"text\":\"x\"}}", source, &response), "stagedBytes") == null);
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"describe\",\"command\":\"metawork.feedback.describe\",\"payload\":{}}", source, &response), "{\"detailLogs\":false,\"automaticReports\":true}") != null);
        const SettingsHarness = struct {
            view: SettingsView = .{ .display_language = null, .automatic_error_reports = true, .model_setup_introduced = false, .available = true },
            accept: bool = true,
            imported: ?SettingsChange = null,
            shares: ?bool = null,

            fn describe(context: *anyopaque) SettingsView {
                const self: *@This() = @ptrCast(@alignCast(context));
                return self.view;
            }
            fn update(context: *anyopaque, change: SettingsChange) bool {
                const self: *@This() = @ptrCast(@alignCast(context));
                if (!self.accept) return false;
                if (change.display_language) |value| self.view.display_language = value;
                if (change.automatic_error_reports) |value| self.view.automatic_error_reports = value;
                if (change.model_setup_introduced) |value| self.view.model_setup_introduced = value;
                if (change.share_new_tasks) |value| self.shares = value;
                return true;
            }
            fn importLegacy(context: *anyopaque, change: SettingsChange) bool {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.imported = change;
                return self.accept;
            }
        };
        var settings_harness: SettingsHarness = .{};
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"settings\",\"command\":\"metawork.settings.describe\",\"payload\":{}}", source, &response), "displayLanguage") == null);
        dispatcher.setSettingsHost(.{ .context = &settings_harness, .describe_fn = SettingsHarness.describe, .update_fn = SettingsHarness.update, .import_legacy_fn = SettingsHarness.importLegacy });
        defer dispatcher.setSettingsHost(null);
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"settings\",\"command\":\"metawork.settings.describe\",\"payload\":{}}", source, &response), "{\"displayLanguage\":null,\"automaticErrorReports\":true,\"modelSetupIntroduced\":false,\"available\":true}") != null);
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{\"automaticErrorReports\":false}}", source, &response), "{\"accepted\":true,\"settings\":{\"displayLanguage\":null,\"automaticErrorReports\":false,\"modelSetupIntroduced\":false,\"available\":true}}") != null);
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{\"displayLanguage\":\"zh-CN\"}}", source, &response), "\"displayLanguage\":\"zh-CN\"") != null);
        // One change per update, a known language, no other fields.
        for ([_][]const u8{
            "{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{\"automaticErrorReports\":true,\"modelSetupIntroduced\":true}}",
            "{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{}}",
            "{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{\"displayLanguage\":\"fr-FR\"}}",
            "{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{\"automaticErrorReports\":\"false\"}}",
            "{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{\"theme\":\"dark\"}}",
            "{\"id\":\"settings\",\"command\":\"metawork.settings.importLegacy\",\"payload\":{}}",
            "{\"id\":\"settings\",\"command\":\"metawork.settings.importLegacy\",\"payload\":{\"shareNewTasks\":false}}",
            "{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{\"shareNewTasks\":false,\"modelSetupIntroduced\":true}}",
        }) |request| try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch(request, source, &response), "\"accepted\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"settings\",\"command\":\"metawork.settings.importLegacy\",\"payload\":{\"automaticErrorReports\":false,\"modelSetupIntroduced\":true}}", source, &response), "\"accepted\":true") != null);
        try std.testing.expectEqual(false, settings_harness.imported.?.automatic_error_reports.?);
        try std.testing.expectEqual(true, settings_harness.imported.?.model_setup_introduced.?);
        try std.testing.expect(settings_harness.imported.?.display_language == null);
        try std.testing.expect(settings_harness.shares == null);
        for ([_]bool{ false, true }) |shares| {
            const request = if (shares) "{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{\"shareNewTasks\":true}}" else "{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{\"shareNewTasks\":false}}";
            try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch(request, source, &response), "\"accepted\":true") != null);
            try std.testing.expectEqual(shares, settings_harness.shares.?);
        }
        settings_harness.accept = false;
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"settings\",\"command\":\"metawork.settings.update\",\"payload\":{\"modelSetupIntroduced\":true}}", source, &response), "{\"accepted\":false,\"settings\":{\"displayLanguage\":\"zh-CN\",\"automaticErrorReports\":false,\"modelSetupIntroduced\":false,\"available\":true}}") != null);
        const ConfigRecoveryHarness = struct {
            pending: std.EnumSet(config_file.Config) = .initMany(&.{ .scheduled_tasks, .settings }),

            fn describe(context: *anyopaque) std.EnumSet(config_file.Config) {
                const self: *@This() = @ptrCast(@alignCast(context));
                return self.pending;
            }
            fn acknowledge(context: *anyopaque, seen: std.EnumSet(config_file.Config)) void {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.pending = self.pending.differenceWith(seen);
            }
        };
        var config_recovery_harness: ConfigRecoveryHarness = .{};
        dispatcher.setConfigRecoveryHost(.{ .context = &config_recovery_harness, .pending_fn = ConfigRecoveryHarness.describe, .acknowledge_fn = ConfigRecoveryHarness.acknowledge });
        defer dispatcher.setConfigRecoveryHost(null);
        for ([_][2][]const u8{
            .{ "describe\",\"payload\":{}}", "{\"configs\":[\"scheduled_tasks\",\"settings\"]}" },
            .{ "acknowledge\",\"payload\":{\"configs\":[\"settings\"]}}", "{\"configs\":[\"scheduled_tasks\"]}" },
            .{ "acknowledge\",\"payload\":{\"configs\":[\"scheduled_tasks\"]}}", "{\"configs\":[]}" },
        }) |case| {
            var request: [256]u8 = undefined;
            const text = try std.fmt.bufPrint(&request, "{{\"id\":\"recovery\",\"command\":\"metawork.configRecovery.{s}", .{case[0]});
            try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch(text, source, &response), case[1]) != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"recovery\",\"command\":\"metawork.configRecovery.acknowledge\",\"payload\":{\"configs\":[\"history\"]}}", source, &response), "configs") == null);
        // Transition T4: without a host there is nothing to import; with one,
        // each action reaches it and its answer comes back as recorded.
        const describe_legacy = "{\"id\":\"legacy\",\"command\":\"metawork.identity.legacyCredentials\",\"payload\":{\"action\":\"describe\"}}";
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch(describe_legacy, source, &response), "{\"items\":0,\"notice\":false,\"requested\":false,\"signIn\":false}") != null);
        const LegacyCredentialsHarness = struct {
            last: ?LegacyCredentialsAction = null,
            fail: bool = false,
            fn run(context: *anyopaque, action: LegacyCredentialsAction) ?LegacyCredentialsView {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.last = action;
                if (self.fail) return null;
                return .{ .items = 2, .notice = action == .describe, .requested = action == .request, .sign_in = true };
            }
        };
        var legacy_harness: LegacyCredentialsHarness = .{};
        dispatcher.setLegacyCredentialsHost(.{ .context = &legacy_harness, .run_fn = LegacyCredentialsHarness.run });
        defer dispatcher.setLegacyCredentialsHost(null);
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch(describe_legacy, source, &response), "{\"items\":2,\"notice\":true,\"requested\":false,\"signIn\":true}") != null);
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"legacy\",\"command\":\"metawork.identity.legacyCredentials\",\"payload\":{\"action\":\"request\"}}", source, &response), "{\"items\":2,\"notice\":false,\"requested\":true,\"signIn\":true}") != null);
        try std.testing.expectEqual(LegacyCredentialsAction.request, legacy_harness.last.?);
        legacy_harness.last = null;
        for ([_][]const u8{
            "{\"id\":\"legacy\",\"command\":\"metawork.identity.legacyCredentials\",\"payload\":{}}",
            "{\"id\":\"legacy\",\"command\":\"metawork.identity.legacyCredentials\",\"payload\":{\"action\":\"import\"}}",
            "{\"id\":\"legacy\",\"command\":\"metawork.identity.legacyCredentials\",\"payload\":{\"action\":\"describe\",\"items\":3}}",
        }) |request| try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch(request, source, &response), "\"items\"") == null);
        try std.testing.expect(legacy_harness.last == null);
        legacy_harness.fail = true;
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch(describe_legacy, source, &response), "\"items\"") == null);
        // Drafts: describe answers from the host; reads, writes and the
        // legacy import reach it only for the current connection, with a
        // slot naming exactly one id and a value of the slot's own shape.
        const DraftsHarness = struct {
            reads: usize = 0,
            writes: usize = 0,
            removes: usize = 0,
            imported: usize = 0,
            last_text: [16]u8 = undefined,
            last_text_len: usize = 0,

            fn describe(_: *anyopaque, output: []u8) anyerror![]const u8 {
                return std.fmt.bufPrint(output, "{{\"available\":true,\"store\":\"00112233445566778899aabbccddeeff\",\"tasks\":[\"7\"],\"projects\":[],\"handoffs\":[]}}", .{});
            }
            fn read(context: *anyopaque, reply: native_sdk.bridge.AsyncResponder, id: []const u8, request_id: u64, _: drafts.Slot) bool {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.reads += 1;
                var buffer: [96]u8 = undefined;
                reply.success(id, std.fmt.bufPrint(&buffer, "{{\"requestId\":\"{d}\",\"state\":\"missing\",\"value\":null}}", .{request_id}) catch unreachable) catch {};
                return true;
            }
            fn write(context: *anyopaque, reply: native_sdk.bridge.AsyncResponder, id: []const u8, request_id: u64, _: drafts.Slot, value: ?drafts.Value) bool {
                const self: *@This() = @ptrCast(@alignCast(context));
                if (value) |v| {
                    self.writes += 1;
                    const text = v.task.text.text;
                    self.last_text_len = @min(text.len, self.last_text.len);
                    @memcpy(self.last_text[0..self.last_text_len], text[0..self.last_text_len]);
                } else self.removes += 1;
                var buffer: [96]u8 = undefined;
                reply.success(id, std.fmt.bufPrint(&buffer, "{{\"requestId\":\"{d}\",\"outcome\":\"saved\"}}", .{request_id}) catch unreachable) catch {};
                return true;
            }
            fn importLegacy(context: *anyopaque, reply: native_sdk.bridge.AsyncResponder, id: []const u8, _: u64, items: []const drafts.legacy_handoff_import.Item) bool {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.imported += items.len;
                reply.success(id, "{\"outcomes\":[]}") catch {};
                return true;
            }
        };
        var drafts_harness: DraftsHarness = .{};
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"drafts\",\"command\":\"metawork.drafts.describe\",\"payload\":{}}", source, &response), "\"available\":false") != null);
        dispatcher.setDraftsHost(.{ .context = &drafts_harness, .describe_fn = DraftsHarness.describe, .read_fn = DraftsHarness.read, .write_fn = DraftsHarness.write, .import_legacy_fn = DraftsHarness.importLegacy });
        defer dispatcher.setDraftsHost(null);
        try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch("{\"id\":\"drafts\",\"command\":\"metawork.drafts.describe\",\"payload\":{}}", source, &response), "\"tasks\":[\"7\"]") != null);
        const draft_read = native_dispatcher.async_registry.find(commands.drafts_read).?;
        const draft_write = native_dispatcher.async_registry.find(commands.drafts_write).?;
        const draft_import = native_dispatcher.async_registry.find(commands.drafts_import_legacy).?;
        for ([_]struct { []const u8, bool }{
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"slot\":{\"kind\":\"task\",\"taskId\":\"7\"}}", true },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"slot\":{\"kind\":\"new\",\"project\":\"unscoped\"}}", true },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"slot\":{\"kind\":\"handoff\",\"operationId\":\"0123456789abcdef0123456789abcdef\"}}", true },
            .{ "{\"generation\":\"999\",\"requestId\":\"1\",\"slot\":{\"kind\":\"task\",\"taskId\":\"7\"}}", false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"0\",\"slot\":{\"kind\":\"task\",\"taskId\":\"7\"}}", false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"slot\":{\"kind\":\"task\",\"taskId\":\"07\"}}", false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"slot\":{\"kind\":\"task\",\"taskId\":\"7\",\"project\":\"3\"}}", false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"slot\":{\"kind\":\"handoff\",\"operationId\":\"ABCDEF\"}}", false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"1\",\"slot\":{\"kind\":\"workspace\",\"project\":\"3\"}}", false },
        }) |case| {
            const payload = try std.mem.replaceOwned(u8, std.testing.allocator, case[0], "GEN", generation);
            defer std.testing.allocator.free(payload);
            try draft_read.invoke_fn(draft_read.context, .{ .request = .{ .id = "draft-read", .command = commands.drafts_read, .payload = payload }, .source = source }, responder);
            try std.testing.expectEqual(case[1], std.mem.indexOf(u8, capture.response.?, "\"state\":\"missing\"") != null);
        }
        try std.testing.expectEqual(@as(usize, 3), drafts_harness.reads);
        for ([_]struct { []const u8, bool }{
            .{ "{\"generation\":\"GEN\",\"requestId\":\"2\",\"slot\":{\"kind\":\"task\",\"taskId\":\"7\"},\"value\":{\"draft\":{\"kind\":\"text\",\"text\":\"hello\",\"quotes\":[],\"attachmentsReloadRequired\":false}}}", true },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"2\",\"slot\":{\"kind\":\"task\",\"taskId\":\"7\"},\"value\":null}", true },
            // A New task value in a Task slot, an unknown key, a missing flag.
            .{ "{\"generation\":\"GEN\",\"requestId\":\"2\",\"slot\":{\"kind\":\"task\",\"taskId\":\"7\"},\"value\":{\"directory\":{\"kind\":\"project_default\"},\"draft\":{\"kind\":\"text\",\"text\":\"\",\"quotes\":[],\"attachmentsReloadRequired\":false},\"originalMessage\":null}}", false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"2\",\"slot\":{\"kind\":\"task\",\"taskId\":\"7\"},\"value\":{\"draft\":{\"kind\":\"text\",\"text\":\"x\",\"quotes\":[],\"attachmentsReloadRequired\":false,\"attachments\":[]}}}", false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"2\",\"slot\":{\"kind\":\"task\",\"taskId\":\"7\"},\"value\":{\"draft\":{\"kind\":\"text\",\"text\":\"x\"}}}", false },
            .{ "{\"generation\":\"GEN\",\"requestId\":\"2\",\"slot\":{\"kind\":\"task\",\"taskId\":\"7\"}}", false },
        }) |case| {
            const payload = try std.mem.replaceOwned(u8, std.testing.allocator, case[0], "GEN", generation);
            defer std.testing.allocator.free(payload);
            try draft_write.invoke_fn(draft_write.context, .{ .request = .{ .id = "draft-write", .command = commands.drafts_write, .payload = payload }, .source = source }, responder);
            try std.testing.expectEqual(case[1], std.mem.indexOf(u8, capture.response.?, "\"outcome\":\"saved\"") != null);
        }
        try std.testing.expectEqual(@as(usize, 1), drafts_harness.writes);
        try std.testing.expectEqual(@as(usize, 1), drafts_harness.removes);
        try std.testing.expectEqualStrings("hello", drafts_harness.last_text[0..drafts_harness.last_text_len]);
        {
            const payload = try std.mem.replaceOwned(u8, std.testing.allocator,
                \\{"generation":"GEN","requestId":"3","items":[
                \\{"operationId":"0123456789abcdef0123456789abcdef","record":{"source":{"account":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","referenced":"T-1","canonical":"T-1"},"title":null,"aliases":["T-1"],"model":null,"pendingWorkspace":null},"content":null},
                \\{"operationId":"not-an-operation","record":{},"content":null}]}
            , "GEN", generation);
            defer std.testing.allocator.free(payload);
            try draft_import.invoke_fn(draft_import.context, .{ .request = .{ .id = "draft-import", .command = commands.drafts_import_legacy, .payload = payload }, .source = source }, responder);
            try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"outcomes\"") != null);
            // The item that does not decode never reaches the host.
            try std.testing.expectEqual(@as(usize, 1), drafts_harness.imported);
        }
        const people = native_dispatcher.async_registry.find(commands.inbox_list_people).?;
        for ([_]struct { []const u8, bool }{
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\"}", true },
            .{ "{\"generation\":\"GEN\",\"binding\":\"4\",\"requestId\":\"9\",\"who\":\"x\"}", false },
            .{ "{\"generation\":\"999\",\"binding\":\"4\",\"requestId\":\"9\"}", false },
        }) |case| {
            const payload = try std.mem.replaceOwned(u8, std.testing.allocator, case[0], "GEN", generation);
            defer std.testing.allocator.free(payload);
            try people.invoke_fn(people.context, .{ .request = .{ .id = "inbox-people", .command = commands.inbox_list_people, .payload = payload }, .source = source }, responder);
            try std.testing.expectEqual(case[1], std.mem.indexOf(u8, capture.response.?, "\"answered\":true") != null);
        }
    }
    const inbox_breaks = harness.inbox_cancels;
    dispatcher.breakConnection();
    try std.testing.expectEqual(inbox_breaks + 1, harness.inbox_cancels);
    const disconnected_link = native_dispatcher.dispatch("{\"id\":\"link-after-disconnect\",\"command\":\"metawork.host.links.openExternal\",\"payload\":{\"url\":\"https://example.com/\"}}", source, &response);
    try std.testing.expect(std.mem.indexOf(u8, disconnected_link, "\"handler_failed\"") != null);
    _ = native_dispatcher.dispatch("{\"id\":\"update-reconnect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, &response);
    for ([_][]const u8{
        "{\"id\":\"open-https\",\"command\":\"metawork.host.links.openExternal\",\"payload\":{\"url\":\"https://example.com/a?q=1#result\"}}",
        "{\"id\":\"open-http\",\"command\":\"metawork.host.links.openExternal\",\"payload\":{\"url\":\"http://localhost:3000/\"}}",
        "{\"id\":\"open-mail\",\"command\":\"metawork.host.links.openExternal\",\"payload\":{\"url\":\"mailto:test@example.com?subject=MetaWork\"}}",
    }) |request| {
        const opened = native_dispatcher.dispatch(request, source, &response);
        try std.testing.expect(std.mem.indexOf(u8, opened, "\"outcome\":\"opened\"") != null);
    }
    try std.testing.expectEqual(@as(usize, 3), harness.external_link_calls);
    for ([_][]const u8{
        "{\"id\":\"relative-link\",\"command\":\"metawork.host.links.openExternal\",\"payload\":{\"url\":\"docs/help\"}}",
        "{\"id\":\"credential-link\",\"command\":\"metawork.host.links.openExternal\",\"payload\":{\"url\":\"https://user:secret@example.com\"}}",
        "{\"id\":\"custom-link\",\"command\":\"metawork.host.links.openExternal\",\"payload\":{\"url\":\"metawork://settings\"}}",
        "{\"id\":\"newline-mail\",\"command\":\"metawork.host.links.openExternal\",\"payload\":{\"url\":\"mailto:test@example.com?subject=a%0Abcc:x\"}}",
    }) |request| {
        const rejected = native_dispatcher.dispatch(request, source, &response);
        try std.testing.expect(std.mem.indexOf(u8, rejected, "\"outcome\":\"rejected\"") != null);
    }
    try std.testing.expectEqual(@as(usize, 3), harness.external_link_calls);
    harness.external_link_error = error.SystemHandlerUnavailable;
    var link_records: log.testing.Records = .{};
    const previous_sink = dispatcher.log_sink;
    dispatcher.log_sink = link_records.sink();
    const unavailable_link = native_dispatcher.dispatch(
        "{\"id\":\"unavailable-link\",\"command\":\"metawork.host.links.openExternal\",\"payload\":{\"url\":\"https://example.com\"}}",
        source,
        &response,
    );
    dispatcher.log_sink = previous_sink;
    try std.testing.expect(std.mem.indexOf(u8, unavailable_link, "\"outcome\":\"unavailable\"") != null);
    try std.testing.expectEqual(@as(usize, 4), harness.external_link_calls);
    // The answer is `unavailable`; the one record says why, never the address.
    try std.testing.expectEqual(@as(usize, 1), link_records.count);
    try link_records.expect(0, .@"bridge.command_failed", .@"error", .{ .origin = "environment", .command = commands.open_external_link, .@"error" = "SystemHandlerUnavailable" });
    harness.external_link_error = null;
    {
        const WebPages = struct {
            opened: usize = 0,
            placed: usize = 0,
            hidden: usize = 0,
            acted: ?web_page.Action = null,
            closed: usize = 0,
            resets: usize = 0,
            failure: ?anyerror = null,

            fn from(context: *anyopaque) *@This() {
                return @ptrCast(@alignCast(context));
            }
            fn open(context: *anyopaque, page: u64, url: []const u8, bounds: web_page.Bounds) anyerror!web_page.Outcome {
                const self = from(context);
                try std.testing.expectEqual(@as(u64, 7), page);
                try std.testing.expect(validWebAddress(url));
                try std.testing.expectEqual(@as(f64, 1.5), bounds.scale);
                self.opened += 1;
                return self.failure orelse .accepted;
            }
            fn place(context: *anyopaque, _: u64, bounds: ?web_page.Bounds) anyerror!web_page.Outcome {
                if (bounds == null) from(context).hidden += 1 else from(context).placed += 1;
                return .missing;
            }
            fn act(context: *anyopaque, _: u64, action: web_page.Action) anyerror!web_page.Outcome {
                from(context).acted = action;
                return .accepted;
            }
            fn close(context: *anyopaque, _: u64) void {
                from(context).closed += 1;
            }
            fn reset(context: *anyopaque) void {
                from(context).resets += 1;
            }
        };
        var pages: WebPages = .{};
        dispatcher.setWebPageHost(.{ .context = &pages, .open_fn = WebPages.open, .place_fn = WebPages.place, .act_fn = WebPages.act, .close_fn = WebPages.close, .reset_fn = WebPages.reset });
        defer dispatcher.setWebPageHost(null);
        const connected = dispatcher.productDelivery().connectedGeneration().?;
        const bounds = "{\"x\":700,\"y\":90.5,\"width\":400,\"height\":600,\"scale\":1.5}";
        const Case = struct { command: []const u8, rest: []const u8, reply: []const u8, stale: bool = false };
        for ([_]Case{
            .{ .command = commands.web_page_open, .rest = "\"pageId\":\"7\",\"url\":\"https://example.com/a?b=1\",\"bounds\":" ++ bounds, .reply = "\"outcome\":\"accepted\"" },
            // The Host judges the address again, whatever the Renderer did.
            .{ .command = commands.web_page_open, .rest = "\"pageId\":\"7\",\"url\":\"https://user:secret@example.com/\",\"bounds\":" ++ bounds, .reply = "\"outcome\":\"rejected\"" },
            .{ .command = commands.web_page_open, .rest = "\"pageId\":\"7\",\"url\":\"mailto:test@example.com\",\"bounds\":" ++ bounds, .reply = "\"outcome\":\"rejected\"" },
            .{ .command = commands.web_page_open, .rest = "\"pageId\":\"7\",\"url\":\"file:///C:/a.html\",\"bounds\":" ++ bounds, .reply = "\"outcome\":\"rejected\"" },
            .{ .command = commands.web_page_open, .rest = "\"pageId\":\"0\",\"url\":\"https://example.com/\",\"bounds\":" ++ bounds, .reply = "\"handler_failed\"" },
            // A request names a tab, never a view.
            .{ .command = commands.web_page_open, .rest = "\"pageId\":\"main\",\"url\":\"https://example.com/\",\"bounds\":" ++ bounds, .reply = "\"handler_failed\"" },
            .{ .command = commands.web_page_open, .rest = "\"pageId\":\"7\",\"label\":\"main\",\"url\":\"https://example.com/\",\"bounds\":" ++ bounds, .reply = "\"handler_failed\"" },
            .{ .command = commands.web_page_open, .rest = "\"pageId\":\"7\",\"url\":\"https://example.com/\",\"bounds\":" ++ bounds, .reply = "\"handler_failed\"", .stale = true },
            .{ .command = commands.web_page_place, .rest = "\"pageId\":\"7\",\"bounds\":" ++ bounds, .reply = "\"outcome\":\"missing\"" },
            .{ .command = commands.web_page_place, .rest = "\"pageId\":\"7\",\"bounds\":null", .reply = "\"outcome\":\"missing\"" },
            .{ .command = commands.web_page_place, .rest = "\"pageId\":\"7\"", .reply = "\"handler_failed\"" },
            .{ .command = commands.web_page_place, .rest = "\"pageId\":\"7\",\"bounds\":{\"x\":-1,\"y\":0,\"width\":1,\"height\":1,\"scale\":1}", .reply = "\"handler_failed\"" },
            .{ .command = commands.web_page_act, .rest = "\"pageId\":\"7\",\"action\":\"reload\"", .reply = "\"outcome\":\"accepted\"" },
            .{ .command = commands.web_page_act, .rest = "\"pageId\":\"7\",\"action\":\"print\"", .reply = "\"handler_failed\"" },
            .{ .command = commands.web_page_close, .rest = "\"pageId\":\"7\"", .reply = "\"outcome\":\"accepted\"" },
        }) |case| {
            var request_storage: [512]u8 = undefined;
            const request = try std.fmt.bufPrint(&request_storage, "{{\"id\":\"web-page\",\"command\":\"{s}\",\"payload\":{{\"generation\":\"{d}\",{s}}}}}", .{ case.command, connected + @intFromBool(case.stale), case.rest });
            try std.testing.expect(std.mem.indexOf(u8, native_dispatcher.dispatch(request, source, &response), case.reply) != null);
        }
        try std.testing.expectEqual(WebPages{ .opened = 1, .placed = 1, .hidden = 1, .acted = .reload, .closed = 1 }, pages);

        pages.failure = error.CreateFailed;
        var page_records: log.testing.Records = .{};
        dispatcher.log_sink = page_records.sink();
        var request_storage: [512]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_storage, "{{\"id\":\"web-page\",\"command\":\"" ++ commands.web_page_open ++ "\",\"payload\":{{\"generation\":\"{d}\",\"pageId\":\"7\",\"url\":\"https://example.com/private\",\"bounds\":{s}}}}}", .{ connected, bounds });
        const failed = native_dispatcher.dispatch(request, source, &response);
        dispatcher.log_sink = previous_sink;
        try std.testing.expect(std.mem.indexOf(u8, failed, "\"outcome\":\"unavailable\"") != null);
        try std.testing.expectEqual(@as(usize, 1), page_records.count);
        try page_records.expect(0, .@"bridge.command_failed", .@"error", .{ .origin = "environment", .command = commands.web_page_open, .@"error" = "CreateFailed" });

        // A document that starts over leaves no page, before it connects.
        _ = native_dispatcher.dispatch("{\"id\":\"web-page-document\",\"command\":\"metawork.host.windowChrome.connect\",\"payload\":{}}", source, &response);
        try std.testing.expectEqual(@as(usize, 1), pages.resets);
        pages.resets = 0;
        // Nor does a connection that is replaced or ends.
        _ = native_dispatcher.dispatch("{\"id\":\"web-page-reconnect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, &response);
        try std.testing.expectEqual(@as(usize, 1), pages.resets);
        dispatcher.breakConnection();
        try std.testing.expectEqual(@as(usize, 2), pages.resets);
        _ = native_dispatcher.dispatch("{\"id\":\"web-page-reconnect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, &response);
    }
    var recovery_request_storage: [256]u8 = undefined;
    const task_recovery_request = try std.fmt.bufPrint(
        &recovery_request_storage,
        "{{\"id\":\"recover-task-history\",\"command\":\"metawork.tasks.recoverHistory\",\"payload\":{{\"expectedRevision\":\"{d}\"}}}}",
        .{initial_revision},
    );
    const task_recovery = native_dispatcher.dispatch(
        task_recovery_request,
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        task_recovery,
        "\"outcome\":\"unavailable\"",
    ) != null);
    const schedule_recovery_request = try std.fmt.bufPrint(
        &recovery_request_storage,
        "{{\"id\":\"recover-schedule-store\",\"command\":\"metawork.scheduledTasks.recoverStore\",\"payload\":{{\"expectedRevision\":\"{d}\"}}}}",
        .{initial_revision},
    );
    const schedule_recovery = native_dispatcher.dispatch(
        schedule_recovery_request,
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        schedule_recovery,
        "\"outcome\":\"unavailable\"",
    ) != null);
    const login = native_dispatcher.dispatch(
        "{\"id\":\"login\",\"command\":\"metawork.account.beginLogin\",\"payload\":{}}",
        source,
        &response,
    );
    try std.testing.expectEqual(@as(usize, 1), harness.account_calls);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            login,
            "\"accepted\":true,\"errorCode\":\"none\",\"attemptId\":\"41\"",
        ) != null,
    );
    const foreign_origin = native_sdk.bridge.Source{
        .origin = "https://attacker.invalid",
        .window_id = source.window_id,
    };
    const denied_origin = native_dispatcher.dispatch(
        "{\"id\":\"foreign\",\"command\":\"metawork.account.logout\",\"payload\":{}}",
        foreign_origin,
        &response,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, denied_origin, "\"result\"") == null,
    );
    try std.testing.expectEqual(@as(usize, 1), harness.account_calls);
    const wrong_window = native_sdk.bridge.Source{
        .origin = source.origin,
        .window_id = source.window_id + 1,
    };
    const denied_window = native_dispatcher.dispatch(
        "{\"id\":\"wrong-window\",\"command\":\"metawork.account.logout\",\"payload\":{}}",
        wrong_window,
        &response,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, denied_window, "\"handler_failed\"") != null,
    );
    try std.testing.expectEqual(@as(usize, 1), harness.account_calls);
    const invalid_account_payload = native_dispatcher.dispatch(
        "{\"id\":\"bad-login\",\"command\":\"metawork.account.beginLogin\",\"payload\":{\"extra\":true}}",
        source,
        &response,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, invalid_account_payload, "\"handler_failed\"") !=
            null,
    );
    try std.testing.expectEqual(@as(usize, 1), harness.account_calls);
    const refreshed_summary = native_dispatcher.dispatch(
        "{\"id\":\"refresh-summary\",\"command\":\"metawork.account.refreshSummary\",\"payload\":{}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        refreshed_summary,
        "\"accepted\":true,\"errorCode\":\"none\",\"attemptId\":\"41\"",
    ) != null);
    try std.testing.expectEqual(@as(usize, 2), harness.account_calls);
    const invalid_summary_payload = native_dispatcher.dispatch(
        "{\"id\":\"bad-refresh-summary\",\"command\":\"metawork.account.refreshSummary\",\"payload\":{\"extra\":true}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, invalid_summary_payload, "\"handler_failed\"") != null);
    try std.testing.expectEqual(@as(usize, 2), harness.account_calls);
    const empty_model = native_dispatcher.dispatch(
        "{\"id\":\"empty-model\",\"command\":\"metawork.models.configureMetaskSelection\",\"payload\":{\"sourceId\":\"\",\"modelId\":\"\",\"expectedMetaskSelectionRevision\":\"0\",\"expectedSourceGeneration\":\"0\",\"expectedCatalogGeneration\":\"0\"}}",
        source,
        &response,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, empty_model, "\"permission_denied\"") != null,
    );
    try std.testing.expectEqual(@as(usize, 2), harness.account_calls);
    const image_revision = control.currentRevision();
    const retired_image_setting = native_dispatcher.dispatch(
        "{\"id\":\"image-setting\",\"command\":\"metawork.models.configureMetaskImageSelection\",\"payload\":{\"modelId\":\"other-image\",\"expectedSelectionRevision\":\"0\",\"expectedCatalogGeneration\":\"0\"}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, retired_image_setting, "\"permission_denied\"") != null);
    try std.testing.expectEqual(image_revision, control.currentRevision());
    try std.testing.expectEqual(@as(usize, 2), harness.account_calls);
    const forwarded_selection = native_dispatcher.dispatch(
        "{\"id\":\"refresh-models\",\"command\":\"metawork.models.refreshCatalog\",\"payload\":{}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        forwarded_selection,
        "\"accepted\":true",
    ) != null);
    try std.testing.expectEqual(@as(usize, 2), harness.account_calls);
    try std.testing.expectEqual(@as(usize, 1), harness.models_calls);
    // A model's effort: an exact payload, and one answer per refusal.
    var effort_request_storage: [256]u8 = undefined;
    for ([_]struct { effort: []const u8, answer: []const u8 }{
        // The fixture model offers no effort.
        .{ .effort = "\"high\"", .answer = "{\"accepted\":false,\"errorCode\":\"unavailable\"}" },
        .{ .effort = "\"none\"", .answer = "\"handler_failed\"" },
        .{ .effort = "\"turbo\"", .answer = "\"handler_failed\"" },
        .{ .effort = "null", .answer = "\"handler_failed\"" },
    }) |case| {
        const effort_request = try std.fmt.bufPrint(
            &effort_request_storage,
            "{{\"id\":\"effort\",\"command\":\"metawork.models.setReasoningEffort\",\"payload\":{{\"modelRef\":{{\"sourceId\":\"metask\",\"modelId\":\"fixture-model\"}},\"reasoningEffort\":{s}}}}}",
            .{case.effort},
        );
        const answer = native_dispatcher.dispatch(effort_request, source, &response);
        try std.testing.expect(std.mem.indexOf(u8, answer, case.answer) != null);
    }
    // The same for one Task's own: a refusal names the Task and why.
    for ([_]struct { payload: []const u8, answer: []const u8 }{
        .{ .payload = "{\"taskId\":\"99\",\"modelRef\":{\"sourceId\":\"metask\",\"modelId\":\"fixture-model\"},\"reasoningEffort\":\"high\"}", .answer = "{\"accepted\":false,\"taskId\":\"99\",\"reason\":\"task_unavailable\"}" },
        .{ .payload = "{\"taskId\":\"99\",\"modelRef\":{\"sourceId\":\"metask\",\"modelId\":\"fixture-model\"},\"reasoningEffort\":\"none\"}", .answer = "\"handler_failed\"" },
        .{ .payload = "{\"taskId\":\"99\",\"modelRef\":{\"sourceId\":\"metask\",\"modelId\":\"fixture-model\"},\"reasoningEffort\":null}", .answer = "\"handler_failed\"" },
        .{ .payload = "{\"taskId\":\"0\",\"modelRef\":{\"sourceId\":\"metask\",\"modelId\":\"fixture-model\"},\"reasoningEffort\":\"high\"}", .answer = "\"handler_failed\"" },
        .{ .payload = "{\"taskId\":\"99\",\"modelRef\":{\"sourceId\":\"metask\",\"modelId\":\"\"},\"reasoningEffort\":\"high\"}", .answer = "\"handler_failed\"" },
        .{ .payload = "{\"taskId\":\"99\",\"reasoningEffort\":\"high\"}", .answer = "\"handler_failed\"" },
    }) |case| {
        var request_storage: [256]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_storage, "{{\"id\":\"task-effort\",\"command\":\"metawork.tasks.setReasoningEffort\",\"payload\":{s}}}", .{case.payload});
        try std.testing.expect(std.mem.indexOf(u8, try DialogTestDispatch.run(&harness, native_dispatcher, request, source, &response), case.answer) != null);
    }
    harness.on_main_thread = false;
    _ = native_dispatcher.dispatch(
        "{\"id\":\"wrong-thread\",\"command\":\"metawork.account.logout\",\"payload\":{}}",
        source,
        &response,
    );
    try std.testing.expectEqual(@as(usize, 2), harness.account_calls);
    harness.on_main_thread = true;
    harness.account_result = .rejected(.invalid_state);
    const rejected = native_dispatcher.dispatch(
        "{\"id\":\"state-rejected\",\"command\":\"metawork.account.logout\",\"payload\":{}}",
        source,
        &response,
    );
    try std.testing.expectEqual(@as(usize, 3), harness.account_calls);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            rejected,
            "\"accepted\":false,\"errorCode\":\"invalid_state\",\"attemptId\":null",
        ) != null,
    );
    harness.account_result = .acceptedAttempt(null);
    const retried_refresh = native_dispatcher.dispatch(
        "{\"id\":\"retry-refresh\",\"command\":\"metawork.account.retryRefresh\",\"payload\":{}}",
        source,
        &response,
    );
    try std.testing.expectEqual(@as(usize, 4), harness.account_calls);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            retried_refresh,
            "\"accepted\":true,\"errorCode\":\"none\",\"attemptId\":null",
        ) != null,
    );
    const chosen = try DialogTestDispatch.run(
        &harness,
        native_dispatcher,
        "{\"id\":\"choose\",\"command\":\"metawork.workspaces.choose\",\"payload\":{}}",
        source,
        &response,
    );
    const workspace_start = std.mem.indexOf(u8, chosen, "\"workspaceId\":\"") orelse
        return error.TestUnexpectedResult;
    const digits_start = workspace_start + "\"workspaceId\":\"".len;
    const digits_end = std.mem.indexOfPos(u8, chosen, digits_start, "\"") orelse
        return error.TestUnexpectedResult;
    const workspace_id = try handlers.parseWireId(chosen[digits_start..digits_end]);
    try std.testing.expectEqual(@as(u64, 1), workspace_id);

    var workspace_request_storage: [512]u8 = undefined;
    const refresh_workspace_request = try std.fmt.bufPrint(
        &workspace_request_storage,
        "{{\"id\":\"refresh-skills\",\"command\":\"metawork.workspaces.refreshSkillCatalog\",\"payload\":{{\"workspaceId\":\"{d}\",\"expectedWorkspaceEpoch\":\"1\"}}}}",
        .{workspace_id},
    );
    const refresh_workspace = native_dispatcher.dispatch(
        refresh_workspace_request,
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        refresh_workspace,
        "\"reason\":\"catalog_unavailable\"",
    ) != null);

    const stale_create = try std.fmt.bufPrint(
        &workspace_request_storage,
        "{{\"id\":\"stale-create\",\"command\":\"metawork.tasks.create\",\"payload\":{{\"projectId\":null,\"workspace\":{{\"kind\":\"manual\",\"workspaceId\":\"{d}\",\"expectedWorkspaceEpoch\":\"1\",\"ensureProjectEntry\":true}},\"modelSelection\":{{\"targetModelRef\":{{\"sourceId\":\"metask\",\"modelId\":\"fixture-model\"}},\"expectedSourceGeneration\":\"99\",\"expectedCatalogGeneration\":\"4\"}},\"expectedSkillCatalogRevision\":null,\"expectedSkillSelectionRevision\":null,\"approvalMode\":\"manual\"}}}}",
        .{workspace_id},
    );
    const rejected_create = native_dispatcher.dispatch(
        stale_create,
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        rejected_create,
        "\"reason\":\"model_selection_changed\"",
    ) != null);
    var workspaces: [1]product_control.WorkspaceProjection = undefined;
    const after_rejection = try control.copyWorkspaceProjections(&workspaces);
    try std.testing.expectEqual(@as(usize, 1), after_rejection.len);
    try std.testing.expect(!after_rejection[0].project_entry);

    const automatic_create = native_dispatcher.dispatch(
        "{\"id\":\"automatic-create\",\"command\":\"metawork.tasks.create\",\"payload\":{\"projectId\":null,\"workspace\":{\"kind\":\"automatic\"},\"modelSelection\":{\"targetModelRef\":{\"sourceId\":\"metask\",\"modelId\":\"fixture-model\"},\"expectedSourceGeneration\":\"1\",\"expectedCatalogGeneration\":\"4\"},\"expectedSkillCatalogRevision\":null,\"expectedSkillSelectionRevision\":null,\"approvalMode\":\"manual\"}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        automatic_create,
        "\"reason\":\"workspace_unavailable\"",
    ) != null);

    var request_storage: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(
        &request_storage,
        "{{\"id\":\"create\",\"command\":\"metawork.tasks.create\",\"payload\":{s}}}",
        .{std.mem.trim(u8, @embedFile("task_create_project.fixture"), "\r\n")},
    );
    var lost_response: [32]u8 = undefined;
    _ = native_dispatcher.dispatch(request, source, &lost_response);
    try std.testing.expect(control.currentRevision() > 0);
    try std.testing.expect(harness.wake_calls >= 2);
    try std.testing.expectEqual(@as(?u64, workspace_id), try control.taskProjectId(1));
    const after_creation = try control.copyWorkspaceProjections(&workspaces);
    try std.testing.expect(after_creation[0].project_entry);

    const approval_requests = [_]struct { payload: []const u8, expected: []const u8 }{
        .{ .payload = "{\"id\":\"mode-noop\",\"command\":\"metawork.tasks.setApprovalMode\",\"payload\":{\"taskId\":\"1\",\"targetMode\":\"manual\",\"expectedBindingEpoch\":\"1\",\"expectedApprovalRevision\":\"1\"}}", .expected = "\"accepted\":true,\"taskId\":\"1\",\"approvalRevision\":\"1\",\"reason\":null" },
        .{ .payload = "{\"id\":\"mode-stale-binding\",\"command\":\"metawork.tasks.setApprovalMode\",\"payload\":{\"taskId\":\"1\",\"targetMode\":\"auto_review\",\"expectedBindingEpoch\":\"99\",\"expectedApprovalRevision\":\"1\"}}", .expected = "\"approvalRevision\":null,\"reason\":\"stale_binding\"" },
        .{ .payload = "{\"id\":\"mode-stale-revision\",\"command\":\"metawork.tasks.setApprovalMode\",\"payload\":{\"taskId\":\"1\",\"targetMode\":\"auto_review\",\"expectedBindingEpoch\":\"1\",\"expectedApprovalRevision\":\"99\"}}", .expected = "\"reason\":\"stale_revision\"" },
        .{ .payload = "{\"id\":\"mode-missing\",\"command\":\"metawork.tasks.setApprovalMode\",\"payload\":{\"taskId\":\"99\",\"targetMode\":\"full_access\",\"expectedBindingEpoch\":\"1\",\"expectedApprovalRevision\":\"1\"}}", .expected = "\"reason\":\"task_not_found\"" },
    };
    for (approval_requests) |approval_request| {
        const result = native_dispatcher.dispatch(approval_request.payload, source, &response);
        try std.testing.expect(std.mem.indexOf(u8, result, approval_request.expected) != null);
    }

    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"workspaceRoot\":\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"workspaces\":[{") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"approvalMode\":\"manual\"",
    ) != null);

    const wake_calls_before_receipt = harness.wake_calls;
    const unseen_completion = native_dispatcher.dispatch(
        "{\"id\":\"completion-seen\",\"command\":\"metawork.tasks.markCompletionSeen\",\"payload\":{\"taskId\":\"1\",\"runId\":\"7\"}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        unseen_completion,
        "\"taskId\":\"1\",\"runId\":\"7\",\"marked\":false",
    ) != null);
    try std.testing.expectEqual(wake_calls_before_receipt, harness.wake_calls);
    const invalid_completion = native_dispatcher.dispatch(
        "{\"id\":\"completion-invalid\",\"command\":\"metawork.tasks.markCompletionSeen\",\"payload\":{\"taskId\":\"1\",\"runId\":\"0\"}}",
        source,
        &response,
    );
    try std.testing.expect(std.mem.indexOf(u8, invalid_completion, "\"handler_failed\"") != null);

    harness.account_result = .acceptedAttempt(57);
    const metask_default = native_dispatcher.dispatch(
        "{\"id\":\"models-refresh\",\"command\":\"metawork.models.refreshCatalog\",\"payload\":{}}",
        source,
        &response,
    );
    // Models commands are routed through the Models host and never manufacture
    // an Account attempt identity.
    try std.testing.expectEqual(@as(usize, 4), harness.account_calls);
    try std.testing.expectEqual(@as(usize, 2), harness.models_calls);
    try std.testing.expect(std.mem.indexOf(
        u8,
        metask_default,
        "\"accepted\":true,\"errorCode\":\"none\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, metask_default, "\"57\"") == null);

    const generation = dispatcher.productDelivery().connectedGeneration().?;
    const unused_grant = try dispatcher.grants.issue(generation, source.window_id, workspace_path);
    var disconnect_storage: [256]u8 = undefined;
    const disconnect = try std.fmt.bufPrint(
        &disconnect_storage,
        "{{\"id\":\"disconnect\",\"command\":\"metawork.events.disconnect\",\"payload\":{{\"generation\":\"{d}\"}}}}",
        .{generation},
    );
    const disconnected = native_dispatcher.dispatch(disconnect, source, &response);
    try std.testing.expect(std.mem.indexOf(u8, disconnected, "\"detached\":true") != null);
    try std.testing.expect(dispatcher.connectedWindow() == null);
    var grant_output: [workspace_path_capacity]u8 = undefined;
    try std.testing.expectError(
        error.WorkspaceNotTrusted,
        dispatcher.grants.consume(
            unused_grant,
            source.window_id,
            generation,
            &grant_output,
        ),
    );
}

test "window chrome environment and action ack match the shared Renderer wire fixture" {
    var fixture = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("window_chrome.fixture"), .{});
    defer fixture.deinit();
    var output: [1024]u8 = undefined;
    const environment = try Dispatcher.encodeWindowChromeEnvironment(&output, 7, .{
        .top = 52,
        .left = 72,
        .bottom = 0,
        .right = 138,
        .buttons_x = 0,
        .buttons_y = 0,
        .buttons_width = 138,
        .buttons_height = 52,
        .renderer_controls = true,
        .maximized = false,
    });
    const expected = try std.json.Stringify.valueAlloc(std.testing.allocator, fixture.value.object.get("environment").?, .{});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, environment);
    const expected_ack = try std.json.Stringify.valueAlloc(std.testing.allocator, fixture.value.object.get("handled").?, .{});
    defer std.testing.allocator.free(expected_ack);
    try std.testing.expectEqualStrings(expected_ack, try Dispatcher.encodeWindowChromeHandled(&output, 7));
}

test "a dropped path stages a whole original without a byte round trip" {
    const fixture = @import("lifecycle_fixture");
    var staging = std.testing.tmpDir(.{});
    defer staging.cleanup();
    var sources = std.testing.tmpDir(.{});
    defer sources.cleanup();
    var staging_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const staging_len = try staging.dir.realPath(std.testing.io, &staging_buffer);
    var store = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, staging_buffer[0..staging_len]);
    defer store.deinit();
    // Large enough to cross the copy loop's chunk boundary several times, so
    // the staged original proves the held destination handle wrote every
    // chunk at the right offset.
    const original = "x" ** (200 * 1024);
    try sources.dir.writeFile(std.testing.io, .{ .sub_path = "dropped.txt", .data = original });
    var dropped_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dropped_len = try sources.dir.realPathFile(std.testing.io, "dropped.txt", &dropped_buffer);
    const dropped = dropped_buffer[0..dropped_len];
    var fixture_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer fixture_arena.deinit();
    const Host = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            std.Io.randomSecure(std.testing.io, out) catch return false;
            return true;
        }
    };
    fixture.fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    var configuration = fixture.productControlConfiguration();
    configuration.attachment_store = &store;
    var control_runtime = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
    var dispatcher = try Dispatcher.init(std.testing.allocator, &control_runtime, undefined, undefined, .{
        .attachment_input = .native_paths,
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        // Paths and bytes are the only inputs here; no OS effect is reached.
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer {
        dispatcher.deinit();
        control_runtime.shutdownExecutor();
        runtime.shutdown() catch unreachable;
        control_runtime.deinit();
        runtime.deinit();
    }
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [16 * 1024]u8 = undefined;
    const connect_request = "{\"id\":\"c\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(connect_request, source, &output), "\"mode\":\"native_paths\"") != null);
    const Capture = struct {
        response: ?[]u8 = null,
        calls: usize = 0,
        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, response: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.response) |previous| std.testing.allocator.free(previous);
            self.response = try std.testing.allocator.dupe(u8, response);
            self.calls += 1;
        }
        fn deinit(self: *@This()) void {
            if (self.response) |value| std.testing.allocator.free(value);
        }
        fn invoke(self: *@This(), n: native_sdk.bridge.Dispatcher, source_value: native_sdk.bridge.Source, command: []const u8, payload: []const u8) !void {
            const handler = n.async_registry.find(command).?;
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = "drop-test", .command = command, .payload = payload }, .source = source_value }, .{ .context = self, .source = source_value, .respond_fn = receive });
        }
        fn wait(self: *@This(), control: *product_control.Runtime, boundary: *Dispatcher, count: usize) !void {
            var attempts: usize = 0;
            while (self.calls < count and attempts < 4000) : (attempts += 1) {
                control.drainAttachmentStagingCompletions(boundary.attachmentStagingSink());
                std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expectEqual(count, self.calls);
        }
        fn expect(self: *@This(), text: []const u8) !void {
            if (std.mem.indexOf(u8, self.response.?, text) == null) {
                std.debug.print("expected {s} in drop response {s}\n", .{ text, self.response.? });
                return error.TestUnexpectedResult;
            }
        }
    };
    var capture = Capture{};
    defer capture.deinit();

    // The path entry stages the batch entirely inside the Host: one add, no
    // byte command, and the staged original matches the source exactly.
    const path_begin = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), .{
        .generation = "1",
        .batchId = "1",
        .source = .{ .kind = "native_paths", .paths = [_][]const u8{dropped} },
    }, .{});
    try capture.invoke(native, source, commands.begin_attachment_add, path_begin);
    try capture.wait(&control_runtime, &dispatcher, 1);
    try capture.expect("\"status\":\"ready\"");
    try capture.expect("\"displayName\":\"dropped.txt\"");
    try capture.expect("\"sizeBytes\":\"204800\"");
    try std.testing.expectEqual(@as(usize, original.len), control_runtime.attachments.used_bytes);
    const staged = for (control_runtime.attachments.slots) |slot| {
        if (slot) |entry| break entry.file;
    } else return error.TestUnexpectedResult;
    const copied = try store.readAlloc(std.testing.allocator, staged);
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings(original, copied);

    // A paste has no path on any platform, so the byte entry stays open on
    // the very same connection that takes its drops as paths.
    try capture.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"1\",\"batchId\":\"2\",\"source\":{\"kind\":\"file_bytes\",\"files\":[{\"name\":\"pasted.bin\",\"sizeBytes\":\"3\"}]}}");
    try capture.wait(&control_runtime, &dispatcher, 2);
    try capture.expect("\"status\":\"accepted\"");
    try capture.invoke(native, source, commands.append_attachment_add, "{\"generation\":\"1\",\"batchId\":\"2\",\"fileIndex\":0,\"offset\":\"0\",\"dataBase64\":\"/wBi\"}");
    try capture.wait(&control_runtime, &dispatcher, 3);
    try capture.expect("\"status\":\"accepted\"");
    try capture.invoke(native, source, commands.finish_attachment_add, "{\"generation\":\"1\",\"batchId\":\"2\"}");
    try capture.wait(&control_runtime, &dispatcher, 4);
    try capture.expect("\"status\":\"ready\"");
    try capture.expect("\"displayName\":\"pasted.bin\"");

    // A dropped file that is gone when it is read is answered like any
    // refusal. Product, which held the system's error, records it once; the
    // Bridge records nothing.
    var records: log.testing.Records = .{};
    control_runtime.attachments.log_sink = records.sink();
    dispatcher.log_sink = records.sink();
    var sources_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sources_len = try sources.dir.realPath(std.testing.io, &sources_buffer);
    const missing = try std.fs.path.join(fixture_arena.allocator(), &.{ sources_buffer[0..sources_len], "missing.txt" });
    const missing_begin = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), .{
        .generation = "1",
        .batchId = "3",
        .source = .{ .kind = "native_paths", .paths = [_][]const u8{missing} },
    }, .{});
    try capture.invoke(native, source, commands.begin_attachment_add, missing_begin);
    try capture.wait(&control_runtime, &dispatcher, 5);
    try capture.expect("\"status\":\"rejected\",\"reason\":\"read_failed\"");
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"attachment.operation_failed", .@"error", .{
        .operation = "add",
        .stage = "probe",
        .reason = "read_failed",
        .@"error" = "FileNotFound",
        .origin = "environment",
        .path = .{
            .bytes = missing.len,
            .non_ascii = for (missing) |byte| {
                if (!std.ascii.isAscii(byte)) break true;
            } else false,
            .spaces = std.mem.indexOfScalar(u8, missing, ' ') != null,
            .location = "external",
            .over_limit = false,
        },
    });
}

test "unified add async jobs join cancellation and freeze their protocol producer" {
    const fixture = @import("lifecycle_fixture");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    var store = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, path_buffer[0..path_len]);
    defer store.deinit();
    var wire = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("attachment_add.fixture"), .{});
    defer wire.deinit();
    var fixture_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer fixture_arena.deinit();
    const Host = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            @memset(out, 7);
            return true;
        }
        fn uniqueRandom(_: ?*anyopaque, out: []u8) bool {
            std.Io.randomSecure(std.testing.io, out) catch return false;
            return true;
        }
        var selection_count: usize = attachment_grant.max_batch_files + 1;
        var picker_calls: usize = 0;
        var completion: ?*const Dialog.Completion = null;
        var operation: u64 = 0;
        fn request(_: ?*anyopaque, id: u64, _: u64, _: Dialog.Options, receiver: *const Dialog.Completion) !u64 {
            picker_calls += 1;
            completion = receiver;
            operation = id;
            return id;
        }
        fn finish() void {
            const receiver = completion orelse return;
            completion = null;
            receiver.result_fn(receiver.context, operation, if (selection_count == 0) .cancelled else .{ .files = .{ .count = selection_count, .paths = "/ignored" } });
        }

        fn picker(_: ?*anyopaque, _: native_sdk.platform.OpenDialogOptions, _: []u8) anyerror!native_sdk.platform.OpenDialogResult {
            picker_calls += 1;
            return .{ .count = selection_count, .paths = "/ignored" };
        }
    };
    fixture.fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    var configuration = fixture.productControlConfiguration();
    configuration.attachment_store = &store;
    var control_runtime = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
    var dispatcher = try Dispatcher.init(std.testing.allocator, &control_runtime, undefined, undefined, .{
        .attachment_input = .native_paths,
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .request_dialog_fn = Host.request,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer {
        dispatcher.deinit();
        control_runtime.shutdownExecutor();
        runtime.shutdown() catch unreachable;
        control_runtime.deinit();
        runtime.deinit();
    }
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [16 * 1024]u8 = undefined;
    const connect_request = "{\"id\":\"c\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}";
    const connected = native.dispatch(connect_request, source, &output);
    const expected_connect = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), wire.value.object.get("nativePathsConnect").?, .{});
    try std.testing.expect(std.mem.indexOf(u8, connected, expected_connect) != null);
    const Capture = struct {
        response: ?[]u8 = null,
        calls: usize = 0,
        control: *product_control.Runtime,
        allow_other_jobs: bool = false,
        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, response: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (!self.allow_other_jobs) try std.testing.expectEqual(@as(usize, 0), self.control.attachment_lane.active_count);
            if (self.response) |previous| std.testing.allocator.free(previous);
            self.response = try std.testing.allocator.dupe(u8, response);
            self.calls += 1;
        }
        fn deinit(self: *@This()) void {
            if (self.response) |value| std.testing.allocator.free(value);
        }
        fn invoke(self: *@This(), n: native_sdk.bridge.Dispatcher, source_value: native_sdk.bridge.Source, command: []const u8, payload: []const u8) !void {
            const handler = n.async_registry.find(command).?;
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = "add-test", .command = command, .payload = payload }, .source = source_value }, .{ .context = self, .source = source_value, .respond_fn = receive });
        }
        fn wait(self: *@This(), control: *product_control.Runtime, boundary: *Dispatcher, count: usize) !void {
            var attempts: usize = 0;
            while (self.calls < count and attempts < 2000) : (attempts += 1) {
                control.drainAttachmentStagingCompletions(boundary.attachmentStagingSink());
                std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            try std.testing.expectEqual(count, self.calls);
        }
        fn expect(self: *@This(), text: []const u8) !void {
            if (std.mem.indexOf(u8, self.response.?, text) == null) {
                std.debug.print("expected {s} in fixture response {s}\n", .{ text, self.response.? });
                return error.TestUnexpectedResult;
            }
        }
    };
    var capture = Capture{ .control = &control_runtime };
    defer capture.deinit();
    const key1 = "{\"generation\":\"1\",\"batchId\":\"1\"}";
    try capture.invoke(native, source, commands.cancel_attachment_add, key1);
    try capture.expect("\"status\":\"cleaned\"");
    try capture.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"1\",\"batchId\":\"1\",\"source\":{\"kind\":\"file_bytes\",\"files\":[{\"name\":\"a.txt\",\"sizeBytes\":\"3\"}]}}");
    try capture.expect("stale_transfer");
    const key2 = "{\"generation\":\"1\",\"batchId\":\"2\"}";
    try capture.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"1\",\"batchId\":\"2\",\"source\":{\"kind\":\"file_bytes\",\"files\":[{\"name\":\"a.txt\",\"sizeBytes\":\"3\"}]}}");
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    try capture.invoke(native, source, commands.cancel_attachment_add, key2);
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    try capture.wait(&control_runtime, &dispatcher, 4);
    try capture.expect("\"status\":\"cleaned\"");
    try std.testing.expectEqual(@as(usize, 0), control_runtime.attachments.used_bytes);
    var add_wire = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("attachment_add.fixture"), .{});
    defer add_wire.deinit();
    const add_begin = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), add_wire.value.object.get("beginWithRemainingFiles").?, .{});
    const key3 = "{\"generation\":\"1\",\"batchId\":\"3\"}";
    try capture.invoke(native, source, commands.begin_attachment_add, add_begin);
    try capture.wait(&control_runtime, &dispatcher, 5);
    try capture.expect("accepted");
    dispatcher.platform.attachment_input = .file_bytes;
    const legacy = native.dispatch("{\"id\":\"r\",\"command\":\"metawork.attachments.finishReceive\",\"payload\":{\"generation\":\"1\",\"batchId\":\"3\"}}", source, &output);
    try std.testing.expect(std.mem.indexOf(u8, legacy, "invalid_transfer") != null);
    dispatcher.platform.attachment_input = .native_paths;
    try capture.invoke(native, source, commands.append_attachment_add, "{\"generation\":\"1\",\"batchId\":\"3\",\"fileIndex\":0,\"offset\":\"0\",\"dataBase64\":\"/wBi\"}");
    try capture.wait(&control_runtime, &dispatcher, 6);
    try capture.expect("accepted");
    try capture.invoke(native, source, commands.finish_attachment_add, key3);
    try capture.wait(&control_runtime, &dispatcher, 7);
    const expected_ready = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), add_wire.value.object.get("ready").?, .{});
    try capture.expect(expected_ready);
    try capture.invoke(native, source, commands.cancel_attachment_add, key3);
    try capture.expect("\"released\":true");
    try std.testing.expectEqual(@as(usize, 0), control_runtime.attachments.used_bytes);
    dispatcher.platform.attachment_input = .file_bytes;
    try capture.invoke(native, .{ .origin = "zero://app", .window_id = 4 }, commands.cancel_attachment_add, key3);
    try capture.expect("EventWindowMismatch");
    try capture.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"1\",\"batchId\":\"4\",\"source\":{\"kind\":\"native_paths\",\"paths\":[\"C:/tmp/a.txt\"]}}");
    try capture.expect("InvalidBridgePayload");
    try std.testing.expectEqual(@as(u64, 3), dispatcher.receive_high_water);
    try std.testing.expectEqual(@as(usize, 0), control_runtime.attachments.used_bytes);
    // All three source adapters reject an oversized batch before any I/O.
    const too_many_paths = [_][]const u8{"/ignored"} ** (attachment_grant.max_batch_files + 1);
    const TooManyFile = struct { name: []const u8 = "a.txt", sizeBytes: []const u8 = "3" };
    const too_many_files = [_]TooManyFile{.{}} ** (attachment_grant.max_batch_files + 1);
    const inputs = [_][]const u8{
        try std.json.Stringify.valueAlloc(fixture_arena.allocator(), .{ .generation = "1", .batchId = "5", .source = .{ .kind = "picker" } }, .{}),
        try std.json.Stringify.valueAlloc(fixture_arena.allocator(), .{ .generation = "1", .batchId = "6", .source = .{ .kind = "native_paths", .paths = too_many_paths } }, .{}),
        try std.json.Stringify.valueAlloc(fixture_arena.allocator(), .{ .generation = "1", .batchId = "7", .source = .{ .kind = "file_bytes", .files = too_many_files } }, .{}),
    };
    for (inputs, 0..) |input, index| {
        dispatcher.platform.attachment_input = if (index == 1) .native_paths else .file_bytes;
        try capture.invoke(native, source, commands.begin_attachment_add, input);
        Host.finish();
        try capture.expect("\"reason\":\"too_many_files\"");
        try std.testing.expect(control_runtime.attachments.preparing == null);
        try std.testing.expect(!control_runtime.attachmentWriterActive());
        try std.testing.expectEqual(@as(usize, 0), control_runtime.attachments.used_bytes);
        var key_buffer: [80]u8 = undefined;
        const cancel_key = try std.fmt.bufPrint(&key_buffer, "{{\"generation\":\"1\",\"batchId\":\"{d}\"}}", .{index + 5});
        try capture.invoke(native, source, commands.cancel_attachment_add, cancel_key);
        try capture.expect("\"status\":\"cleaned\"");
        try capture.expect("\"released\":false");
        try std.testing.expect(dispatcher.receive_active == null);
    }
    // Retain three ready batches, then cancel a fourth without draining its job.
    dispatcher.platform.attachment_input = .file_bytes;
    dispatcher.platform.random_fn = Host.uniqueRandom;
    for (8..11) |batch| {
        var begin_buffer: [220]u8 = undefined;
        const begin = try std.fmt.bufPrint(&begin_buffer, "{{\"generation\":\"1\",\"batchId\":\"{d}\",\"source\":{{\"kind\":\"file_bytes\",\"files\":[{{\"name\":\"file{d}.txt\",\"sizeBytes\":\"3\"}}]}}}}", .{ batch, batch });
        var expected_calls = capture.calls + 1;
        try capture.invoke(native, source, commands.begin_attachment_add, begin);
        try capture.wait(&control_runtime, &dispatcher, expected_calls);
        try capture.expect("\"status\":\"accepted\"");
        var append_buffer: [180]u8 = undefined;
        const append = try std.fmt.bufPrint(&append_buffer, "{{\"generation\":\"1\",\"batchId\":\"{d}\",\"fileIndex\":0,\"offset\":\"0\",\"dataBase64\":\"YWJj\"}}", .{batch});
        expected_calls = capture.calls + 1;
        try capture.invoke(native, source, commands.append_attachment_add, append);
        try capture.wait(&control_runtime, &dispatcher, expected_calls);
        var key_buffer: [80]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buffer, "{{\"generation\":\"1\",\"batchId\":\"{d}\"}}", .{batch});
        expected_calls = capture.calls + 1;
        try capture.invoke(native, source, commands.finish_attachment_add, key);
        try capture.wait(&control_runtime, &dispatcher, expected_calls);
        try capture.expect("\"status\":\"ready\"");
    }
    var debt_path_buffer: [80]u8 = undefined;
    var debt_path: ?[]const u8 = null;
    var untouched_id: u64 = 0;
    for (control_runtime.attachments.slots) |slot| if (slot) |entry| {
        if (std.mem.eql(u8, entry.display_name, "file9.txt")) {
            // A directory at the original path deterministically denies deletion.
            debt_path = try std.fmt.bufPrint(&debt_path_buffer, "0/{s}.txt", .{entry.file.name});
            try store.deleteChecked(entry.file, null);
            try store.root.createDir(std.testing.io, debt_path.?, .default_dir);
        }
        if (std.mem.eql(u8, entry.display_name, "file10.txt")) untouched_id = entry.id;
    };
    try std.testing.expect(untouched_id != 0);
    try std.testing.expect(debt_path != null);
    const calls_before_cancel = capture.calls;
    try capture.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"1\",\"batchId\":\"11\",\"source\":{\"kind\":\"file_bytes\",\"files\":[{\"name\":\"pending.txt\",\"sizeBytes\":\"3\"}]}}");
    const pending_key = "{\"generation\":\"1\",\"batchId\":\"11\"}";
    try capture.invoke(native, source, commands.cancel_attachment_add, pending_key);
    try std.testing.expect(dispatcher.add_cancel != null);
    try std.testing.expectEqual(calls_before_cancel, capture.calls);
    var other = Capture{ .control = &control_runtime, .allow_other_jobs = true };
    defer other.deinit();
    try other.invoke(native, source, commands.cancel_attachment_add, pending_key);
    try other.expect("AttachmentCancelBusy");
    try std.testing.expect(dispatcher.add_cancel != null);
    try other.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"1\",\"batchId\":\"12\",\"source\":{\"kind\":\"file_bytes\",\"files\":[{\"name\":\"busy.txt\",\"sizeBytes\":\"3\"}]}}");
    try other.expect("input_busy");
    try other.invoke(native, source, commands.cancel_attachment_add, "{\"generation\":\"1\",\"batchId\":\"12\"}");
    try other.expect("\"status\":\"cleaned\"");
    try other.expect("\"released\":false");
    try other.invoke(native, source, commands.cancel_attachment_add, "{\"generation\":\"1\",\"batchId\":\"8\"}");
    try other.expect("\"released\":true");
    try other.invoke(native, source, commands.cancel_attachment_add, "{\"generation\":\"1\",\"batchId\":\"9\"}");
    try other.expect("\"status\":\"cleanup_failed\"");
    try other.invoke(native, source, commands.cancel_attachment_add, "{\"generation\":\"1\",\"batchId\":\"9\"}");
    try other.expect("\"status\":\"cleanup_failed\"");
    try std.testing.expectEqual(@as(usize, 9), control_runtime.attachments.used_bytes);
    try std.testing.expectEqual(@as(usize, 1), control_runtime.attachments.cleanupDebt().count);
    try std.testing.expect(control_runtime.attachments.descriptorFor(untouched_id) != null);
    try std.testing.expectEqual(@as(usize, 1), control_runtime.attachment_lane.active_count);
    try std.testing.expectEqual(calls_before_cancel, capture.calls);

    // Replacement resets batch allocation; an equal number is a distinct key.
    const reconnected = native.dispatch(connect_request, source, &output);
    try std.testing.expect(std.mem.indexOf(u8, reconnected, "\"generation\":\"2\"") != null);
    try other.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"2\",\"batchId\":\"11\",\"source\":{\"kind\":\"file_bytes\",\"files\":[{\"name\":\"busy.txt\",\"sizeBytes\":\"3\"}]}}");
    try other.expect("input_busy");
    try other.invoke(native, source, commands.cancel_attachment_add, "{\"generation\":\"2\",\"batchId\":\"11\"}");
    try other.expect("\"status\":\"cleaned\"");
    try other.expect("\"released\":false");
    try other.invoke(native, source, commands.cancel_attachment_add, "{\"generation\":\"2\",\"batchId\":\"1\"}");
    try other.expect("\"released\":false");
    try std.testing.expectEqual(@as(u64, 1), dispatcher.add_cancel.?.generation);
    try std.testing.expectEqual(@as(u64, 11), dispatcher.add_cancel.?.batch_id);
    try std.testing.expectEqual(@as(usize, 6), control_runtime.attachments.used_bytes);
    try capture.wait(&control_runtime, &dispatcher, calls_before_cancel + 2);
    try capture.expect("\"status\":\"cleaned\"");
    try std.testing.expect(dispatcher.add_cancel == null);
    try std.testing.expect(!control_runtime.attachmentWriterActive());
    try std.testing.expectEqual(@as(usize, 3), control_runtime.attachments.used_bytes);
    try other.invoke(native, source, commands.cancel_attachment_add, "{\"generation\":\"2\",\"batchId\":\"9\"}");
    try other.expect("\"released\":false");
    try std.testing.expectEqual(@as(usize, 1), control_runtime.attachments.cleanupDebt().count);
    try store.root.deleteDir(std.testing.io, debt_path.?);
    try std.testing.expect(control_runtime.attachments.retryCleanup());
    try std.testing.expectEqual(@as(usize, 0), control_runtime.attachments.used_bytes);
    // Once the old job settles, a new batch can start and join its own cancel.
    const before_new = capture.calls;
    try capture.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"2\",\"batchId\":\"12\",\"source\":{\"kind\":\"file_bytes\",\"files\":[{\"name\":\"new.txt\",\"sizeBytes\":\"3\"}]}}");
    try capture.invoke(native, source, commands.cancel_attachment_add, "{\"generation\":\"2\",\"batchId\":\"12\"}");
    try capture.wait(&control_runtime, &dispatcher, before_new + 2);
    try capture.expect("\"status\":\"cleaned\"");
    try std.testing.expectEqual(@as(usize, 0), control_runtime.attachments.used_bytes);
    // Quantity errors win even when the shared original byte budget is full.
    const old_bytes = control_runtime.attachments.limits.max_staged_bytes;
    control_runtime.attachments.limits.max_staged_bytes = 1;
    var stock: [1]product_control.AttachmentDescriptor = undefined;
    _ = try control_runtime.attachments.stageBatch(&.{.{ .display_name = "held", .bytes = "x" }}, &stock);
    Host.selection_count = 2;
    const one_remaining = [_][]const u8{
        "{\"generation\":\"2\",\"batchId\":\"20\",\"remainingFiles\":1,\"source\":{\"kind\":\"picker\"}}",
        "{\"generation\":\"2\",\"batchId\":\"21\",\"remainingFiles\":1,\"source\":{\"kind\":\"native_paths\",\"paths\":[\"/ignored\",\"/ignored\"]}}",
        "{\"generation\":\"2\",\"batchId\":\"22\",\"remainingFiles\":1,\"source\":{\"kind\":\"file_bytes\",\"files\":[{\"name\":\"a\",\"sizeBytes\":\"1\"},{\"name\":\"b\",\"sizeBytes\":\"1\"}]}}",
    };
    dispatcher.platform.attachment_input = .native_paths;
    for (one_remaining, 20..) |input, batch| {
        try capture.invoke(native, source, commands.begin_attachment_add, input);
        Host.finish();
        try capture.expect("\"reason\":\"too_many_files\"");
        try std.testing.expect(!control_runtime.attachmentWriterActive());
        try std.testing.expect(control_runtime.attachments.preparing == null);
        try std.testing.expectEqual(@as(usize, 1), control_runtime.attachments.used_bytes);
        var cancel_key: [80]u8 = undefined;
        const key = try std.fmt.bufPrint(&cancel_key, "{{\"generation\":\"2\",\"batchId\":\"{d}\"}}", .{batch});
        try capture.invoke(native, source, commands.cancel_attachment_add, key);
        try capture.expect("\"status\":\"cleaned\"");
    }
    const picker_calls = Host.picker_calls;
    try capture.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"2\",\"batchId\":\"23\",\"remainingFiles\":0,\"source\":{\"kind\":\"picker\"}}");
    try capture.expect("too_many_files");
    try std.testing.expectEqual(picker_calls, Host.picker_calls);
    Host.selection_count = 0;
    try capture.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"2\",\"batchId\":\"24\",\"remainingFiles\":1,\"source\":{\"kind\":\"picker\"}}");
    Host.finish();
    try capture.expect("\"status\":\"cancelled\"");
    try std.testing.expect(try control_runtime.attachments.releaseChecked(stock[0].id));
    control_runtime.attachments.limits.max_staged_bytes = old_bytes;
    for ([_][]const u8{ "workspaceFile", "messageFile" }) |fixture_name| {
        const payload = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), add_wire.value.object.get(fixture_name).?, .{});
        try capture.invoke(native, source, commands.begin_attachment_add, payload);
        try capture.expect("\"reason\":\"read_failed\"");
        const batch = add_wire.value.object.get(fixture_name).?.object.get("batchId").?.string;
        const cancel = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), .{ .generation = "2", .batchId = batch }, .{});
        try capture.invoke(native, source, commands.cancel_attachment_add, cancel);
        try capture.expect("\"status\":\"cleaned\"");
        try std.testing.expect(control_runtime.attachments.preparing == null);
        try std.testing.expect(dispatcher.receive_active == null);
    }
    const Cancel = struct {
        fn expect(c: anytype, n: native_sdk.bridge.Dispatcher, source_value: native_sdk.bridge.Source, unified: bool, batch: u64, failed: bool) !void {
            var key_buffer: [80]u8 = undefined;
            const key = try std.fmt.bufPrint(&key_buffer, "{{\"generation\":\"2\",\"batchId\":\"{d}\"}}", .{batch});
            if (unified) {
                try c.invoke(n, source_value, commands.cancel_attachment_add, key);
                try c.expect(if (failed) "\"status\":\"cleanup_failed\"" else "\"status\":\"cleaned\",\"released\":false");
            } else {
                var request_buffer: [256]u8 = undefined;
                const request = try std.fmt.bufPrint(&request_buffer, "{{\"id\":\"cancel-debt\",\"command\":\"{s}\",\"payload\":{s}}}", .{ commands.cancel_attachment_receive, key });
                var response_buffer: [1024]u8 = undefined;
                const response = n.dispatch(request, source_value, &response_buffer);
                const expected = if (failed) "CleanupFailed" else "\"released\":false";
                if (std.mem.indexOf(u8, response, expected) == null) {
                    std.debug.print("expected {s} for batch {d} in legacy cancel {s}\n", .{ expected, batch, response });
                    return error.TestUnexpectedResult;
                }
            }
        }
    };
    dispatcher.platform.attachment_input = .file_bytes;
    for ([_]bool{ true, false }, 0..) |unified, protocol| {
        for ([_]bool{ false, true }, 0..) |published, phase| {
            const batch = 40 + protocol * 2 + phase;
            var product_id: u64 = undefined;
            var file: @TypeOf(control_runtime.attachments.slots[0].?.file) = undefined;
            if (published) {
                _ = try control_runtime.attachments.stageBatch(&.{.{ .display_name = "saturated", .bytes = "x" }}, &stock);
                for (control_runtime.attachments.slots) |slot| if (slot) |entry| {
                    if (entry.id == stock[0].id) {
                        product_id = entry.batch_id;
                        file = entry.file;
                    }
                };
                var issued: [1]attachment_grant.Issued = undefined;
                _ = try dispatcher.attachment_grants.issueBatch(2, 3, &.{stock[0].id}, &issued, null, Host.uniqueRandom);
                dispatcher.attachment_grants.tagReceiveBatch(&.{stock[0].id}, batch);
            } else {
                product_id = try control_runtime.beginAttachmentReceive(&.{.{ .display_name = "saturated", .size_bytes = 1 }});
                for (control_runtime.attachments.slots) |slot| if (slot) |entry| {
                    if (entry.batch_id == product_id) file = entry.file;
                };
                dispatcher.receive_active = .{ .batch_id = batch, .product_id = product_id, .unified = unified };
            }
            var blocker_buffer: [80]u8 = undefined;
            const blocker = try std.fmt.bufPrint(&blocker_buffer, "0/{s}.{s}", .{ file.name, file.extension.slice() });
            try store.deleteChecked(file, null);
            try store.root.createDir(std.testing.io, blocker, .default_dir);
            // Fault injection deliberately breaks the one-debt-per-record
            // invariant. Keep every injected entry live so pruning cannot hide
            // saturation, then exercise the actual cancel entry points.
            for (&dispatcher.add_debt, 0..) |*slot, index| slot.* = .{
                .generation = 2,
                .window_id = 3,
                .batch_id = 1000 + index,
                .product_id = if (published) null else product_id,
                .attachment_id = if (published) stock[0].id else null,
            };
            for (0..2) |_| {
                try Cancel.expect(&capture, native, source, unified, batch, true);
                try std.testing.expectEqual(@as(usize, 1), control_runtime.attachments.used_bytes);
                if (published) {
                    var ids: [attachment_grant.max_batch_files]u64 = undefined;
                    try std.testing.expectEqualSlices(u64, &.{stock[0].id}, dispatcher.attachment_grants.receiveBatchIds(2, 3, batch, &ids));
                } else {
                    try std.testing.expectEqual(product_id, dispatcher.receive_active.?.product_id);
                }
            }
            // Once one association is available, cancellation may revoke the
            // grant/batch but must still report the retained physical debt.
            dispatcher.add_debt[0] = null;
            try Cancel.expect(&capture, native, source, unified, batch, true);
            try std.testing.expect(dispatcher.receive_active == null);
            var ids: [attachment_grant.max_batch_files]u64 = undefined;
            try std.testing.expectEqual(@as(usize, 0), dispatcher.attachment_grants.receiveBatchIds(2, 3, batch, &ids).len);
            try Cancel.expect(&capture, native, source, unified, batch, true);
            try std.testing.expectEqual(@as(usize, 1), control_runtime.attachments.used_bytes);
            try store.root.deleteDir(std.testing.io, blocker);
            try std.testing.expect(control_runtime.attachments.retryCleanup());
            try Cancel.expect(&capture, native, source, unified, batch, false);
            try std.testing.expectEqual(@as(usize, 0), control_runtime.attachments.used_bytes);
            try std.testing.expect(!dispatcher.hasAddDebt(2, 3, batch));
            // Legacy cancellation leaves stale metadata for the next bounded
            // admission sweep; no remaining entry may own physical debt.
            for (dispatcher.add_debt) |slot| if (slot) |debt|
                try std.testing.expect(!control_runtime.attachmentCleanupPending(debt.product_id, debt.attachment_id));
        }
    }
    const removed_reference = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), wire.value.object.get("removedWorkspaceReference").?, .{});
    const high_water = dispatcher.receive_high_water;
    try capture.invoke(native, source, commands.begin_attachment_add, removed_reference);
    try capture.expect("handler_failed");
    try std.testing.expectEqual(high_water, dispatcher.receive_high_water);
    try std.testing.expect(dispatcher.receive_active == null);
    try std.testing.expect(!control_runtime.attachment_lane.isActive());
    try std.testing.expectEqual(@as(usize, 0), control_runtime.attachments.used_bytes);
    control_runtime.attachment_lane.stopAdmission();
    try capture.invoke(native, source, commands.begin_attachment_add, "{\"generation\":\"2\",\"batchId\":\"99\",\"source\":{\"kind\":\"file_bytes\",\"files\":[{\"name\":\"a.txt\",\"sizeBytes\":\"3\"}]}}");
    try capture.expect("shutting_down");
    try std.testing.expectEqual(@as(u64, 99), dispatcher.receive_active.?.batch_id);
    try std.testing.expectEqual(@as(usize, 0), control_runtime.attachments.used_bytes);
    try capture.invoke(native, source, commands.cancel_attachment_add, "{\"generation\":\"2\",\"batchId\":\"99\"}");
    try capture.expect("\"status\":\"cleaned\"");
    try std.testing.expect(dispatcher.receive_active == null);
}

test "a handoff asked for again after a restart is answered with its Task, of whose MCP servers nothing is known" {
    const fixture = @import("lifecycle_fixture");
    const a = std.testing.allocator;
    const Host = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn instance(_: ?*anyopaque) ?[32]u8 {
            return @splat('c');
        }
        fn dispatch(n: native_sdk.bridge.Dispatcher, output: []u8, command: []const u8, payload: []const u8) []const u8 {
            var bytes: [2048]u8 = undefined;
            const request = std.fmt.bufPrint(&bytes, "{{\"id\":\"q\",\"command\":\"{s}\",\"payload\":{s}}}", .{ command, payload }) catch unreachable;
            return n.dispatch(request, .{ .origin = "zero://app", .window_id = 3 }, output);
        }
    };
    fixture.fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    var file_store = try fixture.product_task.history.FileStore.init(std.testing.io, root);
    defer file_store.deinit();
    // The reply to the first request was lost, and so was the application.
    for ([_][]const u8{
        "\"mcpAuthority\":{\"kind\":\"unavailable\",\"selection\":null},\"reason\":null}",
        "\"mcpAuthority\":null,\"reason\":null,\"existing\":true}",
    }) |known| {
        const runtime = try fixture.createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            fixture.shutdownTestComposition(runtime) catch unreachable;
            fixture.deinitTestComposition(runtime);
        }
        const persisted = try file_store.loadAlloc(a);
        defer if (persisted) |bytes| a.free(bytes);
        var history: fixture.TypedHistory = .{ .file_store = &file_store, .fixture_restore = persisted };
        defer history.deinit();
        var configuration = fixture.productControlConfiguration();
        configuration.task_persistence = history.capability();
        configuration.task_persistence.instance_fn = Host.instance;
        var control = try product_control.Runtime.init(a, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1 }, configuration);
        defer control.deinit();
        try fixture.installProductControlExecution(&control);
        const workspace = try control.openWorkspace(fixture.productControlTaskInput());
        control.inbox.start(true);
        _ = try control.inbox.bind(0, .{ .server_id = "s", .service = @splat(3), .fingerprint = @splat('a') });
        _ = try control.inbox.confirmMember(control.inbox.binding, try .init("member"));
        try std.testing.expect(control.inbox.recordDetail(control.inbox.binding, try .init("101"), try .init("104")));
        const model = try product_control.TestSupport.fixtureModelSelection(&control);
        const payload = try std.fmt.allocPrint(
            a,
            "{{\"handoff\":{{\"source\":{{\"binding\":\"{d}\",\"account\":\"{s}\",\"referenced\":\"101\",\"canonical\":\"104\"}},\"operationId\":\"create-1\",\"storeId\":\"{s}\"}},\"projectId\":null,\"workspace\":{{\"kind\":\"manual\",\"workspaceId\":\"{d}\",\"expectedWorkspaceEpoch\":\"{d}\"}},\"modelSelection\":{{\"targetModelRef\":{{\"sourceId\":\"{s}\",\"modelId\":\"{s}\"}},\"expectedSourceGeneration\":\"{d}\",\"expectedCatalogGeneration\":\"{d}\"}},\"expectedSkillCatalogRevision\":null,\"expectedSkillSelectionRevision\":null,\"approvalMode\":\"manual\"}}",
            .{ control.inbox.binding, &control.inbox.account_scope.?, &(try control.handoffInstance()), workspace, try control.workspaceEpoch(workspace), model.target.source_id, model.target.model_id, model.expected_source_generation, model.expected_catalog_generation },
        );
        defer a.free(payload);
        var dispatcher = try Dispatcher.init(a, &control, undefined, undefined, .{
            .context = null,
            .wake_fn = Host.wake,
            .emit_fn = Host.emit,
            .start_timer_fn = Host.timer,
            .cancel_timer_fn = Host.cancel,
            .now_fn = Host.now,
            .on_main_thread_fn = Host.main,
            .canonicalize_directory_fn = undefined,
            .window_chrome_connect_fn = undefined,
            .window_chrome_refresh_fn = undefined,
            .window_chrome_control_fn = undefined,
        }, .{}, 3);
        defer dispatcher.deinit();
        const native = dispatcher.register(@import("policy.zig").product(.release));
        var output: [4096]u8 = undefined;
        _ = Host.dispatch(native, &output, commands.connect, "{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}");
        const reply = Host.dispatch(native, &output, commands.create_task, payload);
        errdefer std.debug.print("answered: {s}\n", .{reply});
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"accepted\":true,\"taskId\":\"1\"") != null);
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, reply, "}"), std.mem.trimEnd(u8, known, "}")));
    }
}

test "active input dispatch accepts FIFO without waiting for responses and scopes identity" {
    const fixture = @import("lifecycle_fixture");
    const Host = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            @memset(out, 7);
            return true;
        }
        fn dispatch(n: native_sdk.bridge.Dispatcher, source: native_sdk.bridge.Source, output: []u8, command: []const u8, payload: []const u8) []const u8 {
            var bytes: [2048]u8 = undefined;
            const request = std.fmt.bufPrint(&bytes, "{{\"id\":\"q\",\"command\":\"{s}\",\"payload\":{s}}}", .{ command, payload }) catch unreachable;
            return n.dispatch(request, source, output);
        }
    };
    fixture.fake_core.reset();
    fixture.fake_core.input_enabled = true;
    fixture.fake_core.setNextPlan(.ui_wait);
    const runtime = try fixture.createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        fixture.shutdownTestComposition(runtime) catch unreachable;
        fixture.deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 2 }, fixture.productControlConfiguration());
    defer control.deinit();
    try fixture.installProductControlExecution(&control);
    var input = fixture.productControlTaskInput();
    input.approval_mode = .manual;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try fixture.runPreparedTask(&control, task_id, .{ .text = "initial" });
    try fixture.waitProductControlSnapshot(&control, "\"currentRunPhase\":\"waiting_ui\"");
    var dispatcher = try Dispatcher.init(std.testing.allocator, &control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer dispatcher.deinit();
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [16 * 1024]u8 = undefined;
    var wire = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("active_input.fixture"), .{});
    defer wire.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const payload = try std.json.Stringify.valueAlloc(arena.allocator(), wire.value.object.get("send").?, .{});
    const task = control.testTask(task_id).?;
    _ = Host.dispatch(native, source, &output, commands.send_input, payload);
    try std.testing.expect(task.durable.runs[0].?.additional_inputs[0] == null);
    _ = Host.dispatch(native, source, &output, commands.connect, "{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}");
    _ = Host.dispatch(native, .{ .origin = "zero://app", .window_id = 4 }, &output, commands.send_input, payload);
    try std.testing.expect(task.durable.runs[0].?.additional_inputs[0] == null);
    var small: [32]u8 = undefined;
    _ = Host.dispatch(native, source, &small, commands.send_input, payload);
    try std.testing.expectEqual(.submitted, task.send_input_result.?.outcome);
    try std.testing.expectEqualStrings("input-1", task.send_input_result.?.operationId());
    try std.testing.expectEqual(@as(?u32, 1), task.send_input_result.?.sequence);
    var snapshot_buffer: [64 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_buffer);
    var parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), snapshot, .{});
    defer parsed.deinit();
    const projected_task = parsed.value.object.get("tasks").?.array.items[0].object;
    try std.testing.expect(projected_task.get("sendInputResult") == null);
    const projected_input = projected_task.get("runs").?.array.items[0].object.get("additionalInputs").?.array.items[0].object;
    const submission = projected_input.get("submission").?.object;
    try std.testing.expectEqualStrings("input-1", submission.get("operationId").?.string);
    try std.testing.expectEqual(wire.value.object.get("history").?.object.get("afterOutputCount").?.integer, projected_input.get("afterOutputCount").?.integer);
    // Dispatch through the registered Native Bridge, without observing A's
    // lost response or B's response before delivering C. Response observation
    // does not gate or reorder the main-thread acceptance transactions.
    var response_b: [4096]u8 = undefined;
    // Each is sent and inserted at once (Ctrl+Enter), as A was.
    const b = Host.dispatch(native, source, &response_b, commands.send_input, "{\"operationId\":\"input-2\",\"taskId\":\"1\",\"input\":{\"kind\":\"text\",\"text\":\"B\"},\"delivery\":\"current_run\"}");
    const c = Host.dispatch(native, source, &output, commands.send_input, "{\"operationId\":\"input-3\",\"taskId\":\"1\",\"input\":{\"kind\":\"text\",\"text\":\"C\"},\"delivery\":\"current_run\"}");
    try std.testing.expect(std.mem.indexOf(u8, c, "\"outcome\":\"accepted\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, b, "\"outcome\":\"accepted\"") != null);
    const run = task.durable.runs[0].?;
    for ([_][]const u8{ "input-1", "input-2", "input-3" }, 0..) |op, index| {
        try std.testing.expectEqualStrings(op, run.additional_inputs[index].?.submission.?.operationId());
        try std.testing.expectEqual(@as(?u32, @intCast(index + 1)), run.additional_inputs[index].?.sequence);
    }
    try std.testing.expect(task.durable.runs[1] == null);
}

test "local Schedule requests keep the selected clock across timezone rule differences" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"kind":"calendar","frequency":"daily","timezone":"America/Havana","localTime":"07:00"}
    , .{});
    defer parsed.deinit();
    const local = (try handlers.parseScheduledTaskRecurrence(parsed.value)).local;
    const recurrence = try local.resolve(1_794_700_800, null); // 2026-11-15 00:00 UTC
    // The pinned Host rules use UTC-4 on this date. A runtime using UTC-5
    // would submit 12:00 UTC if it interpreted 07:00 before sending it.
    try std.testing.expectEqual(@as(u64, 1_794_740_400), recurrence.calendar.start_at_unix_seconds);
    try std.testing.expectEqual(@as(?u64, 1_794_826_800), try recurrence.firstStrictlyAfter(recurrence.calendar.start_at_unix_seconds));
}

test "local Schedule requests validate their clock, zone and frequency fields" {
    for ([_][]const u8{
        \\{"kind":"calendar","frequency":"daily","timezone":"UTC","localTime":"24:00"}
        ,
        \\{"kind":"calendar","frequency":"daily","timezone":"Unknown/Zone","localTime":"07:00"}
        ,
        \\{"kind":"calendar","frequency":"weekly","timezone":"UTC","localTime":"07:00"}
        ,
        \\{"kind":"calendar","frequency":"weekly","timezone":"UTC","localTime":"07:00","days":[3,1]}
        ,
        \\{"kind":"calendar","frequency":"daily","timezone":"UTC","localTime":"07:00","startAtUnixSeconds":"2000"}
        ,
    }) |request| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, request, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidBridgePayload, handlers.parseScheduledTaskRecurrence(parsed.value));
    }
}

test "Bridge diagnostics record why a feedback part was not staged, but not a session too large" {
    const stage = @field(commands.Name, commands.feedback_stage);
    for ([_]anyerror{ error.InvalidFeedbackKey, error.FeedbackOffsetMismatch, error.OutOfMemory }) |err|
        try std.testing.expectEqual(@as(?log.Origin, .internal), commandFailureOrigin(stage, err));
    try std.testing.expectEqual(@as(?log.Origin, null), commandFailureOrigin(stage, error.FeedbackTooLarge));
}

test "Bridge diagnostics record a run now the schedule's clock could not start" {
    const run_now = @field(commands.Name, commands.run_scheduled_task_now);
    try std.testing.expectEqual(@as(?log.Origin, .environment), commandFailureOrigin(run_now, error.ScheduleTimerUnavailable));
}

test "Bridge diagnostics leave a Task deletion that failed to Product's record" {
    const delete = @field(commands.Name, commands.delete_task);
    try std.testing.expectEqual(@as(?log.Origin, null), commandFailureOrigin(delete, error.TaskPersistenceFailed));
    try std.testing.expectEqual(@as(?log.Origin, null), commandFailureOrigin(delete, error.TaskPersistenceOutcomeUnknown));
    try std.testing.expectEqual(@as(?log.Origin, .internal), commandFailureOrigin(delete, error.OutOfMemory));
}

test "Bridge diagnostics skip a command's normal outcomes and what its owner already recorded" {
    const skipped = .{
        .{ commands.stop, error.TaskClosing },
        .{ commands.cancel, error.NoSuchRun },
        .{ commands.respond_ui, error.StaleUiResponse },
        .{ commands.cancel_compact, error.NoSuchCompact },
        .{ commands.run, error.RestoreBusy },
        .{ commands.restore_task, error.TaskPersistenceOutcomeUnknown },
        .{ commands.cancel_attachment_add, error.AttachmentCancelBusy },
        .{ commands.release_attachment, error.CleanupFailed },
        .{ commands.reset_automatic_workspace_root, error.AutomaticWorkspaceRootGenerationMismatch },
        .{ commands.window_chrome_refresh, error.StaleWindowChromeDocument },
        .{ commands.read_run_process, error.InvalidViewRequest },
        .{ commands.snapshot, error.InvalidViewRequest },
        .{ commands.snapshot, error.StaleSnapshot },
        .{ commands.identity_legacy_credentials, error.NoConnection },
        .{ commands.settings_describe, error.NoConnection },
        .{ commands.config_recovery_describe, error.NoConnection },
        .{ commands.read_global_instructions, error.NoConnection },
    };
    inline for (skipped) |case| try std.testing.expectEqual(@as(?log.Origin, null), commandFailureOrigin(@field(commands.Name, case[0]), case[1]));
    try std.testing.expectEqual(@as(?log.Origin, .user), commandFailureOrigin(@field(commands.Name, commands.create_scheduled_task), error.InvalidSchedule));
    try std.testing.expectEqual(@as(?log.Origin, .internal), commandFailureOrigin(@field(commands.Name, commands.respond_ui), error.UiRequestIdentityCollision));
    try std.testing.expectEqual(@as(?log.Origin, .internal), commandFailureOrigin(@field(commands.Name, commands.run), error.OutOfMemory));
    // The same errors elsewhere, and other errors of the same commands, are
    // still failures.
    const recorded = .{
        .{ commands.snapshot, error.OutOfMemory },
        .{ commands.snapshot, error.NoConnection },
        .{ commands.snapshot_chunk, error.StaleSnapshot },
        .{ commands.settings_describe, error.OutOfMemory },
        .{ commands.settings_update, error.NoConnection },
    };
    inline for (recorded) |case| try std.testing.expectEqual(@as(?log.Origin, .internal), commandFailureOrigin(@field(commands.Name, case[0]), case[1]));
}

test "Bridge diagnostics classify runNow resource failures as internal and skip TaskBusy" {
    const run_now = @field(commands.Name, commands.run_scheduled_task_now);
    for ([_]anyerror{
        error.OutOfMemory,
        error.QueueFull,
        error.ProjectionCapacity,
        error.RunGenerationExhausted,
        error.TaskPersistenceFailed,
        error.ScheduledTaskPersistenceFailed,
    }) |err| {
        try std.testing.expectEqual(@as(?log.Origin, .internal), commandFailureOrigin(run_now, err));
    }
    try std.testing.expectEqual(@as(?log.Origin, null), commandFailureOrigin(run_now, error.TaskBusy));
}

test "Scheduled Task Bridge admits calendars and preserves epoch protection" {
    const Host = struct {
        fn wake(_: ?*anyopaque) !void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn scheduleNow(_: ?*anyopaque) ?u64 {
            return 1000;
        }
        fn arm(_: ?*anyopaque, _: u64) bool {
            return true;
        }
        fn cancelSchedule(_: ?*anyopaque) void {}
        fn commit(_: ?*anyopaque, _: []const u8) product_control.SchedulePersistenceCommit {
            return .committed;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            @memset(out, 7);
            return true;
        }
    };
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.maximumSmallFixture(control);
    defer control.deinit();
    control.schedule.timer = .{ .enabled = true, .now_unix_seconds = Host.scheduleNow, .arm = Host.arm, .cancel = Host.cancelSchedule };
    control.schedule.persistence = .{ .enabled = true, .commit_fn = Host.commit };
    control.schedule.persistence_health = .ready;
    const id = try control.schedule.store.create(.{
        .title = "Host calendar",
        .binding = .{ .model_ref = .{ .source_id = "metask", .model_id = "fixture-model" }, .source_generation = 1, .protocol = .openai_chat_completions },
        .permission_profile = .approval_required,
        .input = "Inspect",
        .recurrence = .{ .calendar = .{ .start_at_unix_seconds = 2000, .timezone = .@"Asia/Shanghai", .frequency = .daily } },
    }, 1000);
    var dispatcher = try Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer dispatcher.deinit();
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [8192]u8 = undefined;
    _ = native.dispatch("{\"id\":\"connect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, &output);
    control.syncLifecycle();
    const revision = control.revision;
    const initial_enabled = control.schedule.store.find(id).?.enabled;
    const tasks = control.task_runtime.taskCount();
    for ([_][]const u8{
        commands.update_scheduled_task,
        commands.set_scheduled_task_enabled,
        commands.run_scheduled_task_now,
        commands.delete_scheduled_task,
    }) |command| {
        const fields = if (std.mem.eql(u8, command, commands.update_scheduled_task))
            ",\"title\":\"Overwrite\",\"modelSelection\":null,\"reasoningEffort\":null,\"approvalMode\":\"manual\",\"input\":{\"kind\":\"text\",\"text\":\"Inspect\"},\"recurrence\":{\"kind\":\"interval\",\"startAtUnixSeconds\":\"2000\",\"everySeconds\":\"3600\"}"
        else if (std.mem.eql(u8, command, commands.set_scheduled_task_enabled))
            ",\"enabled\":false"
        else
            "";
        var request_buffer: [2048]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_buffer, "{{\"id\":\"blocked\",\"command\":\"{s}\",\"payload\":{{\"scheduledTaskId\":\"{d}\",\"expectedEpoch\":\"2\"{s}}}}}", .{ command, id, fields });
        const response = native.dispatch(request, source, &output);
        try std.testing.expect(std.mem.indexOf(u8, response, "handler_failed") != null);
        try std.testing.expectEqual(revision, control.revision);
        try std.testing.expectEqual(tasks, control.task_runtime.taskCount());
        const item = control.schedule.store.find(id).?;
        try std.testing.expectEqual(@as(u64, 1), item.epoch);
        try std.testing.expectEqual(initial_enabled, item.enabled);
        try std.testing.expectEqual(product_control.ScheduledTaskTimeZone.@"Asia/Shanghai", item.recurrence.calendar.timezone);
    }
    var request_buffer: [512]u8 = undefined;
    const deletion = try std.fmt.bufPrint(&request_buffer, "{{\"id\":\"delete-calendar\",\"command\":\"{s}\",\"payload\":{{\"scheduledTaskId\":\"{d}\",\"expectedEpoch\":\"1\"}}}}", .{ commands.delete_scheduled_task, id });
    const deleted = native.dispatch(deletion, source, &output);
    try std.testing.expect(std.mem.indexOf(u8, deleted, "\"deleted\":true") != null);
    try std.testing.expect(control.schedule.store.find(id) == null);
    try std.testing.expectEqual(tasks, control.task_runtime.taskCount());
}

test "Product view Dispatcher freezes and transports a complete multi-chunk snapshot through the native registry" {
    const Host = struct {
        fn wake(_: ?*anyopaque) !void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            @memset(out, 7);
            return true;
        }
    };
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.maximumFixture(control);
    defer control.deinit();
    var dispatcher = try Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer dispatcher.deinit();
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    const response = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(response);
    const connected = native.dispatch("{\"id\":\"c\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, response);
    try std.testing.expect(std.mem.indexOf(u8, connected, "\"accepted\":true") != null);
    var scope_request: [384]u8 = undefined;
    for ([_][]const u8{ "personal", "workspace", "closed" }) |scope| {
        const identity = if (std.mem.eql(u8, scope, "workspace")) "\"999\"" else "null";
        const request = try std.fmt.bufPrint(&scope_request, "{{\"id\":\"skills\",\"command\":\"metawork.skills.readScope\",\"payload\":{{\"reader\":\"management\",\"scope\":\"{s}\",\"generation\":\"{d}\",\"securityEpoch\":\"{d}\",\"workspaceId\":{s},\"expectedWorkspaceEpoch\":{s}}}}}", .{ scope, dispatcher.delivery.connectedGeneration().?, control.projectionSecurityEpoch(), identity, identity });
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, native.dispatch(request, source, response), .{});
        defer parsed.deinit();
        const value = parsed.value.object.get("result") orelse return error.MissingScopedSkillResponse;
        if (std.mem.eql(u8, scope, "closed")) {
            try std.testing.expect(value == .null);
        } else if (std.mem.eql(u8, scope, "workspace")) {
            // A Workspace the Host cannot read now is an answer, not a command failure.
            try std.testing.expect(!value.object.get("available").?.bool);
            for ([_][]const u8{ "catalog", "sourceDiscovery", "management" }) |field|
                try std.testing.expect(value.object.get(field).? == .null);
        } else {
            try std.testing.expect(value.object.get("available").?.bool);
            try std.testing.expect(value.object.contains("catalog"));
            try std.testing.expect(value.object.contains("sourceDiscovery"));
            try std.testing.expect(value.object.get("management").?.object.contains("assets"));
        }
    }
    const begin = "{\"id\":\"s\",\"command\":\"metawork.app.snapshot\",\"payload\":{\"taskId\":\"1\",\"beforeRunId\":\"5\",\"runLimit\":4,\"management\":\"none\",\"search\":false,\"searchQuery\":\"\",\"searchCursor\":null,\"receipts\":[],\"known\":{\"securityEpoch\":\"0\",\"versions\":{\"context\":\"0\",\"workspaces\":\"0\",\"taskIndex\":\"0\",\"taskPage\":\"0\",\"historyPage\":\"0\",\"management\":\"0\",\"searchIndex\":\"0\"}}}}";
    var descriptor = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, native.dispatch(begin, source, response), .{});
    defer descriptor.deinit();
    var result = descriptor.value.object.get("result").?.object;
    const id = try std.fmt.parseInt(u64, result.get("snapshotId").?.string, 10);
    var preparation_request: [256]u8 = undefined;
    var preparation_steps: usize = 0;
    while (result.contains("phase")) {
        try std.testing.expect(preparation_steps < @import("snapshot_contract.zig").max_preparation_steps);
        preparation_steps += 1;
        const request = try std.fmt.bufPrint(&preparation_request, "{{\"id\":\"prepare\",\"command\":\"metawork.app.snapshot\",\"payload\":{{\"preparingSnapshotId\":\"{d}\"}}}}", .{id});
        descriptor.deinit();
        descriptor = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, native.dispatch(request, source, response), .{});
        result = descriptor.value.object.get("result").?.object;
        try std.testing.expectEqual(id, try std.fmt.parseInt(u64, result.get("snapshotId").?.string, 10));
    }
    // A cold read with every block uncached uses exactly the published bound.
    try std.testing.expectEqual(@as(usize, @import("snapshot_contract.zig").max_preparation_steps), preparation_steps);
    const bytes: usize = @intCast(result.get("bytes").?.integer);
    try std.testing.expect(bytes > product_delivery.snapshot_chunk_bytes);
    try std.testing.expectEqual(@as(usize, 0), product_control.TestSupport.snapshotProgress(control).produced);
    const assembled = try std.testing.allocator.alloc(u8, bytes);
    defer std.testing.allocator.free(assembled);
    var request_storage: [256]u8 = undefined;
    var offset: usize = 0;
    while (offset < bytes) : (offset += product_delivery.snapshot_chunk_bytes) {
        const request = try std.fmt.bufPrint(&request_storage, "{{\"id\":\"chunk\",\"command\":\"metawork.app.snapshot.chunk\",\"payload\":{{\"snapshotId\":\"{d}\",\"offset\":\"{d}\"}}}}", .{ id, offset });
        if (offset == 0) {
            const rejected = native.dispatch(request, .{ .origin = source.origin, .window_id = 99 }, response);
            try std.testing.expect(std.mem.indexOf(u8, rejected, "\"handler_failed\"") != null);
            try std.testing.expectEqual(@as(usize, 0), product_control.TestSupport.snapshotProgress(control).produced);
        }
        var chunk = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, native.dispatch(request, source, response), .{});
        defer chunk.deinit();
        const fields = chunk.value.object.get("result").?.object;
        const data = fields.get("data").?.string;
        const length = @min(product_delivery.snapshot_chunk_bytes, bytes - offset);
        try std.testing.expectEqual(length, try std.base64.standard.Decoder.calcSizeForSlice(data));
        try std.base64.standard.Decoder.decode(assembled[offset..][0..length], data);
    }
    try std.testing.expect(std.unicode.utf8ValidateSlice(assembled));
    var decoded = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, assembled, .{});
    defer decoded.deinit();
    try std.testing.expectEqual(@as(usize, 4), decoded.value.object.get("historyPage").?.object.get("runs").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 50), decoded.value.object.get("taskIndex").?.array.items.len);
    try std.testing.expectEqual(bytes, product_control.TestSupport.snapshotProgress(control).produced);
    dispatcher.breakConnection();
    try std.testing.expectEqual(@as(u64, 0), product_control.TestSupport.snapshotProgress(control).id);
}

test "Output action Bridge binds fixture identities and refuses replay cancellation and disconnected reveal" {
    const Host = struct {
        fn wake(_: ?*anyopaque) !void {}
        fn emit(_: ?*anyopaque, _: native_sdk.platform.WindowId, _: []const u8, _: []const u8) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn main(_: ?*anyopaque) bool {
            return true;
        }
    };
    const Capture = struct {
        response: ?[]u8 = null,
        count: usize = 0,
        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.response) |old| std.testing.allocator.free(old);
            self.response = try std.testing.allocator.dupe(u8, bytes);
            self.count += 1;
        }
        fn invoke(self: *@This(), native: native_sdk.bridge.Dispatcher, payload: []const u8, window: u64) !void {
            const handler = native.async_registry.find(commands.file_action).?;
            const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = window };
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = "output-test", .command = commands.file_action, .payload = payload }, .source = source }, .{ .context = self, .source = source, .respond_fn = receive });
        }
        fn wait(self: *@This(), control: *product_control.Runtime, boundary: *Dispatcher, count: usize) !void {
            for (0..5000) |_| {
                _ = boundary.onTimer(file_action_timer_id);
                if (self.count >= count) return;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            _ = control;
            return error.TestTimeout;
        }
    };
    var effect: product_control.TestSupport.FileActionEffect = .{ .main_thread_id = std.Thread.getCurrentId(), .workspace_id = 2 };
    var capture: Capture = .{};
    defer if (capture.response) |bytes| std.testing.allocator.free(bytes);
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.filePreviewFixture(control, "/tmp/metawork-test");
    try product_control.TestSupport.recordDeliveredOutputFixture(control);
    defer control.deinit();
    product_control.TestSupport.bindFileActionEffect(control, &effect);
    var boundary = try Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{ .context = null, .wake_fn = Host.wake, .emit_fn = Host.emit, .start_timer_fn = Host.timer, .cancel_timer_fn = Host.cancel, .now_fn = Host.now, .on_main_thread_fn = Host.main, .canonicalize_directory_fn = undefined, .window_chrome_connect_fn = undefined, .window_chrome_refresh_fn = undefined, .window_chrome_control_fn = undefined }, .{}, 3);
    defer boundary.deinit();
    defer {
        control.shutdownFileActions();
        control.drainFileActions(boundary.fileActionSink());
        boundary.settleFileActionsForShutdown();
    }
    _ = try boundary.delivery.connect(3, boundary.transport());
    const native = boundary.register(@import("policy.zig").product(.release));
    var fixture = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @import("contract_fixture").output_action, .{});
    defer fixture.deinit();
    const request = try std.json.Stringify.valueAlloc(std.testing.allocator, fixture.value.object.get("request").?, .{});
    defer std.testing.allocator.free(request);
    try capture.invoke(native, request, 4);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"error\"") != null);
    try std.testing.expectEqual(@as(usize, 0), effect.prepares);
    try capture.invoke(native, request, 3);
    try capture.wait(control, &boundary, 2);
    var response = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
    defer response.deinit();
    const result = try std.json.Stringify.valueAlloc(std.testing.allocator, response.value.object.get("result").?, .{});
    defer std.testing.allocator.free(result);
    const expected = try std.json.Stringify.valueAlloc(std.testing.allocator, fixture.value.object.get("result").?, .{});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result);
    try capture.invoke(native, request, 3);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"error\"") != null);
    try std.testing.expectEqual(@as(usize, 1), effect.prepares);
    const reveal = "{\"generation\":\"1\",\"operationId\":\"2\",\"target\":{\"kind\":\"output\",\"taskId\":\"3\",\"runId\":\"7\",\"outputId\":\"03030303030303030303030303030303\"},\"action\":\"reveal\"}";
    effect.blocked.store(true, .release);
    try capture.invoke(native, reveal, 3);
    var output: [256]u8 = undefined;
    const cancel = native.registry.find(commands.cancel_file_action).?;
    const ack = try cancel.invoke_fn(cancel.context, .{ .request = .{ .id = "cancel-output", .command = commands.cancel_file_action, .payload = "{\"generation\":\"1\",\"operationId\":\"2\"}" }, .source = .{ .origin = "zero://app", .window_id = 3 } }, &output);
    try std.testing.expect(std.mem.indexOf(u8, ack, "\"cancelled\":true") != null);
    try capture.wait(control, &boundary, 4);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"state\":\"cancelled\"") != null);
    try std.testing.expectEqual(@as(usize, 0), effect.reveals);
    const third = "{\"generation\":\"1\",\"operationId\":\"3\",\"target\":{\"kind\":\"output\",\"taskId\":\"3\",\"runId\":\"7\",\"outputId\":\"03030303030303030303030303030303\"},\"action\":\"reveal\"}";
    effect.blocked.store(false, .release);
    try capture.invoke(native, third, 3);
    try capture.wait(control, &boundary, 5);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"state\":\"revealed\"") != null);
    try std.testing.expectEqual(@as(usize, 1), effect.reveals);
    var save_effect: product_control.TestSupport.FileSaveEffect = .{ .main_thread_id = std.Thread.getCurrentId() };
    save_effect.publishing_blocked.store(true, .release);
    defer save_effect.publishing_blocked.store(false, .release);
    product_control.TestSupport.bindFileSaveEffect(control, &save_effect);
    var save_wire = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @import("contract_fixture").output_save, .{});
    defer save_wire.deinit();
    const save_request = try std.json.Stringify.valueAlloc(std.testing.allocator, save_wire.value.object.get("request").?, .{});
    defer std.testing.allocator.free(save_request);
    try capture.invoke(native, save_request, 3);
    try save_effect.finish();
    for (0..5000) |_| {
        _ = boundary.onTimer(file_action_timer_id);
        if (save_effect.publish_entered.load(.acquire)) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.TestTimeout;
    const late_cancel = try cancel.invoke_fn(cancel.context, .{ .request = .{ .id = "cancel-save", .command = commands.cancel_file_action, .payload = "{\"generation\":\"1\",\"operationId\":\"4\"}" }, .source = .{ .origin = "zero://app", .window_id = 3 } }, &output);
    const expected_cancel = try std.json.Stringify.valueAlloc(std.testing.allocator, save_wire.value.object.get("cancelTooLate").?, .{});
    defer std.testing.allocator.free(expected_cancel);
    try std.testing.expectEqualStrings(expected_cancel, late_cancel);
    save_effect.publishing_blocked.store(false, .release);
    try capture.wait(control, &boundary, 6);
    var saved = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
    defer saved.deinit();
    const actual_save = try std.json.Stringify.valueAlloc(std.testing.allocator, saved.value.object.get("result").?, .{});
    defer std.testing.allocator.free(actual_save);
    const expected_save = try std.json.Stringify.valueAlloc(std.testing.allocator, save_wire.value.object.get("result").?, .{});
    defer std.testing.allocator.free(expected_save);
    try std.testing.expectEqualStrings(expected_save, actual_save);
    try std.testing.expectEqual(@as(usize, 1), save_effect.published.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), save_effect.releases);
    // `check` compares with a delivery, so any other identity is not a request
    // at all; the refused id is not spent either.
    const checked = effect.prepares;
    // What the Task's Runs changed is listed for the window that shows it,
    // from the start or after a record it names.
    const changes = native.registry.find(commands.file_changes).?;
    for ([_][]const u8{ "null", "{\"runId\":\"7\",\"order\":\"1\"}" }) |after| {
        var payload_buffer: [128]u8 = undefined;
        const payload = try std.fmt.bufPrint(&payload_buffer, "{{\"taskId\":\"3\",\"after\":{s}}}", .{after});
        const list = try changes.invoke_fn(changes.context, .{ .request = .{ .id = "changes", .command = commands.file_changes, .payload = payload }, .source = .{ .origin = "zero://app", .window_id = 3 } }, &output);
        try std.testing.expectEqualStrings("{\"runs\":[],\"next\":null}", list);
    }
    for ([_][]const u8{
        "{\"taskId\":\"3\"}",
        "{\"taskId\":\"0\",\"after\":null}",
        "{\"taskId\":\"3\",\"after\":{\"runId\":\"0\",\"order\":\"1\"}}",
        "{\"taskId\":\"3\",\"after\":{\"runId\":\"7\"}}",
        "{\"taskId\":\"3\",\"after\":null,\"path\":\"src\"}",
    }) |payload| {
        if (changes.invoke_fn(changes.context, .{ .request = .{ .id = "changes", .command = commands.file_changes, .payload = payload }, .source = .{ .origin = "zero://app", .window_id = 3 } }, &output)) |_| return error.TestUnexpectedResult else |_| {}
    }
    try capture.invoke(native, "{\"generation\":\"1\",\"operationId\":\"5\",\"target\":{\"kind\":\"workspace\",\"taskId\":\"3\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"results/年度报告.docx\"},\"action\":\"check\"}", 3);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"error\"") != null);
    try std.testing.expectEqual(checked, effect.prepares);
    try capture.invoke(native, "{\"generation\":\"1\",\"operationId\":\"5\",\"target\":{\"kind\":\"workspace\",\"taskId\":\"3\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"results/年度报告.docx\"},\"action\":\"check_current\"}", 3);
    try capture.wait(control, &boundary, 8);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"state\":\"ready\"") != null);
    // A copied path reaches the clipboard and nothing else: the answer is the
    // same three fields, whatever identity asked.
    for ([_][]const u8{
        "{\"kind\":\"output\",\"taskId\":\"3\",\"runId\":\"7\",\"outputId\":\"03030303030303030303030303030303\"}",
        "{\"kind\":\"workspace\",\"taskId\":\"3\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"results/年度报告.docx\"}",
    }, 6..) |target, operation| {
        const copies = effect.copies;
        const before = capture.count;
        var copy_buffer: [512]u8 = undefined;
        const payload = try std.fmt.bufPrint(&copy_buffer, "{{\"generation\":\"1\",\"operationId\":\"{d}\",\"target\":{s},\"action\":\"copy_path\"}}", .{ operation, target });
        try capture.invoke(native, payload, 3);
        try capture.wait(control, &boundary, before + 1);
        try std.testing.expectEqual(copies + 1, effect.copies);
        var answer = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
        defer answer.deinit();
        const fields = answer.value.object.get("result").?.object;
        try std.testing.expectEqual(@as(usize, 3), fields.count());
        try std.testing.expectEqualStrings("path_copied", fields.get("state").?.string);
        try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "metawork-test") == null);
        try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "报告") == null);
    }
    // A file shown in a web page is one more operation, whose request names
    // the page. The page's next request, or its close, ends it.
    {
        const Pages = struct {
            opened: usize = 0,
            closed: usize = 0,

            fn open(context: *anyopaque, _: u64, _: []const u8, _: web_page.Bounds) anyerror!web_page.Outcome {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.opened += 1;
                return .accepted;
            }
            fn close(context: *anyopaque, _: u64) void {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.closed += 1;
            }
            fn reset(_: *anyopaque) void {}
        };
        var pages: Pages = .{};
        boundary.setWebPageHost(.{ .context = &pages, .open_fn = Pages.open, .place_fn = undefined, .act_fn = undefined, .close_fn = Pages.close, .reset_fn = Pages.reset });
        defer boundary.setWebPageHost(null);
        const show = native.async_registry.find(commands.web_page_open_file).?;
        const panel: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
        const target = "{\"kind\":\"workspace\",\"taskId\":\"3\",\"workspaceId\":\"2\",\"workspaceEpoch\":\"1\",\"path\":\"results/年度报告.docx\"}";
        const bounds = "{\"x\":700,\"y\":90,\"width\":400,\"height\":600,\"scale\":1.5}";
        const End = enum { shown, closed, another_address };
        for ([_]End{ .shown, .closed, .another_address }, 10..) |end, operation| {
            const before = capture.count;
            const shown = effect.pages;
            effect.entered.store(false, .release);
            effect.blocked.store(end != .shown, .release);
            var request_buffer: [512]u8 = undefined;
            const payload = try std.fmt.bufPrint(&request_buffer, "{{\"generation\":\"1\",\"operationId\":\"{d}\",\"pageId\":\"7\",\"target\":{s},\"bounds\":{s}}}", .{ operation, target, bounds });
            try show.invoke_fn(show.context, .{ .request = .{ .id = "show", .command = commands.web_page_open_file, .payload = payload }, .source = panel }, .{ .context = &capture, .source = panel, .respond_fn = Capture.receive });
            if (end != .shown) {
                try effect.waitEntered();
                const command, const rest = if (end == .closed) .{ commands.web_page_close, "" } else .{ commands.web_page_open, ",\"url\":\"https://example.com/\",\"bounds\":" ++ bounds };
                const next = native.registry.find(command).?;
                // Another page's requests leave it alone.
                for ([_][]const u8{ "8", "7" }) |page| {
                    try std.testing.expect(!boundary.fileActionSlot(boundary.next_file_action_completion_id - 1).?.cancelled);
                    var next_buffer: [256]u8 = undefined;
                    const next_payload = try std.fmt.bufPrint(&next_buffer, "{{\"generation\":\"1\",\"pageId\":\"{s}\"{s}}}", .{ page, rest });
                    _ = try next.invoke_fn(next.context, .{ .request = .{ .id = "next", .command = command, .payload = next_payload }, .source = panel }, &output);
                }
            }
            try capture.wait(control, &boundary, before + 1);
            try std.testing.expectEqual(shown + @intFromBool(end == .shown), effect.pages);
            try std.testing.expect(std.mem.indexOf(u8, capture.response.?, if (end == .shown) "\"state\":\"opened\"" else "\"state\":\"cancelled\"") != null);
        }
        effect.blocked.store(false, .release);
        try std.testing.expectEqual(@as(u64, 7), effect.kind.page.id);
        try std.testing.expectEqual(@as(f64, 1.5), effect.kind.page.bounds.scale);
        try std.testing.expectEqual(Pages{ .opened = 2, .closed = 2 }, pages);
        // It names a page and a file, and says nothing of how it is served.
        for ([_][]const u8{
            "\"pageId\":\"0\",\"target\":" ++ target ++ ",\"bounds\":" ++ bounds,
            "\"pageId\":\"7\",\"target\":" ++ target,
            "\"pageId\":\"7\",\"url\":\"http://127.0.0.1:40001/\",\"target\":" ++ target ++ ",\"bounds\":" ++ bounds,
            "\"pageId\":\"7\",\"ownRoot\":true,\"target\":" ++ target ++ ",\"bounds\":" ++ bounds,
        }) |rest| {
            const prepares = effect.prepares;
            var request_buffer: [512]u8 = undefined;
            const payload = try std.fmt.bufPrint(&request_buffer, "{{\"generation\":\"1\",\"operationId\":\"20\",{s}}}", .{rest});
            try show.invoke_fn(show.context, .{ .request = .{ .id = "show", .command = commands.web_page_open_file, .payload = payload }, .source = panel }, .{ .context = &capture, .source = panel, .respond_fn = Capture.receive });
            try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"error\"") != null);
            try std.testing.expectEqual(prepares, effect.prepares);
        }
    }
    // Registration spends the same ids: one it already passed is refused.
    const register = native.async_registry.find(commands.register_output).?;
    const register_source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    for ([_][]const u8{ "5", "39" }, [_][]const u8{ "\"error\"", "\"state\":\"restricted\"" }) |operation, answer| {
        var register_buffer: [256]u8 = undefined;
        const payload = try std.fmt.bufPrint(&register_buffer, "{{\"generation\":\"1\",\"operationId\":\"{s}\",\"taskId\":\"3\",\"runId\":\"7\",\"changeId\":\"change-3-1-1\"}}", .{operation});
        try register.invoke_fn(register.context, .{ .request = .{ .id = "register", .command = commands.register_output, .payload = payload }, .source = register_source }, .{ .context = &capture, .source = register_source, .respond_fn = Capture.receive });
        try std.testing.expect(std.mem.indexOf(u8, capture.response.?, answer) != null);
    }
    // Every no-job terminal must release both the Product target and Bridge
    // slot immediately, including Cancel in the system panel itself.
    for (40..72) |operation| {
        var request_buffer: [512]u8 = undefined;
        const pending_request = try std.fmt.bufPrint(&request_buffer, "{{\"generation\":\"1\",\"operationId\":\"{d}\",\"target\":{{\"kind\":\"output\",\"taskId\":\"3\",\"runId\":\"7\",\"outputId\":\"03030303030303030303030303030303\"}},\"action\":\"save\"}}", .{operation});
        const before = capture.count;
        try capture.invoke(native, pending_request, 3);
        try std.testing.expectEqual(before, capture.count);
        const receiver = save_effect.completion.?;
        const pending_id = save_effect.operation;
        if (operation % 3 == 0) {
            receiver.complete_fn(receiver.context, pending_id, .cancelled);
        } else if (operation % 3 == 1) {
            receiver.complete_fn(receiver.context, pending_id, .{ .failed = error.DialogFailed });
        } else {
            boundary.cancelFileOperation(pending_id);
        }
        try std.testing.expectEqual(before + 1, capture.count);
        for (control.pending_file_saves) |entry| try std.testing.expect(entry == null);
        for (boundary.file_actions_in_flight) |entry| try std.testing.expect(entry == null);
        receiver.complete_fn(receiver.context, pending_id, .cancelled);
        try std.testing.expectEqual(before + 1, capture.count);
    }
    const fourth = "{\"generation\":\"1\",\"operationId\":\"72\",\"target\":{\"kind\":\"output\",\"taskId\":\"3\",\"runId\":\"7\",\"outputId\":\"03030303030303030303030303030303\"},\"action\":\"reveal\"}";
    effect.blocked.store(true, .release);
    const before = capture.count;
    try capture.invoke(native, fourth, 3);
    boundary.breakConnection();
    try capture.wait(control, &boundary, before + 1);
    try std.testing.expect(std.mem.indexOf(u8, capture.response.?, "\"state\":\"cancelled\"") != null);
    try std.testing.expectEqual(@as(usize, 1), effect.reveals);
    try std.testing.expect(!control.hasFileActions());
}

test "Product view Session pressure rejection fixture preserves exact reason and blocking Task" {
    const allocator = std.testing.allocator;
    const fixture = try std.json.parseFromSlice(std.json.Value, allocator, @import("contract_fixture").session_pressure, .{});
    defer fixture.deinit();
    var output: [1024]u8 = undefined;
    const create = try std.json.Stringify.valueAlloc(allocator, fixture.value.object.get("create").?, .{});
    defer allocator.free(create);
    try std.testing.expectEqualStrings(create, try encodeTaskCreateResult(&output, false, null, null, null, "session_close_failed", 7, null));
    const restore = try std.json.Stringify.valueAlloc(allocator, fixture.value.object.get("restore").?, .{});
    defer allocator.free(restore);
    try std.testing.expectEqualStrings(restore, try encodeTaskRestoreResult(&output, false, 3, null, "session_close_failed", 7));
    try std.testing.expectError(error.InvalidSessionPressureResult, encodeTaskCreateResult(&output, false, null, null, null, "session_close_failed", null, null));
    try std.testing.expectError(error.InvalidSessionPressureResult, encodeTaskRestoreResult(&output, false, 3, null, "session_releasing", 7));
    try std.testing.expectEqualStrings("session_releasing", product_control.taskCreateRejection(error.SessionReleasing).?);
    try std.testing.expectEqualStrings("session_close_failed", product_control.taskRestoreRejection(error.SessionReleaseFailed).?);
    try std.testing.expectEqualStrings("session_capacity", product_control.taskCreateRejection(error.SessionCapacity).?);
    try std.testing.expectEqualStrings("schedule_persistence_failed", product_control.taskCreateRejection(error.ScheduledTaskPersistenceFailed).?);
    try std.testing.expectEqualStrings("schedule_persistence_unavailable", product_control.taskCreateRejection(error.ScheduledTaskPersistenceUnavailable).?);
    try std.testing.expectEqualStrings("schedule_persistence_outcome_unknown", product_control.taskCreateRejection(error.ScheduledTaskPersistenceOutcomeUnknown).?);
    try std.testing.expect(product_control.taskCreateRejection(error.TaskBusy) == null);
}

test "notification navigation retains only a real Task and uses the shared connection fixture" {
    const Host = struct {
        calls: usize = 0,
        fail: bool = false,
        fn wake(_: ?*anyopaque) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn emit(context: ?*anyopaque, window_id: u64, name: []const u8, detail: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expectEqual(@as(u64, 3), window_id);
            try std.testing.expectEqualStrings("metawork:open-task", name);
            if (self.fail) return error.InjectedEmitFailure;
            try std.testing.expectEqualStrings(std.mem.trimEnd(u8, @import("contract_fixture").task_open, "\r\n"), detail);
            self.calls += 1;
        }
    };
    var host: Host = .{};
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.maximumSmallFixture(control);
    defer control.deinit();
    var dispatcher = try Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{
        .context = &host,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer dispatcher.deinit();
    try dispatcher.openTaskFromNotification(1);
    try std.testing.expectEqual(@as(usize, 0), host.calls);
    try std.testing.expectEqual(@as(?u64, 1), dispatcher.pending_notification_task);
    try dispatcher.openTaskFromNotification(std.math.maxInt(u64));
    try std.testing.expectEqual(@as(?u64, 1), dispatcher.pending_notification_task);
    _ = try dispatcher.delivery.connect(3, dispatcher.transport());
    host.fail = true;
    try std.testing.expectError(error.InjectedEmitFailure, dispatcher.deliverNotificationTask());
    try std.testing.expectEqual(@as(?u64, 1), dispatcher.pending_notification_task);
    host.fail = false;
    try dispatcher.deliverNotificationTask();
    try std.testing.expectEqual(@as(usize, 1), host.calls);
    try std.testing.expectEqual(@as(?u64, null), dispatcher.pending_notification_task);
    try dispatcher.deliverNotificationTask();
    try std.testing.expectEqual(@as(usize, 1), host.calls);
}

test "Skill import preparation matches Renderer fixture and refuses mixed targets" {
    const id = try parseSkillInstallId("00112233445566778899aabbccddeeff");
    var storage: [4096]u8 = undefined;
    const encoded = try encodeSkillImportPreparation(&storage, 7, .{
        .id = 5,
        .revision = 2,
        .source_kind = .local_package,
        .scope = .{ .project = .{ .workspace_id = 1, .workspace_epoch = 3 } },
        .effect = .update,
        .install_id = id,
        .invocation_name = "release-check",
        .description = "Check a release.",
        .definition = "---\nname: release-check\ndescription: Check a release.\n---\nCheck resources.\n",
        .file_count = 2,
        .total_bytes = 42,
        .blocker = .busy,
    });
    // This fixture is embedded by the same contract module as snapshots.
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, @import("contract_fixture").skill_import_preview, "\r\n"), encoded);
    try std.testing.expectError(error.InvalidBridgePayload, parseSkillImportTarget(.{ .kind = "personal", .workspaceId = null, .expectedWorkspaceEpoch = null, .installId = "00112233445566778899aabbccddeeff" }));
    try std.testing.expectError(error.InvalidBridgePayload, parseSkillImportTarget(.{ .kind = "project", .workspaceId = "1", .expectedWorkspaceEpoch = null, .installId = null }));
}

test "A failed Save As answers normally on the Bridge and leaves the owner's one record" {
    const Host = struct {
        fn wake(_: ?*anyopaque) !void {}
        fn emit(_: ?*anyopaque, _: native_sdk.platform.WindowId, _: []const u8, _: []const u8) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn main(_: ?*anyopaque) bool {
            return true;
        }
    };
    const Capture = struct {
        response: ?[]u8 = null,
        count: usize = 0,
        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.response) |old| std.testing.allocator.free(old);
            self.response = try std.testing.allocator.dupe(u8, bytes);
            self.count += 1;
        }
    };
    var records: log.testing.Records = .{};
    var capture: Capture = .{};
    defer if (capture.response) |bytes| std.testing.allocator.free(bytes);
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.filePreviewFixture(control, "/tmp/metawork-test");
    try product_control.TestSupport.recordDeliveredOutputFixture(control);
    defer control.deinit();
    control.log_sink = records.sink();
    var save_effect: product_control.TestSupport.FileSaveEffect = .{ .main_thread_id = std.Thread.getCurrentId(), .stage_failure = error.NoSpaceLeft };
    product_control.TestSupport.bindFileSaveEffect(control, &save_effect);
    var boundary = try Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{ .context = null, .wake_fn = Host.wake, .emit_fn = Host.emit, .start_timer_fn = Host.timer, .cancel_timer_fn = Host.cancel, .now_fn = Host.now, .on_main_thread_fn = Host.main, .canonicalize_directory_fn = undefined, .window_chrome_connect_fn = undefined, .window_chrome_refresh_fn = undefined, .window_chrome_control_fn = undefined }, .{}, 3);
    defer boundary.deinit();
    defer {
        control.shutdownFileActions();
        control.drainFileActions(boundary.fileActionSink());
        boundary.settleFileActionsForShutdown();
    }
    boundary.log_sink = records.sink();
    _ = try boundary.delivery.connect(3, boundary.transport());
    const native = boundary.register(@import("policy.zig").product(.release));
    const handler = native.async_registry.find(commands.file_action).?;
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    const save = "{\"generation\":\"1\",\"operationId\":\"1\",\"target\":{\"kind\":\"output\",\"taskId\":\"3\",\"runId\":\"7\",\"outputId\":\"03030303030303030303030303030303\"},\"action\":\"save\"}";
    try handler.invoke_fn(handler.context, .{ .request = .{ .id = "save-fails", .command = commands.file_action, .payload = save }, .source = source }, .{ .context = &capture, .source = source, .respond_fn = Capture.receive });
    try save_effect.finish();
    for (0..5000) |_| {
        _ = boundary.onTimer(file_action_timer_id);
        if (capture.count != 0) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.TestTimeout;
    // The command succeeded: its result is the state the user is shown.
    var response = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, capture.response.?, .{});
    defer response.deinit();
    const result = try std.json.Stringify.valueAlloc(std.testing.allocator, response.value.object.get("result").?, .{});
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("{\"generation\":\"1\",\"operationId\":\"1\",\"state\":\"save_failed\"}", result);
    // Product, which held the error, recorded it; the Bridge did not.
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"file.operation_failed", .@"error", .{ .operation = "save", .stage = "stage", .state = "save_failed", .@"error" = "NoSpaceLeft", .origin = "environment", .path = .{ .bytes = "results/年度报告.docx".len, .non_ascii = true, .spaces = false, .location = "workspace", .over_limit = false } });
}

test "Skill detail dialog projects the author body and matches the Renderer fixture" {
    const front = "---\nname: review\n---\n";
    var definition = (front ++ "# Review\n\nRead the changes.\n").*;
    const detail: skill_runtime.Preview = .{
        .allocator = std.testing.allocator,
        .definition = &definition,
        .invocation_name = "review",
        .display_name = "review",
        .description = "",
        .file_count = 2,
        .total_bytes = definition.len + 4,
        .content_hash = @splat(0),
        .body_offset = front.len,
    };
    var output: [256]u8 = undefined;
    const expected = std.mem.trimEnd(u8, @import("contract_fixture").skill_detail, "\r\n");
    try std.testing.expectEqualStrings(expected, try encodeSkillDetail(&output, &detail));
}

test "Skill import admission retains busy confirmation, consumes once, and revokes preparation on disconnect" {
    const Host = struct {
        path: []const u8,
        completion: ?*const Dialog.Completion = null,
        operation: u64 = 0,
        response: [native_sdk.bridge.max_response_bytes]u8 = undefined,
        response_len: usize = 0,
        responses: usize = 0,
        cancellations: usize = 0,
        fn request(context: ?*anyopaque, id: u64, _: u64, _: Dialog.Options, completion: *const Dialog.Completion) !u64 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.completion = completion;
            self.operation = id;
            return id;
        }
        fn respond(context: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            @memcpy(self.response[0..bytes.len], bytes);
            self.response_len = bytes.len;
            self.responses += 1;
        }
        fn cancelDialog(context: ?*anyopaque, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.cancellations += 1;
        }
        fn responder(self: *@This()) native_sdk.bridge.AsyncResponder {
            return .{ .context = self, .source = .{ .window_id = 3 }, .respond_fn = respond };
        }
        fn finish(self: *@This()) void {
            self.completion.?.result_fn(self.completion.?.context, self.operation, .{ .files = .{ .paths = self.path, .count = 1 } });
        }

        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn now(_: ?*anyopaque) u64 {
            return 100;
        }
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn open(context: ?*anyopaque, _: native_sdk.platform.OpenDialogOptions, output: []u8) anyerror!native_sdk.platform.OpenDialogResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            @memcpy(output[0..self.path.len], self.path);
            return .{ .paths = output[0..self.path.len], .count = 1 };
        }
        fn invocation(command: []const u8, payload: []const u8) native_sdk.bridge.Invocation {
            return .{ .request = .{ .id = "skill-test", .command = command, .payload = payload }, .source = .{ .origin = "zero://app", .window_id = 3 } };
        }
    };
    var home = std.testing.tmpDir(.{});
    defer home.cleanup();
    var source = std.testing.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    const home_path = try home.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home_path);
    const source_path = try source.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(source_path);
    try source.dir.writeFile(std.testing.io, .{ .sub_path = "SKILL.md", .data = "---\nname: demo\ndescription: Demo\n---\nHello.\n" });
    var store: skill_management.FileStore = .{ .file = config_file.testing.file(.skill_installations, home_path) };
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.skillImportFixture(control, home_path, &store);
    defer control.deinit();
    var host: Host = .{ .path = source_path };
    var boundary = try Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{
        .context = &host,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .request_dialog_fn = Host.request,
        .cancel_dialog_fn = Host.cancelDialog,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer boundary.deinit();
    _ = try boundary.delivery.connect(3, boundary.transport());
    var output: [4096]u8 = undefined;
    const choose = "{\"kind\":\"directory\",\"target\":{\"kind\":\"personal\",\"workspaceId\":null,\"expectedWorkspaceEpoch\":null,\"installId\":null}}";
    const native = boundary.register(@import("policy.zig").product(.release));
    const chooser = native.async_registry.find(commands.choose_skill_import).?;
    const external_uninstall = native.registry.find(commands.uninstall_external_skill).?;
    const removal = try external_uninstall.invoke_fn(external_uninstall.context, Host.invocation(
        commands.uninstall_external_skill,
        std.mem.trim(u8, @embedFile("skill_uninstall_external.fixture"), "\r\n"),
    ), &output);
    try std.testing.expect(std.mem.indexOf(u8, removal, "\"reason\":\"busy\"") != null);
    try std.testing.expectError(error.InvalidBridgePayload, external_uninstall.invoke_fn(external_uninstall.context, Host.invocation(
        commands.uninstall_external_skill,
        "{\"skillId\":\"external-review\",\"expectedCatalogRevision\":\"personal-catalog\",\"path\":\"outside\"}",
    ), &output));
    try chooser.invoke_fn(chooser.context, Host.invocation(commands.choose_skill_import, choose), host.responder());
    try std.testing.expectEqual(@as(usize, 0), host.response_len);
    host.finish();
    const prepared = host.response[0..host.response_len];
    try std.testing.expect(std.mem.indexOf(u8, prepared, "\"blocker\":\"busy\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared, source_path) == null);
    const commit = "{\"previewId\":\"1\",\"preparationRevision\":\"1\",\"confirmation\":\"create\"}";
    const busy = try Dispatcher.installSkill(&boundary, Host.invocation(commands.install_skill, commit), &output);
    try std.testing.expect(std.mem.indexOf(u8, busy, "\"reason\":\"busy\"") != null);
    try std.testing.expect(boundary.skill_grants.grant != null);
    try std.testing.expectError(error.FileNotFound, home.dir.statFile(std.testing.io, ".agents", .{ .follow_symlinks = false }));
    const retarget = "{\"previewId\":\"1\",\"preparationRevision\":\"1\",\"target\":{\"kind\":\"personal\",\"workspaceId\":null,\"expectedWorkspaceEpoch\":null,\"installId\":null}}";
    _ = try Dispatcher.prepareSkillImport(&boundary, Host.invocation(commands.prepare_skill_import, retarget), &output);
    const stale = try Dispatcher.installSkill(&boundary, Host.invocation(commands.install_skill, commit), &output);
    try std.testing.expect(std.mem.indexOf(u8, stale, "\"reason\":\"invalid_preview\"") != null);
    product_control.TestSupport.finishSkillImportFixture(control);
    const fresh_commit = "{\"previewId\":\"1\",\"preparationRevision\":\"2\",\"confirmation\":\"create\"}";
    const accepted = try Dispatcher.installSkill(&boundary, Host.invocation(commands.install_skill, fresh_commit), &output);
    if (std.mem.indexOf(u8, accepted, "\"accepted\":true") == null) std.debug.print("Skill admission result: {s}\n", .{accepted});
    try std.testing.expect(std.mem.indexOf(u8, accepted, "\"accepted\":true") != null);
    try std.testing.expect(boundary.skill_grants.grant == null);
    const replay = try Dispatcher.installSkill(&boundary, Host.invocation(commands.install_skill, fresh_commit), &output);
    try std.testing.expect(std.mem.indexOf(u8, replay, "\"reason\":\"invalid_preview\"") != null);
    // A later preparation cannot revoke the already published transaction.
    try source.dir.writeFile(std.testing.io, .{ .sub_path = "SKILL.md", .data = "---\nname: another\ndescription: Another\n---\nHello.\n" });
    try chooser.invoke_fn(chooser.context, Host.invocation(commands.choose_skill_import, choose), host.responder());
    host.finish();
    const grant = boundary.skill_grants.grant.?;
    boundary.breakConnection();
    try std.testing.expect(boundary.skill_grants.grant == null);
    try std.testing.expectError(error.InvalidPreparation, control.preflightSkillImport(grant.preparation.id, grant.preparation.revision, .create));
    _ = try home.dir.statFile(std.testing.io, ".agents/skills/demo/SKILL.md", .{ .follow_symlinks = false });
    // Local pending state settles before the native completion, and a late
    // selected result cannot respond again. SDK slot reuse is tested through
    // Runtime dispatch in the Application SDK consumption suite.
    for (0..80) |_| {
        _ = try boundary.delivery.connect(3, boundary.transport());
        host.response_len = 0;
        try chooser.invoke_fn(chooser.context, Host.invocation(commands.choose_skill_import, choose), host.responder());
        try std.testing.expectEqual(@as(usize, 0), host.response_len);
        boundary.breakConnection();
        const responses = host.responses;
        try std.testing.expect(host.response_len != 0);
        host.finish();
        try std.testing.expectEqual(responses, host.responses);
        for (boundary.dialogs) |entry| try std.testing.expect(!entry.active);
    }
    try std.testing.expectEqual(@as(usize, 80), host.cancellations);
}

test "Workspace opening and removal Bridge validate authority and preserve files with shared Renderer results" {
    const fixture = @import("lifecycle_fixture");
    const Host = struct {
        var expected_root: []const u8 = "";
        var opens: usize = 0;
        var paths_match = true;
        var outcome: std.meta.Tag(DirectoryOpenResult) = .opened;
        fn openDirectory(_: ?*anyopaque, path: []const u8) DirectoryOpenResult {
            paths_match = paths_match and std.mem.eql(u8, expected_root, path);
            opens += 1;
            return switch (outcome) {
                .opened => .opened,
                .directory_unavailable => .{ .directory_unavailable = error.InjectedMissingDirectory },
                .system_open_failed => .{ .system_open_failed = error.InjectedHandoffFailure },
            };
        }
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            @memset(out, 7);
            return true;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "project", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project/keep.txt", .data = "keep" });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPathFile(std.testing.io, "project", &root_buffer);
    const root = root_buffer[0..root_len];
    Host.expected_root = root;
    Host.opens = 0;
    Host.paths_match = true;
    Host.outcome = .opened;
    fixture.fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .max_tasks = 1, .max_runs_per_task = 1 }, fixture.productControlConfiguration());
    var dispatcher = try Dispatcher.init(std.testing.allocator, &control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .open_directory_fn = Host.openDirectory,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer {
        dispatcher.deinit();
        control.shutdownExecutor();
        runtime.shutdown() catch unreachable;
        control.deinit();
        runtime.deinit();
    }
    try std.testing.expectEqual(@as(u64, 1), try control.openWorkspace(.{ .workspace_root = root, .trust = .explicitly_trusted }));
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [4096]u8 = undefined;
    var open_wire = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("workspace_open.fixture"), .{});
    defer open_wire.deinit();
    const opened = try std.json.Stringify.valueAlloc(std.testing.allocator, open_wire.value.object.get("opened").?, .{});
    defer std.testing.allocator.free(opened);
    const workspace_unavailable = try std.json.Stringify.valueAlloc(std.testing.allocator, open_wire.value.object.get("workspace_unavailable").?, .{});
    defer std.testing.allocator.free(workspace_unavailable);
    const directory_unavailable = try std.json.Stringify.valueAlloc(std.testing.allocator, open_wire.value.object.get("directory_unavailable").?, .{});
    defer std.testing.allocator.free(directory_unavailable);
    const system_open_failed = try std.json.Stringify.valueAlloc(std.testing.allocator, open_wire.value.object.get("system_open_failed").?, .{});
    defer std.testing.allocator.free(system_open_failed);
    const open_request = "{\"id\":\"open\",\"command\":\"metawork.workspaces.open\",\"payload\":{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"1\"}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(open_request, source, &output), "handler_failed") != null);
    const request = "{\"id\":\"remove\",\"command\":\"metawork.workspaces.remove\",\"payload\":{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"1\"}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(request, source, &output), "handler_failed") != null);
    const project_request = "{\"id\":\"project\",\"command\":\"metawork.workspaces.removeProject\",\"payload\":{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"1\"}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(project_request, source, &output), "handler_failed") != null);
    _ = native.dispatch("{\"id\":\"connect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, &output);
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(open_request, .{ .origin = "zero://app", .window_id = 4 }, &output), "handler_failed") != null);
    for ([_][]const u8{
        "{\"id\":\"open\",\"command\":\"metawork.workspaces.open\",\"payload\":{\"workspaceId\":\"0\",\"expectedWorkspaceEpoch\":\"1\"}}",
        "{\"id\":\"open\",\"command\":\"metawork.workspaces.open\",\"payload\":{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"1\",\"path\":\"C:/outside\"}}",
    }) |invalid_open| try std.testing.expect(std.mem.indexOf(u8, native.dispatch(invalid_open, source, &output), "handler_failed") != null);
    for ([_][]const u8{
        "{\"id\":\"open\",\"command\":\"metawork.workspaces.open\",\"payload\":{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"2\"}}",
        "{\"id\":\"open\",\"command\":\"metawork.workspaces.open\",\"payload\":{\"workspaceId\":\"99\",\"expectedWorkspaceEpoch\":\"1\"}}",
    }) |stale_open| try std.testing.expect(std.mem.indexOf(u8, native.dispatch(stale_open, source, &output), workspace_unavailable) != null);
    try std.testing.expectEqual(@as(usize, 0), Host.opens);
    const before_open = control.currentRevision();
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(open_request, source, &output), opened) != null);
    try std.testing.expectEqual(before_open, control.currentRevision());
    try std.testing.expectEqual(@as(usize, 1), Host.opens);
    Host.outcome = .directory_unavailable;
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(open_request, source, &output), directory_unavailable) != null);
    try std.testing.expectEqual(@as(usize, 2), Host.opens);
    Host.outcome = .system_open_failed;
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(open_request, source, &output), system_open_failed) != null);
    try std.testing.expectEqual(@as(usize, 3), Host.opens);
    Host.outcome = .opened;
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(open_request, source, &output), opened) != null);
    try std.testing.expectEqual(@as(usize, 4), Host.opens);
    try std.testing.expect(Host.paths_match);
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(request, .{ .origin = "zero://app", .window_id = 4 }, &output), "handler_failed") != null);
    const invalid = "{\"id\":\"remove\",\"command\":\"metawork.workspaces.remove\",\"payload\":{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"1\",\"path\":\"/tmp/project\"}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(invalid, source, &output), "handler_failed") != null);
    var wire = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("workspace_removal.fixture"), .{});
    defer wire.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const accepted = try std.json.Stringify.valueAlloc(arena.allocator(), wire.value.object.get("accepted").?, .{});
    const changed = try std.json.Stringify.valueAlloc(arena.allocator(), wire.value.object.get("changed").?, .{});
    const unavailable = try std.json.Stringify.valueAlloc(arena.allocator(), wire.value.object.get("unavailable").?, .{});
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(project_request, .{ .origin = "zero://app", .window_id = 4 }, &output), "handler_failed") != null);
    const invalid_project = "{\"id\":\"project\",\"command\":\"metawork.workspaces.removeProject\",\"payload\":{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"1\",\"path\":\"/outside\"}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(invalid_project, source, &output), "handler_failed") != null);
    const stale_project = "{\"id\":\"project\",\"command\":\"metawork.workspaces.removeProject\",\"payload\":{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"2\"}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(stale_project, source, &output), changed) != null);
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(project_request, source, &output), accepted) != null);
    var project_projections: [1]product_control.WorkspaceProjection = undefined;
    const project = (try control.copyWorkspaceProjections(&project_projections))[0];
    try std.testing.expect(!project.project_entry);
    try std.testing.expectEqual(@as(u64, 1), project.epoch);
    try std.testing.expect(project.authorization == .available);
    try std.testing.expectEqual(@as(u64, 1), try control.openWorkspace(.{ .workspace_root = root, .trust = .explicitly_trusted }));
    try std.testing.expect((try control.copyWorkspaceProjections(&project_projections))[0].project_entry);
    const stale = "{\"id\":\"remove\",\"command\":\"metawork.workspaces.remove\",\"payload\":{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"2\"}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(stale, source, &output), changed) != null);
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(request, source, &output), accepted) != null);
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(open_request, source, &output), workspace_unavailable) != null);
    try std.testing.expectEqual(@as(usize, 4), Host.opens);
    _ = try tmp.dir.statFile(std.testing.io, "project/keep.txt", .{});
    var projections: [1]product_control.WorkspaceProjection = undefined;
    try std.testing.expectEqual(@as(usize, 0), (try control.copyWorkspaceProjections(&projections)).len);
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(request, source, &output), unavailable) != null);
    try std.testing.expectEqual(@as(u64, 1), try control.openWorkspace(.{ .workspace_root = root, .trust = .explicitly_trusted }));
    // Removing an already missing directory does not require opening it again.
    try tmp.dir.deleteTree(std.testing.io, "project");
    const missing = "{\"id\":\"remove\",\"command\":\"metawork.workspaces.remove\",\"payload\":{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"3\"}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(missing, source, &output), accepted) != null);
}

test "the Office card's answer decodes the Renderer's exact payload and reaches Product Control" {
    const fixture = @import("lifecycle_fixture");
    const Host = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            @memset(out, 7);
            return true;
        }
        fn dispatch(n: native_sdk.bridge.Dispatcher, source: native_sdk.bridge.Source, output: []u8, payload: []const u8) []const u8 {
            var bytes: [2048]u8 = undefined;
            const request = std.fmt.bufPrint(&bytes, "{{\"id\":\"office\",\"command\":\"{s}\",\"payload\":{s}}}", .{ commands.office_answer_request, payload }) catch unreachable;
            return n.dispatch(request, source, output);
        }
        fn contains(haystack: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, haystack, needle) != null;
        }
    };
    fixture.fake_core.reset();
    const runtime = try fixture.createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        fixture.shutdownTestComposition(runtime) catch unreachable;
        fixture.deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, fixture.productControlConfiguration());
    defer control.deinit();
    try fixture.installProductControlExecution(&control);
    const task_id = try control.createTask(fixture.productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    var dispatcher = try Dispatcher.init(std.testing.allocator, &control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer dispatcher.deinit();
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [4096]u8 = undefined;
    var buffer: [512]u8 = undefined;
    // The payload exactly as services/requests/office.ts sends it (pinned
    // there by scripts/office-request.test.mjs).
    const install = try std.fmt.bufPrint(&buffer, "{{\"taskId\":\"{d}\",\"runId\":\"7\",\"revision\":1,\"action\":\"install\",\"text\":null}}", .{task_id});
    // Before the window connects nothing reaches Control.
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, install), "handler_failed"));
    _ = native.dispatch("{\"id\":\"c\",\"command\":\"" ++ commands.connect ++ "\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, &output);
    // Decoded and answered by Control: no request stands, so not accepted.
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, install), "{\"accepted\":false}"));
    var continuation: [512]u8 = undefined;
    const proceed = try std.fmt.bufPrint(&continuation, "{{\"taskId\":\"{d}\",\"runId\":\"7\",\"revision\":1,\"action\":\"continue\",\"text\":\"I approved the Office component download. Continue the Office task.\"}}", .{task_id});
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, proceed), "{\"accepted\":false}"));
    for ([_][]const u8{
        "{\"taskId\":\"1\",\"runId\":\"7\",\"revision\":1,\"action\":\"install\"}",
        "{\"taskId\":\"1\",\"runId\":\"7\",\"revision\":1,\"action\":\"reinstall\",\"text\":null}",
        "{\"taskId\":\"1\",\"runId\":\"7\",\"revision\":1,\"action\":\"install\",\"text\":\"go\"}",
        "{\"taskId\":\"1\",\"runId\":\"7\",\"revision\":1,\"action\":\"continue\",\"text\":null}",
        "{\"taskId\":\"1\",\"runId\":\"7\",\"revision\":1,\"action\":\"continue\",\"text\":\"\"}",
        "{\"taskId\":\"0\",\"runId\":\"7\",\"revision\":1,\"action\":\"install\",\"text\":null}",
        "{\"taskId\":\"1\",\"runId\":\"7\",\"revision\":1,\"action\":\"install\",\"text\":null,\"operationId\":\"x\"}",
    }) |invalid| try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, invalid), "handler_failed"));
}

test "a menu read answers its own request once, and a newer one of its kind or a lost connection settles it" {
    const Host = struct {
        read: ?models_contract.MenuSink(.load) = null,
        ratios: ?models_contract.MenuSink(.ratio) = null,
        reads: usize = 0,
        response: [4096]u8 = undefined,
        response_len: usize = 0,
        responses: usize = 0,

        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn refresh(_: *anyopaque) models_contract.CommandResult {
            unreachable;
        }
        fn load(context: *anyopaque, read: models_contract.MenuSink(.load)) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.read = read;
            self.reads += 1;
        }
        fn readRatios(context: *anyopaque, read: models_contract.MenuSink(.ratio)) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.ratios = read;
        }
        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, bytes: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            @memcpy(self.response[0..bytes.len], bytes);
            self.response_len = bytes.len;
            self.responses += 1;
        }
        fn invoke(self: *@This(), native: native_sdk.bridge.Dispatcher, window_id: u64, id: []const u8, generation: u64, rest: []const u8) !void {
            return self.invokeCommand(commands.models_read_load, native, window_id, id, generation, rest);
        }
        fn invokeCommand(self: *@This(), command: []const u8, native: native_sdk.bridge.Dispatcher, window_id: u64, id: []const u8, generation: u64, rest: []const u8) !void {
            var bytes: [256]u8 = undefined;
            const payload = try std.fmt.bufPrint(&bytes, "{{\"generation\":\"{d}\"{s}}}", .{ generation, rest });
            const handler = native.async_registry.find(command).?;
            const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = window_id };
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = id, .command = command, .payload = payload }, .source = source }, .{ .context = self, .source = source, .respond_fn = receive });
        }
        fn expect(self: *@This(), responses: usize, id: []const u8, needle: []const u8) !void {
            try std.testing.expectEqual(responses, self.responses);
            const bytes = self.response[0..self.response_len];
            try std.testing.expect(std.mem.indexOf(u8, bytes, id) != null);
            try std.testing.expect(std.mem.indexOf(u8, bytes, needle) != null);
        }
    };
    var harness: Host = .{};
    // Neither read touches Product Control.
    var dispatcher = try Dispatcher.init(std.testing.allocator, undefined, undefined, undefined, .{
        .context = &harness,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    dispatcher.control = null;
    defer dispatcher.deinit();
    dispatcher.setModelsHost(.{ .context = &harness, .refresh_catalog_fn = Host.refresh, .read_load_fn = Host.load, .read_ratios_fn = Host.readRatios });
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    const connect = "{\"id\":\"c\",\"command\":\"" ++ commands.connect ++ "\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}";
    var output: [4096]u8 = undefined;
    _ = native.dispatch(connect, source, &output);
    const generation = dispatcher.productDelivery().connectedGeneration().?;

    // Another window, another connection and any other payload reach nobody.
    for ([_]struct { u64, u64, []const u8 }{
        .{ 4, generation, ",\"requestId\":\"9\"" },
        .{ 3, generation + 1, ",\"requestId\":\"9\"" },
        .{ 3, generation, ",\"requestId\":\"0\"" },
        .{ 3, generation, "" },
        .{ 3, generation, ",\"requestId\":\"9\",\"modelId\":\"a\"" },
    }, 1..) |refused, count| {
        try harness.invoke(native, refused[0], "bad", refused[1], refused[2]);
        try harness.expect(count, "bad", "handler_failed");
    }
    try std.testing.expectEqual(@as(usize, 0), harness.reads);

    // The answer goes to the read that waits, in the shape the Renderer reads.
    try harness.invoke(native, 3, "first", generation, ",\"requestId\":\"8\"");
    try std.testing.expectEqual(@as(usize, 5), harness.responses);
    try harness.invoke(native, 3, "second", generation, ",\"requestId\":\"9\"");
    try harness.expect(6, "first", "{\"requestId\":\"8\",\"state\":\"superseded\",\"models\":[]}");
    harness.read.?.answer(&.{
        .{ .model_id = "glm-5.3-flash", .level = .normal },
        .{ .model_id = "glm-5.3", .level = .busy },
        .{ .model_id = "kimi-k3", .level = .congested },
        .{ .model_id = "qwen-4", .level = .recovering },
        .{ .model_id = "a \"quoted\" id", .level = .unavailable },
    });
    try harness.expect(7, "second", std.mem.trimEnd(u8, @embedFile("model_load.fixture"), "\r\n"));
    // Answered once: what comes later has nobody to tell.
    harness.read.?.answer(&.{});
    try std.testing.expectEqual(@as(usize, 7), harness.responses);

    // The ratios have a command and an answer of their own: neither read
    // settles the other, and every number goes out as it came.
    try harness.invokeCommand(commands.models_read_ratios, native, 3, "bad ratio", generation, ",\"requestId\":\"0\"");
    try harness.expect(8, "bad ratio", "handler_failed");
    try harness.invoke(native, 3, "load", generation, ",\"requestId\":\"20\"");
    try harness.invokeCommand(commands.models_read_ratios, native, 3, "ratio", generation, ",\"requestId\":\"9\"");
    try std.testing.expectEqual(@as(usize, 8), harness.responses);
    harness.ratios.?.answer(&.{
        .{ .model_id = "kimi-k3.1-pro", .ratio = 1.19 },
        .{ .model_id = "glm-5.3-flash", .ratio = 0.059 },
        .{ .model_id = "glm-5.3", .ratio = 1 },
        .{ .model_id = "a \"quoted\" id", .ratio = 12.5 },
    });
    try harness.expect(9, "ratio", std.mem.trimEnd(u8, @embedFile("model_ratios.fixture"), "\r\n"));
    try harness.invokeCommand(commands.models_read_ratios, native, 3, "older ratio", generation, ",\"requestId\":\"10\"");
    try harness.invokeCommand(commands.models_read_ratios, native, 3, "newer ratio", generation, ",\"requestId\":\"11\"");
    try harness.expect(10, "older ratio", "{\"requestId\":\"10\",\"state\":\"superseded\",\"models\":[]}");
    harness.ratios.?.answer(null);
    try harness.expect(11, "newer ratio", "{\"requestId\":\"11\",\"state\":\"unavailable\",\"models\":[]}");
    harness.read.?.answer(&.{});
    try harness.expect(12, "load", "{\"requestId\":\"20\",\"state\":\"ready\",\"models\":[]}");

    // Not learned, a connection replaced or lost, and no Host all say so.
    try harness.invoke(native, 3, "third", generation, ",\"requestId\":\"10\"");
    harness.read.?.answer(null);
    try harness.expect(13, "third", "{\"requestId\":\"10\",\"state\":\"unavailable\",\"models\":[]}");
    try harness.invoke(native, 3, "fourth", generation, ",\"requestId\":\"11\"");
    _ = native.dispatch(connect, source, &output);
    try harness.expect(14, "fourth", "\"state\":\"unavailable\"");
    const next = dispatcher.productDelivery().connectedGeneration().?;
    try harness.invoke(native, 3, "fifth", next, ",\"requestId\":\"12\"");
    try harness.invokeCommand(commands.models_read_ratios, native, 3, "fifth ratio", next, ",\"requestId\":\"12\"");
    dispatcher.breakConnection();
    try harness.expect(16, "fifth ratio", "\"state\":\"unavailable\"");
    _ = native.dispatch(connect, source, &output);
    dispatcher.setModelsHost(null);
    try harness.invoke(native, 3, "sixth", dispatcher.productDelivery().connectedGeneration().?, ",\"requestId\":\"13\"");
    try harness.expect(17, "sixth", "\"state\":\"unavailable\"");
    try std.testing.expectEqual(@as(usize, 6), harness.reads);
}

test "knowledge commands reach Application only from the connection that asks, in the Renderer's exact shape" {
    const Host = struct {
        request: ?knowledge.Request = null,
        asked: ?std.meta.Tag(KnowledgeAsk) = null,
        request_id: u64 = 0,
        account: [16]u8 = undefined,
        account_len: usize = 0,
        cancels: usize = 0,
        refusals: usize = 0,

        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancelTimer(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn start(context: *anyopaque, account: []const u8) KnowledgeStartOutcome {
            const self: *@This() = @ptrCast(@alignCast(context));
            @memcpy(self.account[0..account.len], account);
            self.account_len = account.len;
            return .started;
        }
        fn read(context: *anyopaque, _: native_sdk.bridge.AsyncResponder, _: []const u8, request_id: u64, account: []const u8, asked: KnowledgeAsk) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(std.mem.eql(u8, account, "7"));
            self.asked = asked;
            self.request = if (asked == .service) asked.service else null;
            self.request_id = request_id;
            return true;
        }
        fn cancel(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.cancels += 1;
        }
        fn receive(context: *anyopaque, _: native_sdk.bridge.Source, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.refusals += 1;
        }
        fn invoke(self: *@This(), native: native_sdk.bridge.Dispatcher, source: native_sdk.bridge.Source, command: []const u8, payload: []const u8) !?knowledge.Request {
            self.request = null;
            self.asked = null;
            const handler = native.async_registry.find(command).?;
            try handler.invoke_fn(handler.context, .{ .request = .{ .id = "k", .command = command, .payload = payload }, .source = source }, .{ .context = self, .source = source, .respond_fn = receive });
            return self.request;
        }
    };
    var harness: Host = .{};
    // No knowledge command touches Product Control.
    var dispatcher = try Dispatcher.init(std.testing.allocator, undefined, undefined, undefined, .{
        .context = &harness,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancelTimer,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    dispatcher.control = null;
    defer dispatcher.deinit();
    dispatcher.setKnowledgeHost(.{ .context = &harness, .start_fn = Host.start, .ask_fn = Host.read, .cancel_fn = Host.cancel });
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [4096]u8 = undefined;
    _ = native.dispatch("{\"id\":\"c\",\"command\":\"" ++ commands.connect ++ "\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, &output);
    try std.testing.expectEqual(1, dispatcher.productDelivery().connectedGeneration().?);

    const started = native.dispatch("{\"id\":\"s\",\"command\":\"" ++ commands.knowledge_start ++ "\",\"payload\":{\"accountId\":\"7\"}}", source, &output);
    try std.testing.expect(std.mem.indexOf(u8, started, "{\"outcome\":\"started\"}") != null);
    try std.testing.expectEqualStrings("7", harness.account[0..harness.account_len]);

    const spaces = (try harness.invoke(native, source, commands.knowledge_list_spaces, "{\"generation\":\"1\",\"requestId\":\"5\",\"accountId\":\"7\",\"fresh\":true}")).?;
    try std.testing.expect(spaces.spaces.fresh);
    try std.testing.expectEqual(5, harness.request_id);
    try std.testing.expect((try harness.invoke(native, source, commands.knowledge_read_measures, "{\"generation\":\"1\",\"requestId\":\"6\",\"accountId\":\"7\"}")).? == .measures);
    const id = "resource_package:0123456789abcdef0123456789abcdef";
    const files = (try harness.invoke(native, source, commands.knowledge_list_files, "{\"generation\":\"1\",\"requestId\":\"7\",\"accountId\":\"7\",\"spaceId\":\"" ++ id ++ "\"}")).?;
    try std.testing.expectEqualStrings(id, &files.files);
    const file = (try harness.invoke(native, source, commands.knowledge_read_file, "{\"generation\":\"1\",\"requestId\":\"8\",\"accountId\":\"7\",\"spaceId\":\"" ++ id ++ "\",\"name\":\"a/one.pdf\"}")).?;
    try std.testing.expectEqualStrings(id, &file.file.space);
    const key = "{\"generation\":\"1\",\"requestId\":\"8\",\"accountId\":\"7\"";
    // Without a confirmation nothing is deleted; with one it is the one shown.
    const asked = (try harness.invoke(native, source, commands.knowledge_remove, key ++ ",\"spaceId\":\"" ++ id ++ "\",\"confirmation\":null}")).?;
    try std.testing.expectEqual(null, asked.remove.confirmation);
    const confirmed = (try harness.invoke(native, source, commands.knowledge_remove, key ++ ",\"spaceId\":\"" ++ id ++ "\",\"confirmation\":\"4\"}")).?;
    try std.testing.expectEqual(4, confirmed.remove.confirmation.?);
    for ([_]struct { []const u8, []const u8, std.meta.Tag(KnowledgeAsk) }{
        .{ commands.knowledge_create, key ++ ",\"name\":\"New\",\"description\":\"\"}", .service },
        .{ commands.knowledge_remove_material, key ++ ",\"spaceId\":\"" ++ id ++ "\",\"path\":\"a\",\"folder\":true}", .service },
        .{ commands.knowledge_begin_upload, key ++ ",\"spaceId\":\"" ++ id ++ "\",\"picks\":[\"3\",\"4\"],\"links\":[\"https://example.com/a\"]}", .begin_upload },
        .{ commands.knowledge_pick_materials, key ++ ",\"folder\":true,\"dropped\":[],\"more\":false}", .pick },
        .{ commands.knowledge_read_upload, key ++ "}", .read_upload },
        .{ commands.knowledge_stop_upload, key ++ "}", .stop_upload },
    }) |case| {
        _ = try harness.invoke(native, source, case[0], case[1]);
        try std.testing.expectEqual(case[2], harness.asked.?);
    }
    try std.testing.expectEqual(0, harness.refusals);
    // The id goes into an address: nothing else than one passes.
    for ([_]struct { []const u8, []const u8 }{
        .{ commands.knowledge_list_files, "{\"generation\":\"1\",\"requestId\":\"8\",\"accountId\":\"7\",\"spaceId\":\"../me/session\"}" },
        .{ commands.knowledge_read_file, "{\"generation\":\"1\",\"requestId\":\"8\",\"accountId\":\"7\",\"spaceId\":\"" ++ id ++ "\",\"name\":\"\"}" },
        .{ commands.knowledge_list_spaces, "{\"generation\":\"2\",\"requestId\":\"8\",\"accountId\":\"7\",\"fresh\":false}" },
        .{ commands.knowledge_read_measures, "{\"generation\":\"1\",\"requestId\":\"0\",\"accountId\":\"7\"}" },
        .{ commands.knowledge_read_measures, "{\"generation\":\"1\",\"requestId\":\"8\",\"accountId\":\"\"}" },
        .{ commands.knowledge_read_measures, "{\"generation\":\"1\",\"requestId\":\"8\",\"accountId\":[55]}" },
    }, 1..) |refused, count| {
        try std.testing.expectEqual(null, try harness.invoke(native, source, refused[0], refused[1]));
        try std.testing.expectEqual(count, harness.refusals);
    }
    const cancels = harness.cancels;
    dispatcher.breakConnection();
    try std.testing.expectEqual(cancels + 1, harness.cancels);
}

test "Task and project pin Bridge receipts follow the Product owner" {
    const fixture = @import("lifecycle_fixture");
    const Host = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            @memset(out, 7);
            return true;
        }
        fn dispatch(n: native_sdk.bridge.Dispatcher, source: native_sdk.bridge.Source, output: []u8, command: []const u8, payload: []const u8) []const u8 {
            var bytes: [2048]u8 = undefined;
            const request = std.fmt.bufPrint(&bytes, "{{\"id\":\"pin\",\"command\":\"{s}\",\"payload\":{s}}}", .{ command, payload }) catch unreachable;
            return n.dispatch(request, source, output);
        }
        fn contains(haystack: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, haystack, needle) != null;
        }
    };
    fixture.fake_core.reset();
    const runtime = try fixture.createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        fixture.shutdownTestComposition(runtime) catch unreachable;
        fixture.deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, fixture.productControlConfiguration());
    defer control.deinit();
    try fixture.installProductControlExecution(&control);
    const task_id = try control.createTask(fixture.productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const workspace_id = control.testTask(task_id).?.durable.workspace_id;
    const epoch = control.workspace.facts(workspace_id).?.epoch;
    try std.testing.expect(control.workspace.facts(workspace_id).?.project_entry);
    var dispatcher = try Dispatcher.init(std.testing.allocator, &control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer dispatcher.deinit();
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [4096]u8 = undefined;
    var buffer: [512]u8 = undefined;

    const pin_task = try std.fmt.bufPrint(&buffer, "{{\"taskId\":\"{d}\",\"pinned\":true}}", .{task_id});
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, commands.set_task_pinned, pin_task), "handler_failed"));
    _ = Host.dispatch(native, source, &output, commands.connect, "{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}");
    try std.testing.expect(Host.contains(Host.dispatch(native, .{ .origin = "zero://app", .window_id = 4 }, &output, commands.set_task_pinned, pin_task), "handler_failed"));
    for ([_][]const u8{
        "{\"taskId\":\"0\",\"pinned\":true}",
        "{\"taskId\":\"1\",\"pinned\":\"true\"}",
        "{\"taskId\":\"1\",\"pinned\":true,\"recentOrder\":\"9\"}",
        "{\"taskId\":\"1\"}",
    }) |invalid| try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, commands.set_task_pinned, invalid), "handler_failed"));
    try std.testing.expect(!try control.taskPinned(task_id));
    const recent_order = control.testTask(task_id).?.durable.recent_order;
    const pinned_receipt = try std.fmt.allocPrint(std.testing.allocator, "{{\"applied\":true,\"taskId\":\"{d}\",\"pinned\":true,\"reason\":null}}", .{task_id});
    defer std.testing.allocator.free(pinned_receipt);
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, commands.set_task_pinned, pin_task), pinned_receipt));
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, commands.set_task_pinned, pin_task), pinned_receipt));
    try std.testing.expect(try control.taskPinned(task_id));
    try std.testing.expectEqual(recent_order, control.testTask(task_id).?.durable.recent_order);
    try std.testing.expect(Host.contains(
        Host.dispatch(native, source, &output, commands.set_task_pinned, "{\"taskId\":\"99\",\"pinned\":false}"),
        "{\"applied\":false,\"taskId\":\"99\",\"pinned\":null,\"reason\":\"task_missing\"}",
    ));

    const pin_project = try std.fmt.bufPrint(&buffer, "{{\"workspaceId\":\"{d}\",\"expectedWorkspaceEpoch\":\"{d}\",\"pinned\":true}}", .{ workspace_id, epoch });
    const stale_project = try std.fmt.allocPrint(std.testing.allocator, "{{\"workspaceId\":\"{d}\",\"expectedWorkspaceEpoch\":\"{d}\",\"pinned\":true}}", .{ workspace_id, epoch + 1 });
    defer std.testing.allocator.free(stale_project);
    const extra_project = try std.fmt.allocPrint(std.testing.allocator, "{{\"workspaceId\":\"{d}\",\"expectedWorkspaceEpoch\":\"{d}\",\"pinned\":true,\"path\":\"/outside\"}}", .{ workspace_id, epoch });
    defer std.testing.allocator.free(extra_project);
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, commands.set_project_pinned, extra_project), "handler_failed"));
    const changed = try std.fmt.allocPrint(std.testing.allocator, "{{\"accepted\":false,\"workspaceId\":\"{d}\",\"reason\":\"workspace_changed\"}}", .{workspace_id});
    defer std.testing.allocator.free(changed);
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, commands.set_project_pinned, stale_project), changed));
    try std.testing.expect(!control.workspace.facts(workspace_id).?.project_pinned);
    const accepted = try std.fmt.allocPrint(std.testing.allocator, "{{\"accepted\":true,\"workspaceId\":\"{d}\",\"reason\":null}}", .{workspace_id});
    defer std.testing.allocator.free(accepted);
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, commands.set_project_pinned, pin_project), accepted));
    try std.testing.expect(control.workspace.facts(workspace_id).?.project_pinned);

    // Without its project entry a project cannot be pinned.
    try control.removeProjectAtEpoch(workspace_id, epoch);
    const unavailable = try std.fmt.allocPrint(std.testing.allocator, "{{\"accepted\":false,\"workspaceId\":\"{d}\",\"reason\":\"workspace_unavailable\"}}", .{workspace_id});
    defer std.testing.allocator.free(unavailable);
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, commands.set_project_pinned, pin_project), unavailable));
    try std.testing.expect(try control.taskPinned(task_id));
}

test "add debt stock exceeds a message and saturation preserves existing associations" {
    // This isolated saturation test supplies only the fields rememberAddDebt owns.
    // Product-backed cleanup and grant retention are exercised by the add tests.
    var dispatcher: Dispatcher = undefined;
    dispatcher.control = null;
    dispatcher.add_debt = @splat(null);
    for (0..attachment_grant.capacity) |index| {
        const debt: Dispatcher.AddDebt = .{ .generation = 1, .window_id = 3, .batch_id = index + 1, .attachment_id = index + 1 };
        try dispatcher.rememberAddDebt(debt);
        try dispatcher.rememberAddDebt(debt);
    }
    try std.testing.expectError(error.CleanupFailed, dispatcher.rememberAddDebt(.{ .generation = 1, .window_id = 3, .batch_id = 999, .attachment_id = 999 }));
    for (dispatcher.add_debt, 0..) |slot, index| try std.testing.expectEqual(@as(?u64, index + 1), slot.?.attachment_id);
}

/// Settings' memory switch: `null` is a store that is not open.
fn writeMemorySwitch(writer: *std.Io.Writer, enabled: ?bool) std.Io.Writer.Error!void {
    const value = enabled orelse return writer.writeAll("{\"state\":\"unavailable\"}");
    try writer.print("{{\"state\":\"ready\",\"enabled\":{}}}", .{value});
}

test "memory replies carry the switch and nothing else" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeMemorySwitch(&writer, null);
    try std.testing.expectEqualStrings("{\"state\":\"unavailable\"}", writer.buffered());
    writer = std.Io.Writer.fixed(&buffer);
    try writeMemorySwitch(&writer, true);
    try std.testing.expectEqualStrings("{\"state\":\"ready\",\"enabled\":true}", writer.buffered());
    writer = std.Io.Writer.fixed(&buffer);
    try writeMemorySwitch(&writer, false);
    try std.testing.expectEqualStrings("{\"state\":\"ready\",\"enabled\":false}", writer.buffered());
}

test "deleteInput bridge preserves missing-reference notice only when returnedToDraft is true" {
    const fixture = @import("lifecycle_fixture");
    const Host = struct {
        fn wake(_: ?*anyopaque) anyerror!void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) anyerror!void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
        fn cancel(_: ?*anyopaque, _: u64) anyerror!void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, out: []u8) bool {
            @memset(out, 7);
            return true;
        }
        fn dispatch(n: native_sdk.bridge.Dispatcher, source: native_sdk.bridge.Source, output: []u8, payload: []const u8) []const u8 {
            var bytes: [2048]u8 = undefined;
            const request = std.fmt.bufPrint(&bytes, "{{\"id\":\"del\",\"command\":\"{s}\",\"payload\":{s}}}", .{ commands.delete_input, payload }) catch unreachable;
            return n.dispatch(request, source, output);
        }
        fn contains(haystack: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, haystack, needle) != null;
        }
    };
    fixture.fake_core.reset();
    const runtime = try fixture.createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        fixture.shutdownTestComposition(runtime) catch unreachable;
        fixture.deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/note.txt", .data = "note" });
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const workspace = try std.fs.path.join(std.testing.allocator, &.{ home, "workspace" });
    defer std.testing.allocator.free(workspace);
    const store_root = try std.fs.path.join(std.testing.allocator, &.{ home, "attachments" });
    defer std.testing.allocator.free(store_root);
    var store = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, store_root);
    defer store.deinit();
    var config = fixture.productControlConfiguration();
    config.directories.canonical_user_home = home;
    config.attachment_store = &store;
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1, .max_runs_per_task = 2 }, config);
    defer control.deinit();
    try fixture.installProductControlExecution(&control);
    const task_id = try control.createTask(.{ .workspace_root = workspace, .trust = .explicitly_trusted }, try product_control.TestSupport.fixtureModelSelection(&control));
    const workspace_id = control.testTask(task_id).?.durable.workspace_id;
    const workspace_epoch = control.testTask(task_id).?.durable.workspace_epoch;
    var dispatcher = try Dispatcher.init(std.testing.allocator, &control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 3);
    defer dispatcher.deinit();
    const native = dispatcher.register(@import("policy.zig").product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 3 };
    var output: [4096]u8 = undefined;
    _ = native.dispatch("{\"id\":\"c\",\"command\":\"" ++ commands.connect ++ "\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}", source, &output);

    const stageAndReturn = struct {
        fn call(ctrl: *product_control.Runtime, dir: std.Io.Dir, tid: u64, wid: u64, wepoch: u64, req_id: u64, op_id: []const u8) !void {
            try dir.writeFile(std.testing.io, .{ .sub_path = "workspace/note.txt", .data = "note" });
            const staged_id = try ctrl.prepareAttachmentAdd();
            try ctrl.beginAttachmentReference(req_id, staged_id, .{ .file = .{ .workspace = .{
                .task_id = tid,
                .workspace_id = wid,
                .workspace_epoch = wepoch,
                .path = "note.txt",
            } } });
            const Capture = struct {
                done: bool = false,
                id: u64 = 0,
                fn complete(context: *anyopaque, _: u64, result: product_control.AttachmentStagingResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.done = true;
                    if (result == .ready) self.id = result.ready[0].id;
                }
            };
            var capture: Capture = .{};
            var stage_wakes = fixture.beginControlWait(ctrl);
            while (!capture.done) {
                ctrl.drainAttachmentStagingCompletions(.{ .context = &capture, .complete_fn = Capture.complete });
                if (!capture.done) try stage_wakes.next();
            }
            try std.testing.expect(capture.id != 0);
            try dir.deleteFile(std.testing.io, "workspace/note.txt");
            try std.testing.expectEqual(.accepted, (try ctrl.sendInput(op_id, tid, .{ .multimodal = .{ .text = "msg", .attachment_ids = &.{capture.id} } })).outcome);
            const task = ctrl.testTask(tid).?;
            var wakes = fixture.beginControlWait(ctrl);
            while (true) {
                try ctrl.drainAgentEvents();
                ctrl.syncLifecycle();
                var cancelled = false;
                for (task.input_submissions.items) |sub| {
                    if (std.mem.eql(u8, sub.submission.operation_id[0..sub.submission.operation_id_len], op_id) and sub.state == .cancelled) {
                        cancelled = true;
                        break;
                    }
                }
                if (cancelled) break;
                try wakes.next();
            }
        }
    }.call;

    // 1. returnedToDraft=true deletes the record and keeps the returned notice.
    try stageAndReturn(&control, tmp.dir, task_id, workspace_id, workspace_epoch, 10, "ref-a");
    var buf: [256]u8 = undefined;
    const returned_payload = try std.fmt.bufPrint(&buf, "{{\"taskId\":\"{d}\",\"operationId\":\"ref-a\",\"returnedToDraft\":true}}", .{task_id});
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, returned_payload), "\"deleted\":true"));
    try std.testing.expectEqual(@as(usize, 0), control.testTask(task_id).?.input_submissions.items.len);
    const kept = control.turnStartProjection(task_id).?;
    try std.testing.expectEqual(.returned, kept.state);
    try std.testing.expectEqualStrings("ref-a", kept.operation_id.?);

    // 2. Omitted returnedToDraft deletes the record and clears the returned notice.
    try stageAndReturn(&control, tmp.dir, task_id, workspace_id, workspace_epoch, 11, "ref-b");
    const manual_payload = try std.fmt.bufPrint(&buf, "{{\"taskId\":\"{d}\",\"operationId\":\"ref-b\"}}", .{task_id});
    try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, manual_payload), "\"deleted\":true"));
    try std.testing.expectEqual(@as(usize, 0), control.testTask(task_id).?.input_submissions.items.len);
    try std.testing.expect(control.turnStartProjection(task_id) == null);

    // 3. Invalid returnedToDraft values are rejected.
    for ([_][]const u8{
        "{\"taskId\":\"1\",\"operationId\":\"ref-a\",\"returnedToDraft\":\"true\"}",
        "{\"taskId\":\"1\",\"operationId\":\"ref-a\",\"returnedToDraft\":null}",
    }) |invalid| try std.testing.expect(Host.contains(Host.dispatch(native, source, &output, invalid), "handler_failed"));
}
