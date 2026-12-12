//! Moving Account's, Models' and MCP's credentials from the services of the
//! retired identity to the release ones. Each owner lists, read-only, the
//! account names it uses; each item is then moved on its own and can be
//! moved again after any crash:
//!
//! - nothing under the old service: nothing to move;
//! - only under the old service: write it under the new one, read it back,
//!   compare, and only then remove the old one. A write that does not read
//!   back the same is undone and tried again at the next launch;
//! - under both: the new one is what the owner uses now (it was just read
//!   back); remove the old one. Values differ only when the owner ran after
//!   an earlier attempt failed, and wrote its own.
//!
//! Nothing is moved by copy alone, and nothing is left under the old
//! service: a credential left there is a usable secret nobody looks after.
//!
//! Account's refresh token and the in-flight marker bound to it move as one
//! unit: either the old pair moves, or, once the new service holds either
//! of them with a value of its own, the new pair stands and both old ones go.
const std = @import("std");
const native_sdk = @import("native_sdk");
const faults_api = @import("faults.zig");

pub const Key = struct {
    service: []const u8,
    account: []const u8,
};

pub const StoreError = error{StoreFailed};

/// The system credential store as the main thread sees it.
pub const Store = struct {
    context: *anyopaque,
    get_fn: *const fn (*anyopaque, Key, []u8) StoreError!?[]const u8,
    set_fn: *const fn (*anyopaque, Key, []const u8) StoreError!void,
    delete_fn: *const fn (*anyopaque, Key) StoreError!bool,

    fn get(self: Store, key: Key, buffer: []u8) StoreError!?[]const u8 {
        return self.get_fn(self.context, key, buffer);
    }
    fn set(self: Store, key: Key, secret: []const u8) StoreError!void {
        return self.set_fn(self.context, key, secret);
    }
    fn delete(self: Store, key: Key) StoreError!bool {
        return self.delete_fn(self.context, key);
    }
};

pub const ReadError = error{
    StoreFailed,
    /// Reading would need the user: the macOS helper is missing or refused.
    NeedsUser,
};

/// Where old values are read. On Windows the store itself; on macOS the
/// helper signed as the retired identity, because the store would ask the
/// user before letting the release identity read them.
pub const LegacyReader = struct {
    context: *anyopaque,
    read_fn: *const fn (*anyopaque, Key, []u8) ReadError!?[]const u8,

    fn read(self: LegacyReader, key: Key, buffer: []u8) ReadError!?[]const u8 {
        return self.read_fn(self.context, key, buffer);
    }
};

/// How an old entry is removed.
pub const Retire = enum {
    delete,
    /// macOS: only the program at the path that created an entry may delete
    /// it. Elsewhere it is overwritten with `retired_value`, which any
    /// program may do, so the old value stops being usable.
    delete_or_overwrite,
};

/// The store refuses an empty value.
pub const retired_value = "retired";

pub const Op = union(enum) {
    /// Copy the old value under the new service if it has none, then remove
    /// the old one.
    move: []const u8,
    /// Account's token and marker, as one unit.
    pair: Pair,
    /// Remove the old entry without moving it: the owner had queued it for
    /// deletion.
    discard: []const u8,
};

pub const Pair = struct {
    token: []const u8,
    /// Present wherever the token it binds is, while a refresh is in flight.
    marker: []const u8,
};

pub const Services = struct {
    old: []const u8,
    new: []const u8,
};

pub const Result = enum {
    done,
    /// Something failed; the next launch tries again.
    retry,
    /// Some old values can be read only with the user's consent.
    user_action,
};

pub const Report = struct {
    result: Result,
    moved: usize = 0,
    /// Old values the new service already held something else for.
    conflicts: usize = 0,

    fn end(self: Report, result: Result) Report {
        var ended = self;
        ended.result = result;
        return ended;
    }
};

pub fn accountOps(token: []const u8, marker: []const u8) [1]Op {
    return .{.{ .pair = .{ .token = token, .marker = marker } }};
}

