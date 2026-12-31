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
//!
//! That is `move`, on Windows, where the store answers for every service
//! of the user. On macOS an old keychain entry can be read only by asking
//! the user, so startup reads none: `leave` only finds, without reading a
//! value, which old entries exist; it retires those whose value the new
//! service already holds, and leaves the rest for the user to import
//! (legacy_import.zig). Items stand on their own: one that fails or waits
//! never stops the next.
const std = @import("std");
const native_sdk = @import("native_sdk");
const credential_failure = @import("app_credential_failure");
const faults_api = @import("faults.zig");

pub const Key = struct {
    service: []const u8,
    account: []const u8,
};

/// The store did not do it: it was locked, it refused MetaWork, or
/// anything else.
pub const StoreError = error{ StoreFailed, CredentialStoreLocked, CredentialStoreAccessDenied };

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

pub const ReadError = StoreError;

/// Where old values are read: the store itself. On macOS that asks the user
/// once per entry, so only an import the user asked for reads there.
pub const LegacyReader = struct {
    context: *anyopaque,
    read_fn: *const fn (*anyopaque, Key, []u8) ReadError!?[]const u8,

    fn read(self: LegacyReader, key: Key, buffer: []u8) ReadError!?[]const u8 {
        return self.read_fn(self.context, key, buffer);
    }
};

