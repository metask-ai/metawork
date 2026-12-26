//! Where the files of outputs went that are gone from their paths when a Run
//! ends. Only a worker's reading of the Workspace: the records follow on the
//! main thread (`events.zig`, `adoptMissingOutputs`).

const std = @import("std");
const agent = @import("metawork_agent_contract");
const state = @import("product_task_state");

const Cancelled = std.atomic.Value(bool);

const Gone = struct {
    path: []const u8,
    content: state.OutputRecord.Digest,
    /// Shown by the Run that ends.
    own: bool,
    now: ?[]const u8 = null,
    folder: enum { unread, searched, unsure } = .unread,

    fn wants(self: *const Gone, size_bytes: u64, sha256: *const [32]u8) bool {
        return self.now == null and self.content.size_bytes == size_bytes and std.mem.eql(u8, &self.content.sha256, sha256);
    }

    fn isIn(self: *const Gone, folder: []const u8) bool {
        return std.mem.eql(u8, folderOf(self.path), folder);
    }
};

/// Looks for the content each missing file was last known with: among the
/// files the Run showed, then right in the folder the file was in. A file is
/// missing only when the Workspace says so for certain, and an output is given
/// up only when every place was looked at. No two outputs come to one file.
/// Everything is the arena's.
pub fn find(arena: std.mem.Allocator, delivery: *const state.OwnedFileDelivery, shown: []const agent.OutputReceipt, tracked: []const state.TrackedOutput, cancelled: *const Cancelled) std.mem.Allocator.Error![]const state.MissingOutputs.Entry {
    const stamp = delivery.stamp_fn orelse return &.{};
    var search: Search = .{ .arena = arena, .delivery = delivery, .cancelled = cancelled };
    for (shown) |*receipt| {
        const path = try arena.dupe(u8, receipt.pathView());
        if (stamp(delivery.input.context, path, cancelled) == .gone)
            try search.gone.append(arena, .{ .path = path, .content = .{ .size_bytes = receipt.size_bytes, .sha256 = receipt.sha256 }, .own = true })
        else
            try search.here.append(arena, path);
    }
    const own = search.gone.items.len;
    for (tracked) |*output| {
        if (for (search.gone.items[0..own]) |*entry| {
            if (std.mem.eql(u8, entry.path, output.locator)) break true;
        } else false) continue;
        const path = try arena.dupe(u8, output.locator);
        if (stamp(delivery.input.context, path, cancelled) != .gone)
            try search.earlier.append(arena, path)
        else if (if (output.before) |facts| state.OutputRecord.Digest{ .size_bytes = facts.size_bytes, .sha256 = facts.sha256 } else output.recorded) |content|
            try search.gone.append(arena, .{ .path = path, .content = content, .own = false });
    }

    for (search.gone.items) |*entry| for (shown) |*receipt| {
        const path = receipt.pathView();
        if (entry.wants(receipt.size_bytes, &receipt.sha256) and has(search.here.items, path) and !search.isTaken(path))
            entry.now = try arena.dupe(u8, path);
    };
    var missing: std.ArrayList(state.MissingOutputs.Entry) = .empty;
    for (search.gone.items) |*entry| {
        if (entry.now == null and entry.folder == .unread) try search.lookThrough(folderOf(entry.path));
        if (entry.now != null or (entry.own and entry.folder == .searched))
            try missing.append(arena, .{ .path = entry.path, .now = entry.now });
    }
    return missing.items;
}

