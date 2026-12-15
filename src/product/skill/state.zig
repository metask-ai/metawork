//! Product Skill aggregate state and Agent-catalog authority facts.
//! Executor jobs, Agent Runtime effects, Workspace ownership, and publication
//! remain outside this module.

pub const log = @import("metawork_log_contract");
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("metawork_agent_contract");
const catalog = @import("product_skill_catalog");
const enablement = @import("product_skill_enablement");
const management = @import("product_skill_management");
const sources = @import("product_skill_sources");

pub const SourceDiscoveryView = struct {
    checks: ?sources.RootChecks,
    checking: bool,
};

pub const ManagementHealth = enum {
    unavailable,
    ready,
    read_failed,
    corrupt,
    write_failed,
    outcome_unknown,
};

pub const ManagementConfiguration = struct {
    file_store: ?*management.FileStore = null,
    staging_root: ?[]const u8 = null,
    restored_bytes: ?[]const u8 = null,
    restore_failed: bool = false,
};

pub const EnablementHealth = enum {
    unavailable,
    ready,
    read_failed,
    corrupt,
    write_failed,
    outcome_unknown,
};

pub const EnablementConfiguration = struct {
    file_store: ?*enablement.FileStore = null,
    restored_bytes: ?[]const u8 = null,
    restore_failed: bool = false,
};

pub const Configuration = struct {
    log_sink: ?log.Sink = null,
    management: ManagementConfiguration = .{},
    enablement: EnablementConfiguration = .{},
};

pub const Limits = struct {
    max_assets: usize,
    max_policy_key_bytes: usize,
};

pub const EnablementScope = union(enum) {
    personal,
    project: struct {
        workspace_id: u64,
        expected_workspace_epoch: u64,
    },
};

pub const EnablementState = enablement.OverrideState;

pub const EnablementMutation = struct {
    scope: EnablementScope,
    skill_policy_key: []const u8,
    state: EnablementState,
    expected_catalog_revision: []const u8,
    expected_selection_revision: u64,
};

pub const InstallInput = struct {
    source_kind: management.SourceKind,
    scope: management.Scope,
    expected_invocation_name: []const u8,
    expected_content_hash: management.ContentHash,
    allow_replace: bool = false,
};

pub const MutationResult = struct {
    install_id: management.InstallId,
    verification_pending: bool,
};

pub const ImportTarget = union(enum) { scope: management.Scope, reimport: management.InstallId };
pub const ImportEffect = enum { create, update, replace_directory };
pub const ImportPhase = enum { prepared, pending_verification, ready, rolled_back, recovery_required, rejected, cancelled, outcome_unknown };
pub const ImportReason = enum {
    source_unavailable,
    definition_missing,
    multiple_definitions,
    invalid_layout,
    invalid_definition,
    invalid_path,
    unsupported_entry,
    archive_corrupt,
    too_large,
    source_changed,
    target_changed,
    invalid_preview,
    invalid_scope,
    asset_unavailable,
    state_changed,
    busy,
    catalog_loading,
    workspace_changed,
    workspace_unavailable,
    capacity_reached,
    shutting_down,
    local_storage_failed,
    outcome_unknown,
};

pub fn importReason(err: anyerror) ImportReason {
    return switch (err) {
        error.SourceUnavailable, error.ReadFailed => .source_unavailable,
        error.SkillDefinitionMissing => .definition_missing,
        error.MultipleSkillDefinitions => .multiple_definitions,
        error.InvalidArchiveRoot => .invalid_layout,
        error.InvalidDefinition => .invalid_definition,
        error.InvalidPath, error.DuplicatePath => .invalid_path,
        error.UnsupportedEntry, error.UnsupportedCompression => .unsupported_entry,
        error.ArchiveCorrupt => .archive_corrupt,
        error.FileLimitExceeded, error.FileTooLarge, error.TotalSizeExceeded, error.ArchiveTooLarge, error.DefinitionTooLarge => .too_large,
        error.SourceChanged, error.InvalidAsset => .source_changed,
        error.TargetChanged, error.TargetUnavailable, error.RootUnavailable => .target_changed,
        error.InvalidPreparation, error.InvalidConfirmation => .invalid_preview,
        error.AssetNotFound, error.SkillNotFound => .asset_unavailable,
        error.TaskBusy, error.TransactionAlreadyActive => .busy,
        error.CatalogLoading, error.CatalogUnavailable => .catalog_loading,
        error.WorkspaceEpochMismatch => .workspace_changed,
        error.UnknownWorkspace, error.WorkspaceUnavailable, error.WorkspaceIdentityUntrusted => .workspace_unavailable,
        error.PreparationExhausted, error.OutOfMemory, error.QueueFull => .capacity_reached,
        error.ExecutorShuttingDown => .shutting_down,
        error.PersistenceOutcomeUnknown => .outcome_unknown,
        else => .local_storage_failed,
    };
}