/// Whether an entry exists, found without reading its value: on macOS an
/// attributes-only query, which never asks the user.
pub const Presence = struct {
    context: *anyopaque,
    present_fn: *const fn (*anyopaque, Key) StoreError!bool,

    fn present(self: Presence, key: Key) StoreError!bool {
        return self.present_fn(self.context, key);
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
};

pub const Report = struct {
    result: Result,
    moved: usize = 0,
    /// Old values the new service already held something else for.
    conflicts: usize = 0,
    /// Why the store refused the first operation of this run it refused.
    store_failure: ?StoreError = null,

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

const Failure = error{Retry};

const Mover = struct {
    services: Services,
    store: Store,
    reader: ?LegacyReader,
    retire: Retire,
    /// Where an entry must exist before it is overwritten: the store would
    /// create one that does not.
    presence: ?Presence,
    faults: ?*faults_api.Faults,
    report: Report = .{ .result = .done },

    /// An item the store refused is tried again at the next launch; the
    /// first refusal says why.
    fn refused(self: *Mover, err: StoreError) Failure {
        if (self.report.store_failure == null) self.report.store_failure = err;
        return error.Retry;
    }

    /// The old value; null where there is none, or only the placeholder
    /// an earlier retirement left, which is no credential and never moves.
    fn readOld(self: *Mover, account: []const u8, buffer: []u8) (faults_api.Crash || Failure)!?[]const u8 {
        try faults_api.step(self.faults);
        const reader = self.reader orelse unreachable;
        const read = reader.read(.{ .service = self.services.old, .account = account }, buffer) catch |err| return self.refused(err);
        const value = read orelse return null;
        return if (std.mem.eql(u8, value, retired_value)) null else value;
    }

    fn readNew(self: *Mover, account: []const u8, buffer: []u8) (faults_api.Crash || Failure)!?[]const u8 {
        try faults_api.step(self.faults);
        return self.store.get(.{ .service = self.services.new, .account = account }, buffer) catch |err| self.refused(err);
    }

    /// Writes `value` under the new service and reads it back. A copy that
    /// does not read back the same is removed again.
    fn copy(self: *Mover, account: []const u8, value: []const u8, readback: []u8) (faults_api.Crash || Failure)!void {
        const key: Key = .{ .service = self.services.new, .account = account };
        try faults_api.step(self.faults);
        self.store.set(key, value) catch |err| return self.refused(err);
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
        if (self.store.delete(key)) |_| return else |err| if (self.retire == .delete) return self.refused(err);
        if (self.presence) |presence| if (!(presence.present(key) catch |err| return self.refused(err))) return;
        try faults_api.step(self.faults);
        self.store.set(key, retired_value) catch |err| return self.refused(err);
    }

    fn present(self: *Mover, key: Key) (faults_api.Crash || Failure)!bool {
        try faults_api.step(self.faults);
        const presence = self.presence orelse unreachable;
        return presence.present(key) catch |err| self.refused(err);
    }

    fn holdsNew(self: *Mover, account: []const u8, buffer: []u8) (faults_api.Crash || Failure)!bool {
        return try self.readNew(account, buffer) != null;
    }

    /// macOS: one old entry, never read. Retired when the new service holds
    /// a value; noted as waiting for the user when it does not.
    fn leaveOne(self: *Mover, account: []const u8, waiting: *std.ArrayList([]const u8), allocator: std.mem.Allocator, buffers: *Buffers) (faults_api.Crash || Failure || std.mem.Allocator.Error)!void {
        if (!try self.present(.{ .service = self.services.old, .account = account })) return;
        if (try self.holdsNew(account, &buffers.new_token)) return self.retireOld(account);
        try waiting.append(allocator, account);
    }

    /// Account's pair, never read: once the new service holds either half,
    /// both old halves go; otherwise both wait.
    fn leavePair(self: *Mover, pair: Pair, waiting: *std.ArrayList([]const u8), allocator: std.mem.Allocator, buffers: *Buffers) (faults_api.Crash || Failure || std.mem.Allocator.Error)!void {
        const old_token = try self.present(.{ .service = self.services.old, .account = pair.token });
        const old_marker = try self.present(.{ .service = self.services.old, .account = pair.marker });
        if (!old_token and !old_marker) return;
        if (try self.holdsNew(pair.token, &buffers.new_token) or try self.holdsNew(pair.marker, &buffers.new_marker)) {
            if (old_token) try self.retireOld(pair.token);
            if (old_marker) try self.retireOld(pair.marker);
            return;
        }
        if (old_token) try waiting.append(allocator, pair.token);
        if (old_marker) try waiting.append(allocator, pair.marker);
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

/// Runs every op in order; one that fails is tried again at the next
/// launch and does not stop the others.
pub fn move(
    ops: []const Op,
    services: Services,
    store: Store,
    reader: LegacyReader,
    retire: Retire,
    presence: ?Presence,
    faults: ?*faults_api.Faults,
) faults_api.Crash!Report {
    var buffers: Buffers = .{};
    defer buffers.clear();
    var mover: Mover = .{ .services = services, .store = store, .reader = reader, .retire = retire, .presence = presence, .faults = faults };
    var failed = false;
    for (ops) |op| {
        const outcome = switch (op) {
            .move => |account| mover.moveOne(account, &buffers),
            .pair => |pair| mover.movePair(pair, &buffers),
            .discard => |account| mover.retireOld(account),
        };
        outcome catch |err| switch (err) {
            error.InjectedCrash => return error.InjectedCrash,
            error.Retry => failed = true,
        };
    }
    return mover.report.end(if (failed) .retry else .done);
}

/// Retires one old entry without reading it: deleted, or overwritten where
/// it may not be deleted and still exists.
pub fn discard(account: []const u8, services: Services, store: Store, presence: Presence, faults: ?*faults_api.Faults) faults_api.Crash!Result {
    var mover: Mover = .{ .services = services, .store = store, .reader = null, .retire = .delete_or_overwrite, .presence = presence, .faults = faults };
    mover.retireOld(account) catch |err| switch (err) {
        error.InjectedCrash => return error.InjectedCrash,
        error.Retry => return .retry,
    };
    return .done;
}

/// What `leave` found: the old entries left for the user, in `allocator`.
pub const Left = struct {
    result: Result,
    waiting: []const []const u8,
    /// Why the store refused the first operation it refused.
    store_failure: ?StoreError = null,
};

/// macOS at startup: reads no old value. Queued deletions are retired; an
/// old entry whose value the new service already holds is retired; every
/// other old entry that exists waits for the user. Entries that do not
/// exist are skipped, so nothing waits that is not there.
pub fn leave(
    allocator: std.mem.Allocator,
    ops: []const Op,
    services: Services,
    store: Store,
    presence: Presence,
    faults: ?*faults_api.Faults,
) (faults_api.Crash || std.mem.Allocator.Error)!Left {
    var buffers: Buffers = .{};
    defer buffers.clear();
    var mover: Mover = .{ .services = services, .store = store, .reader = null, .retire = .delete_or_overwrite, .presence = presence, .faults = faults };
    var waiting: std.ArrayList([]const u8) = .empty;
    var failed = false;
    for (ops) |op| {
        const outcome = switch (op) {
            .move => |account| mover.leaveOne(account, &waiting, allocator, &buffers),
            .pair => |pair| mover.leavePair(pair, &waiting, allocator, &buffers),
            .discard => |account| mover.retireOld(account),
        };
        outcome catch |err| switch (err) {
            error.InjectedCrash => return error.InjectedCrash,
            error.OutOfMemory => return error.OutOfMemory,
            error.Retry => failed = true,
        };
    }
    return .{ .result = if (failed) .retry else .done, .waiting = waiting.items, .store_failure = mover.report.store_failure };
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
        return self.runtime.getCredential(.{ .service = key.service, .account = key.account }, buffer) catch |err| storeError(err);
    }

    fn set(context: *anyopaque, key: Key, secret: []const u8) StoreError!void {
        const self: *NativeStore = @ptrCast(@alignCast(context));
        self.runtime.setCredential(.{ .service = key.service, .account = key.account, .secret = secret }) catch |err| return storeError(err);
    }

    fn delete(context: *anyopaque, key: Key) StoreError!bool {
        const self: *NativeStore = @ptrCast(@alignCast(context));
        return self.runtime.deleteCredential(.{ .service = key.service, .account = key.account }) catch |err| storeError(err);
    }

    fn read(context: *anyopaque, key: Key, buffer: []u8) ReadError!?[]const u8 {
        return get(context, key, buffer);
    }

    fn storeError(err: anyerror) StoreError {
        return switch (credential_failure.classify(err)) {
            .locked => error.CredentialStoreLocked,
            .access_denied => error.CredentialStoreAccessDenied,
            .failed => error.StoreFailed,
        };
    }
};

test "SDK consumption identity migration store says why the store refused" {
    // What the macOS and Windows platform layers return beneath the Runtime.
    const Inject = struct {
        var failure: anyerror = error.CredentialStoreFailed;
        fn write(_: ?*anyopaque, _: native_sdk.platform.Credential) anyerror!void {
            return failure;
        }
        fn read(_: ?*anyopaque, _: native_sdk.platform.CredentialKey, _: []u8) anyerror![]const u8 {
            return failure;
        }
        fn delete(_: ?*anyopaque, _: native_sdk.platform.CredentialKey) anyerror!void {
            return failure;
        }
    };
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    const services = &harness.runtime.options.platform.services;
    services.set_credential_fn = Inject.write;
    services.get_credential_fn = Inject.read;
    services.delete_credential_fn = Inject.delete;
    var native: NativeStore = .{ .runtime = &harness.runtime };
    const store = native.store();
    const reader = native.reader();
    const key: Key = .{ .service = "metawork-rm-test.new.models", .account = "slot" };
    var buffer: [max_secret]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const Case = struct { platform: anyerror, expected: StoreError };
    for ([_]Case{
        .{ .platform = error.CredentialStoreLocked, .expected = error.CredentialStoreLocked },
        .{ .platform = error.AccessDenied, .expected = error.CredentialStoreAccessDenied },
        .{ .platform = error.CredentialStoreFailed, .expected = error.StoreFailed },
    }) |case| {
        Inject.failure = case.platform;
        try std.testing.expectError(case.expected, store.set(key, "test-secret"));
        try std.testing.expectError(case.expected, store.get(key, &buffer));
        try std.testing.expectError(case.expected, reader.read(key, &buffer));
        try std.testing.expectError(case.expected, store.delete(key));
    }
    // What is not there is no failure: nothing to read, nothing deleted.
    Inject.failure = error.CredentialNotFound;
    try std.testing.expect((try store.get(key, &buffer)) == null);
    try std.testing.expect(!try store.delete(key));
}
