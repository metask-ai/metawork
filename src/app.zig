const std = @import("std");
const runner = @import("runner");
const native_sdk = @import("native_sdk");
const bridge_api = @import("metawork_bridge");
const agent = @import("metawork_agent");
const output_file = @import("app_output_file");
const product_task = @import("metawork_product_task");
const product_workspace = @import("metawork_product_workspace");
const product_control = @import("metawork_product_control");
const models_contract = @import("metawork_product_models_contract");
const models_ports = @import("product_models_ports");
const mcp_configuration = @import("metawork_product_mcp").contract;
const account_api = @import("metawork_account");
const app_identity = @import("metawork_app_identity");
const mcp_platform = @import("metawork_mcp_platform");
const mcp_oauth = @import("metawork_mcp_oauth");
const account_coordinator = @import("account_coordinator");
const account_contract = @import("metawork_account_contract");
const account_platform_binding = @import("app/account_platform_binding.zig");
const models_coordinator = @import("models_coordinator");
const models_automation_vault = @import("app/models_automation_vault.zig");
const models_platform_binding = @import("app/models_platform_binding.zig");
const metask_http_transport = @import("app/metask_http_transport.zig");
const completion_http_transport = @import("app/completion_http_transport.zig");
const oauth_loopback_transport = @import("metawork_oauth_loopback_transport");
const agent_event_coordinator = @import("app/agent_event_coordinator.zig");
const app_automation = @import("app/automation.zig");
const frontend = @import("app/frontend.zig");
const mcp_startup = @import("app/mcp_startup.zig");
const mcp_bridge_adapter = @import("app/mcp_bridge_adapter.zig");
const mcp_oauth_coordinator = @import("app/mcp_oauth_coordinator.zig");
const mcp_management_coordinator = @import("app/mcp_management_coordinator.zig");
const app_paths = @import("app/paths.zig");
const sensitive_places = @import("app/sensitive_places.zig");
const office_skills = @import("app/office_skills.zig");
const app_platform = @import("app/platform.zig");
const attachment_images = @import("app/attachment_images.zig");
const app_single_instance = @import("app/single_instance_coordinator.zig");
const startup_migration = @import("app/startup_migration.zig");

/// One-time startup migrations, in the order they run at each point of
/// startup (app/startup_migration.zig). The storage layout migration joins
/// this list.
const startup_migrations = startupMigrationsFor(app_identity.artifact_kind, app_identity.switched_to_release_identity);

fn startupMigrationsFor(comptime kind: app_identity.ArtifactKind, comptime switched: bool) []const startup_migration.Migration {
    // Transition T3 (docs/transition-compatibility.md): only a release build
    // of the switched identity migrates. Before the switch a release build
    // compiles and runs its tests, but a local run must not move the data
    // and credentials of the installed 0.3.x or mark them migrated.
    return if (kind == .release and switched) &.{
        @import("app/identity_migration/root.zig").migration,
    } else &.{};
}
const fault = @import("app_fault");
const execution_host = @import("app_execution_host");
const execution_mode = @import("app_execution_mode");
const execution_client = @import("app_execution_client");
const execution_server = @import("app_execution_server");
const agent_link = @import("metawork_agent_link");
const event_pump = @import("event_pump");
const app_stores = @import("app/stores.zig");
const app_window = @import("app/window.zig");
const builtin = @import("builtin");
const process_spawn = @import("app_process_spawn");
const product_update = @import("metawork_product_update");
const update_coordinator = @import("app/update_coordinator.zig");
pub const testInstallReceiptStartup = update_coordinator.testInstallReceiptStartup;

/// Decodes through the attachment decode adapter on the calling thread with
/// the given platform services, for test roots that link a platform decoder.
pub fn testDecodeAttachmentImage(io: std.Io, services: native_sdk.platform.PlatformServices, bytes: []const u8, buffer: []u8, max_pixels: usize) !@import("metawork_image_pixels").Size {
    var adapter = app_platform.Adapter.init(io, std.Thread.getCurrentId());
    adapter.platform_services = services;
    return attachment_images.decode(&adapter, bytes, buffer, max_pixels);
}
const update_http = @import("app/update_http_transport.zig");
const feedback_coordinator = @import("app/feedback_coordinator.zig");
const feedback_http = @import("app/feedback_http_transport.zig");
const app_settings = @import("app/settings.zig");
const legacy_preferences_import = @import("app/legacy_preferences_import.zig");
const fs_clients = @import("app/fs_clients.zig");
/// Transition T4 (src/app/identity_migration/legacy_import.zig): the old
/// credentials the identity migration left for the user. Only a release
/// build of the release identity on macOS can have any.
const legacy_credentials = @import("app/identity_migration/legacy_import.zig");
const legacy_credentials_enabled = builtin.os.tag == .macos and app_identity.artifact_kind == .release and app_identity.switched_to_release_identity;
const drafts_coordinator = @import("app/drafts_coordinator.zig");
const fs_contract = @import("metawork_fs_contract");
const fs_engine = @import("metawork_fs_engine");
const product_feedback = @import("metawork_product_feedback");
const product_drafts = @import("metawork_product_drafts");
const product_inbox = @import("metawork_product_inbox");
const inbox_coordinator = @import("app/inbox_coordinator.zig");
const inbox_http = @import("app/inbox_http_transport.zig");

pub const log_options: std.Options = .{ .log_level = .info };
const log = @import("metawork_log_contract");
const logging = @import("app_logging");

pub const panic = std.debug.FullPanic(capturePanic);

/// The SDK still owns the panic artifact (`last-panic.txt`). This only adds
/// the Runs the panic interrupted, which that artifact cannot carry, and then
/// hands the panic on unchanged.
fn capturePanic(message: []const u8, first_trace_address: ?usize) noreturn {
    @branchHint(.cold);
    fault.capturePanic(first_trace_address);
    native_sdk.debug.capturePanic(message, first_trace_address);
}

/// `std.debug`'s own fault handler, reached through its documented root hook
/// (`src/main.zig` re-exports this namespace). It records what the vectored
/// handler deliberately leaves alone -- access violations and misaligned
/// access, which only `std.debug`'s own policy declares fatal -- and then
/// hands the fault straight back, so the process still dies exactly as it
/// does today.
pub const debug = struct {
    pub fn handleSegfault(
        address: ?usize,
        name: []const u8,
        context: ?std.debug.CpuContextPtr,
    ) noreturn {
        fault.captureStandardSegfault(
            address,
            if (context) |value| value.getPc() else 0,
            if (context) |value| value.getFp() else 0,
        );
        std.debug.defaultHandleSegfault(address, name, context);
    }
};

/// Fault breadcrumbs for Product Control: the worker owning a Run publishes
/// its identity for the length of the Run. `role` is the Application's, and
/// there is one caller.
fn beginRunBreadcrumb(_: ?*anyopaque, task_id: u64, run_id: u64) u32 {
    return fault.beginRun(task_id, run_id);
}

fn finishRunBreadcrumb(_: ?*anyopaque, claim: u32, task_id: u64, run_id: u64) void {
    fault.finishRun(claim, task_id, run_id);
}

const fault_identity: fault.Identity = .{
    .version = app_identity.version,
    .artifact_kind = switch (app_identity.artifact_kind) {
        .development => .development,
        .release => .release,
        .automation => .automation,
    },
    .core_manifest_sha256 = fault.digestFromHex(agent.core_manifest_sha256),
    .core_abi_revision = agent.core_abi_revision,
};

