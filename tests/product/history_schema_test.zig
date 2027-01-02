const std = @import("std");
const schema = @import("product_control_history_schema");
const sql = @import("metawork_storage_sql");
const sqlite = @import("metawork_storage_sqlite");
const fixture_support = @import("history_schema_fixture");
const digest_key = fixture_support.digest_key;
const insertAtVersion = fixture_support.insertAtVersion;
const history = struct {
    pub const wire = fixture_support.wire;
    pub const limits = fixture_support.limits;
    pub const fixture = @import("history_schema_fixture").fixture;
    pub const Batch = schema.codec.Batch;
    pub fn batchFor(allocator: std.mem.Allocator, state: wire.StateWire) !Batch {
        return schema.codec.batchFor(allocator, state, limits);
    }
    pub fn load(allocator: std.mem.Allocator, database: sql.Database) !wire.StateWire {
        return schema.codec.load(allocator, std.testing.allocator, database, limits);
    }
};

fn save(allocator: std.mem.Allocator, database: sql.Database, state: history.wire.StateWire) !history.Batch {
    const buffer = try allocator.alloc(u8, history.wire.max_store_bytes);
    _ = try history.wire.encode(buffer, state, history.limits);
    const batch = try history.batchFor(allocator, state);
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.mutate(batch.mutations.items));
    return batch;
}

fn expectSame(allocator: std.mem.Allocator, database: sql.Database, expected: history.wire.StateWire) !void {
    const actual = try history.load(allocator, database);
    // Top-level identity sets have a canonical order; nested arrays do not.
    var canonical = expected;
    canonical.workspaces = try allocator.dupe(history.wire.WorkspaceWire, expected.workspaces);
    canonical.tasks = try allocator.dupe(history.wire.TaskWire, expected.tasks);
    std.mem.sort(history.wire.WorkspaceWire, canonical.workspaces, {}, struct {
        fn less(_: void, a: history.wire.WorkspaceWire, b: history.wire.WorkspaceWire) bool {
            return a.id < b.id;
        }
    }.less);
    std.mem.sort(history.wire.TaskWire, canonical.tasks, {}, struct {
        fn less(_: void, a: history.wire.TaskWire, b: history.wire.TaskWire) bool {
            return a.id < b.id;
        }
    }.less);
    const expected_buffer = try std.testing.allocator.alloc(u8, history.wire.max_store_bytes);
    defer std.testing.allocator.free(expected_buffer);
    const actual_buffer = try std.testing.allocator.alloc(u8, history.wire.max_store_bytes);
    defer std.testing.allocator.free(actual_buffer);
    try std.testing.expectEqualSlices(u8, try history.wire.encode(expected_buffer, canonical, history.limits), try history.wire.encode(actual_buffer, actual, history.limits));
}

fn temporaryPath(allocator: std.mem.Allocator, dir: std.Io.Dir) ![]const u8 {
    var bytes: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(std.testing.io, &bytes);
    return std.fs.path.join(allocator, &.{ bytes[0..len], "history.db" });
}

/// Every merged history migration: its name and the SHA-256 of its SQL. A
/// store records the same facts for each migration it ran, and one whose
/// record no longer agrees does not open. So a line here never changes; a new
/// migration appends its own.
const merged_migrations = [_]struct { []const u8, []const u8 }{
    .{ "product_history", "37c9fa21f1946091a4dca77dbad791469f997e42f776c839ed5da02767bc0682" },
    .{ "run_model_error", "81122f40bfb7e36dbb200a86bb958e0dbb2abf83324d72bf33f9f45c9ec07a2c" },
    .{ "workspace_project_removal", "0eff4abc36e1128454d56fa4c85c5512958ae3d31e08709d3d2228188ca584c8" },
    .{ "generated_video_references", "341283289e62f1ae2c77f4fbf0c45b04f083a66533608f7a645bd5a5e66a1c71" },
    .{ "input_submission_failure", "20b51acd9276f32c0b6b7df16a679445ac9b7b8696decc0d46b8cdd60d7963bf" },
    .{ "input_admission_failure_categories", "ed401c63d162c23f4147486b60c6a1fd075b07adbdfd885edf23893c953b113f" },
    .{ "input_failure_history_domain", "2bfd2a8b3b473f4ff276d42b2ce6d98330eea9eae55ce34825754e51f3238a06" },
    .{ "run_cause_approval_mode_change", "5d45ddfaa082e07ad1b1e82e129a390a47d03e664034d4ecf8cbe33286f5654c" },
    .{ "attachment_media_identity", "8cfdaaca4e37ae88176a74414491217dcb6cb99f477cde455529d630c69cab2f" },
    .{ "conversation_position", "ee33233714d871758c93aaaaebdfcb5060d084816bd9f2ea8c4ef479ba625e71" },
    .{ "run_output_updates", "a81fad1f1b74beac75ecf1c7756db041ffd326ce98c124d512d320cc071805d5" },
    .{ "task_project_membership", "3ff5cca5d4b394851d8694ca7be3f719de7d086f9bd1e66cb6950677418390a7" },
    .{ "multimodal_skill_selection", "9b7a9bf18aa6981003c4e2ac0d3a2272caae5cdcb8d53c89778bbf2949a1d18c" },
    .{ "unbounded_run_tools", "5df29871425dc90d471ed6baa2e196229d51ec453acf927d871245a91a0610e9" },
    .{ "task_handoff", "da8e856e719050cc8b4481a5727c0c7578f05f5bf058f55ab84a7790884f6755" },
    .{ "run_cause_account_logout", "0b901ecb1662c1069fa94c13860bd287ec9d7ab5a15addfa34b936ae642ac13a" },
    .{ "attachment_original_identity", "0710631499c687fc9ac1adbd2bcc59df3db4250cd9ef68c63c3555ad8d42b3a6" },
    .{ "run_process", "5b01c1fabf53f255a62e157adad618fc65f6c7ed3dc825b364da5403ff363f6e" },
    .{ "live_profile_run", "e1c3ab7e179a61a72df970ea0c5e2b77642063964f2e0fbf16a7b91524f00c6b" },
    .{ "run_budget_causes", "049428aaea9addb34a7cb854b59c2250e6fdcb02d389fdbce41c6b293292e22d" },
    .{ "task_project_pinning", "083fda6ac80e637f3f2db134f53a7313a0fe8e0f610744aad2b691ed8fa20ddb" },
    .{ "run_environment_fault", "51f8bdb58490d32f667b5379efc6221ca98f47ac0e6bc00cad06c4fff70202bc" },
    .{ "owned_task_floor", "81ed26510fcb093bca8d6ab36e0033f31996bf94db348a00efb525722a3818b4" },
    .{ "task_permission_grants", "adc77a7a6c53ee8106ac8d7f8b7dde4478776212a32a9ed573cccf3174b64d46" },
    .{ "permission_reads_and_fetches", "6da121ca69801e12e303210121dfa8592eb9078e7436e277fca608106bb8eeab" },
    .{ "data_root_relocations", "e337f67d6d2523558a6ae8842db358a15cb871f06164d80613093c31fdc40aed" },
    .{ "unattended_approval", "f7cb822a5fe8c88e3249a5b4b45b0972d9f3d5164a118f580265fd3e86bef9b6" },
    .{ "permission_review_audit", "53a4bcd709b2b05f5a30dbf8f12f1f279641a1ed47854611b9308aa876573cc8" },
    .{ "default_approval_mode_reset", "4aa23aa5da178c5ae2b7730512898c9441468de7aab8dd682440f111c2572267" },
    .{ "output_kinds_and_places", "a6cf7dc5b11805d75f3dfd9395ce364c7a7452f8c114ef31e1633133d735158c" },
    .{ "run_recovery", "49128da3f348964fbe08db12be359065c8d2b3daa0c492a0db3ec79647d66b46" },
    .{ "checkpoint_message_count", "a1f6dd069b0ffaf6fe2c27a795ccdfe06d11d0317ff32bc06c63d3bfd990d214" },
    .{ "checkpoint_context", "c701607b1addc2e721275579de9a873666c431c18c1f721d9122f9e6f20b181b" },
    .{ "run_tool_mcp_name", "e180ecf43e4819a1a2fe1f92eb27cc975a10d5eed14052ad92a4a6c83331f6d6" },
    .{ "run_updated_output_contents", "41985c19cd61c97388d9de0cc7a3b18feba7ad8299eadf435e2a0a22a533efca" },
    .{ "audio_outputs", "c2e8c9c2867e1ad7ffbb20f526fb4a4939c61178ca46b5690deacf29541cded4" },
    .{ "message_quotes", "6aa31ee209495fa0847ddd5670b7c53b966786491f34fa735ba7144aeca107a1" },
    .{ "run_context_compacted", "09b12307d5425eeaf5f97ae953f216f8c562d3fd6f6756dd03fa0e28aab08cf2" },
    .{ "task_reasoning_effort", "2384afc825bac879e85270dcb2c8bc4fdaa56ba452e34c365bb526c5bdefc689" },
    .{ "requested_calls", "22045f0c84bb88259b130ac248c4f00e81c16e7dee731d24b23cba4464587e66" },
    .{ "skipped_requests", "7d7e57a4ac3c246048c4ccedd14084938f09e63a0f3d66c500ad36576d8cb131" },
    .{ "task_shared_session", "4c069cb86676fb58773b70635e294f2648817466eb92c19d03e7f3be669c95f3" },
    .{ "run_media_jobs", "9564a0b24cc08270b22a933ed5e6b926c3d1931c4349c28a293e9e5cbbb953c9" },
    .{ "task_title_by_user", "32ce74acde6c6dd5bd8c203fe711965ca9bb08497cd25f73a2006b789f54d49a" },
    .{ "output_names", "afede886017b62bb48f419010f4faeb703aa772fb59be34a8bcda10897865bee" },
    .{ "task_started_by", "91dbf1cf43068e2dfdc6bd538f63fc63ff90d3d661af22974cac674e689024e6" },
};

test "a merged history migration never changes" {
    for (schema.migrations, 0..) |migration, index| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(migration.sql, &digest, .{});
        const actual = std.fmt.bytesToHex(digest, .lower);
        if (index >= merged_migrations.len) {
            std.debug.print("migration {d} is new; append its line to merged_migrations:\n    .{{ \"{s}\", \"{s}\" }},\n", .{ migration.version, migration.name, actual });
            return error.MigrationNotRecorded;
        }
        const name, const merged = merged_migrations[index];
        if (std.mem.eql(u8, name, migration.name) and std.mem.eql(u8, merged, &actual)) continue;
        std.debug.print("migration {d} ({s}) changed after it was merged; put it back and append a new one\n", .{ migration.version, name });
        return error.MergedMigrationChanged;
    }
    try std.testing.expectEqual(merged_migrations.len, schema.migrations.len);
}

test "every later migration keeps what the last release wrote" {
    // 0.3.11 shipped the first 35. A migration that means to change what is
    // stored says so in the state expected here, or in a test of its own when
    // it touches a field this state leaves out.
    const released = 35;
    const tables = [_][]const u8{ "history_state", "workspaces", "tasks", "runs", "run_tools", "run_thinking", "run_file_changes", "task_compacts", "task_ui_history", "task_permission_grants", "task_input_submissions", "run_additional_inputs", "retained_records", "data_root_relocations" };
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    const task = &state.tasks[0];
    const run = &task.runs[0];
    const record = &task.ui_history[0];
    var thinking = [_]history.wire.ThinkingWire{.{ .order = run.next_activity_order, .after_output_count = 0, .text = "first thought", .bytes = 13, .elapsed_ms = 27, .redacted = true, .truncated = false }};
    run.next_activity_order += 1;
    run.thinking = &thinking;
    run.tools[0].after_output_count = 0;
    var outputs = [_]history.wire.OutputWire{.{ .id = "01" ** 16, .locator = "report.docx", .kind = "file", .anchor = null, .size_bytes = 42, .sha256 = "ab" ** 32, .redacted = false }};
    run.outputs = &outputs;
    run.model_error = modelErrorFixture();
    task.handoff = .{ .account = "a" ** 64, .ids = &.{ "new", "old" }, .preferred = true };
    task.creation_receipt = @splat(17);
    task.model_intent = .{ .source_id = "metask", .model_id = "next-model", .revision = 7 };
    task.pinned = true;
    var grants = [_]history.wire.PermissionGrantWire{.{ .schema = 1, .id = 5, .effect = "allow", .kind = "exact_call", .tool_namespace = "builtin", .tool_name = "Read", .tool_binding = "read-route", .key = "a" ** 64, .run_id = record.run_id, .request_id = record.request_id }};
    task.permission_grants = &grants;
    record.answered_by = "policy";
    record.policy_basis = "grant";
    record.grant_id = 5;
    var before: [tables.len]?i64 = undefined;
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..released]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, released);
        // Two kinds of row the state does not carry.
        const beside = [_]sql.Mutation{
            .{ .statement = .{ .sql = "INSERT INTO retained_records(kind,id,occurrence,recent_order,payload) VALUES('task',X'0000000000000001',0,X'0000000000000001',X'ff')" } },
            .{ .statement = .{ .sql = "INSERT INTO data_root_relocations(old_root,new_root) VALUES(X'2F6F6C64',X'2F6E6577')" } },
        };
        try std.testing.expectEqual(sql.MutationOutcome.committed, old.capability().mutate(&beside));
        inline for (tables, &before) |table, *rows| {
            rows.* = try rowCount(old.capability(), table);
            try std.testing.expect(rows.*.? != 0);
        }
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    try expectSame(a, db.capability(), state);
    inline for (tables, before) |table, rows| try std.testing.expectEqual(rows, try rowCount(db.capability(), table));
}

fn rowCount(database: sql.Database, comptime table: []const u8) !?i64 {
    var count: Count = .{};
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.query("SELECT COUNT(*) FROM " ++ table, &.{}, count.receiver()));
    return count.value;
}

test "v17 tool anchors stay unknown and new process rows round trip" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temp.dir);
    const state = try history.fixture(a);
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..17]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 17);
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    try expectSame(a, db.capability(), state);
    var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
    defer repo.deinit();
    try repo.seed(state, .{});
    const run = &state.tasks[0].runs[0];
    try std.testing.expect(run.tools[0].after_output_count == null);
    var blocks = [_]history.wire.ThinkingWire{.{ .order = run.next_activity_order, .after_output_count = 0, .text = "sanitized ***", .bytes = 16, .elapsed_ms = 27, .redacted = true, .truncated = false }};
    run.next_activity_order += 1;
    run.thinking = &blocks;
    run.tools[0].after_output_count = 0;
    var tx = try repo.prepare(state, .{}, @splat(1));
    defer tx.deinit();
    try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
    try expectSame(a, db.capability(), state);
}

test "handoff headers migrate without inventing links and persist with the local task" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temp.dir);
    const state = try history.fixture(a);
    var first_store: [32]u8 = undefined;
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..14]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 14);
    }
    {
        const current = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer current.destroy() catch unreachable;
        try expectSame(a, current.capability(), state);
        var repo = schema.repository.Repository.init(std.testing.allocator, current.capability(), history.limits, digest_key);
        defer repo.deinit();
        first_store = repo.instance() orelse return error.MissingStoreIdentity;
        try repo.seed(state, .{});
        state.tasks[0].handoff = .{ .account = "a" ** 64, .ids = &.{ "new", "old" }, .preferred = true };
        state.tasks[0].creation_receipt = @splat(17);
        try std.testing.expectError(error.OutsideCommitScope, repo.prepareHeaders(state, .{}, @splat(1), .{ .task_ids = &.{} }));
        var tx = try repo.prepareHeaders(state, .{}, @splat(1), .{ .task_ids = &.{state.tasks[0].id} });
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
    }
    const reopened = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer reopened.destroy() catch unreachable;
    try expectSame(a, reopened.capability(), state);
    var repo = schema.repository.Repository.init(a, reopened.capability(), history.limits, digest_key);
    defer repo.deinit();
    try std.testing.expectEqual(first_store, repo.instance().?);

    const second = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = try std.mem.concat(a, u8, &.{ path, ".rebuilt" }) }, schema.migrations);
    defer second.destroy() catch unreachable;
    var fresh = schema.repository.Repository.init(a, second.capability(), history.limits, digest_key);
    defer fresh.deinit();
    try std.testing.expect(!std.mem.eql(u8, &first_store, &fresh.instance().?));
}

fn modelErrorFixture() history.wire.ModelErrorWire {
    return .{
        .run_id = std.math.maxInt(u64),
        .category = .authentication,
        .message = "服务拒绝 late-credential",
        .code = "future-code late-credential",
        .type = "late-credential",
        .request_id = "request late-credential",
        .http_status = 200,
        .retry = .unknown,
        .retry_after_ms = std.math.maxInt(u64),
        .attempts = 2,
        .truncated = true,
        .host_redacted = false,
        .host_truncated = true,
        .source = .metask,
    };
}

test "model error migration upgrades published v1 records to null and rejects the old schema afterward" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..1]);
        defer database.destroy() catch unreachable;
        try insertAtVersion(a, database.capability(), state, 1);
    }
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        try expectSame(a, database.capability(), state);
        const loaded = try history.load(a, database.capability());
        try std.testing.expect(loaded.tasks[0].runs[0].model_error == null);
    }
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..1]));
}

test "run cause domain upgrade accepts an approval mode change stop in an existing store" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    {
        // A store written before the Product cause existed rejects it.
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..7]);
        defer database.destroy() catch unreachable;
        try insertAtVersion(a, database.capability(), state, 1);
        try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{.{ .statement = .{ .sql = "UPDATE runs SET cause='approval_mode_change'" } }}));
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer database.destroy() catch unreachable;
    try expectSame(a, database.capability(), state);
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{ .sql = "UPDATE runs SET cause='approval_mode_change'" } }}));
    try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{.{ .statement = .{ .sql = "UPDATE runs SET cause='unknown'" } }}));
}

test "a store written before the attachment media identity keeps its plain chips" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    for (state.tasks[0].runs) |*run| {
        if (run.input.attachments) |items| for (items) |*item| {
            item.media = null;
        };
    }
    {
        // Written at the version before the identity existed.
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..8]);
        defer database.destroy() catch unreachable;
        try insertAtVersion(a, database.capability(), state, 8);
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer database.destroy() catch unreachable;
    // The upgrade adds no column and invents no identity: those attachments
    // still have none, which is what keeps their history chips plain.
    try expectSame(a, database.capability(), state);
    try std.testing.expectEqual(@as(u32, schema.migrations.len), database.schemaVersion());
}

test "a store written before the owned Task floor owns every Task number and keeps a later floor" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    var state = try history.fixture(a);
    {
        // Written at the version before the floor existed.
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..22]);
        defer database.destroy() catch unreachable;
        try insertAtVersion(a, database.capability(), state, 22);
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer database.destroy() catch unreachable;
    try std.testing.expectEqual(@as(u32, schema.migrations.len), database.schemaVersion());
    try expectSame(a, database.capability(), state);
    try std.testing.expectEqual(@as(u64, 1), (try history.load(a, database.capability())).owned_task_floor);

    // A floor written later reads back as written. Zero, a short value or an
    // integer is no floor; the column refuses each.
    const later = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer later.destroy() catch unreachable;
    state.owned_task_floor = state.next_task_id;
    _ = try save(a, later.capability(), state);
    try std.testing.expectEqual(state.next_task_id, (try history.load(a, later.capability())).owned_task_floor);
    for ([_][]const u8{
        "UPDATE history_state SET owned_task_floor=X'0000000000000000'",
        "UPDATE history_state SET owned_task_floor=X'01'",
        "UPDATE history_state SET owned_task_floor=1",
    }) |invalid| try std.testing.expectEqual(sql.MutationOutcome.constraint, later.capability().mutate(&.{.{ .statement = .{ .sql = invalid } }}));
}

test "a store written before the selected Skill keeps its multimodal messages plain" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    state.tasks[0].runs[0].input = .{ .kind = "multimodal", .text = "look", .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .attachments = try a.dupe(history.wire.AttachmentWire, &.{
        .{ .kind = "file", .format = null, .display_name = "notes.txt", .size_bytes = 12, .redacted = false },
    }), .redacted = false };
    {
        // Written at the version before a multimodal message could name a Skill.
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..12]);
        defer database.destroy() catch unreachable;
        try insertAtVersion(a, database.capability(), state, 12);
    }
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        // The upgrade adds no column and names no Skill for those messages.
        try expectSame(a, database.capability(), state);
        try std.testing.expectEqual(@as(u32, schema.migrations.len), database.schemaVersion());
    }
    // Once upgraded, a build from before the selection refuses the store
    // rather than read a message shape it would take for a corrupt row.
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..12]));
}

test "Project removal survives SQL restart without changing Workspace or Task authority" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    state.workspaces[0].project_entry = false;
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(a, database.capability(), state);
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer database.destroy() catch unreachable;
    try expectSame(a, database.capability(), state);
    for ([_][]const u8{
        "UPDATE workspaces SET project_entry=2",
        "UPDATE workspaces SET project_entry='invalid'",
        "UPDATE workspaces SET project_entry=NULL",
    }) |statement| {
        try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{.{ .statement = .{ .sql = statement } }}));
    }
    try expectSame(a, database.capability(), state);
}

