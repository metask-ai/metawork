//! The web pages the Task panel shows, as the Renderer sees them: the port
//! Application manages them through and the one event that reports them. A
//! page is known by the identity the Renderer gave its tab; which native view
//! shows it stays with Application.

const std = @import("std");
const handlers = @import("handlers.zig");
const product_control = @import("metawork_product_control");

pub const event_name = "metawork:web-page";

/// Where the interface leaves room for the page, in its own CSS pixels, and
/// how many device pixels each of them is.
pub const Bounds = product_control.PageBounds;

pub fn parseBounds(wire: handlers.WebPageBounds) !Bounds {
    const limit = 100_000;
    const values = [_]f64{ wire.x, wire.y, wire.width, wire.height };
    for (values) |value| if (!std.math.isFinite(value) or value < 0 or value > limit) return error.InvalidBridgePayload;
    if (wire.width < 1 or wire.height < 1) return error.InvalidBridgePayload;
    if (!std.math.isFinite(wire.scale) or wire.scale < 0.1 or wire.scale > 32) return error.InvalidBridgePayload;
    return .{ .x = wire.x, .y = wire.y, .width = wire.width, .height = wire.height, .scale = wire.scale };
}

pub const Action = enum { back, forward, reload, stop };

pub const Outcome = enum {
    /// Application took the request; what comes of it arrives as an event.
    accepted,
    /// The address is not one a page may open.
    rejected,
    /// Application no longer holds this page.
    missing,
    /// The platform could not do it.
    unavailable,
};

/// Application's port. Every call runs on the main thread, for the connected
/// window. An error is answered as `unavailable` and recorded.
pub const Host = struct {
    context: *anyopaque,
    open_fn: *const fn (*anyopaque, page: u64, url: []const u8, Bounds) anyerror!Outcome,
    /// Null bounds hide the page.
    place_fn: *const fn (*anyopaque, page: u64, ?Bounds) anyerror!Outcome,
    act_fn: *const fn (*anyopaque, page: u64, Action) anyerror!Outcome,
    close_fn: *const fn (*anyopaque, page: u64) void,
    /// Closes every page: the interface that opened them is gone.
    reset_fn: *const fn (*anyopaque) void,
};

pub const Problem = enum {
    network,
    host_not_found,
    timeout,
    certificate,
    other,
    /// The process that showed the page ended.
    ended,
};

/// What a page that may read its file alone has asked for beside it, which
/// it was refused either way.
pub const Beside = enum {
    /// Only files that are not there.
    absent,
    /// A file that is there: the page is incomplete here.
    withheld,
};

pub const State = struct {
    /// Null while the page shows a file, and when its address is too long to
    /// report.
    address: ?[]const u8,
    /// The Workspace file the page shows, by its path there. Where it is
    /// served from is Application's, and is never told.
    file: ?[]const u8 = null,
    /// Null while the page has asked for nothing beside its file. The page
    /// is not to learn which it is, so the interface gives both one room.
    beside: ?Beside = null,
    title: []const u8 = "",
    loading: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    problem: ?Problem = null,
};

pub const Event = union(enum) {
    state: State,
    /// The page asked for a window of its own at this address.
    new_window: []const u8,
    /// The page asked for a window of its own on this file of its Workspace.
    file_window: []const u8,
    /// The page started a download, which MetaWork does not take.
    download_refused,
    /// Application closed the page: to make room for another, or because the
    /// file it showed may no longer be read.
    released,
};

/// Writes the event's detail. A title or an address that does not fit is
/// left out rather than cut.
pub fn encodeEvent(buffer: []u8, generation: u64, page: u64, event: Event) std.Io.Writer.Error![]const u8 {
    switch (event) {
        .state => |state| {
            var shown = state;
            if (!std.unicode.utf8ValidateSlice(shown.title)) shown.title = "";
            if (shown.address) |address| if (!std.unicode.utf8ValidateSlice(address)) {
                shown.address = null;
            };
            return write(buffer, generation, page, .{ .state = shown }) catch {
                shown.title = "";
                return write(buffer, generation, page, .{ .state = shown }) catch {
                    shown.address = null;
                    shown.file = null;
                    return write(buffer, generation, page, .{ .state = shown });
                };
            };
        },
        else => return write(buffer, generation, page, event),
    }
}

