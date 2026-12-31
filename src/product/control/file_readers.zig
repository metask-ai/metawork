//! The files a Run's ViewImage, ReadOffice and GenerateImage may open:
//! originals of the attachments this Task registered, and files below its
//! Workspace root, opened without following links. GenerateImage sends what
//! it opens to an image model and asks nobody, so it refuses a Workspace file
//! in a sensitive place or in the shared sessions directory, in every approval
//! mode.
//!
//! Long-term compatibility rule T5, registered as 读取工具认旧路径 in
//! docs/transition-compatibility.md. When the data root moved as a whole,
//! history moved the paths it keeps, but the conversation and AgentCore's
//! checkpoints keep the old ones, and a model reads them back from there. A
//! path at or below a recorded old root is read as the same path below the
//! new root. Bounds:
//!
//! - Old roots come only from the moves history recorded
//!   (`data_root_relocations`, which Product Control writes in the commit
//!   that moves history's own paths), never from code: this rule knows no
//!   identity and no layout.
//! - A path moves only when it is an old root itself or lies below it,
//!   compared the way every root here is compared; a path that merely shares
//!   a prefix, or that already lies below that move's new root, does not.
//!   Moves apply oldest first, so a later move carries an earlier one's
//!   paths on.
//! - The moved path then meets the same checks as any other: an attachment
//!   only when it is an original this Task registered, a Workspace file only
//!   below this Task's own Workspace root, which history moved with the data
//!   root, so an old automatic Workspace path reaches only its own Task.
//! - The old location is never opened, so nothing becomes readable that is
//!   not readable at the new one.
//!
//! No removal condition: the old paths stay in a Task's conversation for as
//! long as the Task does.
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("metawork_agent_contract");
const task = @import("metawork_product_task");
const attachment = @import("metawork_product_attachment");
const models = @import("metawork_product_models");
const Preparation = task.FileReaderPreparation;
const Vision = agent.view_image;
const Allocator = std.mem.Allocator;

const Office = agent.read_office;
const PythonRuntime = agent.load_python_runtime;
const office_component = @import("metawork_product_office_component");
const office_handoff = @import("office_handoff.zig");
const OfficeReader = *const fn (std.Io, Allocator, std.Io.File, Office.Arguments, [32]u8, *const std.atomic.Value(bool)) Office.Outcome;
const Open = *const fn (std.Io, []const u8, []const u8) anyerror!std.Io.File;
/// Wakes the composition when a Run asked for LoadPythonRuntime.
pub const Notifier = struct {
    context: ?*anyopaque = null,
    wake: *const fn (?*anyopaque) bool,

    pub fn notify(self: Notifier) bool {
        return self.wake(self.context);
    }
};

/// Asks Application for the shared sessions directory, on any thread.
pub const SharedDirectorySource = struct {
    context: *anyopaque,
    ask_fn: *const fn (*anyopaque) task.SharedDirectory,
};

/// What a Run's file readers are prepared from, gathered by Product Control
/// for the call (docs/product-architecture.md §2.6): the
/// owners' answers and the handles the readers keep. No reader reaches
/// Control or another owner's state.
pub const Sources = struct {
    allocator: Allocator,
    io: std.Io,
    effects: Effects,
    /// The vision model Models routes this Run's model to, if any.
    vision: ?models.Runtime.VisionTarget,
    attachments: *attachment.Runtime,
    cursor_secret: *const [32]u8,
    relocations: []const Relocation,
    office_python: *const office_component.Runtime,
    office_jobs: ?office_component.Jobs,
    office_handoff: *office_handoff.Mailbox,
    /// Null when nothing is shared in this run of the application.
    shared_directory: ?SharedDirectorySource,
    notifier: Notifier,
};

pub const Effects = struct {
    transport: agent.CompletionTransport,
    decoder: attachment.ImagePreparation,
    office_reader: OfficeReader,
    open_file: Open,
};

/// A move of the whole data root, as history recorded it (T5).
pub const Relocation = struct {
    old_root: []const u8,
    new_root: []const u8,
};

/// The moves history recorded, oldest first, owned by Control.
pub const Relocations = struct {
    items: []const Relocation = &.{},

    /// Replaces the moves with copies of `recorded`, whose items have the
    /// fields of `Relocation`.
    pub fn adopt(self: *Relocations, allocator: Allocator, recorded: anytype) Allocator.Error!void {
        const items = try allocator.alloc(Relocation, recorded.len);
        var filled: usize = 0;
        errdefer {
            for (items[0..filled]) |item| free(allocator, item);
            allocator.free(items);
        }
        for (recorded) |move| {
            const old_root = try allocator.dupe(u8, move.old_root);
            errdefer allocator.free(old_root);
            items[filled] = .{ .old_root = old_root, .new_root = try allocator.dupe(u8, move.new_root) };
            filled += 1;
        }
        self.deinit(allocator);
        self.items = items;
    }

    pub fn deinit(self: *Relocations, allocator: Allocator) void {
        for (self.items) |item| free(allocator, item);
        allocator.free(self.items);
        self.* = .{};
    }

    fn free(allocator: Allocator, item: Relocation) void {
        allocator.free(item.old_root);
        allocator.free(item.new_root);
    }
};