test "model error history survives restart and credential sanitization with exact integer facts" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    state.tasks[0].runs[0].model_error = modelErrorFixture();
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(a, database.capability(), state);
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer database.destroy() catch unreachable;
    try expectSame(a, database.capability(), state);
    var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
    defer repository.deinit();
    try repository.seed(state, .{});
    try repository.sanitize(&.{"late-credential"}, @splat(3));
    const loaded = try history.load(a, database.capability());
    try std.testing.expect(!try history.wire.security.contains(a, loaded, "late-credential"));
    const detail = loaded.tasks[0].runs[0].model_error.?;
    try std.testing.expect(detail.host_redacted);
    try std.testing.expectEqual(std.math.maxInt(u64), detail.run_id);
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), detail.retry_after_ms);
    try std.testing.expectEqual(.authentication, detail.category);
    try std.testing.expectEqual(.metask, detail.source.?);
    // Enum names are structure even when a credential has the same bytes.
    try std.testing.expect(!try history.wire.security.contains(a, detail, "authentication"));
    inline for (.{ "[]", "{}", "null", "invalid" }) |raw| {
        const outcome = database.capability().mutate(&.{.{ .statement = .{ .sql = "UPDATE runs SET model_error_json=?1", .params = &.{.{ .text = raw }} } }});
        if (std.mem.eql(u8, raw, "{}")) {
            try std.testing.expectEqual(sql.MutationOutcome.committed, outcome);
            if (history.load(a, database.capability())) |_| return error.InvalidModelErrorAccepted else |_| {}
        } else try std.testing.expectEqual(sql.MutationOutcome.constraint, outcome);
    }
}

test "a credential in an output's path hides the output, and one in the name it had takes that name alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{ .{ "report.md", "late-credential.md" }, .{ "late-credential.md", "report.md" } }, [_]bool{ false, true }) |names, hidden| {
        errdefer std.debug.print("now {s}, before {s}\n", .{ names[0], names[1] });
        const state = try history.fixture(a);
        var outputs = [_]history.wire.OutputWire{.{ .id = "01" ** 16, .locator = names[0], .kind = "file", .anchor = null, .size_bytes = 42, .sha256 = "ab" ** 32, .redacted = false, .renamed = .{ .from = names[1], .run_id = 9 } }};
        state.tasks[0].runs[0].outputs = &outputs;
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = try temporaryPath(a, temporary.dir) }, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(a, database.capability(), state);
        var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
        defer repository.deinit();
        try repository.seed(state, .{});
        try repository.sanitize(&.{"late-credential"}, @splat(3));
        const output = (try history.load(a, database.capability())).tasks[0].runs[0].outputs[0];
        try std.testing.expectEqual(hidden, output.redacted);
        try std.testing.expectEqualStrings(if (hidden) "" else "report.md", output.locator);
        try std.testing.expect(output.renamed == null);
    }
}

test "history schema preserves optional source-qualified Task model intent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try history.fixture(allocator);
    for ([_]?history.wire.ModelIntentWire{
        null,
        .{ .source_id = "metask", .model_id = "next-model", .revision = 7 },
        .{ .source_id = "custom-provider-00000000000000000000000000000001", .model_id = "模型-世", .revision = std.math.maxInt(u64) },
    }) |intent| {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
        defer database.destroy() catch unreachable;
        state.tasks[0].model_intent = intent;
        _ = try save(allocator, database.capability(), state);
        try expectSame(allocator, database.capability(), state);
    }
}

test "history SQL preserves manual and cancelled review summaries without reviewer attribution" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]bool{ false, true }) |cancelled| {
        const state = try history.fixture(allocator);
        const record = &state.tasks[0].ui_history[0];
        record.state = if (cancelled) "cancelled" else "allowed_once";
        record.answered_by = if (cancelled) null else "user";
        record.review_reason = null;
        record.review = .{ .outcome = "deny", .cause = "rejection_limit", .reason = "当前拒绝达到阈值 late-credential" };
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const path = try temporaryPath(allocator, temporary.dir);
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(allocator, database.capability(), state);
        try expectSame(allocator, database.capability(), state);
        var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
        defer repository.deinit();
        try repository.seed(state, .{});
        try repository.sanitize(&.{"late-credential"}, @splat(3));
        const restored = try history.load(allocator, database.capability());
        const actual = restored.tasks[0].ui_history[0];
        try std.testing.expectEqualStrings(record.answered_by orelse "", actual.answered_by orelse "");
        try std.testing.expect(actual.review_reason == null);
        try std.testing.expectEqualStrings("deny", actual.review.?.outcome);
        try std.testing.expectEqualStrings("rejection_limit", actual.review.?.cause.?);
        try std.testing.expect(std.mem.indexOf(u8, actual.review.?.reason.?, "late-credential") == null);
    }
}

test "history input JSON preserves reading anchors beyond surviving output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try history.fixture(allocator);
    state.tasks[0].runs[0].additional_inputs = try allocator.dupe(history.wire.AdditionalInputWire, &.{.{
        .id = 1,
        .after_output_count = 2,
        .operation_id = "input-1",
        .text = "follow up",
        .redacted = false,
        .sequence = 1,
        .adopted_turn = null,
        .order = null,
        .state = "unadopted",
    }});
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    _ = try save(allocator, database.capability(), state);
    try expectSame(allocator, database.capability(), state);
}

test "history schema preserves null empty and nonterminal history variants" {
    for (0..5) |variant| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const state = try history.fixture(allocator);
        const task = &state.tasks[0];
        const run = &task.runs[0];
        task.archived = false;
        task.completion_seen_run_id = 0;
        task.checkpoint = null;
        task.checkpoint_anchor = "none";
        task.checkpoint_attempt = "none";
        switch (variant) {
            0 => {
                task.completion_seen_run_id = null;
                run.input = .{ .kind = "text", .text = "text\x00世", .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .redacted = false };
                run.submitted_at_unix_ms = null;
                run.finished_at_unix_ms = null;
                run.assistant = "";
                run.commentary_ends = &.{};
                run.assistant_output_kind = null;
                run.assistant_output_start = null;
                run.file_change_observation = null;
                run.file_changes = null;
                run.tools[0].file_refs = null;
                task.ui_history[0].permission = null;
                task.ui_history[0].agent_request_id = "";
            },
            1 => {
                const attachments = try allocator.dupe(history.wire.AttachmentWire, &.{
                    .{ .kind = "image", .format = "png", .display_name = "image 世", .size_bytes = 123, .redacted = true },
                    .{ .kind = "file", .format = null, .display_name = "text\x00file", .size_bytes = std.math.maxInt(u64), .redacted = false, .original_name = "11111111111111111111111111111111", .referenced = true },
                    .{ .kind = "image", .format = "jpeg", .display_name = "sent 世.jpg", .size_bytes = 4096, .redacted = false, .media = .{
                        .original_name = "0123456789abcdef0123456789abcdef",
                        .thumbnail_name = "fedcba9876543210fedcba9876543210",
                        .thumbnail_size_bytes = 2048,
                        .thumbnail_width = 256,
                        .thumbnail_height = 171,
                    } },
                });
                run.input = .{ .kind = "multimodal", .text = null, .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .attachments = attachments, .redacted = false };
                run.file_change_observation = "complete";
                run.file_changes = &.{};
                run.tools[0].file_refs = &.{};
                run.phase = "failed";
                run.outcome = "dependency_contract_failure";
                run.cause = "agent_failure";
                run.event_projection_failure = "consumer_rejected";
            },
            2 => {
                run.coverage = "pending";
                run.phase = "waiting_ui";
                run.outcome = null;
                run.cause = null;
                run.finished_at_unix_ms = null;
                run.file_change_observation = "collecting";
                run.file_changes.?[0].artifact = null;
                run.tools[0].state = "running";
                run.tools[0].file_refs.?[0].range = null;
                task.compacts = &.{};
                task.active_operation = .{ .kind = "run", .id = run.id };
            },
            3 => {
                task.compacts[0].coverage = "pending";
                task.compacts[0].phase = "compacting";
                task.compacts[0].cause = null;
                task.active_operation = .{ .kind = "compact", .id = task.compacts[0].id };
                run.tools[0].state = "failed";
                run.tools[0].is_error = true;
                run.file_changes.?[0].kind = "modified";
                run.file_changes.?[0].from_display_path = null;
                run.file_changes.?[0].artifact = null;
            },
            4 => {
                // #201: a multimodal message with the Skill the user selected.
                const attachments = try allocator.dupe(history.wire.AttachmentWire, &.{
                    .{ .kind = "file", .format = null, .display_name = "sales 世.xlsx", .size_bytes = 2403, .redacted = false },
                });
                run.input = .{ .kind = "multimodal", .text = "Summarize by month", .skill_id = "0123456789abcdef" ** 4, .catalog_revision = "catalog-7", .invocation_name = "xlsx", .display_name = "XLSX 世", .argument_values = null, .attachments = attachments, .redacted = false };
            },
            else => unreachable,
        }
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(allocator, database.capability(), state);
        try expectSame(allocator, database.capability(), state);
    }
}

test "history schema reopens the same identity and rejects changed or older migration inputs" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = try temporaryPath(allocator, temporary.dir);
    const state = try history.fixture(allocator);
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(allocator, database.capability(), state);
    }
    const changed = [_]sql.Migration{.{ .version = 1, .name = schema.migrations[0].name, .sql = schema.migrations[0].sql ++ "\n" }};
    try std.testing.expectError(error.MigrationMismatch, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, &changed));
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, &.{}));
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        try expectSame(allocator, database.capability(), state);
    }
}

const upgrade = sql.Migration{
    .version = schema.migrations.len + 1,
    .name = "test_only_add_note",
    .sql = "ALTER TABLE tasks ADD COLUMN test_note BLOB; CREATE INDEX test_runs_phase ON runs(phase); UPDATE tasks SET test_note=X'6f6b';",
};

test "history schema preserves permission review delegation and reviewer audit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = try history.fixture(allocator);
    const task = &state.tasks[0];
    state.default_permission_profile = "approval_required";
    state.default_approval_mode = "auto_review";
    task.permission_profile = "approval_required";
    task.permission_review_delegated = true;
    for (task.runs) |*run| run.permission_profile = "approval_required";
    task.ui_history[0].state = "allowed_once";
    task.ui_history[0].answered_by = "reviewer";
    task.ui_history[0].review_reason = "Bounded *** operation.";
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    _ = try save(allocator, database.capability(), state);
    try expectSame(allocator, database.capability(), state);
}

test "history schema keeps a scheduled Task's delegation, its unattended Run and the request nobody answered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = try history.fixture(allocator);
    const task = &state.tasks[0];
    task.permission_profile = "approval_required";
    task.permission_interaction = "noninteractive";
    task.permission_review_delegated = true;
    for (task.runs) |*run| {
        run.permission_profile = "approval_required";
        run.permission_interaction = "noninteractive";
    }
    task.ui_history[0].state = "unanswered";
    task.ui_history[0].answered_by = null;
    task.ui_history[0].review_reason = null;
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    _ = try save(allocator, database.capability(), state);
    try expectSame(allocator, database.capability(), state);
    // Delegation still needs a mode that asks.
    try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{.{ .statement = .{ .sql = "UPDATE tasks SET permission_profile='full_access'" } }}));
    try expectSame(allocator, database.capability(), state);
}

test "history schema keeps Task grants and policy answers with their Task and deletes them with it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = try history.fixture(allocator);
    const task = &state.tasks[0];
    const record = &task.ui_history[0];
    const grants = try allocator.alloc(history.wire.PermissionGrantWire, 4);
    grants[0] = .{ .schema = 1, .id = 5, .effect = "allow", .kind = "exact_call", .tool_namespace = "builtin", .tool_name = "Read", .tool_binding = "read-route", .key = "a" ** 64, .run_id = record.run_id, .request_id = record.request_id };
    grants[1] = .{ .schema = 1, .id = 6, .effect = "deny", .kind = "file_target", .tool_namespace = "builtin", .tool_name = "Write", .tool_binding = "", .key = "c:/w/a.txt", .run_id = record.run_id, .request_id = record.request_id };
    grants[2] = .{ .schema = 1, .id = 7, .effect = "allow", .kind = "sensitive_read", .tool_namespace = "builtin", .tool_name = "Read", .tool_binding = "read-route", .key = "c:/users/me/.ssh/config", .place = "ssh", .access = "list", .run_id = record.run_id, .request_id = record.request_id };
    grants[3] = .{ .schema = 1, .id = 8, .effect = "deny", .kind = "domain", .tool_namespace = "builtin", .tool_name = "WebFetch", .tool_binding = "fetch-route", .key = "example.com", .run_id = record.run_id, .request_id = record.request_id };
    task.permission_grants = grants;
    record.state = "allowed_once";
    record.answered_by = "policy";
    record.policy_basis = "grant";
    record.grant_id = 5;
    record.review = null;
    record.review_reason = null;
    record.review_authority = null;
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
    defer repository.deinit();
    var first = try repository.prepare(state, .{}, @splat(1));
    defer first.deinit();
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&first));
    try expectSame(allocator, database.capability(), state);
    var count: Count = .{};
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query("SELECT COUNT(*) FROM task_permission_grants", &.{}, count.receiver()));
    try std.testing.expectEqual(@as(?i64, 4), count.value);
    // Deleting the Task deletes its grants in the same transaction.
    state.tasks = state.tasks[1..];
    var deletion = try repository.prepare(state, .{}, @splat(2));
    defer deletion.deinit();
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&deletion));
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query("SELECT COUNT(*) FROM task_permission_grants", &.{}, count.receiver()));
    try std.testing.expectEqual(@as(?i64, 0), count.value);
}

test "policy answers written by version 24 gain their basis and still load" {
    for ([_]bool{ true, false }) |granted| {
        var temp = std.testing.tmpDir(.{});
        defer temp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temp.dir);
        var state = try history.fixture(a);
        const task = &state.tasks[0];
        const record = &task.ui_history[0];
        record.answered_by = "policy";
        record.review = null;
        record.review_reason = null;
        record.review_authority = null;
        if (granted) {
            const grants = try a.alloc(history.wire.PermissionGrantWire, 1);
            grants[0] = .{ .schema = 1, .id = 5, .effect = "allow", .kind = "exact_call", .tool_namespace = "builtin", .tool_name = "Read", .tool_binding = "read-route", .key = "a" ** 64, .run_id = record.run_id, .request_id = record.request_id };
            task.permission_grants = grants;
            record.state = "allowed_once";
            record.grant_id = 5;
            record.policy_basis = "grant";
        } else {
            record.state = "denied";
            record.grant_id = null;
            record.policy_basis = "hard_limit";
        }
        {
            const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..24]);
            defer old.destroy() catch unreachable;
            try insertAtVersion(a, old.capability(), state, 24);
            // What version 24 wrote: no basis at all.
            const strip = [_]sql.Mutation{.{ .statement = .{ .sql = "UPDATE task_ui_history SET payload = json_remove(payload, '$.policy_basis')", .params = &.{} } }};
            try std.testing.expectEqual(sql.MutationOutcome.committed, old.capability().mutate(&strip));
        }
        const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer db.destroy() catch unreachable;
        // Strict decoding loads every Task, with the basis its record implies.
        try expectSame(a, db.capability(), state);
    }
}

test "version 29 resets a manual or absent default mode to automatic review once, and keeps full access, every Task's mode and a later manual choice" {
    try std.testing.expectEqualStrings("default_approval_mode_reset", schema.migrations[28].name);
    const Mode = struct { profile: []const u8, mode: ?[]const u8 };
    const Case = struct { default: Mode, expected: ?[]const u8, task: struct { profile: []const u8, delegated: bool } };
    for ([_]Case{
        // The default every first install since the SQL history wrote out.
        .{ .default = .{ .profile = "approval_required", .mode = "manual" }, .expected = "auto_review", .task = .{ .profile = "approval_required", .delegated = true } },
        // What an earlier version left absent reads as manual: reset too.
        .{ .default = .{ .profile = "approval_required", .mode = null }, .expected = "auto_review", .task = .{ .profile = "approval_required", .delegated = false } },
        .{ .default = .{ .profile = "full_access", .mode = "full_access" }, .expected = "full_access", .task = .{ .profile = "full_access", .delegated = false } },
        .{ .default = .{ .profile = "full_access", .mode = null }, .expected = null, .task = .{ .profile = "approval_required", .delegated = false } },
        .{ .default = .{ .profile = "approval_required", .mode = "auto_review" }, .expected = "auto_review", .task = .{ .profile = "approval_required", .delegated = false } },
    }) |case| {
        var temp = std.testing.tmpDir(.{});
        defer temp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temp.dir);
        var state = try history.fixture(a);
        state.default_permission_profile = case.default.profile;
        state.default_approval_mode = case.default.mode;
        // A Task keeps its own mode whatever the default becomes.
        state.tasks[0].permission_profile = case.task.profile;
        state.tasks[0].permission_review_delegated = case.task.delegated;
        try std.testing.expect(try history.wire.validateCandidate(std.testing.allocator, &state, history.limits) == null);
        {
            const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..28]);
            defer old.destroy() catch unreachable;
            try insertAtVersion(a, old.capability(), state, 28);
        }
        var expected = state;
        expected.default_approval_mode = case.expected;
        {
            const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
            defer db.destroy() catch unreachable;
            try std.testing.expectEqual(@as(u32, schema.migrations.len), db.schemaVersion());
            try expectSame(a, db.capability(), expected);
            // The person picks manual approval afterwards, as the writer
            // stores it.
            const chosen = [_]sql.Mutation{.{ .statement = .{ .sql = "UPDATE history_state SET default_permission_profile='approval_required', default_approval_mode='manual' WHERE singleton=1", .params = &.{} } }};
            try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&chosen));
        }
        // The reset ran once: the choice outlives the next launch.
        const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer db.destroy() catch unreachable;
        expected.default_permission_profile = "approval_required";
        expected.default_approval_mode = "manual";
        try expectSame(a, db.capability(), expected);
    }
}

test "review audits written by version 27 load unchanged, and version 28 keeps their time, usage and superseded outcome" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temp.dir);
    var state = try history.fixture(a);
    const record = &state.tasks[0].ui_history[0];
    record.state = "allowed_once";
    record.answered_by = "user";
    record.review_reason = null;
    record.review_authority = null;
    record.review = .{ .outcome = "needs_user", .cause = "reviewer_concern", .reason = "Confirm the destination." };
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..27]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 27);
    }
    {
        // Upgraded through the marker: the record loads as it was written.
        const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer db.destroy() catch unreachable;
        try std.testing.expectEqual(@as(u32, schema.migrations.len), db.schemaVersion());
        try expectSame(a, db.capability(), state);
    }
    for ([_]history.wire.ReviewWire{
        .{ .outcome = "needs_user", .cause = "reviewer_concern", .reason = "Confirm the destination.", .duration_ms = 3_250, .usage = .{ .input_tokens = 11, .output_tokens = 7, .cache_read_input_tokens = 3, .cache_creation_input_tokens = 2 } },
        .{ .outcome = "failed", .cause = "timeout", .reason = null, .duration_ms = 60_000 },
        .{ .outcome = "superseded", .cause = null, .reason = null, .duration_ms = 1_500 },
    }) |review| {
        record.review = review;
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(a, database.capability(), state);
        try expectSame(a, database.capability(), state);
    }
}

test "history schema rejects structural counterexamples and rolls back the preceding write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = try history.fixture(allocator);
    var spare_workspace = state.workspaces[0];
    spare_workspace.id = 2;
    spare_workspace.canonical_root = "/other";
    spare_workspace.recent_order = 8;
    state.workspaces = try allocator.dupe(history.wire.WorkspaceWire, &.{ state.workspaces[0], spare_workspace });
    var spare_task = state.tasks[0];
    spare_task.id = 6;
    spare_task.workspace_id = 2;
    spare_task.workspace_root = "/other";
    spare_task.recent_order = 42;
    spare_task.completion_seen_run_id = null;
    spare_task.runs = &.{};
    spare_task.compacts = &.{};
    spare_task.ui_history = &.{};
    spare_task.checkpoint = null;
    spare_task.checkpoint_anchor = "none";
    spare_task.next_run_generation = 0;
    state.tasks = try allocator.dupe(history.wire.TaskWire, &.{ state.tasks[0], spare_task });
    state.next_task_recent_order = 43;
    var second_run = state.tasks[0].runs[0];
    second_run.id = 14;
    second_run.generation = 15;
    second_run.tools = &.{};
    second_run.file_changes = null;
    second_run.file_change_observation = null;
    state.tasks[0].runs = try allocator.dupe(history.wire.RunWire, &.{ state.tasks[0].runs[0], second_run });
    state.tasks[0].next_run_generation = 16;
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    _ = try save(allocator, database.capability(), state);
    // Workspace and Task array order intentionally differs from identity order.
    try expectSame(allocator, database.capability(), state);
    const canonical = try history.load(allocator, database.capability());
    try std.testing.expectEqual(@as(u64, 2), canonical.workspaces[0].id);
    try std.testing.expectEqual(@as(u64, 6), canonical.tasks[0].id);
    for ([_][]const u8{
        "UPDATE runs SET task_id=NULL",
        "UPDATE runs SET generation=X'00'",
        "UPDATE runs SET generation=13",
        "UPDATE runs SET ordinal=0.5",
        "UPDATE tasks SET archived=2",
        "UPDATE tasks SET checkpoint_anchor='unknown'",
        "UPDATE tasks SET checkpoint_attempt='unknown'",
        "UPDATE tasks SET checkpoint_digest=NULL",
        "UPDATE tasks SET checkpoint_byte_size=X'0000000000000000'",
        "UPDATE tasks SET checkpoint_terminal_kind='unknown'",
        "UPDATE task_ui_history SET payload=NULL",
        "UPDATE task_compacts SET payload=X'5b5d'",
        "UPDATE history_state SET failures_json=NULL",
        "UPDATE tasks SET active_operation_id=X'000000000000000b'",
        "UPDATE runs SET assistant_output_start=NULL",
        "UPDATE run_file_changes SET artifact_digest=NULL",
        "UPDATE run_file_changes SET from_display_path=NULL",
        "UPDATE run_tools SET is_error=1",
        "UPDATE run_tools SET task_id=X'0000000000000006'",
        "UPDATE tasks SET workspace_id=X'00000000000000ff'",
        "UPDATE tasks SET id=NULL",
        "UPDATE runs SET generation=X'000000000000000d' WHERE id=X'000000000000000e'",
        "UPDATE workspaces SET canonical_root=(SELECT canonical_root FROM workspaces WHERE id=X'0000000000000003') WHERE id=X'0000000000000002'",
        "UPDATE runs SET submitted_at_unix_ms=-1",
    }) |invalid| {
        try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{
            .{ .statement = .{ .sql = "UPDATE tasks SET title=X'6368616e676564'" } },
            .{ .statement = .{ .sql = invalid } },
        }));
        try expectSame(allocator, database.capability(), state);
    }
}

