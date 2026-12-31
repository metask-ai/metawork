//! Live Product Workspace aggregate.
//! The Runtime owns the bounded Workspace registry, identity, authorization,
//! trust, projection storage and local lifecycle transitions. Product Control
//! remains the sole owner of shared Workspace+Task history commits and every
//! cross-aggregate effect.

const std = @import("std");
const builtin = @import("builtin");
const automatic_root = @import("product_workspace_automatic_root");
const root_configuration = @import("product_workspace_configuration");

pub const AutomaticRoot = automatic_root.Root;
pub const AutomaticKey = automatic_root.Key;
pub const parseAutomaticKey = automatic_root.parseKey;
pub const AutomaticRootInputs = struct {
    system_path: ?[]const u8 = null,
    store: ?root_configuration.Persistence = null,
    testing_root: ?*AutomaticRoot = null,
};
pub const AutomaticRootChange = union(enum) { choose: []const u8, reset, retry };
pub const AutomaticRootView = struct {
    generation: u64,
    mode: ?root_configuration.Mode,
    canonical_root: ?[]const u8,
    health: root_configuration.Health,
    can_choose: bool,
    can_reset: bool,
    can_retry: bool,
};

pub fn automaticPathEqual(left: []const u8, right: []const u8) bool {
    return automatic_root.pathEqual(left, right);
}

pub fn automaticPathStrictlyWithin(parent: []const u8, child: []const u8) bool {
    return automatic_root.strictPathWithin(parent, child);
}

pub const Kind = enum { manual, automatic };
pub const OpenIntent = enum { directory, project };
/// `checking`: chosen in an earlier launch, and not found again yet. Nothing
/// may use the directory before it is `available`.
pub const Authorization = enum { available, removing, reauthorization_required, checking };
pub const RemovalFailure = enum { none, task_close_failed };
pub const RemovalState = enum { close_failed, pending, ready };

pub const Signals = struct {
    running: u32 = 0,
    attention: u32 = 0,
    failed_or_interrupted: u32 = 0,
};

/// Where a check of a chosen directory stands. Any disk may take tens of
/// seconds to answer, so Product Control asks away from the main thread.
const Check = enum { none, wanted, asked };

/// What a check is about; an answer about an earlier epoch or generation is
/// about another choice.
pub const CheckSubject = union(enum) {
    workspace: struct { id: u64, epoch: u64 },
    /// The generation of the Automatic Workspace root's setting.
    automatic_root: u64,
};

pub const CheckRequest = struct { subject: CheckSubject, path: []const u8 };

/// Finds a directory the person chose in an earlier launch: still there, still
/// a directory, still at its own path. It is not opened: macOS can hold an open
/// until the person answers whether MetaWork may use the folder. Whether it can
/// be read shows on use.
pub fn findChosenDirectory(io: std.Io, path: []const u8) anyerror!void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const canonical = buffer[0..try std.Io.Dir.realPathFileAbsolute(io, path, &buffer)];
    // A saved selection authorizes its exact directory, not a new symlink target.
    if (!automaticPathEqual(canonical, path)) return error.InvalidWorkspace;
    const stat = try std.Io.Dir.cwd().statFile(io, canonical, .{});
    if (stat.kind != .directory) return error.NotDir;
}

pub const TrustInput = union(enum) {
    explicitly_trusted,
    temporary: []const u8,
};

pub const TrustFact = union(enum) {
    explicitly_trusted,
    temporary: []const u8,
};

pub const Facts = struct {
    id: u64,
    kind: Kind,
    automatic_task_id: u64,
    epoch: u64,
    canonical_root: []const u8,
    projected_root: []const u8,
    display_name: []const u8,
    projection_redacted: bool,
    trust: TrustFact,
    authorization: Authorization,
    last_removal_failure: RemovalFailure,
    visible: bool,
    recent_order: u64,
    project_entry: bool = false,
    /// The user pinned this project. Only a project entry can hold it.
    project_pinned: bool = false,

    /// A Workspace whose directory the user manages here: a manual one
    /// they can see, not being removed and not waiting for authorization.
    /// Managing its Skills, serving its Skill catalog and opening its
    /// directory ask this; each checks the epoch it was asked for in its
    /// own order.
    pub fn directoryManageable(fact: Facts) bool {
        return fact.kind == .manual and fact.visible and fact.authorization == .available;
    }

    /// A Workspace a Task can be filed under: a manual one the user can
    /// see that is a project entry.
    pub fn projectAvailable(fact: Facts) bool {
        return fact.kind == .manual and fact.visible and fact.project_entry;
    }
};

pub const Binding = struct {
    id: u64,
    epoch: u64,
    canonical_root: []const u8,
};

pub const TaskAuthority = struct {
    id: u64,
    epoch: u64,
    kind: Kind,
    canonical_root: []const u8,
    trust: TrustFact,
};

pub const RecoveryAuthority = struct {
    canonical_root: []const u8 = "",
    kind: Kind = .manual,
    identity_exact: bool = false,
    automatic_owner_exact: bool = false,
    exists: bool = false,
};

pub const HistoryFact = struct {
    id: u64,
    epoch: u64,
    kind: Kind,
    canonical_root: []const u8,
    display_name: []const u8,
    visible: bool,
    recent_order: u64,
    project_entry: bool = false,
    /// The user pinned this project. Only a project entry can hold it.
    project_pinned: bool = false,
};

pub const RestoreFact = HistoryFact;

pub const ProjectedText = struct {
    value: []u8,
    redacted: bool,
};

pub const StorageError = std.mem.Allocator.Error || error{ProjectionCapacity};

/// Callback-scoped access to Product Control's single projection budget and
/// credential-aware text projector. Runtime never retains this capability.
pub const Storage = struct {
    context: *anyopaque,
    copy_fn: *const fn (*anyopaque, []const u8, usize) StorageError![]u8,
    project_fn: *const fn (*anyopaque, []const u8, usize, []const u8) StorageError!ProjectedText,
    free_fn: *const fn (*anyopaque, []u8) void,
    redact_fn: *const fn (*anyopaque, []u8, *usize, []const u8) bool,

    pub fn copy(self: Storage, value: []const u8, max: usize) StorageError![]u8 {
        return self.copy_fn(self.context, value, max);
    }

    pub fn project(
        self: Storage,
        value: []const u8,
        max: usize,
        sensitive: []const u8,
    ) StorageError!ProjectedText {
        return self.project_fn(self.context, value, max, sensitive);
    }

    pub fn free(self: Storage, value: []u8) void {
        self.free_fn(self.context, value);
    }
};

pub const Error = StorageError || error{
    InvalidWorkspace,
    WorkspaceNotTrusted,
    WorkspaceIdentityExhausted,
    WorkspaceIdentityUntrusted,
    WorkspaceOrderExhausted,
    WorkspaceEpochExhausted,
    WorkspaceRemovalInProgress,
    WorkspaceEpochMismatch,
    WorkspaceUnavailable,
    UnknownWorkspace,
    AutomaticWorkspaceRootGenerationMismatch,
    AutomaticWorkspaceRootPersistenceUnavailable,
    AutomaticWorkspaceRootPersistenceFailed,
    AutomaticWorkspaceRootPersistenceOutcomeUnknown,
};

/// Linear preparation for one automatic Workspace record and its private
/// directory allocation. The concrete allocator remains owned by Runtime.
pub const PreparedAutomaticWorkspace = struct {
    index: usize,
    workspace_id: u64,
    active: bool = true,

    pub fn id(self: *const PreparedAutomaticWorkspace) u64 {
        std.debug.assert(self.active);
        return self.workspace_id;
    }

    pub fn isActive(self: *const PreparedAutomaticWorkspace) bool {
        return self.active;
    }
};

const Trust = union(enum) {
    explicitly_trusted,
    temporary: []u8,
};

const Record = struct {
    id: u64,
    kind: Kind = .manual,
    automatic_task_id: u64 = 0,
    epoch: u64 = 1,
    canonical_root: []u8,
    projected_root_storage: []u8,
    projected_root_len: usize,
    display_name_storage: []u8,
    display_name_len: usize,
    projection_redacted: bool = false,
    trust: Trust,
    authorization: Authorization = .available,
    check: Check = .none,
    /// While `removing`: whether it was `available`, so that a removal that
    /// fails authorizes nothing that was not.
    was_available: bool = false,
    last_removal_failure: RemovalFailure = .none,
    visible: bool = true,
    recent_order: u64,
    project_entry: bool = false,
    /// The user pinned this project. Only a project entry can hold it.
    project_pinned: bool = false,
};

const ExistingState = struct {
    trust: Trust,
    trust_replaced: bool,
    authorization: Authorization,
    visible: bool,
    epoch: u64,
    recent_order: u64,
    project_entry: bool,
    project_pinned: bool,
};

pub const OpenPreparation = struct {
    index: usize,
    recent_order: u64,
    previous: union(enum) {
        existing: ExistingState,
        created: struct {
            next_workspace_id: u64,
            replaced: ?Record,
        },
    },
    active: bool = true,

    pub fn isActive(self: *const OpenPreparation) bool {
        return self.active;
    }
};

pub const OpenAuthority = struct {
    context: *const anyopaque,
    automatic_contains_fn: *const fn (*const anyopaque, []const u8) bool,
    reusable_fn: *const fn (*const anyopaque, u64) bool,
    /// False while another owner's durable records that name Workspace ids
    /// could not be read: a fresh id might then collide with one of them.
    /// Reauthorizing an existing record never allocates and stays allowed.
    allocation_allowed: bool = true,
    intent: OpenIntent = .project,

    fn automaticContains(self: OpenAuthority, path: []const u8) bool {
        return self.automatic_contains_fn(self.context, path);
    }

    fn reusable(self: OpenAuthority, id: u64) bool {
        return self.reusable_fn(self.context, id);
    }
};

pub const RemovalPreparation = struct {
    index: usize,
    epoch: u64,
    previous_epoch: u64,
    previous_authorization: Authorization,
    previous_failure: RemovalFailure,
    active: bool = true,

    pub fn isActive(self: *const RemovalPreparation) bool {
        return self.active;
    }
};

pub const OrderPreparation = struct {
    workspace_id: u64 = 0,
    index: usize,
    recent_order: u64,
    previous_order: u64,
    active: bool = true,

    pub fn inactive() OrderPreparation {
        return .{
            .index = 0,
            .recent_order = 0,
            .previous_order = 0,
            .active = false,
        };
    }

    pub fn isActive(self: *const OrderPreparation) bool {
        return self.active;
    }

    pub fn recentOrder(self: *const OrderPreparation) u64 {
        return self.recent_order;
    }
};

