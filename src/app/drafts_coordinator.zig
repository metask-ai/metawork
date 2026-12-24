//! Runs Product Control's drafts store (src/product/drafts.zig) on one
//! thread of its own, so the main thread never waits on the disk. The main
//! thread checks and encodes each request, queues it and answers once the
//! thread is done; a newer write to the same slot replaces one still queued.
//! It also keeps what the Renderer's first look on a connection needs: which
//! slots exist, and every handoff record.

const std = @import("std");
const log = @import("metawork_log_contract");
const native_sdk = @import("native_sdk");
const fs = @import("metawork_fs_contract");
const drafts = @import("metawork_product_drafts");
const data_directories = @import("data_directories.zig");

const format = drafts.format;
const legacy = drafts.legacy_handoff_import;

pub const queue_capacity = 64;
const max_bridge_id_bytes = 128;
/// How long quitting waits for queued writes.
pub const shutdown_ms = 1000;

pub const Host = struct {
    context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    on_main_thread_fn: *const fn (?*anyopaque) bool,
};

/// What Product Control knows now; asked on the main thread.
pub const History = struct {
    context: *anyopaque,
    /// The history store's identity while its records were read; null otherwise.
    identity_fn: *const fn (*anyopaque) ?format.StoreIdentity,
    task_exists_fn: *const fn (*anyopaque, u64) bool,
    workspace_exists_fn: *const fn (*anyopaque, u64) bool,
};

pub const WriteOutcome = enum { saved, removed, superseded, too_large, quota_exceeded, busy, unavailable, failed };

const Reply = struct {
    responder: native_sdk.bridge.AsyncResponder,
    bridge_id: [max_bridge_id_bytes]u8,
    bridge_id_len: usize,
    request_id: u64,

    fn init(responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request_id: u64) ?Reply {
        if (bridge_id.len > max_bridge_id_bytes) return null;
        var reply: Reply = .{ .responder = responder, .bridge_id = undefined, .bridge_id_len = bridge_id.len, .request_id = request_id };
        @memcpy(reply.bridge_id[0..bridge_id.len], bridge_id);
        return reply;
    }

    fn id(self: *const Reply) []const u8 {
        return self.bridge_id[0..self.bridge_id_len];
    }

    fn sendWrite(self: *const Reply, outcome: WriteOutcome) void {
        var buffer: [96]u8 = undefined;
        const json = std.fmt.bufPrint(&buffer, "{{\"requestId\":\"{d}\",\"outcome\":\"{s}\"}}", .{ self.request_id, @tagName(outcome) }) catch unreachable;
        self.responder.success(self.id(), json) catch {};
    }

    fn sendRaw(self: *const Reply, json: []const u8) void {
        self.responder.success(self.id(), json) catch {};
    }

    fn fail(self: *const Reply) void {
        self.responder.fail(self.id(), .handler_failed, "Drafts are unavailable") catch {};
    }
};

const Job = struct {
    kind: enum { read, write, import },
    slot: format.Slot,
    reply: ?Reply,
    /// write: the file's bytes, or null to remove the slot.
    bytes: ?[]u8 = null,
    /// write of a handoff record: its Renderer encoding, kept for describe.
    record_wire: ?[]u8 = null,
    /// import: the prepared items, with each record's Renderer encoding.
    imports: []legacy.Prepared = &.{},
    import_wires: [][]u8 = &.{},
    // Results, set by the drafts thread.
    response: ?[]u8 = null,
    outcome: WriteOutcome = .failed,
    import_outcomes: []legacy.Outcome = &.{},

    fn destroy(self: *Job, allocator: std.mem.Allocator) void {
        if (self.bytes) |bytes| allocator.free(bytes);
        if (self.record_wire) |bytes| allocator.free(bytes);
        for (self.imports) |item| {
            allocator.free(item.record);
            if (item.content) |bytes| allocator.free(bytes);
        }
        allocator.free(self.imports);
        for (self.import_wires) |bytes| allocator.free(bytes);
        allocator.free(self.import_wires);
        if (self.response) |bytes| allocator.free(bytes);
        allocator.free(self.import_outcomes);
        allocator.destroy(self);
    }
};

