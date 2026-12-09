//! Reads of an AgentCore saved session through the `transcript` table.
//!
//! The table answers in JSON the SDK leaves untyped, so the fields MetaWork
//! reads from it are declared here, once.

const std = @import("std");
const sdk = @import("metask_agentcore");
const surface = @import("agent_contract").surface;

const wire = sdk.types;

pub const ReadError = error{ OutOfMemory, SavedSessionUnreadable };
pub const DeleteError = error{ OutOfMemory, SavedSessionStoreUnavailable, SavedSessionDeleteFailed };

const Page = struct {
    total: u64,
    compact_boundary: u64,
};

const Deleted = struct {
    session_id: []const u8,
    deleted: bool,
};

/// How far a saved session reaches.
pub const Extent = struct {
    message_count: u64 = 0,
    compact_boundary: u64 = 0,
};

const Refusal = struct {
    @"error": []const u8,
};

/// The extent of the saved session `id` of the Workspace at `cwd`.
///
/// Nothing when AgentCore has not written the session yet: it creates the
/// record with the first Run, not with the Session.
pub fn extent(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
    id: surface.SavedSessionId,
) ReadError!Extent {
    const request = std.json.Stringify.valueAlloc(allocator, .{
        .cwd = cwd,
        .session_id = id.slice(),
        .offset = 0,
        .limit = 1,
    }, .{}) catch return error.OutOfMemory;
    defer allocator.free(request);

    var result = std.mem.zeroes(wire.OwnedBytesV1);
    defer release(api, &result);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer release(api, &diagnostic);
    const code = api.transcript().readMessages()(runtime, sdk.bytesView(request), &result, &diagnostic);
    const status = sdk.Status.fromCode(code) catch return error.SavedSessionUnreadable;
    const bytes = sdk.borrowedBytes(.{ .ptr = result.ptr, .len = result.len }) catch
        return error.SavedSessionUnreadable;
    switch (status) {
        .ok => {
            const page = try decode(Page, allocator, bytes);
            defer page.deinit();
            return .{ .message_count = page.value.total, .compact_boundary = page.value.compact_boundary };
        },
        .invalid_argument => {
            const refusal = try decode(Refusal, allocator, bytes);
            defer refusal.deinit();
            if (std.mem.eql(u8, refusal.value.@"error", "session_not_found")) return .{};
            return error.SavedSessionUnreadable;
        },
        .out_of_memory => return error.OutOfMemory,
        else => return error.SavedSessionUnreadable,
    }
}

pub fn delete(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
    id: surface.SavedSessionId,
) DeleteError!void {
    const request = std.json.Stringify.valueAlloc(allocator, .{
        .cwd = cwd,
        .session_id = id.slice(),
    }, .{}) catch return error.OutOfMemory;
    defer allocator.free(request);

    var result = std.mem.zeroes(wire.OwnedBytesV1);
    defer release(api, &result);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer release(api, &diagnostic);
    const code = api.transcript().deleteSession()(runtime, sdk.bytesView(request), &result, &diagnostic);
    const status = sdk.Status.fromCode(code) catch return error.SavedSessionDeleteFailed;
    switch (status) {
        .ok => {
            const bytes = sdk.borrowedBytes(.{ .ptr = result.ptr, .len = result.len }) catch
                return error.SavedSessionDeleteFailed;
            const parsed = try decodeDelete(Deleted, allocator, bytes);
            defer parsed.deinit();
            if (!parsed.value.deleted or !std.mem.eql(u8, parsed.value.session_id, id.slice()))
                return error.SavedSessionDeleteFailed;
        },
        .invalid_argument => {
            const bytes = sdk.borrowedBytes(.{ .ptr = result.ptr, .len = result.len }) catch
                return error.SavedSessionDeleteFailed;
            const refusal = try decodeDelete(Refusal, allocator, bytes);
            defer refusal.deinit();
            if (std.mem.eql(u8, refusal.value.@"error", "session_not_found")) return;
            return error.SavedSessionDeleteFailed;
        },
        .invalid_state => return error.SavedSessionStoreUnavailable,
        .out_of_memory => return error.OutOfMemory,
        else => return error.SavedSessionDeleteFailed,
    }
}

fn decode(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8) ReadError!std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.SavedSessionUnreadable,
    };
}

fn decodeDelete(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8) DeleteError!std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.SavedSessionDeleteFailed,
    };
}

fn release(api: sdk.Api, buffer: *wire.OwnedBytesV1) void {
    if (buffer.ptr != null or buffer.len != 0) api.bufferRelease()(buffer);
}
