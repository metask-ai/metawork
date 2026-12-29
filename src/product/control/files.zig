//! Files in Product Control (docs/product-architecture.md §1.2):
//! a Workspace file's identity resolved to a location, file actions and
//! saves, previews and media thumbnails, file-change diffs, and the
//! attachment references and staging that read Workspace files or a
//! Task's retained originals. The I/O lanes are file_action.zig,
//! file_preview.zig and file_change_io.zig; this is their orchestration.

const std = @import("std");
const builtin = @import("builtin");
const product_log = @import("metawork_log_contract");
const runtime_module = @import("runtime.zig");
const Runtime = runtime_module.Runtime;
const Error = runtime_module.Error;
const Limits = runtime_module.Limits;
const no_follow_file = @import("no_follow_file");
const credential_match = @import("product_credential_match");
const history_writer = @import("history_writer.zig");
const lifecycle = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");
const account_contract = @import("metawork_account_contract");
const file_preview = @import("product_control_file_preview");
const file_change_io = @import("product_control_file_change_io");
const file_target = @import("product_control_file_target");
const media_source = @import("product_control_media_source");
const file_action = @import("file_action.zig");
const attachment_staging = @import("product_attachment_staging");
const product_attachment = @import("metawork_product_attachment");
const product_task = @import("metawork_product_task");
const task_runtime = product_task;
const file_change_store = product_task.file_change_store;
const control_ports = @import("metawork_product_control_ports");
const product_workspace = @import("metawork_product_workspace");
const AttachmentStagingSink = runtime_module.AttachmentStagingSink;
const DirectoryEntry = runtime_module.DirectoryEntry;
const FileAction = runtime_module.FileAction;
const FileActionCancel = runtime_module.FileActionCancel;
const FileActionSink = runtime_module.FileActionSink;
const FileActionState = runtime_module.FileActionState;
const FileChangeDiffAdmission = runtime_module.FileChangeDiffAdmission;
const FileChangeDiffSink = runtime_module.FileChangeDiffSink;
const FilePreviewMedia = runtime_module.FilePreviewMedia;
const FilePreviewSink = runtime_module.FilePreviewSink;
const FilePreviewState = runtime_module.FilePreviewState;
const FileSaveInput = runtime_module.FileSaveInput;
const FileSavePort = runtime_module.FileSavePort;
const FileTarget = runtime_module.FileTarget;
const MediaTarget = runtime_module.MediaTarget;
const MediaThumbnailResult = runtime_module.MediaThumbnailResult;
const MessageAttachment = runtime_module.MessageAttachment;
const fileActionAuthorityState = runtime_module.fileActionAuthorityState;
const filePreviewAuthorityState = runtime_module.filePreviewAuthorityState;
const file_preview_scan_bytes = runtime_module.file_preview_scan_bytes;
const max_attachment_thumbnail_bytes = runtime_module.max_attachment_thumbnail_bytes;
const projection_step_bytes = runtime_module.projection_step_bytes;
const referenceRelativePath = runtime_module.referenceRelativePath;

/// The one place a Workspace file's identity becomes a location: bounded
/// identity and authority work on the main thread, no file effect. The
/// result borrows Product state and `scratch`. A caller that waits keeps
/// its own copy and resolves the same target again before any effect.
pub fn resolveFileTarget(self: *const Runtime, target: FileTarget, scratch: *[file_target.max_path_bytes]u8) file_target.Error!file_target.Location {
    try requireFileAuthority(self);
    const location = switch (target) {
        .reference => |value| try referenceLocation(self, value, scratch),
        .output => |value| try outputLocation(self, value),
        .workspace => |value| try workspaceLocation(self, value, false),
    };
    try requireFileLocation(self, location);
    return location;
}

/// The directory listing's half of the same rule. The root itself is a
/// valid directory, and never a valid file.
pub fn resolveDirectory(self: *const Runtime, target: FileTarget.Workspace) file_target.Error!file_target.Location {
    try requireFileAuthority(self);
    const location = try workspaceLocation(self, target, true);
    try requireFileLocation(self, location);
    return location;
}

pub fn requireFileAuthority(self: *const Runtime) file_target.Error!void {
    if (self.shutting_down) return error.ShuttingDown;
    if (self.projection_security_epoch == 0) return error.StaleSecurityEpoch;
}

pub fn requireFileLocation(self: *const Runtime, location: file_target.Location) file_target.Error!void {
    if (!self.workspace.filePreviewAuthorized(location.workspace_id, location.workspace_epoch, location.root) or
        self.containsKnownCredential(location.relative) or self.containsKnownCredential(location.root))
        return error.RestrictedFile;
}

/// The path below `root` a Run's reference is read at, and the Renderer opens
/// it by. Null when no read may reach it.
pub fn referencePath(root: []const u8, kind: @FieldType(product_task.FileReference, "locator_kind"), locator: []const u8, storage: []u8) ?[]const u8 {
    const relative = referenceRelativePath(.host, root, switch (kind) {
        .workspace_path => .{ .relative = locator },
        .absolute_path => .{ .absolute = locator },
        .uri => return null,
    }, storage) orelse return null;
    return if (file_preview.validWorkspacePath(relative, false)) relative else null;
}

pub fn referenceLocation(self: *const Runtime, target: FileTarget.Reference, scratch: *[file_target.max_path_bytes]u8) file_target.Error!file_target.Location {
    const reference = self.task_runtime.fileReference(target.task_id, target.run_id, target.id) orelse return error.UnknownFile;
    if (reference.locator_kind == .uri) return error.UnsupportedFile;
    const relative = referencePath(reference.workspace_root, reference.locator_kind, reference.locator, scratch) orelse return error.RestrictedFile;
    return .{
        .workspace_id = reference.workspace_id,
        .workspace_epoch = reference.workspace_epoch,
        .root = reference.workspace_root,
        .relative = relative,
    };
}

pub fn outputLocation(self: *const Runtime, target: FileTarget.Output) file_target.Error!file_target.Location {
    const reference = self.task_runtime.outputFileReference(target.task_id, target.run_id, target.id) orelse return error.UnknownFile;
    if (reference.redacted) return error.RestrictedFile;
    // Persisted/projection bytes must still be a valid output locator.
    lifecycle.validateOutputPath(reference.locator) catch return error.RestrictedFile;
    return .{
        .workspace_id = reference.workspace_id,
        .workspace_epoch = reference.workspace_epoch,
        .root = reference.workspace_root,
        .relative = reference.locator,
        .delivered = if (reference.size_bytes) |size_bytes|
            (if (reference.sha256) |sha256| .{ .size_bytes = size_bytes, .sha256 = sha256 } else null)
        else
            null,
    };
}

pub fn workspaceLocation(self: *const Runtime, target: FileTarget.Workspace, allow_root: bool) file_target.Error!file_target.Location {
    if (target.task_id == 0) return error.RestrictedFile;
    const binding = self.workspace.binding(target.workspace_id) orelse return error.UnknownFile;
    if (binding.epoch != target.workspace_epoch or
        !self.task_runtime.workspaceFileTaskMatches(target.task_id, target.workspace_id) or
        !file_preview.validWorkspacePath(target.path, allow_root)) return error.RestrictedFile;
    return .{
        .workspace_id = target.workspace_id,
        .workspace_epoch = binding.epoch,
        .root = binding.canonical_root,
        .relative = target.path,
    };
}

/// What the root of a Workspace a file was resolved in is.
fn rootKind(self: *const Runtime, workspace_id: u64) control_ports.RootKind {
    return rootKindOf(self.workspace.facts(workspace_id).?.kind);
}

/// An automatic Workspace is made for one Task and holds only its files.
pub fn rootKindOf(kind: product_workspace.Kind) control_ports.RootKind {
    return switch (kind) {
        .automatic => .own,
        .manual => .chosen,
    };
}

pub const FileActionAdmission = union(enum) { choosing, queued, immediate: FileActionState };

/// A file operation the user asked for, as its one failure record names it.
pub const FileOperation = enum { open, show_page, reveal, copy_path, check_current, save, check, register, preview, describe, thumbnail, list_directory, media_preview, diff };

/// Numeric identities only: a reference or output id, a change id and every
/// path are text and stay out of the record. The completion id is new for
/// every request, so each retry has its own.
const FileOperationIds = struct {
    completion_id: u64,
    task_id: ?u64 = null,
    run_id: ?u64 = null,
    workspace_id: ?u64 = null,
};

fn targetIds(completion_id: u64, target: FileTarget) FileOperationIds {
    return switch (target) {
        .reference => |value| .{ .completion_id = completion_id, .task_id = value.task_id, .run_id = value.run_id },
        .output => |value| .{ .completion_id = completion_id, .task_id = value.task_id, .run_id = value.run_id },
        .workspace => |value| .{ .completion_id = completion_id, .task_id = value.task_id, .workspace_id = value.workspace_id },
    };
}

fn actionIds(completion_id: u64, input: *const file_action.Input) FileOperationIds {
    var ids: FileOperationIds = switch (input.subject) {
        .file => |value| targetIds(completion_id, value.target),
        .page => |value| targetIds(completion_id, value.target),
        .registration => |value| .{ .completion_id = completion_id, .task_id = value.task_id, .run_id = value.run_id },
    };
    ids.workspace_id = input.location.workspace_id;
    return ids;
}

fn actionOperation(action: FileAction) FileOperation {
    return switch (action) {
        .open => .open,
        .reveal => .reveal,
        .copy_path => .copy_path,
        .check_current => .check_current,
        .save => .save,
        .check => .check,
    };
}

fn inputOperation(input: *const file_action.Input) FileOperation {
    return switch (input.subject) {
        .file => |value| actionOperation(value.action),
        .page => .show_page,
        .registration => .register,
    };
}

