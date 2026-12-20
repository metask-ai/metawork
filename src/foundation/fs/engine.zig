//! The fs engine: durable atomic replacement, exclusive publication,
//! staged writes, durable directory-entry changes, temporary-file sweeping
//! and no-follow opens, on Windows and macOS. Only Application composes it;
//! owners receive the contract's Files port. Every operation runs on the
//! caller's thread with the caller's Io. Semantics: docs/filesystem.md.

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("metawork_fs_contract");
const Io = std.Io;

const platform = switch (builtin.os.tag) {
    .windows => @import("windows.zig"),
    .macos => @import("macos.zig"),
    else => @compileError("metawork_fs_engine supports Windows and macOS only"),
};

/// Step-boundary fault points exist in test builds and where the build sets
/// metawork_fs_options.fault_points, which only the fs fixture's engine
/// does; an application build never has them.
const fault_points = builtin.is_test or @import("metawork_fs_options").fault_points;

pub const max_clients = 32;
pub const max_locks = 64;
/// An Application-assigned client number. Foundation names no owner.
pub const Client = u8;

const op_count = @typeInfo(fs.Op).@"enum".fields.len;
const cause_count = @typeInfo(fs.Cause).@"enum".fields.len;
const temp_attempts = 4;

pub const ClientStats = struct {
    calls: [op_count]u32 = @splat(0),
    failures: [op_count][cause_count]u32 = @splat(@splat(0)),
    swept: u32 = 0,
    sweep_failed: u32 = 0,
    last_failure: ?fs.Diagnostic = null,
};

pub const Stats = struct {
    clients: [max_clients]ClientStats,
    /// Renames that fell back from FileRenameInformationEx (Windows).
    rename_fallbacks: u32,
    /// Directory locks held now; deinit releases any left.
    held_locks: u32,
};

const Counters = struct {
    calls: [op_count]std.atomic.Value(u32) = @splat(.init(0)),
    failures: [op_count][cause_count]std.atomic.Value(u32) = @splat(@splat(.init(0))),
    swept: std.atomic.Value(u32) = .init(0),
    sweep_failed: std.atomic.Value(u32) = .init(0),
    /// Packed Diagnostic plus one, so zero means none.
    last_failure: std.atomic.Value(u32) = .init(0),
};

const Slot = struct {
    engine: *Engine,
    counters: Counters = .{},
};

pub const Engine = struct {
    io: Io,
    closing: std.atomic.Value(bool) = .init(false),
    in_flight: std.atomic.Value(u32) = .init(0),
    rename_fallbacks: std.atomic.Value(u32) = .init(0),
    slots: [max_clients]Slot = undefined,
    lock_mutex: Io.Mutex = .init,
    locks: [max_locks]LockSlot = @splat(.{}),

    /// No allocation, thread or I/O. `io` serves only the engine's own
    /// waiting; operations use the caller's.
    pub fn init(self: *Engine, io: Io) void {
        self.* = .{ .io = io };
        for (&self.slots) |*slot| slot.* = .{ .engine = self };
    }

    pub fn files(self: *Engine, client: Client) fs.Files {
        std.debug.assert(client < max_clients);
        return .{ .context = &self.slots[client], .vtable = &vtable };
    }

    pub fn stats(self: *Engine) Stats {
        var result: Stats = .{ .clients = undefined, .rename_fallbacks = self.rename_fallbacks.load(.acquire), .held_locks = 0 };
        self.lock_mutex.lockUncancelable(self.io);
        for (&self.locks) |*held| result.held_locks += @intFromBool(held.used);
        self.lock_mutex.unlock(self.io);
        for (&self.slots, &result.clients) |*slot, *out| {
            out.* = .{};
            for (&slot.counters.calls, &out.calls) |*counter, *value| value.* = counter.load(.acquire);
            for (&slot.counters.failures, &out.failures) |*row, *values| {
                for (row, values) |*counter, *value| value.* = counter.load(.acquire);
            }
            out.swept = slot.counters.swept.load(.acquire);
            out.sweep_failed = slot.counters.sweep_failed.load(.acquire);
            out.last_failure = unpack(slot.counters.last_failure.load(.acquire));
        }
        return result;
    }

    /// Refuses new calls with `error.Closed`, then waits until the calls in
    /// flight leave. False when the deadline came first; the caller then
    /// leaves the engine alive until process exit.
    pub fn close(self: *Engine, deadline: Io.Clock.Timestamp) bool {
        self.closing.store(true, .release);
        while (true) {
            const count = self.in_flight.load(.acquire);
            if (count == 0) return true;
            if (Io.Clock.Timestamp.now(self.io, deadline.clock).compare(.gte, deadline)) return false;
            self.io.futexWaitTimeout(u32, &self.in_flight.raw, count, .{ .deadline = deadline }) catch {};
        }
    }

    /// Releases every lock still held, each unlocked explicitly before its
    /// file closes.
    pub fn deinit(self: *Engine) void {
        std.debug.assert(self.in_flight.load(.acquire) == 0);
        for (&self.locks) |*held| if (held.used) platform.unlockAndClose(held.handle);
        self.* = undefined;
    }

    fn admit(self: *Engine) fs.Error!void {
        _ = self.in_flight.fetchAdd(1, .acq_rel);
        if (self.closing.load(.acquire)) {
            self.leave();
            return error.Closed;
        }
    }

    fn leave(self: *Engine) void {
        if (self.in_flight.fetchSub(1, .acq_rel) == 1 and self.closing.load(.acquire))
            self.io.futexWake(u32, &self.in_flight.raw, std.math.maxInt(u32));
    }
};

fn pack(facts: fs.Diagnostic) u32 {
    return 1 + (@as(u32, @intFromEnum(facts.op)) |
        @as(u32, @intFromEnum(facts.step)) << 8 |
        @as(u32, @intFromEnum(facts.cause)) << 16 |
        @as(u32, @intFromEnum(facts.change)) << 24);
}

fn unpack(value: u32) ?fs.Diagnostic {
    if (value == 0) return null;
    const raw = value - 1;
    return .{
        .op = @enumFromInt(raw & 0xff),
        .step = @enumFromInt(raw >> 8 & 0xff),
        .cause = @enumFromInt(raw >> 16 & 0xff),
        .change = @enumFromInt(raw >> 24 & 0xff),
    };
}

