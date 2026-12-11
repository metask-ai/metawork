//! Moves the absolute paths history keeps under one data root to another
//! after the data root itself moved as a whole: each Workspace root, each
//! Task's Workspace root, tool file references located by absolute path,
//! and the same paths inside the payloads history keeps without decoding.
//!
//! Only our own records move. Conversation text, tool input and output and
//! everything AgentCore keeps stay as written; the readers that meet an old
//! path there resolve it through the relocation record Product Control keeps
//! beside the rewrite. A path moves only when it is the old root itself or
//! lies below it, compared byte for byte; a path that merely shares a prefix
//! (`/a/MetaWork Devices`) does not.
const std = @import("std");
const wire = @import("persistence.zig");

pub const Relocation = struct {
    /// Both absolute and canonical, without a trailing separator.
    old_root: []const u8,
    new_root: []const u8,

    pub fn valid(self: Relocation) bool {
        return absoluteRoot(self.old_root) and absoluteRoot(self.new_root) and !std.mem.eql(u8, self.old_root, self.new_root);
    }

    fn absoluteRoot(root: []const u8) bool {
        return root.len > 1 and root[0] == '/' and root[root.len - 1] != '/' and std.mem.indexOfScalar(u8, root, 0) == null;
    }
};

pub const Relocated = struct {
    value: wire.StateWire,
    preserved: wire.PreservedFrames,
    /// How many of our own paths moved, opaque payloads included.
    moved: usize,
};

/// The path under `relocation.new_root` that `path` became, or null when it
/// did not move.
pub fn relocatePath(allocator: std.mem.Allocator, path: []const u8, relocation: Relocation) !?[]const u8 {
    const old = relocation.old_root;
    if (!std.mem.startsWith(u8, path, old)) return null;
    if (path.len != old.len and path[old.len] != '/') return null;
    return try std.mem.concat(allocator, u8, &.{ relocation.new_root, path[old.len..] });
}

/// A copy of history whose own paths below the old root are below the new
/// one. The result may borrow untouched input; the caller keeps the input
/// alive until it has prepared the result.
pub fn relocate(
    allocator: std.mem.Allocator,
    value: wire.StateWire,
    preserved: wire.PreservedFrames,
    relocation: Relocation,
) !Relocated {
    if (!relocation.valid()) return error.InvalidRelocation;
    var moved: usize = 0;
    var result = value;

    const workspaces = try allocator.dupe(wire.WorkspaceWire, value.workspaces);
    for (workspaces) |*workspace| {
        if (try relocatePath(allocator, workspace.canonical_root, relocation)) |path| {
            workspace.canonical_root = path;
            moved += 1;
        }
    }
    result.workspaces = workspaces;

    const tasks = try allocator.dupe(wire.TaskWire, value.tasks);
    for (tasks) |*task| {
        if (try relocatePath(allocator, task.workspace_root, relocation)) |path| {
            task.workspace_root = path;
            moved += 1;
        }
        const runs = try allocator.dupe(wire.RunWire, task.runs);
        for (runs) |*run| {
            const tools = try allocator.dupe(wire.ToolWire, run.tools);
            for (tools) |*tool| {
                const refs = tool.file_refs orelse continue;
                const copied = try allocator.dupe(wire.FileReferenceWire, refs);
                for (copied) |*reference| {
                    if (!std.mem.eql(u8, reference.locator_kind, "absolute_path")) continue;
                    if (try relocatePath(allocator, reference.locator, relocation)) |path| {
                        reference.locator = path;
                        moved += 1;
                    }
                    if (try relocatePath(allocator, reference.display_path, relocation)) |path| {
                        reference.display_path = path;
                        moved += 1;
                    }
                }
                tool.file_refs = copied;
            }
            run.tools = tools;
        }
        task.runs = runs;
    }
    result.tasks = tasks;

    var kept = preserved;
    const read_only = try allocator.dupe(wire.ReadOnlyPayload, preserved.read_only_tasks);
    for (read_only) |*item| {
        if (try relocatePayload(allocator, item.payload, relocation)) |rewritten| {
            item.payload = rewritten.bytes;
            moved += rewritten.count;
        }
    }
    kept.read_only_tasks = read_only;
    const retained = try allocator.dupe(wire.RetainedRecord, preserved.retained);
    for (retained) |*item| {
        if (try relocatePayload(allocator, item.payload, relocation)) |rewritten| {
            item.payload = rewritten.bytes;
            moved += rewritten.count;
        }
    }
    kept.retained = retained;

    return .{ .value = result, .preserved = kept, .moved = moved };
}