/// Whether the state a file action ends in is a failure the log keeps, and
/// how loud. The other states answer the request, and say how themselves:
/// the user cancelled, the file or the target changed, it is gone, too
/// large or of a kind nothing opens, the lane is full, or what the user may
/// see changed. A refusal by Product's own rule is an answer too; the
/// system's refusal is not.
fn fileActionFailureLevel(state: FileActionState, failure: ?file_action.Failure) ?product_log.Level {
    const err = if (failure) |value| value.err else null;
    return switch (state) {
        .ready, .revealed, .saved, .registered, .outputs_full, .opened, .path_copied => null,
        .cancelled, .target_changed, .busy, .stale_security, .changed, .missing, .too_large, .open_unsupported => null,
        .restricted => if (err != null and refusedBySystem(err.?)) .@"error" else null,
        // Shutting down ends whatever is still running.
        .failed => if (err != null and shuttingDown(err.?)) null else .@"error",
        // The file was saved or discarded; only its temporary copy remains.
        .cleanup_failed => .warn,
        .open_failed, .copy_failed, .save_failed, .timed_out, .unavailable => .@"error",
    };
}

/// Product's own rules refuse a file its Workspace no longer allows, links,
/// names it does not write, the source as its own target, and files that are
/// not regular. Any other refusal comes from the system: permissions, a
/// lock, the device.
fn refusedBySystem(err: anyerror) bool {
    return switch (err) {
        error.RestrictedFile,
        error.UnsupportedFile,
        error.InvalidOutputPath,
        error.InvalidWorkspaceRoot,
        error.InvalidOutputDestination,
        error.SameOutputDestination,
        error.NotRegularOutput,
        error.RestrictedOutput,
        error.SymLinkLoop,
        error.IsDir,
        => false,
        else => true,
    };
}

fn shuttingDown(err: anyerror) bool {
    return err == error.ShuttingDown or err == error.ExecutorShuttingDown;
}

/// Who acts on a failed file operation. Product's faults, and a platform
/// that never had the service, are internal; the platform declining an
/// effect, and the device, filesystem or permissions behind any stage, are
/// the user's environment.
fn fileFailureOrigin(err: ?anyerror, unbound: bool) product_log.Origin {
    const value = err orelse return if (unbound) .internal else .unknown;
    return switch (value) {
        error.OutOfMemory,
        error.MainThreadFileEffect,
        error.InvalidThread,
        error.WrongThread,
        error.RuntimeUnavailable,
        error.InvalidDialogResult,
        error.InvalidCompletion,
        => .internal,
        error.FileOpenFailed,
        error.ClipboardWriteFailed,
        error.UnsupportedService,
        error.DialogFailed,
        error.OutputCleanupFailed,
        error.NoCopyDirectory,
        => .environment,
        else => product_log.storageFailureOrigin(value),
    };
}

/// Traits of the Workspace-relative path, never its text.
fn workspacePathFeatures(location: file_target.Location) product_log.PathFeatures {
    return .init(location.relative, .workspace, location.root.len + 1 + location.relative.len >= std.Io.Dir.max_path_bytes);
}

/// The one record a failed file operation leaves. Callers decide the level
/// from the state the user is shown, and call this once per request.
fn recordFileFailure(self: *const Runtime, level: product_log.Level, operation: FileOperation, stage: anytype, state: anytype, err: ?anyerror, origin: product_log.Origin, ids: FileOperationIds, path: ?product_log.PathFeatures) void {
    const sink = self.log_sink orelse return;
    sink.record(level, .@"file.operation_failed", .{
        .operation = operation,
        .stage = stage,
        .state = state,
        .@"error" = err,
        .origin = origin,
        .completion_id = ids.completion_id,
        .task_id = ids.task_id,
        .run_id = ids.run_id,
        .workspace_id = ids.workspace_id,
        .path = path,
    });
}

fn recordFileActionFailure(self: *const Runtime, operation: FileOperation, state: FileActionState, failure: ?file_action.Failure, ids: FileOperationIds, location: ?file_target.Location) void {
    const level = fileActionFailureLevel(state, failure) orelse return;
    const err = if (failure) |value| value.err else null;
    recordFileFailure(self, level, operation, if (failure) |value| value.stage else null, state, err, fileFailureOrigin(err, state == .unavailable), ids, if (location) |value| workspacePathFeatures(value) else null);
}

/// Whether a read the user asked to see ends in a failure the log keeps.
/// The other states say why nothing is shown: the file is gone, busy, of a
/// kind or size not shown, changing, or no longer the user's to see. A read
/// that was cancelled or ran out of time reports no failure.
fn filePreviewFailureLevel(state: FilePreviewState, failure: ?file_preview.Failure) ?product_log.Level {
    const value = failure orelse return null;
    return switch (state) {
        .ready, .busy, .stale_security, .missing, .unsupported, .image_limit, .animated_image, .document_limit, .changing, .capacity => null,
        .restricted => if (refusedBySystem(value.err)) .@"error" else null,
        .failed => if (shuttingDown(value.err)) null else .@"error",
    };
}

fn previewOperation(mode: file_preview.Mode, subject: file_preview.Subject) FileOperation {
    if (mode == .describe) return .describe;
    if (mode == .thumbnail) return .thumbnail;
    return switch (subject) {
        .file => .preview,
        .directory => .list_directory,
        .draft_attachment, .task_attachment => .media_preview,
    };
}

fn recordFilePreviewFailure(self: *const Runtime, mode: file_preview.Mode, subject: file_preview.Subject, location: file_target.Location, completion_id: u64, state: FilePreviewState, failure: ?file_preview.Failure) void {
    const level = filePreviewFailureLevel(state, failure) orelse return;
    const value = failure.?;
    var ids: FileOperationIds = switch (subject) {
        .file => |target| targetIds(completion_id, target),
        .directory => |target| .{ .completion_id = completion_id, .task_id = target.task_id, .workspace_id = target.workspace_id },
        .draft_attachment => .{ .completion_id = completion_id },
        .task_attachment => |task_id| .{ .completion_id = completion_id, .task_id = task_id },
    };
    // An attachment original lives in Product's own store, under a name
    // Product chose: its path says nothing about the user's files.
    const path: ?product_log.PathFeatures = switch (subject) {
        .file, .directory => path: {
            ids.workspace_id = location.workspace_id;
            break :path workspacePathFeatures(location);
        },
        .draft_attachment, .task_attachment => null,
    };
    recordFileFailure(self, level, previewOperation(mode, subject), value.stage, state, value.err, fileFailureOrigin(value.err, false), ids, path);
}

/// A stored change that could not be read. A missing artifact is the
/// answer the view names; a cancelled read reports no error.
fn fileChangeFailureLevel(state: file_change_io.ReadState, err: ?anyerror) ?product_log.Level {
    return switch (state) {
        .ready, .missing => null,
        .corrupt => .@"error",
        .failed => if (err) |value| (if (shuttingDown(value)) null else .@"error") else null,
    };
}

fn recordFileChangeFailure(self: *const Runtime, read: file_change_io.ReadCompletion) void {
    const level = fileChangeFailureLevel(read.state, read.err) orelse return;
    recordFileFailure(self, level, .diff, file_preview.Stage.read, read.state, read.err, fileFailureOrigin(read.err, false), .{ .completion_id = read.completion_id, .task_id = read.identity.task_id }, null);
}

/// An action that ends at admission, with what stopped it.
fn refuseFileAction(self: *const Runtime, operation: FileOperation, ids: FileOperationIds, location: ?file_target.Location, state: FileActionState, failure: ?file_action.Failure) FileActionAdmission {
    recordFileActionFailure(self, operation, state, failure, ids, location);
    return .{ .immediate = state };
}

/// Main-loop admission only: no file I/O. The operation keeps an owned copy
/// of what the target resolved to, and nothing else.
pub fn beginFileAction(self: *Runtime, completion_id: u64, target: FileTarget, action: FileAction) FileActionAdmission {
    const operation = actionOperation(action);
    var ids = targetIds(completion_id, target);
    if (self.shutting_down or self.file_actions.stopping)
        return refuseFileAction(self, operation, ids, null, .failed, .{ .stage = .admission, .err = error.ShuttingDown });
    if (!action.accepts(target)) return refuseFileAction(self, operation, ids, null, .restricted, null);
    var scratch: [file_target.max_path_bytes]u8 = undefined;
    const location = resolveFileTarget(self, target, &scratch) catch |err|
        return refuseFileAction(self, operation, ids, null, fileActionAuthorityState(err), .{ .stage = .authority, .err = err });
    ids.workspace_id = location.workspace_id;
    if (action == .open) {
        const effects = self.file_effects orelse return refuseFileAction(self, operation, ids, location, .unavailable, .{ .stage = .admission });
        if (effects.open_kind_fn(effects.context, rootKind(self, location.workspace_id), location.relative) == null) return refuseFileAction(self, operation, ids, location, .open_unsupported, null);
    }
    var input = file_action.Input.init(self.allocator, .{ .file = .{ .target = target, .action = action } }, location, self.projection_security_epoch) catch |err|
        return refuseFileAction(self, operation, ids, location, .failed, .{ .stage = .admission, .err = err });
    var input_owned = true;
    defer if (input_owned) input.deinit();
    if (action == .save) {
        const save = self.file_save orelse return refuseFileAction(self, operation, ids, location, .unavailable, .{ .stage = .admission });
        save.validate_path_fn(location.relative) catch |err| return refuseFileAction(self, operation, ids, location, .restricted, .{ .stage = .admission, .err = err });
        var total: usize = 0;
        for (self.pending_file_saves) |pending| if (pending != null) {
            total += 1;
        };
        for (self.file_actions.jobs) |job| if (job != null) {
            total += 1;
        };
        if (total >= file_action.max_in_flight) return refuseFileAction(self, operation, ids, location, .busy, null);
        for (&self.pending_file_saves) |*slot| if (slot.* == null) {
            slot.* = .{ .id = completion_id, .input = input };
            input_owned = false;
            return .choosing;
        };
        return refuseFileAction(self, operation, ids, location, .busy, null);
    }
    const result = queueFileAction(self, completion_id, input);
    if (result == .queued) input_owned = false;
    return result;
}

