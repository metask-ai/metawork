//! The memory store against a real fs engine: notes, versions, the derived
//! index, files changed outside MetaWork, and the switch
//! (src/product/memory/store.zig). Product modules do not link an fs
//! engine; this test root does.

const std = @import("std");
const memory = @import("metawork_product_memory");
const format = memory.format;
const Store = memory.Store;
const Target = memory.store.Target;
const Unreadable = memory.store.Unreadable;
const SettingsState = memory.store.SettingsState;
const SettingsOutcome = memory.store.SettingsOutcome;

const testing = std.testing;
const engine = @import("metawork_fs_engine");
const config_file = @import("config_file");
const log = @import("metawork_log_contract");

const Fixture = struct {
    engine: engine.Engine,
    tmp: testing.TmpDir,
    known: []const u8 = "",
    root: config_file.testing.Directory,

    fn init(self: *Fixture) void {
        self.engine.init(testing.io);
        self.tmp = testing.tmpDir(.{ .iterate = true });
        self.root = config_file.testing.Directory.of(self.tmp.dir) catch unreachable;
    }

    fn deinit(self: *Fixture) void {
        self.engine.deinit();
        self.tmp.cleanup();
    }

    fn open(self: *Fixture) Store {
        return self.openLogged(null);
    }

    fn openLogged(self: *Fixture, sink: ?log.Sink) Store {
        return Store.open(testing.allocator, testing.io, self.engine.files(0), self.directory(), self.settings(), .{ .context = self, .contains_fn = containsKnown }, sink);
    }

    /// The switch's file, as Application hands it over.
    fn settings(self: *Fixture) config_file.File {
        var file = self.root.file(.memory);
        file.files = self.engine.files(0);
        return file;
    }

    /// The store's directory, as Application hands it over.
    fn directory(self: *Fixture) anyerror!std.Io.Dir {
        const files = self.engine.files(0);
        const created = try files.ensureDir(testing.io, self.tmp.dir, "memory", null);
        created.close(testing.io);
        return files.openDir(testing.io, self.tmp.dir, "memory", .{}, null);
    }

    fn containsKnown(context: *anyopaque, text: []const u8) bool {
        const self: *Fixture = @ptrCast(@alignCast(context));
        return self.known.len != 0 and std.mem.indexOf(u8, text, self.known) != null;
    }

    fn readFile(self: *Fixture, path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .limited(1024 * 1024));
    }

    fn writeFile(self: *Fixture, path: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
    }
};

const sample: format.Fields = .{ .type = .user, .description = "表格默认给 xlsx", .text = "用户要求表格默认交付 xlsx 文件。" };
const t0: format.Timestamp = .{ .seconds = 1797566400 };

test "a new store has an empty global scope and the product default" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var store = f.open();
    defer store.deinit();
    try testing.expect(store.available());
    try testing.expect(store.enabled);
    try testing.expectEqual(SettingsState.default, store.settings);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const listing = try store.list(arena.allocator());
    try testing.expectEqual(@as(usize, 1), listing.scopes.len);
    try testing.expect(listing.scopes[0].scope == .global);
    try testing.expectEqual(@as(usize, 0), listing.scopes[0].entries.len);
}

test "save, update and delete keep the file, the index and the versions in step" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var store = f.open();
    defer store.deinit();
    const saved = (try store.save(.global, "table-format", sample, t0)).saved;
    try testing.expectEqual(@as(u64, 1), store.revision(.global));
    const index = try f.readFile("memory/global/MEMORY.md");
    defer testing.allocator.free(index);
    try testing.expectEqualStrings("- [table-format](table-format.md) \u{2014} 表格默认给 xlsx\n", index);
    // A second save of the same id never replaces the first.
    try testing.expect((try store.save(.global, "table-format", sample, t0)) == .exists);
    // An edit must name the version it was made over.
    const changed: format.Fields = .{ .type = .feedback, .description = "表格给 xlsx", .text = "改过的。" };
    const stale = try store.update(.global, "table-format.md", format.Version.of("x"), changed, t0);
    try testing.expect(stale.conflict.eql(saved));
    const updated = (try store.update(.global, "table-format.md", saved, changed, .{ .seconds = t0.seconds + 1 })).saved;
    try testing.expect(!updated.eql(saved));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shown = (try store.view(arena.allocator(), .global, "table-format.md")).ready;
    try testing.expectEqualStrings("改过的。", shown.note.fields.text);
    try testing.expect(shown.version.eql(updated));
    try testing.expect((try store.delete(.global, "table-format.md", saved)).conflict.eql(updated));
    try testing.expect((try store.delete(.global, "table-format.md", updated)) == .deleted);
    try testing.expect((try store.view(arena.allocator(), .global, "table-format.md")) == .missing);
    const emptied = try f.readFile("memory/global/MEMORY.md");
    defer testing.allocator.free(emptied);
    try testing.expectEqualStrings("", emptied);
}

