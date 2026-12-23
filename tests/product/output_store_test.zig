//! The copies store on a real directory, through Application's file engine.

const std = @import("std");
const output_store = @import("product_task_output_store");

const testing = std.testing;
const Content = output_store.Content;
const Source = output_store.Source;
const Store = output_store.Store;

const TestStore = struct {
    tmp: std.testing.TmpDir,
    engine: @import("metawork_fs_engine").Engine,
    directory: [:0]u8,
    store: Store,

    fn init(self: *TestStore) !void {
        self.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        self.engine.init(testing.io);
        self.directory = try self.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(self.directory);
        self.store = .init(testing.io, self.engine.files(0), self.directory, try self.tmp.dir.openDir(testing.io, ".", .{ .iterate = true }));
    }

    fn deinit(self: *TestStore) void {
        self.store.deinit();
        testing.allocator.free(self.directory);
        self.engine.deinit();
        self.tmp.cleanup();
    }

    fn put(self: *TestStore, task_id: u64, bytes: []const u8) !Content {
        const content = contentOf(bytes);
        self.store.keep(task_id, content, sourceOf(&bytes));
        return content;
    }

    fn read(self: *TestStore, task_id: u64, content: Content, buffer: []u8) ![]const u8 {
        var path: [output_store.max_relative_path_bytes]u8 = undefined;
        return self.tmp.dir.readFile(testing.io, output_store.relativePath(&path, task_id, content), buffer);
    }

    fn count(self: *TestStore, path: []const u8) !usize {
        const dir = try self.tmp.dir.openDir(testing.io, path, .{ .iterate = true });
        defer dir.close(testing.io);
        var entries = dir.iterate();
        var result: usize = 0;
        while (try entries.next(testing.io)) |_| result += 1;
        return result;
    }

    fn exists(self: *TestStore, path: []const u8) bool {
        _ = self.tmp.dir.statFile(testing.io, path, .{}) catch return false;
        return true;
    }
};

fn contentOf(bytes: []const u8) Content {
    var content: Content = .{ .size_bytes = bytes.len, .sha256 = undefined };
    std.crypto.hash.sha2.Sha256.hash(bytes, &content.sha256, .{});
    return content;
}

fn sourceOf(bytes: *const []const u8) Source {
    return .{ .context = @ptrCast(@constCast(bytes)), .path = "report.docx", .copy_fn = struct {
        fn copy(context: *anyopaque, path: []const u8, _: *const std.atomic.Value(bool), file: std.Io.File) anyerror!Content {
            try testing.expectEqualStrings("report.docx", path);
            const source: *const []const u8 = @ptrCast(@alignCast(context));
            try file.writeStreamingAll(testing.io, source.*);
            return contentOf(source.*);
        }
    }.copy };
}

test "a Task keeps each content once, and only the content it asked for" {
    var fixture: TestStore = undefined;
    try fixture.init();
    defer fixture.deinit();
    const first = try fixture.put(3, "first");
    const again = try fixture.put(3, "first");
    try testing.expectEqual(first, again);
    const other = try fixture.put(4, "first");
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("first", try fixture.read(3, first, &buffer));
    try testing.expectEqualStrings("first", try fixture.read(4, other, &buffer));
    try testing.expectEqual(.kept, fixture.store.find(3, first));

    // The file changed between the check and the copy.
    const changed: []const u8 = "changed";
    const wanted = contentOf("wanted");
    fixture.store.keep(3, wanted, sourceOf(&changed));
    try testing.expectEqual(.not_kept, fixture.store.find(3, wanted));
    try testing.expectEqual(@as(usize, 1), try fixture.count("3"));
    try testing.expectEqual(@as(u64, 4), try fixture.store.highestTaskNumber());

    fixture.store.deleteTask(3);
    try testing.expectEqual(.not_kept, fixture.store.find(3, first));
    try testing.expectEqual(.kept, fixture.store.find(4, first));
}