const Files = struct {
    office_reader: OfficeReader,
    open_file: Open,
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    workspace: []const u8,
    store: ?[]const u8,
    originals: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The data root's recorded moves, in the readers' separators.
    relocations: []const Relocation = &.{},
    /// How much longer a path can grow through `relocations`.
    relocation_growth: usize = 0,
    limit: usize,
    decoder: attachment.ImagePreparation,
    /// Task's, which outlive the Run.
    sensitive_places: []const task.sensitive_places.Root = &.{},
    /// Asked anew for each picture: it may be found out while the Run goes on.
    shared_directory: ?SharedDirectorySource = null,
    credential: ?*Preparation.Credential,
    cursor_key: [32]u8,
    /// LoadPythonRuntime' answer, frozen when the Run started.
    python_runtime: ?Frozen = null,

    const Frozen = struct {
        outcome: PythonRuntime.Outcome,
        /// Set when the answer asks the user: the request goes here.
        handoff: ?Handoff = null,
    };
    const Handoff = struct {
        mailbox: *office_handoff.Mailbox,
        notifier: Notifier,
        task_id: u64,
    };

    fn destroy(ctx: *anyopaque) void {
        const self: *Files = @ptrCast(@alignCast(ctx));
        const allocator = self.arena.child_allocator;
        if (self.credential) |credential| credential.release();
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn add(self: *Files, owner: *attachment.Runtime, id: u64, name: ?[attachment.store.name_text_bytes]u8, format: anytype, display: []const u8, size: u64) !void {
        var scratch: [attachment.store.max_relative_bytes]u8 = undefined;
        const kept = owner.retainedOriginal(name orelse return, id, if (format) |f| @enumFromInt(@intFromEnum(f)) else null, display, size, &scratch) orelse return;
        if (!self.originals.contains(kept.relative)) {
            const a = self.arena.allocator();
            try self.originals.put(a, try a.dupe(u8, kept.relative), try a.dupe(u8, display));
        }
    }

    /// Copies the recorded moves, in the separators paths have here.
    fn adoptRelocations(self: *Files, recorded: []const Relocation) Allocator.Error!void {
        const a = self.arena.allocator();
        const items = try a.alloc(Relocation, recorded.len);
        for (items, recorded) |*item, move| {
            item.* = .{ .old_root = try separated(a, move.old_root), .new_root = try separated(a, move.new_root) };
            self.relocation_growth += item.new_root.len;
        }
        self.relocations = items;
    }

    fn separated(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
        const copy = try a.dupe(u8, path);
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, copy, '\\', '/');
        return copy;
    }

    fn originalName(ctx: *anyopaque, path: []const u8) ?[]const u8 {
        const self: *Files = @ptrCast(@alignCast(ctx));
        const store = self.store orelse return null;
        var normalized: [4096]u8 = undefined;
        if (path.len > normalized.len) return null;
        @memcpy(normalized[0..path.len], path);
        const absolute = normalizeAbsolute(normalized[0..path.len]) orelse return null;
        const located = self.current(absolute, &normalized) orelse return null;
        return self.originals.get(under(store, located) orelse return null);
    }

    fn readCredential(ctx: *anyopaque, buffer: []u8) ?usize {
        const self: *Files = @ptrCast(@alignCast(ctx));
        return (self.credential.?.copyInto(buffer) catch return null).len;
    }

    fn under(root: []const u8, absolute: []const u8) ?[]const u8 {
        const rest = atOrUnder(root, absolute) orelse return null;
        return if (rest.len == 0) null else rest[1..];
    }

    /// What follows `root` in `absolute`: empty when it is the root itself,
    /// otherwise from the separator after the root on. Null when `absolute`
    /// is neither.
    fn atOrUnder(root: []const u8, absolute: []const u8) ?[]const u8 {
        const prefix = std.mem.trimEnd(u8, root, "/");
        if (absolute.len < prefix.len) return null;
        if (absolute.len > prefix.len and absolute[prefix.len] != '/') return null;
        const matches = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(prefix, absolute[0..prefix.len]) else std.mem.eql(u8, prefix, absolute[0..prefix.len]);
        return if (matches) absolute[prefix.len..] else null;
    }

    /// Where a normalized absolute path is now: moved below the new root of
    /// each recorded move whose old root it is at or below (T5). The result
    /// is `absolute` itself or lies in `buffer`, which `absolute` may share.
    /// Null when the moved path does not fit `buffer`.
    fn current(self: *const Files, absolute: []const u8, buffer: []u8) ?[]const u8 {
        var path = absolute;
        for (self.relocations) |move| {
            if (atOrUnder(move.new_root, path) != null) continue;
            const rest = atOrUnder(move.old_root, path) orelse continue;
            const new_root = std.mem.trimEnd(u8, move.new_root, "/");
            if (new_root.len + rest.len > buffer.len) return null;
            @memmove(buffer[new_root.len..][0..rest.len], rest);
            @memcpy(buffer[0..new_root.len], new_root);
            path = buffer[0 .. new_root.len + rest.len];
        }
        return path;
    }

    /// Keep the native volume root, and reject parent traversal before matching either authority.
    fn normalizeAbsolute(path: []u8) ?[]const u8 {
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
        var parts = std.fs.path.componentIterator(path);
        const volume = parts.root() orelse return null;
        var end = volume.len;
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part.name, "..")) return null;
            if (std.mem.eql(u8, part.name, ".")) continue;
            if (end > 0 and path[end - 1] != '/') {
                path[end] = '/';
                end += 1;
            }
            @memmove(path[end..][0..part.name.len], part.name);
            end += part.name.len;
        }
        return path[0..end];
    }

    fn readOffice(ctx: *anyopaque, allocator: Allocator, args: Office.Arguments, cancel: *const std.atomic.Value(bool)) Office.Outcome {
        const self: *Files = @ptrCast(@alignCast(ctx));
        if (cancel.load(.acquire)) return .{ .failed = .cancelled };
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const opened = self.open(scratch.allocator(), args.path) catch |err| return .{
            .failed = switch (err) {
                error.OutOfMemory => .out_of_memory,
                // Only a path the Run may read gets this far: nothing is there.
                error.FileNotFound, error.NotDir => .missing,
                else => .path_denied,
            },
        };
        defer opened.file.close(self.io);
        return self.office_reader(self.io, allocator, opened.file, args, self.cursor_key, cancel);
    }

    /// The frozen answer, copied out. A Run that has the user to ask also
    /// raises its Office request, without waiting for the main thread's
    /// work; once the user declined it, the Run is told so instead.
    fn loadPythonRuntime(ctx: *anyopaque, allocator: Allocator, run_id: u64) ?PythonRuntime.Outcome {
        const self: *Files = @ptrCast(@alignCast(ctx));
        const frozen = self.python_runtime orelse return null;
        if (frozen.handoff) |handoff| switch (handoff.mailbox.ask(self.io, .{ .task_id = handoff.task_id, .run_id = run_id })) {
            .declined => return .{ .status = .declined },
            .kept => _ = handoff.notifier.notify(),
            .dropped => {},
        };
        var outcome = frozen.outcome;
        if (outcome.python) |path| outcome.python = allocator.dupe(u8, path) catch return null;
        if (outcome.version) |version| outcome.version = allocator.dupe(u8, version) catch return null;
        return outcome;
    }

    /// An open file, and whether it is an attachment's original.
    const Opened = struct { file: std.Io.File, original: bool };

    fn open(self: *Files, a: Allocator, path: []const u8) !Opened {
        const absolute = if (std.fs.path.isAbsolute(path)) a.dupe(u8, path) else std.fs.path.join(a, &.{ self.workspace, path });
        const given = normalizeAbsolute(try absolute) orelse return error.PathDenied;
        const normalized = self.current(given, try a.alloc(u8, given.len + self.relocation_growth)) orelse return error.PathDenied;
        if (self.store) |store| if (under(store, normalized)) |relative| {
            if (!self.originals.contains(relative)) return error.PathDenied;
            return .{ .file = try self.open_file(self.io, store, relative), .original = true };
        };
        const relative = under(self.workspace, normalized) orelse return error.PathDenied;
        return .{ .file = try self.open_file(self.io, self.workspace, relative), .original = false };
    }

    /// The whole of an open file of at most `limit` bytes, in `allocator`.
    fn load(self: *Files, allocator: Allocator, file: std.Io.File, limit: usize, cancel: *const agent.CompletionCancellation) union(enum) { bytes: []u8, failed: Vision.Failure } {
        const stat = file.stat(self.io) catch return .{ .failed = .path_denied };
        if (stat.kind != .file) return .{ .failed = .path_denied };
        if (stat.size > limit) return .{ .failed = .{ .size_limit = .input } };
        const bytes = allocator.alloc(u8, @intCast(stat.size)) catch return .{ .failed = .{ .size_limit = .resource } };
        const failure: Vision.Failure = failed: {
            var offset: usize = 0;
            while (offset < bytes.len) {
                if (cancel.isRequested()) break :failed .cancelled;
                const chunk = bytes[offset..][0..@min(64 * 1024, bytes.len - offset)];
                if ((file.readPositionalAll(self.io, chunk, offset) catch 0) != chunk.len) break :failed .path_denied;
                offset += chunk.len;
            }
            const after = file.stat(self.io) catch break :failed .path_denied;
            if (after.size != stat.size or after.mtime.nanoseconds != stat.mtime.nanoseconds) break :failed .path_denied;
            return .{ .bytes = bytes };
        };
        attachment.image.wipe(allocator, bytes);
        return .{ .failed = failure };
    }

    fn read(ctx: *anyopaque, allocator: Allocator, path: []const u8, cancel: *const agent.CompletionCancellation) Vision.Read {
        const self: *Files = @ptrCast(@alignCast(ctx));
        if (cancel.isRequested()) return .{ .failed = .cancelled };
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const opened = self.open(a, path) catch |err| return .{ .failed = if (err == error.OutOfMemory) .{ .size_limit = .resource } else .path_denied };
        defer opened.file.close(self.io);
        const bytes = switch (self.load(a, opened.file, self.limit, cancel)) {
            .bytes => |bytes| bytes,
            .failed => |failure| return .{ .failed = failure },
        };
        const format = attachment.image.visionFormat(bytes) catch return .{ .failed = .unsupported_format };
        var work = attachment.image.Work.fromOriginal(a, bytes, format) catch return .{ .failed = .{ .size_limit = .resource } };
        defer work.deinit(a);
        // The platform decoder runs on this worker; one decode is bounded
        // by the model's pixel budget, so a stop waits for it to return.
        work.decode(a, self.decoder) catch return .{ .failed = if (cancel.isRequested()) .cancelled else .unsupported_format };
        if (cancel.isRequested()) return .{ .failed = .cancelled };
        work.renderModel(a) catch |err| return .{ .failed = .{ .size_limit = if (err == error.OutOfMemory) .resource else .input } };
        return .{ .image = .{
            .format = switch (work.model_format) {
                .png => .png,
                .jpeg => .jpeg,
                .webp => .webp,
            },
            .bytes = allocator.dupe(u8, work.model) catch return .{ .failed = .{ .size_limit = .resource } },
        } };
    }

    /// Why no picture is taken from the file the OS names `name`, if so. The
    /// shared sessions directory counts by the names Application has for it:
    /// its disk may not answer, and nothing here would end that wait. While
    /// nobody could say where it is, a Workspace that may hold it gives none, nor
    /// one on a share while it may be on that.
    fn withheld(self: *const Files, name: []const u8) ?Vision.Failure {
        if (task.sensitive_places.holds(self.sensitive_places, name)) return .path_denied;
        const source = self.shared_directory orelse return null;
        const shared = source.ask_fn(source.context);
        var storage: [2][]const u8 = undefined;
        for (shared.names(&storage)) |directory| if (task.sensitive_places.holdsIn(directory, name)) return .path_denied;
        if (shared.maybe_share and std.mem.startsWith(u8, name, "//")) return .shared_sessions_unlocated;
        const expected = shared.expected orelse return null;
        const may_hold = task.sensitive_places.holdsIn(self.workspace, expected) or task.sensitive_places.holdsIn(expected, self.workspace);
        return if (may_hold) .shared_sessions_unlocated else null;
    }

    /// A picture for GenerateImage. Its large buffers come from `allocator`
    /// one by one, so the file is given back before the picture is encoded.
    fn readForGeneration(ctx: *anyopaque, allocator: Allocator, path: []const u8, cancel: *const agent.CompletionCancellation) Vision.Read {
        const self: *Files = @ptrCast(@alignCast(ctx));
        if (cancel.isRequested()) return .{ .failed = .cancelled };
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const opened = self.open(a, path) catch |err| return .{ .failed = if (err == error.OutOfMemory) .{ .size_limit = .resource } else .path_denied };
        defer opened.file.close(self.io);
        // By where the open file is, whatever its path said. One the OS will
        // not name is refused.
        if (!opened.original) {
            const name = agent.permission_facts.openedName(a, self.io, opened.file) catch return .{ .failed = .{ .size_limit = .resource } };
            if (self.withheld(name orelse return .{ .failed = .path_denied })) |failure| return .{ .failed = failure };
        }
        const bytes = switch (self.load(allocator, opened.file, @min(self.limit, attachment.max_generation_file_bytes), cancel)) {
            .bytes => |bytes| bytes,
            .failed => |failure| return .{ .failed = failure },
        };
        _ = attachment.image.visionFormat(bytes) catch {
            attachment.image.wipe(allocator, bytes);
            return .{ .failed = .unsupported_format };
        };
        const encoded = attachment.image.encodeForGeneration(allocator, bytes, self.decoder) catch |err| return .{
            .failed = switch (err) {
                error.UnsupportedType => .unsupported_format,
                // It always fits the bytes in some size, so memory ran out.
                else => .{ .size_limit = .resource },
            },
        };
        return .{ .image = .{ .format = if (encoded.format == .png) .png else .jpeg, .bytes = encoded.bytes } };
    }
};

