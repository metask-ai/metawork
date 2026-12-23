//! Application settings the user decides: the display language, whether
//! automatic error reports go out, and whether the model setup introduction
//! was handled. The Host keeps them in `<data>/settings/settings.json`
//! (schema 1) through the Foundation fs port; the Renderer keeps none of
//! them. A field that is absent is one the user has not decided.
//!
//! Automatic error reports are off whenever the user's choice cannot be
//! known: when the store is unavailable, and after an undecodable file was
//! set aside. Only a user who never had a settings file gets the default,
//! on. A set-aside file leaves its quarantine copy in the directory, so a
//! later launch that finds no settings file still knows one existed.

const std = @import("std");
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");
const data_directories = @import("data_directories.zig");

pub const directory_name = data_directories.Directory.settings.name();
pub const file_name = "settings.json";
pub const schema: u32 = 1;
pub const max_file_bytes = 4096;

const prefix = fs.Prefix.init("settings");
const quarantine_stem = ".settings.";
const quarantine_suffix = ".quarantine";

pub const Language = enum { @"en-US", @"zh-CN", pseudo };

/// The stored decisions. Null is "not decided".
pub const Values = struct {
    display_language: ?Language = null,
    automatic_error_reports: ?bool = null,
    model_setup_introduced: ?bool = null,
};

/// What the Renderer and the feedback coordinator act on.
pub const View = struct {
    /// Null follows the system's languages.
    display_language: ?Language,
    automatic_error_reports: bool,
    model_setup_introduced: bool,
    /// False when the settings directory or file cannot be used: changes
    /// are then refused rather than written over a file not understood.
    available: bool,
};

const Wire = struct {
    schema: u32,
    display_language: ?Language = null,
    automatic_error_reports: ?bool = null,
    model_setup_introduced: ?bool = null,
};

pub const CommitError = error{ Unavailable, OutOfMemory } || fs.Error;

