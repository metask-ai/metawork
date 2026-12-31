//! Application settings the user decides: the display language, whether
//! automatic error reports go out, whether new Tasks are shared with
//! MetaCodes, whether the model setup introduction was handled, and which
//! accounts started using knowledge spaces. The Host keeps them in
//! `settings.json` (schema 1); the Renderer keeps none of them. A field that
//! is absent is one the user has not decided.
//!
//! Automatic error reports and sharing are off whenever the user's choice
//! cannot be known: when the store is unavailable, and after an undecodable file was
//! set aside. Only a user who never had a settings file gets the default,
//! on. A set-aside file leaves its copy in the directory, so a
//! later launch that finds no settings file still knows one existed. So does
//! one that finds a file without a word on sharing: an older release sets
//! aside a file that has one, and writes its own without it.

const std = @import("std");
const fs = @import("metawork_fs_contract");
const config_file = @import("config_file");
const log = @import("metawork_log_contract");

pub const schema: u32 = 1;
pub const max_file_bytes = 4096;

pub const Language = enum { @"en-US", @"zh-CN", pseudo };

/// The stored decisions. Null is "not decided".
pub const Values = struct {
    display_language: ?Language = null,
    automatic_error_reports: ?bool = null,
    model_setup_introduced: ?bool = null,
    share_new_tasks: ?bool = null,
    knowledge_accounts: KnowledgeAccounts = .{},
};

/// The Metask accounts that started using knowledge spaces, the newest last.
/// The file names an account by a digest. One that `capacity` others came
/// after is asked again.
pub const KnowledgeAccounts = struct {
    digests: [capacity]Digest = undefined,
    len: usize = 0,

    const capacity = 16;
    const Digest = [32]u8;

    fn digest(account: []const u8) Digest {
        var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(account, &hash, .{});
        return std.fmt.bytesToHex(hash[0..16].*, .lower);
    }

    fn slice(self: *const KnowledgeAccounts) []const Digest {
        return self.digests[0..self.len];
    }

    fn holds(self: *const KnowledgeAccounts, account: []const u8) bool {
        const wanted = digest(account);
        for (self.slice()) |held| if (std.mem.eql(u8, &held, &wanted)) return true;
        return false;
    }

    fn append(self: *KnowledgeAccounts, value: Digest) void {
        if (self.len == capacity) {
            std.mem.copyForwards(Digest, self.digests[0 .. capacity - 1], self.digests[1..]);
            self.len -= 1;
        }
        self.digests[self.len] = value;
        self.len += 1;
    }
};

/// What the Renderer and the feedback coordinator act on.
pub const View = struct {
    /// Null follows the system's languages.
    display_language: ?Language,
    automatic_error_reports: bool,
    model_setup_introduced: bool,
    /// False when the settings file cannot be used: changes are then refused
    /// rather than written over a file not understood.
    available: bool,
};