pub const RemovedAutomatic = struct {
    index: usize,
    record: Record,
    active: bool = true,
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    records: []?Record,
    pending_automatic: []?automatic_root.Allocation,
    max_workspace_bytes: usize,
    automatic_allocator: ?automatic_root.Allocator,
    automatic_root_configuration: root_configuration.Runtime,
    automatic_root_system_path: ?[]u8,
    automatic_root_store: ?root_configuration.Persistence,
    next_id: u64 = 1,
    next_recent_order: u64 = 1,
    /// Why the Automatic Workspace root became unavailable without anyone
    /// asking, for Product Control to record once.
    root_failure: ?RootFailure = null,
    automatic_root_check: Check = .none,
    /// The check of the root has taken too long for Settings to wait on.
    automatic_root_late: bool = false,
    /// Whether the directories in the history are the ones a person chose. Not
    /// in an automation build: it opens every directory as a temporary one, and
    /// the history does not say so.
    restores_chosen: bool = true,

    /// Finding or opening the root, or checking it against the restored
    /// Workspaces, and the error that stopped it.
    pub const RootFailure = struct { stage: enum { open, validate }, err: anyerror };

    pub fn takeRootFailure(self: *Runtime) ?RootFailure {
        defer self.root_failure = null;
        return self.root_failure;
    }

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        initial_capacity: usize,
        max_workspace_bytes: usize,
        automatic_root_inputs: AutomaticRootInputs,
    ) Error!Runtime {
        if (automatic_root_inputs.testing_root != null and
            (automatic_root_inputs.system_path != null or automatic_root_inputs.store != null))
            return error.InvalidWorkspace;
        const system_path = if (automatic_root_inputs.system_path) |path| owned: {
            if (path.len == 0 or !std.fs.path.isAbsolute(path) or
                !std.unicode.utf8ValidateSlice(path) or std.mem.indexOfScalar(u8, path, 0) != null or
                path.len > root_configuration.max_root_bytes) return error.InvalidWorkspace;
            break :owned try allocator.dupe(u8, path);
        } else null;
        errdefer if (system_path) |path| allocator.free(path);
        var configuration = if (automatic_root_inputs.testing_root) |root|
            root_configuration.Runtime{
                .allocator = allocator,
                .configuration = root_configuration.Configuration.custom(allocator, root.canonicalPath()) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidWorkspace,
                },
                .health = .ready,
            }
        else
            try root_configuration.Runtime.bootstrap(allocator, automatic_root_inputs.store);
        errdefer configuration.deinit();
        const records = try allocator.alloc(?Record, initial_capacity);
        errdefer allocator.free(records);
        @memset(records, null);
        const pending_automatic = try allocator.alloc(?automatic_root.Allocation, initial_capacity);
        @memset(pending_automatic, null);
        var runtime: Runtime = .{
            .allocator = allocator,
            .io = io,
            .records = records,
            .pending_automatic = pending_automatic,
            .max_workspace_bytes = max_workspace_bytes,
            .automatic_allocator = null,
            .automatic_root_configuration = configuration,
            .automatic_root_system_path = system_path,
            .automatic_root_store = automatic_root_inputs.store,
        };
        if (automatic_root_inputs.testing_root) |root|
            runtime.replaceAutomaticRoot(root)
        else
            runtime.openInitialAutomaticRoot();
        return runtime;
    }

    pub fn deinit(self: *Runtime, storage: Storage) void {
        for (self.records, self.pending_automatic) |*entry, *pending| {
            if (pending.*) |*allocation| allocation.deinit();
            pending.* = null;
            var record = entry.* orelse continue;
            deinitRecord(&record, storage);
            entry.* = null;
        }
        self.deinitEmpty();
    }

    pub fn deinitEmpty(self: *Runtime) void {
        std.debug.assert(self.historyCount() == 0);
        for (self.pending_automatic) |entry| std.debug.assert(entry == null);
        self.allocator.free(self.pending_automatic);
        self.allocator.free(self.records);
        if (self.automatic_allocator) |*allocator| allocator.deinit();
        self.automatic_root_configuration.deinit();
        if (self.automatic_root_system_path) |path| self.allocator.free(path);
        self.* = undefined;
    }

    fn openInitialAutomaticRoot(self: *Runtime) void {
        const settings = &self.automatic_root_configuration;
        const path = settings.effectiveRoot(self.automatic_root_system_path) orelse {
            if (settings.configuration != null and (settings.health == .ready or settings.health == .write_failed)) {
                settings.health = .path_unavailable;
                self.root_failure = .{ .stage = .open, .err = error.NoAutomaticRootPath };
            }
            return;
        };
        var cause: ?anyerror = null;
        var root = switch (settings.configuration.?.mode) {
            .system_default => self.openAutomaticRoot(path, .system_default, &cause),
            // The first Task that needs a directory in it opens it.
            .custom => if (self.allocator.dupeZ(u8, path)) |chosen|
                AutomaticRoot.unopened(self.io, self.allocator, chosen)
            else |err|
                err,
        } catch |err| {
            settings.health = .path_unavailable;
            self.root_failure = .{ .stage = .open, .err = cause orelse err };
            return;
        };
        defer root.deinit();
        self.replaceAutomaticRoot(&root);
        if (settings.configuration.?.mode == .custom) self.automatic_root_check = .wanted;
    }

    pub fn validateRestoredAutomaticRoot(self: *Runtime) void {
        const path = self.automaticRootPath() orelse return;
        self.validateAutomaticRootCandidate(path) catch |err| {
            self.root_failure = .{ .stage = .validate, .err = err };
            self.markAutomaticRootUnavailable();
        };
    }

    /// `cause` receives the system's error behind an unavailable root, for a
    /// caller that records it.
    fn openAutomaticRoot(self: *const Runtime, path: []const u8, mode: root_configuration.Mode, cause: ?*?anyerror) Error!AutomaticRoot {
        var root = AutomaticRoot.openWithCause(self.io, self.allocator, path, mode == .system_default, cause) catch return error.WorkspaceUnavailable;
        errdefer root.deinit();
        if (mode == .custom and !automatic_root.pathEqual(path, root.canonicalPath()))
            return error.InvalidWorkspace;
        return root;
    }

    pub fn automaticRootView(self: *const Runtime, shutting_down: bool) AutomaticRootView {
        const settings = &self.automatic_root_configuration;
        const path = switch (settings.health) {
            .ready => self.automaticRootPath(),
            .path_unavailable, .write_failed => settings.committedRoot(self.automatic_root_system_path),
            .persistence_unavailable, .read_failed, .corrupt, .outcome_unknown => null,
        };
        const configuration = settings.configuration;
        // A setting that could not be read is left for the next start.
        const store_available = self.automatic_root_store != null and !shutting_down and settings.health != .read_failed;
        return .{
            .generation = settings.generation,
            .mode = if (path != null) if (configuration) |value| value.mode else null else null,
            .canonical_root = path,
            .health = if (self.automatic_root_late) .path_unavailable else settings.health,
            .can_choose = store_available,
            .can_reset = store_available and self.automatic_root_system_path != null and
                (configuration == null or configuration.?.mode != .system_default or settings.health != .ready),
            .can_retry = !shutting_down and settings.health == .path_unavailable and path != null,
        };
    }

    pub fn changeAutomaticRoot(self: *Runtime, expected_generation: u64, change: AutomaticRootChange) Error!void {
        const settings = &self.automatic_root_configuration;
        if (expected_generation == 0 or expected_generation != settings.generation)
            return error.AutomaticWorkspaceRootGenerationMismatch;
        switch (change) {
            .choose => |path| {
                var configuration = root_configuration.Configuration.custom(self.allocator, path) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidWorkspace,
                };
                defer configuration.deinit();
                try self.commitAutomaticRoot(&configuration, path);
            },
            .reset => {
                const path = self.automatic_root_system_path orelse return error.WorkspaceUnavailable;
                var configuration = root_configuration.Configuration.systemDefault(self.allocator);
                defer configuration.deinit();
                try self.commitAutomaticRoot(&configuration, path);
            },
            .retry => {
                if (settings.health != .path_unavailable) return error.WorkspaceUnavailable;
                const path = settings.committedRoot(self.automatic_root_system_path) orelse return error.WorkspaceUnavailable;
                var root = try self.openAutomaticRoot(path, settings.configuration.?.mode, null);
                defer root.deinit();
                try self.validateAutomaticRootCandidate(root.canonicalPath());
                self.replaceAutomaticRoot(&root);
                settings.health = .ready;
                settings.advanceGeneration();
            },
        }
    }

    fn commitAutomaticRoot(self: *Runtime, configuration: *const root_configuration.Configuration, path: []const u8) Error!void {
        const store = self.automatic_root_store orelse return error.AutomaticWorkspaceRootPersistenceUnavailable;
        if (self.automatic_root_configuration.health == .read_failed) return error.AutomaticWorkspaceRootPersistenceUnavailable;
        var root = try self.openAutomaticRoot(path, configuration.mode, null);
        defer root.deinit();
        try self.validateAutomaticRootCandidate(root.canonicalPath());
        var encoded_storage: [root_configuration.max_store_bytes]u8 = undefined;
        const encoded = root_configuration.encode(&encoded_storage, configuration) catch return error.InvalidWorkspace;
        var replacement = configuration.clone() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidWorkspace,
        };
        errdefer replacement.deinit();

        const settings = &self.automatic_root_configuration;
        // A damaged setting is kept, never written over.
        if (settings.health == .corrupt) store.setAside(error.StoreCorrupt) catch return error.AutomaticWorkspaceRootPersistenceFailed;
        store.commit(encoded) catch |err| return self.failAutomaticRootPersistence(err);

        if (settings.configuration) |*current| current.deinit();
        settings.configuration = replacement;
        settings.health = .ready;
        self.replaceAutomaticRoot(&root);
        settings.advanceGeneration();
    }

    fn failAutomaticRootPersistence(self: *Runtime, err: root_configuration.PersistenceError) Error {
        const settings = &self.automatic_root_configuration;
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.PersistenceOutcomeUnknown => blk: {
                self.disableAutomaticRoot();
                settings.health = .outcome_unknown;
                break :blk error.AutomaticWorkspaceRootPersistenceOutcomeUnknown;
            },
            else => blk: {
                if (settings.health == .ready) settings.health = .write_failed;
                break :blk error.AutomaticWorkspaceRootPersistenceFailed;
            },
        };
    }

    fn markAutomaticRootUnavailable(self: *Runtime) void {
        self.disableAutomaticRoot();
        self.automatic_root_configuration.health = .path_unavailable;
    }

    /// Whether nobody knows yet if the root the person chose is still there. No
    /// Task gets a directory in it until then, and that it has none is no
    /// reason to change a plan.
    pub fn automaticRootChecking(self: *const Runtime) bool {
        return self.automatic_root_check != .none;
    }

    pub fn automaticRootAvailable(self: *const Runtime) bool {
        return self.automatic_allocator != null;
    }

    pub fn automaticRootPath(self: *const Runtime) ?[]const u8 {
        const allocator = if (self.automatic_allocator) |*value| value else return null;
        return allocator.canonicalRoot();
    }

    /// The names in the default automatic location that are in use: every
    /// Workspace's own directory, and the automatic root itself, which a
    /// person may have chosen there. By name alone, because the data
    /// directory can have moved since a path was written down. Null while
    /// the chosen root is not known: any directory could be it.
    pub fn automaticKeysInUse(self: *const Runtime, allocator: std.mem.Allocator) std.mem.Allocator.Error!?[]automatic_root.Key {
        const settings = &self.automatic_root_configuration;
        const chosen = settings.committedRoot(self.automatic_root_system_path) orelse return null;
        var keys: std.ArrayList(automatic_root.Key) = .empty;
        errdefer keys.deinit(allocator);
        if (automatic_root.parseKey(std.fs.path.basename(chosen))) |key| try keys.append(allocator, key);
        for (self.records) |entry| if (entry) |record| {
            if (automatic_root.parseKey(std.fs.path.basename(record.canonical_root))) |key| try keys.append(allocator, key);
        };
        return try keys.toOwnedSlice(allocator);
    }

    pub fn automaticRootContains(self: *const Runtime, path: []const u8) bool {
        const allocator = if (self.automatic_allocator) |*value| value else return false;
        return allocator.containsCanonicalPath(path);
    }

    pub fn validateAutomaticRootCandidate(
        self: *const Runtime,
        canonical_root: []const u8,
    ) Error!void {
        if (canonical_root.len == 0 or
            !std.fs.path.isAbsolute(canonical_root) or
            !std.unicode.utf8ValidateSlice(canonical_root) or
            std.mem.indexOfScalar(u8, canonical_root, 0) != null or
            canonical_root.len > self.max_workspace_bytes or
            self.max_workspace_bytes - canonical_root.len < automatic_root.key_hex_bytes + 1)
            return error.InvalidWorkspace;
        for (self.records) |entry| {
            const record = entry orelse continue;
            switch (record.kind) {
                .manual => if (automatic_root.pathEqual(
                    canonical_root,
                    record.canonical_root,
                )) return error.InvalidWorkspace,
                .automatic => if (automatic_root.pathWithin(
                    record.canonical_root,
                    canonical_root,
                )) return error.InvalidWorkspace,
            }
        }
    }

    fn replaceAutomaticRoot(self: *Runtime, root: *AutomaticRoot) void {
        for (self.pending_automatic) |pending| std.debug.assert(pending == null);
        const replacement = automatic_root.Allocator.init(root);
        if (self.automatic_allocator) |*current| current.deinit();
        self.automatic_allocator = replacement;
        self.forgetAutomaticRootCheck();
    }

    fn forgetAutomaticRootCheck(self: *Runtime) void {
        self.automatic_root_check = .none;
        self.automatic_root_late = false;
    }

    fn disableAutomaticRoot(self: *Runtime) void {
        for (self.pending_automatic) |pending| std.debug.assert(pending == null);
        if (self.automatic_allocator) |*current| current.deinit();
        self.automatic_allocator = null;
        self.forgetAutomaticRootCheck();
    }

    fn reserveSlot(self: *Runtime) std.mem.Allocator.Error!usize {
        if (findEmpty(self.records)) |slot| return slot;
        const old = self.records.len;
        const grown_capacity = @max(4, old * 2);
        const records = try self.allocator.alloc(?Record, grown_capacity);
        errdefer self.allocator.free(records);
        const pending = try self.allocator.alloc(?automatic_root.Allocation, grown_capacity);
        @memcpy(records[0..old], self.records);
        @memset(records[old..], null);
        @memcpy(pending[0..old], self.pending_automatic);
        @memset(pending[old..], null);
        self.allocator.free(self.records);
        self.allocator.free(self.pending_automatic);
        self.records = records;
        self.pending_automatic = pending;
        return old;
    }

    pub fn slotCount(self: *const Runtime) usize {
        return self.records.len;
    }

    /// Whether a Workspace of this id is one a Task can be filed under.
    pub fn projectAvailable(self: *const Runtime, id: u64) bool {
        const fact = self.facts(id) orelse return false;
        return fact.projectAvailable();
    }

    /// The Workspace in this slot while its removal waits on its Tasks:
    /// the ones `applyRemovalState` takes.
    pub fn removingAt(self: *const Runtime, index: usize) ?u64 {
        if (index >= self.records.len) return null;
        const record = &(self.records[index] orelse return null);
        return if (removalPending(record)) record.id else null;
    }

    fn removalPending(record: *const Record) bool {
        return record.visible and record.authorization == .removing;
    }

    pub fn count(self: *const Runtime, kind: Kind) usize {
        var result: usize = 0;
        for (self.records) |entry| if (entry) |record|
            if (record.kind == kind) {
                result += 1;
            };
        return result;
    }

    pub fn automaticCapacityAvailable(self: *const Runtime) bool {
        return self.next_id != std.math.maxInt(u64);
    }

    pub fn historyCount(self: *const Runtime) usize {
        var result: usize = 0;
        for (self.records) |entry| if (entry != null) {
            result += 1;
        };
        return result;
    }

    pub fn facts(self: *const Runtime, id: u64) ?Facts {
        const index = self.findIndex(id) orelse return null;
        return factsFromRecord(&self.records[index].?);
    }

    pub fn factsAt(self: *const Runtime, index: usize) ?Facts {
        if (index >= self.records.len) return null;
        const record = &(self.records[index] orelse return null);
        return factsFromRecord(record);
    }

    pub fn findByRoot(self: *const Runtime, root: []const u8) ?Facts {
        const index = self.findIndexByRoot(root) orelse return null;
        return factsFromRecord(&self.records[index].?);
    }

    pub fn historyAt(self: *const Runtime, index: usize) ?HistoryFact {
        if (index >= self.records.len) return null;
        const record = self.records[index] orelse return null;
        return .{
            .id = record.id,
            .epoch = record.epoch,
            .kind = record.kind,
            .canonical_root = record.canonical_root,
            .display_name = record.display_name_storage[0..record.display_name_len],
            .visible = record.visible,
            .recent_order = record.recent_order,
            .project_entry = record.project_entry,
            .project_pinned = record.project_pinned,
        };
    }

    pub fn bindingAt(self: *const Runtime, index: usize) ?struct {
        id: u64,
        epoch: u64,
        canonical_root: []const u8,
    } {
        const fact = self.factsAt(index) orelse return null;
        return .{ .id = fact.id, .epoch = fact.epoch, .canonical_root = fact.canonical_root };
    }

    pub fn binding(self: *const Runtime, id: u64) ?Binding {
        const fact = self.facts(id) orelse return null;
        return .{
            .id = fact.id,
            .epoch = fact.epoch,
            .canonical_root = fact.canonical_root,
        };
    }

    pub fn visibleManualBindingAt(self: *const Runtime, index: usize) ?Binding {
        const fact = self.factsAt(index) orelse return null;
        if (fact.kind != .manual or !fact.visible) return null;
        return .{
            .id = fact.id,
            .epoch = fact.epoch,
            .canonical_root = fact.canonical_root,
        };
    }

    pub fn automaticBindingAt(self: *const Runtime, index: usize) ?Binding {
        const fact = self.factsAt(index) orelse return null;
        if (fact.kind != .automatic) return null;
        return .{
            .id = fact.id,
            .epoch = fact.epoch,
            .canonical_root = fact.canonical_root,
        };
    }

    pub fn filePreviewAuthorized(
        self: *const Runtime,
        id: u64,
        epoch: u64,
        canonical_root: []const u8,
    ) bool {
        const fact = self.facts(id) orelse return false;
        return fact.epoch == epoch and fact.authorization == .available and
            std.mem.eql(u8, fact.canonical_root, canonical_root);
    }

    pub fn taskCreateAuthority(
        self: *const Runtime,
        id: u64,
        expected_epoch: u64,
        allow_unowned_automatic: bool,
    ) Error!TaskAuthority {
        const fact = self.facts(id) orelse return error.UnknownWorkspace;
        if (expected_epoch == 0 or expected_epoch != fact.epoch)
            return error.WorkspaceEpochMismatch;
        if (fact.kind == .automatic and
            (!allow_unowned_automatic or fact.automatic_task_id != 0))
            return error.WorkspaceUnavailable;
        if (fact.kind == .manual and !fact.visible)
            return error.WorkspaceUnavailable;
        if (fact.authorization == .removing)
            return error.WorkspaceRemovalInProgress;
        if (fact.authorization != .available)
            return error.WorkspaceUnavailable;
        return taskAuthorityFromFacts(fact);
    }

    pub fn taskRunAuthority(
        self: *const Runtime,
        id: u64,
        expected_epoch: u64,
    ) Error!TaskAuthority {
        const fact = self.facts(id) orelse return error.WorkspaceUnavailable;
        if (fact.kind == .manual and !fact.visible)
            return error.WorkspaceUnavailable;
        if (fact.authorization == .removing)
            return error.WorkspaceRemovalInProgress;
        if (fact.authorization != .available)
            return error.WorkspaceUnavailable;
        if (fact.epoch != expected_epoch) return error.WorkspaceEpochMismatch;
        return taskAuthorityFromFacts(fact);
    }

    /// Whether the directory of this Workspace is still looked for.
    pub fn checking(self: *const Runtime, id: u64, epoch: u64) bool {
        const fact = self.facts(id) orelse return false;
        return fact.authorization == .checking and fact.epoch == epoch;
    }

    /// Whether a message may be taken for a Task here: also while the
    /// directory is looked for, and then it waits and uses nothing of it.
    pub fn taskInputAuthority(self: *const Runtime, id: u64, expected_epoch: u64) Error!void {
        if (!self.checking(id, expected_epoch)) _ = try self.taskRunAuthority(id, expected_epoch);
    }

    pub fn recoveryBinding(self: *const Runtime, id: u64) ?TaskAuthority {
        const fact = self.facts(id) orelse return null;
        return taskAuthorityFromFacts(fact);
    }

    pub fn recoveryAuthority(
        self: *const Runtime,
        id: u64,
        expected_epoch: u64,
        expected_root: ?[]const u8,
        task_id: u64,
    ) RecoveryAuthority {
        const fact = self.facts(id) orelse return .{};
        return .{
            .canonical_root = fact.canonical_root,
            .kind = fact.kind,
            .identity_exact = fact.authorization == .available and
                fact.epoch == expected_epoch and
                (expected_root == null or
                    std.mem.eql(u8, fact.canonical_root, expected_root.?)),
            .automatic_owner_exact = fact.kind != .automatic or
                fact.automatic_task_id == task_id,
            .exists = true,
        };
    }

    pub fn prepareOpen(
        self: *Runtime,
        workspace_root: []const u8,
        trust_input: TrustInput,
        sensitive: []const u8,
        storage: Storage,
        authority: OpenAuthority,
    ) Error!OpenPreparation {
        // Preserve Product Control's existing identity discipline: an open
        // attempt consumes an order before validating its candidate. Only a
        // prepared candidate can roll that order back after durable failure.
        const recent_order = try self.takeRecentOrder();
        if (!std.fs.path.isAbsolute(workspace_root)) return error.InvalidWorkspace;
        const canonical = std.Io.Dir.realPathFileAbsoluteAlloc(
            self.io,
            workspace_root,
            self.allocator,
        ) catch return error.InvalidWorkspace;
        defer self.allocator.free(canonical);
        if (canonical.len > self.max_workspace_bytes) return error.ProjectionCapacity;
        const workspace_stat = std.Io.Dir.cwd().statFile(self.io, canonical, .{}) catch
            return error.InvalidWorkspace;
        if (workspace_stat.kind != .directory or authority.automaticContains(canonical))
            return error.InvalidWorkspace;

        var canonical_temporary: ?[:0]u8 = null;
        defer if (canonical_temporary) |root| self.allocator.free(root);
        switch (trust_input) {
            .explicitly_trusted => {},
            .temporary => |root| {
                if (!std.fs.path.isAbsolute(root)) return error.InvalidWorkspace;
                const temporary = std.Io.Dir.realPathFileAbsoluteAlloc(
                    self.io,
                    root,
                    self.allocator,
                ) catch return error.InvalidWorkspace;
                canonical_temporary = temporary;
                if (temporary.len > self.max_workspace_bytes)
                    return error.ProjectionCapacity;
                const stat = std.Io.Dir.cwd().statFile(self.io, temporary, .{}) catch
                    return error.InvalidWorkspace;
                if (stat.kind != .directory) return error.InvalidWorkspace;
                if (!pathWithin(temporary, canonical)) return error.WorkspaceNotTrusted;
            },
        }

        if (self.findIndexByRoot(canonical)) |index| {
            const record = &self.records[index].?;
            if (record.kind == .automatic) return error.InvalidWorkspace;
            if (record.authorization == .removing)
                return error.WorkspaceRemovalInProgress;
            const reopening_removed = !record.visible;
            if (reopening_removed and record.epoch == std.math.maxInt(u64))
                return error.WorkspaceEpochExhausted;
            const retain_authorization = record.visible and record.authorization == .available;
            const next_temporary = if (!retain_authorization and canonical_temporary != null)
                try storage.copy(canonical_temporary.?, self.max_workspace_bytes)
            else
                null;
            const previous = ExistingState{
                .trust = record.trust,
                .trust_replaced = !retain_authorization,
                .authorization = record.authorization,
                .visible = record.visible,
                .epoch = record.epoch,
                .recent_order = record.recent_order,
                .project_entry = record.project_entry,
                .project_pinned = record.project_pinned,
            };
            if (!retain_authorization) {
                record.trust = if (next_temporary) |root|
                    .{ .temporary = root }
                else
                    .explicitly_trusted;
            }
            record.authorization = .available;
            record.visible = true;
            if (authority.intent == .project) record.project_entry = true;
            record.recent_order = recent_order;
            if (reopening_removed) record.epoch += 1;
            return .{
                .index = index,
                .recent_order = recent_order,
                .previous = .{ .existing = previous },
            };
        }

        var slot: ?usize = null;
        var replaced: ?Record = null;
        for (self.records, 0..) |*entry, index| {
            const record = &(entry.* orelse continue);
            if (record.kind != .manual or record.visible or record.project_entry or !authority.reusable(record.id))
                continue;
            replaced = record.*;
            entry.* = null;
            slot = index;
            break;
        }
        var restore_replaced = true;
        errdefer {
            if (restore_replaced) {
                if (slot) |index| self.records[index] = replaced;
            }
        }
        if (slot == null) slot = findEmpty(self.records);
        const target = slot orelse try self.reserveSlot();
        if (!authority.allocation_allowed) return error.WorkspaceIdentityUntrusted;
        if (self.next_id == 0 or self.next_id == std.math.maxInt(u64))
            return error.WorkspaceIdentityExhausted;

        const owned_root = try storage.copy(canonical, self.max_workspace_bytes);
        errdefer storage.free(owned_root);
        const projected_root = try storage.project(canonical, self.max_workspace_bytes, sensitive);
        errdefer storage.free(projected_root.value);
        const base_name = std.fs.path.basename(canonical);
        const display_name = try storage.project(
            if (base_name.len == 0) canonical else base_name,
            self.max_workspace_bytes,
            sensitive,
        );
        errdefer storage.free(display_name.value);
        const owned_temporary = if (canonical_temporary) |root|
            try storage.copy(root, self.max_workspace_bytes)
        else
            null;
        errdefer if (owned_temporary) |root| storage.free(root);

        const previous_next_id = self.next_id;
        self.next_id += 1;
        self.records[target] = .{
            .id = previous_next_id,
            .canonical_root = owned_root,
            .projected_root_storage = projected_root.value,
            .projected_root_len = projected_root.value.len,
            .display_name_storage = display_name.value,
            .display_name_len = display_name.value.len,
            .projection_redacted = projected_root.redacted or display_name.redacted,
            .trust = if (owned_temporary) |root| .{ .temporary = root } else .explicitly_trusted,
            .recent_order = recent_order,
            .project_entry = authority.intent == .project,
        };
        restore_replaced = false;
        return .{
            .index = target,
            .recent_order = recent_order,
            .previous = .{ .created = .{
                .next_workspace_id = previous_next_id,
                .replaced = replaced,
            } },
        };
    }

    pub fn preparedFacts(self: *const Runtime, preparation: *const OpenPreparation) Facts {
        std.debug.assert(preparation.active);
        return factsFromRecord(&self.records[preparation.index].?);
    }

    pub fn rollbackOpen(self: *Runtime, preparation: *OpenPreparation, storage: Storage) void {
        std.debug.assert(preparation.active);
        self.next_recent_order = preparation.recent_order;
        switch (preparation.previous) {
            .existing => |previous| {
                const record = &self.records[preparation.index].?;
                if (previous.trust_replaced and record.trust == .temporary) storage.free(record.trust.temporary);
                record.trust = previous.trust;
                record.authorization = previous.authorization;
                record.visible = previous.visible;
                record.project_entry = previous.project_entry;
                record.project_pinned = previous.project_pinned;
                record.epoch = previous.epoch;
                record.recent_order = previous.recent_order;
            },
            .created => |previous| {
                var record = self.records[preparation.index].?;
                self.records[preparation.index] = null;
                deinitRecord(&record, storage);
                self.records[preparation.index] = previous.replaced;
                self.next_id = previous.next_workspace_id;
            },
        }
        preparation.active = false;
    }

    /// Returns the id of a displaced hidden binding, if any.
    pub fn commitOpen(
        self: *Runtime,
        preparation: *OpenPreparation,
        storage: Storage,
    ) ?u64 {
        _ = self;
        std.debug.assert(preparation.active);
        const displaced = switch (preparation.previous) {
            .existing => |previous| blk: {
                if (previous.trust_replaced and previous.trust == .temporary) storage.free(previous.trust.temporary);
                break :blk null;
            },
            .created => |previous| if (previous.replaced) |value| blk: {
                var replaced = value;
                const id = replaced.id;
                deinitRecord(&replaced, storage);
                break :blk id;
            } else null,
        };
        preparation.active = false;
        return displaced;
    }

    /// A project entry and the pin it carries. Removing the entry drops the
    /// pin; restoring this value puts both back.
    pub const ProjectEntry = struct { entry: bool, pinned: bool };

    pub fn setProjectEntry(self: *Runtime, id: u64, expected_epoch: u64, entry: bool) Error!ProjectEntry {
        const record = try self.projectRecord(id, expected_epoch);
        const previous: ProjectEntry = .{ .entry = record.project_entry, .pinned = record.project_pinned };
        record.project_entry = entry;
        if (!entry) record.project_pinned = false;
        return previous;
    }

    /// Undoes `setProjectEntry` or `setProjectPinned` after a later step of
    /// the same mutation failed.
    pub fn restoreProjectEntry(self: *Runtime, id: u64, previous: ProjectEntry) void {
        const index = self.findIndex(id) orelse unreachable;
        const record = &self.records[index].?;
        std.debug.assert(previous.entry or !previous.pinned);
        record.project_entry = previous.entry;
        record.project_pinned = previous.pinned;
    }

    /// Returns whether this operation installed a new entry.
    pub fn ensureProjectEntry(self: *Runtime, id: u64, expected_epoch: u64) Error!bool {
        return !(try self.setProjectEntry(id, expected_epoch, true)).entry;
    }

    /// Pins or unpins a project. Only a current project entry can be pinned;
    /// unpinning one that has none already holds.
    pub fn setProjectPinned(self: *Runtime, id: u64, expected_epoch: u64, pinned: bool) Error!ProjectEntry {
        const record = try self.projectRecord(id, expected_epoch);
        const previous: ProjectEntry = .{ .entry = record.project_entry, .pinned = record.project_pinned };
        if (pinned and !record.project_entry) return error.UnknownWorkspace;
        record.project_pinned = pinned;
        return previous;
    }

    fn projectRecord(self: *Runtime, id: u64, expected_epoch: u64) Error!*Record {
        const index = self.findIndex(id) orelse return error.UnknownWorkspace;
        const record = &self.records[index].?;
        if (record.kind != .manual or !record.visible) return error.UnknownWorkspace;
        if (expected_epoch == 0 or record.epoch != expected_epoch) return error.WorkspaceEpochMismatch;
        if (record.authorization == .removing) return error.WorkspaceRemovalInProgress;
        return record;
    }

    pub fn prepareRemoval(
        self: *Runtime,
        id: u64,
        expected_epoch: u64,
    ) Error!RemovalPreparation {
        const index = self.findIndex(id) orelse return error.UnknownWorkspace;
        const record = &self.records[index].?;
        if (record.kind != .manual or !record.visible) return error.UnknownWorkspace;
        if (expected_epoch == 0 or record.epoch != expected_epoch)
            return error.WorkspaceEpochMismatch;
        if (record.authorization == .removing) return error.WorkspaceRemovalInProgress;
        if (record.epoch == std.math.maxInt(u64)) return error.WorkspaceEpochExhausted;
        const preparation: RemovalPreparation = .{
            .index = index,
            .epoch = record.epoch + 1,
            .previous_epoch = record.epoch,
            .previous_authorization = record.authorization,
            .previous_failure = record.last_removal_failure,
        };
        record.epoch = preparation.epoch;
        record.was_available = record.authorization == .available;
        record.authorization = .removing;
        record.last_removal_failure = .none;
        return preparation;
    }

    pub fn preparedRemovalFacts(
        self: *const Runtime,
        preparation: *const RemovalPreparation,
    ) Facts {
        std.debug.assert(preparation.active);
        return factsFromRecord(&self.records[preparation.index].?);
    }

    pub fn rollbackRemoval(self: *Runtime, preparation: *RemovalPreparation) void {
        std.debug.assert(preparation.active);
        const record = &self.records[preparation.index].?;
        record.epoch = preparation.previous_epoch;
        record.authorization = preparation.previous_authorization;
        record.last_removal_failure = preparation.previous_failure;
        preparation.active = false;
    }

    pub fn commitRemoval(_: *Runtime, preparation: *RemovalPreparation) void {
        std.debug.assert(preparation.active);
        preparation.active = false;
    }

    pub fn failRemovalStart(self: *Runtime, id: u64) void {
        const index = self.findIndex(id) orelse unreachable;
        const record = &self.records[index].?;
        std.debug.assert(record.authorization == .removing);
        keepAfterRemoval(record);
    }

    /// Its removal failed. What was not `available` before is looked for again:
    /// an answer that came meanwhile was about the epoch before.
    fn keepAfterRemoval(record: *Record) void {
        record.authorization = if (record.was_available) .available else .checking;
        record.check = if (record.was_available) .none else .wanted;
        record.last_removal_failure = .task_close_failed;
    }

    pub fn applyRemovalState(self: *Runtime, id: u64, state: RemovalState) bool {
        const index = self.findIndex(id) orelse return false;
        const record = &self.records[index].?;
        if (!removalPending(record)) return false;
        switch (state) {
            .pending => return false,
            .close_failed => keepAfterRemoval(record),
            .ready => {
                record.authorization = .reauthorization_required;
                record.visible = false;
                record.project_entry = false;
                record.project_pinned = false;
            },
        }
        return true;
    }

    pub fn prepareOrder(self: *Runtime, id: u64) Error!OrderPreparation {
        const index = self.findIndex(id) orelse return error.UnknownWorkspace;
        const record = &self.records[index].?;
        const recent_order = try self.takeRecentOrder();
        return .{
            .index = index,
            .recent_order = recent_order,
            .workspace_id = id,
            .previous_order = record.recent_order,
        };
    }

    pub fn applyOrder(self: *Runtime, preparation: *OrderPreparation) void {
        std.debug.assert(preparation.active);
        self.records[preparation.index].?.recent_order = preparation.recent_order;
    }

    pub fn commitOrder(_: *Runtime, preparation: *OrderPreparation) void {
        std.debug.assert(preparation.active);
        preparation.active = false;
    }

    pub fn rollbackOrder(self: *Runtime, preparation: *OrderPreparation) void {
        std.debug.assert(preparation.active);
        if (self.records[preparation.index]) |*record| {
            if (record.id == preparation.workspace_id and record.recent_order == preparation.recent_order)
                record.recent_order = preparation.previous_order;
        }
        if (self.next_recent_order - 1 == preparation.recent_order)
            self.next_recent_order = preparation.recent_order;
        preparation.active = false;
    }

    pub fn prepareAutomatic(
        self: *Runtime,
        sensitive: []const u8,
        storage: Storage,
        allocation_allowed: bool,
    ) Error!PreparedAutomaticWorkspace {
        if (!allocation_allowed) return error.WorkspaceIdentityUntrusted;
        // Opening it could hold the main thread for as long as the check.
        if (self.automaticRootChecking()) return error.WorkspaceUnavailable;
        const allocator = if (self.automatic_allocator) |*value| value else return error.WorkspaceUnavailable;
        var cause: ?anyerror = null;
        allocator.open(&cause) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.root_failure = .{ .stage = .open, .err = cause orelse err };
                self.markAutomaticRootUnavailable();
                return error.WorkspaceUnavailable;
            },
        };
        const target = try self.reserveSlot();
        std.debug.assert(self.pending_automatic[target] == null);
        var allocation = allocator.allocate() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidAutomaticRoot => return error.InvalidWorkspace,
            error.RootUnavailable, error.AllocationUnavailable => {
                self.markAutomaticRootUnavailable();
                return error.WorkspaceUnavailable;
            },
        };
        errdefer _ = allocator.rollback(&allocation);
        const canonical_root = allocation.path();
        if (!std.fs.path.isAbsolute(canonical_root) or
            canonical_root.len > self.max_workspace_bytes or
            !std.unicode.utf8ValidateSlice(canonical_root) or
            self.findIndexByRoot(canonical_root) != null)
            return error.InvalidWorkspace;
        if (self.next_id == 0 or self.next_id == std.math.maxInt(u64))
            return error.WorkspaceIdentityExhausted;
        const owned_root = try storage.copy(canonical_root, self.max_workspace_bytes);
        errdefer storage.free(owned_root);
        const projected_root = try storage.project(
            canonical_root,
            self.max_workspace_bytes,
            sensitive,
        );
        errdefer storage.free(projected_root.value);
        const display_name = try storage.project(
            "Automatic workspace",
            self.max_workspace_bytes,
            sensitive,
        );
        errdefer storage.free(display_name.value);
        const temporary = try storage.copy(canonical_root, self.max_workspace_bytes);
        errdefer storage.free(temporary);
        const id = self.next_id;
        self.next_id += 1;
        self.records[target] = .{
            .id = id,
            .kind = .automatic,
            .canonical_root = owned_root,
            .projected_root_storage = projected_root.value,
            .projected_root_len = projected_root.value.len,
            .display_name_storage = display_name.value,
            .display_name_len = display_name.value.len,
            .projection_redacted = projected_root.redacted or display_name.redacted,
            .trust = .{ .temporary = temporary },
            .visible = false,
            .recent_order = 0,
        };
        self.pending_automatic[target] = allocation;
        return .{ .index = target, .workspace_id = id };
    }

    pub fn preparedAutomaticFacts(
        self: *const Runtime,
        preparation: *const PreparedAutomaticWorkspace,
    ) Facts {
        std.debug.assert(preparation.active and preparation.index < self.records.len);
        const record = &self.records[preparation.index].?;
        std.debug.assert(record.id == preparation.workspace_id and record.kind == .automatic);
        std.debug.assert(self.pending_automatic[preparation.index] != null);
        return factsFromRecord(record);
    }

    pub fn completeAutomatic(self: *Runtime, preparation: *PreparedAutomaticWorkspace) void {
        std.debug.assert(preparation.active and preparation.index < self.records.len);
        const record = &self.records[preparation.index].?;
        std.debug.assert(record.id == preparation.workspace_id and record.kind == .automatic);
        var allocation = self.pending_automatic[preparation.index].?;
        self.pending_automatic[preparation.index] = null;
        allocation.deinit();
        preparation.active = false;
    }

    pub fn rollbackPreparedAutomatic(
        self: *Runtime,
        preparation: *PreparedAutomaticWorkspace,
        storage: Storage,
    ) bool {
        std.debug.assert(preparation.active and preparation.index < self.records.len);
        var record = self.records[preparation.index].?;
        std.debug.assert(record.id == preparation.workspace_id and record.kind == .automatic);
        var allocation = self.pending_automatic[preparation.index].?;
        self.records[preparation.index] = null;
        self.pending_automatic[preparation.index] = null;
        deinitRecord(&record, storage);
        const allocator = if (self.automatic_allocator) |*value| value else unreachable;
        const deleted = allocator.rollback(&allocation);
        preparation.active = false;
        return deleted;
    }

    pub fn abandonPreparedAutomatic(
        self: *Runtime,
        preparation: *PreparedAutomaticWorkspace,
        storage: Storage,
    ) void {
        std.debug.assert(preparation.active and preparation.index < self.records.len);
        var record = self.records[preparation.index].?;
        std.debug.assert(record.id == preparation.workspace_id and record.kind == .automatic);
        var allocation = self.pending_automatic[preparation.index].?;
        self.records[preparation.index] = null;
        self.pending_automatic[preparation.index] = null;
        deinitRecord(&record, storage);
        allocation.deinit();
        preparation.active = false;
    }

    pub fn setAutomaticOwner(self: *Runtime, id: u64, task_id: u64) void {
        const index = self.findIndex(id) orelse unreachable;
        const record = &self.records[index].?;
        std.debug.assert(record.kind == .automatic and record.automatic_task_id == 0);
        record.automatic_task_id = task_id;
    }

    pub fn releaseAutomatic(self: *Runtime, id: u64, storage: Storage) void {
        const index = self.findIndex(id) orelse unreachable;
        std.debug.assert(self.pending_automatic[index] == null);
        var record = self.records[index].?;
        std.debug.assert(record.kind == .automatic);
        self.records[index] = null;
        deinitRecord(&record, storage);
    }

    pub fn takeAutomatic(self: *Runtime, id: u64) ?RemovedAutomatic {
        const index = self.findIndex(id) orelse return null;
        std.debug.assert(self.pending_automatic[index] == null);
        const record = self.records[index].?;
        if (record.kind != .automatic) return null;
        self.records[index] = null;
        return .{ .index = index, .record = record };
    }

    pub fn rollbackAutomatic(self: *Runtime, removed: *RemovedAutomatic) void {
        std.debug.assert(removed.active and self.records[removed.index] == null);
        self.records[removed.index] = removed.record;
        removed.active = false;
    }

    pub fn commitAutomaticRemoval(
        _: *Runtime,
        removed: *RemovedAutomatic,
        storage: Storage,
    ) void {
        std.debug.assert(removed.active);
        deinitRecord(&removed.record, storage);
        removed.active = false;
    }

    /// The next directory to look for, by `cursor` from 0.
    pub fn nextWantedCheck(self: *const Runtime, cursor: *usize) ?CheckRequest {
        while (cursor.* < self.records.len) {
            defer cursor.* += 1;
            const record = &(self.records[cursor.*] orelse continue);
            if (record.check == .wanted)
                return .{ .subject = .{ .workspace = .{ .id = record.id, .epoch = record.epoch } }, .path = record.canonical_root };
        }
        if (cursor.* > self.records.len) return null;
        cursor.* += 1;
        if (self.automatic_root_check != .wanted) return null;
        return .{ .subject = .{ .automatic_root = self.automatic_root_configuration.generation }, .path = self.automaticRootPath() orelse return null };
    }

    pub fn noteCheckAsked(self: *Runtime, subject: CheckSubject) void {
        switch (subject) {
            .workspace => |workspace| self.records[self.findIndex(workspace.id) orelse return].?.check = .asked,
            .automatic_root => self.automatic_root_check = .asked,
        }
    }

    /// Takes the answer: what stopped the directory from being found, or null.
    /// False when it is about nothing any more.
    pub fn settleCheck(self: *Runtime, subject: CheckSubject, failure: ?anyerror, storage: Storage) bool {
        switch (subject) {
            .workspace => |workspace| {
                const record = &self.records[self.findIndex(workspace.id) orelse return false].?;
                if (record.epoch != workspace.epoch or record.check == .none) return false;
                record.check = .none;
                // Chosen again meanwhile, or on its way out.
                if (record.authorization != .checking and record.authorization != .reauthorization_required) return false;
                record.authorization = if (failure == null) .available else .reauthorization_required;
                // One a person chose and still has is trusted as before. One
                // only taken off the project list is too: it stays a working
                // directory.
                if (failure == null and self.restores_chosen and record.trust == .temporary) {
                    storage.free(record.trust.temporary);
                    record.trust = .explicitly_trusted;
                }
            },
            .automatic_root => |generation| {
                if (generation != self.automatic_root_configuration.generation or self.automatic_root_check == .none) return false;
                self.forgetAutomaticRootCheck();
                const err = failure orelse return true;
                self.root_failure = .{ .stage = .open, .err = err };
                self.markAutomaticRootUnavailable();
            },
        }
        return true;
    }

    /// Whoever waits is told that a directory still looked for is not
    /// available now. Nothing is decided by it: the answer counts whenever it
    /// comes.
    pub fn stopWaitingForChecks(self: *Runtime) void {
        for (self.records) |*entry| if (entry.*) |*record| {
            if (record.authorization == .checking) record.authorization = .reauthorization_required;
        };
        self.automatic_root_late = self.automatic_root_check != .none;
    }

    pub fn restore(
        self: *Runtime,
        fact: RestoreFact,
        storage: Storage,
    ) Error!void {
        if (fact.project_pinned and !fact.project_entry) return error.InvalidWorkspace;
        const target = try self.reserveSlot();
        const look = fact.kind == .manual and fact.visible and std.fs.path.isAbsolute(fact.canonical_root);
        const canonical_root = try storage.copy(fact.canonical_root, self.max_workspace_bytes);
        errdefer storage.free(canonical_root);
        const projected_root = try storage.copy(fact.canonical_root, self.max_workspace_bytes);
        errdefer storage.free(projected_root);
        const display_name = try storage.copy(fact.display_name, self.max_workspace_bytes);
        errdefer storage.free(display_name);
        const temporary = try storage.copy(fact.canonical_root, self.max_workspace_bytes);
        errdefer storage.free(temporary);
        self.records[target] = .{
            .id = fact.id,
            .kind = fact.kind,
            .epoch = fact.epoch,
            .canonical_root = canonical_root,
            .projected_root_storage = projected_root,
            .projected_root_len = projected_root.len,
            .display_name_storage = display_name,
            .display_name_len = display_name.len,
            .trust = .{ .temporary = temporary },
            .authorization = if (fact.kind == .automatic) .available else if (look) .checking else .reauthorization_required,
            .check = if (look) .wanted else .none,
            .visible = fact.visible,
            .recent_order = fact.recent_order,
            .project_entry = fact.project_entry,
            .project_pinned = fact.project_pinned,
        };
    }

    pub fn restoreIdentity(self: *Runtime, next_id: u64, next_recent_order: u64) void {
        self.next_id = next_id;
        self.next_recent_order = next_recent_order;
    }

    /// Raises the identity allocator above ids still referenced by other
    /// owners' durable records, so a lost or older history cannot hand a new
    /// Workspace an id that older Skill records already claim.
    pub fn reserveIdentity(self: *Runtime, highest_referenced_id: u64) void {
        // An exhausted reference makes every later allocation fail closed
        // through the existing identity check instead of wrapping around.
        self.next_id = if (highest_referenced_id == std.math.maxInt(u64))
            std.math.maxInt(u64)
        else
            @max(self.next_id, highest_referenced_id + 1);
    }

    pub fn identity(self: *const Runtime) struct {
        next_id: u64,
        next_recent_order: u64,
    } {
        return .{
            .next_id = self.next_id,
            .next_recent_order = self.next_recent_order,
        };
    }

    pub fn reset(self: *Runtime, storage: Storage) void {
        for (self.records, self.pending_automatic) |*entry, *pending| {
            if (pending.*) |*allocation| allocation.deinit();
            pending.* = null;
            var record = entry.* orelse continue;
            deinitRecord(&record, storage);
            entry.* = null;
        }
        self.next_id = 1;
        self.next_recent_order = 1;
    }

    /// True when any projected text was rewritten.
    pub fn redactNoFail(self: *Runtime, credential: []const u8, storage: Storage) bool {
        if (credential.len == 0) return false;
        var rewrote = false;
        for (self.records) |*entry| {
            const record = &(entry.* orelse continue);
            const root_redacted = storage.redact_fn(
                storage.context,
                record.projected_root_storage,
                &record.projected_root_len,
                credential,
            );
            const name_redacted = storage.redact_fn(
                storage.context,
                record.display_name_storage,
                &record.display_name_len,
                credential,
            );
            record.projection_redacted = root_redacted or name_redacted or
                record.projection_redacted;
            rewrote = root_redacted or name_redacted or rewrote;
        }
        return rewrote;
    }

    pub fn setAutomaticOwnerFromRestore(self: *Runtime, workspace_id: u64, task_id: u64) void {
        const index = self.findIndex(workspace_id) orelse return;
        const record = &self.records[index].?;
        if (record.kind == .automatic) record.automatic_task_id = task_id;
    }

    pub fn removeAt(self: *Runtime, index: usize, storage: Storage) void {
        std.debug.assert(self.pending_automatic[index] == null);
        var record = self.records[index] orelse return;
        self.records[index] = null;
        deinitRecord(&record, storage);
    }

    fn takeRecentOrder(self: *Runtime) Error!u64 {
        if (self.next_recent_order == 0 or
            self.next_recent_order == std.math.maxInt(u64))
            return error.WorkspaceOrderExhausted;
        const result = self.next_recent_order;
        self.next_recent_order += 1;
        return result;
    }

    fn findIndex(self: *const Runtime, id: u64) ?usize {
        if (id == 0) return null;
        for (self.records, 0..) |entry, index| if (entry) |record|
            if (record.id == id) return index;
        return null;
    }

    fn findIndexByRoot(self: *const Runtime, root: []const u8) ?usize {
        for (self.records, 0..) |entry, index| if (entry) |record|
            if (automatic_root.pathEqual(record.canonical_root, root)) return index;
        return null;
    }
};