/// Who acts on a settings write that failed. The disk, its permissions and
/// other programs holding the file are the user's environment; misuse of
/// the file layer is MetaWork's own.
fn commitOrigin(err: CommitError) log.Origin {
    return switch (err) {
        error.NoSpace, error.AccessDenied, error.Busy, error.InUse, error.CrossDevice, error.NotFound, error.WrongKind, error.Unsupported => .environment,
        error.Unavailable, error.OutOfMemory, error.InvalidName, error.AlreadyExists, error.NotEmpty, error.HeldByThisProcess, error.Cancelled, error.Closed => .internal,
        error.Failed, error.OutcomeUnknown => .unknown,
    };
}

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    files: fs.Files,
    log_sink: ?log.Sink,
    /// The settings directory; null while the store is unavailable.
    dir: ?std.Io.Dir = null,
    values: Values = .{},
    /// Where the last failed write stopped, for the caller's log record.
    last_failure: ?fs.Diagnostic = null,

    /// Opens or creates the settings directory at the absolute `directory`
    /// and reads the file. Never fails: an unusable store is reported and
    /// stays unavailable.
    pub fn open(
        allocator: std.mem.Allocator,
        io: std.Io,
        files: fs.Files,
        directory: []const u8,
        log_sink: ?log.Sink,
    ) Store {
        var store: Store = .{ .allocator = allocator, .io = io, .files = files, .log_sink = log_sink };
        store.load(directory) catch |err| {
            if (store.dir) |dir| dir.close(io);
            store.dir = null;
            store.values = .{};
            log.storageOpenFailed(log_sink, .settings, err);
        };
        return store;
    }

    pub fn deinit(self: *Store) void {
        if (self.dir) |dir| dir.close(self.io);
        self.* = undefined;
    }

    pub fn view(self: *const Store) View {
        return .{
            .display_language = self.values.display_language,
            .automatic_error_reports = self.automaticReportsAllowed(),
            .model_setup_introduced = self.values.model_setup_introduced orelse false,
            .available = self.dir != null,
        };
    }

    /// Whether an automatic report may go out now. Unknown is no.
    pub fn automaticReportsAllowed(self: *const Store) bool {
        if (self.dir == null) return false;
        return self.values.automatic_error_reports orelse true;
    }

    /// Writes `candidate` durably, then adopts it. A failed write changes
    /// nothing in memory.
    pub fn commit(self: *Store, candidate: Values) CommitError!void {
        self.last_failure = null;
        const dir = self.dir orelse return error.Unavailable;
        const bytes = try encode(self.allocator, candidate);
        defer self.allocator.free(bytes);
        var diagnostic: fs.Diagnostic = undefined;
        self.files.replace(self.io, dir, file_name, prefix, bytes, &diagnostic) catch |err| {
            self.last_failure = diagnostic;
            return err;
        };
        self.values = candidate;
    }

    /// The one record a settings change the user made leaves when it could
    /// not be written. A store that never opened was reported then.
    pub fn recordCommitFailure(self: *const Store, operation: enum { update, import_legacy }, err: CommitError) void {
        if (err == error.Unavailable) return;
        const sink = self.log_sink orelse return;
        sink.record(.@"error", .@"settings.operation_failed", .{
            .operation = operation,
            .stage = if (self.last_failure) |failure| failure.step else null,
            .@"error" = err,
            .origin = commitOrigin(err),
        });
    }

    /// Records what `values` decides wherever the user has not decided
    /// yet; a decision already held is never replaced. For values carried
    /// over from somewhere the user decided before (an older release's
    /// storage). Unavailable when nothing can be recorded.
    pub fn fillUndecided(self: *Store, values: Values) CommitError!void {
        if (self.dir == null) return error.Unavailable;
        var candidate = self.values;
        var changed = false;
        inline for (.{ "display_language", "automatic_error_reports", "model_setup_introduced" }) |field| {
            if (@field(candidate, field) == null) if (@field(values, field)) |value| {
                @field(candidate, field) = value;
                changed = true;
            };
        }
        if (changed) try self.commit(candidate);
    }

    fn load(self: *Store, directory: []const u8) !void {
        self.dir = try data_directories.open(self.io, self.files, directory, .{ .iterate = true });
        const dir = self.dir.?;
        _ = self.files.sweep(self.io, dir, prefix);
        const file = self.files.openFile(self.io, dir, file_name, .{}, null) catch |err| switch (err) {
            error.NotFound => {
                // No file: a new user, unless an earlier one was set aside.
                if (try hasQuarantine(self.io, dir)) self.values = .{ .automatic_error_reports = false };
                return;
            },
            else => return err,
        };
        var buffer: [max_file_bytes + 1]u8 = undefined;
        const count = blk: {
            defer file.close(self.io);
            break :blk try file.readPositionalAll(self.io, &buffer, 0);
        };
        self.values = decode(self.allocator, buffer[0..count]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.quarantine(err),
        };
    }

    /// Sets the undecodable file aside, then records automatic reports as
    /// off: the user may have turned them off in the file just lost.
    fn quarantine(self: *Store, reason: anyerror) !void {
        const dir = self.dir.?;
        var random: [16]u8 = undefined;
        try std.Io.randomSecure(self.io, &random);
        var name_storage: [quarantine_stem.len + 32 + quarantine_suffix.len]u8 = undefined;
        const name = std.fmt.bufPrint(&name_storage, quarantine_stem ++ "{s}" ++ quarantine_suffix, .{std.fmt.bytesToHex(random, .lower)}) catch unreachable;
        try self.files.move(self.io, dir, file_name, dir, name, .exclusive, null);
        if (self.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{ .store = log.Store.settings, .stage = .decode, .reason = reason, .origin = log.Origin.unknown });
        self.values = .{ .automatic_error_reports = false };
        // Best effort: if this write fails, the quarantine copy keeps the
        // next launch from taking the user for a new one.
        self.commit(self.values) catch |err| {
            if (self.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{ .store = log.Store.settings, .stage = .replace, .reason = err, .origin = log.Origin.unknown });
        };
    }
};

fn hasQuarantine(io: std.Io, dir: std.Io.Dir) !bool {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (isQuarantineName(entry.name)) return true;
    }
    return false;
}

fn isQuarantineName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, quarantine_stem) and std.mem.endsWith(u8, name, quarantine_suffix) and
        name.len > quarantine_stem.len + quarantine_suffix.len;
}

pub fn encode(allocator: std.mem.Allocator, values: Values) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, Wire{
        .schema = schema,
        .display_language = values.display_language,
        .automatic_error_reports = values.automatic_error_reports,
        .model_setup_introduced = values.model_setup_introduced,
    }, .{ .emit_null_optional_fields = false });
}