fn write(buffer: []u8, generation: u64, page: u64, event: Event) std.Io.Writer.Error![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    var json: std.json.Stringify = .{ .writer = &writer };
    try json.beginObject();
    try json.objectField("generation");
    try json.print("\"{d}\"", .{generation});
    try json.objectField("pageId");
    try json.print("\"{d}\"", .{page});
    try json.objectField("kind");
    try json.write(std.meta.activeTag(event));
    switch (event) {
        .state => |state| {
            try json.objectField("address");
            try json.write(state.address);
            try json.objectField("file");
            try json.write(state.file);
            try json.objectField("beside");
            try json.write(state.beside);
            try json.objectField("title");
            try json.write(state.title);
            try json.objectField("loading");
            try json.write(state.loading);
            try json.objectField("canGoBack");
            try json.write(state.can_go_back);
            try json.objectField("canGoForward");
            try json.write(state.can_go_forward);
            try json.objectField("problem");
            try json.write(state.problem);
        },
        .new_window => |address| {
            try json.objectField("address");
            try json.write(address);
        },
        .file_window => |file| {
            try json.objectField("file");
            try json.write(file);
        },
        .download_refused, .released => {},
    }
    try json.endObject();
    return writer.buffered();
}

test "web page events carry the connection, the page and only what fits" {
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"generation\":\"3\",\"pageId\":\"7\",\"kind\":\"state\",\"address\":\"https://example.com/\",\"file\":null,\"beside\":null,\"title\":\"A \\\"page\\\"\",\"loading\":true,\"canGoBack\":false,\"canGoForward\":true,\"problem\":null}",
        try encodeEvent(&buffer, 3, 7, .{ .state = .{ .address = "https://example.com/", .title = "A \"page\"", .loading = true, .can_go_forward = true } }),
    );
    try std.testing.expectEqualStrings(
        "{\"generation\":\"3\",\"pageId\":\"7\",\"kind\":\"new_window\",\"address\":\"https://example.com/b\"}",
        try encodeEvent(&buffer, 3, 7, .{ .new_window = "https://example.com/b" }),
    );
    try std.testing.expectEqualStrings(
        "{\"generation\":\"3\",\"pageId\":\"7\",\"kind\":\"state\",\"address\":null,\"file\":\"site/季报.html\",\"beside\":\"withheld\",\"title\":\"\",\"loading\":false,\"canGoBack\":false,\"canGoForward\":false,\"problem\":null}",
        try encodeEvent(&buffer, 3, 7, .{ .state = .{ .address = null, .file = "site/季报.html", .beside = .withheld } }),
    );
    try std.testing.expectEqualStrings(
        "{\"generation\":\"3\",\"pageId\":\"7\",\"kind\":\"file_window\",\"file\":\"site/b.html\"}",
        try encodeEvent(&buffer, 3, 7, .{ .file_window = "site/b.html" }),
    );
    try std.testing.expectEqualStrings(
        "{\"generation\":\"3\",\"pageId\":\"7\",\"kind\":\"download_refused\"}",
        try encodeEvent(&buffer, 3, 7, .download_refused),
    );

    const long = "https://example.com/" ++ "a" ** 600;
    const title = "t" ** 600;
    const Read = struct {
        address: ?[]const u8,
        title: []const u8,
        problem: ?Problem,

        fn read(detail: []const u8) !std.json.Parsed(@This()) {
            return std.json.parseFromSlice(@This(), std.testing.allocator, detail, .{ .ignore_unknown_fields = true });
        }
    };
    var untitled = try Read.read(try encodeEvent(&buffer, 1, 1, .{ .state = .{ .address = "https://example.com/", .title = title, .problem = .timeout } }));
    defer untitled.deinit();
    try std.testing.expectEqualStrings("https://example.com/", untitled.value.address.?);
    try std.testing.expectEqualStrings("", untitled.value.title);
    try std.testing.expectEqual(Problem.timeout, untitled.value.problem.?);
    var unaddressed = try Read.read(try encodeEvent(&buffer, 1, 1, .{ .state = .{ .address = long, .title = "\xff" } }));
    defer unaddressed.deinit();
    try std.testing.expect(unaddressed.value.address == null);
    try std.testing.expectEqualStrings("", unaddressed.value.title);
}

test "web page bounds are finite, on the window and at least a pixel" {
    const good: handlers.WebPageBounds = .{ .x = 0, .y = 44.5, .width = 400, .height = 600, .scale = 1.5 };
    try std.testing.expectEqual(@as(f64, 44.5), (try parseBounds(good)).y);
    inline for (.{ .{ "x", -1 }, .{ "y", std.math.nan(f64) }, .{ "width", 0.5 }, .{ "height", std.math.inf(f64) }, .{ "scale", 0 }, .{ "x", 1e9 } }) |case| {
        var bad = good;
        @field(bad, case[0]) = case[1];
        try std.testing.expectError(error.InvalidBridgePayload, parseBounds(bad));
    }
}
