const log = @import("metawork_log_contract");
const std = @import("std");
const native_sdk = @import("native_sdk");
const agent = @import("metawork_agent");
const mcp_configuration = @import("metawork_product_mcp").contract;
const mcp_platform = @import("metawork_mcp_platform");
const fs = @import("metawork_fs_contract");
const fs_engine = @import("metawork_fs_engine");

const runtime_limits: agent.McpRuntimeLimits = .{};

pub const configuration_limits: mcp_configuration.Limits = .{
    .max_servers = 64,
    .max_tools_per_server = 1024,
    .max_namespace_bytes = 24,
    .max_credential_locators = 4096,
    .max_credential_secret_bytes = native_sdk.platform.max_credential_secret_bytes,
    .max_runtime_secrets_per_server = runtime_limits.max_secrets,
    .max_runtime_secret_bytes_per_server = runtime_limits.max_secret_bytes,
};

pub const Preparation = struct {
    preparation: mcp_configuration.Preparation,
    management_health: mcp_configuration.StoreHealth,
};

/// Builds the exact in-memory proof for the canonical Runtime created without
/// MCP descriptors. Desired registry state is restored separately and may
/// immediately make this manifest report `restart_required` until the normal
/// declarative configuration-apply transaction completes.
pub fn emptyRuntimeManifest(
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!mcp_configuration.RuntimeManifest {
    var preparation = try mcp_configuration.prepare(
        allocator,
        null,
        true,
        false,
        .{},
        configuration_limits,
    );
    defer preparation.deinit();
    return (try mcp_configuration.RuntimeManifest.candidate(
        allocator,
        &preparation,
    )).?;
}

pub fn prepare(
    store: ?*mcp_configuration.FileStore,
    credential_store_optional: ?*mcp_platform.CredentialStore,
    sink: ?log.Sink,
) !Preparation {
    errdefer |err| log.storageOpenFailed(sink, .mcp_configuration, err);
    const configuration_store = store orelse
        return .{
            .preparation = try mcp_configuration.prepare(
                std.heap.c_allocator,
                null,
                false,
                false,
                .{},
                configuration_limits,
            ),
            .management_health = .recovery_required,
        };
    var empty_storage: [256]u8 = undefined;
    const empty_registry = mcp_configuration.encode(&empty_storage, .{
        .schema_version = mcp_configuration.schema_version,
        .generation = 1,
        .oauth_operation = null,
        .servers = &.{},
    }, configuration_limits) catch unreachable;
    const resumed = configuration_store.resumeQuarantineScope(std.heap.c_allocator, empty_registry) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.storageOpenFailed(sink, .mcp_configuration, err);
            return quarantineFailure(err);
        },
    };
    if (resumed) |scope| recordQuarantine(sink, scope);
    var diagnostic: mcp_configuration.RecoveryDiagnostic = if (configuration_store.hasQuarantine() catch |err| {
        log.storageOpenFailed(sink, .mcp_configuration, err);
        return unavailable(.read_failed, .recovery_required, .read_failed);
    })
        .quarantined_credentials_retained
    else
        .none;
    // A pre-existing directory proves retention, but does not identify a new move.
    if (diagnostic == .quarantined_credentials_retained and resumed == null) {
        if (sink) |observer| observer.record(.warn, .@"mcp.startup_recovery", .{ .diagnostic = diagnostic, .origin = log.Origin.unknown });
    }
    var restored_bytes = configuration_store.loadAllocWithCause(std.heap.c_allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.storageOpenFailed(sink, .mcp_configuration, err);
            return unavailable(.read_failed, .recovery_required, .read_failed);
        },
    };
    defer if (restored_bytes) |bytes| std.heap.c_allocator.free(bytes);
    var registry_corrupt = false;
    var source_schema_version: ?u8 = null;
    var restored_registry: ?std.json.Parsed(mcp_configuration.RegistryWire) = if (restored_bytes) |bytes| registry: {
        source_schema_version = mcp_configuration.registrySourceSchemaVersion(
            std.heap.c_allocator,
            bytes,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                logSchemaFailure(sink, bytes, null, mcp_configuration.schema_version, err);
                registry_corrupt = true;
                break :registry null;
            },
        };
        const decoded = mcp_configuration.decode(
            std.heap.c_allocator,
            bytes,
            configuration_limits,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                logSchemaFailure(sink, bytes, source_schema_version, mcp_configuration.schema_version, err);
                registry_corrupt = true;
                break :registry null;
            },
        };
        break :registry decoded;
    } else null;
    defer if (restored_registry) |*registry| registry.deinit();
    if (registry_corrupt) {
        if (source_schema_version) |version| {
            if (version != 1 and version != 2 and version != 3 and version != mcp_configuration.schema_version)
                return unavailable(.corrupt, .recovery_required, .unrecognized_format);
        }
        configuration_store.quarantine(std.heap.c_allocator, .registry, empty_registry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.storageOpenFailed(sink, .mcp_configuration, err);
                return quarantineFailure(err);
            },
        };
        recordQuarantine(sink, .registry);
        try replaceRestoredBytes(&restored_bytes, empty_registry);
        restored_registry = try mcp_configuration.decode(std.heap.c_allocator, restored_bytes.?, configuration_limits);
        source_schema_version = mcp_configuration.schema_version;
        diagnostic = .quarantined_credentials_retained;
    }
    const credential_store = if (credential_store_optional) |value| value else return error.RuntimeUnavailable;
    var recovery_failed = false;
    var management_health: mcp_configuration.StoreHealth = .ready;
    _ = configuration_store.recoverPendingCredentialTransaction(
        std.heap.c_allocator,
        if (restored_registry) |registry| registry.value else null,
        credential_store.cleanup(),
        configuration_limits,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PersistenceOutcomeUnknown => {
            log.storageOpenFailed(sink, .mcp_configuration, err);
            recovery_failed = true;
            management_health = .outcome_unknown;
            diagnostic = .journal_recovery_failed;
        },
        error.TransactionCorrupt, error.TransactionGenerationMismatch, error.TransactionRegistryMismatch => {
            const isolated = quarantineJournal(configuration_store, empty_registry, sink, err) catch |quarantine_err| switch (quarantine_err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    log.storageOpenFailed(sink, .mcp_configuration, quarantine_err);
                    return quarantineFailure(quarantine_err);
                },
            };
            if (isolated) {
                recordQuarantine(sink, .journal);
                diagnostic = .quarantined_credentials_retained;
            } else {
                recovery_failed = true;
                management_health = .recovery_required;
                diagnostic = .unrecognized_format;
            }
        },
        else => {
            log.storageOpenFailed(sink, .mcp_configuration, err);
            recovery_failed = true;
            management_health = .recovery_required;
            diagnostic = .journal_recovery_failed;
        },
    };
    var migrations_applied: u32 = 0;
    if (!recovery_failed and restored_bytes != null and source_schema_version != mcp_configuration.schema_version) {
        var migrated = mcp_configuration.decode(
            std.heap.c_allocator,
            restored_bytes.?,
            configuration_limits,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        defer migrated.deinit();
        const buffer = try std.heap.c_allocator.alloc(
            u8,
            mcp_configuration.max_store_bytes,
        );
        defer std.heap.c_allocator.free(buffer);
        // Transition: schema 3 installation records kept request copies and
        // intermediate credentials; their migration retires them through the
        // credential journal (docs/transition-compatibility.md).
        var retirement_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer retirement_arena.deinit();
        const retired: []const []const u8 = if (source_schema_version == 3)
            mcp_configuration.schemaThreeRetiredLocators(retirement_arena.allocator(), restored_bytes.?, configuration_limits) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable,
            }
        else
            &.{};
        if (retired.len != 0) {
            var plan = try mcp_configuration.planSchemaThreeRetirement(std.heap.c_allocator, migrated.value, retired, configuration_limits);
            defer plan.deinit();
            var coordinator: mcp_configuration.TransactionCoordinator = .{ .log_sink = sink };
            const commit = try coordinator.commit(
                std.heap.c_allocator,
                configuration_store.mutationPersistence(),
                credential_store.effects(),
                &plan,
                &.{},
                configuration_limits,
                null,
            );
            const migrated_bytes = mcp_configuration.encode(buffer, try plan.targetRegistry(), configuration_limits) catch unreachable;
            switch (commit) {
                .saved, .saved_recovery_required => {
                    migrations_applied = 1;
                    if (commit == .saved_recovery_required) management_health = coordinator.health;
                },
                .registry_outcome_unknown => management_health = .outcome_unknown,
                .not_saved, .not_saved_recovery_required, .blocked => management_health = if (coordinator.health == .outcome_unknown)
                    .outcome_unknown
                else
                    .recovery_required,
            }
            try replaceRestoredBytes(&restored_bytes, migrated_bytes);
        } else {
            const migrated_bytes = mcp_configuration.encode(
                buffer,
                migrated.value,
                configuration_limits,
            ) catch unreachable;
            if (configuration_store.commitWithCause(migrated_bytes)) |_| {
                migrations_applied = 1;
            } else |err| {
                log.storageOpenFailed(sink, .mcp_configuration, err);
                management_health = if (err == error.PersistenceOutcomeUnknown)
                    .outcome_unknown
                else
                    .recovery_required;
            }
            try replaceRestoredBytes(&restored_bytes, migrated_bytes);
        }
    }
    if (!recovery_failed and restored_bytes != null) {
        var current = mcp_configuration.decode(
            std.heap.c_allocator,
            restored_bytes.?,
            configuration_limits,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        defer current.deinit();
        if (current.value.oauth_operation != null) {
            var plan = try mcp_configuration.planOauthOperationRecovery(
                std.heap.c_allocator,
                current.value,
                configuration_limits,
            );
            defer plan.deinit();
            var coordinator: mcp_configuration.TransactionCoordinator = .{ .log_sink = sink };
            const commit = try coordinator.commit(
                std.heap.c_allocator,
                configuration_store.mutationPersistence(),
                credential_store.effects(),
                &plan,
                &.{},
                configuration_limits,
                null,
            );
            switch (commit) {
                .saved, .saved_recovery_required => {
                    const buffer = try std.heap.c_allocator.alloc(
                        u8,
                        mcp_configuration.max_store_bytes,
                    );
                    defer std.heap.c_allocator.free(buffer);
                    const recovered_bytes = mcp_configuration.encode(
                        buffer,
                        try plan.targetRegistry(),
                        configuration_limits,
                    ) catch unreachable;
                    try replaceRestoredBytes(&restored_bytes, recovered_bytes);
                    if (commit == .saved_recovery_required)
                        management_health = coordinator.health;
                },
                .registry_outcome_unknown => {
                    recovery_failed = true;
                    management_health = .outcome_unknown;
                },
                .not_saved, .not_saved_recovery_required, .blocked => {
                    if (coordinator.health == .ready)
                        log.storageHealthChanged(sink, .mcp_configuration, management_health, .recovery_required, .unknown);
                    management_health = if (coordinator.health == .outcome_unknown)
                        .outcome_unknown
                    else
                        .recovery_required;
                },
            }
        }
    }
    var preparation = try mcp_configuration.prepare(
        std.heap.c_allocator,
        restored_bytes,
        true,
        recovery_failed,
        credential_store.resolver(),
        configuration_limits,
    );
    if (management_health == .ready and !recovery_failed) log.storageOpened(sink, .mcp_configuration, mcp_configuration.schema_version, migrations_applied);
    preparation.recovery_diagnostic = diagnostic;
    return .{
        .preparation = preparation,
        .management_health = managementHealthAfterPreparation(
            preparation.state,
            management_health,
        ),
    };
}