/// The queued ones first: removing them needs no old value, so they go even
/// where the old values can be read only with the user's consent.
pub fn moveOps(allocator: std.mem.Allocator, accounts: []const []const u8, queued_for_deletion: []const []const u8) ![]Op {
    var ops: std.ArrayList(Op) = .empty;
    errdefer ops.deinit(allocator);
    for (queued_for_deletion) |account| try ops.append(allocator, .{ .discard = account });
    for (accounts) |account| try ops.append(allocator, .{ .move = account });
    return ops.toOwnedSlice(allocator);
}

const max_secret = native_sdk.platform.max_credential_secret_bytes;

const Buffers = struct {
    old_token: [max_secret]u8 = undefined,
    old_marker: [max_secret]u8 = undefined,
    new_token: [max_secret]u8 = undefined,
    new_marker: [max_secret]u8 = undefined,
    readback: [max_secret]u8 = undefined,

    fn clear(self: *Buffers) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
};

const Failure = error{ Retry, NeedsUser };

const Mover = struct {
    services: Services,
    store: Store,
    reader: LegacyReader,
    retire: Retire,
    faults: ?*faults_api.Faults,
    report: Report = .{ .result = .done },

    /// The old value; null where there is none, or only the placeholder
    /// an earlier retirement left, which is no credential and never moves.
    fn readOld(self: *Mover, account: []const u8, buffer: []u8) (faults_api.Crash || Failure)!?[]const u8 {
        try faults_api.step(self.faults);
        const value = self.reader.read(.{ .service = self.services.old, .account = account }, buffer) catch |err| switch (err) {
            error.NeedsUser => return error.NeedsUser,
            error.StoreFailed => return error.Retry,
        } orelse return null;
        return if (std.mem.eql(u8, value, retired_value)) null else value;
    }

    fn readNew(self: *Mover, account: []const u8, buffer: []u8) (faults_api.Crash || Failure)!?[]const u8 {
        try faults_api.step(self.faults);
        return self.store.get(.{ .service = self.services.new, .account = account }, buffer) catch error.Retry;
    }

    /// Writes `value` under the new service and reads it back. A copy that
    /// does not read back the same is removed again.
    fn copy(self: *Mover, account: []const u8, value: []const u8, readback: []u8) (faults_api.Crash || Failure)!void {
        const key: Key = .{ .service = self.services.new, .account = account };
        try faults_api.step(self.faults);
        self.store.set(key, value) catch return error.Retry;
        try faults_api.step(self.faults);
        const written = self.store.get(key, readback) catch null;
        if (written == null or !std.mem.eql(u8, written.?, value)) {
            try self.removeNew(account);
            return error.Retry;
        }
        self.report.moved += 1;
    }

    fn removeNew(self: *Mover, account: []const u8) faults_api.Crash!void {
        try faults_api.step(self.faults);
        _ = self.store.delete(.{ .service = self.services.new, .account = account }) catch {};
    }

    fn retireOld(self: *Mover, account: []const u8) (faults_api.Crash || Failure)!void {
        const key: Key = .{ .service = self.services.old, .account = account };
        try faults_api.step(self.faults);
        if (self.store.delete(key)) |_| return else |_| {}
        if (self.retire == .delete) return error.Retry;
        try faults_api.step(self.faults);
        self.store.set(key, retired_value) catch return error.Retry;
    }

    fn moveOne(self: *Mover, account: []const u8, buffers: *Buffers) (faults_api.Crash || Failure)!void {
        const old = (try self.readOld(account, &buffers.old_token)) orelse return;
        if (try self.readNew(account, &buffers.new_token)) |current| {
            if (!std.mem.eql(u8, current, old)) self.report.conflicts += 1;
        } else try self.copy(account, old, &buffers.readback);
        try self.retireOld(account);
    }

    fn movePair(self: *Mover, pair: Pair, buffers: *Buffers) (faults_api.Crash || Failure)!void {
        const old_token = try self.readOld(pair.token, &buffers.old_token);
        const old_marker = try self.readOld(pair.marker, &buffers.old_marker);
        if (old_token == null and old_marker == null) return;
        const new_token = try self.readNew(pair.token, &buffers.new_token);
        const new_marker = try self.readNew(pair.marker, &buffers.new_marker);
        if (ownValue(new_token, old_token) or ownValue(new_marker, old_marker)) {
            // The new service holds state the old pair does not account for:
            // the owner wrote its own, or an earlier run already retired
            // part of the old pair. The new pair stands; the old one goes.
            if (differs(new_token, old_token) or differs(new_marker, old_marker)) self.report.conflicts += 1;
        } else {
            // The marker is copied before the token, so the new service
            // never holds the token without it; a marker without a token
            // binds nothing and is not copied.
            var copied_marker = false;
            if (old_marker != null and new_marker == null and old_token != null) {
                try self.copy(pair.marker, old_marker.?, &buffers.readback);
                copied_marker = true;
            }
            if (old_token != null and new_token == null) self.copy(pair.token, old_token.?, &buffers.readback) catch |err| {
                // Leave the new service as this run found it.
                if (err == error.Retry and copied_marker) try self.removeNew(pair.marker);
                return err;
            };
        }
        // The token goes first, so the old service never holds it without
        // its marker either.
        if (old_token != null) try self.retireOld(pair.token);
        if (old_marker != null) try self.retireOld(pair.marker);
    }
};