/// Shows a Workspace file in a web page of the Task panel. The Renderer
/// names the file and the page, and learns no address: Application serves
/// the file and opens the page once this admits it, and again only if the
/// same target still resolves to the same place.
pub fn beginFilePage(self: *Runtime, completion_id: u64, target: FileTarget, page: control_ports.FilePage) FileActionAdmission {
    var ids = targetIds(completion_id, target);
    if (self.shutting_down or self.file_actions.stopping)
        return refuseFileAction(self, .show_page, ids, null, .failed, .{ .stage = .admission, .err = error.ShuttingDown });
    var scratch: [file_target.max_path_bytes]u8 = undefined;
    const location = resolveFileTarget(self, target, &scratch) catch |err|
        return refuseFileAction(self, .show_page, ids, null, fileActionAuthorityState(err), .{ .stage = .authority, .err = err });
    ids.workspace_id = location.workspace_id;
    var input = file_action.Input.init(self.allocator, .{ .page = .{ .target = target, .page = page } }, location, self.projection_security_epoch) catch |err|
        return refuseFileAction(self, .show_page, ids, location, .failed, .{ .stage = .admission, .err = err });
    const result = queueFileAction(self, completion_id, input);
    if (result != .queued) input.deinit();
    return result;
}

pub fn registrationLocation(self: *const Runtime, registration: file_action.Subject.Registration) file_target.Error!file_target.Location {
    try requireFileAuthority(self);
    const reference = self.task_runtime.outputRegistrationReference(registration.task_id, registration.run_id, registration.change_id) orelse return error.RestrictedFile;
    const preparation = self.file_delivery_preparation orelse return error.RestrictedFile;
    const validate_path = preparation.validate_path_fn orelse return error.RestrictedFile;
    validate_path(reference.locator) catch return error.RestrictedFile;
    const location: file_target.Location = .{
        .workspace_id = reference.workspace_id,
        .workspace_epoch = reference.workspace_epoch,
        .root = reference.workspace_root,
        .relative = reference.locator,
    };
    try requireFileLocation(self, location);
    return location;
}

pub fn beginOutputRegistration(self: *Runtime, completion_id: u64, task_id: u64, run_id: u64, change_id: []const u8) FileActionAdmission {
    var ids: FileOperationIds = .{ .completion_id = completion_id, .task_id = task_id, .run_id = run_id };
    // Behind a write under way it can wait, once the file is checked.
    if (self.history_writer.requiredTurn() == .unknown) return refuseFileAction(self, .register, ids, null, .busy, null);
    const registration: file_action.Subject.Registration = .{ .task_id = task_id, .run_id = run_id, .change_id = change_id };
    const location = registrationLocation(self, registration) catch |err|
        return refuseFileAction(self, .register, ids, null, fileActionAuthorityState(err), .{ .stage = .authority, .err = err });
    ids.workspace_id = location.workspace_id;
    var input = file_action.Input.init(self.allocator, .{ .registration = registration }, location, self.projection_security_epoch) catch |err|
        return refuseFileAction(self, .register, ids, location, .failed, .{ .stage = .admission, .err = err });
    const result = queueFileAction(self, completion_id, input);
    if (result != .queued) input.deinit();
    return result;
}

/// Runs again after the worker, before any result becomes usable: the same
/// subject must still resolve to exactly what was admitted. What the worker
/// proved about the file is a separate fact; neither authorizes alone.
pub fn revalidateFileAction(self: *const Runtime, input: *const file_action.Input) file_target.Error!void {
    if (input.security_epoch == 0 or input.security_epoch != self.projection_security_epoch)
        return error.StaleSecurityEpoch;
    try revalidateFileLocation(self, input);
}

/// The location half of that check, judged with today's authorization and
/// known credentials: the subject still resolves to exactly the location
/// it was admitted at.
pub fn revalidateFileLocation(self: *const Runtime, input: *const file_action.Input) file_target.Error!void {
    var scratch: [file_target.max_path_bytes]u8 = undefined;
    const current = switch (input.subject) {
        .file => |value| try resolveFileTarget(self, value.target, &scratch),
        .page => |value| try resolveFileTarget(self, value.target, &scratch),
        .registration => |value| try registrationLocation(self, value),
    };
    if (!current.eql(input.location)) return error.RestrictedFile;
}

pub fn queueFileAction(self: *Runtime, completion_id: u64, input: file_action.Input) FileActionAdmission {
    const effect: ?control_ports.FileEffect = switch (input.subject) {
        .registration => null,
        .page => |value| .{ .page = value.page },
        .file => |value| switch (value.action) {
            .check => null,
            .open => .open,
            .reveal => .reveal,
            .copy_path => .copy_path,
            .check_current => .locate,
            .save => unreachable,
        },
    };
    const operation = inputOperation(&input);
    const ids = actionIds(completion_id, &input);
    var work: file_action.Work = if (effect) |kind| prepared: {
        const effects = self.file_effects orelse return refuseFileAction(self, operation, ids, input.location, .unavailable, .{ .stage = .prepare });
        break :prepared .{ .effect = effects.prepare_fn(effects.context, input.location.root, rootKind(self, input.location.workspace_id), input.location.relative, kind) catch |err|
            return refuseFileAction(self, operation, ids, input.location, file_action.effectFailure(err), .{ .stage = .prepare, .err = err }) };
    } else prepared: {
        const preparation = self.file_delivery_preparation orelse return refuseFileAction(self, operation, ids, input.location, .unavailable, .{ .stage = .prepare });
        const workspace = self.workspace.recoveryBinding(input.location.workspace_id) orelse unreachable;
        break :prepared .{ .inspect = preparation.prepare(workspace) orelse return refuseFileAction(self, operation, ids, input.location, .unavailable, .{ .stage = .prepare }) };
    };
    var work_owned = true;
    defer if (work_owned) work.deinit();
    revalidateFileAction(self, &input) catch |err|
        return refuseFileAction(self, operation, ids, input.location, fileActionAuthorityState(err), .{ .stage = .authority, .err = err });
    self.file_actions.begin(self.io, self.allocator, .{
        .context = self.change_notifier.context,
        .wake_fn = self.change_notifier.wake,
    }, completion_id, input, work) catch |err|
        return refuseFileAction(self, operation, ids, input.location, if (err == error.Capacity) .busy else .failed, .{ .stage = .admission, .err = err });
    work_owned = false;
    return .queued;
}

/// Records an inspected file as one of the Run's outputs. A failure also
/// says where it stopped, for the caller's one record of the operation.
pub fn registerInspectedOutput(self: *Runtime, input: *const file_action.Input, inspected: file_action.Inspected, failure: *?file_action.Failure) FileActionState {
    if (self.history_writer.requiredBlocked()) return .busy;
    revalidateFileAction(self, input) catch |err| {
        failure.* = .{ .stage = .authority, .err = err };
        return fileActionAuthorityState(err);
    };
    const target = input.subject.registration;
    var id: [16]u8 = undefined;
    std.Io.randomSecure(self.io, &id) catch |err| {
        failure.* = .{ .stage = .register, .err = err };
        return .failed;
    };
    // A locator no receipt can hold is refused by rule, not by the system.
    const receipt = lifecycle.OutputReceipt.init(id, input.location.relative, .{
        .size_bytes = inspected.bytes.size_bytes,
        .sha256 = inspected.bytes.sha256,
        .kind = inspected.kind,
        .modified_ns = inspected.modified_ns,
    }) catch return .restricted;
    const added = self.task_runtime.addUserOutput(target.task_id, target.run_id, &receipt, self.taskEventEffects()) catch |err| {
        // A turn holding as many files as it may show takes no more.
        if (err == error.OutputCapacity) return .outputs_full;
        failure.* = .{ .stage = .register, .err = err };
        return if (err == error.ToolCapacity) .busy else .failed;
    };
    if (!added and self.history_writer.health == .ready) return .registered;
    self.history_writer.commitIfConfigured(.required) catch |err| {
        if (added and err != error.TaskPersistenceOutcomeUnknown) {
            self.task_runtime.discardUserOutput(target.task_id, target.run_id, id, self.taskEventEffects());
        }
        self.bumpRevision();
        _ = self.change_notifier.notify();
        failure.* = .{ .stage = .commit, .err = err };
        return if (err == error.TaskBusy) .busy else .failed;
    };
    if (added) {
        self.bumpRevision();
        _ = self.change_notifier.notify();
    }
    return .registered;
}

pub fn requestFileSave(self: *Runtime, id: u64, parent: u64, completion: *const FileSavePort.Completion) !u64 {
    const source = try borrowFileSaveSource(self, id);
    const port = self.file_save orelse return error.UnsupportedService;
    return port.begin_fn(port.context, id, parent, std.fs.path.basename(source.relative_path), completion);
}

pub fn cancelFileSaveDialog(self: *Runtime, handle: u64) void {
    if (self.file_save) |port| port.cancel_fn(port.context, handle);
}

pub fn borrowFileSaveSource(self: *Runtime, id: u64) file_target.Error!control_ports.FileSaveInput {
    for (&self.pending_file_saves) |*slot| if (slot.*) |*pending| {
        if (pending.id != id) continue;
        try revalidateFileAction(self, &pending.input);
        return .{ .io = self.io, .workspace_root = pending.input.location.root, .relative_path = pending.input.location.relative };
    };
    return error.UnknownFile;
}