test "history loader refuses invalid domain data instead of silently producing empty history" {
    for ([_][]const u8{
        "UPDATE tasks SET title=X'ff'",
        "UPDATE runs SET file_change_observation=NULL",
        "UPDATE runs SET input_json='{}'",
        "UPDATE runs SET submitted_at_unix_ms=8640000000000001",
        "UPDATE tasks SET checkpoint_binding_epoch=X'0000000000000014'",
        "UPDATE tasks SET checkpoint_terminal_id=X'00000000000000ff'",
        "UPDATE tasks SET checkpoint_anchor='none'",
        "UPDATE task_ui_history SET payload='null'",
        "UPDATE task_compacts SET payload='{}'",
        "UPDATE history_state SET failures_json='{}'",
        "DELETE FROM history_state",
    }) |invalid| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const state = try history.fixture(allocator);
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
        defer database.destroy() catch unreachable;
        try std.testing.expectError(error.EmptyHistory, history.load(allocator, database.capability()));
        _ = try save(allocator, database.capability(), state);
        try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{ .sql = invalid } }}));
        if (history.load(allocator, database.capability())) |_| {
            return error.InvalidHistoryAccepted;
        } else |_| {}
    }
}

fn recoveringAllocationCase(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var recovered = try history.wire.decodeRecovering(allocator, bytes, history.limits);
    defer recovered.deinit();
    // Resource failure is an error, never a successful partial import.
    try std.testing.expect(!recovered.degraded);
    try std.testing.expectEqual(@as(usize, 1), recovered.value.tasks.len);
    try std.testing.expectEqual(@as(usize, 0), recovered.preserved.retained.len);
}

test "framed recovery never converts allocation failure into successful data loss" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try history.fixture(a);
    state.failures = &.{};
    const bytes = try history.wire.encodeAlloc(a, state, .{}, history.limits);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, recoveringAllocationCase, .{bytes});
}

test "merged history payloads retain Product validation after removing child constraints" {
    const Case = enum {
        compact_run,
        compact_duplicate,
        compact_count,
        compact_phase,
        compact_diagnostic,
        ui_run,
        ui_duplicate,
        ui_count,
        ui_order,
        ui_state,
        ui_detail,
        ui_permission,
        failure_id,
        failure_order,
        failure_reason,
        failure_count,
    };
    inline for (std.meta.tags(Case)) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var state = try history.fixture(allocator);
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(allocator, database.capability(), state);
        const task = &state.tasks[0];
        switch (case) {
            .compact_run => task.compacts[0].after_run_id = 999,
            .compact_duplicate => task.compacts = try allocator.dupe(history.wire.CompactWire, &.{ task.compacts[0], task.compacts[0] }),
            .compact_count => {
                const template = task.compacts[0];
                task.compacts = try allocator.alloc(history.wire.CompactWire, history.limits.max_compacts_per_task + 1);
                for (task.compacts, 0..) |*compact, index| {
                    compact.* = template;
                    compact.id = index + 100;
                }
            },
            .compact_phase => task.compacts[0].phase = "unknown",
            .compact_diagnostic => task.compacts[0].diagnostic = "x" ** (history.limits.max_terminal_diagnostic_bytes + 1),
            .ui_run => task.ui_history[0].run_id = 999,
            .ui_duplicate => task.ui_history = try allocator.dupe(history.wire.UiRecordWire, &.{ task.ui_history[0], task.ui_history[0] }),
            .ui_count => {
                const template = task.ui_history[0];
                task.ui_history = try allocator.alloc(history.wire.UiRecordWire, history.limits.max_ui_history_per_task + 1);
                for (task.ui_history, 0..) |*ui, index| {
                    ui.* = template;
                    ui.request_id = index + 100;
                    ui.order = index + 100;
                }
                task.runs[0].next_activity_order = 200;
            },
            .ui_order => task.ui_history[0].order = task.runs[0].tools[0].order,
            .ui_state => task.ui_history[0].state = "unknown",
            .ui_detail => task.ui_history[0].detail = "x" ** 513,
            .ui_permission => task.ui_history[0].permission.?.request_id = "different-request",
            .failure_id => state.failures[0].task_id = 0,
            .failure_order => state.failures[0].recent_order = 0,
            .failure_reason => state.failures[0].reason = "x" ** (history.wire.max_failure_reason_bytes + 1),
            .failure_count => {
                const template = state.failures[0];
                state.failures = try allocator.alloc(history.wire.TaskFailureWire, history.wire.max_failure_records + 1);
                @memset(state.failures, template);
            },
        }
        var corruptions: std.ArrayList(sql.Mutation) = .empty;
        const compact_case = switch (case) {
            .compact_run, .compact_duplicate, .compact_count, .compact_phase, .compact_diagnostic => true,
            else => false,
        };
        const ui_case = switch (case) {
            .ui_run, .ui_duplicate, .ui_count, .ui_order, .ui_state, .ui_detail, .ui_permission => true,
            else => false,
        };
        if (compact_case or ui_case) {
            const table = if (compact_case) "task_compacts" else "task_ui_history";
            try corruptions.append(allocator, .{ .statement = .{ .sql = try std.fmt.allocPrint(allocator, "DELETE FROM {s}", .{table}) } });
            const count = if (compact_case) task.compacts.len else task.ui_history.len;
            for (0..count) |i| {
                const identity = try allocator.create([8]u8);
                const duplicate_case = case == .compact_duplicate or case == .ui_duplicate;
                std.mem.writeInt(u64, identity, if (duplicate_case) i + 100 else if (compact_case) task.compacts[i].id else task.ui_history[i].request_id, .big);
                const task_identity = try allocator.create([8]u8);
                std.mem.writeInt(u64, task_identity, task.id, .big);
                const payload = if (compact_case) try std.json.Stringify.valueAlloc(allocator, task.compacts[i], .{}) else try std.json.Stringify.valueAlloc(allocator, task.ui_history[i], .{});
                try corruptions.append(allocator, .{ .statement = .{ .sql = try std.fmt.allocPrint(allocator, "INSERT INTO {s}(task_id,{s},ordinal,payload) VALUES(?1,?2,?3,?4)", .{ table, if (compact_case) "id" else "request_id" }), .params = try allocator.dupe(sql.Value, &.{ .{ .blob = task_identity }, .{ .blob = identity }, .{ .integer = @intCast(i) }, .{ .text = payload } }) } });
            }
        } else {
            try corruptions.append(allocator, .{ .statement = .{ .sql = "UPDATE history_state SET failures_json=?1", .params = &.{.{ .text = try std.json.Stringify.valueAlloc(allocator, state.failures, .{}) }} } });
        }
        try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(corruptions.items));
        if (history.load(allocator, database.capability())) |_| return error.InvalidHistoryAccepted else |_| {}
    }
}

test "history unsigned values retain byte ordering and exact boundary equality" {
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    const numbers = [_]u64{ 0, std.math.maxInt(i64), @as(u64, std.math.maxInt(i64)) + 1, std.math.maxInt(u64) };
    var encoded: [4][8]u8 = undefined;
    var ids: [4][8]u8 = undefined;
    for (numbers, 0..) |number, index| {
        std.mem.writeInt(u64, &encoded[index], number, .big);
        std.mem.writeInt(u64, &ids[index], index + 1, .big);
        const label = [_]u8{@intCast('0' + index)};
        try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{
            .sql = "INSERT INTO workspaces(id,epoch,kind,canonical_root,display_name,visible,recent_order) VALUES(?1,?1,'automatic',?1,?3,0,?2)",
            .params = &.{ .{ .blob = &ids[index] }, .{ .blob = &encoded[index] }, .{ .blob = &label } },
        } }}));
    }
    var sequence: Sequence = .{};
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query("SELECT CAST(display_name AS INTEGER) FROM workspaces ORDER BY recent_order", &.{}, sequence.receiver()));
    try std.testing.expect(!sequence.overflow);
    try std.testing.expectEqualSlices(i64, &.{ 0, 1, 2, 3 }, sequence.values[0..sequence.len]);
    sequence = .{};
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query("SELECT CAST(display_name AS INTEGER) FROM workspaces WHERE recent_order>=?1 ORDER BY recent_order", &.{.{ .blob = &encoded[2] }}, sequence.receiver()));
    try std.testing.expect(!sequence.overflow);
    try std.testing.expectEqualSlices(i64, &.{ 2, 3 }, sequence.values[0..sequence.len]);
    for (encoded, 0..) |bytes, index| {
        var count: Count = .{};
        try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query("SELECT COUNT(*) FROM workspaces WHERE recent_order=?1 AND id=?2", &.{ .{ .blob = &bytes }, .{ .blob = &ids[index] } }, count.receiver()));
        try std.testing.expectEqual(@as(?i64, 1), count.value);
    }
}

const Sequence = struct {
    values: [4]i64 = undefined,
    len: usize = 0,
    overflow: bool = false,
    fn receive(context: *anyopaque, row: sql.Row) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.len >= self.values.len) {
            self.overflow = true;
            return;
        }
        self.values[self.len] = row.value(0).integer;
        self.len += 1;
    }
    fn receiver(self: *@This()) sql.RowReceiver {
        return .{ .context = self, .receive_fn = receive };
    }
};

test "history migration fences uncovered live profile revisions and preserves covered grants" {
    for ([_]bool{ false, true }) |uncovered| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temporary.dir);
        const state = try history.fixture(a);
        const task = &state.tasks[0];
        task.approval_revision = 3;
        const run = task.runs[0].id;
        task.checkpoint.?.session.last_run_id = if (uncovered) run - 1 else run;
        // The legacy framed fixture has no marker; import and SQL migration
        // must reach the same decision. Explicit zero identifies current data.
        try std.testing.expect(task.last_live_profile_run_id == null);
        try std.testing.expectEqual(if (uncovered) run else 0, task.lastLiveProfileRunId());
        task.last_live_profile_run_id = 0;
        try std.testing.expectEqual(@as(u64, 0), task.lastLiveProfileRunId());
        {
            const previous = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..18]);
            defer previous.destroy() catch unreachable;
            try insertAtVersion(a, previous.capability(), state, 18);
        }
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        task.last_live_profile_run_id = if (uncovered) run else 0;
        try expectSame(a, database.capability(), state);
    }
}

test "history schema preserves approval revisions and the approval checkpoint union case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try history.fixture(allocator);
    state.tasks[0].last_live_profile_run_id = 11;
    state.tasks[0].approval_revision = std.math.maxInt(u64);
    state.tasks[0].checkpoint.?.anchor.terminal = .{ .kind = "approval", .id = std.math.maxInt(u64) };
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    _ = try save(allocator, database.capability(), state);
    try expectSame(allocator, database.capability(), state);
    try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{.{ .statement = .{
        .sql = "UPDATE tasks SET approval_revision=X'0000000000000000'",
    } }}));
    try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{.{ .statement = .{
        .sql = "UPDATE tasks SET approval_revision=X'0000000000000001'",
    } }}));
    // Every terminal kind now uses the same complete relational columns.
    // Referenced terminal existence is checked by Product, not a fake FK.
    try expectSame(allocator, database.capability(), state);
    for ([_][]const u8{
        "UPDATE tasks SET approval_revision=1",
        "UPDATE tasks SET approval_revision=X'01'",
        "UPDATE tasks SET checkpoint_terminal_id=X'0000000000000000'",
        "UPDATE tasks SET checkpoint_terminal_id=NULL",
        "UPDATE tasks SET checkpoint_digest=NULL",
        "UPDATE tasks SET checkpoint_terminal_kind='unknown'",
        "UPDATE tasks SET permission_review_delegated=2",
        "UPDATE tasks SET model_intent_json='{'",
        "UPDATE tasks SET reasoning_effort='none'",
        "UPDATE tasks SET reasoning_effort=''",
        "UPDATE tasks SET reasoning_effort=X'6c6f77'",
        "UPDATE tasks SET title_by_user=2",
        "UPDATE tasks SET title_by_user='yes'",
        "UPDATE tasks SET started_by_json='{'",
        "UPDATE history_state SET failures_json='['",
        "UPDATE runs SET input_json='{'",
        "UPDATE runs SET commentary_ends_json='{'",
        "UPDATE tasks SET presentation_format=1,next_presentation_order=X'0000000000000000'",
    }) |statement| {
        try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{.{ .statement = .{ .sql = statement } }}));
        try expectSame(allocator, database.capability(), state);
    }
}

fn populated(allocator: std.mem.Allocator, tool_count: usize, change_count: usize, ui_count: usize) !history.wire.StateWire {
    const state = try history.fixture(allocator);
    const task = &state.tasks[0];
    const run = &task.runs[0];
    const tool_template = run.tools[0];
    run.tools = try allocator.alloc(history.wire.ToolWire, tool_count);
    for (run.tools, 0..) |*tool, index| {
        tool.* = tool_template;
        tool.id = try std.fmt.allocPrint(allocator, "tool-{d}", .{index});
        tool.order = index + 1;
    }
    const change_template = run.file_changes.?[0];
    const changes = try allocator.alloc(history.wire.FileChangeWire, change_count);
    for (changes, 0..) |*change, index| {
        change.* = change_template;
        change.order = tool_count + index + 1;
        change.id = try std.fmt.allocPrint(allocator, "change-{d}-{d}-{d}", .{ task.id, run.generation, change.order });
        change.artifact.?.change_order = change.order;
    }
    run.file_changes = changes;
    const ui_template = task.ui_history[0];
    task.ui_history = try allocator.alloc(history.wire.UiRecordWire, ui_count);
    for (task.ui_history, 0..) |*record, index| {
        record.* = ui_template;
        record.request_id = 100 + index;
        record.order = tool_count + change_count + index + 1;
    }
    run.next_activity_order = tool_count + change_count + ui_count + 1;
    return state;
}

fn parameterBytes(batch: history.Batch) usize {
    return fixture_support.parameterBytes(batch.mutations.items);
}

test "history populated round fits one real mutation and survives full field recovery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try populated(allocator, 32, 32, 8);
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    const batch = try save(allocator, database.capability(), state);
    try std.testing.expect(batch.mutations.items.len <= sql.Limits.exec_statements);
    try std.testing.expect(sql.validMutations(batch.mutations.items));
    try expectSame(allocator, database.capability(), state);
}

test "merged history arrays preserve maximum counts escaped bytes order and unsigned values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = try populated(allocator, 32, 32, history.limits.max_ui_history_per_task);
    const task = &state.tasks[0];
    const compact_template = task.compacts[0];
    task.compacts = try allocator.alloc(history.wire.CompactWire, history.limits.max_compacts_per_task);
    for (task.compacts, 0..) |*compact, index| {
        compact.* = compact_template;
        compact.id = std.math.maxInt(u64) - index;
        compact.before_context_tokens = std.math.maxInt(u64);
        compact.after_context_tokens = std.math.maxInt(u64) - 1;
        compact.usage.output_tokens = std.math.maxInt(u64);
        compact.diagnostic = "\x00" ** history.limits.max_terminal_diagnostic_bytes;
    }
    task.checkpoint.?.session.last_compact_id = task.compacts[0].id;
    task.checkpoint.?.anchor.terminal.id = task.compacts[0].id;
    for (task.ui_history, 0..) |*record, index| {
        record.request_id = std.math.maxInt(u64) - index;
        record.item_count = std.math.maxInt(u32);
        record.detail = "\x00" ** 512;
        record.agent_request_id = "\x00" ** 128;
        record.permission.?.request_id = record.agent_request_id;
        record.permission.?.matched_rule_id = "\x00" ** 128;
        record.permission.?.tool_name = "\x00" ** 128;
        record.permission.?.tool_binding = "\x00" ** 128;
        record.permission.?.canonical_arguments_digest = "\x00" ** 128;
        record.permission.?.policy_generation = std.math.maxInt(u64);
    }
    state.failures = try allocator.alloc(history.wire.TaskFailureWire, history.wire.max_failure_records);
    for (state.failures, 0..) |*failure, index| failure.* = .{
        .task_id = std.math.maxInt(u64) - index,
        .recent_order = std.math.maxInt(u64) - index,
        .reason = "\x00" ** history.wire.max_failure_reason_bytes,
    };
    // Escaping can multiply JSON byte size. This checks one Task's bounded
    // arrays plus the entire failure list, not a full live Runtime snapshot.
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    const batch = try save(allocator, database.capability(), state);
    try std.testing.expect(sql.validMutations(batch.mutations.items));
    try std.testing.expect(parameterBytes(batch) <= sql.Limits.exec_parameter_bytes);
    try expectSame(allocator, database.capability(), state);
}

test "history updates child decisions and compacts atomically with checkpoint facts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const original = try history.fixture(allocator);
    var expected = try history.fixture(allocator);
    expected.tasks[0].ui_history = &.{};
    expected.tasks[0].compacts[0].phase = "no_change";
    expected.tasks[0].compacts[0].diagnostic = "new compact result\x00世";
    expected.failures = &.{};
    var task_id: [8]u8 = undefined;
    std.mem.writeInt(u64, &task_id, expected.tasks[0].id, .big);
    const updates = [_]sql.Mutation{
        .{ .statement = .{ .sql = "DELETE FROM task_ui_history WHERE task_id=?1", .params = &.{.{ .blob = &task_id }} }, .expected_changes = .{ .exactly = 1 } },
        .{ .statement = .{ .sql = "UPDATE task_compacts SET payload=?1 WHERE task_id=?2", .params = &.{ .{ .text = try std.json.Stringify.valueAlloc(allocator, expected.tasks[0].compacts[0], .{}) }, .{ .blob = &task_id } } }, .expected_changes = .{ .exactly = 1 } },
        .{ .statement = .{
            .sql = "UPDATE history_state SET failures_json=?1 WHERE singleton=1",
            .params = &.{.{ .text = try std.json.Stringify.valueAlloc(allocator, expected.failures, .{}) }},
        }, .expected_changes = .{ .exactly = 1 } },
    };
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    _ = try save(allocator, database.capability(), original);
    try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&(updates ++ [_]sql.Mutation{.{ .statement = .{
        .sql = "UPDATE tasks SET checkpoint_digest=NULL",
    } }})));
    try expectSame(allocator, database.capability(), original);
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&updates));
    try expectSame(allocator, database.capability(), expected);
}

test "merged recovery failures survive without a surviving Task" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = try history.fixture(allocator);
    state.tasks = &.{};
    state.workspaces = &.{};
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    _ = try save(allocator, database.capability(), state);
    try expectSame(allocator, database.capability(), state);
}

test "one complete maximum-count Run fits the bounded SQL transaction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try populated(allocator, 32, 256, 8);
    const batch = try history.batchFor(allocator, state);
    try std.testing.expect(sql.validMutations(batch.mutations.items));
    try std.testing.expect(batch.mutations.items.len <= sql.Limits.exec_statements);
    try std.testing.expect(parameterBytes(batch) <= sql.Limits.exec_parameter_bytes);
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(batch.mutations.items));
    try expectSame(allocator, database.capability(), state);
}

test "bounded history loader reads a legal table larger than a query result budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try populated(allocator, 32, 1, 1);
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    _ = try save(allocator, database.capability(), state);
    const bytes = try allocator.alloc(u8, history.limits.max_tool_field_bytes);
    @memset(bytes, 'x');
    // Seed a large existing database using a shared value. This is a query
    // budget fixture, not an atomic save of independent large Tool payloads.
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{
        .sql = "UPDATE run_tools SET content=?1,input=?1,progress=?1,name=?1",
        .params = &.{.{ .blob = bytes }},
    } }}));
    var count: Count = .{};
    try std.testing.expectEqual(sql.QueryOutcome.resource_exhausted, database.capability().query("SELECT * FROM run_tools ORDER BY ordinal", &.{}, count.receiver()));
    const loaded = try history.load(allocator, database.capability());
    try std.testing.expectEqual(@as(usize, 32), loaded.tasks[0].runs[0].tools.len);
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query("SELECT COUNT(*) FROM run_tools", &.{}, count.receiver()));
    try std.testing.expectEqual(@as(?i64, 32), count.value);
}

test "history schema upgrades populated data and old readers reject the newer version" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = try temporaryPath(allocator, temporary.dir);
    const state = try history.fixture(allocator);
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(allocator, database.capability(), state);
    }
    const migrations = schema.migrations[0..schema.migrations.len].* ++ [_]sql.Migration{upgrade};
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, &migrations);
        defer database.destroy() catch unreachable;
        try std.testing.expectEqual(upgrade.version, database.schemaVersion());
        var count: Count = .{};
        try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query("SELECT COUNT(*) FROM tasks WHERE test_note=X'6f6b'", &.{}, count.receiver()));
        try std.testing.expectEqual(@as(?i64, 1), count.value);
        try expectSame(allocator, database.capability(), state);
    }
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations));
}

test "history schema rolls back every pending migration including schema and backfill" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = try temporaryPath(allocator, temporary.dir);
    const state = try history.fixture(allocator);
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(allocator, database.capability(), state);
    }
    const migrations = schema.migrations[0..schema.migrations.len].* ++ [_]sql.Migration{ upgrade, .{
        .version = schema.migrations.len + 2,
        .name = "test_only_failure",
        .sql = "CREATE TABLE test_marker(id INTEGER); UPDATE tasks SET title=X'6368616e676564'; UPDATE runs SET generation=NULL;",
    } };
    try std.testing.expectError(error.MigrationFailed, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, &migrations));
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer database.destroy() catch unreachable;
    try std.testing.expectEqual(@as(u32, schema.migrations.len), database.schemaVersion());
    try expectSame(allocator, database.capability(), state);
    var count: Count = .{};
    try std.testing.expectEqual(sql.QueryOutcome.rejected, database.capability().query("SELECT test_note FROM tasks", &.{}, count.receiver()));
    try std.testing.expectEqual(sql.QueryOutcome.rejected, database.capability().query("SELECT COUNT(*) FROM test_marker", &.{}, count.receiver()));
}