fn canonicalArchiveFile(io: std.Io, path: []const u8) ![]u8 {
    if (path.len == 0 or path.len > product_control.AttachmentArchiveTool.max_path_bytes or
        !std.fs.path.isAbsolute(path) or !std.unicode.utf8ValidateSlice(path) or
        std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArchiveConfiguration;
    const canonical = try std.Io.Dir.realPathFileAbsoluteAlloc(io, path, std.heap.c_allocator);
    errdefer std.heap.c_allocator.free(canonical);
    const file = try std.Io.Dir.openFileAbsolute(io, canonical, .{});
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidArchiveConfiguration;
    return canonical;
}

const pending_ui_json_capacity = 256 * 1024;
const terminal_diagnostic_capacity = 512;
// 16 concurrent executions: workers spend their lives blocked on network
// or on an indefinite UI wait, so the bound is about parallel model
// conversations, not CPU. Sized so approval-blocked runs cannot easily
// exhaust the pool.
const host_worker_count = 16;

const FrozenFileDelivery = struct {
    io: std.Io,
    main_thread_id: std.Thread.Id,
    root: []u8,

    fn prepare(io: std.Io, main_thread_id: std.Thread.Id, root: []const u8) ?product_task.OwnedFileDelivery {
        if (std.Thread.getCurrentId() != main_thread_id) return null;
        const allocator = std.heap.c_allocator;
        const owned = allocator.dupe(u8, root) catch return null;
        const self = allocator.create(FrozenFileDelivery) catch {
            allocator.free(owned);
            return null;
        };
        self.* = .{ .io = io, .main_thread_id = main_thread_id, .root = owned };
        return .{ .input = .{ .context = self, .inspect_fn = inspect }, .release_fn = release };
    }

    fn inspect(context: *anyopaque, path: []const u8, cancelled: *const std.atomic.Value(bool)) agent.FileDeliveryInspection {
        const self: *FrozenFileDelivery = @ptrCast(@alignCast(context));
        const value = output_file.inspect(self.io, .{
            .workspace_root = self.root,
            .relative_path = path,
            .main_thread_id = self.main_thread_id,
        }, cancelled) catch |err| return .{ .failed = switch (err) {
            error.Cancelled, error.Canceled => .cancelled,
            error.FileNotFound => .missing,
            error.OutputTooLarge => .too_large,
            error.OutputChanged => .changed,
            error.InvalidOutputPath, error.InvalidWorkspaceRoot, error.NotRegularOutput, error.AccessDenied, error.SymLinkLoop, error.MainThreadFileEffect => .restricted,
            else => .read_failed,
        } };
        return .{ .verified = .{ .size_bytes = value.size_bytes, .sha256 = value.sha256 } };
    }

    fn release(context: *anyopaque) void {
        const self: *FrozenFileDelivery = @ptrCast(@alignCast(context));
        std.debug.assert(std.Thread.getCurrentId() == self.main_thread_id);
        std.heap.c_allocator.free(self.root);
        std.heap.c_allocator.destroy(self);
    }
};

const office_component = @import("app/office_component.zig");
const office_component_download = @import("app/office_component_download.zig");

const App = struct {
    env_map: *std.process.Environ.Map,
    io: std.Io,
    frontend_asset_root: []const u8,
    main_thread_id: std.Thread.Id,
    automation: app_automation.Adapter,
    platform: app_platform.Adapter,
    vision_decodes: attachment_images.Queue = .{},
    completion_transport: completion_http_transport.Backend,
    account_path: []const u8 = "",
    /// What `startup_migrations` use once the credential store answers.
    migration_engine: ?*fs_engine.Engine = null,
    migration_data_dir: []const u8 = "",
    migration_mcp_dir: []const u8 = "",
    account_platform_binding: ?account_platform_binding.Adapter = null,
    models_platform_binding: ?models_platform_binding.Adapter = null,
    dispatcher: ?*bridge_api.Dispatcher = null,
    /// The execution process's owner. AgentCore runs in that process, never
    /// in this one; set before `start`, and nothing is started until a call
    /// needs the process.
    execution: ?*execution_client.Owner = null,
    control: ?*product_control.Runtime = null,
    agent_shutdown: bool = false,
    agent_events: agent_event_coordinator.Coordinator = .{},
    account_coordinator: ?*account_coordinator.Coordinator = null,
    models_coordinator: ?*models_coordinator.Coordinator = null,
    automation_models_vault: ?*models_automation_vault.Vault = null,
    account_started: bool = false,
    models_started: bool = false,
    control_storage: ?*product_control.Runtime = null,
    control_configuration: product_control.Configuration = .{},
    control_initialized: bool = false,
    mcp_configuration_store: ?*mcp_configuration.FileStore = null,
    mcp_credential_store: ?mcp_platform.CredentialStore = null,
    mcp_authorizations: ?mcp_platform.HttpAuthorizations = null,
    mcp_management: ?mcp_management_coordinator.Coordinator = null,
    mcp_budget: ?*mcp_platform.CatalogBudget = null,
    mcp_oauth_refresh: ?mcp_oauth_coordinator.Coordinator = null,
    mcp_candidate_turn: bool = false,
    log_deadline: ?std.Io.Clock.Timestamp = null,
    exit_reason: enum { unknown, user_quit, startup_failed } = .unknown,
    last_auto_reload_ns: ?u64 = null,
    recovery_pending: bool = false,
    recovery_dialog: ?native_sdk.platform.DialogRequestId = null,
    recovery_deferred: ?enum { hidden, busy, unsupported } = null,
    window_logged: bool = false,
    exit_logged: bool = false,
    single_instance: ?*app_single_instance.Coordinator = null,
    switch_target: ?app_single_instance.Target = null,
    switch_quitting: bool = false,
    interactive_launch: bool = true,
    update_transport: ?update_http.Adapter = null,
    updates: ?update_coordinator.Coordinator = null,
    office_component: ?office_component.Coordinator = null,
    component_downloads: ?office_component_download.Http = null,
    inbox_transport: ?inbox_http.Adapter = null,
    /// Where the inbox keeps its mirror of MetaTeam messages.
    inbox_directory: ?[]const u8 = null,
    installer_directory: []const u8 = "",
    /// The data directory, where product components are kept.
    component_data_root: []const u8 = "",
    inbox_source: ?inbox_coordinator.McpSource = null,
    inbox: ?inbox_coordinator.Coordinator = null,
    feedback_transport: ?feedback_http.Adapter = null,
    feedback: ?feedback_coordinator.Coordinator = null,
    /// The settings the user decides; null only before run() opens them.
    settings: ?*app_settings.Store = null,
    /// The fs port and data root the drafts store opens with once Product
    /// Control has read the history; set by run().
    drafts_files: ?fs_contract.Files = null,
    drafts_data_root: ?[]const u8 = null,
    drafts: ?drafts_coordinator.Coordinator = null,
    /// The previous launch's crash summary, handed to feedback at start.
    crash_summary: []const u8 = "",
    /// Whether the previous launch ended in a recorded fault.
    crash_fault: bool = false,
    /// This launch's log directory and session, when it keeps logs.
    log_launch: ?logging.Launch = null,
    log_session_hex: [2 * @sizeOf(@import("metawork_log_contract").Session)]u8 = undefined,
    os_version: [96]u8 = undefined,
    history_restore_owner: ?*app_stores.Stores = null,

    fn prepareFileDelivery(context: *anyopaque, authority: product_workspace.TaskAuthority) ?product_task.OwnedFileDelivery {
        const self: *App = @ptrCast(@alignCast(context));
        return FrozenFileDelivery.prepare(self.io, self.main_thread_id, authority.canonical_root);
    }

    fn app(self: *@This()) native_sdk.App {
        return .{
            .context = self,
            .name = "metawork",
            .source = native_sdk.frontend.productionSource(.{
                .dist = self.frontend_asset_root,
                .entry = frontend.entry,
            }),
            .source_fn = source,
            .start_fn = start,
            .handles_webview_process_gone = true,
            .event_fn = event,
            .stop_fn = stop,
        };
    }

    fn handleInstanceRequest(self: *App, request: app_single_instance.Request) app_single_instance.Status {
        const build = request.launch.build;
        if (self.switch_quitting) return .stopping;
        if (build.eql(.{})) {
            self.instanceHandoff() catch return .rejected;
            return .accepted;
        }
        const status = self.offerSwitch(request);
        if (logging.sink()) |sink| sink.record(if (status == .switch_prompted) .info else .warn, .@"app.instance_switch", .{
            .decision = status,
            .peer_version = log.Version.init(build.version),
            .peer_commit = log.BuildCommit.init(build.commit),
            .peer_build_type = build.kind,
            .origin = @as(?log.Origin, if (status == .switch_prompted) null else .environment),
        });
        return status;
    }

    fn offerSwitch(self: *App, request: app_single_instance.Request) app_single_instance.Status {
        if (!self.interactive_launch or !request.launch.interactive) return .interaction_required;
        const target = app_single_instance.Target.init(self.io, request.launch) catch return .invalid_target;
        return self.presentSwitch(target);
    }

    fn presentSwitch(self: *App, target: app_single_instance.Target) app_single_instance.Status {
        if (self.switch_target) |*pending| return if (pending.matches(&target)) .switch_prompted else .busy;
        const runtime = self.platform.native_runtime orelse return .rejected;
        if (!self.platform.supportsAsyncDialogs()) return .rejected;
        if (runtime.pendingDialogCount() != 0) return .busy;
        runtime.showWindow(app_window.main_window_id) catch return .rejected;
        runtime.focusWindow(app_window.main_window_id) catch return .rejected;
        const zh = systemChinese();
        var buffer: [512]u8 = undefined;
        const current = app_identity.commit;
        const kind: []const u8 = switch (app_identity.build_kind) {
            .development => if (zh) "开发版" else "development",
            .distribution => if (zh) "安装版" else "installed",
            .automation => if (zh) "自动化版" else "automation",
        };
        const sha = if (current.len == 0) "?" else current[0..@min(8, current.len)];
        const args = .{ target.version(), target.commit[0..8], app_identity.version, kind, sha };
        const message = (if (zh) std.fmt.bufPrint(&buffer, "你刚打开的是安装版 {s} ({s})，当前运行的是 {s} {s} ({s})。要重启切换吗？", args) else std.fmt.bufPrint(&buffer, "You opened installed MetaWork {s} ({s}). MetaWork {s} {s} ({s}) is running. Restart to switch?", args)) catch return .rejected;
        self.switch_target = target;
        self.askSwitch(runtime, message, "switch", zh) catch {
            self.switch_target = null;
            return .rejected;
        };
        return .switch_prompted;
    }

    fn askSwitch(self: *App, runtime: *native_sdk.Runtime, message: []const u8, tag: []const u8, zh: bool) !void {
        _ = try runtime.requestMessageDialog(.{ .title = "MetaWork", .message = message, .style = .warning, .primary_button = if (zh) "立即重启" else "Restart now", .secondary_button = if (zh) "稍后" else "Later" }, app_window.main_window_id, .{ .context = self, .tag = tag, .on_result = switchChoice });
    }

    fn switchChoice(context: *anyopaque, runtime: *native_sdk.Runtime, tag: []const u8, result: native_sdk.platform.DialogResult) anyerror!void {
        const self: *App = @ptrCast(@alignCast(context));
        if (self.switch_target == null) return;
        if (result.outcome == .failed) return self.switchFailed(runtime, error.DialogUnavailable);
        if (result.outcome != .selected or result.button != .primary) {
            self.recordSwitch(.later);
            self.switch_target = null;
            return;
        }
        const count = if (self.control) |control| control.runningTaskCount() else 0;
        self.confirmSwitch(runtime, std.mem.eql(u8, tag, "confirm_tasks"), count);
    }

    fn confirmSwitch(self: *App, runtime: *native_sdk.Runtime, tasks_confirmed: bool, count: usize) void {
        const target = if (self.switch_target) |*value| value else return;
        if (count != 0 and !tasks_confirmed) {
            const zh = systemChinese();
            var buf: [192]u8 = undefined;
            const message = (if (zh) std.fmt.bufPrint(&buf, "重启将中断 {d} 个运行中的任务。继续吗？", .{count}) else std.fmt.bufPrint(&buf, "Restarting will interrupt {d} running tasks. Continue?", .{count})) catch unreachable;
            self.askSwitch(runtime, message, "confirm_tasks", zh) catch |err| self.switchFailed(runtime, err);
            return;
        }
        self.restartTo(target) catch |err| self.switchFailed(runtime, err);
    }

    fn recordSwitch(self: *App, decision: enum { later, confirmed }) void {
        const target = &(self.switch_target orelse return);
        logging.record(.@"app.instance_switch", .{ .decision = decision, .peer_version = log.Version.init(target.version()), .peer_commit = log.BuildCommit.init(&target.commit), .peer_build_type = .distribution });
    }

    fn switchFailed(self: *App, runtime: *native_sdk.Runtime, failure: anyerror) void {
        if (self.switch_target) |*target| if (logging.sink()) |sink| sink.record(.@"error", .@"app.instance_switch", .{ .decision = .failed, .@"error" = failure, .origin = .environment, .peer_version = log.Version.init(target.version()), .peer_commit = log.BuildCommit.init(&target.commit), .peer_build_type = .distribution });
        self.switch_target = null;
        _ = runtime.requestMessageDialog(.{ .title = "MetaWork", .style = .critical, .message = if (systemChinese()) "切换失败。当前版本仍在运行，请稍后重试。" else "Could not switch versions. MetaWork is still running. Try again." }, app_window.main_window_id, .{ .context = self, .on_result = dismissSwitchError }) catch {};
    }

    fn dismissSwitchError(_: *anyopaque, _: *native_sdk.Runtime, _: []const u8, _: native_sdk.platform.DialogResult) anyerror!void {}

    fn restartTo(self: *App, target: *const app_single_instance.Target) !void {
        const coordinator = self.single_instance orelse return error.Unavailable;
        const dir = coordinator.lease.dir;
        const ticket = try app_single_instance.prepareTicket(self.io, dir);
        errdefer app_single_instance.clearTicket(self.io, dir);
        var pid_buf: [16]u8 = undefined;
        const pid_text = try std.fmt.bufPrint(&pid_buf, "{d}", .{app_single_instance.currentPid()});
        const token = std.fmt.bytesToHex(ticket, .lower);
        const argv: []const []const u8 = switch (builtin.os.tag) {
            .windows => &.{ target.path(), "--after-exit", pid_text, "--switch-ticket", &token },
            .macos => &.{ "/usr/bin/open", "-n", try app_single_instance.Target.bundlePath(target.path()), "--args", "--after-exit", pid_text, "--switch-ticket", &token },
            else => return error.Unsupported,
        };
        // A development primary may carry a Vite URL, HMR and require-primary
        // in its environment. An installed Host starts with production inputs.
        var env = try self.env_map.clone(std.heap.c_allocator);
        defer env.deinit();
        for ([_][]const u8{ "NATIVE_SDK_FRONTEND_URL", "NATIVE_SDK_HMR", "NATIVE_SDK_MODE", "METAWORK_DEV_REQUIRE_PRIMARY", "METAWORK_LOCAL_ARCHIVE_PYTHON", "METAWORK_LOCAL_ARCHIVE_HELPER" }) |key| _ = env.swapRemove(key);
        try target.recheck(self.io);
        var child = try process_spawn.spawn(self.io, .{ .argv = argv, .environ_map = &env, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        if (builtin.os.tag == .macos) {
            const term = try child.wait(self.io);
            if (term != .exited or term.exited != 0) return error.LaunchFailed;
        } else if (builtin.os.tag == .windows) {
            if (child.id) |handle| std.os.windows.CloseHandle(handle);
            std.os.windows.CloseHandle(child.thread_handle);
        }
        self.switch_quitting = true;
        errdefer self.switch_quitting = false;
        self.recordSwitch(.confirmed);
        try quitForUpdate(self);
    }

    fn instanceHandoff(self: *App) !void {
        const runtime = self.platform.native_runtime orelse return error.RuntimeUnavailable;
        try runtime.showWindow(app_window.main_window_id);
        try runtime.focusWindow(app_window.main_window_id);
        self.promptRecovery(runtime);
        logging.record(.@"app.instance_handoff", .{ .secondary_exit_reason = .single_instance_handoff, .decision = .activated, .peer_version = log.Version.init(app_identity.version), .peer_commit = log.BuildCommit.init(app_identity.commit), .peer_build_type = app_identity.build_kind });
    }

    fn source(context: *anyopaque) anyerror!native_sdk.WebViewSource {
        const self: *@This() = @ptrCast(@alignCast(context));
        return frontend.source(self.env_map, self.frontend_asset_root);
    }

    /// Before any owner reads a credential.
    fn runCredentialMigrations(self: *@This(), native_runtime: *native_sdk.Runtime) void {
        const engine = self.migration_engine orelse return;
        for (startup_migrations) |migration| if (migration.before_credentials) |step| step(.{
            .io = self.io,
            .allocator = std.heap.c_allocator,
            .files = engine.files(@intFromEnum(migration.fs_client)),
            .data_dir = self.migration_data_dir,
            .models_dir = self.account_path,
            .mcp_dir = self.migration_mcp_dir,
            .runtime = native_runtime,
            .sink = self.control_configuration.log_sink,
        });
    }

    fn start(context: *anyopaque, native_runtime: *native_sdk.Runtime) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        errdefer self.exit_reason = .startup_failed;
        try self.platform.start(native_runtime);
        if (self.single_instance) |coordinator|
            if (coordinator.bindWakeAndDrain(.{
                .context = &self.platform,
                .notify_fn = app_platform.Adapter.notifyMainLoop,
            })) coordinator.queue.dispatch(self, handleInstanceRequest);
        if (self.platform.services() != null) self.runCredentialMigrations(native_runtime);
        self.mcp_credential_store = .{
            .io = self.io,
            .runtime = native_runtime,
            .main_thread_id = self.main_thread_id,
        };
        const mcp_management_host = mcp_management_coordinator.platformHost(&self.platform);
        var mcp_host_environment = mcp_platform.HostEnvironment.fromProcess(self.env_map);
        mcp_host_environment.http_engine = self.completion_transport.http;
        const startup_preparation = try mcp_startup.prepare(
            self.mcp_configuration_store,
            if (self.mcp_credential_store) |*store| store else null,
            self.control_configuration.log_sink,
        );
        var preparation = startup_preparation.preparation;
        var preparation_owned = true;
        defer if (preparation_owned) preparation.deinit();
        var runtime_manifest = try mcp_startup.emptyRuntimeManifest(std.heap.c_allocator);
        var runtime_manifest_owned = true;
        defer if (runtime_manifest_owned) runtime_manifest.deinit();
        // The one Runtime port everything below drives: the execution
        // process's, through the link.
        const agent_port = (self.execution orelse @panic("execution process owner is not composed")).runtimePort();
        self.mcp_budget = try mcp_platform.CatalogBudget.init(std.heap.c_allocator, self.io, agent_port);
        mcp_host_environment.catalog_budget = self.mcp_budget;
        self.mcp_authorizations = .{ .allocator = std.heap.c_allocator };
        // Startup preparation may transiently own resolved credential bytes.
        // The empty Runtime cannot consume them, and Product Control must never
        // retain them; the normal apply coordinator resolves them again.
        preparation.releaseCredentials();
        const control_storage = self.control_storage orelse
            @panic("Product Control storage is not composed");
        var configuration = self.control_configuration;
        const custom_provider_capability_available =
            !self.automation.active() and
            self.platform.services() != null;
        configuration.custom_providers = .{
            .management = custom_provider_capability_available,
            .secret_capture = custom_provider_capability_available,
            .model_test = custom_provider_capability_available,
        };
        if (self.mcp_budget) |budget| configuration.mcp_catalog = budget.catalog();
        configuration.mcp = .{
            .preparation = &preparation,
            .activation = null,
            .activation_failed = false,
            .management = if (self.mcp_configuration_store) |store| .{
                .persistence = store.mutationPersistence(),
                .credentials = self.mcp_credential_store.?.effects(),
                .locator_generator = self.mcp_credential_store.?.locatorGenerator(),
                .identity_generator = self.mcp_credential_store.?.serverIdentityGenerator(),
                .limits = mcp_startup.configuration_limits,
                .log_sink = configuration.log_sink,
                .initial_health = startup_preparation.management_health,
                .runtime_manifest = &runtime_manifest,
            } else null,
            .host_capabilities = .{
                .connection_approval = mcp_management_host.confirmation_available,
                .secret_capture = mcp_management_host.capture_available,
                .oauth = mcp_management_host.oauth_available and
                    mcp_management_host.confirmation_available,
            },
        };
        control_storage.* = try product_control.Runtime.init(
            std.heap.c_allocator,
            self.io,
            agent_port,
            .{
                .worker_count = host_worker_count,
                .queue_capacity = 8,
                .max_tasks = 50,
                .max_history_bytes = 256 * 1024 * 1024,
                .max_pending_ui_json_bytes = pending_ui_json_capacity,
                .max_pending_ui_requests = host_worker_count,
                .max_terminal_diagnostic_bytes = terminal_diagnostic_capacity,
            },
            configuration,
        );
        preparation_owned = false;
        if (configuration.mcp.management != null) runtime_manifest_owned = false;
        self.control = control_storage;
        self.control_initialized = true;
        self.control_configuration.task_persistence.restore_fn = null;
        if (self.history_restore_owner) |stores| stores.releaseTaskRestore();
        self.history_restore_owner = null;

        try self.platform.installScheduleHost(control_storage.scheduleHost());
        self.mcp_management = mcp_management_coordinator.Coordinator.init(
            std.heap.c_allocator,
            self.io,
            control_storage.mcpManagementPort(),
            agent_port,
            &self.mcp_credential_store.?,
            &self.mcp_authorizations.?,
            mcp_management_host,
            mcp_host_environment,
        );
        self.mcp_management.?.log_sink = configuration.log_sink;
        (self.dispatcher orelse @panic("Bridge Dispatcher is not composed")).attachMcpManagementHost(
            mcp_bridge_adapter.host(&self.mcp_management.?),
        );
        // Initial MCP connection and catalog discovery use the same complete
        // declarative apply transaction as later Desired mutations. No
        // external MCP effect remains on the Application readiness path.
        _ = self.mcp_management.?.applyConfiguration(.automatic) catch {};
        self.mcp_oauth_refresh = mcp_oauth_coordinator.Coordinator.init(
            std.heap.c_allocator,
            self.io,
            self.completion_transport.http,
            control_storage.mcpOauthPort(),
            &self.mcp_credential_store.?,
            &self.mcp_authorizations.?,
            mcp_oauth_coordinator.platformHost(&self.platform),
        );
        self.mcp_oauth_refresh.?.start();
        const account = self.account_coordinator orelse
            @panic("Account coordinator is not composed");
        const models_management = self.models_coordinator orelse
            @panic("Models coordinator is not composed");
        // run() only reserves Product storage; Runtime.init above must finish
        // before installing capabilities that initialization would overwrite.
        control_storage.setAccountProjectionCredentials(account.runtime.accessTokenProjection());
        control_storage.setImageRunPreparation(models_management.imageRunPreparation());
        control_storage.setMetaskCredentials(models_management.metaskCredentials());
        control_storage.setVideoRunPreparation(models_management.videoRunPreparation());
        control_storage.setAccountAuthorization(account.authorizationQuery());
        account.setCredentialRenewal(control_storage.metaskCredentialRenewal());
        // Every Metask 401 on the Account token is Account's to judge.
        control_storage.setAccountUnauthorizedReport(account.unauthorizedReport());
        models_management.setUnauthorizedReport(account.unauthorizedReport());
        control_storage.setFileDeliveryPreparation(.{ .context = self, .prepare_fn = prepareFileDelivery, .validate_path_fn = output_file.validatePath });
        control_storage.setFileEffects(self.platform.fileEffects());
        control_storage.setFileSave(self.platform.fileSave());
        models_management.setProbeNotifier(.{
            .context = &self.platform,
            .notify_fn = app_platform.Adapter.notifyRequired,
        });
        const model_timers = self.platform.dispatcherPlatform();
        models_management.setHost(.{
            .context = model_timers.context,
            .now_ns_fn = model_timers.now_fn,
            .start_timer_fn = model_timers.start_timer_fn,
            .cancel_timer_fn = model_timers.cancel_timer_fn,
        });
        // The catalog beat runs only while MetaWork is in front.
        models_management.setActive(native_runtime.app_active);
        if (self.automation.active()) {
            const vault = self.automation_models_vault orelse
                @panic("automation Models vault is not composed");
            models_management.start(self.account_path, vault.port());
            self.models_started = true;
            account.startAutomation();
            if (self.automation.executionFixture()) |execution| {
                const control = self.control orelse
                    @panic("Product Control is not composed");
                control.installAutomationExecution(.{
                    .protocol = execution.protocol,
                    .credential = execution.credential,
                    .model = execution.model,
                    .base_url = execution.base_url,
                }) catch @panic(
                    "automation execution fixture is invalid",
                );
            }
        } else if (self.platform.services() != null) {
            self.models_platform_binding = models_platform_binding.Adapter.init(
                native_runtime,
                self.io,
                self.main_thread_id,
            );
            self.account_platform_binding = account_platform_binding.Adapter.init(
                native_runtime,
                self.io,
                self.main_thread_id,
            ) catch null;
            models_management.start(
                self.account_path,
                self.models_platform_binding.?.ports(),
            );
            self.models_started = true;
            if (self.account_platform_binding) |*binding| {
                account.start(binding.ports());
            } else {
                account.startUnavailable();
            }
        } else {
            models_management.startUnavailable();
            self.models_started = true;
            account.startUnavailable();
        }
        self.account_started = true;
        (self.dispatcher orelse @panic("Bridge Dispatcher is not composed")).setModelsHost(.{
            .context = models_management,
            .refresh_catalog_fn = refreshModelsCatalog,
            .reset_store_fn = resetModelsStore,
        });
        self.dispatcher.?.setSettingsHost(.{
            .context = self,
            .describe_fn = describeSettings,
            .update_fn = updateSettings,
            .import_legacy_fn = importLegacySettings,
        });
        if (comptime legacy_credentials_enabled)
            self.dispatcher.?.setLegacyCredentialsHost(.{ .context = self, .run_fn = runLegacyCredentials });
        self.startDrafts(control_storage);

        if (app_identity.artifact_kind != .automation) {
            const host = self.platform.dispatcherPlatform();
            self.update_transport = .{ .http = self.completion_transport.http };
            self.updates = .{
                .log_sink = self.control_configuration.log_sink,
                .allocator = std.heap.c_allocator,
                .io = self.io,
                .management = control_storage.updateManagement(),
                .transport = self.update_transport.?.transport(),
                .host = .{ .context = host.context, .now_ns_fn = host.now_fn, .wake_fn = host.wake_fn, .start_timer_fn = host.start_timer_fn, .cancel_timer_fn = host.cancel_timer_fn, .open_fn = host.open_external_url_fn, .on_main_thread_fn = host.on_main_thread_fn },
                .launcher = .{ .context = self, .launch_fn = launchUpdateInstaller, .quit_fn = quitForUpdate },
                .installer_directory = self.installer_directory,
                .channel = self.env_map.get("METAWORK_UPDATE_CHANNEL"),
            };
            startUpdateChecks(&self.updates.?);
            if (self.component_data_root.len != 0) {
                // Product Control holds the component's state; this
                // coordinator runs its jobs, as the update one does.
                self.component_downloads = .{ .engine = self.completion_transport.http };
                const component_management = control_storage.officeComponentManagement();
                self.office_component = office_component.Coordinator.init(std.heap.c_allocator, self.io, self.component_data_root, @embedFile("office_input_lock"), self.component_downloads.?.fetcher(), .{ .context = host.context, .wake_fn = host.wake_fn }, component_management, self.control_configuration.log_sink) catch |err| unavailable: {
                    if (self.control_configuration.log_sink) |sink| sink.record(.warn, .@"component.unavailable", .{ .component = log.literal("office-python"), .reason = @as(anyerror, err), .origin = log.Origin.environment });
                    office_component.reportUnavailable(std.heap.c_allocator, component_management, @embedFile("office_input_lock"), @intCast(@max(0, std.Io.Timestamp.now(self.io, .awake).toMilliseconds())));
                    break :unavailable null;
                };
                if (self.office_component) |*component| {
                    control_storage.attachOfficeComponentJobs(component.jobs());
                    component.start();
                }
            }
            self.dispatcher.?.setUpdatesHost(.{ .context = self, .check_fn = requestUpdateCheck, .download_fn = requestUpdateDownload, .website_fn = openUpdateWebsite, .cancel_fn = cancelUpdateDownload, .install_fn = requestUpdateInstall, .cancel_install_fn = cancelUpdateInstall, .restart_fn = requestUpdateRestart });

            self.startInbox(control_storage, native_runtime.app_active);

            self.feedback_transport = .{ .http = self.completion_transport.http };
            self.feedback = .{
                .log_sink = self.control_configuration.log_sink,
                .allocator = std.heap.c_allocator,
                .io = self.io,
                .transport = self.feedback_transport.?.transport(),
                .environment = .{
                    .version = app_identity.version,
                    .build = @tagName(app_identity.artifact_kind),
                    .os = @tagName(@import("builtin").os.tag),
                    .os_version = logging.osVersionText(&self.os_version) orelse "",
                    .arch = @tagName(@import("builtin").cpu.arch),
                    .agentcore_version = logging.agentcore_version,
                    .abi_revision = logging.agentcore_abi_revision,
                },
                .credentials = if (self.account_coordinator) |coordinator| coordinator.credentialSource() else null,
                .host = .{ .context = host.context, .wake_fn = host.wake_fn, .start_timer_fn = host.start_timer_fn, .cancel_timer_fn = host.cancel_timer_fn, .request_dialog_fn = host.request_dialog_fn, .cancel_dialog_fn = host.cancel_dialog_fn, .on_main_thread_fn = host.on_main_thread_fn },
                .consent = .{ .context = self, .allowed_fn = automaticReportsAllowed },
            };
            if (self.log_launch) |launch| {
                self.log_session_hex = std.fmt.bytesToHex(launch.session, .lower);
                self.feedback.?.logs = .{
                    .context = self,
                    .directory = launch.directory,
                    .session = &self.log_session_hex,
                    .flush_fn = flushLogs,
                };
            }
            self.feedback.?.automatic_reports = app_identity.build_kind == .distribution;
            self.feedback.?.setCrash(self.crash_summary, self.crash_fault);
            self.dispatcher.?.setFeedbackHost(.{ .context = self, .submit_fn = submitFeedback, .stage_fn = stageFeedback, .describe_fn = describeFeedback });
        } else if (self.automation.storage_fixture and self.automation.active()) {
            // The vertical supplies a fresh profile with no MCP connections.
            self.startInbox(control_storage, native_runtime.app_active);
        }
        (self.dispatcher orelse @panic("Bridge Dispatcher is not composed")).startIngress();
    }

    /// Opens the drafts of the history Product Control read, before Bridge
    /// ingress opens. Without a readable history the drafts stay
    /// unavailable and the Renderer keeps them in memory only.
    fn startDrafts(self: *App, control: *product_control.Runtime) void {
        const files = self.drafts_files orelse return;
        const data_root_path = self.drafts_data_root orelse return;
        const host = self.platform.dispatcherPlatform();
        self.drafts = .{
            .allocator = std.heap.c_allocator,
            .io = self.io,
            .host = .{ .context = host.context, .wake_fn = host.wake_fn, .on_main_thread_fn = host.on_main_thread_fn },
            .history = .{ .context = control, .identity_fn = draftsIdentity, .task_exists_fn = draftsTaskExists, .workspace_exists_fn = draftsWorkspaceExists },
            .log_sink = self.control_configuration.log_sink,
        };
        const coordinator = &self.drafts.?;
        const live = control.draftsLive(std.heap.c_allocator) catch null;
        defer if (live) |value| value.deinit(std.heap.c_allocator);
        const data_root = std.Io.Dir.openDirAbsolute(self.io, data_root_path, .{ .follow_symlinks = false }) catch |err| {
            log.storageOpenFailed(self.control_configuration.log_sink, .drafts, err);
            return;
        };
        defer data_root.close(self.io);
        coordinator.start(files, data_root, if (live) |value| .{ .tasks = value.task_ids, .workspaces = value.workspace_ids } else null);
        control.setDraftsPort(.{ .context = coordinator, .remove_task_fn = removeTaskDraft });
        self.dispatcher.?.setDraftsHost(.{
            .context = coordinator,
            .describe_fn = describeDrafts,
            .read_fn = readDraft,
            .write_fn = writeDraft,
            .import_legacy_fn = importLegacyDrafts,
        });
    }

    fn draftsIdentity(context: *anyopaque) ?[32]u8 {
        const control: *product_control.Runtime = @ptrCast(@alignCast(context));
        return control.draftsHistoryIdentity();
    }
    fn draftsTaskExists(context: *anyopaque, task_id: u64) bool {
        const control: *product_control.Runtime = @ptrCast(@alignCast(context));
        return control.draftsTaskExists(task_id);
    }
    fn draftsWorkspaceExists(context: *anyopaque, workspace_id: u64) bool {
        const control: *product_control.Runtime = @ptrCast(@alignCast(context));
        return control.draftsWorkspaceExists(workspace_id);
    }
    fn removeTaskDraft(context: *anyopaque, task_id: u64) void {
        const coordinator: *drafts_coordinator.Coordinator = @ptrCast(@alignCast(context));
        coordinator.removeTask(task_id);
    }
    fn describeDrafts(context: *anyopaque, output: []u8) anyerror![]const u8 {
        const coordinator: *drafts_coordinator.Coordinator = @ptrCast(@alignCast(context));
        return coordinator.describe(output);
    }
    fn readDraft(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request_id: u64, slot: product_drafts.Slot) bool {
        const coordinator: *drafts_coordinator.Coordinator = @ptrCast(@alignCast(context));
        return coordinator.read(responder, bridge_id, request_id, slot);
    }
    fn writeDraft(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request_id: u64, slot: product_drafts.Slot, value: ?product_drafts.Value) bool {
        const coordinator: *drafts_coordinator.Coordinator = @ptrCast(@alignCast(context));
        return coordinator.write(responder, bridge_id, request_id, slot, value);
    }
    fn importLegacyDrafts(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request_id: u64, items: []const product_drafts.legacy_handoff_import.Item) bool {
        const coordinator: *drafts_coordinator.Coordinator = @ptrCast(@alignCast(context));
        return coordinator.importLegacy(responder, bridge_id, request_id, items);
    }

    fn startUpdateChecks(coordinator: *update_coordinator.Coordinator) void {
        coordinator.sdk_updates = app_identity.sdk_updates;
        coordinator.start(app_identity.automatic_update_checks);
    }

    fn startInbox(self: *App, control_storage: *product_control.Runtime, active: bool) void {
        const host = self.platform.dispatcherPlatform();
        // The MetaTeam inbox reads through the installed MetaTeam MCP
        // connection's device key, which never leaves this coordinator.
        self.inbox_transport = .{ .http = self.completion_transport.http };
        self.inbox_source = .{ .port = control_storage.mcpManagementPort(), .credential_store = &self.mcp_credential_store.? };
        self.inbox = .{
            .log_sink = self.control_configuration.log_sink,
            .allocator = std.heap.c_allocator,
            .io = self.io,
            .management = control_storage.inboxManagement(),
            .mirror_place = if (self.inbox_directory) |directory| .{ .directory = directory } else .memory,
            .transport = self.inbox_transport.?.transport(),
            .retire_fn = inbox_http.Adapter.retire,
            .retire_context = &self.inbox_transport.?,
            .source = self.inbox_source.?.source(),
            .host = .{ .context = host.context, .wake_fn = host.wake_fn, .start_timer_fn = host.start_timer_fn, .cancel_timer_fn = host.cancel_timer_fn, .open_fn = host.open_external_url_fn, .on_main_thread_fn = host.on_main_thread_fn },
        };
        self.inbox.?.start(active);
        self.dispatcher.?.setInboxHost(.{ .context = self, .retry_fn = retryInbox, .load_earlier_fn = loadEarlierInbox, .mark_read_fn = markInboxRead, .read_conversation_fn = readInboxConversation, .read_task_fn = readInboxTask, .open_file_fn = openInboxFile, .send_fn = sendInboxMessage, .list_people_fn = listInboxPeople, .cancel_fn = cancelInboxReads });
    }

    fn requestUpdateCheck(context: *anyopaque) product_update.CommandOutcome {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.updates) |*coordinator| coordinator.requestCheck() else .unavailable;
    }
    fn requestUpdateDownload(context: *anyopaque, expected_version: []const u8) product_update.CommandOutcome {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.updates) |*coordinator| coordinator.requestDownload(expected_version) else .unavailable;
    }
    fn requestUpdateInstall(context: *anyopaque, expected_version: []const u8) product_update.CommandOutcome {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.updates) |*coordinator| coordinator.requestInstall(expected_version) else .unavailable;
    }
    fn cancelUpdateInstall(context: *anyopaque, expected_version: []const u8) product_update.CommandOutcome {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.updates) |*coordinator| coordinator.cancelInstall(expected_version) else .unavailable;
    }
    fn requestUpdateRestart(context: *anyopaque, expected_version: []const u8) product_update.CommandOutcome {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.updates) |*coordinator| coordinator.requestRestart(expected_version) else .unavailable;
    }
    fn launchUpdateInstaller(context: ?*anyopaque, path: []const u8) anyerror!void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (builtin.os.tag != .windows) return error.Unsupported;
        _ = try process_spawn.spawn(self.io, .{
            .argv = &.{ path, "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART", "/RELAUNCH=1" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }
    fn quitFromWindow(self: *App) !void {
        self.exit_reason = .user_quit;
        if (self.single_instance) |coordinator| coordinator.stopIngress();
        try self.platform.requestExplicitQuit();
    }

    fn quitForUpdate(context: ?*anyopaque) anyerror!void {
        const self: *App = @ptrCast(@alignCast(context.?));
        const previous = self.exit_reason;
        self.exit_reason = .user_quit;
        errdefer self.exit_reason = previous;
        try self.platform.requestExplicitQuit();
        if (self.single_instance) |coordinator| coordinator.stopIngress();
    }
    fn openUpdateWebsite(context: *anyopaque) bool {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.updates) |*coordinator| coordinator.openWebsite() else false;
    }
    fn retryInbox(context: *anyopaque, binding: u64) product_inbox.CommandOutcome {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.inbox) |*coordinator| coordinator.retry(binding) else .unavailable;
    }
    fn cancelInboxReads(context: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context));
        if (self.inbox) |*coordinator| coordinator.cancelReads();
    }
    fn markInboxRead(context: *anyopaque, binding: u64, peer: []const u8, up_to: []const u8) product_inbox.CommandOutcome {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.inbox) |*coordinator| coordinator.markRead(binding, peer, up_to) else .unavailable;
    }
    fn loadEarlierInbox(context: *anyopaque, binding: u64) product_inbox.CommandOutcome {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.inbox) |*coordinator| coordinator.loadEarlier(binding) else .unavailable;
    }
    fn readInboxConversation(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: product_inbox.ConversationRequest) bool {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.inbox) |*coordinator| coordinator.readConversation(responder, bridge_id, request) else false;
    }
    fn readInboxTask(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: product_inbox.TaskRequest) bool {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.inbox) |*coordinator| coordinator.readTask(responder, bridge_id, request) else false;
    }
    fn openInboxFile(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: product_inbox.FileOpenRequest) bool {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.inbox) |*coordinator| coordinator.openFile(responder, bridge_id, request) else false;
    }
    fn sendInboxMessage(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: product_inbox.SendRequest) bool {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.inbox) |*coordinator| coordinator.sendMessage(responder, bridge_id, request) else false;
    }
    fn listInboxPeople(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: product_inbox.PeopleRequest) bool {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.inbox) |*coordinator| coordinator.listPeople(responder, bridge_id, request) else false;
    }
    fn submitFeedback(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: product_feedback.Submission) bool {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.feedback) |*coordinator| coordinator.submit(responder, bridge_id, request) else false;
    }
    fn stageFeedback(context: *anyopaque, key: []const u8, offset: u64, text: []const u8) ?u64 {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.feedback) |*coordinator| coordinator.stage(key, offset, text) else null;
    }
    fn automaticReportsAllowed(context: *const anyopaque) bool {
        const self: *const App = @ptrCast(@alignCast(context));
        const store = self.settings orelse return false;
        return store.automaticReportsAllowed();
    }
    fn describeSettings(context: *anyopaque) bridge_api.SettingsView {
        const self: *App = @ptrCast(@alignCast(context));
        const store = self.settings orelse return .{ .display_language = null, .automatic_error_reports = false, .model_setup_introduced = false, .available = false };
        const view = store.view();
        return .{
            .display_language = if (view.display_language) |language| bridgeLanguage(language) else null,
            .automatic_error_reports = view.automatic_error_reports,
            .model_setup_introduced = view.model_setup_introduced,
            .available = view.available,
        };
    }
    fn updateSettings(context: *anyopaque, change: bridge_api.SettingsChange) bool {
        const self: *App = @ptrCast(@alignCast(context));
        const store = self.settings orelse return false;
        var candidate = store.values;
        if (change.display_language) |language| candidate.display_language = settingsLanguage(language);
        if (change.automatic_error_reports) |value| candidate.automatic_error_reports = value;
        if (change.model_setup_introduced) |value| candidate.model_setup_introduced = value;
        store.commit(candidate) catch return false;
        return true;
    }
    /// Main thread: reads the platform credential store.
    fn runLegacyCredentials(context: *anyopaque, action: bridge_api.LegacyCredentialsAction) ?bridge_api.LegacyCredentialsView {
        const self: *App = @ptrCast(@alignCast(context));
        const engine = self.migration_engine orelse return null;
        const runtime = self.platform.native_runtime orelse return null;
        const described = legacy_credentials.runNative(.{
            .io = self.io,
            .allocator = std.heap.c_allocator,
            .files = engine.files(@intFromEnum(fs_clients.Client.identity_migration)),
            .data_dir = self.migration_data_dir,
            .models_dir = self.account_path,
            .mcp_dir = self.migration_mcp_dir,
            .runtime = runtime,
            .sink = self.control_configuration.log_sink,
        }, switch (action) {
            inline else => |tag| @field(legacy_credentials.Action, @tagName(tag)),
        }) catch return null;
        return .{ .items = described.items, .notice = described.notice, .requested = described.requested, .sign_in = described.sign_in };
    }

    fn importLegacySettings(context: *anyopaque, change: bridge_api.SettingsChange) bool {
        const self: *App = @ptrCast(@alignCast(context));
        const store = self.settings orelse return false;
        legacy_preferences_import.import(store, .{
            .display_language = if (change.display_language) |language| settingsLanguage(language) else null,
            .automatic_error_reports = change.automatic_error_reports,
            .model_setup_introduced = change.model_setup_introduced,
        }) catch return false;
        return true;
    }
    const BridgeLanguage = @typeInfo(@FieldType(bridge_api.SettingsView, "display_language")).optional.child;
    fn bridgeLanguage(language: app_settings.Language) BridgeLanguage {
        return switch (language) {
            inline else => |tag| @field(BridgeLanguage, @tagName(tag)),
        };
    }
    fn settingsLanguage(language: BridgeLanguage) app_settings.Language {
        return switch (language) {
            inline else => |tag| @field(app_settings.Language, @tagName(tag)),
        };
    }
    fn describeFeedback(context: *anyopaque) bridge_api.FeedbackDescription {
        const self: *App = @ptrCast(@alignCast(context));
        const coordinator = if (self.feedback) |*value| value else return .{ .crash_bytes = null, .detail_logs = false, .automatic_reports = false };
        const description = coordinator.describe();
        return .{ .crash_bytes = description.crash_bytes, .detail_logs = description.detail_logs, .automatic_reports = description.automatic_reports };
    }
    /// This process writes out its log before a report packs it, until
    /// `until`. A process that keeps no log has nothing to miss. A report's
    /// worker thread.
    fn flushLogs(_: ?*anyopaque, until: std.Io.Clock.Timestamp) bool {
        return logging.flush(until) orelse true;
    }
    fn cancelUpdateDownload(context: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context));
        if (self.updates) |*coordinator| coordinator.cancelDownload();
    }

    fn closeMainWindowLog(self: *App) void {
        if (!self.window_logged) return;
        self.window_logged = false;
        logging.record(.@"app.window_closed", .{ .window_id = app_window.main_window_id });
    }

    fn stop(context: *anyopaque, native_runtime: *native_sdk.Runtime) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.recovery_dialog = null;
        self.recovery_pending = false;
        self.log_deadline = logging.deadline(self.io, execution_host.stop_grace_ms);
        // The SDK can terminate the process as soon as this callback returns.
        // It delivers a generic shutdown for both session end and normal quit.
        if (logging.nativeMenuQuit()) self.exit_reason = .user_quit;
        logging.record(.@"app.shutdown_received", .{ .source = self.exit_reason });
        defer {
            logging.record(.@"app.exited", .{ .reason = self.exit_reason });
            self.exit_logged = true;
            if (self.single_instance) |coordinator| fault.markShutdownComplete(coordinator.leaseFile());
            _ = logging.flush(self.log_deadline.?);
        }
        if (self.switch_quitting) if (self.single_instance) |coordinator| {
            app_single_instance.commitTicket(self.io, coordinator.lease.dir) catch |err| logging.warn(.@"app.instance_switch", .{ .decision = .failed, .@"error" = err, .origin = .environment });
        };
        self.closeMainWindowLog();
        // Account starts nothing more from here; what it gives up it gives up
        // now, and it closes last, after the execution process.
        if (self.account_started) if (self.account_coordinator) |coordinator|
            coordinator.beginShutdown();
        self.vision_decodes.drain(&self.platform, true);
        if (self.control) |control| control.beginShutdown();
        if (self.office_component) |*component| {
            if (self.control) |control| control.attachOfficeComponentJobs(null);
            component.deinit();
            self.office_component = null;
        }
        if (self.updates) |*coordinator| coordinator.shutdown();
        // Settles every pending inbox read before the Bridge proves quiescence.
        if (self.inbox) |*coordinator| coordinator.shutdown();
        // Queued draft writes get a bounded wait; every request is answered
        // before the Bridge proves quiescence.
        if (self.control) |control| control.setDraftsPort(null);
        if (self.drafts) |*coordinator| coordinator.shutdown(drafts_coordinator.shutdown_ms);
        if (self.single_instance) |coordinator| coordinator.stopIngress();
        if (self.dispatcher) |dispatcher| dispatcher.stopIngress();
        if (self.control) |control| {
            control.shutdownAttachmentStagingExecutor();
            control.stopFilePreviewAdmission();
            control.shutdownFilePreviewExecutor();
            control.shutdownFileActions();
            control.shutdownFileChangeExecutor();
            if (self.dispatcher) |dispatcher| {
                control.drainFilePreviewCompletions(dispatcher.filePreviewSink());
                control.drainFileActions(dispatcher.fileActionSink());
                control.drainFileChangeCompletions(dispatcher.fileChangeDiffSink());
                dispatcher.settleAttachmentStagingForShutdown();
                dispatcher.settleFilePreviewsForShutdown();
                dispatcher.settleFileActionsForShutdown();
                dispatcher.settleFileChangeDiffsForShutdown();
            }
        }
        if (self.dispatcher) |dispatcher| {
            // Synchronous ingress has returned and every asynchronous preview
            // responder has been settled above. Prove the Bridge boundary is
            // quiescent before the remaining owners begin shutdown.
            dispatcher.assertQuiescent();
            dispatcher.breakConnection();
            dispatcher.detachProductControl();
            dispatcher.setModelsHost(null);
            dispatcher.setUpdatesHost(null);
            dispatcher.setInboxHost(null);
            dispatcher.setFeedbackHost(null);
            dispatcher.setDraftsHost(null);
        }
        if (self.drafts) |*coordinator| coordinator.deinit();
        self.drafts = null;
        if (self.feedback) |*coordinator| coordinator.shutdown();
        if (self.mcp_management) |*coordinator| coordinator.shutdown();
        if (self.mcp_oauth_refresh) |*coordinator| coordinator.shutdown();
        if (self.models_started) if (self.models_coordinator) |coordinator| {
            coordinator.shutdown();
            coordinator.drain();
        };
        if (self.control) |control| control.shutdownExecutor();
        // Required-wake producers are joined above. Release the relay and
        // platform references even if Agent shutdown reports an error.
        defer self.platform.stop(native_runtime);
        // Ending the link is the execution process's shutdown: it closes
        // every Session it holds and leaves, and the host's grace period
        // bounds one that does not.
        if (self.execution) |owner| {
            owner.shutdown();
            self.agent_shutdown = true;
        }
        self.drainAgentEvents();
        if (self.control) |control| {
            control.syncLifecycle();
            control.relinquishAgentSessionsAfterRuntimeShutdown();
        }
        // Tasks have stopped, so none waits on a renewal while Account gives
        // one underway its own close wait.
        if (self.account_started) if (self.account_coordinator) |coordinator| {
            coordinator.shutdown();
            coordinator.drain();
        };
        if (self.account_platform_binding) |*binding| binding.deinit();
        self.account_platform_binding = null;
        self.models_platform_binding = null;
        self.control = null;
        self.account_started = false;
        self.models_started = false;
    }

    /// What is left to close once the runner returns, in the one order every
    /// exit takes. Product Control is composed last and reads Account until
    /// its own teardown ends, so it closes first and Account is released only
    /// after it. True when Account left a worker running: its Runtime is
    /// kept, and the process has to end without waiting for that thread.
    fn closeAfterRunner(self: *App, account_runtime: *account_api.Runtime) bool {
        if (self.mcp_management) |*coordinator| {
            coordinator.deinit();
            self.mcp_management = null;
        }
        if (self.mcp_oauth_refresh) |*coordinator| {
            coordinator.deinit();
            self.mcp_oauth_refresh = null;
        }
        const control: ?*product_control.Runtime = if (self.control_initialized) self.control_storage.? else null;
        if (control) |initialized| initialized.shutdownExecutor();
        // Ending the link is the execution process's shutdown, and it cannot
        // fail: whatever Sessions the process held end with it.
        if (!self.agent_shutdown) {
            if (self.execution) |owner| owner.shutdown();
            self.agent_shutdown = true;
        }
        if (control) |initialized| {
            initialized.syncLifecycle();
            initialized.relinquishAgentSessionsAfterRuntimeShutdown();
            initialized.deinit();
        }
        if (self.mcp_authorizations) |*authorizations| {
            authorizations.deinit();
            self.mcp_authorizations = null;
        }
        if (self.mcp_budget) |budget| {
            budget.release();
            self.mcp_budget = null;
        }
        if (account_runtime.detached()) return true;
        account_runtime.deinit();
        std.heap.c_allocator.destroy(account_runtime);
        return false;
    }

    fn webViewGone(self: *App, runtime: *native_sdk.Runtime, gone: native_sdk.platform.WebViewProcessGoneEvent) void {
        if (gone.window_id != app_window.main_window_id or !std.mem.eql(u8, gone.label, "main")) return;
        if (self.dispatcher) |dispatcher| {
            if (dispatcher.connectedWindow() == gone.window_id) dispatcher.breakConnection();
        }
        const elapsed: ?u64 = if (self.last_auto_reload_ns) |last| gone.timestamp_ns -| last else null;
        const attempt = elapsed == null or elapsed.? >= 30 * std.time.ns_per_s;
        var failure: ?anyerror = null;
        if (attempt) {
            self.cancelRecoveryDialog(runtime);
            self.recovery_deferred = null;
            self.last_auto_reload_ns = gone.timestamp_ns;
            runtime.reloadWindows(self.app()) catch |err| {
                failure = err;
            };
        }
        self.recovery_pending = !attempt or failure != null;
        const decision: enum { reload_requested, gave_up, reload_failed } = if (!attempt) .gave_up else if (failure != null) .reload_failed else .reload_requested;
        if (logging.sink()) |sink| sink.record(if (self.recovery_pending) .@"error" else .warn, .@"app.webview_process_gone", .{
            .window_id = gone.window_id,
            .process = gone.process,
            .reason = gone.reason,
            .platform_code = gone.platform_code,
            .since_last_auto_ms = if (elapsed) |ns| @as(?u64, ns / std.time.ns_per_ms) else null,
            .decision = decision,
            .@"error" = failure,
            .origin = if (failure) |err| reloadFailureOrigin(err) else switch (gone.reason) {
                .unknown => log.Origin.unknown,
                .crashed, .killed, .out_of_memory, .launch_failed, .exited => log.Origin.environment,
            },
        });
        self.promptRecovery(runtime);
    }

    fn cancelRecoveryDialog(self: *App, runtime: *native_sdk.Runtime) void {
        const id = self.recovery_dialog orelse return;
        self.recovery_dialog = null;
        runtime.cancelDialog(id);
    }

    fn settleRecoveryIfConnected(self: *App, runtime: *native_sdk.Runtime) void {
        if (!self.recovery_pending) return;
        const dispatcher = self.dispatcher orelse return;
        if (dispatcher.connectedWindow() != app_window.main_window_id) return;
        self.recovery_pending = false;
        self.recovery_deferred = null;
        self.cancelRecoveryDialog(runtime);
    }

    fn promptRecovery(self: *App, runtime: *native_sdk.Runtime) void {
        self.settleRecoveryIfConnected(runtime);
        if (!self.recovery_pending or self.recovery_dialog != null) return;
        var windows: [1]native_sdk.WindowInfo = undefined;
        const list = runtime.listWindows(&windows);
        const deferred: @TypeOf(self.recovery_deferred) = if (list.len == 0 or !list[0].open or list[0].hidden)
            .hidden
        else if (!self.platform.supportsAsyncDialogs())
            .unsupported
        else if (runtime.pendingDialogCount() != 0)
            .busy
        else
            null;
        if (deferred) |reason| {
            if (self.recovery_deferred != reason) {
                if (logging.sink()) |sink| sink.record(if (reason == .unsupported) .warn else .info, .@"app.webview_recovery_dialog", .{
                    .result = reason,
                    .origin = @as(?log.Origin, if (reason == .unsupported) .environment else null),
                });
            }
            self.recovery_deferred = reason;
            return;
        }
        self.recovery_deferred = null;
        self.requestRecoveryDialog(runtime) catch |err| {
            logging.warn(.@"app.webview_recovery_dialog", .{ .result = .request_failed, .@"error" = err, .origin = reloadFailureOrigin(err) });
        };
    }

    fn requestRecoveryDialog(self: *App, runtime: *native_sdk.Runtime) !void {
        try runtime.focusWindow(app_window.main_window_id);
        const zh = systemChinese();
        self.recovery_dialog = try runtime.requestMessageDialog(.{
            .title = "MetaWork",
            .style = .warning,
            .message = if (zh) "界面意外退出，自动恢复已停止。重新加载不会中断正在运行的任务。退出 MetaWork 会中断这些任务。" else "The interface closed unexpectedly and automatic recovery has stopped. Reloading keeps running tasks active. Quitting MetaWork interrupts them.",
            .primary_button = if (zh) "重新加载" else "Reload",
            .secondary_button = if (zh) "退出 MetaWork" else "Quit MetaWork",
        }, app_window.main_window_id, .{ .context = self, .on_result = recoveryChoice });
    }

    fn recoveryChoice(context: *anyopaque, runtime: *native_sdk.Runtime, _: []const u8, result: native_sdk.platform.DialogResult) anyerror!void {
        const self: *App = @ptrCast(@alignCast(context));
        self.settleRecoveryIfConnected(runtime);
        if (self.recovery_dialog != result.id) {
            logging.record(.@"app.webview_recovery_dialog", .{ .result = .superseded, .request_id = result.id });
            return;
        }
        self.recovery_dialog = null;
        switch (result.outcome) {
            .cancelled => logging.record(.@"app.webview_recovery_dialog", .{ .result = .dismissed, .request_id = result.id, .origin = .unknown }),
            .failed => logging.warn(.@"app.webview_recovery_dialog", .{ .result = .failed, .request_id = result.id, .origin = .unknown }),
            .selected => switch (result.button) {
                .primary => {
                    logging.record(.@"app.webview_recovery_dialog", .{ .result = .reload, .request_id = result.id, .origin = .user });
                    self.last_auto_reload_ns = null;
                    runtime.reloadWindows(self.app()) catch |err| {
                        if (logging.sink()) |sink| sink.record(.@"error", .@"app.webview_manual_reload", .{ .entry = .dialog, .decision = .reload_failed, .@"error" = err, .origin = reloadFailureOrigin(err) });
                        self.promptRecovery(runtime);
                        return;
                    };
                    self.recovery_pending = false;
                    logging.record(.@"app.webview_manual_reload", .{ .entry = .dialog, .decision = .reload_requested, .origin = .user });
                },
                .secondary => {
                    logging.record(.@"app.webview_recovery_dialog", .{ .result = .quit, .request_id = result.id, .origin = .user });
                    try self.quitFromWindow();
                    self.recovery_pending = false;
                },
                .tertiary => logging.warn(.@"app.webview_recovery_dialog", .{ .result = .unexpected_button, .request_id = result.id, .origin = .internal }),
            },
        }
    }

    fn reloadFailureOrigin(err: anyerror) log.Origin {
        return switch (err) {
            error.OutOfMemory, error.AccessDenied => .environment,
            error.WebViewLayerNotBuilt, error.FrontendAssetsNotFound => .internal,
            else => .unknown,
        };
    }

    fn event(
        context: *anyopaque,
        native_runtime: *native_sdk.Runtime,
        value: native_sdk.Event,
    ) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        var windows: [1]native_sdk.WindowInfo = undefined;
        self.settleRecoveryIfConnected(native_runtime);
        if (value == .lifecycle and value.lifecycle == .start and native_runtime.listWindows(&windows).len != 0 and windows[0].id == app_window.main_window_id and windows[0].open) {
            logging.record(.@"app.window_created", .{ .window_id = app_window.main_window_id });
            self.window_logged = true;
        }
        switch (value) {
            .webview_process_gone => |gone| self.webViewGone(native_runtime, gone),
            .effects_wake => {
                // The SDK adopts dialog results before this wake, so a
                // dialog that kept the prompt busy may have settled now.
                if (self.recovery_deferred == .busy) self.promptRecovery(native_runtime);
                self.vision_decodes.drain(&self.platform, false);
                if (self.office_component) |*component| component.drain();
                if (self.updates) |*coordinator| coordinator.drain();
                if (self.inbox) |*coordinator| coordinator.drain();
                if (self.feedback) |*coordinator| coordinator.drain();
                if (self.drafts) |*coordinator| coordinator.drain();
                if (self.single_instance) |coordinator|
                    coordinator.queue.dispatch(self, handleInstanceRequest);
                if (self.account_coordinator) |coordinator|
                    coordinator.drain();
                if (self.models_coordinator) |coordinator|
                    coordinator.drain();
                // Product consumes catalog completion before management can
                // observe the shared boundary and decide whether to advance.
                self.drainAgentEvents();
                // Product may only now have made a message wait for Account.
                if (self.account_coordinator) |coordinator| _ = coordinator.tick();
                if (self.mcp_oauth_refresh) |*coordinator| _ = coordinator.drain();
                self.advanceMcp();
                if (self.control) |control|
                    if (self.dispatcher) |dispatcher| {
                        control.drainFilePreviewCompletions(
                            dispatcher.filePreviewSink(),
                        );
                        control.drainFileActions(dispatcher.fileActionSink());
                        control.drainAttachmentStagingCompletions(
                            dispatcher.attachmentStagingSink(),
                        );
                        control.drainFileChangeCompletions(
                            dispatcher.fileChangeDiffSink(),
                        );
                    };
                if (self.dispatcher) |dispatcher| if (dispatcher.connectedWindow() != null) {
                    try dispatcher.emitProductChanged();
                };
            },
            .timer => |timer| {
                // Any timer may find a renewal due: the Account beat can be
                // late, and what this timer asks for may need the result.
                if (self.account_coordinator) |coordinator| {
                    if (coordinator.tick()) if (self.dispatcher) |dispatcher| if (dispatcher.connectedWindow() != null)
                        try dispatcher.emitProductChanged();
                    if (coordinator.ownsTimer(timer.id)) return;
                }
                if (timer.id == update_coordinator.timer_id) {
                    if (self.updates) |*coordinator| coordinator.onTimer();
                    if (self.dispatcher) |dispatcher| try dispatcher.emitProductChanged();
                    return;
                }
                if (timer.id == feedback_coordinator.timer_id) {
                    if (self.feedback) |*coordinator| coordinator.onTimer();
                    return;
                }
                if (timer.id == inbox_coordinator.timer_id) {
                    if (self.inbox) |*coordinator| coordinator.onTimer();
                    if (self.dispatcher) |dispatcher| if (dispatcher.connectedWindow() != null) try dispatcher.emitProductChanged();
                    return;
                }
                if (timer.id == models_coordinator.timer_id) {
                    if (self.models_coordinator) |coordinator| coordinator.onTimer();
                    if (self.dispatcher) |dispatcher| if (dispatcher.connectedWindow() != null) try dispatcher.emitProductChanged();
                    return;
                }
                if (timer.id == app_platform.scheduled_task_timer_id) {
                    if (self.control) |control| {
                        control.onScheduledTaskTimer();
                        if (self.dispatcher) |dispatcher|
                            try dispatcher.emitProductChanged();
                    }
                    return;
                }
                if (timer.id == app_platform.unattended_wait_timer_id) {
                    if (self.control) |control| {
                        control.onUnattendedWaitTimer();
                        if (self.dispatcher) |dispatcher|
                            try dispatcher.emitProductChanged();
                    }
                    return;
                }
                if (timer.id == app_platform.history_readback_timer_id) {
                    if (self.control) |control| {
                        control.onHistoryReadbackTimer();
                        if (self.dispatcher) |dispatcher|
                            try dispatcher.emitProductChanged();
                    }
                    return;
                }
                if (timer.id == app_platform.mcp_catalog_timer_id) {
                    if (self.control) |control| {
                        control.onMcpRefreshTimer();
                        if (self.dispatcher) |dispatcher|
                            try dispatcher.emitProductChanged();
                    }
                    return;
                }
                if (timer.id == app_platform.mcp_oauth_timer_id) {
                    if (self.mcp_oauth_refresh) |*coordinator|
                        _ = coordinator.onTimer();
                    return;
                }
                if (self.dispatcher != null and
                    self.dispatcher.?.onTimer(timer.id))
                {
                    try self.dispatcher.?.emitProductChanged();
                }
            },
            .window_closed => |closed| {
                if (closed.window_id == app_window.main_window_id) {
                    self.closeMainWindowLog();
                } else logging.record(.@"app.window_closed", .{ .window_id = closed.window_id });
            },
            .command => |command| {
                if (command.source == .tray) {
                    const result = self.platform.handleTrayCommand(command.tray_item_id);
                    logging.record(.@"app.tray_command", .{ .item_id = command.tray_item_id, .result = result });
                    if (result == .quit_requested) try self.quitFromWindow();
                    if (command.tray_item_id == app_window.tray_open_id) self.promptRecovery(native_runtime);
                } else if (command.source == .notification and command.window_id == app_window.main_window_id) {
                    if (app_window.notificationTaskId(command.name)) |task_id| {
                        self.platform.activateMainWindow();
                        self.promptRecovery(native_runtime);
                        if (self.dispatcher) |dispatcher| try dispatcher.openTaskFromNotification(task_id);
                    }
                }
            },
            // The inbox asks MetaTeam only while MetaWork is in front.
            .lifecycle => |phase| if (phase == .activate or phase == .deactivate) {
                if (phase == .activate) {
                    // macOS URL handoffs need to restore a hidden window. On
                    // Windows even opening the tray menu can activate the app.
                    if (builtin.os.tag == .macos) self.platform.activateMainWindow();
                    self.promptRecovery(native_runtime);
                }
                if (self.inbox) |*coordinator| coordinator.setActive(phase == .activate);
                if (self.models_started) if (self.models_coordinator) |coordinator| coordinator.setActive(phase == .activate);
                if (phase == .activate) if (self.account_coordinator) |coordinator| coordinator.activate();
                if (self.dispatcher) |dispatcher| if (dispatcher.connectedWindow() != null) try dispatcher.emitProductChanged();
            },
            else => {},
        }
    }

    fn bridge(self: *@This(), mode: frontend.Mode) native_sdk.BridgeDispatcher {
        return (self.dispatcher orelse @panic("Bridge Dispatcher is not composed")).register(
            self.automation.productPolicy(bridge_api.policy.product(mode)),
        );
    }

    fn drainAgentEvents(self: *@This()) void {
        const control = self.control orelse return;
        self.agent_events.drain(control.agentEventConsumer());
        // After the drain, so whatever a dead process sent is applied before
        // its Sessions are given up.
        if (self.execution) |owner| {
            if (owner.takeLoss()) |range| {
                if (owner.options.data_root) |data_root| {
                    var summary_storage: [8 * 1024]u8 = undefined;
                    const summary = fault.reportExecutionLoss(
                        self.io,
                        data_root,
                        range.process_id,
                        range.spawned_unix_ms,
                        &summary_storage,
                    );
                    if (summary.len != 0) logging.record(.@"execution.fault_reported", .{ .pid = range.process_id, .report_bytes = summary.len });
                }
                control.abandonSessionsInRouteRange(range.first, range.end);
                control.expireMcpCatalog();
                control.expireSkillCatalogs();
            }
            owner.sweep();
        }
    }

    fn advanceMcp(self: *App) void {
        const due = if (self.mcp_oauth_refresh) |*oauth| oauth.dueMaintenance() else null;
        const maintenance_first = if (due) |value| value.runtime_loaded or !self.mcp_candidate_turn else false;
        var maintained = false;
        if (maintenance_first) if (self.mcp_oauth_refresh) |*oauth| {
            maintained = oauth.runDueMaintenance();
            if (maintained) self.mcp_candidate_turn = true;
        };
        if (self.mcp_management) |*management| {
            const had_apply = management.configuration_apply_job != null;
            _ = management.drain();
            if (!had_apply and management.configuration_apply_job != null) self.mcp_candidate_turn = false;
        }
        const applying = if (self.mcp_management) |*management| management.configuration_apply_job != null else false;
        if (!maintained and !applying) if (self.mcp_oauth_refresh) |*oauth| {
            if (oauth.runDueMaintenance()) self.mcp_candidate_turn = true;
        };
        if (self.mcp_oauth_refresh) |*oauth| oauth.reconcileTimer();
    }
};

