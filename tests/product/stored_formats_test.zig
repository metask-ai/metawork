//! Every configuration format a release has written, and every format of the
//! Composer's drafts, as the files that release left on disk
//! (docs/data-storage.md, "改格式"). Each one is read by the current code,
//! saved, opened and saved again, and must still say everything it said.
//!
//! A sample is named after its file and format version, and never changes: a
//! new format, or a field a release adds to one, comes with a new sample. In
//! a sample every field a user can set differs from its default, so one that
//! is lost on the way shows.

const std = @import("std");
const builtin = @import("builtin");
const settings = @import("app_settings");
const web_sites = @import("app_web_site_registry");
const memory = @import("metawork_product_memory").format;
const providers = @import("product_models_providers");
const models = @import("product_models_runtime");
const mcp = @import("product_mcp_configuration");
const schedule = @import("product_schedule_persistence");
const enablement = @import("product_skill_enablement");
const management = @import("product_skill_management");
const workspace = @import("product_workspace_configuration");
const drafts = @import("metawork_product_drafts").format;

const Allocator = std.mem.Allocator;

test "released settings are kept" {
    const save = struct {
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            return settings.encode(arena, try settings.decode(arena, bytes));
        }
    }.save;
    try expectKept("settings-1.json", save, &.{});
    // And whether new Tasks are shared.
    try expectKept("settings-share-new-tasks-1.json", save, &.{});
    // And which accounts started using knowledge spaces.
    try expectKept("settings-knowledge-accounts-1.json", save, &.{});
}

test "the released memory switch is kept" {
    try expectKept("memory-settings-1.json", struct {
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            return memory.encodeSettings(arena, (try memory.decodeSettings(arena, bytes)).enabled);
        }
    }.save, &.{});
}

test "released custom models are kept" {
    try expectKept("models-3.json", struct {
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            const registry = try providers.decode(arena, bytes);
            return providers.encodeAlloc(arena, &registry);
        }
    }.save, &.{});
}

test "released reasoning efforts are kept" {
    try expectKept("reasoning-efforts-1.json", struct {
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            return models.encodeReasoningEfforts(arena, (try models.decodeReasoningEfforts(arena, bytes)).items);
        }
    }.save, &.{});
}

test "released connectors are kept" {
    const save = struct {
        const limits: mcp.Limits = .{
            .max_servers = 64,
            .max_tools_per_server = 1024,
            .max_namespace_bytes = 24,
            .max_credential_locators = 4096,
            .max_runtime_secrets_per_server = 64,
            .max_runtime_secret_bytes_per_server = 64 * 1024,
        };
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            const registry = try mcp.decode(arena, bytes, limits);
            return mcp.encode(try arena.alloc(u8, mcp.max_store_bytes), registry.value, limits);
        }
    }.save;
    try expectKept("mcp-registry-4.json", save, &.{});
    // Schema 4 keeps no schema 3 installation record
    // (docs/transition-compatibility.md, "MCP 配置 schema 3 迁移").
    try expectKept("mcp-registry-3.json", save, &.{ "schema_version", "installation" });
    try expectKept("mcp-registry-2.json", save, &.{"schema_version"});
}

test "released scheduled tasks are kept" {
    const save = struct {
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            const store = try schedule.decode(arena, bytes, .{ .max_items = 8, .max_projection_bytes = 64 * 1024 });
            return schedule.encode(try arena.alloc(u8, schedule.max_store_bytes), &store);
        }
    }.save;
    try expectKept("scheduled-tasks-1.json", save, &.{});
    try expectKept("scheduled-tasks-effort-1.json", save, &.{});
}

test "released Skill switches are kept" {
    try expectKept("skill-enablement-1.json", struct {
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            const store = try enablement.decode(arena, bytes, .{ .max_policy_key_bytes = 512 });
            return enablement.encode(try arena.alloc(u8, enablement.max_store_bytes), &store);
        }
    }.save, &.{});
}

test "released Skill installations are kept" {
    try expectKept("skill-management-1.json", struct {
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            const inventory = try management.decode(arena, bytes, .{});
            return management.encode(try arena.alloc(u8, management.max_store_bytes), &inventory);
        }
    }.save, &.{});
}

test "the released automatic Workspace place is kept" {
    // An absolute path is one only on its own system.
    const system = if (builtin.os.tag == .windows) "windows" else "posix";
    try expectKept("automatic-workspace-root-1." ++ system ++ ".json", struct {
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            const configuration = try workspace.decode(arena, bytes);
            return workspace.encode(try arena.alloc(u8, workspace.max_store_bytes), &configuration);
        }
    }.save, &.{});
}

