const std = @import("std");
const runner = @import("runner");
const native_sdk = @import("native_sdk");
const bridge_api = @import("metawork_bridge");
const agent = @import("metawork_agent");
const output_file = @import("app_output_file");
const file_preview = @import("product_control_file_preview");
const product_task = @import("metawork_product_task");
const product_workspace = @import("metawork_product_workspace");
const product_control = @import("metawork_product_control");
const control_ports = @import("metawork_product_control_ports");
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
const data_directories = @import("app/data_directories.zig");
const sensitive_places = @import("app/sensitive_places.zig");
const late_sharing = @import("app/late_sharing.zig");
const shared_sessions = @import("app/shared_sessions.zig");
const unmade_sessions = @import("app/unmade_sessions.zig");
const office_skill_root = @import("app/office_skill_root.zig");
const app_platform = @import("app/platform.zig");
const web_site = @import("app/web_site.zig");
const web_pages = @import("app/web_pages.zig");
const preview_resource = @import("app/preview_resource.zig");
const attachment_images = @import("app/attachment_images.zig");
const instance = @import("metawork_app_instance");
const instance_lease = @import("app/instance_lease.zig");
const exit_report = @import("app/exit_report.zig");
const login_session = @import("app/login_session.zig");
const startup_migration = @import("app/startup_migration.zig");

/// One-time startup migrations, in the order they run at each point of
/// startup (app/startup_migration.zig). The configuration files move between
/// the first two points, in every build (app/config_files.zig).
const startup_migrations = startupMigrationsFor(app_identity.artifact_kind);

fn startupMigrationsFor(comptime kind: app_identity.ArtifactKind) []const startup_migration.Migration {
    // Transition T3 (docs/transition-compatibility.md): only the release
    // build migrates. Development and automation builds keep their own
    // identities and never take over what 0.3.x left.
    return if (kind == .release) &.{
        @import("app/identity_migration/root.zig").migration,
    } else &.{};
}
const fault = @import("app_fault");
const execution_host = @import("app_execution_host");
const execution_mode = @import("app_execution_mode");
const execution_client = @import("app_execution_client");
const thread_start = @import("metawork_thread");
const execution_server = @import("app_execution_server");
const agent_link = @import("metawork_agent_link");
const commit_headroom = @import("metawork_commit_headroom");
const event_pump = @import("event_pump");
const app_stores = @import("app/stores.zig");
const app_window = @import("app/window.zig");
const builtin = @import("builtin");
const update_log = @import("app/update_log.zig");

/// Decodes through the attachment decode adapter on the calling thread with
/// the given platform services, for test roots that link a platform decoder.
pub fn testDecodeAttachmentImage(io: std.Io, services: native_sdk.platform.PlatformServices, bytes: []const u8, buffer: []u8, max_pixels: usize) !@import("metawork_image_pixels").Size {
    var adapter = app_platform.Adapter.init(io, std.Thread.getCurrentId());
    adapter.platform_services = services;
    return attachment_images.decode(&adapter, bytes, buffer, max_pixels);
}
const feedback_coordinator = @import("app/feedback_coordinator.zig");
const feedback_http = @import("app/feedback_http_transport.zig");
const app_settings = @import("app/settings.zig");
const config_files = @import("app/config_files.zig");
const ConfigFiles = config_files.ConfigFiles;
const legacy_preferences_import = @import("app/legacy_preferences_import.zig");
const fs_clients = @import("app/fs_clients.zig");
/// Transition T4 (src/app/identity_migration/legacy_import.zig): the old
/// credentials the identity migration left for the user. Only the release
/// build on macOS can have any.
const legacy_credentials = @import("app/identity_migration/legacy_import.zig");
const legacy_credentials_enabled = builtin.os.tag == .macos and app_identity.artifact_kind == .release;
const drafts_coordinator = @import("app/drafts_coordinator.zig");
const storage_cleanup = @import("app/storage_cleanup.zig");
const earlier_output_copies = @import("app/earlier_output_copies.zig");
const fs_contract = @import("metawork_fs_contract");
const fs_engine = @import("metawork_fs_engine");
const product_feedback = @import("metawork_product_feedback");
const product_drafts = @import("metawork_product_drafts");
const product_inbox = @import("metawork_product_inbox");
const inbox_coordinator = @import("app/inbox_coordinator.zig");
const inbox_http = @import("app/inbox_http_transport.zig");
const product_knowledge = @import("metawork_product_knowledge");
const knowledge_coordinator = @import("app/knowledge_coordinator.zig");
const knowledge_http = @import("app/knowledge_http_transport.zig");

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
    const ErrorCode = std.meta.Int(.unsigned, @bitSizeOf(anyerror));

    io: std.Io,
    main_thread_id: std.Thread.Id,
    root: []u8,
    refs: std.atomic.Value(usize) = .init(1),
    /// A Run may inspect through one delivery from two workers; only the
    /// file actions, which inspect once per delivery, read this back.
    last_error: std.atomic.Value(ErrorCode) = .init(0),
    readings: output_file.Readings = .init(std.heap.c_allocator),

    fn prepare(io: std.Io, main_thread_id: std.Thread.Id, root: []const u8) ?product_task.OwnedFileDelivery {
        if (std.Thread.getCurrentId() != main_thread_id) return null;
        const allocator = std.heap.c_allocator;
        const owned = allocator.dupe(u8, root) catch return null;
        const self = allocator.create(FrozenFileDelivery) catch {
            allocator.free(owned);
            return null;
        };
        self.* = .{ .io = io, .main_thread_id = main_thread_id, .root = owned };
        return .{
            .input = .{ .context = self, .inspect_fn = inspect },
            .release_fn = release,
            .last_error_fn = lastError,
            .stamp_fn = stamp,
            .rename_search = .{ .retain_fn = retain, .files_of_size_fn = filesOfSize, .inode_fn = inodeOf },
        };
    }

    fn inodeOf(context: *anyopaque, path: []const u8, facts: *const product_task.OwnedFileDelivery.Facts) ?std.Io.File.INode {
        const self: *FrozenFileDelivery = @ptrCast(@alignCast(context));
        return self.readings.inodeOf(self.io, path, &.{ .size_bytes = facts.size_bytes, .modified_ns = facts.modified_ns, .sha256 = facts.sha256 });
    }

    fn stamp(context: *anyopaque, path: []const u8, cancelled: *const std.atomic.Value(bool)) product_task.OwnedFileDelivery.OutputStamp {
        const self: *FrozenFileDelivery = @ptrCast(@alignCast(context));
        const proof = output_file.locate(self.io, .{
            .workspace_root = self.root,
            .relative_path = path,
            .main_thread_id = self.main_thread_id,
        }, cancelled) catch |err| return if (output_file.isGone(self.io, self.root, err)) .gone else .unknown;
        return .{ .file = .{ .size_bytes = proof.file.size, .modified_ns = proof.file.mtime.nanoseconds } };
    }

    /// A folder that is gone holds no file.
    fn filesOfSize(context: *anyopaque, arena: std.mem.Allocator, folder: []const u8, sizes: []const u64, cancelled: *const std.atomic.Value(bool)) ?[]const []const u8 {
        const self: *FrozenFileDelivery = @ptrCast(@alignCast(context));
        return output_file.filesOfSize(self.io, arena, .{
            .workspace_root = self.root,
            .relative_path = folder,
            .main_thread_id = self.main_thread_id,
        }, sizes, cancelled) catch |err| if (output_file.isGone(self.io, self.root, err)) &.{} else null;
    }

    fn lastError(context: *anyopaque) ?anyerror {
        const self: *FrozenFileDelivery = @ptrCast(@alignCast(context));
        const code = self.last_error.load(.acquire);
        return if (code == 0) null else @errorFromInt(code);
    }

    fn inspect(context: *anyopaque, path: []const u8, cancelled: *const std.atomic.Value(bool)) agent.FileDeliveryInspection {
        const self: *FrozenFileDelivery = @ptrCast(@alignCast(context));
        const value = output_file.inspect(self.io, .{
            .workspace_root = self.root,
            .relative_path = path,
            .main_thread_id = self.main_thread_id,
        }, cancelled) catch |err| return .{ .failed = failed: {
            self.last_error.store(@intFromError(err), .release);
            break :failed switch (err) {
                error.Cancelled, error.Canceled => .cancelled,
                error.FileNotFound => .missing,
                error.OutputTooLarge => .too_large,
                error.OutputChanged => .changed,
                error.InvalidOutputPath, error.InvalidWorkspaceRoot, error.NotRegularOutput, error.AccessDenied, error.SymLinkLoop, error.MainThreadFileEffect => .restricted,
                else => .read_failed,
            };
        } };
        self.readings.add(self.io, path, &value);
        return .{ .verified = .{
            .size_bytes = value.size_bytes,
            .sha256 = value.sha256,
            .kind = switch (file_preview.outputKind(value.headerView(), value.size_bytes)) {
                .image => .image,
                .video => .video,
                .audio => .audio,
                .file => .file,
            },
            .modified_ns = value.modified.nanoseconds,
        } };
    }

    fn retain(context: *anyopaque) void {
        const self: *FrozenFileDelivery = @ptrCast(@alignCast(context));
        _ = self.refs.fetchAdd(1, .acq_rel);
    }

    fn release(context: *anyopaque) void {
        const self: *FrozenFileDelivery = @ptrCast(@alignCast(context));
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.readings.deinit();
        std.heap.c_allocator.free(self.root);
        std.heap.c_allocator.destroy(self);
    }
};

