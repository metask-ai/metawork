const std = @import("std");
const builtin = @import("builtin");
const native_sdk = @import("native_sdk");
const bridge_api = @import("metawork_bridge");
const control_ports = @import("metawork_product_control_ports");
const automation_api = @import("metawork_automation");
const logging = @import("app_logging");
const app_window = @import("window.zig");
const output_file = @import("app_output_file");
const web_site = @import("web_site.zig");
const web_pages = @import("web_pages.zig");

pub const TrayCommandResult = enum {
    handled,
    quit_requested,
};

pub const scheduled_task_timer_id: u64 = 0x4d57_5343_4844_544b;
pub const unattended_wait_timer_id: u64 = 0x4d57_5541_5741_4954;
pub const mcp_oauth_timer_id: u64 = 0x4d57_4d43_504f_4155;
pub const mcp_catalog_timer_id: u64 = 0x4d57_4d43_5043_4154;
pub const history_readback_timer_id: u64 = 0x4d57_4853_5452_4442;
pub const turn_start_timer_id: u64 = 0x4d57_5452_4e53_5441;
pub const shared_watch_timer_id: u64 = 0x4d57_5348_5754_4348;
pub const media_fetch_timer_id: u64 = 0x4d57_4d45_4449_4146;
pub const workspace_check_timer_id: u64 = 0x4d57_5753_4348_4b54;
pub const close_retry_timer_id: u64 = 0x4d57_434c_5352_5459;
pub const shared_session_timer_id: u64 = 0x4d57_5348_5253_4e54;