/// The words that make an interactive Session ask about a command that names
/// a sensitive place on this platform (Product's table).
fn sensitiveCommandWords() []const []const u8 {
    const table = product_control.sensitive_places;
    return switch (builtin.os.tag) {
        .windows => table.commandWords(.windows),
        .macos => table.commandWords(.macos),
        else => &.{},
    };
}

fn createAgentRuntime(
    io: std.Io,
    notifier: agent.EventReadyNotifier,
    state_dir: []const u8,
    protected_write_patterns: []const []const u8,
    session_id_floor: u64,
) !*agent.Runtime {
    return agent.Runtime.init(io, std.heap.c_allocator, .{
        .log_sink = logging.sink(),
        .max_sessions = 50,
        .state_dir = state_dir,
        .protected_write_patterns = protected_write_patterns,
        .sensitive_command_words = sensitiveCommandWords(),
        .max_ui_request_bytes = pending_ui_json_capacity,
        .max_terminal_diagnostic_bytes = terminal_diagnostic_capacity,
        .event_ready_notifier = notifier,
        .session_id_floor = session_id_floor,
    });
}

/// A checkpoint crosses the link whole: an export's bytes in its answer, a
/// restore's in its request. Both are bounded by the export's own limit plus
/// room for the rest of the message, so whatever exports can be restored, and
/// no checkpoint limit is lowered to fit the link.
const link_message_overhead_bytes: usize = 1024 * 1024;