/// The reason a refused change to an installed Skill, its enablement or its
/// detail gives the user. Null leaves the error to the caller.
pub const MutationReason = enum {
    source_changed,
    asset_unavailable,
    state_changed,
    target_exists,
    busy,
    catalog_loading,
    workspace_changed,
    workspace_unavailable,
    capacity_reached,
    shutting_down,
    local_storage_failed,
    detail_unavailable,
};

pub fn mutationReason(err: anyerror) ?MutationReason {
    return switch (err) {
        error.InvalidAsset,
        error.InvalidDefinition,
        error.SkillDefinitionMissing,
        error.SourceUnavailable,
        error.ArchiveCorrupt,
        error.InvalidSkillId,
        => .source_changed,
        error.AssetNotFound, error.SkillNotFound => .asset_unavailable,
        error.TransactionAlreadyActive,
        error.TransactionMissing,
        error.InvalidTransaction,
        error.RevisionMismatch,
        error.StaleCatalog,
        error.CatalogUnavailable,
        => .state_changed,
        error.TargetAlreadyExists, error.DuplicateTarget => .target_exists,
        error.TaskBusy => .busy,
        error.CatalogLoading => .catalog_loading,
        error.WorkspaceEpochMismatch => .workspace_changed,
        error.UnknownWorkspace, error.WorkspaceUnavailable, error.WorkspaceIdentityUntrusted => .workspace_unavailable,
        error.ProjectionCapacity,
        error.QueueFull,
        error.WorkspaceCapacity,
        error.RevisionExhausted,
        error.StoreTooLarge,
        error.StoreEncodeFailed,
        => .capacity_reached,
        error.ExecutorShuttingDown => .shutting_down,
        error.PersistenceFailed,
        error.PersistenceOutcomeUnknown,
        error.WriteFailed,
        error.FileTransactionFailed,
        error.CandidateUnavailable,
        error.TargetUnavailable,
        error.RootUnavailable,
        error.RecoveryUnavailable,
        => .local_storage_failed,
        else => null,
    };
}

/// A Skill detail always answers; an error no other reason names is
/// detail_unavailable.
pub fn detailReason(err: anyerror) MutationReason {
    return mutationReason(err) orelse .detail_unavailable;
}

/// Whether a refused change may still have written files or inventory, so
/// observers must look again.
pub fn mutationMayHaveCommitted(err: anyerror) bool {
    return switch (err) {
        error.PersistenceFailed,
        error.PersistenceOutcomeUnknown,
        error.FileTransactionFailed,
        error.CandidateUnavailable,
        error.TargetUnavailable,
        => true,
        else => false,
    };
}

/// The Skill operations whose refusal reaches the user, as the log names them.
pub const Operation = enum {
    prepare_import,
    retarget_import,
    install,
    reimport,
    @"export",
    detail,
    uninstall,
    uninstall_external,
    retry,
    set_enabled,
    catalog_query,
};

/// Whether an import, install or export the user sees refused with this
/// reason failed, rather than answering the request. `gated` says the store
/// was already unusable before the request: that was recorded when it
/// became so.
pub fn importFailed(reason: ImportReason, err: anyerror, gated: bool) bool {
    return switch (reason) {
        // The package itself, the user's choices, or state that moved on.
        .definition_missing,
        .multiple_definitions,
        .invalid_layout,
        .invalid_definition,
        .invalid_path,
        .unsupported_entry,
        .archive_corrupt,
        .too_large,
        .source_changed,
        .target_changed,
        .invalid_preview,
        .invalid_scope,
        .asset_unavailable,
        .state_changed,
        .busy,
        .catalog_loading,
        .workspace_changed,
        .workspace_unavailable,
        .shutting_down,
        => false,
        // The user's own source could not be opened or read.
        .source_unavailable => true,
        .capacity_reached => err == error.OutOfMemory,
        // A destination that already holds the file is the user's choice.
        .local_storage_failed => err != error.TargetAlreadyExists and !(gated and err == error.PersistenceFailed),
        .outcome_unknown => true,
    };
}

/// The same judgement for a change to an installed Skill, its enablement,
/// or its detail.
pub fn mutationFailed(reason: MutationReason, err: anyerror, gated: bool) bool {
    return switch (reason) {
        .source_changed,
        .asset_unavailable,
        .state_changed,
        .target_exists,
        .busy,
        .catalog_loading,
        .workspace_changed,
        .workspace_unavailable,
        .shutting_down,
        => false,
        .capacity_reached => err == error.OutOfMemory or err == error.StoreEncodeFailed,
        .local_storage_failed => !(gated and (err == error.PersistenceFailed or err == error.RecoveryUnavailable)),
        .detail_unavailable => true,
    };
}

pub const ImportExpectation = struct {
    effect: ImportEffect,
    install_id: ?management.InstallId = null,
    content_hash: ?management.ContentHash = null,
    record_hash: ?management.ContentHash = null,
    base_inode: std.Io.File.INode = 0,
    root_inode: ?std.Io.File.INode = null,
    target_inode: ?std.Io.File.INode = null,
};

