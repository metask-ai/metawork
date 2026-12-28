//! Where the files of outputs went that are gone from their paths when a Run
//! ends. Only a worker's reading of the Workspace: the records follow on the
//! main thread (`events.zig`, `adoptMissingOutputs`).

const std = @import("std");
const agent = @import("metawork_agent_contract");
const state = @import("product_task_state");

const Cancelled = std.atomic.Value(bool);
const Facts = state.OwnedFileDelivery.Facts;

const Gone = struct {
    path: []const u8,
    /// What the file was when it was last read, and its number if known.
    facts: Facts,
    inode: ?std.Io.File.INode,
    /// Shown by the Run that ends.
    own: bool,
    now: ?[]const u8 = null,
    folder: enum { unread, searched, unsure } = .unread,

    fn holds(self: *const Gone, facts: *const Facts) bool {
        return self.facts.size_bytes == facts.size_bytes and std.mem.eql(u8, &self.facts.sha256, &facts.sha256);
    }

    /// Both are needed: a copy holds the same under a number of its own, and
    /// some disks give the number of a deleted file to the next one.
    fn is(self: *const Gone, inode: ?std.Io.File.INode, facts: *const Facts) bool {
        return inode != null and self.inode == inode and self.holds(facts);
    }

    fn isIn(self: *const Gone, folder: []const u8) bool {
        return std.mem.eql(u8, folderOf(self.path), folder);
    }
};