/// Message-size policy for the link. The numbers belong to the owners of the
/// limits they come from, so they are named here rather than inside the link.
const link_message_limits: agent_link.MessageLimits = .{
    .event = (event_pump.Limits{ .session_slots = 1 }).max_event_bytes,
    .request = product_control.checkpoint_export_limits.hard_bytes + link_message_overhead_bytes,
    .response = product_control.checkpoint_export_limits.hard_bytes + link_message_overhead_bytes,
    .ui_request = pending_ui_json_capacity,
    .ui_response = max_link_ui_response_bytes,
};
/// A message larger than the queue's byte bound could never be queued.
const link_queue_limits: agent_link.QueueLimits = .{ .data_bytes = link_message_limits.max() };

comptime {
    const checkpoint_bytes = product_control.checkpoint_export_limits.hard_bytes;
    // A restore reads one byte past the limit, so the limit itself is refused
    // by the restore rather than by the link.
    if (link_message_limits.request < checkpoint_bytes + 1 + 64 * 1024) @compileError(
        "the execution link cannot carry the largest checkpoint's restore",
    );
    if (link_message_limits.response < checkpoint_bytes + 64 * 1024) @compileError(
        "the execution link cannot carry the largest checkpoint's export",
    );
    if (link_message_limits.request < max_link_request_bytes) @compileError(
        "the execution link cannot carry the largest Run input",
    );
    if (link_message_limits.response < max_link_response_bytes) @compileError(
        "the execution link cannot carry the largest skill catalog projection",
    );
    if (link_queue_limits.data_bytes < link_message_limits.max()) @compileError(
        "the execution link's queue cannot hold its own largest message",
    );
}

/// The execution process: the Agent Runtime, served over the link to the
/// window that started it. Never returns.
fn runExecutionHalf(init: std.process.Init) noreturn {
    const floor = execution_host.sessionFloor(init.minimal.args, init.gpa);
    logging.installExecution(init, execution_host.processNumber(floor));
    const Factory = struct {
        io: std.Io,
        floor: u64,
        state_dir: []const u8,
        protected_write_patterns: []const []const u8,
        runtime: ?*agent.Runtime = null,

        fn create(context: ?*anyopaque, notifier: agent.EventReadyNotifier) ?execution_server.Runtime {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            const runtime = createAgentRuntime(self.io, notifier, self.state_dir, self.protected_write_patterns, self.floor) catch return null;
            self.runtime = runtime;
            return .{ .port = runtime.runtimePort(), .context = self, .shutdown_fn = shutdown };
        }

        fn shutdown(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.runtime.?.shutdown() catch |failure|
                logging.warn(.@"agent.runtime_shutdown_failed", .{ .origin = .internal, .reason = failure });
        }
    };
    // The window passes its data root, which it alone resolved and holds the
    // instance lease for; this process keeps a record file of its own there,
    // so a fault here never overwrites the window's evidence.
    const data_root = execution_host.dataRoot(init.minimal.args, init.gpa) orelse
        execution_server.hardExit(@intFromEnum(execution_mode.Exit.resource_unavailable));
    const state: execution_host.CoreState = .{ .data_root = data_root };
    const state_dir = state.directory(init.gpa) catch
        execution_server.hardExit(@intFromEnum(execution_mode.Exit.resource_unavailable));
    // MetaWork's own data, closed to built-in Write and Edit in every mode.
    const protected_write_patterns = app_paths.protectedWritePatterns(init.gpa, data_root) catch
        execution_server.hardExit(@intFromEnum(execution_mode.Exit.resource_unavailable));
    const capturing = installed: {
        fault.install(init.io, .{
            .role = .execution,
            .data_root = data_root,
            .identity = fault_identity,
        }) catch |failure| {
            logging.warn(.@"execution.fault_capture_unavailable", .{ .origin = .environment, .reason = failure });
            break :installed false;
        };
        break :installed true;
    };
    var factory: Factory = .{
        .io = init.io,
        .floor = floor,
        .state_dir = state_dir,
        .protected_write_patterns = protected_write_patterns,
    };
    const options: execution_server.Options = .{
        .log_sink = logging.sink(),
        .factory = .{ .context = &factory, .create_fn = Factory.create },
        .run_breadcrumbs = if (capturing) .{ .begin_fn = fault.beginRun, .finish_fn = fault.finishRun } else null,
    };
    const exit = execution_mode.run(init.io, std.heap.c_allocator, .{
        .identity = link_identity,
        .message_limits = link_message_limits,
        .queue_limits = link_queue_limits,
        .server = execution_server.server(&options),
    });
    logging.finish(exit, logging.deadline(init.io, 50));
    execution_server.hardExit(@intFromEnum(exit));
}

/// The execution half's build identity. It is the same four facts the fault
/// record carries, for the same reason: the composition root owns them, and a
/// peer that disagrees on any of them is not this build.
const link_identity: agent_link.Identity = .{
    .version = app_identity.version,
    .core_manifest_sha256 = fault.digestFromHex(agent.core_manifest_sha256),
    .core_abi_revision = agent.core_abi_revision,
};

/// A Run input is the largest thing the UI sends. The ABI's prompt bound is
/// the ceiling; the Product's own attachment and message caps are smaller, and
/// they still apply before anything reaches here.
const max_link_request_bytes: usize = 16 * 1024 * 1024;
/// A skill catalog projection is the largest thing the execution half returns
/// outside the event stream.
const max_link_response_bytes: usize = 8 * 1024 * 1024;
const max_link_ui_response_bytes: usize = 64 * 1024;

fn reportPreviousExit(io: std.Io, root: []const u8, previous: fault.PreviousRun, buffer: []u8, sink: ?log.Sink) []const u8 {
    const summary = fault.reportPreviousRun(io, root, previous, buffer);
    if (summary.len != 0) if (sink) |observer| observer.record(.warn, .@"app.previous_exit_unclean", .{
        .fault = previous.faultOfLastExit() != null,
        .report_bytes = summary.len,
        .origin = .unknown,
    });
    return summary;
}

fn systemChinese() bool {
    var language: [logging.LanguageTag.max_bytes + 1]u8 = undefined;
    const tag = logging.systemLanguage(&language).bytes();
    return std.ascii.eqlIgnoreCase(tag, "zh") or std.ascii.startsWithIgnoreCase(tag, "zh-");
}

fn logSecondary(io: std.Io, launch: ?logging.Launch, report: *const app_single_instance.LaunchReport, failure: ?anyerror) void {
    logging.install(.launch, launch orelse return);
    defer logging.close(logging.deadline(io, 250));
    const peer = report.peer();
    const build = if (peer) |reply| reply.build else null;
    if (logging.sink()) |sink| sink.record(if (failure == null) .info else .@"error", .@"app.launch_result", .{
        .result = report.result,
        .stage = report.stage,
        .attempts = report.attempts,
        .product_version = log.Version.init(app_identity.version),
        .build_commit = log.BuildCommit.init(app_identity.commit),
        .build_type = app_identity.build_kind,
        .peer_protocol = if (peer) |p| @as(?u16, p.revision) else null,
        .peer_reply = if (peer) |p| @as(?@TypeOf(p.status), p.status) else null,
        .peer_version = if (build) |b| log.Version.init(b.version) else null,
        .peer_commit = if (build) |b| log.BuildCommit.init(b.commit) else null,
        .peer_build_type = if (build) |b| @as(?@TypeOf(b.kind), b.kind) else null,
        .reason = report.failure,
        .@"error" = if (report.detail != null) report.detail else failure,
        .origin = @as(?log.Origin, if (failure != null) .environment else null),
    });
}