test "history schema round-trips every persisted field through the original codec" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const original = try history.fixture(allocator);
    const encoded = try allocator.alloc(u8, history.wire.max_store_bytes);
    const original_bytes = try history.wire.encode(encoded, original, history.limits);
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    const batch = try history.batchFor(allocator, original);
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(batch.mutations.items));
    const restored = try history.load(allocator, database.capability());
    const restored_buffer = try allocator.alloc(u8, history.wire.max_store_bytes);
    const restored_bytes = try history.wire.encode(restored_buffer, restored, history.limits);
    try std.testing.expectEqualSlices(u8, original_bytes, restored_bytes);
}

test "history schema accepts one complete relational set atomically" {
    // This fixture isolates DDL relationships. Product-valid aggregates are
    // separately checked against the original codec in the round-trip tests.
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    var mutations: [6]sql.Mutation = undefined;
    var statements = std.mem.splitScalar(u8, @embedFile("history_schema_minimal.sql"), ';');
    var len: usize = 0;
    while (statements.next()) |raw| {
        const statement = std.mem.trim(u8, raw, " \r\n\t");
        if (statement.len == 0) continue;
        mutations[len] = .{ .statement = .{ .sql = statement }, .expected_changes = .{ .exactly = 1 } };
        len += 1;
    }
    try std.testing.expectEqual(@as(usize, 6), len);
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&mutations));
    var count: Count = .{};
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query(
        "SELECT COUNT(*) FROM tasks t JOIN runs r ON r.task_id=t.id JOIN run_tools tool ON tool.task_id=r.task_id AND tool.run_id=r.id JOIN run_file_changes f ON f.task_id=r.task_id AND f.run_id=r.id JOIN workspaces w ON w.id=t.workspace_id",
        &.{},
        count.receiver(),
    ));
    try std.testing.expectEqual(@as(?i64, 1), count.value);
    try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{
        .{ .statement = .{ .sql = "DELETE FROM runs" } },
        .{ .statement = .{ .sql = "UPDATE tasks SET archived=7" } },
    }));
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query("SELECT COUNT(*) FROM run_tools", &.{}, count.receiver()));
    try std.testing.expectEqual(@as(?i64, 1), count.value);
    // Deferred NO ACTION rejects an incomplete delete at COMMIT, preserving
    // every child. Physical deletion is explicit and ordered by the owner.
    try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{.{ .statement = .{ .sql = "DELETE FROM runs" } }}));
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{
        .{ .statement = .{ .sql = "DELETE FROM run_tools" } },
        .{ .statement = .{ .sql = "DELETE FROM run_file_changes" } },
        .{ .statement = .{ .sql = "DELETE FROM runs" } },
    }));
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query("SELECT (SELECT COUNT(*) FROM runs)+(SELECT COUNT(*) FROM run_tools)+(SELECT COUNT(*) FROM run_file_changes)", &.{}, count.receiver()));
    try std.testing.expectEqual(@as(?i64, 0), count.value);
}

test "history schema creates every business table without bootstrapping business state" {
    // A single module identity is required at the capability boundary.
    comptime if (sql.Database != @typeInfo(@TypeOf(sqlite.Database.capability)).@"fn".return_type.? or
        []const sql.Migration != @typeInfo(@TypeOf(sqlite.Database.create)).@"fn".params[3].type.?)
        @compileError("Storage and Product must share one SQL contract module");
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    try std.testing.expectEqual(schema.migrations.len, database.schemaVersion());
    for ([_][]const u8{
        "history_state", "workspaces", "tasks", "runs", "run_tools", "run_thinking", "run_file_changes", "task_compacts", "task_ui_history", "task_input_submissions", "run_additional_inputs", "retained_records",
    }) |name| {
        const query = try std.fmt.allocPrint(std.testing.allocator, "SELECT COUNT(*) FROM {s}", .{name});
        defer std.testing.allocator.free(query);
        var count: Count = .{};
        try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query(query, &.{}, count.receiver()));
        try std.testing.expectEqual(@as(?i64, 0), count.value);
    }
    for ([_][]const u8{ "history_failures", "task_checkpoints" }) |name| {
        const query = try std.fmt.allocPrint(std.testing.allocator, "SELECT COUNT(*) FROM {s}", .{name});
        defer std.testing.allocator.free(query);
        var count: Count = .{};
        try std.testing.expectEqual(sql.QueryOutcome.rejected, database.capability().query(query, &.{}, count.receiver()));
    }
}

test "history schema preserves unsigned identity and NUL bytes through the public capability" {
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    const high_id = sql.Value{ .blob = &.{ 0x80, 0, 0, 0, 0, 0, 0, 1 } };
    const one = sql.Value{ .blob = &.{ 0, 0, 0, 0, 0, 0, 0, 1 } };
    const root = sql.Value{ .blob = "C:/history\x00bytes" };
    const insert = "INSERT INTO workspaces(id,epoch,kind,canonical_root,display_name,visible,recent_order) VALUES(?1,?2,'manual',?3,?4,1,?2)";
    const capability = database.capability();
    try std.testing.expectEqual(sql.MutationOutcome.committed, capability.mutate(&.{.{
        .statement = .{ .sql = insert, .params = &.{ high_id, one, root, .{ .blob = "Workspace" } } },
    }}));
    var count: Count = .{};
    try std.testing.expectEqual(sql.QueryOutcome.ok, capability.query("SELECT COUNT(*) FROM workspaces WHERE id=?1 AND canonical_root=?2", &.{ high_id, root }, count.receiver()));
    try std.testing.expectEqual(@as(?i64, 1), count.value);
    try std.testing.expectEqual(sql.MutationOutcome.constraint, capability.mutate(&.{.{
        .statement = .{ .sql = insert, .params = &.{ .null_value, one, root, .{ .blob = "Invalid" } } },
    }}));
    try std.testing.expectEqual(sql.QueryOutcome.rejected, capability.query("SELECT name FROM sqlite_schema", &.{}, count.receiver()));
}

const Count = struct {
    value: ?i64 = null,
    fn receive(context: *anyopaque, row: sql.Row) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.value = switch (row.value(0)) {
            .integer => |value| value,
            else => null,
        };
    }
    fn receiver(self: *@This()) sql.RowReceiver {
        return .{ .context = self, .receive_fn = receive };
    }
};

test "history schema deferred parent rebuild preserves every child and value" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = try temporaryPath(allocator, temporary.dir);
    const state = try history.fixture(allocator);
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(allocator, database.capability(), state);
    }
    const tables = [_][]const u8{ "history_state", "workspaces", "tasks", "runs", "run_tools", "run_file_changes", "task_compacts", "task_ui_history", "task_input_submissions", "run_additional_inputs", "retained_records" };
    var script: std.ArrayList(u8) = .empty;
    for (tables) |table| try script.appendSlice(allocator, try std.fmt.allocPrint(allocator, "CREATE TABLE copy_{s} AS SELECT * FROM {s};", .{ table, table }));
    const ddl = schema.migrations[0].sql;
    const start = std.mem.indexOf(u8, ddl, "CREATE TABLE tasks (").?;
    const end = std.mem.indexOfPos(u8, ddl, start, "\n);").? + 3;
    try script.appendSlice(allocator, "DROP TABLE tasks;");
    try script.appendSlice(allocator, ddl[start..end]);
    // Version 1's DDL is only the start of today's table: every column a
    // later migration added has to come back in the same order, or the copy
    // no longer fits what it was taken from.
    for (schema.migrations[1..]) |migration| {
        var statements = std.mem.splitScalar(u8, migration.sql, '\n');
        while (statements.next()) |line| {
            if (std.mem.startsWith(u8, line, "ALTER TABLE tasks ADD COLUMN"))
                try script.appendSlice(allocator, line);
        }
    }
    try script.appendSlice(allocator, "INSERT INTO tasks SELECT * FROM copy_tasks;");
    var lines = std.mem.splitScalar(u8, ddl, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "CREATE ") and std.mem.indexOf(u8, line, " ON tasks(") != null)
            try script.appendSlice(allocator, line);
    }
    const migrations = schema.migrations[0..schema.migrations.len].* ++ [_]sql.Migration{.{ .version = schema.migrations.len + 1, .name = "rebuild_parent", .sql = script.items }};
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, &migrations);
    defer database.destroy() catch unreachable;
    for (tables) |table| {
        var count: Count = .{};
        const query = try std.fmt.allocPrint(allocator, "SELECT (SELECT COUNT(*) FROM (SELECT * FROM {s} EXCEPT SELECT * FROM copy_{s}))+(SELECT COUNT(*) FROM (SELECT * FROM copy_{s} EXCEPT SELECT * FROM {s}))", .{ table, table, table, table });
        try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query(query, &.{}, count.receiver()));
        try std.testing.expectEqual(@as(?i64, 0), count.value);
    }
    try expectSame(allocator, database.capability(), state);
}

test "history schema named nullable checks and unique indexes evolve through Storage" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = try temporaryPath(allocator, temporary.dir);
    const state = try history.fixture(allocator);
    state.tasks[0].runs[0].assistant_output_kind = null;
    state.tasks[0].runs[0].assistant_output_start = null;
    state.tasks[0].runs[0].assistant = "";
    state.tasks[0].runs[0].commentary_ends = &.{};
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(allocator, database.capability(), state);
    }
    const migrations = schema.migrations[0..schema.migrations.len].* ++ [_]sql.Migration{
        .{ .version = schema.migrations.len + 1, .name = "named_constraints", .sql =
        \\ALTER TABLE runs DROP CONSTRAINT runs_assistant_output_kind_domain;
        \\ALTER TABLE runs ADD CONSTRAINT runs_assistant_output_kind_domain CHECK(assistant_output_kind IS NULL OR assistant_output_kind IN ('final','partial','future'));
        \\DROP INDEX workspaces_canonical_root_unique;
        \\CREATE UNIQUE INDEX workspaces_canonical_root_unique ON workspaces(canonical_root);
        },
    };
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, &migrations);
    defer database.destroy() catch unreachable;
    try expectSame(allocator, database.capability(), state);
    try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{.{ .statement = .{ .sql = "UPDATE runs SET assistant_output_kind='unknown',assistant_output_start=X'0000000000000000'" } }}));
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{ .sql = "UPDATE runs SET assistant_output_kind='future',assistant_output_start=X'0000000000000000'" } }}));
    if (history.load(allocator, database.capability())) |_| return error.FutureTagAccepted else |_| {}
}

fn setPhase(task: *history.wire.TaskWire, phase: []const u8) void {
    const run = &task.runs[0];
    run.phase = phase;
    run.cause = null;
    const active = std.mem.eql(u8, phase, "queued") or std.mem.eql(u8, phase, "running") or std.mem.eql(u8, phase, "waiting_ui") or std.mem.eql(u8, phase, "stopping");
    if (active) {
        run.outcome = null;
        run.coverage = "pending";
        run.elapsed_ms = null;
        run.finished_at_unix_ms = null;
        run.file_change_observation = "collecting";
        task.active_operation = .{ .kind = "run", .id = run.id };
    } else {
        run.outcome = phase;
        task.active_operation = null;
    }
}

test "history schema accepts every owner relational enum in a valid Product aggregate" {
    inline for (history.wire.testing.relational_enums) |binding| {
        for (std.meta.tags(binding[2])) |tag| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            var state = try history.fixture(allocator);
            const task = &state.tasks[0];
            const run = &task.runs[0];
            task.archived = false;
            task.completion_seen_run_id = 0;
            task.compacts = &.{};
            task.checkpoint = null;
            task.checkpoint_anchor = "none";
            const value = @tagName(tag);
            if (comptime std.mem.eql(u8, binding[1], "protocol")) {
                task.binding.protocol = value;
                run.execution_protocol = value;
            } else if (comptime std.mem.eql(u8, binding[1], "permission_profile")) {
                task.permission_profile = value;
            } else if (comptime std.mem.eql(u8, binding[1], "permission_interaction")) {
                task.permission_interaction = value;
                run.permission_interaction = value;
            } else if (comptime std.mem.eql(u8, binding[1], "default_approval_mode")) {
                state.default_approval_mode = value;
                state.default_permission_profile = @tagName(tag.profile());
            } else if (comptime std.mem.eql(u8, binding[1], "checkpoint_anchor")) {
                task.checkpoint_anchor = value;
                if (!std.mem.eql(u8, value, "none")) {
                    const baseline = try history.fixture(allocator);
                    task.checkpoint = baseline.tasks[0].checkpoint;
                    task.checkpoint.?.anchor.terminal = .{ .kind = "run", .id = run.id };
                    task.checkpoint.?.session.last_compact_id = 0;
                }
            } else if (comptime std.mem.eql(u8, binding[1], "checkpoint_attempt")) {
                task.checkpoint_attempt = value;
            } else if (comptime std.mem.eql(u8, binding[1], "phase")) {
                setPhase(task, value);
            } else if (comptime std.mem.eql(u8, binding[1], "outcome")) {
                setPhase(task, if (tag == .dependency_contract_failure) "failed" else value);
                run.outcome = value;
            } else if (comptime std.mem.eql(u8, binding[1], "cause")) {
                setPhase(task, "failed");
                run.cause = value;
            } else if (comptime std.mem.eql(u8, binding[1], "coverage")) {
                run.coverage = value;
            } else if (comptime std.mem.eql(u8, binding[1], "assistant_output_kind")) {
                run.assistant_output_kind = value;
            } else if (comptime std.mem.eql(u8, binding[1], "file_change_observation")) {
                if (tag == .collecting) setPhase(task, "running");
                run.file_change_observation = value;
            } else if (comptime std.mem.eql(u8, binding[1], "event_projection_failure")) {
                run.event_projection_failure = value;
            } else if (comptime std.mem.eql(u8, binding[1], "state")) {
                run.tools[0].state = value;
                run.tools[0].is_error = tag == .failed;
            } else if (comptime std.mem.eql(u8, binding[1], "kind")) {
                run.file_changes.?[0].kind = value;
                run.file_changes.?[0].from_display_path = if (tag == .moved) "old.zig" else null;
            } else if (comptime std.mem.eql(u8, binding[1], "status")) {
                run.file_changes.?[0].status = value;
            } else @compileError("New enum binding needs a valid aggregate fixture");
            const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
            defer database.destroy() catch unreachable;
            _ = try save(allocator, database.capability(), state);
            try expectSame(allocator, database.capability(), state);
            const invalid = try std.fmt.allocPrint(allocator, "UPDATE {s} SET {s}='unknown'", .{ binding[0], binding[1] });
            try std.testing.expectEqual(sql.MutationOutcome.constraint, database.capability().mutate(&.{.{ .statement = .{ .sql = invalid } }}));
        }
    }
}

test "history typed JSON accepts owner enums without losing their Product semantics" {
    inline for (history.wire.testing.json_enums) |binding| {
        for (std.meta.tags(binding[1])) |tag| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const state = try history.fixture(a);
            const task = &state.tasks[0];
            const run = &task.runs[0];
            task.archived = false;
            task.completion_seen_run_id = 0;
            task.checkpoint = null;
            task.checkpoint_anchor = "none";
            const value = @tagName(tag);
            if (comptime std.mem.eql(u8, binding[0], "compact_phase")) {
                task.compacts[0].phase = value;
                task.compacts[0].cause = null;
                if (tag == .queued or tag == .compacting or tag == .stopping) {
                    task.compacts[0].coverage = "pending";
                    task.active_operation = .{ .kind = "compact", .id = task.compacts[0].id };
                } else if (tag == .aborted or tag == .failed) task.compacts[0].cause = "agent_failure";
            } else if (comptime std.mem.eql(u8, binding[0], "compact_cause")) {
                task.compacts[0].phase = "failed";
                task.compacts[0].cause = value;
            } else if (comptime std.mem.eql(u8, binding[0], "additional_state")) {
                const input = &run.additional_inputs[0];
                input.state = value;
                if (tag == .transferred) {
                    var target = run.*;
                    target.id = 14;
                    target.generation = 14;
                    target.additional_inputs = &.{};
                    target.tools = &.{};
                    target.file_change_observation = null;
                    target.file_changes = null;
                    target.outputs = &.{};
                    target.submission = null;
                    input.transferred_to_run_id = 14;
                    task.runs = try a.dupe(history.wire.RunWire, &.{ run.*, target });
                    task.next_run_generation = 14;
                }
            } else if (comptime std.mem.eql(u8, binding[0], "attachment_kind") or std.mem.eql(u8, binding[0], "attachment_format")) {
                const image = if (comptime std.mem.eql(u8, binding[0], "attachment_format")) true else tag == .image;
                const format = if (comptime std.mem.eql(u8, binding[0], "attachment_format")) value else "png";
                run.input = .{ .kind = "multimodal", .text = null, .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .redacted = false, .attachments = try a.dupe(history.wire.AttachmentWire, &.{.{ .kind = if (image) "image" else "file", .format = if (image) format else null, .display_name = "attachment", .size_bytes = 1, .redacted = false }}) };
            } else if (comptime std.mem.eql(u8, binding[0], "locator_kind")) {
                run.tools[0].file_refs.?[0].locator_kind = value;
            } else if (comptime std.mem.eql(u8, binding[0], "ui_kind")) {
                task.ui_history[0].kind = value;
            } else if (comptime std.mem.eql(u8, binding[0], "ui_state")) {
                task.ui_history[0].state = value;
                task.ui_history[0].answered_by = null;
                task.ui_history[0].review_reason = null;
                // Only a scheduled occurrence's Run ends a wait unanswered.
                if (tag == .unanswered) {
                    task.permission_interaction = "noninteractive";
                    run.permission_interaction = "noninteractive";
                }
            } else if (comptime std.mem.eql(u8, binding[0], "submission_state")) {
                task.input_submissions[0].state = value;
            } else if (comptime std.mem.eql(u8, binding[0], "permission_decision")) {
                task.ui_history[0].permission.?.decision = value;
            } else if (comptime std.mem.eql(u8, binding[0], "permission_source")) {
                task.ui_history[0].permission.?.source = value;
            } else if (comptime std.mem.eql(u8, binding[0], "permission_callback")) {
                task.ui_history[0].permission.?.callback_outcome = value;
            } else if (comptime std.mem.eql(u8, binding[0], "permission_namespace")) {
                task.ui_history[0].permission.?.tool_namespace = value;
            } else @compileError("New JSON enum requires a valid fixture");
            const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
            defer database.destroy() catch unreachable;
            _ = try save(a, database.capability(), state);
            try expectSame(a, database.capability(), state);
            const statement, const payload = if (comptime std.mem.eql(u8, binding[0], "compact_phase") or std.mem.eql(u8, binding[0], "compact_cause")) blk: {
                if (comptime std.mem.eql(u8, binding[0], "compact_phase")) task.compacts[0].phase = "unknown" else task.compacts[0].cause = "unknown";
                break :blk .{ "UPDATE task_compacts SET payload=?1", try std.json.Stringify.valueAlloc(a, task.compacts[0], .{}) };
            } else if (comptime std.mem.eql(u8, binding[0], "additional_state")) blk: {
                task.runs[0].additional_inputs[0].state = "future";
                break :blk .{ "UPDATE run_additional_inputs SET payload=?1", try std.json.Stringify.valueAlloc(a, task.runs[0].additional_inputs[0], .{}) };
            } else if (comptime std.mem.eql(u8, binding[0], "attachment_kind") or std.mem.eql(u8, binding[0], "attachment_format")) blk: {
                if (comptime std.mem.eql(u8, binding[0], "attachment_kind")) run.input.attachments.?[0].kind = "unknown" else run.input.attachments.?[0].format = "unknown";
                break :blk .{ "UPDATE runs SET input_json=?1", try std.json.Stringify.valueAlloc(a, run.input, .{}) };
            } else if (comptime std.mem.eql(u8, binding[0], "locator_kind")) blk: {
                run.tools[0].file_refs.?[0].locator_kind = "unknown";
                break :blk .{ "UPDATE run_tools SET file_refs_json=?1", try std.json.Stringify.valueAlloc(a, run.tools[0].file_refs, .{}) };
            } else if (comptime std.mem.eql(u8, binding[0], "submission_state")) blk: {
                task.input_submissions[0].state = "unknown";
                break :blk .{ "UPDATE task_input_submissions SET payload=?1", try std.json.Stringify.valueAlloc(a, task.input_submissions[0], .{}) };
            } else blk: {
                if (comptime std.mem.eql(u8, binding[0], "ui_kind")) task.ui_history[0].kind = "unknown";
                if (comptime std.mem.eql(u8, binding[0], "ui_state")) task.ui_history[0].state = "unknown";
                if (comptime std.mem.eql(u8, binding[0], "permission_decision")) task.ui_history[0].permission.?.decision = "unknown";
                if (comptime std.mem.eql(u8, binding[0], "permission_source")) task.ui_history[0].permission.?.source = "unknown";
                if (comptime std.mem.eql(u8, binding[0], "permission_callback")) task.ui_history[0].permission.?.callback_outcome = "unknown";
                if (comptime std.mem.eql(u8, binding[0], "permission_namespace")) task.ui_history[0].permission.?.tool_namespace = "unknown";
                break :blk .{ "UPDATE task_ui_history SET payload=?1", try std.json.Stringify.valueAlloc(a, task.ui_history[0], .{}) };
            };
            try std.testing.expect(try history.wire.validateCandidate(std.testing.allocator, &state, history.limits) != null);
            // JSON syntax remains valid; nested domain meaning belongs to Product.
            try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{ .sql = statement, .params = &.{.{ .text = payload }} }, .expected_changes = .{ .exactly = 1 } }}));
            if (history.load(a, database.capability())) |_| return error.UnknownJsonEnumAccepted else |_| {}
        }
    }
}