// The Windows host takes its lifetime lock in wake(), and WebView2 handlers
// hold that lock across synchronous Bridge callbacks. A worker that wakes
// directly cannot exit while a Bridge command joins it. Required wakes are
// handed to this thread, so the worker never blocks on the host.
const RequiredWake = struct {
    const pending: u32 = 1;
    const closed: u32 = 2;

    io: std.Io,
    services: native_sdk.platform.PlatformServices,
    state: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,

    fn start(self: *RequiredWake) std.Thread.SpawnError!void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Any thread. Never blocks; false once closed.
    fn request(self: *RequiredWake) bool {
        const previous = self.state.fetchOr(pending, .release);
        if (previous & closed != 0) return false;
        if (previous & pending == 0) self.io.futexWake(u32, &self.state.raw, 1);
        return true;
    }

    fn run(self: *RequiredWake) void {
        while (true) {
            if (self.state.load(.acquire) == 0) {
                self.io.futexWaitUncancelable(u32, &self.state.raw, 0);
                continue;
            }
            const taken = self.state.fetchAnd(~pending, .acq_rel);
            if (taken & pending != 0) self.services.wake() catch
                @panic("Application completion lost its required main-loop wake");
            if (taken & closed != 0) return;
        }
    }

    /// Main thread, outside host callbacks. An accepted request is delivered
    /// before the thread exits.
    fn close(self: *RequiredWake) void {
        _ = self.state.fetchOr(closed, .release);
        self.io.futexWake(u32, &self.state.raw, 1);
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

// This is the single DispatcherPlatform vtable implementation. It owns the
// Native SDK runtime/services references required by that vtable and delegates
// window-system behavior to window.State; it is not a general platform module.
pub const Adapter = struct {
    io: std.Io,
    main_thread_id: std.Thread.Id,
    trace_product_delivery: bool = false,
    native_runtime: ?*native_sdk.Runtime = null,
    platform_services: ?native_sdk.platform.PlatformServices = null,
    /// Serves the HTML files that open as local web sites, and the PDF files
    /// the Task panel shows.
    web_sites: ?*web_site.Sites = null,
    /// The Task panel's web pages, which show them.
    web_pages: ?*web_pages.Pages = null,
    required_wake: ?RequiredWake = null,
    window: app_window.State = .{},
    /// The display language the Renderer reported last. The Host's own text
    /// shown while the Renderer is gone, the recovery dialog, follows it.
    display_language: ?bridge_api.notification_text.Locale = null,

    pub fn init(io: std.Io, main_thread_id: std.Thread.Id) Adapter {
        return .{ .io = io, .main_thread_id = main_thread_id };
    }

    pub fn setProductDeliveryTrace(self: *Adapter, enabled: bool) void {
        self.trace_product_delivery = enabled;
    }

    pub fn start(self: *Adapter, runtime: *native_sdk.Runtime) !void {
        const services_value = runtime.options.platform.services;
        if (services_value.wake_fn == null) return error.MainLoopWakeUnavailable;
        self.required_wake = .{ .io = self.io, .services = services_value };
        const required_wake = &self.required_wake.?;
        required_wake.start() catch {
            self.required_wake = null;
            return error.MainLoopWakeUnavailable;
        };
        errdefer self.closeRequiredWake();
        try self.window.bind(services_value);
        self.native_runtime = runtime;
        self.platform_services = services_value;
    }

    pub fn stop(self: *Adapter, runtime: *native_sdk.Runtime) void {
        self.window.removeTray(runtime);
        // App stop runs after the host message loop has exited, so the relay
        // cannot be parked on the host lock while this joins it.
        self.closeRequiredWake();
        self.platform_services = null;
        if (self.native_runtime == runtime) self.native_runtime = null;
    }

    fn closeRequiredWake(self: *Adapter) void {
        if (self.required_wake) |*required_wake| required_wake.close();
        self.required_wake = null;
    }

    fn requestRequiredWake(self: *Adapter) bool {
        const required_wake = if (self.required_wake) |*value| value else return false;
        return required_wake.request();
    }

    pub fn fileSave(self: *Adapter) control_ports.FileSave {
        return .{ .context = self, .validate_path_fn = output_file.validateTargetPath, .begin_fn = prepareFileSave, .cancel_fn = cancelFileSave };
    }

    const OwnedSave = struct {
        main_thread_id: std.Thread.Id,
        value: output_file.Save,
        fn stage(context: *anyopaque, cancelled: *const std.atomic.Value(bool)) !void {
            const self: *OwnedSave = @ptrCast(@alignCast(context));
            try self.value.stage(cancelled);
        }
        fn publish(context: *anyopaque) !void {
            const self: *OwnedSave = @ptrCast(@alignCast(context));
            try self.value.publish();
        }
        fn discard(context: *anyopaque) !void {
            const self: *OwnedSave = @ptrCast(@alignCast(context));
            try self.value.discard();
        }
        fn release(context: *anyopaque) void {
            const self: *OwnedSave = @ptrCast(@alignCast(context));
            std.debug.assert(std.Thread.getCurrentId() == self.main_thread_id);
            self.value.deinit();
            std.heap.c_allocator.destroy(self);
        }
    };

    fn prepareFileSave(context: *anyopaque, operation: u64, parent: u64, default_name: []const u8, completion: *const control_ports.FileSave.Completion) !u64 {
        const self: *Adapter = @ptrCast(@alignCast(context));
        if (std.Thread.getCurrentId() != self.main_thread_id) return error.InvalidThread;
        const runtime = self.native_runtime orelse return error.RuntimeUnavailable;
        if (!self.supportsAsyncDialogs()) return error.UnsupportedService;
        var tag: [8]u8 = undefined;
        std.mem.writeInt(u64, &tag, operation, .little);
        return runtime.requestSaveDialog(.{ .default_name = default_name }, parent, .{ .context = @constCast(completion), .tag = &tag, .on_result = fileSaveResult });
    }
    fn cancelFileSave(context: *anyopaque, handle: u64) void {
        cancelDialog(context, handle);
    }
    fn fileSaveResult(context: *anyopaque, _: *native_sdk.Runtime, tag: []const u8, result: native_sdk.platform.DialogResult) !void {
        const completion: *const control_ports.FileSave.Completion = @ptrCast(@alignCast(context));
        const operation = std.mem.readInt(u64, tag[0..8], .little);
        switch (result.outcome) {
            .cancelled => completion.complete_fn(completion.context, operation, .cancelled),
            .failed => completion.complete_fn(completion.context, operation, .{ .failed = error.DialogFailed }),
            .selected => {
                const source = completion.borrow_source_fn(completion.context, operation) catch |err| {
                    completion.complete_fn(completion.context, operation, .{ .failed = err });
                    return;
                };
                if (result.count != 1 or result.paths.len == 0) {
                    completion.complete_fn(completion.context, operation, .{ .failed = error.InvalidDialogResult });
                    return;
                }
                const owned = std.heap.c_allocator.create(OwnedSave) catch |err| {
                    completion.complete_fn(completion.context, operation, .{ .failed = err });
                    return;
                };
                owned.* = .{ .main_thread_id = std.Thread.getCurrentId(), .value = output_file.Save.init(std.heap.c_allocator, source.io, .{ .workspace_root = source.workspace_root, .relative_path = source.relative_path, .main_thread_id = std.Thread.getCurrentId() }, result.paths) catch |err| {
                    std.heap.c_allocator.destroy(owned);
                    completion.complete_fn(completion.context, operation, .{ .failed = err });
                    return;
                } };
                completion.complete_fn(completion.context, operation, .{ .selected = .{ .context = owned, .stage_fn = OwnedSave.stage, .publish_fn = OwnedSave.publish, .discard_fn = OwnedSave.discard, .release_fn = OwnedSave.release } });
            },
        }
    }

    pub fn fileEffects(self: *Adapter) control_ports.FileEffects {
        return .{ .context = self, .open_kind_fn = fileOpenKind, .prepare_fn = prepareFileEffect };
    }

    /// The list says which types may be opened; this adds what the platform
    /// can hand them to.
    fn fileOpenKind(context: *anyopaque, root: control_ports.RootKind, relative: []const u8) ?control_ports.FileOpenKind {
        const self: *Adapter = @ptrCast(@alignCast(context));
        const services_value = self.platform_services orelse return openKindOn(builtin.os.tag, .{}, root, relative);
        return openKindOn(builtin.os.tag, .{
            .default_app = services_value.open_external_url_fn != null,
            .browser = services_value.default_app_fn != null and services_value.open_path_fn != null,
            .site = services_value.open_external_url_fn != null and self.web_sites != null,
        }, root, relative);
    }

    /// What the platform can hand an opened file to.
    const Openers = struct {
        /// The system's opener, for the file's own association.
        default_app: bool = false,
        /// The application the system opens https URLs with, named explicitly.
        browser: bool = false,
        /// The local web site server, and the system's opener for its URL.
        site: bool = false,
    };

    /// The list holds because the extension alone decides what opens a file.
    /// On macOS an extended attribute or a Finder alias can name another
    /// application, so nothing is handed to the default one there until that
    /// is verified. HTML names the application it goes to: the default
    /// browser, whatever opens `.html` files. HTML goes there as a local web
    /// site, so it needs that server and an opener for its URL; only from
    /// the root of a directory the user chose does it go as a file.
    fn openKindOn(os: std.Target.Os.Tag, openers: Openers, root: control_ports.RootKind, relative: []const u8) ?control_ports.FileOpenKind {
        return switch (output_file.openKind(relative) orelse return null) {
            .browser => if (if (opensAsSite(root, relative)) openers.site else openers.browser) .browser else null,
            .office, .app => if (os == .windows and openers.default_app) .default_app else null,
        };
    }

    /// Whether the default browser gets an HTML file from the local site of
    /// its folder. That site is the one a page of the Task panel shows the
    /// file from. In the root of a directory the user chose there is none
    /// but the file's own, and the browser opens the file itself.
    fn opensAsSite(root: control_ports.RootKind, relative: []const u8) bool {
        return root == .own or std.mem.indexOfScalar(u8, relative, '/') != null;
    }

    const FileEffect = struct {
        adapter: *Adapter,
        kind: control_ports.FileEffect,
        root: []u8,
        root_kind: control_ports.RootKind,
        relative: []u8,
        proof: ?output_file.Proof = null,
        /// The site the file opens from, once its server is ready; it serves
        /// nothing until `perform` activates it. A page takes it over.
        site: ?web_site.Prepared = null,

        fn request(self: *const FileEffect) output_file.Request {
            return .{ .workspace_root = self.root, .relative_path = self.relative, .main_thread_id = self.adapter.main_thread_id };
        }

        fn inspect(context: *anyopaque, cancelled: *const std.atomic.Value(bool)) !void {
            const self: *FileEffect = @ptrCast(@alignCast(context));
            self.proof = switch (self.kind) {
                .locate, .reveal, .copy_path => try output_file.locate(self.adapter.io, self.request(), cancelled),
                .open, .page => try output_file.inspectOpen(self.adapter.io, self.request(), cancelled),
            };
            // A page cannot open a file, so it always takes a site.
            const from_site = switch (self.kind) {
                .open => output_file.openKind(self.relative) == .browser and opensAsSite(self.root_kind, self.relative),
                .page => true,
                .locate, .reveal, .copy_path => false,
            };
            if (!from_site) return;
            const sites = self.adapter.web_sites orelse return error.UnsupportedService;
            self.site = if (output_file.openKind(self.relative) == .browser)
                try sites.prepare(self.root, self.root_kind, self.relative, cancelled)
            else
                try sites.prepareAlone(self.root, self.relative, cancelled);
        }

        fn perform(context: *anyopaque) !void {
            const self: *FileEffect = @ptrCast(@alignCast(context));
            if (std.Thread.getCurrentId() != self.adapter.main_thread_id) return error.InvalidThread;
            const proof = self.proof orelse return error.RestrictedOutput;
            switch (self.kind) {
                .locate => {},
                .reveal => try self.reveal(),
                .copy_path => try self.copyPath(),
                .open => try self.open(proof),
                .page => |page| try self.showIn(page, proof),
            }
        }

        /// Opens the file in a page of the Task panel, from its site. No
        /// address leaves Application.
        fn showIn(self: *FileEffect, page: control_ports.FilePage, proof: output_file.Proof) !void {
            try output_file.revalidateName(self.adapter.io, self.request(), proof);
            const sites = self.adapter.web_sites orelse return error.RuntimeUnavailable;
            const pages = self.adapter.web_pages orelse return error.RuntimeUnavailable;
            const site = if (self.site) |*prepared| prepared else return error.RestrictedOutput;
            _ = try sites.activate(site);
            pages.openFile(page.id, page.bounds, site, self.relative) catch return error.FileOpenFailed;
            self.site = null;
        }

        fn reveal(self: *FileEffect) !void {
            const path = try output_file.absolutePath(std.heap.c_allocator, self.root, self.relative);
            defer std.heap.c_allocator.free(path);
            try (self.adapter.native_runtime orelse return error.RuntimeUnavailable).revealPath(path);
        }

        /// The Host's only clipboard write: the path the user asked for, in
        /// the system's own form, and nothing else. It leaves this process only
        /// for the clipboard, never for the Bridge or a log.
        fn copyPath(self: *FileEffect) !void {
            const allocator = std.heap.c_allocator;
            const absolute = try output_file.absolutePath(allocator, self.root, self.relative);
            defer {
                std.crypto.secureZero(u8, absolute);
                allocator.free(absolute);
            }
            const path = try nativePath(allocator, if (builtin.os.tag == .windows) .windows else .posix, absolute);
            defer {
                std.crypto.secureZero(u8, path);
                allocator.free(path);
            }
            const runtime = self.adapter.native_runtime orelse return error.RuntimeUnavailable;
            const services_value = &runtime.options.platform.services;
            if (services_value.write_clipboard_data_fn == null and services_value.write_clipboard_fn == null)
                return error.UnsupportedService;
            // The system platforms answer a write the clipboard did not take
            // with `UnsupportedService` too.
            runtime.writeClipboardData(.{ .mime_type = "text/plain", .bytes = path }) catch return error.ClipboardWriteFailed;
        }

        /// The only effect that hands the file to another program by name, so
        /// the only one that asks on the main loop whether the name still is
        /// the inspected file.
        fn open(self: *FileEffect, proof: output_file.Proof) !void {
            const allocator = std.heap.c_allocator;
            try output_file.revalidateName(self.adapter.io, self.request(), proof);
            const absolute = try output_file.absolutePath(allocator, self.root, self.relative);
            defer allocator.free(absolute);
            const style: PathStyle = if (builtin.os.tag == .windows) .windows else .posix;
            // Whether there is anything to hand it to is settled by the kind, so
            // any error after that says the system did not take it: the system
            // platforms report that as `UnsupportedService`.
            switch (fileOpenKind(self.adapter, self.root_kind, self.relative) orelse return error.UnsupportedService) {
                .browser => if (opensAsSite(self.root_kind, self.relative)) try self.openSite() else {
                    const runtime = self.adapter.native_runtime orelse return error.RuntimeUnavailable;
                    const path = try nativePath(allocator, style, absolute);
                    defer allocator.free(path);
                    var browser: [native_sdk.platform.max_app_id_bytes]u8 = undefined;
                    const app = runtime.defaultApp("https", &browser) catch return error.FileOpenFailed;
                    runtime.openPath(path, app) catch return error.FileOpenFailed;
                },
                .default_app => {
                    var buffer: [native_sdk.platform.max_external_url_bytes]u8 = undefined;
                    const url = try directoryFileUrl(style, absolute, &buffer);
                    const services_value = self.adapter.platform_services orelse return error.RuntimeUnavailable;
                    services_value.openExternalUrl(url) catch return error.FileOpenFailed;
                },
            }
        }

        /// The only hand-off of an HTML file that opens as a site: the site
        /// starts serving, and the system opens the URL the site owner built
        /// for it, `http://127.0.0.1:<port>/<name>`, in the default browser.
        fn openSite(self: *FileEffect) !void {
            const sites = self.adapter.web_sites orelse return error.RuntimeUnavailable;
            const site = if (self.site) |*prepared| prepared else return error.RestrictedOutput;
            const url = sites.activate(site) catch return error.FileOpenFailed;
            const services_value = self.adapter.platform_services orelse return error.RuntimeUnavailable;
            services_value.openExternalUrl(url) catch return error.FileOpenFailed;
        }

        fn release(context: *anyopaque) void {
            const self: *FileEffect = @ptrCast(@alignCast(context));
            std.debug.assert(std.Thread.getCurrentId() == self.adapter.main_thread_id);
            // A site this open bound and never handed over stops.
            if (self.site) |*site| if (self.adapter.web_sites) |sites| sites.release(site);
            const allocator = std.heap.c_allocator;
            allocator.free(self.root);
            allocator.free(self.relative);
            allocator.destroy(self);
        }
    };

    fn prepareFileEffect(context: *anyopaque, root: []const u8, root_kind: control_ports.RootKind, relative: []const u8, kind: control_ports.FileEffect) !control_ports.OwnedFileEffect {
        const self: *Adapter = @ptrCast(@alignCast(context));
        if (std.Thread.getCurrentId() != self.main_thread_id) return error.InvalidThread;
        if (!std.fs.path.isAbsolute(root)) return error.InvalidWorkspaceRoot;
        try output_file.validateTargetPath(relative);
        switch (kind) {
            .open => if (fileOpenKind(self, root_kind, relative) == null) return error.UnsupportedService,
            .page => {
                if (!output_file.shownInPage(relative)) return error.RestrictedOutput;
                if (self.web_sites == null or self.web_pages == null) return error.UnsupportedService;
            },
            .locate, .reveal, .copy_path => {},
        }
        const allocator = std.heap.c_allocator;
        const job = try allocator.create(FileEffect);
        errdefer allocator.destroy(job);
        const root_copy = try allocator.dupe(u8, root);
        errdefer allocator.free(root_copy);
        job.* = .{ .adapter = self, .kind = kind, .root = root_copy, .root_kind = root_kind, .relative = try allocator.dupe(u8, relative) };
        return .{ .context = job, .inspect_fn = FileEffect.inspect, .perform_fn = FileEffect.perform, .release_fn = FileEffect.release };
    }

    pub fn services(self: *const Adapter) ?native_sdk.platform.PlatformServices {
        return self.platform_services;
    }

    pub fn supportsMcpConnectionApproval(self: *const Adapter) bool {
        return self.supportsAsyncDialogs();
    }

    pub fn supportsMcpExternalAuthorization(self: *const Adapter) bool {
        if (self.native_runtime == null) return false;
        const services_value = self.platform_services orelse return false;
        return services_value.open_external_url_fn != null;
    }

    pub fn installScheduleHost(
        self: *Adapter,
        schedule: control_ports.ScheduleHost,
    ) !void {
        try self.window.installTray(
            self.io,
            self.native_runtime orelse return error.RuntimeUnavailable,
            schedule,
        );
    }

    pub fn handleTrayCommand(
        self: *Adapter,
        tray_item_id: native_sdk.platform.TrayItemId,
    ) TrayCommandResult {
        const runtime_value = self.native_runtime orelse return .handled;
        return switch (tray_item_id) {
            app_window.tray_open_id => result: {
                self.window.showMainWindow(runtime_value);
                break :result .handled;
            },
            app_window.tray_quit_id => .quit_requested,
            else => .handled,
        };
    }

    pub fn requestExplicitQuit(self: *Adapter) !void {
        try self.window.requestExplicitQuit(
            self.native_runtime orelse return error.RuntimeUnavailable,
        );
    }

    pub fn activateMainWindow(self: *Adapter) void {
        const runtime_value = self.native_runtime orelse return;
        self.window.showMainWindow(runtime_value);
    }

    pub fn dispatcherPlatform(self: *Adapter) bridge_api.DispatcherPlatform {
        return .{
            .attachment_input = if (@import("builtin").os.tag == .windows) .file_bytes else .native_paths,
            .context = self,
            .wake_fn = wake,
            .emit_fn = emit,
            .start_timer_fn = startTimer,
            .cancel_timer_fn = cancelTimer,
            .request_dialog_fn = requestDialog,
            .cancel_dialog_fn = cancelDialog,
            .canonicalize_directory_fn = canonicalizeDirectory,
            .random_fn = random,
            .window_chrome_connect_fn = windowChromeConnect,
            .window_chrome_refresh_fn = windowChromeRefresh,
            .window_chrome_control_fn = windowChromeControl,
            .register_notification_text_fn = registerNotificationText,
            .display_language_fn = displayLanguage,
            .open_external_url_fn = openExternalUrl,
            .open_directory_fn = openDirectory,
            .now_fn = now,
            .on_main_thread_fn = onMainThread,
        };
    }

    pub fn notifyMainLoop(context: ?*anyopaque) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        const services_value = self.platform_services orelse return false;
        services_value.wake() catch return false;
        return true;
    }

    /// Agent notifications use the same required relay without making a
    /// closed consumer fatal to the executing callback.
    pub fn notifyAgentEvents(context: ?*anyopaque) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        return self.requestRequiredWake();
    }

    /// The Office installer's thread: a Run may wait for what it reports.
    pub fn wakeForComponent(context: ?*anyopaque) anyerror!void {
        if (!notifyAgentEvents(context)) return error.WakeFailed;
    }

    /// A local web site's own threads: a wake they lose at exit tells nobody
    /// anything any more.
    pub fn notifySites(context: *anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        _ = self.requestRequiredWake();
    }

    pub fn notifyRequired(context: *anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        if (!self.requestRequiredWake())
            @panic("Application completion lost its required main-loop wake");
    }

    pub fn scheduledTaskNow(context: ?*anyopaque) ?u64 {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        const nanoseconds = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        if (nanoseconds < 0) return null;
        const seconds = @divFloor(nanoseconds, std.time.ns_per_s);
        if (seconds > std.math.maxInt(i64)) return null;
        return @intCast(seconds);
    }

    pub fn runNowMonotonicMs(context: ?*anyopaque) ?u64 {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        const nanoseconds = std.Io.Timestamp.now(self.io, .boot).nanoseconds;
        return std.math.cast(u64, @divFloor(nanoseconds, std.time.ns_per_ms));
    }

    pub fn runNowUnixMs(context: ?*anyopaque) ?u64 {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        return self.nowUnixMilliseconds();
    }

    pub fn nowUnixMilliseconds(self: *const Adapter) ?u64 {
        const nanoseconds = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        if (nanoseconds < 0) return null;
        return @intCast(@divFloor(nanoseconds, std.time.ns_per_ms));
    }

    pub fn armMcpOauthTimer(
        self: *Adapter,
        due_unix_ms: u64,
    ) bool {
        const current = self.nowUnixMilliseconds() orelse return false;
        const delay_ms = if (due_unix_ms > current) due_unix_ms - current else 1;
        const delay_ns = std.math.mul(u64, delay_ms, std.time.ns_per_ms) catch
            std.math.maxInt(u64);
        (self.native_runtime orelse return false).startTimer(
            mcp_oauth_timer_id,
            delay_ns,
            false,
        ) catch return false;
        return true;
    }

    pub fn cancelMcpOauthTimer(self: *Adapter) void {
        if (self.native_runtime) |runtime|
            runtime.cancelTimer(mcp_oauth_timer_id) catch {};
    }

    pub fn mcpCatalogNowMonotonicMs(_: ?*anyopaque) ?u64 {
        return native_sdk.monotonicNanoseconds() / std.time.ns_per_ms;
    }

    pub fn armMcpCatalogTimer(context: ?*anyopaque, deadline_ms: u64) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        const current = mcpCatalogNowMonotonicMs(context) orelse return false;
        const delay_ms = if (deadline_ms > current) deadline_ms - current else 1;
        const delay_ns = std.math.mul(u64, delay_ms, std.time.ns_per_ms) catch
            return false;
        (self.native_runtime orelse return false).startTimer(
            mcp_catalog_timer_id,
            delay_ns,
            false,
        ) catch return false;
        return true;
    }

    pub fn cancelMcpCatalogTimer(context: ?*anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return));
        if (self.native_runtime) |runtime|
            runtime.cancelTimer(mcp_catalog_timer_id) catch {};
    }

    /// Arms the history writer's readback timer `delay_ms` from now on the
    /// monotonic clock; the writer picks the backoff.
    pub fn armHistoryReadbackTimer(context: ?*anyopaque, delay_ms: u64) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        const delay_ns = std.math.mul(u64, @max(delay_ms, 1), std.time.ns_per_ms) catch
            return false;
        (self.native_runtime orelse return false).startTimer(
            history_readback_timer_id,
            delay_ns,
            false,
        ) catch return false;
        return true;
    }

    /// Arms the timer behind watching shared conversations, `delay_ms` from
    /// now; Product Control picks the pace.
    pub fn armSharedWatchTimer(context: ?*anyopaque, delay_ms: u64) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        const delay_ns = std.math.mul(u64, @max(delay_ms, 1), std.time.ns_per_ms) catch return false;
        (self.native_runtime orelse return false).startTimer(shared_watch_timer_id, delay_ns, false) catch return false;
        return true;
    }

    pub fn cancelSharedWatchTimer(context: ?*anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return));
        if (self.native_runtime) |runtime| runtime.cancelTimer(shared_watch_timer_id) catch {};
    }

    /// Arms the next look at what ended Runs were not given.
    pub fn armMediaFetchTimer(context: ?*anyopaque, delay_ms: u64) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        const delay_ns = std.math.mul(u64, @max(delay_ms, 1), std.time.ns_per_ms) catch return false;
        (self.native_runtime orelse return false).startTimer(media_fetch_timer_id, delay_ns, false) catch return false;
        return true;
    }

    pub fn cancelMediaFetchTimer(context: ?*anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return));
        if (self.native_runtime) |runtime| runtime.cancelTimer(media_fetch_timer_id) catch {};
    }

    /// Arms the end of the wait for the directories chosen in earlier launches.
    pub fn armWorkspaceCheckTimer(context: ?*anyopaque, delay_ms: u64) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        const delay_ns = std.math.mul(u64, @max(delay_ms, 1), std.time.ns_per_ms) catch return false;
        (self.native_runtime orelse return false).startTimer(workspace_check_timer_id, delay_ns, false) catch return false;
        return true;
    }

    pub fn cancelWorkspaceCheckTimer(context: ?*anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return));
        if (self.native_runtime) |runtime| runtime.cancelTimer(workspace_check_timer_id) catch {};
    }

    /// Arms the look at the shared Sessions, `delay_ms` from now.
    pub fn armSharedSessionTimer(context: ?*anyopaque, delay_ms: u64) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        const delay_ns = std.math.mul(u64, @max(delay_ms, 1), std.time.ns_per_ms) catch
            return false;
        (self.native_runtime orelse return false).startTimer(
            shared_session_timer_id,
            delay_ns,
            false,
        ) catch return false;
        return true;
    }

    pub fn cancelSharedSessionTimer(context: ?*anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return));
        if (self.native_runtime) |runtime|
            runtime.cancelTimer(shared_session_timer_id) catch {};
    }

    /// Arms the timer that starts again a Session close whose thread the
    /// system had no room for, `delay_ms` from now.
    pub fn armCloseRetryTimer(self: *Adapter, delay_ms: u64) bool {
        const delay_ns = std.math.mul(u64, @max(delay_ms, 1), std.time.ns_per_ms) catch
            return false;
        (self.native_runtime orelse return false).startTimer(
            close_retry_timer_id,
            delay_ns,
            false,
        ) catch return false;
        return true;
    }

    pub fn cancelHistoryReadbackTimer(context: ?*anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return));
        if (self.native_runtime) |runtime|
            runtime.cancelTimer(history_readback_timer_id) catch {};
    }

    /// One shot at the next visible turn-start milestone; idle arms nothing.
    pub fn armTurnStartTimer(context: ?*anyopaque, delay_ms: u64) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        const delay_ns = std.math.mul(u64, @max(delay_ms, 1), std.time.ns_per_ms) catch return false;
        (self.native_runtime orelse return false).startTimer(turn_start_timer_id, delay_ns, false) catch return false;
        return true;
    }

    pub fn cancelTurnStartTimer(context: ?*anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return));
        if (self.native_runtime) |runtime| runtime.cancelTimer(turn_start_timer_id) catch {};
    }

    pub fn openMcpAuthorizationUrl(self: *Adapter, url: []const u8) bool {
        if (std.Thread.getCurrentId() != self.main_thread_id or self.native_runtime == null)
            return false;
        // The MCP owner binds this URL to the current consent/attempt. Keep
        // Host handoff independent of the WebView's deny-navigation policy.
        if (url.len == 0 or url.len > native_sdk.platform.max_external_url_bytes or
            !std.unicode.utf8ValidateSlice(url)) return false;
        for (url) |byte| if (byte <= 0x20 or byte == 0x7f or byte == '\\') return false;
        const uri = std.Uri.parse(url) catch return false;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.host == null or
            uri.host.?.isEmpty() or uri.user != null or uri.password != null or
            uri.fragment != null) return false;
        const services_value = self.platform_services orelse return false;
        services_value.openExternalUrl(url) catch return false;
        return true;
    }

    fn openDirectory(context: ?*anyopaque, root: []const u8) bridge_api.DirectoryOpenResult {
        const self: *Adapter = @ptrCast(@alignCast(context orelse
            return .{ .system_open_failed = error.RuntimeUnavailable }));
        if (std.Thread.getCurrentId() != self.main_thread_id)
            return .{ .system_open_failed = error.WrongThread };
        if (self.native_runtime == null)
            return .{ .system_open_failed = error.RuntimeUnavailable };
        var canonical_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const canonical = canonicalizeDirectory(self, root, &canonical_storage) catch |err|
            return .{ .directory_unavailable = err };
        if (!std.mem.eql(u8, canonical, root))
            return .{ .directory_unavailable = error.CanonicalRootChanged };
        var url_storage: [native_sdk.platform.max_external_url_bytes]u8 = undefined;
        const url = directoryFileUrl(
            if (builtin.os.tag == .windows) .windows else .posix,
            canonical,
            &url_storage,
        ) catch |err| return .{ .system_open_failed = err };
        const services_value = self.platform_services orelse
            return .{ .system_open_failed = error.RuntimeUnavailable };
        services_value.openExternalUrl(url) catch |err|
            return .{ .system_open_failed = err };
        return .opened;
    }

    fn openExternalUrl(context: ?*anyopaque, url: []const u8) !void {
        const self: *Adapter = @ptrCast(@alignCast(context orelse
            return error.RuntimeUnavailable));
        if (std.Thread.getCurrentId() != self.main_thread_id) return error.WrongThread;
        const services_value = self.platform_services orelse
            return error.RuntimeUnavailable;
        try services_value.openExternalUrl(url);
    }

    pub fn armScheduledTaskTimer(
        context: ?*anyopaque,
        due_unix_seconds: u64,
    ) bool {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        const current = scheduledTaskNow(context) orelse return false;
        // Native timers use relative delays. Reobserve wall time at least
        // once a minute so a clock change cannot strand a distant deadline.
        const delay_seconds = if (due_unix_seconds > current)
            @min(due_unix_seconds - current, 60)
        else
            1;
        const delay_ns = std.math.mul(
            u64,
            delay_seconds,
            std.time.ns_per_s,
        ) catch return false;
        (self.native_runtime orelse return false).startTimer(
            scheduled_task_timer_id,
            delay_ns,
            false,
        ) catch return false;
        return true;
    }

    pub fn cancelScheduledTaskTimer(context: ?*anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        if (self.native_runtime) |runtime|
            runtime.cancelTimer(scheduled_task_timer_id) catch {};
    }

    /// The system's IANA time zone name, read each time it is asked for.
    pub fn systemTimeZone(context: ?*anyopaque, buffer: []u8) ?[]const u8 {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        return @import("system_time_zone.zig").read(self.io, buffer);
    }

    /// Arms the unattended approval wait timer at a unix time in
    /// milliseconds. Like the schedule timer it re-observes wall time at
    /// least once a minute, so sleep or a clock change cannot strand it.
    pub fn armUnattendedWaitTimer(
        context: ?*anyopaque,
        due_unix_ms: u64,
    ) bool {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        const current = self.nowUnixMilliseconds() orelse return false;
        const delay_ms = if (due_unix_ms > current)
            @min(due_unix_ms - current, std.time.ms_per_min)
        else
            1;
        const delay_ns = std.math.mul(u64, delay_ms, std.time.ns_per_ms) catch return false;
        (self.native_runtime orelse return false).startTimer(
            unattended_wait_timer_id,
            delay_ns,
            false,
        ) catch return false;
        return true;
    }

    pub fn cancelUnattendedWaitTimer(context: ?*anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        if (self.native_runtime) |runtime|
            runtime.cancelTimer(unattended_wait_timer_id) catch {};
    }

    pub fn notifyScheduledTask(
        context: ?*anyopaque,
        notification: control_ports.ScheduleNotification,
    ) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        const runtime = self.native_runtime orelse return false;
        return self.window.notifyScheduledTask(runtime, notification);
    }

    pub fn notifyRunAttention(
        context: ?*anyopaque,
        notification: control_ports.RunNotification,
    ) bool {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return false));
        const runtime = self.native_runtime orelse return false;
        return self.window.notifyRunAttention(runtime, notification);
    }

    pub fn registerNotificationText(
        context: ?*anyopaque,
        table: *const bridge_api.notification_text.Table,
    ) void {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return));
        self.window.setNotificationText(table.*);
    }

    fn displayLanguage(context: ?*anyopaque, locale: bridge_api.notification_text.Locale) void {
        const self: *Adapter = @ptrCast(@alignCast(context orelse return));
        self.display_language = locale;
        const tag = switch (locale) {
            .@"en-US" => "en-US",
            .@"zh-CN" => "zh-CN",
            .pseudo => "en-XA",
        };
        logging.record(.@"bridge.display_language", .{ .language = logging.LanguageTag.init(tag) });
    }

    fn wake(context: ?*anyopaque) anyerror!void {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        try (self.platform_services orelse return error.RuntimeUnavailable).wake();
    }

    fn emit(
        context: ?*anyopaque,
        window_id: native_sdk.platform.WindowId,
        name: []const u8,
        detail: []const u8,
    ) anyerror!void {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        if (comptime automation_api.enabled) {
            if (self.trace_product_delivery and
                std.mem.eql(u8, name, bridge_api.product_event_name))
            {
                std.debug.print("metawork.product_delivery.emit event={s} main_thread={}\n", .{
                    name,
                    std.Thread.getCurrentId() == self.main_thread_id,
                });
            }
        }
        try (self.native_runtime orelse return error.RuntimeUnavailable).emitWindowEvent(
            window_id,
            name,
            detail,
        );
    }

    fn startTimer(
        context: ?*anyopaque,
        timer_id: u64,
        interval_ns: u64,
        repeats: bool,
    ) anyerror!void {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        try (self.native_runtime orelse return error.RuntimeUnavailable).startTimer(
            timer_id,
            interval_ns,
            repeats,
        );
    }

    fn cancelTimer(context: ?*anyopaque, timer_id: u64) anyerror!void {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        try (self.native_runtime orelse return error.RuntimeUnavailable).cancelTimer(timer_id);
    }

    pub fn supportsAsyncDialogs(self: *const Adapter) bool {
        const runtime = self.native_runtime orelse return false;
        const services_value = runtime.options.platform.services;
        return services_value.supportsAsyncDialogs() and services_value.cancel_dialog_fn != null and services_value.wake_fn != null;
    }

    pub fn requestDialog(context: ?*anyopaque, operation: u64, parent: u64, options: control_ports.NativeDialog.Options, completion: *const control_ports.NativeDialog.Completion) anyerror!u64 {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        if (std.Thread.getCurrentId() != self.main_thread_id) return error.InvalidThread;
        const runtime = self.native_runtime orelse return error.RuntimeUnavailable;
        if (!self.supportsAsyncDialogs()) return error.UnsupportedService;
        var tag: [8]u8 = undefined;
        std.mem.writeInt(u64, &tag, operation, .little);
        const parent_id: ?u64 = if (parent == 0) null else parent;
        const result: native_sdk.DialogCompletion = .{ .context = @constCast(completion), .tag = &tag, .on_result = dialogResult };
        switch (options) {
            .open => |open| {
                const filters = try std.heap.c_allocator.alloc(native_sdk.platform.FileFilter, open.filters.len);
                defer std.heap.c_allocator.free(filters);
                for (open.filters, filters) |input, *output| output.* = .{ .name = input.name, .extensions = input.extensions };
                return runtime.requestOpenDialog(.{ .title = open.title, .default_path = open.default_path, .filters = filters, .allow_directories = open.allow_directories, .allow_multiple = open.allow_multiple }, parent_id, result);
            },
            .save => |save| return runtime.requestSaveDialog(.{ .title = save.title, .default_path = save.default_path, .default_name = save.default_name }, parent_id, result),
            .message => |message| return runtime.requestMessageDialog(.{
                .title = message.title,
                .message = message.message,
                .informative_text = message.informative_text,
                .style = switch (message.style) {
                    .info => .info,
                    .warning => .warning,
                    .critical => .critical,
                },
                .primary_button = message.primary_button,
                .secondary_button = message.secondary_button,
                .tertiary_button = message.tertiary_button,
            }, parent_id, result),
        }
    }

    fn dialogResult(context: *anyopaque, _: *native_sdk.Runtime, tag: []const u8, result: native_sdk.platform.DialogResult) !void {
        const completion: *const control_ports.NativeDialog.Completion = @ptrCast(@alignCast(context));
        const operation = std.mem.readInt(u64, tag[0..8], .little);
        const converted: control_ports.NativeDialog.Result = switch (result.outcome) {
            .cancelled => .cancelled,
            .failed => .failed,
            .selected => if (result.count != 0) .{ .files = .{ .paths = result.paths, .count = result.count } } else .{ .button = switch (result.button) {
                .primary => .primary,
                .secondary => .secondary,
                .tertiary => .tertiary,
            } },
        };
        completion.result_fn(completion.context, operation, converted);
    }

    pub fn cancelDialog(context: ?*anyopaque, handle: u64) void {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        if (self.native_runtime) |runtime| runtime.cancelDialog(handle);
    }

    fn canonicalizeDirectory(
        context: ?*anyopaque,
        absolute_path: []const u8,
        output: []u8,
    ) anyerror![]const u8 {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        if (!std.fs.path.isAbsolute(absolute_path)) return error.InvalidPath;
        const length = try std.Io.Dir.realPathFileAbsolute(
            self.io,
            absolute_path,
            output,
        );
        const canonical = output[0..length];
        const stat = try std.Io.Dir.cwd().statFile(self.io, canonical, .{});
        if (stat.kind != .directory) return error.NotDir;
        return canonical;
    }

    fn random(context: ?*anyopaque, output: []u8) bool {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        self.io.random(output);
        return true;
    }

    fn windowChromeConnect(
        context: ?*anyopaque,
        window_id: native_sdk.platform.WindowId,
    ) anyerror!bridge_api.WindowChromePlatformEnvironment {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        if (comptime builtin.os.tag == .windows) return self.window.connectWindows(
            self.native_runtime orelse return error.RuntimeUnavailable,
            window_id,
        );
        return self.window.connect(
            self.native_runtime orelse return error.RuntimeUnavailable,
            window_id,
        );
    }

    fn windowChromeRefresh(
        context: ?*anyopaque,
        window_id: native_sdk.platform.WindowId,
    ) anyerror!bridge_api.WindowChromePlatformEnvironment {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        if (comptime builtin.os.tag == .windows) return self.window.refreshWindows(
            self.native_runtime orelse return error.RuntimeUnavailable,
            window_id,
        );
        return self.window.refresh(
            self.native_runtime orelse return error.RuntimeUnavailable,
            window_id,
        );
    }

    fn windowChromeControl(
        context: ?*anyopaque,
        window_id: native_sdk.platform.WindowId,
        action: bridge_api.WindowChromeControlAction,
    ) anyerror!void {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        return self.window.control(
            self.native_runtime orelse return error.RuntimeUnavailable,
            window_id,
            action,
        );
    }

    fn now(_: ?*anyopaque) u64 {
        return native_sdk.monotonicNanoseconds();
    }

    fn onMainThread(context: ?*anyopaque) bool {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        return std.Thread.getCurrentId() == self.main_thread_id;
    }
};