test "the id memory is refused in any case and never touches the index" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var store = f.open();
    defer store.deinit();
    _ = try store.save(.global, "a", sample, t0);
    for ([_][]const u8{ "memory", "Memory", "MEMORY" }) |id| {
        const outcome = try store.save(.global, id, sample, t0);
        try testing.expectEqual(format.IdDefect.reserved, outcome.invalid_id);
    }
    const index = try f.readFile("memory/global/MEMORY.md");
    defer testing.allocator.free(index);
    try testing.expectEqualStrings("- [a](a.md) \u{2014} 表格默认给 xlsx\n", index);
}

test "a new note never replaces a file already there, whatever its case" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(testing.io, "memory/global");
    try f.writeFile("memory/global/Report.md", "not a note");
    var store = f.open();
    defer store.deinit();
    try testing.expect((try store.save(.global, "report", sample, t0)) == .exists);
    const kept = try f.readFile("memory/global/Report.md");
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("not a note", kept);
}

test "commit hashes and digests save; credentials of either kind do not" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    f.known = "host-held-secret-value";
    var store = f.open();
    defer store.deinit();
    const facts: format.Fields = .{
        .type = .project,
        .description = "发布用的提交和产物摘要",
        .text = "release commit 9fceb02d0ae598e95dc970b74767f19372d61af8, sha256 e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    };
    try testing.expect((try store.save(.global, "release", facts, t0)) == .saved);
    const shaped: format.Fields = .{ .type = .user, .description = "key", .text = "my key is sk-abcdefghijklmnop1234" };
    try testing.expect((try store.save(.global, "shaped", shaped, t0)) == .contains_credential);
    const known: format.Fields = .{ .type = .user, .description = "key", .text = "token host-held-secret-value" };
    try testing.expect((try store.save(.global, "known", known, t0)) == .contains_credential);
}

test "a file changed outside to hold a credential is not indexed, viewed or listed as a note" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    f.known = "host-held-secret-value";
    {
        var store = f.open();
        defer store.deinit();
        _ = try store.save(.global, "plain", sample, t0);
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tainted = try format.encode(arena.allocator(), .{ .id = "tainted", .fields = .{ .type = .user, .description = "d", .text = "uses host-held-secret-value" }, .updated = t0 });
    try f.writeFile("memory/global/tainted.md", tainted);
    try f.writeFile("memory/global/broken.md", "---\nnot frontmatter");
    var store = f.open();
    defer store.deinit();
    const index = try f.readFile("memory/global/MEMORY.md");
    defer testing.allocator.free(index);
    try testing.expectEqualStrings("- [plain](plain.md) \u{2014} 表格默认给 xlsx\n", index);
    try testing.expect((try store.view(arena.allocator(), .global, "tainted.md")) == .contains_credential);
    try testing.expectEqual(Unreadable.invalid_format, (try store.view(arena.allocator(), .global, "broken.md")).unreadable);
    const listing = try store.list(arena.allocator());
    const entries = listing.scopes[0].entries;
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expect(entries[0].state == .ready);
    try testing.expectEqualStrings("broken.md", entries[1].file);
    try testing.expectEqual(Unreadable.invalid_format, entries[1].state.unreadable);
    try testing.expectEqualStrings("tainted.md", entries[2].file);
    try testing.expect(entries[2].state == .contains_credential);
    // Such a file can only be deleted, at the version it was listed with.
    try testing.expect((try store.update(.global, "broken.md", entries[1].version, sample, t0)) == .not_editable);
    try testing.expect((try store.delete(.global, "tainted.md", entries[2].version)) == .deleted);
}