pub fn completeFileSave(self: *Runtime, id: u64, result: FileSavePort.Result) FileActionAdmission {
    var effect_owned = result == .selected;
    defer if (effect_owned) {
        var effect = result.selected;
        effect.deinit();
    };
    for (&self.pending_file_saves) |*slot| if (slot.*) |pending| {
        if (pending.id != id) continue;
        var input = pending.input;
        slot.* = null;
        var input_owned = true;
        defer if (input_owned) input.deinit();
        const ids = actionIds(id, &input);
        switch (result) {
            .cancelled => return .{ .immediate = .cancelled },
            .failed => |err| return refuseFileAction(self, .save, ids, input.location, switch (err) {
                error.UnsupportedService, error.RuntimeUnavailable => .unavailable,
                error.UnknownFile, error.RestrictedFile, error.UnsupportedFile, error.StaleSecurityEpoch, error.ShuttingDown => |authority| fileActionAuthorityState(authority),
                else => .save_failed,
            }, .{ .stage = .dialog, .err = err }),
            .selected => {},
        }
        revalidateFileAction(self, &input) catch |err|
            return refuseFileAction(self, .save, ids, input.location, fileActionAuthorityState(err), .{ .stage = .authority, .err = err });
        self.file_actions.begin(self.io, self.allocator, .{ .context = self.change_notifier.context, .wake_fn = self.change_notifier.wake }, id, input, .{ .save = result.selected }) catch |err|
            return refuseFileAction(self, .save, ids, input.location, if (err == error.Capacity) .busy else .failed, .{ .stage = .admission, .err = err });
        input_owned = false;
        effect_owned = false;
        return .queued;
    };
    return .{ .immediate = .cancelled };
}

pub fn cancelFileAction(self: *Runtime, completion_id: u64) FileActionCancel {
    for (&self.pending_file_saves) |*slot| if (slot.*) |pending| {
        if (pending.id != completion_id) continue;
        var input = pending.input;
        slot.* = null;
        input.deinit();
        return .pending_cancelled;
    };
    if (self.file_actions.publicationCommitted(completion_id)) return .committed;
    return if (self.file_actions.cancel(completion_id)) .job_cancelling else .not_found;
}

pub fn hasFileActions(self: *const Runtime) bool {
    return self.file_actions.hasPending();
}

pub fn drainFileActions(self: *Runtime, sink: FileActionSink) void {
    const waited = self.file_actions.waitsForHistory();
    self.file_actions.resumeWaiting();
    self.file_actions.expire(self.io);
    while (self.file_actions.awaitingPublication()) |publication| {
        const state = if (!sink.request_active_fn(sink.context, publication.completion_id)) FileActionState.cancelled else if (revalidateFileAction(self, publication.input)) |_| FileActionState.ready else |err| fileActionAuthorityState(err);
        self.file_actions.decide(publication, state);
    }
    while (self.file_actions.take(self.io)) |taken| {
        var state = taken.state;
        var failure = taken.failure;
        if (!taken.committed and taken.state != .cleanup_failed) {
            if (!sink.request_active_fn(sink.context, taken.completion_id)) {
                state = .cancelled;
                failure = null;
            } else if (revalidateFileAction(self, taken.input)) |_| {} else |err| {
                state = fileActionAuthorityState(err);
                failure = .{ .stage = .authority, .err = err };
            }
        }
        if (state == .ready and taken.input.subject == .registration and self.history_writer.requiredTurn() == .after_write) {
            if (self.file_actions.waitForHistory(self.io, taken)) continue;
            state = .busy;
        }
        if (state == .ready) state = switch (taken.input.subject) {
            .registration => registerInspectedOutput(self, taken.input, taken.job.inspected.?, &failure),
            .file, .page => performed: {
                if (taken.job.work == .effect) {
                    const effect = taken.job.work.effect;
                    effect.perform_fn(effect.context) catch |err| {
                        failure = .{ .stage = .perform, .err = err };
                        break :performed file_action.effectFailure(err);
                    };
                }
                break :performed switch (inputOperation(taken.input)) {
                    .open, .show_page => .opened,
                    .reveal => .revealed,
                    .copy_path => .path_copied,
                    .check, .check_current => .ready,
                    else => unreachable,
                };
            },
        };
        const completion_id = taken.completion_id;
        recordFileActionFailure(self, inputOperation(taken.input), state, failure, actionIds(completion_id, taken.input), taken.input.location);
        self.file_actions.release(taken);
        sink.complete_fn(sink.context, .{ .completion_id = completion_id, .state = state, .committed = taken.committed });
    }
    // The writer left its own write until this was over.
    if (waited and !self.file_actions.waitsForHistory()) _ = self.change_notifier.notify();
}

pub fn fileSaveCommitted(self: *const Runtime, completion_id: u64) bool {
    return self.file_actions.publicationCommitted(completion_id);
}

pub fn setFileSave(self: *Runtime, save: control_ports.FileSave) void {
    self.file_save = save;
}

pub fn setFileEffects(self: *Runtime, effects: control_ports.FileEffects) void {
    self.file_effects = effects;
}

pub fn shutdownFileActions(self: *Runtime) void {
    for (&self.pending_file_saves) |*slot| if (slot.*) |pending| {
        var input = pending.input;
        slot.* = null;
        input.deinit();
    };
    self.file_actions.shutdown();
}

pub const FilePreviewAdmission = union(enum) {
    queued,
    immediate: FilePreviewState,
};

pub fn prepareAttachmentAdd(self: *Runtime) Error!u64 {
    if (self.shutting_down) return error.ExecutorShuttingDown;
    return self.attachment_lane.prepareAdd(&self.attachments);
}
pub fn cancelAttachmentPreparation(self: *Runtime, id: u64) bool {
    return self.attachments.cancelPreparing(id);
}
pub fn beginAttachmentStaging(self: *Runtime, completion_id: u64, path_count: usize, paths: []const u8) Error!void {
    const id = try prepareAttachmentAdd(self);
    return beginPreparedAttachmentStaging(self, completion_id, id, path_count, paths);
}
pub fn beginPreparedAttachmentStaging(self: *Runtime, completion_id: u64, id: u64, path_count: usize, paths: []const u8) Error!void {
    if (self.shutting_down) return error.ExecutorShuttingDown;
    return self.attachment_lane.beginPreparedPaths(&self.attachments, completion_id, id, path_count, paths);
}
/// Where a referenced draft's bytes come from, as Control judges it. The
/// draft owns it through Attachment's `DraftSource` from the reference's
/// start until the draft is gone; Control only says whether it still holds
/// (docs/product-architecture.md §2.6).
pub const ReferenceInput = struct {
    control: *const Runtime,
    /// The Task the reference was chosen in; the draft goes out only with
    /// a message to it.
    task_id: u64,
    /// The Workspace file's absolute path, in the Host's separator, which
    /// the Agent's file tools are pointed at.
    workspace_path: ?[]u8 = null,
    source: union(enum) {
        workspace: file_action.Input,
        message: struct { target: MessageAttachment, original: [32]u8 },
    },

    pub fn deinit(input: *ReferenceInput, allocator: std.mem.Allocator) void {
        if (input.workspace_path) |path| allocator.free(path);
        switch (input.source) {
            .workspace => |*file| file.deinit(),
            .message => |m| if (m.target.message == .submission) allocator.free(m.target.message.submission),
        }
    }

    pub fn draftSource(input: *ReferenceInput) product_attachment.DraftSource {
        return .{ .context = input, .workspace_path = input.workspace_path, .holds_fn = holdsFn, .deinit_fn = deinitFn };
    }

    fn holdsFn(context: *anyopaque, use: product_attachment.DraftSource.Use) bool {
        const input: *const ReferenceInput = @ptrCast(@alignCast(context));
        return switch (use) {
            .kept => input.current(),
            // Presence is checked by the turn-start reader after acceptance;
            // this callback stays on the owner thread and only checks the
            // current authority and reference identity.
            .sent => |task_id| input.task_id == task_id and input.current() and switch (input.source) {
                .workspace => true,
                .message => true,
            },
        };
    }

    fn deinitFn(context: *anyopaque) void {
        const input: *ReferenceInput = @ptrCast(@alignCast(context));
        const allocator = input.control.allocator;
        input.deinit(allocator);
        allocator.destroy(input);
    }

    /// Judged under the current security epoch, not the one the file was
    /// chosen under. The staged bytes are the draft's own, as an upload's
    /// are, so a new epoch reads the reference again rather than losing
    /// it; only a source that no longer resolves, or now shows a known
    /// credential, refuses.
    pub fn current(input: *const ReferenceInput) bool {
        const control = input.control;
        if (control.projection_security_epoch == 0) return false;
        switch (input.source) {
            .workspace => |*file| revalidateFileLocation(control, file) catch return false,
            .message => |m| {
                const record = control.task_runtime.messageFile(m.target.task_id, m.target.message, m.target.index) orelse return false;
                const name = record.retainedOriginal() orelse return false;
                if (control.containsKnownCredential(record.display_name) or !std.mem.eql(u8, &name, &m.original)) return false;
            },
        }
        return true;
    }
};

pub const ReferenceTarget = union(enum) { file: FileTarget, message: MessageAttachment };

pub fn beginAttachmentReference(self: *Runtime, completion: u64, id: u64, target: ReferenceTarget) !void {
    try requireFileAuthority(self);
    var scratch: [file_target.max_path_bytes]u8 = undefined;
    var source: attachment_staging.ReferenceSource = undefined;
    const input = try self.allocator.create(ReferenceInput);
    var owned = true;
    errdefer if (owned) self.allocator.destroy(input);
    input.* = .{ .control = self, .task_id = undefined, .source = undefined };
    switch (target) {
        .file => |file| {
            const location = try resolveFileTarget(self, file, &scratch);
            input.task_id = switch (file) {
                inline else => |v| v.task_id,
            };
            input.workspace_path = try referencedWorkspacePath(self.allocator, location);
            errdefer self.allocator.free(input.workspace_path.?);
            input.source = .{ .workspace = try file_action.Input.init(self.allocator, .{ .file = .{ .target = file, .action = .check_current } }, location, self.projection_security_epoch) };
            source = .{ .root = location.root, .relative = location.relative, .display_name = std.fs.path.basename(location.relative), .in_place = true, .open_fn = openReferenceSource };
        },
        .message => |msg| {
            const record = self.task_runtime.messageFile(msg.task_id, msg.message, msg.index) orelse return error.UnknownAttachment;
            if (self.containsKnownCredential(record.display_name)) return error.RestrictedFile;
            const original = record.retainedOriginal() orelse return error.UnknownAttachment;
            const format: ?product_attachment.Format = if (record.format) |fmt| switch (fmt) {
                .png => .png,
                .jpeg => .jpeg,
                .webp => .webp,
            } else null;
            const kept = self.attachments.retainedOriginal(original, msg.task_id, format, record.display_name, record.size_bytes, &scratch) orelse return error.UnknownAttachment;
            input.task_id = msg.task_id;
            input.source = .{ .message = .{ .target = msg, .original = original } };
            if (msg.message == .submission) input.source.message.target.message = .{ .submission = try self.allocator.dupe(u8, msg.message.submission) };
            source = .{ .root = kept.directory, .relative = kept.relative, .display_name = record.display_name, .expected_size = record.size_bytes, .open_fn = openReferenceSource };
        },
    }
    {
        errdefer input.deinit(self.allocator);
        try self.attachments.referenceFrom(id, input.draftSource());
    }
    // The draft owns the source from here: the lane cancels a reference
    // that does not begin, and the source goes with its preparation.
    owned = false;
    try self.attachment_lane.beginReference(&self.attachments, completion, id, source);
}