/// One admitted call: where it is, and whether it has changed the
/// namespace. Every failure goes through `fail`, which records it.
const Call = struct {
    slot: *Slot,
    op: fs.Op,
    diagnostic: ?*fs.Diagnostic,
    step: fs.Step = .admit,
    changed: bool = false,

    fn begin(context: *anyopaque, op: fs.Op, diagnostic: ?*fs.Diagnostic) fs.Error!Call {
        const slot: *Slot = @ptrCast(@alignCast(context));
        var call: Call = .{ .slot = slot, .op = op, .diagnostic = diagnostic };
        _ = slot.counters.calls[@intFromEnum(op)].fetchAdd(1, .monotonic);
        slot.engine.admit() catch |err| return call.fail(err);
        return call;
    }

    fn end(self: *Call) void {
        self.slot.engine.leave();
    }

    /// Marks the next step. In tests, a planned failure here is recorded
    /// like any other, so callers only clean up and return it.
    fn at(self: *Call, step: fs.Step) fs.Error!void {
        self.step = step;
        if (fault_points) testing.reach(step) catch |err| return self.fail(err);
    }

    /// After a change, every failure leaves the outcome unknown.
    fn fail(self: *Call, err: fs.Error) fs.Error {
        return self.record(err, self.changed);
    }

    /// The outcome is unknown although this call changed nothing: the
    /// directory may be one an earlier call left before it was durable.
    fn failUnknown(self: *Call, err: fs.Error) fs.Error {
        return self.record(err, true);
    }

    /// The diagnostic keeps the step's own cause even when the call
    /// reports `OutcomeUnknown`.
    fn record(self: *Call, err: fs.Error, unknown: bool) fs.Error {
        const final: fs.Error = if (unknown) error.OutcomeUnknown else err;
        const facts: fs.Diagnostic = .{
            .op = self.op,
            .step = self.step,
            .cause = fs.causeOf(err),
            .change = if (final == error.OutcomeUnknown) .unknown else .unchanged,
        };
        if (self.diagnostic) |out| out.* = facts;
        _ = self.slot.counters.failures[@intFromEnum(self.op)][@intFromEnum(facts.cause)].fetchAdd(1, .monotonic);
        self.slot.counters.last_failure.store(pack(facts), .release);
        return final;
    }

    fn name(self: *Call, text: []const u8) fs.Error!void {
        try self.at(.validate);
        if (fs.validateName(text) != null) return self.fail(error.InvalidName);
    }
};

fn privateFile() Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
}

fn mapStd(err: anyerror) fs.Error {
    return switch (err) {
        error.FileNotFound => error.NotFound,
        error.PathAlreadyExists => error.AlreadyExists,
        error.IsDir, error.NotDir, error.SymLinkLoop => error.WrongKind,
        error.DirNotEmpty => error.NotEmpty,
        error.FileBusy, error.DeviceBusy, error.AntivirusInterference => error.InUse,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.AccessDenied,
        error.NoSpaceLeft, error.DiskQuota => error.NoSpace,
        error.CrossDevice => error.CrossDevice,
        error.NameTooLong, error.BadPathName => error.InvalidName,
        error.Canceled => error.Cancelled,
        else => error.Failed,
    };
}

fn newStaged(call: *Call, io: Io, dir: Io.Dir, prefix: fs.Prefix) fs.Error!fs.Staged {
    try call.at(.create_temp);
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        var nonce: [fs.nonce_bytes]u8 = undefined;
        std.Io.randomSecure(io, &nonce) catch return call.fail(error.Failed);
        const name = fs.tempName(prefix, nonce);
        const file = dir.createFile(io, name.slice(), .{ .exclusive = true, .permissions = privateFile() }) catch |err| {
            if (err == error.PathAlreadyExists and attempt + 1 < temp_attempts) continue;
            return call.fail(mapStd(err));
        };
        return .{ .file = file, .dir = dir, .name = name };
    }
}

fn dropStaged(io: Io, staged: *fs.Staged, open: bool) void {
    if (open) staged.file.close(io);
    staged.dir.deleteFile(io, staged.name.slice()) catch {};
}

/// Flushes, closes and renames a staged file into `name`, then makes the
/// rename durable. Consumes the staged file.
fn publish(call: *Call, io: Io, staged: *fs.Staged, name: []const u8, mode: fs.Mode) fs.Error!void {
    call.at(.flush) catch |err| {
        dropStaged(io, staged, true);
        return err;
    };
    platform.flushFile(io, staged.file) catch |err| {
        dropStaged(io, staged, true);
        return call.fail(err);
    };
    staged.file.close(io);
    try renameDurably(call, io, staged.dir, staged.name.slice(), staged.dir, name, mode, staged);
}

/// The change, then its durability. `staged` is removed when the rename
/// definitely did not happen.
fn renameDurably(call: *Call, io: Io, from_dir: Io.Dir, from: []const u8, to_dir: Io.Dir, to: []const u8, mode: fs.Mode, staged: ?*fs.Staged) fs.Error!void {
    call.at(.rename) catch |err| {
        if (staged) |value| dropStaged(io, value, false);
        return err;
    };
    var renamed = platform.rename(io, from_dir, from, to_dir, to, mode) catch |err| {
        if (err != error.OutcomeUnknown) if (staged) |value| dropStaged(io, value, false);
        return call.fail(err);
    };
    call.changed = true;
    if (renamed.fallback) _ = call.slot.engine.rename_fallbacks.fetchAdd(1, .monotonic);
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    call.at(.sync_parent) catch |err| {
        platform.releaseRename(&renamed);
        return err;
    };
    platform.settleRename(io, &renamed, from_dir, to_dir) catch |err| return call.fail(err);
}

fn replaceOrCreate(context: *anyopaque, io: Io, dir: Io.Dir, name: []const u8, prefix: fs.Prefix, bytes: []const u8, diagnostic: ?*fs.Diagnostic, op: fs.Op) fs.Error!void {
    var call = try Call.begin(context, op, diagnostic);
    defer call.end();
    try call.name(name);
    var staged = try newStaged(&call, io, dir, prefix);
    call.at(.write) catch |err| {
        dropStaged(io, &staged, true);
        return err;
    };
    staged.file.writeStreamingAll(io, bytes) catch |err| {
        dropStaged(io, &staged, true);
        return call.fail(mapStd(err));
    };
    return publish(&call, io, &staged, name, if (op == .replace) .replace else .exclusive);
}

