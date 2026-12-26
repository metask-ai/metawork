//! Answers the loads of what a preview hands over. A preview names each image,
//! video or audio file it hands over by an address under the interface's own
//! asset origin; the SDK asks here what to serve for one, on the main thread,
//! and streams the file itself. Only the main WebView may load one, and Product
//! judges each load again: an address is a name, never a right.

const std = @import("std");
const builtin = @import("builtin");
const native_sdk = @import("native_sdk");
const runner = @import("runner");
const bridge_api = @import("metawork_bridge");
const app_window = @import("window.zig");

const WebResource = runner.WebResource;

/// The first segment of every address, which no asset of the interface has.
pub const prefix = "/preview/";
const token_len = 48;

pub const Resource = struct {
    dispatcher: *bridge_api.Dispatcher,
    /// The runtime the views belong to, once it runs.
    runtime: *const ?*native_sdk.Runtime,
    /// Another origin the interface is served from: a development server's.
    page_origin: ?[]const u8 = null,

    pub fn handler(self: *Resource) WebResource {
        return .{ .prefix = prefix, .context = self, .on_request = receive };
    }

    fn receive(context: ?*anyopaque, request: WebResource.Request) void {
        const self: *Resource = @ptrCast(@alignCast(context.?));
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var headers: [3]WebResource.Header = undefined;
        const response = self.answer(request, &path, &headers);
        // The SDK ends a request it cannot answer with the WebView's page.
        request.responder.respond(response) catch
            request.responder.respond(.{ .status = .{ .code = 500 } }) catch {};
    }

    /// What `request` gets, borrowing `path` and `headers`.
    fn answer(self: *const Resource, request: WebResource.Request, path: []u8, headers: *[3]WebResource.Header) WebResource.Response {
        if (!self.fromMainWebView(request)) return refuse(403);
        if (!std.mem.eql(u8, request.method, "GET") and !std.mem.eql(u8, request.method, "HEAD")) return refuse(405);
        const token = tokenOf(request) orelse return refuse(404);
        const copy = self.dispatcher.previewCopy(app_window.main_window_id, token, path) orelse return refuse(404);
        headers[0] = .{ .name = "Cache-Control", .value = "no-store" };
        headers[1] = .{ .name = "X-Content-Type-Options", .value = "nosniff" };
        var count: usize = 2;
        if (self.page_origin) |origin| {
            headers[2] = .{ .name = "Access-Control-Allow-Origin", .value = origin };
            count = 3;
        }
        return .{ .file = .{ .path = copy.path, .content_type = copy.media_type, .headers = headers[0..count] } };
    }

    /// A web page the Task panel shows is a view of the same window.
    fn fromMainWebView(self: *const Resource, request: WebResource.Request) bool {
        const window_id = request.window_id orelse return false;
        const view_id = request.view_id orelse return false;
        if (window_id != app_window.main_window_id) return false;
        const runtime = self.runtime.* orelse return false;
        var buffer: [native_sdk.platform.max_views]native_sdk.platform.ViewInfo = undefined;
        for (runtime.listViews(window_id, &buffer)) |view| {
            if (std.mem.eql(u8, view.label, "main")) return view.id == view_id;
        }
        return false;
    }
};

fn refuse(code: u16) WebResource.Response {
    return .{ .status = .{ .code = code } };
}

fn tokenOf(request: WebResource.Request) ?[]const u8 {
    if (request.query.len != 0 or !std.mem.startsWith(u8, request.path, prefix)) return null;
    const token = request.path[prefix.len..];
    if (token.len != token_len) return null;
    for (token) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return token;
}

const testing = std.testing;
const product_control = @import("metawork_product_control");