test "the index is derived: rebuilt at open from the notes" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    {
        var store = f.open();
        defer store.deinit();
        _ = try store.save(.global, "a", sample, t0);
        _ = try store.save(.global, "b", .{ .type = .project, .description = "second", .text = "t" }, .{ .seconds = t0.seconds + 5 });
    }
    // A stale or damaged index, and a temporary file a crash left behind.
    try f.writeFile("memory/global/MEMORY.md", "- [gone](gone.md) \u{2014} old\n");
    try f.writeFile("memory/global/.memory.0011223344556677.tmp", "partial");
    var store = f.open();
    defer store.deinit();
    const index = try f.readFile("memory/global/MEMORY.md");
    defer testing.allocator.free(index);
    try testing.expectEqualStrings("- [b](b.md) \u{2014} second\n- [a](a.md) \u{2014} 表格默认给 xlsx\n", index);
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "memory/global/.memory.0011223344556677.tmp", .{}));
}

test "a note saved while its index cannot be written still counts as saved" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    // A directory where the index goes makes every index write fail.
    try f.tmp.dir.createDirPath(testing.io, "memory/global/MEMORY.md");
    var store = f.open();
    defer store.deinit();
    try testing.expect((try store.save(.global, "kept", sample, t0)) == .saved);
    try testing.expect(store.global.?.index_stale);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try store.view(arena.allocator(), .global, "kept.md")) == .ready);
    // Once the index can be written again, the next write brings it back.
    try f.tmp.dir.deleteTree(testing.io, "memory/global/MEMORY.md");
    _ = try store.save(.global, "next", sample, .{ .seconds = t0.seconds + 1 });
    try testing.expect(!store.global.?.index_stale);
    const index = try f.readFile("memory/global/MEMORY.md");
    defer testing.allocator.free(index);
    try testing.expectEqualStrings("- [next](next.md) \u{2014} 表格默认给 xlsx\n- [kept](kept.md) \u{2014} 表格默认给 xlsx\n", index);
}

test "interleaved writers: the later one with an old version is refused" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var store = f.open();
    defer store.deinit();
    const first = (try store.save(.global, "weekly", sample, t0)).saved;
    // Two Sessions save in one scope: both notes and both index lines stay.
    _ = try store.save(.global, "other", sample, t0);
    // A task updates the note; the user's delete over the old version fails.
    const second = (try store.update(.global, "weekly.md", first, .{ .type = .user, .description = "d", .text = "new" }, t0)).saved;
    try testing.expect((try store.delete(.global, "weekly.md", first)).conflict.eql(second));
    // The user deletes first; the task's update over the old version finds nothing.
    try testing.expect((try store.delete(.global, "weekly.md", second)) == .deleted);
    try testing.expect((try store.update(.global, "weekly.md", second, sample, t0)) == .missing);
    // Saving the same content again is a new note, with a new version.
    try testing.expect((try store.save(.global, "weekly", sample, t0)) == .saved);
    const index = try f.readFile("memory/global/MEMORY.md");
    defer testing.allocator.free(index);
    try testing.expectEqualStrings("- [other](other.md) \u{2014} 表格默认给 xlsx\n- [weekly](weekly.md) \u{2014} 表格默认给 xlsx\n", index);
}

test "a scope holds at most 100 notes" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var store = f.open();
    defer store.deinit();
    var name: [8]u8 = undefined;
    for (0..format.max_notes_per_scope) |i| {
        const id = try std.fmt.bufPrint(&name, "n{d}", .{i});
        try testing.expect((try store.save(.global, id, sample, t0)) == .saved);
    }
    try testing.expect((try store.save(.global, "one-more", sample, t0)) == .scope_full);
}