fn replace(context: *anyopaque, io: Io, dir: Io.Dir, name: []const u8, prefix: fs.Prefix, bytes: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!void {
    return replaceOrCreate(context, io, dir, name, prefix, bytes, diagnostic, .replace);
}

fn create(context: *anyopaque, io: Io, dir: Io.Dir, name: []const u8, prefix: fs.Prefix, bytes: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!void {
    return replaceOrCreate(context, io, dir, name, prefix, bytes, diagnostic, .create);
}

fn stage(context: *anyopaque, io: Io, dir: Io.Dir, prefix: fs.Prefix, diagnostic: ?*fs.Diagnostic) fs.Error!fs.Staged {
    var call = try Call.begin(context, .stage, diagnostic);
    defer call.end();
    return newStaged(&call, io, dir, prefix);
}

fn commit(context: *anyopaque, io: Io, staged: *fs.Staged, name: []const u8, mode: fs.Mode, diagnostic: ?*fs.Diagnostic) fs.Error!void {
    var call = Call.begin(context, .commit, diagnostic) catch |err| {
        dropStaged(io, staged, true);
        return err;
    };
    defer call.end();
    call.name(name) catch |err| {
        dropStaged(io, staged, true);
        return err;
    };
    return publish(&call, io, staged, name, mode);
}

/// Cleanup is never refused, even while the engine closes.
fn discard(context: *anyopaque, io: Io, staged: *fs.Staged) void {
    const slot: *Slot = @ptrCast(@alignCast(context));
    _ = slot.counters.calls[@intFromEnum(fs.Op.discard)].fetchAdd(1, .monotonic);
    dropStaged(io, staged, true);
}

fn move(context: *anyopaque, io: Io, from_dir: Io.Dir, from: []const u8, to_dir: Io.Dir, to: []const u8, mode: fs.Mode, diagnostic: ?*fs.Diagnostic) fs.Error!void {
    var call = try Call.begin(context, .move, diagnostic);
    defer call.end();
    try call.name(from);
    try call.name(to);
    try call.at(.preflight);
    platform.preflight(io, from_dir) catch |err| return call.fail(err);
    if (from_dir.handle != to_dir.handle) platform.preflight(io, to_dir) catch |err| return call.fail(err);
    return renameDurably(&call, io, from_dir, from, to_dir, to, mode, null);
}

fn ensureDir(context: *anyopaque, io: Io, parent: Io.Dir, name: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!Io.Dir {
    var call = try Call.begin(context, .ensure_dir, diagnostic);
    defer call.end();
    try call.name(name);
    try call.at(.preflight);
    platform.preflight(io, parent) catch |err| return call.fail(err);
    try call.at(.create_dir);
    var created = true;
    platform.createDir(io, parent, name) catch |err| switch (err) {
        error.AlreadyExists => created = false,
        else => return call.fail(err),
    };
    call.changed = created;
    // An existing directory may be what an earlier start created and then
    // crashed before making durable, so it is synced as well.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try call.at(.sync_parent);
    platform.syncParent(io, parent) catch |err| return call.failUnknown(err);
    try call.at(.open);
    return platform.openDir(io, parent, name, true) catch |err| call.fail(err);
}

fn remove(context: *anyopaque, io: Io, dir: Io.Dir, name: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!void {
    var call = try Call.begin(context, .remove, diagnostic);
    defer call.end();
    try call.name(name);
    try call.at(.delete);
    platform.deleteEntry(io, dir, name) catch |err| return call.fail(err);
    call.changed = true;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try call.at(.sync_parent);
    platform.syncParent(io, dir) catch |err| return call.fail(err);
}

fn flush(context: *anyopaque, io: Io, file: Io.File, diagnostic: ?*fs.Diagnostic) fs.Error!void {
    var call = try Call.begin(context, .flush, diagnostic);
    defer call.end();
    try call.at(.flush);
    platform.flushFile(io, file) catch |err| return call.fail(err);
}

fn sweep(context: *anyopaque, io: Io, dir: Io.Dir, prefix: fs.Prefix) fs.Sweep {
    var call = Call.begin(context, .sweep, null) catch return .{ .unreadable = true };
    defer call.end();
    var result: fs.Sweep = .{};
    const listing = dir.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false }) catch {
        result.unreadable = true;
        return result;
    };
    defer listing.close(io);
    var entries = listing.iterate();
    while (true) {
        const entry = (entries.next(io) catch {
            result.unreadable = true;
            break;
        }) orelse break;
        // Links and every Windows reparse point list as sym_link.
        if (entry.kind != .file or !fs.isTempName(prefix, entry.name)) continue;
        dir.deleteFile(io, entry.name) catch {
            result.failed += 1;
            continue;
        };
        result.removed += 1;
    }
    _ = call.slot.counters.swept.fetchAdd(result.removed, .monotonic);
    _ = call.slot.counters.sweep_failed.fetchAdd(result.failed, .monotonic);
    return result;
}

fn openFile(context: *anyopaque, io: Io, dir: Io.Dir, name: []const u8, options: fs.OpenFileOptions, diagnostic: ?*fs.Diagnostic) fs.Error!Io.File {
    var call = try Call.begin(context, .open_file, diagnostic);
    defer call.end();
    try call.name(name);
    try call.at(.open);
    return platform.openFile(io, dir, name, options.mode) catch |err| call.fail(err);
}

fn openDir(context: *anyopaque, io: Io, dir: Io.Dir, name: []const u8, options: fs.OpenDirOptions, diagnostic: ?*fs.Diagnostic) fs.Error!Io.Dir {
    var call = try Call.begin(context, .open_dir, diagnostic);
    defer call.end();
    try call.name(name);
    try call.at(.open);
    return platform.openDir(io, dir, name, options.iterate) catch |err| call.fail(err);
}

const LockSlot = struct {
    used: bool = false,
    generation: u32 = 0,
    identity: platform.Identity = undefined,
    handle: platform.LockHandle = undefined,
};

/// Opens the lock file, then, under the registry mutex, refuses a lock this
/// engine already holds before asking the system for it once.
fn lock(context: *anyopaque, io: Io, dir: Io.Dir, prefix: fs.Prefix, diagnostic: ?*fs.Diagnostic) fs.Error!fs.Lock {
    var call = try Call.begin(context, .lock, diagnostic);
    defer call.end();
    const name = fs.lockName(prefix);
    try call.at(.open);
    const opened = platform.openLock(io, dir, name.slice()) catch |err| return call.fail(err);
    call.at(.lock) catch |err| {
        platform.closeLock(opened.handle);
        return err;
    };
    const engine = call.slot.engine;
    engine.lock_mutex.lockUncancelable(engine.io);
    defer engine.lock_mutex.unlock(engine.io);
    var free: ?usize = null;
    for (&engine.locks, 0..) |*held, index| {
        if (!held.used) {
            if (free == null) free = index;
        } else if (std.mem.eql(u8, &held.identity, &opened.identity)) {
            platform.closeLock(opened.handle);
            return call.fail(error.HeldByThisProcess);
        }
    }
    const index = free orelse {
        platform.closeLock(opened.handle);
        return call.fail(error.Failed);
    };
    platform.tryLock(opened.handle) catch |err| {
        platform.closeLock(opened.handle);
        return call.fail(err);
    };
    const held = &engine.locks[index];
    held.* = .{ .used = true, .generation = held.generation +% 1, .identity = opened.identity, .handle = opened.handle };
    return .{ .slot = @intCast(index), .generation = held.generation };
}

/// Never refused, even while the engine closes. A stale token is ignored.
fn unlock(context: *anyopaque, io: Io, token: fs.Lock) void {
    _ = io;
    const slot: *Slot = @ptrCast(@alignCast(context));
    _ = slot.counters.calls[@intFromEnum(fs.Op.unlock)].fetchAdd(1, .monotonic);
    const engine = slot.engine;
    engine.lock_mutex.lockUncancelable(engine.io);
    defer engine.lock_mutex.unlock(engine.io);
    if (token.slot >= max_locks) return;
    const held = &engine.locks[token.slot];
    if (!held.used or held.generation != token.generation) return;
    platform.unlockAndClose(held.handle);
    held.used = false;
}

const vtable: fs.Files.VTable = .{
    .replace = replace,
    .create = create,
    .stage = stage,
    .commit = commit,
    .discard = discard,
    .move = move,
    .ensure_dir = ensureDir,
    .remove = remove,
    .flush = flush,
    .sweep = sweep,
    .open_file = openFile,
    .open_dir = openDir,
    .lock = lock,
    .unlock = unlock,
};

/// A per-thread plan that fails or observes one step boundary, present only
/// where `fault_points` is: test builds and the fs fixture.
pub const testing = if (fault_points) struct {
    pub const Action = union(enum) {
        fail: fs.Error,
        observe: *const fn (?*anyopaque) void,
    };
    pub const Plan = struct {
        step: fs.Step,
        /// Which arrival at `step` triggers, counting from one.
        hit: u32 = 1,
        action: Action,
        context: ?*anyopaque = null,
    };

    threadlocal var active: ?Plan = null;
    threadlocal var hits: u32 = 0;

    pub fn arm(plan: Plan) void {
        active = plan;
        hits = 0;
    }

    pub fn disarm() void {
        active = null;
    }

    fn reach(step: fs.Step) fs.Error!void {
        const plan = active orelse return;
        if (plan.step != step) return;
        hits += 1;
        if (hits != plan.hit) return;
        switch (plan.action) {
            .fail => |err| return err,
            .observe => |observe| observe(plan.context),
        }
    }
} else struct {};

test {
    _ = platform;
}

// Tests below run on every supported platform.

const t = std.testing;

const Fixture = struct {
    engine: Engine = undefined,
    tmp: t.TmpDir,

    fn init(self: *Fixture) void {
        self.engine.init(t.io);
    }

    fn files(self: *Fixture) fs.Files {
        return self.engine.files(0);
    }

    fn dir(self: *Fixture) Io.Dir {
        return self.tmp.dir;
    }

    fn deinit(self: *Fixture) void {
        testing.disarm();
        self.tmp.cleanup();
    }
};

fn fixture() Fixture {
    return .{ .tmp = t.tmpDir(.{ .iterate = true }) };
}

fn readAll(dir: Io.Dir, name: []const u8, buffer: []u8) ![]u8 {
    return dir.readFile(t.io, name, buffer);
}

fn expectContent(dir: Io.Dir, name: []const u8, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    try t.expectEqualStrings(expected, try readAll(dir, name, &buffer));
}

fn countTemps(dir: Io.Dir, prefix: fs.Prefix) !usize {
    const listing = try dir.openDir(t.io, ".", .{ .iterate = true });
    defer listing.close(t.io);
    var entries = listing.iterate();
    var count: usize = 0;
    while (try entries.next(t.io)) |entry| {
        if (fs.isTempName(prefix, entry.name)) count += 1;
    }
    return count;
}

/// Copies the regular files of `from` into `into`: the namespace as a crash
/// at this boundary would leave it, every earlier step being durable.
fn copyFiles(from: Io.Dir, into: Io.Dir) !void {
    const listing = try from.openDir(t.io, ".", .{ .iterate = true });
    defer listing.close(t.io);
    var entries = listing.iterate();
    var buffer: [256]u8 = undefined;
    while (try entries.next(t.io)) |entry| {
        if (entry.kind != .file) continue;
        const bytes = try from.readFile(t.io, entry.name, &buffer);
        try into.writeFile(t.io, .{ .sub_path = entry.name, .data = bytes });
    }
}

const Snapshot = struct {
    source: Io.Dir,
    target: Io.Dir,
    taken: bool = false,

    fn take(context: ?*anyopaque) void {
        const self: *Snapshot = @ptrCast(@alignCast(context.?));
        copyFiles(self.source, self.target) catch @panic("snapshot failed");
        self.taken = true;
    }
};

const replace_steps = [_]fs.Step{ .validate, .create_temp, .write, .flush, .rename, .sync_parent };
const prefix_p = fs.Prefix.init("p");

test "replace leaves complete old or new content when it stops at any step" {
    for (replace_steps) |step| {
        var fx = fixture();
        defer fx.deinit();
        fx.init();
        try fx.dir().writeFile(t.io, .{ .sub_path = "target", .data = "OLD" });
        try fx.dir().writeFile(t.io, .{ .sub_path = "other", .data = "keep" });
        try fx.dir().createDir(t.io, "snapshot", .default_dir);
        const snapshot_dir = try fx.dir().openDir(t.io, "snapshot", .{ .iterate = true });
        defer snapshot_dir.close(t.io);
        var snapshot: Snapshot = .{ .source = fx.dir(), .target = snapshot_dir };
        testing.arm(.{ .step = step, .action = .{ .observe = Snapshot.take }, .context = &snapshot });
        try fx.files().replace(t.io, fx.dir(), "target", prefix_p, "NEW", null);
        testing.disarm();
        try t.expect(snapshot.taken);
        // Restart after the crash: the owner sweeps its own temporary files.
        const swept = fx.files().sweep(t.io, snapshot_dir, prefix_p);
        try t.expect(!swept.unreadable and swept.failed == 0);
        try t.expectEqual(@as(usize, 0), try countTemps(snapshot_dir, prefix_p));
        var buffer: [16]u8 = undefined;
        const seen = try readAll(snapshot_dir, "target", &buffer);
        const before_rename = @intFromEnum(step) <= @intFromEnum(fs.Step.rename);
        try t.expectEqualStrings(if (before_rename) "OLD" else "NEW", seen);
        try expectContent(snapshot_dir, "other", "keep");
        try expectContent(fx.dir(), "target", "NEW");
        try t.expectEqual(@as(usize, 0), try countTemps(fx.dir(), prefix_p));
    }
}

test "replace failing at a step reports its cause and change, and cleans up" {
    for (replace_steps[1..]) |step| {
        var fx = fixture();
        defer fx.deinit();
        fx.init();
        try fx.dir().writeFile(t.io, .{ .sub_path = "target", .data = "OLD" });
        var diagnostic: fs.Diagnostic = undefined;
        testing.arm(.{ .step = step, .action = .{ .fail = error.Failed } });
        const result = fx.files().replace(t.io, fx.dir(), "target", prefix_p, "NEW", &diagnostic);
        testing.disarm();
        try t.expectEqual(step, diagnostic.step);
        try t.expectEqual(fs.Op.replace, diagnostic.op);
        // The step's own cause, also once the rename has happened.
        try t.expectEqual(fs.Cause.failed, diagnostic.cause);
        if (step == .sync_parent) {
            try t.expectError(error.OutcomeUnknown, result);
            try t.expectEqual(fs.Change.unknown, diagnostic.change);
            try expectContent(fx.dir(), "target", "NEW");
        } else {
            try t.expectError(error.Failed, result);
            try t.expectEqual(fs.Change.unchanged, diagnostic.change);
            try expectContent(fx.dir(), "target", "OLD");
        }
        try t.expectEqual(@as(usize, 0), try countTemps(fx.dir(), prefix_p));
        const recorded = fx.engine.stats().clients[0];
        try t.expectEqual(@as(u32, 1), recorded.calls[@intFromEnum(fs.Op.replace)]);
        try t.expectEqual(@as(u32, 1), recorded.failures[@intFromEnum(fs.Op.replace)][@intFromEnum(fs.Cause.failed)]);
        try t.expectEqual(diagnostic, recorded.last_failure.?);
    }
}

test "staged writes commit, discard and stop cleanly" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    var staged = try fx.files().stage(t.io, fx.dir(), prefix_p, null);
    try staged.file.writeStreamingAll(t.io, "first ");
    try staged.file.writeStreamingAll(t.io, "second");
    try fx.files().commit(t.io, &staged, "blob", .exclusive, null);
    try expectContent(fx.dir(), "blob", "first second");

    var dropped = try fx.files().stage(t.io, fx.dir(), prefix_p, null);
    try dropped.file.writeStreamingAll(t.io, "never");
    fx.files().discard(t.io, &dropped);
    try t.expectEqual(@as(usize, 0), try countTemps(fx.dir(), prefix_p));

    var occupied = try fx.files().stage(t.io, fx.dir(), prefix_p, null);
    try occupied.file.writeStreamingAll(t.io, "other");
    try t.expectError(error.AlreadyExists, fx.files().commit(t.io, &occupied, "blob", .exclusive, null));
    try expectContent(fx.dir(), "blob", "first second");
    try t.expectEqual(@as(usize, 0), try countTemps(fx.dir(), prefix_p));

    var bad = try fx.files().stage(t.io, fx.dir(), prefix_p, null);
    try t.expectError(error.InvalidName, fx.files().commit(t.io, &bad, "../escape", .replace, null));
    try t.expectEqual(@as(usize, 0), try countTemps(fx.dir(), prefix_p));
}

/// The kinds of entry that may already hold a name.
const Occupant = enum { file, empty_dir, full_dir, link };

/// Puts `occupant` at `name`; false when the platform cannot make a link here.
fn occupy(dir: Io.Dir, name: []const u8, occupant: Occupant) !bool {
    switch (occupant) {
        .file => try dir.writeFile(t.io, .{ .sub_path = name, .data = "occupant" }),
        .empty_dir => try dir.createDir(t.io, name, .default_dir),
        .full_dir => {
            try dir.createDir(t.io, name, .default_dir);
            const inner = try dir.openDir(t.io, name, .{});
            defer inner.close(t.io);
            try inner.writeFile(t.io, .{ .sub_path = "inside", .data = "x" });
        },
        .link => try makeLink(dir, name, true),
    }
    return true;
}

/// A link at `name` to `outside/` (a directory) or `outside.txt`. Windows
/// uses a junction for a directory, which needs no privilege.
fn makeLink(dir: Io.Dir, name: []const u8, to_directory: bool) !void {
    dir.createDir(t.io, "outside", .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
    dir.writeFile(t.io, .{ .sub_path = "outside.txt", .data = "outside" }) catch {};
    if (builtin.os.tag == .windows and to_directory) {
        var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const len = try dir.realPathFile(t.io, "outside", &path_buffer);
        return platform.testing.junction(t.io, dir, name, path_buffer[0..len]);
    }
    try dir.symLink(t.io, if (to_directory) "outside" else "outside.txt", name, .{ .is_directory = to_directory });
}

test "exclusive publication never replaces an occupied name" {
    for (std.enums.values(Occupant)) |occupant| {
        var fx = fixture();
        defer fx.deinit();
        fx.init();
        _ = try occupy(fx.dir(), "target", occupant);
        var diagnostic: fs.Diagnostic = undefined;
        try t.expectError(error.AlreadyExists, fx.files().create(t.io, fx.dir(), "target", prefix_p, "NEW", &diagnostic));
        try t.expectEqual(fs.Change.unchanged, diagnostic.change);
        try t.expectEqual(@as(usize, 0), try countTemps(fx.dir(), prefix_p));
        if (occupant == .file) try expectContent(fx.dir(), "target", "occupant");
        if (occupant == .link) try expectContent(fx.dir(), "outside.txt", "outside");
    }
}

test "exclusive move keeps both sides when the target is occupied" {
    for (std.enums.values(Occupant)) |occupant| {
        var fx = fixture();
        defer fx.deinit();
        fx.init();
        try fx.dir().writeFile(t.io, .{ .sub_path = "source", .data = "SOURCE" });
        _ = try occupy(fx.dir(), "target", occupant);
        try t.expectError(error.AlreadyExists, fx.files().move(t.io, fx.dir(), "source", fx.dir(), "target", .exclusive, null));
        try expectContent(fx.dir(), "source", "SOURCE");
        if (occupant == .file) try expectContent(fx.dir(), "target", "occupant");
    }
}

test "move renames files and directories without copying" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    try fx.dir().writeFile(t.io, .{ .sub_path = "a", .data = "bytes" });
    const before = try fx.dir().statFile(t.io, "a", .{});
    try fx.files().move(t.io, fx.dir(), "a", fx.dir(), "b", .exclusive, null);
    const after = try fx.dir().statFile(t.io, "b", .{});
    try t.expectEqual(before.inode, after.inode);
    try expectContent(fx.dir(), "b", "bytes");
    try t.expectError(error.FileNotFound, fx.dir().statFile(t.io, "a", .{}));

    _ = try occupy(fx.dir(), "full", .full_dir);
    const sub = try fx.files().ensureDir(t.io, fx.dir(), "sub", null);
    defer sub.close(t.io);
    try fx.files().move(t.io, fx.dir(), "full", sub, "moved", .exclusive, null);
    const moved = try sub.openDir(t.io, "moved", .{});
    defer moved.close(t.io);
    try expectContent(moved, "inside", "x");

    try fx.dir().writeFile(t.io, .{ .sub_path = "c", .data = "new" });
    try fx.files().move(t.io, fx.dir(), "c", fx.dir(), "b", .replace, null);
    try expectContent(fx.dir(), "b", "new");
    try t.expectError(error.NotFound, fx.files().move(t.io, fx.dir(), "missing", fx.dir(), "x", .exclusive, null));
}

test "two exclusive moves to one name have exactly one winner" {
    for ([_]bool{ false, true }) |directories| {
        var fx = fixture();
        defer fx.deinit();
        fx.init();
        const Race = struct {
            files: fs.Files,
            dir: Io.Dir,
            source: []const u8,
            start: *std.atomic.Value(bool),
            result: ?fs.Error = null,
            done: bool = false,

            fn run(self: *@This()) void {
                while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
                self.files.move(t.io, self.dir, self.source, self.dir, "winner", .exclusive, null) catch |err| {
                    self.result = err;
                };
                self.done = true;
            }
        };
        for ([_][]const u8{ "one", "two" }) |source| {
            if (directories) try fx.dir().createDir(t.io, source, .default_dir) else try fx.dir().writeFile(t.io, .{ .sub_path = source, .data = source });
        }
        var start = std.atomic.Value(bool).init(false);
        var first: Race = .{ .files = fx.files(), .dir = fx.dir(), .source = "one", .start = &start };
        var second: Race = .{ .files = fx.files(), .dir = fx.dir(), .source = "two", .start = &start };
        const a = try std.Thread.spawn(.{}, Race.run, .{&first});
        const b = try std.Thread.spawn(.{}, Race.run, .{&second});
        start.store(true, .release);
        a.join();
        b.join();
        const wins = @as(u8, @intFromBool(first.result == null)) + @intFromBool(second.result == null);
        try t.expectEqual(@as(u8, 1), wins);
        const loser = if (first.result) |err| err else second.result.?;
        try t.expect(loser == error.AlreadyExists);
    }
}

test "sweep removes only this prefix's exact temporary files" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    const exact = fs.tempName(prefix_p, .{ 1, 2, 3, 4, 5, 6, 7, 8 });
    // Default NTFS and APFS ignore case, so no kept name may differ from
    // the exact one by case alone.
    const keep = [_][]const u8{
        ".p.0b02030405060708.TMP",
        ".p.0A02030405060708.tmp",
        ".p.010203040506070.tmp",
        ".p.010203040506070809.tmp",
        ".q.0102030405060708.tmp",
        ".pp.0102030405060708.tmp",
        ".p.recovery.0102030405060708.tmp",
        ".p.0102030405060708.tmp.bak",
        ".p.lock",
        "target",
    };
    try fx.dir().writeFile(t.io, .{ .sub_path = exact.slice(), .data = "temp" });
    for (keep) |name| try fx.dir().writeFile(t.io, .{ .sub_path = name, .data = name });
    const dir_named = fs.tempName(prefix_p, @splat(0xaa));
    try fx.dir().createDir(t.io, dir_named.slice(), .default_dir);
    const nested_parent = try fx.dir().openDir(t.io, dir_named.slice(), .{});
    defer nested_parent.close(t.io);
    const nested = fs.tempName(prefix_p, @splat(0xbb));
    try nested_parent.writeFile(t.io, .{ .sub_path = nested.slice(), .data = "nested" });
    const link_named = fs.tempName(prefix_p, @splat(0xcc));
    try makeLink(fx.dir(), link_named.slice(), builtin.os.tag == .windows);

    const result = fx.files().sweep(t.io, fx.dir(), prefix_p);
    try t.expectEqual(@as(u32, 1), result.removed);
    try t.expectEqual(@as(u32, 0), result.failed);
    try t.expect(!result.unreadable);
    try t.expectError(error.FileNotFound, fx.dir().statFile(t.io, exact.slice(), .{}));
    for (keep) |name| try expectContent(fx.dir(), name, name);
    try expectContent(nested_parent, nested.slice(), "nested");
    _ = try fx.dir().statFile(t.io, link_named.slice(), .{ .follow_symlinks = false });
    try expectContent(fx.dir(), "outside.txt", "outside");
    try t.expectEqual(@as(u32, 1), fx.engine.stats().clients[0].swept);
}