fn recordQuarantine(sink: ?log.Sink, scope: mcp_configuration.QuarantineScope) void {
    if (sink) |observer| observer.record(.warn, .@"storage.quarantined", .{ .store = log.Store.mcp_configuration, .kind = scope, .origin = log.Origin.unknown });
}

fn diagnosticSchemaVersion(comptime T: type, bytes: []const u8) !T {
    const parsed = try std.json.parseFromSlice(struct { schema_version: T }, std.heap.c_allocator, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    return parsed.value.schema_version;
}

fn logSchemaFailure(sink: ?log.Sink, bytes: []const u8, version: ?u8, supported: u8, failure: anyerror) void {
    const observer = sink orelse return;
    const future = if (version) |v| v > supported else probe: {
        // Use the wire decoder's integer coercion, including decimals and exponents.
        const decoded = diagnosticSchemaVersion(i64, bytes) catch |err| {
            if (err != error.Overflow) break :probe false;
            // The integer decoder checked integrality before reporting overflow.
            // Only the sign of an out-of-range version matters here.
            const wide = diagnosticSchemaVersion(f128, bytes) catch break :probe false;
            break :probe wide > 0;
        };
        break :probe decoded > supported;
    };
    log.storageOpenFailed(observer, .mcp_configuration, if (future) error.VersionUnknown else failure);
}

fn quarantineJournal(store: *mcp_configuration.FileStore, empty_registry: []const u8, sink: ?log.Sink, recovery_error: anyerror) !bool {
    const bytes = (try store.loadTransactionAlloc(std.heap.c_allocator)) orelse {
        log.storageOpenFailed(sink, .mcp_configuration, recovery_error);
        return false;
    };
    defer std.heap.c_allocator.free(bytes);
    const version = mcp_configuration.registrySourceSchemaVersion(std.heap.c_allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    logSchemaFailure(sink, bytes, version, mcp_configuration.transaction_schema_version, recovery_error);
    if (version) |value| if (value != mcp_configuration.transaction_schema_version) return false;
    try store.quarantine(std.heap.c_allocator, .journal, empty_registry);
    return true;
}

fn unavailable(reason: mcp_configuration.UnavailableReason, health: mcp_configuration.StoreHealth, diagnostic: mcp_configuration.RecoveryDiagnostic) Preparation {
    return .{
        .preparation = .{ .allocator = std.heap.c_allocator, .state = .{ .unavailable = reason }, .recovery_diagnostic = diagnostic },
        .management_health = health,
    };
}

fn quarantineFailure(err: mcp_configuration.FileStoreError) Preparation {
    return unavailable(if (err == error.ReadFailed) .read_failed else .corrupt, if (err == error.PersistenceOutcomeUnknown) .outcome_unknown else .recovery_required, if (err == error.PersistenceOutcomeUnknown) .quarantine_outcome_unknown else .quarantine_failed);
}

fn replaceRestoredBytes(slot: *?[]u8, bytes: []const u8) std.mem.Allocator.Error!void {
    const replacement = try std.heap.c_allocator.dupe(u8, bytes);
    if (slot.*) |previous| std.heap.c_allocator.free(previous);
    slot.* = replacement;
}

fn managementHealthAfterPreparation(
    state: mcp_configuration.PreparationState,
    recovery_health: mcp_configuration.StoreHealth,
) mcp_configuration.StoreHealth {
    return switch (state) {
        .empty, .available => recovery_health,
        .unavailable => if (recovery_health == .outcome_unknown)
            .outcome_unknown
        else
            .recovery_required,
    };
}

/// The real quarantine move over one engine shared by the tests here; it
/// takes no lock and holds nothing to release.
var test_engine: fs_engine.Engine = undefined;
var test_files: ?fs.Files = null;

fn testQuarantineMove() mcp_configuration.QuarantineMove {
    if (test_files == null) {
        test_engine.init(std.testing.io);
        test_files = test_engine.files(0);
    }
    return mcp_platform.quarantineMove(&test_files.?);
}

test "MCP startup keeps registry limits within AgentCore authority bounds" {
    try std.testing.expectEqual(@as(usize, 64), configuration_limits.max_servers);
    try std.testing.expectEqual(@as(usize, 1024), configuration_limits.max_tools_per_server);
    try std.testing.expectEqual(@as(usize, 24), configuration_limits.max_namespace_bytes);
    try std.testing.expectEqual(
        mcp_configuration.StoreHealth.recovery_required,
        managementHealthAfterPreparation(
            .{ .unavailable = .credential_store_unavailable },
            .ready,
        ),
    );
    try std.testing.expectEqual(
        mcp_configuration.StoreHealth.outcome_unknown,
        managementHealthAfterPreparation(
            .{ .unavailable = .read_failed },
            .outcome_unknown,
        ),
    );

    var manifest = try emptyRuntimeManifest(std.testing.allocator);
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 0), manifest.entries.len);
}

