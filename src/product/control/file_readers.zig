const std = @import("std");
const builtin = @import("builtin");
const agent = @import("metawork_agent_contract");
const task = @import("metawork_product_task");
const attachment = @import("metawork_product_attachment");
const Control = @import("runtime.zig").Runtime;
const Preparation = task.FileReaderPreparation;
const Vision = agent.view_image;
const Allocator = std.mem.Allocator;

const Office = agent.read_office;
const OfficeReader = *const fn (std.Io, Allocator, std.Io.File, Office.Arguments, [32]u8, *const std.atomic.Value(bool)) Office.Outcome;
const Open = *const fn (std.Io, []const u8, []const u8) anyerror!std.Io.File;
pub const Dependencies = struct {
    context: *anyopaque,
    query_fn: *const fn (*anyopaque, Allocator, u64, u64, bool) ?[]u8,
};
pub const Effects = struct {
    dependencies: ?Dependencies = null,
    transport: agent.CompletionTransport,
    decoder: attachment.ImagePreparation,
    office_reader: OfficeReader,
    open_file: Open,
};

const Files = struct {
    task_id: u64 = 0,
    interactive: bool = false,
    dependencies: ?Dependencies = null,

    office_reader: OfficeReader,
    open_file: Open,
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    workspace: []const u8,
    store: ?[]const u8,
    originals: std.StringHashMapUnmanaged([]const u8) = .empty,
    limit: usize,
    decoder: attachment.ImagePreparation,
    credential: ?*Preparation.Credential,
    cursor_key: [32]u8,

    fn queryDependencies(ctx: *anyopaque, allocator: Allocator, run_id: u64, cancel: *const std.atomic.Value(bool)) ?[]u8 {
        const self: *Files = @ptrCast(@alignCast(ctx));
        const deps = self.dependencies orelse return null;
        if (cancel.load(.acquire)) return null;
        return deps.query_fn(deps.context, allocator, self.task_id, run_id, self.interactive);
    }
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

    fn originalName(ctx: *anyopaque, path: []const u8) ?[]const u8 {
        const self: *Files = @ptrCast(@alignCast(ctx));
        const store = self.store orelse return null;
        var normalized: [4096]u8 = undefined;
        if (path.len > normalized.len) return null;
        @memcpy(normalized[0..path.len], path);
        const absolute = normalizeAbsolute(normalized[0..path.len]) orelse return null;
        return self.originals.get(under(store, absolute) orelse return null);
    }

    fn readCredential(ctx: *anyopaque, buffer: []u8) ?usize {
        const self: *Files = @ptrCast(@alignCast(ctx));
        return (self.credential.?.copyInto(buffer) catch return null).len;
    }

    fn under(root: []const u8, absolute: []const u8) ?[]const u8 {
        const prefix = std.mem.trimEnd(u8, root, "/");
        if (absolute.len <= prefix.len or absolute[prefix.len] != '/') return null;
        const matches = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(prefix, absolute[0..prefix.len]) else std.mem.eql(u8, prefix, absolute[0..prefix.len]);
        return if (matches) absolute[prefix.len + 1 ..] else null;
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
        const file = self.open(scratch.allocator(), args.path) catch |err| return .{ .failed = if (err == error.OutOfMemory) .capacity else .path_denied };
        defer file.close(self.io);
        return self.office_reader(self.io, allocator, file, args, self.cursor_key, cancel);
    }

    fn open(self: *Files, a: Allocator, path: []const u8) !std.Io.File {
        const absolute = if (std.fs.path.isAbsolute(path)) a.dupe(u8, path) else std.fs.path.join(a, &.{ self.workspace, path });
        const normalized = normalizeAbsolute(try absolute) orelse return error.PathDenied;
        var root = self.workspace;
        const relative = allowed: {
            if (self.store) |store| if (under(store, normalized)) |rel| {
                if (!self.originals.contains(rel)) return error.PathDenied;
                root = store;
                break :allowed rel;
            };
            break :allowed under(root, normalized) orelse return error.PathDenied;
        };
        return self.open_file(self.io, root, relative);
    }

    fn read(ctx: *anyopaque, allocator: Allocator, path: []const u8, cancel: *const agent.CompletionCancellation) Vision.Read {
        const self: *Files = @ptrCast(@alignCast(ctx));
        if (cancel.isRequested()) return .{ .failed = .cancelled };
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const file = self.open(a, path) catch |err| return .{ .failed = if (err == error.OutOfMemory) .{ .size_limit = .resource } else .path_denied };
        defer file.close(self.io);
        const stat = file.stat(self.io) catch return .{ .failed = .path_denied };
        if (stat.kind != .file) return .{ .failed = .path_denied };
        if (stat.size > self.limit) return .{ .failed = .{ .size_limit = .input } };
        const bytes = a.alloc(u8, @intCast(stat.size)) catch return .{ .failed = .{ .size_limit = .resource } };
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (cancel.isRequested()) return .{ .failed = .cancelled };
            const chunk = bytes[offset..][0..@min(64 * 1024, bytes.len - offset)];
            if ((file.readPositionalAll(self.io, chunk, offset) catch 0) != chunk.len) return .{ .failed = .path_denied };
            offset += chunk.len;
        }
        const after = file.stat(self.io) catch return .{ .failed = .path_denied };
        if (after.size != stat.size or after.mtime.nanoseconds != stat.mtime.nanoseconds) return .{ .failed = .path_denied };
        const format = attachment.image.visionFormat(bytes) catch return .{ .failed = .unsupported_format };
        var work = attachment.image.Work.fromOriginal(a, bytes, format) catch return .{ .failed = .{ .size_limit = .resource } };
        defer work.deinit(a);
        var decoder = self.decoder;
        decoder.cancellation = &cancel.state;
        work.decode(a, decoder) catch return .{ .failed = if (cancel.isRequested()) .cancelled else .unsupported_format };
        if (cancel.isRequested()) return .{ .failed = .cancelled };
        work.renderModel(a) catch |err| return .{ .failed = .{ .size_limit = if (err == error.OutOfMemory) .resource else .input } };
        return .{ .image = .{
            .format = if (work.passthrough) switch (format) {
                .png => .png,
                .jpeg => .jpeg,
                .webp => .webp,
            } else .png,
            .bytes = allocator.dupe(u8, work.model) catch return .{ .failed = .{ .size_limit = .resource } },
        } };
    }
};