test "opens never follow a link and check the kind on the handle" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    try fx.dir().writeFile(t.io, .{ .sub_path = "plain", .data = "plain" });
    try fx.dir().createDir(t.io, "folder", .default_dir);
    try makeLink(fx.dir(), "dir-link", true);

    const file = try fx.files().openFile(t.io, fx.dir(), "plain", .{ .mode = .read_write }, null);
    var buffer: [8]u8 = undefined;
    try t.expectEqual(@as(usize, 5), try file.readPositionalAll(t.io, &buffer, 0));
    try file.writePositionalAll(t.io, "PL", 0);
    file.close(t.io);
    try expectContent(fx.dir(), "plain", "PLain");
    const folder = try fx.files().openDir(t.io, fx.dir(), "folder", .{ .iterate = true }, null);
    folder.close(t.io);

    var diagnostic: fs.Diagnostic = undefined;
    try t.expectError(error.WrongKind, fx.files().openFile(t.io, fx.dir(), "dir-link", .{}, &diagnostic));
    try t.expectEqual(fs.Step.open, diagnostic.step);
    try t.expectError(error.WrongKind, fx.files().openDir(t.io, fx.dir(), "dir-link", .{}, null));
    try t.expectError(error.WrongKind, fx.files().openFile(t.io, fx.dir(), "folder", .{}, null));
    try t.expectError(error.WrongKind, fx.files().openDir(t.io, fx.dir(), "plain", .{}, null));
    try t.expectError(error.NotFound, fx.files().openFile(t.io, fx.dir(), "missing", .{}, null));

    // A symbolic link to a file needs a privilege on Windows; cover it where
    // it can be made.
    if (makeLink(fx.dir(), "file-link", false)) {
        try t.expectError(error.WrongKind, fx.files().openFile(t.io, fx.dir(), "file-link", .{}, null));
        try t.expectError(error.WrongKind, fx.files().openDir(t.io, fx.dir(), "file-link", .{}, null));
    } else |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => if (builtin.os.tag != .windows) return err,
        else => return err,
    }
}