/// What LoadPythonRuntime answers for a Run that starts now: the ready
/// component's interpreter, or its state. Only a Run someone can answer
/// raises a request; the others learn that no one is there. Null when the
/// ready generation has no interpreter to name.
fn freezePythonRuntime(sources: Sources, a: Allocator, task_id: u64, interaction: task.PermissionInteraction) Allocator.Error!?Files.Frozen {
    const view = sources.office_python.snapshot();
    if (view.phase == .ready) {
        const generation = sources.office_python.ready() orelse return null;
        const jobs = sources.office_jobs orelse return null;
        var buffer: [4096]u8 = undefined;
        const path = jobs.interpreter_fn(jobs.context, generation, &buffer) orelse return null;
        return .{ .outcome = .{ .status = .ready, .python = try a.dupe(u8, path), .version = try a.dupe(u8, view.version) } };
    }
    if (interaction != .interactive) return .{ .outcome = .{ .status = .unattended } };
    const status: PythonRuntime.Status = switch (view.phase) {
        .ready => unreachable,
        .not_installed => .awaiting_confirmation,
        .downloading => .downloading,
        .verifying => .verifying,
        .installing => .installing,
        .failed => .failed,
        .repair_required => .repair_required,
        .cancelled => .cancelled,
    };
    return .{
        .outcome = .{ .status = status, .reason = if (view.reason) |why| reasonOf(why) else null },
        .handoff = .{ .mailbox = sources.office_handoff, .notifier = sources.notifier, .task_id = task_id },
    };
}