pub const ImportOperation = struct {
    id: u64,
    revision: u64,
    scope: management.Scope,
    effect: ImportEffect,
    install_id: ?management.InstallId,
    phase: ImportPhase,
    reason: ?ImportReason = null,
    invocation_name: [management.max_target_entry_bytes]u8,
    invocation_name_len: usize,
    published_hash: ?management.ContentHash = null,

    pub fn invocationName(self: *const ImportOperation) []const u8 {
        return self.invocation_name[0..self.invocation_name_len];
    }
};

pub const ExportResult = struct {
    file_name: [management.max_target_entry_bytes + 6]u8,
    file_name_len: usize,

    pub fn fileName(self: *const ExportResult) []const u8 {
        return self.file_name[0..self.file_name_len];
    }
};

pub const Reconciliation = struct {
    install_id: management.InstallId,
    scope: management.Scope,
    invocation_name: [management.max_target_entry_bytes]u8,
    invocation_name_len: usize,
    operation: management.Operation,
    /// The exact query admitted to verify this transaction, never a plain refresh.
    request_generation: ?u64 = null,

    pub fn invocationName(self: *const Reconciliation) []const u8 {
        return self.invocation_name[0..self.invocation_name_len];
    }
};

pub const CatalogLeaseRelease = struct {
    context: ?*anyopaque,
    release_fn: *const fn (?*anyopaque, *agent.CatalogLease) void,

    pub fn release(self: CatalogLeaseRelease, lease: *agent.CatalogLease) void {
        self.release_fn(self.context, lease);
    }
};

pub const CatalogLeaseOwner = struct {
    agent_lease: if (builtin.is_test) ?*agent.CatalogLease else *agent.CatalogLease,

    pub fn init(lease: *agent.CatalogLease) CatalogLeaseOwner {
        return .{ .agent_lease = lease };
    }

    pub fn fixture() CatalogLeaseOwner {
        comptime std.debug.assert(builtin.is_test);
        return .{ .agent_lease = null };
    }

    pub fn borrow(self: CatalogLeaseOwner) ?*agent.CatalogLease {
        return self.agent_lease;
    }

    pub fn release(self: CatalogLeaseOwner, releaser: CatalogLeaseRelease) void {
        const lease = self.borrow() orelse return;
        releaser.release(lease);
    }
};

pub const CommittedAuthority = struct {
    lease: CatalogLeaseOwner,
    snapshot: catalog.Snapshot,

    pub fn deinit(self: *CommittedAuthority, releaser: CatalogLeaseRelease) void {
        self.snapshot.deinit();
        self.lease.release(releaser);
        self.* = undefined;
    }
};

pub const CatalogSlot = union(enum) {
    uninitialized,
    unavailable,
    committed: CommittedAuthority,

    pub fn availability(
        self: *const CatalogSlot,
        refreshing: bool,
    ) catalog.CatalogAvailability {
        return switch (self.*) {
            .committed => |authority| switch (authority.snapshot.health) {
                .healthy => .ready,
                .degraded => .degraded,
            },
            .uninitialized => if (refreshing) .loading else .uninitialized,
            .unavailable => if (refreshing) .loading else .unavailable,
        };
    }

    pub fn snapshot(self: *CatalogSlot) ?*catalog.Snapshot {
        return switch (self.*) {
            .committed => |*authority| &authority.snapshot,
            .uninitialized, .unavailable => null,
        };
    }

    pub fn snapshotConst(self: *const CatalogSlot) ?*const catalog.Snapshot {
        return switch (self.*) {
            .committed => |*authority| &authority.snapshot,
            .uninitialized, .unavailable => null,
        };
    }

    pub fn lease(self: *const CatalogSlot) ?*agent.CatalogLease {
        return switch (self.*) {
            .committed => |authority| authority.lease.borrow(),
            .uninitialized, .unavailable => null,
        };
    }

    pub fn deinit(self: *CatalogSlot, releaser: CatalogLeaseRelease) void {
        if (self.* == .committed) self.committed.deinit(releaser);
        self.* = .unavailable;
    }
};

pub const CatalogControl = struct {
    slot: CatalogSlot = .uninitialized,
    request_generation: u64 = 0,
    source_checks: ?sources.RootChecks = null,
    completed_generation: u64 = 0,
    query_succeeded: bool = false,
    needs_query: bool = false,
};

pub const InitError = management.Error || enablement.Error;