test "names are validated before any effect" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    try fx.dir().writeFile(t.io, .{ .sub_path = "source", .data = "S" });
    for ([_][]const u8{ "", ".", "..", "../escape", "a/b", "a\\b", "a:b", "CON", "nul.txt", "x.", "x ", "ABCDEF~1.TMP" }) |name| {
        var diagnostic: fs.Diagnostic = undefined;
        try t.expectError(error.InvalidName, fx.files().replace(t.io, fx.dir(), name, prefix_p, "X", &diagnostic));
        try t.expectEqual(fs.Step.validate, diagnostic.step);
        try t.expectError(error.InvalidName, fx.files().move(t.io, fx.dir(), "source", fx.dir(), name, .exclusive, null));
        try t.expectError(error.InvalidName, fx.files().move(t.io, fx.dir(), name, fx.dir(), "x", .exclusive, null));
        try t.expectError(error.InvalidName, fx.files().ensureDir(t.io, fx.dir(), name, null));
        try t.expectError(error.InvalidName, fx.files().remove(t.io, fx.dir(), name, null));
        try t.expectError(error.InvalidName, fx.files().openFile(t.io, fx.dir(), name, .{}, null));
        try t.expectError(error.InvalidName, fx.files().openDir(t.io, fx.dir(), name, .{}, null));
    }
    try expectContent(fx.dir(), "source", "S");
    try t.expectEqual(@as(usize, 0), try countTemps(fx.dir(), prefix_p));
}