fn reasonOf(failure: office_component.Failure) PythonRuntime.Reason {
    return switch (failure) {
        inline else => |tag| @field(PythonRuntime.Reason, @tagName(tag)),
    };
}

pub fn prepare(sources: Sources, root: []const u8, record: *const Preparation.Task, execution: *Preparation.Execution, input: task.RunInput, interaction: task.PermissionInteraction, sensitive: []const task.sensitive_places.Root) Allocator.Error!?task.OwnedFileReaders {
    const route = sources.vision;
    const effects = sources.effects;
    const self = try sources.allocator.create(Files);
    errdefer sources.allocator.destroy(self);
    self.* = .{ .arena = .init(sources.allocator), .io = sources.io, .workspace = undefined, .store = null, .limit = sources.attachments.maxFileBytes(), .decoder = effects.decoder, .open_file = effects.open_file, .credential = if (route != null) try execution.reader(sources.io) else null, .office_reader = effects.office_reader, .cursor_key = undefined, .sensitive_places = sensitive, .shared_directory = sources.shared_directory };
    errdefer if (self.credential) |credential| credential.release();
    errdefer self.arena.deinit();
    const a = self.arena.allocator();
    std.crypto.auth.hmac.sha2.HmacSha256.create(&self.cursor_key, std.mem.asBytes(&record.durable.id), sources.cursor_secret);
    const workspace = try a.dupe(u8, root);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, workspace, '\\', '/');
    self.workspace = workspace;
    if (sources.attachments.storeDirectory()) |directory| {
        const dir = try a.dupe(u8, directory);
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, dir, '\\', '/');
        self.store = dir;
    }
    try self.adoptRelocations(sources.relocations);
    self.python_runtime = try freezePythonRuntime(sources, a, record.durable.id, interaction);
    for (record.durable.runs) |*slot| if (slot.*) |*run| {
        if (run.input != .multimodal) continue;
        for (run.input.multimodal.attachments) |item| {
            if (!item.redacted) try self.add(sources.attachments, record.durable.id, item.retainedOriginal(), item.format, item.display_name, item.size_bytes);
        }
    };
    if (input == .multimodal) for (input.multimodal.attachments) |item| {
        try self.add(sources.attachments, record.durable.id, item.original_name orelse if (item.media) |m| m.original_name else null, item.source_format orelse item.format, item.display_name, item.size_bytes orelse item.bytes.len);
    };
    return .{
        .office = .{ .context = self, .read_fn = Files.readOffice, .python_runtime_fn = Files.loadPythonRuntime },
        .release_fn = Files.destroy,
        .original_name_fn = Files.originalName,
        .images = .{ .context = self, .read_fn = Files.readForGeneration },
        .vision = if (route) |selected| .{
            .context = self,
            .read_fn = Files.read,
            .credential = .{ .context = self, .read_fn = Files.readCredential },
            .transport = effects.transport,
            .can_disable_reasoning = selected.can_disable_reasoning,
            .target = .{
                .provider_id = try a.dupe(u8, selected.target.provider_id),
                .base_url = try a.dupe(u8, selected.target.base_url),
                .model = try a.dupe(u8, selected.target.model),
                .protocol = @import("product_agent_protocol_adapter").toAgent(selected.target.protocol),
            },
        } else null,
    };
}