pub fn run(init: std.process.Init) !void {
    // The execution half runs instead of the application. It must fork before
    // the Native SDK runner is entered, because a process that reaches the
    // runner has a window, and this one must never have one.
    if (execution_host.requested(init.minimal.args, init.gpa)) runExecutionHalf(init);
    var log_path: [4096]u8 = undefined;
    const log_dir = native_sdk.app_dirs.resolveOne(.{ .name = app_paths.dataDirectoryName(@import("builtin").os.tag) }, native_sdk.app_dirs.currentPlatform(), native_sdk.debug.envFromMap(init.environ_map), .logs, &log_path) catch null;
    const launch: ?logging.Launch = if (log_dir) |dir| .{ .directory = dir, .session = logging.newSession(init.io) } else null;
    var launch_report: app_single_instance.LaunchReport = .{};
    var log_arbitration_failure = true;
    errdefer |err| if (log_arbitration_failure) logSecondary(init.io, launch, &launch_report, err);
    // Closing may leave an Account request running that no cancel reaches.
    // What it uses lives on the heap and is not freed then, and once every
    // other part of closing has run the process ends here: returning would
    // wait for that thread, which may still touch what this frame held.
    var account_detached = false;
    defer if (account_detached) std.process.exit(0);
    errdefer if (account_detached) std.process.exit(1);
    const http_engine = try std.heap.c_allocator.create(@import("metawork_http_transport").Engine);
    defer if (!account_detached) std.heap.c_allocator.destroy(http_engine);
    var app = App{
        .env_map = init.environ_map,
        .io = init.io,
        .frontend_asset_root = "",
        .main_thread_id = std.Thread.getCurrentId(),
        .automation = app_automation.Adapter.init(init.environ_map),
        .platform = app_platform.Adapter.init(init.io, std.Thread.getCurrentId()),
        .completion_transport = .{
            .http = http_engine,
        },
    };
    app.platform.setProductDeliveryTrace(app.automation.productDeliveryTraceEnabled());
    app.agent_events.bindWake(.{
        .context = &app.platform,
        .notify_fn = app_platform.Adapter.notifyAgentEvents,
    });
    defer app.automation.deinit();
    const archive_tool: ?product_control.AttachmentArchiveTool = if (app_identity.artifact_kind != .release) configured: {
        const python = init.environ_map.get("METAWORK_LOCAL_ARCHIVE_PYTHON");
        const helper = init.environ_map.get("METAWORK_LOCAL_ARCHIVE_HELPER");
        if (python == null and helper == null) break :configured null;
        if (helper == null) return error.InvalidArchiveConfiguration;
        const python_path = if (python) |path| try canonicalArchiveFile(init.io, path) else null;
        errdefer if (python_path) |path| std.heap.c_allocator.free(path);
        const helper_path = try canonicalArchiveFile(init.io, helper.?);
        break :configured .{ .python = python_path, .helper = helper_path };
    } else null;
    defer if (archive_tool) |tool| {
        if (tool.python) |path| std.heap.c_allocator.free(path);
        std.heap.c_allocator.free(tool.helper);
    };
    const interactive = app_identity.artifact_kind != .automation and
        !std.mem.eql(u8, init.environ_map.get("METAWORK_NONINTERACTIVE") orelse "", "1");
    app.interactive_launch = interactive;
    // Application's one fs engine (docs/filesystem.md). Owners receive its
    // Files port under their client number (src/app/fs_clients.zig). It does
    // no I/O until a client uses it; a startup migration may, before the
    // data root exists.
    var fs_engine_state: fs_engine.Engine = undefined;
    fs_engine_state.init(init.io);
    defer if (fs_engine_state.close(.fromNow(init.io, .{ .clock = .awake, .raw = .fromMilliseconds(2000) }))) fs_engine_state.deinit();
    for (startup_migrations) |migration| if (migration.before_data_root) |step| switch (step(.{
        .io = init.io,
        .allocator = std.heap.c_allocator,
        .env_map = init.environ_map,
        .files = fs_engine_state.files(@intFromEnum(migration.fs_client)),
    })) {
        .proceed => {},
        .stop => |stop| {
            // Logging is not installed yet; the launch line records why.
            app_single_instance.stopBeforeArbitration(&launch_report, stop.failure, stop.detail);
            if (interactive) launch_report.showFailure(systemChinese());
            return error.StartupMigrationDeferred;
        },
    };
    var paths_state: app_paths.Paths = undefined;
    try paths_state.init(
        init.io,
        std.heap.c_allocator,
        init.environ_map,
        app.automation.canonicalUserHome(),
    );
    defer paths_state.deinit();
    // Reading these is a person's call; resolved once, for Product Control.
    var sensitive_state = try sensitive_places.resolve(std.heap.c_allocator, .{
        .home = paths_state.canonical_user_home,
        .data = paths_state.dataDir(),
        .roaming_app_data = init.environ_map.get("APPDATA"),
        .local_app_data = init.environ_map.get("LOCALAPPDATA"),
    });
    defer sensitive_state.deinit(std.heap.c_allocator);
    app.account_path = paths_state.accountDir();
    const switching = app_single_instance.awaitPrevious(init.io, init.gpa, init.minimal.args, paths_state.dataDir()) catch |err| {
        launch_report.stage = .after_exit;
        launch_report.failure = if (err == error.PreviousInstanceStillRunning) .after_exit_timeout else .startup_failed;
        log_arbitration_failure = false;
        logSecondary(init.io, launch, &launch_report, err);
        if (interactive and err != error.SwitchCancelled) launch_report.showFailure(systemChinese());
        return @as(anyerror!void, err);
    };
    var single_instance_state: app_single_instance.Coordinator = undefined;
    const disposition = single_instance_state.init(
        init.io,
        std.heap.c_allocator,
        init.minimal.args,
        paths_state.dataDir(),
        app_identity.runnerBundleId(),
        interactive,
        switching or (app_identity.artifact_kind == .development and
            std.mem.eql(u8, init.environ_map.get("METAWORK_DEV_REQUIRE_PRIMARY") orelse "", "1")),
        &launch_report,
    ) catch |err| {
        if (switching and err == error.DevelopmentInstanceAlreadyRunning) launch_report.failure = .rejected;
        log_arbitration_failure = false;
        logSecondary(init.io, launch, &launch_report, err);
        if (interactive) launch_report.showFailure(systemChinese());
        return @as(anyerror!void, err);
    };
    log_arbitration_failure = false;
    if (disposition == .secondary) logSecondary(init.io, launch, &launch_report, null);
    if (disposition == .secondary) return;
    app_single_instance.clearTicket(init.io, single_instance_state.lease.dir);
    app.single_instance = &single_instance_state;
    defer {
        app.single_instance = null;
        single_instance_state.deinit();
    }

    if (launch) |config| logging.install(.ui, config);
    app.log_launch = launch;
    const quit_observer = logging.observeMenuQuit();
    defer logging.endMenuObservation(quit_observer);
    defer {
        const until = app.log_deadline orelse logging.deadline(init.io, 50);
        if (app.exit_logged) logging.close(until) else logging.finish(app.exit_reason, until);
    }
    http_engine.init(std.heap.c_allocator, init.io);
    http_engine.log_sink = logging.sink();
    defer if (!account_detached) http_engine.deinit();
    errdefer app.exit_reason = .startup_failed;

    // Fault capture belongs to the instance that owns the data root, and only
    // this one does: a forwarding launch exits in milliseconds and would
    // otherwise share the record file with the live instance. Holding the
    // lease exclusively identifies a leftover marker as the previous owner's,
    // even when the installed and development builds share a data root.
    // Read its record before installing capture: a new fault overwrites it.
    const fault_options: fault.Options = .{
        .role = .ui,
        .data_root = paths_state.dataDir(),
        .identity = fault_identity,
    };
    var previous_record_storage: [fault.record_bytes]u8 = undefined;
    const previous_record = fault.readRecord(
        init.io,
        paths_state.dataDir(),
        &previous_record_storage,
    );
    fault.install(init.io, fault_options) catch |failure|
        logging.warn(.@"app.fault_capture_unavailable", .{ .reason = failure, .origin = .environment });
    const previous_run: fault.PreviousRun = .{
        .marker = fault.adoptInstanceMarker(single_instance_state.leaseFile(), fault_options),
        .record = previous_record,
    };
    // Registered after the marker is published and before the Coordinator's
    // own teardown, so a clean exit always clears it with the lease still open.
    defer fault.clearInstanceMarker(single_instance_state.leaseFile());
    var summary_storage: [8 * 1024]u8 = undefined;
    app.crash_summary = reportPreviousExit(init.io, paths_state.dataDir(), previous_run, &summary_storage, logging.sink());
    app.crash_fault = previous_run.faultOfLastExit() != null;

    // AgentCore runs in a process of its own. Nothing is started here: the
    // first call that needs the execution process starts it.
    const execution_owner = try std.heap.c_allocator.create(execution_client.Owner);
    defer std.heap.c_allocator.destroy(execution_owner);
    try execution_owner.init(init.io, std.heap.c_allocator, .{
        .spawn = .{ .self = .{ .data_root = paths_state.dataDir() } },
        .identity = link_identity,
        .message_limits = link_message_limits,
        .queue_limits = link_queue_limits,
        .logging = launch,
        .log_sink = logging.sink(),
        .wake = app.agent_events.notifier(),
        .data_root = paths_state.dataDir(),
    });
    // After Product has let go of every Session, which the teardown below
    // does first: deferred calls run in reverse.
    defer execution_owner.deinit();
    app.execution = execution_owner;

    const builtin_skill_root: ?[:0]u8 = if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .macos)
        office_skills.prepare(std.heap.c_allocator, init.io, fs_engine_state.files(@intFromEnum(fs_clients.Client.office_resources)), paths_state.dataDir()) catch |failure| failed: {
            logging.warn(.@"app.office_skill_unavailable", .{ .@"error" = failure, .origin = officeSkillFailureOrigin(failure) });
            break :failed null;
        }
    else
        null;
    defer if (builtin_skill_root) |root| std.heap.c_allocator.free(root);

    const frontend_asset_root = if (init.environ_map.get(frontend.url_env) == null)
        try frontend.resolveAssetRoot(init.io, std.heap.c_allocator)
    else
        try std.heap.c_allocator.dupe(u8, frontend.dist);
    defer std.heap.c_allocator.free(frontend_asset_root);
    app.frontend_asset_root = frontend_asset_root;

    var stores_state: app_stores.Stores = undefined;
    const log_sink = logging.sink();
    var history_relocation: ?product_control.HistoryRelocation = null;
    var relocating: ?startup_migration.Migration = null;
    for (startup_migrations) |migration| if (migration.after_lease) |step| {
        if (step(.{
            .io = init.io,
            .allocator = std.heap.c_allocator,
            .files = fs_engine_state.files(@intFromEnum(migration.fs_client)),
            .data_dir = paths_state.dataDir(),
            .sink = log_sink,
        })) |relocation| {
            history_relocation = relocation;
            relocating = migration;
        }
    };
    stores_state.initRelocating(init.io, std.heap.c_allocator, &paths_state, log_sink, fs_engine_state.files(@intFromEnum(fs_clients.Client.mcp_quarantine)), history_relocation);
    defer stores_state.deinit();
    if (relocating) |migration| if (migration.after_history) |step| step(.{
        .io = init.io,
        .allocator = std.heap.c_allocator,
        .files = fs_engine_state.files(@intFromEnum(migration.fs_client)),
        .data_dir = paths_state.dataDir(),
        .sink = log_sink,
        .relocation = if (stores_state.history_relocation == .relocated) .relocated else .failed,
    });
    app.migration_engine = &fs_engine_state;
    app.migration_data_dir = paths_state.dataDir();
    app.migration_mcp_dir = paths_state.mcpDir();
    const settings_files = fs_engine_state.files(@intFromEnum(fs_clients.Client.settings));
    var settings_state = if (std.Io.Dir.openDirAbsolute(init.io, paths_state.dataDir(), .{ .follow_symlinks = false })) |data_root| opened: {
        defer data_root.close(init.io);
        break :opened app_settings.Store.open(std.heap.c_allocator, init.io, settings_files, data_root, log_sink);
    } else |err| unavailable: {
        log.storageOpenFailed(log_sink, .settings, err);
        break :unavailable app_settings.Store{ .allocator = std.heap.c_allocator, .io = init.io, .files = settings_files, .log_sink = log_sink };
    };
    defer settings_state.deinit();
    app.settings = &settings_state;
    app.drafts_files = fs_engine_state.files(@intFromEnum(fs_clients.Client.drafts));
    app.drafts_data_root = paths_state.dataDir();
    app.inbox_directory = paths_state.dataDir();
    const installer_directory = try std.fs.path.join(std.heap.c_allocator, &.{ paths_state.dataDir(), "updates" });
    defer std.heap.c_allocator.free(installer_directory);
    app.installer_directory = installer_directory;
    app.component_data_root = paths_state.dataDir();
    app.mcp_configuration_store = if (stores_state.mcp_configuration) |*store| store else null;

    // The Application Account coordinator and Dispatcher need stable Product Control addresses before
    // Native startup, but neither may dereference this storage while Bridge
    // ingress is closed. App.start initializes Product Control completely and only
    // then opens ingress, before the first Renderer window is loaded.
    var control: product_control.Runtime = undefined;
    app.control_storage = &control;
    app.history_restore_owner = &stores_state;
    app.vision_decodes.adapter = &app.platform;
    app.control_configuration = .{
        .product_version = app_identity.version,
        .log_sink = log_sink,
        .process_number_for_session = execution_client.processNumberForSession,
        .change_notifier = .{
            .context = &app.platform,
            .wake = app_platform.Adapter.notifyMainLoop,
        },
        .directories = .{
            .canonical_user_home = paths_state.canonical_user_home,
            .product_data_root = paths_state.dataDir(),
            .automatic_workspace_system_root = paths_state.automaticWorkspaceSystemRoot(),
            .sensitive_places = sensitive_state.places,
            .attachments_root = paths_state.attachmentsDir(),
            .automatic_workspace_configuration_store = if (stores_state.automatic_workspace_configuration) |*store|
                store
            else
                null,
        },
        .schedule_timer = .{
            .context = &app.platform,
            .enabled = true,
            .now_unix_seconds = app_platform.Adapter.scheduledTaskNow,
            .arm = app_platform.Adapter.armScheduledTaskTimer,
            .cancel = app_platform.Adapter.cancelScheduledTaskTimer,
        },
        .unattended_wait_timer = .{
            .context = &app.platform,
            .enabled = true,
            .arm_at = app_platform.Adapter.armUnattendedWaitTimer,
            .cancel = app_platform.Adapter.cancelUnattendedWaitTimer,
        },
        .history_readback_timer = .{
            .context = &app.platform,
            .enabled = true,
            .arm_after = app_platform.Adapter.armHistoryReadbackTimer,
            .cancel = app_platform.Adapter.cancelHistoryReadbackTimer,
        },
        .run_clock = .{
            .context = &app.platform,
            .now_ms_fn = app_platform.Adapter.runNowMonotonicMs,
            .now_unix_ms_fn = app_platform.Adapter.runNowUnixMs,
        },
        .run_trace = .{
            .begin_fn = beginRunBreadcrumb,
            .finish_fn = finishRunBreadcrumb,
        },
        .mcp_refresh_timer = .{
            .context = &app.platform,
            .enabled = true,
            .now_monotonic_ms = app_platform.Adapter.mcpCatalogNowMonotonicMs,
            .arm_at = app_platform.Adapter.armMcpCatalogTimer,
            .cancel = app_platform.Adapter.cancelMcpCatalogTimer,
        },
        .schedule_persistence = .{
            .context = if (stores_state.scheduled_task) |*store| store else null,
            .enabled = stores_state.scheduled_task != null,
            .restored_bytes = stores_state.scheduled_task_restored_bytes,
            .restore_error = stores_state.scheduled_task_restore_error,
            .commit_fn = app_stores.commitScheduledTaskStore,
            .recover_fn = app_stores.recoverScheduledTaskStore,
        },
        .task_persistence = .{
            .context = &stores_state,
            .enabled = stores_state.task != null,
            .restore_fn = app_stores.takeTaskRestore,
            .restore_failed = stores_state.task_restore_failed,
            .restore_degraded = if (stores_state.task) |store| store.import_degraded else false,
            .restore_incompatible = if (stores_state.task) |store| store.incompatible else false,
            .credentials_fn = app_stores.taskStoreCredentials,
            .generation_commit_fn = app_stores.commitTaskStoreGeneration,
            .resolve_commit_fn = app_stores.resolveTaskStoreCommit,
            .instance_fn = app_stores.taskStoreInstance,
            .recover_fn = app_stores.recoverTaskStore,
        },
        .checkpoint_store = .{
            .file_store = if (stores_state.checkpoint) |*store| store else null,
            .open_failed = stores_state.checkpoint_open_failed,
        },
        .attachment_store = if (stores_state.attachments) |*store| store else null,
        .file_readers = .{ .decoder = .{ .context = &app.vision_decodes, .worker_fn = attachment_images.Queue.worker }, .transport = app.completion_transport.transport(), .open_file = output_file.openImageSource, .office_reader = @import("office_reader").read },
        .attachment_images = .{ .context = &app.platform, .decode_fn = attachment_images.decode },
        .attachment_archive_tool = archive_tool,
        .file_change_store = .{
            .file_store = if (stores_state.file_change) |*store| store else null,
        },
        .schedule_notifier = .{
            .context = &app.platform,
            .enabled = true,
            .notify_fn = app_platform.Adapter.notifyScheduledTask,
        },
        .run_notifier = .{
            .context = &app.platform,
            .enabled = true,
            .notify_fn = app_platform.Adapter.notifyRunAttention,
        },
        .skill_management = .{
            .file_store = if (stores_state.skill_management) |*store| store else null,
            .staging_root = paths_state.skillStagingDir(),
            .restored_bytes = stores_state.skill_management_restored_bytes,
            .restore_failed = stores_state.skill_management_restore_failed,
        },
        .skill_enablement = .{
            .file_store = if (stores_state.skill_enablement) |*store| store else null,
            .restored_bytes = stores_state.skill_enablement_restored_bytes,
            .restore_failed = stores_state.skill_enablement_restore_failed,
        },
        .builtin_skill_root = builtin_skill_root,
        .completion_factory = .{
            .context = &app.completion_transport,
            .create_fn = completion_http_transport.Backend.createCompletion,
        },
    };

    // Account is composed before Product Control's teardown is registered,
    // so it is released after it: Control reads Account until it is gone.
    const account_http = try std.heap.c_allocator.create(metask_http_transport.Adapter);
    account_http.* = .{ .http = http_engine };
    defer if (!account_detached) std.heap.c_allocator.destroy(account_http);
    var account_loopback = oauth_loopback_transport.Adapter.init(init.io);
    defer account_loopback.deinit();
    const account_runtime = try std.heap.c_allocator.create(account_api.Runtime);
    account_runtime.* = account_api.Runtime.init(
        std.heap.c_allocator,
        init.io,
        app.main_thread_id,
        account_http.accountTransport(),
        account_loopback.endpoint(),
        .{
            .context = &app.platform,
            .notify_fn = app_platform.Adapter.notifyRequired,
        },
    );
    account_runtime.log_sink = logging.sink();
    defer account_detached = app.closeAfterRunner(account_runtime);

    var account_coordinator_state = account_coordinator.Coordinator.init(
        account_runtime,
        control.accountCommitSink(),
        app.main_thread_id,
    );
    var models_coordinator_state = models_coordinator.Coordinator.init(
        account_coordinator_state.credentialSource(),
        account_http.modelsTransport(),
        control.modelsManagement(),
        app.main_thread_id,
        init.io,
    );
    var automation_models_vault_state: models_automation_vault.Vault = .{};
    app.automation_models_vault = &automation_models_vault_state;
    defer {
        // The vault contains borrowed execution authority. Stop Models before
        // zeroing it, including when Native startup fails before App.stop.
        if (app.models_started) {
            models_coordinator_state.shutdown();
            models_coordinator_state.drain();
            app.models_started = false;
        }
        app.automation_models_vault = null;
        automation_models_vault_state.deinit();
    }
    models_coordinator_state.setCompletionTransport(
        app.completion_transport.transport(),
    );
    account_coordinator_state.setFollower(.{
        .context = &models_coordinator_state,
        .follow_fn = followAuthorization,
    });
    app.account_coordinator = &account_coordinator_state;
    app.models_coordinator = &models_coordinator_state;
    defer {
        app.models_coordinator = null;
        app.account_coordinator = null;
        if (app.control_initialized) control.clearAccountProjectionCredentials();
    }

    var dispatcher = try bridge_api.Dispatcher.init(
        std.heap.c_allocator,
        &control,
        account_coordinator_state.commandSink(),
        models_coordinator_state.commandSink(),
        app.platform.dispatcherPlatform(),
        app.automation.dispatcherAuthority(),
        app_window.main_window_id,
    );
    dispatcher.log_sink = logging.sink();
    dispatcher.stopIngress();
    defer dispatcher.deinit();
    app.dispatcher = &dispatcher;
    const mode = frontend.mode(init.environ_map);

    var icon_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // Read the previous install receipt under the primary lease before the
    // runner configures the SDK engine (which also consumes that receipt).
    if (builtin.os.tag == .macos and app_identity.build_kind == .distribution) if (logging.sink()) |sink|
        update_coordinator.recordLastInstall(init.io, native_sdk.updater.macos.backend(app_identity.bundle_id, app_identity.version), paths_state.dataDir(), app_identity.version, sink);
    try runner.runWithOptions(app.app(), .{
        .app_name = "MetaWork",
        .window_title = "MetaWork",
        .bundle_id = app_identity.runnerBundleId(),
        .icon_path = app_window.resolveWindowIconPath(init.io, &icon_path_buffer),
        .bridge = app.bridge(mode),
        .builtin_bridge = app.automation.builtinPolicy(bridge_api.policy.builtin(mode)),
        .js_window_api = false,
        .security = .{
            // Only for Runtime.openPath, which hands an HTML output to the
            // default browser. The grant reaches nothing else here: the
            // built-in bridge and the JavaScript window API stay off, and
            // MetaWork uses no SDK Effects (architecture guard).
            .permissions = &.{native_sdk.security.permission_filesystem},
            .navigation = .{
                .allowed_origins = app.automation.allowedOrigins(bridge_api.policy.origins(mode)),
            },
        },
    }, init);
}

fn followAuthorization(context: *anyopaque, authorization: account_contract.Authorization) void {
    const coordinator: *models_coordinator.Coordinator = @ptrCast(@alignCast(context));
    coordinator.follow(authorization);
}

fn refreshModelsCatalog(context: *anyopaque) models_contract.CommandResult {
    const coordinator: *models_coordinator.Coordinator = @ptrCast(@alignCast(context));
    return coordinator.refreshCatalog();
}

fn resetModelsStore(context: *anyopaque, expected_revision: u64) models_contract.CommandResult {
    const coordinator: *models_coordinator.Coordinator = @ptrCast(@alignCast(context));
    return coordinator.resetModelsStore(expected_revision);
}

test "Application remains a composition root with explicit platform limits" {
    try std.testing.expectEqual(@as(usize, 1024 * 1024), native_sdk.bridge.max_message_bytes);
    try std.testing.expectEqual(@as(usize, 8192), native_sdk.platform.max_window_event_detail_bytes);
    try std.testing.expectEqual(@as(usize, 1), bridge_api.policy.origins(.release).len);
}

test "Application canonical paths test roots" {
    std.testing.refAllDecls(app_paths);
}

test "identity migration Application test roots" {
    // Startup reaches it only in release builds; its tests run in every one.
    _ = @import("app/identity_migration/root.zig");
}

test "identity migration offers its import only in a release build of the switched identity on macOS" {
    try std.testing.expectEqual(builtin.os.tag == .macos and app_identity.artifact_kind == .release and app_identity.switched_to_release_identity, legacy_credentials_enabled);
    // The host compiles on every target, though only that build installs it.
    _ = &App.runLegacyCredentials;
}

test "identity migration runs only in a release build of the switched identity" {
    try std.testing.expectEqual(@as(usize, 0), startupMigrationsFor(.release, false).len);
    try std.testing.expectEqual(@as(usize, 0), startupMigrationsFor(.development, true).len);
    try std.testing.expectEqual(@as(usize, 0), startupMigrationsFor(.automation, true).len);
    try std.testing.expectEqual(@as(usize, 1), startupMigrationsFor(.release, true).len);
    // This build's own list follows the same rule; until app.zon switches,
    // every build's list is empty.
    try std.testing.expectEqual(app_identity.artifact_kind == .release and app_identity.switched_to_release_identity, startup_migrations.len == 1);
    if (!app_identity.switched_to_release_identity) try std.testing.expectEqual(@as(usize, 0), startup_migrations.len);
}

test "Windows window chrome Application test roots" {
    _ = app_window;
    _ = app_platform;
}

test "single-instance registry resolves the installed Windows Host" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const root = std.process.Environ.getAlloc(std.testing.environ, std.testing.allocator, "METAWORK_TEST_INSTALLED_ROOT") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(root);
    const host = try std.fs.path.join(std.testing.allocator, &.{ root, "app", "bin", "metawork.exe" });
    defer std.testing.allocator.free(host);
    const build: @import("app/single_instance.zig").Build = .{ .kind = .distribution, .commit = "a" ** 40 };
    _ = try app_single_instance.Target.init(std.testing.io, .{ .build = build, .path = host });
    for ([_][]const u8{ "metawork.exe", "bin\\metawork.exe" }) |relative| {
        const other = try std.fs.path.join(std.testing.allocator, &.{ root, relative });
        defer std.testing.allocator.free(other);
        try std.testing.expectError(error.InvalidTarget, app_single_instance.Target.init(std.testing.io, .{ .build = build, .path = other }));
    }
}

test "main-loop wake Application test roots" {
    std.testing.refAllDecls(app_platform);
    std.testing.refAllDecls(app_single_instance);
}

test "fault capture Application test roots" {
    std.testing.refAllDecls(fault);
}

test "the fault breadcrumb ring covers every Run this host can execute at once" {
    // The ring has to hold every live Run, so it is sized against the pool
    // this composition root creates rather than against a number of its own.
    try std.testing.expect(fault.breadcrumb_capacity >= host_worker_count);
    fault.resetBreadcrumbs();
    const port: @FieldType(product_control.Configuration, "run_trace") = .{
        .begin_fn = beginRunBreadcrumb,
        .finish_fn = finishRunBreadcrumb,
    };
    var claims: [host_worker_count]?u32 = undefined;
    for (&claims, 0..) |*claim, index| claim.* = port.begin(1, index + 1);
    const live = fault.breadcrumbSnapshot();
    for (claims, 0..) |claim, index| {
        try std.testing.expectEqual(@as(u64, 1), live[claim.?].task_id);
        try std.testing.expectEqual(@as(u64, index + 1), live[claim.?].run_id);
        try std.testing.expectEqual(fault.BreadcrumbPhase.running, live[claim.?].phaseValue());
    }
    port.finish(claims[0], 1, 1);
    try std.testing.expectEqual(
        fault.BreadcrumbPhase.finished,
        fault.breadcrumbSnapshot()[claims[0].?].phaseValue(),
    );
}

test "SDK consumption Application test roots" {
    std.testing.refAllDecls(app_platform);
    std.testing.refAllDecls(app_window);
    std.testing.refAllDecls(account_platform_binding);
    std.testing.refAllDecls(models_platform_binding);
}

