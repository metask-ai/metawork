//! Product ownership guards that are types (G1, G6, G7 of
//! docs/plans/product-owner-architecture.md §4.3). The guards that read
//! syntax trees are build_support/product_ownership.zig, run by
//! scripts/product-ownership.test.mjs.
//!
//! Each check is a comptime function that returns its violations instead of
//! failing compilation, so the synthetic violations below can assert it bites
//! without a harness that expects a compile error.

const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;

/// What a Control field is (G6, G8).
pub const Category = enum {
    /// A component Control owns, or a port Application hands it.
    component,
    /// An aggregate's handle.
    facade,
    /// An execution lane: an executor, its in-flight work, its shutdown flag.
    lane,
    /// A fact Control keeps because it spans aggregates (PA §1.3).
    cross_aggregate,
    /// What Control publishes: revision, views, snapshot, subscriptions.
    publication,
    /// An aggregate's own state held in Control. Goes to 0.
    aggregate_state,
    /// An aggregate's own policy held in Control. Goes to 0.
    aggregate_policy,
    /// A component's state spread over Control's fields instead of the
    /// component. Goes to 0.
    loose_component_state,

    fn misplaced(self: Category) bool {
        return switch (self) {
            .aggregate_state, .aggregate_policy, .loose_component_state => true,
            .component, .facade, .lane, .cross_aggregate, .publication => false,
        };
    }
};

pub const Field = struct {
    name: []const u8,
    /// `@typeName` of the field. A trailing `#` stands for the number Zig
    /// gives an anonymous struct.
    type_name: []const u8,
    category: Category,
};