pub const State = struct {
    log_sink: ?log.Sink = null,
    /// Whether the current built-in root has been logged as unavailable; a
    /// new root is logged again.
    builtin_unavailable_noted: bool = false,
    inventory: ?management.Inventory,
    transactions: ?management.Transactions,
    management_health: ManagementHealth,
    enablement_store: enablement.Store,
    enablement_file_store: ?*enablement.FileStore,
    enablement_health: EnablementHealth,
    staging_root: ?[]u8,
    reconciliation: ?Reconciliation = null,
    import_operation: ?ImportOperation = null,
    catalog: CatalogControl = .{},

    pub fn inventoryConst(self: *const State) *const management.Inventory {
        if (self.transactions) |*transactions| return &transactions.inventory;
        return &(self.inventory orelse unreachable);
    }

    pub fn setManagementHealth(self: *State, health: ManagementHealth, err: anyerror) void {
        var cause = err;
        if (self.transactions) |*transactions| {
            if (err == error.PersistenceFailed) cause = transactions.persist_cause orelse err;
            transactions.persist_cause = null;
        }
        log.storageHealthChanged(self.log_sink, .skills, self.management_health, health, log.storageFailureOrigin(cause));
        self.management_health = health;
    }

    /// Logs, once per built-in root, a catalog query that had to leave it out.
    pub fn noteBuiltinRoot(self: *State, check: sources.RootCheck) void {
        const failure = switch (check) {
            .blocked => |reason| reason,
            else => return,
        };
        if (self.builtin_unavailable_noted) return;
        self.builtin_unavailable_noted = true;
        if (self.log_sink) |sink| sink.record(.warn, .@"skill.builtin_unavailable", .{ .reason = failure, .origin = log.Origin.environment });
    }

    pub fn setEnablementHealth(self: *State, health: EnablementHealth, err: ?anyerror) void {
        log.storageHealthChanged(self.log_sink, .skills, self.enablement_health, health, if (err) |cause| log.storageFailureOrigin(cause) else .unknown);
        self.enablement_health = health;
    }

    pub fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        configuration: Configuration,
        limits: Limits,
    ) InitError!State {
        var management_health: ManagementHealth =
            if (configuration.management.file_store != null and
            configuration.management.staging_root != null)
                .ready
            else
                .unavailable;
        if (configuration.management.restore_failed)
            management_health = .read_failed;
        var inventory = if (management_health == .ready and
            configuration.management.restored_bytes != null)
            management.decode(
                allocator,
                configuration.management.restored_bytes.?,
                .{ .max_assets = limits.max_assets },
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => abandoned: {
                    if (configuration.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{ .store = log.Store.skills, .kind = .management, .stage = .decode, .reason = err, .origin = log.Origin.unknown });
                    var empty = management.Inventory.init(
                        allocator,
                        .{ .max_assets = limits.max_assets },
                    );
                    const output = allocator.alloc(u8, management.max_store_bytes) catch {
                        empty.deinit();
                        return error.OutOfMemory;
                    };
                    defer allocator.free(output);
                    const bytes = management.encode(output, &empty) catch |encode_err| {
                        empty.deinit();
                        return encode_err;
                    };
                    configuration.management.file_store.?.commit(bytes) catch |commit_err| {
                        management_health = .corrupt;
                        if (configuration.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{ .store = log.Store.skills, .kind = .management, .stage = .replace, .reason = commit_err, .origin = log.Origin.unknown });
                    };
                    break :abandoned empty;
                },
            }
        else
            management.Inventory.init(
                allocator,
                .{ .max_assets = limits.max_assets },
            );
        var inventory_owned = true;
        errdefer if (inventory_owned) inventory.deinit();
        var transactions: ?management.Transactions =
            if (configuration.management.file_store) |file_store|
                management.Transactions.init(
                    io,
                    allocator,
                    inventory,
                    file_store,
                )
            else
                null;
        if (transactions != null) inventory_owned = false;
        errdefer if (transactions) |*value| value.deinit();
        const staging_root = if (management_health == .ready) root: {
            const configured = configuration.management.staging_root.?;
            if (!std.fs.path.isAbsolute(configured) or
                !std.unicode.utf8ValidateSlice(configured))
            {
                management_health = .read_failed;
                break :root null;
            }
            const dir = std.Io.Dir.cwd().createDirPathOpen(
                io,
                configured,
                .{ .open_options = .{ .follow_symlinks = false } },
            ) catch {
                management_health = .read_failed;
                break :root null;
            };
            defer dir.close(io);
            var canonical_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const canonical_len = dir.realPath(io, &canonical_storage) catch {
                management_health = .read_failed;
                break :root null;
            };
            break :root try allocator.dupe(u8, canonical_storage[0..canonical_len]);
        } else null;
        errdefer if (staging_root) |root| allocator.free(root);
        const enablement_limits: enablement.Limits = .{
            .max_policy_key_bytes = limits.max_policy_key_bytes,
        };
        var enablement_health: EnablementHealth =
            if (configuration.enablement.file_store != null)
                .ready
            else
                .unavailable;
        if (configuration.enablement.restore_failed)
            enablement_health = .read_failed;
        var enablement_abandoned = false;
        var enablement_store = if (enablement_health == .ready and
            configuration.enablement.restored_bytes != null)
            enablement.decode(
                allocator,
                configuration.enablement.restored_bytes.?,
                enablement_limits,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => abandoned: {
                    enablement_abandoned = true;
                    if (configuration.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{ .store = log.Store.skills, .kind = .enablement, .stage = .decode, .reason = err, .origin = log.Origin.unknown });
                    var empty = try enablement.Store.init(
                        allocator,
                        enablement_limits,
                    );
                    const output = allocator.alloc(u8, enablement.max_store_bytes) catch {
                        empty.deinit();
                        return error.OutOfMemory;
                    };
                    defer allocator.free(output);
                    const bytes = enablement.encode(output, &empty) catch |encode_err| {
                        empty.deinit();
                        return encode_err;
                    };
                    configuration.enablement.file_store.?.commit(bytes) catch |commit_err| {
                        enablement_health = .corrupt;
                        if (configuration.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{ .store = log.Store.skills, .kind = .enablement, .stage = .replace, .reason = commit_err, .origin = log.Origin.unknown });
                    };
                    break :abandoned empty;
                },
            }
        else
            try enablement.Store.init(allocator, enablement_limits);
        errdefer enablement_store.deinit();
        // A store whose bytes are not what it encodes to is written back
        // once in its encoded form. The read bytes still decode to the same
        // store, so a write that fails only logs, the store stays ready and
        // the next start tries again.
        if (enablement_health == .ready and !enablement_abandoned and configuration.enablement.restored_bytes != null) rewrite: {
            const restored = configuration.enablement.restored_bytes.?;
            const output = allocator.alloc(u8, enablement.max_store_bytes) catch |err| {
                noteRewriteFailed(configuration.log_sink, err);
                break :rewrite;
            };
            defer allocator.free(output);
            const bytes = enablement.encode(output, &enablement_store) catch |err| {
                noteRewriteFailed(configuration.log_sink, err);
                break :rewrite;
            };
            if (std.mem.eql(u8, bytes, restored)) break :rewrite;
            configuration.enablement.file_store.?.commit(bytes) catch |err| noteRewriteFailed(configuration.log_sink, err);
        }
        return .{
            .inventory = if (transactions == null) inventory else null,
            .transactions = transactions,
            .log_sink = configuration.log_sink,
            .management_health = management_health,
            .enablement_store = enablement_store,
            .enablement_file_store = configuration.enablement.file_store,
            .enablement_health = enablement_health,
            .staging_root = staging_root,
        };
    }

    fn noteRewriteFailed(sink: ?log.Sink, err: anyerror) void {
        if (sink) |observer| observer.record(.warn, .@"storage.rewrite_failed", .{ .store = log.Store.skills, .kind = .enablement, .reason = err, .origin = log.storageFailureOrigin(err) });
    }

    pub fn deinit(
        self: *State,
        allocator: std.mem.Allocator,
        releaser: CatalogLeaseRelease,
    ) void {
        self.catalog.slot.deinit(releaser);
        if (self.transactions) |*transactions| transactions.deinit();
        if (self.inventory) |*inventory| inventory.deinit();
        self.enablement_store.deinit();
        if (self.staging_root) |root| allocator.free(root);
        self.* = undefined;
    }
};

