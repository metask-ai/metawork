//! The web pages the Task panel shows. Application owns the native views: a
//! fixed set of child WebViews of the main window, without a Bridge, that
//! nothing else creates, moves, shows or closes. The Renderer names a page
//! by its tab's identity and never a view, so no request reaches the main
//! WebView. What a page reports is told to the Renderer and kept nowhere
//! else: no address or title goes to the logs, the Snapshot or history.
//!
//! A page can show a file of a Workspace, from the file's local web site
//! (web_site.zig). Product has admitted the file by then. The Renderer is
//! told the file and never the site: while a page is on its own site, what
//! is reported of it is the file its address names.

const std = @import("std");
const native_sdk = @import("native_sdk");
const bridge_api = @import("metawork_bridge");
const app_window = @import("window.zig");
const web_site = @import("web_site.zig");

const web_page = bridge_api.web_page;
const window_id = app_window.main_window_id;

/// The pages open at once. One more closes the page seen longest ago, which
/// loads again when its tab is shown.
pub const capacity = 6;

const labels = init: {
    var result: [capacity][]const u8 = undefined;
    for (&result, 1..) |*label, number| label.* = std.fmt.comptimePrint("web-page-{d}", .{number});
    break :init result;
};

/// What the pages may open and ask for, which the runner takes with the rest
/// of its security options. The SDK matches a policy by its view's label:
/// these reach every web address, and the main WebView's rules stay as they
/// are.
pub const policies = init: {
    var result: [capacity]native_sdk.WebViewPolicy = undefined;
    for (&result, labels) |*policy, label| policy.* = .{
        .label = label,
        .allowed_origins = &.{"*"},
        .permissions = .{
            .camera = .deny,
            .microphone = .deny,
            .geolocation = .deny,
            .notifications = .deny,
            .clipboard_read = .deny,
        },
    };
    break :init result;
};