/// Whether the Workspace file a reference names is still there as a
/// regular file. Sending decides it, not the Renderer's check before the
/// send: a resend never runs that check, and the model is pointed at
/// this very file. A link or a directory in its place is not the file.
pub const ReferenceCheck = enum { present, missing, unresolved };

pub const WorkspaceReference = union(enum) { message_attachment, missing, workspace: file_target.Location };

/// Borrows the current file location without touching disk. Only the turn
/// reader may subsequently check its presence; a message attachment has no
/// Workspace path to check.
pub fn workspaceReference(self: *const Runtime, id: u64, task_id: u64) WorkspaceReference {
    const source = self.attachments.draftSource(id) orelse return .missing;
    if (source.workspace_path == null) return .message_attachment;
    const input: *const ReferenceInput = @ptrCast(@alignCast(source.context));
    if (input.task_id != task_id or !input.current()) return .missing;
    return switch (input.source) {
        .workspace => |file| .{ .workspace = file.location },
        .message => .message_attachment,
    };
}

/// A detached turn reader calls this with copied location bytes. Failure to
/// open the Workspace root is unresolved: a mount can be absent for now.
pub fn checkReferencedFile(io: std.Io, location: file_target.Location) ReferenceCheck {
    if (!file_preview.validWorkspacePath(location.relative, false)) return .missing;
    const root = std.Io.Dir.openDirAbsolute(io, location.root, .{ .follow_symlinks = false }) catch return .unresolved;
    defer root.close(io);
    const separator = std.mem.lastIndexOfScalar(u8, location.relative, '/');
    const parent = file_preview.openWorkspaceDirectory(io, root, if (separator) |pos| location.relative[0..pos] else "") catch |err| return switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => missingIfRootReadable(io, root, location.root),
        else => .unresolved,
    };
    defer parent.close(io);
    const stat = parent.statFile(io, std.fs.path.basename(location.relative), .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => missingIfRootReadable(io, root, location.root),
        else => .unresolved,
    };
    if (!sameWorkspaceRoot(io, root, location.root)) return .unresolved;
    return if (stat.kind == .file) .present else .missing;
}

fn missingIfRootReadable(io: std.Io, root: std.Io.Dir, path: []const u8) ReferenceCheck {
    return if (sameWorkspaceRoot(io, root, path)) .missing else .unresolved;
}

/// An open directory handle remains valid on macOS after the path is moved.
/// Reopen its original path and compare identities before reporting a fact
/// about the current Workspace rather than the displaced directory.
fn sameWorkspaceRoot(io: std.Io, original: std.Io.Dir, path: []const u8) bool {
    const before = original.stat(io) catch return false;
    if (before.kind != .directory) return false;
    const current = std.Io.Dir.openDirAbsolute(io, path, .{ .follow_symlinks = false }) catch return false;
    defer current.close(io);
    const after = current.stat(io) catch return false;
    return after.kind == .directory and after.inode == before.inode;
}

test "a turn checks workspace references with a typed result" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const location: file_target.Location = .{ .workspace_id = 1, .workspace_epoch = 1, .root = root, .relative = "note.txt" };
    try std.testing.expectEqual(ReferenceCheck.missing, checkReferencedFile(std.testing.io, location));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note.txt", .data = "hello" });
    try std.testing.expectEqual(ReferenceCheck.present, checkReferencedFile(std.testing.io, location));
    const disconnected: file_target.Location = .{ .workspace_id = 1, .workspace_epoch = 1, .root = "/a-workspace-root-that-is-not-open", .relative = "note.txt" };
    try std.testing.expectEqual(ReferenceCheck.unresolved, checkReferencedFile(std.testing.io, disconnected));
}

test "a moved Workspace handle cannot prove a reference missing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "workspace", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const held = try std.Io.Dir.openDirAbsolute(std.testing.io, path, .{ .follow_symlinks = false });
    defer held.close(std.testing.io);
    tmp.dir.rename("workspace", tmp.dir, "elsewhere", std.testing.io) catch |err| {
        if (builtin.os.tag == .windows and (err == error.AccessDenied or err == error.PermissionDenied or err == error.InUse)) return error.SkipZigTest;
        return err;
    };
    try std.testing.expectEqual(ReferenceCheck.unresolved, missingIfRootReadable(std.testing.io, held, path));
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    try std.testing.expectEqual(ReferenceCheck.unresolved, missingIfRootReadable(std.testing.io, held, path));
}

/// The Agent's file tools take absolute paths, so a referenced Workspace
/// file is named by its root and relative path joined in the Host's own
/// separator.
pub fn referencedWorkspacePath(allocator: std.mem.Allocator, location: file_target.Location) ![]u8 {
    const absolute = try std.fs.path.join(allocator, &.{ location.root, location.relative });
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, absolute, '/', '\\');
    return absolute;
}

pub fn openReferenceSource(io: std.Io, root_path: []const u8, relative: []const u8) !product_attachment.store.Source {
    if (!file_preview.validWorkspacePath(relative, false)) return error.RestrictedFile;
    var root = try std.Io.Dir.openDirAbsolute(io, root_path, .{ .follow_symlinks = false });
    defer root.close(io);
    const separator = std.mem.lastIndexOfScalar(u8, relative, '/');
    var parent = try file_preview.openWorkspaceDirectory(io, root, if (separator) |pos| relative[0..pos] else "");
    defer parent.close(io);
    const name = std.fs.path.basename(relative);
    if ((try parent.statFile(io, name, .{ .follow_symlinks = false })).kind != .file) return error.UnsupportedType;
    const file = try no_follow_file.open(parent, io, name, .{ .follow_symlinks = false, .resolve_beneath = true });
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size == 0) return error.UnsupportedType;
    return .{ .handle = file, .before = stat };
}

pub fn beginPreparedAttachmentBytes(self: *Runtime, completion_id: u64, id: u64, files: []const product_attachment.ReceiveFile) Error!void {
    if (self.shutting_down) return error.ExecutorShuttingDown;
    defer self.pruneInputRetries();
    return self.attachment_lane.beginPreparedBytes(&self.attachments, completion_id, id, files);
}
pub fn appendAttachmentBytes(self: *Runtime, completion_id: u64, id: u64, index: usize, offset: usize, bytes: []const u8) Error!void {
    if (self.shutting_down) return error.ExecutorShuttingDown;
    return self.attachment_lane.appendBytes(&self.attachments, completion_id, id, index, offset, bytes);
}
pub fn finishAttachmentBytes(self: *Runtime, completion_id: u64, id: u64) Error!void {
    if (self.shutting_down) return error.ExecutorShuttingDown;
    return self.attachment_lane.finishBytes(&self.attachments, completion_id, id);
}
pub fn cancelAttachmentStaging(self: *Runtime, completion_id: u64) bool {
    return self.attachment_lane.cancelStaging(completion_id);
}
/// The answer to an attachment add that ended before or instead of its
/// worker: what `err` from `stage` means to the user, recorded once when it
/// is a failure. Product's one table of these reasons is the staging lane's.
pub fn refuseAttachmentAdd(self: *const Runtime, completion_id: ?u64, stage: attachment_staging.Stage, err: anyerror) attachment_staging.Rejection {
    const rejection = attachment_staging.reject(err);
    attachment_staging.recordRejection(&self.attachments, completion_id, null, rejection, .{ .stage = stage, .err = err });
    return rejection;
}

pub fn drainAttachmentStagingCompletions(self: *Runtime, sink: AttachmentStagingSink) void {
    defer self.pruneInputRetries();
    self.attachment_lane.drainCompletions(&self.attachments, sink);
}

/// Performs only bounded identity/authority work on the main thread and
/// submits immutable Host-only input to the preview lane. File I/O never
/// occurs in this call.
pub fn beginFilePreview(self: *Runtime, completion_id: u64, target: FileTarget) FilePreviewAdmission {
    var scratch: [file_target.max_path_bytes]u8 = undefined;
    const location = resolveFileTarget(self, target, &scratch) catch |err|
        return .{ .immediate = filePreviewAuthorityState(err) };
    return queueFilePreview(self, completion_id, .deliver, .{ .file = target }, location);
}

/// What a file is right now, from the same read and the same judgement a
/// preview of it makes, and nothing of its content.
pub fn beginFileDescription(self: *Runtime, completion_id: u64, target: FileTarget) FilePreviewAdmission {
    var scratch: [file_target.max_path_bytes]u8 = undefined;
    const location = resolveFileTarget(self, target, &scratch) catch |err|
        return .{ .immediate = filePreviewAuthorityState(err) };
    return queueFilePreview(self, completion_id, .describe, .{ .file = target }, location);
}