test "MCP startup classifies registry and journal together without deleting quarantined credentials" {
    const Probe = struct {
        var deletions: usize = 0;
        fn remove(_: ?*anyopaque, _: native_sdk.platform.CredentialKey) anyerror!void {
            deletions += 1;
            return error.UnexpectedDeletion;
        }
    };
    const current = "{\"schema_version\":4, \"generation\":4, \"oauth_operation\":null, \"servers\":[]}";
    const journal = "{\"schema_version\":1,\"base_generation\":0,\"target_generation\":1,\"candidate_locators\":[\"orphan\"],\"retired_locators\":[]}";
    const Case = struct {
        registry: ?[]const u8,
        transaction: ?[]const u8,
        generation: ?u64,
        ready: bool = true,
        isolated: bool = true,
        future_version: bool = false,
        diagnostic: mcp_configuration.RecoveryDiagnostic = .quarantined_credentials_retained,
    };
    for ([_]Case{
        .{ .registry = "{broken\r\n", .transaction = journal, .generation = 1 },
        .{ .registry = "", .transaction = journal, .generation = 1 },
        .{ .registry = current, .transaction = "{broken-journal\r\n", .generation = 4 },
        .{ .registry = current, .transaction = journal, .generation = 4 },
        .{ .registry = null, .transaction = "{\"schema_version\":1,\"base_generation\":5,\"target_generation\":6,\"candidate_locators\":[\"orphan\"],\"retired_locators\":[]}", .generation = null },
        .{ .registry = "{\"schema_version\":256,\"generation\":4,\"servers\":[]}", .transaction = journal, .generation = 1, .future_version = true },
        .{ .registry = current, .transaction = "{\"schema_version\":256}", .generation = 4, .future_version = true },
        .{ .registry = "{\"schema_version\":256.0,\"generation\":4,\"servers\":[]}", .transaction = null, .generation = 1, .future_version = true },
        .{ .registry = current, .transaction = "{\"schema_version\":256.0,\"base_generation\":4,\"target_generation\":5,\"candidate_locators\":[],\"retired_locators\":[]}", .generation = 4, .future_version = true },
        .{ .registry = "{\"schema_version\":5,\"generation\":4,\"servers\":[]}", .transaction = journal, .generation = null, .ready = false, .isolated = false, .future_version = true, .diagnostic = .unrecognized_format },
        .{ .registry = current, .transaction = "{\"schema_version\":2}", .generation = null, .ready = false, .isolated = false, .future_version = true, .diagnostic = .unrecognized_format },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const lock = try tmp.dir.createFile(std.testing.io, "fixture.lock", .{ .read = true, .truncate = false });
        defer lock.close(std.testing.io);
        var store: mcp_configuration.FileStore = .{ .io = std.testing.io, .dir = tmp.dir, .lock_file = lock, .quarantine_move = testQuarantineMove() };
        if (case.registry) |bytes| {
            if (bytes.len == 0) {
                const file = try tmp.dir.createFile(std.testing.io, mcp_configuration.file_name, .{});
                file.close(std.testing.io);
            } else try store.commit(bytes);
        }
        if (case.transaction) |bytes| try store.commitTransaction(bytes);
        const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
        defer harness.destroy(std.testing.allocator);
        var credentials: mcp_platform.CredentialStore = .{ .io = std.testing.io, .runtime = &harness.runtime, .main_thread_id = std.Thread.getCurrentId() };
        const effects = credentials.effects();
        try std.testing.expect(effects.create_fn(effects.context, "orphan", "preserved-secret-fixture"));
        Probe.deletions = 0;
        harness.runtime.options.platform.services.delete_credential_fn = Probe.remove;
        for (0..2) |boot| {
            var records: log.testing.Records = .{};
            var restored = try prepare(&store, &credentials, records.sink());
            defer restored.preparation.deinit();
            if (case.future_version and (!case.isolated or boot == 0))
                try records.expect(0, .@"storage.open_failed", .@"error", .{ .store = "mcp_configuration", .@"error" = "VersionUnknown", .origin = "user" });
            if (!case.isolated) {
                try std.testing.expectEqual(1, records.count);
            } else if (boot == 0) {
                try records.expect(1, .@"storage.quarantined", .warn, .{ .store = "mcp_configuration", .kind = if (case.generation == 1) "registry" else "journal", .origin = "unknown" });
            } else {
                try records.expect(0, .@"mcp.startup_recovery", .warn, .{ .diagnostic = "quarantined_credentials_retained", .origin = "unknown" });
            }
            try std.testing.expectEqual(case.diagnostic, restored.preparation.recovery_diagnostic);
            try std.testing.expectEqual(case.generation, restored.preparation.generation());
            try std.testing.expectEqual(if (case.ready) mcp_configuration.StoreHealth.ready else .recovery_required, restored.management_health);
            try std.testing.expectEqual(!case.ready, restored.preparation.state == .unavailable);
            try std.testing.expectEqual(@as(usize, 0), Probe.deletions);
            try std.testing.expectEqual(case.isolated, try store.hasQuarantine());
        }
        if (case.registry) |original| {
            if (std.mem.eql(u8, original, current) or !case.isolated) {
                const bytes = (try store.loadAlloc(std.testing.allocator)).?;
                defer std.testing.allocator.free(bytes);
                try std.testing.expectEqualStrings(original, bytes);
            }
        }
        const remaining = try store.loadTransactionAlloc(std.testing.allocator);
        defer if (remaining) |bytes| std.testing.allocator.free(bytes);
        if (case.isolated) try std.testing.expect(remaining == null) else try std.testing.expectEqualStrings(case.transaction.?, remaining.?);
        const secret = credentials.resolveSecret(std.testing.allocator, "orphan");
        try std.testing.expect(secret == .value);
        defer {
            std.crypto.secureZero(u8, secret.value);
            std.testing.allocator.free(secret.value);
        }
        try std.testing.expectEqualStrings("preserved-secret-fixture", secret.value);
    }
}

test "MCP startup migrates schema 3 and retires only the credentials its installation records held" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const lock = try tmp.dir.createFile(std.testing.io, "fixture.lock", .{ .read = true, .truncate = false });
    defer lock.close(std.testing.io);
    var store: mcp_configuration.FileStore = .{ .io = std.testing.io, .dir = tmp.dir, .lock_file = lock, .quarantine_move = testQuarantineMove() };
    var slots = [_]mcp_configuration.SecretSlotWire{.{ .name = "TOKEN", .credential_ref = "v1/kept-slot" }};
    var servers = [_]mcp_configuration.ServerWire{.{
        .id = "mcp-00000000000000000001",
        .namespace = "mcp_00000000000000000001",
        .display_name = "Files",
        .enabled = true,
        .negotiation = "automatic",
        .timeout_ms = 1000,
        .transport = .{ .kind = "stdio", .command = "node", .environment = &slots },
        .auth = .{ .kind = "static", .oauth = null },
        .connection_approval = null,
        .tools = &.{},
    }};
    var buffer: [mcp_configuration.max_store_bytes]u8 = undefined;
    const current = try mcp_configuration.encode(&buffer, .{ .schema_version = mcp_configuration.schema_version, .generation = 7, .oauth_operation = null, .servers = &servers }, configuration_limits);
    const record =
        \\"installation":{"task_id":1,"run_id":2,"source_message_id":2,"revision":3,"source_origin":"https://source.example","request_refs":["v1/request-a"],"credentials":[{"name":"token","manual":false,"credential_ref":"v1/intermediate"}],"phase":"ready","initial_grant_pending":false,"initial_grant_completed":true}
    ;
    const with_record = try std.mem.replaceOwned(u8, std.testing.allocator, current, "\"installation\":null", record);
    defer std.testing.allocator.free(with_record);
    const legacy = try std.mem.replaceOwned(u8, std.testing.allocator, with_record, "\"schema_version\":4", "\"schema_version\":3");
    defer std.testing.allocator.free(legacy);
    try store.commit(legacy);
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    var credentials: mcp_platform.CredentialStore = .{ .io = std.testing.io, .runtime = &harness.runtime, .main_thread_id = std.Thread.getCurrentId() };
    const effects = credentials.effects();
    for ([_][]const u8{ "v1/kept-slot", "v1/request-a", "v1/intermediate" }) |locator|
        try std.testing.expect(effects.create_fn(effects.context, locator, "synthetic-secret-fixture"));

    var records: log.testing.Records = .{};
    var restored = try prepare(&store, &credentials, records.sink());
    defer restored.preparation.deinit();
    try std.testing.expectEqual(mcp_configuration.StoreHealth.ready, restored.management_health);
    try std.testing.expectEqual(@as(?u64, 8), restored.preparation.generation());
    const bytes = (try store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"schema_version\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "request-a") == null);
    try std.testing.expect((try store.loadTransactionAlloc(std.testing.allocator)) == null);
    for ([_]struct { []const u8, bool }{ .{ "v1/kept-slot", true }, .{ "v1/request-a", false }, .{ "v1/intermediate", false } }) |case| {
        const secret = credentials.resolveSecret(std.testing.allocator, case[0]);
        defer if (secret == .value) {
            std.crypto.secureZero(u8, secret.value);
            std.testing.allocator.free(secret.value);
        };
        try std.testing.expectEqual(case[1], secret == .value);
    }
}

test "MCP startup logs a failed OAuth recovery commit" {
    const Fail = struct {
        fn sync(_: ?*anyopaque, _: std.Io.File) std.Io.File.SyncError!void {
            return error.InputOutput;
        }
    };
    var server: mcp_configuration.ServerWire = .{
        .id = "oauth",
        .namespace = "oauth",
        .display_name = "private-log-sentinel",
        .enabled = true,
        .timeout_ms = 1000,
        .negotiation = "automatic",
        .tools = &.{},
        .transport = .{ .kind = "streamable_http", .url = "https://private.example.test/mcp" },
        .connection_approval = null,
        .auth = .{ .kind = "oauth", .oauth = .{
            .status = "client_registration_required",
            .consent = null,
            .grant = null,
            .registration = .{ .kind = "dynamic_registration", .issuer = null, .client_id = null, .token_endpoint_auth_method = null, .client_credential_revision = 0, .client_secret_ref = null },
        } },
    };
    const connection = mcp_configuration.connectionFingerprint(server);
    server.connection_approval = .{ .fingerprint = &connection };
    const consent: mcp_configuration.OauthConsentDraftWire = .{ .resource = server.transport.url.?, .issuer = "https://private.example.test", .scopes = &.{}, .redirect_uri = "http://127.0.0.1:43123/callback" };
    const fingerprint = mcp_configuration.oauthConsentDraftFingerprint(server, 1, consent).?;
    var storage: [4096]u8 = undefined;
    var servers = [_]mcp_configuration.ServerWire{server};
    const bytes = try mcp_configuration.encode(&storage, .{
        .schema_version = mcp_configuration.schema_version,
        .generation = 1,
        .servers = &servers,
        .oauth_operation = .{ .id = "operation", .kind = "dynamic_registration", .server_id = server.id, .connection_fingerprint = &connection, .consent_epoch = 1, .consent_fingerprint = &fingerprint, .token_revision = null, .consent_draft = consent },
    }, configuration_limits);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const lock = try tmp.dir.createFile(std.testing.io, "fixture.lock", .{ .read = true });
    defer lock.close(std.testing.io);
    var store: mcp_configuration.FileStore = .{ .io = std.testing.io, .dir = tmp.dir, .lock_file = lock };
    try store.commit(bytes);
    var vtable = std.testing.io.vtable.*;
    vtable.fileSync = Fail.sync;
    store.io.vtable = &vtable;
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    var credentials: mcp_platform.CredentialStore = .{ .io = std.testing.io, .runtime = &harness.runtime, .main_thread_id = std.Thread.getCurrentId() };
    var records: log.testing.Records = .{};
    var restored = try prepare(&store, &credentials, records.sink());
    defer restored.preparation.deinit();
    try std.testing.expectEqual(.recovery_required, restored.management_health);
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"storage.health_changed", .@"error", .{ .store = "mcp_configuration", .from = "ready", .to = "recovery_required", .origin = "unknown" });
}