const Wire = struct {
    schema: u32,
    display_language: ?Language = null,
    automatic_error_reports: ?bool = null,
    model_setup_introduced: ?bool = null,
    share_new_tasks: ?bool = null,
    knowledge_accounts: ?[]const KnowledgeAccounts.Digest = null,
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
    log_sink: ?log.Sink,
    /// Null while the store is unavailable.
    file: ?config_file.File = null,
    values: Values = .{},
    /// Where the last failed write stopped, for the caller's log record.
    last_failure: ?fs.Diagnostic = null,

    /// Reads `file`, or takes why it cannot be used in this launch. Never
    /// fails: an unusable store is reported and stays unavailable.
    pub fn open(allocator: std.mem.Allocator, file: anyerror!config_file.File, log_sink: ?log.Sink) Store {
        var store: Store = .{ .allocator = allocator, .log_sink = log_sink };
        store.load(file) catch |err| {
            store.file = null;
            store.values = .{};
            log.storageOpenFailed(log_sink, .settings, err);
        };
        return store;
    }

    pub fn view(self: *const Store) View {
        return .{
            .display_language = self.values.display_language,
            .automatic_error_reports = self.automaticReportsAllowed(),
            .model_setup_introduced = self.values.model_setup_introduced orelse false,
            .available = self.file != null,
        };
    }

    /// Whether an automatic report may go out now. Unknown is no.
    pub fn automaticReportsAllowed(self: *const Store) bool {
        if (self.file == null) return false;
        return self.values.automatic_error_reports orelse true;
    }

    /// Whether a Task created now is to be shared with MetaCodes, where it can
    /// be. As for the reports: unknown is no.
    pub fn sharesNewTasks(self: *const Store) bool {
        if (self.file == null) return false;
        return self.values.share_new_tasks orelse true;
    }

    /// Whether `account` started using knowledge spaces.
    pub fn knowledgeStarted(self: *const Store, account: []const u8) bool {
        return self.values.knowledge_accounts.holds(account);
    }

    pub fn startKnowledge(self: *Store, account: []const u8) CommitError!void {
        if (self.knowledgeStarted(account)) return;
        var candidate = self.values;
        candidate.knowledge_accounts.append(KnowledgeAccounts.digest(account));
        try self.commit(candidate);
    }

    /// Writes `candidate`, then adopts it. A write that failed, or that
    /// nobody can say happened, changes nothing in memory.
    pub fn commit(self: *Store, candidate: Values) CommitError!void {
        self.last_failure = null;
        const file = self.file orelse return error.Unavailable;
        const bytes = try encode(self.allocator, candidate);
        defer self.allocator.free(bytes);
        var diagnostic: fs.Diagnostic = undefined;
        file.save(self.allocator, bytes, &diagnostic).check() catch |err| {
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
        if (self.file == null) return error.Unavailable;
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

    fn load(self: *Store, available: anyerror!config_file.File) !void {
        const file = try available;
        self.file = file;
        const bytes = try file.load(self.allocator, max_file_bytes) orelse return self.startWithoutFile();
        defer self.allocator.free(bytes);
        self.values = decode(self.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try file.setAside(err);
                return self.startWithoutFile();
            },
        };
        // The user may have turned sharing off in the file that was set aside.
        // Where nobody can say whether there is one, it is off as well.
        if (self.values.share_new_tasks == null and (file.hasCopy() catch true)) self.values.share_new_tasks = false;
    }

    /// A new user, or one whose file was set aside. The latter may have
    /// turned automatic reports or sharing off in the file just lost, so both
    /// are off.
    fn startWithoutFile(self: *Store) !void {
        if (!try self.file.?.hasCopy()) return;
        self.values = .{ .automatic_error_reports = false, .share_new_tasks = false };
        // Best effort: if this write fails, the copy keeps the next launch
        // from taking the user for a new one.
        self.commit(self.values) catch |err| {
            if (self.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{ .store = log.Store.settings, .stage = .replace, .reason = err, .origin = log.Origin.unknown });
        };
    }
};

pub fn encode(allocator: std.mem.Allocator, values: Values) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, Wire{
        .schema = schema,
        .display_language = values.display_language,
        .automatic_error_reports = values.automatic_error_reports,
        .model_setup_introduced = values.model_setup_introduced,
        .share_new_tasks = values.share_new_tasks,
        .knowledge_accounts = if (values.knowledge_accounts.len == 0) null else values.knowledge_accounts.slice(),
    }, .{ .emit_null_optional_fields = false });
}

/// Strict: an unknown field or another schema is not understood, and nothing
/// in it is trusted.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Values {
    const parsed = try std.json.parseFromSlice(Wire, allocator, bytes, .{ .ignore_unknown_fields = false });
    defer parsed.deinit();
    if (parsed.value.schema != schema) return error.UnsupportedSchema;
    var knowledge_accounts: KnowledgeAccounts = .{};
    for (parsed.value.knowledge_accounts orelse &.{}) |account| knowledge_accounts.append(account);
    return .{
        .knowledge_accounts = knowledge_accounts,
        .display_language = parsed.value.display_language,
        .automatic_error_reports = parsed.value.automatic_error_reports,
        .model_setup_introduced = parsed.value.model_setup_introduced,
        .share_new_tasks = parsed.value.share_new_tasks,
    };
}

const testing = std.testing;
const fs_engine = @import("metawork_fs_engine");
const file_name = config_file.Config.settings.fileName();

/// The store of a test whose settings file is in `directory`, borrowed.
pub fn openForTest(files: fs.Files, directory: []const u8, log_sink: ?log.Sink) Store {
    var file = config_file.testing.file(.settings, directory);
    file.files = files;
    file.log_sink = log_sink;
    return Store.open(testing.allocator, file, log_sink);
}

const Fixture = struct {
    tmp: testing.TmpDir,
    engine: fs_engine.Engine,
    directory: config_file.testing.Directory,

    fn init(self: *Fixture) void {
        self.tmp = testing.tmpDir(.{ .iterate = true });
        self.engine.init(testing.io);
        self.directory = config_file.testing.Directory.of(self.tmp.dir) catch unreachable;
    }

    fn deinit(self: *Fixture) void {
        self.engine.deinit();
        self.tmp.cleanup();
    }

    fn open(self: *Fixture) Store {
        return openForTest(self.engine.files(0), self.directory.path(), null);
    }

    fn writeSettings(self: *Fixture, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = bytes });
    }

    /// Something is in the file's place that no store can read.
    fn block(self: *Fixture) !void {
        try self.tmp.dir.createDir(testing.io, file_name, .default_dir);
    }

    fn quarantineCount(self: *Fixture) !usize {
        var it = self.tmp.dir.iterate();
        var count: usize = 0;
        while (try it.next(testing.io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, ".unseen.quarantine")) count += 1;
        }
        return count;
    }
};