fn factsFromRecord(record: *const Record) Facts {
    return .{
        .id = record.id,
        .kind = record.kind,
        .automatic_task_id = record.automatic_task_id,
        .epoch = record.epoch,
        .canonical_root = record.canonical_root,
        .projected_root = record.projected_root_storage[0..record.projected_root_len],
        .display_name = record.display_name_storage[0..record.display_name_len],
        .projection_redacted = record.projection_redacted,
        .trust = switch (record.trust) {
            .explicitly_trusted => .explicitly_trusted,
            .temporary => |root| .{ .temporary = root },
        },
        .authorization = record.authorization,
        .last_removal_failure = record.last_removal_failure,
        .visible = record.visible,
        .recent_order = record.recent_order,
        .project_entry = record.project_entry,
        .project_pinned = record.project_pinned,
    };
}

fn taskAuthorityFromFacts(fact: Facts) TaskAuthority {
    return .{
        .id = fact.id,
        .epoch = fact.epoch,
        .kind = fact.kind,
        .canonical_root = fact.canonical_root,
        .trust = fact.trust,
    };
}

fn deinitRecord(record: *Record, storage: Storage) void {
    storage.free(record.canonical_root);
    storage.free(record.projected_root_storage);
    storage.free(record.display_name_storage);
    if (record.trust == .temporary) storage.free(record.trust.temporary);
    record.* = undefined;
}

