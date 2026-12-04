//! Reads of an AgentCore saved session through the `transcript` table.
//!
//! The table answers in JSON the SDK leaves untyped, so the fields MetaWork
//! reads from it are declared here, once.

const std = @import("std");
const sdk = @import("metask_agentcore");
const surface = @import("agent_contract").surface;

const wire = sdk.types;

pub const ReadError = error{ OutOfMemory, SavedSessionUnreadable };

const Page = struct {
    total: u64,
};

const Refusal = struct {
    @"error": []const u8,
};

/// Messages in the saved session `id` of the Workspace at `cwd`.
///
/// Zero when AgentCore has not written the session yet: it creates the
/// record with the first Run, not with the Session.
pub fn messageCount(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
    id: surface.SavedSessionId,
) ReadError!u64 {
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
            return page.value.total;
        },
        .invalid_argument => {
            const refusal = try decode(Refusal, allocator, bytes);
            defer refusal.deinit();
            if (std.mem.eql(u8, refusal.value.@"error", "session_not_found")) return 0;
            return error.SavedSessionUnreadable;
        },
        .out_of_memory => return error.OutOfMemory,
        else => return error.SavedSessionUnreadable,
    }
}

fn decode(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8) ReadError!std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.SavedSessionUnreadable,
    };
}

fn release(api: sdk.Api, buffer: *wire.OwnedBytesV1) void {
    if (buffer.ptr != null or buffer.len != 0) api.bufferRelease()(buffer);
}