test "SDK consumption dialog connection replacement settles Save As and reuses response slots" {
    const Responses = struct {
        var count: usize = 0;
        var valid_outcomes: bool = true;
        var forward: *const fn (?*anyopaque, u64, []const u8, []const u8) anyerror!void = undefined;
        fn complete(context: ?*anyopaque, window: u64, label: []const u8, bytes: []const u8) !void {
            count += 1;
            if (std.mem.startsWith(u8, bytes, "{\"id\":\"save\","))
                valid_outcomes = valid_outcomes and std.mem.indexOf(u8, bytes, "\"state\":\"cancelled\"") != null;
            if (std.mem.startsWith(u8, bytes, "{\"id\":\"workspace\","))
                valid_outcomes = valid_outcomes and std.mem.indexOf(u8, bytes, "DialogCancelled") != null;
            try forward(context, window, label, bytes);
        }
    };
    Responses.count = 0;
    Responses.valid_outcomes = true;
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    _ = try harness.runtime.createWindow(.{ .id = 1, .label = "main", .source = .html("") });
    harness.null_platform.useAsyncDialogs(&harness.runtime.options.platform.services);
    Responses.forward = harness.runtime.options.platform.services.complete_webview_bridge_fn.?;
    harness.runtime.options.platform.services.complete_webview_bridge_fn = Responses.complete;
    var platform = app_platform.Adapter.init(std.testing.io, std.Thread.getCurrentId());
    try platform.start(&harness.runtime);
    defer platform.stop(&harness.runtime);
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.filePreviewFixture(control, "/tmp/metawork-dialog-test");
    defer control.deinit();
    try product_control.TestSupport.recordDeliveredOutputFixture(control);
    control.setFileSave(platform.fileSave());
    var dispatcher = try bridge_api.Dispatcher.init(std.testing.allocator, control, undefined, undefined, platform.dispatcherPlatform(), .{}, 1);
    defer dispatcher.deinit();
    defer dispatcher.breakConnection();
    harness.runtime.options.bridge = dispatcher.register(bridge_api.policy.product(.release));
    const app: native_sdk.App = .{ .context = &platform, .name = "dialog-response-reuse", .source = .html("") };
    const connect = "{\"id\":\"connect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}";
    try harness.runtime.dispatchPlatformEvent(app, .{ .bridge_message = .{ .bytes = connect, .origin = "zero://app", .window_id = 1 } });
    try std.testing.expect(std.mem.indexOf(u8, harness.null_platform.lastBridgeResponse(), "\"accepted\":true") != null);

    // These requests enter through Runtime, which allocates and releases the
    // real SDK response slots. Eighty cycles exceed its 64-slot capacity.
    for (0..80) |iteration| {
        const before = Responses.count;
        var storage: [512]u8 = undefined;
        const save = try std.fmt.bufPrint(&storage, "{{\"id\":\"save\",\"command\":\"metawork.files.action\",\"payload\":{{\"generation\":\"{d}\",\"operationId\":\"1\",\"target\":{{\"kind\":\"output\",\"taskId\":\"3\",\"runId\":\"7\",\"outputId\":\"03030303030303030303030303030303\"}},\"action\":\"save\"}}}}", .{dispatcher.productDelivery().connectedGeneration().?});
        try harness.runtime.dispatchPlatformEvent(app, .{ .bridge_message = .{ .bytes = save, .origin = "zero://app", .window_id = 1 } });
        try harness.runtime.dispatchPlatformEvent(app, .{ .bridge_message = .{ .bytes = "{\"id\":\"workspace\",\"command\":\"metawork.workspaces.choose\",\"payload\":{}}", .origin = "zero://app", .window_id = 1 } });
        try std.testing.expectEqual(before, Responses.count);
        try std.testing.expectEqual(@as(usize, 2), harness.runtime.pendingDialogCount());
        try std.testing.expectEqual(@as(usize, 1), harness.null_platform.presentedDialogCount());

        // No disconnect: replacing the connection must immediately settle both
        // commands and release the frozen Save target, before SDK completion.
        try harness.runtime.dispatchPlatformEvent(app, .{ .bridge_message = .{ .bytes = connect, .origin = "zero://app", .window_id = 1 } });
        try std.testing.expectEqual(before + 3, Responses.count);
        try std.testing.expect(Responses.valid_outcomes);
        try std.testing.expect(std.mem.indexOf(u8, harness.null_platform.lastBridgeResponse(), "\"accepted\":true") != null);
        for (control.pending_file_saves) |pending| try std.testing.expect(pending == null);
        for (dispatcher.file_actions_in_flight) |pending| try std.testing.expect(pending == null);
        for (dispatcher.dialogs) |pending| try std.testing.expect(!pending.active);
        try std.testing.expectEqual(iteration + 1, harness.null_platform.dialog_cancel_count);
        try std.testing.expectEqual(@as(usize, 0), harness.null_platform.presentedDialogCount());

        // Reuse the freed response slot while the old native results are still
        // pending. Their callbacks must leave the new command unanswered.
        try harness.runtime.dispatchPlatformEvent(app, .{ .bridge_message = .{ .bytes = "{\"id\":\"fresh\",\"command\":\"metawork.workspaces.choose\",\"payload\":{}}", .origin = "zero://app", .window_id = 1 } });
        const fresh = for (dispatcher.dialogs) |pending| {
            if (pending.active) break pending.handle;
        } else return error.MissingDialog;
        while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
        try std.testing.expectEqual(before + 3, Responses.count);
        try std.testing.expectEqual(@as(usize, 1), harness.runtime.pendingDialogCount());
        try std.testing.expectEqual(@as(usize, 1), harness.null_platform.presentedDialogCount());
        try harness.null_platform.finishDialog(fresh, .cancelled, "", .primary);
        while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
        try std.testing.expectEqual(before + 4, Responses.count);
        try std.testing.expectEqualStrings("{\"id\":\"fresh\",\"ok\":true,\"result\":{\"selected\":false}}", harness.null_platform.lastBridgeResponse());
        try std.testing.expectEqual(@as(usize, 0), harness.runtime.pendingDialogCount());
        try std.testing.expectEqual(@as(usize, 0), harness.null_platform.presentedDialogCount());
    }
    try std.testing.expectEqual(@as(usize, 160), harness.null_platform.dialog_request_count);
}

test "notification activation follows SDK command routing into the real Task Bridge hint" {
    const Host = struct {
        calls: usize = 0,
        fn emit(context: ?*anyopaque, window_id: u64, name: []const u8, detail: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expectEqual(@as(u64, 1), window_id);
            try std.testing.expectEqualStrings("metawork:open-task", name);
            try std.testing.expectEqualStrings("{\"generation\":\"1\",\"taskId\":\"1\"}", detail);
            self.calls += 1;
        }
        fn wake(_: ?*anyopaque) !void {}
        fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) !void {}
        fn cancel(_: ?*anyopaque, _: u64) !void {}
        fn now(_: ?*anyopaque) u64 {
            return 1;
        }
        fn main(_: ?*anyopaque) bool {
            return true;
        }
    };
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    _ = try harness.runtime.createWindow(.{ .id = 1, .label = "main", .source = .html("") });
    var host: Host = .{};
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.maximumSmallFixture(control);
    defer control.deinit();
    var dispatcher = try bridge_api.Dispatcher.init(std.testing.allocator, control, undefined, undefined, .{
        .context = &host,
        .wake_fn = Host.wake,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
        .now_fn = Host.now,
        .on_main_thread_fn = Host.main,
        .canonicalize_directory_fn = undefined,
        .window_chrome_connect_fn = undefined,
        .window_chrome_refresh_fn = undefined,
        .window_chrome_control_fn = undefined,
    }, .{}, 1);
    defer dispatcher.deinit();
    _ = try dispatcher.productDelivery().connect(1, .{
        .context = &host,
        .emit_fn = Host.emit,
        .start_timer_fn = Host.timer,
        .cancel_timer_fn = Host.cancel,
    });
    var composition: App = .{
        .env_map = undefined,
        .io = std.testing.io,
        .frontend_asset_root = "",
        .main_thread_id = std.Thread.getCurrentId(),
        .automation = undefined,
        .platform = .{ .io = std.testing.io, .main_thread_id = std.Thread.getCurrentId(), .native_runtime = &harness.runtime },
        .completion_transport = undefined,
        .dispatcher = &dispatcher,
    };
    const app: native_sdk.App = .{ .name = "schedule-notification-test", .context = &composition, .event_fn = App.event };
    const before = control.currentRevision();
    // The status line comes from the registered table; the banner's one route
    // into the Task does not, so this exercises both from a registered table
    // and, below, the command a wordless banner still carries.
    composition.platform.window.setNotificationText(bridge_api.notification_text.decode(.{
        .scheduleCompleted = "completed",
        .scheduleCompletedUnapproved = "completed with unapproved steps",
        .scheduleFailed = "failed",
        .scheduleSkipped = "skipped",
        .scheduleModelUnavailable = "model unavailable",
        .scheduleNeedsAttention = "needs attention",
        .runCompleted = "run completed",
        .runFailed = "run failed",
        .runNeedsApproval = "run needs approval",
    }).?);
    try std.testing.expect(composition.platform.window.notifyScheduledTask(&harness.runtime, .{ .scheduled_task_id = 1, .task_id = 1, .title = "Completed", .kind = .completed }));
    try harness.runtime.dispatchCommand(app, .{ .name = "metawork.schedule.open.1", .source = .runtime, .window_id = 1 });
    try std.testing.expectEqual(@as(usize, 0), host.calls);
    // The banner carries no action button, so nothing is bound to one. This
    // consumes the record, which is why the next case raises the notification
    // again before clicking it.
    try std.testing.expect(harness.null_platform.activateNotification("schedule-1-1-completed", .action) == null);
    // A click on the banner itself is the single route into the Task.
    try std.testing.expect(composition.platform.window.notifyScheduledTask(&harness.runtime, .{ .scheduled_task_id = 1, .task_id = 1, .title = "Completed", .kind = .completed }));
    const body_activation = harness.null_platform.activateNotification("schedule-1-1-completed", .body).?;
    try harness.runtime.dispatchPlatformEvent(app, body_activation);
    try std.testing.expectEqual(@as(usize, 1), host.calls);
    // A Run notification routes through that same single command.
    try harness.runtime.dispatchPlatformEvent(app, .app_deactivated);
    try std.testing.expect(composition.platform.window.notifyRunAttention(&harness.runtime, .{ .task_id = 1, .run_id = 5, .title = "Completed", .kind = .completed }));
    const run_activation = harness.null_platform.activateNotification("run-1-5-completed", .body).?;
    try harness.runtime.dispatchPlatformEvent(app, run_activation);
    try std.testing.expectEqual(@as(usize, 2), host.calls);
    try std.testing.expectEqual(before, control.currentRevision());
}

test "quitting closes Product Control before releasing the Account it reads" {
    const Account = struct {
        var context: u8 = 0;
        fn perform(_: *anyopaque, _: account_api.TransportRequest, _: []u8) account_api.TransportError!account_api.TransportResponse {
            return error.NetworkFailed;
        }
        fn wake(_: *anyopaque) void {}
    };
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.initHistoryFixture(std.testing.allocator, control, .{ .worker_count = 1, .queue_capacity = 1 }, .{});
    // Allocated as run() allocates it, since closeAfterRunner releases it.
    const account_runtime = try std.heap.c_allocator.create(account_api.Runtime);
    account_runtime.* = account_api.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        std.Thread.getCurrentId(),
        .{ .context = &Account.context, .perform_fn = Account.perform, .retire_fn = account_api.retireNothing },
        account_api.TestSupport.loopbackEndpoint(),
        .{ .context = &Account.context, .notify_fn = Account.wake },
    );
    var account = account_coordinator.Coordinator.init(account_runtime, control.accountCommitSink(), std.Thread.getCurrentId());
    account.startAutomation();
    control.setAccountAuthorization(account.authorizationQuery());
    // What App.stop leaves: Control has synced once and given up its
    // Sessions, then Account closed last of the live owners.
    control.beginShutdown();
    control.shutdownExecutor();
    control.syncLifecycle();
    control.relinquishAgentSessionsAfterRuntimeShutdown();
    account.shutdown();
    var composition: App = .{
        .env_map = undefined,
        .io = std.testing.io,
        .frontend_asset_root = "",
        .main_thread_id = std.Thread.getCurrentId(),
        .automation = undefined,
        .platform = .{ .io = std.testing.io, .main_thread_id = std.Thread.getCurrentId() },
        .completion_transport = undefined,
        .control_storage = control,
        .control_initialized = true,
        .agent_shutdown = true,
    };
    // Control's last lifecycle sync reads the authorization of the Account
    // that just closed. Releasing Account first makes that a read of freed
    // memory, which fails Account's main-thread assertion.
    try std.testing.expect(!composition.closeAfterRunner(account_runtime));
}

pub fn testDistributionBrowserDownload() !void {
    try update_coordinator.testDistributionBrowserDownload(App.startUpdateChecks);
}

test "every Host store kept in the data directory is closed to built-in Write and Edit" {
    for ([_][]const u8{ app_settings.directory_name, fault.directory_name, product_drafts.store.directory_name, office_component.directory_name }) |name| {
        var found = false;
        for (app_paths.protected_data_directories) |directory| found = found or std.mem.eql(u8, directory, name);
        try std.testing.expect(found);
    }
}

test "MCP Application composition imports the startup owner" {
    std.testing.refAllDecls(App);
    comptime _ = run;
    std.testing.refAllDecls(mcp_startup);
    std.testing.refAllDecls(mcp_oauth);
    std.testing.refAllDecls(mcp_management_coordinator);
}

test {
    std.testing.refAllDecls(app_settings);
    std.testing.refAllDecls(legacy_preferences_import);
    std.testing.refAllDecls(fs_clients);
    std.testing.refAllDecls(drafts_coordinator);
    std.testing.refAllDecls(office_skills);
    std.testing.refAllDecls(account_coordinator);
    std.testing.refAllDecls(metask_http_transport);
    std.testing.refAllDecls(update_http);
    std.testing.refAllDecls(update_coordinator);
    std.testing.refAllDecls(feedback_http);
    std.testing.refAllDecls(feedback_coordinator);
    std.testing.refAllDecls(inbox_http);
    std.testing.refAllDecls(inbox_coordinator);
    std.testing.refAllDecls(office_component);
    std.testing.refAllDecls(models_automation_vault);
    std.testing.refAllDecls(models_coordinator);
    std.testing.refAllDecls(attachment_images);
}

test "automation Models vault is bounded, overwrites securely, and deletes idempotently" {
    var vault: models_automation_vault.Vault = .{};
    defer vault.deinit();
    const port = vault.port();

    var slot_storage: [models_ports.credential_slot_bytes]u8 = undefined;
    const generated = try port.generateSlot(&slot_storage);
    try std.testing.expectEqualStrings(models_automation_vault.Vault.slot, generated);

    try port.store(generated, "fixture-secret-long");
    try port.store(generated, "short");
    try std.testing.expectEqualSlices(
        u8,
        &([_]u8{0} ** ("fixture-secret-long".len - "short".len)),
        vault.secret["short".len.."fixture-secret-long".len],
    );

    var output: [models_contract.Limits.credential_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("short", (try port.get(generated, &output)).?);
    try port.delete(generated);
    try std.testing.expect((try port.get(generated, &output)) == null);
    try std.testing.expectEqualSlices(
        u8,
        &([_]u8{0} ** "short".len),
        vault.secret[0.."short".len],
    );
    try port.delete(generated);
}

test "Application file delivery freezes Workspace root and keeps all file reads off main" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const file = try tmp.dir.createFile(std.testing.io, "result.docx", .{});
    try file.writeStreamingAll(std.testing.io, "abc");
    file.close(std.testing.io);
    var delivery = FrozenFileDelivery.prepare(std.testing.io, std.Thread.getCurrentId(), root).?;
    defer delivery.deinit();
    @memset(root, 'x');
    var cancelled = std.atomic.Value(bool).init(false);
    try std.testing.expectEqual(.restricted, delivery.input.inspect_fn(delivery.input.context, "result.docx", &cancelled).failed);
    const Work = struct {
        input: agent.FileDeliveryInput,
        cancelled: *std.atomic.Value(bool),
        outcome: ?agent.FileDeliveryInspection = null,
        fn run(self: *@This()) void {
            self.outcome = self.input.inspect_fn(self.input.context, "result.docx", self.cancelled);
        }
    };
    var work: Work = .{ .input = delivery.input, .cancelled = &cancelled };
    const thread = try std.Thread.spawn(.{}, Work.run, .{&work});
    thread.join();
    try std.testing.expectEqual(@as(u64, 3), work.outcome.?.verified.size_bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("abc", &digest, .{});
    try std.testing.expectEqualSlices(u8, &digest, &work.outcome.?.verified.sha256);
    cancelled.store(true, .release);
    const stopped = try std.Thread.spawn(.{}, Work.run, .{&work});
    stopped.join();
    try std.testing.expectEqual(.cancelled, work.outcome.?.failed);
}

// Compiled only by the explicit account-evaluation build entry.
pub fn runPermissionReviewEvaluation(init: std.process.Init) !void {
    return @import("app/permission_review_account_eval.zig").run(init);
}

test {
    _ = app_stores;
    _ = sensitive_places;
    _ = @import("app/history_store.zig");
    _ = @import("app/message_cache.zig");
}

test "main-loop wake consumes catalog completion and fairly schedules MCP recovery and candidates" {
    const fixture = @import("lifecycle_fixture");
    fixture.fake_core.reset();
    const mcp = @import("metawork_product_mcp");
    const control_ports = @import("metawork_product_control_ports");
    const Effects = struct {
        now_ms: u64 = 0,
        maintenances: usize = 0,
        loaded: bool = false,
        var identity: u8 = 0x51;
        fn commit(_: ?*anyopaque, _: []const u8) mcp_configuration.PersistenceEffect {
            return .committed;
        }
        fn clear(_: ?*anyopaque) mcp_configuration.PersistenceEffect {
            return .committed;
        }
        fn fill(_: ?*anyopaque, output: *[16]u8) bool {
            @memset(output, identity);
            identity += 1;
            return true;
        }
        fn request(_: *anyopaque, _: u64, _: control_ports.NativeDialog.Message, _: *const control_ports.NativeDialog.Completion) !u64 {
            return error.UnexpectedCall;
        }
        fn open(_: *anyopaque, _: []const u8) bool {
            return false;
        }
        fn now(raw: *anyopaque) ?u64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.now_ms;
        }
        fn notify(_: *anyopaque) void {}
        fn arm(_: *anyopaque, _: u64) bool {
            return true;
        }
        fn cancel(_: *anyopaque) void {}
        fn next(raw: *anyopaque) ?mcp.McpOauthExpiry {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .server_id = "waiting-grant", .expires_at_unix_ms = 0, .runtime_loaded = self.loaded };
        }
        fn begin(raw: *anyopaque, _: []const u8) control_ports.McpManagementError!mcp.McpOauthRefreshBeginOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.maintenances += 1;
            // Reject before any effect. The next due grant still competes
            // with candidates after the ordinary retry floor.
            return .rejected;
        }
        fn complete(_: *anyopaque, _: mcp_configuration.CompleteRefreshInput, _: mcp.McpOauthRuntimeCommit) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
            return error.InvalidMutation;
        }
        fn reauth(_: *anyopaque, _: mcp.McpRuntimeAuthorizationFailure) control_ports.McpManagementError!mcp.McpRuntimeAuthorizationFailureOutcome {
            return error.InvalidMutation;
        }
        fn oauthClear(_: *anyopaque, _: []const u8) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
            return error.InvalidMutation;
        }
        fn waitForApply(composition: *App) !void {
            const pending = composition.mcp_management.?.configuration_apply_job.?;
            for (0..5_000) |_| {
                if (pending.finished.load(.acquire)) return;
                std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch unreachable;
            }
            return error.ApplyDidNotFinish;
        }
        fn waiting(_: *anyopaque) ?mcp_configuration.ManagementInspection {
            return .{ .health = .ready, .desired_generation = 3, .runtime_alignment = .current, .server_count = 3, .authorization_recovery_pending = true };
        }
        fn noStep(_: *anyopaque, _: u64, _: mcp_configuration.RuntimeApplyIntent) control_ports.McpManagementError!?mcp_configuration.RuntimeApplyStep {
            return null;
        }
    };
    const allocator = std.testing.allocator;
    const limits: mcp_configuration.Limits = .{ .max_servers = 8, .max_tools_per_server = 32, .max_namespace_bytes = 128, .max_credential_locators = 64, .max_runtime_secrets_per_server = 128, .max_runtime_secret_bytes_per_server = 16 * 1024 };
    var preparation = try mcp_configuration.prepare(allocator, null, true, false, .{}, limits);
    var preparation_owned = true;
    defer if (preparation_owned) preparation.deinit();
    var manifest = (try mcp_configuration.RuntimeManifest.candidate(allocator, &preparation)).?;
    var manifest_owned = true;
    defer if (manifest_owned) manifest.deinit();
    const agent_runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        agent_runtime.shutdown() catch unreachable;
        agent_runtime.deinit();
    }
    var control = try product_control.Runtime.init(allocator, std.testing.io, agent_runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1 }, .{ .mcp = .{
        .preparation = &preparation,
        .management = .{
            .persistence = .{ .available = true, .commit_journal_fn = Effects.commit, .commit_registry_fn = Effects.commit, .clear_journal_fn = Effects.clear },
            .credentials = .{ .available = true },
            .identity_generator = .{ .available = true, .fill_fn = Effects.fill },
            .limits = limits,
            .runtime_manifest = &manifest,
        },
    } });
    preparation_owned = false;
    manifest_owned = false;
    defer control.deinit();
    try std.testing.expectEqual(.saved, (try control.createMcpHttpServer(0, .{ .display_name = "Candidate", .url = "https://candidate.example.test/mcp" })).outcome);
    // The sole completion notification is already being consumed. Product
    // still owns this finished job until the main-loop lifecycle drain.
    const product = &control.mcp.?;
    const job = try allocator.create(mcp.testing.RefreshJob);
    job.* = .{
        .allocator = allocator,
        .catalog = undefined,
        .notifier = undefined,
        .request_generation = mcp.testing.state(product).refresh_request_generation,
        .arena = .init(allocator),
        .allowlists = &.{},
        .build_admission = false,
        .state = .init(.completed),
        .outcome = .empty,
    };
    mcp.testing.installRefreshJob(product, job);
    var authorizations: mcp_platform.HttpAuthorizations = .{ .allocator = allocator };
    defer authorizations.deinit();
    const harness = try native_sdk.TestHarness().create(allocator, .{});
    defer harness.destroy(allocator);
    var credentials: mcp_platform.CredentialStore = .{ .io = std.testing.io, .runtime = &harness.runtime, .main_thread_id = std.Thread.getCurrentId() };
    var host: Effects = .{};
    var http_engine: @import("metawork_http_transport").Engine = undefined;
    http_engine.init(allocator, std.testing.io);
    defer http_engine.deinit();
    var composition: App = .{
        .env_map = undefined,
        .io = std.testing.io,
        .frontend_asset_root = "",
        .main_thread_id = std.Thread.getCurrentId(),
        .automation = undefined,
        .platform = undefined,
        .completion_transport = undefined,
        .control = &control,
        .mcp_management = mcp_management_coordinator.Coordinator.init(allocator, std.testing.io, control.mcpManagementPort(), agent_runtime.runtimePort(), &credentials, &authorizations, .{
            .context = &host,
            .request_dialog_fn = Effects.request,
            .open_url_fn = Effects.open,
            .now_unix_ms_fn = Effects.now,
            .notify_fn = Effects.notify,
        }, .{ .http_engine = &http_engine }),
        .mcp_oauth_refresh = mcp_oauth_coordinator.Coordinator.init(allocator, std.testing.io, &http_engine, .{
            .context = &host,
            .next_expiry_fn = Effects.next,
            .begin_refresh_fn = Effects.begin,
            .complete_refresh_fn = Effects.complete,
            .require_reauthorization_fn = Effects.reauth,
            .clear_operation_fn = Effects.oauthClear,
            .recover_operation_fn = Effects.oauthClear,
        }, &credentials, &authorizations, .{ .context = &host, .now_unix_ms_fn = Effects.now, .arm_fn = Effects.arm, .cancel_fn = Effects.cancel, .notify_fn = Effects.notify }),
    };
    defer composition.mcp_management.?.deinit();
    defer composition.mcp_oauth_refresh.?.deinit();
    fixture.fake_core.forceNextMcpApplyDisposition(fixture.wire.MCP_APPLY_REJECTED);
    try App.event(&composition, undefined, .effects_wake);
    try std.testing.expect(mcp.testing.refreshJob(product) == null);
    try std.testing.expect(composition.mcp_management.?.configuration_apply_job != null);
    try std.testing.expectEqual(@as(usize, 1), host.maintenances);
    try Effects.waitForApply(&composition);
    host.now_ms = 30_000;
    try App.event(&composition, undefined, .effects_wake);
    try std.testing.expectEqual(@as(usize, 2), host.maintenances);
    try std.testing.expectEqual(.saved, (try control.createMcpHttpServer(1, .{ .display_name = "Second", .url = "https://second.example.test/mcp" })).outcome);
    host.now_ms = 60_000;
    _ = composition.mcp_oauth_refresh.?.onTimer();
    try std.testing.expectEqual(@as(usize, 2), host.maintenances);
    fixture.fake_core.forceNextMcpApplyDisposition(fixture.wire.MCP_APPLY_REJECTED);
    try App.event(&composition, undefined, .effects_wake);
    try std.testing.expect(composition.mcp_management.?.configuration_apply_job != null);
    try std.testing.expectEqual(@as(usize, 2), host.maintenances);
    try Effects.waitForApply(&composition);
    try App.event(&composition, undefined, .effects_wake);
    try std.testing.expectEqual(@as(usize, 3), host.maintenances);
    try std.testing.expectEqual(.saved, (try control.createMcpHttpServer(2, .{ .display_name = "Third", .url = "https://third.example.test/mcp" })).outcome);
    host.loaded = true;
    host.now_ms = 90_000;
    fixture.fake_core.forceNextMcpApplyDisposition(fixture.wire.MCP_APPLY_REJECTED);
    try App.event(&composition, undefined, .effects_wake);
    try std.testing.expectEqual(@as(usize, 4), host.maintenances);
    try std.testing.expect(composition.mcp_management.?.configuration_apply_job != null);
    try Effects.waitForApply(&composition);
    // The rejected mapping shares a live slot whose failure has not been
    // consumed. It must not enter the candidate-only handoff or block apply.
    authorizations.deinit();
    authorizations = try mcp_platform.testing.pendingAuthorizations(allocator, std.testing.io);
    var empty_authorizations: mcp_platform.HttpAuthorizations = .{ .allocator = allocator };
    defer empty_authorizations.deinit();
    const rejected_job = composition.mcp_management.?.configuration_apply_job.?;
    rejected_job.authorizations.deinit();
    rejected_job.authorizations = try authorizations.compose(&empty_authorizations, &.{"server"}, null);
    _ = composition.mcp_management.?.drain();
    try std.testing.expectEqual(@as(usize, 0), authorizations.pending_slots.len);
    var unconsumed = try authorizations.snapshotRuntimeAuthFailures();
    defer unconsumed.deinit();
    try std.testing.expectEqual(@as(usize, 1), unconsumed.values.len);
    composition.mcp_management.?.control.inspect_fn = Effects.waiting;
    composition.mcp_management.?.control.prepare_apply_fn = Effects.noStep;
    try std.testing.expectEqual(.started, try composition.mcp_management.?.applyConfiguration(.retry_all));
}

