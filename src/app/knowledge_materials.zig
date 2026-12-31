//! Materials on their way into a knowledge space. The user picks files or a
//! folder in the system's dialog, or drops them on the page; where they are
//! stays here, and the Renderer names each by a number. One batch goes at a
//! time, from beginning to end on one thread, which reads each file as it
//! sends it.
//!
//! A batch ends with the account, the Renderer's connection or MetaWork, and
//! is not taken up again.
const std = @import("std");
const account_contract = @import("metawork_account_contract");
const control_ports = @import("metawork_product_control_ports");
const knowledge = @import("metawork_product_knowledge");
const KnowledgeAsk = @import("metawork_bridge").KnowledgeAsk;
const coordinator = @import("knowledge_coordinator.zig");

const service = knowledge.service;
const upload = knowledge.upload;
const Coordinator = coordinator.Coordinator;
const Dialog = control_ports.NativeDialog;
const Reply = coordinator.Reply;

/// Fetching one web page, which the service renders if it has to.
const link_time: std.Io.Duration = .fromSeconds(5 * 60);
/// After this many in a row that the service could not be reached for, the
/// rest is not tried.
const unreached_limit = 3;

/// A file, or a web link, which is its name and has no path.
const Source = struct { path: ?[]const u8 = null, name: []const u8 };

/// Finds out on a thread what was picked: a folder may hold very many files.
/// Until that has ended, the list it adds to is its own.
const Walk = struct {
    owner: *Coordinator,
    reply: ?Reply,
    arena: std.mem.Allocator,
    files: *std.ArrayList(Source),
    before: usize,
    paths: []const []const u8,
    cancelled: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    thread: std.Thread = undefined,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(self: *Walk) void {
        defer {
            self.finished.store(true, .release);
            self.owner.host.wake_fn(self.owner.host.context) catch {};
        }
        for (self.paths) |path| self.addPicked(path) catch |err| {
            self.failure = err;
            return;
        };
    }

    fn addPicked(self: *Walk, path: []const u8) !void {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        if (!std.fs.path.isAbsolute(path)) return error.InvalidPath;
        const stat = std.Io.Dir.cwd().statFile(self.owner.io, path, .{}) catch |err|
            return if (err == error.IsDir) self.addFolder(path) else err;
        if (stat.kind == .directory) return self.addFolder(path);
        try self.add(path, std.fs.path.basename(path));
    }

    /// Every file under `root`, named from the folder on. A disk gives them in
    /// any order; the user sees them by name. What begins with a dot is the
    /// system's or a tool's, and a link may lead anywhere: neither is taken.
    fn addFolder(self: *Walk, root: []const u8) !void {
        const io = self.owner.io;
        const first = self.files.items.len;
        var dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walkSelectively(self.arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            if (entry.basename[0] == '.') continue;
            if (entry.kind == .directory) try walker.enter(io, entry);
            if (entry.kind != .file) continue;
            const name = try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ std.fs.path.basename(root), entry.path });
            if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, name, std.fs.path.sep, '/');
            try self.add(try std.fs.path.join(self.arena, &.{ root, entry.path }), name);
        }
        std.mem.sort(Source, self.files.items[first..], {}, struct {
            fn lessThan(_: void, a: Source, b: Source) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
    }

    fn add(self: *Walk, path: []const u8, name: []const u8) !void {
        if (self.files.items.len == upload.max_materials) return error.TooManyMaterials;
        // The service names files in UTF-8.
        if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidPath;
        try self.files.append(self.arena, .{ .path = path, .name = name });
    }
};