const Search = struct {
    arena: std.mem.Allocator,
    delivery: *const state.OwnedFileDelivery,
    cancelled: *const Cancelled,
    gone: std.ArrayList(Gone) = .empty,
    /// Outputs that are where they were: what the Run showed, and earlier ones.
    here: std.ArrayList([]const u8) = .empty,
    earlier: std.ArrayList([]const u8) = .empty,

    /// Looks through one folder once for every missing file that was in it.
    fn lookThrough(self: *Search, folder: []const u8) std.mem.Allocator.Error!void {
        const context = self.delivery.input.context;
        var sizes: std.ArrayList(u64) = .empty;
        for (self.gone.items) |*entry| if (entry.now == null and entry.isIn(folder)) try sizes.append(self.arena, entry.content.size_bytes);
        const names = if (self.delivery.files_of_size_fn) |list| list(context, self.arena, folder, sizes.items, self.cancelled) else null;
        var complete = names != null;
        for (names orelse &.{}) |name| {
            const path = if (folder.len == 0) name else try std.mem.concat(self.arena, u8, &.{ folder, "/", name });
            agent.validateOutputPath(path) catch continue;
            if (has(self.here.items, path) or self.isTaken(path)) continue;
            switch (self.delivery.input.inspect_fn(context, path, self.cancelled)) {
                .verified => |facts| for (self.gone.items) |*entry| {
                    if (!entry.isIn(folder) or !entry.wants(facts.size_bytes, &facts.sha256)) continue;
                    entry.now = path;
                    break;
                },
                // What cannot be read may be the file.
                .failed => |failure| if (failure != .missing) {
                    complete = false;
                },
            }
        }
        for (self.gone.items) |*entry| if (entry.isIn(folder)) {
            entry.folder = if (complete) .searched else .unsure;
        };
    }

    /// Whether a path is an earlier output, or where a missing one is now.
    fn isTaken(self: *const Search, path: []const u8) bool {
        for (self.gone.items) |*entry| if (entry.now) |now| if (std.ascii.eqlIgnoreCase(now, path)) return true;
        return has(self.earlier.items, path);
    }
};

fn folderOf(path: []const u8) []const u8 {
    return path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0];
}

/// Without regard to case: a disk may have one file under both.
fn has(paths: []const []const u8, path: []const u8) bool {
    for (paths) |known| if (std.ascii.eqlIgnoreCase(known, path)) return true;
    return false;
}

const Disk = struct {
    const File = struct { path: []const u8, byte: u8, size: u64 = 4, locked: bool = false };

    files: []const File,
    away: bool = false,
    listable: bool = true,
    case_sensitive: bool = false,

    fn delivery(self: *Disk) state.OwnedFileDelivery {
        return .{ .input = .{ .context = self, .inspect_fn = inspect }, .release_fn = release, .stamp_fn = stamp, .files_of_size_fn = filesOfSize };
    }
    fn at(self: *const Disk, path: []const u8) ?*const File {
        return for (self.files) |*file| {
            if (if (self.case_sensitive) std.mem.eql(u8, file.path, path) else std.ascii.eqlIgnoreCase(file.path, path)) break file;
        } else null;
    }
    fn stamp(context: *anyopaque, path: []const u8, cancelled: *const Cancelled) state.OwnedFileDelivery.OutputStamp {
        const self: *Disk = @ptrCast(@alignCast(context));
        if (self.away or cancelled.load(.acquire)) return .unknown;
        const file = self.at(path) orelse return .gone;
        return if (file.locked) .unknown else .{ .file = .{ .size_bytes = file.size, .modified_ns = 1 } };
    }
    fn inspect(context: *anyopaque, path: []const u8, _: *const Cancelled) agent.FileDeliveryInspection {
        const self: *Disk = @ptrCast(@alignCast(context));
        const file = self.at(path) orelse return .{ .failed = .missing };
        if (file.locked) return .{ .failed = .restricted };
        return .{ .verified = .{ .size_bytes = file.size, .sha256 = @splat(file.byte), .kind = .file, .modified_ns = 1 } };
    }
    fn filesOfSize(context: *anyopaque, arena: std.mem.Allocator, folder: []const u8, sizes: []const u64, _: *const Cancelled) ?[]const []const u8 {
        const self: *Disk = @ptrCast(@alignCast(context));
        if (!self.listable) return null;
        const names = arena.alloc([]const u8, self.files.len) catch return null;
        var count: usize = 0;
        for (self.files) |file| {
            const name = std.fs.path.basenamePosix(file.path);
            if (!std.mem.eql(u8, std.fs.path.dirnamePosix(file.path) orelse "", folder) or std.mem.indexOfScalar(u64, sizes, file.size) == null) continue;
            names[count] = name;
            count += 1;
        }
        return names[0..count];
    }
    fn release(_: *anyopaque) void {}
};