/// A test's answer to where the shared sessions are: `context` holds it.
fn askKnown(context: *anyopaque) task.SharedDirectory {
    return @as(*const task.SharedDirectory, @ptrCast(@alignCast(context))).*;
}

/// What a picture is answered with while `directory` is what is known of the
/// shared sessions; null when it is read.
fn expectWithheld(files: *Files, directory: task.SharedDirectory, path: []const u8, withheld: ?Vision.Failure) !void {
    errdefer std.debug.print("{s}, named {s}, expected {s}\n", .{ path, directory.named orelse "nothing", directory.expected orelse "nowhere" });
    var known = directory;
    files.shared_directory = .{ .context = &known, .ask_fn = askKnown };
    defer files.shared_directory = null;
    var cancel: agent.CompletionCancellation = .{};
    const read = Files.readForGeneration(files, std.testing.allocator, path, &cancel);
    defer if (read == .image) std.testing.allocator.free(read.image.bytes);
    try std.testing.expectEqual(withheld, if (read == .failed) read.failed else null);
}

pub fn testWorkspaceRead(open: Open) !void {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.createDir(io, "workspace", .default_dir);
    try dir.dir.writeFile(io, .{ .sub_path = "workspace/screenshot.bin", .data = attachment.testing.png });
    try dir.dir.createDir(io, "workspace/sub", .default_dir);
    try dir.dir.writeFile(io, .{ .sub_path = "workspace/sub/screenshot.bin", .data = attachment.testing.png });
    try dir.dir.writeFile(io, .{ .sub_path = "workspace/notes.png", .data = "just text" });
    try dir.dir.writeFile(io, .{ .sub_path = "outside.png", .data = attachment.testing.png });
    const root = try dir.dir.realPathFileAlloc(io, "workspace", a);
    defer a.free(root);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, root, '\\', '/');
    var files: Files = .{ .open_file = open, .io = io, .arena = .init(a), .workspace = root, .store = null, .limit = 8192, .decoder = .{ .decode_fn = attachment.testing.decode }, .credential = null, .office_reader = undefined, .cursor_key = undefined };
    defer files.arena.deinit();
    var cancel: agent.CompletionCancellation = .{};
    for ([_][]const u8{ "screenshot.bin", "./screenshot.bin", "sub//screenshot.bin", "sub/./screenshot.bin" }) |path| {
        const good = Files.read(&files, a, path, &cancel);
        try std.testing.expect(good == .image);
        defer a.free(good.image.bytes);
        try std.testing.expectEqualSlices(u8, attachment.testing.png, good.image.bytes);
    }
    const outside = try dir.dir.realPathFileAlloc(io, "outside.png", a);
    defer a.free(outside);
    for ([_][]const u8{ outside, "../outside.png", "sub/../screenshot.bin", "." }) |path| try std.testing.expectEqual(Vision.Failure.path_denied, Files.read(&files, a, path, &cancel).failed);
    try std.testing.expectEqual(Vision.Failure.unsupported_format, Files.read(&files, a, "notes.png", &cancel).failed);
    // When the store is inside the workspace, its own original-file allowlist still applies.
    files.store = try std.fmt.allocPrint(files.arena.allocator(), "{s}/sub", .{root});
    try std.testing.expectEqual(Vision.Failure.path_denied, Files.read(&files, a, "./sub//screenshot.bin", &cancel).failed);
    try files.originals.put(files.arena.allocator(), "screenshot.bin", "capture.png");
    const alias = try std.fmt.allocPrint(files.arena.allocator(), "{s}/./sub//screenshot.bin", .{root});
    const original = Files.read(&files, a, alias, &cancel);
    try std.testing.expect(original == .image);
    defer a.free(original.image.bytes);
    try std.testing.expectEqualStrings("capture.png", Files.originalName(&files, alias).?);
    if (builtin.os.tag != .windows) {
        try dir.dir.symLink(io, "../outside.png", "workspace/link", .{});
        try std.testing.expectEqual(Vision.Failure.path_denied, Files.read(&files, a, "link", &cancel).failed);
        try dir.dir.symLink(io, "..", "workspace/linked-dir", .{ .is_directory = true });
        try std.testing.expectEqual(Vision.Failure.path_denied, Files.read(&files, a, "linked-dir/outside.png", &cancel).failed);
        for ([_][]const u8{ "link", "linked-dir/outside.png" }) |path|
            try std.testing.expectEqual(Vision.Failure.path_denied, Files.readForGeneration(&files, a, path, &cancel).failed);
    }
    // GenerateImage reads the same files, and never one in a sensitive place,
    // but for this Task's own originals. The bytes it sends are its own.
    try dir.dir.createDir(io, "workspace/keys", .default_dir);
    try dir.dir.writeFile(io, .{ .sub_path = "workspace/keys/photo.png", .data = attachment.testing.png });
    const place = try files.arena.allocator().dupe(u8, root);
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) for (place) |*byte| {
        byte.* = std.ascii.toLower(byte.*);
    };
    const places = [_]task.sensitive_places.Root{
        .{ .id = .ssh, .key = try std.fmt.allocPrint(files.arena.allocator(), "{s}/keys", .{place}) },
        .{ .id = .metawork_data, .key = try std.fmt.allocPrint(files.arena.allocator(), "{s}/sub", .{place}) },
    };
    files.sensitive_places = &places;
    for ([_][]const u8{ "screenshot.bin", alias }) |path| {
        const sent = Files.readForGeneration(&files, a, path, &cancel);
        try std.testing.expect(sent == .image);
        defer a.free(sent.image.bytes);
        try std.testing.expect(!std.mem.eql(u8, attachment.testing.png, sent.image.bytes));
    }
    try dir.dir.writeFile(io, .{ .sub_path = "workspace/sub/other.bin", .data = attachment.testing.png });
    for ([_][]const u8{ "keys/photo.png", "KEYS/photo.png", "sub/other.bin", outside, "../outside.png" }) |path|
        try std.testing.expectEqual(Vision.Failure.path_denied, Files.readForGeneration(&files, a, path, &cancel).failed);
    try std.testing.expectEqual(Vision.Failure.unsupported_format, Files.readForGeneration(&files, a, "notes.png", &cancel).failed);
    const viewed = Files.read(&files, a, "keys/photo.png", &cancel);
    try std.testing.expect(viewed == .image);
    a.free(viewed.image.bytes);
    // Nor one out of the shared sessions directory in the Workspace, which a
    // person is asked about elsewhere. What is beside that is as any other file.
    try dir.dir.createDirPath(io, "workspace/Kept/sessions/projects");
    for ([_][]const u8{ "workspace/Kept/sessions/projects/photo.png", "workspace/Kept/sessions-old.png" }) |path|
        try dir.dir.writeFile(io, .{ .sub_path = path, .data = attachment.testing.png });
    const kept = try std.fs.path.join(files.arena.allocator(), &.{ root, "Kept", "sessions" });
    try expectWithheld(&files, .{}, "Kept/sessions/projects/photo.png", null);
    try expectWithheld(&files, .{ .named = kept }, "Kept/sessions/projects/photo.png", .path_denied);
    try expectWithheld(&files, .{ .named = "/elsewhere", .real = kept }, "Kept/sessions/projects/photo.png", .path_denied);
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) try expectWithheld(&files, .{ .named = kept }, "kept/SESSIONS/projects/photo.png", .path_denied);
    try expectWithheld(&files, .{ .named = kept }, "Kept/sessions-old.png", null);
    // All of a Workspace that is in it.
    try expectWithheld(&files, .{ .named = root }, "Kept/sessions-old.png", .path_denied);
    // On a mapped drive an open file is named by its server and share: the
    // letter alone would not tell it. No such drive is made here; these are the
    // names Windows gives for one.
    if (builtin.os.tag == .windows) for ([_]struct { real: ?[]const u8, withheld: ?Vision.Failure }{
        .{ .real = null, .withheld = null },
        .{ .real = "//server/share/metask/sessions", .withheld = .path_denied },
    }) |case| {
        var known: task.SharedDirectory = .{ .named = "Z:\\metask\\sessions", .real = case.real };
        files.shared_directory = .{ .context = &known, .ask_fn = askKnown };
        defer files.shared_directory = null;
        try std.testing.expectEqual(case.withheld, files.withheld("//SERVER/share/metask/sessions/projects/photo.png"));
        try std.testing.expectEqual(null, files.withheld("//server/share/metask/sessions-old.png"));
    };
    // Known by a letter that may be a share's, it may hold any file of a share,
    // and none of this machine's own disks.
    for ([_]bool{ true, false }) |maybe_share| {
        var known: task.SharedDirectory = .{ .named = "Z:\\metask\\sessions", .maybe_share = maybe_share };
        files.shared_directory = .{ .context = &known, .ask_fn = askKnown };
        defer files.shared_directory = null;
        try std.testing.expectEqual(@as(?Vision.Failure, if (maybe_share) .shared_sessions_unlocated else null), files.withheld("//server/share/project/photo.png"));
        try expectWithheld(&files, known, "screenshot.bin", null);
    }
    // A name nothing can be compared with holds nothing.
    try expectWithheld(&files, .{ .named = "sessions" }, "Kept/sessions-old.png", null);
    // Nobody could say where it is: no file of a Workspace that holds the place
    // it is by itself, or lies in it, and any file of another. What is refused
    // anyway is refused for its own reason.
    const parent = std.fs.path.dirname(root).?;
    const beside = try std.fs.path.join(files.arena.allocator(), &.{ parent, "home", ".metask", "sessions" });
    try expectWithheld(&files, .{ .expected = kept }, "screenshot.bin", .shared_sessions_unlocated);
    try expectWithheld(&files, .{ .expected = root }, "screenshot.bin", .shared_sessions_unlocated);
    try expectWithheld(&files, .{ .expected = parent }, "screenshot.bin", .shared_sessions_unlocated);
    try expectWithheld(&files, .{ .expected = beside }, "screenshot.bin", null);
    try expectWithheld(&files, .{ .expected = kept }, "keys/photo.png", .path_denied);
    try expectWithheld(&files, .{ .expected = kept }, "absent.png", .path_denied);
    // An attachment's original is this Task's own wherever the directory is.
    try expectWithheld(&files, .{ .expected = kept }, alias, null);
    try expectWithheld(&files, .{ .named = root }, alias, null);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const no_memory = Files.read(&files, failing.allocator(), "screenshot.bin", &cancel).failed;
    try std.testing.expect(no_memory == .size_limit);
    try std.testing.expectEqual(.internal, no_memory.origin());
    files.limit = 8;
    const too_large = Files.read(&files, a, "screenshot.bin", &cancel).failed;
    try std.testing.expect(too_large == .size_limit);
    try std.testing.expectEqual(.user, too_large.origin());
    try std.testing.expectEqual(too_large, Files.readForGeneration(&files, a, "screenshot.bin", &cancel).failed);
    cancel.request();
    try std.testing.expectEqual(Vision.Failure.cancelled, Files.read(&files, a, "screenshot.bin", &cancel).failed);
}

