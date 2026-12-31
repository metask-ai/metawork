//! Handing a shared Session over, from the side that has it: what AgentCore is
//! asked and what it answers. When to ask is Product's.

const std = @import("std");
const saved_session = @import("saved_session.zig");
const Product = @import("shared_access.zig").Product;
const Refusal = saved_session.Refusal;

/// The characters AgentCore gives a request.
pub const RequestId = [16]u8;

/// A short text kept by value, so an answer needs no owner.
fn Text(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        bytes: [capacity]u8 = @splat(0),
        len: u16 = 0,

        /// Null for one that is empty, too long, or not printable ASCII.
        pub fn of(value: []const u8) ?Self {
            if (value.len == 0 or value.len > capacity) return null;
            for (value) |byte| if (!std.ascii.isPrint(byte)) return null;
            var self: Self = .{ .len = @intCast(value.len) };
            @memcpy(self.bytes[0..value.len], value);
            return self;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..@min(self.len, capacity)];
        }
    };
}

pub const ContentId = Text(256);

/// Somebody waiting for the Session.
pub const Request = struct {
    id: RequestId,
    product: Product,
};

pub const Poll = union(enum) {
    none,
    request: Request,
    failed: Refusal,
};

pub const Polled = struct {
    route_id: u64,
    poll: Poll,
};

pub const Answer = union(enum) {
    decline: struct { id: RequestId, reason: enum { host_queue, host_busy } },
    /// For somebody's request, or null when MetaWork lets go by itself.
    prepare_yield: ?RequestId,
    abort_yield,
};

pub const NotReady = enum {
    run,
    compact,
    awaiting_user,
    background_job,
    /// The last turn could not be saved to the shared copy, nor could it now.
    share_copy_unsaved,
    /// Something short is under way.
    retry_later,
    /// Whoever asked no longer waits.
    request_cancelled,
};

pub const Result = union(enum) {
    /// `decline` and `abort_yield` went through.
    done,
    /// The Session takes no more work. Close it, or `abort_yield`.
    ready: struct {
        /// The shared copy as it is let go.
        content_id: ContentId,
        /// Scheduled prompts that end with it.
        wakeups: u32,
    },
    not_ready: NotReady,
    failed: Refusal,
};

/// MetaWork's own plans open a Task each and never belong to a Session.
pub const poll_request = "{\"action\":\"poll\",\"host_wakeups\":0}";

pub const max_request_bytes = 128;

pub fn encodeAnswer(answer: Answer, buffer: *[max_request_bytes]u8) []const u8 {
    return switch (answer) {
        .decline => |decline| std.fmt.bufPrint(buffer, "{{\"action\":\"decline\",\"request_id\":\"{s}\",\"reason\":\"{s}\"}}", .{ &decline.id, @tagName(decline.reason) }),
        .prepare_yield => |request| if (request) |id|
            std.fmt.bufPrint(buffer, "{{\"action\":\"prepare_yield\",\"request_id\":\"{s}\"}}", .{&id})
        else
            std.fmt.bufPrint(buffer, "{{\"action\":\"prepare_yield\",\"request_id\":null}}", .{}),
        .abort_yield => std.fmt.bufPrint(buffer, "{{\"action\":\"abort_yield\",\"reason\":\"host_busy\"}}", .{}),
    } catch unreachable;
}

pub fn decodePoll(allocator: std.mem.Allocator, encoded: []const u8) Poll {
    const Body = struct { request: ?struct { request_id: []const u8, requester_product: []const u8 } };
    const parsed = std.json.parseFromSlice(Body, allocator, encoded, .{ .ignore_unknown_fields = true }) catch return .{ .failed = .other };
    defer parsed.deinit();
    const request = parsed.value.request orelse return .none;
    return .{ .request = .{
        .id = requestId(request.request_id) orelse return .{ .failed = .other },
        .product = .of(request.requester_product),
    } };
}