const Rewritten = struct { bytes: []const u8, count: usize };

/// Rewrites, in a JSON payload kept without decoding, every string value
/// that is the old root or a path below it. Only whole string values that
/// begin with the root move: the opening quote is part of the match.
fn relocatePayload(allocator: std.mem.Allocator, payload: []const u8, relocation: Relocation) !?Rewritten {
    const old = try escapedString(allocator, relocation.old_root);
    defer allocator.free(old);
    const new = try escapedString(allocator, relocation.new_root);
    defer allocator.free(new);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var count: usize = 0;
    var start: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, payload, cursor, old)) |position| {
        const end = position + old.len;
        // `old` is `"<root>`; it moved only when the string ends there or a
        // separator follows.
        const whole = end < payload.len and (payload[end] == '"' or payload[end] == '/');
        if (!whole) {
            cursor = position + 1;
            continue;
        }
        try output.appendSlice(allocator, payload[start..position]);
        try output.appendSlice(allocator, new);
        start = end;
        cursor = end;
        count += 1;
    }
    if (count == 0) {
        output.deinit(allocator);
        return null;
    }
    try output.appendSlice(allocator, payload[start..]);
    return .{ .bytes = try output.toOwnedSlice(allocator), .count = count };
}

/// The opening quote and the JSON-escaped text of `text`, as std.json
/// writes it.
fn escapedString(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const quoted = try std.json.Stringify.valueAlloc(allocator, text, .{});
    defer allocator.free(quoted);
    return allocator.dupe(u8, quoted[0 .. quoted.len - 1]);
}

const testing = std.testing;

const old_root = "/Users/someone/Library/Application Support/MetaWork Dev";
const new_root = "/Users/someone/Library/Application Support/MetaWork/Data";
const test_relocation: Relocation = .{ .old_root = old_root, .new_root = new_root };

test "history relocation moves the root itself and paths below it, never a shared prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(new_root, (try relocatePath(a, old_root, test_relocation)).?);
    try testing.expectEqualStrings(new_root ++ "/workspaces/0123456789abcdef", (try relocatePath(a, old_root ++ "/workspaces/0123456789abcdef", test_relocation)).?);
    try testing.expect(try relocatePath(a, old_root ++ "ices/x", test_relocation) == null);
    try testing.expect(try relocatePath(a, "/Users/someone/Documents/project", test_relocation) == null);
    try testing.expect(try relocatePath(a, "/Users/someone/library/application support/metawork dev/x", test_relocation) == null);
}

test "history relocation refuses a relative, trailing-separator or identical root" {
    try testing.expect(!(Relocation{ .old_root = "relative/MetaWork Dev", .new_root = new_root }).valid());
    try testing.expect(!(Relocation{ .old_root = old_root ++ "/", .new_root = new_root }).valid());
    try testing.expect(!(Relocation{ .old_root = old_root, .new_root = old_root }).valid());
    try testing.expect(test_relocation.valid());
}