const PathStyle = enum { posix, windows };

/// A canonical path without the verbatim prefix Windows may give it, and
/// whether that prefix named a server.
fn withoutVerbatimPrefix(style: PathStyle, canonical: []const u8) struct { path: []const u8, unc: bool } {
    if (style == .windows) {
        if (startsWithSeparated(canonical, "//?/UNC/")) return .{ .path = canonical[8..], .unc = true };
        if (startsWithSeparated(canonical, "//?/")) return .{ .path = canonical[4..], .unc = false };
    }
    return .{ .path = canonical, .unc = false };
}

/// Whether a Windows path starts with `expected`, in which `/` stands for
/// either separator.
fn startsWithSeparated(value: []const u8, comptime expected: []const u8) bool {
    if (value.len < expected.len) return false;
    for (expected, value[0..expected.len]) |want, byte| {
        if (if (want == '/') byte != '/' and byte != '\\' else want != byte) return false;
    }
    return true;
}

/// The path as the user would write it for another program: the system's own
/// separators (`absolutePath` already used them), no verbatim prefix, nothing
/// around it. Text a clipboard cannot hold exactly is refused, because a
/// platform may otherwise write an empty string and report success.
fn nativePath(allocator: std.mem.Allocator, style: PathStyle, canonical: []const u8) ![]u8 {
    const plain = withoutVerbatimPrefix(style, canonical);
    if (plain.path.len == 0 or !std.unicode.utf8ValidateSlice(plain.path)) return error.InvalidOutputPath;
    for (plain.path) |byte| if (std.ascii.isControl(byte)) return error.InvalidOutputPath;
    return std.mem.concat(allocator, u8, &.{ if (plain.unc) "\\\\" else "", plain.path });
}