test "settings: a user who never had a settings file sends automatic reports" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    var store = fixture.open();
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
        try store.commit(.{ .display_language = .@"zh-CN", .automatic_error_reports = false });
    }
    var store = fixture.open();
    try testing.expectEqual(Language.@"zh-CN", store.view().display_language.?);
    try testing.expect(!store.automaticReportsAllowed());
    try testing.expect(store.values.model_setup_introduced == null);
    const bytes = try fixture.tmp.dir.readFileAlloc(testing.io, file_name, testing.allocator, .limited(max_file_bytes));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("{\"schema\":1,\"display_language\":\"zh-CN\",\"automatic_error_reports\":false}", bytes);
}

test "settings: an account that started knowledge spaces stays started, and no other one has" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    {
        var store = fixture.open();
        try testing.expect(!store.knowledgeStarted("7"));
        try store.startKnowledge("7");
        try store.startKnowledge("7");
    }
    var store = fixture.open();
    try testing.expect(store.knowledgeStarted("7") and !store.knowledgeStarted("8"));
    try testing.expectEqual(1, store.values.knowledge_accounts.len);
    for (0..KnowledgeAccounts.capacity) |index| {
        var name: [8]u8 = undefined;
        try store.startKnowledge(std.fmt.bufPrint(&name, "other{d}", .{index}) catch unreachable);
    }
    try testing.expect(!store.knowledgeStarted("7") and store.knowledgeStarted("other0"));
}

test "settings: new Tasks are shared until the user says otherwise, and not where that cannot be known" {
    {
        var fixture: Fixture = undefined;
        fixture.init();
        defer fixture.deinit();
        {
            var store = fixture.open();
            try testing.expect(store.sharesNewTasks());
            try store.commit(.{ .display_language = .@"en-US" });
            try testing.expect(store.sharesNewTasks());
            var next = store.values;
            next.share_new_tasks = false;
            try store.commit(next);
        }
        var store = fixture.open();
        try testing.expect(!store.sharesNewTasks());
        try testing.expect(store.automaticReportsAllowed());
        var next = store.values;
        next.share_new_tasks = true;
        try store.commit(next);
        try testing.expect(store.sharesNewTasks());
    }
    // A file that was lost may have said no. It stays off until it is said again.
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.writeSettings("not json");
    for (0..2) |_| {
        const store = fixture.open();
        try testing.expect(!store.sharesNewTasks());
        try testing.expectEqual(false, store.values.share_new_tasks.?);
    }
    var blocked: Fixture = undefined;
    blocked.init();
    defer blocked.deinit();
    try blocked.block();
    const store = blocked.open();
    try testing.expect(!store.sharesNewTasks());
}

test "settings: sharing that was turned off stays off after an older release has written the settings" {
    // What it leaves: the file it could not read beside its own, which has only
    // what it knows. The language stands for whatever the user chose there.
    const older = "{\"schema\":1,\"display_language\":\"zh-CN\",\"automatic_error_reports\":false}";
    for ([_]bool{ true, false }) |set_aside| {
        errdefer std.debug.print("a file was set aside: {}\n", .{set_aside});
        var fixture: Fixture = undefined;
        fixture.init();
        defer fixture.deinit();
        if (set_aside) {
            {
                var store = fixture.open();
                try store.commit(.{ .share_new_tasks = false });
            }
            // The older release takes the field for damage. Any other does here.
            const saved = try fixture.tmp.dir.readFileAlloc(testing.io, file_name, testing.allocator, .limited(max_file_bytes));
            defer testing.allocator.free(saved);
            const unreadable = try std.mem.concat(testing.allocator, u8, &.{ saved, "}" });
            defer testing.allocator.free(unreadable);
            try fixture.writeSettings(unreadable);
            _ = fixture.open();
            try testing.expectEqual(1, try fixture.quarantineCount());
        }
        try fixture.writeSettings(older);
        {
            var store = fixture.open();
            try testing.expectEqual(!set_aside, store.sharesNewTasks());
            // Nothing else of the file is doubted.
            try testing.expectEqual(Language.@"zh-CN", store.view().display_language.?);
            // Another choice writes it down with the rest.
            var next = store.values;
            next.display_language = .@"en-US";
            try store.commit(next);
            try testing.expectEqual(!set_aside, store.sharesNewTasks());
            // And the user can turn it on again, for good.
            next.share_new_tasks = true;
            try store.commit(next);
        }
        const store = fixture.open();
        try testing.expect(store.sharesNewTasks());
        try testing.expectEqual(@as(usize, @intFromBool(set_aside)), try fixture.quarantineCount());
    }
}