test "ensureDir creates, reopens and refuses a link or a file" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    const made = try fx.files().ensureDir(t.io, fx.dir(), "made", null);
    try made.writeFile(t.io, .{ .sub_path = "x", .data = "x" });
    made.close(t.io);
    const again = try fx.files().ensureDir(t.io, fx.dir(), "made", null);
    try expectContent(again, "x", "x");
    again.close(t.io);
    try fx.dir().writeFile(t.io, .{ .sub_path = "file", .data = "f" });
    try t.expectError(error.WrongKind, fx.files().ensureDir(t.io, fx.dir(), "file", null));
    try makeLink(fx.dir(), "link", true);
    try t.expectError(error.WrongKind, fx.files().ensureDir(t.io, fx.dir(), "link", null));

    var diagnostic: fs.Diagnostic = undefined;
    testing.arm(.{ .step = .sync_parent, .action = .{ .fail = error.Failed } });
    try t.expectError(error.OutcomeUnknown, fx.files().ensureDir(t.io, fx.dir(), "late", &diagnostic));
    testing.disarm();
    try t.expectEqual(fs.Change.unknown, diagnostic.change);
    try t.expectEqual(fs.Cause.failed, diagnostic.cause);
    const late = try fx.dir().openDir(t.io, "late", .{});
    late.close(t.io);
}