/// Every field of the Control Runtime. A new field, a renamed one or one of
/// another type is not here until review registers it with its category.
const control_fields = [_]Field{
    .{ .name = "updates", .type_name = "update.Runtime", .category = .facade },
    .{ .name = "office_python", .type_name = "office_component.Runtime", .category = .facade },
    .{ .name = "office_python_started_ms", .type_name = "?u64", .category = .aggregate_state },
    .{ .name = "inbox", .type_name = "inbox.Runtime", .category = .facade },
    .{ .name = "run_clock", .type_name = "runtime.RunClock", .category = .component },
    .{ .name = "run_trace", .type_name = "execution.RunTrace", .category = .component },
    .{ .name = "allocator", .type_name = "mem.Allocator", .category = .component },
    .{ .name = "io", .type_name = "Io", .category = .component },
    .{ .name = "agent_runtime", .type_name = "*session.port.RuntimePort", .category = .component },
    .{ .name = "limits", .type_name = "runtime.Limits", .category = .component },
    .{ .name = "workspace", .type_name = "runtime.Runtime", .category = .facade },
    .{ .name = "attachments", .type_name = "attachment.Runtime", .category = .facade },
    .{ .name = "task_runtime", .type_name = "runtime.Runtime", .category = .facade },
    .{ .name = "log_sink", .type_name = "?contract.Sink", .category = .component },
    .{ .name = "task_persistence", .type_name = "persistence.Capability", .category = .component },
    .{ .name = "task_persistence_health", .type_name = "persistence.Health", .category = .loose_component_state },
    .{ .name = "drafts_port", .type_name = "?runtime.DraftsPort", .category = .component },
    .{ .name = "approval_syncing", .type_name = "bool", .category = .loose_component_state },
    .{ .name = "approval_history_dirty", .type_name = "bool", .category = .loose_component_state },
    .{ .name = "approval_history_unknown", .type_name = "?[32]u8", .category = .loose_component_state },
    .{ .name = "ordinary_history_unknown", .type_name = "?[32]u8", .category = .loose_component_state },
    .{ .name = "event_history_pending", .type_name = "bool", .category = .loose_component_state },
    .{ .name = "slow_history_commits", .type_name = "history_writer.SlowHistoryCommits", .category = .loose_component_state },
    .{ .name = "pending_handoff", .type_name = "?runtime.HandoffTransaction", .category = .loose_component_state },
    .{ .name = "checkpoint_store", .type_name = "?*checkpoint_store.FileStore", .category = .component },
    .{ .name = "checkpoint_store_health", .type_name = "atomic.Value(checkpoint_store.Health)", .category = .component },
    .{ .name = "schedule", .type_name = "runtime.Runtime", .category = .facade },
    .{ .name = "skill", .type_name = "runtime.Runtime", .category = .facade },
    .{ .name = "skill_readers", .type_name = "[2]?runtime.Runtime__struct_#", .category = .publication },
    .{ .name = "skill_reader_versions", .type_name = "[2]u64", .category = .publication },
    .{ .name = "change_notifier", .type_name = "runtime.ChangeNotifier", .category = .component },
    .{ .name = "run_notifier", .type_name = "runtime.RunNotifier", .category = .component },
    .{ .name = "unattended_wait_timer", .type_name = "runtime.UnattendedWaitTimer", .category = .component },
    .{ .name = "unattended_wait_armed_at", .type_name = "?u64", .category = .loose_component_state },
    .{ .name = "successor_due_tasks", .type_name = "array_list.Aligned(u64,null)", .category = .cross_aggregate },
    .{ .name = "schedule_dues", .type_name = "array_list.Aligned(runtime.Runtime.TaskDue,null)", .category = .cross_aggregate },
    .{ .name = "plan_dues", .type_name = "array_list.Aligned(runtime.PlanDue,null)", .category = .cross_aggregate },
    .{ .name = "executor", .type_name = "*executor.Executor", .category = .lane },
    .{ .name = "approval_executor", .type_name = "*executor.Executor", .category = .lane },
    .{ .name = "mcp_executor", .type_name = "?*executor.Executor", .category = .lane },
    .{ .name = "attachment_executor", .type_name = "*executor.Executor", .category = .lane },
    .{ .name = "attachment_lane", .type_name = "*staging.Lane", .category = .lane },
    .{ .name = "preview_executor", .type_name = "*executor.Executor", .category = .lane },
    .{ .name = "preview_lane", .type_name = "*file_preview.Lane", .category = .lane },
    .{ .name = "preview_media", .type_name = "[3]?runtime.Runtime__struct_#", .category = .lane },
    .{ .name = "file_change_store", .type_name = "?*file_change_store.FileStore", .category = .component },
    .{ .name = "file_change_executor", .type_name = "?*executor.Executor", .category = .lane },
    .{ .name = "file_change_lane", .type_name = "?*file_change_io.Lane", .category = .lane },
    .{ .name = "shutting_down", .type_name = "bool", .category = .cross_aggregate },
    .{ .name = "executor_shutdown", .type_name = "bool", .category = .lane },
    .{ .name = "attachment_executor_shutdown", .type_name = "bool", .category = .lane },
    .{ .name = "preview_executor_shutdown", .type_name = "bool", .category = .lane },
    .{ .name = "file_change_executor_shutdown", .type_name = "bool", .category = .lane },
    .{ .name = "projection_bytes", .type_name = "usize", .category = .publication },
    .{ .name = "catalog_projection_bytes", .type_name = "usize", .category = .publication },
    .{ .name = "revision", .type_name = "u64", .category = .publication },
    .{ .name = "projection_security_epoch", .type_name = "u64", .category = .cross_aggregate },
    .{ .name = "encoded_views", .type_name = "view_cache.Cache", .category = .publication },
    .{ .name = "snapshot", .type_name = "view_read.Read", .category = .publication },
    .{ .name = "assembling_snapshot", .type_name = "bool", .category = .publication },
    .{ .name = "projection_history_epoch", .type_name = "u64", .category = .publication },
    .{ .name = "account_credentials", .type_name = "?contract.AccessTokenProjection", .category = .cross_aggregate },
    .{ .name = "default_approval_mode", .type_name = "state.ApprovalMode", .category = .aggregate_state },
    .{ .name = "account_projection", .type_name = "account_projection.Projection", .category = .publication },
    .{ .name = "execution_generations", .type_name = "execution_state.Generations", .category = .cross_aggregate },
    .{ .name = "custom_providers", .type_name = "runtime.Runtime", .category = .facade },
    .{ .name = "canonical_user_home", .type_name = "?[]u8", .category = .component },
    .{ .name = "custom_provider_capabilities", .type_name = "runtime.CustomProviderCapabilities", .category = .component },
    .{ .name = "file_readers", .type_name = "?file_readers.Effects", .category = .component },
    .{ .name = "data_root_relocations", .type_name = "file_readers.Relocations", .category = .cross_aggregate },
    .{ .name = "office_cursor_secret", .type_name = "[32]u8", .category = .component },
    .{ .name = "completion_factory", .type_name = "runtime.CompletionFactory", .category = .component },
    .{ .name = "image_run_preparation", .type_name = "?ports.ImageRunPreparation", .category = .component },
    .{ .name = "video_run_preparation", .type_name = "?ports.VideoRunPreparation", .category = .component },
    .{ .name = "account_authorization", .type_name = "?contract.AuthorizationQuery", .category = .component },
    .{ .name = "account_unauthorized", .type_name = "?contract.UnauthorizedReport", .category = .component },
    .{ .name = "file_delivery_preparation", .type_name = "?ports.FileDeliveryPreparation", .category = .component },
    .{ .name = "file_actions", .type_name = "file_action.Lane", .category = .lane },
    .{ .name = "reference_inputs", .type_name = "[128]?runtime.Runtime.ReferenceInput", .category = .aggregate_state },
    .{ .name = "file_effects", .type_name = "?ports.FileEffects", .category = .component },
    .{ .name = "file_save", .type_name = "?ports.FileSave", .category = .component },
    .{ .name = "pending_file_saves", .type_name = "[2]?runtime.Runtime__struct_#", .category = .lane },
    .{ .name = "permission_jobs", .type_name = "[8]?*permission_job.Job", .category = .lane },
    .{ .name = "mcp", .type_name = "?runtime.Runtime", .category = .facade },
};