/// Builds the `file:` URL that the system opener receives for a canonical
/// directory. Windows decodes percent escapes in file URLs with the ANSI code
/// page, so non-ASCII UTF-8 stays literal there (the SDK widens it to UTF-16)
/// and only ASCII outside the RFC 3986 path set is escaped.
fn directoryFileUrl(style: PathStyle, canonical: []const u8, output: []u8) error{ InvalidPath, WriteFailed }![]const u8 {
    const Path = struct {
        fn separator(url_style: PathStyle, byte: u8) bool {
            return byte == '/' or (url_style == .windows and byte == '\\');
        }
        fn literal(byte: u8) bool {
            return byte >= 0x80 or std.ascii.isAlphanumeric(byte) or switch (byte) {
                '-', '.', '_', '~', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', ':', '@', '/' => true,
                else => false,
            };
        }
    };
    const plain = withoutVerbatimPrefix(style, canonical);
    const path = plain.path;
    if (path.len == 0) return error.InvalidPath;
    var url = std.Io.Writer.fixed(output);
    if (plain.unc) {
        try url.writeAll("file://");
    } else if (path.len >= 2 and Path.separator(style, path[0]) and Path.separator(style, path[1])) {
        try url.writeAll("file:");
    } else {
        try url.writeAll("file://");
        if (!Path.separator(style, path[0])) try url.writeByte('/');
    }
    switch (style) {
        .posix => try (std.Uri.Component{ .raw = path }).formatPath(&url),
        .windows => for (path) |raw| {
            const byte = if (raw == '\\') '/' else raw;
            if (Path.literal(byte)) try url.writeByte(byte) else try url.print("%{X:0>2}", .{byte});
        },
    }
    return url.buffered();
}

