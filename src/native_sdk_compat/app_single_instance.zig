//! Narrow Application compatibility seam for app-instance coordination.
//!
//! Native SDK has no single-instance API MetaWork can use (the
//! `app_single_instance` entry of docs/architecture.md). This seam owns only
//! what needs the OS directly: the local transport and its peer boundary, the
//! fixed prompt shown before the Native runtime exists, the installed-target
//! lookup and the previous-process observation.
//! Application owns the data-root lease, request semantics, the launch's time
//! budget, failure categories and their text, queuing, main-thread wake and
//! window effects.

const builtin = @import("builtin");
const std = @import("std");

const Platform = switch (builtin.os.tag) {
    .windows => @import("app_single_instance/windows.zig"),
    .macos => @import("app_single_instance/macos.zig"),
    else => struct {
        pub const Server = struct {
            pub fn init(
                _: std.mem.Allocator,
                _: []const u8,
                _: Handler,
            ) !@This() {
                return error.Unavailable;
            }
            pub fn stop(_: *@This()) void {}
            pub fn deinit(_: *@This()) void {}
        };
        pub fn forward(
            _: std.mem.Allocator,
            _: []const u8,
            _: []const u8,
            _: []u8,
            _: Until,
        ) !usize {
            return error.Unavailable;
        }
        pub fn showLaunchFailure(_: [:0]const u8) void {}
    },
};

pub const max_transport_request_bytes: usize = 64 * 1024;
pub const max_transport_response_bytes: usize = 256;

pub const ForwardError = std.mem.Allocator.Error || error{
    InvalidFrame,
    EndpointUnavailable,
    TransferFailed,
    ResponseTimeout,
    SecurityUnavailable,
    EndpointNameTooLong,
    NoSpaceLeft,
    InvalidUtf8,
    Unavailable,
};

/// The point on the awake clock where the transport stops waiting. The
/// caller chooses it; the transport only counts down to it.
pub const Until = struct {
    io: std.Io,
    end: std.Io.Clock.Timestamp,

    pub fn remainingMs(self: Until) u31 {
        return @intCast(std.math.clamp(self.end.durationFromNow(self.io).raw.toMilliseconds(), 0, std.math.maxInt(u31)));
    }
};

pub const Handler = struct {
    state: *anyopaque,
    handle_fn: *const fn (*anyopaque, []const u8, []u8) usize,

    pub fn handle(self: Handler, request: []const u8, response: []u8) usize {
        return self.handle_fn(self.state, request, response);
    }
};

pub const Server = Platform.Server;
pub const platform = Platform;

pub fn forward(
    allocator: std.mem.Allocator,
    canonical_data_root: []const u8,
    request: []const u8,
    response: []u8,
    until: Until,
) ForwardError!usize {
    if (request.len == 0 or request.len > max_transport_request_bytes or
        response.len < max_transport_response_bytes)
        return error.InvalidFrame;
    return Platform.forward(
        allocator,
        canonical_data_root,
        request,
        response[0..max_transport_response_bytes],
        until,
    );
}

/// The one system prompt a launch can show before the Native runtime exists.
/// Application chooses the text.
pub fn showLaunchFailure(message: [:0]const u8) void {
    Platform.showLaunchFailure(message);
}

test "selected platform transport surface is semantically complete" {
    std.testing.refAllDecls(Platform);
}

fn echoRequest(_: *anyopaque, request: []const u8, response: []u8) usize {
    if (response.len < request.len) return 0;
    @memcpy(response[0..request.len], request);
    return request.len;
}

test "local transport forwards one bounded frame to the primary" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var marker: u8 = 0;
    var server = try Server.init(std.testing.allocator, root, .{
        .state = &marker,
        .handle_fn = echoRequest,
    });
    defer server.deinit();
    var response: [max_transport_response_bytes]u8 = undefined;
    const request = "activation-frame";
    const response_len = try forward(
        std.testing.allocator,
        root,
        request,
        &response,
        .{ .io = std.testing.io, .end = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(3000) }) },
    );
    try std.testing.expectEqualStrings(request, response[0..response_len]);
}

test "Windows listener stop always wakes an idle synchronous accept" {
    if (builtin.os.tag != .windows) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var marker: u8 = 0;
    for (0..64) |_| {
        var server = try Server.init(std.testing.allocator, root, .{
            .state = &marker,
            .handle_fn = echoRequest,
        });
        server.deinit();
    }
}