/// The reduced image a reply, a list row or a viewer's strip shows of an
/// image file: derived from the file's current content on the same lane,
/// never written down, and answered whole.
pub fn beginFileThumbnail(self: *Runtime, completion_id: u64, target: FileTarget) FilePreviewAdmission {
    var scratch: [file_target.max_path_bytes]u8 = undefined;
    const location = resolveFileTarget(self, target, &scratch) catch |err|
        return .{ .immediate = filePreviewAuthorityState(err) };
    return queueFilePreview(self, completion_id, .thumbnail, .{ .file = target }, location);
}

pub fn beginDirectory(self: *Runtime, completion_id: u64, target: FileTarget.Workspace) FilePreviewAdmission {
    const location = resolveDirectory(self, target) catch |err|
        return .{ .immediate = filePreviewAuthorityState(err) };
    return queueFilePreview(self, completion_id, .deliver, .{ .directory = target }, location);
}

pub fn queueFilePreview(self: *Runtime, completion_id: u64, mode: file_preview.Mode, subject: file_preview.Subject, location: file_target.Location) FilePreviewAdmission {
    if (self.preview_executor_shutdown) return .{ .immediate = .failed };
    self.preview_lane.begin(.{
        .mode = mode,
        .subject = subject,
        .location = location,
        .completion_id = completion_id,
        .max_bytes = self.limits.max_file_preview_bytes,
        .max_lines = self.limits.max_file_preview_lines,
        .max_line_bytes = self.limits.max_file_preview_line_bytes,
    }) catch |err| {
        const state: FilePreviewState = if (err == error.Capacity) .busy else .failed;
        recordFilePreviewFailure(self, mode, subject, location, completion_id, state, .{ .stage = .allocate, .err = err });
        return .{ .immediate = state };
    };
    return .queued;
}

/// A draft that came from a conversation file reference still counts only
/// while its source does; any other draft is not asked.
pub fn attachmentReferenceCurrent(self: *const Runtime, attachment_id: u64) bool {
    return self.attachments.sourceHolds(attachment_id);
}

/// The draft still has to own this exact staged original, at delivery and
/// again at every load. A batch that was borrowed for a Task in the
/// meantime stops resolving, so the copy is released instead of showing a
/// file that now belongs to Task ownership.
pub fn attachmentOriginalAuthority(self: *Runtime, attachment_id: u64, location: file_target.Location) FilePreviewState {
    if (!attachmentReferenceCurrent(self, attachment_id)) return .restricted;
    var relative: [product_attachment.max_original_relative_bytes]u8 = undefined;
    const resolution = media_source.resolve(
        .{ .draft_attachment = attachment_id },
        .viewer,
        .{ .staging = &self.attachments },
        &relative,
    );
    const stored = switch (resolution) {
        .stored => |value| value,
        .derived => unreachable,
        .unavailable => |availability| return mediaUnavailableState(availability),
    };
    if (!std.mem.eql(u8, stored.directory, location.root) or
        !std.mem.eql(u8, stored.relative, location.relative)) return .missing;
    return .ready;
}

/// An accepted original does not change hands again: it stays under its
/// Task until the Task is deleted, so the re-check is that the Task is
/// still readable. The record that names it is immutable history. A scrub
/// that rewrites what is shown, or an unknown credential learned since,
/// advances the projection security epoch, which the existing delivery and
/// load checks already refuse on. A file that is gone fails the read as
/// `missing` without this having to predict it.
pub fn taskAttachmentOriginalAuthority(self: *Runtime, task_id: u64) FilePreviewState {
    return if (self.task_runtime.mediaReadable(task_id)) .ready else .missing;
}

/// Derived pixels for one attachment chip, answered on the main thread: no
/// decode, no original-image slot, and the bytes leave inside a single
/// response. A draft chip is served from memory; a Task-owned chip is one
/// bounded read of the small derivative staging already encoded for it,
/// which is why the caller lends the buffer that read lands in -- the result
/// borrows it for exactly as long as it borrows a draft's own bytes. A
/// Workspace file's thumbnail is derived on the lane instead
/// (`beginFileThumbnail`).
pub fn mediaThumbnail(self: *Runtime, target: MediaTarget, scratch: []u8) MediaThumbnailResult {
    std.debug.assert(scratch.len >= max_attachment_thumbnail_bytes);
    if (target == .draft_attachment and !attachmentReferenceCurrent(self, target.draft_attachment)) return .{ .unavailable = .restricted };
    if (self.shutting_down or self.projection_security_epoch == 0) return .{ .unavailable = .failed };
    var relative: [product_attachment.max_original_relative_bytes]u8 = undefined;
    const resolution = media_source.resolve(
        target,
        .thumbnail,
        .{
            .staging = &self.attachments,
            .accepted = acceptedAttachmentMedia(self, target),
            .thumbnail_buffer = scratch,
            .account_avatar = accountAvatar(self, target),
        },
        &relative,
    );
    const derived = switch (resolution) {
        .derived => |value| value,
        .stored => unreachable,
        .unavailable => |availability| return .{ .unavailable = mediaUnavailableState(availability) },
    };
    const limit = media_source.policy(.thumbnail).max_delivered_bytes.?;
    if (derived.bytes.len == 0 or derived.bytes.len > limit) return .{ .unavailable = .unsupported };
    // Re-encoded pixels carry no container metadata out of the original, so
    // the bytes being delivered are the only ones a scan can protect. One
    // pass covers the whole item, which leaves no chunk boundary to cross.
    if (self.containsKnownCredential(derived.bytes)) return .{ .unavailable = .restricted };
    return .{ .ready = .{
        .bytes = derived.bytes,
        .width = derived.width,
        .height = derived.height,
        .media_type = derived.media_type,
        .security_epoch = self.projection_security_epoch,
    } };
}

/// The viewer tier for a registered image: the original, read inside the
/// existing bounded lane and charged to the existing original-image budget.
pub fn beginMediaPreview(self: *Runtime, completion_id: u64, target: MediaTarget) FilePreviewAdmission {
    if (target == .draft_attachment and !attachmentReferenceCurrent(self, target.draft_attachment)) return .{ .immediate = .restricted };
    if (self.shutting_down) return .{ .immediate = .failed };
    var relative: [product_attachment.max_original_relative_bytes]u8 = undefined;
    const resolution = media_source.resolve(
        target,
        .viewer,
        .{ .staging = &self.attachments, .accepted = acceptedAttachmentMedia(self, target) },
        &relative,
    );
    const stored = switch (resolution) {
        .stored => |value| value,
        .derived => unreachable,
        .unavailable => |availability| return .{ .immediate = mediaUnavailableState(availability) },
    };
    return queueFilePreview(self, completion_id, .deliver, switch (target) {
        .draft_attachment => |attachment_id| .{ .draft_attachment = attachment_id },
        .message_attachment => |value| .{ .task_attachment = value.task_id },
        // Resolved above as having no viewer.
        .account_avatar => unreachable,
    }, .{ .workspace_id = 0, .workspace_epoch = 0, .root = stored.directory, .relative = stored.relative });
}

/// The picture Account lends for the revision an avatar target named: only
/// the one the Account projection shows now.
fn accountAvatar(self: *Runtime, target: MediaTarget) ?media_source.Derived {
    const revision = switch (target) {
        .account_avatar => |value| value,
        .draft_attachment, .message_attachment => return null,
    };
    const source = self.account_avatar orelse return null;
    const avatar = source.lend(revision) orelse return null;
    return .{ .bytes = avatar.bytes, .width = avatar.width, .height = avatar.height, .media_type = account_contract.Avatar.media_type };
}

/// The record a Task-owned target names, asked of the Task that owns it.
/// A draft target has no Task record by construction.
pub fn acceptedAttachmentMedia(self: *const Runtime, target: MediaTarget) ?media_source.Accepted {
    const sent = switch (target) {
        .draft_attachment, .account_avatar => return null,
        .message_attachment => |value| value,
    };
    if (sent.index > media_source.max_index) return null;
    const accepted = self.task_runtime.acceptedAttachment(sent.task_id, sent.message, sent.index) orelse return null;
    return .{
        .task_id = sent.task_id,
        .media = .{
            .original_name = accepted.media.original_name,
            .thumbnail_name = accepted.media.thumbnail_name,
            .thumbnail_size_bytes = accepted.media.thumbnail_size_bytes,
            .thumbnail_width = accepted.media.thumbnail_width,
            .thumbnail_height = accepted.media.thumbnail_height,
        },
        .format = switch (accepted.format) {
            .png => .png,
            .jpeg => .jpeg,
            .webp => .webp,
        },
        .size_bytes = accepted.size_bytes,
    };
}

pub fn mediaUnavailableState(availability: media_source.Availability) FilePreviewState {
    return switch (availability) {
        .missing => .missing,
        .restricted => .restricted,
        .unsupported => .unsupported,
    };
}

pub fn workspacePathHasCredential(self: *const Runtime, path: []const u8) bool {
    var index: usize = 0;
    while (index < path.len) : (index += credential_match.codepointLen(path, index)) {
        if (self.knownCredentialEndAtCodepoint(path, index) != null) return true;
    }
    return false;
}

pub fn filePreviewAuthority(self: *Runtime, raw: file_preview.Completion) FilePreviewState {
    var scratch: [file_target.max_path_bytes]u8 = undefined;
    const location = switch (raw.subject) {
        .draft_attachment => |attachment_id| return attachmentOriginalAuthority(self, attachment_id, raw.location),
        .task_attachment => |task_id| return taskAttachmentOriginalAuthority(self, task_id),
        .file => |target| resolveFileTarget(self, target, &scratch),
        .directory => |target| resolveDirectory(self, target),
    } catch |err| return filePreviewAuthorityState(err);
    return if (location.eql(raw.location)) .ready else .restricted;
}