test "remove deletes files and empty directories and refuses the rest" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    try fx.dir().writeFile(t.io, .{ .sub_path = "file", .data = "f" });
    try fx.dir().createDir(t.io, "empty", .default_dir);
    _ = try occupy(fx.dir(), "full", .full_dir);
    try fx.files().remove(t.io, fx.dir(), "file", null);
    try fx.files().remove(t.io, fx.dir(), "empty", null);
    try t.expectError(error.FileNotFound, fx.dir().statFile(t.io, "file", .{}));
    try t.expectError(error.FileNotFound, fx.dir().statFile(t.io, "empty", .{}));
    var diagnostic: fs.Diagnostic = undefined;
    try t.expectError(error.NotEmpty, fx.files().remove(t.io, fx.dir(), "full", &diagnostic));
    try t.expectEqual(fs.Change.unchanged, diagnostic.change);
    try t.expectError(error.NotFound, fx.files().remove(t.io, fx.dir(), "file", null));
    // A link is removed itself; its target stays.
    try makeLink(fx.dir(), "link", true);
    try fx.files().remove(t.io, fx.dir(), "link", null);
    const outside = try fx.dir().openDir(t.io, "outside", .{});
    outside.close(t.io);
}

test "a closed engine refuses calls but still discards" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    var staged = try fx.files().stage(t.io, fx.dir(), prefix_p, null);
    const deadline = Io.Clock.Timestamp.now(t.io, .awake).addDuration(.{ .raw = .fromSeconds(5), .clock = .awake });
    try t.expect(fx.engine.close(deadline));
    var diagnostic: fs.Diagnostic = undefined;
    try t.expectError(error.Closed, fx.files().replace(t.io, fx.dir(), "x", prefix_p, "x", &diagnostic));
    try t.expectEqual(fs.Step.admit, diagnostic.step);
    try t.expectEqual(fs.Sweep{ .unreadable = true }, fx.files().sweep(t.io, fx.dir(), prefix_p));
    fx.files().discard(t.io, &staged);
    try t.expectEqual(@as(usize, 0), try countTemps(fx.dir(), prefix_p));
    fx.engine.deinit();
}

test "clients are counted apart" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    try fx.engine.files(3).replace(t.io, fx.dir(), "x", prefix_p, "x", null);
    try t.expectError(error.InvalidName, fx.engine.files(5).remove(t.io, fx.dir(), "..", null));
    const recorded = fx.engine.stats();
    try t.expectEqual(@as(u32, 1), recorded.clients[3].calls[@intFromEnum(fs.Op.replace)]);
    try t.expectEqual(@as(?fs.Diagnostic, null), recorded.clients[3].last_failure);
    try t.expectEqual(@as(u32, 1), recorded.clients[5].failures[@intFromEnum(fs.Op.remove)][@intFromEnum(fs.Cause.invalid_name)]);
    try t.expectEqual(@as(u32, 0), recorded.clients[0].calls[@intFromEnum(fs.Op.replace)]);
}

test "a rename runs on a write-through handle (Windows)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "f", .data = "f" });
    try t.expect((try platform.testing.renameSourceMode(tmp.dir, "f")).WRITE_THROUGH);
    try tmp.dir.createDir(t.io, "d", .default_dir);
    try t.expect((try platform.testing.renameSourceMode(tmp.dir, "d")).WRITE_THROUGH);
}