test "the Host keeps the Renderer's last display language for its own text" {
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    try std.testing.expect(adapter.display_language == null);
    const bridge_platform = adapter.dispatcherPlatform();
    bridge_platform.display_language_fn.?(bridge_platform.context, .@"en-US");
    try std.testing.expectEqual(bridge_api.notification_text.Locale.@"en-US", adapter.display_language.?);
    bridge_platform.display_language_fn.?(bridge_platform.context, .@"zh-CN");
    try std.testing.expectEqual(bridge_api.notification_text.Locale.@"zh-CN", adapter.display_language.?);
}

test "main-loop wake startup rejects a missing service before publication" {
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.platform.services.wake_fn = null;
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    try std.testing.expectError(error.MainLoopWakeUnavailable, adapter.start(&harness.runtime));
    try std.testing.expect(adapter.services() == null);
    try std.testing.expect(adapter.native_runtime == null);
    try std.testing.expect(!Adapter.notifyMainLoop(&adapter));
    try std.testing.expect(!adapter.requestRequiredWake());
}

const RequiredWakeTest = struct {
    // Stands in for the Windows host lifetime lock taken by wake().
    var host_lock: std.Io.Mutex = .init;
    var calls: std.atomic.Value(usize) = .init(0);

    fn wake(_: ?*anyopaque) anyerror!void {
        host_lock.lockUncancelable(std.testing.io);
        defer host_lock.unlock(std.testing.io);
        _ = calls.fetchAdd(1, .monotonic);
    }

    const Worker = struct {
        adapter: *Adapter,
        exited: std.Io.Event = .unset,
        accepted: bool = false,

        fn run(self: *@This()) void {
            self.accepted = Adapter.notifyAgentEvents(self.adapter);
            self.exited.set(std.testing.io);
        }
    };
};

test "required wake lets a worker exit while a Bridge callback holds the host lock" {
    const T = RequiredWakeTest;
    T.calls.store(0, .monotonic);
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.platform.services.wake_fn = T.wake;
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    try std.testing.expect(!Adapter.notifyAgentEvents(&adapter));
    try adapter.start(&harness.runtime);
    defer adapter.stop(&harness.runtime);

    // The UI thread owns the host lock for the whole callback and joins.
    T.host_lock.lockUncancelable(std.testing.io);
    var worker: T.Worker = .{ .adapter = &adapter };
    const thread = try std.Thread.spawn(.{}, T.Worker.run, .{&worker});
    const exited = worker.exited.waitTimeout(std.testing.io, .{
        .duration = .{ .raw = .fromSeconds(5), .clock = .boot },
    });
    T.host_lock.unlock(std.testing.io);
    thread.join();
    try exited;
    try std.testing.expect(worker.accepted);

    adapter.stop(&harness.runtime);
    try std.testing.expectEqual(@as(usize, 1), T.calls.load(.monotonic));
    try std.testing.expect(!adapter.requestRequiredWake());
    try std.testing.expect(!Adapter.notifyAgentEvents(&adapter));
}

test "required wake coalesces requests while the host is busy" {
    const T = RequiredWakeTest;
    T.calls.store(0, .monotonic);
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.platform.services.wake_fn = T.wake;
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    try adapter.start(&harness.runtime);
    defer adapter.stop(&harness.runtime);

    T.host_lock.lockUncancelable(std.testing.io);
    for (0..32) |_| try std.testing.expect(Adapter.notifyAgentEvents(&adapter));
    T.host_lock.unlock(std.testing.io);

    adapter.stop(&harness.runtime);
    const calls = T.calls.load(.monotonic);
    try std.testing.expect(calls >= 1 and calls <= 2);
}

const ExternalUrlTest = struct {
    var calls: usize = 0;
    var fail = false;
    var exact = false;
    const url = "https://oauth.example.invalid/authorize?state=synthetic&code_challenge=synthetic";
    fn open(_: ?*anyopaque, value: []const u8) anyerror!void {
        calls += 1;
        exact = std.mem.eql(u8, value, url);
        if (fail) return error.InjectedHandlerFailure;
    }
};

test "directory file URLs keep non-ASCII literal on Windows and escape unsafe ASCII" {
    var storage: [256]u8 = undefined;
    for ([_]struct { []const u8, []const u8 }{
        .{ "C:\\Users\\x\\Desktop\\杂", "file:///C:/Users/x/Desktop/杂" },
        .{ "\\\\?\\C:\\Users\\x\\Desktop\\杂", "file:///C:/Users/x/Desktop/杂" },
        .{ "C:\\a b#c%d?e\x01\x7f[]", "file:///C:/a%20b%23c%25d%3Fe%01%7F%5B%5D" },
        .{ "C:\\it's (1)+;=,@~", "file:///C:/it's%20(1)+;=,@~" },
        .{ "\\\\?\\UNC\\server\\share\\杂 #", "file://server/share/杂%20%23" },
        .{ "\\\\server\\share\\杂", "file://server/share/杂" },
    }) |case| try std.testing.expectEqualStrings(case[1], try directoryFileUrl(.windows, case[0], &storage));
    try std.testing.expectError(error.InvalidPath, directoryFileUrl(.windows, "\\\\?\\", &storage));
    try std.testing.expectError(error.WriteFailed, directoryFileUrl(.windows, "C:\\杂", storage[0..10]));
}

test "directory file URLs keep the POSIX UTF-8 percent encoding" {
    var storage: [256]u8 = undefined;
    for ([_]struct { []const u8, []const u8 }{
        .{ "/Users/x/Desktop/杂", "file:///Users/x/Desktop/%E6%9D%82" },
        .{ "/Users/x/project 空格 #%?", "file:///Users/x/project%20%E7%A9%BA%E6%A0%BC%20%23%25%3F" },
        .{ "/Users/x/a\\b", "file:///Users/x/a%5Cb" },
        .{ "//network/share", "file://network/share" },
    }) |case| try std.testing.expectEqualStrings(case[1], try directoryFileUrl(.posix, case[0], &storage));
}

test "SDK consumption copied paths are the system's own form without a verbatim prefix" {
    for ([_]struct { PathStyle, []const u8, []const u8 }{
        .{ .windows, "C:\\工作 区\\docs\\报告 (1).docx", "C:\\工作 区\\docs\\报告 (1).docx" },
        .{ .windows, "\\\\?\\C:\\工作区\\a.md", "C:\\工作区\\a.md" },
        .{ .windows, "\\\\?\\UNC\\server\\share\\a b.md", "\\\\server\\share\\a b.md" },
        .{ .windows, "\\\\server\\share\\a.md", "\\\\server\\share\\a.md" },
        .{ .posix, "/Users/x/工作 区/a'\"b.md", "/Users/x/工作 区/a'\"b.md" },
        .{ .posix, "//?/C:/a.md", "//?/C:/a.md" },
    }) |case| {
        const path = try nativePath(std.testing.allocator, case[0], case[1]);
        defer std.testing.allocator.free(path);
        try std.testing.expectEqualStrings(case[2], path);
    }
    for ([_][]const u8{ "", "\\\\?\\", "/a/\xff.md", "/a/line\nbreak", "/a/\x00" }) |path|
        try std.testing.expectError(error.InvalidOutputPath, nativePath(std.testing.allocator, .windows, path));
}

test "SDK consumption copying a path writes exactly that text to the clipboard and reports what the platform refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "结果 1", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "结果 1/报告.md", .data = "text" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    var adapter = Adapter.init(io, std.Thread.getCurrentId());
    adapter.native_runtime = &harness.runtime;
    const port = adapter.fileEffects();
    var effect = try port.prepare_fn(port.context, root, .chosen, "结果 1/报告.md", .copy_path);
    defer effect.deinit();
    var worker: TestFileEffect = .{ .effect = &effect };
    try std.testing.expectError(error.RestrictedOutput, effect.perform_fn(effect.context));
    try worker.inspect();
    try std.testing.expectEqual(@as(usize, 0), harness.null_platform.clipboard_write_count);
    try effect.perform_fn(effect.context);
    const expected = try std.fs.path.join(std.testing.allocator, &.{ root, "结果 1", "报告.md" });
    defer std.testing.allocator.free(expected);
    var buffer: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try harness.runtime.readClipboardData("text/plain", &buffer));
    try std.testing.expectEqual(@as(usize, 1), harness.null_platform.clipboard_write_count);

    // Only the main thread performs it, and only a written clipboard is success.
    const Foreign = struct {
        effect: *control_ports.OwnedFileEffect,
        result: anyerror!void = error.NotStarted,
        fn run(self: *@This()) void {
            self.result = self.effect.perform_fn(self.effect.context);
        }
        // What both system platforms answer when the clipboard did not take it.
        fn refused(_: ?*anyopaque, _: native_sdk.platform.ClipboardData) anyerror!void {
            return error.UnsupportedService;
        }
    };
    var foreign: Foreign = .{ .effect = &effect };
    const thread = try std.Thread.spawn(.{}, Foreign.run, .{&foreign});
    thread.join();
    try std.testing.expectError(error.InvalidThread, foreign.result);
    harness.runtime.options.platform.services.write_clipboard_data_fn = Foreign.refused;
    try std.testing.expectError(error.ClipboardWriteFailed, effect.perform_fn(effect.context));
    // A platform with no clipboard at all has not refused anything.
    harness.runtime.options.platform.services.write_clipboard_data_fn = null;
    harness.runtime.options.platform.services.write_clipboard_fn = null;
    try std.testing.expectError(error.UnsupportedService, effect.perform_fn(effect.context));
    adapter.native_runtime = null;
    try std.testing.expectError(error.RuntimeUnavailable, effect.perform_fn(effect.context));
    try std.testing.expectEqual(@as(usize, 1), harness.null_platform.clipboard_write_count);
}