pub const Coordinator = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    host: Host,
    history: History,
    log_sink: ?log.Sink,
    /// Used only on the drafts thread once it runs.
    store: ?drafts.Store = null,
    thread: ?std.Thread = null,

    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    /// Under `mutex`.
    pending: std.ArrayList(*Job) = .empty,
    done: std.ArrayList(*Job) = .empty,
    busy: bool = false,
    quit: bool = false,

    // Main thread only.
    stopping: bool = false,
    tasks: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    /// New task slots by Workspace id; 0 is the unscoped slot.
    projects: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    /// Each handoff record's Renderer encoding.
    handoffs: std.AutoArrayHashMapUnmanaged(format.OperationId, []u8) = .empty,

    /// Opens the store of the history read at startup in the absolute
    /// `directory`, the drafts' own, removes what the history no longer
    /// reaches, takes stock and starts the thread. Called before Bridge
    /// ingress opens. Leaves the coordinator unavailable when the history or
    /// the directory is not usable.
    pub fn start(self: *Coordinator, files: fs.Files, directory: []const u8, live: ?drafts.store.Store.Live) void {
        std.debug.assert(self.store == null and self.thread == null);
        const identity = self.history.identity_fn(self.history.context) orelse return;
        self.store = drafts.Store.open(self.allocator, self.io, files, data_directories.open(self.io, files, directory, .{}), identity, self.log_sink);
        const store = &self.store.?;
        if (!store.available()) return;
        if (live) |value| _ = store.prune(value);
        self.adopt(store) catch |err| {
            log.storageOpenFailed(self.log_sink, .drafts, err);
            store.deinit();
            self.store = null;
            self.clearIndex();
            return;
        };
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            log.storageOpenFailed(self.log_sink, .drafts, err);
            store.deinit();
            self.store = null;
            self.clearIndex();
            return;
        };
    }

    fn adopt(self: *Coordinator, store: *drafts.Store) !void {
        var listing = try store.list();
        defer listing.deinit();
        for (listing.tasks) |id| try self.tasks.put(self.allocator, id, {});
        for (listing.projects) |key| try self.projects.put(self.allocator, projectId(key), {});
        for (listing.handoffs) |handoff| {
            const wire = try format.encodeWire(self.allocator, .{ .handoff = handoff.record });
            self.handoffs.put(self.allocator, handoff.operation, wire) catch |err| {
                self.allocator.free(wire);
                return err;
            };
        }
    }

    fn projectId(key: format.NewKey) u64 {
        return switch (key) {
            .unscoped => 0,
            .workspace => |id| id,
            .handoff => unreachable,
        };
    }

    fn clearIndex(self: *Coordinator) void {
        self.tasks.deinit(self.allocator);
        self.projects.deinit(self.allocator);
        for (self.handoffs.values()) |bytes| self.allocator.free(bytes);
        self.handoffs.deinit(self.allocator);
        self.tasks = .empty;
        self.projects = .empty;
        self.handoffs = .empty;
    }

    /// Whether requests can be served. The store is bound at start to the
    /// history read then: a recovery later writes the same Tasks into a new
    /// history, so this session's drafts stay theirs; the next launch opens
    /// the new history's directory.
    pub fn available(self: *const Coordinator) bool {
        return self.thread != null and !self.stopping;
    }

    /// The Renderer's first look on a connection.
    pub fn describe(self: *Coordinator, output: []u8) ![]const u8 {
        var writer: std.Io.Writer = .fixed(output);
        if (!self.available()) {
            try writer.writeAll("{\"available\":false,\"store\":null,\"tasks\":[],\"projects\":[],\"handoffs\":[]}");
            return writer.buffered();
        }
        // The history store's identity: every handoff here belongs to it.
        try writer.print("{{\"available\":true,\"store\":\"{s}\",\"tasks\":[", .{&self.store.?.identity});
        for (self.tasks.keys(), 0..) |id, index| try writer.print("{s}\"{d}\"", .{ if (index == 0) "" else ",", id });
        try writer.writeAll("],\"projects\":[");
        for (self.projects.keys(), 0..) |id, index| {
            if (index != 0) try writer.writeByte(',');
            if (id == 0) try writer.writeAll("\"unscoped\"") else try writer.print("\"{d}\"", .{id});
        }
        try writer.writeAll("],\"handoffs\":[");
        for (self.handoffs.keys(), self.handoffs.values(), 0..) |operation, wire, index| {
            if (index != 0) try writer.writeByte(',');
            // The record's own object, with its operation id in front.
            try writer.print("{{\"operationId\":\"{s}\",", .{operation});
            try writer.writeAll(wire[1..]);
        }
        try writer.writeAll("]}");
        return writer.buffered();
    }

    /// Queues a read; false only when the request cannot be answered at all.
    pub fn read(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request_id: u64, slot: format.Slot) bool {
        const reply = Reply.init(responder, bridge_id, request_id) orelse return false;
        if (!self.available()) {
            sendRead(&reply, "unavailable");
            return true;
        }
        const job = self.allocator.create(Job) catch {
            sendRead(&reply, "unavailable");
            return true;
        };
        job.* = .{ .kind = .read, .slot = slot, .reply = reply };
        if (!self.enqueue(job)) {
            job.destroy(self.allocator);
            sendRead(&reply, "unavailable");
        }
        return true;
    }

    /// A read answered without a value.
    fn sendRead(reply: *const Reply, state: []const u8) void {
        var buffer: [96]u8 = undefined;
        const json = std.fmt.bufPrint(&buffer, "{{\"requestId\":\"{d}\",\"state\":\"{s}\",\"value\":null}}", .{ reply.request_id, state }) catch unreachable;
        reply.sendRaw(json);
    }

    /// Queues a write; `value` null removes the slot. The value was decoded
    /// from the Bridge and is copied before this returns.
    pub fn write(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request_id: u64, slot: format.Slot, value: ?format.Value) bool {
        const reply = Reply.init(responder, bridge_id, request_id) orelse return false;
        const outcome = self.queueWrite(slot, value, reply);
        if (outcome) |result| reply.sendWrite(result);
        return true;
    }

    /// The answer when the write was not queued.
    fn queueWrite(self: *Coordinator, slot: format.Slot, value: ?format.Value, reply: ?Reply) ?WriteOutcome {
        if (!self.available()) return .unavailable;
        if (value != null) {
            // A draft belongs to something the history has.
            switch (slot) {
                .task => |id| if (!self.history.task_exists_fn(self.history.context, id)) return .unavailable,
                .new => |key| if (key == .workspace and !self.history.workspace_exists_fn(self.history.context, key.workspace)) return .unavailable,
                .handoff => {},
            }
        }
        const job = self.allocator.create(Job) catch return .failed;
        job.* = .{ .kind = .write, .slot = slot, .reply = reply };
        if (value) |v| {
            format.validate(slot, v) catch {
                job.destroy(self.allocator);
                return .too_large;
            };
            const wire = format.encodeWire(self.allocator, v) catch {
                job.destroy(self.allocator);
                return .failed;
            };
            if (wire.len > format.max_wire_bytes) {
                self.allocator.free(wire);
                job.destroy(self.allocator);
                return .too_large;
            }
            if (slot == .handoff) job.record_wire = wire else self.allocator.free(wire);
            job.bytes = format.encodeFile(self.allocator, v) catch {
                job.destroy(self.allocator);
                return .failed;
            };
        }
        if (!self.enqueue(job)) {
            job.destroy(self.allocator);
            return .busy;
        }
        return null;
    }

    /// Product Control deleted the Task: its draft goes too.
    pub fn removeTask(self: *Coordinator, task_id: u64) void {
        if (self.thread == null or self.stopping) return;
        _ = self.queueWrite(.{ .task = task_id }, null, null);
    }

    /// Transition: see src/product/drafts/legacy_handoff_import.zig.
    pub fn importLegacy(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request_id: u64, items: []const legacy.Item) bool {
        const reply = Reply.init(responder, bridge_id, request_id) orelse return false;
        const job = self.prepareImport(reply, items) catch {
            reply.fail();
            return true;
        };
        if (!self.available()) {
            job.destroy(self.allocator);
            reply.fail();
            return true;
        }
        if (!self.enqueue(job)) {
            job.destroy(self.allocator);
            reply.fail();
        }
        return true;
    }

    fn prepareImport(self: *Coordinator, reply: Reply, items: []const legacy.Item) !*Job {
        const job = try self.allocator.create(Job);
        job.* = .{ .kind = .import, .slot = .{ .new = .unscoped }, .reply = reply };
        errdefer job.destroy(self.allocator);
        var prepared: std.ArrayList(legacy.Prepared) = .empty;
        defer prepared.deinit(self.allocator);
        var wires: std.ArrayList([]u8) = .empty;
        defer wires.deinit(self.allocator);
        errdefer for (prepared.items) |item| {
            self.allocator.free(item.record);
            if (item.content) |bytes| self.allocator.free(bytes);
        };
        errdefer for (wires.items) |bytes| self.allocator.free(bytes);
        for (items) |item| {
            const ready = try legacy.prepare(self.allocator, item) orelse continue;
            prepared.append(self.allocator, ready) catch |err| {
                self.allocator.free(ready.record);
                if (ready.content) |bytes| self.allocator.free(bytes);
                return err;
            };
            const wire = try format.encodeWire(self.allocator, .{ .handoff = item.record });
            wires.append(self.allocator, wire) catch |err| {
                self.allocator.free(wire);
                return err;
            };
        }
        // An item that is not valid is left out; the Renderer reads its
        // absence from the answer as `invalid`.
        job.import_outcomes = try self.allocator.alloc(legacy.Outcome, prepared.items.len);
        @memset(job.import_outcomes, .failed);
        job.imports = try prepared.toOwnedSlice(self.allocator);
        job.import_wires = try wires.toOwnedSlice(self.allocator);
        return job;
    }

    /// Queues `job`, replacing a queued write to the same slot. False when
    /// the queue is full or closed.
    fn enqueue(self: *Coordinator, job: *Job) bool {
        var replaced: ?*Job = null;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.quit) return false;
            if (job.kind == .write) for (self.pending.items) |*queued| {
                if (queued.*.kind == .write and queued.*.slot.eql(job.slot)) {
                    replaced = queued.*;
                    queued.* = job;
                    break;
                }
            };
            if (replaced == null) {
                if (self.pending.items.len >= queue_capacity) return false;
                // Room for its answer too, so the drafts thread never drops one.
                self.done.ensureTotalCapacity(self.allocator, self.done.items.len + self.pending.items.len + 2) catch return false;
                self.pending.append(self.allocator, job) catch return false;
            }
            self.condition.signal(self.io);
        }
        if (replaced) |old| {
            if (old.reply) |reply| reply.sendWrite(.superseded);
            old.destroy(self.allocator);
        }
        return true;
    }

    fn run(self: *Coordinator) void {
        while (true) {
            const job = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                while (self.pending.items.len == 0 and !self.quit) self.condition.waitUncancelable(self.io, &self.mutex);
                // Quitting leaves what is still queued to `shutdown`.
                if (self.quit) return;
                self.busy = true;
                break :blk self.pending.orderedRemove(0);
            };
            self.perform(job);
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.busy = false;
                // `enqueue` reserved the room.
                self.done.appendAssumeCapacity(job);
                self.condition.broadcast(self.io);
            }
            self.host.wake_fn(self.host.context) catch {};
        }
    }

    fn perform(self: *Coordinator, job: *Job) void {
        const store = &self.store.?;
        switch (job.kind) {
            .read => {
                var arena: std.heap.ArenaAllocator = .init(self.allocator);
                defer arena.deinit();
                job.response = encodeRead(self.allocator, job.reply.?.request_id, store.read(arena.allocator(), job.slot)) catch null;
            },
            .write => job.outcome = if (job.bytes) |bytes| switch (store.write(job.slot, bytes)) {
                .saved => .saved,
                .too_large => .too_large,
                .quota_exceeded => .quota_exceeded,
                .unavailable => .unavailable,
                .failed => .failed,
            } else switch (store.remove(job.slot)) {
                .removed => .removed,
                .unavailable => .unavailable,
                .failed => .failed,
            },
            .import => for (job.imports, job.import_outcomes) |item, *outcome| {
                outcome.* = legacy.import(store, item);
            },
        }
    }

    fn encodeRead(allocator: std.mem.Allocator, request_id: u64, result: drafts.store.Read) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const writer = &out.writer;
        try writer.print("{{\"requestId\":\"{d}\",\"state\":\"{s}\",\"value\":", .{ request_id, switch (result) {
            .missing => "missing",
            .unavailable => "unavailable",
            .value => "ready",
        } });
        switch (result) {
            .value => |value| {
                var stream: std.json.Stringify = .{ .writer = writer, .options = .{} };
                try format.writeValue(.camel, &stream, value, false);
            },
            .missing, .unavailable => try writer.writeAll("null"),
        }
        try writer.writeByte('}');
        return out.toOwnedSlice();
    }

    /// Answers finished requests and records what they changed. Main thread.
    pub fn drain(self: *Coordinator) void {
        const finished = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            // The list keeps the room `enqueue` reserved for later answers;
            // without memory to copy them out, the next wake tries again.
            const copy = self.allocator.dupe(*Job, self.done.items) catch return;
            self.done.clearRetainingCapacity();
            break :blk copy;
        };
        defer self.allocator.free(finished);
        for (finished) |job| {
            self.settle(job);
            job.destroy(self.allocator);
        }
    }

    fn settle(self: *Coordinator, job: *Job) void {
        switch (job.kind) {
            .read => if (job.reply) |reply| {
                if (job.response) |json| reply.sendRaw(json) else sendRead(&reply, "unavailable");
            },
            .write => {
                switch (job.outcome) {
                    .saved => self.noteSaved(job),
                    .removed => self.noteRemoved(job.slot),
                    else => {},
                }
                if (job.reply) |reply| reply.sendWrite(job.outcome);
            },
            .import => {
                // Invalid items were dropped before the store saw them; the
                // answer keeps the request's order.
                var out: std.Io.Writer.Allocating = .init(self.allocator);
                defer out.deinit();
                const reply = job.reply.?;
                self.answerImport(job, &out.writer) catch {
                    reply.fail();
                    return;
                };
                reply.sendRaw(out.written());
            },
        }
    }

    fn answerImport(self: *Coordinator, job: *Job, writer: *std.Io.Writer) !void {
        try writer.print("{{\"requestId\":\"{d}\",\"outcomes\":[", .{job.reply.?.request_id});
        for (job.imports, job.import_wires, job.import_outcomes, 0..) |item, wire, outcome, index| {
            if (index != 0) try writer.writeByte(',');
            try writer.print("{{\"operationId\":\"{s}\",\"outcome\":\"{s}\"}}", .{ item.operation, @tagName(outcome) });
            if (outcome == .imported) {
                const copy = try self.allocator.dupe(u8, wire);
                if (try self.replaceHandoff(item.operation, copy)) |old| self.allocator.free(old);
            }
        }
        try writer.writeAll("]}");
    }

    fn replaceHandoff(self: *Coordinator, operation: format.OperationId, wire: []u8) !?[]u8 {
        const entry = self.handoffs.getOrPut(self.allocator, operation) catch |err| {
            self.allocator.free(wire);
            return err;
        };
        const old = if (entry.found_existing) entry.value_ptr.* else null;
        entry.value_ptr.* = wire;
        return old;
    }

    fn noteSaved(self: *Coordinator, job: *Job) void {
        switch (job.slot) {
            .task => |id| self.tasks.put(self.allocator, id, {}) catch {},
            .new => |key| switch (key) {
                .handoff => {},
                else => self.projects.put(self.allocator, projectId(key), {}) catch {},
            },
            .handoff => |operation| if (job.record_wire) |wire| {
                job.record_wire = null;
                if (self.replaceHandoff(operation, wire) catch null) |old| self.allocator.free(old);
            },
        }
    }

    fn noteRemoved(self: *Coordinator, slot: format.Slot) void {
        switch (slot) {
            .task => |id| _ = self.tasks.swapRemove(id),
            .new => |key| switch (key) {
                .handoff => {},
                else => _ = self.projects.swapRemove(projectId(key)),
            },
            .handoff => |operation| if (self.handoffs.fetchSwapRemove(operation)) |entry| self.allocator.free(entry.value),
        }
    }

    /// Stops taking requests, gives queued writes `wait_ms` to land,
    /// answers everything still open and joins the thread. Main thread.
    pub fn shutdown(self: *Coordinator, wait_ms: i64) void {
        self.stopping = true;
        if (self.thread) |thread| {
            const began = std.Io.Timestamp.now(self.io, .awake);
            while (true) {
                const idle = blk: {
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);
                    break :blk self.pending.items.len == 0 and !self.busy;
                };
                if (idle or began.durationTo(.now(self.io, .awake)).toMilliseconds() >= wait_ms) break;
                self.io.sleep(.fromMilliseconds(5), .awake) catch break;
            }
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.quit = true;
                self.condition.broadcast(self.io);
            }
            // A write already underway finishes; the rest stay queued.
            thread.join();
            self.thread = null;
        }
        self.drain();
        for (self.pending.items) |job| {
            if (job.reply) |reply| switch (job.kind) {
                .write => reply.sendWrite(.unavailable),
                .read => sendRead(&reply, "unavailable"),
                .import => reply.fail(),
            };
            job.destroy(self.allocator);
        }
        self.pending.deinit(self.allocator);
        self.pending = .empty;
        self.done.deinit(self.allocator);
        self.done = .empty;
    }

    pub fn deinit(self: *Coordinator) void {
        std.debug.assert(self.thread == null);
        if (self.store) |*store| store.deinit();
        self.store = null;
        self.clearIndex();
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const fs_engine = @import("metawork_fs_engine");

const test_identity = "00112233445566778899aabbccddeeff".*;
const test_op = "0123456789abcdef0123456789abcdef".*;

const test_directory = data_directories.Directory.drafts.name();

fn openTestStore(files: fs.Files, data_root: std.Io.Dir) drafts.Store {
    return drafts.Store.open(testing.allocator, testing.io, files, files.ensureDir(testing.io, data_root, test_directory, null), test_identity, null);
}

const Fixture = struct {
    tmp: testing.TmpDir,
    engine: fs_engine.Engine,

    fn init(self: *Fixture) void {
        self.tmp = testing.tmpDir(.{});
        self.engine.init(testing.io);
    }

    fn deinit(self: *Fixture) void {
        self.engine.deinit();
        self.tmp.cleanup();
    }

    fn open(self: *Fixture) drafts.Store {
        return openTestStore(self.engine.files(0), self.tmp.dir);
    }

    fn writeRaw(self: *Fixture, name: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, test_directory ++ "/" ++ test_identity);
        var dir = try self.tmp.dir.openDir(testing.io, test_directory ++ "/" ++ test_identity, .{});
        defer dir.close(testing.io);
        try dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
    }

    fn count(self: *Fixture, suffix: []const u8) !usize {
        var dir = try self.tmp.dir.openDir(testing.io, test_directory ++ "/" ++ test_identity, .{ .iterate = true });
        defer dir.close(testing.io);
        var it = dir.iterate();
        var n: usize = 0;
        while (try it.next(testing.io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, suffix)) n += 1;
        }
        return n;
    }
};