/// Looks for each missing file by its number and by what it held: among the
/// files the Run showed, then right in the folder the file was in. A file is
/// missing only when the Workspace says so for certain. An output is given up
/// only when every place was looked at and no file there may be it: one that
/// holds the same and is not known to be another leaves the output where it
/// was. A file that had several names is found for each of them. Everything is
/// the arena's.
pub fn find(arena: std.mem.Allocator, delivery: *const state.OwnedFileDelivery, shown: []const agent.OutputReceipt, tracked: []const state.TrackedOutput, cancelled: *const Cancelled) std.mem.Allocator.Error![]const state.MissingOutputs.Entry {
    const stamp = delivery.stamp_fn orelse return &.{};
    var search: Search = .{ .arena = arena, .delivery = delivery, .cancelled = cancelled };
    for (shown) |*receipt| {
        const path = try arena.dupe(u8, receipt.pathView());
        if (stamp(delivery.input.context, path, cancelled) == .gone) {
            const facts = receipt.facts();
            try search.gone.append(arena, .{ .path = path, .facts = facts, .inode = search.inodeOf(path, &facts), .own = true });
        } else try search.here.append(arena, path);
    }
    const own = search.gone.items.len;
    for (tracked) |*output| {
        if (for (search.gone.items[0..own]) |*entry| {
            if (std.mem.eql(u8, entry.path, output.locator)) break true;
        } else false) continue;
        const path = try arena.dupe(u8, output.locator);
        if (stamp(delivery.input.context, path, cancelled) != .gone)
            try search.earlier.append(arena, path)
        else if (output.before) |facts| if (search.inodeOf(path, &facts)) |inode|
            try search.gone.append(arena, .{ .path = path, .facts = facts, .inode = inode, .own = false });
    }

    for (shown) |*receipt| {
        const path = receipt.pathView();
        if (!has(search.here.items, path) or has(search.earlier.items, path)) continue;
        const facts = receipt.facts();
        const inode = search.inodeOf(path, &facts);
        for (search.gone.items) |*entry| if (entry.now == null and entry.is(inode, &facts)) {
            entry.now = try arena.dupe(u8, path);
        };
    }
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

    fn inodeOf(self: *const Search, path: []const u8, facts: *const Facts) ?std.Io.File.INode {
        const ask = self.delivery.inode_fn orelse return null;
        return ask(self.delivery.input.context, path, facts);
    }

    /// Looks through one folder once for every missing file that was in it.
    fn lookThrough(self: *Search, folder: []const u8) std.mem.Allocator.Error!void {
        const context = self.delivery.input.context;
        var sizes: std.ArrayList(u64) = .empty;
        for (self.gone.items) |*entry| if (entry.now == null and entry.isIn(folder)) {
            try sizes.append(self.arena, entry.facts.size_bytes);
            entry.folder = .searched;
        };
        const names = if (self.delivery.files_of_size_fn) |list| list(context, self.arena, folder, sizes.items, self.cancelled) else null;
        var complete = names != null;
        for (names orelse &.{}) |name| {
            const path = if (folder.len == 0) name else try std.mem.concat(self.arena, u8, &.{ folder, "/", name });
            agent.validateOutputPath(path) catch continue;
            if (has(self.here.items, path) or has(self.earlier.items, path)) continue;
            switch (self.delivery.input.inspect_fn(context, path, self.cancelled)) {
                .verified => |facts| {
                    const inode = self.inodeOf(path, &facts);
                    for (self.gone.items) |*entry| {
                        if (entry.now != null or !entry.isIn(folder) or !entry.holds(&facts)) continue;
                        if (entry.is(inode, &facts)) entry.now = path else entry.folder = .unsure;
                    }
                },
                // What cannot be read may be the file.
                .failed => |failure| if (failure != .missing) {
                    complete = false;
                },
            }
        }
        if (!complete) for (self.gone.items) |*entry| if (entry.isIn(folder)) {
            entry.folder = .unsure;
        };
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
    const File = struct { path: []const u8, byte: u8, id: ?u8 = null, size: u64 = 4, locked: bool = false };

    files: []const File,
    /// What was read before the files were as they are.
    known: []const Known = &.{},
    away: bool = false,
    listable: bool = true,
    case_sensitive: bool = false,

    fn delivery(self: *Disk) state.OwnedFileDelivery {
        return .{ .input = .{ .context = self, .inspect_fn = inspect }, .release_fn = release, .stamp_fn = stamp, .files_of_size_fn = filesOfSize, .inode_fn = inodeOf };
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
    fn inodeOf(context: *anyopaque, path: []const u8, facts: *const Facts) ?std.Io.File.INode {
        const self: *Disk = @ptrCast(@alignCast(context));
        const byte = facts.sha256[0];
        const id = if (self.at(path)) |file| file.id orelse file.byte else for (self.known) |known| {
            if (std.mem.eql(u8, known.path, path) and known.byte == byte) break known.id orelse byte;
        } else 0;
        return if (id == 0) null else id;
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

/// One output as it was last read: the Run that ends showed it, or an earlier
/// one did and the file was there as this one began. Its number is its byte
/// where the two need no telling apart, and 0 on a disk that gives none.
const Known = struct { path: []const u8, byte: u8 = 1, id: ?u8 = null, earlier: bool = false, read: bool = true };

/// `old>new` where a file went, `old>` for an output given up.
fn expectMissing(expected: []const []const u8, disk: *Disk, outputs: []const Known) !void {
    const allocator = std.testing.allocator;
    disk.known = outputs;
    var shown: std.ArrayList(agent.OutputReceipt) = .empty;
    defer shown.deinit(allocator);
    var tracked: std.ArrayList(state.TrackedOutput) = .empty;
    defer tracked.deinit(allocator);
    for (outputs) |known| if (known.earlier) try tracked.append(allocator, .{
        .id = ("01" ** 16).*,
        .locator = @constCast(known.path),
        .before = if (known.read) .{ .size_bytes = 4, .sha256 = @splat(known.byte), .kind = .file, .modified_ns = 1 } else null,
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
}

test "a file renamed twice is found under its last name for each it had, shown there or not" {
    var disk: Disk = .{ .files = &.{.{ .path = "images/menu.png", .byte = 1 }} };
    const names = [_]Known{ .{ .path = "images/a.png" }, .{ .path = "images/b.png" }, .{ .path = "images/menu.png" } };
    for ([_]usize{ 2, 3 }) |shown|
        try expectMissing(&.{ "images/a.png>images/menu.png", "images/b.png>images/menu.png" }, &disk, names[0..shown]);
    // The first name is an earlier turn's.
    var earlier = names;
    earlier[0].earlier = true;
    for ([_]usize{ 2, 3 }) |shown|
        try expectMissing(&.{ "images/b.png>images/menu.png", "images/a.png>images/menu.png" }, &disk, earlier[0..shown]);
}

test "an output of the turn is given up only when its content is nowhere it was looked for" {
    var disk: Disk = .{ .files = &.{ .{ .path = "site/a.png", .byte = 1 }, .{ .path = "images/edited.png", .byte = 2 } } };
    // Moved, deleted, and changed after it was renamed.
    try expectMissing(&.{ "images/a.png>", "images/b.png>" }, &disk, &.{ .{ .path = "images/a.png" }, .{ .path = "images/b.png", .byte = 3 } });
    // What an earlier turn left stays as it is.
    try expectMissing(&.{}, &disk, &.{ .{ .path = "images/a.png", .earlier = true }, .{ .path = "images/b.png", .byte = 3, .earlier = true } });
}

test "an earlier output is looked for only when its file was there as the turn began" {
    var disk: Disk = .{ .files = &.{ .{ .path = "images/menu.png", .byte = 1 }, .{ .path = "report.docx", .byte = 3 } } };
    // Renamed in the turn, and shown again by it.
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{.{ .path = "images/a.png", .earlier = true }});
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{ .{ .path = "images/a.png", .earlier = true }, .{ .path = "images/menu.png" } });
    // Renamed before it: nothing says which file it was.
    try expectMissing(&.{}, &disk, &.{.{ .path = "images/a.png", .earlier = true, .read = false }});
    try expectMissing(&.{}, &disk, &.{ .{ .path = "images/a.png", .earlier = true, .read = false }, .{ .path = "images/menu.png" } });
}

const original: Disk.File = .{ .path = "quote-final.md", .byte = 1, .id = 1 };
const backup: Disk.File = .{ .path = "quote-backup.md", .byte = 1, .id = 2 };
const quotes = [_]Known{ .{ .path = "quote.md", .id = 1 }, .{ .path = "quote.md", .id = 1, .earlier = true } };

test "a renamed file is found beside a copy of it, whichever its folder lists first" {
    for ([_][2]Disk.File{ .{ backup, original }, .{ original, backup } }) |files| for (quotes) |quote| {
        var disk: Disk = .{ .files = &files };
        try expectMissing(&.{"quote.md>quote-final.md"}, &disk, &.{quote});
    };
}

test "a copy left behind is not the file it was made of, and leaves the output where it was" {
    var disk: Disk = .{ .files = &.{backup} };
    for (quotes) |quote| try expectMissing(&.{}, &disk, &.{quote});
}

test "a copy the turn shows is an output of its own, whatever became of the file it was made of" {
    const shown: Known = .{ .path = backup.path };
    for (quotes) |quote| {
        var renamed: Disk = .{ .files = &.{ backup, original } };
        try expectMissing(&.{"quote.md>quote-final.md"}, &renamed, &.{ quote, shown });
        // Shown in the place of the turn's own, the copy is all there is left.
        var gone: Disk = .{ .files = &.{backup} };
        try expectMissing(if (quote.earlier) &.{} else &.{"quote.md>"}, &gone, &.{ quote, shown });
    }
}

test "of two outputs of one content each keeps its own file" {
    var copies: Disk = .{ .files = &.{ .{ .path = "a.png", .byte = 1, .id = 1 }, .{ .path = "copy.png", .byte = 1, .id = 2 } } };
    try expectMissing(&.{}, &copies, &.{ .{ .path = "a.png" }, .{ .path = "copy.png" } });
    try expectMissing(&.{}, &copies, &.{.{ .path = "a.png" }});
    // Both renamed, and listed the other way around.
    var both: Disk = .{ .files = &.{ .{ .path = "x.png", .byte = 1, .id = 2 }, .{ .path = "y.png", .byte = 1, .id = 1 } } };
    // One renamed and one deleted.
    var one: Disk = .{ .files = &.{.{ .path = "x.png", .byte = 1, .id = 2 }} };
    for ([_][2]bool{ .{ false, false }, .{ true, true }, .{ true, false }, .{ false, true } }) |earlier| {
        const outputs = [_]Known{ .{ .path = "a.png", .id = 1, .earlier = earlier[0] }, .{ .path = "b.png", .id = 2, .earlier = earlier[1] } };
        // The turn's own come first.
        const swapped = earlier[0] and !earlier[1];
        try expectMissing(if (swapped) &.{ "b.png>x.png", "a.png>y.png" } else &.{ "a.png>y.png", "b.png>x.png" }, &both, &outputs);
        try expectMissing(&.{"b.png>x.png"}, &one, &outputs);
    }
    // A file at another output's path is that output's, under either case of
    // its name.
    var taken: Disk = .{ .files = &.{.{ .path = "Copy.png", .byte = 1 }} };
    try expectMissing(&.{}, &taken, &.{ .{ .path = "a.png", .earlier = true }, .{ .path = "copy.png", .earlier = true } });
    try expectMissing(&.{"a.png>"}, &taken, &.{ .{ .path = "a.png" }, .{ .path = "copy.png", .earlier = true } });
}

test "neither a number nor a content alone says a file is the one that is gone" {
    // The number was given again, to a file that holds something else.
    var reused: Disk = .{ .files = &.{.{ .path = "x.png", .byte = 2, .id = 1 }} };
    try expectMissing(&.{"a.png>"}, &reused, &.{.{ .path = "a.png", .id = 1 }});
    try expectMissing(&.{}, &reused, &.{.{ .path = "a.png", .id = 1, .earlier = true }});
    // The disk gives no numbers, or gave the file another as it was renamed.
    for ([_]u8{ 0, 2 }) |id| {
        var unproven: Disk = .{ .files = &.{.{ .path = "x.png", .byte = 1, .id = id }} };
        for ([_]bool{ false, true }) |earlier|
            try expectMissing(&.{}, &unproven, &.{.{ .path = "a.png", .id = if (id == 0) 0 else 1, .earlier = earlier }});
    }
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