fn findEmpty(records: []?Record) ?usize {
    for (records, 0..) |entry, index| if (entry == null) return index;
    return null;
}

fn pathWithin(parent: []const u8, child: []const u8) bool {
    return automatic_root.pathWithin(parent, child);
}

pub const testing = if (builtin.is_test) struct {
    pub fn installAutomaticRoot(runtime: *Runtime, root: *AutomaticRoot) void {
        std.debug.assert(runtime.automatic_allocator == null);
        runtime.automatic_allocator = automatic_root.Allocator.init(root);
    }

    pub fn invalidateAutomaticRoot(runtime: *Runtime) void {
        runtime.markAutomaticRootUnavailable();
    }

    /// As a start with a root the person chose, once it has been asked about.
    pub fn askAboutAutomaticRoot(runtime: *Runtime) CheckSubject {
        runtime.automatic_root_check = .asked;
        return .{ .automatic_root = runtime.automatic_root_configuration.generation };
    }

    pub const OwnedRecord = struct {
        id: u64,
        kind: Kind = .manual,
        automatic_task_id: u64 = 0,
        epoch: u64 = 1,
        canonical_root: []u8,
        projected_root_storage: []u8,
        projected_root_len: usize,
        display_name_storage: []u8,
        display_name_len: usize,
        temporary_root: ?[]u8 = null,
        authorization: Authorization = .available,
        last_removal_failure: RemovalFailure = .none,
        visible: bool = true,
        recent_order: u64,
        projection_redacted: bool = false,
    };

    pub fn installOwned(runtime: *Runtime, index: usize, input: OwnedRecord) void {
        std.debug.assert(index < runtime.records.len and runtime.records[index] == null);
        runtime.records[index] = .{
            .id = input.id,
            .kind = input.kind,
            .automatic_task_id = input.automatic_task_id,
            .epoch = input.epoch,
            .canonical_root = input.canonical_root,
            .projected_root_storage = input.projected_root_storage,
            .projected_root_len = input.projected_root_len,
            .display_name_storage = input.display_name_storage,
            .display_name_len = input.display_name_len,
            .projection_redacted = input.projection_redacted,
            .trust = if (input.temporary_root) |root|
                .{ .temporary = root }
            else
                .explicitly_trusted,
            .authorization = input.authorization,
            .last_removal_failure = input.last_removal_failure,
            .visible = input.visible,
            .project_entry = input.kind == .manual and input.visible,
            .recent_order = input.recent_order,
        };
    }

    pub fn setIdentity(runtime: *Runtime, next_id: u64, next_recent_order: u64) void {
        runtime.restoreIdentity(next_id, next_recent_order);
    }

    pub fn setAuthorization(runtime: *Runtime, id: u64, value: Authorization) void {
        const index = runtime.findIndex(id) orelse unreachable;
        runtime.records[index].?.authorization = value;
    }

    pub fn makeAutomatic(runtime: *Runtime, id: u64, task_id: u64) void {
        const index = runtime.findIndex(id) orelse unreachable;
        const record = &runtime.records[index].?;
        record.kind = .automatic;
        record.automatic_task_id = task_id;
        record.visible = false;
        record.project_entry = false;
        record.project_pinned = false;
        record.recent_order = 0;
    }

    pub fn overwriteProjectedRoot(runtime: *Runtime, id: u64, value: []const u8) void {
        const index = runtime.findIndex(id) orelse unreachable;
        const record = &runtime.records[index].?;
        std.debug.assert(value.len <= record.projected_root_storage.len);
        @memcpy(record.projected_root_storage[0..value.len], value);
        record.projected_root_len = value.len;
        record.projection_redacted = false;
    }

    pub fn projectedRoot(runtime: *const Runtime, id: u64) struct {
        value: []const u8,
        redacted: bool,
    } {
        const index = runtime.findIndex(id) orelse unreachable;
        const record = &runtime.records[index].?;
        return .{
            .value = record.projected_root_storage[0..record.projected_root_len],
            .redacted = record.projection_redacted,
        };
    }
} else struct {};