test "MCP startup does not turn read failure into empty configuration" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const lock = try tmp.dir.createFile(std.testing.io, "fixture.lock", .{ .read = true, .truncate = false });
    defer lock.close(std.testing.io);
    try tmp.dir.createDir(std.testing.io, mcp_configuration.file_name, .default_dir);
    var store: mcp_configuration.FileStore = .{ .io = std.testing.io, .dir = tmp.dir, .lock_file = lock, .quarantine_move = testQuarantineMove() };
    var restored = try prepare(&store, null, null);
    defer restored.preparation.deinit();
    try std.testing.expectEqual(mcp_configuration.PreparationState{ .unavailable = .read_failed }, restored.preparation.state);
    try std.testing.expectEqual(mcp_configuration.RecoveryDiagnostic.read_failed, restored.preparation.recovery_diagnostic);
    try std.testing.expectEqual(mcp_configuration.StoreHealth.recovery_required, restored.management_health);
    try std.testing.expect(!(try store.hasQuarantine()));
}

test "MCP startup keeps the supported schema one migration policy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const lock = try tmp.dir.createFile(std.testing.io, "fixture.lock", .{ .read = true, .truncate = false });
    defer lock.close(std.testing.io);
    var store: mcp_configuration.FileStore = .{ .io = std.testing.io, .dir = tmp.dir, .lock_file = lock, .quarantine_move = testQuarantineMove() };
    try store.commit("{\"schema_version\":1,\"generation\":7,\"servers\":[]}");
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    var credentials: mcp_platform.CredentialStore = .{ .io = std.testing.io, .runtime = &harness.runtime, .main_thread_id = std.Thread.getCurrentId() };
    var restored = try prepare(&store, &credentials, null);
    defer restored.preparation.deinit();
    try std.testing.expectEqual(@as(?u64, 7), restored.preparation.generation());
    try std.testing.expectEqual(mcp_configuration.StoreHealth.ready, restored.management_health);
    try std.testing.expectEqual(mcp_configuration.RecoveryDiagnostic.none, restored.preparation.recovery_diagnostic);
    const bytes = (try store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(mcp_configuration.schema_version, try mcp_configuration.registrySourceSchemaVersion(std.testing.allocator, bytes));
    try std.testing.expect(!(try store.hasQuarantine()));
}