/// ReadOffice tells a file that is not there from a path the Run may not
/// read, and says nothing of what lies outside the paths it may.
pub fn testOfficeOpen(open: Open) !void {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.createDir(io, "workspace", .default_dir);
    try dir.dir.writeFile(io, .{ .sub_path = "workspace/report.docx", .data = "x" });
    try dir.dir.writeFile(io, .{ .sub_path = "outside.docx", .data = "x" });
    const root = try dir.dir.realPathFileAlloc(io, "workspace", a);
    defer a.free(root);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, root, '\\', '/');
    const Opened = struct {
        fn read(_: std.Io, _: Allocator, _: std.Io.File, _: Office.Arguments, _: [32]u8, _: *const std.atomic.Value(bool)) Office.Outcome {
            return .{ .page = "opened" };
        }
    };
    var files: Files = .{ .open_file = open, .io = io, .arena = .init(a), .workspace = root, .store = null, .limit = 8192, .decoder = undefined, .credential = null, .office_reader = Opened.read, .cursor_key = undefined };
    defer files.arena.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    try std.testing.expectEqualStrings("opened", Files.readOffice(&files, a, .{ .path = "report.docx" }, &cancel).page);
    for ([_][]const u8{ "absent.docx", "absent/report.docx" }) |path|
        try std.testing.expectEqual(Office.Failure.missing, Files.readOffice(&files, a, .{ .path = path }, &cancel).failed);
    const outside = try dir.dir.realPathFileAlloc(io, "outside.docx", a);
    defer a.free(outside);
    const outside_absent = try std.fs.path.join(a, &.{ std.fs.path.dirname(outside).?, "absent.docx" });
    defer a.free(outside_absent);
    for ([_][]const u8{ outside, outside_absent, "../outside.docx", "../absent.docx" }) |path|
        try std.testing.expectEqual(Office.Failure.path_denied, Files.readOffice(&files, a, .{ .path = path }, &cancel).failed);
    // Memory short while resolving the path is not a busy reader.
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectEqual(Office.Failure.out_of_memory, Files.readOffice(&files, failing.allocator(), .{ .path = "report.docx" }, &cancel).failed);
}