test "undecodable persisted Skill records are abandoned without recovery" {
    const Fixture = struct {
        fn release(_: ?*anyopaque, _: *agent.CatalogLease) void {}
    };
    var storage = std.testing.tmpDir(.{});
    defer storage.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_storage[0..try storage.dir.realPath(std.testing.io, &root_storage)];
    var management_store: management.FileStore = .{ .io = std.testing.io, .dir = storage.dir };
    var enablement_store: enablement.FileStore = .{ .io = std.testing.io, .dir = storage.dir };
    const invalid_management = "{\"schema_version\":1,\"assets\":[],\"retired\":true}";
    const invalid_enablement = "{\"schema\":1,\"retired\":true}";
    try management_store.commit(invalid_management);
    try enablement_store.commit(invalid_enablement);
    var records: log.testing.Records = .{ .only = .@"storage.quarantined" };
    var value = try State.init(std.testing.io, std.testing.allocator, .{
        .log_sink = records.sink(),
        .management = .{
            .file_store = &management_store,
            .staging_root = root,
            .restored_bytes = invalid_management,
        },
        .enablement = .{
            .file_store = &enablement_store,
            .restored_bytes = invalid_enablement,
        },
    }, .{
        .max_assets = 4,
        .max_policy_key_bytes = 64,
    });
    defer value.deinit(std.testing.allocator, .{ .context = null, .release_fn = Fixture.release });
    try std.testing.expectEqual(2, records.count);
    for ([_][]const u8{ "management", "enablement" }, 0..) |kind, i| {
        try records.expect(i, .@"storage.quarantined", .warn, .{ .store = "skills", .reason = "StoreCorrupt", .stage = "decode", .kind = kind, .origin = "unknown" });
    }
    try std.testing.expectEqual(ManagementHealth.ready, value.management_health);
    try std.testing.expectEqual(EnablementHealth.ready, value.enablement_health);
    try std.testing.expectEqual(@as(usize, 0), value.inventoryConst().items().len);
    try std.testing.expectEqual(@as(usize, 0), value.enablement_store.items().len);
    const management_bytes = (try management_store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(management_bytes);
    var restored_management = try management.decode(
        std.testing.allocator,
        management_bytes,
        .{ .max_assets = 4 },
    );
    defer restored_management.deinit();
    try std.testing.expectEqual(@as(usize, 0), restored_management.items().len);
    const enablement_bytes = (try enablement_store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(enablement_bytes);
    var restored_enablement = try enablement.decode(
        std.testing.allocator,
        enablement_bytes,
        .{
            .max_policy_key_bytes = 64,
        },
    );
    defer restored_enablement.deinit();
    try std.testing.expectEqual(@as(usize, 0), restored_enablement.items().len);
}

test "a built-in root left out of a query is logged once until the root changes" {
    const Fixture = struct {
        fn release(_: ?*anyopaque, _: *agent.CatalogLease) void {}
    };
    var records: log.testing.Records = .{ .only = .@"skill.builtin_unavailable" };
    var value = try State.init(std.testing.io, std.testing.allocator, .{ .log_sink = records.sink() }, .{
        .max_assets = 4,
        .max_policy_key_bytes = 64,
    });
    defer value.deinit(std.testing.allocator, .{ .context = null, .release_fn = Fixture.release });
    value.noteBuiltinRoot(.checked);
    value.noteBuiltinRoot(.disabled);
    try std.testing.expectEqual(0, records.count);
    value.noteBuiltinRoot(.{ .blocked = .unreadable });
    value.noteBuiltinRoot(.{ .blocked = .changed });
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"skill.builtin_unavailable", .warn, .{ .reason = "unreadable", .origin = "environment" });
    // The Skill runtime clears this when the built-in root changes.
    value.builtin_unavailable_noted = false;
    value.noteBuiltinRoot(.{ .blocked = .unsupported_entry });
    try std.testing.expectEqual(2, records.count);
}

test "an enablement store 0.3.8 wrote is read as it is, with office enabled by default" {
    const Fixture = struct {
        fn release(_: ?*anyopaque, _: *agent.CatalogLease) void {}
    };
    var storage = std.testing.tmpDir(.{});
    defer storage.cleanup();
    var file_store: enablement.FileStore = .{ .io = std.testing.io, .dir = storage.dir };
    // The user turned off docx and review; one Workspace turned review back
    // on and pptx off.
    const written = "{\"schema\":1,\"last_revision\":5,\"user\":{\"policy_revision\":3,\"disabled_skill_policy_keys\":[\"docx\",\"review\"]},\"workspaces\":[{\"workspace_id\":7,\"policy_revision\":5,\"enabled_override_skill_policy_keys\":[\"review\"],\"disabled_override_skill_policy_keys\":[\"pptx\"]}]}";
    try file_store.commit(written);
    var records: log.testing.Records = .{};
    var value = try State.init(std.testing.io, std.testing.allocator, .{
        .log_sink = records.sink(),
        .enablement = .{ .file_store = &file_store, .restored_bytes = written },
    }, .{ .max_assets = 4, .max_policy_key_bytes = 64 });
    defer value.deinit(std.testing.allocator, .{ .context = null, .release_fn = Fixture.release });
    try std.testing.expectEqual(EnablementHealth.ready, value.enablement_health);
    try std.testing.expectEqual(0, records.count);
    const store = &value.enablement_store;
    const workspace: enablement.WorkspaceIdentity = .{ .workspace_id = 7, .workspace_epoch = 1 };
    const other: enablement.WorkspaceIdentity = .{ .workspace_id = 8, .workspace_epoch = 1 };
    try std.testing.expect(!store.isUserEnabled("review"));
    try std.testing.expectEqual(enablement.OverrideState.enabled, store.workspaceOverride(workspace, "review"));
    try std.testing.expectEqual(@as(u64, 5), store.revision(workspace));
    for ([_]enablement.WorkspaceIdentity{ workspace, other }) |identity|
        try std.testing.expect(store.isEnabled(identity, "office"));
    try std.testing.expect(store.isUserEnabled("office"));
    const bytes = (try file_store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(written, bytes);
}

test "an enablement store in schema 2 is abandoned without blocking startup" {
    const Fixture = struct {
        fn release(_: ?*anyopaque, _: *agent.CatalogLease) void {}
    };
    var storage = std.testing.tmpDir(.{});
    defer storage.cleanup();
    var file_store: enablement.FileStore = .{ .io = std.testing.io, .dir = storage.dir };
    // Development builds of main wrote schema 2 for a day.
    const development = "{\"schema\":2,\"last_revision\":2,\"user\":{\"policy_revision\":2,\"disabled_skill_policy_keys\":[\"office\",\"review\"]},\"workspaces\":[]}";
    try file_store.commit(development);
    var records: log.testing.Records = .{ .only = .@"storage.quarantined" };
    var value = try State.init(std.testing.io, std.testing.allocator, .{
        .log_sink = records.sink(),
        .enablement = .{ .file_store = &file_store, .restored_bytes = development },
    }, .{ .max_assets = 4, .max_policy_key_bytes = 64 });
    defer value.deinit(std.testing.allocator, .{ .context = null, .release_fn = Fixture.release });
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"storage.quarantined", .warn, .{ .store = "skills", .reason = "StoreCorrupt", .stage = "decode", .kind = "enablement", .origin = "unknown" });
    try std.testing.expectEqual(EnablementHealth.ready, value.enablement_health);
    try std.testing.expect(value.enablement_store.isUserEnabled("office"));
    try std.testing.expect(value.enablement_store.isUserEnabled("review"));
    const bytes = (try file_store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(
        "{\"schema\":1,\"last_revision\":1,\"user\":{\"policy_revision\":1,\"disabled_skill_policy_keys\":[]},\"workspaces\":[]}",
        bytes,
    );
}

test "an enablement store not in its encoded form is written back once" {
    const Fixture = struct {
        fn release(_: ?*anyopaque, _: *agent.CatalogLease) void {}
    };
    var storage = std.testing.tmpDir(.{});
    defer storage.cleanup();
    var file_store: enablement.FileStore = .{ .io = std.testing.io, .dir = storage.dir };
    // Decoding sorts the keys; the encoder writes them sorted.
    const unsorted = "{\"schema\":1,\"last_revision\":3,\"user\":{\"policy_revision\":3,\"disabled_skill_policy_keys\":[\"review\",\"alpha\"]},\"workspaces\":[]}";
    const encoded = "{\"schema\":1,\"last_revision\":3,\"user\":{\"policy_revision\":3,\"disabled_skill_policy_keys\":[\"alpha\",\"review\"]},\"workspaces\":[]}";
    try file_store.commit(unsorted);
    var records: log.testing.Records = .{};
    for ([_][]const u8{ unsorted, encoded }) |restored| {
        var value = try State.init(std.testing.io, std.testing.allocator, .{
            .log_sink = records.sink(),
            .enablement = .{ .file_store = &file_store, .restored_bytes = restored },
        }, .{
            .max_assets = 4,
            .max_policy_key_bytes = 64,
        });
        defer value.deinit(std.testing.allocator, .{ .context = null, .release_fn = Fixture.release });
        try std.testing.expectEqual(EnablementHealth.ready, value.enablement_health);
        try std.testing.expect(!value.enablement_store.isUserEnabled("review"));
        const bytes = (try file_store.loadAlloc(std.testing.allocator)).?;
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(encoded, bytes);
    }
    try std.testing.expectEqual(0, records.count);
}

test "an enablement store that cannot be written back stays ready and is written at the next start" {
    const Fixture = struct {
        fn release(_: ?*anyopaque, _: *agent.CatalogLease) void {}
    };
    var storage = std.testing.tmpDir(.{});
    defer storage.cleanup();
    var file_store: enablement.FileStore = .{ .io = std.testing.io, .dir = storage.dir };
    const unsorted = "{\"schema\":1,\"last_revision\":3,\"user\":{\"policy_revision\":3,\"disabled_skill_policy_keys\":[\"review\",\"alpha\"]},\"workspaces\":[]}";
    const encoded = "{\"schema\":1,\"last_revision\":3,\"user\":{\"policy_revision\":3,\"disabled_skill_policy_keys\":[\"alpha\",\"review\"]},\"workspaces\":[]}";
    // A directory in the file's place refuses the write.
    try storage.dir.createDir(std.testing.io, enablement.file_name, .default_dir);
    var records: log.testing.Records = .{};
    {
        var value = try State.init(std.testing.io, std.testing.allocator, .{
            .log_sink = records.sink(),
            .enablement = .{ .file_store = &file_store, .restored_bytes = unsorted },
        }, .{ .max_assets = 4, .max_policy_key_bytes = 64 });
        defer value.deinit(std.testing.allocator, .{ .context = null, .release_fn = Fixture.release });
        try std.testing.expectEqual(EnablementHealth.ready, value.enablement_health);
        try std.testing.expect(!value.enablement_store.isUserEnabled("review"));
    }
    try std.testing.expectEqual(1, records.count);
    try std.testing.expectEqual(log.Event.@"storage.rewrite_failed", records.entries[0].event);
    try storage.dir.deleteDir(std.testing.io, enablement.file_name);
    {
        var value = try State.init(std.testing.io, std.testing.allocator, .{
            .log_sink = records.sink(),
            .enablement = .{ .file_store = &file_store, .restored_bytes = unsorted },
        }, .{ .max_assets = 4, .max_policy_key_bytes = 64 });
        defer value.deinit(std.testing.allocator, .{ .context = null, .release_fn = Fixture.release });
        try std.testing.expectEqual(EnablementHealth.ready, value.enablement_health);
    }
    try std.testing.expectEqual(1, records.count);
    const bytes = (try file_store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(encoded, bytes);
}

test "failed abandoned management replacement remains corrupt" {
    const Fixture = struct {
        fn release(_: ?*anyopaque, _: *agent.CatalogLease) void {}
    };
    var storage = std.testing.tmpDir(.{});
    defer storage.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_storage[0..try storage.dir.realPath(std.testing.io, &root_storage)];
    var file_store: management.FileStore = .{ .io = std.testing.io, .dir = storage.dir };
    const invalid = "{\"schema_version\":1,\"assets\":[],\"retired\":true}";
    try file_store.commit(invalid);
    management.TestSupport.setFileStoreCommitFault(&file_store, .outcome_unknown);
    var value = try State.init(std.testing.io, std.testing.allocator, .{
        .management = .{
            .file_store = &file_store,
            .staging_root = root,
            .restored_bytes = invalid,
        },
    }, .{
        .max_assets = 4,
        .max_policy_key_bytes = 64,
    });
    defer value.deinit(std.testing.allocator, .{ .context = null, .release_fn = Fixture.release });
    try std.testing.expectEqual(ManagementHealth.corrupt, value.management_health);
}

test "catalog slot keeps product availability separate from release effect" {
    const slot: CatalogSlot = .unavailable;
    try std.testing.expectEqual(
        catalog.CatalogAvailability.unavailable,
        slot.availability(false),
    );
    try std.testing.expectEqual(
        catalog.CatalogAvailability.loading,
        slot.availability(true),
    );

    const source_skills = [_]agent.CatalogSkill{.{
        .skill_id = "builtin.review",
        .skill_policy_key = "review",
        .invocation_name = "review",
        .provider_id = "agents.directory",
        .source_scope = .workspace,
        .source_instance_id = "agents.workspace.default",
        .contribution_id = "review",
        .content_revision = "review-v1",
        .display_name = "Review",
        .description = "Review changes",
        .argument_names = &.{"target"},
        .max_values = 1,
    }};
    var snapshot = try catalog.Snapshot.init(
        std.testing.allocator,
        .{
            .revision = "catalog-1",
            .health = .healthy,
            .skills = &source_skills,
            .issues = &.{},
            .storage = undefined,
        },
        1,
        &.{},
        .{
            .max_catalog_skills = 1,
            .max_catalog_issues = 1,
            .max_skill_arguments = 1,
            .max_catalog_projection_bytes = 4096,
        },
        4096,
    );
    var committed: CatalogSlot = .{ .committed = .{
        .lease = .fixture(),
        .snapshot = snapshot,
    } };
    snapshot = undefined;
    defer committed.committed.snapshot.deinit();
    try std.testing.expectEqual(
        catalog.CatalogAvailability.ready,
        committed.availability(false),
    );
    try std.testing.expectEqual(
        catalog.CatalogAvailability.ready,
        committed.availability(true),
    );
}

test "a refused change to an installed Skill answers the reasons the Bridge always answered" {
    const cases = .{
        .{ error.ArchiveCorrupt, "source_changed" },
        .{ error.SkillNotFound, "asset_unavailable" },
        .{ error.StaleCatalog, "state_changed" },
        .{ error.DuplicateTarget, "target_exists" },
        .{ error.TaskBusy, "busy" },
        .{ error.CatalogLoading, "catalog_loading" },
        .{ error.WorkspaceEpochMismatch, "workspace_changed" },
        .{ error.WorkspaceIdentityUntrusted, "workspace_unavailable" },
        .{ error.StoreEncodeFailed, "capacity_reached" },
        .{ error.ExecutorShuttingDown, "shutting_down" },
        .{ error.RecoveryUnavailable, "local_storage_failed" },
    };
    inline for (cases) |case| try std.testing.expectEqualStrings(case[1], @tagName(mutationReason(case[0]).?));
    try std.testing.expectEqual(@as(?MutationReason, null), mutationReason(error.OutOfMemory));
    try std.testing.expectEqualStrings("detail_unavailable", @tagName(detailReason(error.OutOfMemory)));
    try std.testing.expect(mutationMayHaveCommitted(error.CandidateUnavailable));
    try std.testing.expect(!mutationMayHaveCommitted(error.RootUnavailable));
}

test "a refusal that answers the request is not a failure, and a store already unusable is not one again" {
    try std.testing.expect(!importFailed(.archive_corrupt, error.ArchiveCorrupt, false));
    try std.testing.expect(importFailed(.source_unavailable, error.SourceUnavailable, false));
    try std.testing.expect(!importFailed(.local_storage_failed, error.TargetAlreadyExists, false));
    try std.testing.expect(importFailed(.local_storage_failed, error.PersistenceFailed, false));
    try std.testing.expect(!importFailed(.local_storage_failed, error.PersistenceFailed, true));
    try std.testing.expect(!importFailed(.capacity_reached, error.QueueFull, false));
    try std.testing.expect(importFailed(.capacity_reached, error.OutOfMemory, false));
    try std.testing.expect(!mutationFailed(.target_exists, error.TargetAlreadyExists, false));
    try std.testing.expect(mutationFailed(.local_storage_failed, error.FileTransactionFailed, true));
    try std.testing.expect(!mutationFailed(.local_storage_failed, error.RecoveryUnavailable, true));
    try std.testing.expect(mutationFailed(.detail_unavailable, error.OutOfMemory, false));
}