fn testStorageCopy(_: *anyopaque, value: []const u8, max: usize) StorageError![]u8 {
    if (value.len > max) return error.ProjectionCapacity;
    return std.testing.allocator.dupe(u8, value);
}

fn testStorageProject(
    _: *anyopaque,
    value: []const u8,
    max: usize,
    _: []const u8,
) StorageError!ProjectedText {
    if (value.len > max) return error.ProjectionCapacity;
    return .{
        .value = try std.testing.allocator.dupe(u8, value),
        .redacted = false,
    };
}

fn testStorageFree(_: *anyopaque, value: []u8) void {
    std.testing.allocator.free(value);
}

fn testStorageRedact(_: *anyopaque, _: []u8, _: *usize, _: []const u8) bool {
    return false;
}

fn testAutomaticContains(context: *const anyopaque, path: []const u8) bool {
    const runtime: *const Runtime = @ptrCast(@alignCast(context));
    return runtime.automaticRootContains(path);
}

fn testNeverReusable(_: *const anyopaque, _: u64) bool {
    return false;
}

test "automatic root candidate conflicts preserve old records and allow ancestors" {
    var context: u8 = 0;
    const storage: Storage = .{
        .context = &context,
        .copy_fn = testStorageCopy,
        .project_fn = testStorageProject,
        .free_fn = testStorageFree,
        .redact_fn = testStorageRedact,
    };
    var runtime = try Runtime.init(
        std.testing.allocator,
        std.testing.io,
        4,
        1024,
        .{},
    );
    defer runtime.deinit(storage);
    testing.installOwned(&runtime, 0, .{
        .id = 1,
        .canonical_root = try storage.copy("/manual", 1024),
        .projected_root_storage = try storage.copy("/manual", 1024),
        .projected_root_len = "/manual".len,
        .display_name_storage = try storage.copy("manual", 1024),
        .display_name_len = "manual".len,
        .recent_order = 1,
    });
    testing.installOwned(&runtime, 1, .{
        .id = 2,
        .kind = .automatic,
        .automatic_task_id = 9,
        .canonical_root = try storage.copy("/automatic/0000000000000001", 1024),
        .projected_root_storage = try storage.copy("/automatic/0000000000000001", 1024),
        .projected_root_len = "/automatic/0000000000000001".len,
        .display_name_storage = try storage.copy("automatic", 1024),
        .display_name_len = "automatic".len,
        .visible = false,
        .recent_order = 0,
    });

    try std.testing.expectError(
        error.InvalidWorkspace,
        runtime.validateAutomaticRootCandidate("/manual"),
    );
    try std.testing.expectError(
        error.InvalidWorkspace,
        runtime.validateAutomaticRootCandidate("/automatic/0000000000000001"),
    );
    try std.testing.expectError(
        error.InvalidWorkspace,
        runtime.validateAutomaticRootCandidate("/automatic/0000000000000001/nested"),
    );
    try runtime.validateAutomaticRootCandidate("/automatic");
    try runtime.validateAutomaticRootCandidate("/manual/nested");
}

