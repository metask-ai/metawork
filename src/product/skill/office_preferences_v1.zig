//! Transition, registered as Office Skill 偏好合并 in
//! docs/transition-compatibility.md: when skill-enablement.json still has
//! schema 1, carries what it says about the three built-in Office Skills
//! (`docx`, `pptx`, `xlsx`) over to the one built-in `office` Skill that
//! replaced them. Releases 0.2.4 up to the one before <O> wrote schema 1;
//! <O> writes schema 2 at the store's next commit.
//! Remove when: 待定, suggested two public releases after <O>.
//! Upgrading after removal: install a release from <O> up to the removal and
//! open it once. A schema 1 store read after removal is undecodable: it loses
//! all its Skill preferences and the store starts empty.
//! Remove together: this file, its use in `decode` and the schema 1
//! acceptance in src/product/skill/enablement.zig, the guard in
//! scripts/architecture-boundaries.test.mjs, and the entry in
//! docs/transition-compatibility.md.
//!
//! A denial is kept: any former Skill disabled disables `office`. A grant is
//! kept only when it covered all three: a Workspace enables `office` only if
//! it explicitly enabled `docx`, `pptx` and `xlsx`. The former keys are
//! dropped either way, so a later Skill of the same name inherits nothing.

const std = @import("std");

/// The schema whose stores are carried over.
pub const schema: u8 = 1;

const former_keys = [_][]const u8{ "docx", "pptx", "xlsx" };
const combined_key = "office";

const Rule = enum {
    /// Any former key stands for the combined one: a denial.
    any,
    /// Only all of them do: a grant.
    all,
};

/// Rewrites a strictly decoded schema 1 store's Office keys in place. Only
/// the store's key lists change; revisions and Workspaces stay as decoded.
pub fn carryOver(allocator: std.mem.Allocator, store: anytype) std.mem.Allocator.Error!void {
    _ = try fold(allocator, &store.user.disabled_skill_policy_keys, .any);
    for (store.policies.items) |*policy| {
        const disabled = try fold(allocator, &policy.disabled_override_skill_policy_keys, .any);
        const enabled = try fold(allocator, &policy.enabled_override_skill_policy_keys, .all);
        // A Workspace that denied one former Skill and granted others ends up
        // denying the combined one.
        if (disabled and enabled) _ = remove(allocator, &policy.enabled_override_skill_policy_keys, combined_key);
    }
}

/// Drops the former keys from `keys`; returns whether the combined key is
/// in the list afterwards.
fn fold(allocator: std.mem.Allocator, keys: *std.ArrayList([]u8), rule: Rule) std.mem.Allocator.Error!bool {
    var found: usize = 0;
    for (former_keys) |former| {
        if (remove(allocator, keys, former)) found += 1;
    }
    if (find(keys.items, combined_key) != null) return true;
    const carried = switch (rule) {
        .any => found != 0,
        .all => found == former_keys.len,
    };
    if (!carried) return false;
    try keys.ensureUnusedCapacity(allocator, 1);
    keys.appendAssumeCapacity(try allocator.dupe(u8, combined_key));
    std.mem.sort([]u8, keys.items, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    return true;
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

test "schema 1 Office preferences carry over to the combined Skill and survive a cold reload" {
    var store = try decodeAndReload(
        \\{"schema":1,"last_revision":4,"user":{"policy_revision":2,"disabled_skill_policy_keys":["docx","review"]},"workspaces":[
        \\{"workspace_id":7,"policy_revision":3,"enabled_override_skill_policy_keys":["xlsx"],"disabled_override_skill_policy_keys":["pptx"]},
        \\{"workspace_id":8,"policy_revision":4,"enabled_override_skill_policy_keys":["docx","pptx","xlsx"],"disabled_override_skill_policy_keys":[]},
        \\{"workspace_id":9,"policy_revision":1,"enabled_override_skill_policy_keys":["docx","xlsx","review"],"disabled_override_skill_policy_keys":[]},
        \\{"workspace_id":10,"policy_revision":1,"enabled_override_skill_policy_keys":[],"disabled_override_skill_policy_keys":[]}]}
    );
    defer store.deinit();
    try testing.expectEqual(@as(u64, 4), store.last_revision);
    try testing.expect(!store.isUserEnabled(combined_key));
    try testing.expect(!store.isUserEnabled("review"));
    try testing.expectEqual(enablement.OverrideState.disabled, store.workspaceOverride(workspace(7), combined_key));
    try testing.expectEqual(enablement.OverrideState.enabled, store.workspaceOverride(workspace(8), combined_key));
    // Two of three granted is not a grant for all of them.
    try testing.expectEqual(enablement.OverrideState.inherit, store.workspaceOverride(workspace(9), combined_key));
    try testing.expectEqual(enablement.OverrideState.enabled, store.workspaceOverride(workspace(9), "review"));
    try testing.expectEqual(enablement.OverrideState.inherit, store.workspaceOverride(workspace(10), combined_key));
    for (former_keys) |former| {
        try testing.expect(store.isUserEnabled(former));
        try testing.expectEqual(enablement.OverrideState.inherit, store.workspaceOverride(workspace(8), former));
    }
}

test "schema 1 store without Office preferences keeps everything else" {
    var store = try decodeAndReload(
        \\{"schema":1,"last_revision":1,"user":{"policy_revision":1,"disabled_skill_policy_keys":[]},"workspaces":[]}
    );
    defer store.deinit();
    try testing.expect(store.isUserEnabled(combined_key));
    try testing.expectEqual(@as(usize, 0), store.user.disabled_skill_policy_keys.items.len);
}

test "an existing combined key wins and a denial overrules a grant" {
    var store = try decodeAndReload(
        \\{"schema":1,"last_revision":2,"user":{"policy_revision":1,"disabled_skill_policy_keys":["office"]},"workspaces":[
        \\{"workspace_id":3,"policy_revision":2,"enabled_override_skill_policy_keys":["office"],"disabled_override_skill_policy_keys":["xlsx"]},
        \\{"workspace_id":4,"policy_revision":2,"enabled_override_skill_policy_keys":["docx","pptx","xlsx"],"disabled_override_skill_policy_keys":["office"]}]}
    );
    defer store.deinit();
    try testing.expect(!store.isUserEnabled(combined_key));
    try testing.expectEqual(enablement.OverrideState.disabled, store.workspaceOverride(workspace(3), combined_key));
    try testing.expectEqual(enablement.OverrideState.disabled, store.workspaceOverride(workspace(4), combined_key));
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