test "history SQL round trips the full failed input reason domain and rejects other tags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try history.fixture(allocator);
    const task = &state.tasks[0];
    const template = task.input_submissions[0];
    const reasons = std.meta.tags(history.wire.InputFailureReason);
    task.input_submissions = try allocator.alloc(history.wire.InputSubmissionWire, reasons.len);
    for (task.input_submissions, reasons) |*input, reason| {
        input.* = template;
        input.submission.operation_id = @tagName(reason);
        input.state = "failed";
        input.failure_reason = reason;
        input.blocking_task_id = if (reason == .session_close_failed) task.id else null;
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    _ = try save(allocator, database.capability(), state);
    try expectSame(allocator, database.capability(), state);

    for ([_][]const u8{ "unknown", "models_catalog_loading", "run_changed", "task_busy", "too_late" }) |tag| {
        try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{
            .statement = .{
                .sql = "UPDATE task_input_submissions SET payload=json_set(payload, '$.failure_reason', ?1) WHERE ordinal=0",
                .params = &.{.{ .text = tag }},
            },
            .expected_changes = .{ .exactly = 1 },
        }}));
        try std.testing.expectError(error.Invalid, history.load(allocator, database.capability()));
    }
}

test "history SQL upgrade keeps valid failed input reasons and removes old runtime-only tags" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try history.fixture(allocator);
    const task = &state.tasks[0];
    var template = task.input_submissions[0];
    template.state = "failed";
    var submissions = [_]history.wire.InputSubmissionWire{ template, template };
    submissions[0].failure_reason = .session_close_failed;
    submissions[0].blocking_task_id = task.id;
    submissions[1].submission.operation_id = "previous-runtime-reason";
    task.input_submissions = &submissions;
    const path = try temporaryPath(allocator, temporary.dir);
    const previous_migrations = schema.migrations[0..6];
    {
        const previous = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, previous_migrations);
        defer previous.destroy() catch unreachable;
        try insertAtVersion(allocator, previous.capability(), state, previous_migrations.len);
        try std.testing.expectEqual(sql.MutationOutcome.committed, previous.capability().mutate(&.{.{
            .statement = .{ .sql = "UPDATE task_input_submissions SET payload=json_set(payload, '$.failure_reason', 'models_catalog_loading') WHERE ordinal=1" },
            .expected_changes = .{ .exactly = 1 },
        }}));
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer database.destroy() catch unreachable;
    try expectSame(allocator, database.capability(), state);
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, previous_migrations));
}

test "history file reference JSON preserves Host image provenance and defaults old records to false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // The checked-in legacy fixture deliberately has no generated_image field.
    const state = try history.fixture(allocator);
    const reference = &state.tasks[0].runs[0].tools[0].file_refs.?[0];
    try std.testing.expect(!reference.generated_image);
    try std.testing.expect(!reference.isGeneratedVideo());
    for ([_]bool{ false, true }) |generated| {
        reference.generated_image = generated;
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(allocator, database.capability(), state);
        try expectSame(allocator, database.capability(), state);
        const loaded = try history.load(allocator, database.capability());
        try std.testing.expectEqual(generated, loaded.tasks[0].runs[0].tools[0].file_refs.?[0].generated_image);
        try std.testing.expect(!loaded.tasks[0].runs[0].tools[0].file_refs.?[0].isGeneratedVideo());
    }
}

test "production SQL history preserves Outputs metadata without file contents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const state = try history.fixture(arena.allocator());
    var outputs = [_]history.wire.OutputWire{
        .{ .id = "01" ** 16, .locator = "report.docx", .kind = "file", .anchor = .{ .after_output_count = 0, .presentation_order = 1 }, .size_bytes = 42, .sha256 = "ab" ** 32, .redacted = false },
        // Read from older history and written back: no kind, no place.
        .{ .id = "02" ** 16, .locator = "old.docx", .kind = null, .anchor = null, .size_bytes = 7, .sha256 = "cd" ** 32, .redacted = false },
        // A generated image read from older history: no bytes to check.
        .{ .id = "03" ** 16, .locator = "generated-images/a.png", .kind = "image", .anchor = null, .size_bytes = null, .sha256 = null, .redacted = false },
    };
    state.tasks[0].runs[0].outputs = &outputs;
    state.tasks[0].runs[0].updated_outputs = &.{.{ .id = ("01" ** 16).*, .content = .{ .size_bytes = 43, .sha256 = ("ef" ** 32).* } }};
    // A place is an order in the Task's presentation.
    const task = &state.tasks[0];
    task.presentation_format = 1;
    task.next_presentation_order = 2;
    for (task.input_submissions) |*input| input.submission.presentation_state = "legacy";
    for (task.runs) |*run| {
        if (run.submission) |*submission| submission.presentation_state = "legacy";
        for (run.additional_inputs) |*input| {
            if (input.submission) |*submission| submission.presentation_state = "legacy";
        }
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    _ = try save(arena.allocator(), database.capability(), state);
    try expectSame(arena.allocator(), database.capability(), state);
}

test "history schema upgrades legacy video references and fences out the previous reader" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try history.fixture(allocator);
    const task = &state.tasks[0];
    task.presentation_format = 1;
    task.next_presentation_order = 2;
    for (task.input_submissions) |*input| input.submission.presentation_state = "legacy";
    for (task.runs) |*run| {
        if (run.submission) |*submission| submission.presentation_state = "legacy";
        for (run.additional_inputs) |*input| {
            if (input.submission) |*submission| submission.presentation_state = "legacy";
        }
    }
    const reference = &task.runs[0].tools[0].file_refs.?[0];
    reference.locator = "generated-videos/clip.mp4";
    reference.locator_kind = "workspace_path";
    reference.kind = "video";
    reference.presentation_state = "legacy";
    const path = try temporaryPath(allocator, temporary.dir);
    const previous_migrations = schema.migrations[0..3];
    var legacy = reference.*;
    legacy.presentation_state = "generated_video";
    legacy.presentation_anchor = .{ .after_output_count = 0, .presentation_order = 1 };
    const update = "UPDATE run_tools SET file_refs_json=?1 WHERE file_refs_json IS NOT NULL";
    {
        const previous = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, previous_migrations);
        defer previous.destroy() catch unreachable;
        try insertAtVersion(allocator, previous.capability(), state, previous_migrations.len);
        const json = try std.json.Stringify.valueAlloc(allocator, &.{legacy}, .{ .emit_null_optional_fields = false });
        try std.testing.expectEqual(sql.MutationOutcome.committed, previous.capability().mutate(&.{.{
            .statement = .{ .sql = update, .params = &.{.{ .text = json }} },
            .expected_changes = .{ .exactly = 1 },
        }}));
    }

    reference.generated_video = true;
    reference.presentation_state = "anchored";
    reference.presentation_anchor = legacy.presentation_anchor;
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer database.destroy() catch unreachable;
    try expectSame(allocator, database.capability(), state);
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, previous_migrations));
    const loaded = try history.load(allocator, database.capability());
    const restored = loaded.tasks[0].runs[0].tools[0].file_refs.?[0];
    try std.testing.expect(restored.isGeneratedVideo());
    try std.testing.expectEqual(@as(u64, 1), restored.presentation_anchor.?.presentation_order);

    const rewritten = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer rewritten.destroy() catch unreachable;
    _ = try save(allocator, rewritten.capability(), loaded);
    try expectSame(allocator, rewritten.capability(), state);

    legacy.presentation_anchor = null;
    const invalid_json = try std.json.Stringify.valueAlloc(allocator, &.{legacy}, .{ .emit_null_optional_fields = false });
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{
        .statement = .{ .sql = update, .params = &.{.{ .text = invalid_json }} },
        .expected_changes = .{ .exactly = 1 },
    }}));
    try std.testing.expectError(error.Invalid, history.load(allocator, database.capability()));
}

test "history schema 36 keeps an audio output audio, leaves one written before as the file it was, and is refused by an older version" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try history.fixture(allocator);
    const run = &state.tasks[0].runs[0];
    var before = [_]history.wire.OutputWire{.{ .id = "01" ** 16, .locator = "old.mp3", .kind = "file", .anchor = null, .size_bytes = 42, .sha256 = "ab" ** 32, .redacted = false }};
    run.outputs = &before;
    const path = try temporaryPath(allocator, temporary.dir);
    const previous_migrations = schema.migrations[0..35];
    {
        const previous = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, previous_migrations);
        defer previous.destroy() catch unreachable;
        try insertAtVersion(allocator, previous.capability(), state, previous_migrations.len);
    }
    var after = [_]history.wire.OutputWire{ before[0], .{ .id = "02" ** 16, .locator = "generated-audio/new.mp3", .kind = "audio", .anchor = null, .size_bytes = 7, .sha256 = "cd" ** 32, .redacted = false } };
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        try expectSame(allocator, database.capability(), state);
        run.outputs = &after;
        const json = try std.json.Stringify.valueAlloc(allocator, &after, .{});
        try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{
            .statement = .{ .sql = "UPDATE runs SET outputs_json=?1", .params = &.{.{ .text = json }} },
            .expected_changes = .{ .exactly = 1 },
        }}));
    }
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, previous_migrations));
    const reopened = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer reopened.destroy() catch unreachable;
    try expectSame(allocator, reopened.capability(), state);
    const outputs = (try history.load(allocator, reopened.capability())).tasks[0].runs[0].outputs;
    try std.testing.expectEqualStrings("file", outputs[0].kind.?);
    try std.testing.expectEqualStrings("audio", outputs[1].kind.?);
}

test "history schema 45 keeps the name an output had, reads one written before as never renamed, and is refused by an older version" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try history.fixture(allocator);
    const path = try temporaryPath(allocator, temporary.dir);
    const previous_migrations = schema.migrations[0..44];
    const update = "UPDATE runs SET outputs_json=?1";
    const before = "[{\"id\":\"" ++ "01" ** 16 ++ "\",\"locator\":\"report.md\",\"kind\":\"file\",\"anchor\":null,\"size_bytes\":42,\"sha256\":\"" ++ "ab" ** 32 ++ "\",\"redacted\":false}]";
    {
        const previous = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, previous_migrations);
        defer previous.destroy() catch unreachable;
        try insertAtVersion(allocator, previous.capability(), state, previous_migrations.len);
        try std.testing.expectEqual(sql.MutationOutcome.committed, previous.capability().mutate(&.{.{ .statement = .{ .sql = update, .params = &.{.{ .text = before }} }, .expected_changes = .any }}));
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer database.destroy() catch unreachable;
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, previous_migrations));
    const outputs = (try history.load(allocator, database.capability())).tasks[0].runs[0].outputs;
    try std.testing.expect(outputs[0].renamed == null);
    outputs[0].locator = "report-v1.md";
    outputs[0].renamed = .{ .from = "report.md", .run_id = 9 };
    const after = try std.json.Stringify.valueAlloc(allocator, outputs, .{});
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{ .sql = update, .params = &.{.{ .text = after }} }, .expected_changes = .any }}));
    const renamed = (try history.load(allocator, database.capability())).tasks[0].runs[0].outputs[0].renamed.?;
    try std.testing.expectEqualStrings("report.md", renamed.from);
    try std.testing.expectEqual(@as(u64, 9), renamed.run_id);
}

test "history schema 30 reads an output written before kinds and places without rewriting it" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try history.fixture(allocator);
    const path = try temporaryPath(allocator, temporary.dir);
    const previous_migrations = schema.migrations[0..29];
    const legacy = "[{\"id\":\"" ++ "01" ** 16 ++ "\",\"locator\":\"report.docx\",\"size_bytes\":42,\"sha256\":\"" ++ "ab" ** 32 ++ "\",\"redacted\":false}]";
    const update = "UPDATE runs SET outputs_json=?1";
    {
        const previous = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, previous_migrations);
        defer previous.destroy() catch unreachable;
        try insertAtVersion(allocator, previous.capability(), state, previous_migrations.len);
        try std.testing.expectEqual(sql.MutationOutcome.committed, previous.capability().mutate(&.{.{
            .statement = .{ .sql = update, .params = &.{.{ .text = legacy }} },
            .expected_changes = .any,
        }}));
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer database.destroy() catch unreachable;
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, previous_migrations));
    const loaded = try history.load(allocator, database.capability());
    const output = loaded.tasks[0].runs[0].outputs[0];
    try std.testing.expectEqualStrings("report.docx", output.locator);
    try std.testing.expect(output.kind == null and output.anchor == null);
    try std.testing.expectEqual(@as(?u64, 42), output.size_bytes);
    // Opening the history rewrote nothing.
    const Text = struct {
        value: ?[]const u8 = null,
        allocator: std.mem.Allocator,
        fn receiver(self: *@This()) sql.RowReceiver {
            return .{ .context = self, .receive_fn = receive };
        }
        fn receive(context: *anyopaque, row: sql.Row) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.value != null) return;
            self.value = switch (row.value(0)) {
                .text => |text| self.allocator.dupe(u8, text) catch null,
                else => null,
            };
        }
    };
    var stored: Text = .{ .allocator = allocator };
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.capability().query("SELECT outputs_json FROM runs", &.{}, stored.receiver()));
    try std.testing.expectEqualStrings(legacy, stored.value.?);
    // One key more than the older shape is refused, not guessed at.
    const extra = "[{\"id\":\"" ++ "01" ** 16 ++ "\",\"locator\":\"report.docx\",\"size_bytes\":42,\"sha256\":\"" ++ "ab" ** 32 ++ "\",\"redacted\":false,\"delivered\":true}]";
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{
        .statement = .{ .sql = update, .params = &.{.{ .text = extra }} },
        .expected_changes = .any,
    }}));
    try std.testing.expect(std.meta.isError(history.load(allocator, database.capability())));
}

test "largest legal Tool value exceeds the old SQL cap and round-trips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const state = try history.fixture(allocator);
    const field = try allocator.alloc(u8, 256 * 1024);
    @memset(field, 1);
    const refs = try allocator.alloc(history.wire.FileReferenceWire, 32);
    for (refs) |*ref| ref.* = .{ .id = field[0..8192], .title = field[0..8192], .display_path = field[0..8192], .kind = field[0..8192], .locator_kind = "workspace_path", .locator = field[0..8192], .range = null };
    const tool = &state.tasks[0].runs[0].tools[0];
    tool.name = field;
    tool.input = field;
    tool.progress = field;
    tool.content = field;
    tool.file_refs = refs;
    const batch = try history.batchFor(allocator, state);
    try std.testing.expect(parameterBytes(batch) > 8 * 1024 * 1024);
    try std.testing.expect(parameterBytes(batch) <= sql.Limits.exec_parameter_bytes);
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(batch.mutations.items));
    try expectSame(allocator, database.capability(), state);
}

test "SQL history preserves opaque and read-only legacy bytes exactly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var state = try history.fixture(allocator);
    state.next_task_id = 100;
    state.next_task_recent_order = 100;
    const payload = try allocator.alloc(u8, history.wire.max_store_bytes);
    @memset(payload, 0xc0);
    const known = try std.json.Stringify.valueAlloc(allocator, state.tasks[0], .{});
    const readonly = try std.fmt.allocPrint(allocator, "{{\"future_field\":true,{s}", .{known[1..]});
    const preserved: history.wire.PreservedFrames = .{ .retained = &.{.{ .kind = .task, .id = 98, .order = 99, .payload = payload }}, .read_only_tasks = &.{.{ .task_id = state.tasks[0].id, .recent_order = state.tasks[0].recent_order, .payload = readonly }} };
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    const batch = try schema.codec.batchForPreserving(allocator, state, preserved, history.limits);
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(batch.mutations.items));
    const restored = try schema.codec.loadPreserving(allocator, std.testing.allocator, database.capability(), history.limits);
    try std.testing.expectEqual(@as(usize, 1), restored.preserved.retained.len);
    try std.testing.expectEqualSlices(u8, payload, restored.preserved.retained[0].payload);
    try std.testing.expectEqualSlices(u8, readonly, restored.preserved.read_only_tasks[0].payload);
    try expectSame(allocator, database.capability(), state);
}

test "retained rows without a root are untrusted rather than empty history" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{ .sql = "INSERT INTO retained_records(kind,id,occurrence,recent_order,payload) VALUES('task',X'0000000000000001',0,X'0000000000000001',X'ff')" } }}));
    try std.testing.expectError(error.MissingState, history.load(arena.allocator(), database.capability()));
}

test "a failed page cannot publish a partial history aggregate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    const state = try history.fixture(arena.allocator());
    _ = try save(arena.allocator(), database.capability(), state);
    const Fault = struct {
        inner: sql.Database,
        delivered: usize = 0,
        fn query(ctx: *anyopaque, text: []const u8, params: []const sql.Value, receiver: sql.RowReceiver) sql.QueryOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const result = self.inner.query(text, params, receiver);
            if (std.mem.indexOf(u8, text, "FROM run_tools") != null and result == .ok) {
                self.delivered += 1;
                return .resource_exhausted;
            }
            return result;
        }
        fn mutate(ctx: *anyopaque, items: []const sql.Mutation) sql.MutationOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.mutate(items);
        }
        fn maintain(ctx: *anyopaque, op: sql.Maintenance) sql.QueryOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.maintain(op);
        }
    };
    var fault: Fault = .{ .inner = database.capability() };
    try std.testing.expectError(error.QueryFailed, history.load(arena.allocator(), .{ .context = &fault, .query_fn = Fault.query, .mutate_fn = Fault.mutate, .maintain_fn = Fault.maintain }));
    try std.testing.expect(fault.delivered != 0);
    try expectSame(arena.allocator(), database.capability(), state);
}

test "running out of memory anywhere while a history loads never looks like damage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    const state = try history.fixture(arena.allocator());
    // With a place in the conversation, the check that each is taken once
    // needs memory too.
    const task = &state.tasks[0];
    task.presentation_format = 1;
    task.next_presentation_order = 2;
    for (task.input_submissions, 0..) |*input, i| {
        input.submission.presentation_state = if (i == 0) "anchored" else "legacy";
        input.submission.presentation_order = if (i == 0) 1 else null;
    }
    for (task.runs) |*run| {
        if (run.submission) |*submission| submission.presentation_state = "legacy";
        for (run.additional_inputs) |*input| {
            if (input.submission) |*submission| submission.presentation_state = "legacy";
        }
    }
    try std.testing.expect(task.input_submissions.len != 0);
    _ = try save(arena.allocator(), database.capability(), state);
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    var index: usize = 0;
    while (true) : (index += 1) {
        _ = scratch.reset(.retain_capacity);
        var failing = std.testing.FailingAllocator.init(scratch.allocator(), .{ .fail_index = index });
        const loaded = schema.codec.loadPreserving(failing.allocator(), std.testing.allocator, database.capability(), history.limits);
        if (loaded) |_| break else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
    try std.testing.expect(index > 100);
}

test "a history query says whether the file is damaged or could not be read" {
    const Fault = struct {
        outcome: sql.QueryOutcome,
        fn query(ctx: *anyopaque, _: []const u8, _: []const sql.Value, _: sql.RowReceiver) sql.QueryOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.outcome;
        }
        fn mutate(_: *anyopaque, _: []const sql.Mutation) sql.MutationOutcome {
            return .unavailable;
        }
        fn maintain(_: *anyopaque, _: sql.Maintenance) sql.QueryOutcome {
            return .unavailable;
        }
    };
    for (std.enums.values(sql.QueryOutcome)) |outcome| {
        if (outcome == .ok) continue;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var fault: Fault = .{ .outcome = outcome };
        try std.testing.expectError(switch (outcome) {
            .corrupt => error.Corrupt,
            .busy => error.Busy,
            .definite_io_failure => error.IoFailed,
            else => error.QueryFailed,
        }, history.load(arena.allocator(), .{ .context = &fault, .query_fn = Fault.query, .mutate_fn = Fault.mutate, .maintain_fn = Fault.maintain }));
    }
}

test "repository commits only changed rows and keeps witness atomic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
    defer repository.deinit();
    var state = try history.fixture(a);
    var first = try repository.prepare(state, .{}, @splat(1));
    defer first.deinit();
    try std.testing.expect(first.changed_rows > 1);
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&first));
    try expectSame(a, database.capability(), state);
    var same = try repository.prepare(state, .{}, @splat(2));
    defer same.deinit();
    try std.testing.expectEqual(@as(usize, 0), same.changed_rows);
    try std.testing.expectEqual(@as(usize, 1), same.mutations.len);
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&same));
    state.tasks[0].title = "changed title";
    var changed = try repository.prepare(state, .{}, @splat(3));
    defer changed.deinit();
    try std.testing.expectEqual(@as(usize, 1), changed.changed_rows);
    database.test_hooks.commit_failure = error.IoFailed;
    try std.testing.expectEqual(sql.MutationOutcome.definite_io_failure, repository.commit(&changed));
    try std.testing.expectEqual(@as(u64, 2), (try schema.repository.readWitness(database.capability())).generation);
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&changed));
    try expectSame(a, database.capability(), state);
}

test "history preserves descending Run tool and file arrays without inferring order" {
    inline for (.{ "runs", "tools", "file_changes" }) |kind| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const state = try history.fixture(a);
        const task = &state.tasks[0];
        task.checkpoint = null;
        task.checkpoint_anchor = "none";
        task.compacts = &.{};
        const run = &task.runs[0];
        run.coverage = "excluded";
        if (comptime std.mem.eql(u8, kind, "runs")) {
            var second = run.*;
            second.id = 14;
            second.generation = 1;
            second.tools = &.{};
            second.additional_inputs = &.{};
            second.file_change_observation = null;
            second.file_changes = null;
            second.outputs = &.{};
            second.submission = null;
            task.runs = try a.dupe(history.wire.RunWire, &.{ run.*, second });
        } else if (comptime std.mem.eql(u8, kind, "tools")) {
            var second = run.tools[0];
            second.id = "tool-second";
            second.order = 1;
            second.file_refs = null;
            run.tools = try a.dupe(history.wire.ToolWire, &.{ run.tools[0], second });
        } else {
            var second = run.file_changes.?[0];
            second.id = "change-7-13-1";
            second.order = 1;
            second.artifact = null;
            run.file_changes = try a.dupe(history.wire.FileChangeWire, &.{ run.file_changes.?[0], second });
        }
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(a, database.capability(), state);
        try expectSame(a, database.capability(), state);
    }
}