pub fn decodeYield(allocator: std.mem.Allocator, encoded: []const u8) Result {
    const Body = struct { ready: bool, reason: ?[]const u8 = null, content_id: ?[]const u8 = null, wakeups: u32 = 0 };
    const parsed = std.json.parseFromSlice(Body, allocator, encoded, .{ .ignore_unknown_fields = true }) catch return .{ .failed = .other };
    defer parsed.deinit();
    const body = parsed.value;
    if (body.ready) return .{ .ready = .{
        .content_id = ContentId.of(body.content_id orelse "") orelse return .{ .failed = .other },
        .wakeups = body.wakeups,
    } };
    return .{ .not_ready = std.meta.stringToEnum(NotReady, body.reason orelse "") orelse return .{ .failed = .other } };
}

/// It goes back into a request as it came, so only AgentCore's own form.
fn requestId(text: []const u8) ?RequestId {
    if (text.len != @sizeOf(RequestId)) return null;
    for (text) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return text[0..@sizeOf(RequestId)].*;
}

const testing = std.testing;

test "a request is read, and one MetaWork cannot answer is a failure" {
    const id = "0123456789abcdef".*;
    try testing.expectEqualDeep(Poll.none, decodePoll(testing.allocator, "{\"request\":null}"));
    const poll = decodePoll(testing.allocator, "{\"request\":{\"request_id\":\"0123456789abcdef\",\"requester_product\":\"metacodes\",\"requested_at_ms\":1}}");
    try testing.expectEqual(id, poll.request.id);
    try testing.expectEqual(Product.metacodes, poll.request.product);
    // A name nobody knows is not shown, and does not hide the request.
    const unnamed = decodePoll(testing.allocator, "{\"request\":{\"request_id\":\"0123456789abcdef\",\"requester_product\":\"a\\u0007b\",\"requested_at_ms\":1}}");
    try testing.expectEqual(Product.other, unnamed.request.product);
    for ([_][]const u8{
        "",
        "{}",
        "{\"request\":{\"request_id\":\"short\",\"requester_product\":\"metacodes\"}}",
        "{\"request\":{\"request_id\":\"0123456789abcde\\\"\",\"requester_product\":\"metacodes\"}}",
    }) |encoded| try testing.expectEqualDeep(Poll{ .failed = .other }, decodePoll(testing.allocator, encoded));
}

test "letting go is ready with a version, or not for a reason" {
    const ready = decodeYield(testing.allocator, "{\"ready\":true,\"wakeups\":2,\"content_id\":\"12:ab:cd\"}");
    try testing.expectEqualStrings("12:ab:cd", ready.ready.content_id.slice());
    try testing.expectEqual(@as(u32, 2), ready.ready.wakeups);
    for (std.enums.values(NotReady)) |reason| {
        var buffer: [96]u8 = undefined;
        const encoded = try std.fmt.bufPrint(&buffer, "{{\"ready\":false,\"reason\":\"{s}\"}}", .{@tagName(reason)});
        try testing.expectEqualDeep(Result{ .not_ready = reason }, decodeYield(testing.allocator, encoded));
    }
    // A reason nobody knows is not a readiness, and neither is one without a
    // version.
    for ([_][]const u8{ "", "{\"ready\":false,\"reason\":\"later\"}", "{\"ready\":false}", "{\"ready\":true,\"wakeups\":0}" }) |encoded|
        try testing.expectEqualDeep(Result{ .failed = .other }, decodeYield(testing.allocator, encoded));
}

test "what is asked is AgentCore's JSON" {
    const id = "0123456789abcdef".*;
    for ([_]struct { Answer, []const u8 }{
        .{ .{ .decline = .{ .id = id, .reason = .host_queue } }, "{\"action\":\"decline\",\"request_id\":\"0123456789abcdef\",\"reason\":\"host_queue\"}" },
        .{ .{ .prepare_yield = id }, "{\"action\":\"prepare_yield\",\"request_id\":\"0123456789abcdef\"}" },
        .{ .{ .prepare_yield = null }, "{\"action\":\"prepare_yield\",\"request_id\":null}" },
        .{ .abort_yield, "{\"action\":\"abort_yield\",\"reason\":\"host_busy\"}" },
    }) |case| {
        var buffer: [max_request_bytes]u8 = undefined;
        try testing.expectEqualStrings(case[1], encodeAnswer(case[0], &buffer));
    }
}