/// T5 on disk: old attachment and Workspace paths read through the recorded
/// move, with the same checks as current ones; the old location is never
/// opened.
pub fn testRelocatedRead(open: Open) !void {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    for ([_][]const u8{ "new", "new/workbench", "new/workbench/attachments", "new/workbench/attachments/7", "new/workspaces", "new/workspaces/abc", "new/workspaces/def", "old", "old/workspaces", "old/workspaces/abc", "older" }) |path|
        try dir.dir.createDir(io, path, .default_dir);
    for ([_][]const u8{ "new/workbench/attachments/7/kept.bin", "new/workbench/attachments/7/other.bin", "new/workspaces/abc/screenshot.bin", "new/workspaces/def/screenshot.bin", "old/workspaces/abc/only-old.bin", "older/screenshot.bin" }) |path|
        try dir.dir.writeFile(io, .{ .sub_path = path, .data = attachment.testing.png });
    const base = try dir.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, base, '\\', '/');

    var files: Files = .{ .open_file = open, .io = io, .arena = .init(a), .workspace = undefined, .store = null, .limit = 8192, .decoder = .{ .decode_fn = attachment.testing.decode }, .credential = null, .office_reader = undefined, .cursor_key = undefined };
    defer files.arena.deinit();
    const arena = files.arena.allocator();
    files.workspace = try std.fmt.allocPrint(arena, "{s}/new/workspaces/abc", .{base});
    files.store = try std.fmt.allocPrint(arena, "{s}/new/workbench/attachments", .{base});
    try files.originals.put(arena, "7/kept.bin", "kept.png");
    const old_root = try std.fmt.allocPrint(arena, "{s}/old", .{base});
    const new_root = try std.fmt.allocPrint(arena, "{s}/new", .{base});
    try files.adoptRelocations(&.{.{ .old_root = old_root, .new_root = new_root }});
    var cancel: agent.CompletionCancellation = .{};

    // A registered original and a file of this Task's Workspace, by the paths
    // the conversation kept.
    for ([_][]const u8{ "old/workbench/attachments/7/kept.bin", "old/workspaces/abc/screenshot.bin", "old/workspaces/abc/./screenshot.bin" }) |relative| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, relative });
        const read = Files.read(&files, a, path, &cancel);
        try std.testing.expect(read == .image);
        a.free(read.image.bytes);
    }
    const kept = try std.fmt.allocPrint(arena, "{s}/old/workbench/attachments/7/kept.bin", .{base});
    try std.testing.expectEqualStrings("kept.png", Files.originalName(&files, kept).?);

    // Moved paths meet the same checks; the old location is never opened.
    for ([_][]const u8{
        "old/workbench/attachments/7/other.bin", // not registered by this Task
        "old/workspaces/def/screenshot.bin", // another Task's Workspace
        "old/workspaces/abc/only-old.bin", // exists only at the old location
        "older/screenshot.bin", // shares a prefix with the old root
        "old", // the old root itself
        "old/../new/workspaces/abc/screenshot.bin",
    }) |relative| {
        const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, relative });
        try std.testing.expectEqual(Vision.Failure.path_denied, Files.read(&files, a, path, &cancel).failed);
    }
    const other = try std.fmt.allocPrint(arena, "{s}/old/workbench/attachments/7/other.bin", .{base});
    try std.testing.expect(Files.originalName(&files, other) == null);

    // Current paths read as before.
    const current_path = try std.fmt.allocPrint(arena, "{s}/new/workspaces/abc/screenshot.bin", .{base});
    const read = Files.read(&files, a, current_path, &cancel);
    try std.testing.expect(read == .image);
    a.free(read.image.bytes);
}