fn encoded(value: format.Value) ![]u8 {
    return format.encodeFile(testing.allocator, value);
}

const sample_record: format.HandoffRecord = .{
    .source = .{ .account = "a" ** 64, .referenced = "T-1", .canonical = "T-1" },
    .title = "Review",
    .aliases = &.{"T-1"},
    .model = null,
    .pending_workspace = null,
};

test "drafts store: slots survive a reopen and list by kind" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    {
        var store = fixture.open();
        defer store.deinit();
        try testing.expect(store.available());
        for ([_]struct { format.Slot, format.Value }{
            .{ .{ .task = 7 }, .{ .task = .{ .text = .{ .text = "seven" } } } },
            .{ .{ .new = .unscoped }, .{ .new = .{ .directory = .project_default, .draft = .{ .text = .{ .text = "u" } } } } },
            .{ .{ .new = .{ .workspace = 3 } }, .{ .new = .{ .directory = .{ .explicit = null }, .draft = .{ .text = .{ .text = "" } } } } },
            .{ .{ .handoff = test_op }, .{ .handoff = sample_record } },
            .{ .{ .new = .{ .handoff = test_op } }, .{ .new = .{ .directory = .project_default, .draft = .{ .text = .{ .text = "h" } }, .original_message = .{ .quote = "> q", .included = false } } } },
        }) |case| {
            const bytes = try encoded(case[1]);
            defer testing.allocator.free(bytes);
            try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(case[0], bytes));
        }
    }
    var store = fixture.open();
    defer store.deinit();
    var listing = try store.list();
    defer listing.deinit();
    try testing.expectEqualSlices(u64, &.{7}, listing.tasks);
    try testing.expectEqual(@as(usize, 2), listing.projects.len);
    try testing.expectEqual(@as(usize, 1), listing.handoffs.len);
    try testing.expectEqualStrings("Review", listing.handoffs[0].record.title.?);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const read = store.read(arena.allocator(), .{ .task = 7 });
    try testing.expectEqualStrings("seven", read.value.task.text.text);
    try testing.expect(store.read(arena.allocator(), .{ .task = 8 }) == .missing);
}