/// Control fields in the categories that must reach 0. Ratchet: it only
/// falls, and each PR lowers it by what it moves out.
const misplaced_control_fields = 12;

fn typeNameMatches(comptime pattern: []const u8, comptime actual: []const u8) bool {
    if (pattern.len > 0 and pattern[pattern.len - 1] == '#') {
        const prefix = pattern[0 .. pattern.len - 1];
        if (!std.mem.startsWith(u8, actual, prefix) or actual.len == prefix.len) return false;
        for (actual[prefix.len..]) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
    return std.mem.eql(u8, pattern, actual);
}

/// Fields of `T` the registry does not list with that name and type (G6).
pub fn unregisteredFields(comptime T: type, comptime registry: []const Field) []const []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var found: []const []const u8 = &.{};
        for (@typeInfo(T).@"struct".fields) |field| {
            const listed = for (registry) |entry| {
                if (std.mem.eql(u8, entry.name, field.name) and typeNameMatches(entry.type_name, @typeName(field.type))) break true;
            } else false;
            if (!listed) found = found ++ &[_][]const u8{field.name ++ ": " ++ @typeName(field.type)};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

/// Registry entries `T` no longer has, so the registry cannot keep a field
/// that moved out.
pub fn staleEntries(comptime T: type, comptime registry: []const Field) []const []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var found: []const []const u8 = &.{};
        for (registry) |entry| {
            if (!@hasField(T, entry.name)) found = found ++ &[_][]const u8{entry.name};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

pub fn misplacedCount(comptime registry: []const Field) usize {
    var count: usize = 0;
    for (registry) |entry| {
        if (entry.category.misplaced()) count += 1;
    }
    return count;
}

fn containsType(comptime list: []const type, comptime T: type) bool {
    for (list) |item| if (item == T) return true;
    return false;
}

fn childTypes(comptime T: type) []const type {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            var list: []const type = &.{};
            for (info.fields) |field| list = list ++ &[_]type{field.type};
            break :blk list;
        },
        .@"union" => |info| blk: {
            var list: []const type = &.{};
            for (info.fields) |field| list = list ++ &[_]type{field.type};
            break :blk list;
        },
        .optional => |info| &.{info.child},
        .pointer => |info| &.{info.child},
        .array => |info| &.{info.child},
        .error_union => |info| &.{info.payload},
        .@"fn" => |info| blk: {
            var list: []const type = &.{};
            for (info.params) |param| if (param.type) |P| {
                list = list ++ &[_]type{P};
            };
            if (info.return_type) |R| list = list ++ &[_]type{R};
            break :blk list;
        },
        else => &.{},
    };
}

/// Every type reachable from `roots` through fields, payloads, pointers,
/// optionals, arrays, error unions and function signatures, without
/// descending into `stops`.
pub fn reachableTypes(comptime roots: []const type, comptime stops: []const type) []const type {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var seen: []const type = &.{};
        var queue: []const type = roots;
        while (queue.len > 0) {
            const T = queue[0];
            queue = queue[1..];
            if (containsType(seen, T) or containsType(stops, T)) continue;
            seen = seen ++ &[_]type{T};
            queue = queue ++ childTypes(T);
        }
        const final = seen[0..seen.len].*;
        return &final;
    }
}