test "MCP startup keeps quarantine write failure and unknown outcome unavailable until restart recovery" {
    const Probe = struct {
        var base: std.Io = undefined;
        var unknown: bool = false;
        var fail_sync: bool = false;
        fn move(_: ?*anyopaque, io: std.Io, old: std.Io.Dir, new: std.Io.Dir, request: mcp_configuration.QuarantineMove.Request) mcp_configuration.FileStoreError!void {
            if (request == .journal and !unknown) return error.WriteFailed;
            try testQuarantineMove().move(io, old, new, request);
            if (request == .journal) fail_sync = true;
        }
        fn sync(raw: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
            if (fail_sync) {
                fail_sync = false;
                return error.InputOutput;
            }
            return base.vtable.fileSync(raw, file);
        }
    };
    for ([_]bool{ false, true }) |unknown| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const lock = try tmp.dir.createFile(std.testing.io, "fixture.lock", .{ .read = true, .truncate = false });
        defer lock.close(std.testing.io);
        var store: mcp_configuration.FileStore = .{ .io = std.testing.io, .dir = tmp.dir, .lock_file = lock, .quarantine_move = testQuarantineMove() };
        try store.commit("broken registry");
        try store.commitTransaction("broken journal");
        const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
        defer harness.destroy(std.testing.allocator);
        var credentials: mcp_platform.CredentialStore = .{ .io = std.testing.io, .runtime = &harness.runtime, .main_thread_id = std.Thread.getCurrentId() };
        Probe.base = std.testing.io;
        Probe.unknown = unknown;
        Probe.fail_sync = false;
        var vtable = std.testing.io.vtable.*;
        store.quarantine_move = .{ .move_fn = Probe.move };
        vtable.fileSync = Probe.sync;
        store.io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
        var failed = try prepare(&store, &credentials, null);
        defer failed.preparation.deinit();
        try std.testing.expect(failed.preparation.state == .unavailable);
        try std.testing.expectEqual(if (unknown) mcp_configuration.StoreHealth.outcome_unknown else .recovery_required, failed.management_health);
        try std.testing.expectEqual(if (unknown) mcp_configuration.RecoveryDiagnostic.quarantine_outcome_unknown else .quarantine_failed, failed.preparation.recovery_diagnostic);
        store.io = std.testing.io;
        store.quarantine_move = testQuarantineMove();
        var records: log.testing.Records = .{};
        var recovered = try prepare(&store, &credentials, records.sink());
        defer recovered.preparation.deinit();
        try records.expect(0, .@"storage.quarantined", .warn, .{ .store = "mcp_configuration", .kind = "registry", .origin = "unknown" });
        try std.testing.expectEqual(mcp_configuration.StoreHealth.ready, recovered.management_health);
        try std.testing.expectEqual(@as(?u64, 1), recovered.preparation.generation());
        try std.testing.expectEqual(mcp_configuration.RecoveryDiagnostic.quarantined_credentials_retained, recovered.preparation.recovery_diagnostic);
    }
}