test "project scopes keep their label and load again" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const key = format.ProjectKey.of("C:\\Work\\Report");
    {
        var store = f.open();
        defer store.deinit();
        const target: Target = .{ .project = .{ .key = key, .root = "C:\\Work\\Report", .name = "年度报告" } };
        try testing.expect((try store.save(target, "clients", sample, t0)) == .saved);
    }
    var store = f.open();
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const listing = try store.list(arena.allocator());
    try testing.expectEqual(@as(usize, 2), listing.scopes.len);
    const project = listing.scopes[1];
    try testing.expect(project.scope.project.eql(key));
    try testing.expectEqualStrings("年度报告", project.name.?);
    try testing.expectEqualStrings("C:\\Work\\Report", project.root.?);
    try testing.expectEqual(@as(usize, 1), project.entries.len);
}

test "the switch: a damaged file is set aside for the product default" {
    for ([_][]const u8{ "{\"schema\":2,\"enabled\":false}", "" }) |damaged| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        try f.writeFile(f.settings().name, damaged);
        {
            var store = f.open();
            defer store.deinit();
            try testing.expect(store.enabled);
            try testing.expectEqual(SettingsState.default, store.settings);
            var copy: config_file.CopyName = undefined;
            try testing.expect(try config_file.findCopy(testing.io, f.root.path(), .memory, .unseen, &copy) != null);
            try testing.expectEqual(SettingsOutcome.saved, try store.setEnabled(false));
        }
        var store = f.open();
        defer store.deinit();
        try testing.expect(!store.enabled);
        try testing.expectEqual(SettingsState.saved, store.settings);
    }
}

test "the switch: a file that cannot be read is never written over" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.writeFile(f.settings().name, "{\"schema\":1,\"enabled\":false}");
    {
        var unreadable = try config_file.testing.Unreadable.hold(f.tmp.dir, f.settings().name);
        defer unreadable.release();
        var store = f.open();
        defer store.deinit();
        try testing.expectEqual(SettingsState.unreadable, store.settings);
        try testing.expectEqual(SettingsOutcome.unavailable, try store.setEnabled(true));
    }
    var store = f.open();
    defer store.deinit();
    try testing.expect(!store.enabled);
    try testing.expectEqual(SettingsState.saved, store.settings);
}

test "the switch: a write nobody could confirm is saved only when the file holds it" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var records: log.testing.Records = .{ .only = .@"memory.operation_failed" };
    {
        var store = f.openLogged(records.sink());
        defer store.deinit();
        {
            // Replaced, and then not confirmed.
            engine.testing.arm(.{ .step = .sync_parent, .action = .{ .fail = error.InUse } });
            defer engine.testing.disarm();
            try testing.expectEqual(SettingsOutcome.saved, try store.setEnabled(false));
        }
        try testing.expect(!store.enabled);
        try testing.expectEqual(@as(usize, 0), records.count);
        store.settings_file = config_file.testing.unwritten(f.settings());
        try testing.expectEqual(SettingsOutcome.failed, try store.setEnabled(true));
        try testing.expect(!store.enabled);
        try testing.expectEqual(@as(usize, 1), records.count);
        try records.expect(0, .@"memory.operation_failed", .@"error", .{ .operation = "settings", .stage = "sync_parent", .@"error" = "OutcomeUnknown", .cause = "outcome_unknown", .origin = "unknown" });
    }
    var store = f.open();
    defer store.deinit();
    try testing.expect(!store.enabled);
    try testing.expectEqual(SettingsState.saved, store.settings);
}