test "drafts store: an undecodable file is set aside and reads as missing" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.writeRaw("task-4.json", "{\"schema\":1,\"draft\":{\"kind\":\"text\"}}");
    try fixture.writeRaw("handoff-" ++ test_op ++ ".json", "not json");
    try fixture.writeRaw("notes.json", "{}");
    var store = fixture.open();
    defer store.deinit();
    var listing = try store.list();
    defer listing.deinit();
    try testing.expectEqual(@as(usize, 0), listing.handoffs.len);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(store.read(arena.allocator(), .{ .task = 4 }) == .missing);
    try testing.expectEqual(@as(usize, 2), try fixture.count(".quarantine"));
    // A file the store does not name is left alone.
    try testing.expectEqual(@as(usize, 1), try fixture.count("notes.json"));
    // The slot is free again for a new draft.
    const bytes = try encoded(.{ .task = .{ .text = .{ .text = "again" } } });
    defer testing.allocator.free(bytes);
    try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .task = 4 }, bytes));
}

test "drafts store: limits refuse new writes and keep what is stored" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    var store = fixture.open();
    defer store.deinit();
    const big = try testing.allocator.alloc(u8, format.max_file_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try testing.expectEqual(drafts.store.WriteOutcome.too_large, store.write(.{ .task = 1 }, big));
    const record = try encoded(.{ .handoff = sample_record });
    defer testing.allocator.free(record);
    var buffer: [32]u8 = undefined;
    for (0..format.max_handoffs) |index| {
        const operation = std.fmt.bufPrint(&buffer, "{x:0>32}", .{index}) catch unreachable;
        try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .handoff = operation[0..32].* }, record));
    }
    try testing.expectEqual(drafts.store.WriteOutcome.quota_exceeded, store.write(.{ .handoff = "ffffffffffffffffffffffffffffffff".* }, record));
    // Rewriting a record already there is not a new one.
    try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .handoff = ("0" ** 32).* }, record));
    try testing.expectEqual(drafts.store.RemoveOutcome.removed, store.remove(.{ .handoff = ("0" ** 32).* }));
    try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .handoff = "ffffffffffffffffffffffffffffffff".* }, record));
    store.total_bytes = format.max_store_bytes - 1;
    try testing.expectEqual(drafts.store.WriteOutcome.quota_exceeded, store.write(.{ .task = 2 }, record));
}