test "MCP wire decoders accept integral decimal schema versions" {
    const allocator = std.testing.allocator;
    var supported_registry = try mcp_configuration.decode(
        allocator,
        "{\"schema_version\":4.0,\"generation\":4,\"oauth_operation\":null,\"servers\":[]}",
        configuration_limits,
    );
    defer supported_registry.deinit();
    try std.testing.expectEqual(4, supported_registry.value.schema_version);

    var supported_journal = try mcp_configuration.decodeTransaction(
        allocator,
        "{\"schema_version\":1.0,\"base_generation\":4,\"target_generation\":5,\"candidate_locators\":[],\"retired_locators\":[]}",
        configuration_limits,
    );
    defer supported_journal.deinit();
    try std.testing.expectEqual(1, supported_journal.value.schema_version);
}

test "MCP startup schema diagnostics use the integer decoder's numeric precision" {
    const Case = struct { version: []const u8, future: bool };
    inline for ([_]Case{
        .{ .version = "2.56e2", .future = true },
        .{ .version = "9223372036854775808", .future = true },
        .{ .version = "-9223372036854775809", .future = false },
        .{ .version = "256.000000000000000001", .future = false },
    }) |case| {
        var records: log.testing.Records = .{};
        logSchemaFailure(records.sink(), "{\"schema_version\":" ++ case.version ++ "}", null, mcp_configuration.schema_version, error.RegistryCorrupt);
        try records.expect(0, .@"storage.open_failed", .@"error", .{
            .store = "mcp_configuration",
            .@"error" = if (case.future) "VersionUnknown" else "RegistryCorrupt",
            .origin = if (case.future) "user" else "unknown",
        });
    }
}
