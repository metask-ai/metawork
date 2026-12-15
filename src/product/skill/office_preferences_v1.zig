//! Transition, registered as Office Skill 偏好合并 in
//! docs/transition-compatibility.md: when skill-enablement.json still has
//! schema 1, carries what it says about the three built-in Office Skills
//! (`docx`, `pptx`, `xlsx`) over to the one built-in `office` Skill that
//! replaced them. Releases 0.2.4 up to the one before <O> wrote schema 1;
//! from <O> the Skill state writes the carried-over store back in schema 2
//! at startup (src/product/skill/state.zig), so each store is carried over
//! once. <O> is filled in when its release is cut; until then a guard keeps
//! app.zon at 0.3.8, the release main carried when this landed.
//! Remove when: 待定, suggested two public releases after <O>.
//! Upgrading after removal: install a release from <O> up to the removal and
//! open it once. A schema 1 store read after removal is undecodable: it loses
//! all its Skill preferences and the store starts empty.
//! Remove together: this file, its use in `decode` and the schema 1
//! acceptance in src/product/skill/enablement.zig, the guards in
//! scripts/architecture-boundaries.test.mjs, and the entry in
//! docs/transition-compatibility.md. The write-back in state.zig stays: it
//! knows nothing of schema 1.
//!
//! What carries over is the effect, not the spelling. In each scope `office`
//! is enabled exactly when `docx`, `pptx` and `xlsx` were all in effect
//! there: the user's own state, and in a Workspace its override where it had
//! one and the user's state where it did not. A Workspace keeps an override
//! only where its result differs from the user's. A scope that already names
//! `office` keeps it. The former keys are dropped either way, so a later
//! Skill of the same name inherits nothing.

const std = @import("std");

/// The schema whose stores are carried over.
pub const schema: u8 = 1;

const former_keys = [_][]const u8{ "docx", "pptx", "xlsx" };
const combined_key = "office";

/// Rewrites a strictly decoded schema 1 store's Office keys in place. Only
/// the store's key lists change; revisions and Workspaces stay as decoded.
pub fn carryOver(allocator: std.mem.Allocator, store: anytype) std.mem.Allocator.Error!void {
    const user_keys = &store.user.disabled_skill_policy_keys;
    // The user-level state of each former Skill, before its key goes.
    var user_former: [former_keys.len]bool = undefined;
    for (former_keys, &user_former) |former, *enabled| enabled.* = find(user_keys.items, former) == null;
    const user_office = if (find(user_keys.items, combined_key) != null) false else all(user_former);

    for (store.policies.items) |*policy| {
        const enabled = &policy.enabled_override_skill_policy_keys;
        const disabled = &policy.disabled_override_skill_policy_keys;
        const named = find(enabled.items, combined_key) != null or find(disabled.items, combined_key) != null;
        var in_effect: [former_keys.len]bool = undefined;
        for (former_keys, user_former, &in_effect) |former, inherited, *effect|
            effect.* = if (find(enabled.items, former) != null) true else if (find(disabled.items, former) != null) false else inherited;
        dropFormer(allocator, enabled);
        dropFormer(allocator, disabled);
        if (named) continue;
        const office = all(in_effect);
        if (office != user_office) try add(allocator, if (office) enabled else disabled, combined_key);
    }

    dropFormer(allocator, user_keys);
    if (!user_office and find(user_keys.items, combined_key) == null) try add(allocator, user_keys, combined_key);
}

fn all(values: [former_keys.len]bool) bool {
    for (values) |value| if (!value) return false;
    return true;
}

fn dropFormer(allocator: std.mem.Allocator, keys: *std.ArrayList([]u8)) void {
    for (former_keys) |former| _ = remove(allocator, keys, former);
}