test "drafts store: prune removes drafts the history no longer reaches" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    var store = fixture.open();
    defer store.deinit();
    const text = try encoded(.{ .task = .{ .text = .{ .text = "t" } } });
    defer testing.allocator.free(text);
    const new = try encoded(.{ .new = .{ .directory = .project_default, .draft = .{ .text = .{ .text = "n" } } } });
    defer testing.allocator.free(new);
    const record = try encoded(.{ .handoff = sample_record });
    defer testing.allocator.free(record);
    for ([_]u64{ 1, 2, 3 }) |id| try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .task = id }, text));
    try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .new = .unscoped }, new));
    try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .new = .{ .workspace = 5 } }, new));
    try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .new = .{ .workspace = 6 } }, new));
    try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .new = .{ .handoff = test_op } }, new));
    try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .new = .{ .handoff = ("1" ** 32).* } }, new));
    try testing.expectEqual(drafts.store.WriteOutcome.saved, store.write(.{ .handoff = test_op }, record));
    try testing.expectEqual(@as(usize, 3), store.prune(.{ .tasks = &.{ 1, 3 }, .workspaces = &.{5} }));
    try testing.expect(!store.contains(.{ .task = 2 }));
    try testing.expect(store.contains(.{ .task = 3 }));
    try testing.expect(!store.contains(.{ .new = .{ .workspace = 6 } }));
    try testing.expect(store.contains(.{ .new = .unscoped }));
    try testing.expect(store.contains(.{ .new = .{ .handoff = test_op } }));
    try testing.expect(!store.contains(.{ .new = .{ .handoff = ("1" ** 32).* } }));
}