test "repository skips body-only position writes and vacates all swapped batches atomically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try populated(a, 8, 3, 1);
    const run = &state.tasks[0].runs[0];
    const body = try a.alloc(u8, history.limits.max_tool_field_bytes);
    @memset(body, 'x');
    for (run.tools) |*tool| {
        tool.input = body;
        tool.progress = body;
        tool.content = body;
    }
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
    defer repository.deinit();
    var first = try repository.prepare(state, .{}, @splat(1));
    defer first.deinit();
    for (first.mutations) |m| try std.testing.expect(std.mem.indexOf(u8, m.statement.sql, "ordinal=ordinal+") == null);
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&first));
    run.usage.input_tokens += 1;
    var counter = try repository.prepare(state, .{}, @splat(2));
    defer counter.deinit();
    try std.testing.expectEqual(@as(usize, 1), counter.changed_rows);
    try std.testing.expectEqual(@as(usize, 2), counter.mutations.len);
    for (counter.mutations) |m| {
        try std.testing.expect(std.mem.indexOf(u8, m.statement.sql, "ordinal=ordinal+") == null);
        try std.testing.expect(std.mem.indexOf(u8, m.statement.sql, "id=excluded.id") == null);
        try std.testing.expect(std.mem.indexOf(u8, m.statement.sql, "task_id=excluded.task_id") == null);
    }
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&counter));
    const previous_first = run.tools[0].id;
    std.mem.reverse(history.wire.ToolWire, run.tools);
    var swapped = try repository.prepare(state, .{}, @splat(3));
    defer swapped.deinit();
    var vacates: usize = 0;
    var started_inserting = false;
    for (swapped.mutations) |m| {
        if (std.mem.startsWith(u8, m.statement.sql, "INSERT INTO run_tools")) started_inserting = true;
        if (std.mem.startsWith(u8, m.statement.sql, "UPDATE run_tools SET ordinal=")) {
            try std.testing.expect(!started_inserting);
            try expectIndexed(a, database.capability(), m);
            vacates += 1;
        }
    }
    try std.testing.expect(vacates >= 2);
    database.test_hooks.commit_failure = error.IoFailed;
    try std.testing.expectEqual(sql.MutationOutcome.definite_io_failure, repository.commit(&swapped));
    const old = try history.load(a, database.capability());
    try std.testing.expectEqualStrings(previous_first, old.tasks[0].runs[0].tools[0].id);
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&swapped));
    try expectSame(a, database.capability(), state);
    run.tools = run.tools[1..];
    var deletion = try repository.prepare(state, .{}, @splat(4));
    defer deletion.deinit();
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&deletion));
    try expectSame(a, database.capability(), state);
}

test "history loader rejects committed temporary positions and gaps" {
    for ([_][]const u8{ "UPDATE runs SET ordinal=2147483648", "UPDATE runs SET ordinal=1" }) |invalid| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const state = try history.fixture(a);
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
        defer database.destroy() catch unreachable;
        _ = try save(a, database.capability(), state);
        try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{ .sql = invalid } }}));
        try std.testing.expectError(error.Invalid, history.load(a, database.capability()));
    }
}

test "history first keyset page rejects invalid keys instead of hiding them behind a sentinel" {
    for ([_]bool{ false, true }) |identity| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temporary.dir);
        const state = try history.fixture(a);
        if (identity) {
            const task = &state.tasks[0];
            task.runs = &.{};
            task.compacts = &.{};
            task.ui_history = &.{};
            task.input_submissions = &.{};
            task.checkpoint = null;
            task.checkpoint_anchor = "none";
            task.completion_seen_run_id = 0;
        }
        {
            const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
            defer database.destroy() catch unreachable;
            _ = try save(a, database.capability(), state);
        }
        // Isolated migration injects a broken row; production DDL is unchanged.
        const corrupt = if (identity)
            "ALTER TABLE tasks DROP CONSTRAINT tasks_id_domain;UPDATE tasks SET id=X'0000000000000000';"
        else
            "ALTER TABLE runs DROP CONSTRAINT runs_ordinal_domain;UPDATE runs SET ordinal=-1;";
        const migrations = schema.migrations[0..schema.migrations.len].* ++ [_]sql.Migration{.{ .version = schema.migrations.len + 1, .name = "broken_first_key", .sql = corrupt }};
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, &migrations);
        defer database.destroy() catch unreachable;
        if (history.load(a, database.capability())) |_| return error.InvalidFirstKeyHidden else |_| {}
    }
}

const IndexedPlan = struct {
    searches: usize = 0,
    correlated: bool = false,
    fn receive(raw: *anyopaque, row: sql.Row) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const detail = row.value(3).text;
        if (std.mem.indexOf(u8, detail, "SEARCH ") != null) self.searches += 1;
        if (std.mem.indexOf(u8, detail, "CORRELATED") != null) self.correlated = true;
    }
};

fn expectIndexed(a: std.mem.Allocator, db: sql.Database, mutation: sql.Mutation) !void {
    var plan: IndexedPlan = .{};
    // Query authority intentionally rejects even EXPLAIN of a mutation.
    // Observe the identical key predicate through a read-only SELECT instead.
    const statement = mutation.statement.sql;
    const from = if (std.mem.startsWith(u8, statement, "DELETE FROM ")) "DELETE FROM ".len else "UPDATE ".len;
    const end = std.mem.indexOfScalarPos(u8, statement, from, ' ').?;
    const where = std.mem.indexOf(u8, statement, " WHERE ").?;
    const explain = try std.fmt.allocPrint(a, "EXPLAIN QUERY PLAN SELECT 1 FROM {s}{s}", .{ statement[from..end], statement[where..] });
    try std.testing.expectEqual(sql.QueryOutcome.ok, db.query(explain, mutation.statement.params, .{ .context = &plan, .receive_fn = IndexedPlan.receive }));
    try std.testing.expect(plan.searches > 0);
    try std.testing.expect(!plan.correlated);
}

test "repository Task deletion and insertion do not renumber unrelated identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try history.fixture(a);
    var other = state.tasks[0];
    other.id = 6;
    other.recent_order = 42;
    other.runs = &.{};
    other.compacts = &.{};
    other.ui_history = &.{};
    other.input_submissions = &.{};
    other.checkpoint = null;
    other.checkpoint_anchor = "none";
    other.completion_seen_run_id = 0;
    other.next_run_generation = 0;
    state.tasks = try a.dupe(history.wire.TaskWire, &.{ state.tasks[0], other });
    state.next_task_recent_order = 43;
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
    defer repository.deinit();
    var first = try repository.prepare(state, .{}, @splat(1));
    defer first.deinit();
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&first));
    state.tasks = state.tasks[1..];
    var deleted = try repository.prepare(state, .{}, @splat(2));
    defer deleted.deinit();
    try std.testing.expectEqual(@as(usize, 0), deleted.changed_rows);
    for (deleted.mutations) |m| {
        try std.testing.expect(!std.mem.startsWith(u8, m.statement.sql, "INSERT"));
        if (std.mem.startsWith(u8, m.statement.sql, "DELETE")) try expectIndexed(a, database.capability(), m);
    }
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&deleted));
    other.id = 8;
    other.recent_order = 43;
    state.tasks = try a.dupe(history.wire.TaskWire, &.{ other, state.tasks[0] });
    state.next_task_id = 9;
    state.next_task_recent_order = 44;
    var inserted = try repository.prepare(state, .{}, @splat(3));
    defer inserted.deinit();
    try std.testing.expectEqual(@as(usize, 2), inserted.changed_rows);
    for (inserted.mutations) |m| try std.testing.expect(std.mem.indexOf(u8, m.statement.sql, "ordinal=ordinal+") == null);
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&inserted));
    const loaded = try schema.codec.loadPreserving(a, std.testing.allocator, database.capability(), history.limits);
    try repository.seed(loaded.value, loaded.preserved);
    var unchanged = try repository.prepare(state, .{}, @splat(4));
    defer unchanged.deinit();
    try std.testing.expectEqual(@as(usize, 0), unchanged.changed_rows);
    try std.testing.expectEqual(@as(usize, 1), unchanged.mutations.len);
}

test "repository deletes Task descendants and backfills a previously failed change" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
    defer repository.deinit();
    var state = try history.fixture(a);
    var first = try repository.prepare(state, .{}, @splat(1));
    defer first.deinit();
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&first));
    state.tasks[0].title = "not lost after disk failure";
    var failed = try repository.prepare(state, .{}, @splat(2));
    defer failed.deinit();
    database.test_hooks.commit_failure = error.IoFailed;
    try std.testing.expectEqual(sql.MutationOutcome.definite_io_failure, repository.commit(&failed));
    state.default_approval_mode = "full_access";
    var catchup = try repository.prepare(state, .{}, @splat(3));
    defer catchup.deinit();
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&catchup));
    try expectSame(a, database.capability(), state);
    state.tasks = &.{};
    var deletion = try repository.prepare(state, .{}, @splat(4));
    defer deletion.deinit();
    try std.testing.expect(deletion.deleted_rows > 0);
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&deletion));
    try expectSame(a, database.capability(), state);
}

test "repository preserves witness atomicity beyond 128 retained-record statements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
    defer repository.deinit();
    var state = try history.fixture(a);
    const retained = try a.alloc(history.wire.RetainedRecord, 140);
    for (retained, 0..) |*record, i| record.* = .{ .kind = .task, .id = 100 + i, .order = 100 + i, .payload = "{\"future\":true}" };
    state.next_task_id = 241;
    state.next_task_recent_order = 241;
    var prepared = try repository.prepare(state, .{ .retained = retained }, @splat(1));
    defer prepared.deinit();
    try std.testing.expect(prepared.mutations.len > sql.Limits.exec_statements);
    try std.testing.expect(prepared.chunks.len > 1);
    database.test_hooks.commit_failure = error.IoFailed;
    try std.testing.expectEqual(sql.MutationOutcome.definite_io_failure, repository.commit(&prepared));
    try std.testing.expectEqual(@as(u64, 0), (try schema.repository.readWitness(database.capability())).generation);
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&prepared));
    const loaded = try schema.codec.loadPreserving(a, std.testing.allocator, database.capability(), history.limits);
    try std.testing.expectEqual(@as(usize, 140), loaded.preserved.retained.len);
    var deletion = try repository.prepare(state, .{}, @splat(2));
    defer deletion.deinit();
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&deletion));
    try expectSame(a, database.capability(), state);
}

test "repository preserves multiple opaque frame occurrences with the same identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try history.fixture(a);
    state.next_task_id = 101;
    state.next_task_recent_order = 103;
    const records = [_]history.wire.RetainedRecord{
        .{ .kind = .task, .id = 100, .order = 100, .payload = "{\"future\":1}" },
        .{ .kind = .task, .id = 100, .order = 101, .payload = "{\"future\":2}" },
        .{ .kind = .task, .id = 100, .order = 101, .payload = "{\"future\":2}" },
    };
    const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer database.destroy() catch unreachable;
    var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
    defer repository.deinit();
    var prepared = try repository.prepare(state, .{ .retained = &records }, @splat(1));
    defer prepared.deinit();
    try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&prepared));
    const loaded = try schema.codec.loadPreserving(a, std.testing.allocator, database.capability(), history.limits);
    try std.testing.expectEqual(@as(usize, records.len), loaded.preserved.retained.len);
    for (records, loaded.preserved.retained) |expected, actual| {
        try std.testing.expectEqual(expected.order, actual.order);
        try std.testing.expectEqualSlices(u8, expected.payload, actual.payload);
    }
    const bytes = try history.wire.encodeAlloc(a, loaded.value, loaded.preserved, history.limits);
    var recovered = try history.wire.decodeRecovering(a, bytes, history.limits);
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, records.len), recovered.preserved.retained.len);
    try repository.seed(loaded.value, loaded.preserved);
    var same = try repository.prepare(loaded.value, loaded.preserved, @splat(2));
    defer same.deinit();
    try std.testing.expectEqual(@as(usize, 0), same.changed_rows);
}

test "project membership migration retains hidden identity and explicit null across SQL restart" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    var state = try history.fixture(a);
    var hidden = state.workspaces[0];
    hidden.id = state.next_workspace_id;
    hidden.canonical_root = "/hidden-project";
    hidden.visible = false;
    hidden.project_entry = false;
    hidden.recent_order = state.next_workspace_recent_order;
    state.next_workspace_id += 1;
    state.next_workspace_recent_order += 1;
    state.workspaces = try a.dupe(history.wire.WorkspaceWire, &.{ state.workspaces[0], hidden });
    {
        const previous = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..11]);
        defer previous.destroy() catch unreachable;
        try insertAtVersion(a, previous.capability(), state, 11);
        // Old hidden records could still carry the old default negative flag.
        try std.testing.expectEqual(sql.MutationOutcome.committed, previous.capability().mutate(&.{.{ .statement = .{ .sql = "UPDATE workspaces SET project_removed=0" } }}));
    }
    {
        const database = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer database.destroy() catch unreachable;
        const upgraded = try history.load(a, database.capability());
        try std.testing.expectEqual(state.tasks[0].workspace_id, upgraded.tasks[0].project_id.?);
        try std.testing.expect(!upgraded.workspaces[1].project_entry);
        var repository = schema.repository.Repository.init(std.testing.allocator, database.capability(), history.limits, digest_key);
        defer repository.deinit();
        try repository.seed(upgraded, .{});
        state.tasks[0].project_id = hidden.id;
        var moved = try repository.prepare(state, .{}, @splat(1));
        defer moved.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&moved));
        try expectSame(a, database.capability(), state);
        state.tasks[0].project_id = null;
        var cleared = try repository.prepare(state, .{}, @splat(2));
        defer cleared.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repository.commit(&cleared));
    }
    const reopened = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer reopened.destroy() catch unreachable;
    try expectSame(a, reopened.capability(), state);
    for ([_][]const u8{
        "UPDATE tasks SET project_id=X'0000000000000000'",
        "UPDATE tasks SET project_id=X'01'",
        "UPDATE tasks SET project_id=3",
        "UPDATE tasks SET project_id=X'00000000000000ff'",
        "UPDATE workspaces SET project_entry=1 WHERE visible=0",
    }) |invalid| try std.testing.expectEqual(sql.MutationOutcome.constraint, reopened.capability().mutate(&.{.{ .statement = .{ .sql = invalid } }}));
}

test "budget causes require the migration after live profile ownership" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    const cause: sql.Mutation = .{ .statement = .{ .sql = "UPDATE runs SET cause='conversation_too_large'" } };
    const attempt: sql.Mutation = .{ .statement = .{ .sql = "UPDATE tasks SET checkpoint_attempt='export_size_limit'" } };
    try std.testing.expectEqualStrings("run_budget_causes", schema.migrations[19].name);
    {
        const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..19]);
        defer db.destroy() catch unreachable;
        try insertAtVersion(a, db.capability(), state, 19);
        try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{cause}));
        try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{attempt}));
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    try std.testing.expectEqual(@as(u32, schema.migrations.len), db.schemaVersion());
    try expectSame(a, db.capability(), state);
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{ cause, attempt }));
}

test "pins migrate unset, persist with their Task and project entry, and need that entry" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    try std.testing.expectEqualStrings("task_project_pinning", schema.migrations[20].name);
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..20]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 20);
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    try expectSame(a, db.capability(), state);
    {
        const upgraded = try history.load(a, db.capability());
        for (upgraded.tasks) |task| try std.testing.expect(!task.pinned);
        for (upgraded.workspaces) |workspace| try std.testing.expect(!workspace.project_pinned);
    }

    // The fixture Task is archived; archiving keeps its pin.
    try std.testing.expect(state.tasks[0].archived);
    var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
    defer repo.deinit();
    try repo.seed(state, .{});
    state.tasks[0].pinned = true;
    state.workspaces[0].project_pinned = true;
    {
        var tx = try repo.prepare(state, .{}, @splat(1));
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
    }
    try expectSame(a, db.capability(), state);
    const pinned = try history.load(a, db.capability());
    try std.testing.expect(pinned.tasks[0].pinned and pinned.tasks[0].archived);
    try std.testing.expect(pinned.workspaces[0].project_pinned and pinned.workspaces[0].project_entry);

    // An older build cannot open the store once the pins are part of it.
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..20]));

    for ([_][]const u8{
        "UPDATE tasks SET pinned=2",
        "UPDATE tasks SET pinned='yes'",
        "UPDATE workspaces SET project_entry=0",
    }) |text| {
        const mutation: sql.Mutation = .{ .statement = .{ .sql = text } };
        try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{mutation}));
    }
    const removed: sql.Mutation = .{ .statement = .{ .sql = "UPDATE workspaces SET project_entry=0,project_pinned=0" } };
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{removed}));
    const orphan: sql.Mutation = .{ .statement = .{ .sql = "UPDATE workspaces SET project_pinned=1" } };
    try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{orphan}));
}

test "a Run keeps the turn it continues, why its process went, whether Core had it and its unreported tools, and the store refuses each out of place" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    var state = try history.fixture(a);
    try std.testing.expectEqualStrings("run_recovery", schema.migrations[30].name);
    {
        // A store written before 0031 reads with neither.
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..30]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 30);
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    try expectSame(a, db.capability(), state);
    {
        const upgraded = try history.load(a, db.capability());
        for (upgraded.tasks) |task| for (task.runs) |run| {
            try std.testing.expect(run.recovery_source_run_id == null);
            try std.testing.expect(run.execution_loss == null);
            // Older history cannot say whether Core had the turn.
            try std.testing.expect(run.core_received_input == null);
            try std.testing.expectEqual(@as(usize, 0), run.unfinished_tools.len);
        };
    }

    var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
    defer repo.deinit();
    try repo.seed(state, .{});
    const task = &state.tasks[0];
    const run = &task.runs[0];
    // A turn the execution process took, which continued an earlier turn.
    task.completion_seen_run_id = null;
    run.phase = "interrupted";
    run.outcome = "interrupted";
    run.cause = "session_close";
    run.execution_loss = "resource_exhaustion";
    run.recovery_source_run_id = run.id - 1;
    run.core_received_input = true;
    const unfinished = [_]history.wire.UnfinishedToolName{ .{ .value = "Bash" }, .{ .value = "Write" } };
    run.unfinished_tools = &unfinished;
    // A source must be one of the Task's own Runs: no save takes one that
    // is not.
    try std.testing.expect(try history.wire.validateCandidate(std.testing.allocator, &state, history.limits) != null);
    try std.testing.expectError(error.Invalid, repo.prepare(state, .{}, @splat(1)));
    run.recovery_source_run_id = null;
    {
        var tx = try repo.prepare(state, .{}, @splat(1));
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
    }
    try expectSame(a, db.capability(), state);
    {
        const loaded = (try history.load(a, db.capability())).tasks[0].runs[0];
        try std.testing.expect(loaded.recovery_source_run_id == null);
        try std.testing.expectEqualStrings("resource_exhaustion", loaded.execution_loss.?);
        try std.testing.expectEqual(@as(?bool, true), loaded.core_received_input);
        try std.testing.expectEqual(@as(usize, 2), loaded.unfinished_tools.len);
        try std.testing.expectEqualStrings("Write", loaded.unfinished_tools[1].value);
    }

    // The store's own check is the order: a source precedes its Run.
    const earlier: sql.Mutation = .{ .statement = .{ .sql = "UPDATE runs SET recovery_source_run_id=X'000000000000000A'" } };
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{earlier}));
    // A loss belongs only to a turn that ended interrupted because its
    // Session closed, the rule restore and the Renderer hold as well; a
    // source precedes the Run; Core's receipt is a boolean; the unreported
    // tools are a short list of names.
    for ([_][]const u8{
        "UPDATE runs SET cause='tool_failure'",
        "UPDATE runs SET phase='failed',outcome='failed'",
        "UPDATE runs SET execution_loss='out_of_memory'",
        "UPDATE runs SET execution_loss=X'00'",
        "UPDATE runs SET recovery_source_run_id=id",
        "UPDATE runs SET recovery_source_run_id=X'0000000000000000'",
        "UPDATE runs SET recovery_source_run_id=X'01'",
        "UPDATE runs SET core_received_input=2",
        "UPDATE runs SET core_received_input='yes'",
        "UPDATE runs SET unfinished_tool_names_json='[]'",
        "UPDATE runs SET unfinished_tool_names_json='{}'",
        "UPDATE runs SET unfinished_tool_names_json='Bash'",
    }) |text| {
        const mutation: sql.Mutation = .{ .statement = .{ .sql = text } };
        try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{mutation}));
    }
    // The store's own check is the shape; that each name is a JSON string
    // is held where the column is read, so bytes are never read as a name.
    const bytes: sql.Mutation = .{ .statement = .{ .sql = "UPDATE runs SET unfinished_tool_names_json='[[66,97,115,104]]'" } };
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{bytes}));
    try std.testing.expectError(error.Invalid, history.load(a, db.capability()));
    const valid: sql.Mutation = .{ .statement = .{ .sql = "UPDATE runs SET execution_loss='unexpected',recovery_source_run_id=NULL,core_received_input=0,unfinished_tool_names_json=NULL" } };
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{valid}));
    // A failed turn may end with its Session's close; it carries no loss.
    const failed: sql.Mutation = .{ .statement = .{ .sql = "UPDATE runs SET execution_loss=NULL,phase='failed',outcome='failed'" } };
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{failed}));

    // An older build cannot open the store once 0031 is part of it.
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..30]));
}