test "automatic root replacement affects only new allocations and old automatic roots stay non-manual" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "a", .default_dir);
    try tmp.dir.createDir(std.testing.io, "b", .default_dir);
    var root_a_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var root_b_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_a_len = try tmp.dir.realPathFile(std.testing.io, "a", &root_a_storage);
    const root_b_len = try tmp.dir.realPathFile(std.testing.io, "b", &root_b_storage);
    var root_a = try AutomaticRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_a_storage[0..root_a_len],
    );
    defer root_a.deinit();
    var context: u8 = 0;
    const storage: Storage = .{
        .context = &context,
        .copy_fn = testStorageCopy,
        .project_fn = testStorageProject,
        .free_fn = testStorageFree,
        .redact_fn = testStorageRedact,
    };
    var runtime = try Runtime.init(
        std.testing.allocator,
        std.testing.io,
        4,
        std.Io.Dir.max_path_bytes,
        .{ .testing_root = &root_a },
    );
    defer runtime.deinit(storage);

    var first = try runtime.prepareAutomatic("", storage, true);
    const first_path = try std.testing.allocator.dupe(
        u8,
        runtime.preparedAutomaticFacts(&first).canonical_root,
    );
    const first_id = first.id();
    defer std.testing.allocator.free(first_path);
    runtime.completeAutomatic(&first);
    try std.testing.expect(automatic_root.strictPathWithin(
        root_a_storage[0..root_a_len],
        first_path,
    ));

    var root_b = try AutomaticRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_b_storage[0..root_b_len],
    );
    defer root_b.deinit();
    runtime.replaceAutomaticRoot(&root_b);
    var second = try runtime.prepareAutomatic("", storage, true);
    const second_path = runtime.preparedAutomaticFacts(&second).canonical_root;
    try std.testing.expect(automatic_root.strictPathWithin(
        root_b_storage[0..root_b_len],
        second_path,
    ));
    try std.testing.expectEqualStrings(first_path, runtime.facts(first_id).?.canonical_root);
    runtime.completeAutomatic(&second);

    try std.testing.expectError(
        error.InvalidWorkspace,
        runtime.prepareOpen(
            first_path,
            .explicitly_trusted,
            "",
            storage,
            .{
                .context = &runtime,
                .automatic_contains_fn = testAutomaticContains,
                .reusable_fn = testNeverReusable,
            },
        ),
    );
}