test "SDK consumption project directory opening classifies failures and preserves navigation policy" {
    const Spy = struct {
        var calls: usize = 0;
        var fail = false;
        fn open(_: ?*anyopaque, value: []const u8) anyerror!void {
            calls += 1;
            const uri = try std.Uri.parse(value);
            try std.testing.expectEqualStrings("file", uri.scheme);
            try std.testing.expect(uri.user == null and uri.password == null and uri.query == null and uri.fragment == null);
            const leaf = if (builtin.os.tag == .windows) "/project%20空格%20%23%25" else "/project%20%E7%A9%BA%E6%A0%BC%20%23%25";
            try std.testing.expect(std.mem.endsWith(u8, value, leaf));
            if (fail) return error.InjectedOpenFailure;
        }
    };
    Spy.calls = 0;
    Spy.fail = false;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = "project 空格 #%";
    try tmp.dir.createDir(std.testing.io, folder, .default_dir);
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPathFile(std.testing.io, folder, &root_storage);
    const root = root_storage[0..root_len];
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.platform.services.open_external_url_fn = Spy.open;
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    try adapter.start(&harness.runtime);
    defer adapter.stop(&harness.runtime);
    try std.testing.expectEqual(bridge_api.DirectoryOpenResult.opened, Adapter.openDirectory(&adapter, root));
    try std.testing.expectEqual(@as(usize, 1), Spy.calls);
    try std.testing.expectEqual(native_sdk.security.ExternalLinkAction.deny, harness.runtime.options.security.navigation.external_links.action);
    try std.testing.expectEqual(@as(usize, 0), harness.runtime.options.security.navigation.external_links.allowed_urls.len);
    Spy.fail = true;
    try std.testing.expectEqualDeep(bridge_api.DirectoryOpenResult{ .system_open_failed = error.InjectedOpenFailure }, Adapter.openDirectory(&adapter, root));
    try std.testing.expectEqual(@as(usize, 2), Spy.calls);
    Spy.fail = false;
    adapter.main_thread_id +%= 1;
    try std.testing.expectEqualDeep(bridge_api.DirectoryOpenResult{ .system_open_failed = error.WrongThread }, Adapter.openDirectory(&adapter, root));
    adapter.main_thread_id -%= 1;
    var alias_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const alias = try std.fmt.bufPrint(&alias_storage, "{s}{s}.", .{ root, std.fs.path.sep_str });
    try std.testing.expectEqualDeep(bridge_api.DirectoryOpenResult{ .directory_unavailable = error.CanonicalRootChanged }, Adapter.openDirectory(&adapter, alias));
    try tmp.dir.deleteDir(std.testing.io, folder);
    try std.testing.expect(Adapter.openDirectory(&adapter, root) == .directory_unavailable);
    try std.testing.expectEqual(@as(usize, 2), Spy.calls);
}

test "SDK consumption MCP Host handoff preserves deny policy and exact target" {
    const T = ExternalUrlTest;
    T.calls = 0;
    T.fail = false;
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.platform.services.open_external_url_fn = T.open;
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    try adapter.start(&harness.runtime);
    defer adapter.stop(&harness.runtime);
    try std.testing.expectError(error.NavigationDenied, harness.runtime.openExternalUrl(T.url));
    try std.testing.expectEqual(@as(usize, 0), T.calls);
    try std.testing.expect(adapter.supportsMcpExternalAuthorization());
    try std.testing.expect(adapter.openMcpAuthorizationUrl(T.url));
    try std.testing.expectEqual(@as(usize, 1), T.calls);
    try std.testing.expect(T.exact);
    try std.testing.expectEqual(native_sdk.security.ExternalLinkAction.deny, harness.runtime.options.security.navigation.external_links.action);
    try std.testing.expectEqual(@as(usize, 0), harness.runtime.options.security.navigation.external_links.allowed_urls.len);
    for ([_][]const u8{ "", "http://oauth.example.invalid/", "mailto:a@example.invalid", "https://user:pass@oauth.example.invalid/", "https://oauth.example.invalid/#fragment", "https://oauth.example.invalid/\n" }) |invalid| {
        try std.testing.expect(!adapter.openMcpAuthorizationUrl(invalid));
    }
    try std.testing.expectEqual(@as(usize, 1), T.calls);
    T.fail = true;
    try std.testing.expect(!adapter.openMcpAuthorizationUrl(T.url));
    try std.testing.expectEqual(@as(usize, 2), T.calls);
    adapter.main_thread_id +%= 1;
    try std.testing.expect(!adapter.openMcpAuthorizationUrl(T.url));
    try std.testing.expectEqual(@as(usize, 2), T.calls);
}

test "SDK consumption timers preserve producer IDs and explicit failures" {
    const Spy = struct {
        var id: u64 = 0;
        var interval: u64 = 0;
        var repeats = false;
        var fail = false;
        fn start(_: ?*anyopaque, timer_id: u64, ns: u64, repeated: bool) anyerror!void {
            id = timer_id;
            interval = ns;
            repeats = repeated;
            if (fail) return error.InjectedTimerFailure;
        }
        fn cancel(_: ?*anyopaque, timer_id: u64) anyerror!void {
            id = timer_id;
            if (fail) return error.InjectedTimerFailure;
        }
    };
    Spy.fail = false;
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.platform.services.start_timer_fn = Spy.start;
    harness.runtime.options.platform.services.cancel_timer_fn = Spy.cancel;
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    try adapter.start(&harness.runtime);
    defer adapter.stop(&harness.runtime);
    const port = adapter.dispatcherPlatform();
    try port.start_timer_fn(port.context, 99, 123, true);
    try std.testing.expectEqual(@as(u64, 99), Spy.id);
    try std.testing.expectEqual(@as(u64, 123), Spy.interval);
    try std.testing.expect(Spy.repeats);
    try port.cancel_timer_fn(port.context, 99);
    try std.testing.expectEqual(@as(u64, 99), Spy.id);
    try std.testing.expect(adapter.armMcpOauthTimer(0));
    try std.testing.expectEqual(mcp_oauth_timer_id, Spy.id);
    try std.testing.expectEqual(std.time.ns_per_ms, Spy.interval);
    adapter.cancelMcpOauthTimer();
    try std.testing.expectEqual(mcp_oauth_timer_id, Spy.id);
    try std.testing.expect(Adapter.armMcpCatalogTimer(&adapter, 0));
    try std.testing.expectEqual(mcp_catalog_timer_id, Spy.id);
    Adapter.cancelMcpCatalogTimer(&adapter);
    try std.testing.expectEqual(mcp_catalog_timer_id, Spy.id);
    try std.testing.expect(Adapter.armScheduledTaskTimer(&adapter, 0));
    try std.testing.expectEqual(scheduled_task_timer_id, Spy.id);
    try std.testing.expectEqual(std.time.ns_per_s, Spy.interval);
    try std.testing.expect(!Spy.repeats);
    try std.testing.expect(Adapter.armScheduledTaskTimer(&adapter, Adapter.scheduledTaskNow(&adapter).? + 3600));
    try std.testing.expectEqual(60 * std.time.ns_per_s, Spy.interval);
    Adapter.cancelScheduledTaskTimer(&adapter);
    try std.testing.expectEqual(scheduled_task_timer_id, Spy.id);
    try std.testing.expect(Adapter.armUnattendedWaitTimer(&adapter, 0));
    try std.testing.expectEqual(unattended_wait_timer_id, Spy.id);
    try std.testing.expectEqual(std.time.ns_per_ms, Spy.interval);
    try std.testing.expect(!Spy.repeats);
    try std.testing.expect(Adapter.armUnattendedWaitTimer(&adapter, adapter.nowUnixMilliseconds().? + 2 * std.time.ms_per_hour));
    try std.testing.expectEqual(60 * std.time.ns_per_s, Spy.interval);
    Adapter.cancelUnattendedWaitTimer(&adapter);
    try std.testing.expectEqual(unattended_wait_timer_id, Spy.id);
    try std.testing.expect(Adapter.armHistoryReadbackTimer(&adapter, 4_000));
    try std.testing.expectEqual(history_readback_timer_id, Spy.id);
    try std.testing.expectEqual(4 * std.time.ns_per_s, Spy.interval);
    try std.testing.expect(!Spy.repeats);
    Adapter.cancelHistoryReadbackTimer(&adapter);
    try std.testing.expectEqual(history_readback_timer_id, Spy.id);
    Spy.fail = true;
    try std.testing.expectError(error.InjectedTimerFailure, port.start_timer_fn(port.context, 99, 1, false));
    try std.testing.expectError(error.InjectedTimerFailure, port.cancel_timer_fn(port.context, 99));
    try std.testing.expect(!adapter.armMcpOauthTimer(0));
    try std.testing.expect(!Adapter.armMcpCatalogTimer(&adapter, 0));
    try std.testing.expect(!Adapter.armScheduledTaskTimer(&adapter, 0));
    try std.testing.expect(!Adapter.armUnattendedWaitTimer(&adapter, 0));
    try std.testing.expect(!Adapter.armHistoryReadbackTimer(&adapter, 1_000));
    adapter.stop(&harness.runtime);
    try std.testing.expectError(error.RuntimeUnavailable, port.start_timer_fn(port.context, 99, 1, false));
}

const TestFileEffect = struct {
    effect: *control_ports.OwnedFileEffect,
    cancelled: std.atomic.Value(bool) = .init(false),
    result: anyerror!void = error.NotStarted,

    fn run(self: *@This()) void {
        self.result = self.effect.inspect_fn(self.effect.context, &self.cancelled);
    }
    fn inspect(self: *@This()) !void {
        const thread = try std.Thread.spawn(.{}, run, .{self});
        thread.join();
        return self.result;
    }
};

test "SDK consumption file location uses the Runtime reveal boundary and rejects invalid input before the platform" {
    const Spy = struct {
        var calls: usize = 0;
        var fail: bool = false;
        fn reveal(_: ?*anyopaque, path: []const u8) !void {
            calls += 1;
            try std.testing.expect(std.mem.endsWith(u8, path, "report.docx"));
            if (fail) return error.InjectedRevealFailure;
        }
    };
    Spy.calls = 0;
    Spy.fail = false;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "report.docx", .data = "not an OOXML package" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.platform.services.reveal_path_fn = Spy.reveal;
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    adapter.native_runtime = &harness.runtime;
    const port = adapter.fileEffects();
    try std.testing.expectError(error.InvalidOutputPath, port.prepare_fn(port.context, root, .chosen, "../report.docx", .reveal));
    try std.testing.expectError(error.InvalidWorkspaceRoot, port.prepare_fn(port.context, "relative", .chosen, "report.docx", .reveal));
    var effect = try port.prepare_fn(port.context, root, .chosen, "report.docx", .reveal);
    defer effect.deinit();
    // Nothing is revealed that was not located first.
    try std.testing.expectError(error.RestrictedOutput, effect.perform_fn(effect.context));
    var worker: TestFileEffect = .{ .effect = &effect };
    try worker.inspect();
    try std.testing.expectEqual(@as(usize, 0), Spy.calls);
    try effect.perform_fn(effect.context);
    try std.testing.expectEqual(@as(usize, 1), Spy.calls);
    Spy.fail = true;
    try std.testing.expectError(error.InjectedRevealFailure, effect.perform_fn(effect.context));
    adapter.native_runtime = null;
    try std.testing.expectError(error.RuntimeUnavailable, effect.perform_fn(effect.context));
    try std.testing.expectEqual(@as(usize, 2), Spy.calls);

    // Locating alone never touches the platform, and a name that is no longer
    // a file stops before it.
    var located = try port.prepare_fn(port.context, root, .chosen, "report.docx", .locate);
    defer located.deinit();
    var locator: TestFileEffect = .{ .effect = &located };
    try locator.inspect();
    try located.perform_fn(located.context);
    try tmp.dir.deleteFile(std.testing.io, "report.docx");
    try std.testing.expectError(error.FileNotFound, worker.inspect());
    try std.testing.expectEqual(@as(usize, 2), Spy.calls);
}