/// Strict: an unknown field, another schema or an oversized file is not
/// understood, and nothing in it is trusted.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Values {
    if (bytes.len > max_file_bytes) return error.SettingsTooLarge;
    const parsed = try std.json.parseFromSlice(Wire, allocator, bytes, .{ .ignore_unknown_fields = false });
    defer parsed.deinit();
    if (parsed.value.schema != schema) return error.UnsupportedSchema;
    return .{
        .display_language = parsed.value.display_language,
        .automatic_error_reports = parsed.value.automatic_error_reports,
        .model_setup_introduced = parsed.value.model_setup_introduced,
    };
}

const testing = std.testing;
const fs_engine = @import("metawork_fs_engine");

/// The store of a test whose data directory is `data_root`.
pub fn openForTest(files: fs.Files, data_root: std.Io.Dir, log_sink: ?log.Sink) Store {
    const root = data_root.realPathFileAlloc(testing.io, ".", testing.allocator) catch unreachable;
    defer testing.allocator.free(root);
    const directory = data_directories.path(testing.allocator, root, .settings) catch unreachable;
    defer testing.allocator.free(directory);
    return Store.open(testing.allocator, testing.io, files, directory, log_sink);
}

const Fixture = struct {
    tmp: testing.TmpDir,
    engine: fs_engine.Engine,

    fn init(self: *Fixture) void {
        self.tmp = testing.tmpDir(.{});
        self.engine.init(testing.io);
    }

    fn deinit(self: *Fixture) void {
        self.engine.deinit();
        self.tmp.cleanup();
    }

    fn open(self: *Fixture) Store {
        return openForTest(self.engine.files(0), self.tmp.dir, null);
    }

    fn writeSettings(self: *Fixture, bytes: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, directory_name);
        var dir = try self.tmp.dir.openDir(testing.io, directory_name, .{});
        defer dir.close(testing.io);
        try dir.writeFile(testing.io, .{ .sub_path = file_name, .data = bytes });
    }

    fn quarantineCount(self: *Fixture) !usize {
        var dir = try self.tmp.dir.openDir(testing.io, directory_name, .{ .iterate = true });
        defer dir.close(testing.io);
        var it = dir.iterate();
        var count: usize = 0;
        while (try it.next(testing.io)) |entry| {
            if (isQuarantineName(entry.name)) count += 1;
        }
        return count;
    }
};

test "settings: a user who never had a settings file sends automatic reports" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    var store = fixture.open();
    defer store.deinit();
    const view = store.view();
    try testing.expect(view.available);
    try testing.expect(view.automatic_error_reports);
    try testing.expect(view.display_language == null);
    try testing.expect(!view.model_setup_introduced);
}

test "settings: decisions survive a reopen and absent fields stay undecided" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    {
        var store = fixture.open();
        defer store.deinit();
        try store.commit(.{ .display_language = .@"zh-CN", .automatic_error_reports = false });
    }
    var store = fixture.open();
    defer store.deinit();
    try testing.expectEqual(Language.@"zh-CN", store.view().display_language.?);
    try testing.expect(!store.automaticReportsAllowed());
    try testing.expect(store.values.model_setup_introduced == null);
    const bytes = try fixture.tmp.dir.readFileAlloc(testing.io, directory_name ++ "/" ++ file_name, testing.allocator, .limited(max_file_bytes));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("{\"schema\":1,\"display_language\":\"zh-CN\",\"automatic_error_reports\":false}", bytes);
}

test "settings: an undecodable file is set aside and automatic reports turn off" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.writeSettings("{\"schema\":1,\"automatic_error_reports\":true,\"unknown\":1}");
    {
        var store = fixture.open();
        defer store.deinit();
        try testing.expect(store.view().available);
        try testing.expect(!store.automaticReportsAllowed());
        try testing.expect(!store.view().automatic_error_reports);
    }
    try testing.expectEqual(@as(usize, 1), try fixture.quarantineCount());
    // The off decision was written, so it holds on the next launch.
    var store = fixture.open();
    defer store.deinit();
    try testing.expectEqual(false, store.values.automatic_error_reports.?);
}