test "automatic Workspace preparation owns capacity and settles its private allocation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var canonical_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const canonical_len = try tmp.dir.realPath(std.testing.io, &canonical_storage);
    var root = try AutomaticRoot.open(
        std.testing.io,
        std.testing.allocator,
        canonical_storage[0..canonical_len],
    );
    defer root.deinit();
    var context: u8 = 0;
    const storage: Storage = .{
        .context = &context,
        .copy_fn = testStorageCopy,
        .project_fn = testStorageProject,
        .free_fn = testStorageFree,
        .redact_fn = testStorageRedact,
    };
    var runtime = try Runtime.init(
        std.testing.allocator,
        std.testing.io,
        4,
        std.Io.Dir.max_path_bytes,
        .{ .testing_root = &root },
    );
    defer runtime.deinit(storage);

    var rolled_back = try runtime.prepareAutomatic("", storage, true);
    const rolled_back_facts = runtime.preparedAutomaticFacts(&rolled_back);
    const rolled_back_key = try std.testing.allocator.dupe(
        u8,
        std.fs.path.basename(rolled_back_facts.canonical_root),
    );
    defer std.testing.allocator.free(rolled_back_key);
    try std.testing.expect(runtime.automaticCapacityAvailable());
    var additional = try runtime.prepareAutomatic("", storage, true);
    try std.testing.expect(additional.id() != rolled_back.id());
    try std.testing.expect(runtime.rollbackPreparedAutomatic(&additional, storage));
    try std.testing.expect(runtime.rollbackPreparedAutomatic(&rolled_back, storage));
    try std.testing.expect(runtime.automaticCapacityAvailable());
    try std.testing.expectError(
        error.FileNotFound,
        runtime.automatic_allocator.?.root.dir.?.openDir(
            std.testing.io,
            rolled_back_key,
            .{},
        ),
    );

    var abandoned = try runtime.prepareAutomatic("", storage, true);
    const abandoned_facts = runtime.preparedAutomaticFacts(&abandoned);
    const abandoned_key = try std.testing.allocator.dupe(
        u8,
        std.fs.path.basename(abandoned_facts.canonical_root),
    );
    defer std.testing.allocator.free(abandoned_key);
    runtime.abandonPreparedAutomatic(&abandoned, storage);
    const abandoned_dir = try runtime.automatic_allocator.?.root.dir.?.openDir(
        std.testing.io,
        abandoned_key,
        .{},
    );
    abandoned_dir.close(std.testing.io);

    var completed = try runtime.prepareAutomatic("", storage, true);
    const completed_id = completed.id();
    runtime.completeAutomatic(&completed);
    try std.testing.expect(runtime.automaticCapacityAvailable());
    runtime.releaseAutomatic(completed_id, storage);
    try std.testing.expect(runtime.automaticCapacityAvailable());
}

test "typed authorities invalidate stale Workspace consumers" {
    var context: u8 = 0;
    const storage: Storage = .{
        .context = &context,
        .copy_fn = testStorageCopy,
        .project_fn = testStorageProject,
        .free_fn = testStorageFree,
        .redact_fn = testStorageRedact,
    };
    var runtime = try Runtime.init(
        std.testing.allocator,
        std.testing.io,
        4,
        1024,
        .{},
    );
    defer runtime.deinit(storage);
    testing.installOwned(&runtime, 0, .{
        .id = 1,
        .canonical_root = try storage.copy("/workspace", 1024),
        .projected_root_storage = try storage.copy("/workspace", 1024),
        .projected_root_len = "/workspace".len,
        .display_name_storage = try storage.copy("workspace", 1024),
        .display_name_len = "workspace".len,
        .recent_order = 1,
    });
    testing.installOwned(&runtime, 1, .{
        .id = 2,
        .kind = .automatic,
        .automatic_task_id = 7,
        .canonical_root = try storage.copy("/automatic", 1024),
        .projected_root_storage = try storage.copy("/automatic", 1024),
        .projected_root_len = "/automatic".len,
        .display_name_storage = try storage.copy("automatic", 1024),
        .display_name_len = "automatic".len,
        .visible = false,
        .recent_order = 0,
    });

    try std.testing.expect(runtime.filePreviewAuthorized(1, 1, "/workspace"));
    try std.testing.expect(!runtime.filePreviewAuthorized(1, 2, "/workspace"));
    try std.testing.expectError(
        error.WorkspaceEpochMismatch,
        runtime.taskCreateAuthority(1, 2, false),
    );
    const exact = runtime.recoveryAuthority(1, 1, "/workspace", 9);
    try std.testing.expect(exact.identity_exact and exact.automatic_owner_exact);
    try std.testing.expect(runtime.recoveryAuthority(2, 1, null, 7).automatic_owner_exact);
    try std.testing.expect(!runtime.recoveryAuthority(2, 1, null, 8).automatic_owner_exact);

    testing.setAuthorization(&runtime, 1, .removing);
    try std.testing.expect(!runtime.filePreviewAuthorized(1, 1, "/workspace"));
    try std.testing.expectError(
        error.WorkspaceRemovalInProgress,
        runtime.taskRunAuthority(1, 1),
    );
}