test "SDK consumption file open hands a listed type to the system once and nothing else to it" {
    const Spy = struct {
        var calls: usize = 0;
        var fail: bool = false;
        fn open(_: ?*anyopaque, url: []const u8) !void {
            calls += 1;
            try std.testing.expect(std.mem.startsWith(u8, url, "file://"));
            // What both system platforms answer when nothing took the file.
            if (fail) return error.UnsupportedService;
        }
    };
    Spy.calls = 0;
    Spy.fail = false;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a.pdf", "a.docx", "a.exe", "a.xml", "README" }) |name|
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "plain text" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    var adapter = Adapter.init(io, std.Thread.getCurrentId());
    adapter.native_runtime = &harness.runtime;
    const port = adapter.fileEffects();

    // Without the system's own hand-off nothing opens; with it, only the list.
    try std.testing.expectEqual(@as(?control_ports.FileOpenKind, null), port.open_kind_fn(port.context, .chosen, "a.pdf"));
    try std.testing.expectError(error.UnsupportedService, port.prepare_fn(port.context, root, .chosen, "a.pdf", .open));
    adapter.platform_services = harness.runtime.options.platform.services;
    adapter.platform_services.?.open_external_url_fn = null;
    try std.testing.expectEqual(@as(?control_ports.FileOpenKind, null), port.open_kind_fn(port.context, .chosen, "a.pdf"));
    adapter.platform_services.?.open_external_url_fn = Spy.open;
    const default_app: ?control_ports.FileOpenKind = if (builtin.os.tag == .windows) .default_app else null;
    for ([_][]const u8{ "a.pdf", "a.docx" }) |name| {
        try std.testing.expectEqual(default_app, port.open_kind_fn(port.context, .chosen, name));
        try std.testing.expectEqual(@as(?control_ports.FileOpenKind, .default_app), Adapter.openKindOn(.windows, .{ .default_app = true }, .chosen, name));
        try std.testing.expectEqual(@as(?control_ports.FileOpenKind, null), Adapter.openKindOn(.macos, .{ .default_app = true, .browser = true }, .chosen, name));
    }
    // HTML goes to the browser, on both platforms, when the system can name
    // it: from the root of a chosen directory as a file, from a folder as a
    // local web site, which needs that server and an opener for its URL.
    try std.testing.expectEqual(@as(?control_ports.FileOpenKind, .browser), port.open_kind_fn(port.context, .chosen, "a.html"));
    try std.testing.expectEqual(@as(?control_ports.FileOpenKind, null), port.open_kind_fn(port.context, .chosen, "site/a.html"));
    for ([_]std.Target.Os.Tag{ .windows, .macos }) |os| {
        try std.testing.expectEqual(@as(?control_ports.FileOpenKind, .browser), Adapter.openKindOn(os, .{ .browser = true }, .chosen, "a.html"));
        try std.testing.expectEqual(@as(?control_ports.FileOpenKind, null), Adapter.openKindOn(os, .{ .default_app = true, .site = true }, .chosen, "a.html"));
        try std.testing.expectEqual(@as(?control_ports.FileOpenKind, .browser), Adapter.openKindOn(os, .{ .site = true }, .chosen, "site/a.html"));
        try std.testing.expectEqual(@as(?control_ports.FileOpenKind, null), Adapter.openKindOn(os, .{ .browser = true, .default_app = true }, .chosen, "site/a.html"));
        // From the root of a directory MetaWork made it is a site as well.
        try std.testing.expectEqual(@as(?control_ports.FileOpenKind, .browser), Adapter.openKindOn(os, .{ .site = true }, .own, "a.html"));
        try std.testing.expectEqual(@as(?control_ports.FileOpenKind, null), Adapter.openKindOn(os, .{ .browser = true, .default_app = true }, .own, "a.html"));
        // A site serves HTML; every other type still goes by the list.
        try std.testing.expectEqual(@as(?control_ports.FileOpenKind, null), Adapter.openKindOn(os, .{ .site = true }, .chosen, "site/a.exe"));
    }
    for ([_][]const u8{ "a.exe", "a.xml", "README" }) |name| {
        try std.testing.expectEqual(@as(?control_ports.FileOpenKind, null), port.open_kind_fn(port.context, .chosen, name));
        try std.testing.expectError(error.UnsupportedService, port.prepare_fn(port.context, root, .chosen, name, .open));
    }

    if (default_app == null) {
        for ([_][]const u8{ "a.pdf", "a.docx" }) |name|
            try std.testing.expectError(error.UnsupportedService, port.prepare_fn(port.context, root, .chosen, name, .open));
        try std.testing.expectEqual(@as(usize, 0), Spy.calls);
        return;
    }
    var effect = try port.prepare_fn(port.context, root, .chosen, "a.pdf", .open);
    defer effect.deinit();
    var worker: TestFileEffect = .{ .effect = &effect };
    try std.testing.expectError(error.RestrictedOutput, effect.perform_fn(effect.context));
    try worker.inspect();
    try std.testing.expectEqual(@as(usize, 0), Spy.calls);
    try effect.perform_fn(effect.context);
    try std.testing.expectEqual(@as(usize, 1), Spy.calls);
    Spy.fail = true;
    try std.testing.expectError(error.FileOpenFailed, effect.perform_fn(effect.context));
    try std.testing.expectEqual(@as(usize, 2), Spy.calls);
    Spy.fail = false;
    // The name now is another file: what was inspected is not what would open.
    try tmp.dir.writeFile(io, .{ .sub_path = "other.pdf", .data = "other text" });
    try tmp.dir.rename("other.pdf", tmp.dir, "a.pdf", io);
    try std.testing.expectError(error.OutputChanged, effect.perform_fn(effect.context));
    // A package that is not the document its name says stops on the worker.
    var document = try port.prepare_fn(port.context, root, .chosen, "a.docx", .open);
    defer document.deinit();
    var document_worker: TestFileEffect = .{ .effect = &document };
    try std.testing.expectError(error.RestrictedOutput, document_worker.inspect());
    try std.testing.expectError(error.RestrictedOutput, document.perform_fn(document.context));
    try std.testing.expectEqual(@as(usize, 2), Spy.calls);
}

test "SDK consumption HTML output opens in the https application through Runtime with the filesystem grant" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "report.html", .data = "<p>report</p>" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const absolute = try output_file.absolutePath(allocator, root, "report.html");
    defer allocator.free(absolute);
    const expected = try nativePath(allocator, if (builtin.os.tag == .windows) .windows else .posix, absolute);
    defer allocator.free(expected);
    const harness = try native_sdk.TestHarness().create(allocator, .{});
    defer harness.destroy(allocator);
    var adapter = Adapter.init(io, std.Thread.getCurrentId());
    adapter.native_runtime = &harness.runtime;
    adapter.platform_services = harness.runtime.options.platform.services;
    const port = adapter.fileEffects();
    var effect = try port.prepare_fn(port.context, root, .chosen, "report.html", .open);
    defer effect.deinit();
    var worker: TestFileEffect = .{ .effect = &effect };
    try worker.inspect();
    const granted = [_][]const u8{native_sdk.security.permission_filesystem};

    // No application takes https URLs: nothing opens.
    harness.runtime.options.security.permissions = &granted;
    harness.null_platform.default_app_id = "";
    try std.testing.expectError(error.FileOpenFailed, effect.perform_fn(effect.context));
    // Without the grant the Runtime refuses before the platform sees the path.
    harness.null_platform.default_app_id = "browser.app";
    harness.runtime.options.security.permissions = &.{};
    try std.testing.expectError(error.FileOpenFailed, effect.perform_fn(effect.context));
    try std.testing.expectEqual(@as(usize, 0), harness.null_platform.open_path_count);
    // With it, the file's own path goes to that application, whatever opens `.html`.
    harness.runtime.options.security.permissions = &granted;
    try effect.perform_fn(effect.context);
    try std.testing.expectEqual(@as(usize, 1), harness.null_platform.open_path_count);
    try std.testing.expectEqualStrings(expected, harness.null_platform.lastOpenedPath());
    try std.testing.expectEqualStrings("browser.app", harness.null_platform.lastOpenedApp().?);
}