test "drafts store: a set-aside copy stays as long as its Task, however many there are" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    const ids = [_]u64{ 1, 1, 1, 1, 1, 2 };
    for (ids) |id| {
        var name: [16]u8 = undefined;
        try fixture.writeRaw(try std.fmt.bufPrint(&name, "task-{d}.json", .{id}), "not json");
        var store = fixture.open();
        defer store.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expect(store.read(arena.allocator(), .{ .task = id }) == .missing);
    }
    try fixture.writeRaw(".notes.0123456789abcdef.quarantine", "theirs");
    var store = fixture.open();
    defer store.deinit();
    _ = store.prune(.{ .tasks = &.{ 1, 2 }, .workspaces = &.{} });
    try testing.expectEqual(ids.len + 1, try fixture.count(".quarantine"));
    _ = store.prune(.{ .tasks = &.{1}, .workspaces = &.{} });
    try testing.expectEqual(ids.len, try fixture.count(".quarantine"));
    _ = store.prune(.{ .tasks = &.{}, .workspaces = &.{} });
    try testing.expectEqual(@as(usize, 1), try fixture.count(".quarantine"));
}

test "drafts store: another history's directory is neither read nor touched" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, test_directory ++ "/ffffffffffffffffffffffffffffffff");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = test_directory ++ "/ffffffffffffffffffffffffffffffff/task-1.json", .data = "x" });
    var store = fixture.open();
    defer store.deinit();
    try testing.expect(!store.contains(.{ .task = 1 }));
    _ = store.prune(.{ .tasks = &.{}, .workspaces = &.{} });
    const kept = try fixture.tmp.dir.readFileAlloc(testing.io, test_directory ++ "/ffffffffffffffffffffffffffffffff/task-1.json", testing.allocator, .limited(16));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("x", kept);
}

test "drafts store: an unusable directory leaves the store unavailable" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = test_directory, .data = "" });
    var store = fixture.open();
    defer store.deinit();
    try testing.expect(!store.available());
    try testing.expectEqual(drafts.store.WriteOutcome.unavailable, store.write(.{ .task = 1 }, "{}"));
}

test "legacy handoff import fills only what the store does not have" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var engine: fs_engine.Engine = undefined;
    engine.init(testing.io);
    defer engine.deinit();
    var store = openTestStore(engine.files(0), tmp.dir);
    defer store.deinit();
    const item: legacy.Item = .{
        .operation = test_op,
        .record = .{ .source = .{ .account = "b" ** 64, .referenced = "T-2", .canonical = "T-2" }, .title = null, .aliases = &.{"T-2"}, .model = null, .pending_workspace = 4 },
        .content = .{ .directory = .project_default, .draft = .{ .text = .{ .text = "old" } }, .original_message = .{ .quote = "> q", .included = true } },
    };
    const prepared = (try legacy.prepare(testing.allocator, item)).?;
    defer {
        testing.allocator.free(prepared.record);
        if (prepared.content) |bytes| testing.allocator.free(bytes);
    }
    try testing.expectEqual(legacy.Outcome.imported, legacy.import(&store, prepared));
    try testing.expectEqual(legacy.Outcome.present, legacy.import(&store, prepared));
    try testing.expect(store.contains(.{ .new = .{ .handoff = test_op } }));
    var invalid = item;
    invalid.record.source.account = "short";
    try testing.expect((try legacy.prepare(testing.allocator, invalid)) == null);
    var quoting = item;
    quoting.operation = "ffffffffffffffffffffffffffffffff".*;
    quoting.content.?.original_message = .{ .quote = "\xff", .included = false };
    try testing.expect((try legacy.prepare(testing.allocator, quoting)) == null);
}