test "a content without a copy says why" {
    var fixture: TestStore = undefined;
    try fixture.init();
    defer fixture.deinit();
    const large: Content = .{ .size_bytes = output_store.max_copy_bytes + 1, .sha256 = @splat(1) };
    const nothing: []const u8 = "";
    fixture.store.keep(3, large, sourceOf(&nothing));
    try testing.expectEqual(.too_large, fixture.store.find(3, large));
    try testing.expectEqual(.not_kept, fixture.store.find(3, null));
    try testing.expectEqual(.not_kept, fixture.store.find(3, contentOf("never")));
    try testing.expectEqual(@as(u64, 0), try fixture.store.highestTaskNumber());
}

test "the limit removes the oldest first and never what the caller left out" {
    var fixture: TestStore = undefined;
    try fixture.init();
    defer fixture.deinit();
    const one = try fixture.put(3, "1" ** 10);
    const two = try fixture.put(3, "2" ** 10);
    const three = try fixture.put(3, "3" ** 10);
    const oldest = [_][32]u8{ one.sha256, two.sha256 };
    fixture.store.max_task_bytes = 30;
    try testing.expect(!fixture.store.overLimit(3));
    fixture.store.trim(3, &oldest);
    try testing.expectEqual(.kept, fixture.store.find(3, one));
    fixture.store.max_task_bytes = 20;
    try testing.expect(fixture.store.overLimit(3));
    fixture.store.trim(3, &oldest);
    try testing.expectEqual(.cleared, fixture.store.find(3, one));
    try testing.expectEqual(.kept, fixture.store.find(3, two));
    fixture.store.max_task_bytes = 0;
    fixture.store.trim(3, &oldest);
    try testing.expectEqual(.cleared, fixture.store.find(3, two));
    try testing.expectEqual(.kept, fixture.store.find(3, three));
    // Delivered once more, it is kept again; not while the process ends.
    _ = try fixture.put(3, "1" ** 10);
    try testing.expectEqual(.kept, fixture.store.find(3, one));
    // The end of the process interrupts a copy under way and lets none begin.
    const ending: Source = .{ .context = &fixture.store, .path = "report.docx", .copy_fn = struct {
        fn copy(context: *anyopaque, _: []const u8, cancelled: *const std.atomic.Value(bool), file: std.Io.File) anyerror!Content {
            const store: *Store = @ptrCast(@alignCast(context));
            try file.writeStreamingAll(testing.io, "44444");
            store.stop();
            try testing.expect(cancelled.load(.acquire));
            return error.Cancelled;
        }
    }.copy };
    const files = try fixture.count("3");
    fixture.store.keep(3, contentOf("4" ** 10), ending);
    _ = try fixture.put(3, "5" ** 10);
    try testing.expectEqual(files, try fixture.count("3"));
}

test "cleanup removes what no Task names and nothing it cannot recognize" {
    var fixture: TestStore = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = testing.io;
    const kept = try fixture.put(5, "kept");
    const dropped = try fixture.put(5, "dropped");
    const earlier = try fixture.put(2, "earlier history");
    _ = try fixture.put(6, "deleted Task");
    fixture.store.max_task_bytes = 0;
    fixture.store.trim(5, &.{dropped.sha256});
    fixture.store.max_task_bytes = output_store.max_task_bytes;
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "5/.outputs.0123456789abcdef.tmp", .data = "interrupted" });
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "5/notes.txt", .data = "not ours" });

    var referenced: output_store.References = .empty;
    defer referenced.deinit(testing.allocator);
    try referenced.put(testing.allocator, .{ .task_id = 5, .sha256 = kept.sha256 }, {});
    try fixture.store.cleanupOrphans(testing.allocator, &referenced, 5);
    try testing.expectEqual(.kept, fixture.store.find(5, kept));
    try testing.expectEqual(.not_kept, fixture.store.find(5, dropped));
    try testing.expectEqual(.kept, fixture.store.find(2, earlier));
    try testing.expect(!fixture.exists("6"));
    try testing.expect(fixture.exists("5/notes.txt"));
    try testing.expectEqual(@as(usize, 2), try fixture.count("5"));
}
