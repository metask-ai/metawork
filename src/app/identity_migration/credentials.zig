//! Moving Account's, Models' and MCP's credentials from the services of the
//! retired identity to the release ones. Each owner lists, read-only, the
//! account names it uses; each item is then moved on its own and can be
//! moved again after any crash:
//!
//! - nothing under the old service: nothing to move;
//! - only under the old service: write it under the new one, read it back,
//!   compare, and only then remove the old one. A write that does not read
//!   back the same is undone and tried again at the next launch;
//! - under both, the same: the earlier move got as far as writing; remove
//!   the old one;
//! - under both, different: the new one is what the owner uses; the old one
//!   is kept, never removed, as evidence.
//!
//! Nothing is moved by copy alone: a credential left under the old service
//! after a move is one nobody looks after.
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
    /// Write the old value under the new service and verify it.
    copy: []const u8,
    /// Remove the old entry of an account copied and verified in this run.
    retire: []const u8,
    /// Remove the old entry without moving it: the owner had queued it for
    /// deletion.
    discard: []const u8,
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
    /// Accounts found under both services with different values.
    conflicts: usize = 0,

    fn end(self: Report, result: Result) Report {
        var ended = self;
        ended.result = result;
        return ended;
    }
};

/// Account's two names: the in-flight marker must exist wherever the token
/// it binds exists, so it is copied before the token and removed after it.
pub fn accountOps(token: []const u8, marker: []const u8) [4]Op {
    return .{ .{ .copy = marker }, .{ .copy = token }, .{ .retire = token }, .{ .retire = marker } };
}

/// Copy, then retire, each account; discard each queued one.
pub fn moveOps(allocator: std.mem.Allocator, accounts: []const []const u8, queued_for_deletion: []const []const u8) ![]Op {
    var ops: std.ArrayList(Op) = .empty;
    errdefer ops.deinit(allocator);
    for (accounts) |account| {
        try ops.append(allocator, .{ .copy = account });
        try ops.append(allocator, .{ .retire = account });
    }
    for (queued_for_deletion) |account| try ops.append(allocator, .{ .discard = account });
    return ops.toOwnedSlice(allocator);
}

const max_secret = native_sdk.platform.max_credential_secret_bytes;

/// Runs `ops` in order. Stops at the first failure or at the first value
/// only the user can release; what it already did stays done.
pub fn move(
    allocator: std.mem.Allocator,
    ops: []const Op,
    services: Services,
    store: Store,
    reader: LegacyReader,
    retire: Retire,
    faults: ?*faults_api.Faults,
) (faults_api.Crash || std.mem.Allocator.Error)!Report {
    // Accounts this run copied and verified: only those may be retired.
    var verified: std.ArrayList([]const u8) = .empty;
    defer verified.deinit(allocator);
    var report: Report = .{ .result = .done };
    var old_buffer: [max_secret]u8 = undefined;
    defer std.crypto.secureZero(u8, &old_buffer);
    var new_buffer: [max_secret]u8 = undefined;
    defer std.crypto.secureZero(u8, &new_buffer);
    for (ops) |op| switch (op) {
        .copy => |account| {
            const old_key: Key = .{ .service = services.old, .account = account };
            const new_key: Key = .{ .service = services.new, .account = account };
            try faults_api.step(faults);
            const old = reader.read(old_key, &old_buffer) catch |err| return report.end(switch (err) {
                error.NeedsUser => .user_action,
                error.StoreFailed => .retry,
            });
            const value = old orelse continue;
            try faults_api.step(faults);
            const existing = store.get(new_key, &new_buffer) catch return report.end(.retry);
            if (existing) |current| {
                if (std.mem.eql(u8, current, value)) {
                    try verified.append(allocator, account);
                } else report.conflicts += 1;
                continue;
            }
            try faults_api.step(faults);
            store.set(new_key, value) catch return report.end(.retry);
            try faults_api.step(faults);
            const written = store.get(new_key, &new_buffer) catch null;
            if (written == null or !std.mem.eql(u8, written.?, value)) {
                // Undo, so a later run does not take a bad copy for the
                // user's own newer value.
                try faults_api.step(faults);
                _ = store.delete(new_key) catch {};
                return report.end(.retry);
            }
            try verified.append(allocator, account);
            report.moved += 1;
        },
        .retire => |account| {
            if (!contains(verified.items, account)) continue;
            if (!try retireOld(.{ .service = services.old, .account = account }, store, retire, faults)) return report.end(.retry);
        },
        .discard => |account| {
            if (!try retireOld(.{ .service = services.old, .account = account }, store, retire, faults)) return report.end(.retry);
        },
    };
    return report;
}

fn retireOld(key: Key, store: Store, retire: Retire, faults: ?*faults_api.Faults) faults_api.Crash!bool {
    try faults_api.step(faults);
    if (store.delete(key)) |_| return true else |_| {}
    if (retire == .delete) return false;
    try faults_api.step(faults);
    store.set(key, retired_value) catch return false;
    return true;
}

fn contains(items: []const []const u8, value: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, value)) return true;
    return false;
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