test "SDK consumption writes both startup logs before a Renderer or peer exists" {
    const io = std.testing.io;
    var language_buffer: [logging.LanguageTag.max_bytes + 1]u8 = undefined;
    const expected = logging.systemLanguage(&language_buffer).bytes();
    try std.testing.expect(!std.mem.eql(u8, expected, "invalid"));
    inline for (.{ .ui, .execution }) |role| {
        var filename: [32]u8 = undefined;
        const name = try logging.testing.currentFilename(role, &filename);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
        defer std.testing.allocator.free(path);
        logging.install(role, .{ .directory = path, .session = logging.newSession(io) });
        defer logging.close(logging.deadline(io, 1000));
        const until = logging.deadline(io, 2000);
        var buf: [8192]u8 = undefined;
        while (true) {
            const bytes = tmp.dir.readFile(io, name, &buf) catch |err| switch (err) {
                error.FileNotFound => "",
                else => return err,
            };
            var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
            if (lines.next()) |first| {
                if (lines.next()) |second| {
                    const header = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, first, .{});
                    defer header.deinit();
                    try std.testing.expectEqualStrings("log.header", header.value.object.get("event").?.string);
                    try std.testing.expectEqualStrings(expected, header.value.object.get("fields").?.object.get("ui_language").?.string);
                    try std.testing.expect(std.mem.indexOf(u8, second, "\"app.started\"") != null);
                    break;
                }
            }
            if (std.Io.Clock.Timestamp.now(io, .awake).compare(.gte, until)) return error.LogNotWritten;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
}

test "SDK consumption flushes tray quit and leaves no unclean exit report when the runner never returns" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try tmp.dir.createDir(io, fault.directory_name, .default_dir);
    var report: app_single_instance.LaunchReport = .{};
    var coordinator: app_single_instance.Coordinator = undefined;
    try std.testing.expectEqual(.primary, try coordinator.init(io, std.testing.allocator, .{ .vector = &.{} }, path, "quit-test", false, true, &report));
    defer coordinator.deinit();
    const options: fault.Options = .{ .role = .ui, .data_root = path, .identity = fault_identity };
    try std.testing.expect(fault.adoptInstanceMarker(coordinator.leaseFile(), options) == null);
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    _ = try harness.runtime.createWindow(.{ .id = 1, .label = "main", .source = .html("") });
    var composition: App = .{
        .env_map = undefined,
        .io = io,
        .frontend_asset_root = "",
        .main_thread_id = std.Thread.getCurrentId(),
        .automation = undefined,
        .platform = .{ .io = io, .main_thread_id = std.Thread.getCurrentId(), .native_runtime = &harness.runtime },
        .single_instance = &coordinator,
        .completion_transport = undefined,
    };
    // Model a slow final write. Reading immediately after stop distinguishes
    // a completed exit record from one merely submitted to the worker.
    const SlowExit = struct {
        fn write(ctx: ?*anyopaque, file: std.Io.File, prefix: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            for (data) |part| {
                if (std.mem.indexOf(u8, part, "\"event\":\"app.exited\"") != null)
                    try std.testing.io.sleep(.fromMilliseconds(200), .awake);
            }
            return std.testing.io.vtable.fileWritePositional(ctx, file, prefix, data, splat, offset);
        }
    };
    var vtable = io.vtable.*;
    vtable.fileWritePositional = SlowExit.write;
    logging.testing.installWithIo(.{ .userdata = io.userdata, .vtable = &vtable }, .ui, .{ .directory = path, .session = logging.newSession(io) });
    defer logging.close(logging.deadline(io, 1000));
    try composition.instanceHandoff();
    const callbacks: native_sdk.App = .{ .name = "quit-log", .context = &composition, .event_fn = App.event, .stop_fn = App.stop };
    try App.event(&composition, &harness.runtime, .{ .lifecycle = .start });
    try harness.runtime.dispatchCommand(callbacks, .{ .source = .tray, .name = "metawork.tray.quit", .tray_item_id = app_window.tray_quit_id });
    try App.event(&composition, &harness.runtime, .{ .window_closed = .{ .window_id = 1, .label = "main" } });
    try harness.runtime.dispatchPlatformEvent(callbacks, .app_shutdown);
    var buf: [32 * 1024]u8 = undefined;
    const bytes = tmp.dir.readFile(io, "ui.log", &buf) catch |err| switch (err) {
        error.FileNotFound => return error.ExitRecordMissingAfterStop,
        else => return err,
    };
    if (std.mem.indexOf(u8, bytes, "\"event\":\"app.exited\"") == null) return error.ExitRecordMissingAfterStop;
    try std.testing.expectEqual(1, std.mem.count(u8, bytes, "app.window_closed"));
    for ([_][]const u8{ "app.instance_handoff", "app.tray_command", "app.window_created", "app.window_closed", "app.shutdown_received", "app.exited" }) |event|
        try std.testing.expect(std.mem.indexOf(u8, bytes, event) != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"reason\":\"user_quit\"") != null);

    // End the session before run() can clear the marker. The next owner
    // still needs its identity in case a teardown fault was captured.
    coordinator.deinit();
    try std.testing.expectEqual(.primary, try coordinator.init(io, std.testing.allocator, .{ .vector = &.{} }, path, "quit-test", false, true, &report));
    const marker = fault.adoptInstanceMarker(coordinator.leaseFile(), options) orelse return error.MissingMarkerAfterStop;
    var summary_storage: [4096]u8 = undefined;
    var records: log.testing.Records = .{};
    const summary = reportPreviousExit(io, path, .{ .marker = marker, .record = null }, &summary_storage, records.sink());
    try std.testing.expectEqual(0, records.count);
    try std.testing.expectEqualStrings("", summary);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, fault.directory_name ++ "/" ++ fault.report_file_name, .{}));
}

fn officeSkillFailureOrigin(failure: anyerror) log.Origin {
    return if (std.mem.startsWith(u8, @errorName(failure), "SkillArchive")) .internal else .unknown;
}

test "startup classifies Office Skill failures" {
    for ([_]anyerror{ error.SkillArchiveCorrupt, error.SkillArchiveBudget, error.SkillArchivePath }) |err|
        try std.testing.expectEqual(log.Origin.internal, officeSkillFailureOrigin(err));
    for ([_]anyerror{ error.AccessDenied, error.OutOfMemory }) |err|
        try std.testing.expectEqual(log.Origin.unknown, officeSkillFailureOrigin(err));
}

test "startup reports an unclean previous exit without disclosing the report" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &root);
    var records: log.testing.Records = .{};
    const marker: fault.Marker = .{ .pid = 12, .started_at_unix_ms = 1, .role = .ui, .artifact_kind = .development, .version_storage = @splat(0) };
    var buffer: [4096]u8 = undefined;
    const summary = reportPreviousExit(std.testing.io, root[0..n], .{ .marker = marker, .record = null }, &buffer, records.sink());
    try std.testing.expect(summary.len > 0);
    try records.expect(0, .@"app.previous_exit_unclean", .warn, .{ .fault = false, .report_bytes = summary.len, .origin = "unknown" });
}

test "Renderer error reports before connect reach ui.log with bounded repeats and private fields" {
    const Host = struct {
        var now_ns: u64 = 0;
        var timer_id: u64 = 0;
        fn now(_: ?*anyopaque) u64 {
            return now_ns;
        }
        fn timer(_: ?*anyopaque, id: u64, interval: u64, repeats: bool) !void {
            try std.testing.expectEqual(std.time.ns_per_min, interval);
            try std.testing.expect(!repeats);
            timer_id = id;
        }
        fn cancel(_: ?*anyopaque, _: u64) !void {}
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    logging.install(.ui, .{ .directory = path, .session = logging.newSession(io) });
    defer logging.close(logging.deadline(io, 2000));
    var platform = app_platform.Adapter.init(io, std.Thread.getCurrentId());
    var port = platform.dispatcherPlatform();
    port.now_fn = Host.now;
    port.start_timer_fn = Host.timer;
    port.cancel_timer_fn = Host.cancel;
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    try product_control.TestSupport.maximumSmallFixture(control);
    defer control.deinit();
    var dispatcher = try bridge_api.Dispatcher.init(std.testing.allocator, control, undefined, undefined, port, .{}, 1);
    defer dispatcher.deinit();
    dispatcher.log_sink = logging.sink();
    const native = dispatcher.register(bridge_api.policy.product(.release));
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 1 };
    var response: [4096]u8 = undefined;
    const prefix = "{\"id\":\"1\",\"command\":\"metawork.renderer.reportError\",\"payload\":";
    const first = prefix ++ @embedFile("bridge/renderer_error.fixture") ++ "}";
    for (0..100) |_| {
        try std.testing.expect(std.mem.indexOf(u8, native.dispatch(first, source, &response), "\"ok\":true") != null);
    }
    var bad_window = source;
    bad_window.window_id += 1;
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(first, bad_window, &response), "handler_failed") != null);
    const unsafe = prefix ++ "{\"kind\":\"error\",\"name\":\"SyntaxError\",\"message\":\"private-log-sentinel\",\"messageBytes\":20,\"location\":null}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(unsafe, source, &response), "handler_failed") != null);
    for (0..22) |line| {
        var buf: [512]u8 = undefined;
        const request = try std.fmt.bufPrint(&buf, "{s}{{\"kind\":\"render\",\"name\":\"TypeError\",\"message\":null,\"messageBytes\":10,\"location\":{{\"file\":\"main\",\"line\":{d},\"column\":1}}}}}}", .{ prefix, line });
        try std.testing.expect(std.mem.indexOf(u8, native.dispatch(request, source, &response), "\"ok\":true") != null);
    }
    // The worker can already write every first occurrence while the Bridge
    // window is open. No timer or orderly shutdown has happened.
    _ = logging.flush(logging.deadline(io, 2000));
    var early: [16 * 1024]u8 = undefined;
    const early_log = try tmp.dir.readFile(io, "ui.log", &early);
    try std.testing.expectEqual(20, std.mem.count(u8, early_log, "\"event\":\"renderer.error\""));
    Host.now_ns += std.time.ns_per_min;
    try std.testing.expect(!dispatcher.onTimer(Host.timer_id));
    const owned = prefix ++ "{\"kind\":\"unhandledrejection\",\"name\":\"BridgeCommandTimeoutError\",\"message\":\"" ++ "a" ** 511 ++ "\",\"messageBytes\":514,\"location\":null}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(owned, source, &response), "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(owned, source, &response), "\"ok\":true") != null);
    dispatcher.stopIngress();
    _ = logging.flush(logging.deadline(io, 2000));
    try scanBridgeLogs(path, "--renderer");
}

fn scanBridgeLogs(path: []const u8, mode: []const u8) !void {
    const io = std.testing.io;
    var language_buffer: [logging.LanguageTag.max_bytes + 1]u8 = undefined;
    const scan = try std.process.run(std.testing.allocator, io, .{
        .argv = &.{ "node", "tests/fixtures/scan_runtime_logs.mjs", path, logging.systemLanguage(&language_buffer).bytes(), mode },
        .timeout = .{ .deadline = logging.deadline(io, 30_000) },
    });
    defer std.testing.allocator.free(scan.stdout);
    defer std.testing.allocator.free(scan.stderr);
    if (scan.term != .exited or scan.term.exited != 0) {
        std.debug.print("{s}", .{scan.stderr});
        return error.BridgeLogScanFailed;
    }
}