/// One output as it was last known: the Run that ends showed it, or an
/// earlier one did.
const Known = struct { path: []const u8, byte: u8 = 1, earlier: bool = false, recorded: bool = true, before: ?u8 = null };

/// `old>new` where a file went, `old>` for an output given up.
fn expectMissing(expected: []const []const u8, disk: *Disk, outputs: []const Known) !void {
    const allocator = std.testing.allocator;
    var shown: std.ArrayList(agent.OutputReceipt) = .empty;
    defer shown.deinit(allocator);
    var tracked: std.ArrayList(state.TrackedOutput) = .empty;
    defer tracked.deinit(allocator);
    for (outputs) |known| if (known.earlier) try tracked.append(allocator, .{
        .id = ("01" ** 16).*,
        .locator = @constCast(known.path),
        .recorded = if (known.recorded) .{ .size_bytes = 4, .sha256 = @splat(known.byte) } else null,
        .before = if (known.before) |byte| .{ .size_bytes = 4, .sha256 = @splat(byte), .kind = .file, .modified_ns = 1 } else null,
    }) else try shown.append(allocator, try .init(@splat(1), known.path, .{ .size_bytes = 4, .sha256 = @splat(known.byte), .kind = .file, .modified_ns = 1 }));
    const delivery = disk.delivery();
    const never: Cancelled = .init(false);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const missing = try find(arena.allocator(), &delivery, shown.items, tracked.items, &never);
    errdefer for (missing) |entry| std.debug.print("{s}>{s}\n", .{ entry.path, entry.now orelse "" });
    try std.testing.expectEqual(expected.len, missing.len);
    for (expected, missing) |text, entry| {
        const split = std.mem.indexOfScalar(u8, text, '>').?;
        try std.testing.expectEqualStrings(text[0..split], entry.path);
        try std.testing.expectEqualStrings(text[split + 1 ..], entry.now orelse "");
    }
}

test "a file renamed in the turn is found where the turn showed it, or in its folder" {
    var disk: Disk = .{ .files = &.{ .{ .path = "images/menu.png", .byte = 1 }, .{ .path = "images/other.png", .byte = 2 }, .{ .path = "report.docx", .byte = 3 } } };
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{ .{ .path = "images/a.png" }, .{ .path = "images/menu.png" } });
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{.{ .path = "images/a.png" }});
    try expectMissing(&.{"draft.docx>report.docx"}, &disk, &.{.{ .path = "draft.docx", .byte = 3 }});
    // Shown again elsewhere, it is followed there too.
    try expectMissing(&.{"draft.docx>images/other.png"}, &disk, &.{ .{ .path = "draft.docx", .byte = 2 }, .{ .path = "images/other.png", .byte = 2 } });
    // Only the case of its name changed, on a disk that tells them apart.
    var apart: Disk = .{ .files = &.{.{ .path = "Menu.png", .byte = 1 }}, .case_sensitive = true };
    try expectMissing(&.{"menu.png>Menu.png"}, &apart, &.{.{ .path = "menu.png" }});
    try expectMissing(&.{"menu.png>Menu.png"}, &apart, &.{.{ .path = "menu.png", .earlier = true }});
    // Renamed twice and shown each time: one output is left, the last names.
    try expectMissing(&.{ "images/a.png>images/menu.png", "images/b.png>" }, &disk, &.{ .{ .path = "images/a.png" }, .{ .path = "images/b.png" }, .{ .path = "images/menu.png" } });
}