test "every position recorded before checkpoints counted their messages is dropped once, and the count round trips with its checkpoint" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    var state = try history.fixture(a);
    try std.testing.expectEqualStrings("checkpoint_message_count", schema.migrations[31].name);
    // A turn that failed, its retry, and the edit that replaced both.
    const runs = try a.alloc(history.wire.RunWire, 3);
    for (runs, 0..) |*run, index| {
        run.* = state.tasks[0].runs[0];
        run.id += index;
        run.generation += index;
        run.conversation_position = 13;
        run.superseded_by_run_id = if (index == 2) null else state.tasks[0].runs[0].id + 2;
        if (index == 0) continue;
        run.submission = null;
        run.tools = &.{};
        run.file_changes = &.{};
        run.additional_inputs = &.{};
    }
    state.tasks[0].next_run_generation += 2;
    runs[1].conversation_position = 15;
    runs[1].recovery_source_run_id = runs[0].id;
    runs[1].input = .{ .kind = "retry", .text = null, .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .redacted = false };
    state.tasks[0].runs = runs;
    state.tasks[0].checkpoint.?.session.last_run_id = runs[2].id;
    state.tasks[0].compact_boundary = 8;
    // An edited message was still waiting when the old build closed.
    try std.testing.expectEqualStrings("waiting", state.tasks[0].input_submissions[0].state);
    state.tasks[0].input_submissions[0].rewind_to_position = 13;
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..31]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 31);
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    // Nothing else of the history changed: which turns were replaced and
    // retried, and the message itself, are as they were.
    for (runs) |*run| run.conversation_position = null;
    state.tasks[0].compact_boundary = 0;
    try expectSame(a, db.capability(), state);
    {
        const upgraded = (try history.load(a, db.capability())).tasks[0];
        try std.testing.expect(upgraded.checkpoint != null);
        try std.testing.expect(upgraded.checkpoint.?.session.message_count == null);
        for (upgraded.runs) |run| try std.testing.expect(run.conversation_position == null);
    }

    var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
    defer repo.deinit();
    try repo.seed(state, .{});
    // What is recorded from here on stays, through every later open.
    state.tasks[0].runs[0].conversation_position = 15;
    state.tasks[0].compact_boundary = 9;
    state.tasks[0].checkpoint.?.session.message_count = std.math.maxInt(u64);
    {
        var tx = try repo.prepare(state, .{}, @splat(1));
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
    }
    try expectSame(a, db.capability(), state);
    const again = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    try expectSame(a, again.capability(), state);
    try again.destroy();

    // The count belongs to a checkpoint and is a whole number of messages.
    for ([_][]const u8{
        "UPDATE tasks SET checkpoint_message_count=14",
        "UPDATE tasks SET checkpoint_message_count=X'0E'",
        "UPDATE tasks SET checkpoint_generation=NULL,checkpoint_byte_size=NULL,checkpoint_digest=NULL,checkpoint_logical_session_id=NULL,checkpoint_last_run_id=NULL,checkpoint_last_compact_id=NULL,checkpoint_model=NULL,checkpoint_terminal_kind=NULL,checkpoint_terminal_id=NULL,checkpoint_binding_epoch=NULL,checkpoint_anchor='none'",
    }) |text| {
        const mutation: sql.Mutation = .{ .statement = .{ .sql = text } };
        try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{mutation}));
    }
    const gone: sql.Mutation = .{ .statement = .{ .sql = "UPDATE tasks SET checkpoint_message_count=NULL,checkpoint_generation=NULL,checkpoint_byte_size=NULL,checkpoint_digest=NULL,checkpoint_logical_session_id=NULL,checkpoint_last_run_id=NULL,checkpoint_last_compact_id=NULL,checkpoint_model=NULL,checkpoint_terminal_kind=NULL,checkpoint_terminal_id=NULL,checkpoint_binding_epoch=NULL,checkpoint_anchor='none'" } };
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{gone}));
    const alone: sql.Mutation = .{ .statement = .{ .sql = "UPDATE tasks SET checkpoint_message_count=X'000000000000000E'" } };
    try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{alone}));
}

test "a goal's round keeps the message it works for, and rows from before there were goals read as they did" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    var state = try history.fixture(a);
    const runs = try a.alloc(history.wire.RunWire, 2);
    for (runs, 0..) |*run, index| {
        run.* = state.tasks[0].runs[0];
        run.id += index;
        run.generation += index;
        run.input = .{ .kind = "text", .text = "/goal Sum up", .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .redacted = false };
    }
    runs[1].submission = null;
    runs[1].tools = &.{};
    runs[1].file_changes = &.{};
    runs[1].additional_inputs = &.{};
    runs[1].input.kind = "goal";
    runs[1].input.text = null;
    runs[1].input.goal_run_id = runs[0].id;
    runs[0].input.goal_open = true;
    state.tasks[0].next_run_generation += 1;
    state.tasks[0].runs = runs;
    state.tasks[0].checkpoint.?.session.last_run_id = runs[1].id;
    {
        const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer db.destroy() catch unreachable;
        var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
        defer repo.deinit();
        var tx = try repo.prepare(state, .{}, @splat(1));
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
        const older: sql.Mutation = .{ .statement = .{ .sql = "UPDATE runs SET input_json=json_remove(input_json,'$.goal_run_id') WHERE json_extract(input_json,'$.kind')='text'" } };
        try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{older}));
    }
    const again = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer again.destroy() catch unreachable;
    try expectSame(a, again.capability(), state);
}

test "a checkpoint written before its Conversation was measured has no size, and one written since keeps it whole" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    var state = try history.fixture(a);
    try std.testing.expectEqualStrings("checkpoint_context", schema.migrations[32].name);
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..32]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 32);
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    try expectSame(a, db.capability(), state);
    try std.testing.expect((try history.load(a, db.capability())).tasks[0].checkpoint.?.context == null);

    var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
    defer repo.deinit();
    try repo.seed(state, .{});
    // A Conversation can be larger than the window, or empty.
    for ([_]u64{ std.math.maxInt(u64), 0 }) |used| {
        state.tasks[0].checkpoint.?.context = .{ .source_id = "metask", .used_tokens = used, .window_tokens = 200_000 };
        var tx = try repo.prepare(state, .{}, @splat(1));
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
        try expectSame(a, db.capability(), state);
    }
    const again = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    try expectSame(a, again.capability(), state);
    try again.destroy();

    // The three are one reading, and belong to a checkpoint.
    const cleared = "checkpoint_generation=NULL,checkpoint_byte_size=NULL,checkpoint_digest=NULL,checkpoint_logical_session_id=NULL,checkpoint_last_run_id=NULL,checkpoint_last_compact_id=NULL,checkpoint_model=NULL,checkpoint_terminal_kind=NULL,checkpoint_terminal_id=NULL,checkpoint_binding_epoch=NULL,checkpoint_anchor='none'";
    for ([_][]const u8{
        "UPDATE tasks SET checkpoint_context_source_id=NULL",
        "UPDATE tasks SET checkpoint_context_used_tokens=NULL",
        "UPDATE tasks SET checkpoint_context_window_tokens=NULL",
        "UPDATE tasks SET checkpoint_context_source_id=X''",
        "UPDATE tasks SET checkpoint_context_source_id='metask'",
        "UPDATE tasks SET checkpoint_context_used_tokens=40",
        "UPDATE tasks SET checkpoint_context_used_tokens=X'28'",
        "UPDATE tasks SET checkpoint_context_window_tokens=128",
        "UPDATE tasks SET checkpoint_context_window_tokens=X'80'",
        "UPDATE tasks SET checkpoint_context_window_tokens=X'0000000000000000'",
        "UPDATE tasks SET " ++ cleared,
    }) |text| {
        const mutation: sql.Mutation = .{ .statement = .{ .sql = text } };
        try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{mutation}));
    }
    // The checkpoint takes its size with it, and none comes without one.
    const gone: sql.Mutation = .{ .statement = .{ .sql = "UPDATE tasks SET checkpoint_context_source_id=NULL,checkpoint_context_used_tokens=NULL,checkpoint_context_window_tokens=NULL," ++ cleared } };
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{gone}));
    const alone: sql.Mutation = .{ .statement = .{ .sql = "UPDATE tasks SET checkpoint_context_source_id=X'6D',checkpoint_context_used_tokens=X'0000000000000028',checkpoint_context_window_tokens=X'0000000000000080'" } };
    try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{alone}));
}

test "a new store takes a whole checkpoint size and refuses any other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try history.fixture(a);
    const context = &state.tasks[0].checkpoint.?.context;
    // No save takes one that is not.
    for ([_]history.wire.CheckpointContextWire{
        .{ .source_id = "", .used_tokens = 40, .window_tokens = 128 },
        .{ .source_id = "metask", .used_tokens = 40, .window_tokens = 0 },
    }) |invalid| {
        context.* = invalid;
        try std.testing.expectError(error.TaskStoreCorrupt, history.batchFor(a, state));
    }

    context.* = .{ .source_id = "a source", .used_tokens = 0x1122334455667788, .window_tokens = 0x2233445566778899 };
    const batch = try history.batchFor(a, state);
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .memory, schema.migrations);
    defer db.destroy() catch unreachable;
    // Nor does the store, whoever writes the row.
    const source = "a source";
    const used = "\x11\x22\x33\x44\x55\x66\x77\x88";
    const window = "\x22\x33\x44\x55\x66\x77\x88\x99";
    for ([_]struct { []const u8, sql.Value }{
        .{ source, .null_value },
        .{ source, .{ .blob = "" } },
        .{ source, .{ .text = source } },
        .{ used, .null_value },
        .{ used, .{ .integer = 40 } },
        .{ used, .{ .blob = "\x28" } },
        .{ window, .null_value },
        .{ window, .{ .integer = 128 } },
        .{ window, .{ .blob = "\x80" } },
        .{ window, .{ .blob = "\x00" ** 8 } },
    }) |case| {
        const stored, const invalid = case;
        const mutations = try a.dupe(sql.Mutation, batch.mutations.items);
        var replaced: usize = 0;
        for (mutations) |*mutation| {
            const params = try a.dupe(sql.Value, mutation.statement.params);
            for (params) |*param| if (param.* == .blob and std.mem.eql(u8, param.blob, stored)) {
                param.* = invalid;
                replaced += 1;
            };
            mutation.statement.params = params;
        }
        try std.testing.expectEqual(@as(usize, 1), replaced);
        try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(mutations));
    }
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(batch.mutations.items));
    try expectSame(a, db.capability(), state);
}

test "a connector tool's own name migrates from 0033 unset, round trips, and the store refuses any other value" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    var state = try history.fixture(a);
    try std.testing.expectEqualStrings("run_tool_mcp_name", schema.migrations[33].name);
    const tool = &state.tasks[0].runs[0].tools[0];
    tool.name = "mcp__demo__a3a93d9e801b144047ef6e3d9778488c";
    // What the migration before this one added stays as it was.
    state.tasks[0].checkpoint.?.context = .{ .source_id = "metask", .used_tokens = 50_023, .window_tokens = 200_000 };
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..33]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 33);
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    // An older record keeps its alias and says nothing of the name.
    try expectSame(a, db.capability(), state);
    try std.testing.expect((try history.load(a, db.capability())).tasks[0].runs[0].tools[0].mcp_tool_name == null);

    var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
    defer repo.deinit();
    try repo.seed(state, .{});
    tool.mcp_tool_name = "界" ** 85 ++ "x";
    {
        var tx = try repo.prepare(state, .{}, @splat(1));
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
    }
    try expectSame(a, db.capability(), state);
    for ([_][]const u8{
        "UPDATE run_tools SET mcp_tool_name=X''",
        "UPDATE run_tools SET mcp_tool_name='qa_stamp'",
        "UPDATE run_tools SET mcp_tool_name=1",
        "UPDATE run_tools SET mcp_tool_name=zeroblob(257)",
    }) |text| {
        const mutation: sql.Mutation = .{ .statement = .{ .sql = text } };
        try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{mutation}));
    }
    try expectSame(a, db.capability(), state);
    // Bytes that are no text to show are refused where the row is read.
    const unreadable: sql.Mutation = .{ .statement = .{ .sql = "UPDATE run_tools SET mcp_tool_name=X'61FF'" } };
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{unreadable}));
    try std.testing.expectError(error.Invalid, history.load(a, db.capability()));
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..33]));
}

test "an update recorded by its identity alone migrates from 0034 with no content, and the store refuses contents that do not match" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    var state = try history.fixture(a);
    try std.testing.expectEqualStrings("run_updated_output_contents", schema.migrations[34].name);
    const run = &state.tasks[0].runs[0];
    run.updated_outputs = &.{ .{ .id = ("0b" ** 16).*, .content = null }, .{ .id = ("0a" ** 16).*, .content = null } };
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..34]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 34);
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    try expectSame(a, db.capability(), state);

    var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
    defer repo.deinit();
    try repo.seed(state, .{});
    run.updated_outputs = &.{
        .{ .id = ("0b" ** 16).*, .content = .{ .size_bytes = 9, .sha256 = ("ab" ** 32).* } },
        .{ .id = ("0a" ** 16).*, .content = .{ .size_bytes = 0, .sha256 = ("cd" ** 32).* } },
    };
    {
        var tx = try repo.prepare(state, .{}, @splat(1));
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
    }
    try expectSame(a, db.capability(), state);
    // One content short, and a content that names no digest.
    for ([_][]const u8{
        "[{\"size_bytes\":9,\"sha256\":\"" ++ "ab" ** 32 ++ "\"}]",
        "[{\"size_bytes\":9,\"sha256\":\"" ++ "ab" ** 32 ++ "\"},{\"size_bytes\":9,\"sha256\":\"" ++ "AB" ** 32 ++ "\"}]",
    }) |text| {
        const broken: sql.Mutation = .{ .statement = .{ .sql = "UPDATE runs SET updated_output_contents_json=?1", .params = &.{.{ .text = text }} } };
        try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{broken}));
        try std.testing.expectError(error.Invalid, history.load(a, db.capability()));
    }
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..34]));
}

test "environment faults migrate from 0021 unset, round trip with their Run, and read null without one" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    var state = try history.fixture(a);
    const cause: sql.Mutation = .{ .statement = .{ .sql = "UPDATE runs SET cause='environment_unavailable'" } };
    try std.testing.expectEqualStrings("run_environment_fault", schema.migrations[21].name);
    {
        // A store written before the breaker's cause existed rejects it.
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..21]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 21);
        try std.testing.expectEqual(sql.MutationOutcome.constraint, old.capability().mutate(&.{cause}));
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    try std.testing.expectEqual(@as(u32, schema.migrations.len), db.schemaVersion());
    // Everything the 0021 store held reads back unchanged, with no fault.
    try expectSame(a, db.capability(), state);
    {
        const upgraded = try history.load(a, db.capability());
        for (upgraded.tasks) |task| for (task.runs) |run| try std.testing.expect(run.environment_fault == null);
    }

    var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
    defer repo.deinit();
    try repo.seed(state, .{});
    const task = &state.tasks[0];
    const run = &task.runs[0];
    // The breaker ends the Run failed; a completion is acknowledged only for
    // a completed Run.
    task.completion_seen_run_id = null;
    run.phase = "failed";
    run.outcome = "failed";
    run.cause = "environment_unavailable";
    run.environment_fault = .{ .tool = "mcp__metateam__0123456789abcdef", .code = "instance_unavailable" };
    {
        var tx = try repo.prepare(state, .{}, @splat(1));
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
    }
    try expectSame(a, db.capability(), state);
    {
        const loaded = try history.load(a, db.capability());
        const fault = loaded.tasks[0].runs[0].environment_fault.?;
        try std.testing.expectEqualStrings("mcp__metateam__0123456789abcdef", fault.tool);
        try std.testing.expectEqualStrings("instance_unavailable", fault.code);
    }

    // The breaker's cause without a fault reads back as null.
    run.environment_fault = null;
    {
        var tx = try repo.prepare(state, .{}, @splat(2));
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
    }
    try expectSame(a, db.capability(), state);
    try std.testing.expect((try history.load(a, db.capability())).tasks[0].runs[0].environment_fault == null);

    // A fault belongs to the breaker's cause and is the typed object.
    for ([_][]const u8{
        "UPDATE runs SET environment_fault_json='{\"tool\":\"Bash\",\"code\":\"spawn_failed\"}',cause='tool_failure'",
        "UPDATE runs SET environment_fault_json='{\"tool\":\"Bash\"'",
        "UPDATE runs SET environment_fault_json='[\"Bash\",\"spawn_failed\"]'",
        "UPDATE runs SET environment_fault_json='{\"tool\":\"Bash\",\"code\":7}'",
        "UPDATE runs SET environment_fault_json=X'7B7D'",
    }) |text| {
        const mutation: sql.Mutation = .{ .statement = .{ .sql = text } };
        try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{mutation}));
    }
    const valid: sql.Mutation = .{ .statement = .{ .sql = "UPDATE runs SET environment_fault_json='{\"tool\":\"Bash\",\"code\":\"spawn_failed\"}'" } };
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{valid}));

    // An older build cannot open the store once the breaker's cause is part of it.
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..21]));
}

test "messages written at 0035, by 0.3.11, and at 0036 read without quotes, and new ones keep theirs" {
    try std.testing.expectEqualStrings("message_quotes", schema.migrations[36].name);
    for ([_]usize{ 35, 36 }) |version| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temporary.dir);
        var state = try history.fixture(a);
        const task = &state.tasks[0];
        const run = &task.runs[0];
        try std.testing.expect(run.additional_inputs.len != 0 and task.input_submissions.len != 0);
        // What 0036 brought goes through as well.
        var outputs = [_]history.wire.OutputWire{.{ .id = "01" ** 16, .locator = "generated-audio/a.mp3", .kind = "audio", .anchor = null, .size_bytes = 7, .sha256 = "cd" ** 32, .redacted = false }};
        if (version == 36) run.outputs = &outputs;
        {
            const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]);
            defer old.destroy() catch unreachable;
            try insertAtVersion(a, old.capability(), state, version);
            // The keys those versions did not know are not in what they wrote.
            for ([_][]const u8{
                "UPDATE runs SET input_json=json_remove(input_json,'$.quotes')",
                "UPDATE run_additional_inputs SET payload=json_remove(payload,'$.quotes')",
                "UPDATE task_input_submissions SET payload=json_remove(payload,'$.input.quotes')",
            }) |text| {
                const mutation: sql.Mutation = .{ .statement = .{ .sql = text } };
                try std.testing.expectEqual(sql.MutationOutcome.committed, old.capability().mutate(&.{mutation}));
            }
            try std.testing.expectEqual(@as(?i64, 0), try countWhere(old.capability(), "SELECT (SELECT COUNT(*) FROM runs WHERE instr(input_json,'quotes'))+(SELECT COUNT(*) FROM run_additional_inputs WHERE instr(payload,'quotes'))+(SELECT COUNT(*) FROM task_input_submissions WHERE instr(payload,'quotes'))"));
        }
        {
            const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
            defer db.destroy() catch unreachable;
            try std.testing.expectEqual(@as(u32, schema.migrations.len), db.schemaVersion());
            try expectSame(a, db.capability(), state);

            var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
            defer repo.deinit();
            try repo.seed(state, .{});
            const quotes = [_]history.wire.QuoteWire{ .{ .source = "assistant", .text = "first\nsecond" }, .{ .source = "user", .text = "\u{5F15}\u{7528}" } };
            run.input.quotes = &quotes;
            run.additional_inputs[0].quotes = quotes[0..1];
            task.input_submissions[0].input.quotes = quotes[1..];
            {
                var tx = try repo.prepare(state, .{}, @splat(1));
                defer tx.deinit();
                try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
            }
            try expectSame(a, db.capability(), state);
        }
        // The version before refuses the store and leaves it as it is.
        try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]));
    }
}

test "requests answered at 0035, by 0.3.11, and at 0039 name no call, and new ones keep theirs" {
    try std.testing.expectEqualStrings("requested_calls", schema.migrations[39].name);
    for ([_]usize{ 35, 39 }) |version| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temporary.dir);
        var state = try history.fixture(a);
        const task = &state.tasks[0];
        const record = &task.ui_history[0];
        try std.testing.expect(record.tool_order == null);
        {
            const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]);
            defer old.destroy() catch unreachable;
            try insertAtVersion(a, old.capability(), state, version);
            // The key those versions did not know is not in what they wrote.
            const mutation: sql.Mutation = .{ .statement = .{ .sql = "UPDATE task_ui_history SET payload=json_remove(payload,'$.tool_order')" } };
            try std.testing.expectEqual(sql.MutationOutcome.committed, old.capability().mutate(&.{mutation}));
            try std.testing.expectEqual(@as(?i64, 0), try countWhere(old.capability(), "SELECT COUNT(*) FROM task_ui_history WHERE instr(payload,'tool_order')"));
        }
        {
            const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
            defer db.destroy() catch unreachable;
            try std.testing.expectEqual(@as(u32, schema.migrations.len), db.schemaVersion());
            try expectSame(a, db.capability(), state);

            var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
            defer repo.deinit();
            try repo.seed(state, .{});
            const run = for (task.runs) |*run| {
                if (run.id == record.run_id) break run;
            } else unreachable;
            // A call is reported after it was asked about, and within its Run.
            for ([_]u64{ record.order, run.next_activity_order }) |order| {
                record.tool_order = order;
                try std.testing.expectError(error.Invalid, repo.prepare(state, .{}, @splat(1)));
            }
            record.tool_order = run.next_activity_order;
            run.next_activity_order += 1;
            {
                var tx = try repo.prepare(state, .{}, @splat(1));
                defer tx.deinit();
                try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
            }
            try expectSame(a, db.capability(), state);
        }
        // The version before refuses the store and leaves it as it is.
        try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]));
    }
}