test "Bridge diagnostics record connection outcomes and Host failures through registered commands" {
    const Host = struct {
        expected: []const u8,
        var fail_wake = false;
        fn wake(_: ?*anyopaque) !void {
            if (fail_wake) return error.InjectedWakeFailure;
        }
        fn scheduleNow(_: ?*anyopaque) ?u64 {
            return 1000;
        }
        fn open(_: ?*anyopaque, _: []const u8) bridge_api.DirectoryOpenResult {
            return .{ .system_open_failed = error.InjectedOpenFailure };
        }
        fn denyDialog(_: ?*anyopaque, _: u64, _: u64, _: product_control.NativeDialog.Options, _: *const product_control.NativeDialog.Completion) !u64 {
            return error.AccessDenied;
        }
        fn respond(ctx: *anyopaque, _: native_sdk.bridge.Source, response: []const u8) !void {
            const host: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expect(std.mem.indexOf(u8, response, "\"code\":\"handler_failed\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, response, host.expected) != null);
            host.expected = "";
        }
        fn request(native: native_sdk.BridgeDispatcher, comptime command: []const u8, comptime payload: []const u8, expected: []const u8) !void {
            var output: [4096]u8 = undefined;
            const response = native.dispatch("{\"id\":\"1\",\"command\":\"" ++ command ++ "\",\"payload\":" ++ payload ++ "}", .{ .origin = "zero://app", .window_id = 1 }, &output);
            if (std.mem.indexOf(u8, response, expected) == null) {
                std.debug.print("unexpected {s} response: {s}\n", .{ command, response });
                return error.UnexpectedBridgeResponse;
            }
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    logging.install(.ui, .{ .directory = path, .session = logging.newSession(io) });
    defer logging.close(logging.deadline(io, 2000));
    var platform = app_platform.Adapter.init(io, std.Thread.getCurrentId());
    var port = platform.dispatcherPlatform();
    port.wake_fn = Host.wake;
    port.open_directory_fn = Host.open;
    port.request_dialog_fn = Host.denyDialog;
    const control = try std.testing.allocator.create(product_control.Runtime);
    defer std.testing.allocator.destroy(control);
    control.* = try product_control.TestSupport.viewFixture();
    defer control.deinit();
    control.schedule.timer = .{ .enabled = true, .now_unix_seconds = Host.scheduleNow };
    const schedule_id = try control.schedule.store.create(.{
        .title = "Scheduled run",
        .binding = .{ .model_ref = .{ .source_id = "metask", .model_id = "fixture-model" }, .source_generation = 1, .protocol = .openai_chat_completions },
        .permission_profile = .approval_required,
        .input = "Inspect",
        .recurrence = .{ .interval = .{ .start_at_unix_seconds = 2000, .every_seconds = 3600 } },
    }, 1000);
    try std.testing.expectEqual(1, schedule_id);
    const schedule = control.schedule.store.find(schedule_id).?;
    const active_task = product_control.TestSupport.taskSlots(control)[0].?.durable.id;
    try std.testing.expect(control.task_runtime.taskHasActiveOperation(active_task));
    try control.schedule.store.claim(schedule, 1000, 1000, .manual);
    try control.schedule.store.finalizeClaimSubmitted(schedule, 1000, .manual, active_task);
    var dispatcher = try bridge_api.Dispatcher.init(std.testing.allocator, control, undefined, undefined, port, .{}, 1);
    defer dispatcher.deinit();
    dispatcher.log_sink = logging.sink();
    const native = dispatcher.register(bridge_api.policy.product(.release));
    const commands = bridge_api.commands;
    try Host.request(native, commands.connect, "{\"contractId\":\"private-log-sentinel\",\"contractRevision\":1}", "identity_mismatch");
    try Host.request(native, commands.connect, "{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":0}", "revision_mismatch");
    const valid = "{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}";
    try Host.request(native, commands.connect, valid, "\"generation\":\"1\"");
    try Host.request(native, commands.connect, valid, "\"generation\":\"2\"");
    {
        var failures: product_control.TestSupport.RunLog = .{ .only = .@"bridge.command_failed" };
        dispatcher.log_sink = failures.sink();
        defer dispatcher.log_sink = logging.sink();
        try Host.request(native, "metawork.scheduledTasks.runNow", "{\"scheduledTaskId\":\"1\",\"expectedEpoch\":\"1\"}", "\"message\":\"TaskBusy\"");
        try std.testing.expectEqual(0, failures.count);
        try Host.request(native, "metawork.scheduledTasks.runNow", "{\"scheduledTaskId\":\"x\",\"expectedEpoch\":\"1\"}", "\"message\":\"InvalidBridgeId\"");
        try std.testing.expectEqual(1, failures.count);
        try failures.expect(0, .@"bridge.command_failed", .@"error", .{
            .origin = "internal",
            .command = "metawork.scheduledTasks.runNow",
            .@"error" = "InvalidBridgeId",
        });
    }
    try Host.request(native, "private-log-sentinel", "{}", "\"ok\":false");
    try Host.request(native, "metawork.workspaces.open", "{\"workspaceId\":\"0\",\"expectedWorkspaceEpoch\":\"1\"}", "handler_failed");
    try Host.request(native, "metawork.workspaces.open", "{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"7\"}", "workspace_unavailable");
    try Host.request(native, "metawork.workspaces.open", "{\"workspaceId\":\"1\",\"expectedWorkspaceEpoch\":\"1\"}", "system_open_failed");
    var host = Host{ .expected = "Feedback was not sent" };
    const submit = native.async_registry.find("metawork.feedback.submit").?;
    const source: native_sdk.bridge.Source = .{ .origin = "zero://app", .window_id = 1 };
    try submit.invoke_fn(submit.context, .{ .request = .{ .id = "1", .command = submit.name, .payload = "{\"private-log-sentinel\":true}" }, .source = source }, .{ .context = &host, .source = source, .respond_fn = Host.respond });
    try std.testing.expectEqualStrings("", host.expected);
    {
        var records: log.testing.Records = .{};
        dispatcher.log_sink = records.sink();
        defer dispatcher.log_sink = logging.sink();
        var app: App = undefined;
        // No settings store: any automatic report is refused.
        app.settings = null;
        app.feedback = .{
            .allocator = std.testing.allocator,
            .io = io,
            .transport = undefined,
            .environment = undefined,
            .credentials = null,
            .log_sink = records.sink(),
            .host = .{ .context = port.context, .wake_fn = port.wake_fn, .start_timer_fn = port.start_timer_fn, .cancel_timer_fn = port.cancel_timer_fn, .request_dialog_fn = port.request_dialog_fn, .cancel_dialog_fn = port.cancel_dialog_fn, .on_main_thread_fn = port.on_main_thread_fn },
            .consent = .{ .context = &app, .allowed_fn = App.automaticReportsAllowed },
        };
        dispatcher.setFeedbackHost(.{ .context = &app, .submit_fn = App.submitFeedback, .stage_fn = App.stageFeedback, .describe_fn = App.describeFeedback });
        defer dispatcher.setFeedbackHost(null);
        const prefix = "{\"generation\":\"2\",\"requestId\":\"1\",\"kind\":\"bug\",\"description\":\"x\",\"delivery\":\"";
        const key = "11111111-2222-4333-8444-555555555555";
        for ([_]struct { id: []const u8, payload: []const u8, event: log.Event }{
            .{ .id = "x" ** 129, .payload = prefix ++ "upload\",\"key\":\"" ++ key ++ "\"}", .event = .@"feedback.upload_finished" },
            .{ .id = "2", .payload = prefix ++ "archive\",\"key\":\"invalid\"}", .event = .@"feedback.archive_finished" },
            .{ .id = "3", .payload = prefix ++ "upload\",\"key\":\"" ++ key ++ "\",\"transcriptBytes\":\"1\"}", .event = .@"feedback.upload_finished" },
            .{ .id = "4", .payload = prefix ++ "archive\",\"key\":\"" ++ key ++ "\",\"crash\":true}", .event = .@"feedback.archive_finished" },
        }, 0..) |case, index| {
            host.expected = "Feedback was not sent";
            try submit.invoke_fn(submit.context, .{ .request = .{ .id = case.id, .command = submit.name, .payload = case.payload }, .source = source }, .{ .context = &host, .source = source, .respond_fn = Host.respond });
            try std.testing.expectEqualStrings("", host.expected);
            try std.testing.expectEqual(index + 1, records.count);
            try records.expect(index, case.event, .@"error", .{ .origin = "internal", .reason = "invalid_request", .outcome = "rejected" });
        }
    }
    host.expected = "AccessDenied";
    const choose = native.async_registry.find("metawork.workspaces.choose").?;
    try choose.invoke_fn(choose.context, .{ .request = .{ .id = "2", .command = choose.name, .payload = "{}" }, .source = source }, .{ .context = &host, .source = source, .respond_fn = Host.respond });
    try std.testing.expectEqualStrings("", host.expected);
    Host.fail_wake = true;
    defer Host.fail_wake = false;
    try Host.request(native, commands.rename_task, "{\"taskId\":\"3\",\"title\":\"private-log-sentinel\"}", "\"renamed\":true");
    try Host.request(native, commands.disconnect, "{\"generation\":\"2\"}", "\"detached\":true");
    dispatcher.stopIngress();
    try Host.request(native, "metawork.scheduledTasks.runNow", "{}", "\"message\":\"BridgeStopping\"");
    _ = logging.flush(logging.deadline(io, 2000));
    try scanBridgeLogs(path, "--bridge");
}

test "SDK consumption app activation restores the main window only on macOS" {
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    const runtime = &harness.runtime;
    const id = app_window.main_window_id;
    _ = try runtime.createWindow(.{ .id = id, .label = "main", .source = .html("") });
    var composition: App = .{
        .env_map = undefined,
        .io = std.testing.io,
        .frontend_asset_root = "",
        .main_thread_id = std.Thread.getCurrentId(),
        .automation = undefined,
        .platform = .{ .io = std.testing.io, .main_thread_id = std.Thread.getCurrentId(), .native_runtime = runtime },
        .completion_transport = undefined,
    };
    const app = composition.app();
    try runtime.hideWindow(id);
    try runtime.dispatchPlatformEvent(app, .app_deactivated);
    try runtime.dispatchPlatformEvent(app, .app_activated);
    var windows: [1]native_sdk.WindowInfo = undefined;
    const current = runtime.listWindows(&windows);
    try std.testing.expectEqual(@as(usize, 1), current.len);
    try std.testing.expect(current[0].open);
    if (builtin.os.tag == .macos) {
        // A browser handoff activates the existing process on macOS.
        try std.testing.expect(!current[0].hidden);
        return;
    }

    // Opening the tray menu can activate the process before any item is chosen.
    try std.testing.expect(current[0].hidden);
    try runtime.dispatchCommand(app, .{ .source = .tray, .name = "metawork.tray.open", .tray_item_id = app_window.tray_open_id });
    const opened = runtime.listWindows(&windows)[0];
    try std.testing.expect(!opened.hidden and opened.focused);

    // An activation during a taskbar transition must not undo minimize.
    try runtime.minimizeWindow(id);
    try runtime.dispatchPlatformEvent(app, .app_deactivated);
    try runtime.dispatchPlatformEvent(app, .app_activated);
    try std.testing.expect(harness.null_platform.window_minimized[0]);
}

test "single-instance switch restores a hidden window and Later allows another prompt" {
    const io = std.testing.io;
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    const app: native_sdk.App = .{ .context = harness, .name = "switch", .source = native_sdk.WebViewSource.html("") };
    try harness.runtime.dispatchPlatformEvent(app, .app_start);
    harness.null_platform.useAsyncDialogs(&harness.runtime.options.platform.services);
    var host: App = .{ .io = io, .main_thread_id = std.Thread.getCurrentId(), .env_map = undefined, .frontend_asset_root = "", .automation = undefined, .completion_transport = undefined, .platform = app_platform.Adapter.init(io, std.Thread.getCurrentId()) };
    host.platform.native_runtime = &harness.runtime;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "target", .{ .read = true });
    defer file.close(io);
    var target: app_single_instance.Target = .{ .path_len = 1, .version_len = 1, .commit = @splat('2'), .stat = try file.stat(io) };
    target.version_bytes[0] = '2';
    target.path_bytes[0] = 'x';
    try harness.runtime.hideWindow(app_window.main_window_id);
    try std.testing.expectEqual(.switch_prompted, host.presentSwitch(target));
    var windows: [1]native_sdk.WindowInfo = undefined;
    try std.testing.expect(!harness.runtime.listWindows(&windows)[0].hidden);
    try std.testing.expectEqual(.switch_prompted, host.presentSwitch(target));
    var other = target;
    other.commit[0] = '3';
    try std.testing.expectEqual(.busy, host.presentSwitch(other));
    try std.testing.expectEqual(1, harness.runtime.pendingDialogCount());
    try harness.null_platform.finishDialog(1, .selected, "", .secondary);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    try std.testing.expect(host.switch_target == null);
    host.switch_target = target;
    host.confirmSwitch(&harness.runtime, false, 2);
    try std.testing.expectEqual(1, harness.runtime.pendingDialogCount());
    try harness.null_platform.finishDialog(2, .cancelled, "", .secondary);
    while (harness.null_platform.takeWake()) |event| try harness.runtime.dispatchPlatformEvent(app, event);
    try std.testing.expect(host.switch_target == null and !host.switch_quitting);
    try std.testing.expectEqual(.switch_prompted, host.presentSwitch(other));
    var request: app_single_instance.Request = undefined;
    request.launch = .{ .path = "", .build = .{ .kind = .distribution, .commit = "3" ** 40 }, .interactive = false };
    try std.testing.expectEqual(.interaction_required, host.handleInstanceRequest(request));
}

test "single-instance secondary file contains only header and legacy result" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var report: app_single_instance.LaunchReport = .{ .result = .legacy_unsupported, .stage = .reply, .attempts = 1, .failure = .legacy, .reply_len = 12 };
    @memcpy(report.reply_storage[0..12], "MWACK001\x01\x00\x03\x00");
    logSecondary(io, .{ .directory = path, .session = @splat(1) }, &report, error.ActivationFailed);
    var name_buffer: [32]u8 = undefined;
    const filename = try logging.testing.currentFilename(.launch, &name_buffer);
    const bytes = try tmp.dir.readFileAlloc(io, filename, std.testing.allocator, .limited(8192));
    defer std.testing.allocator.free(bytes);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    const header = lines.next().?;
    try std.testing.expect(std.mem.indexOf(u8, header, "\"event\":\"log.header\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"build_commit\":") != null);
    const result = lines.next().?;
    for ([_][]const u8{ "\"event\":\"app.launch_result\"", "\"peer_protocol\":1", "\"peer_reply\":\"incompatible\"", "\"peer_version\":null", "\"peer_commit\":null", "\"peer_build_type\":null" }) |field|
        try std.testing.expect(std.mem.indexOf(u8, result, field) != null);
    try std.testing.expect(lines.next() == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "ui.log", .{}));
}

test "SDK consumption WebView recovery owns the interval, delayed prompt and user choices" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const harness = try native_sdk.TestHarness().create(allocator, .{});
    defer harness.destroy(allocator);
    const runtime = &harness.runtime;
    _ = try runtime.createWindow(.{ .id = 1, .label = "main", .source = .html("") });
    harness.null_platform.useAsyncDialogs(&runtime.options.platform.services);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var host: App = .{ .io = io, .main_thread_id = std.Thread.getCurrentId(), .env_map = &env, .frontend_asset_root = "dist", .automation = undefined, .completion_transport = undefined, .platform = app_platform.Adapter.init(io, std.Thread.getCurrentId()) };
    host.platform.native_runtime = runtime;
    const app = host.app();
    try std.testing.expect(app.handles_webview_process_gone);
    const Spy = struct {
        var loads: usize = 0;
        var fail = false;
        fn load(_: ?*anyopaque, _: u64, _: native_sdk.WebViewSource) anyerror!void {
            loads += 1;
            if (fail) return error.AccessDenied;
        }
    };
    Spy.loads = 0;
    Spy.fail = false;
    runtime.options.platform.services.load_window_webview_fn = Spy.load;
    const ns = std.time.ns_per_s;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(path);
    logging.install(.ui, .{ .directory = path, .session = logging.newSession(io) });
    defer logging.close(logging.deadline(io, 1000));

    try App.event(&host, runtime, .{ .webview_process_gone = .{ .window_id = 1, .label = "child", .process = .content, .reason = .unknown, .timestamp_ns = 0 } });
    try std.testing.expectEqual(0, Spy.loads);
    try runtime.hideWindow(1);
    try runtime.dispatchPlatformEvent(app, harness.null_platform.webViewProcessGone(1, "main", 0));
    try std.testing.expectEqual(1, Spy.loads);
    try runtime.dispatchPlatformEvent(app, harness.null_platform.webViewProcessGone(1, "main", 20 * ns));
    try std.testing.expect(host.recovery_pending and host.recovery_dialog == null);
    try std.testing.expectEqual(@as(?u64, 0), host.last_auto_reload_ns);
    var windows: [1]native_sdk.WindowInfo = undefined;
    try std.testing.expect(runtime.listWindows(&windows)[0].hidden);
    try runtime.dispatchCommand(app, .{ .source = .tray, .name = "metawork.tray.open", .tray_item_id = app_window.tray_open_id });
    const first = host.recovery_dialog.?;
    try App.event(&host, runtime, .{ .lifecycle = .activate });
    try std.testing.expectEqual(first, host.recovery_dialog.?);
    try std.testing.expectEqual(1, runtime.pendingDialogCount());
    try harness.null_platform.finishDialog(first, .cancelled, "", .primary);
    runtime.adoptDialogResults();
    try std.testing.expect(host.recovery_pending and host.recovery_dialog == null);
    try App.event(&host, runtime, .{ .lifecycle = .activate });
    const second = host.recovery_dialog.?;
    try std.testing.expect(first != second);
    try runtime.dispatchPlatformEvent(app, harness.null_platform.webViewProcessGone(1, "main", 45 * ns));
    runtime.adoptDialogResults();
    try std.testing.expect(!host.recovery_pending and host.recovery_dialog == null);
    try std.testing.expectEqual(2, Spy.loads);
    try runtime.dispatchPlatformEvent(app, harness.null_platform.webViewProcessGone(1, "main", 75 * ns));
    try std.testing.expectEqual(3, Spy.loads);
    try runtime.dispatchPlatformEvent(app, .{ .webview_process_gone = .{ .window_id = 1, .label = "main", .process = .browser, .reason = .launch_failed, .platform_code = -42, .timestamp_ns = 76 * ns } });
    try std.testing.expectEqual(3, Spy.loads);
    try harness.null_platform.finishDialog(host.recovery_dialog.?, .failed, "", .primary);
    runtime.adoptDialogResults();
    try std.testing.expect(host.recovery_pending);
    try host.instanceHandoff();
    try harness.null_platform.finishDialog(host.recovery_dialog.?, .selected, "", .primary);
    runtime.adoptDialogResults();
    try std.testing.expect(host.last_auto_reload_ns == null and !host.recovery_pending);
    try std.testing.expectEqual(4, Spy.loads);
    Spy.fail = true;
    try runtime.dispatchPlatformEvent(app, harness.null_platform.webViewProcessGone(1, "main", 77 * ns));
    try std.testing.expectEqual(5, Spy.loads);
    try harness.null_platform.finishDialog(host.recovery_dialog.?, .selected, "", .primary);
    runtime.adoptDialogResults();
    try std.testing.expectEqual(6, Spy.loads);
    try std.testing.expect(host.recovery_pending);
    // Other native UI owns the parent. Opening while busy must not queue another dialog.
    const other = try runtime.requestMessageDialog(.{ .title = "Other", .message = "Other" }, 1, .{ .context = &host, .on_result = App.dismissSwitchError });
    try host.instanceHandoff();
    try std.testing.expect(host.recovery_dialog == null);
    try std.testing.expectEqual(1, runtime.pendingDialogCount());
    try harness.null_platform.finishDialog(other, .cancelled, "", .primary);
    runtime.adoptDialogResults();

    // Reject request admission itself, before a dialog ID is allocated.
    const original_allocator = runtime.owned_allocator;
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    runtime.owned_allocator = failing.allocator();
    host.promptRecovery(runtime);
    runtime.owned_allocator = original_allocator;
    try std.testing.expect(host.recovery_pending and host.recovery_dialog == null);
    // Force an error preparing the request. The next open can try again.
    const services = &runtime.options.platform.services;
    const cancel = services.cancel_dialog_fn;
    services.cancel_dialog_fn = null;
    host.promptRecovery(runtime);
    try std.testing.expect(host.recovery_pending and host.recovery_dialog == null);
    services.cancel_dialog_fn = cancel;
    const focus = services.focus_window_fn;
    services.focus_window_fn = null;
    host.promptRecovery(runtime);
    try std.testing.expect(host.recovery_pending and host.recovery_dialog == null);
    services.focus_window_fn = focus;
    try App.event(&host, runtime, .{ .command = .{ .source = .notification, .name = "metawork.schedule.open.1", .window_id = 1 } });
    try std.testing.expect(host.recovery_dialog != null);
    try harness.null_platform.finishDialog(host.recovery_dialog.?, .selected, "", .secondary);
    runtime.adoptDialogResults();
    try std.testing.expectEqual(.user_quit, host.exit_reason);
    try std.testing.expectEqual(0, harness.null_platform.webview_reload_count);

    _ = logging.flush(logging.deadline(io, 2000));
    const bytes = try tmp.dir.readFileAlloc(io, "ui.log", allocator, .limited(64 * 1024));
    defer allocator.free(bytes);
    try std.testing.expectEqual(6, std.mem.count(u8, bytes, "\"event\":\"app.webview_process_gone\""));
    const rows: []const []const []const u8 = &.{
        &.{ "app.webview_process_gone", "warn", "reload_requested", "\"since_last_auto_ms\":null", "\"platform_code\":null", "\"origin\":\"unknown\"" },
        &.{ "app.webview_process_gone", "error", "gave_up", "\"since_last_auto_ms\":20000", "\"process\":\"content\"", "\"reason\":\"unknown\"" },
        &.{ "app.webview_process_gone", "error", "gave_up", "launch_failed", "\"platform_code\":-42", "\"origin\":\"environment\"" },
        &.{ "app.webview_process_gone", "error", "reload_failed", "AccessDenied", "environment" },
        &.{ "app.webview_recovery_dialog", "info", "hidden" },
        &.{ "app.webview_recovery_dialog", "info", "busy" },
        &.{ "app.webview_recovery_dialog", "warn", "unsupported", "environment" },
        &.{ "app.webview_recovery_dialog", "warn", "request_failed", "OutOfMemory", "environment" },
        &.{ "app.webview_recovery_dialog", "info", "dismissed", "unknown" },
        &.{ "app.webview_recovery_dialog", "info", "superseded", "request_id" },
        &.{ "app.webview_recovery_dialog", "warn", "failed", "unknown" },
        &.{ "app.webview_recovery_dialog", "warn", "request_failed", "UnsupportedService" },
        &.{ "app.webview_recovery_dialog", "info", "\"result\":\"reload\"", "user" },
        &.{ "app.webview_recovery_dialog", "info", "\"result\":\"quit\"", "user" },
        &.{ "app.webview_manual_reload", "info", "dialog", "reload_requested", "user" },
        &.{ "app.webview_manual_reload", "error", "dialog", "reload_failed", "environment" },
    };
    for (rows) |fields| {
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer parsed.deinit();
            if (!std.mem.eql(u8, parsed.value.object.get("event").?.string, fields[0]) or
                !std.mem.eql(u8, parsed.value.object.get("level").?.string, fields[1])) continue;
            for (fields[2..]) |field| {
                if (!std.mem.containsAtLeast(u8, line, 1, field)) break;
            } else break;
        } else {
            std.debug.print("missing recovery log with {s} / {s} / {s}\n", .{ fields[0], fields[1], fields[2] });
            return error.MissingRecoveryLog;
        }
    }
}

test "SDK consumption WebView recovery re-prompts once a busy dialog settles" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const harness = try native_sdk.TestHarness().create(allocator, .{});
    defer harness.destroy(allocator);
    const runtime = &harness.runtime;
    _ = try runtime.createWindow(.{ .id = 1, .label = "main", .source = .html("") });
    harness.null_platform.useAsyncDialogs(&runtime.options.platform.services);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var host: App = .{ .io = io, .main_thread_id = std.Thread.getCurrentId(), .env_map = &env, .frontend_asset_root = "dist", .automation = undefined, .completion_transport = undefined, .platform = app_platform.Adapter.init(io, std.Thread.getCurrentId()) };
    host.platform.native_runtime = runtime;
    const app = host.app();
    const Spy = struct {
        var fail = false;
        fn load(_: ?*anyopaque, _: u64, _: native_sdk.WebViewSource) anyerror!void {
            if (fail) return error.AccessDenied;
        }
    };
    Spy.fail = false;
    runtime.options.platform.services.load_window_webview_fn = Spy.load;
    const ns = std.time.ns_per_s;

    // A second loss inside the interval shows the recovery dialog.
    try runtime.dispatchPlatformEvent(app, harness.null_platform.webViewProcessGone(1, "main", 0));
    try runtime.dispatchPlatformEvent(app, harness.null_platform.webViewProcessGone(1, "main", 20 * ns));
    try std.testing.expect(host.recovery_dialog != null);
    const cancelled = host.recovery_dialog.?;
    // A later loss may reload again, so MetaWork cancels its dialog; the
    // reload then fails at once. The SDK holds the cancelled request until
    // the platform's result is adopted on the next wake.
    Spy.fail = true;
    try runtime.dispatchPlatformEvent(app, harness.null_platform.webViewProcessGone(1, "main", 50 * ns));
    try std.testing.expectEqual(1, harness.null_platform.dialog_cancel_count);
    try std.testing.expect(host.recovery_pending and host.recovery_dialog == null);
    try std.testing.expect(host.recovery_deferred != null and host.recovery_deferred.? == .busy);
    try std.testing.expectEqual(1, runtime.pendingDialogCount());

    // The platform posts the cancellation's wake; the SDK adopts the result
    // and then dispatches `.effects_wake` to MetaWork.
    var wakes: usize = 0;
    while (harness.null_platform.takeWake()) |event| {
        wakes += 1;
        try runtime.dispatchPlatformEvent(app, event);
    }
    try std.testing.expect(wakes != 0);
    try std.testing.expect(host.recovery_dialog != null);
    const reprompted = host.recovery_dialog.?;
    try std.testing.expect(reprompted != cancelled);
    try std.testing.expect(host.recovery_pending and host.recovery_deferred == null);
    try std.testing.expectEqual(1, runtime.pendingDialogCount());
    try std.testing.expect(harness.null_platform.findPresentedDialog(reprompted) != null);

    // Reload is chosen but fails at once. The choice is still being
    // delivered, so the prompt waits as busy until the next wake.
    try harness.null_platform.finishDialog(reprompted, .selected, "", .primary);
    runtime.adoptDialogResults();
    try std.testing.expect(host.last_auto_reload_ns == null);
    try std.testing.expect(host.recovery_pending and host.recovery_dialog == null);
    try std.testing.expect(host.recovery_deferred != null and host.recovery_deferred.? == .busy);
    try std.testing.expectEqual(0, runtime.pendingDialogCount());
    wakes = 0;
    while (harness.null_platform.takeWake()) |event| {
        wakes += 1;
        try runtime.dispatchPlatformEvent(app, event);
    }
    try std.testing.expect(wakes != 0);
    try std.testing.expect(host.recovery_dialog != null);
    const after_reload = host.recovery_dialog.?;
    try std.testing.expect(after_reload != reprompted);
    try std.testing.expect(host.recovery_pending and host.recovery_deferred == null);
    try std.testing.expect(harness.null_platform.findPresentedDialog(after_reload) != null);
}

test "SDK consumption WebView loss revokes the connected generation once" {
    const allocator = std.testing.allocator;
    const h = try native_sdk.TestHarness().create(allocator, .{});
    defer h.destroy(allocator);
    _ = try h.runtime.createWindow(.{ .id = 1, .label = "main", .source = .html("") });
    var platform = app_platform.Adapter.init(std.testing.io, std.Thread.getCurrentId());
    try platform.start(&h.runtime);
    defer platform.stop(&h.runtime);
    const control = try allocator.create(product_control.Runtime);
    defer allocator.destroy(control);
    try product_control.TestSupport.filePreviewFixture(control, "/tmp/metawork-recovery-test");
    defer control.deinit();
    var dispatcher = try bridge_api.Dispatcher.init(allocator, control, undefined, undefined, platform.dispatcherPlatform(), .{}, 1);
    defer dispatcher.deinit();
    h.runtime.options.bridge = dispatcher.register(bridge_api.policy.product(.release));
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var host: App = .{ .io = std.testing.io, .main_thread_id = std.Thread.getCurrentId(), .env_map = &env, .frontend_asset_root = "dist", .automation = undefined, .completion_transport = undefined, .platform = platform, .dispatcher = &dispatcher };
    const app = host.app();
    const connect = "{\"id\":\"connect\",\"command\":\"metawork.events.connect\",\"payload\":{\"contractId\":\"metawork.renderer-bridge\",\"contractRevision\":1}}";
    const handshake: native_sdk.platform.Event = .{ .bridge_message = .{ .bytes = connect, .origin = "zero://app", .window_id = 1 } };
    try h.runtime.dispatchPlatformEvent(app, handshake);
    const old = dispatcher.productDelivery().connectedGeneration().?;
    try h.runtime.dispatchPlatformEvent(app, h.null_platform.webViewProcessGone(1, "main", 0));
    try std.testing.expect(dispatcher.connectedWindow() == null);
    try h.runtime.dispatchPlatformEvent(app, h.null_platform.webViewProcessGone(1, "main", 1));
    try std.testing.expect(dispatcher.connectedWindow() == null);
    try h.runtime.dispatchPlatformEvent(app, handshake);
    try std.testing.expect(dispatcher.productDelivery().connectedGeneration().? > old);
    host.promptRecovery(&h.runtime);
    try std.testing.expect(!host.recovery_pending and host.recovery_dialog == null);
}