test "file preview resources answer the main WebView alone, for the addresses in use" {
    const Host = struct {
        fn wake(_: ?*anyopaque) !void {}
        fn emit(_: ?*anyopaque, _: u64, _: []const u8, _: []const u8) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn main(_: ?*anyopaque) bool {
            return true;
        }
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn random(_: ?*anyopaque, bytes: []u8) bool {
            @memset(bytes, 0xa1);
            return true;
        }
        var answers: usize = 0;
        fn answered(_: *anyopaque, _: native_sdk.bridge.Source, _: []const u8) !void {
            answers += 1;
        }
    };
    const token = "a1" ** 24;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "image.jpg", .data = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00" ++ "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9" });
    var copies: product_control.TestSupport.PreviewCopyDirectory = undefined;
    try copies.init();
    defer copies.deinit();
    const control = try testing.allocator.create(product_control.Runtime);
    defer testing.allocator.destroy(control);
    try product_control.TestSupport.filePreviewFixture(control, root);
    defer control.deinit();
    product_control.TestSupport.setPreviewCopies(control, copies.copies());
    var dispatcher = try bridge_api.Dispatcher.init(testing.allocator, control, undefined, undefined, .{
        .context = null,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .random_fn = Host.random,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, app_window.main_window_id);
    defer dispatcher.deinit();
    _ = try dispatcher.delivery.connect(app_window.main_window_id, .{ .emit_fn = Host.emit, .start_timer_fn = Host.timer, .cancel_timer_fn = Host.cancel });

    const harness = try native_sdk.TestHarness().create(testing.allocator, .{});
    defer harness.destroy(testing.allocator);
    var runtime: ?*native_sdk.Runtime = &harness.runtime;
    harness.runtime.options.security.webviews = &@import("web_pages.zig").policies;
    _ = try harness.runtime.createWindow(.{ .id = app_window.main_window_id, .label = "main", .source = .html("") });
    const page = try harness.runtime.createView(.{ .label = "web-page-1", .kind = .webview, .url = "https://example.com/", .frame = .init(0, 0, 10, 10) });
    var views: [4]native_sdk.platform.ViewInfo = undefined;
    const main_view = for (harness.runtime.listViews(app_window.main_window_id, &views)) |view| {
        if (std.mem.eql(u8, view.label, "main")) break view.id;
    } else return error.MainViewMissing;
    try testing.expect(page.id != main_view);

    var resource: Resource = .{ .dispatcher = &dispatcher, .runtime = &runtime };
    try resource.handler().validate();
    var base: [128]u8 = undefined;
    dispatcher.setPreviewAddresses(try resource.handler().absoluteUrl(&base));
    const native = dispatcher.register(bridge_api.policy.product(.release));
    const open = native.async_registry.find("metawork.files.preview").?;
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = app_window.main_window_id };
    var context: u8 = 0;
    Host.answers = 0;
    try open.invoke_fn(open.context, .{ .request = .{ .id = "open", .command = "metawork.files.preview", .payload = "{\"generation\":\"1\",\"previewId\":\"1\",\"target\":{\"kind\":\"reference\",\"taskId\":\"3\",\"runId\":\"7\",\"fileReferenceId\":\"file-3-1-1-1\"}}" }, .source = source }, .{ .context = &context, .source = source, .respond_fn = Host.answered });
    for (0..5000) |_| {
        control.drainFilePreviewCompletions(dispatcher.filePreviewSink());
        if (Host.answers != 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }

    const Case = struct { code: u16, window: ?u64 = app_window.main_window_id, view: ?u64, method: []const u8 = "GET", path: []const u8 = prefix ++ token, query: []const u8 = "" };
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var headers: [3]WebResource.Header = undefined;
    for ([_]Case{
        // A web page beside the interface, and a view the SDK cannot name,
        // learn not even whether the address is in use.
        .{ .code = 403, .view = page.id },
        .{ .code = 403, .view = page.id, .path = prefix ++ "b2" ** 24 },
        .{ .code = 403, .view = null },
        .{ .code = 403, .view = main_view, .window = null },
        .{ .code = 403, .view = main_view, .window = 2 },
        .{ .code = 405, .view = main_view, .method = "POST" },
        .{ .code = 404, .view = main_view, .path = prefix ++ "b2" ** 24 },
        .{ .code = 404, .view = main_view, .path = prefix ++ token ++ "0" },
        .{ .code = 404, .view = main_view, .path = prefix ++ "A1" ** 24 },
        .{ .code = 404, .view = main_view, .path = prefix ++ "..%2f..%2fimage.jpg" },
        .{ .code = 404, .view = main_view, .query = "x=1" },
        .{ .code = 200, .view = main_view },
        .{ .code = 200, .view = main_view, .method = "HEAD" },
    }) |case| {
        const response = resource.answer(.{ .responder = .{ .id = 0 }, .window_id = case.window, .view_id = case.view, .method = case.method, .path = case.path, .query = case.query, .headers = &.{} }, &path, &headers);
        switch (response) {
            .status => |status| try testing.expectEqual(case.code, status.code),
            .file => |file| {
                try testing.expectEqual(case.code, 200);
                try testing.expectEqualStrings("image/jpeg", file.content_type);
                try testing.expect(std.mem.startsWith(u8, file.path, copies.path));
                try testing.expectEqual(@as(usize, 2), file.headers.len);
                try testing.expectEqualStrings("no-store", file.headers[0].value);
            },
        }
    }
    // Only an interface a development server serves is let read across origins.
    resource.page_origin = bridge_api.policy.developmentPageOrigin(.development);
    const development = resource.answer(.{ .responder = .{ .id = 0 }, .window_id = app_window.main_window_id, .view_id = main_view, .method = "GET", .path = prefix ++ token, .query = "", .headers = &.{} }, &path, &headers);
    try testing.expectEqualStrings("Access-Control-Allow-Origin", development.file.headers[2].name);
    try testing.expectEqualStrings("http://127.0.0.1:5173", development.file.headers[2].value);
    try testing.expect(bridge_api.policy.developmentPageOrigin(.release) == null);
    dispatcher.settleFilePreviewsForShutdown();
    try testing.expectEqual(@as(usize, 0), try copies.count());
}

test "file preview copies a crash left are deleted at the next start, and nothing else is" {
    const io = testing.io;
    const data_directories = @import("data_directories.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const place = try data_directories.path(testing.allocator, root, .previews);
    defer testing.allocator.free(place);
    var engine: @import("metawork_fs_engine").Engine = undefined;
    engine.init(io);
    defer engine.deinit();
    const files = engine.files(@intFromEnum(@import("fs_clients.zig").Client.previews));
    const directory = try data_directories.open(io, files, place, .{});
    defer directory.close(io);
    const copies: product_control.FilePreviewCopies = .{ .files = files, .dir = directory, .path = place };
    // Two launches' worth, never discarded.
    for (0..2) |_| {
        var staged = try copies.files.stage(io, copies.dir, product_control.FilePreviewCopies.prefix, null);
        try staged.file.writePositionalAll(io, "content", 0);
        staged.file.close(io);
    }
    try directory.writeFile(io, .{ .sub_path = "kept.txt", .data = "not a copy" });
    try testing.expectEqual(@as(u32, 2), files.sweep(io, directory, product_control.FilePreviewCopies.prefix).removed);
    _ = try directory.statFile(io, "kept.txt", .{});
}