test "changes within a directory pass another handle that may delete it (Windows)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    try fx.dir().writeFile(t.io, .{ .sub_path = "taken", .data = "occupant" });
    try fx.dir().writeFile(t.io, .{ .sub_path = "source", .data = "SOURCE" });
    const held = try platform.testing.holdForDelete(fx.dir());
    defer held.release();
    try fx.files().create(t.io, fx.dir(), "made", prefix_p, "NEW", null);
    try fx.files().replace(t.io, fx.dir(), "made", prefix_p, "NEWER", null);
    try fx.files().move(t.io, fx.dir(), "source", fx.dir(), "moved", .exclusive, null);
    try fx.files().remove(t.io, fx.dir(), "moved", null);
    try expectContent(fx.dir(), "made", "NEWER");
    try t.expectError(error.FileNotFound, fx.dir().statFile(t.io, "moved", .{}));
    // Exclusivity is kept: an occupied name is still refused, unchanged.
    try t.expectError(error.AlreadyExists, fx.files().create(t.io, fx.dir(), "taken", prefix_p, "NEW", null));
    try t.expectError(error.AlreadyExists, fx.files().create(t.io, fx.dir(), "TAKEN", prefix_p, "NEW", null));
    try expectContent(fx.dir(), "taken", "occupant");
    try t.expectEqual(@as(usize, 0), try countTemps(fx.dir(), prefix_p));
}

test "a flush another handle keeps writers from reports the change unknown and why (Windows)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    try fx.dir().writeFile(t.io, .{ .sub_path = "target", .data = "OLD" });
    try fx.dir().writeFile(t.io, .{ .sub_path = "gone", .data = "x" });
    const held = try platform.testing.holdAgainstWriters(fx.dir());
    defer held.release();
    var diagnostic: fs.Diagnostic = undefined;
    const expected: fs.Diagnostic = .{ .op = .replace, .step = .sync_parent, .cause = .in_use, .change = .unknown };
    try t.expectError(error.OutcomeUnknown, fx.files().replace(t.io, fx.dir(), "target", prefix_p, "NEW", &diagnostic));
    try t.expectEqual(expected, diagnostic);
    try t.expectError(error.OutcomeUnknown, fx.files().remove(t.io, fx.dir(), "gone", &diagnostic));
    try t.expectEqual(fs.Diagnostic{ .op = .remove, .step = .sync_parent, .cause = .in_use, .change = .unknown }, diagnostic);
    // The changes themselves went through.
    try expectContent(fx.dir(), "target", "NEW");
    try t.expectError(error.FileNotFound, fx.dir().statFile(t.io, "gone", .{}));
    try t.expectEqual(@as(usize, 0), try countTemps(fx.dir(), prefix_p));
    const recorded = fx.engine.stats().clients[0];
    try t.expectEqual(@as(u32, 1), recorded.failures[@intFromEnum(fs.Op.replace)][@intFromEnum(fs.Cause.in_use)]);
}

test "a directory handle can be flushed after its entries change" {
    // Windows: the reopened directory handle accepts NtFlushBuffersFile.
    // macOS: F_FULLFSYNC accepts a directory descriptor.
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "f", .data = "f" });
    try platform.syncParent(t.io, tmp.dir);
    if (builtin.os.tag == .macos) {
        const file = try tmp.dir.openFile(t.io, "f", .{ .mode = .read_write });
        defer file.close(t.io);
        try platform.testing.fullSyncDescriptor(file.handle);
    }
}

test "a lock is taken once per process and released by unlock" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    const held = try fx.files().lock(t.io, fx.dir(), prefix_p, null);
    try t.expectEqual(@as(u32, 1), fx.engine.stats().held_locks);
    var diagnostic: fs.Diagnostic = undefined;
    // Any client of the same engine gets the same answer.
    try t.expectError(error.HeldByThisProcess, fx.engine.files(7).lock(t.io, fx.dir(), prefix_p, &diagnostic));
    try t.expectEqual(fs.Step.lock, diagnostic.step);
    // Another prefix is another lock.
    const other = try fx.files().lock(t.io, fx.dir(), fs.Prefix.init("q"), null);
    fx.files().unlock(t.io, other);
    fx.files().unlock(t.io, held);
    try t.expectEqual(@as(u32, 0), fx.engine.stats().held_locks);
    // A stale token unlocks nothing, even after its slot is reused.
    const again = try fx.files().lock(t.io, fx.dir(), prefix_p, null);
    fx.files().unlock(t.io, held);
    try t.expectError(error.HeldByThisProcess, fx.files().lock(t.io, fx.dir(), prefix_p, null));
    fx.files().unlock(t.io, again);
    // The lock file is permanent and is never a temporary name.
    _ = try fx.dir().statFile(t.io, ".p.lock", .{ .follow_symlinks = false });
    try t.expectEqual(fs.Sweep{}, fx.files().sweep(t.io, fx.dir(), prefix_p));
}

test "a second engine in the same process conflicts at the system level" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    var second: Engine = undefined;
    second.init(t.io);
    const held = try fx.files().lock(t.io, fx.dir(), prefix_p, null);
    try t.expectError(error.Busy, second.files(0).lock(t.io, fx.dir(), prefix_p, null));
    fx.files().unlock(t.io, held);
    const taken = try second.files(0).lock(t.io, fx.dir(), prefix_p, null);
    second.files(0).unlock(t.io, taken);
    second.deinit();
}

test "a lock file that is a link or a directory is refused" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    try makeLink(fx.dir(), ".p.lock", true);
    try t.expectError(error.WrongKind, fx.files().lock(t.io, fx.dir(), prefix_p, null));
    try fx.dir().createDir(t.io, ".q.lock", .default_dir);
    try t.expectError(error.WrongKind, fx.files().lock(t.io, fx.dir(), fs.Prefix.init("q"), null));
    try t.expectEqual(@as(u32, 0), fx.engine.stats().held_locks);
}

test "deinit unlocks what is still held and a closed engine still unlocks" {
    var fx = fixture();
    defer fx.deinit();
    fx.init();
    var first: Engine = undefined;
    first.init(t.io);
    _ = try first.files(0).lock(t.io, fx.dir(), prefix_p, null);
    first.deinit();
    const held = try fx.files().lock(t.io, fx.dir(), prefix_p, null);
    const deadline = Io.Clock.Timestamp.now(t.io, .awake).addDuration(.{ .raw = .fromSeconds(5), .clock = .awake });
    try t.expect(fx.engine.close(deadline));
    try t.expectError(error.Closed, fx.files().lock(t.io, fx.dir(), fs.Prefix.init("q"), null));
    fx.files().unlock(t.io, held);
    try t.expectEqual(@as(u32, 0), fx.engine.stats().held_locks);
}