test "history relocation rewrites Workspace and Task roots, absolute file references and opaque payloads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const automatic = old_root ++ "/workspaces/0123456789abcdef";
    const manual = "/Users/someone/Documents/project";
    var refs = [_]wire.FileReferenceWire{
        .{ .id = "r1", .title = "chart", .display_path = automatic ++ "/chart.png", .kind = "image", .locator_kind = "absolute_path", .locator = automatic ++ "/chart.png" },
        .{ .id = "r2", .title = "notes", .display_path = "notes.md", .kind = "file", .locator_kind = "workspace_path", .locator = old_root ++ "/not-absolute-kind" },
        .{ .id = "r3", .title = "elsewhere", .display_path = manual ++ "/a.md", .kind = "file", .locator_kind = "absolute_path", .locator = manual ++ "/a.md" },
    };
    var tools = [_]wire.ToolWire{.{ .id = "t", .order = 0, .name = "Write", .input = old_root ++ "/in-tool-input", .progress = "", .content = old_root, .state = "completed", .is_error = false, .elapsed_ms = 0, .input_truncated = false, .progress_truncated = false, .content_truncated = false, .redacted = false, .file_refs = &refs }};
    var runs = [_]wire.RunWire{testRun(&tools)};
    var workspaces = [_]wire.WorkspaceWire{
        testWorkspace(1, "automatic", automatic),
        testWorkspace(2, "manual", manual),
    };
    var tasks = [_]wire.TaskWire{testTask(1, 1, automatic, &runs)};
    const state: wire.StateWire = .{ .next_workspace_id = 3, .next_workspace_recent_order = 3, .next_task_id = 2, .next_task_recent_order = 2, .workspaces = &workspaces, .tasks = &tasks };
    const retained = [_]wire.RetainedRecord{.{ .kind = .workspace, .id = 9, .order = 9, .payload = "{\"canonical_root\":\"" ++ old_root ++ "/workspaces/ffff\",\"display_name\":\"" ++ old_root ++ "ices\",\"note\":\"see " ++ old_root ++ "\"}" }};
    const read_only = [_]wire.ReadOnlyPayload{.{ .task_id = 7, .recent_order = 7, .payload = "{\"workspace_root\":\"" ++ old_root ++ "\"}" }};

    const relocated = try relocate(a, state, .{ .retained = &retained, .read_only_tasks = &read_only }, test_relocation);

    try testing.expectEqualStrings(new_root ++ "/workspaces/0123456789abcdef", relocated.value.workspaces[0].canonical_root);
    try testing.expectEqualStrings(manual, relocated.value.workspaces[1].canonical_root);
    try testing.expectEqualStrings(relocated.value.workspaces[0].canonical_root, relocated.value.tasks[0].workspace_root);
    const moved_refs = relocated.value.tasks[0].runs[0].tools[0].file_refs.?;
    try testing.expectEqualStrings(new_root ++ "/workspaces/0123456789abcdef/chart.png", moved_refs[0].locator);
    try testing.expectEqualStrings(new_root ++ "/workspaces/0123456789abcdef/chart.png", moved_refs[0].display_path);
    try testing.expectEqualStrings(old_root ++ "/not-absolute-kind", moved_refs[1].locator);
    try testing.expectEqualStrings(manual ++ "/a.md", moved_refs[2].locator);
    // Tool text is conversation, not our record.
    try testing.expectEqualStrings(old_root ++ "/in-tool-input", relocated.value.tasks[0].runs[0].tools[0].input);
    try testing.expectEqualStrings(old_root, relocated.value.tasks[0].runs[0].tools[0].content);
    try testing.expectEqualStrings(
        "{\"canonical_root\":\"" ++ new_root ++ "/workspaces/ffff\",\"display_name\":\"" ++ old_root ++ "ices\",\"note\":\"see " ++ old_root ++ "\"}",
        relocated.preserved.retained[0].payload,
    );
    try testing.expectEqualStrings("{\"workspace_root\":\"" ++ new_root ++ "\"}", relocated.preserved.read_only_tasks[0].payload);
    try testing.expectEqual(@as(usize, 6), relocated.moved);
    // The input is untouched.
    try testing.expectEqualStrings(automatic, workspaces[0].canonical_root);
    try testing.expectEqualStrings(automatic ++ "/chart.png", refs[0].locator);

    // Relocating again finds nothing left to move.
    const again = try relocate(a, relocated.value, relocated.preserved, test_relocation);
    try testing.expectEqual(@as(usize, 0), again.moved);
}

test "history relocation matches roots in opaque payloads as std.json escapes them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const quoted: Relocation = .{ .old_root = "/Users/a\"b/MetaWork Dev", .new_root = "/Users/a\"b/MetaWork/Data" };
    const rewritten = (try relocatePayload(a, "{\"root\":\"/Users/a\\\"b/MetaWork Dev/x\"}", quoted)).?;
    try testing.expectEqualStrings("{\"root\":\"/Users/a\\\"b/MetaWork/Data/x\"}", rewritten.bytes);
    try testing.expect(try relocatePayload(a, "{\"root\":\"/Users/a\\\"b/MetaWork Devices\"}", quoted) == null);
}

fn testWorkspace(id: u64, kind: []const u8, root: []const u8) wire.WorkspaceWire {
    return .{ .id = id, .epoch = 1, .kind = kind, .canonical_root = root, .display_name = "w", .visible = true, .recent_order = id };
}

/// Relocation reads only the roots, runs, tools and file references; the
/// other fields are copied as they are.
fn testTask(id: u64, workspace_id: u64, root: []const u8, runs: []wire.RunWire) wire.TaskWire {
    var task: wire.TaskWire = undefined;
    task.id = id;
    task.workspace_id = workspace_id;
    task.workspace_root = root;
    task.runs = runs;
    return task;
}

fn testRun(tools: []wire.ToolWire) wire.RunWire {
    var run: wire.RunWire = undefined;
    run.tools = tools;
    return run;
}