test "settings: a set-aside file keeps automatic reports off even when the rewrite was lost" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.writeSettings("not json");
    {
        var store = fixture.open();
        defer store.deinit();
    }
    // As if the rewrite after the quarantine had failed.
    try fixture.tmp.dir.deleteFile(testing.io, directory_name ++ "/" ++ file_name);
    var store = fixture.open();
    defer store.deinit();
    try testing.expect(!store.automaticReportsAllowed());
    // A choice the user makes again is kept.
    try store.commit(.{ .automatic_error_reports = true });
    try testing.expect(store.automaticReportsAllowed());
}

test "settings: another schema, an unknown language or an oversized file is not understood" {
    try testing.expectError(error.UnsupportedSchema, decode(testing.allocator, "{\"schema\":2}"));
    for ([_][]const u8{
        "{\"schema\":1,\"display_language\":\"fr-FR\"}",
        "{\"display_language\":\"en-US\"}",
        "{\"schema\":1,\"automatic_error_reports\":\"false\"}",
    }) |bytes| {
        if (decode(testing.allocator, bytes)) |_| return error.TestUnexpectedResult else |_| {}
    }
    const large = [_]u8{' '} ** (max_file_bytes + 1);
    try testing.expectError(error.SettingsTooLarge, decode(testing.allocator, &large));
}

test "settings: an unavailable store refuses changes and sends no automatic reports" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    // A file where the settings directory belongs.
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = directory_name, .data = "" });
    var store = fixture.open();
    defer store.deinit();
    try testing.expect(!store.view().available);
    try testing.expect(!store.automaticReportsAllowed());
    try testing.expectError(error.Unavailable, store.commit(.{ .model_setup_introduced = true }));
}

test "settings: a change that cannot be written is recorded once with where it stopped and why" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    var records: log.testing.Records = .{ .only = .@"settings.operation_failed" };
    var store = openForTest(fixture.engine.files(0), fixture.tmp.dir, records.sink());
    defer store.deinit();
    {
        fs_engine.testing.arm(.{ .step = .write, .action = .{ .fail = error.NoSpace } });
        defer fs_engine.testing.disarm();
        const failed = store.commit(.{ .display_language = .@"zh-CN" });
        try testing.expectError(error.NoSpace, failed);
        store.recordCommitFailure(.update, error.NoSpace);
    }
    // Nothing changed in memory, and the next write succeeds unrecorded.
    try testing.expectEqual(@as(?Language, null), store.values.display_language);
    try store.commit(.{ .display_language = .@"zh-CN" });
    try testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"settings.operation_failed", .@"error", .{ .operation = "update", .stage = "write", .@"error" = "NoSpace", .origin = "environment" });

    // A store that never opened was reported then; refusing changes now is
    // not another failure.
    var blocked: Fixture = undefined;
    blocked.init();
    defer blocked.deinit();
    try blocked.tmp.dir.writeFile(testing.io, .{ .sub_path = directory_name, .data = "" });
    var unavailable = openForTest(blocked.engine.files(0), blocked.tmp.dir, records.sink());
    defer unavailable.deinit();
    unavailable.recordCommitFailure(.update, error.Unavailable);
    try testing.expectEqual(@as(usize, 1), records.count);
}

test "settings: values carried over fill only what the user has not decided" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    var store = fixture.open();
    defer store.deinit();
    try store.commit(.{ .display_language = .@"en-US" });
    try store.fillUndecided(.{ .display_language = .@"zh-CN", .automatic_error_reports = false, .model_setup_introduced = true });
    try testing.expectEqual(Language.@"en-US", store.values.display_language.?);
    try testing.expect(!store.automaticReportsAllowed());
    try testing.expect(store.view().model_setup_introduced);
    // Nothing left undecided: a second fill writes nothing and changes nothing.
    try store.commit(.{ .display_language = .@"en-US", .automatic_error_reports = true, .model_setup_introduced = true });
    try store.fillUndecided(.{ .automatic_error_reports = false });
    try testing.expect(store.automaticReportsAllowed());
    var reopened = fixture.open();
    defer reopened.deinit();
    try testing.expect(reopened.automaticReportsAllowed());
}

test "settings: values carried over are refused while nothing can be recorded" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = directory_name, .data = "" });
    var store = fixture.open();
    defer store.deinit();
    try testing.expectError(error.Unavailable, store.fillUndecided(.{ .automatic_error_reports = false }));
}