pub fn prepare(ctx: *anyopaque, root: []const u8, record: *const Preparation.Task, execution: *Preparation.Execution, input: task.RunInput) Allocator.Error!?task.OwnedFileReaders {
    const control: *Control = @ptrCast(@alignCast(ctx));
    const route = control.custom_providers.visionTarget(execution.input().target);
    const effects = control.file_readers orelse return null;
    const self = try control.allocator.create(Files);
    errdefer control.allocator.destroy(self);
    self.* = .{ .task_id = record.durable.id, .interactive = record.durable.permission_interaction == .interactive, .dependencies = effects.dependencies, .arena = .init(control.allocator), .io = control.io, .workspace = undefined, .store = null, .limit = control.attachments.limits.max_file_bytes, .decoder = effects.decoder, .open_file = effects.open_file, .credential = if (route != null) try execution.reader(control.io) else null, .office_reader = effects.office_reader, .cursor_key = undefined };
    errdefer if (self.credential) |credential| credential.release();
    errdefer self.arena.deinit();
    const a = self.arena.allocator();
    std.crypto.auth.hmac.sha2.HmacSha256.create(&self.cursor_key, std.mem.asBytes(&record.durable.id), &control.office_cursor_secret);
    const workspace = try a.dupe(u8, root);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, workspace, '\\', '/');
    self.workspace = workspace;
    if (control.attachments.file_store) |store| {
        const dir = try a.dupe(u8, store.directory);
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, dir, '\\', '/');
        self.store = dir;
    }
    for (record.durable.runs) |*slot| if (slot.*) |*run| {
        if (run.input != .multimodal) continue;
        for (run.input.multimodal.attachments) |item| {
            if (!item.redacted) try self.add(&control.attachments, record.durable.id, item.retainedOriginal(), item.format, item.display_name, item.size_bytes);
        }
    };
    if (input == .multimodal) for (input.multimodal.attachments) |item| {
        try self.add(&control.attachments, record.durable.id, item.original_name orelse if (item.media) |m| m.original_name else null, item.source_format orelse item.format, item.display_name, item.size_bytes orelse item.bytes.len);
    };
    return .{
        .office = .{ .context = self, .read_fn = Files.readOffice, .dependencies_fn = Files.queryDependencies },
        .release_fn = Files.destroy,
        .original_name_fn = Files.originalName,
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
    }
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const no_memory = Files.read(&files, failing.allocator(), "screenshot.bin", &cancel).failed;
    try std.testing.expect(no_memory == .size_limit);
    try std.testing.expectEqual(.internal, no_memory.origin());
    files.limit = 8;
    const too_large = Files.read(&files, a, "screenshot.bin", &cancel).failed;
    try std.testing.expect(too_large == .size_limit);
    try std.testing.expectEqual(.user, too_large.origin());
    cancel.request();
    try std.testing.expectEqual(Vision.Failure.cancelled, Files.read(&files, a, "screenshot.bin", &cancel).failed);
}