fn add(allocator: std.mem.Allocator, keys: *std.ArrayList([]u8), key: []const u8) std.mem.Allocator.Error!void {
    try keys.ensureUnusedCapacity(allocator, 1);
    keys.appendAssumeCapacity(try allocator.dupe(u8, key));
    std.mem.sort([]u8, keys.items, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
}

fn find(items: []const []u8, key: []const u8) ?usize {
    for (items, 0..) |item, index|
        if (std.mem.eql(u8, item, key)) return index;
    return null;
}

fn remove(allocator: std.mem.Allocator, keys: *std.ArrayList([]u8), key: []const u8) bool {
    const index = find(keys.items, key) orelse return false;
    allocator.free(keys.items[index]);
    _ = keys.orderedRemove(index);
    return true;
}

const testing = std.testing;
const enablement = @import("enablement.zig");
const test_limits: enablement.Limits = .{ .max_policy_key_bytes = 64 };

fn decodeAndReload(input: []const u8) !enablement.Store {
    var first = try enablement.decode(testing.allocator, input, test_limits);
    defer first.deinit();
    var output: [enablement.max_store_bytes]u8 = undefined;
    const encoded = try enablement.encode(&output, &first);
    try testing.expect(std.mem.indexOf(u8, encoded, "\"schema\":2") != null);
    for (former_keys) |former| {
        var quoted: [16]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, encoded, try std.fmt.bufPrint(&quoted, "\"{s}\"", .{former})) == null);
    }
    return enablement.decode(testing.allocator, encoded, test_limits);
}

fn workspace(id: u64) enablement.WorkspaceIdentity {
    return .{ .workspace_id = id, .workspace_epoch = 1 };
}

test "office takes what was in effect for all three former Skills in each scope" {
    var store = try decodeAndReload(
        \\{"schema":1,"last_revision":4,"user":{"policy_revision":2,"disabled_skill_policy_keys":["docx","review"]},"workspaces":[
        \\{"workspace_id":7,"policy_revision":3,"enabled_override_skill_policy_keys":["xlsx"],"disabled_override_skill_policy_keys":["pptx"]},
        \\{"workspace_id":8,"policy_revision":4,"enabled_override_skill_policy_keys":["docx","pptx","xlsx"],"disabled_override_skill_policy_keys":[]},
        \\{"workspace_id":9,"policy_revision":1,"enabled_override_skill_policy_keys":["docx","review"],"disabled_override_skill_policy_keys":[]},
        \\{"workspace_id":10,"policy_revision":1,"enabled_override_skill_policy_keys":[],"disabled_override_skill_policy_keys":[]}]}
    );
    defer store.deinit();
    try testing.expectEqual(@as(u64, 4), store.last_revision);
    // The user disabled docx, so office is off for the user.
    try testing.expect(!store.isUserEnabled(combined_key));
    try testing.expect(!store.isUserEnabled("review"));
    // Off here as for the user: no override.
    try testing.expectEqual(enablement.OverrideState.inherit, store.workspaceOverride(workspace(7), combined_key));
    try testing.expect(!store.isEnabled(workspace(7), combined_key));
    // The user disabled one; this Workspace enabled all three.
    try testing.expectEqual(enablement.OverrideState.enabled, store.workspaceOverride(workspace(8), combined_key));
    // Enabling only docx here was enough: pptx and xlsx were on for the user.
    try testing.expectEqual(enablement.OverrideState.enabled, store.workspaceOverride(workspace(9), combined_key));
    try testing.expectEqual(enablement.OverrideState.enabled, store.workspaceOverride(workspace(9), "review"));
    try testing.expectEqual(enablement.OverrideState.inherit, store.workspaceOverride(workspace(10), combined_key));
    try testing.expect(!store.isEnabled(workspace(10), combined_key));
    for (former_keys) |former| {
        try testing.expect(store.isUserEnabled(former));
        try testing.expectEqual(enablement.OverrideState.inherit, store.workspaceOverride(workspace(8), former));
    }
}