const CoordinatorFixture = struct {
    tmp: testing.TmpDir,
    engine: fs_engine.Engine,
    coordinator: Coordinator,
    test_identity: ?format.StoreIdentity = test_identity,
    known_tasks: []const u64 = &.{ 1, 2 },
    answers: std.ArrayList([]u8) = .empty,
    wakes: std.atomic.Value(u32) = .init(0),

    fn init(self: *CoordinatorFixture) void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .engine = undefined, .coordinator = undefined };
        self.engine.init(testing.io);
        self.coordinator = .{
            .allocator = testing.allocator,
            .io = testing.io,
            .host = .{ .context = self, .wake_fn = wake, .on_main_thread_fn = mainThread },
            .history = .{ .context = self, .identity_fn = currentIdentity, .task_exists_fn = taskExists, .workspace_exists_fn = workspaceExists },
            .log_sink = null,
        };
    }

    fn deinit(self: *CoordinatorFixture) void {
        self.coordinator.shutdown(shutdown_ms);
        self.coordinator.deinit();
        for (self.answers.items) |answer| testing.allocator.free(answer);
        self.answers.deinit(testing.allocator);
        self.engine.deinit();
        self.tmp.cleanup();
    }

    fn start(self: *CoordinatorFixture, live: ?drafts.store.Store.Live) void {
        const root = self.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator) catch unreachable;
        defer testing.allocator.free(root);
        const directory = data_directories.path(testing.allocator, root, .drafts) catch unreachable;
        defer testing.allocator.free(directory);
        self.coordinator.start(self.engine.files(1), directory, live);
    }

    fn wake(context: ?*anyopaque) anyerror!void {
        const self: *CoordinatorFixture = @ptrCast(@alignCast(context.?));
        _ = self.wakes.fetchAdd(1, .release);
    }
    fn mainThread(_: ?*anyopaque) bool {
        return true;
    }
    fn currentIdentity(context: *anyopaque) ?format.StoreIdentity {
        const self: *CoordinatorFixture = @ptrCast(@alignCast(context));
        return self.test_identity;
    }
    fn taskExists(context: *anyopaque, id: u64) bool {
        const self: *CoordinatorFixture = @ptrCast(@alignCast(context));
        return std.mem.indexOfScalar(u64, self.known_tasks, id) != null;
    }
    fn workspaceExists(_: *anyopaque, id: u64) bool {
        return id == 5;
    }

    fn responder(self: *CoordinatorFixture) native_sdk.bridge.AsyncResponder {
        return .{ .context = self, .source = .{}, .respond_fn = respond };
    }
    fn respond(context: *anyopaque, _: native_sdk.bridge.Source, response: []const u8) anyerror!void {
        const self: *CoordinatorFixture = @ptrCast(@alignCast(context));
        try self.answers.append(testing.allocator, try testing.allocator.dupe(u8, response));
    }

    /// Drains until `count` answers arrived.
    fn await(self: *CoordinatorFixture, count: usize) !void {
        var tries: usize = 0;
        while (self.answers.items.len < count) : (tries += 1) {
            if (tries > 2000) return error.Timeout;
            self.coordinator.drain();
            if (self.answers.items.len >= count) break;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
    }

    fn last(self: *CoordinatorFixture) []const u8 {
        return self.answers.items[self.answers.items.len - 1];
    }
};

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "drafts coordinator writes, reads and lists through its own thread" {
    var fixture: CoordinatorFixture = undefined;
    fixture.init();
    defer fixture.deinit();
    fixture.start(null);
    try testing.expect(fixture.coordinator.available());
    const r = fixture.responder();
    try testing.expect(fixture.coordinator.write(r, "w1", 1, .{ .task = 1 }, .{ .task = .{ .text = .{ .text = "hello" } } }));
    try fixture.await(1);
    try testing.expect(contains(fixture.last(), "{\"requestId\":\"1\",\"outcome\":\"saved\"}"));
    try testing.expect(fixture.coordinator.read(r, "r1", 2, .{ .task = 1 }));
    try fixture.await(2);
    try testing.expect(contains(fixture.last(), "{\"requestId\":\"2\",\"state\":\"ready\",\"value\":{\"draft\":{\"kind\":\"text\",\"text\":\"hello\",\"quotes\":[],\"attachmentsReloadRequired\":false}}}"));
    try testing.expect(fixture.coordinator.write(r, "w2", 3, .{ .handoff = test_op }, .{ .handoff = sample_record }));
    try fixture.await(3);
    var buffer: [4096]u8 = undefined;
    const described = try fixture.coordinator.describe(&buffer);
    try testing.expect(contains(described, "\"available\":true,\"store\":\"" ++ test_identity ++ "\",\"tasks\":[\"1\"],\"projects\":[]"));
    try testing.expect(contains(described, "{\"operationId\":\"" ++ test_op ++ "\",\"source\":{\"account\":\""));
    // A Task the history does not have takes no draft.
    try testing.expect(fixture.coordinator.write(r, "w3", 4, .{ .task = 9 }, .{ .task = .{ .text = .{ .text = "x" } } }));
    try testing.expect(contains(fixture.last(), "\"outcome\":\"unavailable\""));
    // Removing it is answered and forgotten.
    try testing.expect(fixture.coordinator.write(r, "w4", 5, .{ .task = 1 }, null));
    try fixture.await(5);
    try testing.expect(contains(fixture.last(), "\"outcome\":\"removed\""));
    const after = try fixture.coordinator.describe(&buffer);
    try testing.expect(contains(after, "\"tasks\":[]"));
}