/// The types an owner's namespace declares publicly, nested ones included.
/// An alias of one of them elsewhere is the same type, so origin follows the
/// type, never the name it is written under.
pub fn namespaceTypes(comptime namespace: type) []const type {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var found: []const type = &.{};
        var queue: []const type = &.{namespace};
        while (queue.len > 0) {
            const N = queue[0];
            queue = queue[1..];
            const decls = switch (@typeInfo(N)) {
                inline .@"struct", .@"union", .@"enum", .@"opaque" => |info| info.decls,
                else => continue,
            };
            for (decls) |decl| {
                const value = @field(N, decl.name);
                if (@TypeOf(value) != type) continue;
                if (containsType(found, value)) continue;
                found = found ++ &[_]type{value};
                queue = queue ++ &[_]type{value};
            }
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

/// G7: types reachable from an outcome that a forbidden owner declares —
/// Task's waiting reasons, failures and dispositions. A fact another owner
/// declares under a similar word is allowed: origin, not wording.
pub fn foreignTypes(comptime Root: type, comptime forbidden: []const type) []const []const u8 {
    comptime {
        var declared: []const type = &.{};
        for (forbidden) |namespace| declared = declared ++ namespaceTypes(namespace);
        var found: []const []const u8 = &.{};
        for (reachableTypes(&.{Root}, &.{})) |T| {
            if (containsType(declared, T)) found = found ++ &[_][]const u8{@typeName(T)};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

/// G1: the methods of a port whose signatures reach a type Task keeps
/// internal. The port itself is not followed: its context is its own.
pub fn portLeaks(comptime Port: type, comptime internal: []const type) []const []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var declared: []const type = &.{};
        for (internal) |namespace| declared = declared ++ namespaceTypes(namespace);
        var found: []const []const u8 = &.{};
        for (@typeInfo(Port).@"struct".decls) |decl| {
            const value = @field(Port, decl.name);
            if (@typeInfo(@TypeOf(value)) != .@"fn") continue;
            const leaks = for (reachableTypes(&.{@TypeOf(value)}, &.{ Port, *Port, *const Port })) |T| {
                if (containsType(declared, T)) break true;
            } else false;
            if (leaks) found = found ++ &[_][]const u8{decl.name};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

test "Product ownership: every Control field is registered with its category (G6)" {
    const unregistered = comptime unregisteredFields(Runtime, &control_fields);
    for (unregistered) |name| std.debug.print("unregistered Control field {s}\n", .{name});
    try std.testing.expectEqual(@as(usize, 0), unregistered.len);
    const stale = comptime staleEntries(Runtime, &control_fields);
    for (stale) |name| std.debug.print("registered Control field {s} is gone\n", .{name});
    try std.testing.expectEqual(@as(usize, 0), stale.len);
    // Ratchet: lower it when a change moves one of these out.
    try std.testing.expectEqual(@as(usize, misplaced_control_fields), comptime misplacedCount(&control_fields));
}

const synthetic = struct {
    const Writer = struct {
        health: u8 = 0,
        approval_history_dirty: bool = false,
    };
    const Renamed = struct {
        health: u8 = 0,
        x_dirty: bool = false,
    };
    const registry = [_]Field{
        .{ .name = "health", .type_name = "u8", .category = .component },
    };

    /// Owners of the G7 example. Their public types are what they declare.
    const task_state = struct {
        pub const InputWaitReason = enum { mcp_apply, history_blocked };
    };
    const models = struct {
        pub const Lookup = enum { present, missing };
    };
    const account = struct {
        /// An Account fact named like a decision: still a fact.
        pub const Use = enum { authorization_wait, authorization_stop };
    };
    const RestoreRefusal = union(enum) {
        workspace_unavailable,
        model_unavailable: models.Lookup,
        account: account.Use,
    };
    const Outcome = union(enum) { restore: RestoreRefusal };
    const LeakingRefusal = union(enum) {
        workspace_unavailable,
        wait: task_state.InputWaitReason,
    };
    const LeakingOutcome = union(enum) { restore: LeakingRefusal };
    /// The same leak written through an alias in the protocol module.
    const Reason = task_state.InputWaitReason;
    const AliasedOutcome = union(enum) { restore: struct { wait: ?Reason } };

    /// Task's internal record and the fact a port is meant to answer with.
    const task_internal = struct {
        pub const InstalledBinding = struct { protocol: u8 };
    };
    const protocol = struct {
        pub const ModelFacts = struct { protocol_matches: bool };
    };
    const Port = struct {
        context: *anyopaque,
        pub fn modelFacts(self: *const Port, id: u64) ?protocol.ModelFacts {
            _ = self;
            _ = id;
            return null;
        }
    };
    const LeakyPort = struct {
        context: *anyopaque,
        pub fn modelFacts(self: *const LeakyPort, id: u64) ?protocol.ModelFacts {
            _ = self;
            _ = id;
            return null;
        }
        pub fn installed(self: *const LeakyPort, id: u64) ?*const task_internal.InstalledBinding {
            _ = self;
            _ = id;
            return null;
        }
    };
};

test "Product ownership: G6 rejects a new or renamed unregistered field" {
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"approval_history_dirty: bool"}),
        comptime unregisteredFields(synthetic.Writer, &synthetic.registry),
    );
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"x_dirty: bool"}),
        comptime unregisteredFields(synthetic.Renamed, &synthetic.registry),
    );
    try std.testing.expectEqual(@as(usize, 0), (comptime staleEntries(synthetic.Writer, &synthetic.registry)).len);
}

test "Product ownership: G7 rejects Task's decision vocabulary in an outcome, also through an alias" {
    const forbidden = &[_]type{synthetic.task_state};
    try std.testing.expectEqual(@as(usize, 0), (comptime foreignTypes(synthetic.Outcome, forbidden)).len);
    try std.testing.expectEqual(@as(usize, 1), (comptime foreignTypes(synthetic.LeakingOutcome, forbidden)).len);
    try std.testing.expectEqual(@as(usize, 1), (comptime foreignTypes(synthetic.AliasedOutcome, forbidden)).len);
}

test "Product ownership: G1 rejects a port method that hands out a Task record" {
    const internal = &[_]type{synthetic.task_internal};
    try std.testing.expectEqual(@as(usize, 0), (comptime portLeaks(synthetic.Port, internal)).len);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"installed"}),
        comptime portLeaks(synthetic.LeakyPort, internal),
    );
}