test "Runs written by 0.3.11, at 0035, and at 0037 never say they compacted, and new ones keep it" {
    try std.testing.expectEqualStrings("run_context_compacted", schema.migrations[37].name);
    for ([_]usize{ 35, 37 }) |version| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temporary.dir);
        const state = try history.fixture(a);
        {
            const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]);
            defer old.destroy() catch unreachable;
            try insertAtVersion(a, old.capability(), state, version);
        }
        {
            const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
            defer db.destroy() catch unreachable;
            try std.testing.expectEqual(@as(u32, schema.migrations.len), db.schemaVersion());
            try expectSame(a, db.capability(), state);
            const upgraded = try history.load(a, db.capability());
            for (upgraded.tasks) |task| for (task.runs) |run| try std.testing.expect(!run.context_compacted);
            // The compactions the user asked for were kept all along.
            try std.testing.expect(upgraded.tasks[0].compacts.len != 0);

            var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
            defer repo.deinit();
            try repo.seed(state, .{});
            state.tasks[0].runs[0].context_compacted = true;
            {
                var tx = try repo.prepare(state, .{}, @splat(1));
                defer tx.deinit();
                try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
            }
            try expectSame(a, db.capability(), state);
            try std.testing.expect((try history.load(a, db.capability())).tasks[0].runs[0].context_compacted);
            for ([_][]const u8{
                "UPDATE runs SET context_compacted=2",
                "UPDATE runs SET context_compacted='yes'",
                "UPDATE runs SET context_compacted=NULL",
            }) |text| {
                const mutation: sql.Mutation = .{ .statement = .{ .sql = text } };
                try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{mutation}));
            }
        }
        // The version before refuses the store and leaves it as it is.
        try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]));
    }
}

test "Runs written by 0.3.11, at 0035, and at 0042 left no job behind, and new ones keep theirs" {
    try std.testing.expectEqualStrings("run_media_jobs", schema.migrations[42].name);
    for ([_]usize{ 35, 42 }) |version| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temporary.dir);
        const state = try history.fixture(a);
        {
            const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]);
            defer old.destroy() catch unreachable;
            try insertAtVersion(a, old.capability(), state, version);
        }
        const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer db.destroy() catch unreachable;
        try expectSame(a, db.capability(), state);
        for ((try history.load(a, db.capability())).tasks) |task| for (task.runs) |run| try std.testing.expectEqual(@as(usize, 0), run.media_jobs.len);

        var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
        defer repo.deinit();
        try repo.seed(state, .{});
        const jobs = [_]history.wire.MediaJobWire{
            .{ .kind = "video", .id = "vid_1", .submitted_at_unix_ms = 1_800_000_000_000, .lost = false },
            .{ .kind = "audio", .id = "aud-2", .submitted_at_unix_ms = 1_800_000_001_000, .lost = true },
        };
        for ([_][]const history.wire.MediaJobWire{ &jobs, jobs[1..], &.{} }) |kept| {
            state.tasks[0].runs[0].media_jobs = kept;
            var tx = try repo.prepare(state, .{}, @splat(1));
            defer tx.deinit();
            try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
            try expectSame(a, db.capability(), state);
            const loaded = (try history.load(a, db.capability())).tasks[0].runs[0].media_jobs;
            try std.testing.expectEqualDeep(kept, loaded);
        }
        // What cannot name a job is not history.
        for ([_]history.wire.MediaJobWire{
            .{ .kind = "image", .id = "vid_1", .submitted_at_unix_ms = 1, .lost = false },
            .{ .kind = "video", .id = "", .submitted_at_unix_ms = 1, .lost = false },
            .{ .kind = "video", .id = "vid/1", .submitted_at_unix_ms = 1, .lost = false },
        }) |job| {
            state.tasks[0].runs[0].media_jobs = &.{job};
            try std.testing.expect(try history.wire.validateCandidate(a, &state, history.limits) != null);
        }
        state.tasks[0].runs[0].media_jobs = &.{ jobs[0], jobs[0] };
        try std.testing.expect(try history.wire.validateCandidate(a, &state, history.limits) != null);
    }
}

fn countWhere(database: sql.Database, text: []const u8) !?i64 {
    var count: Count = .{};
    try std.testing.expectEqual(sql.QueryOutcome.ok, database.query(text, &.{}, count.receiver()));
    return count.value;
}

test "a Task written at 0038, or by 0.3.11, has no effort yet, and one written since keeps its own" {
    try std.testing.expectEqualStrings("task_reasoning_effort", schema.migrations[38].name);
    for ([_]usize{ 35, 38 }) |version| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temporary.dir);
        const state = try history.fixture(a);
        {
            const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]);
            defer old.destroy() catch unreachable;
            try insertAtVersion(a, old.capability(), state, version);
        }
        {
            const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
            defer db.destroy() catch unreachable;
            try expectSame(a, db.capability(), state);
            try std.testing.expect((try history.load(a, db.capability())).tasks[0].reasoning_effort == null);

            var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
            defer repo.deinit();
            try repo.seed(state, .{});
            for ([_][]const u8{ "unset", "minimal", "low", "medium", "high", "xhigh", "max" }) |name| {
                state.tasks[0].reasoning_effort = name;
                var tx = try repo.prepare(state, .{}, @splat(1));
                defer tx.deinit();
                try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
                try expectSame(a, db.capability(), state);
            }
        }
        // The version before refuses the store and leaves it as it is.
        try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]));
    }
}

/// Trial builds had the migration that is 0042 now in the place of 0038, later
/// of 0039, and then of 0041, and the one that is 0044 now in that of 0043.
fn trialMigrations(comptime version: usize) ![version]sql.Migration {
    var trial = schema.migrations[if (version == 43) 43 else 41];
    try std.testing.expectEqualStrings(if (version == 43) "task_title_by_user" else "task_shared_session", trial.name);
    trial.version = version;
    return schema.migrations[0 .. version - 1].* ++ [_]sql.Migration{trial};
}

test "a history whose 0038, 0039 or 0041 is the one trial builds had for sharing is refused, and nothing of it changes" {
    inline for (.{ 38, 39, 41 }) |version| try expectTrialRefused(version);
}

test "a history whose 0043 is the one trial builds had for who gave a title is refused, and nothing of it changes" {
    try expectTrialRefused(43);
}

fn expectTrialRefused(comptime version: usize) !void {
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    const theirs = try trialMigrations(version);
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0 .. version - 1]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, version - 1);
    }
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, &theirs);
        defer old.destroy() catch unreachable;
        try std.testing.expectEqual(@as(u32, version), old.schemaVersion());
        try std.testing.expectEqual(@as(?i64, 0), try countWhere(old.capability(), "SELECT COUNT(*) FROM tasks WHERE share_state<>'none'"));
    }
    const before = try filesIn(a, temporary.dir);
    try std.testing.expect(before.len != 0);
    for (0..2) |_| {
        try std.testing.expectError(error.MigrationMismatch, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations));
        try std.testing.expectEqualDeep(before, try filesIn(a, temporary.dir));
    }
}

test "such a history from a build that crashed is refused too, and loses nothing its log alone still has" {
    inline for (.{ 38, 39, 41 }) |version| try expectCrashedTrialRefused(version);
}

fn expectCrashedTrialRefused(comptime version: usize) !void {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const theirs = try trialMigrations(version);
    const state = try history.fixture(a);
    const last = "written right before the crash";
    const has_last = "SELECT COUNT(*) FROM tasks WHERE title=X'" ++ comptime std.fmt.bytesToHex(last, .lower) ++ "'";
    const rows = "SELECT (SELECT COUNT(*) FROM tasks)*1000000+(SELECT COUNT(*) FROM runs)";
    {
        const path = try temporaryPath(a, temporary.dir);
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0 .. version - 1]);
        {
            defer old.destroy() catch unreachable;
            try insertAtVersion(a, old.capability(), state, version - 1);
        }
        const upgraded = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, &theirs);
        try upgraded.destroy();
    }
    // The files as they are while the database is open: what a crash leaves.
    try temporary.dir.createDirPath(std.testing.io, "crashed");
    var crashed = try temporary.dir.openDir(std.testing.io, "crashed", .{ .iterate = true });
    defer crashed.close(std.testing.io);
    const kept = kept: {
        const open = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = try temporaryPath(a, temporary.dir) }, &theirs);
        defer open.destroy() catch unreachable;
        const renamed: sql.Mutation = .{
            .statement = .{ .sql = "UPDATE tasks SET title=? WHERE id=(SELECT MIN(id) FROM tasks)", .params = &.{.{ .blob = last }} },
            .expected_changes = .{ .exactly = 1 },
        };
        try std.testing.expectEqual(sql.MutationOutcome.committed, open.capability().mutate(&.{renamed}));
        for ([_][]const u8{ "history.db", "history.db-wal" }) |name| try crashed.writeFile(std.testing.io, .{
            .sub_path = name,
            .data = try temporary.dir.readFileAlloc(std.testing.io, name, a, .limited(64 * 1024 * 1024)),
        });
        break :kept (try countWhere(open.capability(), rows)).?;
    };
    const left = try filesIn(a, crashed);
    try std.testing.expectEqual(2, left.len);
    try std.testing.expectEqualStrings("history.db", left[0].name);
    try std.testing.expect(std.mem.indexOf(u8, left[0].bytes, last) == null);
    try std.testing.expect(std.mem.indexOf(u8, left[1].bytes, last) != null);

    const path = try temporaryPath(a, crashed);
    for (0..2) |_| try std.testing.expectError(error.MigrationMismatch, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations));
    // SQLite may have moved the log into the database, so bytes differ. The
    // build that wrote it still finds everything, and no migration but its own.
    const again = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, &theirs);
    defer again.destroy() catch unreachable;
    try std.testing.expectEqual(@as(u32, version), again.schemaVersion());
    try std.testing.expectEqual(@as(?i64, 1), try countWhere(again.capability(), has_last));
    try std.testing.expectEqual(@as(?i64, kept), try countWhere(again.capability(), rows));
}

const File = struct { name: []const u8, bytes: []const u8 };

/// Every file of a directory with all it holds, by name.
fn filesIn(allocator: std.mem.Allocator, dir: std.Io.Dir) ![]const File {
    var files: std.ArrayList(File) = .empty;
    var entries = dir.iterate();
    while (try entries.next(std.testing.io)) |entry| try files.append(allocator, .{
        .name = try allocator.dupe(u8, entry.name),
        .bytes = try dir.readFileAlloc(std.testing.io, entry.name, allocator, .limited(64 * 1024 * 1024)),
    });
    std.mem.sort(File, files.items, {}, struct {
        fn less(_: void, one: File, other: File) bool {
            return std.mem.lessThan(u8, one.name, other.name);
        }
    }.less);
    return files.items;
}

test "a history from before sharing upgrades with nothing shared, and a binding round trips whole and with one Task" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try temporaryPath(a, temporary.dir);
    const state = try history.fixture(a);
    try std.testing.expectEqualStrings("task_shared_session", schema.migrations[41].name);
    {
        const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..41]);
        defer old.destroy() catch unreachable;
        try insertAtVersion(a, old.capability(), state, 41);
    }
    const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
    defer db.destroy() catch unreachable;
    try expectSame(a, db.capability(), state);
    {
        const upgraded = try history.load(a, db.capability());
        for (upgraded.tasks) |task| {
            try std.testing.expectEqualStrings("none", task.share_state);
            try std.testing.expect(task.shared == null and task.foreign_segments.len == 0);
            // Neither in the shared copy nor waiting to be saved there.
            try std.testing.expect(task.runs.len != 0);
            for (task.runs) |run| {
                try std.testing.expectEqualStrings("unknown", run.shared_copy);
                try std.testing.expect(!std.meta.stringToEnum(history.wire.RunCopy, run.shared_copy).?.awaitsSave());
            }
        }
    }

    var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
    defer repo.deinit();
    try repo.seed(state, .{});
    const task = &state.tasks[0];
    const id = "0123456789abcdef01234567";
    const saved: history.wire.SharedSessionWire = .{ .session_id = id, .origin = "metawork", .root = "/home/person (work)/.metask/sessions" };
    var published = saved;
    published.published = true;
    published.synced = .{ .title = "", .archived = false };
    published.own = .{ .content_id = "120:ab:cd", .count = std.math.maxInt(u64) };
    var deleting = published;
    deleting.deleting = true;
    deleting.origin = "metacodes";
    deleting.synced = .{ .title = "renamed", .archived = true };
    deleting.own.?.tail_digest = "ab" ** 32;
    // Saved before the session is made, confirmed, on its way out, and given
    // up with what others wrote still in its place.
    for ([_]struct { []const u8, ?history.wire.SharedSessionWire, []const u8, usize }{
        .{ "shared", saved, "unknown", 0 },
        .{ "shared", published, "saved", 0 },
        .{ "shared", published, "unsaved", 0 },
        .{ "shared", deleting, "left_out", 2 },
        .{ "detached_copy", null, "rewound", 1 },
        .{ "none", null, "unknown", 0 },
    }) |case| {
        var segments = [_]history.wire.ForeignSegmentWire{
            .{ .after_run_id = null, .first_message = 0, .last_message = 3, .kind = "metacodes" },
            .{ .after_run_id = task.runs[0].id, .first_message = 6, .last_message = std.math.maxInt(u64), .kind = "interrupted_run" },
        };
        task.share_state, task.shared, task.runs[0].shared_copy, const count = case;
        task.foreign_segments = segments[0..count];
        // What its checkpoint says itself, while there is a shared copy and after.
        task.checkpoint.?.session.told = if (count == 0) null else .{ .last_run_id = 0, .last_compact_id = std.math.maxInt(u64) };
        var tx = try repo.prepare(state, .{}, @splat(1));
        defer tx.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
        try expectSame(a, db.capability(), state);
    }
    // An older build cannot open the store any more.
    try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..41]));

    const bound = "UPDATE tasks SET share_state='shared',shared_session_id='" ++ id ++ "',share_origin='metawork',share_root=X'2F72',share_published=0,share_deleting=0";
    for ([_][]const u8{
        "UPDATE tasks SET share_state='other'",
        "UPDATE tasks SET share_state='shared'",
        "UPDATE tasks SET shared_session_id='" ++ id ++ "'",
        "UPDATE tasks SET synced_title=X'',synced_archived=0",
        "UPDATE tasks SET own_content_id='none',own_count=X'0000000000000000'",
        bound ++ ",shared_session_id='0123456789ABCDEF01234567'",
        bound ++ ",share_root=X''",
        bound ++ ",share_root=NULL",
        bound ++ ",share_published=NULL",
        bound ++ ",synced_archived=1",
        bound ++ ",own_count=X'0000000000000001'",
        bound ++ ",own_content_id='none',own_count=1",
        "UPDATE tasks SET checkpoint_told_run_id=X'0000000000000000'",
        "UPDATE tasks SET checkpoint_told_run_id=0,checkpoint_told_compact_id=X'0000000000000000'",
        "UPDATE tasks SET checkpoint_told_run_id=X'00',checkpoint_told_compact_id=X'0000000000000000'",
        "UPDATE runs SET shared_copy='kept'",
        "UPDATE runs SET shared_copy=NULL",
        "INSERT INTO task_foreign_segments VALUES((SELECT MIN(id) FROM tasks),0,NULL,X'0000000000000002',X'0000000000000001','other')",
        "INSERT INTO task_foreign_segments VALUES((SELECT MIN(id) FROM tasks),0,NULL,X'0000000000000001',X'0000000000000001','mine')",
    }) |text| {
        errdefer std.debug.print("accepted: {s}\n", .{text});
        const mutation: sql.Mutation = .{ .statement = .{ .sql = text } };
        try std.testing.expectEqual(sql.MutationOutcome.constraint, db.capability().mutate(&.{mutation}));
    }
    const whole: sql.Mutation = .{ .statement = .{ .sql = bound } };
    try std.testing.expectEqual(sql.MutationOutcome.committed, db.capability().mutate(&.{whole}));
}

test "a Task written by 0.3.11, by main at 0040 or 0041, or at 0042 or 0043 does not say who gave its title, and one written since does" {
    try std.testing.expectEqualStrings("task_title_by_user", schema.migrations[43].name);
    for ([_]usize{ 35, 40, 41, 42, 43 }) |version| {
        errdefer std.debug.print("written at {d}\n", .{version});
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temporary.dir);
        const state = try history.fixture(a);
        const task = &state.tasks[0];
        // Tasks are shared from 0042 on: what they share stays as it is.
        if (version >= 42) {
            task.share_state = "shared";
            task.shared = .{ .session_id = "0123456789abcdef01234567", .origin = "metawork", .root = "/shared", .published = true, .synced = .{ .title = "agreed", .archived = false }, .own = .{ .content_id = "120:ab:cd", .count = 2 } };
        }
        // And from 0043 on a Run keeps the jobs it left behind.
        const jobs: []const history.wire.MediaJobWire = if (version >= 43) &.{
            .{ .kind = "video", .id = "vid_1", .submitted_at_unix_ms = 1_800_000_000_000, .lost = false },
            .{ .kind = "audio", .id = "aud-2", .submitted_at_unix_ms = 1_800_000_001_000, .lost = true },
        } else &.{};
        task.runs[0].media_jobs = jobs;
        {
            const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]);
            defer old.destroy() catch unreachable;
            try insertAtVersion(a, old.capability(), state, version);
        }
        {
            const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
            defer db.destroy() catch unreachable;
            try std.testing.expectEqual(@as(u32, schema.migrations.len), db.schemaVersion());
            // Nothing else changed, and nobody is said to have given a title.
            try expectSame(a, db.capability(), state);
            const upgraded = (try history.load(a, db.capability())).tasks;
            for (upgraded) |one| try std.testing.expectEqual(null, one.title_by_user);
            try std.testing.expectEqualDeep(task.shared, upgraded[0].shared);
            try std.testing.expectEqualDeep(jobs, upgraded[0].runs[0].media_jobs);
            try std.testing.expectEqual(@as(?i64, 0), try countWhere(db.capability(), "SELECT COUNT(*) FROM tasks WHERE title_by_user IS NOT NULL"));

            var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
            defer repo.deinit();
            try repo.seed(state, .{});
            for ([_]?bool{ true, false, null }) |by_user| {
                task.title_by_user = by_user;
                var tx = try repo.prepare(state, .{}, @splat(1));
                defer tx.deinit();
                try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
                try expectSame(a, db.capability(), state);
                try std.testing.expectEqual(by_user, (try history.load(a, db.capability())).tasks[0].title_by_user);
            }
        }
        // The version before refuses the store and leaves it as it is.
        try std.testing.expectError(error.VersionUnknown, sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]));
    }
}

test "a store from before separate Tasks opens as it was, and keeps who started one from then on" {
    for ([_]usize{ 35, 45 }) |version| {
        errdefer std.debug.print("written at {d}\n", .{version});
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try temporaryPath(a, temporary.dir);
        const state = try history.fixture(a);
        {
            const old = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations[0..version]);
            defer old.destroy() catch unreachable;
            try insertAtVersion(a, old.capability(), state, version);
        }
        {
            const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
            defer db.destroy() catch unreachable;
            // Nothing changed, and nobody is said to have started a Task.
            try expectSame(a, db.capability(), state);
            try std.testing.expectEqual(@as(?i64, 0), try countWhere(db.capability(), "SELECT COUNT(*) FROM tasks WHERE started_by_json IS NOT NULL"));
            var repo = schema.repository.Repository.init(std.testing.allocator, db.capability(), history.limits, digest_key);
            defer repo.deinit();
            try repo.seed(state, .{});
            state.tasks[0].started_by = .{ .task_id = state.tasks[0].id + 1, .run_id = 3 };
            var tx = try repo.prepare(state, .{}, @splat(1));
            defer tx.deinit();
            try std.testing.expectEqual(sql.MutationOutcome.committed, repo.commit(&tx));
        }
        const db = try sqlite.Database.create(std.testing.io, std.testing.allocator, .{ .file = path }, schema.migrations);
        defer db.destroy() catch unreachable;
        try expectSame(a, db.capability(), state);
        try std.testing.expectEqual(3, (try history.load(a, db.capability())).tasks[0].started_by.?.run_id);
    }
}

test "history refuses a binding that is not one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const buffer = try a.alloc(u8, history.wire.max_store_bytes);
    const good: history.wire.SharedSessionWire = .{ .session_id = "0123456789abcdef01234567", .origin = "metawork", .root = "/r", .own = .{ .content_id = "none", .count = 0 } };
    const Change = enum { none, state, missing, extra, id, origin, root, content_id, digest, copy, segment_order, segment_kind };
    for (std.enums.values(Change)) |change| {
        errdefer std.debug.print("change: {t}\n", .{change});
        const state = try history.fixture(a);
        const task = &state.tasks[0];
        task.share_state = "shared";
        task.shared = good;
        var segments = [_]history.wire.ForeignSegmentWire{
            .{ .first_message = 0, .last_message = 1, .kind = "metacodes" },
            .{ .first_message = 2, .last_message = 3, .kind = "other" },
        };
        task.foreign_segments = &segments;
        switch (change) {
            .none => {},
            .state => task.share_state = "sharing",
            .missing => task.shared = null,
            .extra => task.share_state = "detached_copy",
            .id => task.shared.?.session_id = "../3456789abcdef01234567",
            .origin => task.shared.?.origin = "someone",
            .root => task.shared.?.root = "",
            .content_id => task.shared.?.own.?.content_id = "a b",
            .digest => task.shared.?.own.?.tail_digest = "AB" ** 32,
            .copy => task.runs[0].shared_copy = "kept",
            .segment_order => segments[1].first_message = 1,
            .segment_kind => segments[1].kind = "mine",
        }
        if (change == .none)
            _ = try history.wire.encode(buffer, state, history.limits)
        else
            try std.testing.expectError(error.TaskStoreEncodeFailed, history.wire.encode(buffer, state, history.limits));
    }
}