/// `std.testing.io`, except that opening a directory is refused and counted.
const NoDirectoryOpens = struct {
    var opens: usize = 0;
    var table: std.Io.VTable = undefined;

    fn start() std.Io {
        opens = 0;
        table = std.testing.io.vtable.*;
        table.dirOpenDir = refuse;
        return .{ .userdata = std.testing.io.userdata, .vtable = &table };
    }

    fn refuse(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
        opens += 1;
        return error.AccessDenied;
    }
};

fn testRestoredTrust(fact: RestoreFact, restores_chosen: bool) !std.meta.Tag(TrustFact) {
    var context: u8 = 0;
    const storage: Storage = .{
        .context = &context,
        .copy_fn = testStorageCopy,
        .project_fn = testStorageProject,
        .free_fn = testStorageFree,
        .redact_fn = testStorageRedact,
    };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, 1, std.Io.Dir.max_path_bytes, .{});
    defer runtime.deinit(storage);
    runtime.restores_chosen = restores_chosen;
    try runtime.restore(fact, storage);
    // Until it is found, a directory is trusted no more than for one Task.
    try std.testing.expectEqual(.temporary, std.meta.activeTag(runtime.facts(fact.id).?.trust));
    testAnswerChecks(&runtime, std.testing.io, storage);
    return runtime.facts(fact.id).?.trust;
}

/// Looks for every directory that is wanted, as Product Control does.
fn testAnswerChecks(runtime: *Runtime, io: std.Io, storage: Storage) void {
    var cursor: usize = 0;
    while (runtime.nextWantedCheck(&cursor)) |wanted|
        _ = runtime.settleCheck(wanted.subject, if (findChosenDirectory(io, wanted.path)) |_| null else |err| err, storage);
}

test "a directory a person chose is trusted as before after a restart, and no other one is" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "chosen", .default_dir);
    const chosen = try tmp.dir.realPathFileAlloc(io, "chosen", std.testing.allocator);
    defer std.testing.allocator.free(chosen);
    const project: RestoreFact = .{ .id = 7, .epoch = 1, .kind = .manual, .canonical_root = chosen, .display_name = "chosen", .visible = true, .project_entry = true, .recent_order = 1 };
    var directory = project;
    directory.project_entry = false;
    for ([_]RestoreFact{ project, directory }) |fact| {
        try std.testing.expectEqual(.explicitly_trusted, try testRestoredTrust(fact, true));
        // As an automation build has it.
        try std.testing.expectEqual(.temporary, try testRestoredTrust(fact, false));
    }
    var revoked = directory;
    revoked.visible = false;
    try std.testing.expectEqual(.temporary, try testRestoredTrust(revoked, true));
    var automatic = directory;
    automatic.kind = .automatic;
    try std.testing.expectEqual(.temporary, try testRestoredTrust(automatic, true));

    try tmp.dir.deleteDir(io, "chosen");
    try std.testing.expectEqual(.temporary, try testRestoredTrust(project, true));
}

fn testRestoredAuthorization(io: std.Io, canonical_root: []const u8) !Authorization {
    var context: u8 = 0;
    const storage: Storage = .{
        .context = &context,
        .copy_fn = testStorageCopy,
        .project_fn = testStorageProject,
        .free_fn = testStorageFree,
        .redact_fn = testStorageRedact,
    };
    var runtime = try Runtime.init(std.testing.allocator, io, 1, std.Io.Dir.max_path_bytes, .{});
    defer runtime.deinit(storage);
    try runtime.restore(.{
        .id = 7,
        .epoch = 1,
        .kind = .manual,
        .canonical_root = canonical_root,
        .display_name = "chosen",
        .visible = true,
        .project_entry = true,
        .recent_order = 1,
    }, storage);
    try std.testing.expectEqual(Authorization.checking, runtime.facts(7).?.authorization);
    testAnswerChecks(&runtime, io, storage);
    return runtime.facts(7).?.authorization;
}

test "only an answer about the directory as it is now makes it available, whenever it comes" {
    var context: u8 = 0;
    const storage: Storage = .{
        .context = &context,
        .copy_fn = testStorageCopy,
        .project_fn = testStorageProject,
        .free_fn = testStorageFree,
        .redact_fn = testStorageRedact,
    };
    const Step = enum { none, waited, removal_failed, chosen_again };
    for (std.enums.values(Step)) |step| for ([_]?anyerror{ null, error.FileNotFound }) |failure| {
        errdefer std.debug.print("{t}, {?}\n", .{ step, failure });
        var runtime = try Runtime.init(std.testing.allocator, std.testing.io, 1, std.Io.Dir.max_path_bytes, .{});
        defer runtime.deinit(storage);
        try runtime.restore(.{ .id = 7, .epoch = 1, .kind = .manual, .canonical_root = "/chosen", .display_name = "chosen", .visible = true, .project_entry = true, .project_pinned = true, .recent_order = 1 }, storage);
        var cursor: usize = 0;
        const first = runtime.nextWantedCheck(&cursor) orelse return error.TestUnexpectedResult;
        runtime.noteCheckAsked(first.subject);
        cursor = 0;
        try std.testing.expect(runtime.nextWantedCheck(&cursor) == null);
        try std.testing.expectError(error.WorkspaceUnavailable, runtime.taskRunAuthority(7, 1));
        try runtime.taskInputAuthority(7, 1);
        var epoch: u64 = 1;
        var subject = first.subject;
        switch (step) {
            .none => {},
            .waited => {
                runtime.stopWaitingForChecks();
                try std.testing.expectEqual(Authorization.reauthorization_required, runtime.facts(7).?.authorization);
            },
            .removal_failed => {
                var removal = try runtime.prepareRemoval(7, 1);
                runtime.commitRemoval(&removal);
                epoch = 2;
                // The answer that comes meanwhile is about the epoch before.
                try std.testing.expect(!runtime.settleCheck(first.subject, null, storage));
                try std.testing.expect(runtime.applyRemovalState(7, .close_failed));
                try std.testing.expectEqual(Authorization.checking, runtime.facts(7).?.authorization);
                cursor = 0;
                subject = (runtime.nextWantedCheck(&cursor) orelse return error.TestUnexpectedResult).subject;
                runtime.noteCheckAsked(subject);
            },
            .chosen_again => {
                const record = &runtime.records[runtime.findIndex(7).?].?;
                storage.free(record.trust.temporary);
                record.trust = .explicitly_trusted;
                record.authorization = .available;
            },
        }
        try std.testing.expectEqual(step != .chosen_again, runtime.settleCheck(subject, failure, storage));
        const fact = runtime.facts(7).?;
        const found = failure == null or step == .chosen_again;
        try std.testing.expectEqual(if (found) Authorization.available else .reauthorization_required, fact.authorization);
        try std.testing.expectEqual(if (found) std.meta.Tag(TrustFact).explicitly_trusted else .temporary, std.meta.activeTag(fact.trust));
        try std.testing.expect(fact.epoch == epoch and fact.visible and fact.project_entry and fact.project_pinned);
        try std.testing.expect(!runtime.settleCheck(subject, null, storage));
        // One that was available stays so when its removal fails.
        if (!found) continue;
        var removal = try runtime.prepareRemoval(7, epoch);
        runtime.commitRemoval(&removal);
        runtime.failRemovalStart(7);
        try std.testing.expectEqual(Authorization.available, runtime.facts(7).?.authorization);
    };
}

/// As above, with every directory refused and none asked for.
fn testRestoredUnopened(canonical_root: []const u8) !Authorization {
    const authorization = try testRestoredAuthorization(NoDirectoryOpens.start(), canonical_root);
    try std.testing.expectEqual(@as(usize, 0), NoDirectoryOpens.opens);
    return authorization;
}

test "a restored directory is found again without being opened" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "chosen", .default_dir);
    const chosen = try tmp.dir.realPathFileAlloc(io, "chosen", std.testing.allocator);
    defer std.testing.allocator.free(chosen);
    try std.testing.expectEqual(Authorization.available, try testRestoredUnopened(chosen));

    try tmp.dir.deleteDir(io, "chosen");
    try std.testing.expectEqual(Authorization.reauthorization_required, try testRestoredUnopened(chosen));
    try tmp.dir.writeFile(io, .{ .sub_path = "chosen", .data = "" });
    try std.testing.expectEqual(Authorization.reauthorization_required, try testRestoredUnopened(chosen));
}

test "a restored directory replaced by a link is not followed to another one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "chosen", .default_dir);
    try tmp.dir.createDir(io, "other", .default_dir);
    const chosen = try tmp.dir.realPathFileAlloc(io, "chosen", std.testing.allocator);
    defer std.testing.allocator.free(chosen);
    try tmp.dir.deleteDir(io, "chosen");
    tmp.dir.symLink(io, "other", "chosen", .{ .is_directory = true }) catch |err| {
        // Windows makes links only for administrators or in Developer Mode.
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        return err;
    };
    try std.testing.expectEqual(Authorization.reauthorization_required, try testRestoredUnopened(chosen));
}

test "a restored directory nobody may read stays available" {
    // Windows opens a directory for reading to resolve its path.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "chosen", .default_dir);
    const chosen = try tmp.dir.realPathFileAlloc(io, "chosen", std.testing.allocator);
    defer std.testing.allocator.free(chosen);
    try tmp.dir.setFilePermissions(io, "chosen", .fromMode(0), .{});
    defer tmp.dir.setFilePermissions(io, "chosen", .fromMode(0o700), .{}) catch {};
    // The superuser reads it all the same.
    if (std.Io.Dir.openDirAbsolute(io, chosen, .{ .iterate = true })) |opened| {
        opened.close(io);
        return error.SkipZigTest;
    } else |err| try std.testing.expectEqual(error.AccessDenied, err);

    try std.testing.expectEqual(Authorization.available, try testRestoredAuthorization(io, chosen));
}