test "a Workspace that disabled one former Skill disables office where the user had all three" {
    var store = try decodeAndReload(
        \\{"schema":1,"last_revision":2,"user":{"policy_revision":1,"disabled_skill_policy_keys":[]},"workspaces":[
        \\{"workspace_id":5,"policy_revision":2,"enabled_override_skill_policy_keys":["docx"],"disabled_override_skill_policy_keys":["xlsx"]},
        \\{"workspace_id":6,"policy_revision":2,"enabled_override_skill_policy_keys":["docx","pptx"],"disabled_override_skill_policy_keys":[]}]}
    );
    defer store.deinit();
    try testing.expect(store.isUserEnabled(combined_key));
    try testing.expectEqual(@as(usize, 0), store.user.disabled_skill_policy_keys.items.len);
    try testing.expectEqual(enablement.OverrideState.disabled, store.workspaceOverride(workspace(5), combined_key));
    // On here as for the user: no override.
    try testing.expectEqual(enablement.OverrideState.inherit, store.workspaceOverride(workspace(6), combined_key));
    try testing.expect(store.isEnabled(workspace(6), combined_key));
}

test "schema 1 store without Office preferences keeps everything else" {
    var store = try decodeAndReload(
        \\{"schema":1,"last_revision":1,"user":{"policy_revision":1,"disabled_skill_policy_keys":[]},"workspaces":[]}
    );
    defer store.deinit();
    try testing.expect(store.isUserEnabled(combined_key));
    try testing.expectEqual(@as(usize, 0), store.user.disabled_skill_policy_keys.items.len);
}

test "a scope that already names office keeps it" {
    var store = try decodeAndReload(
        \\{"schema":1,"last_revision":2,"user":{"policy_revision":1,"disabled_skill_policy_keys":["office"]},"workspaces":[
        \\{"workspace_id":3,"policy_revision":2,"enabled_override_skill_policy_keys":["office"],"disabled_override_skill_policy_keys":["xlsx"]},
        \\{"workspace_id":4,"policy_revision":2,"enabled_override_skill_policy_keys":["docx","pptx","xlsx"],"disabled_override_skill_policy_keys":["office"]},
        \\{"workspace_id":11,"policy_revision":2,"enabled_override_skill_policy_keys":[],"disabled_override_skill_policy_keys":[]}]}
    );
    defer store.deinit();
    try testing.expect(!store.isUserEnabled(combined_key));
    try testing.expectEqual(enablement.OverrideState.enabled, store.workspaceOverride(workspace(3), combined_key));
    try testing.expectEqual(enablement.OverrideState.disabled, store.workspaceOverride(workspace(4), combined_key));
    // All three were on here and office is off for the user: an override.
    try testing.expectEqual(enablement.OverrideState.enabled, store.workspaceOverride(workspace(11), combined_key));
}

test "schema 1 is decoded as strictly as before" {
    inline for (.{
        // Duplicate key, overlap, revision out of order, unknown field.
        \\{"schema":1,"last_revision":1,"user":{"policy_revision":1,"disabled_skill_policy_keys":["docx","docx"]},"workspaces":[]}
        ,
        \\{"schema":1,"last_revision":1,"user":{"policy_revision":1,"disabled_skill_policy_keys":[]},"workspaces":[{"workspace_id":7,"policy_revision":1,"enabled_override_skill_policy_keys":["xlsx"],"disabled_override_skill_policy_keys":["xlsx"]}]}
        ,
        \\{"schema":1,"last_revision":1,"user":{"policy_revision":2,"disabled_skill_policy_keys":["pptx"]},"workspaces":[]}
        ,
        \\{"schema":1,"last_revision":1,"user":{"policy_revision":1,"disabled_skill_policy_keys":["pptx"],"extra":true},"workspaces":[]}
        ,
        \\{"schema":0,"last_revision":1,"user":{"policy_revision":1,"disabled_skill_policy_keys":["pptx"]},"workspaces":[]}
    }) |bytes| try testing.expectError(error.StoreCorrupt, enablement.decode(testing.allocator, bytes, test_limits));
}