test "file readers move a path only at or below an old root, oldest move first" {
    var files: Files = .{ .open_file = undefined, .io = std.testing.io, .arena = .init(std.testing.allocator), .workspace = "/w", .store = null, .limit = 0, .decoder = undefined, .credential = null, .office_reader = undefined, .cursor_key = undefined };
    defer files.arena.deinit();
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("/a/x", files.current("/a/x", &buffer).?);
    try files.adoptRelocations(&.{
        .{ .old_root = "/Users/u/Old", .new_root = "/Users/u/Product/Data" },
        // A later move carries the earlier one's paths on.
        .{ .old_root = "/Users/u/Product/Data", .new_root = "/Volumes/v/Data" },
        // A new root below its old root: paths already below it stay.
        .{ .old_root = "/n", .new_root = "/n/Data" },
    });
    try std.testing.expectEqualStrings("/Volumes/v/Data/workspaces/abc/f.png", files.current("/Users/u/Old/workspaces/abc/f.png", &buffer).?);
    try std.testing.expectEqualStrings("/Volumes/v/Data", files.current("/Users/u/Old", &buffer).?);
    try std.testing.expectEqualStrings("/Users/u/Older/f.png", files.current("/Users/u/Older/f.png", &buffer).?);
    try std.testing.expectEqualStrings("/n/Data/f.png", files.current("/n/f.png", &buffer).?);
    try std.testing.expectEqualStrings("/n/Data/f.png", files.current("/n/Data/f.png", &buffer).?);
    // The moved path shares the buffer the given one is in.
    const given = "/Users/u/Old/f.png";
    @memcpy(buffer[0..given.len], given);
    try std.testing.expectEqualStrings("/Volumes/v/Data/f.png", files.current(buffer[0..given.len], &buffer).?);
    // A moved path that does not fit is refused.
    var small: [8]u8 = undefined;
    try std.testing.expect(files.current("/Users/u/Old/f.png", &small) == null);
}

test "LoadPythonRuntime answers what was frozen, and only a Run with someone to ask raises a request" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Woken = struct {
        var count: usize = 0;
        fn wake(_: ?*anyopaque) bool {
            count += 1;
            return true;
        }
    };
    var mailbox: office_handoff.Mailbox = .{};
    var files: Files = .{ .open_file = undefined, .io = io, .arena = .init(a), .workspace = "/w", .store = null, .limit = 0, .decoder = undefined, .credential = null, .office_reader = undefined, .cursor_key = undefined };
    defer files.arena.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var out: [office_handoff.capacity]office_handoff.Request = undefined;

    // A Run without the component's answer has none to give.
    try std.testing.expect(Files.loadPythonRuntime(&files, arena.allocator(), 4) == null);

    files.python_runtime = .{ .outcome = .{ .status = .ready, .python = "/d/components/python/bin/python3.14", .version = "2026.12.12" } };
    const ready = Files.loadPythonRuntime(&files, arena.allocator(), 4).?;
    try std.testing.expectEqual(PythonRuntime.Status.ready, ready.status);
    try std.testing.expectEqualStrings("/d/components/python/bin/python3.14", ready.python.?);
    try std.testing.expectEqual(@as(usize, 0), mailbox.take(io, &out).len);

    files.python_runtime = .{ .outcome = .{ .status = .unattended } };
    try std.testing.expectEqual(PythonRuntime.Status.unattended, Files.loadPythonRuntime(&files, arena.allocator(), 4).?.status);
    try std.testing.expectEqual(@as(usize, 0), mailbox.take(io, &out).len);

    files.python_runtime = .{
        .outcome = .{ .status = .failed, .reason = .network },
        .handoff = .{ .mailbox = &mailbox, .notifier = .{ .wake = Woken.wake }, .task_id = 7 },
    };
    const failed = Files.loadPythonRuntime(&files, arena.allocator(), 4).?;
    try std.testing.expectEqual(PythonRuntime.Reason.network, failed.reason.?);
    const raised = mailbox.take(io, &out);
    try std.testing.expectEqual(@as(usize, 1), raised.len);
    try std.testing.expectEqual(office_handoff.Request{ .task_id = 7, .run_id = 4 }, raised[0]);
    try std.testing.expectEqual(@as(usize, 1), Woken.count);
    // Declined, the same Run is told so and raises nothing more.
    mailbox.decline(io, .{ .task_id = 7, .run_id = 4 });
    try std.testing.expectEqual(PythonRuntime.Status.declined, Files.loadPythonRuntime(&files, arena.allocator(), 4).?.status);
    try std.testing.expectEqual(@as(usize, 0), mailbox.take(io, &out).len);
    try std.testing.expectEqual(@as(usize, 1), Woken.count);
    // A request that cannot be kept still answers the model, and wakes no one.
    mailbox.close(io);
    try std.testing.expectEqual(PythonRuntime.Status.failed, Files.loadPythonRuntime(&files, arena.allocator(), 5).?.status);
    try std.testing.expectEqual(@as(usize, 1), Woken.count);
}

test "LoadPythonRuntime names every component failure as the component does" {
    inline for (std.meta.fields(office_component.Failure)) |field|
        try std.testing.expectEqualStrings(field.name, @tagName(reasonOf(@field(office_component.Failure, field.name))));
}