fn differs(new: ?[]const u8, old: ?[]const u8) bool {
    return new != null and old != null and !std.mem.eql(u8, new.?, old.?);
}

/// Whether the new service holds a value the old one does not account for.
fn ownValue(new: ?[]const u8, old: ?[]const u8) bool {
    const current = new orelse return false;
    const previous = old orelse return true;
    return !std.mem.eql(u8, current, previous);
}

/// Runs `ops` in order. Stops at the first failure or at the first value
/// only the user can release; what it already did stays done.
pub fn move(
    ops: []const Op,
    services: Services,
    store: Store,
    reader: LegacyReader,
    retire: Retire,
    faults: ?*faults_api.Faults,
) faults_api.Crash!Report {
    var buffers: Buffers = .{};
    defer buffers.clear();
    var mover: Mover = .{ .services = services, .store = store, .reader = reader, .retire = retire, .faults = faults };
    for (ops) |op| {
        const outcome = switch (op) {
            .move => |account| mover.moveOne(account, &buffers),
            .pair => |pair| mover.movePair(pair, &buffers),
            .discard => |account| mover.retireOld(account),
        };
        outcome catch |err| return mover.report.end(switch (err) {
            error.InjectedCrash => return error.InjectedCrash,
            error.Retry => .retry,
            error.NeedsUser => .user_action,
        });
    }
    return mover.report;
}

/// The platform credential store through the Native SDK. Main thread only.
pub const NativeStore = struct {
    runtime: *native_sdk.Runtime,

    pub fn store(self: *NativeStore) Store {
        return .{ .context = self, .get_fn = get, .set_fn = set, .delete_fn = delete };
    }

    /// Windows: the store answers for every service of the user, so old
    /// values are read directly.
    pub fn reader(self: *NativeStore) LegacyReader {
        return .{ .context = self, .read_fn = read };
    }

    fn get(context: *anyopaque, key: Key, buffer: []u8) StoreError!?[]const u8 {
        const self: *NativeStore = @ptrCast(@alignCast(context));
        return self.runtime.getCredential(.{ .service = key.service, .account = key.account }, buffer) catch error.StoreFailed;
    }

    fn set(context: *anyopaque, key: Key, secret: []const u8) StoreError!void {
        const self: *NativeStore = @ptrCast(@alignCast(context));
        self.runtime.setCredential(.{ .service = key.service, .account = key.account, .secret = secret }) catch return error.StoreFailed;
    }

    fn delete(context: *anyopaque, key: Key) StoreError!bool {
        const self: *NativeStore = @ptrCast(@alignCast(context));
        return self.runtime.deleteCredential(.{ .service = key.service, .account = key.account }) catch error.StoreFailed;
    }

    fn read(context: *anyopaque, key: Key, buffer: []u8) ReadError!?[]const u8 {
        return get(context, key, buffer) catch error.StoreFailed;
    }
};