test "drafts coordinator replaces a queued write to the same slot" {
    var fixture: CoordinatorFixture = undefined;
    fixture.init();
    defer fixture.deinit();
    // No thread yet: both writes stay queued.
    const r = fixture.responder();
    for ([_][]const u8{ "a", "b" }, 1..) |text, request| {
        const job = try testing.allocator.create(Job);
        job.* = .{ .kind = .write, .slot = .{ .task = 2 }, .reply = Reply.init(r, text, request), .bytes = try format.encodeFile(testing.allocator, .{ .task = .{ .text = .{ .text = text } } }) };
        try testing.expect(fixture.coordinator.enqueue(job));
    }
    try testing.expectEqual(@as(usize, 1), fixture.coordinator.pending.items.len);
    try testing.expectEqual(@as(usize, 1), fixture.answers.items.len);
    try testing.expect(contains(fixture.last(), "{\"requestId\":\"1\",\"outcome\":\"superseded\"}"));
    try testing.expect(contains(fixture.coordinator.pending.items[0].bytes.?, "\"text\":\"b\""));
    // A read is never merged into a write.
    const read_job = try testing.allocator.create(Job);
    read_job.* = .{ .kind = .read, .slot = .{ .task = 2 }, .reply = Reply.init(r, "r", 3) };
    try testing.expect(fixture.coordinator.enqueue(read_job));
    try testing.expectEqual(@as(usize, 2), fixture.coordinator.pending.items.len);
    // Quitting answers what never ran.
    fixture.coordinator.shutdown(0);
    try testing.expectEqual(@as(usize, 3), fixture.answers.items.len);
}

test "drafts coordinator stays unavailable without a readable history" {
    var fixture: CoordinatorFixture = undefined;
    fixture.init();
    defer fixture.deinit();
    fixture.test_identity = null;
    fixture.start(null);
    try testing.expect(!fixture.coordinator.available());
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings("{\"available\":false,\"store\":null,\"tasks\":[],\"projects\":[],\"handoffs\":[]}", try fixture.coordinator.describe(&buffer));
    const r = fixture.responder();
    try testing.expect(fixture.coordinator.read(r, "r", 1, .{ .task = 1 }));
    try testing.expect(contains(fixture.last(), "\"state\":\"unavailable\""));
    try testing.expect(fixture.coordinator.write(r, "w", 2, .{ .task = 1 }, .{ .task = .{ .text = .{ .text = "x" } } }));
    try testing.expect(contains(fixture.last(), "\"outcome\":\"unavailable\""));
}

test "drafts coordinator removes a deleted Task's draft and prunes at start" {
    var fixture: CoordinatorFixture = undefined;
    fixture.init();
    defer fixture.deinit();
    fixture.start(null);
    const r = fixture.responder();
    for ([_]u64{ 1, 2 }) |id| {
        try testing.expect(fixture.coordinator.write(r, "w", id, .{ .task = id }, .{ .task = .{ .text = .{ .text = "t" } } }));
    }
    try fixture.await(2);
    fixture.coordinator.removeTask(1);
    var tries: usize = 0;
    while (fixture.coordinator.tasks.contains(1)) : (tries += 1) {
        if (tries > 2000) return error.Timeout;
        fixture.coordinator.drain();
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    fixture.coordinator.shutdown(shutdown_ms);
    fixture.coordinator.deinit();
    // The next launch's history no longer has Task 2 either.
    fixture.coordinator = .{
        .allocator = testing.allocator,
        .io = testing.io,
        .host = .{ .context = &fixture, .wake_fn = CoordinatorFixture.wake, .on_main_thread_fn = CoordinatorFixture.mainThread },
        .history = .{ .context = &fixture, .identity_fn = CoordinatorFixture.currentIdentity, .task_exists_fn = CoordinatorFixture.taskExists, .workspace_exists_fn = CoordinatorFixture.workspaceExists },
        .log_sink = null,
    };
    fixture.start(.{ .tasks = &.{1}, .workspaces = &.{} });
    var buffer: [256]u8 = undefined;
    try testing.expect(contains(try fixture.coordinator.describe(&buffer), "\"tasks\":[]"));
}

test "drafts coordinator imports old handoffs and lists them" {
    var fixture: CoordinatorFixture = undefined;
    fixture.init();
    defer fixture.deinit();
    fixture.start(null);
    const r = fixture.responder();
    const items = [_]legacy.Item{
        .{ .operation = test_op, .record = sample_record, .content = .{ .directory = .project_default, .draft = .{ .text = .{ .text = "old" } }, .original_message = null } },
        .{ .operation = "ffffffffffffffffffffffffffffffff".*, .record = .{ .source = .{ .account = "short", .referenced = "T", .canonical = "T" }, .title = null, .aliases = &.{}, .model = null, .pending_workspace = null }, .content = null },
    };
    try testing.expect(fixture.coordinator.importLegacy(r, "i", 7, &items));
    try fixture.await(1);
    // The item that is not valid is left out of the answer.
    try testing.expect(contains(fixture.last(), "{\"requestId\":\"7\",\"outcomes\":[{\"operationId\":\"" ++ test_op ++ "\",\"outcome\":\"imported\"}]}"));
    var buffer: [4096]u8 = undefined;
    try testing.expect(contains(try fixture.coordinator.describe(&buffer), &test_op));
}