test "SDK consumption HTML output in a folder opens its local web site through the system opener" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const fs_engine = @import("metawork_fs_engine");
    const Spy = struct {
        var calls: usize = 0;
        var url: [web_site.max_url_bytes]u8 = undefined;
        var url_len: usize = 0;
        fn open(_: ?*anyopaque, value: []const u8) !void {
            calls += 1;
            @memcpy(url[0..value.len], value);
            url_len = value.len;
        }
    };
    Spy.calls = 0;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "data");
    try tmp.dir.createDirPath(io, "workspace/site");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/site/report.html", .data = "<p>report</p>" });
    const root = try tmp.dir.realPathFileAlloc(io, "workspace", allocator);
    defer allocator.free(root);
    const data = try tmp.dir.realPathFileAlloc(io, "data", allocator);
    defer allocator.free(data);
    var engine: fs_engine.Engine = undefined;
    engine.init(io);
    defer engine.deinit();
    var sites: web_site.Sites = undefined;
    var registry = @import("config_file").testing.file(.web_sites, data);
    registry.files = engine.files(0);
    sites.init(allocator, .{ .registry = registry, .ports = web_site.portsFor(.automation) });
    defer sites.deinit();
    const harness = try native_sdk.TestHarness().create(allocator, .{});
    defer harness.destroy(allocator);
    var adapter = Adapter.init(io, std.Thread.getCurrentId());
    adapter.native_runtime = &harness.runtime;
    adapter.platform_services = harness.runtime.options.platform.services;
    adapter.platform_services.?.open_external_url_fn = Spy.open;
    const port = adapter.fileEffects();
    // Without the server, a folder's HTML has nowhere to open.
    try std.testing.expectError(error.UnsupportedService, port.prepare_fn(port.context, root, .chosen, "site/report.html", .open));
    adapter.web_sites = &sites;
    try std.testing.expectEqual(@as(?control_ports.FileOpenKind, .browser), port.open_kind_fn(port.context, .chosen, "site/report.html"));

    var effect = try port.prepare_fn(port.context, root, .chosen, "site/report.html", .open);
    defer effect.deinit();
    var worker: TestFileEffect = .{ .effect = &effect };
    try worker.inspect();
    try std.testing.expectEqual(@as(usize, 0), Spy.calls);
    const granted = [_][]const u8{native_sdk.security.permission_filesystem};
    harness.runtime.options.security.permissions = &granted;
    try effect.perform_fn(effect.context);
    // Only the URL the site owner built goes out; no path is handed over.
    try std.testing.expectEqual(@as(usize, 1), Spy.calls);
    try std.testing.expectEqual(@as(usize, 0), harness.null_platform.open_path_count);
    const url = Spy.url[0..Spy.url_len];
    try std.testing.expect(std.mem.startsWith(u8, url, "http://127.0.0.1:"));
    try std.testing.expect(std.mem.endsWith(u8, url, "/report.html"));
    // The browser gets the page from that URL.
    const port_text = url["http://127.0.0.1:".len..std.mem.lastIndexOfScalar(u8, url, '/').?];
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(try std.fmt.parseInt(u16, port_text, 10)) };
    const stream = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer stream.close(io);
    var write_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.print("GET /report.html HTTP/1.1\r\nHost: 127.0.0.1:{s}\r\nSec-Fetch-Site: none\r\n\r\n", .{port_text});
    try writer.interface.flush();
    var read_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const response = try reader.interface.allocRemaining(allocator, .limited(4096));
    defer allocator.free(response);
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, response, "\r\n\r\n<p>report</p>"));

    // An open whose site never served stops it again when it is released.
    var unperformed = try port.prepare_fn(port.context, root, .chosen, "site/report.html", .open);
    var unperformed_worker: TestFileEffect = .{ .effect = &unperformed };
    try unperformed_worker.inspect();
    unperformed.deinit();
    try std.testing.expectEqual(@as(usize, 1), Spy.calls);
    // A system that does not take the URL fails the open.
    adapter.platform_services.?.open_external_url_fn = struct {
        fn refuse(_: ?*anyopaque, _: []const u8) !void {
            return error.UnsupportedService;
        }
    }.refuse;
    try std.testing.expectError(error.FileOpenFailed, effect.perform_fn(effect.context));
}

test "SDK consumption Output Save picker freezes selected path for worker publication" {
    const Probe = struct {
        source: control_ports.FileSaveInput,
        effect: ?control_ports.OwnedFileSave = null,
        cancelled: bool = false,
        fn borrow(raw: *anyopaque, _: u64) !control_ports.FileSaveInput {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.source;
        }
        fn complete(raw: *anyopaque, _: u64, result: control_ports.FileSave.Result) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (result) {
                .selected => |effect| self.effect = effect,
                .cancelled => self.cancelled = true,
                .failed => @panic("unexpected Save As failure"),
            }
        }
    };
    const Worker = struct {
        effect: *control_ports.OwnedFileSave,
        operation: enum { stage, publish },
        cancelled: std.atomic.Value(bool) = .init(false),
        result: anyerror!void = error.NotStarted,
        fn run(self: *@This()) void {
            self.result = switch (self.operation) {
                .stage => self.effect.stage_fn(self.effect.context, &self.cancelled),
                .publish => self.effect.publish_fn(self.effect.context),
            };
        }
        fn execute(self: *@This()) !void {
            const thread = try std.Thread.spawn(.{}, run, .{self});
            thread.join();
            return self.result;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source.txt", .data = "abc" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "selected.txt", .data = "keep" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const selected = try std.fs.path.join(std.testing.allocator, &.{ root, "selected.txt" });
    defer std.testing.allocator.free(selected);
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    const app: native_sdk.App = .{ .context = harness, .name = "save-publication", .source = native_sdk.WebViewSource.html("<p>Save</p>") };
    try harness.runtime.dispatchPlatformEvent(app, .app_start);
    harness.null_platform.useAsyncDialogs(&harness.runtime.options.platform.services);
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    adapter.native_runtime = &harness.runtime;
    const port = adapter.fileSave();
    var probe: Probe = .{ .source = .{ .io = std.testing.io, .workspace_root = root, .relative_path = "source.txt" } };
    const completion: control_ports.FileSave.Completion = .{ .context = &probe, .borrow_source_fn = Probe.borrow, .complete_fn = Probe.complete };
    const cancelled = try port.begin_fn(port.context, 1, 1, "source.txt", &completion);
    try harness.null_platform.finishDialog(cancelled, .cancelled, "", .primary);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    try std.testing.expect(probe.cancelled);
    try std.testing.expect(probe.effect == null);
    const chosen = try port.begin_fn(port.context, 2, 1, "source.txt", &completion);
    try harness.null_platform.finishDialog(chosen, .selected, selected, .primary);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    var effect = probe.effect.?;
    defer effect.deinit();
    // SDK completion storage has been released before worker publication.
    var worker: Worker = .{ .effect = &effect, .operation = .stage };
    try worker.execute();
    const before = try tmp.dir.readFileAlloc(std.testing.io, "selected.txt", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(before);
    try std.testing.expectEqualStrings("keep", before);
    worker.operation = .publish;
    try worker.execute();
    const after = try tmp.dir.readFileAlloc(std.testing.io, "selected.txt", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("abc", after);
}

test "SDK consumption async dialogs check capability before request and deliver typed outcomes later" {
    const Probe = struct {
        calls: usize = 0,
        operation: u64 = 0,
        result: enum { none, files, primary, cancelled, failed } = .none,
        fn receive(context: *anyopaque, operation: u64, result: control_ports.NativeDialog.Result) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.operation = operation;
            self.result = switch (result) {
                .files => .files,
                .button => .primary,
                .cancelled => .cancelled,
                .failed => .failed,
            };
        }
    };
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    const app: native_sdk.App = .{ .context = harness, .name = "async-dialog-test", .source = native_sdk.WebViewSource.html("<p>Dialog</p>") };
    try harness.runtime.dispatchPlatformEvent(app, .app_start);
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    adapter.native_runtime = &harness.runtime;
    defer adapter.native_runtime = null;
    var probe: Probe = .{};
    const completion: control_ports.NativeDialog.Completion = .{ .context = &probe, .result_fn = Probe.receive };
    try std.testing.expect(!adapter.supportsAsyncDialogs());
    try std.testing.expectError(error.UnsupportedService, Adapter.requestDialog(&adapter, 1, 1, .{ .open = .{} }, &completion));
    harness.null_platform.useAsyncDialogs(&harness.runtime.options.platform.services);
    try std.testing.expect(adapter.supportsAsyncDialogs());
    const port = adapter.dispatcherPlatform();
    try std.testing.expectError(error.InvalidDialogOptions, port.request_dialog_fn(port.context, 41, 1, .{ .open = .{ .title = "bad\x00title" } }, &completion));
    const id = try port.request_dialog_fn(port.context, 42, 1, .{ .open = .{ .allow_multiple = true, .filters = &.{.{ .name = "Images", .extensions = &.{"png"} }} } }, &completion);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try harness.null_platform.finishDialog(id, .selected, "/a.txt\n/b.txt", .primary);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    try std.testing.expectEqual(@as(u64, 42), probe.operation);
    try std.testing.expectEqual(.files, probe.result);
    const message = try port.request_dialog_fn(port.context, 43, 1, .{ .message = .{ .message = "Approve?" } }, &completion);
    try harness.null_platform.finishDialog(message, .cancelled, "", .primary);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    try std.testing.expectEqual(.cancelled, probe.result);
    const cancelled = try port.request_dialog_fn(port.context, 44, 1, .{ .open = .{} }, &completion);
    port.cancel_dialog_fn(port.context, cancelled);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    try std.testing.expectEqual(@as(u64, 44), probe.operation);
    try std.testing.expectEqual(.cancelled, probe.result);
    const failed = try port.request_dialog_fn(port.context, 45, 1, .{ .message = .{} }, &completion);
    try harness.null_platform.finishDialog(failed, .failed, "", .primary);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    try std.testing.expectEqual(.failed, probe.result);
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
    harness.runtime.options.platform.services.cancel_dialog_fn = null;
    try std.testing.expectError(error.UnsupportedService, port.request_dialog_fn(port.context, 46, 1, .{ .open = .{} }, &completion));
}

test "SDK consumption Save As borrows the frozen source only during selected completion" {
    const Probe = struct {
        borrows: usize = 0,
        completions: usize = 0,
        outcome: enum { none, selected, cancelled, failed } = .none,
        reject_source: bool = false,
        fn borrow(context: *anyopaque, _: u64) !control_ports.FileSaveInput {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.borrows += 1;
            if (self.reject_source) return error.UnknownFile;
            return .{ .io = std.testing.io, .workspace_root = if (builtin.os.tag == .windows) "C:\\workspace" else "/tmp/workspace", .relative_path = "report.txt" };
        }
        fn complete(context: *anyopaque, _: u64, result: control_ports.FileSave.Result) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.completions += 1;
            self.outcome = switch (result) {
                .selected => .selected,
                .cancelled => .cancelled,
                .failed => .failed,
            };
            if (result == .selected) {
                var effect = result.selected;
                effect.deinit();
            }
        }
    };
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    const app: native_sdk.App = .{ .context = harness, .name = "save-dialog-test", .source = native_sdk.WebViewSource.html("<p>Save</p>") };
    try harness.runtime.dispatchPlatformEvent(app, .app_start);
    harness.null_platform.useAsyncDialogs(&harness.runtime.options.platform.services);
    var adapter = Adapter.init(std.testing.io, std.Thread.getCurrentId());
    adapter.native_runtime = &harness.runtime;
    defer adapter.native_runtime = null;
    const port = adapter.fileSave();
    var probe: Probe = .{};
    const completion: control_ports.FileSave.Completion = .{ .context = &probe, .borrow_source_fn = Probe.borrow, .complete_fn = Probe.complete };
    const cancelled = try port.begin_fn(port.context, 1, 1, "report.txt", &completion);
    try std.testing.expectEqual(@as(usize, 0), probe.borrows);
    try harness.null_platform.finishDialog(cancelled, .cancelled, "", .primary);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    try std.testing.expectEqual(.cancelled, probe.outcome);
    try std.testing.expectEqual(@as(usize, 0), probe.borrows);
    const selected = try port.begin_fn(port.context, 2, 1, "report.txt", &completion);
    try harness.null_platform.finishDialog(selected, .selected, if (builtin.os.tag == .windows) "C:\\export\\report.txt" else "/tmp/export/report.txt", .primary);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    try std.testing.expectEqual(.selected, probe.outcome);
    try std.testing.expectEqual(@as(usize, 1), probe.borrows);
    probe.reject_source = true;
    const stale = try port.begin_fn(port.context, 3, 1, "report.txt", &completion);
    try harness.null_platform.finishDialog(stale, .selected, "/tmp/export/report.txt", .primary);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    try std.testing.expectEqual(.failed, probe.outcome);
    try std.testing.expectEqual(@as(usize, 3), probe.completions);
}
