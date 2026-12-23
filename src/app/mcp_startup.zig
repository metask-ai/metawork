const log = @import("metawork_log_contract");
const std = @import("std");
const native_sdk = @import("native_sdk");
const agent = @import("metawork_agent");
const mcp_configuration = @import("metawork_product_mcp").contract;
const mcp_platform = @import("metawork_mcp_platform");
const config_file = @import("config_file");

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
    var restored_bytes = configuration_store.loadAllocWithCause(std.heap.c_allocator) catch |err| damaged: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (!config_file.isDamage(err)) {
            log.storageOpenFailed(sink, .mcp_configuration, err);
            return unavailable(.read_failed);
        }
        configuration_store.setAside(err) catch |failure| return setAsideFailed(sink, failure);
        break :damaged null;
    };
    defer if (restored_bytes) |bytes| std.heap.c_allocator.free(bytes);
    var source_schema_version: ?u8 = null;
    var restored_registry: ?std.json.Parsed(mcp_configuration.RegistryWire) = if (restored_bytes) |bytes|
        decodeRegistry(bytes, &source_schema_version) catch |err| damaged: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            configuration_store.setAside(err) catch |failure| return setAsideFailed(sink, failure);
            std.heap.c_allocator.free(bytes);
            restored_bytes = null;
            break :damaged null;
        }
    else
        null;
    defer if (restored_registry) |*registry| registry.deinit();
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
        },
        error.TransactionCorrupt, error.TransactionGenerationMismatch, error.TransactionRegistryMismatch => {
            configuration_store.setAsideTransaction(err) catch |failure| return setAsideFailed(sink, failure);
        },
        else => {
            log.storageOpenFailed(sink, .mcp_configuration, err);
            recovery_failed = true;
            management_health = .recovery_required;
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
    const preparation = try mcp_configuration.prepare(
        std.heap.c_allocator,
        restored_bytes,
        true,
        recovery_failed,
        credential_store.resolver(),
        configuration_limits,
    );
    if (management_health == .ready and !recovery_failed) log.storageOpened(sink, .mcp_configuration, mcp_configuration.schema_version, migrations_applied);
    return .{
        .preparation = preparation,
        .management_health = managementHealthAfterPreparation(
            preparation.state,
            management_health,
        ),
    };
}

fn decodeRegistry(bytes: []const u8, source_schema_version: *?u8) !std.json.Parsed(mcp_configuration.RegistryWire) {
    source_schema_version.* = try mcp_configuration.registrySourceSchemaVersion(std.heap.c_allocator, bytes);
    return mcp_configuration.decode(std.heap.c_allocator, bytes, configuration_limits);
}

fn setAsideFailed(sink: ?log.Sink, failure: anyerror) Preparation {
    log.storageOpenFailed(sink, .mcp_configuration, failure);
    return unavailable(.corrupt);
}

fn unavailable(reason: mcp_configuration.UnavailableReason) Preparation {
    return .{
        .preparation = .{ .allocator = std.heap.c_allocator, .state = .{ .unavailable = reason } },
        .management_health = .recovery_required,
    };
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

test "MCP startup sets a damaged registry or journal aside and deletes no credential" {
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
        /// What starts once the damaged part is gone.
        generation: ?u64 = null,
        aside: usize,
    };
    for ([_]Case{
        .{ .registry = "{broken\r\n", .transaction = journal, .aside = 2 },
        .{ .registry = "", .transaction = journal, .aside = 2 },
        .{ .registry = &(.{' '} ** (mcp_configuration.max_store_bytes + 1)), .transaction = journal, .aside = 2 },
        .{ .registry = "{broken", .transaction = null, .aside = 1 },
        .{ .registry = "{\"schema_version\":5,\"generation\":4,\"servers\":[]}", .transaction = journal, .aside = 2 },
        .{ .registry = "{\"schema_version\":256,\"generation\":4,\"servers\":[]}", .transaction = journal, .aside = 2 },
        .{ .registry = current, .transaction = "{broken-journal\r\n", .generation = 4, .aside = 1 },
        .{ .registry = current, .transaction = "", .generation = 4, .aside = 1 },
        .{ .registry = current, .transaction = "{\"schema_version\":2}", .generation = 4, .aside = 1 },
        .{ .registry = current, .transaction = journal, .generation = 4, .aside = 1 },
        .{ .registry = null, .transaction = "{\"schema_version\":1,\"base_generation\":5,\"target_generation\":6,\"candidate_locators\":[\"orphan\"],\"retired_locators\":[]}", .aside = 1 },
    }) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const directory: config_file.testing.Directory = try .of(tmp.dir);
        var store = mcp_configuration.testing.store(directory.path());
        if (case.registry) |bytes| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = store.registry.name, .data = bytes });
        if (case.transaction) |bytes| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = store.transaction.name, .data = bytes });
        const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
        defer harness.destroy(std.testing.allocator);
        var credentials: mcp_platform.CredentialStore = .{ .io = std.testing.io, .runtime = &harness.runtime, .main_thread_id = std.Thread.getCurrentId() };
        const effects = credentials.effects();
        try std.testing.expect(effects.create_fn(effects.context, "orphan", "preserved-secret-fixture"));
        Probe.deletions = 0;
        harness.runtime.options.platform.services.delete_credential_fn = Probe.remove;

        // Nothing can be set aside: MCP stays off and both files stay.
        var refusing: mcp_configuration.FileStore = .{ .registry = config_file.testing.stuck(store.registry), .transaction = config_file.testing.stuck(store.transaction) };
        var stuck = try prepare(&refusing, &credentials, null);
        defer stuck.preparation.deinit();
        try std.testing.expectEqual(mcp_configuration.PreparationState{ .unavailable = .corrupt }, stuck.preparation.state);
        try std.testing.expectEqual(mcp_configuration.StoreHealth.recovery_required, stuck.management_health);
        try expectFile(tmp.dir, store.registry.name, case.registry);
        try expectFile(tmp.dir, store.transaction.name, case.transaction);

        for (0..2) |_| {
            var restored = try prepare(&store, &credentials, null);
            defer restored.preparation.deinit();
            try std.testing.expectEqual(mcp_configuration.StoreHealth.ready, restored.management_health);
            try std.testing.expectEqual(case.generation, restored.preparation.generation());
            try std.testing.expect(restored.preparation.state != .unavailable);
            try std.testing.expectEqual(0, Probe.deletions);
            try expectFile(tmp.dir, store.registry.name, if (case.generation != null) case.registry else null);
            try expectFile(tmp.dir, store.transaction.name, null);
            var aside: usize = 0;
            var entries = tmp.dir.iterate();
            while (try entries.next(std.testing.io)) |entry| {
                if (std.mem.endsWith(u8, entry.name, ".quarantine")) aside += 1;
            }
            try std.testing.expectEqual(case.aside, aside);
        }
        const secret = credentials.resolveSecret(std.testing.allocator, "orphan");
        try std.testing.expect(secret == .value);
        defer {
            std.crypto.secureZero(u8, secret.value);
            std.testing.allocator.free(secret.value);
        }
        try std.testing.expectEqualStrings("preserved-secret-fixture", secret.value);
    }
}