/// Complete raw reads on the main loop; image buffers stay in their Product
/// lane until scanning/transfer finishes. Bridge only sees sanitized data.
pub fn drainFilePreviewCompletions(self: *Runtime, sink: FilePreviewSink) void {
    self.preview_lane.expireRequests();
    while (self.preview_lane.take()) |taken| {
        const raw = taken.completion;
        if (raw.copied) {
            // What was checked is written, or could not be: its slot goes on.
            for (&self.preview_media) |*slot| if (slot.*) |*image| {
                if (image.taken.job != taken.job) continue;
                image.taken = taken;
                image.copying = false;
                break;
            };
            continue;
        }
        var state = filePreviewAuthority(self, raw);
        // The worker's failure is the answer only while the file still
        // resolves as it did and the request still stands.
        var failure: ?file_preview.Failure = null;
        if (state == .ready) {
            state = raw.state;
            failure = raw.failure;
        }
        if (self.shutting_down or self.preview_executor_shutdown or self.preview_lane.wasCancelled(taken)) {
            state = .failed;
            failure = null;
        }
        recordFilePreviewFailure(self, raw.mode, raw.subject, raw.location, raw.completion_id, state, failure);
        if (raw.mode == .describe) {
            // Nothing the file holds leaves the lane, so there is nothing
            // to scan: a preview of it still makes its own checks.
            sink.complete_fn(sink.context, .{ .completion_id = raw.completion_id, .state = state, .content = "", .description = if (state == .ready) raw.description else null, .truncated = false, .redacted = false });
            self.preview_lane.release(taken);
            continue;
        }
        if (raw.mode == .thumbnail) {
            // The bytes are derived pixels, re-encoded: no container metadata
            // of the original comes with them, so the delivered bytes are what
            // the scan protects, in one pass.
            var thumbnail: ?runtime_module.MediaThumbnail = null;
            if (state == .ready) {
                const derived = raw.derived.?;
                if (self.projection_security_epoch == 0) state = .failed else if (self.containsKnownCredential(raw.content)) state = .restricted else thumbnail = .{
                    .bytes = raw.content,
                    .width = derived.size.width,
                    .height = derived.size.height,
                    .media_type = derived.format.mediaType(),
                    .security_epoch = self.projection_security_epoch,
                    .source = derived.source,
                };
            }
            sink.complete_fn(sink.context, .{ .completion_id = raw.completion_id, .state = state, .content = "", .thumbnail = thumbnail, .truncated = false, .redacted = false });
            self.preview_lane.release(taken);
            continue;
        }
        if (raw.subject == .directory) {
            var safe_entries: [file_preview.max_directory_entries]DirectoryEntry = undefined;
            var count: usize = 0;
            var redacted = false;
            if (state == .ready) for (raw.entries) |entry| {
                var path_buffer: [4096]u8 = undefined;
                const path = std.fmt.bufPrint(&path_buffer, "{s}{s}{s}", .{ raw.location.relative, if (raw.location.relative.len == 0) @as([]const u8, "") else "/", entry.name }) catch {
                    redacted = true;
                    continue;
                };
                if (workspacePathHasCredential(self, path)) {
                    redacted = true;
                    continue;
                }
                safe_entries[count] = entry;
                count += 1;
            };
            sink.complete_fn(sink.context, .{ .completion_id = raw.completion_id, .state = state, .content = "", .entries = safe_entries[0..count], .truncated = state == .ready and raw.truncated, .redacted = state == .ready and redacted });
            self.preview_lane.release(taken);
            continue;
        }
        if (state == .ready and (raw.image_info != null or raw.video or raw.audio != null or raw.document != null)) {
            if (self.projection_security_epoch == 0) state = .failed else {
                const overlap = filePreviewCredentialOverlap(self) catch |err| {
                    recordFilePreviewFailure(self, raw.mode, raw.subject, raw.location, raw.completion_id, .failed, .{ .stage = .allocate, .err = err });
                    self.preview_lane.release(taken);
                    sink.complete_fn(sink.context, .{ .completion_id = raw.completion_id, .state = .failed, .content = "", .truncated = false, .redacted = false });
                    continue;
                };
                const vacant = for (&self.preview_media) |*slot| {
                    if (slot.* == null) break slot;
                } else unreachable;
                const timestamp: std.Io.Timestamp = .now(self.io, .awake);
                vacant.* = .{ .taken = taken, .security_epoch = self.projection_security_epoch, .overlap = overlap, .created_at = timestamp };
                continue;
            }
        }
        var truncated = false;
        var redacted = false;
        var safe_buffer: []u8 = &.{};
        var safe_content: []const u8 = &.{};
        defer if (safe_buffer.len != 0) {
            std.crypto.secureZero(u8, safe_buffer);
            self.allocator.free(safe_buffer);
        };
        if (state == .ready) {
            const cutoff = filePreviewCredentialSafeCutoff(
                self,
                raw.content,
                raw.truncated,
            );
            truncated = raw.truncated or cutoff < raw.content.len;
            redacted = cutoff < raw.content.len;
            if (cutoff != 0) {
                safe_buffer = self.allocator.alloc(u8, cutoff) catch |err| {
                    state = .failed;
                    recordFilePreviewFailure(self, raw.mode, raw.subject, raw.location, raw.completion_id, state, .{ .stage = .allocate, .err = err });
                    self.preview_lane.release(taken);
                    sink.complete_fn(sink.context, .{
                        .completion_id = raw.completion_id,
                        .state = state,
                        .content = "",
                        .truncated = false,
                        .redacted = false,
                    });
                    continue;
                };
                const projected = sanitizeFilePreviewInto(
                    self,
                    safe_buffer,
                    raw.content[0..cutoff],
                );
                safe_content = safe_buffer[0..projected.len];
                redacted = projected.redacted or redacted;
            }
        }
        if (state != .ready) {
            safe_content = &.{};
            truncated = false;
            redacted = false;
        }
        self.preview_lane.release(taken);
        sink.complete_fn(sink.context, .{ .completion_id = raw.completion_id, .state = state, .content = safe_content, .truncated = truncated, .redacted = redacted });
    }
    for (&self.preview_media) |*slot| {
        const image = if (slot.*) |*value| value else continue;
        // Until its copy is written the job is a worker's.
        if (image.copying) continue;
        const raw = image.taken.completion;
        var failure = filePreviewAuthority(self, raw);
        if (image.security_epoch != self.projection_security_epoch) failure = .stale_security;
        if (image.cancelled or self.shutting_down or self.preview_executor_shutdown or self.preview_lane.wasCancelled(image.taken)) failure = .failed;
        const timestamp: std.Io.Timestamp = .now(self.io, .awake);
        // A file handed over to be played has no deadline: it may be paused.
        if (!image.settled and image.created_at.durationTo(timestamp).nanoseconds >= 30 * std.time.ns_per_s) failure = .failed;
        if (failure == .ready and raw.state != .ready) {
            failure = raw.state;
            recordFilePreviewFailure(self, raw.mode, raw.subject, raw.location, raw.completion_id, raw.state, raw.failure);
        }
        if (failure != .ready) {
            const announced = image.announced;
            self.preview_lane.release(image.taken);
            slot.* = null;
            if (!announced) sink.complete_fn(sink.context, .{ .completion_id = raw.completion_id, .state = failure, .content = "", .truncated = false, .redacted = false });
            continue;
        }
        if (image.announced) continue;
        if (raw.copied) {
            announcePreviewMedia(self, sink, image);
            continue;
        }
        // An Office document is the user's own file shown on their own screen,
        // and compressed besides: its bytes would tell nothing of its text.
        if (raw.document == null) {
            // Bound each drain without paying one event-loop wake per 32 KiB.
            const end = @min(raw.content.len, image.scanned + file_preview_scan_bytes);
            const scan_end = end + @min(image.overlap, raw.content.len - end);
            if (self.containsKnownCredential(raw.content[image.scanned..scan_end])) {
                self.preview_lane.release(image.taken);
                slot.* = null;
                sink.complete_fn(sink.context, .{ .completion_id = raw.completion_id, .state = .restricted, .content = "", .truncated = false, .redacted = false });
                continue;
            }
            image.scanned = end;
            if (end != raw.content.len) {
                _ = self.change_notifier.notify();
                continue;
            }
        }
        // Any other file reaches the disk only once it passed the check.
        if (self.preview_lane.copy(image.taken)) |_| {
            image.copying = true;
        } else |err| {
            const id = raw.completion_id;
            const refusal: FilePreviewState = if (err == error.Capacity) .capacity else .failed;
            recordFilePreviewFailure(self, raw.mode, raw.subject, raw.location, id, refusal, .{ .stage = .copy, .err = err });
            self.preview_lane.release(image.taken);
            slot.* = null;
            sink.complete_fn(sink.context, .{ .completion_id = id, .state = refusal, .content = "", .truncated = false, .redacted = false });
        }
    }
}

/// Hands the copy of an image, video, audio file or document over.
fn announcePreviewMedia(self: *Runtime, sink: FilePreviewSink, image: *runtime_module.PreviewMediaSlot) void {
    const raw = image.taken.completion;
    const copy = raw.copy.?;
    var media: FilePreviewMedia = .{
        .id = raw.completion_id,
        .size_bytes = copy.size_bytes,
        .media_type = if (raw.document) |document| document.mediaType() else if (raw.audio) |format| format.mediaType() else "video/mp4",
        .security_epoch = image.security_epoch,
        .version = copy.version,
    };
    if (raw.derived) |derived| {
        media.media_type = derived.format.mediaType();
        media.width = derived.size.width;
        media.height = derived.size.height;
        media.original = derived.source;
    } else if (raw.image_info) |info| {
        media.media_type = info.format.mediaType();
        media.width = info.size.width;
        media.height = info.size.height;
    }
    image.announced = true;
    image.media_type = media.media_type;
    if (raw.video or raw.audio != null) {
        image.settled = true;
        self.preview_lane.settle(image.taken);
    }
    sink.complete_fn(sink.context, .{ .completion_id = raw.completion_id, .state = .ready, .content = "", .truncated = false, .redacted = false, .media = media });
}