test "the released ports of local web sites are kept" {
    const save = struct {
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            const registry = try web_sites.Registry.decode(arena, .{ .first = 20000, .last = 29999 }, bytes);
            return registry.encode(arena);
        }
    }.save;
    // An absolute path is one only on its own system. 0.3.10 knew sites of
    // whole folders only.
    const system = if (builtin.os.tag == .windows) "windows" else "posix";
    try expectKept("web-sites-1." ++ system ++ ".json", save, &.{});
    try expectKept("web-sites-1-files." ++ system ++ ".json", save, &.{});
}

test "released drafts are kept" {
    // Schema 2 says what a draft quotes; a draft of schema 1 quotes nothing,
    // and a handoff's message is kept without the `> ` before its lines
    // (docs/transition-compatibility.md, "草稿 schema 1 的读取").
    const operation: drafts.OperationId = ("0123456789abcdef" ** 2).*;
    try expectKept("draft-task-1.json", saveDraft(.{ .task = 12 }), &.{"schema"});
    try expectKept("draft-task-skill-1.json", saveDraft(.{ .task = 12 }), &.{"schema"});
    try expectKept("draft-new-1.json", saveDraft(.{ .new = .{ .workspace = 3 } }), &.{"schema"});
    try expectKept("draft-new-handoff-1.json", saveDraft(.{ .new = .{ .handoff = operation } }), &.{ "schema", "original_message" });
    {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const kept = try drafts.decodeFile(arena_state.allocator(), .{ .new = .{ .handoff = operation } }, @embedFile("stored_formats/draft-new-handoff-1.json"));
        try std.testing.expectEqualStrings("Ana · #T-1\nhi", kept.new.original_message.?.text);
        try std.testing.expect(kept.new.original_message.?.included);
    }
    try expectKept("draft-handoff-1.json", saveDraft(.{ .handoff = operation }), &.{"schema"});
}

fn saveDraft(comptime slot: drafts.Slot) *const fn (Allocator, []const u8) anyerror![]const u8 {
    return struct {
        fn save(arena: Allocator, bytes: []const u8) ![]const u8 {
            return drafts.encodeFile(arena, try drafts.decodeFile(arena, slot, bytes));
        }
    }.save;
}

/// Reads `sample`, saves it, opens and saves that, and expects everything
/// the sample says in the result, except the values of the keys in `retired`,
/// which the current format leaves out or changes on purpose. The current
/// format may say more.
fn expectKept(
    comptime sample: []const u8,
    save: *const fn (Allocator, []const u8) anyerror![]const u8,
    retired: []const []const u8,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const released = @embedFile("stored_formats/" ++ sample);
    const reopened = try save(arena, try save(arena, released));
    const before = try std.json.parseFromSliceLeaky(std.json.Value, arena, released, .{});
    const after = try std.json.parseFromSliceLeaky(std.json.Value, arena, reopened, .{});
    if (try lost(arena, before, after, retired)) |path| {
        std.debug.print("{s}{s} is not kept:\n{s}\n", .{ sample, path, reopened });
        return error.ReleasedContentLost;
    }
}

/// Where `after` no longer says what `before` does, or null. An absent field
/// and a null one say the same.
fn lost(arena: Allocator, before: std.json.Value, after: std.json.Value, retired: []const []const u8) Allocator.Error!?[]const u8 {
    if (std.meta.activeTag(before) != std.meta.activeTag(after)) return "";
    switch (before) {
        .object => |object| for (object.keys(), object.values()) |key, value| {
            for (retired) |name| {
                if (std.mem.eql(u8, name, key)) break;
            } else if (try lost(arena, value, after.object.get(key) orelse .null, retired)) |path|
                return try std.fmt.allocPrint(arena, ".{s}{s}", .{ key, path });
        },
        .array => |array| {
            if (array.items.len != after.array.items.len) return "";
            for (array.items, after.array.items, 0..) |value, other, index| if (try lost(arena, value, other, retired)) |path|
                return try std.fmt.allocPrint(arena, "[{d}]{s}", .{ index, path });
        },
        .string => |text| if (!std.mem.eql(u8, text, after.string)) return "",
        .number_string => |text| if (!std.mem.eql(u8, text, after.number_string)) return "",
        .integer => |number| if (number != after.integer) return "",
        .float => |number| if (number != after.float) return "",
        .bool => |value| if (value != after.bool) return "",
        .null => {},
    }
    return null;
}