test "an output of the turn is given up only when its content is nowhere it was looked for" {
    var disk: Disk = .{ .files = &.{ .{ .path = "site/a.png", .byte = 1 }, .{ .path = "images/edited.png", .byte = 2 } } };
    // Moved, deleted, and changed after it was renamed.
    try expectMissing(&.{ "images/a.png>", "images/b.png>" }, &disk, &.{ .{ .path = "images/a.png" }, .{ .path = "images/b.png", .byte = 3 } });
    // What an earlier turn left stays as it is.
    try expectMissing(&.{}, &disk, &.{ .{ .path = "images/a.png", .earlier = true }, .{ .path = "images/b.png", .byte = 3, .earlier = true } });
}

test "an earlier output is found by its record, whoever renamed the file and whenever" {
    var disk: Disk = .{ .files = &.{ .{ .path = "images/menu.png", .byte = 1 }, .{ .path = "report.docx", .byte = 3 } } };
    // Renamed between the turns, in the turn, and shown again by it.
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{.{ .path = "images/a.png", .earlier = true }});
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{.{ .path = "images/a.png", .earlier = true, .before = 1 }});
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{ .{ .path = "images/a.png", .earlier = true }, .{ .path = "images/menu.png" } });
    // The user edited it before the turn renamed it: what it was then counts.
    try expectMissing(&.{"draft.docx>report.docx"}, &disk, &.{.{ .path = "draft.docx", .byte = 2, .earlier = true, .before = 3 }});
    // Older history without a content has nothing to look for.
    try expectMissing(&.{}, &disk, &.{.{ .path = "images/a.png", .earlier = true, .recorded = false }});
}

test "a copy is an output of its own, and no two outputs come to one file" {
    var copies: Disk = .{ .files = &.{ .{ .path = "a.png", .byte = 1 }, .{ .path = "copy.png", .byte = 1 } } };
    try expectMissing(&.{}, &copies, &.{ .{ .path = "a.png" }, .{ .path = "copy.png" } });
    try expectMissing(&.{}, &copies, &.{.{ .path = "a.png" }});
    var one: Disk = .{ .files = &.{.{ .path = "Copy.png", .byte = 1 }} };
    // The same file is another output already, under either case of its name.
    try expectMissing(&.{}, &one, &.{ .{ .path = "a.png", .earlier = true }, .{ .path = "copy.png", .earlier = true } });
    try expectMissing(&.{"a.png>"}, &one, &.{ .{ .path = "a.png" }, .{ .path = "copy.png", .earlier = true } });
    // Two pictures of one content, both renamed, each get a file.
    var two: Disk = .{ .files = &.{ .{ .path = "x.png", .byte = 1 }, .{ .path = "y.png", .byte = 1 } } };
    try expectMissing(&.{ "a.png>x.png", "b.png>y.png" }, &two, &.{ .{ .path = "a.png" }, .{ .path = "b.png" } });
    try expectMissing(&.{ "a.png>x.png", "b.png>y.png" }, &two, &.{ .{ .path = "a.png", .earlier = true }, .{ .path = "b.png", .earlier = true } });
}

test "what cannot be read is not taken for missing, and may be what is looked for" {
    var locked: Disk = .{ .files = &.{ .{ .path = "a.png", .byte = 1, .locked = true }, .{ .path = "menu.png", .byte = 1 } } };
    try expectMissing(&.{}, &locked, &.{.{ .path = "a.png" }});
    var away: Disk = .{ .files = &.{}, .away = true };
    try expectMissing(&.{}, &away, &.{ .{ .path = "a.png" }, .{ .path = "b.png", .earlier = true } });
    var unlisted: Disk = .{ .files = &.{}, .listable = false };
    try expectMissing(&.{}, &unlisted, &.{.{ .path = "a.png" }});
    var unreadable: Disk = .{ .files = &.{.{ .path = "menu.png", .byte = 1, .locked = true }} };
    try expectMissing(&.{}, &unreadable, &.{.{ .path = "a.png" }});
}