pub fn filePreviewCredentialOverlap(self: *Runtime) !usize {
    const Max = struct {
        length: usize = 0,
        fn visit(context: *anyopaque, secret: []const u8) std.mem.Allocator.Error!void {
            const value: *@This() = @ptrCast(@alignCast(context));
            value.length = @max(value.length, secret.len);
        }
    };
    var value: Max = .{};
    try self.visitOwnerCredentials(&value, Max.visit);
    try self.task_runtime.visitExecutionCredentials(&value, Max.visit);
    if (value.length > projection_step_bytes) return error.CredentialCapacity;
    return value.length -| 1;
}

/// true means no read/scan still owns bytes; false waits for its completion.
pub fn releaseFilePreview(self: *Runtime, id: u64) bool {
    for (&self.preview_media) |*slot| if (slot.*) |*image| {
        if (image.taken.completion.completion_id != id) continue;
        if (image.announced) {
            self.preview_lane.release(image.taken);
            slot.* = null;
            return true;
        }
        image.cancelled = true;
        if (image.copying) _ = self.preview_lane.cancelRequest(id);
        _ = self.change_notifier.notify();
        return false;
    };
    const pending = self.preview_lane.cancelRequest(id);
    if (pending) _ = self.change_notifier.notify();
    return !pending;
}

/// The copy a preview handed over, for one load of it. Everything that let the
/// preview happen is judged again for each: the copy is ended where it no
/// longer holds.
pub fn filePreviewCopy(self: *Runtime, id: u64, path_buffer: []u8) error{ MissingPreview, StaleSecurityEpoch, RestrictedPreview }!runtime_module.FilePreviewCopy {
    const copies = self.preview_lane.copies orelse return error.MissingPreview;
    for (&self.preview_media) |*slot| if (slot.*) |*image| {
        const raw = image.taken.completion;
        if (raw.completion_id != id) continue;
        if (!image.announced or image.cancelled) return error.MissingPreview;
        const copy = raw.copy orelse return error.MissingPreview;
        if (image.security_epoch != self.projection_security_epoch) {
            _ = releaseFilePreview(self, id);
            return error.StaleSecurityEpoch;
        }
        if (self.shutting_down or filePreviewAuthority(self, raw) != .ready) {
            _ = releaseFilePreview(self, id);
            return error.RestrictedPreview;
        }
        const path = std.fmt.bufPrint(path_buffer, "{s}" ++ std.fs.path.sep_str ++ "{s}", .{ copies.path, copy.name.slice() }) catch return error.MissingPreview;
        return .{ .path = path, .media_type = image.media_type };
    };
    return error.MissingPreview;
}

pub fn hasFilePreviews(self: *Runtime) bool {
    return self.preview_lane.hasActive();
}

pub fn hasFilePreviewMedia(self: *const Runtime, id: u64) bool {
    for (self.preview_media) |entry| if (entry) |image| {
        if (image.announced and image.taken.completion.completion_id == id) return true;
    };
    return false;
}

pub fn enqueueFileChangeDiff(
    raw_context: *anyopaque,
    task_id: u64,
    run_generation: u64,
    change_order: u64,
    content: []const u8,
) task_runtime.FileChangeDiffAdmission {
    const self: *Runtime = @ptrCast(@alignCast(raw_context));
    const lane = self.file_change_lane orelse return .unavailable;
    if (self.shutting_down or self.file_change_executor_shutdown or
        content.len == 0 or content.len > self.limits.max_file_change_diff_bytes or
        !std.unicode.utf8ValidateSlice(content))
        return .unavailable;
    var safe = self.allocator.alloc(u8, content.len) catch return .unavailable;
    const projected = sanitizeFilePreviewInto(self, safe, content);
    if (projected.len != safe.len) {
        safe = self.allocator.realloc(safe, projected.len) catch {
            std.crypto.secureZero(u8, safe);
            self.allocator.free(safe);
            return .unavailable;
        };
    }
    lane.beginWrite(.{
        .task_id = task_id,
        .run_generation = run_generation,
        .change_order = change_order,
        .content = safe,
        .redacted = projected.redacted,
        .max_bytes = self.limits.max_file_change_diff_bytes,
    }) catch {
        std.crypto.secureZero(u8, safe);
        self.allocator.free(safe);
        return .unavailable;
    };
    return .{ .queued = .{ .redacted = projected.redacted } };
}

pub fn beginFileChangeDiff(
    self: *Runtime,
    completion_id: u64,
    task_id: u64,
    run_id: u64,
    file_change_id: []const u8,
) FileChangeDiffAdmission {
    if (self.shutting_down or self.file_change_executor_shutdown)
        return .{ .immediate = .capacity };
    const lane = self.file_change_lane orelse
        return .{ .immediate = .not_recorded };
    const reference = self.task_runtime.fileChangeArtifact(
        task_id,
        run_id,
        file_change_id,
    ) orelse return .{ .immediate = .not_recorded };
    lane.beginRead(.{
        .completion_id = completion_id,
        .identity = .{
            .task_id = task_id,
            .run_generation = reference.artifact.run_generation,
            .change_order = reference.artifact.change_order,
            .digest = reference.artifact.digest,
            .byte_size = reference.artifact.byte_size,
        },
        .max_bytes = self.limits.max_file_change_diff_bytes,
        .complete = reference.diff_complete,
        .redacted = reference.redacted,
    }) catch return .{ .immediate = .capacity };
    return .queued;
}

pub fn drainFileChangeCompletions(
    self: *Runtime,
    sink: FileChangeDiffSink,
) void {
    const lane = self.file_change_lane orelse return;
    while (lane.take()) |taken| {
        defer lane.release(taken);
        switch (taken.completion) {
            .write => |write| {
                const retained = self.task_runtime.completeFileChangeArtifact(
                    write.task_id,
                    write.run_generation,
                    write.change_order,
                    if (write.identity) |identity| .{
                        .run_generation = identity.run_generation,
                        .change_order = identity.change_order,
                        .digest = identity.digest,
                        .byte_size = identity.byte_size,
                    } else null,
                    write.redacted,
                );
                if (retained) {
                    self.history_writer.commitProjection();
                    self.bumpRevision();
                } else if (write.identity) |identity| {
                    if (self.file_change_store) |store| store.delete(
                        identity,
                        self.limits.max_file_change_diff_bytes,
                    );
                }
            },
            .read => |read| {
                if (!self.task_runtime.ownsFileChangeArtifact(.{
                    .run_generation = read.identity.run_generation,
                    .change_order = read.identity.change_order,
                    .digest = read.identity.digest,
                    .byte_size = read.identity.byte_size,
                }, read.identity.task_id)) {
                    sink.complete_fn(sink.context, .{ .unavailable = .{
                        .completion_id = read.completion_id,
                        .reason = .not_recorded,
                    } });
                    continue;
                }
                recordFileChangeFailure(self, read);
                switch (read.state) {
                    .ready => {
                        // Artifacts are sanitized when written, but a
                        // credential can become known after that durable
                        // boundary. The lane owns this mutable buffer
                        // through the synchronous sink call and securely
                        // zeros it on release, so scrub the temporary copy
                        // again against every credential that is live now.
                        const content = read.content;
                        const read_redacted = self.redactWithKnownCredentialsNoFail(
                            content,
                        );
                        sink.complete_fn(sink.context, .{ .ready = .{
                            .completion_id = read.completion_id,
                            .content = content,
                            .complete = read.complete,
                            .redacted = read.redacted or read_redacted,
                        } });
                    },
                    .missing => sink.complete_fn(sink.context, .{ .unavailable = .{
                        .completion_id = read.completion_id,
                        .reason = .missing,
                    } }),
                    .corrupt => sink.complete_fn(sink.context, .{ .unavailable = .{
                        .completion_id = read.completion_id,
                        .reason = .corrupt,
                    } }),
                    .failed => sink.complete_fn(sink.context, .{ .unavailable = .{
                        .completion_id = read.completion_id,
                        .reason = .capacity,
                    } }),
                }
            },
        }
    }
}

pub const PreviewProjection = struct {
    len: usize,
    redacted: bool,
};

pub fn sanitizeFilePreviewInto(
    self: *const Runtime,
    output: []u8,
    value: []const u8,
) PreviewProjection {
    var read: usize = 0;
    var write: usize = 0;
    var redacted = false;
    while (read < value.len) {
        if (self.knownCredentialEndAtCodepoint(value, read)) |redaction_end| {
            const marker_len = @min(redaction_end - read, 3);
            @memset(output[write..][0..marker_len], '*');
            write += marker_len;
            read = redaction_end;
            redacted = true;
            continue;
        }
        const codepoint_len = credential_match.codepointLen(value, read);
        @memcpy(output[write..][0..codepoint_len], value[read..][0..codepoint_len]);
        write += codepoint_len;
        read += codepoint_len;
    }
    return .{ .len = write, .redacted = redacted };
}

pub fn filePreviewCredentialSafeCutoff(
    self: *const Runtime,
    value: []const u8,
    truncated: bool,
) usize {
    if (!truncated or value.len == 0) return value.len;
    var index = value.len - @min(
        value.len,
        models_contract.Limits.credential_bytes - 1,
    );
    while (index < value.len and value[index] & 0xc0 == 0x80) index += 1;
    while (index < value.len) {
        if (knownCredentialMayContinueAtCodepoint(self, value, index))
            return index;
        index += credential_match.codepointLen(value, index);
    }
    return value.len;
}

pub fn knownCredentialMayContinueAtCodepoint(
    self: *const Runtime,
    value: []const u8,
    codepoint_start: usize,
) bool {
    const codepoint_len = credential_match.codepointLen(value, codepoint_start);
    for (0..codepoint_len) |offset| {
        if (self.ownerCredentialQuery(.{ .value = value[codepoint_start + offset ..], .kind = .continuation }).matched != 0) return true;
        if (self.task_runtime.executionCredentialMayContinue(
            value[codepoint_start + offset ..],
        )) return true;
    }
    return false;
}