test "settings: a damaged file is set aside and automatic reports turn off" {
    for ([_][]const u8{
        "{\"schema\":1,\"automatic_error_reports\":true,\"unknown\":1}",
        "",
        &(.{' '} ** (max_file_bytes + 1)),
    }) |damaged| {
        var fixture: Fixture = undefined;
        fixture.init();
        defer fixture.deinit();
        try fixture.writeSettings(damaged);
        {
            var store = fixture.open();
            try testing.expect(store.view().available);
            try testing.expect(!store.automaticReportsAllowed());
            try testing.expect(!store.view().automatic_error_reports);
        }
        try testing.expectEqual(@as(usize, 1), try fixture.quarantineCount());
        // The off decision was written, so it holds on the next launch.
        const store = fixture.open();
        try testing.expectEqual(false, store.values.automatic_error_reports.?);
    }
}

test "settings: a file that cannot be read is never written over" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    const saved = "{\"schema\":1,\"automatic_error_reports\":false}";
    try fixture.writeSettings(saved);
    const dir = fixture.tmp.dir;
    {
        var unreadable = try config_file.testing.Unreadable.hold(dir, file_name);
        defer unreadable.release();
        var store = fixture.open();
        try testing.expect(!store.view().available);
        try testing.expect(!store.automaticReportsAllowed());
        try testing.expectError(error.Unavailable, store.commit(.{ .automatic_error_reports = true }));
    }
    const kept = try dir.readFileAlloc(testing.io, file_name, testing.allocator, .limited(max_file_bytes));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(saved, kept);
    try testing.expectEqual(@as(usize, 0), try fixture.quarantineCount());
}

test "settings: a set-aside file keeps automatic reports off even when the rewrite was lost" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.writeSettings("not json");
    _ = fixture.open();
    // As if the rewrite after setting it aside had failed.
    try fixture.tmp.dir.deleteFile(testing.io, file_name);
    var store = fixture.open();
    try testing.expect(!store.automaticReportsAllowed());
    // A choice the user makes again is kept.
    try store.commit(.{ .automatic_error_reports = true });
    try testing.expect(store.automaticReportsAllowed());
}

test "settings: another schema or an unknown language is not understood" {
    try testing.expectError(error.UnsupportedSchema, decode(testing.allocator, "{\"schema\":2}"));
    for ([_][]const u8{
        "{\"schema\":1,\"display_language\":\"fr-FR\"}",
        "{\"display_language\":\"en-US\"}",
        "{\"schema\":1,\"automatic_error_reports\":\"false\"}",
    }) |bytes| {
        if (decode(testing.allocator, bytes)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "settings: an unavailable store refuses changes and sends no automatic reports" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.block();
    var store = fixture.open();
    try testing.expect(!store.view().available);
    try testing.expect(!store.automaticReportsAllowed());
    try testing.expectError(error.Unavailable, store.commit(.{ .model_setup_introduced = true }));
}

test "settings: a change that cannot be written is recorded once with where it stopped and why" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    var records: log.testing.Records = .{ .only = .@"settings.operation_failed" };
    var store = openForTest(fixture.engine.files(0), fixture.directory.path(), records.sink());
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
    try blocked.block();
    var unavailable = openForTest(blocked.engine.files(0), blocked.directory.path(), records.sink());
    unavailable.recordCommitFailure(.update, error.Unavailable);
    try testing.expectEqual(@as(usize, 1), records.count);
}

test "settings: a change nobody could confirm is kept by the next one when the file holds it" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    var store = fixture.open();
    {
        // Replaced, and then not confirmed.
        fs_engine.testing.arm(.{ .step = .sync_parent, .action = .{ .fail = error.InUse } });
        defer fs_engine.testing.disarm();
        try store.commit(.{ .automatic_error_reports = false });
    }
    try testing.expect(!store.automaticReportsAllowed());
    var next = store.values;
    next.display_language = .@"zh-CN";
    try store.commit(next);
    // The file holds something else: not saved, and nothing is adopted.
    const file = store.file.?;
    store.file = config_file.testing.unwritten(file);
    next.automatic_error_reports = true;
    try testing.expectError(error.OutcomeUnknown, store.commit(next));
    try testing.expectEqual(fs.Step.sync_parent, store.last_failure.?.step);
    try testing.expect(!store.automaticReportsAllowed());
    const reopened = fixture.open();
    try testing.expectEqual(false, reopened.values.automatic_error_reports.?);
    try testing.expectEqual(Language.@"zh-CN", reopened.values.display_language.?);
}

test "settings: values carried over fill only what the user has not decided" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    var store = fixture.open();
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
    try testing.expect(reopened.automaticReportsAllowed());
}

test "settings: values carried over are refused while nothing can be recorded" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.block();
    var store = fixture.open();
    try testing.expectError(error.Unavailable, store.fillUndecided(.{ .automatic_error_reports = false }));
}