test "a write the file layer refuses is recorded with the step it stopped at" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var records: log.testing.Records = .{ .only = .@"memory.operation_failed" };
    var store = f.openLogged(records.sink());
    defer store.deinit();
    const saved = (try store.save(.global, "kept", sample, t0)).saved;
    {
        engine.testing.arm(.{ .step = .rename, .action = .{ .fail = error.InUse } });
        defer engine.testing.disarm();
        try testing.expect((try store.save(.global, "refused", sample, t0)) == .failed);
    }
    {
        engine.testing.arm(.{ .step = .write, .action = .{ .fail = error.NoSpace } });
        defer engine.testing.disarm();
        try testing.expect((try store.update(.global, "kept.md", saved, sample, t0)) == .failed);
    }
    {
        engine.testing.arm(.{ .step = .delete, .action = .{ .fail = error.AccessDenied } });
        defer engine.testing.disarm();
        try testing.expect((try store.delete(.global, "kept.md", saved)) == .failed);
    }
    try testing.expectEqual(@as(usize, 3), records.count);
    try records.expect(0, .@"memory.operation_failed", .@"error", .{ .operation = "save", .stage = "rename", .@"error" = "InUse", .cause = "in_use", .origin = "environment" });
    try records.expect(1, .@"memory.operation_failed", .@"error", .{ .operation = "update", .stage = "write", .@"error" = "NoSpace", .cause = "no_space", .origin = "environment" });
    try records.expect(2, .@"memory.operation_failed", .@"error", .{ .operation = "delete", .stage = "delete", .@"error" = "AccessDenied", .cause = "access_denied", .origin = "environment" });
}

test "a write whose outcome is unknown is recorded with why its last step failed" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var records: log.testing.Records = .{ .only = .@"memory.operation_failed" };
    var store = f.openLogged(records.sink());
    defer store.deinit();
    const saved = (try store.save(.global, "kept", sample, t0)).saved;
    {
        engine.testing.arm(.{ .step = .sync_parent, .action = .{ .fail = error.InUse } });
        defer engine.testing.disarm();
        try testing.expect((try store.save(.global, "late", sample, t0)) == .outcome_unknown);
    }
    {
        engine.testing.arm(.{ .step = .sync_parent, .action = .{ .fail = error.AccessDenied } });
        defer engine.testing.disarm();
        try testing.expect((try store.delete(.global, "kept.md", saved)) == .outcome_unknown);
    }
    // The store took what the disk holds: the new note, without the old one.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try store.view(arena.allocator(), .global, "late.md")) == .ready);
    try testing.expect((try store.view(arena.allocator(), .global, "kept.md")) == .missing);
    try testing.expectEqual(@as(usize, 2), records.count);
    try records.expect(0, .@"memory.operation_failed", .@"error", .{ .operation = "save", .stage = "sync_parent", .@"error" = "OutcomeUnknown", .cause = "in_use", .origin = "environment" });
    try records.expect(1, .@"memory.operation_failed", .@"error", .{ .operation = "delete", .stage = "sync_parent", .@"error" = "OutcomeUnknown", .cause = "access_denied", .origin = "environment" });
}

/// Another handle on the global scope's directory, as a second owner of
/// the directory could hold while MetaWork runs.
fn holdGlobal(f: *Fixture, access: std.os.windows.ACCESS_MASK, share: std.os.windows.FILE.SHARE) !std.os.windows.HANDLE {
    const w = std.os.windows;
    const global = try f.tmp.dir.openDir(testing.io, "memory/global", .{});
    defer global.close(testing.io);
    const same: [0]u16 = .{};
    var handle: w.HANDLE = undefined;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    const attributes: w.OBJECT.ATTRIBUTES = .{ .RootDirectory = global.handle, .ObjectName = @constCast(&w.UNICODE_STRING.init(&same)) };
    const status = w.ntdll.NtCreateFile(&handle, access, &attributes, &iosb, null, .{ .NORMAL = true }, share, .OPEN, .{ .DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT }, null, 0);
    if (status != .SUCCESS) return error.OpenFailed;
    return handle;
}

/// One that may delete the directory and shares everything.
fn holdGlobalForDelete(f: *Fixture) !std.os.windows.HANDLE {
    return holdGlobal(f, .{ .STANDARD = .{ .RIGHTS = .{ .DELETE = true }, .SYNCHRONIZE = true } }, .VALID_FLAGS);
}