/// What is sent, and what came of it so far. `items` and `lease` are shared
/// under `mutex`; the thread changes the one and the main thread the other.
const Batch = struct {
    owner: *Coordinator,
    arena: std.heap.ArenaAllocator,
    id: u64,
    account: []const u8,
    space: knowledge.changes.Own,
    sources: []const Source,
    items: []upload.Item,
    lease: ?account_contract.OwnedAuthorizationLease = null,
    mutex: std.Io.Mutex = .init,
    cancellation: std.Io.Event = .unset,
    /// It belongs to an account or a connection that is no longer there.
    gone: bool = false,
    thread: ?std.Thread = null,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(self: *Batch) void {
        defer {
            self.finished.store(true, .release);
            self.owner.host.wake_fn(self.owner.host.context) catch {};
        }
        var unreached: usize = 0;
        for (self.sources, 0..) |source, index| {
            if (self.cancellation.isSet() or unreached == unreached_limit) {
                self.report(index, .{ .status = .stopped }, null);
                continue;
            }
            self.report(index, .{ .status = .sending }, null);
            const reached = self.send(index, source) catch false;
            unreached = if (reached) 0 else unreached + 1;
        }
    }

    /// Sends one, and says whether the service could be reached for it.
    fn send(self: *Batch, index: usize, source: Source) !bool {
        const owner = self.owner;
        errdefer self.report(index, upload.failure(error.OutOfMemory), null);
        var arena: std.heap.ArenaAllocator = .init(owner.allocator);
        defer arena.deinit();
        var lease = try self.credential();
        defer lease.deinit();
        var worker: service.Worker = .{
            .allocator = owner.allocator,
            .arena = arena.allocator(),
            .transport = owner.transport,
            .control = .{ .cancellation = &self.cancellation, .deadline = if (source.path == null) .fromNow(owner.io, .{ .raw = link_time, .clock = .boot }) else null },
            .account = self.account,
            .token = lease.access_token,
        };
        var result = (if (source.path) |path| self.sendFile(&worker, path, source.name) else upload.addLink(&worker, self.space, source.name)) catch |err| upload.failure(err);
        const reached = result.reason != .unreached;
        if (!reached and self.cancellation.isSet()) result = .{ .status = .stopped };
        if (worker.tokenRefused()) owner.unauthorized.report(lease.authorization_generation, .other, .knowledge);
        self.report(index, result, if (worker.fault_count == 0) null else worker.faults[0]);
        return reached;
    }

    fn sendFile(self: *Batch, worker: *service.Worker, path: []const u8, name: []const u8) service.Error!upload.Result {
        const io = self.owner.io;
        const opened = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return error.Unreadable;
        defer opened.close(io);
        const stat = opened.stat(io) catch return error.Unreadable;
        var buffer: [64 * 1024]u8 = undefined;
        var reader = opened.reader(io, &buffer);
        return upload.sendFile(worker, self.space, name, &reader.interface, stat.size);
    }

    fn credential(self: *Batch) !account_contract.OwnedAuthorizationLease {
        self.mutex.lockUncancelable(self.owner.io);
        defer self.mutex.unlock(self.owner.io);
        const lease = self.lease.?;
        return .init(self.owner.allocator, lease.principal_ref, lease.access_token, lease.authorization_generation);
    }

    fn report(self: *Batch, index: usize, result: upload.Result, fault: ?service.Fault) void {
        self.mutex.lockUncancelable(self.owner.io);
        defer self.mutex.unlock(self.owner.io);
        self.items[index].result = result;
        self.items[index].result.message = self.arena.allocator().dupe(u8, result.message) catch "";
        self.items[index].fault = fault;
    }

    fn destroy(self: *Batch) void {
        std.debug.assert(self.thread == null);
        if (self.lease) |*lease| lease.deinit();
        const allocator = self.owner.allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// The part of the coordinator that has the materials. Main thread only.
pub const Materials = struct {
    choosing: ?struct { reply: Reply, operation: u64, handle: ?u64 = null } = null,
    completion: Dialog.Completion = undefined,
    walk: ?*Walk = null,
    /// What the user has picked for the batch they are putting together. The
    /// first has the number `first`; none is given twice, so one from an
    /// earlier list names nothing.
    files: std.ArrayList(Source) = .empty,
    arena: ?std.heap.ArenaAllocator = null,
    first: u64 = 1,
    /// The latest, which can be read until another begins.
    batch: ?*Batch = null,
    /// Numbers dialogs and batches.
    last_number: u64 = 0,

    fn parent(self: *Materials) *Coordinator {
        return @alignCast(@fieldParentPtr("materials", self));
    }

    fn clear(self: *Materials) void {
        self.first += self.files.items.len;
        self.files = .empty;
        if (self.arena) |arena| arena.deinit();
        self.arena = null;
    }

    /// Adds what was dropped, or what the user chooses in the system's dialog,
    /// to what was picked before, or begins anew. Answers with what is new.
    pub fn pick(self: *Materials, reply: Reply, asked: @FieldType(KnowledgeAsk, "pick")) void {
        if (self.choosing != null or self.walk != null) return reply.refuse(.unavailable);
        if (!asked.more) self.clear();
        if (asked.dropped.len != 0) return self.startWalk(reply, asked.dropped) catch reply.refuse(.unavailable);
        const host = self.parent().host;
        self.last_number += 1;
        self.choosing = .{ .reply = reply, .operation = self.last_number };
        self.completion = .{ .context = self, .result_fn = chosen };
        const handle = host.request_dialog_fn(host.context, self.last_number, 0, .{ .open = .{ .allow_directories = asked.folder, .allow_multiple = !asked.folder } }, &self.completion) catch {
            self.choosing = null;
            return reply.refuse(.unavailable);
        };
        if (self.choosing) |*choice| choice.handle = handle;
    }

    fn chosen(context: *anyopaque, operation: u64, result: Dialog.Result) void {
        const self: *Materials = @ptrCast(@alignCast(context));
        const choice = self.choosing orelse return;
        if (choice.operation != operation) return;
        self.choosing = null;
        switch (result) {
            .files => |files| self.startDialogWalk(choice.reply, files) catch choice.reply.refuse(.unavailable),
            .cancelled => self.answerPicked(choice.reply, self.files.items.len),
            .button, .failed => choice.reply.refuse(.unavailable),
        }
    }

    fn startDialogWalk(self: *Materials, reply: Reply, files: Dialog.Files) !void {
        const allocator = self.parent().allocator;
        const paths = try allocator.alloc([]const u8, files.count);
        defer allocator.free(paths);
        var lines = std.mem.splitScalar(u8, files.paths, '\n');
        for (paths) |*path| path.* = lines.next() orelse return error.InvalidDialogResult;
        // A name with a line break would be another file's.
        if (lines.next() != null) return error.InvalidDialogResult;
        try self.startWalk(reply, paths);
    }

    fn startWalk(self: *Materials, reply: Reply, paths: []const []const u8) !void {
        const owner = self.parent();
        if (self.arena == null) self.arena = .init(owner.allocator);
        const arena = self.arena.?.allocator();
        const owned = try arena.alloc([]const u8, paths.len);
        for (paths, owned) |path, *mine| mine.* = try arena.dupe(u8, path);
        const walk = try owner.allocator.create(Walk);
        errdefer owner.allocator.destroy(walk);
        walk.* = .{ .owner = owner, .reply = reply, .arena = arena, .files = &self.files, .before = self.files.items.len, .paths = owned };
        walk.thread = try std.Thread.spawn(.{}, Walk.run, .{walk});
        self.walk = walk;
    }

    fn endWalk(self: *Materials) void {
        const walk = self.walk.?;
        walk.thread.join();
        self.walk = null;
        defer self.parent().allocator.destroy(walk);
        const reply = walk.reply orelse return self.clear();
        const err = walk.failure orelse return self.answerPicked(reply, walk.before);
        self.files.shrinkRetainingCapacity(walk.before);
        reply.refuse(if (err == error.TooManyMaterials) .too_many else .unavailable);
    }

    fn answerPicked(self: *Materials, reply: Reply, from: usize) void {
        reply.answer(self.parent().allocator, knowledge.writePicked, .{ self.first + from, self.files.items[from..] });
    }

    /// Begins a batch of what was picked, by its numbers, and of web links.
    pub fn begin(self: *Materials, reply: Reply, account: []const u8, asked: @FieldType(KnowledgeAsk, "begin_upload")) void {
        // The last one is still on its way.
        if (self.walk != null or (self.batch != null and self.batch.?.thread != null)) return reply.refuse(.unavailable);
        self.start(account, asked) catch |err| return reply.refuse(if (err == error.Superseded) .superseded else .unavailable);
        self.clear();
        self.read(reply, account);
    }

    fn start(self: *Materials, account: []const u8, asked: @FieldType(KnowledgeAsk, "begin_upload")) !void {
        const owner = self.parent();
        const space = owner.management.own(account, asked.space) orelse return error.Superseded;
        var memory: std.heap.ArenaAllocator = .init(owner.allocator);
        errdefer memory.deinit();
        const arena = memory.allocator();
        const sources = try arena.alloc(Source, asked.picks.len + asked.links.len);
        const items = try arena.alloc(upload.Item, sources.len);
        for (asked.picks, sources[0..asked.picks.len]) |number, *source| {
            if (number < self.first or number - self.first >= self.files.items.len) return error.Superseded;
            const file = self.files.items[@intCast(number - self.first)];
            source.* = .{ .path = try arena.dupe(u8, file.path.?), .name = try arena.dupe(u8, file.name) };
        }
        for (asked.links, sources[asked.picks.len..]) |url, *source| source.* = .{ .name = try arena.dupe(u8, url) };
        for (sources, items) |source, *item| item.* = .{ .name = source.name };
        const whose = try arena.dupe(u8, account);
        const named = try arena.dupe(u8, space.name);
        const batch = try owner.allocator.create(Batch);
        errdefer owner.allocator.destroy(batch);
        self.last_number += 1;
        batch.* = .{ .owner = owner, .arena = memory, .id = self.last_number, .account = whose, .space = .{ .id = space.id, .name = named }, .sources = sources, .items = items };
        self.lend(batch);
        if (batch.lease == null) return error.CredentialUnavailable;
        errdefer batch.lease.?.deinit();
        batch.thread = try std.Thread.spawn(.{}, Batch.run, .{batch});
        if (self.batch) |old| old.destroy();
        self.batch = batch;
    }

    /// Gives a batch the login as Account has it now, which it renews while a
    /// long one goes on.
    fn lend(self: *Materials, batch: *Batch) void {
        const owner = self.parent();
        const current = switch (owner.authorization.status()) {
            .available => |value| value,
            else => return,
        };
        if (!std.mem.eql(u8, current.account_id, batch.account)) return;
        if (batch.lease) |lease| if (lease.authorization_generation == current.generation) return;
        const fresh = (owner.credentials.take() catch null) orelse return;
        batch.mutex.lockUncancelable(owner.io);
        defer batch.mutex.unlock(owner.io);
        if (batch.lease) |*old| old.deinit();
        batch.lease = fresh;
    }

    /// The latest batch, when it is `account`'s.
    fn batchOf(self: *Materials, account: []const u8) ?*Batch {
        const batch = self.batch orelse return null;
        return if (!batch.gone and std.mem.eql(u8, batch.account, account)) batch else null;
    }

    pub fn read(self: *Materials, reply: Reply, account: []const u8) void {
        const owner = self.parent();
        const batch = self.batchOf(account);
        if (batch) |shown| shown.mutex.lockUncancelable(owner.io);
        defer if (batch) |shown| shown.mutex.unlock(owner.io);
        reply.answer(owner.allocator, knowledge.Management.writeUpload, .{ owner.management, if (batch) |shown| upload.View{ .id = shown.id, .space = shown.space.id, .running = shown.thread != null, .items = shown.items } else null });
    }

    /// Nothing more goes, and what is going is cut off.
    pub fn stop(self: *Materials, reply: Reply, account: []const u8) void {
        if (self.batchOf(account)) |batch| batch.cancellation.set(self.parent().io);
        self.read(reply, account);
    }

    /// Gives up everything of the account or the connection that is gone.
    pub fn drop(self: *Materials) void {
        const owner = self.parent();
        if (self.choosing) |choice| {
            if (choice.handle) |handle| owner.host.cancel_dialog_fn(owner.host.context, handle);
            choice.reply.refuse(.superseded);
            self.choosing = null;
        }
        if (self.walk) |walk| {
            if (walk.reply) |reply| reply.refuse(.superseded);
            walk.reply = null;
            walk.cancelled.store(true, .release);
        } else self.clear();
        const batch = self.batch orelse return;
        batch.gone = true;
        batch.cancellation.set(owner.io);
        if (batch.thread == null) self.forgetBatch();
    }

    fn forgetBatch(self: *Materials) void {
        self.batch.?.destroy();
        self.batch = null;
    }

    pub fn follow(self: *Materials, account: ?[]const u8) void {
        const current = account orelse return self.drop();
        if (self.batch) |batch| if (!std.mem.eql(u8, current, batch.account)) self.drop();
    }

    pub fn drain(self: *Materials) void {
        if (self.walk) |walk| if (walk.finished.load(.acquire)) self.endWalk();
        const batch = self.batch orelse return;
        if (batch.thread == null) return;
        if (batch.finished.load(.acquire)) self.endBatch() else self.lend(batch);
    }

    fn endBatch(self: *Materials) void {
        const batch = self.batch.?;
        batch.thread.?.join();
        batch.thread = null;
        batch.lease.?.deinit();
        batch.lease = null;
        self.parent().management.recordUpload(batch.items);
        if (batch.gone) self.forgetBatch();
    }

    pub fn shutdown(self: *Materials) void {
        self.drop();
        if (self.walk != null) self.endWalk();
        if (self.batch != null) self.endBatch();
    }
};