/// A detached directory probe owns only its path. It cannot refer to App or
/// the main Io, because a disconnected volume may outlive shutdown.
const FrozenMediaWorkspaceProbe = struct {
    root: []u8,
    main_thread_id: std.Thread.Id,

    fn prepare(context: *anyopaque, authority: product_workspace.TaskAuthority) ?control_ports.MediaWorkspaceProbe {
        const self: *App = @ptrCast(@alignCast(context));
        if (std.Thread.getCurrentId() != self.main_thread_id) return null;
        const allocator = std.heap.c_allocator;
        const root = allocator.dupe(u8, authority.canonical_root) catch return null;
        const probe = allocator.create(FrozenMediaWorkspaceProbe) catch {
            allocator.free(root);
            return null;
        };
        probe.* = .{ .root = root, .main_thread_id = self.main_thread_id };
        return .{ .context = probe, .check_fn = check, .release_fn = release };
    }

    fn check(context: *anyopaque) control_ports.MediaWorkspaceState {
        const self: *FrozenMediaWorkspaceProbe = @ptrCast(@alignCast(context));
        std.debug.assert(std.Thread.getCurrentId() != self.main_thread_id);
        // This instance belongs to this detached thread; the global single-
        // threaded instance explicitly does not support concurrent callers.
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const io = threaded.io();
        // openRoot's inferred error set varies by target; the matching error
        // names still have the same meaning on either platform.
        var root = output_file.openRoot(io, self.root) catch |err| return switch (@as(anyerror, err)) {
            error.FileNotFound, error.NetworkNotFound => .missing,
            error.NotDir, error.InvalidWorkspaceRoot, error.SymLinkLoop, error.AccessDenied, error.PermissionDenied => .unwritable,
            else => .unknown,
        };
        root.close(io);
        return .ready;
    }

    fn release(context: *anyopaque) void {
        const self: *FrozenMediaWorkspaceProbe = @ptrCast(@alignCast(context));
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
    completion_transport: completion_http_transport.Backend,
    /// Where every configuration file is in this launch; set by run().
    configs: ?*const ConfigFiles = null,
    /// What `startup_migrations` use once the credential store answers.
    migration_engine: ?*fs_engine.Engine = null,
    migration_data_dir: []const u8 = "",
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
    /// Whether MetaWork is the application in front. Null until the system says.
    in_front: ?bool = null,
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
    test_stop_mcp_closes: if (builtin.is_test) ?*const fn (std.Io) anyerror!void else void = if (builtin.is_test) null else {},
    log_deadline: ?std.Io.Clock.Timestamp = null,
    exit_reason: enum { unknown, user_quit, startup_failed } = .unknown,
    last_auto_reload_ns: ?u64 = null,
    recovery_pending: bool = false,
    recovery_dialog: ?native_sdk.platform.DialogRequestId = null,
    recovery_deferred: ?enum { hidden, busy, unsupported } = null,
    window_logged: bool = false,
    exit_logged: bool = false,
    /// The data-root lease, held from before the Runtime until run() ends.
    instance_lease: ?*instance_lease.Lease = null,
    /// Later launches the SDK hands to this primary.
    launches: ?*instance.Launches = null,
    /// The web pages the Task panel shows; set by run() with the dispatcher.
    web_pages: ?web_pages.Pages = null,
    office_component: ?office_component.Coordinator = null,
    component_downloads: ?office_component_download.Http = null,
    inbox_transport: ?inbox_http.Adapter = null,
    /// The file the inbox keeps its mirror of MetaTeam messages in.
    inbox_mirror_path: ?[]const u8 = null,
    /// Where product components are kept.
    components_directory: ?[]const u8 = null,
    /// Where fault records are kept.
    faults_directory: ?[]const u8 = null,
    inbox_source: ?inbox_coordinator.McpSource = null,
    inbox: ?inbox_coordinator.Coordinator = null,
    knowledge_transport: ?knowledge_http.Adapter = null,
    knowledge: ?knowledge_coordinator.Coordinator = null,
    feedback_transport: ?feedback_http.Adapter = null,
    feedback: ?feedback_coordinator.Coordinator = null,
    /// The settings the user decides; null only before run() opens them.
    settings: ?*app_settings.Store = null,
    /// The fs port and directory the drafts store opens with once Product
    /// Control has read the history; set by run().
    drafts_files: ?fs_contract.Files = null,
    drafts_directory: ?[]const u8 = null,
    memory_files: ?fs_contract.Files = null,
    memory_directory: ?[]const u8 = null,
    drafts: ?drafts_coordinator.Coordinator = null,
    /// Where the cleaner works once Product Control has read the history.
    cleanup_places: ?storage_cleanup.Places = null,
    cleaner: ?storage_cleanup.Cleaner = null,
    /// Null when there was no memory to decide with. Outlives `control`.
    sharing: ?*shared_sessions.Decision = null,
    /// Set with Product Control's port, which it is the context of.
    new_task_sharing: ?shared_sessions.ForNewTasks = null,
    unmade_check: ?unmade_sessions.Check = null,
    late_sharing: ?late_sharing.LateSharing = null,
    /// Reports the previous launch when it did not exit cleanly; set by run().
    exit_reporter: ?exit_report.Reporter = null,
    /// stop() has begun, and the exit marker is its to write.
    stopping: bool = false,
    /// Transition T6: whether no earlier release used this data root, and
    /// what came of the old settings the Renderer may have kept.
    new_data_root: bool = false,
    legacy_offer: legacy_preferences_import.Offer = .awaited,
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

    fn instanceHandoff(self: *App) !void {
        const runtime = self.platform.native_runtime orelse return error.RuntimeUnavailable;
        try runtime.showWindow(app_window.main_window_id);
        try runtime.focusWindow(app_window.main_window_id);
        self.promptRecovery(runtime);
        logging.record(.@"app.instance_handoff", .{ .decision = .activated });
    }

    /// Activates the main window once for any number of later launches. The
    /// launches' arguments are not read: a `metawork://` link only asks for
    /// MetaWork to come forward.
    fn drainLaunches(self: *App) void {
        const launches = self.launches orelse return;
        if (launches.drain(null) == 0) return;
        self.instanceHandoff() catch |err|
            logging.warn(.@"app.instance_handoff", .{ .decision = .failed, .@"error" = err, .origin = .environment });
    }

    fn source(context: *anyopaque) anyerror!native_sdk.WebViewSource {
        const self: *@This() = @ptrCast(@alignCast(context));
        return frontend.source(self.env_map, self.frontend_asset_root);
    }

    fn modelsFiles(self: *const App) models_ports.Files {
        const configs = self.configs.?;
        return .{ .custom_models = configs.file(.custom_models), .reasoning_efforts = configs.file(.reasoning_efforts) };
    }

    /// Before any owner reads a credential.
    fn runCredentialMigrations(self: *@This(), native_runtime: *native_sdk.Runtime) void {
        const engine = self.migration_engine orelse return;
        for (startup_migrations) |migration| if (migration.before_credentials) |step| step(.{
            .io = self.io,
            .allocator = std.heap.c_allocator,
            .files = engine.files(@intFromEnum(migration.fs_client)),
            .data_dir = self.migration_data_dir,
            .configs = self.configs.?,
            .runtime = native_runtime,
            .sink = self.control_configuration.log_sink,
        });
    }

    fn start(context: *anyopaque, native_runtime: *native_sdk.Runtime) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        errdefer self.exit_reason = .startup_failed;
        try self.platform.start(native_runtime);
        logWebEngine(native_runtime);
        if (self.launches) |launches| {
            // Launches made while this process started wait in the channel.
            launches.bind(&native_runtime.options.platform.services);
            self.drainLaunches();
        }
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
        if (self.execution) |owner| control_storage.setExecutionStatusPort(.{
            .context = owner,
            .status_fn = executionStatus,
            .restart_fn = restartExecution,
        });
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
        self.mcp_management.?.host_environment.log_sink = configuration.log_sink;
        self.mcp_management.?.host_environment.main_thread_id = self.main_thread_id;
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
        control_storage.setAudioRunPreparation(models_management.audioRunPreparation());
        control_storage.setMediaFetchPreparation(models_management.mediaFetchPreparation());
        control_storage.setAccountAuthorization(account.authorizationQuery());
        // The thumbnail tier shows the picture Account holds; its bytes are
        // lent for each answer and never leave Account otherwise.
        control_storage.setAccountAvatarSource(account.avatarSource());
        account.setCredentialRenewal(control_storage.metaskCredentialRenewal());
        // Every Metask 401 on the Account token is Account's to judge.
        control_storage.setAccountUnauthorizedReport(account.unauthorizedReport());
        models_management.setUnauthorizedReport(account.unauthorizedReport());
        control_storage.setFileDeliveryPreparation(.{ .context = self, .prepare_fn = prepareFileDelivery, .validate_path_fn = output_file.validatePath });
        control_storage.setMediaWorkspaceProbePreparation(.{ .context = self, .prepare_fn = FrozenMediaWorkspaceProbe.prepare });
        control_storage.setFileEffects(self.platform.fileEffects());
        control_storage.setFileSave(self.platform.fileSave());
        control_storage.setWorkspaceRevocation(.{ .context = self, .revoke_fn = workspaceRevoked });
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
        models_management.setClock(.{ .context = &self.platform, .read_fn = localClock });
        // The catalog beat runs only while MetaWork is in front.
        models_management.setActive(native_runtime.app_active);
        if (self.automation.active()) {
            const vault = self.automation_models_vault orelse
                @panic("automation Models vault is not composed");
            models_management.start(self.modelsFiles(), vault.port());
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
                self.modelsFiles(),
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
            .read_load_fn = readModelLoad,
            .read_ratios_fn = readModelRatios,
        });
        self.dispatcher.?.setSettingsHost(.{
            .context = self,
            .describe_fn = describeSettings,
            .update_fn = updateSettings,
            .import_legacy_fn = importLegacySettings,
        });
        if (self.configs != null) self.dispatcher.?.setConfigRecoveryHost(.{
            .context = self,
            .pending_fn = pendingConfigNotices,
            .acknowledge_fn = acknowledgeConfigNotices,
        });
        if (comptime legacy_credentials_enabled)
            self.dispatcher.?.setLegacyCredentialsHost(.{ .context = self, .run_fn = runLegacyCredentials });
        self.startCleaner(control_storage);
        if (self.sharing) |decision| {
            decision.notify(self.agent_events.notifier());
            self.new_task_sharing = .{ .decision = decision, .settings = self.settings.? };
            const new_tasks = &self.new_task_sharing.?;
            // Before the reason not to use it, as in `drainAgentEvents`.
            const directory = decision.directoryNames();
            control_storage.setSharingPort(.{ .context = new_tasks, .new_task_root_fn = shared_sessions.ForNewTasks.root, .directory_fn = shared_sessions.ForNewTasks.directory, .not_shared = new_tasks.notShared(), .folder = decision.folder(), .directory = directory });
            unmade_sessions.Check.start(&self.unmade_check, std.heap.c_allocator, self.io, decision, control_storage, self.agent_events.notifier());
            if (self.execution) |owner| self.late_sharing = .{ .io = self.io, .decision = decision, .execution = .of(owner), .wake = self.agent_events.notifier() };
        }
        self.startDrafts(control_storage);
        self.startMemory(control_storage);

        if (app_identity.artifact_kind != .automation) {
            const host = self.platform.dispatcherPlatform();
            // The Native SDK updater does every update step, at the
            // Renderer's request; the Host only logs what it reports.
            if (app_identity.sdk_updates) if (self.control_configuration.log_sink) |sink| update_log.attach(sink);
            if (self.components_directory) |components| {
                // Product Control holds the component's state; this
                // coordinator runs its jobs.
                self.component_downloads = .{ .engine = self.completion_transport.http };
                const component_management = control_storage.officeComponentManagement();
                self.office_component = office_component.Coordinator.init(std.heap.c_allocator, self.io, components, @embedFile("office_input_lock"), self.component_downloads.?.fetcher(), .{ .context = &self.platform, .wake_fn = app_platform.Adapter.wakeForComponent }, component_management, self.control_configuration.log_sink) catch |err| unavailable: {
                    if (self.control_configuration.log_sink) |sink| sink.record(.warn, .@"component.unavailable", .{ .component = log.literal("office-python"), .reason = @as(anyerror, err), .origin = log.Origin.environment });
                    office_component.reportUnavailable(std.heap.c_allocator, component_management, @embedFile("office_input_lock"), @intCast(@max(0, std.Io.Timestamp.now(self.io, .awake).toMilliseconds())));
                    break :unavailable null;
                };
                if (self.office_component) |*component| {
                    control_storage.attachOfficeComponentJobs(component.jobs());
                    component.start();
                }
            }
            self.startInbox(control_storage, native_runtime.app_active);
            self.startKnowledge(control_storage);

            self.feedback_transport = .{ .http = self.completion_transport.http };
            self.feedback = .{
                .log_sink = self.control_configuration.log_sink,
                .allocator = std.heap.c_allocator,
                .io = self.io,
                .transport = self.feedback_transport.?.transport(),
                .environment = self.feedbackEnvironment(),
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
                    .note_runs_fn = noteRuns,
                };
            }
            self.feedback.?.automatic_reports = app_identity.build_kind == .distribution;
            if (self.exit_reporter) |*reporter| {
                reporter.begin(.{ .context = account, .read_fn = accountLogin }, account.credentialSource());
                host.start_timer_fn(host.context, exit_report.timer_id, fault.starting_ms * std.time.ns_per_ms, false) catch {};
            }
            self.dispatcher.?.setFeedbackHost(.{ .context = self, .submit_fn = submitFeedback, .stage_fn = stageFeedback, .describe_fn = describeFeedback });
        } else if (self.automation.storage_fixture and self.automation.active()) {
            // The vertical supplies a fresh profile with no MCP connections.
            self.startInbox(control_storage, native_runtime.app_active);
        }
        (self.dispatcher orelse @panic("Bridge Dispatcher is not composed")).startIngress();
    }

    fn feedbackEnvironment(self: *App) product_feedback.Environment {
        return .{
            .version = app_identity.version,
            .build = @tagName(app_identity.artifact_kind),
            .os = @tagName(builtin.os.tag),
            .os_version = logging.osVersionText(&self.os_version) orelse "",
            .arch = @tagName(builtin.cpu.arch),
            .agentcore_version = logging.agentcore_version,
            .abi_revision = logging.agentcore_abi_revision,
        };
    }

    fn accountLogin(context: *anyopaque) exit_report.Login.Status {
        const coordinator: *account_coordinator.Coordinator = @ptrCast(@alignCast(context));
        return .{ .signing_in = coordinator.runtime.view().state == .authorizing, .use = coordinator.runtime.authorization().use() };
    }

    fn exitReportPermission(context: *const anyopaque) exit_report.Permission.Answer {
        const self: *const App = @ptrCast(@alignCast(context));
        if (!automaticReportsAllowed(self)) return .refused;
        return if (legacy_preferences_import.settled(self.settings.?, self.new_data_root, self.legacy_offer)) .allowed else .unknown;
    }

    /// The launch has lasted `fault.starting_ms`.
    fn startingEnded(self: *App) void {
        if (self.stopping) return;
        if (self.instance_lease) |lease| fault.markRunning(lease.file);
        if (self.exit_reporter) |*reporter| reporter.deadline();
    }

    /// Deletes what nothing uses any more. It lists first and no Session
    /// has opened yet, so what a new one makes is never on the list.
    fn startCleaner(self: *App, control: *product_control.Runtime) void {
        self.cleaner = .{
            .allocator = std.heap.c_allocator,
            .io = self.io,
            .log_sink = self.control_configuration.log_sink,
            .places = self.cleanup_places orelse return,
        };
        const cleaner = &self.cleaner.?;
        const keeps = control.cleanupKeeps(std.heap.c_allocator) catch null;
        defer if (keeps) |value| value.deinit(std.heap.c_allocator);
        cleaner.start(keeps);
        control.setCleanupPort(cleaner.port());
    }

    /// Opens the drafts of the history Product Control read, before Bridge
    /// ingress opens. Without a readable history the drafts stay
    /// unavailable and the Renderer keeps them in memory only.
    fn startDrafts(self: *App, control: *product_control.Runtime) void {
        const files = self.drafts_files orelse return;
        const directory = self.drafts_directory orelse return;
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
        coordinator.start(files, directory, if (live) |value| .{ .tasks = value.task_ids, .workspaces = value.workspace_ids } else null);
        control.setDraftsPort(.{ .context = coordinator, .remove_task_fn = removeTaskDraft });
        self.dispatcher.?.setDraftsHost(.{
            .context = coordinator,
            .describe_fn = describeDrafts,
            .read_fn = readDraft,
            .write_fn = writeDraft,
            .import_legacy_fn = importLegacyDrafts,
        });
    }

    /// Hands Product Control the memory store's directory, before Bridge
    /// ingress opens. Control reads it on the main thread; an unusable
    /// directory leaves memory unavailable.
    fn startMemory(self: *App, control: *product_control.Runtime) void {
        const files = self.memory_files orelse return;
        const directory = self.memory_directory orelse return;
        // The store keeps this handle, so it may not list (store.zig).
        control.openMemory(files, data_directories.open(self.io, files, directory, .{ .iterate = false }), self.configs.?.file(.memory));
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
            .mirror_place = if (self.inbox_mirror_path) |path| .{ .file = path } else .memory,
            .transport = self.inbox_transport.?.transport(),
            .retire_fn = inbox_http.Adapter.retire,
            .retire_context = &self.inbox_transport.?,
            .source = self.inbox_source.?.source(),
            .host = .{ .context = host.context, .wake_fn = host.wake_fn, .start_timer_fn = host.start_timer_fn, .cancel_timer_fn = host.cancel_timer_fn, .open_fn = host.open_external_url_fn, .on_main_thread_fn = host.on_main_thread_fn },
        };
        self.inbox.?.start(active);
        self.dispatcher.?.setInboxHost(.{ .context = self, .retry_fn = retryInbox, .load_earlier_fn = loadEarlierInbox, .mark_read_fn = markInboxRead, .read_conversation_fn = readInboxConversation, .read_task_fn = readInboxTask, .open_file_fn = openInboxFile, .send_fn = sendInboxMessage, .list_people_fn = listInboxPeople, .cancel_fn = cancelInboxReads });
    }

    /// Knowledge spaces are the signed-in Metask account's: without Account
    /// there is nobody to ask for.
    fn startKnowledge(self: *App, control_storage: *product_control.Runtime) void {
        const account = self.account_coordinator orelse return;
        const host = self.platform.dispatcherPlatform();
        self.knowledge_transport = .{ .http = self.completion_transport.http };
        self.knowledge = .{
            .allocator = std.heap.c_allocator,
            .io = self.io,
            .management = control_storage.knowledgeManagement(),
            .transport = self.knowledge_transport.?.transport(),
            .credentials = account.credentialSource(),
            .authorization = account.authorizationQuery(),
            .unauthorized = account.unauthorizedReport(),
            .consent = .{ .context = self, .started_fn = knowledgeStarted, .start_fn = recordKnowledgeStart },
            .host = .{ .context = host.context, .wake_fn = host.wake_fn, .on_main_thread_fn = host.on_main_thread_fn, .request_dialog_fn = host.request_dialog_fn, .cancel_dialog_fn = host.cancel_dialog_fn },
            .searches = .{ .io = self.io, .wake_context = host.context, .wake_fn = host.wake_fn },
        };
        control_storage.setKnowledgeSearch(self.knowledge.?.searches.port());
        self.dispatcher.?.setKnowledgeHost(.{ .context = self, .start_fn = beginKnowledge, .ask_fn = askKnowledge, .cancel_fn = cancelKnowledge });
    }
    fn knowledgeStarted(context: *anyopaque, account: []const u8) bool {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.settings) |store| store.knowledgeStarted(account) else false;
    }
    fn recordKnowledgeStart(context: *anyopaque, account: []const u8) bool {
        const self: *App = @ptrCast(@alignCast(context));
        const store = self.settings orelse return false;
        store.startKnowledge(account) catch |err| {
            store.recordCommitFailure(.update, err);
            return false;
        };
        return true;
    }
    fn beginKnowledge(context: *anyopaque, account: []const u8) bridge_api.KnowledgeStartOutcome {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.knowledge) |*coordinator| switch (coordinator.start(account)) {
            inline else => |outcome| @field(bridge_api.KnowledgeStartOutcome, @tagName(outcome)),
        } else .unavailable;
    }
    fn askKnowledge(context: *anyopaque, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request_id: u64, account: []const u8, asked: bridge_api.KnowledgeAsk) bool {
        const self: *App = @ptrCast(@alignCast(context));
        return if (self.knowledge) |*coordinator| coordinator.ask(responder, bridge_id, request_id, account, asked) else false;
    }
    fn cancelKnowledge(context: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context));
        if (self.knowledge) |*coordinator| coordinator.cancelReads();
    }

    fn quitFromWindow(self: *App) !void {
        self.exit_reason = .user_quit;
        try self.platform.requestExplicitQuit();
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
    fn stageFeedback(context: *anyopaque, key: []const u8, offset: u64, text: []const u8) anyerror!u64 {
        const self: *App = @ptrCast(@alignCast(context));
        const coordinator = if (self.feedback) |*value| value else return error.FeedbackUnavailable;
        return coordinator.stage(key, offset, text);
    }
    /// A Session's close, on a thread whose stack is reserved and committed
    /// as it grows: the depth std gives a thread, without charging all of it
    /// to the system's commit when the close starts.
    fn startCloseThread(_: ?*anyopaque, work: product_control.CloseWork) std.Thread.SpawnError!std.Thread {
        return thread_start.spawn(.{ .stack_size = std.Thread.SpawnConfig.default_stack_size }, product_control.CloseWork.run, .{work});
    }

    /// A close whose thread the system had no room for is started again
    /// shortly, within the window's allowance for a brief shortage -- the
    /// one the execution link's sites share -- on a timer, never by waiting
    /// on the main thread. Past the allowance, the close fails as before and
    /// waits for the user's retry.
    fn deferCloseThread(context: ?*anyopaque) bool {
        const self: *App = @ptrCast(@alignCast(context.?));
        const owner = self.execution orelse return false;
        const pause_ms = owner.shortage.later(.close_thread) orelse return false;
        return self.platform.armCloseRetryTimer(pause_ms);
    }

    fn automaticReportsAllowed(context: *const anyopaque) bool {
        const self: *const App = @ptrCast(@alignCast(context));
        const store = self.settings orelse return false;
        return store.automaticReportsAllowed();
    }
    fn describeSettings(context: *anyopaque) bridge_api.SettingsView {
        const self: *App = @ptrCast(@alignCast(context));
        // The Renderer offers what an earlier release kept before it asks.
        if (self.legacy_offer == .awaited) {
            self.legacy_offer = .made;
            if (self.exit_reporter) |*reporter| reporter.progress();
        }
        const store = self.settings orelse return .{ .display_language = null, .automatic_error_reports = false, .model_setup_introduced = false, .available = false };
        const view = store.view();
        return .{
            .display_language = if (view.display_language) |language| bridgeLanguage(language) else null,
            .automatic_error_reports = view.automatic_error_reports,
            .model_setup_introduced = view.model_setup_introduced,
            .available = view.available,
        };
    }
    fn pendingConfigNotices(context: *anyopaque) config_files.Configs {
        const self: *App = @ptrCast(@alignCast(context));
        return self.configs.?.notices();
    }
    fn acknowledgeConfigNotices(context: *anyopaque, seen: config_files.Configs) void {
        const self: *App = @ptrCast(@alignCast(context));
        self.configs.?.acknowledge(seen);
    }
    fn updateSettings(context: *anyopaque, change: bridge_api.SettingsChange) bool {
        const self: *App = @ptrCast(@alignCast(context));
        const store = self.settings orelse return false;
        var candidate = store.values;
        if (change.display_language) |language| candidate.display_language = settingsLanguage(language);
        if (change.automatic_error_reports) |value| candidate.automatic_error_reports = value;
        if (change.model_setup_introduced) |value| candidate.model_setup_introduced = value;
        if (change.share_new_tasks) |value| candidate.share_new_tasks = value;
        store.commit(candidate) catch |err| {
            store.recordCommitFailure(.update, err);
            return false;
        };
        // The view tells it: it is brought up to date on the next pass.
        if (change.share_new_tasks != null) _ = self.agent_events.notifier().notify();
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
            .configs = self.configs.?,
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
        }) catch |err| {
            self.legacy_offer = .not_recorded;
            store.recordCommitFailure(.import_legacy, err);
            return false;
        };
        self.legacy_offer = .made;
        if (self.exit_reporter) |*reporter| reporter.progress();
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
        const coordinator = if (self.feedback) |*value| value else return .{ .detail_logs = false, .automatic_reports = false };
        const description = coordinator.describe();
        return .{ .detail_logs = description.detail_logs, .automatic_reports = description.automatic_reports };
    }
    /// This process writes out its log before a report packs it, until
    /// `until`. A process that keeps no log has nothing to miss. A report's
    /// worker thread.
    fn flushLogs(_: ?*anyopaque, until: std.Io.Clock.Timestamp) bool {
        return logging.flush(until) orelse true;
    }
    fn noteRuns(context: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.control) |control| control.recordRunsInProgress();
    }
    fn closeMainWindowLog(self: *App) void {
        if (!self.window_logged) return;
        self.window_logged = false;
        logging.record(.@"app.window_closed", .{ .window_id = app_window.main_window_id });
    }

    fn stop(context: *anyopaque, native_runtime: *native_sdk.Runtime) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.stopping = true;
        mcp_platform.beginShutdownClose(self.io);
        defer mcp_platform.endShutdownClose();
        if (builtin.is_test) if (self.test_stop_mcp_closes) |close_members| try close_members(self.io);
        self.recovery_dialog = null;
        self.recovery_pending = false;
        self.log_deadline = logging.deadline(self.io, execution_host.stop_grace_ms);
        // The SDK can terminate the process as soon as this callback returns.
        // It delivers a generic shutdown for both session end and normal quit,
        // macOS's Quit menu item (⌘Q) among them; only MetaWork's own quit
        // entries record user_quit.
        logging.record(.@"app.shutdown_received", .{ .source = self.exit_reason });
        defer {
            logging.record(.@"app.exited", .{ .reason = self.exit_reason });
            self.exit_logged = true;
            if (self.instance_lease) |lease| fault.markShutdownComplete(lease.file);
            _ = logging.flush(self.log_deadline.?);
        }
        // The SDK answers launches from here on as closing; the launch
        // channel closes while the platform services it is bound to live.
        if (self.launches) |launches| launches.close();
        self.launches = null;
        self.closeMainWindowLog();
        // Account starts nothing more from here; what it gives up it gives up
        // now, and it closes last, after the execution process.
        if (self.account_started) if (self.account_coordinator) |coordinator|
            coordinator.beginShutdown();
        if (self.control) |control| {
            control.revokeTurnStartWake();
            control.beginShutdown();
        }
        // Before anything that waits: no further file may go meanwhile.
        if (self.knowledge) |*coordinator| coordinator.shutdown();
        if (self.office_component) |*component| {
            if (self.control) |control| control.attachOfficeComponentJobs(null);
            component.deinit();
            self.office_component = null;
        }
        if (app_identity.sdk_updates) update_log.detach();
        // Settles every pending inbox read before the Bridge proves quiescence.
        if (self.inbox) |*coordinator| coordinator.shutdown();
        // Queued draft writes get a bounded wait; every request is answered
        // before the Bridge proves quiescence.
        if (self.control) |control| control.setDraftsPort(null);
        if (self.drafts) |*coordinator| coordinator.shutdown(drafts_coordinator.shutdown_ms);
        if (self.sharing) |decision| decision.notify(null);
        if (self.control) |control| control.setSharingPort(null);
        unmade_sessions.Check.stop(&self.unmade_check);
        if (self.control) |control| control.setCleanupPort(null);
        if (self.cleaner) |*cleaner| cleaner.shutdown();
        self.cleaner = null;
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
            dispatcher.setInboxHost(null);
            dispatcher.setFeedbackHost(null);
            dispatcher.setDraftsHost(null);
        }
        if (self.drafts) |*coordinator| coordinator.deinit();
        self.drafts = null;
        if (self.feedback) |*coordinator| coordinator.shutdown();
        if (self.exit_reporter) |*reporter| reporter.shutdown();
        if (self.mcp_management) |*coordinator| coordinator.shutdown();
        if (self.mcp_oauth_refresh) |*coordinator| coordinator.shutdown();
        if (self.models_started) if (self.models_coordinator) |coordinator| {
            coordinator.shutdown();
            coordinator.drain();
        };
        if (self.control) |control| control.shutdownExecutor();
        // Every file action has ended above. What is still served from the
        // Workspaces stops before the platform's services are released.
        if (self.platform.web_sites) |sites| sites.shutdown();
        // Reader wake was synchronously revoked before this relay stops.
        // Release platform references even if Agent shutdown reports an error.
        defer self.platform.stop(native_runtime);
        // Ending the link is the execution process's shutdown: it closes
        // every Session it holds and leaves, and the host's grace period
        // bounds one that does not.
        if (self.execution) |owner| {
            owner.shutdown();
            self.agent_shutdown = true;
        }
        if (self.late_sharing) |*late| late.shutdown();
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

    /// Quitting waited long enough for a call. `stop` ends it again, in turn.
    fn endExecution(context: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context.?));
        if (self.execution) |owner| owner.shutdown();
    }

    /// What is left to close once the runner returns, in the one order every
    /// exit takes. A detached file scan owns its frozen source and Io backend
    /// until the OS call returns. If one remains after Run workers join, end
    /// the process before run() returns and its Io backend can be released.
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
        const rename_scan_detached = if (control) |initialized| initialized.renameScanDetached() else false;
        // Ending the link is the execution process's shutdown, and it cannot
        // fail: whatever Sessions the process held end with it.
        if (!self.agent_shutdown) {
            if (self.execution) |owner| owner.shutdown();
            if (self.late_sharing) |*late| late.shutdown();
            self.agent_shutdown = true;
        }
        const turn_detached = if (control) |initialized| initialized.finishTurnStartAfterLink() else false;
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
        return rename_scan_detached or turn_detached;
    }

    /// Product no longer lets the Workspace at `root` be read: nothing is
    /// served from it after this, and no page shows what it served.
    fn workspaceRevoked(context: *anyopaque, root: []const u8) void {
        const self: *App = @ptrCast(@alignCast(context));
        const sites = self.platform.web_sites orelse return;
        sites.revokeWorkspace(root);
        if (self.web_pages) |*pages| pages.closeStopped();
    }

    /// Tells the connected Renderer what became of a web page it opened.
    fn emitWebPage(context: *anyopaque, page: u64, news: bridge_api.web_page.Event) void {
        const dispatcher: *bridge_api.Dispatcher = @ptrCast(@alignCast(context));
        dispatcher.emitWebPage(page, news);
    }

    fn webViewGone(self: *App, runtime: *native_sdk.Runtime, gone: native_sdk.platform.WebViewProcessGoneEvent) void {
        if (gone.window_id != app_window.main_window_id) return;
        const gone_origin = switch (gone.reason) {
            .unknown => log.Origin.unknown,
            .crashed, .killed, .out_of_memory, .launch_failed, .exited => log.Origin.environment,
        };
        if (!std.mem.eql(u8, gone.label, "main")) {
            // A web page the panel shows. The browser process is shared, so
            // its exit ends the interface too, which is recovered below.
            if (self.web_pages) |*pages| pages.ended(gone);
            if (logging.sink()) |sink| sink.record(.warn, .@"app.web_page_process_gone", .{
                .window_id = gone.window_id,
                .process = gone.process,
                .reason = gone.reason,
                .platform_code = gone.platform_code,
                .origin = gone_origin,
            });
            return;
        }
        if (self.dispatcher) |dispatcher| {
            if (dispatcher.connectedWindow() == gone.window_id) dispatcher.breakConnection();
        }
        if (self.web_pages) |*pages| pages.closeAll();
        const elapsed: ?u64 = if (self.last_auto_reload_ns) |last| gone.timestamp_ns -| last else null;
        const attempt = elapsed == null or elapsed.? >= 30 * std.time.ns_per_s;
        var failure: ?anyerror = null;
        if (attempt) {
            self.cancelRecoveryDialog(runtime);
            self.recovery_deferred = null;
            self.last_auto_reload_ns = gone.timestamp_ns;
            self.reloadInterface(runtime) catch |err| {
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
            .origin = if (failure) |err| reloadFailureOrigin(err) else gone_origin,
        });
        self.promptRecovery(runtime);
    }

    /// Loads the interface again, whoever asked. The SDK reloads the main
    /// WebView alone, so the web pages beside it are closed first.
    fn reloadInterface(self: *App, runtime: *native_sdk.Runtime) !void {
        if (self.web_pages) |*pages| pages.closeAll();
        try runtime.reloadWindows(self.app());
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
        // The Renderer is gone; its last display language picks the words,
        // and Chinese stands until it has reported one.
        const zh = (self.platform.display_language orelse .@"zh-CN") == .@"zh-CN";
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
                    self.reloadInterface(runtime) catch |err| {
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
            .webview_navigation => |navigation| if (self.web_pages) |*pages| pages.navigated(navigation),
            .webview_new_window => |request| if (self.web_pages) |*pages| pages.askedForWindow(request),
            .webview_download => |download| if (self.web_pages) |*pages| pages.downloaded(download),
            .effects_wake => {
                // The SDK adopts dialog results before this wake, so a
                // dialog that kept the prompt busy may have settled now.
                if (self.recovery_deferred == .busy) self.promptRecovery(native_runtime);
                if (self.office_component) |*component| component.drain();
                if (self.inbox) |*coordinator| coordinator.drain();
                if (self.feedback) |*coordinator| coordinator.drain();
                if (self.drafts) |*coordinator| coordinator.drain();
                if (self.web_pages) |*pages| pages.incompleteChanged();
                self.drainLaunches();
                if (self.account_coordinator) |coordinator|
                    coordinator.drain();
                if (self.knowledge) |*coordinator| coordinator.drain();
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
                        dispatcher.deliverModelChoices();
                    };
                if (self.dispatcher) |dispatcher| if (dispatcher.connectedWindow() != null) {
                    try dispatcher.emitProductChanged();
                };
            },
            .timer => |timer| {
                // Any timer may find a renewal due: the Account beat can be
                // late, and what this timer asks for may need the result.
                if (self.account_coordinator) |coordinator| {
                    // A one-shot timer does not ring again: a notice that
                    // fails is reported, and the timer still handled.
                    if (coordinator.tick()) if (self.dispatcher) |dispatcher| if (dispatcher.connectedWindow() != null)
                        dispatcher.emitProductChanged() catch |err| native_runtime.recordDispatchError(@tagName(value), err);
                    if (coordinator.ownsTimer(timer.id)) return;
                }
                if (timer.id == exit_report.timer_id) return self.startingEnded();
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
                if (timer.id == app_platform.close_retry_timer_id) {
                    if (self.control) |control| {
                        control.syncLifecycle();
                        if (self.dispatcher) |dispatcher|
                            try dispatcher.emitProductChanged();
                    }
                    return;
                }
                if (timer.id == app_platform.shared_watch_timer_id) {
                    if (self.control) |control| {
                        control.onSharedWatchTimer();
                        if (self.dispatcher) |dispatcher|
                            try dispatcher.emitProductChanged();
                    }
                    return;
                }
                if (timer.id == app_platform.media_fetch_timer_id) {
                    if (self.control) |control| {
                        control.onMediaFetchTimer();
                        if (self.dispatcher) |dispatcher|
                            try dispatcher.emitProductChanged();
                    }
                    return;
                }
                if (timer.id == app_platform.workspace_check_timer_id) {
                    if (self.control) |control| {
                        control.onWorkspaceCheckTimer();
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
                if (timer.id == app_platform.turn_start_timer_id) {
                    if (self.control) |control| {
                        control.onTurnStartTimer();
                        if (self.dispatcher) |dispatcher| try dispatcher.emitProductChanged();
                    }
                    return;
                }
                if (timer.id == app_platform.shared_session_timer_id) {
                    if (self.control) |control| {
                        control.onSharedSessionTimer();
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
                const in_front = phase == .activate;
                if (self.in_front != in_front) {
                    self.in_front = in_front;
                    logging.record(.@"app.activation_changed", .{ .in_front = in_front });
                }
                if (self.inbox) |*coordinator| coordinator.setActive(in_front);
                if (self.control) |control| control.setInFront(in_front);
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
        unmade_sessions.Check.finish(&self.unmade_check, control);
        if (self.late_sharing) |*late| if (late.step(control.hasActiveTaskOperation()) == .replaced) {
            // What the process before said of them went with it.
            control.expireMcpCatalog();
            control.expireSkillCatalogs();
        };
        if (self.new_task_sharing) |*new_tasks| {
            // First, so that a reason not to use it is there whenever it is.
            const directory = new_tasks.decision.directoryNames();
            control.setSharedFolder(new_tasks.notShared(), new_tasks.decision.folder(), directory);
        }
        self.agent_events.drain(control.agentEventConsumer());
        // After the drain, so whatever a dead process sent is applied before
        // its Sessions are given up.
        if (self.execution) |owner| {
            if (owner.takeLoss()) |range| {
                if (self.faults_directory) |faults| {
                    var summary_storage: [8 * 1024]u8 = undefined;
                    if (fault.reportExecutionLoss(
                        self.io,
                        faults,
                        range.process_id,
                        range.spawned_unix_ms,
                        &summary_storage,
                    )) |loss| logging.record(.@"execution.fault_reported", .{
                        .pid = range.process_id,
                        .report_bytes = loss.summary.len,
                        .fault_kind = loss.fault.kind,
                        .fault_code = loss.fault.code,
                        .fault_offset = loss.fault.offset,
                    });
                }
                // Which Sessions, and so which interrupted Runs, the loss
                // took, and why. The Runs keep the cause themselves.
                const processes = range.processes();
                logging.record(.@"execution.sessions_abandoned", .{
                    .first_process_number = processes.first,
                    .last_process_number = processes.last,
                    .cause = range.cause,
                });
                control.abandonSessionsInRouteRange(range.first, range.end, executionLoss(range.cause));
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
    sessions: ?agent.SharedSessions,
    protected_write_patterns: []const []const u8,
    session_id_floor: u64,
) !*agent.Runtime {
    comptime agent.checkPermissionRules(data_directories.deny_pattern_count + execution_host.max_sessions_closed, sensitiveCommandWords());
    return agent.Runtime.init(io, std.heap.c_allocator, .{
        .log_sink = logging.sink(),
        .max_sessions = 50,
        .state_dir = state_dir,
        .shared_sessions = sessions,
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
        shared: ?execution_host.SharedSessions,
        protected_write_patterns: []const []const u8,
        /// Set when a process started the same way would not run either.
        refusal: ?agent_link.rpc.StartRefusal = null,
        runtime: ?*agent.Runtime = null,

        fn whyRefused(context: ?*anyopaque) ?agent_link.rpc.StartRefusal {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return self.refusal;
        }

        fn create(context: ?*anyopaque, notifier: agent.EventReadyNotifier) ?execution_server.Runtime {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.refusal != null) return null;
            const sessions: ?agent.SharedSessions = if (self.shared) |shared| found: {
                const same = shared_sessions.stillLeads(self.io, std.heap.c_allocator, shared) catch return null;
                if (!same) {
                    self.refusal = .shared_sessions_moved;
                    return null;
                }
                break :found .{ .directory = shared.place(), .writer_product = shared_sessions.writer_product, .write_patterns = shared.closed };
            } else null;
            const runtime = createAgentRuntime(self.io, notifier, self.state_dir, sessions, self.protected_write_patterns, self.floor) catch |err| {
                switch (err) {
                    error.SharedSessionsUncovered, error.SharedSessionsRulesTooLarge => self.refusal = .shared_sessions_unprotected,
                    else => {},
                }
                return null;
            };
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
    const state_dir = data_directories.path(init.gpa, data_root, .agentcore) catch
        execution_server.hardExit(@intFromEnum(execution_mode.Exit.resource_unavailable));
    const faults_directory = data_directories.path(init.gpa, data_root, .faults) catch
        execution_server.hardExit(@intFromEnum(execution_mode.Exit.resource_unavailable));
    // MetaWork's own data, closed to built-in Write and Edit in every mode.
    const protected_write_patterns = data_directories.agentDenyPatterns(init.gpa, data_root) catch
        execution_server.hardExit(@intFromEnum(execution_mode.Exit.resource_unavailable));
    // Only the window decides whether sessions are shared, where, and what
    // closes them. This process uses that as it came, or does not run: it says
    // so once the link is up.
    var refusal: ?agent_link.rpc.StartRefusal = null;
    const shared = execution_host.sharedSessions(init.minimal.args, init.arena.allocator()) catch |err| switch (err) {
        error.InvalidSharedSessions => refused: {
            refusal = .shared_sessions_arguments;
            break :refused null;
        },
        error.OutOfMemory => execution_server.hardExit(@intFromEnum(execution_mode.Exit.resource_unavailable)),
    };
    const capturing = installed: {
        fault.install(init.io, .{
            .role = .execution,
            .directory = faults_directory,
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
        .shared = shared,
        .protected_write_patterns = protected_write_patterns,
        .refusal = refusal,
    };
    const options: execution_server.Options = .{
        .log_sink = logging.sink(),
        .factory = .{ .context = &factory, .create_fn = Factory.create, .refusal_fn = Factory.whyRefused },
        .run_breadcrumbs = if (capturing) .{ .begin_fn = fault.beginRun, .finish_fn = fault.finishRun } else null,
        .commit_headroom = link_commit_headroom,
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

/// The machine's commit headroom in bytes, for a shortage's summary on
/// either half of the execution link: the same reading the restart policy
/// and the execution half's last report take.
const link_commit_headroom: agent_link.shortage.Headroom = .{ .read_fn = readCommitHeadroom };

fn readCommitHeadroom(_: ?*anyopaque) ?u64 {
    const reading = commit_headroom.system.read() orelse return null;
    return reading.available_bytes;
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

/// Writes the local report of a previous launch that did not exit cleanly,
/// and records it. Null when it did.
fn reportPreviousExit(io: std.Io, faults: []const u8, previous: fault.PreviousRun, sink: ?log.Sink) ?product_feedback.ExitCause {
    if (!previous.isUnclean()) return null;
    var buffer: [8 * 1024]u8 = undefined;
    const summary = fault.reportPreviousRun(io, faults, previous, &buffer);
    const record = previous.faultOfLastExit();
    const cause = exit_report.cause(&previous, if (record == null) login_session.startedUnixMs() else null);
    const marker = previous.marker.?;
    const version = log.Version.init(marker.version());
    const detail = if (record) |*value| value.faultSummary() else null;
    if (sink) |observer| observer.record(.warn, .@"app.previous_exit_unclean", .{
        .fault = record != null,
        .report_bytes = summary.len,
        .origin = .unknown,
        .version = version,
        .build_type = marker.artifact_kind,
        .cause = cause,
        .starting = previous.endedStarting(),
        .fault_kind = if (detail) |value| value.kind else null,
        .fault_code = if (detail) |value| value.code else null,
        .fault_offset = if (detail) |value| value.offset else null,
    });
    return cause;
}

/// One record per launch: the engine behind the WebViews and its dotted
/// version, which bug reports need. A WebView2 preview channel appends its
/// name to the version; the log keeps the version alone.
fn logWebEngine(native_runtime: *native_sdk.Runtime) void {
    var buffer: [native_sdk.max_web_engine_version_bytes]u8 = undefined;
    const info = native_runtime.webEngine(&buffer) catch |err| {
        logging.warn(.@"app.webview_engine", .{ .@"error" = err, .origin = .environment });
        return;
    };
    var tokens = std.mem.tokenizeScalar(u8, info.version, ' ');
    logging.record(.@"app.webview_engine", .{
        .engine = info.name,
        .version = logging.Version.init(tokens.next() orelse ""),
    });
}

fn logSecondary(io: std.Io, launch: ?logging.Launch, report: *const instance.LaunchReport, failure: ?anyerror) void {
    logging.install(.launch, launch orelse return);
    defer logging.close(logging.deadline(io, 250));
    const handed_over = report.result == .handed_over;
    if (logging.sink()) |sink| sink.record(if (handed_over) .info else .@"error", .@"app.launch_result", .{
        .result = report.result,
        .stage = report.stage,
        .notify = report.notify,
        .product_version = log.Version.init(app_identity.version),
        .build_commit = log.BuildCommit.init(app_identity.commit),
        .build_type = app_identity.build_kind,
        .reason = report.failure,
        .@"error" = if (report.detail != null) report.detail else failure,
        .origin = @as(?log.Origin, if (handed_over) null else .environment),
    });
}

/// Reader completion may hold its own revocation lock. Only the Adapter's
/// nonblocking relay is safe while a Bridge callback holds the Host lock.
fn turnStartWake(platform: *app_platform.Adapter) @FieldType(product_control.Configuration, "turn_start_wake") {
    return .{ .context = platform, .notify_fn = app_platform.Adapter.notifyAgentEvents };
}

pub fn run(init: std.process.Init) !void {
    // The execution half runs instead of the application. It must fork before
    // the Native SDK runner is entered, because a process that reaches the
    // runner has a window, and this one must never have one.
    if (execution_host.requested(init.minimal.args, init.gpa)) runExecutionHalf(init);
    var log_path: [4096]u8 = undefined;
    const log_dir = native_sdk.app_dirs.resolveOne(.{ .name = app_paths.dataDirectoryName() }, native_sdk.app_dirs.currentPlatform(), native_sdk.debug.envFromMap(init.environ_map), .logs, &log_path) catch null;
    const launch: ?logging.Launch = if (log_dir) |dir| .{ .directory = dir, .session = logging.newSession(init.io) } else null;
    var launch_report: instance.LaunchReport = .{};
    var log_arbitration_failure = true;
    errdefer |err| if (log_arbitration_failure) logSecondary(init.io, launch, &launch_report, err);
    // Closing may leave an Account request or a file scan in an OS call that
    // cancellation cannot wake. Their owned sources survive close; after
    // other cleanup the process exits here, before init.io can be torn down.
    var background_detached = false;
    defer if (background_detached) std.process.exit(0);
    errdefer if (background_detached) std.process.exit(1);
    const http_engine = try std.heap.c_allocator.create(@import("metawork_http_transport").Engine);
    defer if (!background_detached) std.heap.c_allocator.destroy(http_engine);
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
            launch_report.stopBeforeClaim(stop.failure, stop.detail);
            if (interactive) instance.showFailure(launch_report.failure.?);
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
    // Ownership of the data root's launches comes first: a launch that hands
    // itself over exits here, before it opens anything in the data root.
    launch_report.stage = .claim;
    const claim = instance.claim(init.io, init.gpa, init.minimal.args, paths_state.dataDir());
    switch (claim) {
        .primary, .standalone => {},
        .secondary => |result| {
            launch_report.notify = result;
            log_arbitration_failure = false;
            if (result == .delivered) {
                launch_report.result = .handed_over;
                logSecondary(init.io, launch, &launch_report, null);
                // `npm run dev` must not mistake a running MetaWork for the
                // build it started.
                if (app_identity.artifact_kind == .development and
                    std.mem.eql(u8, init.environ_map.get("METAWORK_DEV_REQUIRE_PRIMARY") orelse "", "1"))
                {
                    std.debug.print("MetaWork is already running on this data directory; its window was brought forward. Quit it before starting the development build.\n", .{});
                    std.process.exit(1);
                }
                return;
            }
            launch_report.result = .not_delivered;
            launch_report.failure = .primary_unresponsive;
            logSecondary(init.io, launch, &launch_report, null);
            if (interactive) instance.showFailure(.primary_unresponsive);
            // The SDK's code for the result, so a launching script can tell
            // the outcomes apart.
            std.process.exit(result.exitCode());
        },
    }
    // The lease alone authorizes writing the data root.
    launch_report.stage = .lease;
    var lease = (instance_lease.acquireWithin(init.io, paths_state.dataDir(), instance_lease.wait_ms) catch |err| {
        launch_report.failure = .startup_failed;
        launch_report.detail = err;
        if (interactive) instance.showFailure(.startup_failed);
        return error.DataRootLeaseUnavailable;
    }) orelse {
        launch_report.failure = .older_version_running;
        if (interactive) instance.showFailure(.older_version_running);
        return error.DataRootLeaseHeld;
    };
    defer lease.deinit();
    log_arbitration_failure = false;
    app.instance_lease = &lease;
    defer app.instance_lease = null;
    var launches = try instance.Launches.open(std.heap.c_allocator);
    defer launches.deinit();
    app.launches = &launches;
    defer app.launches = null;

    if (launch) |config| logging.install(.ui, config);
    app.log_launch = launch;
    if (claim == .standalone or !launches.started)
        logging.warn(.@"app.instance_handoff", .{ .decision = .unavailable, .stage = @as(enum { claim, source }, if (claim == .standalone) .claim else .source), .origin = .environment });
    defer {
        const until = app.log_deadline orelse logging.deadline(init.io, 50);
        if (app.exit_logged) logging.close(until) else logging.finish(app.exit_reason, until);
    }
    http_engine.init(std.heap.c_allocator, init.io);
    http_engine.log_sink = logging.sink();
    defer if (!background_detached) http_engine.deinit();
    errdefer app.exit_reason = .startup_failed;

    // Fault capture belongs to the instance that owns the data root, and only
    // this one does: a forwarding launch exits in milliseconds and would
    // otherwise share the record file with the live instance. Holding the
    // lease exclusively identifies a leftover marker as the previous owner's,
    // even when the installed and development builds share a data root.
    // Read its record before installing capture: a new fault overwrites it.
    const fault_options: fault.Options = .{
        .role = .ui,
        .directory = paths_state.directory(.faults),
        .identity = fault_identity,
        .new_data_root = lease.created,
    };
    var previous_record_storage: [fault.record_bytes]u8 = undefined;
    const previous_record = fault.readRecord(
        init.io,
        fault_options.directory,
        &previous_record_storage,
    );
    fault.install(init.io, fault_options) catch |failure|
        logging.warn(.@"app.fault_capture_unavailable", .{ .reason = failure, .origin = .environment });
    const previous_run: fault.PreviousRun = .{
        .marker = fault.adoptInstanceMarker(lease.file, fault_options),
        .record = previous_record,
    };
    // Registered after the marker is published and before the lease's release,
    // so a clean exit always clears it with the lease still open.
    defer fault.clearInstanceMarker(lease.file);
    const exit_cause = reportPreviousExit(init.io, fault_options.directory, previous_run, logging.sink());
    app.new_data_root = lease.created or (if (previous_run.marker) |marker| marker.new_data_root else false);
    app.faults_directory = fault_options.directory;

    const sharing = shared_sessions.Decision.begin(std.heap.c_allocator, init.io, .{
        .kind = app_identity.artifact_kind,
        .environment = init.environ_map,
        .core_directory = paths_state.directory(.agentcore),
        .user_home = paths_state.canonical_user_home,
        .data_root = paths_state.dataDir(),
        .command_words = sensitiveCommandWords(),
        .sink = logging.sink(),
    });
    defer if (sharing) |decision| decision.release();
    app.sharing = sharing;

    // AgentCore runs in a process of its own. Nothing is started here: the
    // first call that needs the execution process starts it.
    const execution_owner = try std.heap.c_allocator.create(execution_client.Owner);
    defer std.heap.c_allocator.destroy(execution_owner);
    try execution_owner.init(init.io, std.heap.c_allocator, .{
        .spawn = .{ .self = .{ .directory = paths_state.directory(.agentcore) } },
        .identity = link_identity,
        .message_limits = link_message_limits,
        .queue_limits = link_queue_limits,
        .logging = launch,
        .log_sink = logging.sink(),
        .wake = app.agent_events.notifier(),
        .data_root = paths_state.dataDir(),
        .shared_sessions = if (sharing) |decision| .{ .context = decision, .settle_fn = shared_sessions.Decision.settleShared } else null,
        .commit_headroom = link_commit_headroom,
    });
    // After Product has let go of every Session, which the teardown below
    // does first: deferred calls run in reverse.
    defer execution_owner.deinit();
    app.execution = execution_owner;

    const builtin_skill_root: ?[:0]u8 = if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .macos)
        office_skill_root.resolve(std.heap.c_allocator, init.io) catch |failure| failed: {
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
    app.platform.window.log_sink = log_sink;
    const configs: ConfigFiles = .init(init.io, fs_engine_state.files(@intFromEnum(fs_clients.Client.config_files)), log_sink, &paths_state.directories);
    app.configs = &configs;
    var history_relocation: ?product_control.HistoryRelocation = null;
    var relocating: ?startup_migration.Migration = null;
    for (startup_migrations) |migration| if (migration.after_lease) |step| {
        if (step(.{
            .io = init.io,
            .allocator = std.heap.c_allocator,
            .files = fs_engine_state.files(@intFromEnum(migration.fs_client)),
            .data_dir = paths_state.dataDir(),
            .configs = &configs,
            .sink = log_sink,
        })) |relocation| {
            history_relocation = relocation;
            relocating = migration;
        }
    };
    // After every migration that may fill in settings.
    var settings_state = app_settings.Store.open(std.heap.c_allocator, configs.file(.settings), log_sink);
    app.settings = &settings_state;
    // Before Task history opens, which is where a launch is most likely to
    // end the way the previous one did.
    var exit_transport: feedback_http.Adapter = .{ .http = http_engine };
    app.exit_reporter = .{
        .allocator = std.heap.c_allocator,
        .io = init.io,
        .transport = exit_transport.transport(),
        .log_sink = log_sink,
        .environment = app.feedbackEnvironment(),
        .previous = previous_run,
        .source = if (exit_cause) |cause| product_feedback.exitSource(
            app_identity.artifact_kind == .release,
            previous_run.marker.?.artifact_kind == .release,
            cause,
        ) else null,
        .permission = .{ .context = &app, .ask_fn = App.exitReportPermission },
    };
    // Covers every way out of here, and precedes the HTTP engine's end.
    defer app.exit_reporter.?.shutdown();
    app.exit_reporter.?.sendEarly();
    stores_state.initRelocating(init.io, std.heap.c_allocator, &paths_state, log_sink, &configs, history_relocation);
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
    // HTML files open as local web sites. Nothing is read or bound until the
    // first one opens.
    var web_sites_state: web_site.Sites = undefined;
    web_sites_state.init(std.heap.c_allocator, .{
        .registry = configs.file(.web_sites),
        .ports = web_site.portsFor(app_identity.artifact_kind),
        .log_sink = log_sink,
        .notifier = .{ .context = &app.platform, .wake_fn = app_platform.Adapter.notifySites },
    });
    defer web_sites_state.deinit();
    app.platform.web_sites = &web_sites_state;
    app.drafts_files = fs_engine_state.files(@intFromEnum(fs_clients.Client.drafts));
    app.drafts_directory = paths_state.directory(.drafts);
    const retired_directories = [_][]const u8{ paths_state.directory(.updates), paths_state.directory(.@"builtin-office"), earlier_output_copies.directory(&paths_state) };
    app.cleanup_places = .{
        .agentcore = paths_state.directory(.agentcore),
        .workspaces = paths_state.automaticWorkspaceSystemRoot(),
        .retired = &retired_directories,
    };
    app.memory_files = fs_engine_state.files(@intFromEnum(fs_clients.Client.memory));
    app.memory_directory = paths_state.directory(.memory);
    const cache_files = fs_engine_state.files(@intFromEnum(fs_clients.Client.message_cache));
    config_files.earlier_places.removeMessageCache(init.io, cache_files, paths_state.dataDir());
    // Where it cannot be made, the cache is in memory for this launch.
    if (data_directories.open(init.io, cache_files, paths_state.directory(.cache), .{})) |cache| cache.close(init.io) else |_| {}
    const inbox_mirror_path = try std.fs.path.join(std.heap.c_allocator, &.{ paths_state.directory(.cache), product_inbox.cache_database_name });
    defer std.heap.c_allocator.free(inbox_mirror_path);
    app.inbox_mirror_path = inbox_mirror_path;
    app.components_directory = paths_state.directory(.components);
    // The instance lease is held, so no other launch is showing any of these.
    const preview_files = fs_engine_state.files(@intFromEnum(fs_clients.Client.previews));
    const preview_directory: ?std.Io.Dir = data_directories.open(init.io, preview_files, paths_state.directory(.previews), .{}) catch |err| failed: {
        if (log_sink) |sink| sink.record(.@"error", .@"storage.open_failed", .{ .store = log.literal("previews"), .@"error" = @as(anyerror, err), .origin = log.storageFailureOrigin(err) });
        break :failed null;
    };
    defer if (preview_directory) |directory| directory.close(init.io);
    if (preview_directory) |directory| _ = preview_files.sweep(init.io, directory, product_control.FilePreviewCopies.prefix);
    app.mcp_configuration_store = if (stores_state.mcp_configuration) |*store| store else null;

    // The Application Account coordinator and Dispatcher need stable Product Control addresses before
    // Native startup, but neither may dereference this storage while Bridge
    // ingress is closed. App.start initializes Product Control completely and only
    // then opens ingress, before the first Renderer window is loaded.
    var control: product_control.Runtime = undefined;
    app.control_storage = &control;
    app.history_restore_owner = &stores_state;
    app.control_configuration = .{
        .log_sink = log_sink,
        .process_number_for_session = execution_client.processNumberForSession,
        .change_notifier = .{
            .context = &app.platform,
            .wake = app_platform.Adapter.notifyMainLoop,
        },
        .media_probe_notifier = .{
            .context = &app.platform,
            .wake = app_platform.Adapter.notifyAgentEvents,
        },
        .turn_start_wake = turnStartWake(&app.platform),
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
        .system_time_zone = .{
            .context = &app.platform,
            .read_fn = app_platform.Adapter.systemTimeZone,
        },
        .unattended_wait_timer = .{
            .context = &app.platform,
            .enabled = true,
            .arm_at = app_platform.Adapter.armUnattendedWaitTimer,
            .cancel = app_platform.Adapter.cancelUnattendedWaitTimer,
        },
        .shared_watch = .{
            .timer = .{
                .context = &app.platform,
                .enabled = sharing != null,
                .arm_after = app_platform.Adapter.armSharedWatchTimer,
                .cancel = app_platform.Adapter.cancelSharedWatchTimer,
            },
            .root_context = if (sharing) |decision| decision else null,
            .root_fn = shared_sessions.Decision.watchedRoot,
        },
        .history_readback_timer = .{
            .context = &app.platform,
            .enabled = true,
            .arm_after = app_platform.Adapter.armHistoryReadbackTimer,
            .cancel = app_platform.Adapter.cancelHistoryReadbackTimer,
        },
        .turn_start_timer = .{
            .context = &app.platform,
            .enabled = true,
            .arm_after = app_platform.Adapter.armTurnStartTimer,
            .cancel = app_platform.Adapter.cancelTurnStartTimer,
        },
        .media_fetch_timer = .{
            .context = &app.platform,
            .enabled = true,
            .arm_after = app_platform.Adapter.armMediaFetchTimer,
            .cancel = app_platform.Adapter.cancelMediaFetchTimer,
        },
        .workspace_checks = .{
            .background = true,
            .timer = .{
                .context = &app.platform,
                .enabled = true,
                .arm_after = app_platform.Adapter.armWorkspaceCheckTimer,
                .cancel = app_platform.Adapter.cancelWorkspaceCheckTimer,
            },
        },
        .end_execution = .{ .context = &app, .end_fn = App.endExecution },
        .shared_session_timer = .{
            .context = &app.platform,
            .enabled = true,
            .arm_after = app_platform.Adapter.armSharedSessionTimer,
            .cancel = app_platform.Adapter.cancelSharedSessionTimer,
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
        .close_threads = .{
            .context = &app,
            .start_fn = App.startCloseThread,
            .defer_fn = App.deferCloseThread,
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
            .set_aside_fn = app_stores.setAsideScheduledTaskStore,
        },
        .task_persistence = .{
            .context = &stores_state,
            .enabled = stores_state.task != null,
            .restore_fn = app_stores.takeTaskRestore,
            .restore_failed = stores_state.task_restore_failed,
            .restore_damaged = if (stores_state.task) |store| store.damaged else false,
            .restore_unread_before = if (stores_state.task) |store| store.unread_before else false,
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
        .file_readers = .{ .decoder = .{ .context = &app.platform, .decode_fn = attachment_images.decode }, .transport = app.completion_transport.transport(), .open_file = output_file.openImageSource, .office_reader = @import("office_reader").read },
        .attachment_images = .{ .context = &app.platform, .decode_fn = attachment_images.decode },
        .preview_copies = if (preview_directory) |directory| .{
            .files = preview_files,
            .dir = directory,
            .path = paths_state.directory(.previews),
        } else null,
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
    defer if (!background_detached) std.heap.c_allocator.destroy(account_http);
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
    defer background_detached = app.closeAfterRunner(account_runtime);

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
        .context = &app,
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
    app.web_pages = .{ .runtime = &app.platform.native_runtime, .sites = &web_sites_state, .sink = .{ .context = &dispatcher, .emit_fn = App.emitWebPage } };
    app.platform.web_pages = &app.web_pages.?;
    dispatcher.setWebPageHost(app.web_pages.?.host());
    const mode = frontend.mode(init.environ_map);
    var previews: preview_resource.Resource = .{
        .dispatcher = &dispatcher,
        .runtime = &app.platform.native_runtime,
        .page_origin = bridge_api.policy.developmentPageOrigin(mode),
    };
    var preview_address_buffer: [128]u8 = undefined;
    dispatcher.setPreviewAddresses(try previews.handler().absoluteUrl(&preview_address_buffer));

    var icon_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try runner.runWithOptions(app.app(), .{
        .app_name = "MetaWork",
        .window_title = "MetaWork",
        .bundle_id = app_identity.runnerBundleId(),
        .icon_path = app_window.resolveWindowIconPath(init.io, &icon_path_buffer),
        .bridge = app.bridge(mode),
        .builtin_bridge = app.automation.builtinPolicy(bridge_api.policy.builtin(mode)),
        .js_window_api = false,
        .web_resource = previews.handler(),
        .security = securityPolicy(app.automation.allowedOrigins(bridge_api.policy.origins(mode))),
    }, init);
}

/// What the runner is given, whole: the manifest's own security block is not
/// merged into it.
fn securityPolicy(main_origins: []const []const u8) native_sdk.SecurityPolicy {
    return .{
        // `filesystem` is only for Runtime.openPath, which hands an HTML
        // output to the default browser. `updates` lets the built-in
        // bridge answer the five `native-sdk.updates.*` requests its
        // policy lists; it lists nothing else, the JavaScript window API
        // stays off, and MetaWork uses no SDK Effects (architecture guard).
        .permissions = &.{ native_sdk.security.permission_filesystem, native_sdk.security.permission_updates },
        .navigation = .{ .allowed_origins = main_origins },
        // The Task panel's web pages, and nothing else, reach the web.
        .webviews = &web_pages.policies,
    };
}

/// The computer's own time, in the zone the system names now.
fn localClock(context: ?*anyopaque, io: std.Io) models_coordinator.Clock.Reading {
    const zone: product_control.SystemTimeZone = .{ .context = context, .read_fn = app_platform.Adapter.systemTimeZone };
    const now = models_coordinator.Clock.unixSeconds(io);
    return .{ .unix_seconds = now, .utc_offset_seconds = zone.utcOffsetSeconds(now) };
}

fn followAuthorization(context: *anyopaque, authorization: account_contract.Authorization) void {
    const app: *App = @ptrCast(@alignCast(context));
    if (app.models_coordinator) |coordinator| coordinator.follow(authorization);
    if (app.knowledge) |*coordinator| coordinator.follow(authorization);
    if (app.exit_reporter) |*reporter| reporter.progress();
}

fn refreshModelsCatalog(context: *anyopaque) models_contract.CommandResult {
    const coordinator: *models_coordinator.Coordinator = @ptrCast(@alignCast(context));
    return coordinator.refreshCatalog();
}

fn readModelLoad(context: *anyopaque, read: models_contract.MenuSink(.load)) void {
    const coordinator: *models_coordinator.Coordinator = @ptrCast(@alignCast(context));
    coordinator.readModelLoad(read);
}

fn readModelRatios(context: *anyopaque, read: models_contract.MenuSink(.ratio)) void {
    const coordinator: *models_coordinator.Coordinator = @ptrCast(@alignCast(context));
    coordinator.readModelRatios(read);
}

test "turn-start completion uses the Adapter relay, not the Host wake" {
    var adapter = app_platform.Adapter.init(std.testing.io, std.Thread.getCurrentId());
    const chosen = turnStartWake(&adapter).?;
    try std.testing.expect(chosen.notify_fn == app_platform.Adapter.notifyAgentEvents);
}

test "Application remains a composition root with explicit platform limits" {
    try std.testing.expectEqual(@as(usize, 1024 * 1024), native_sdk.bridge.max_message_bytes);
    try std.testing.expectEqual(@as(usize, 8192), native_sdk.platform.max_window_event_detail_bytes);
    try std.testing.expectEqual(@as(usize, 1), bridge_api.policy.origins(.release).len);
}

test "a generated file's clock reads the system's own time and zone on a worker" {
    const Reader = struct {
        fn run(platform: *app_platform.Adapter, reading: *models_coordinator.Clock.Reading) void {
            reading.* = localClock(platform, std.testing.io);
        }
    };
    var platform = app_platform.Adapter.init(std.testing.io, std.Thread.getCurrentId());
    const before = models_coordinator.Clock.unixSeconds(std.testing.io);
    var reading: models_coordinator.Clock.Reading = undefined;
    (try std.Thread.spawn(.{}, Reader.run, .{ &platform, &reading })).join();
    try std.testing.expect(reading.unix_seconds >= before);
    const zone: product_control.SystemTimeZone = .{ .context = &platform, .read_fn = app_platform.Adapter.systemTimeZone };
    try std.testing.expectEqual(zone.utcOffsetSeconds(reading.unix_seconds), reading.utc_offset_seconds);
}

test "media Workspace probe distinguishes an absent root, a file, and a replacement directory" {
    const Check = struct {
        fn run(probe: *FrozenMediaWorkspaceProbe, result: *control_ports.MediaWorkspaceState) void {
            result.* = FrozenMediaWorkspaceProbe.check(probe);
        }
        fn state(probe: *FrozenMediaWorkspaceProbe) !control_ports.MediaWorkspaceState {
            var result: control_ports.MediaWorkspaceState = undefined;
            (try std.Thread.spawn(.{}, @This().run, .{ probe, &result })).join();
            return result;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const root = try std.fs.path.join(std.testing.allocator, &.{ base, "workspace" });
    defer std.testing.allocator.free(root);
    var probe = FrozenMediaWorkspaceProbe{ .root = root, .main_thread_id = std.Thread.getCurrentId() };
    try std.testing.expectEqual(control_ports.MediaWorkspaceState.missing, try Check.state(&probe));
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    // The generated-videos child is absent; save will create it.
    try std.testing.expectEqual(control_ports.MediaWorkspaceState.ready, try Check.state(&probe));
    try tmp.dir.deleteDir(std.testing.io, "workspace");
    const file = try tmp.dir.createFile(std.testing.io, "workspace", .{});
    file.close(std.testing.io);
    try std.testing.expectEqual(control_ports.MediaWorkspaceState.unwritable, try Check.state(&probe));
    try tmp.dir.deleteFile(std.testing.io, "workspace");
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    try std.testing.expectEqual(control_ports.MediaWorkspaceState.ready, try Check.state(&probe));
}

test "Application canonical paths test roots" {
    std.testing.refAllDecls(app_paths);
}

test "identity migration Application test roots" {
    // Startup reaches it only in release builds; its tests run in every one.
    _ = @import("app/identity_migration/root.zig");
}

test "identity migration offers its import only in the release build on macOS" {
    try std.testing.expectEqual(builtin.os.tag == .macos and app_identity.artifact_kind == .release, legacy_credentials_enabled);
    // The host compiles on every target, though only that build installs it.
    _ = &App.runLegacyCredentials;
}

test "identity migration runs only in the release build" {
    try std.testing.expectEqual(@as(usize, 0), startupMigrationsFor(.development).len);
    try std.testing.expectEqual(@as(usize, 0), startupMigrationsFor(.automation).len);
    try std.testing.expectEqual(@as(usize, 1), startupMigrationsFor(.release).len);
    // This build's own list follows the same rule.
    try std.testing.expectEqual(app_identity.artifact_kind == .release, startup_migrations.len == 1);
}

test "file preview resource Application test roots" {
    std.testing.refAllDecls(preview_resource);
}

test "web pages Application test roots" {
    std.testing.refAllDecls(web_pages);
}

test "web pages reach the web under the policy the runner is given, and the main WebView does not" {
    const allocator = std.testing.allocator;
    const harness = try native_sdk.TestHarness().create(allocator, .{});
    defer harness.destroy(allocator);
    const policy = securityPolicy(bridge_api.policy.origins(.release));
    harness.runtime.options.security = policy;
    _ = try harness.runtime.createWindow(.{ .id = 1, .label = "main", .source = .html("") });
    try std.testing.expectEqual(@as(usize, web_pages.capacity), policy.webviews.len);
    try std.testing.expect(policy.webView("main") == null);
    try std.testing.expectEqual(native_sdk.security.ExternalLinkAction.deny, policy.navigation.external_links.action);
    try std.testing.expectEqual(@as(usize, 1), policy.navigation.allowed_origins.len);
    try std.testing.expectEqualStrings("zero://app", policy.navigation.allowed_origins[0]);
    for (policy.webviews) |view| {
        // Whatever the app-wide answer is, these views refuse.
        inline for (.{ .ask, .allow, .deny }) |answer| {
            const resolved = view.permissions.resolve(.{ .camera = answer, .microphone = answer, .geolocation = answer, .notifications = answer, .clipboard_read = answer });
            inline for (std.meta.fields(@TypeOf(resolved))) |field|
                try std.testing.expectEqual(native_sdk.security.WebViewPermissionPolicy.deny, @field(resolved, field.name));
        }
        for ([_][]const u8{ "file:///C:/Windows/win.ini", "zero://app/index.html", "metawork://settings", "javascript:alert(1)" }) |url|
            try std.testing.expectError(error.NavigationDenied, harness.runtime.createView(.{ .label = view.label, .kind = .webview, .url = url, .frame = .init(0, 0, 10, 10) }));
        for ([_][]const u8{ "https://example.com/", "http://127.0.0.1:8080/" }) |url| {
            _ = try harness.runtime.createView(.{ .label = view.label, .kind = .webview, .url = url, .frame = .init(0, 0, 10, 10) });
            try harness.runtime.closeView(1, view.label);
        }
    }
    try std.testing.expectError(error.NavigationDenied, harness.runtime.createView(.{ .label = "web-page-7", .kind = .webview, .url = "https://example.com/", .frame = .init(0, 0, 10, 10) }));
}

test "web pages lose only themselves when their process ends, and are gone before the interface loads again" {
    const allocator = std.testing.allocator;
    const harness = try native_sdk.TestHarness().create(allocator, .{});
    defer harness.destroy(allocator);
    const runtime = &harness.runtime;
    runtime.options.security = securityPolicy(bridge_api.policy.origins(.release));
    _ = try runtime.createWindow(.{ .id = 1, .label = "main", .source = .html("") });
    harness.null_platform.useAsyncDialogs(&runtime.options.platform.services);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var host: App = .{ .io = std.testing.io, .main_thread_id = std.Thread.getCurrentId(), .env_map = &env, .frontend_asset_root = "dist", .automation = undefined, .completion_transport = undefined, .platform = app_platform.Adapter.init(std.testing.io, std.Thread.getCurrentId()) };
    host.platform.native_runtime = runtime;
    const app = host.app();
    const Spy = struct {
        var platform: *native_sdk.NullPlatform = undefined;
        var loads: usize = 0;
        var beside: usize = 0;
        var problem: ?bridge_api.web_page.Problem = null;
        var asked: usize = 0;
        var refused: usize = 0;
        fn load(_: ?*anyopaque, _: u64, _: native_sdk.WebViewSource) anyerror!void {
            loads += 1;
            beside += platform.webview_count;
        }
        fn news(_: *anyopaque, _: u64, event: bridge_api.web_page.Event) void {
            switch (event) {
                .state => |state| problem = state.problem,
                .new_window => asked += 1,
                .download_refused => refused += 1,
                .file_window, .released => {},
            }
        }
    };
    Spy.platform = &harness.null_platform;
    Spy.loads = 0;
    Spy.beside = 0;
    Spy.problem = null;
    Spy.asked = 0;
    Spy.refused = 0;
    runtime.options.platform.services.load_window_webview_fn = Spy.load;
    host.web_pages = .{ .runtime = &host.platform.native_runtime, .sink = .{ .context = &host, .emit_fn = Spy.news } };
    const port = host.web_pages.?.host();
    const bounds: bridge_api.web_page.Bounds = .{ .x = 0, .y = 0, .width = 400, .height = 600, .scale = 1 };
    for (1..3) |id| _ = try port.open_fn(port.context, id, "https://example.com/", bounds);
    const label = web_pages.policies[0].label;

    try runtime.dispatchPlatformEvent(app, .{ .webview_navigation = .{ .window_id = 1, .label = label, .url = "https://example.com/", .can_go_back = false, .can_go_forward = false } });
    try runtime.dispatchPlatformEvent(app, .{ .webview_new_window = .{ .window_id = 1, .label = label, .url = "https://example.com/new" } });
    try runtime.dispatchPlatformEvent(app, .{ .webview_download = .{ .window_id = 1, .label = label, .id = 1, .state = .cancelled, .url = "https://example.com/a.zip" } });
    try std.testing.expectEqual(1, Spy.asked);
    try std.testing.expectEqual(1, Spy.refused);

    // A page whose engine did not start is reported as the browser's end.
    try runtime.dispatchPlatformEvent(app, .{ .webview_process_gone = .{ .window_id = 1, .label = label, .process = .browser, .reason = .launch_failed, .timestamp_ns = 1 } });
    try std.testing.expectEqual(bridge_api.web_page.Problem.ended, Spy.problem.?);
    try std.testing.expectEqual(0, Spy.loads);
    try std.testing.expect(host.last_auto_reload_ns == null and !host.recovery_pending);
    try std.testing.expectEqual(2, harness.null_platform.webview_count);

    const ns = std.time.ns_per_s;
    try runtime.dispatchPlatformEvent(app, harness.null_platform.webViewProcessGone(1, "main", 2));
    try std.testing.expectEqual(1, Spy.loads);
    // Too soon to load again by itself: the user is asked, and does.
    _ = try port.open_fn(port.context, 3, "https://example.com/", bounds);
    try runtime.dispatchPlatformEvent(app, harness.null_platform.webViewProcessGone(1, "main", 5 * ns));
    try std.testing.expectEqual(1, Spy.loads);
    try std.testing.expectEqual(0, harness.null_platform.webview_count);
    _ = try port.open_fn(port.context, 4, "https://example.com/", bounds);
    try harness.null_platform.finishDialog(host.recovery_dialog.?, .selected, "", .primary);
    runtime.adoptDialogResults();
    try std.testing.expectEqual(2, Spy.loads);
    try std.testing.expectEqual(0, Spy.beside);
}

test "web pages show a file only as far as its Workspace allows, and end with it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cleanup = @import("app/storage_cleanup.zig");
    const key = "0123456789abcdef";
    var data: cleanup.Site = undefined;
    try data.init();
    defer data.deinit();
    var chosen_dir = std.testing.tmpDir(.{});
    defer chosen_dir.cleanup();
    const chosen = try chosen_dir.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(chosen);
    const own = data.fixture.paths.automaticWorkspaceSystemRoot().?;
    for ([_][]const u8{ "report.html", "other.html", "private.json", "paper.pdf" }) |name| {
        try cleanup.Site.makeFile(own, key, name);
        try chosen_dir.dir.writeFile(io, .{ .sub_path = name, .data = "kept words" });
    }
    // Task 1 has a directory MetaWork made for it, Task 2 one the user chose.
    try data.writeHistory(&.{ .{ .key = key }, .{ .chosen = chosen } }, false);
    var start: @import("app/stores.zig").testing.Start = undefined;
    try start.start(&data.fixture);
    defer start.stop();
    const control = start.control;

    const harness = try native_sdk.TestHarness().create(allocator, .{});
    defer harness.destroy(allocator);
    harness.runtime.options.security = securityPolicy(bridge_api.policy.origins(.release));
    harness.null_platform.default_app_id = "browser.app";
    _ = try harness.runtime.createWindow(.{ .id = 1, .label = "main", .source = .html("") });
    const Browser = struct {
        var url: [web_site.max_url_bytes]u8 = undefined;
        var url_len: usize = 0;
        fn open(_: ?*anyopaque, value: []const u8) !void {
            @memcpy(url[0..value.len], value);
            url_len = value.len;
        }
    };
    Browser.url_len = 0;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var engine: fs_engine.Engine = undefined;
    engine.init(io);
    defer engine.deinit();
    var registry_dir = std.testing.tmpDir(.{});
    defer registry_dir.cleanup();
    const registry_path = try registry_dir.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(registry_path);
    var registry = @import("config_file").testing.file(.web_sites, registry_path);
    registry.files = engine.files(0);
    const Seen = struct {
        states: [8]product_control.FileActionState = undefined,
        count: usize = 0,
        /// Which pages were last told to be incomplete.
        incomplete: [6]bool = @splat(false),
        released: [2]u64 = undefined,
        released_count: usize = 0,
        logged: std.ArrayList(u8) = .empty,
        mutex: std.Io.Mutex = .init,

        fn active(_: *anyopaque, _: u64) bool {
            return true;
        }
        fn complete(context: *anyopaque, result: product_control.FileActionResult) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.states[self.count] = result.state;
            self.count += 1;
        }
        fn news(context: *anyopaque, page: u64, event: bridge_api.web_page.Event) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (event == .state) self.incomplete[page] = event.state.incomplete;
            if (event != .released) return;
            self.released[self.released_count] = page;
            self.released_count += 1;
        }
        fn log_record(context: *anyopaque, _: log.Level, event: log.Event, fields: *const log.Fields) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.mutex.lockUncancelable(std.testing.io);
            defer self.mutex.unlock(std.testing.io);
            self.logged.print(std.testing.allocator, "{s} {s}\n", .{ @tagName(event), fields.json() }) catch unreachable;
        }
        /// The status a client gets for `name` from the site a page shows.
        fn status(pages: *web_pages.Pages, index: usize, name: []const u8) !u16 {
            const url = pages.pages[index].file.?.site.url();
            var buffer: [web_site.max_url_bytes]u8 = undefined;
            var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
            defer client.deinit();
            const result = try client.fetch(.{ .location = .{ .url = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ url[0 .. std.mem.lastIndexOfScalar(u8, url, '/').? + 1], name }) }, .keep_alive = false });
            return @intFromEnum(result.status);
        }
        fn refused(url: []const u8) !void {
            var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
            defer client.deinit();
            if (client.fetch(.{ .location = .{ .url = url }, .keep_alive = false })) |_| return error.StillServed else |_| {}
        }
    };
    var seen: Seen = .{};
    defer seen.logged.deinit(allocator);
    const log_sink = log.testing.sink(&seen, Seen.log_record);
    var sites: web_site.Sites = undefined;
    sites.init(allocator, .{ .registry = registry, .ports = web_site.portsFor(.automation), .log_sink = log_sink });
    defer sites.deinit();
    var host: App = .{ .io = io, .main_thread_id = std.Thread.getCurrentId(), .env_map = &env, .frontend_asset_root = "dist", .automation = undefined, .completion_transport = undefined, .platform = app_platform.Adapter.init(io, std.Thread.getCurrentId()) };
    host.platform.native_runtime = &harness.runtime;
    host.platform.platform_services = harness.runtime.options.platform.services;
    host.platform.platform_services.?.open_external_url_fn = Browser.open;
    host.platform.web_sites = &sites;
    host.web_pages = .{ .runtime = &host.platform.native_runtime, .sites = &sites, .sink = .{ .context = &seen, .emit_fn = Seen.news } };
    const pages = &host.web_pages.?;
    defer pages.closeAll();
    host.platform.web_pages = pages;
    control.setFileEffects(host.platform.fileEffects());
    control.setWorkspaceRevocation(.{ .context = &host, .revoke_fn = App.workspaceRevoked });
    control.log_sink = log_sink;

    const Open = struct {
        fn target(task: u64, path: []const u8) product_control.FileTarget {
            return .{ .workspace = .{ .task_id = task, .workspace_id = task + 1, .workspace_epoch = 1, .path = path } };
        }
        fn run(runtime: *product_control.Runtime, watcher: *Seen, page: u64, file: product_control.FileTarget) !product_control.FileActionState {
            return settle(runtime, watcher, runtime.beginFilePage(page, file, .{ .id = page, .bounds = .{ .x = 0, .y = 0, .width = 400, .height = 600, .scale = 1 } }));
        }
        fn settle(runtime: *product_control.Runtime, watcher: *Seen, admission: product_control.Runtime.FileActionAdmission) !product_control.FileActionState {
            if (admission == .immediate) return admission.immediate;
            const told = watcher.count;
            for (0..5000) |_| {
                runtime.drainFileActions(.{ .context = watcher, .request_active_fn = Seen.active, .complete_fn = Seen.complete });
                if (watcher.count != told) return watcher.states[told];
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            return error.TestTimeout;
        }
    };
    try std.testing.expectEqual(.opened, try Open.run(control, &seen, 1, Open.target(1, "report.html")));
    try std.testing.expectEqual(.opened, try Open.run(control, &seen, 2, Open.target(2, "report.html")));
    try std.testing.expectEqual(.opened, try Open.run(control, &seen, 3, Open.target(2, "other.html")));
    // Task 1's own directory is served whole; the user's gives each page its
    // one file.
    for ([_][3]u16{ .{ 200, 200, 200 }, .{ 200, 404, 404 }, .{ 404, 200, 404 } }, 0..) |expected, index| {
        for ([_][]const u8{ "report.html", "other.html", "private.json" }, expected) |name, status|
            try std.testing.expectEqual(status, try Seen.status(pages, index, name));
    }
    // Pages 2 and 3 are of their Workspace's root and just asked for files
    // beside them; what page 1 shows may read them. A page's tab is told so
    // only while it shows the file.
    const Second = struct {
        fn at(owner: *web_pages.Pages, url: []const u8, loading: bool) void {
            owner.navigated(.{ .window_id = 1, .label = web_pages.policies[1].label, .url = url, .loading = loading, .can_go_back = true, .can_go_forward = false });
        }
    };
    pages.incompleteChanged();
    try std.testing.expectEqualSlices(bool, &.{ false, false, true, true }, seen.incomplete[0..4]);
    const file_url = pages.pages[1].file.?.site.url();
    Second.at(pages, "https://example.com/", false);
    try std.testing.expect(!seen.incomplete[2]);
    // It loads again and asks for nothing: what was told stands until it has
    // loaded, and goes then.
    Second.at(pages, file_url, true);
    try std.testing.expectEqual(200, try Seen.status(pages, 1, "report.html"));
    pages.incompleteChanged();
    Second.at(pages, file_url, true);
    try std.testing.expect(seen.incomplete[2]);
    Second.at(pages, file_url, false);
    try std.testing.expect(!seen.incomplete[2]);
    // A file that is not there is no different.
    try std.testing.expectEqual(404, try Seen.status(pages, 1, "missing.css"));
    pages.incompleteChanged();
    try std.testing.expect(seen.incomplete[2]);
    // The default browser gets Task 1's file from the very site its page is
    // on, and the user's as the file it is.
    try std.testing.expectEqual(.opened, try Open.settle(control, &seen, control.beginFileAction(20, Open.target(1, "report.html"), .open)));
    try std.testing.expectEqualStrings(pages.pages[0].file.?.site.url(), Browser.url[0..Browser.url_len]);
    try std.testing.expectEqual(@as(usize, 0), harness.null_platform.open_path_count);
    Browser.url_len = 0;
    try std.testing.expectEqual(.opened, try Open.settle(control, &seen, control.beginFileAction(21, Open.target(2, "report.html"), .open)));
    try std.testing.expectEqual(@as(usize, 0), Browser.url_len);
    try std.testing.expectEqual(@as(usize, 1), harness.null_platform.open_path_count);
    try std.testing.expectEqualStrings("browser.app", harness.null_platform.lastOpenedApp().?);
    // What is no web page is not shown as one, and nothing is outside.
    try std.testing.expectEqual(.restricted, try Open.run(control, &seen, 4, Open.target(2, "private.json")));
    try std.testing.expectEqual(.restricted, try Open.run(control, &seen, 5, Open.target(2, "../report.html")));
    try std.testing.expectEqual(3, harness.null_platform.webview_count);

    // A PDF is given alone even from a directory served whole, and its site
    // goes with the page. The default browser has no part in it.
    try std.testing.expectEqual(.opened, try Open.run(control, &seen, 4, Open.target(1, "paper.pdf")));
    try std.testing.expectEqual(200, try Seen.status(pages, 3, "paper.pdf"));
    try std.testing.expectEqual(404, try Seen.status(pages, 3, "report.html"));
    try std.testing.expectEqual(@as(usize, 0), Browser.url_len);
    var paper: [web_site.max_url_bytes]u8 = undefined;
    const paper_url = try std.fmt.bufPrint(&paper, "{s}", .{pages.pages[3].file.?.site.url()});
    pages.host().close_fn(pages, 4);
    try Seen.refused(paper_url);
    // Shown again it is another opening, which ends with its Workspace.
    try std.testing.expectEqual(.opened, try Open.run(control, &seen, 5, Open.target(1, "paper.pdf")));
    const reopened_url = try std.fmt.bufPrint(&paper, "{s}", .{pages.pages[3].file.?.site.url()});

    var urls: [3][web_site.max_url_bytes]u8 = undefined;
    var served: [3][]const u8 = undefined;
    for (&urls, &served, 0..) |*buffer, *url, index| url.* = try std.fmt.bufPrint(buffer, "{s}", .{pages.pages[index].file.?.site.url()});
    // Task 2 left its file for the web meanwhile: its page goes all the same.
    pages.navigated(.{ .window_id = 1, .label = web_pages.policies[1].label, .url = "https://example.com/", .can_go_back = true, .can_go_forward = false });

    try control.deleteTask(1);
    try std.testing.expectEqualSlices(u64, &.{ 1, 5 }, seen.released[0..seen.released_count]);
    try Seen.refused(served[0]);
    try Seen.refused(reopened_url);
    try std.testing.expectEqual(200, try Seen.status(pages, 1, "report.html"));
    seen.released_count = 0;
    try control.removeWorkspace(3);
    try std.testing.expectEqualSlices(u64, &.{ 2, 3 }, seen.released[0..seen.released_count]);
    for (served[1..]) |url| try Seen.refused(url);
    try std.testing.expectEqual(0, harness.null_platform.webview_count);
    try std.testing.expect(try Open.run(control, &seen, 6, Open.target(2, "report.html")) != .opened);

    // The logs say that sites served and stopped, and nothing of what.
    try std.testing.expect(std.mem.indexOf(u8, seen.logged.items, "web_site.serving") != null);
    for ([_][]const u8{ "127.0.0.1", "http", "report", "other", "private", "paper", "missing", "incomplete", key, std.fs.path.basename(chosen) }) |secret|
        try std.testing.expect(std.mem.indexOf(u8, seen.logged.items, secret) == null);
}

test "Windows window chrome Application test roots" {
    _ = app_window;
    _ = app_platform;
}

test "main-loop wake Application test roots" {
    std.testing.refAllDecls(app_platform);
    std.testing.refAllDecls(instance_lease);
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
    // A banner goes out only while the application is not in front.
    try harness.runtime.dispatchPlatformEvent(app, .app_deactivated);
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

test "the Native SDK's own folders in the data directory are registered directories" {
    // Its single-instance lock for a data-root scope (macOS and Linux), and
    // its logs. MetaWork cannot name these; the SDK does.
    const layout = native_sdk.app_dirs.app_data.layout;
    for ([_][]const u8{ layout.data, layout.logs }) |name|
        try std.testing.expect(std.meta.stringToEnum(data_directories.Directory, name) != null);
}

test "MCP Application composition imports the startup owner" {
    std.testing.refAllDecls(App);
    comptime _ = run;
    std.testing.refAllDecls(mcp_startup);
    std.testing.refAllDecls(mcp_oauth);
    std.testing.refAllDecls(mcp_management_coordinator);
}

test "MCP App stop shares its deadline across two stuck connector closes" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const main_thread = std.Thread.getCurrentId();
    var app: App = .{
        .env_map = &environment,
        .io = io,
        .frontend_asset_root = "",
        .main_thread_id = main_thread,
        .automation = undefined,
        .platform = app_platform.Adapter.init(io, main_thread),
        .completion_transport = undefined,
        .test_stop_mcp_closes = mcp_platform.testing.closeTwoSlow,
    };
    try App.stop(&app, &harness.runtime);
    try std.testing.expect(app.exit_logged);
}

test {
    std.testing.refAllDecls(app_settings);
    std.testing.refAllDecls(config_files);
    std.testing.refAllDecls(legacy_preferences_import);
    std.testing.refAllDecls(fs_clients);
    std.testing.refAllDecls(drafts_coordinator);
    std.testing.refAllDecls(storage_cleanup);
    _ = @import("app/shared_change_recovery.zig");
    std.testing.refAllDecls(earlier_output_copies);
    std.testing.refAllDecls(office_skill_root);
    std.testing.refAllDecls(account_coordinator);
    std.testing.refAllDecls(metask_http_transport);
    std.testing.refAllDecls(update_log);
    std.testing.refAllDecls(feedback_http);
    std.testing.refAllDecls(feedback_coordinator);
    std.testing.refAllDecls(inbox_http);
    std.testing.refAllDecls(inbox_coordinator);
    std.testing.refAllDecls(knowledge_http);
    std.testing.refAllDecls(knowledge_coordinator);
    std.testing.refAllDecls(office_component);
    std.testing.refAllDecls(models_automation_vault);
    std.testing.refAllDecls(models_coordinator);
    std.testing.refAllDecls(attachment_images);
    _ = web_site;
    _ = @import("app/web_site_request.zig");
    _ = @import("app/web_site_registry.zig");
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

/// A Workspace on a real disk, with what a Run read in it and what the end of
/// the Run finds, both off the main thread as its worker does.
const DeliveredFiles = struct {
    const state = product_task.testing.state_module;
    const io = std.testing.io;
    const never: std.atomic.Value(bool) = .init(false);

    tmp: std.testing.TmpDir,
    root: []u8,
    delivery: product_task.OwnedFileDelivery,
    /// Each file as the Run showed it, and as it found an earlier Run's.
    shown: std.ArrayList(agent.OutputReceipt) = .empty,
    tracked: std.ArrayList(state.TrackedOutput) = .empty,

    fn init() !DeliveredFiles {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "workspace/images");
        try tmp.dir.createDirPath(io, "workspace/site");
        const base = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
        defer std.testing.allocator.free(base);
        const root = try std.fs.path.join(std.testing.allocator, &.{ base, "workspace" });
        errdefer std.testing.allocator.free(root);
        return .{ .tmp = tmp, .root = root, .delivery = FrozenFileDelivery.prepare(io, std.Thread.getCurrentId(), root) orelse return error.OutOfMemory };
    }

    fn deinit(self: *DeliveredFiles) void {
        self.shown.deinit(std.testing.allocator);
        self.tracked.deinit(std.testing.allocator);
        self.delivery.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Writes files that hold their own names, and reads each.
    fn show(self: *DeliveredFiles, comptime names: []const []const u8) !void {
        inline for (names) |name| {
            try self.tmp.dir.writeFile(io, .{ .sub_path = "workspace/" ++ name, .data = name });
            try self.read(name);
        }
    }

    fn read(self: *DeliveredFiles, comptime name: []const u8) !void {
        const Reading = struct {
            fn run(input: agent.FileDeliveryInput, result: *agent.FileDeliveryInspection) void {
                result.* = input.inspect_fn(input.context, name, &never);
            }
        };
        var result: agent.FileDeliveryInspection = undefined;
        const thread = try std.Thread.spawn(.{}, Reading.run, .{ self.delivery.input, &result });
        thread.join();
        try self.shown.append(std.testing.allocator, try .init(@splat(1), name, result.verified));
        try self.tracked.append(std.testing.allocator, .{ .id = @splat('1'), .locator = @constCast(name), .before = result.verified });
    }

    const Expected = []const struct { []const u8, ?[]const u8 };

    /// What becomes of the files when the Run that ends showed them, and when
    /// an earlier one did.
    fn expect(self: *DeliveredFiles, own: Expected, earlier: Expected) !void {
        try self.find(self.shown.items, &.{}, own);
        try self.find(&.{}, self.tracked.items, earlier);
    }

    fn find(self: *DeliveredFiles, shown: []const agent.OutputReceipt, tracked: []const state.TrackedOutput, expected: Expected) !void {
        const Search = struct {
            arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
            missing: anyerror![]const state.MissingOutputs.Entry = error.NotStarted,
            fn run(search: *@This(), delivery: *const product_task.OwnedFileDelivery, own: []const agent.OutputReceipt, others: []const state.TrackedOutput) void {
                search.missing = product_task.testing.execution_module.missing_outputs.find(search.arena.allocator(), delivery, own, others, &never);
            }
        };
        var search: Search = .{};
        defer search.arena.deinit();
        const thread = try std.Thread.spawn(.{}, Search.run, .{ &search, &self.delivery, shown, tracked });
        thread.join();
        const missing = try search.missing;
        errdefer for (missing) |entry| std.debug.print("{s}>{s}\n", .{ entry.path, entry.now orelse "" });
        try std.testing.expectEqual(expected.len, missing.len);
        for (expected, missing) |wanted, entry| {
            try std.testing.expectEqualStrings(wanted[0], entry.path);
            try std.testing.expectEqualStrings(wanted[1] orelse "", entry.now orelse "");
        }
    }
};

test "Application file delivery follows renamed outputs and gives up only what is certainly gone" {
    const io = std.testing.io;
    var files = try DeliveredFiles.init();
    defer files.deinit();
    const dir = files.tmp.dir;
    // Two pictures of one size, and a document in the Workspace itself.
    try files.show(&.{ "images/one.png", "images/two.png", "report.docx" });
    try files.expect(&.{}, &.{});

    try dir.rename("workspace/images/two.png", dir, "workspace/images/menu.png", io);
    try dir.rename("workspace/report.docx", dir, "workspace/年度报告.docx", io);
    const renamed: DeliveredFiles.Expected = &.{ .{ "images/two.png", "images/menu.png" }, .{ "report.docx", "年度报告.docx" } };
    try files.expect(renamed, renamed);

    // Moved to another folder: the turn's own output is given up, an earlier
    // one is left as it is.
    try dir.rename("workspace/images/one.png", dir, "workspace/site/one.png", io);
    try files.expect(&.{ .{ "images/one.png", null }, renamed[0], renamed[1] }, renamed);

    // Another Run read nothing under the old names, and follows none.
    var other = FrozenFileDelivery.prepare(io, std.Thread.getCurrentId(), files.root).?;
    defer other.deinit();
    std.mem.swap(product_task.OwnedFileDelivery, &files.delivery, &other);
    try files.expect(&.{.{ "images/one.png", null }}, &.{});
    std.mem.swap(product_task.OwnedFileDelivery, &files.delivery, &other);

    // A Workspace that is not there says nothing of its files.
    try dir.rename("workspace", dir, "elsewhere", io);
    try files.expect(&.{}, &.{});
    try dir.rename("elsewhere", dir, "workspace", io);

    // A folder that is gone holds none of its files.
    try dir.deleteTree(io, "workspace/images");
    try files.expect(&.{ .{ "images/one.png", null }, .{ "images/two.png", null }, .{ "report.docx", "年度报告.docx" } }, &.{.{ "report.docx", "年度报告.docx" }});
}

test "Application file delivery follows a renamed output past a copy of it" {
    var files = try DeliveredFiles.init();
    defer files.deinit();
    const dir = files.tmp.dir;
    try files.show(&.{"quote.md"});
    for ([_][]const u8{ "workspace/quote-backup.md", "workspace/quote-zero.md" }) |copy|
        try dir.writeFile(std.testing.io, .{ .sub_path = copy, .data = "quote.md" });
    try dir.rename("workspace/quote.md", dir, "workspace/quote-final.md", std.testing.io);
    const renamed: DeliveredFiles.Expected = &.{.{ "quote.md", "quote-final.md" }};
    try files.expect(renamed, renamed);
    // The turn showed the copy, and not the file under its new name.
    try files.read("quote-backup.md");
    try files.expect(renamed, renamed);
}

test "Application file delivery follows a renamed output whose old name another file took" {
    var files = try DeliveredFiles.init();
    defer files.deinit();
    const dir = files.tmp.dir;
    try files.show(&.{"quote.md"});
    try dir.rename("workspace/quote.md", dir, "workspace/quote-a.md", std.testing.io);
    try dir.writeFile(std.testing.io, .{ .sub_path = "workspace/quote.md", .data = "another client" });
    try files.read("quote-a.md");
    const renamed: DeliveredFiles.Expected = &.{.{ "quote.md", "quote-a.md" }};
    try files.find(files.shown.items, &.{}, renamed);
    try files.find(files.shown.items[1..], files.tracked.items[0..1], renamed);
}

test "Application file delivery leaves an output where it is when an edit keeps the old file as a backup" {
    const io = std.testing.io;
    var files = try DeliveredFiles.init();
    defer files.deinit();
    const dir = files.tmp.dir;
    // `sed -i.bak`: the backup has the number and the bytes that were shown.
    try files.show(&.{"quote.md"});
    try dir.rename("workspace/quote.md", dir, "workspace/quote.md.bak", io);
    try dir.writeFile(io, .{ .sub_path = "workspace/quote.md", .data = "the latest" });
    try files.expect(&.{}, &.{});
    // Shown again, the latest is what the turn has at the path.
    try files.read("quote.md");
    try files.find(files.shown.items[1..], files.tracked.items[0..1], &.{});
}

test "Application file delivery does not take a copy left behind for the output" {
    var files = try DeliveredFiles.init();
    defer files.deinit();
    try files.show(&.{"quote.md"});
    try files.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/quote-backup.md", .data = "quote.md" });
    try files.tmp.dir.deleteFile(std.testing.io, "workspace/quote.md");
    try files.expect(&.{}, &.{});
}

test "Application file delivery does not follow a file that took the place of the one it read, or its number" {
    const io = std.testing.io;
    var files = try DeliveredFiles.init();
    defer files.deinit();
    const dir = files.tmp.dir;
    try files.show(&.{ "report.docx", "images/one.png" });
    // Saved through another file, and renamed after that. The clock may give
    // both writes one time, and what was read of them would then be the same.
    const first = try dir.statFile(io, "workspace/report.docx", .{});
    {
        const second = try dir.createFile(io, "workspace/report.tmp", .{});
        defer second.close(io);
        try second.writeStreamingAll(io, "report.docx");
        try second.setTimestamps(io, .{ .modify_timestamp = .{ .new = first.mtime.addDuration(.fromSeconds(1)) } });
    }
    try dir.rename("workspace/report.tmp", dir, "workspace/report.docx", io);
    try dir.rename("workspace/report.docx", dir, "workspace/final.docx", io);
    // Some disks give the number of a deleted file to the next one.
    try dir.deleteFile(io, "workspace/images/one.png");
    try dir.writeFile(io, .{ .sub_path = "workspace/images/new.png", .data = "images/two.png" });
    try files.expect(&.{.{ "images/one.png", null }}, &.{});
    // Shown again after it was saved, the file it is now is known.
    try dir.rename("workspace/final.docx", dir, "workspace/report.docx", io);
    try files.read("report.docx");
    try dir.rename("workspace/report.docx", dir, "workspace/final.docx", io);
    const again: DeliveredFiles.Expected = &.{.{ "report.docx", "final.docx" }};
    try files.find(files.shown.items[2..], &.{}, again);
    try files.find(&.{}, files.tracked.items[2..], again);
}

// Compiled only by the explicit account-evaluation build entry.
pub fn runPermissionReviewEvaluation(init: std.process.Init) !void {
    return @import("app/permission_review_account_eval.zig").run(init);
}

// Compiled only by the explicit title-evaluation build entry.
pub fn runTitleEvaluation(init: std.process.Init) !void {
    return @import("app/title_account_eval.zig").run(init);
}

pub fn runMemoryEvaluation(init: std.process.Init) !void {
    // The execution process this evaluation starts is this executable too,
    // and must fork before the runner is entered, as in run().
    if (execution_host.requested(init.minimal.args, init.gpa)) runExecutionHalf(init);
    return @import("app/memory_account_eval.zig").run(init, .{
        .identity = link_identity,
        .message_limits = link_message_limits,
        .queue_limits = link_queue_limits,
    });
}

test {
    _ = app_stores;
    _ = sensitive_places;
    _ = shared_sessions;
    _ = late_sharing;
    _ = unmade_sessions;
    _ = @import("app/volume.zig");
    _ = @import("app/history_store.zig");
    _ = @import("app/earlier_reasoning_efforts_test.zig");
    _ = @import("app/message_cache.zig");
    _ = @import("app/system_time_zone.zig");
}

test "main-loop wake consumes catalog completion and fairly schedules MCP recovery and candidates" {
    const fixture = @import("lifecycle_fixture");
    fixture.fake_core.reset();
    const mcp = @import("metawork_product_mcp");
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
                    try std.testing.expect(header.value.object.get("fields").?.object.get("ui_language") == null);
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
    const faults = try data_directories.path(std.testing.allocator, path, .faults);
    defer std.testing.allocator.free(faults);
    try tmp.dir.createDir(io, data_directories.Directory.faults.name(), .default_dir);
    var lease = (try instance_lease.tryAcquire(io, path)) orelse return error.UnexpectedOccupiedLease;
    defer lease.deinit();
    const options: fault.Options = .{ .role = .ui, .directory = faults, .identity = fault_identity };
    try std.testing.expect(fault.adoptInstanceMarker(lease.file, options) == null);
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
        .instance_lease = &lease,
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
    for (0..2) |_| try App.event(&composition, &harness.runtime, .{ .lifecycle = .deactivate });
    try harness.runtime.dispatchCommand(callbacks, .{ .source = .tray, .name = "metawork.tray.quit", .tray_item_id = app_window.tray_quit_id });
    try App.event(&composition, &harness.runtime, .{ .window_closed = .{ .window_id = 1, .label = "main" } });
    try harness.runtime.dispatchPlatformEvent(callbacks, .app_shutdown);
    // A launch that is stopping no longer says it has lasted.
    try App.event(&composition, &harness.runtime, .{ .timer = .{ .id = exit_report.timer_id, .timestamp_ns = 1 } });
    var buf: [32 * 1024]u8 = undefined;
    const bytes = tmp.dir.readFile(io, "ui.log", &buf) catch |err| switch (err) {
        error.FileNotFound => return error.ExitRecordMissingAfterStop,
        else => return err,
    };
    if (std.mem.indexOf(u8, bytes, "\"event\":\"app.exited\"") == null) return error.ExitRecordMissingAfterStop;
    try std.testing.expectEqual(1, std.mem.count(u8, bytes, "app.window_closed"));
    try std.testing.expectEqual(1, std.mem.count(u8, bytes, "\"event\":\"app.activation_changed\",\"fields\":{\"in_front\":false}"));
    for ([_][]const u8{ "app.instance_handoff", "app.tray_command", "app.window_created", "app.window_closed", "app.shutdown_received", "app.exited" }) |event|
        try std.testing.expect(std.mem.indexOf(u8, bytes, event) != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"reason\":\"user_quit\"") != null);

    // End the session before run() can clear the marker. The next owner
    // still needs its identity in case a teardown fault was captured.
    lease.deinit();
    lease = (try instance_lease.tryAcquire(io, path)) orelse return error.UnexpectedOccupiedLease;
    const marker = fault.adoptInstanceMarker(lease.file, options) orelse return error.MissingMarkerAfterStop;
    var records: log.testing.Records = .{};
    try std.testing.expect(reportPreviousExit(io, faults, .{ .marker = marker, .record = null }, records.sink()) == null);
    try std.testing.expectEqual(0, records.count);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, comptime data_directories.Directory.faults.name() ++ "/" ++ fault.report_file_name, .{}));
}

/// The built-in Skill ships with the application, so a missing or damaged
/// copy is the installation's state, not MetaWork's.
fn officeSkillFailureOrigin(failure: anyerror) log.Origin {
    return if (failure == error.OutOfMemory) .internal else .environment;
}

test "startup classifies Office Skill failures" {
    try std.testing.expectEqual(log.Origin.internal, officeSkillFailureOrigin(error.OutOfMemory));
    for ([_]anyerror{ error.FileNotFound, error.AccessDenied, error.InvalidSkillResource }) |err|
        try std.testing.expectEqual(log.Origin.environment, officeSkillFailureOrigin(err));
}

test "startup reports an unclean previous exit without disclosing the report" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &root);
    var records: log.testing.Records = .{};
    // Later than any login of this machine, whose own must not decide.
    var marker: fault.Marker = .{ .pid = 12, .started_at_unix_ms = std.math.maxInt(i64), .role = .ui, .artifact_kind = .development, .phase = .starting, .version_storage = @splat(0) };
    @memcpy(marker.version_storage[0..6], "0.3.12");
    try std.testing.expectEqual(product_feedback.ExitCause.unknown, reportPreviousExit(std.testing.io, root[0..n], .{ .marker = marker, .record = null }, records.sink()).?);
    const written = (try tmp.dir.statFile(std.testing.io, fault.report_file_name, .{})).size;
    try records.expect(0, .@"app.previous_exit_unclean", .warn, .{ .fault = false, .report_bytes = written, .origin = "unknown", .version = "0.3.12", .build_type = "development", .cause = "unknown", .starting = true, .fault_kind = null, .fault_code = null, .fault_offset = null });
}

test "exit report of a user whose old choice may still be with the Renderer waits for it at either moment" {
    const Service = struct {
        uploads: std.atomic.Value(usize) = .init(0),

        fn perform(context: *anyopaque, _: feedback_http.Upload, _: []u8, _: *const std.Io.Event, _: *?u64) feedback_http.Error!feedback_http.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.uploads.fetchAdd(1, .release);
            return .{ .status = 503 };
        }

        fn signedOut(_: *anyopaque) exit_report.Login.Status {
            return .{ .signing_in = false, .use = .stop };
        }

        fn take(_: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
            return null;
        }

        fn settled(self: *@This(), app: *App) usize {
            if (app.exit_reporter.?.sending) |sending| sending.done.waitUncancelable(std.testing.io);
            return self.uploads.load(.acquire);
        }
    };
    const Case = struct {
        /// No earlier release used the data root.
        new: bool = false,
        /// The user decided something in an earlier launch of this kind.
        decided: bool = false,
        /// What the Renderer hands over, if it kept anything.
        kept: ?bool = null,
        early: usize = 0,
        begun: usize = 0,
        connected: usize,
    };
    const io = std.testing.io;
    const lasted_event: native_sdk.Event = .{ .timer = .{ .id = exit_report.timer_id, .timestamp_ns = 1 } };
    for ([_]Case{
        // From a release that kept the choice in the Renderer: off, on, and
        // a user who never chose.
        .{ .kept = false, .connected = 0 },
        .{ .kept = true, .connected = 1 },
        .{ .connected = 1 },
        // Nothing can be waiting there for these two.
        .{ .new = true, .early = 1, .begun = 1, .connected = 1 },
        .{ .decided = true, .early = 1, .begun = 1, .connected = 1 },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const directory: @import("config_file").testing.Directory = try .of(tmp.dir);
        var engine: fs_engine.Engine = undefined;
        engine.init(io);
        defer engine.deinit();
        var store = app_settings.openForTest(engine.files(0), directory.path(), null);
        if (case.decided) try store.commit(.{ .model_setup_introduced = true });
        const lease = try tmp.dir.createFile(io, "lease", .{ .read = true });
        var held: instance_lease.Lease = .{ .io = io, .dir = tmp.dir, .file = lease, .created = case.new };
        defer lease.close(io);
        const options: fault.Options = .{ .role = .ui, .directory = "", .identity = fault_identity };
        try std.testing.expect(fault.adoptInstanceMarker(lease, options) == null);
        var service: Service = .{};
        var composition: App = .{
            .env_map = undefined,
            .io = io,
            .frontend_asset_root = "",
            .main_thread_id = std.Thread.getCurrentId(),
            .automation = undefined,
            .platform = .{ .io = io, .main_thread_id = std.Thread.getCurrentId() },
            .completion_transport = undefined,
            .instance_lease = &held,
            .settings = &store,
            .new_data_root = case.new,
        };
        composition.exit_reporter = .{
            .allocator = std.testing.allocator,
            .io = io,
            .transport = .{ .context = &service, .perform_fn = Service.perform },
            .log_sink = null,
            .environment = composition.feedbackEnvironment(),
            // It ended while starting, so its report would go early.
            .previous = .{ .marker = fault.adoptInstanceMarker(lease, options), .record = null },
            .source = .abnormal_exit,
            .permission = .{ .context = &composition, .ask_fn = App.exitReportPermission },
        };
        const reporter = &composition.exit_reporter.?;
        defer reporter.shutdown();
        reporter.sendEarly();
        try std.testing.expectEqual(case.early, service.settled(&composition));
        reporter.begin(.{ .context = &service, .read_fn = Service.signedOut }, .{ .context = &service, .take_fn = Service.take });
        try std.testing.expectEqual(case.begun, service.settled(&composition));
        // The Renderer connects: it offers what it kept, then asks.
        if (case.kept) |value| try std.testing.expect(App.importLegacySettings(&composition, .{ .automatic_error_reports = value }));
        _ = App.describeSettings(&composition);
        try App.event(&composition, undefined, lasted_event);
        try std.testing.expectEqual(case.connected, service.settled(&composition));
        // The launch has lasted, and once it is stopping it says so no more.
        const lasted: fault.PreviousRun = .{ .marker = fault.adoptInstanceMarker(lease, options), .record = null };
        try std.testing.expect(!lasted.endedStarting());
        composition.stopping = true;
        fault.markShutdownComplete(lease);
        try App.event(&composition, undefined, lasted_event);
        const stopped: fault.PreviousRun = .{ .marker = fault.adoptInstanceMarker(lease, options), .record = null };
        try std.testing.expect(!stopped.isUnclean());
    }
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
    const unsafe = prefix ++ "{\"kind\":\"error\",\"name\":\"SyntaxError\",\"message\":\"private-log-sentinel\",\"messageBytes\":20,\"location\":null,\"taskId\":null}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(unsafe, source, &response), "handler_failed") != null);
    for (0..22) |line| {
        var buf: [512]u8 = undefined;
        const request = try std.fmt.bufPrint(&buf, "{s}{{\"kind\":\"render\",\"name\":\"TypeError\",\"message\":null,\"messageBytes\":10,\"location\":{{\"file\":\"main\",\"line\":{d},\"column\":1}},\"taskId\":null}}}}", .{ prefix, line });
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
    const owned = prefix ++ "{\"kind\":\"unhandledrejection\",\"name\":\"BridgeCommandTimeoutError\",\"message\":\"" ++ "a" ** 511 ++ "\",\"messageBytes\":514,\"location\":null,\"taskId\":null}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(owned, source, &response), "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(owned, source, &response), "\"ok\":true") != null);
    // Two Tasks refused at the same place are told apart; again, one is counted.
    for ([_][]const u8{ "160", "137", "160" }) |task_id| {
        var buf: [512]u8 = undefined;
        const refused = try std.fmt.bufPrint(&buf, "{s}{{\"kind\":\"error\",\"name\":\"TaskDetailContractError\",\"message\":\"$.taskPage.task: rule\",\"messageBytes\":21,\"location\":null,\"taskId\":\"{s}\"}}}}", .{ prefix, task_id });
        try std.testing.expect(std.mem.indexOf(u8, native.dispatch(refused, source, &response), "\"ok\":true") != null);
    }
    const unnamed = prefix ++ "{\"kind\":\"error\",\"name\":\"TaskDetailContractError\",\"message\":null,\"messageBytes\":21,\"location\":null,\"taskId\":\"a title\"}}";
    try std.testing.expect(std.mem.indexOf(u8, native.dispatch(unnamed, source, &response), "handler_failed") != null);
    dispatcher.stopIngress();
    _ = logging.flush(logging.deadline(io, 2000));
    try scanBridgeLogs(path, "--renderer");
}

fn scanBridgeLogs(path: []const u8, mode: []const u8) !void {
    const io = std.testing.io;
    const scan = try std.process.run(std.testing.allocator, io, .{
        .argv = &.{ "node", "tests/fixtures/scan_runtime_logs.mjs", path, mode },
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
            .{ .id = "4", .payload = prefix ++ "archive\",\"key\":\"" ++ key ++ "\",\"runId\":\"7\"}", .event = .@"feedback.archive_finished" },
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

test "shared sessions: the rules the window checked are the ones the execution process gives, and only its own where nothing is shared" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "data (work)", "home (work)", "home" }) |name| try tmp.dir.createDirPath(std.testing.io, name);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const data_root = try std.fs.path.join(arena, &.{ root, "data (work)" });
    for ([_]bool{ true, false }) |on| {
        // Without a home there is no directory to share.
        var environment = std.process.Environ.Map.init(arena);
        if (on) try environment.put("HOME", try std.fs.path.join(arena, &.{ root, "home (work)" }));
        // The window: what run() hands the decision.
        const decision = shared_sessions.Decision.begin(std.testing.allocator, std.testing.io, .{
            .kind = .release,
            .environment = &environment,
            .describe = shared_sessions.answerFrom(&environment),
            .core_directory = try data_directories.path(arena, data_root, .agentcore),
            .data_root = data_root,
            .command_words = sensitiveCommandWords(),
            .sink = null,
            .limit_ms = 60_000,
        }) orelse return error.NothingDecided;
        defer {
            shared_sessions.waitForThread(decision);
            decision.release();
        }
        const settled = shared_sessions.Decision.settleShared(decision);
        try std.testing.expectEqual(on, settled != null);
        const window = try agent.permissionRuleTextsForTesting(arena, .{
            .max_sessions = 1,
            .protected_write_patterns = try data_directories.agentDenyPatterns(arena, data_root),
            .shared_sessions = if (settled) |shared| .{ .directory = shared.place(), .writer_product = shared_sessions.writer_product, .write_patterns = shared.closed } else null,
            .sensitive_command_words = sensitiveCommandWords(),
        });
        // The start arguments, and the execution process's reading of them.
        var roots: execution_client.RootArguments = .{};
        var storage: [execution_host.Host.max_extra_arguments][]const u8 = undefined;
        var arguments: std.ArrayList([]const u8) = .initBuffer(&storage);
        roots.append(&arguments, data_root, settled);
        try std.testing.expectEqual(@as(usize, if (on) 3 else 1), arguments.items.len);
        const Reading = struct {
            items: []const []const u8,
            pub fn next(self: *@This()) ?[]const u8 {
                if (self.items.len == 0) return null;
                defer self.items = self.items[1..];
                return self.items[0];
            }
        };
        var reading: Reading = .{ .items = arguments.items };
        const shared = try execution_host.readSharedSessions(&reading, arena);
        const received_root = arguments.items[0][execution_host.data_root_flag.len..];
        const execution = try agent.permissionRuleTextsForTesting(arena, .{
            .max_sessions = 1,
            .protected_write_patterns = try data_directories.agentDenyPatterns(arena, received_root),
            .shared_sessions = if (shared) |value| .{ .directory = value.place(), .writer_product = shared_sessions.writer_product, .write_patterns = value.closed } else null,
            .sensitive_command_words = sensitiveCommandWords(),
        });
        try std.testing.expectEqual(window.len, execution.len);
        for (window, execution) |left, right| try std.testing.expectEqualStrings(left, right);
        // Every data directory pattern made its rules, and where nothing is
        // shared nothing else did.
        const own = data_directories.deny_pattern_count * 2 + sensitiveCommandWords().len + 7;
        // Two that close the directory, and one for each way a command names it
        // or all of the one above.
        const shared_rules = 2 + agent.permission_facts.name_separators.len * (1 + 2 * agent.permission_facts.above_ends.len);
        try std.testing.expectEqual(own + if (on) shared_rules else 0, execution.len);
    }
}

test "single-instance secondary file contains only header and result" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var report: instance.LaunchReport = .{ .stage = .claim, .result = .not_delivered, .notify = .not_responding, .failure = .primary_unresponsive };
    logSecondary(io, .{ .directory = path, .session = @splat(1) }, &report, null);
    var name_buffer: [32]u8 = undefined;
    const filename = try logging.testing.currentFilename(.launch, &name_buffer);
    const bytes = try tmp.dir.readFileAlloc(io, filename, std.testing.allocator, .limited(8192));
    defer std.testing.allocator.free(bytes);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    const header = lines.next().?;
    try std.testing.expect(std.mem.indexOf(u8, header, "\"event\":\"log.header\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "\"build_commit\":") != null);
    const result = lines.next().?;
    for ([_][]const u8{ "\"event\":\"app.launch_result\"", "\"result\":\"not_delivered\"", "\"stage\":\"claim\"", "\"notify\":\"not_responding\"", "\"reason\":\"primary_unresponsive\"", "\"origin\":\"environment\"" }) |field|
        try std.testing.expect(std.mem.indexOf(u8, result, field) != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "peer_") == null);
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
    const Ignore = struct {
        fn result(_: *anyopaque, _: *native_sdk.Runtime, _: []const u8, _: native_sdk.platform.DialogResult) anyerror!void {}
    };
    const other = try runtime.requestMessageDialog(.{ .title = "Other", .message = "Other" }, 1, .{ .context = &host, .on_result = Ignore.result });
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

/// The execution link's judgement of a loss, as the Runs it took keep it.
fn executionLoss(cause: execution_client.RouteRange.Cause) product_control.ExecutionLoss {
    return switch (cause) {
        .resource_exhaustion => .resource_exhaustion,
        .unexpected => .unexpected,
    };
}

/// What starting the execution process meets now, for the snapshot (#701).
fn executionStatus(context: *anyopaque) product_control.ExecutionStatus {
    const owner: *execution_client.Owner = @ptrCast(@alignCast(context));
    const status = owner.status();
    return .{
        .availability = switch (status.availability) {
            .available => .available,
            .held => .held,
            .deferred => .deferred,
            .paused => .paused,
        },
        .restart_available = status.restart_available,
        .refusal = if (status.refusal) |refusal| switch (refusal) {
            .shared_sessions_moved => .shared_folder_moved,
            .shared_sessions_arguments, .shared_sessions_unprotected => .shared_folder_unusable,
        } else null,
    };
}

/// The user's explicit restart: the supervision's counts start over.
fn restartExecution(context: *anyopaque) product_control.ExecutionRestart {
    const owner: *execution_client.Owner = @ptrCast(@alignCast(context));
    return switch (owner.restart()) {
        .resumed => .resumed,
        .not_held => .not_held,
        .shutting_down => .shutting_down,
    };
}