fn Text(comptime limit: usize) type {
    return struct {
        bytes: [limit]u8 = undefined,
        len: usize = 0,

        fn set(self: *@This(), value: []const u8) void {
            self.len = if (value.len <= limit) value.len else 0;
            @memcpy(self.bytes[0..self.len], value[0..self.len]);
        }

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

const Address = Text(native_sdk.platform.max_webview_url_bytes);

/// A file's path in its Workspace, as Product admits one.
const max_file_bytes = 4096;
/// Room for the path of any file a site can name.
const FileName = [max_file_bytes + web_site.max_file_name_bytes]u8;

/// The file a page was opened for, and the site it shows it from.
const File = struct {
    /// Held until the page is done with it, so the site keeps serving.
    site: web_site.Prepared,
    path: Text(max_file_bytes),

    /// The file at an address of the page's own site; null for any other
    /// address. An address that names no file is a route a script gave the
    /// page: that is still the file the page was opened for.
    fn at(self: *const File, address: []const u8, storage: *FileName) ?[]const u8 {
        if (!self.site.owns(address)) return null;
        return self.named(address, storage) orelse self.path.slice();
    }

    fn named(self: *const File, address: []const u8, storage: *FileName) ?[]const u8 {
        var below: [web_site.max_file_name_bytes]u8 = undefined;
        const name = self.site.fileAt(address, &below) orelse return null;
        const path = self.path.slice();
        const folder = path[0..if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0];
        return std.fmt.bufPrint(storage, "{s}{s}", .{ folder, name }) catch null;
    }
};

const Page = struct {
    /// The Renderer's identity for the tab; zero while the view is free.
    id: u64 = 0,
    /// When the page was last shown, against the others.
    seen: u64 = 0,
    frame: native_sdk.geometry.RectF = .init(0, 0, 0, 0),
    /// The Renderer has room for the page and nothing over it.
    placed: bool = false,
    /// The view shows the page itself: something loaded, and not the
    /// engine's own error page.
    presentable: bool = false,
    /// The view is on the screen.
    visible: bool = false,
    /// This page's own view has reported a load. The SDK can still deliver
    /// the end of a download after the view it came from was closed, known
    /// only by the label this page has taken over; a new view's first load
    /// is reported after every one of those.
    reported: bool = false,
    /// The user stopped a load that had nothing to show yet.
    stopped: bool = false,
    /// The address the user asked for and the view has not reached yet.
    requested: Address = .{},
    /// The view has reported a load since that was asked for. A report
    /// already on its way then is of the page before.
    started: bool = false,
    /// The address of the page the view shows, empty when it is too long to
    /// report.
    committed: Address = .{},
    /// The view has shown a page, even one whose address is too long.
    has_committed: bool = false,
    /// The address that could not be opened, or whose process ended.
    failed: Address = .{},
    title: Text(native_sdk.platform.max_webview_title_bytes) = .{},
    /// The file it was opened for. The page can leave it for the web and
    /// come back, so it stays until the page closes or shows another.
    file: ?File = null,
    /// What the page asked for beside that file, as last told.
    beside: web_site.Beside = .nothing,
    loading: bool = false,
    can_go_back: bool = false,
    can_go_forward: bool = false,
    problem: ?web_page.Problem = null,

    /// What could not be opened, else what the user asked for while it
    /// loads, else the page shown. A page that goes elsewhere by itself
    /// keeps its own address until it has. None stands in for another, so
    /// an address the SDK left out is null.
    fn address(self: *const Page) ?[]const u8 {
        const text = if (self.problem != null)
            &self.failed
        else if (self.requested.len != 0 or !self.presentable)
            &self.requested
        else
            &self.committed;
        return if (text.len != 0) text.slice() else null;
    }

    /// The title of the page shown, or of the one whose process ended. What
    /// could not be opened has none, and does not go by the page before.
    fn name(self: *const Page) []const u8 {
        return if (self.presentable or self.problem == .ended) self.title.slice() else "";
    }

    /// A load the user asked for by address starts.
    fn request(self: *Page, url: []const u8) void {
        self.requested.set(url);
        self.failed.len = 0;
        self.problem = null;
        self.started = false;
        self.stopped = false;
        self.loading = true;
    }
};

pub const Sink = struct {
    context: *anyopaque,
    emit_fn: *const fn (*anyopaque, u64, web_page.Event) void,
};

pub const Pages = struct {
    /// Null before the platform starts and after it stops.
    runtime: *const ?*native_sdk.Runtime,
    /// Where the files pages show are served from; none are without it.
    sites: ?*web_site.Sites = null,
    sink: Sink,
    pages: [capacity]Page = @splat(.{}),
    shown: u64 = 0,

    pub fn host(self: *Pages) web_page.Host {
        return .{
            .context = self,
            .open_fn = open,
            .place_fn = place,
            .act_fn = act,
            .close_fn = close,
            .reset_fn = reset,
        };
    }

    fn open(context: *anyopaque, id: u64, url: []const u8, bounds: web_page.Bounds) anyerror!web_page.Outcome {
        const self: *Pages = @ptrCast(@alignCast(context));
        self.report(try self.load(id, url, bounds));
        return .accepted;
    }

    /// Main thread. Shows a file in a page, a new one or one that is open,
    /// from `site`, which is active. Once this returns without an error the
    /// page has taken `site` over, and releases it.
    pub fn openFile(self: *Pages, id: u64, bounds: web_page.Bounds, site: *const web_site.Prepared, path: []const u8) !void {
        if (path.len > max_file_bytes) return error.RestrictedOutput;
        const page = try self.load(id, site.url(), bounds);
        self.letGo(page);
        page.file = .{ .site = site.*, .path = .{} };
        page.file.?.path.set(path);
        self.report(page);
    }

    /// Opens an address in a page. What it reports is the caller's to say.
    fn load(self: *Pages, id: u64, url: []const u8, bounds: web_page.Bounds) !*Page {
        const runtime = self.runtime.* orelse return error.RuntimeUnavailable;
        if (self.find(id)) |index| {
            const page = &self.pages[index];
            _ = try runtime.updateView(window_id, labels[index], .{ .url = url });
            page.request(url);
            return page;
        }
        const index = self.vacate();
        const page = &self.pages[index];
        page.frame = try frameOf(runtime, bounds);
        _ = try runtime.createView(.{
            .window_id = window_id,
            .label = labels[index],
            .kind = .webview,
            .frame = page.frame,
            .layer = 1,
            .visible = false,
            .url = url,
            .bridge_enabled = false,
        });
        page.id = id;
        page.request(url);
        self.touch(page);
        return page;
    }

    fn place(context: *anyopaque, id: u64, bounds: ?web_page.Bounds) anyerror!web_page.Outcome {
        const self: *Pages = @ptrCast(@alignCast(context));
        const runtime = self.runtime.* orelse return error.RuntimeUnavailable;
        const index = self.find(id) orelse return .missing;
        const page = &self.pages[index];
        page.placed = bounds != null;
        if (bounds) |area| {
            // The panel shows one tab, so one page at most is on the window.
            for (&self.pages, 0..) |*other, at| if (at != index and other.placed) {
                other.placed = false;
                try sync(runtime, other, at);
            };
            const frame = try frameOf(runtime, area);
            if (!std.meta.eql(frame, page.frame)) {
                _ = try runtime.updateView(window_id, labels[index], .{ .frame = frame });
                page.frame = frame;
            }
            self.touch(page);
        }
        try sync(runtime, page, index);
        return .accepted;
    }

    fn act(context: *anyopaque, id: u64, action: web_page.Action) anyerror!web_page.Outcome {
        const self: *Pages = @ptrCast(@alignCast(context));
        const runtime = self.runtime.* orelse return error.RuntimeUnavailable;
        const index = self.find(id) orelse return .missing;
        const page = &self.pages[index];
        // Nothing of the page's own is there to reload: its address loads
        // again, which also replaces a view whose process ended. A page may
        // have gone there itself, so the address is judged like a new one.
        if (action == .reload and !page.presentable) if (page.address()) |address| {
            if (!bridge_api.validWebAddress(address)) return .rejected;
            var buffer: Address = .{};
            buffer.set(address);
            _ = try runtime.updateView(window_id, labels[index], .{ .url = buffer.slice() });
            page.request(buffer.slice());
            self.report(page);
            return .accepted;
        };
        page.stopped = action == .stop and !page.presentable;
        try runtime.webViewAction(window_id, labels[index], switch (action) {
            .back => .go_back,
            .forward => .go_forward,
            .reload => .reload,
            .stop => .stop,
        });
        return .accepted;
    }

    fn close(context: *anyopaque, id: u64) void {
        const self: *Pages = @ptrCast(@alignCast(context));
        const index = self.find(id) orelse return;
        self.free(index);
        if (self.runtime.*) |runtime| removeView(runtime, index);
    }

    fn reset(context: *anyopaque) void {
        const self: *Pages = @ptrCast(@alignCast(context));
        self.closeAll();
    }

    /// Before the interface that opened them is replaced or loaded again,
    /// which itself leaves child views where they are.
    pub fn closeAll(self: *Pages) void {
        for (0..capacity) |index| self.free(index);
        // Every view goes, whether or not a page is known to hold it.
        if (self.runtime.*) |runtime| for (0..capacity) |index| removeView(runtime, index);
    }

    /// Main thread, once sites have stopped because their files may no longer
    /// be read: no page goes on showing one. A page that has since gone
    /// elsewhere closes too, as its history leads back there.
    pub fn closeStopped(self: *Pages) void {
        const sites = self.sites orelse return;
        for (&self.pages, 0..) |*page, index| if (page.file) |*file| {
            if (!sites.serving(&file.site)) self.giveUp(index);
        };
    }

    /// Main thread, from the App's event handler.
    pub fn navigated(self: *Pages, event: native_sdk.platform.WebViewNavigationEvent) void {
        const index = self.holder(event.window_id, event.label) orelse return;
        const page = &self.pages[index];
        page.reported = true;
        page.loading = event.loading;
        page.can_go_back = event.can_go_back;
        page.can_go_forward = event.can_go_forward;
        page.title.set(event.title);
        if (event.@"error") |failure| {
            page.problem = switch (failure.reason) {
                .network => .network,
                .host_not_found => .host_not_found,
                .timeout => .timeout,
                .certificate => .certificate,
                .other => .other,
            };
            page.failed.set(failure.url);
            page.requested.len = 0;
            page.presentable = false;
        } else {
            page.problem = null;
            page.failed.len = 0;
            // The SDK reports the last page shown until the next one takes
            // its place, and no address when that is too long to report.
            if (event.url.len != 0 or event.title.len != 0) page.has_committed = true;
            const same = std.mem.eql(u8, event.url, page.committed.slice());
            if (page.has_committed) {
                page.committed.set(event.url);
                // Another page took over, or the load ended on the one
                // before: stopped, or nothing to show.
                if (!same or (!event.loading and page.started)) page.requested.len = 0;
                // A stopped load leaves the engine's error page in the view.
                if (!same or (!event.loading and !page.stopped)) page.presentable = true;
            }
            page.started = page.started or event.loading;
        }
        _ = self.notice(page);
        self.settle(page, index);
    }

    /// Main thread, once a site has news of what its page asked for.
    pub fn besideChanged(self: *Pages) void {
        for (&self.pages) |*page| if (self.notice(page)) self.report(page);
    }

    /// Takes over what the page's site says it asked for beside its file, and
    /// whether that is new. A page that loads again starts over: until it has
    /// loaded, what it was told of before stands unless more is known, so
    /// nothing comes and goes in between.
    fn notice(self: *Pages, page: *Page) bool {
        const sites = self.sites orelse return false;
        const file = if (page.file) |*value| value else return false;
        const now = sites.beside(&file.site);
        const more = @intFromEnum(now.state) > @intFromEnum(page.beside);
        if (!more and (page.loading or !now.settled)) return false;
        defer page.beside = now.state;
        return page.beside != now.state;
    }

    pub fn askedForWindow(self: *Pages, event: native_sdk.platform.WebViewNewWindowEvent) void {
        const index = self.holder(event.window_id, event.label) orelse return;
        const page = &self.pages[index];
        if (page.file) |*file| if (file.site.owns(event.url)) {
            // Its own pages alone may ask for its files: a web page the user
            // went on to from here has no say in them.
            if (!file.site.owns(page.committed.slice())) return;
            var storage: FileName = undefined;
            if (file.named(event.url, &storage)) |path|
                self.sink.emit_fn(self.sink.context, page.id, .{ .file_window = path });
            return;
        };
        if (bridge_api.validWebAddress(event.url))
            self.sink.emit_fn(self.sink.context, page.id, .{ .new_window = event.url });
    }

    /// The app's download policy refuses every download, so one that ends
    /// without a file is one the user has to make elsewhere.
    pub fn downloaded(self: *Pages, event: native_sdk.platform.WebViewDownloadEvent) void {
        const index = self.holder(event.window_id, event.label) orelse return;
        if (!self.pages[index].reported) return;
        if (event.state == .cancelled or event.state == .failed)
            self.sink.emit_fn(self.sink.context, self.pages[index].id, .download_refused);
    }

    /// The process behind the page ended. The page stays, hidden, until the
    /// user loads it again.
    pub fn ended(self: *Pages, event: native_sdk.platform.WebViewProcessGoneEvent) void {
        const index = self.holder(event.window_id, event.label) orelse return;
        const page = &self.pages[index];
        const address: Address = if (page.address()) |value| copied: {
            var copy: Address = .{};
            copy.set(value);
            break :copied copy;
        } else .{};
        page.failed = address;
        page.requested.len = 0;
        page.problem = .ended;
        page.loading = false;
        page.presentable = false;
        self.settle(page, index);
    }

    fn settle(self: *Pages, page: *Page, index: usize) void {
        // A view that cannot be shown or hidden now has a process that is
        // gone or a window that is closing; either is reported on its own.
        if (self.runtime.*) |runtime| sync(runtime, page, index) catch {};
        self.report(page);
    }

    fn report(self: *Pages, page: *const Page) void {
        var storage: FileName = undefined;
        const address = page.address();
        const shown = if (page.file) |*file| (if (address) |value| file.at(value, &storage) else null) else null;
        self.sink.emit_fn(self.sink.context, page.id, .{
            .state = .{
                .address = if (shown == null) address else null,
                .file = shown,
                .beside = if (shown == null or page.problem != null) null else switch (page.beside) {
                    .nothing => null,
                    .absent => .absent,
                    .withheld => .withheld,
                },
                // A file goes by its own name. The engine titles a page that has
                // no title with its address, which is not told.
                .title = if (shown == null) page.name() else "",
                .loading = page.loading,
                .can_go_back = page.can_go_back,
                .can_go_forward = page.can_go_forward,
                .problem = page.problem,
            },
        });
    }

    fn touch(self: *Pages, page: *Page) void {
        self.shown += 1;
        page.seen = self.shown;
    }

    fn find(self: *const Pages, id: u64) ?usize {
        for (&self.pages, 0..) |*page, index| if (page.id == id) return index;
        return null;
    }

    /// The page a view of the main window holds.
    fn holder(self: *const Pages, window: native_sdk.platform.WindowId, label: []const u8) ?usize {
        if (window != window_id) return null;
        for (labels, 0..) |own, index| if (std.mem.eql(u8, own, label))
            return if (self.pages[index].id != 0) index else null;
        return null;
    }

    /// A free view, or the one whose page was seen longest ago.
    fn vacate(self: *Pages) usize {
        var oldest: usize = 0;
        for (&self.pages, 0..) |*page, index| {
            if (page.id == 0) return index;
            if (page.seen < self.pages[oldest].seen) oldest = index;
        }
        self.giveUp(oldest);
        return oldest;
    }

    /// Closes a page its tab still has, and says so.
    fn giveUp(self: *Pages, index: usize) void {
        const id = self.pages[index].id;
        self.free(index);
        if (self.runtime.*) |runtime| removeView(runtime, index);
        self.sink.emit_fn(self.sink.context, id, .released);
    }

    fn free(self: *Pages, index: usize) void {
        self.letGo(&self.pages[index]);
        self.pages[index] = .{};
    }

    fn letGo(self: *Pages, page: *Page) void {
        if (page.file) |*file| if (self.sites) |sites| sites.release(&file.site);
        page.file = null;
    }
};

fn sync(runtime: *native_sdk.Runtime, page: *Page, index: usize) !void {
    const visible = page.placed and page.presentable;
    if (visible == page.visible) return;
    _ = try runtime.updateView(window_id, labels[index], .{ .visible = visible });
    page.visible = visible;
}

/// Hidden first: hiding a view that has the keyboard hands it back to the
/// interface, which closing one does not.
fn removeView(runtime: *native_sdk.Runtime, index: usize) void {
    _ = runtime.updateView(window_id, labels[index], .{ .visible = false }) catch {};
    runtime.closeView(window_id, labels[index]) catch {};
}

/// The Renderer measures in CSS pixels. They are the window's points except
/// where the system enlarges the text of the page alone.
fn frameOf(runtime: *native_sdk.Runtime, bounds: web_page.Bounds) !native_sdk.geometry.RectF {
    var windows: [1]native_sdk.WindowInfo = undefined;
    const list = runtime.listWindows(&windows);
    if (list.len == 0 or list[0].id != window_id) return error.WindowNotFound;
    const ratio = bounds.scale / @as(f64, if (list[0].scale_factor > 0) list[0].scale_factor else 1);
    return .init(
        @floatCast(bounds.x * ratio),
        @floatCast(bounds.y * ratio),
        @floatCast(bounds.width * ratio),
        @floatCast(bounds.height * ratio),
    );
}

const Fixture = struct {
    harness: *native_sdk.TestHarness(),
    runtime: ?*native_sdk.Runtime,
    pages: Pages,
    events: std.ArrayList(struct { page: u64, state: ?web_page.State, window: ?[]const u8, kind: std.meta.Tag(web_page.Event) }),
    arena: std.heap.ArenaAllocator,

    fn create() !*Fixture {
        const allocator = std.testing.allocator;
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.harness = try native_sdk.TestHarness().create(allocator, .{});
        self.harness.runtime.options.security = .{
            .navigation = .{ .allowed_origins = &.{"zero://app"} },
            .webviews = &policies,
        };
        _ = try self.harness.runtime.createWindow(.{ .id = 1, .label = "main", .source = .html("") });
        self.runtime = &self.harness.runtime;
        self.arena = .init(allocator);
        self.events = .empty;
        self.pages = .{ .runtime = &self.runtime, .sink = .{ .context = self, .emit_fn = record } };
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.arena.deinit();
        self.harness.destroy(std.testing.allocator);
        std.testing.allocator.destroy(self);
    }

    fn record(context: *anyopaque, page: u64, event: web_page.Event) void {
        const self: *Fixture = @ptrCast(@alignCast(context));
        const allocator = self.arena.allocator();
        var state: ?web_page.State = null;
        var window: ?[]const u8 = null;
        switch (event) {
            .state => |value| {
                state = value;
                if (value.address) |address| state.?.address = allocator.dupe(u8, address) catch unreachable;
                if (value.file) |file| state.?.file = allocator.dupe(u8, file) catch unreachable;
                state.?.title = allocator.dupe(u8, value.title) catch unreachable;
            },
            .new_window, .file_window => |value| window = allocator.dupe(u8, value) catch unreachable,
            .download_refused, .released => {},
        }
        self.events.append(allocator, .{ .page = page, .state = state, .window = window, .kind = event }) catch unreachable;
    }

    fn open(self: *Fixture, id: u64, url: []const u8) !web_page.Outcome {
        const host = self.pages.host();
        return host.open_fn(host.context, id, url, test_bounds);
    }

    fn place(self: *Fixture, id: u64, bounds: ?web_page.Bounds) !web_page.Outcome {
        const host = self.pages.host();
        return host.place_fn(host.context, id, bounds);
    }

    fn act(self: *Fixture, id: u64, action: web_page.Action) !web_page.Outcome {
        const host = self.pages.host();
        return host.act_fn(host.context, id, action);
    }

    /// What the SDK reports of the view that holds a page.
    fn report(self: *Fixture, id: u64, url: []const u8, loading: bool, failure: ?native_sdk.platform.WebViewLoadError) void {
        self.pages.navigated(.{
            .window_id = window_id,
            .label = labels[self.pages.find(id).?],
            .url = url,
            .title = if (url.len != 0) "Shown" else "",
            .can_go_back = false,
            .can_go_forward = false,
            .loading = loading,
            .@"error" = failure,
        });
    }

    fn last(self: *const Fixture) web_page.State {
        return self.events.items[self.events.items.len - 1].state.?;
    }

    const View = @TypeOf(@as(native_sdk.platform.NullPlatform, undefined).webviews[0]);

    fn view(self: *Fixture, id: u64) ?*const View {
        const index = self.pages.find(id) orelse return null;
        for (self.harness.null_platform.webviews[0..self.harness.null_platform.webview_count]) |*candidate|
            if (std.mem.eql(u8, candidate.label, labels[index])) return candidate;
        return null;
    }
};

const test_bounds: web_page.Bounds = .{ .x = 700, .y = 90, .width = 400, .height = 600, .scale = 1 };

test "web pages open hidden, without a Bridge, and show once they have something to show" {
    const f = try Fixture.create();
    defer f.destroy();
    try std.testing.expectEqual(web_page.Outcome.accepted, try f.open(1, "https://example.com/"));
    const view = f.view(1).?;
    try std.testing.expect(!view.bridge_enabled and !view.visible);
    try std.testing.expectEqualStrings("https://example.com/", view.url);
    try std.testing.expectEqualStrings("https://example.com/", f.last().address.?);
    try std.testing.expect(f.last().loading);

    try std.testing.expectEqual(web_page.Outcome.accepted, try f.place(1, test_bounds));
    try std.testing.expect(!view.visible);
    // Loading, but still the empty view.
    f.report(1, "", true, null);
    try std.testing.expect(!view.visible);
    try std.testing.expectEqualStrings("https://example.com/", f.last().address.?);
    f.report(1, "https://example.com/home", true, null);
    try std.testing.expect(view.visible);
    try std.testing.expectEqualStrings("https://example.com/home", f.last().address.?);

    try std.testing.expectEqual(web_page.Outcome.accepted, try f.place(1, null));
    try std.testing.expect(!view.visible);
    try std.testing.expectEqual(web_page.Outcome.missing, try f.place(9, test_bounds));
    try std.testing.expectEqual(web_page.Outcome.missing, try f.act(9, .back));
}

test "web pages stand where the interface measured, in the window's points" {
    const f = try Fixture.create();
    defer f.destroy();
    _ = try f.open(1, "https://example.com/");
    const view = f.view(1).?;
    f.harness.runtime.windows[0].info.scale_factor = 1.5;
    _ = try f.place(1, .{ .x = 700, .y = 90, .width = 400, .height = 600, .scale = 1.5 });
    try std.testing.expectEqual(native_sdk.geometry.RectF.init(700, 90, 400, 600), view.frame);
    // The system enlarges text by a quarter: a CSS pixel is 1.25 points.
    _ = try f.place(1, .{ .x = 400, .y = 80, .width = 400, .height = 480, .scale = 1.875 });
    try std.testing.expectEqual(native_sdk.geometry.RectF.init(500, 100, 500, 600), view.frame);
}

test "web pages keep one page on the window" {
    const f = try Fixture.create();
    defer f.destroy();
    for ([_]u64{ 1, 2 }) |id| {
        _ = try f.open(id, "https://example.com/");
        f.report(id, "https://example.com/", false, null);
        _ = try f.place(id, test_bounds);
    }
    try std.testing.expect(!f.view(1).?.visible);
    try std.testing.expect(f.view(2).?.visible);
}

test "web pages hide a load that failed and show the next one that arrives" {
    const f = try Fixture.create();
    defer f.destroy();
    _ = try f.open(1, "https://example.com/");
    _ = try f.place(1, test_bounds);
    f.report(1, "https://example.com/", false, null);
    const view = f.view(1).?;
    try std.testing.expect(view.visible);

    // What the user asked for shows while it loads, over the page before.
    _ = try f.open(1, "https://missing.example/");
    try std.testing.expectEqualStrings("https://missing.example/", f.last().address.?);
    try std.testing.expect(f.last().loading);
    // This one was on its way before the user asked.
    f.report(1, "https://example.com/", false, null);
    try std.testing.expectEqualStrings("https://missing.example/", f.last().address.?);
    f.report(1, "https://example.com/", true, null);
    try std.testing.expect(view.visible);
    try std.testing.expectEqualStrings("https://missing.example/", f.last().address.?);
    f.report(1, "https://example.com/", false, .{ .url = "https://missing.example/", .reason = .host_not_found });
    try std.testing.expect(!view.visible);
    try std.testing.expectEqual(web_page.Problem.host_not_found, f.last().problem.?);
    try std.testing.expectEqualStrings("https://missing.example/", f.last().address.?);
    // Nor does its tab go by the title of the page before.
    try std.testing.expectEqualStrings("", f.last().title);

    // Reload has no page to reload: it asks for the address again.
    _ = try f.act(1, .reload);
    try std.testing.expect(f.harness.null_platform.last_webview_action == null);
    try std.testing.expectEqualStrings("https://missing.example/", view.url);
    try std.testing.expect(f.last().problem == null and f.last().loading);
    // The engine's error page still stands until the new page takes over,
    // and after the user stops it.
    f.report(1, "https://example.com/", true, null);
    try std.testing.expect(!view.visible);
    try std.testing.expectEqualStrings("https://missing.example/", f.last().address.?);
    try std.testing.expectEqualStrings("", f.last().title);
    _ = try f.act(1, .stop);
    f.report(1, "https://example.com/", false, null);
    try std.testing.expect(!view.visible);
    _ = try f.act(1, .reload);
    f.report(1, "https://example.com/", true, null);
    f.report(1, "https://missing.example/", true, null);
    try std.testing.expect(view.visible);
    try std.testing.expectEqualStrings("Shown", f.last().title);
    _ = try f.act(1, .reload);
    try std.testing.expectEqual(native_sdk.WebViewAction.reload, f.harness.null_platform.last_webview_action.?);

    // A link followed in the page keeps the real address until it arrives.
    f.report(1, "https://missing.example/", true, null);
    try std.testing.expectEqualStrings("https://missing.example/", f.last().address.?);
    // One the user stops gives its place back to the page shown.
    f.report(1, "https://missing.example/", false, null);
    _ = try f.open(1, "https://slow.example/");
    f.report(1, "https://missing.example/", true, null);
    try std.testing.expectEqualStrings("https://slow.example/", f.last().address.?);
    _ = try f.act(1, .stop);
    f.report(1, "https://missing.example/", false, null);
    try std.testing.expectEqualStrings("https://missing.example/", f.last().address.?);
    try std.testing.expect(view.visible);
    // One that sends the user on shows where it led.
    _ = try f.open(1, "https://short.example/");
    f.report(1, "https://missing.example/", true, null);
    f.report(1, "https://long.example/", true, null);
    try std.testing.expectEqualStrings("https://long.example/", f.last().address.?);
    // An address too long to report is not replaced by the one before it.
    f.report(1, "", false, null);
    try std.testing.expect(f.last().address == null);
    try std.testing.expect(view.visible);
    // Nor does one that failed: the last good address is not in its place.
    f.report(1, "", false, .{ .url = "", .reason = .network });
    try std.testing.expect(f.last().address == null);
    // What the page itself went to is judged before it is tried again.
    f.report(1, "", false, .{ .url = "https://user:secret@example.com/", .reason = .network });
    const asked = f.harness.null_platform.webview_navigate_count;
    try std.testing.expectEqual(web_page.Outcome.rejected, try f.act(1, .reload));
    try std.testing.expectEqual(asked, f.harness.null_platform.webview_navigate_count);
}

test "web pages report the end of their process and load again in place" {
    const f = try Fixture.create();
    defer f.destroy();
    _ = try f.open(1, "https://example.com/");
    _ = try f.place(1, test_bounds);
    f.report(1, "https://example.com/a", false, null);
    f.pages.ended(.{ .window_id = 1, .label = labels[0], .process = .content, .reason = .crashed, .timestamp_ns = 0 });
    try std.testing.expect(!f.view(1).?.visible);
    try std.testing.expectEqual(web_page.Problem.ended, f.last().problem.?);
    try std.testing.expectEqualStrings("https://example.com/a", f.last().address.?);
    try std.testing.expectEqualStrings("Shown", f.last().title);
    _ = try f.act(1, .reload);
    try std.testing.expectEqualStrings("https://example.com/a", f.view(1).?.url);
    f.report(1, "https://example.com/a", true, null);
    try std.testing.expect(!f.view(1).?.visible);
    f.report(1, "https://example.com/a", false, null);
    try std.testing.expect(f.view(1).?.visible);
}

test "web pages release the one seen longest ago when the views run out" {
    const f = try Fixture.create();
    defer f.destroy();
    for (1..capacity + 1) |id| {
        _ = try f.open(id, "https://example.com/");
        _ = try f.place(id, test_bounds);
    }
    _ = try f.place(1, test_bounds);
    _ = try f.open(capacity + 1, "https://example.com/new");
    try std.testing.expectEqual(@as(usize, capacity), f.harness.null_platform.webview_count);
    try std.testing.expect(f.view(1) != null and f.view(2) == null);
    // Its view was closed and made anew, so no history of page 2 is in it.
    try std.testing.expectEqual(@as(usize, 0), f.harness.null_platform.webview_navigate_count);
    try std.testing.expectEqualStrings(labels[1], f.view(capacity + 1).?.label);
    var released: usize = 0;
    for (f.events.items) |event| if (event.kind == .released) {
        released += 1;
        try std.testing.expectEqual(@as(u64, 2), event.page);
    };
    try std.testing.expectEqual(@as(usize, 1), released);
    // What the view's earlier page still had to say is not the new page's.
    const told = f.events.items.len;
    f.pages.navigated(.{ .window_id = 2, .label = labels[0], .url = "https://example.com/", .can_go_back = false, .can_go_forward = false });
    f.pages.navigated(.{ .window_id = 1, .label = "main", .url = "https://example.com/", .can_go_back = false, .can_go_forward = false });
    try std.testing.expectEqual(told, f.events.items.len);
}

test "web pages leave no view behind when a tab or the interface goes" {
    const f = try Fixture.create();
    defer f.destroy();
    const host = f.pages.host();
    _ = try f.open(1, "https://example.com/");
    _ = try f.open(2, "https://example.com/");
    host.close_fn(host.context, 1);
    host.close_fn(host.context, 1);
    try std.testing.expectEqual(@as(usize, 1), f.harness.null_platform.webview_count);
    // A view no page is known to hold goes too.
    _ = try f.harness.runtime.createView(.{ .label = labels[4], .kind = .webview, .url = "https://example.com/", .frame = .init(0, 0, 10, 10) });
    host.reset_fn(host.context);
    try std.testing.expectEqual(@as(usize, 0), f.harness.null_platform.webview_count);
    const told = f.events.items.len;
    f.pages.navigated(.{ .window_id = 1, .label = labels[1], .url = "https://example.com/", .can_go_back = false, .can_go_forward = false });
    try std.testing.expectEqual(told, f.events.items.len);
    f.runtime = null;
    host.reset_fn(host.context);
    try std.testing.expectError(error.RuntimeUnavailable, f.open(1, "https://example.com/"));
}

/// A site as `web_site.zig` prepares one, without a server behind it.
fn testSite(url: []const u8) web_site.Prepared {
    var site: web_site.Prepared = .{ .site = 1, .url_bytes = undefined, .url_len = url.len };
    @memcpy(site.url_bytes[0..url.len], url);
    return site;
}

test "web pages tell the file they show and never where it is served from" {
    const f = try Fixture.create();
    defer f.destroy();
    const site = testSite("http://127.0.0.1:40001/%E5%AD%A3%E6%8A%A5.html");
    try f.pages.openFile(1, test_bounds, &site, "成果/季报.html");
    _ = try f.place(1, test_bounds);
    const view = f.view(1).?;
    try std.testing.expectEqualStrings(site.url(), view.url);
    const Shown = struct {
        fn expect(fixture: *Fixture, address: ?[]const u8, file: ?[]const u8) !void {
            const state = fixture.last();
            if (address) |value| try std.testing.expectEqualStrings(value, state.address orelse return error.TestUnexpectedResult) else try std.testing.expect(state.address == null);
            if (file) |value| {
                try std.testing.expectEqualStrings(value, state.file orelse return error.TestUnexpectedResult);
                // The engine would title it with its address.
                try std.testing.expectEqualStrings("", state.title);
            } else try std.testing.expect(state.file == null);
        }
    };
    try Shown.expect(f, null, "成果/季报.html");
    try std.testing.expect(f.last().loading);
    f.report(1, "http://127.0.0.1:40001/%E5%AD%A3%E6%8A%A5.html", false, null);
    try std.testing.expect(view.visible);
    try Shown.expect(f, null, "成果/季报.html");
    // Another file of the same site, and a route that is no file.
    f.report(1, "http://127.0.0.1:40001/sub/b.html?x=1#top", false, null);
    try Shown.expect(f, null, "成果/sub/b.html");
    f.report(1, "http://127.0.0.1:40001/settings", false, null);
    try Shown.expect(f, null, "成果/季报.html");

    // The web, at once by its real address, and back.
    f.report(1, "https://example.com/", true, null);
    try Shown.expect(f, "https://example.com/", null);
    try std.testing.expectEqualStrings("Shown", f.last().title);
    // Another site of this computer is no file of this one.
    f.report(1, "http://127.0.0.1:4000/a.html", false, null);
    try Shown.expect(f, "http://127.0.0.1:4000/a.html", null);
    f.report(1, "http://127.0.0.1:40001/%E5%AD%A3%E6%8A%A5.html", false, null);
    try Shown.expect(f, null, "成果/季报.html");
    f.report(1, "", false, .{ .url = "http://127.0.0.1:40001/sub/b.html", .reason = .network });
    try Shown.expect(f, null, "成果/sub/b.html");
    try std.testing.expectEqual(web_page.Problem.network, f.last().problem.?);

    // The user types an address, then opens the file again: one page, one view.
    _ = try f.open(1, "https://example.com/b");
    try Shown.expect(f, "https://example.com/b", null);
    try f.pages.openFile(1, test_bounds, &site, "成果/季报.html");
    try Shown.expect(f, null, "成果/季报.html");
    try std.testing.expectEqual(@as(usize, 1), f.harness.null_platform.webview_count);
    for (f.events.items) |event| if (event.state) |state| {
        try std.testing.expect(std.mem.indexOf(u8, state.address orelse "", "40001") == null);
    };
}

test "web pages ask for a file's window by its path, and only for the file's own pages" {
    const f = try Fixture.create();
    defer f.destroy();
    const site = testSite("http://127.0.0.1:40001/a.html");
    try f.pages.openFile(1, test_bounds, &site, "a.html");
    const ask = struct {
        fn ask(fixture: *Fixture, url: []const u8) void {
            fixture.pages.askedForWindow(.{ .window_id = 1, .label = labels[0], .url = url });
        }
    }.ask;
    f.report(1, site.url(), false, null);
    ask(f, "http://127.0.0.1:40001/docs/b.html#x");
    const asked = f.events.items[f.events.items.len - 1];
    try std.testing.expectEqual(.file_window, asked.kind);
    try std.testing.expectEqualStrings("docs/b.html", asked.window.?);
    ask(f, "https://example.com/");
    try std.testing.expectEqualStrings("https://example.com/", f.events.items[f.events.items.len - 1].window.?);
    // No file there; and a web page that came after it does not open files.
    var told = f.events.items.len;
    ask(f, "http://127.0.0.1:40001/settings");
    try std.testing.expectEqual(told, f.events.items.len);
    f.report(1, "https://example.com/", false, null);
    told = f.events.items.len;
    ask(f, "http://127.0.0.1:40001/docs/b.html");
    try std.testing.expectEqual(told, f.events.items.len);
}

test "web pages pass on a new window only for a web address, and a refused download" {
    const f = try Fixture.create();
    defer f.destroy();
    _ = try f.open(1, "https://example.com/");
    const refused: native_sdk.platform.WebViewDownloadEvent = .{ .window_id = 1, .label = labels[0], .id = 1, .state = .cancelled, .url = "https://example.com/a.zip" };
    // A download of the page that had this view before says nothing here.
    f.pages.downloaded(refused);
    try std.testing.expect(f.events.items[f.events.items.len - 1].kind == .state);
    f.report(1, "", true, null);
    const told = f.events.items.len;
    for ([_][]const u8{ "https://user:secret@example.com/", "blob:https://example.com/1", "about:blank", "" }) |url|
        f.pages.askedForWindow(.{ .window_id = 1, .label = labels[0], .url = url });
    try std.testing.expectEqual(told, f.events.items.len);
    f.pages.askedForWindow(.{ .window_id = 1, .label = labels[0], .url = "https://example.com/new" });
    try std.testing.expectEqual(web_page.Event.new_window, f.events.items[told].kind);
    f.pages.downloaded(refused);
    try std.testing.expectEqual(web_page.Event.download_refused, f.events.items[told + 1].kind);
}