test "notes save, change and go while another handle may delete their directory (Windows)" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var records: log.testing.Records = .{ .only = .@"memory.operation_failed" };
    var store = f.openLogged(records.sink());
    defer store.deinit();
    const held = try holdGlobalForDelete(&f);
    defer std.os.windows.CloseHandle(held);
    const saving = try store.save(.global, "weekly-report-recipient", sample, t0);
    try testing.expect(saving == .saved);
    const changed: format.Fields = .{ .type = .user, .description = "周报发给张三", .text = "用户的周报发给张三。" };
    const updating = try store.update(.global, "weekly-report-recipient.md", saving.saved, changed, t0);
    try testing.expect(updating == .saved);
    const updated = updating.saved;
    try testing.expect(!store.global.?.index_stale);
    const index = try f.readFile("memory/global/MEMORY.md");
    defer testing.allocator.free(index);
    try testing.expectEqualStrings("- [weekly-report-recipient](weekly-report-recipient.md) \u{2014} 周报发给张三\n", index);
    try testing.expect((try store.delete(.global, "weekly-report-recipient.md", updated)) == .deleted);
    try testing.expectEqual(@as(usize, 0), records.count);
}

test "a global write another handle keeps writers from is recorded as in use (Windows)" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var records: log.testing.Records = .{ .only = .@"memory.operation_failed" };
    var store = f.openLogged(records.sink());
    defer store.deinit();
    // Lists the directory and lets others read and delete it, not write:
    // the note lands, but no flush of the directory can open it.
    const held = try holdGlobal(&f, .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true } }, .STANDARD = .{ .SYNCHRONIZE = true } }, .{ .READ = true, .DELETE = true });
    defer std.os.windows.CloseHandle(held);
    try testing.expect((try store.save(.global, "weekly-report-recipient", sample, t0)) == .outcome_unknown);
    const note = try f.readFile("memory/global/weekly-report-recipient.md");
    defer testing.allocator.free(note);
    const index = try f.readFile("memory/global/MEMORY.md");
    defer testing.allocator.free(index);
    try testing.expectEqualStrings("- [weekly-report-recipient](weekly-report-recipient.md) \u{2014} 表格默认给 xlsx\n", index);
    try testing.expectEqual(@as(usize, 2), records.count);
    try records.expect(0, .@"memory.operation_failed", .@"error", .{ .operation = "save", .stage = "sync_parent", .@"error" = "OutcomeUnknown", .cause = "in_use", .origin = "environment" });
    try records.expect(1, .@"memory.operation_failed", .@"error", .{ .operation = "index", .stage = "sync_parent", .@"error" = "OutcomeUnknown", .cause = "in_use", .origin = "environment" });
}

/// Whether a handle has the right to list its directory.
fn mayList(handle: std.os.windows.HANDLE) !bool {
    const w = std.os.windows;
    var access: w.ACCESS_MASK = undefined;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    if (w.ntdll.NtQueryInformationFile(handle, &iosb, &access, @sizeOf(w.ACCESS_MASK), .Access) != .SUCCESS) return error.QueryFailed;
    return access.SPECIFIC.FILE_DIRECTORY.LIST;
}

test "the directory handles the store keeps cannot list their directory (Windows)" {
    // A directory listed through a handle MetaWork kept open was seen to
    // refuse, on Windows, every later flush of it: the store lists only
    // through handles it closes at once.
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const loaded = format.ProjectKey.of("C:\\Work\\Loaded");
    const made = format.ProjectKey.of("C:\\Work\\Made");
    {
        var store = f.open();
        defer store.deinit();
        try testing.expect((try store.save(.{ .project = .{ .key = loaded, .root = "C:\\Work\\Loaded", .name = "loaded" } }, "kept", sample, t0)) == .saved);
    }
    var store = f.open();
    defer store.deinit();
    try testing.expect((try store.save(.{ .project = .{ .key = made, .root = "C:\\Work\\Made", .name = "made" } }, "kept", sample, t0)) == .saved);
    try testing.expect((try store.save(.global, "kept", sample, t0)) == .saved);
    try testing.expect(!try mayList(store.root.?.handle));
    try testing.expect(!try mayList(store.global.?.dir.handle));
    try testing.expectEqual(@as(usize, 2), store.projects.items.len);
    for (store.projects.items) |state| try testing.expect(!try mayList(state.dir.handle));
    // The loaded scope was still read: its note is there.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try store.view(arena.allocator(), .{ .project = loaded }, "kept.md")) == .ready);
}