test "MCP startup finishes the change that was to add the first connector" {
    const Probe = struct {
        var deletions: usize = 0;
        fn remove(_: ?*anyopaque, key: native_sdk.platform.CredentialKey) anyerror!void {
            deletions += 1;
            try std.testing.expectEqualStrings("candidate", key.account);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory: config_file.testing.Directory = try .of(tmp.dir);
    var store = mcp_configuration.testing.store(directory.path());
    try store.commitTransaction("{\"schema_version\":1,\"base_generation\":0,\"target_generation\":1,\"candidate_locators\":[\"candidate\"],\"retired_locators\":[]}");
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    var credentials: mcp_platform.CredentialStore = .{ .io = std.testing.io, .runtime = &harness.runtime, .main_thread_id = std.Thread.getCurrentId() };
    Probe.deletions = 0;
    harness.runtime.options.platform.services.delete_credential_fn = Probe.remove;
    for (0..2) |_| {
        var restored = try prepare(&store, &credentials, null);
        defer restored.preparation.deinit();
        try std.testing.expectEqual(mcp_configuration.PreparationState.empty, restored.preparation.state);
        try std.testing.expectEqual(mcp_configuration.StoreHealth.ready, restored.management_health);
        try std.testing.expectEqual(1, Probe.deletions);
        try expectFile(tmp.dir, store.registry.name, null);
        try expectFile(tmp.dir, store.transaction.name, null);
    }
}

fn expectFile(dir: std.Io.Dir, name: []const u8, expected: ?[]const u8) !void {
    const bytes = dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(1024 * 1024)) catch |err| {
        if (err != error.FileNotFound) return err;
        return std.testing.expect(expected == null);
    };
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(expected orelse return error.TestUnexpectedResult, bytes);
}

test "MCP startup migrates schema 3 and retires only the credentials its installation records held" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory: config_file.testing.Directory = try .of(tmp.dir);
    var store = mcp_configuration.testing.store(directory.path());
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
    const directory: config_file.testing.Directory = try .of(tmp.dir);
    var store = mcp_configuration.testing.store(directory.path());
    try store.commit(bytes);
    var interrupted: config_file.testing.Interrupted = .{ .inner = store.registry.files, .left = 0 };
    store.registry.files = interrupted.files();
    store.transaction.files = interrupted.files();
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
    const directory: config_file.testing.Directory = try .of(tmp.dir);
    var store = mcp_configuration.testing.store(directory.path());
    try tmp.dir.createDir(std.testing.io, store.registry.name, .default_dir);
    var restored = try prepare(&store, null, null);
    defer restored.preparation.deinit();
    try std.testing.expectEqual(mcp_configuration.PreparationState{ .unavailable = .read_failed }, restored.preparation.state);
    try std.testing.expectEqual(mcp_configuration.StoreHealth.recovery_required, restored.management_health);
    try std.testing.expectEqual(.directory, (try tmp.dir.statFile(std.testing.io, store.registry.name, .{})).kind);
}

test "MCP startup keeps the supported schema one migration policy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory: config_file.testing.Directory = try .of(tmp.dir);
    var store = mcp_configuration.testing.store(directory.path());
    try store.commit("{\"schema_version\":1,\"generation\":7,\"servers\":[]}");
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    var credentials: mcp_platform.CredentialStore = .{ .io = std.testing.io, .runtime = &harness.runtime, .main_thread_id = std.Thread.getCurrentId() };
    var restored = try prepare(&store, &credentials, null);
    defer restored.preparation.deinit();
    try std.testing.expectEqual(@as(?u64, 7), restored.preparation.generation());
    try std.testing.expectEqual(mcp_configuration.StoreHealth.ready, restored.management_health);
    const bytes = (try store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(mcp_configuration.schema_version, try mcp_configuration.registrySourceSchemaVersion(std.testing.allocator, bytes));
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
