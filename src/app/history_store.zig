//! Application owns files and the concrete connection. Product owns the schema,
//! row reconciliation and witness; the old store is only an import source/lock.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("metawork_log_contract");
const sql = @import("metawork_storage_sql");
const sqlite = @import("metawork_storage_sqlite");
const product = @import("metawork_product_control");
const wire = @import("metawork_product_task").history;
pub const file_name = "workbench-history.sqlite";
const import_name = ".workbench-history.import.sqlite";
const recovery_prefix = ".workbench-history.sqlite-recovery.";
/// Empty. There while the last start could not read the history.
const unread_name = ".workbench-history.unread";
const Credential = struct {
    bytes: [4096]u8 = @splat(0),
    length: usize = 0,
    retained: bool = false,
    pending: bool = false,
    memory_pending: bool = false,
};

test "SQLite history file names are ones a command is asked about" {
    const places = product.sensitive_places;
    for ([_]places.Platform{ .windows, .macos }) |platform| {
        for ([_][]const u8{ file_name, file_name ++ "-wal", import_name, recovery_prefix, wire.file_name }) |name|
            try std.testing.expectEqual(places.Id.metawork_data, places.commandPlace(platform, name));
    }
}

test "SQLite history retains more than 128 credentials without truncating security checks" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "renewal-fixture-139");
    const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    var buffers: [140][32]u8 = undefined;
    var values: [140][]const u8 = undefined;
    for (&buffers, &values, 0..) |*buffer, *value, index| {
        value.* = try std.fmt.bufPrint(buffer, "renewal-fixture-{d}", .{index});
    }
    try std.testing.expect(store.syncCredentials(&values, true, .{}).ready.?);
    try std.testing.expectEqual(@as(usize, 140), store.credentials.items.len);
    try std.testing.expectEqual(wire.Commit.failed, commitFixture(&store, bytes, true));
    const loaded = try product.loadHistory(arena.allocator(), a, store.database.?.capability(), store.limits);
    try std.testing.expect(!try wire.security.contains(a, loaded.value, values[139]));
    try std.testing.expect(!store.syncCredentials(values[0..1], false, .{}).ready.?);
    try std.testing.expectEqual(@as(usize, 140), store.credentials.items.len);
    try std.testing.expect(store.syncCredentials(&.{}, true, .{}).ready.?);
    try std.testing.expectEqual(@as(usize, 0), store.credentials.items.len);
}

test "SQLite history credential allocation failures keep security incomplete" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    for (0..2) |fail_index| {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        store.allocator = failing.allocator();
        store.registerCredential("renewal-fixture", true);
        store.allocator = a;
        try std.testing.expect(store.credential_capacity_failed);
        try std.testing.expectEqual(@as(usize, 0), store.credentials.items.len);
    }
}

test "SQLite history pending maintenance owns a credential after its execution copy retires" {
    const a = std.testing.allocator;
    const secret = "retired-execution-fixture";
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, secret);
    const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    const execution_copy = try a.dupe(u8, secret);
    defer a.free(execution_copy);
    // Failure to prepare the SQL maintenance transaction leaves it pending.
    store.random_fault = true;
    try std.testing.expect(!store.syncCredentials(&.{execution_copy}, true, .{}).ready.?);
    std.crypto.secureZero(u8, execution_copy);
    try std.testing.expect(!store.syncCredentials(&.{}, true, .{}).ready.?);
    try std.testing.expectEqual(@as(usize, 1), store.credentials.items.len);
    const held = store.credentials.items[0];
    try std.testing.expect(!held.retained and held.pending);
    try std.testing.expectEqualStrings(secret, held.bytes[0..held.length]);
    store.random_fault = false;
    try std.testing.expect(store.syncCredentials(&.{}, true, .{}).ready.?);
    try std.testing.expectEqual(@as(usize, 0), store.credentials.items.len);
    const loaded = try product.loadHistory(arena.allocator(), a, store.database.?.capability(), store.limits);
    try std.testing.expect(!try wire.security.contains(a, loaded.value, secret));
}

pub const Store = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    legacy: wire.FileStore,
    path: []u8,
    limits: wire.Limits,
    /// The database, its repository and every commit or readback in flight.
    /// Held for disk I/O, sometimes by the approval lane.
    mutex: std.Io.Mutex = .init,
    /// The known credentials, their capacity fact and the security epoch.
    /// Never held for disk I/O. Whoever holds `mutex` may take this lock to
    /// read them; the reverse order is never taken.
    credential_mutex: std.Io.Mutex = .init,
    /// A credential change found `mutex` held: its holder runs the disk
    /// maintenance before it releases the lock. Set before the change tries
    /// the lock a second time; the holder looks again after it releases, so
    /// a request made while it let go is never lost.
    maintenance_due: std.atomic.Value(bool) = .init(false),
    database: ?*sqlite.Database = null,
    initial_migrations_applied: u32 = 0,
    repository: ?product.HistoryRepository = null,
    digest_key: product.HistoryRepository.DigestKey,
    pending: ?product.PreparedHistoryCommit = null,
    pending_publication: ?[32]u8 = null,
    incompatible: bool = false,
    /// The history on disk was not taken: no commit, maintenance or other
    /// write may reach it. Only a recovery replaces it.
    restore_failed: bool = true,
    /// With `restore_failed`: what is on disk was read and cannot be used.
    /// Otherwise it only could not be read, which says nothing about it.
    damaged: bool = false,
    /// With `restore_failed`: the start before this one could not read the
    /// history either.
    unread_before: bool = false,
    /// The history migrations this build knows; a test sets an older prefix
    /// to act as a build from before a migration.
    migrations: []const sql.Migration = product.history_migrations,
    // Pointees stay stable and are securely cleared before freeing. Growing
    // the pointer index never reallocates a buffer containing secret bytes.
    credentials: std.ArrayList(*Credential) = .empty,
    credential_capacity_failed: bool = false,
    publish_sync_fault: bool = false,
    /// Why opening the file fails, as a full disk or a lack of memory would.
    open_fault: ?anyerror = null,
    random_fault: bool = false,
    security_epoch: u64 = 1,
    requires_reopen: bool = false,
    legacy_import_failed: bool = false,
    import_degraded: bool = false,
    recovery_fault: enum { none, after_close, after_quarantine } = .none,
    /// A move of the whole data root that the paths this history recorded
    /// have not followed yet. Set before `load`, which applies it through
    /// Product Control after reading history and before handing it over.
    relocation: ?product.HistoryRelocation = null,
    relocation_outcome: RelocationOutcome = .none,
    relocation_fault: bool = false,
    /// Transition T9: what `load` gives the Tasks without an effort of their
    /// own, and why it could not.
    earlier_efforts: ?product.EarlierReasoningEfforts = null,
    efforts_failure: ?anyerror = null,
    efforts_fault: enum { none, failed, unknown } = .none,

    pub const RelocationOutcome = enum {
        none,
        /// The paths moved and the relocation is recorded, now or earlier.
        relocated,
        /// History was handed over with the paths it had; a later launch
        /// tries again.
        failed,
    };

    pub fn init(io: std.Io, allocator: std.mem.Allocator, directory: []const u8) !Store {
        var legacy = try wire.FileStore.init(io, directory);
        errdefer legacy.deinit();
        const path = try std.fs.path.join(allocator, &.{ directory, file_name });
        errdefer allocator.free(path);
        var digest_key: product.HistoryRepository.DigestKey = undefined;
        io.random(&digest_key);
        // Recovery starts before Control has allocated any live Workspace slots.
        return .{ .io = io, .allocator = allocator, .legacy = legacy, .path = path, .limits = product.persistenceLimits(.{}, 0), .digest_key = digest_key };
    }

    pub fn deinit(self: *Store) void {
        if (self.pending) |*pending| pending.deinit();
        if (self.repository) |*repository| repository.deinit();
        self.close();
        self.legacy.deinit();
        self.allocator.free(self.path);
        for (self.credentials.items) |slot| {
            self.clearCredential(slot);
            self.allocator.destroy(slot);
        }
        self.credentials.deinit(self.allocator);
        self.* = undefined;
    }

    fn close(self: *Store) void {
        self.requires_reopen = true;
        if (self.database) |database| database.destroy() catch unreachable;
        self.database = null;
    }

    fn open(self: *Store) !void {
        if (builtin.is_test) if (self.open_fault) |err| return err;
        const database = sqlite.Database.create(self.io, self.allocator, .{ .file = self.path }, self.migrations) catch |err| {
            if (err == error.VersionUnknown) self.incompatible = true;
            return err;
        };
        self.database = database;
        if (self.restore_failed) self.initial_migrations_applied += database.migrations_applied;
        if (self.repository) |*repository| {
            repository.database = database.capability();
        } else self.repository = .init(self.allocator, database.capability(), self.limits, self.digest_key);
    }

    fn exists(self: *Store, name: []const u8) !bool {
        const file = self.legacy.dir.openFile(self.io, name, .{ .follow_symlinks = false, .resolve_beneath = true }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        file.close(self.io);
        return true;
    }

    /// Called before Product ingress. A published SQL file always wins; never
    /// silently fall back to legacy history after an SQL failure.
    /// `new_history_floor` is the owned Task floor of a history published
    /// here for the first time: no SQL file, no recovery evidence and no
    /// legacy store, or a legacy store that lost a record. An imported
    /// legacy store that kept every record owns every number.
    pub fn load(self: *Store, allocator: std.mem.Allocator, new_history_floor: u64) !?wire.RecoveredState {
        self.restore_failed = true;
        self.initial_migrations_applied = 0;
        self.legacy_import_failed = false;
        self.import_degraded = false;
        return self.take(allocator, new_history_floor) catch |err| {
            self.restore_failed = true;
            self.damaged = isDamage(err);
            if (!self.damaged and !self.incompatible) self.unread_before = self.noteUnread();
            // Nothing writes to a history that was not taken, and whoever
            // repairs the file finds it closed.
            self.close();
            return err;
        };
    }

    fn take(self: *Store, allocator: std.mem.Allocator, new_history_floor: u64) !?wire.RecoveredState {
        if (!try self.exists(file_name)) {
            if (try self.hasSqlRecoveryEvidence()) return error.RecoveryPending;
            const original = self.legacy.loadAlloc(allocator) catch |err| {
                self.legacy_import_failed = true;
                return err;
            };
            defer if (original) |bytes| allocator.free(bytes);
            if (original) |bytes| {
                var recovered = wire.decodeRecovering(allocator, bytes, self.limits) catch |err| {
                    self.legacy_import_failed = true;
                    return err;
                };
                defer recovered.deinit();
                const defaults_degraded = wire.normalizeRecoveredDefaults(&recovered.value);
                self.import_degraded = recovered.degraded or defaults_degraded;
                // A store that lost a record cannot name every Task it held:
                // it owns no directory already on disk, whichever Task wrote it.
                if (recovered.lost_records) recovered.value.owned_task_floor = new_history_floor;
                try self.publish(recovered.value, recovered.preserved, false, try self.newToken());
            } else {
                // Written out: a history without a mode reads as an
                // earlier version's, whose user keeps what they had.
                try self.publish(wire.newHistory(new_history_floor), .{}, false, try self.newToken());
            }
        }
        if (self.database == null) try self.open();
        if (self.earlier_efforts) |efforts| try self.fillEfforts(efforts);
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = .init(allocator);
        errdefer {
            arena.deinit();
            allocator.destroy(arena);
        }
        var loaded = try product.loadHistory(arena.allocator(), self.allocator, self.database.?.capability(), self.limits);
        try self.repository.?.seed(loaded.value, loaded.preserved);
        if (self.relocation) |relocation| {
            self.relocation_outcome = .failed;
            if (self.relocate(arena.allocator(), loaded.value, loaded.preserved, relocation)) |relocated| {
                loaded.value = relocated.value;
                loaded.preserved = relocated.preserved;
                self.relocation_outcome = .relocated;
            } else |_| {
                // Whatever reached the database, hand over what it holds.
                loaded = try product.loadHistory(arena.allocator(), self.allocator, self.database.?.capability(), self.limits);
                try self.repository.?.seed(loaded.value, loaded.preserved);
            }
        }
        // Read after the relocation above, so a move recorded now is in it.
        const relocations = try product.loadHistoryRelocations(arena.allocator(), self.database.?.capability());
        if (self.database.?.capability().maintain(.confirm) != .ok) return error.ReadFailed;
        try self.syncPublished();
        self.taken();
        return .{ .arena = arena, .value = loaded.value, .preserved = loaded.preserved, .degraded = self.import_degraded, .relocations = relocations };
    }

    /// Tasks it could not fill are taken as they are, and the next start
    /// tries again.
    fn fillEfforts(self: *Store, efforts: product.EarlierReasoningEfforts) !void {
        if (builtin.is_test) switch (self.efforts_fault) {
            .none => {},
            .failed => self.database.?.test_hooks.commit_failure = error.IoFailed,
            .unknown => self.database.?.test_hooks.lose_ack_after_commit = true,
        };
        const outcome = efforts.fillTasks(self.database.?.capability(), &self.efforts_failure);
        if (outcome == .committed) return;
        if (self.efforts_failure == null) self.efforts_failure = error.PersistenceOutcomeUnknown;
        // A connection takes nothing more after a commit it cannot tell.
        if (outcome != .outcome_unknown) return;
        self.close();
        try self.open();
    }

    fn relocate(
        self: *Store,
        arena: std.mem.Allocator,
        value: wire.StateWire,
        preserved: wire.PreservedFrames,
        relocation: product.HistoryRelocation,
    ) !product.HistoryRelocated {
        if (builtin.is_test and self.relocation_fault) return error.RelocationFailed;
        return self.repository.?.relocate(arena, value, preserved, relocation, try self.newToken());
    }

    fn loadFixtureAlloc(self: *Store, allocator: std.mem.Allocator) !?[]u8 {
        var restored = (try self.load(allocator, 1)) orelse return null;
        defer restored.deinit();
        return try wire.encodeAlloc(allocator, restored.value, restored.preserved, self.limits);
    }

    fn syncPublished(self: *Store) !void {
        if (self.publish_sync_fault) return error.SyncFailed;
        if (builtin.os.tag == .windows) {
            const file = try self.legacy.dir.openFile(self.io, file_name, .{ .mode = .read_write, .follow_symlinks = false, .resolve_beneath = true });
            defer file.close(self.io);
            try file.sync(self.io);
        } else {
            const file: std.Io.File = .{ .handle = self.legacy.dir.handle, .flags = .{ .nonblocking = false } };
            try file.sync(self.io);
        }
    }

    fn removeImport(self: *Store) !void {
        for ([_][]const u8{ import_name, import_name ++ "-wal", import_name ++ "-shm" }) |name| self.legacy.dir.deleteFile(self.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    fn hasSqlRecoveryEvidence(self: *Store) !bool {
        if (try self.exists(file_name ++ "-wal") or try self.exists(file_name ++ "-shm")) return true;
        var directory = try self.legacy.dir.openDir(self.io, ".", .{ .iterate = true, .follow_symlinks = false });
        defer directory.close(self.io);
        var iterator = directory.iterate();
        while (try iterator.next(self.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, recovery_prefix)) continue;
            if (std.mem.endsWith(u8, entry.name, ".tmp") or std.mem.endsWith(u8, entry.name, "." ++ file_name ++ ".bak") or
                std.mem.endsWith(u8, entry.name, "." ++ file_name ++ "-wal.bak") or std.mem.endsWith(u8, entry.name, "." ++ file_name ++ "-shm.bak") or
                std.mem.endsWith(u8, entry.name, ".workbench-history.store.bak")) return true;
        }
        return false;
    }

    /// A closed, checkpointed private candidate is the only publication input.
    fn publish(self: *Store, state: wire.StateWire, preserved: wire.PreservedFrames, recovering: bool, digest: [32]u8) !void {
        if (self.incompatible or self.pending != null) return error.WriteBlocked;
        const retire_legacy = recovering and self.legacy_import_failed and !try self.exists(file_name);
        if (!recovering) try self.removeImport();
        const directory = std.fs.path.dirname(self.path).?;
        var nonce: [8]u8 = undefined;
        try std.Io.randomSecure(self.io, &nonce);
        const stage_name = if (recovering)
            try std.fmt.allocPrint(self.allocator, recovery_prefix ++ "{s}.tmp", .{std.fmt.bytesToHex(nonce, .lower)})
        else
            import_name;
        defer if (recovering) self.allocator.free(stage_name);
        const temporary = try std.fs.path.join(self.allocator, &.{ directory, stage_name });
        defer self.allocator.free(temporary);
        const private_file = try self.legacy.dir.createFile(self.io, stage_name, .{
            .exclusive = true,
            .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
            .resolve_beneath = true,
        });
        private_file.close(self.io);
        errdefer if (!recovering) self.removeImport() catch {};
        const candidate = try sqlite.Database.create(self.io, self.allocator, .{ .file = temporary }, self.migrations);
        if (!recovering) self.initial_migrations_applied += candidate.migrations_applied;
        var candidate_open = true;
        defer if (candidate_open) candidate.destroy() catch unreachable;
        var repository = product.HistoryRepository.init(self.allocator, candidate.capability(), self.limits, self.digest_key);
        defer repository.deinit();
        var prepared = try repository.prepare(state, preserved, digest);
        defer prepared.deinit();
        if (repository.commit(&prepared) != .committed) return prepared.failure_cause orelse error.WriteFailed;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        _ = try product.loadHistory(arena.allocator(), self.allocator, candidate.capability(), self.limits);
        if (candidate.capability().maintain(.purge) != .ok) return error.WriteFailed;
        try candidate.destroy();
        candidate_open = false;
        if (recovering) {
            self.close();
            if (builtin.is_test and self.recovery_fault == .after_close) return error.RecoveryInterrupted;
            var random: [8]u8 = undefined;
            try std.Io.randomSecure(self.io, &random);
            const hex = std.fmt.bytesToHex(random, .lower);
            // Each existing component is retained; a partial move is still
            // recovery evidence, never interpreted as an empty first launch.
            for ([_][]const u8{ file_name, file_name ++ "-wal", file_name ++ "-shm", wire.file_name }) |name| {
                if (std.mem.eql(u8, name, wire.file_name) and !retire_legacy) continue;
                const quarantine = try std.fmt.allocPrint(self.allocator, recovery_prefix ++ "{s}.{s}.bak", .{ hex, name });
                defer self.allocator.free(quarantine);
                self.legacy.dir.rename(name, self.legacy.dir, quarantine, self.io) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            }
            if (builtin.is_test and self.recovery_fault == .after_quarantine) return error.RecoveryInterrupted;
        }
        if (try self.exists(file_name)) return error.PublishConflict;
        try self.legacy.dir.rename(stage_name, self.legacy.dir, file_name, self.io);
        self.pending_publication = digest;
        self.syncPublished() catch return error.PublishOutcomeUnknown;
        if (self.repository) |*old| old.deinit();
        self.repository = null;
        self.open() catch return error.PublishOutcomeUnknown;
        const published = product.loadHistory(arena.allocator(), self.allocator, self.database.?.capability(), self.limits) catch return error.PublishOutcomeUnknown;
        self.repository.?.seed(published.value, published.preserved) catch return error.PublishOutcomeUnknown;
        self.pending_publication = null;
        self.taken();
        self.legacy_import_failed = false;
    }

    /// The history on disk is the one this process holds.
    fn taken(self: *Store) void {
        self.restore_failed = false;
        self.requires_reopen = false;
        self.legacy.dir.deleteFile(self.io, unread_name) catch {};
    }

    /// Leaves word for the next start that this one could not read the
    /// history; whether the last one had. Best effort: without it the next
    /// start only takes its own failure for the first.
    fn noteUnread(self: *Store) bool {
        const note = self.legacy.dir.createFile(self.io, unread_name, .{ .exclusive = true, .resolve_beneath = true }) catch |err|
            return err == error.PathAlreadyExists;
        note.close(self.io);
        return false;
    }

    fn newToken(self: *Store) !wire.CommitToken {
        if (builtin.is_test and self.random_fault) return error.RandomUnavailable;
        var token: wire.CommitToken = undefined;
        try std.Io.randomSecure(self.io, &token);
        return token;
    }

    pub fn commit(self: *Store, candidate: *wire.Candidate, confirmed: bool) wire.Commit {
        return self.commitGeneration(candidate, self.currentEpoch(), confirmed);
    }

    /// A confirmed commit returns the same outcomes as an ordinary one: an
    /// unknown outcome is read back by the writer's background job through
    /// `resolve`, never here.
    pub fn commitGeneration(self: *Store, candidate: *wire.Candidate, epoch: u64, confirmed: bool) wire.Commit {
        _ = confirmed;
        self.mutex.lockUncancelable(self.io);
        defer self.unlockDatabase();
        const current = self.currentEpoch();
        if (current == 0 or epoch != current) return .failed;
        return self.commitLocked(candidate);
    }

    fn currentEpoch(self: *Store) u64 {
        self.credential_mutex.lockUncancelable(self.io);
        defer self.credential_mutex.unlock(self.io);
        return self.security_epoch;
    }

    /// Releases the database, first running the maintenance a credential
    /// change asked for while the lock was held. A change that asked just as
    /// the check found nothing set its request before it tried the lock
    /// again, so the look after the release sees it: then this thread takes
    /// the lock back if it is free, and whoever holds it otherwise runs it.
    fn unlockDatabase(self: *Store) void {
        while (true) {
            if (self.maintenance_due.swap(false, .seq_cst)) _ = self.maintenanceReady();
            self.mutex.unlock(self.io);
            if (!self.maintenance_due.load(.seq_cst) or !self.mutex.tryLock()) return;
        }
    }

    /// Asks for maintenance without waiting for the database. Whether this
    /// thread then holds `mutex`: if not, its holder runs the maintenance.
    fn requestMaintenance(self: *Store) bool {
        if (self.mutex.tryLock()) return true;
        self.maintenance_due.store(true, .seq_cst);
        return self.mutex.tryLock();
    }

    /// Whether every known credential is scrubbed from disk and memory and
    /// the store takes writes. Runs the scrub; the caller holds `mutex`.
    fn maintenanceReady(self: *Store) bool {
        if (self.incompatible or self.pending != null or self.pending_publication != null or self.database == null) return false;
        return self.sanitizePending() and self.credentialsSettled();
    }

    /// Owned copies of the known credentials, taken under their lock so a
    /// scan over a whole candidate never holds it.
    const KnownCredentials = struct {
        allocator: std.mem.Allocator,
        bytes: []u8,
        values: [][]const u8,

        fn deinit(self: KnownCredentials) void {
            std.crypto.secureZero(u8, self.bytes);
            self.allocator.free(self.bytes);
            self.allocator.free(self.values);
        }
    };

    fn copyCredentials(self: *Store, only_pending: bool) !KnownCredentials {
        self.credential_mutex.lockUncancelable(self.io);
        defer self.credential_mutex.unlock(self.io);
        if (self.credential_capacity_failed or self.security_epoch == 0) return error.CredentialsUnavailable;
        var total: usize = 0;
        var count: usize = 0;
        for (self.credentials.items) |slot| if (slot.length != 0 and (!only_pending or slot.pending)) {
            total += slot.length;
            count += 1;
        };
        const bytes = try self.allocator.alloc(u8, total);
        errdefer self.allocator.free(bytes);
        const values = try self.allocator.alloc([]const u8, count);
        var offset: usize = 0;
        var index: usize = 0;
        for (self.credentials.items) |slot| if (slot.length != 0 and (!only_pending or slot.pending)) {
            @memcpy(bytes[offset..][0..slot.length], slot.bytes[0..slot.length]);
            values[index] = bytes[offset..][0..slot.length];
            offset += slot.length;
            index += 1;
        };
        return .{ .allocator = self.allocator, .bytes = bytes, .values = values };
    }

    fn commitLocked(self: *Store, candidate: *wire.Candidate) wire.Commit {
        candidate.token = null;
        candidate.failure = null;
        // A scoped request refused before prepare has not written any rows.
        const blocked: wire.Commit = if (candidate.header_scope != null) .failed else .outcome_unknown;
        if (self.pending_publication != null) return blocked;
        if (self.incompatible or self.restore_failed) return .failed;
        // An unknown write is read back only through `resolve`, by the
        // writer's background job; a commit never does it on the way.
        if (self.pending != null) return blocked;
        if (self.database == null or self.requires_reopen) self.refreshConfirmedWithCause() catch |err| {
            candidate.failure_origin = log.storageFailureOrigin(err);
            return .failed;
        };
        const known = self.copyCredentials(false) catch return .failed;
        defer known.deinit();
        for (known.values) |value| {
            if ((wire.security.contains(self.allocator, candidate.value, value) catch true) or
                (wire.security.contains(self.allocator, candidate.preserved, value) catch true))
            {
                // Product projections redact every known credential, so one
                // left in a candidate is MetaWork's own defect.
                candidate.failure_origin = .internal;
                return .failed;
            }
        }
        const token = self.newToken() catch return .failed;
        var prepared = self.repository.?.prepareHeaders(candidate.value, candidate.preserved, token, candidate.header_scope) catch |err| {
            candidate.failure_origin = log.storageFailureOrigin(err);
            if (err != error.OutOfMemory) candidate.failure = wire.diagnoseCandidate(self.allocator, &candidate.value, self.limits);
            return .failed;
        };
        candidate.token = token;
        candidate.rows = prepared.total_rows;
        const outcome = self.repository.?.commit(&prepared);
        if (prepared.failure_cause) |err| candidate.failure_origin = log.storageFailureOrigin(err);
        if (outcome == .outcome_unknown or (outcome == .committed and !self.sanitizePending())) {
            self.pending = prepared;
            return .outcome_unknown;
        }
        prepared.deinit();
        if (outcome != .committed) self.requires_reopen = true;
        return if (outcome == .committed) .committed else .failed;
    }

    pub fn resolve(self: *Store, token: wire.CommitToken) wire.Commit {
        self.mutex.lockUncancelable(self.io);
        defer self.unlockDatabase();
        return self.resolveLocked(token);
    }

    fn resolveLocked(self: *Store, token: wire.CommitToken) wire.Commit {
        if (self.pending_publication) |expected| {
            if (!std.mem.eql(u8, &token, &expected)) return .outcome_unknown;
            return if (self.resolvePublication()) .committed else .outcome_unknown;
        }
        const pending = if (self.pending) |*value| value else return .outcome_unknown;
        if (!std.mem.eql(u8, &token, &pending.next.digest)) return .outcome_unknown;
        return self.resolvePending();
    }

    fn resolvePending(self: *Store) wire.Commit {
        const pending = if (self.pending) |*value| value else return .outcome_unknown;
        // A successful business commit may be waiting only for security
        // maintenance. Its authority is known; never replay its mutations.
        if (pending.next_index == null) {
            if (self.requires_reopen and !self.refreshConfirmed()) return .outcome_unknown;
            if (!self.sanitizePending()) return .outcome_unknown;
            pending.deinit();
            self.pending = null;
            return .committed;
        }
        self.close();
        self.open() catch return .outcome_unknown;
        const result = self.repository.?.resolve(pending);
        if (result == .committed and !self.sanitizePending()) return .outcome_unknown;
        if (result != .outcome_unknown) {
            pending.deinit();
            self.pending = null;
        }
        return result;
    }

    pub fn recover(self: *Store, candidate: *wire.Candidate) wire.Commit {
        candidate.token = null;
        self.mutex.lockUncancelable(self.io);
        defer self.unlockDatabase();
        if (self.incompatible) return .failed;
        if (self.pending_publication != null) {
            if (!self.resolvePublication()) return .outcome_unknown;
            return self.commitLocked(candidate);
        }
        if (self.pending != null) {
            if (self.resolvePending() == .outcome_unknown) return .outcome_unknown;
            return self.commitLocked(candidate);
        }
        if (self.restore_failed and !self.replaceable(candidate)) return .failed;
        const token = self.newToken() catch return .failed;
        candidate.token = token;
        self.publish(candidate.value, candidate.preserved, true, token) catch |err| {
            if (err == error.PublishOutcomeUnknown) return .outcome_unknown;
            candidate.failure_origin = log.storageFailureOrigin(err);
            return .failed;
        };
        return .committed;
    }

    /// Looks again at a history the start could not take, since what kept it
    /// may be over. A history that reads now is never replaced; one that
    /// still cannot be read is only when the last start could not either.
    fn replaceable(self: *Store, candidate: *wire.Candidate) bool {
        const again = self.refreshConfirmedWithCause();
        self.close();
        if (again) |_| {
            candidate.readable = true;
            return false;
        } else |err| {
            // Nothing is there to replace.
            if (err == error.FileNotFound or isDamage(err) or self.unread_before) return true;
            candidate.failure_origin = log.storageFailureOrigin(err);
            return false;
        }
    }

    fn resolvePublication(self: *Store) bool {
        const expected = self.pending_publication orelse return false;
        self.close();
        self.open() catch return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const loaded = product.loadHistory(arena.allocator(), self.allocator, self.database.?.capability(), self.limits) catch return false;
        self.repository.?.seed(loaded.value, loaded.preserved) catch return false;
        if (!std.mem.eql(u8, &expected, &self.repository.?.witness.digest)) return false;
        if (self.database.?.capability().maintain(.confirm) != .ok) return false;
        self.syncPublished() catch return false;
        self.pending_publication = null;
        self.taken();
        return true;
    }

    /// Learns one credential. Never waits for the database: when a commit or
    /// readback holds it, that holder scrubs the history before releasing.
    pub fn credential(self: *Store, value: []const u8, retained: bool) void {
        if (value.len == 0) return;
        {
            self.credential_mutex.lockUncancelable(self.io);
            defer self.credential_mutex.unlock(self.io);
            self.registerCredential(value, retained);
        }
        if (!self.requestMaintenance()) return;
        defer self.unlockDatabase();
        if (!self.incompatible and self.pending == null and self.pending_publication == null and self.database != null) _ = self.sanitizePending();
    }

    /// Replaces the set of credentials Product holds. Never waits for the
    /// database: when a commit or readback holds it, whether the store is
    /// ready is not known now (`ready` is null), and that holder runs this
    /// maintenance before it releases the lock; the next sync reads it.
    pub fn syncCredentials(self: *Store, values: []const []const u8, complete: bool, scrub: wire.CredentialScrub) wire.CredentialStatus {
        const epoch = epoch: {
            self.credential_mutex.lockUncancelable(self.io);
            defer self.credential_mutex.unlock(self.io);
            self.credential_capacity_failed = !complete;
            if (!complete) return .{ .epoch = self.security_epoch, .ready = false };
            for (self.credentials.items) |slot| {
                if (slot.length == 0) continue;
                slot.retained = for (values) |value| {
                    if (std.mem.eql(u8, value, slot.bytes[0..slot.length])) break true;
                } else false;
                if (!slot.retained and !slot.pending and !slot.memory_pending) self.clearCredential(slot);
            }
            for (values) |value| if (value.len != 0) self.registerCredential(value, true);
            for (self.credentials.items) |slot| if (slot.length != 0) {
                slot.memory_pending = !scrub.apply(slot.bytes[0..slot.length]);
            };
            break :epoch self.security_epoch;
        };
        if (!self.requestMaintenance()) return .{ .epoch = epoch, .ready = null };
        defer self.unlockDatabase();
        // This pass is the maintenance; the release need not run it again.
        _ = self.maintenance_due.swap(false, .seq_cst);
        const ready = self.maintenanceReady();
        return .{ .epoch = epoch, .ready = ready };
    }

    fn registerCredential(self: *Store, value: []const u8, retained: bool) void {
        for (self.credentials.items) |slot| {
            if (slot.length != value.len or !std.mem.eql(u8, slot.bytes[0..slot.length], value)) continue;
            slot.retained = retained;
            if (!slot.pending and !slot.memory_pending and !retained) self.clearCredential(slot);
            return;
        }
        if (value.len > 4096) {
            self.credential_capacity_failed = true;
            return;
        }
        const slot = self.allocator.create(Credential) catch {
            self.credential_capacity_failed = true;
            return;
        };
        slot.* = .{};
        self.credentials.append(self.allocator, slot) catch {
            self.allocator.destroy(slot);
            self.credential_capacity_failed = true;
            return;
        };
        @memcpy(slot.bytes[0..value.len], value);
        slot.length = value.len;
        slot.retained = retained;
        slot.pending = true;
        if (self.security_epoch != 0) self.security_epoch = std.math.add(u64, self.security_epoch, 1) catch 0;
        // Only first discovery performs disk maintenance. Repeated bearer
        // acquisition/release above does not register another owned copy.
    }

    fn clearCredential(_: *Store, slot: *Credential) void {
        std.crypto.secureZero(u8, &slot.bytes);
        slot.* = .{};
    }

    /// Scrubs every credential learned since the last pass from the whole
    /// history in one pass: a start that learns several at once costs what
    /// one did. The caller holds `mutex`; the credential lock is taken only
    /// to copy and to record, never across the disk write. Whether the
    /// values this pass copied are gone from disk: one learned during the
    /// disk write is not this pass's, and the maintenance its learning asked
    /// for scrubs it before the lock is released (`unlockDatabase`).
    fn sanitizePending(self: *Store) bool {
        if (self.incompatible or self.pending_publication != null) return false;
        const pending = self.copyCredentials(true) catch return false;
        defer pending.deinit();
        if (self.requires_reopen and !self.refreshConfirmed()) return false;
        if (pending.values.len != 0) {
            const token = self.newToken() catch return false;
            self.repository.?.sanitize(pending.values, token) catch {
                self.requires_reopen = true;
                return false;
            };
        }
        self.credential_mutex.lockUncancelable(self.io);
        defer self.credential_mutex.unlock(self.io);
        for (self.credentials.items) |slot| {
            if (slot.length == 0 or !slot.pending) continue;
            // A value learned during the disk write stays pending for the
            // next pass.
            for (pending.values) |value| if (std.mem.eql(u8, value, slot.bytes[0..slot.length])) {
                slot.pending = false;
                break;
            };
        }
        for (self.credentials.items) |slot| {
            if (slot.length == 0) continue;
            if (!slot.retained and !slot.memory_pending and !slot.pending) self.clearCredential(slot);
        }
        var index: usize = 0;
        while (index < self.credentials.items.len) {
            if (self.credentials.items[index].length != 0) {
                index += 1;
            } else {
                self.allocator.destroy(self.credentials.swapRemove(index));
            }
        }
        return true;
    }

    /// Whether no known credential still waits for a disk or memory scrub.
    fn credentialsSettled(self: *Store) bool {
        self.credential_mutex.lockUncancelable(self.io);
        defer self.credential_mutex.unlock(self.io);
        for (self.credentials.items) |slot| {
            if (slot.length != 0 and (slot.pending or slot.memory_pending)) return false;
        }
        return true;
    }

    pub fn instance(self: *Store) ?[32]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.unlockDatabase();
        if (self.pending != null or self.pending_publication != null or self.restore_failed or self.incompatible) return null;
        if ((self.database == null or self.requires_reopen) and !self.refreshConfirmed()) return null;
        return self.repository.?.instance();
    }

    fn refreshConfirmed(self: *Store) bool {
        self.refreshConfirmedWithCause() catch return false;
        return true;
    }

    fn refreshConfirmedWithCause(self: *Store) !void {
        if (!try self.exists(file_name)) return error.FileNotFound;
        self.close();
        try self.open();
        if (self.database.?.capability().maintain(.confirm) != .ok) return error.ReadFailed;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const loaded = try product.loadHistory(arena.allocator(), self.allocator, self.database.?.capability(), self.limits);
        try self.repository.?.seed(loaded.value, loaded.preserved);
        self.requires_reopen = false;
    }
};

/// Whether `err` means that the history was read and cannot be used. Any
/// other failure, an unknown one included, only means that it was not read:
/// in use, no permission, a disk error or a full disk, no memory, an upgrade
/// that did not finish.
fn isDamage(err: anyerror) bool {
    return switch (err) {
        // SQLite: damaged, or no database at all.
        error.Corrupt,
        // A database without a history, or with one that breaks its rules.
        error.EmptyHistory,
        error.MissingState,
        error.MissingColumn,
        error.Invalid,
        // Only what an interrupted recovery left is there.
        error.RecoveryPending,
        // The older format, imported once, and a Task that cannot be restored.
        error.TaskStoreEmpty,
        error.TaskStoreTooLarge,
        error.TaskStoreCorrupt,
        => true,
        else => false,
    };
}

fn commitFixture(store: *Store, bytes: []const u8, confirmed: bool) wire.Commit {
    var recovered = wire.decodeRecovering(store.allocator, bytes, store.limits) catch return .failed;
    defer recovered.deinit();
    var candidate: wire.Candidate = .{ .value = recovered.value, .preserved = recovered.preserved };
    return store.commit(&candidate, confirmed);
}
fn commitFixtureGeneration(store: *Store, bytes: []const u8, epoch: u64, confirmed: bool) wire.Commit {
    var recovered = wire.decodeRecovering(store.allocator, bytes, store.limits) catch return .failed;
    defer recovered.deinit();
    var candidate: wire.Candidate = .{ .value = recovered.value, .preserved = recovered.preserved };
    return store.commitGeneration(&candidate, epoch, confirmed);
}
fn recoverFixture(store: *Store, bytes: []const u8) wire.Commit {
    var recovered = wire.decodeRecovering(store.allocator, bytes, store.limits) catch return .failed;
    defer recovered.deinit();
    var candidate: wire.Candidate = .{ .value = recovered.value, .preserved = recovered.preserved };
    return store.recover(&candidate);
}

test "SQLite history typed Prepared survives freed input and resolves only its original random token" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    var source = std.heap.ArenaAllocator.init(a);
    var candidate: wire.Candidate = .{ .value = try testHistory(source.allocator(), 1, 1, "independently owned result") };
    store.database.?.test_hooks.lose_ack_after_commit = true;
    try std.testing.expectEqual(wire.Commit.outcome_unknown, store.commit(&candidate, false));
    const token = candidate.token.?;
    source.deinit();
    var wrong = token;
    wrong[0] ^= 1;
    try std.testing.expectEqual(wire.Commit.outcome_unknown, store.resolve(wrong));
    try std.testing.expectEqual(wire.Commit.committed, store.resolve(token));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const loaded = try product.loadHistory(arena.allocator(), std.testing.allocator, store.database.?.capability(), store.limits);
    try std.testing.expectEqualStrings("independently owned result", loaded.value.tasks[0].runs[0].assistant);
    var next: wire.Candidate = .{ .value = loaded.value, .preserved = loaded.preserved };
    const witness = store.repository.?.witness;
    store.random_fault = true;
    try std.testing.expectEqual(wire.Commit.failed, store.commit(&next, true));
    try std.testing.expect(next.token == null);
    try std.testing.expect(std.meta.eql(witness, store.repository.?.witness));
    store.random_fault = false;
    try std.testing.expectEqual(wire.Commit.committed, store.commit(&next, true));
    try std.testing.expect(!std.mem.eql(u8, &token, &next.token.?));
}

test "SQLite history typed save rejects an unrestorable Task without partially publishing other changes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 2, 1, "original");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    var candidate: wire.Candidate = .{ .value = state };
    try std.testing.expectEqual(wire.Commit.committed, store.commit(&candidate, true));
    const original_title = state.tasks[0].title;
    state.tasks[0].title = "must remain pending";
    state.tasks[1].checkpoint_anchor = "available";
    state.tasks[1].checkpoint = .{ .blob = .{ .generation = 1, .byte_size = 1, .digest = "00" ** 32 }, .session = .{ .logical_session_id = "session", .last_run_id = 1, .last_compact_id = 0, .model = "model" }, .anchor = .{ .terminal = .{ .kind = "run", .id = 999 }, .binding_epoch = 1 } };
    try std.testing.expectEqual(wire.Commit.failed, store.commit(&candidate, true));
    try std.testing.expectEqual(@as(u64, 2), candidate.failure.?.entity_id);
    const loaded = try product.loadHistory(arena.allocator(), std.testing.allocator, store.database.?.capability(), store.limits);
    try std.testing.expectEqualStrings(original_title, loaded.value.tasks[0].title);
}

test "SQLite history Application roundtrip and legacy import" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    const limits = product.persistenceLimits(.{}, 16);
    var state = wire.StateWire{ .next_workspace_id = 1, .next_workspace_recent_order = 1, .next_task_id = 1, .next_task_recent_order = 1, .workspaces = &.{}, .tasks = &.{} };
    const output = try a.alloc(u8, wire.max_store_bytes);
    defer a.free(output);
    const original = try wire.encode(output, state, limits);
    {
        var legacy = try wire.FileStore.init(std.testing.io, directory);
        defer legacy.deinit();
        try legacy.commit(original);
    }
    {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        const loaded = (try store.loadFixtureAlloc(a)).?;
        defer a.free(loaded);
        try std.testing.expectEqualStrings(original, loaded);
        state.default_approval_mode = "full_access";
        state.default_permission_profile = "full_access";
        const changed = try wire.encode(output, state, limits);
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, changed, true));
        const legacy = (try store.legacy.loadAlloc(a)).?;
        defer a.free(legacy);
        try std.testing.expect(!std.mem.eql(u8, changed, legacy));
    }
    {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        const loaded = (try store.loadFixtureAlloc(a)).?;
        defer a.free(loaded);
        var restored = try wire.decode(a, loaded, limits);
        defer restored.deinit();
        try std.testing.expectEqualStrings("full_access", restored.value.default_approval_mode.?);
    }
}

test "SQLite history imports restore-only failures as exact retained scopes and keeps saving" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |readonly| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
        defer a.free(directory);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        var state = try testHistory(aa, 2, 1, "original facts");
        var automatic = state.workspaces[0];
        automatic.id = 2;
        automatic.kind = "automatic";
        automatic.visible = false;
        automatic.recent_order = 0;
        automatic.canonical_root = if (builtin.os.tag == .windows) "C:/automatic" else "/automatic";
        state.workspaces = try aa.dupe(wire.WorkspaceWire, &.{ state.workspaces[0], automatic });
        state.next_workspace_id = 3;
        const bad = &state.tasks[1];
        bad.workspace_id = 2;
        bad.workspace_root = automatic.canonical_root;
        bad.checkpoint_anchor = "available";
        bad.checkpoint = .{
            .blob = .{ .generation = 1, .byte_size = 1, .digest = "00" ** 32 },
            .session = .{ .logical_session_id = "original-session", .last_run_id = 1, .last_compact_id = 0, .model = "model" },
            .anchor = .{ .terminal = .{ .kind = "run", .id = 999 }, .binding_epoch = 1 },
        };
        const limits = product.persistenceLimits(.{}, 16);
        const duplicate_bad = wire.RetainedRecord{ .kind = .task, .id = bad.id, .order = bad.recent_order, .payload = try std.json.Stringify.valueAlloc(aa, bad.*, .{}) };
        const plain = try wire.encodeAlloc(aa, state, .{ .retained = &.{duplicate_bad} }, limits);
        const source = if (readonly) try wire.testing.addTaskField(try aa.alloc(u8, plain.len + 256), plain, "\"future_field\":true") else plain;
        var original = try wire.decodeRecovering(aa, source, limits);
        defer original.deinit();
        try std.testing.expectEqual(@as(usize, 1), original.value.tasks.len);
        try std.testing.expectEqual(@as(usize, 3), original.preserved.retained.len);
        {
            var store = try Store.init(std.testing.io, a, directory);
            defer store.deinit();
            try store.legacy.commit(source);
            if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
            try std.testing.expect(store.import_degraded);
            const loaded = try product.loadHistory(aa, std.testing.allocator, store.database.?.capability(), store.limits);
            try std.testing.expectEqual(@as(usize, 1), loaded.value.tasks.len);
            try std.testing.expectEqual(@as(usize, 1), loaded.value.workspaces.len);
            try std.testing.expectEqual(@as(u64, 3), loaded.value.next_task_id);
            try std.testing.expectEqual(@as(u64, 3), loaded.value.next_workspace_id);
            try std.testing.expectEqual(@as(usize, @intFromBool(readonly)), loaded.preserved.read_only_tasks.len);
            for (original.preserved.retained) |expected| {
                var found = false;
                for (loaded.preserved.retained) |actual| if (expected.id == actual.id and expected.kind == actual.kind) {
                    try std.testing.expectEqualSlices(u8, expected.payload, actual.payload);
                    found = true;
                };
                try std.testing.expect(found);
            }
            var next = loaded.value;
            next.default_approval_mode = "manual";
            const candidate = try wire.encodeAlloc(aa, next, loaded.preserved, store.limits);
            try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, candidate, true));
            const legacy = (try store.legacy.loadAlloc(a)).?;
            defer a.free(legacy);
            try std.testing.expectEqualSlices(u8, source, legacy);
        }
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        const loaded = try product.loadHistory(aa, std.testing.allocator, store.database.?.capability(), store.limits);
        try std.testing.expectEqual(@as(usize, 3), loaded.preserved.retained.len);
        try std.testing.expectEqualStrings("manual", loaded.value.default_approval_mode.?);
        for (original.preserved.retained) |expected| {
            for (loaded.preserved.retained) |actual| if (expected.id == actual.id and expected.kind == actual.kind) {
                try std.testing.expectEqualSlices(u8, expected.payload, actual.payload);
            };
        }
    }
}

test "SQLite history preference recovery matches Runtime without changing Task permissions" {
    const a = std.testing.allocator;
    const cases = .{
        .{ "approval_required", @as(?[]const u8, "unknown"), "manual", true },
        .{ "unknown", @as(?[]const u8, null), "manual", true },
        .{ "full_access", @as(?[]const u8, "auto_review"), "auto_review", false },
        .{ "full_access", @as(?[]const u8, null), "full_access", false },
        .{ "unknown", @as(?[]const u8, "full_access"), "full_access", true },
    };
    inline for (cases) |case| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
        defer a.free(directory);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        var state = try testHistory(aa, 1, 1, "permission provenance");
        state.default_permission_profile = case[0];
        state.default_approval_mode = case[1];
        const source = try wire.testing.encodeUnchecked(try aa.alloc(u8, 64 * 1024), state);
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        try store.legacy.commit(source);
        if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        try std.testing.expectEqual(case[3], store.import_degraded);
        const loaded = try product.loadHistory(aa, std.testing.allocator, store.database.?.capability(), store.limits);
        try std.testing.expectEqualStrings(case[2], @tagName(wire.recoveredDefaults(loaded.value).mode));
        try std.testing.expectEqualStrings("approval_required", loaded.value.tasks[0].permission_profile);
        try std.testing.expectEqualStrings("approval_required", loaded.value.tasks[0].runs[0].permission_profile);
    }
}

test "SQLite history failed reopen and explicit publication both allow a new Task without renumbering" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |recovering| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
        defer a.free(directory);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        var state = try testHistory(aa, 2, 1, "original");
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, try wire.encodeAlloc(aa, state, .{}, store.limits), true));
        state.tasks[0].title = "pending change";
        const before = try wire.encodeAlloc(aa, state, .{}, store.limits);
        if (recovering) {
            try std.testing.expectEqual(wire.Commit.committed, recoverFixture(&store, before));
        } else {
            store.database.?.test_hooks.commit_failure = error.IoFailed;
            try std.testing.expectEqual(wire.Commit.failed, commitFixture(&store, before, false));
            try std.testing.expect(store.requires_reopen);
        }
        var added = state.tasks[0];
        added.id = 3;
        added.recent_order = 3;
        added.title = "new Task";
        state.tasks = try aa.dupe(wire.TaskWire, &.{ added, state.tasks[1], state.tasks[0] });
        state.next_task_id = 4;
        state.next_task_recent_order = 4;
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, try wire.encodeAlloc(aa, state, .{}, store.limits), true));
        const loaded = try product.loadHistory(aa, std.testing.allocator, store.database.?.capability(), store.limits);
        try std.testing.expectEqual(@as(usize, 3), loaded.value.tasks.len);
        try std.testing.expectEqualStrings("pending change", loaded.value.tasks[0].title);
        try std.testing.expectEqualStrings("new Task", loaded.value.tasks[2].title);
    }
}

pub fn testHistory(a: std.mem.Allocator, task_count: usize, run_count: usize, body: []const u8) !wire.StateWire {
    const workspaces = try a.alloc(wire.WorkspaceWire, 1);
    workspaces[0] = .{ .id = 1, .epoch = 1, .kind = "manual", .canonical_root = if (builtin.os.tag == .windows) "C:/history" else "/history", .display_name = "history", .visible = true, .recent_order = 1 };
    const tasks = try a.alloc(wire.TaskWire, task_count);
    for (tasks, 0..) |*task, ti| {
        const runs = try a.alloc(wire.RunWire, run_count);
        for (runs, 0..) |*run, ri| run.* = .{
            .id = ri + 1,
            .generation = ri + 1,
            .coverage = "excluded",
            .execution_generation = 1,
            .execution_protocol = "openai_responses",
            .execution_model = "model",
            .permission_profile = "approval_required",
            .permission_interaction = "interactive",
            .input = .{ .kind = "text", .text = body, .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .redacted = false },
            .assistant = body,
            .assistant_redacted = false,
            .commentary_ends = &.{},
            .assistant_output_kind = "final",
            .assistant_output_start = 0,
            .phase = "completed",
            .outcome = "completed",
            .cause = null,
            .usage = .{ .input_tokens = 0, .output_tokens = 0, .cache_read_input_tokens = 0, .cache_creation_input_tokens = 0 },
            .tools = &.{},
            .diagnostic = "",
            .diagnostic_truncated = false,
            .diagnostic_redacted = false,
            .event_projection_failure = null,
            .next_activity_order = 1,
        };
        task.* = .{
            .id = ti + 1,
            .recent_order = ti + 1,
            .workspace_id = 1,
            .workspace_epoch = 1,
            .workspace_root = workspaces[0].canonical_root,
            .title = "history",
            .title_redacted = false,
            .archived = false,
            .permission_profile = "approval_required",
            .permission_interaction = "interactive",
            // SQLite stores the resolved value; null only marks a legacy framed import.
            .last_live_profile_run_id = 0,
            .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_responses", .model = "model" },
            .next_run_generation = run_count + 1,
            .active_operation = null,
            .runs = runs,
            .compacts = &.{},
            .ui_history = &.{},
        };
    }
    return .{ .next_workspace_id = 2, .next_workspace_recent_order = 2, .next_task_id = task_count + 1, .next_task_recent_order = task_count + 1, .workspaces = workspaces, .tasks = tasks };
}

test "SQLite history typed load owns its data and retries partial oversized pages without duplicate adoption" {
    const Counted = struct {
        database: sql.Database,
        run_queries: usize = 0,
        injected: bool = false,
        fn query(context: *anyopaque, text: []const u8, params: []const sql.Value, receiver: sql.RowReceiver) sql.QueryOutcome {
            const self: *@This() = @ptrCast(@alignCast(context));
            const runs = std.mem.indexOf(u8, text, "FROM runs ") != null;
            if (runs) self.run_queries += 1;
            const outcome = self.database.query(text, params, receiver);
            // Storage can emit a partial prefix before detecting its byte
            // budget. Force that case with real rows through the real sink.
            if (runs and !self.injected and std.mem.endsWith(u8, text, "LIMIT 64")) {
                self.injected = true;
                return .resource_exhausted;
            }
            return outcome;
        }
        fn mutate(_: *anyopaque, _: []const sql.Mutation) sql.MutationOutcome {
            return .rejected;
        }
        fn maintain(_: *anyopaque, _: sql.Maintenance) sql.QueryOutcome {
            return .rejected;
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var store = try Store.init(std.testing.io, a, directory);
    var store_live = true;
    defer if (store_live) store.deinit();
    if (try store.load(a, 1)) |value| {
        var owned = value;
        owned.deinit();
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var candidate: wire.Candidate = .{ .value = try testHistory(arena.allocator(), 1, 130, "body\x00preserved") };
    try std.testing.expectEqual(wire.Commit.committed, store.commit(&candidate, true));
    var counted: Counted = .{ .database = store.database.?.capability() };
    const loaded = try product.loadHistory(arena.allocator(), a, .{ .context = &counted, .query_fn = Counted.query, .mutate_fn = Counted.mutate, .maintain_fn = Counted.maintain }, store.limits);
    try std.testing.expect(counted.injected);
    try std.testing.expectEqual(@as(usize, 7), counted.run_queries);
    try std.testing.expectEqual(@as(usize, 130), loaded.value.tasks[0].runs.len);
    for (loaded.value.tasks[0].runs, 0..) |run, i| {
        try std.testing.expectEqual(i + 1, run.id);
        try std.testing.expectEqualStrings("body\x00preserved", run.assistant);
    }
    var restored = (try store.load(a, 1)).?;
    defer restored.deinit();
    store.deinit();
    store_live = false;
    try std.testing.expectEqualStrings("body\x00preserved", restored.value.tasks[0].runs[129].assistant);
    try std.testing.expectEqual(@as(usize, 0), restored.task_frames.len);
}

test "SQLite history confirms unknown without replay and backfills failed unrelated changes" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = try testHistory(arena.allocator(), 2, 1, "message");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    var bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    state.tasks[0].title = "pending change";
    store.database.?.test_hooks.commit_failure = error.IoFailed;
    bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.failed, commitFixture(&store, bytes, true));
    store.database.?.test_hooks.commit_failure = null;
    try std.testing.expect(store.refreshConfirmed());
    state.tasks[1].title = "unrelated change";
    store.database.?.test_hooks.lose_ack_after_commit = true;
    bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    var recovered = try wire.decodeRecovering(a, bytes, store.limits);
    defer recovered.deinit();
    var candidate: wire.Candidate = .{ .value = recovered.value, .preserved = recovered.preserved };
    // A confirmed commit returns its unknown outcome; the writer's readback,
    // not the commit, decides it.
    try std.testing.expectEqual(wire.Commit.outcome_unknown, store.commit(&candidate, true));
    try std.testing.expect(store.pending != null);
    try std.testing.expectEqual(wire.Commit.committed, store.resolve(candidate.token.?));
    const loaded = try product.loadHistory(arena.allocator(), std.testing.allocator, store.database.?.capability(), store.limits);
    try std.testing.expectEqualStrings("pending change", loaded.value.tasks[0].title);
    try std.testing.expectEqualStrings("unrelated change", loaded.value.tasks[1].title);
    try std.testing.expect(store.pending == null);
}

test "SQLite history never reads back a pending write on the way to another commit" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    var unknown: wire.Candidate = .{ .value = try testHistory(arena.allocator(), 1, 1, "landed without an answer") };
    store.database.?.test_hooks.lose_ack_after_commit = true;
    try std.testing.expectEqual(wire.Commit.outcome_unknown, store.commit(&unknown, false));
    const token = unknown.token.?;
    const witness = store.repository.?.witness;

    // The write did land, so a readback would decide it at once. Neither an
    // ordinary nor a confirmed commit performs one: both wait, the pending
    // write stays as it is, and a scoped handoff is refused before any row.
    var newer: wire.Candidate = .{ .value = try testHistory(arena.allocator(), 1, 1, "newer memory") };
    try std.testing.expectEqual(wire.Commit.outcome_unknown, store.commit(&newer, false));
    try std.testing.expectEqual(wire.Commit.outcome_unknown, store.commit(&newer, true));
    newer.header_scope = .{ .task_ids = &.{1} };
    try std.testing.expectEqual(wire.Commit.failed, store.commit(&newer, true));
    newer.header_scope = null;
    try std.testing.expect(store.pending != null);
    try std.testing.expect(std.meta.eql(witness, store.repository.?.witness));

    try std.testing.expectEqual(wire.Commit.committed, store.resolve(token));
    try std.testing.expect(store.pending == null);
    try std.testing.expectEqual(wire.Commit.committed, store.commit(&newer, false));
    const loaded = try product.loadHistory(arena.allocator(), a, store.database.?.capability(), store.limits);
    try std.testing.expectEqualStrings("newer memory", loaded.value.tasks[0].runs[0].assistant);
}

test "SQLite history slot reuse restores Task and Workspace identity order" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var state = try testHistory(aa, 3, 1, "message");
    const workspaces = try aa.alloc(wire.WorkspaceWire, 3);
    for (workspaces, 0..) |*workspace, i| {
        workspace.* = state.workspaces[0];
        workspace.id = i + 1;
        workspace.canonical_root = try std.fmt.allocPrint(aa, if (builtin.os.tag == .windows) "C:/workspace-{d}" else "/workspace-{d}", .{i});
        state.tasks[i].workspace_id = workspace.id;
        state.tasks[i].workspace_root = workspace.canonical_root;
    }
    state.workspaces = workspaces;
    state.next_workspace_id = 4;
    {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, try wire.encodeAlloc(aa, state, .{}, store.limits), true));
        const original_tasks = state.tasks;
        state.tasks = try aa.dupe(wire.TaskWire, &.{ original_tasks[0], original_tasks[2] });
        state.workspaces = try aa.dupe(wire.WorkspaceWire, &.{ workspaces[0], workspaces[2] });
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, try wire.encodeAlloc(aa, state, .{}, store.limits), true));
        var inserted_task = original_tasks[1];
        inserted_task.id = 4;
        inserted_task.recent_order = 4;
        inserted_task.workspace_id = 4;
        var inserted_workspace = workspaces[1];
        inserted_workspace.id = 4;
        state.tasks = try aa.dupe(wire.TaskWire, &.{ original_tasks[0], inserted_task, original_tasks[2] });
        state.workspaces = try aa.dupe(wire.WorkspaceWire, &.{ workspaces[0], inserted_workspace, workspaces[2] });
        state.next_task_id = 5;
        state.next_task_recent_order = 5;
        state.next_workspace_id = 5;
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, try wire.encodeAlloc(aa, state, .{}, store.limits), true));
        state.tasks[2].title = "subsequent save";
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, try wire.encodeAlloc(aa, state, .{}, store.limits), true));
    }
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    const bytes = (try store.loadFixtureAlloc(a)).?;
    defer a.free(bytes);
    var loaded = try wire.decodeRecovering(a, bytes, store.limits);
    defer loaded.deinit();
    for ([_]u64{ 1, 3, 4 }, 0..) |id, i| {
        try std.testing.expectEqual(id, loaded.value.tasks[i].id);
        try std.testing.expectEqual(id, loaded.value.workspaces[i].id);
    }
    try std.testing.expectEqualStrings("subsequent save", loaded.value.tasks[1].title);
}

test "SQLite history newly learned credential is removed and repeated borrows do not rewrite" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "newly-discovered-value");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    store.credential("newly-discovered-value", true);
    const generation = store.repository.?.witness.generation;
    for (0..64) |_| {
        store.credential("newly-discovered-value", true);
        store.credential("newly-discovered-value", true);
    }
    try std.testing.expectEqual(generation, store.repository.?.witness.generation);
    const loaded = try product.loadHistory(arena.allocator(), std.testing.allocator, store.database.?.capability(), store.limits);
    try std.testing.expect(std.mem.indexOf(u8, loaded.value.tasks[0].runs[0].assistant, "newly-discovered-value") == null);
    const file = try store.legacy.dir.openFile(std.testing.io, file_name, .{});
    defer file.close(std.testing.io);
    const raw = try a.alloc(u8, @intCast(try file.length(std.testing.io)));
    defer a.free(raw);
    _ = try file.readPositionalAll(std.testing.io, raw, 0);
    try std.testing.expect(std.mem.indexOf(u8, raw, "newly-discovered-value") == null);
    try std.testing.expectEqual(wire.Commit.failed, commitFixture(&store, bytes, true));
    store.credential("newly-discovered-value", false);
    for (store.credentials.items) |slot| try std.testing.expectEqual(@as(usize, 0), slot.length);
    try std.testing.expectEqual(wire.Commit.failed, commitFixtureGeneration(&store, bytes, 1, true));
}

test "SQLite history learns a credential without waiting for the commit or readback that holds the database" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "learned-while-held");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    try std.testing.expect(store.syncCredentials(&.{}, true, .{}).ready.?);

    // A background readback holds the database. Waiting for it here would
    // never return: this thread is the holder.
    store.mutex.lockUncancelable(std.testing.io);
    store.credential("learned-while-held", true);
    const status = store.syncCredentials(&.{"learned-while-held"}, true, .{});
    // Whether the store is ready is not known while a holder works on it.
    try std.testing.expect(status.ready == null);
    try std.testing.expect(store.maintenance_due.load(.acquire));
    try std.testing.expect(store.credentials.items[0].pending);

    // The holder scrubs the history before it lets go.
    store.unlockDatabase();
    try std.testing.expect(!store.maintenance_due.load(.acquire));
    try std.testing.expect(!store.credentials.items[0].pending);
    // The next sync reads what that maintenance found.
    try std.testing.expect(store.syncCredentials(&.{"learned-while-held"}, true, .{}).ready.?);
    const loaded = try product.loadHistory(arena.allocator(), a, store.database.?.capability(), store.limits);
    try std.testing.expect(std.mem.indexOf(u8, loaded.value.tasks[0].runs[0].assistant, "learned-while-held") == null);
    try std.testing.expectEqual(wire.Commit.failed, commitFixture(&store, bytes, true));
}

test "SQLite history learns a credential while another thread holds the database, and that thread scrubs it" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "learned-across-threads");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    try std.testing.expect(store.syncCredentials(&.{}, true, .{}).ready.?);

    // The approval lane's worker holds the database, as a readback does.
    const Holder = struct {
        store: *Store,
        held: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        fn run(self: *@This()) void {
            self.store.mutex.lockUncancelable(std.testing.io);
            self.held.set(std.testing.io);
            self.release.wait(std.testing.io) catch {};
            self.store.unlockDatabase();
        }
    };
    var holder: Holder = .{ .store = &store };
    const thread = try std.Thread.spawn(.{}, Holder.run, .{&holder});
    try holder.held.wait(std.testing.io);
    // Neither call waits for the worker.
    store.credential("learned-across-threads", true);
    try std.testing.expect(store.syncCredentials(&.{"learned-across-threads"}, true, .{}).ready == null);
    try std.testing.expect(store.credentials.items[0].pending);
    holder.release.set(std.testing.io);
    thread.join();

    // The worker scrubbed the history before it let go.
    try std.testing.expect(!store.maintenance_due.load(.acquire));
    try std.testing.expect(!store.credentials.items[0].pending);
    try std.testing.expect(store.syncCredentials(&.{"learned-across-threads"}, true, .{}).ready.?);
    const loaded = try product.loadHistory(arena.allocator(), a, store.database.?.capability(), store.limits);
    try std.testing.expect(std.mem.indexOf(u8, loaded.value.tasks[0].runs[0].assistant, "learned-across-threads") == null);
}

test "SQLite history commits a clean write while a credential still waits for another scrub" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "nothing secret here");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    store.credential("held-in-memory", true);
    // Product could not scrub its own copy yet. That is not this write's:
    // its candidate was checked and the disk is clean, so it committed.
    store.credentials.items[0].memory_pending = true;
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    try std.testing.expect(store.pending == null);
    try std.testing.expect(!store.credentialsSettled());
}

test "SQLite history scrubs credentials learned together in one maintenance commit" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "first-batched-secret then second-batched-secret");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    const generation = store.repository.?.witness.generation;
    try std.testing.expect(store.syncCredentials(&.{ "first-batched-secret", "second-batched-secret" }, true, .{}).ready.?);
    // One history pass for both, not one each.
    try std.testing.expectEqual(generation + 1, store.repository.?.witness.generation);
    const loaded = try product.loadHistory(arena.allocator(), std.testing.allocator, store.database.?.capability(), store.limits);
    const assistant = loaded.value.tasks[0].runs[0].assistant;
    try std.testing.expect(std.mem.indexOf(u8, assistant, "first-batched-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, assistant, "second-batched-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, assistant, "then") != null);
}

test "SQLite history credential cleanup covers readonly retained memory and SQL while preserving the import source" {
    const Memory = struct {
        arena: std.heap.ArenaAllocator,
        value: wire.StateWire,
        preserved: wire.PreservedFrames,
        fail: bool = false,
        fn scrub(context: ?*anyopaque, secret: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.fail) return false;
            self.value = wire.security.redact(self.arena.allocator(), self.value, secret) catch return false;
            self.preserved = wire.security.redact(self.arena.allocator(), self.preserved, secret) catch return false;
            return true;
        }
    };
    const a = std.testing.allocator;
    for ([_][]const u8{ "none", "late-key\"\\\n" }) |secret| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
        defer a.free(directory);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        var state = try testHistory(aa, 1, 1, secret);
        state.next_task_id = 94;
        state.next_task_recent_order = 94;
        var rejected = state.tasks[0];
        rejected.id = 93;
        rejected.recent_order = 93;
        rejected.binding.protocol = "future_protocol";
        const retained = wire.RetainedRecord{ .kind = .task, .id = 93, .order = 93, .payload = try std.json.Stringify.valueAlloc(aa, rejected, .{}) };
        const plain = try wire.encodeAlloc(aa, state, .{ .retained = &.{retained} }, product.persistenceLimits(.{}, 16));
        const field = try std.fmt.allocPrint(aa, "\"future\":{s}", .{try std.json.Stringify.valueAlloc(aa, secret, .{})});
        const source = try wire.testing.addTaskField(try aa.alloc(u8, plain.len + field.len * 3 + 128), plain, field);
        var recovered = try wire.decodeRecovering(a, source, product.persistenceLimits(.{}, 16));
        defer recovered.deinit();
        var memory: Memory = .{ .arena = .init(a), .value = recovered.value, .preserved = recovered.preserved };
        defer memory.arena.deinit();
        const observer: wire.CredentialScrub = .{ .context = &memory, .apply_fn = Memory.scrub };
        {
            var store = try Store.init(std.testing.io, a, directory);
            defer store.deinit();
            try store.legacy.commit(source);
            if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
            memory.fail = true;
            try std.testing.expect(!store.syncCredentials(&.{secret}, true, observer).ready.?);
            try std.testing.expect(!store.syncCredentials(&.{}, true, observer).ready.?);
            var held = false;
            for (store.credentials.items) |slot| if (slot.memory_pending) {
                held = true;
                try std.testing.expect(slot.length != 0);
            };
            try std.testing.expect(held);
            memory.fail = false;
            try std.testing.expect(store.syncCredentials(&.{secret}, true, observer).ready.?);
            for (0..2) |_| {
                const bytes = try wire.encodeAlloc(aa, memory.value, memory.preserved, store.limits);
                try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
            }
            const legacy_bytes = (try store.legacy.loadAlloc(a)).?;
            defer a.free(legacy_bytes);
            try std.testing.expectEqualSlices(u8, source, legacy_bytes);
        }
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        try std.testing.expect(store.syncCredentials(&.{secret}, true, observer).ready.?);
        const loaded = try product.loadHistory(aa, std.testing.allocator, store.database.?.capability(), store.limits);
        try std.testing.expectEqual(@as(usize, 1), loaded.preserved.read_only_tasks.len);
        try std.testing.expectEqual(@as(usize, 1), loaded.preserved.retained.len);
        try std.testing.expectEqual(@as(u64, 93), loaded.preserved.retained[0].id);
        try std.testing.expect(!try wire.security.contains(a, loaded.value, secret));
        try std.testing.expect(!try wire.security.contains(a, loaded.preserved, secret));
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, try wire.encodeAlloc(aa, loaded.value, loaded.preserved, store.limits), true));
        const unchanged = (try store.legacy.loadAlloc(a)).?;
        defer a.free(unchanged);
        try std.testing.expectEqualSlices(u8, source, unchanged);
    }
}

test "SQLite history exceeding the old store size commits and survives restart" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const run_count = 32;
    var candidate: wire.Candidate = .{ .value = try testHistory(arena.allocator(), 1, run_count, "seed") };
    const task = &candidate.value.tasks[0];
    {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        var prepared = try store.repository.?.prepare(candidate.value, .{}, @splat(1));
        defer prepared.deinit();
        try std.testing.expectEqual(sql.MutationOutcome.committed, store.repository.?.commit(&prepared));
        // One state row, one workspace, one task and a row per run.
        try std.testing.expectEqual(@as(usize, 3 + run_count), prepared.changed_rows);

        for (task.runs, 0..) |*run, i| {
            const prompt = try arena.allocator().alloc(u8, store.limits.max_user_message_bytes);
            @memset(prompt, 'p');
            prompt[0] = 'A' + @as(u8, @intCast(i));
            run.input.text = prompt;
            const answer = try arena.allocator().alloc(u8, store.limits.max_assistant_message_bytes);
            @memset(answer, 'a');
            answer[0] = prompt[0];
            run.assistant = answer;
        }
        task.completion_seen_run_id = run_count;
        const encoded = try wire.encodeAlloc(a, candidate.value, .{}, store.limits);
        defer a.free(encoded);
        try std.testing.expect(encoded.len > wire.max_store_bytes);
        try std.testing.expectEqual(wire.Commit.committed, store.commit(&candidate, true));
        try std.testing.expectEqual(sql.QueryOutcome.ok, store.database.?.capability().maintain(.purge));
    }
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    var restored = (try store.load(a, 1)).?;
    defer restored.deinit();
    try std.testing.expect(!restored.degraded);
    try std.testing.expectEqualDeep(candidate.value, restored.value);
}

test "SQLite history restores legacy directories and admits another directory" {
    const a = std.testing.allocator;
    const limits: product.Limits = .{};
    const directory_count = 201;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    var store = try Store.init(std.testing.io, a, root);
    defer store.deinit();
    {
        const database = try sqlite.Database.create(std.testing.io, a, .{ .file = store.path }, product.history_migrations[0..11]);
        defer database.destroy() catch unreachable;
        var next_id: [8]u8 = undefined;
        std.mem.writeInt(u64, &next_id, directory_count + 1, .big);
        const first_id = "\x00\x00\x00\x00\x00\x00\x00\x01";
        try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{
            .sql = "INSERT INTO history_state(singleton,default_permission_profile,next_workspace_id,next_workspace_recent_order,next_task_id,next_task_recent_order,failures_json) VALUES(1,'approval_required',?1,?1,?2,?2,'[]')",
            .params = &.{ .{ .blob = &next_id }, .{ .blob = first_id } },
        } }}));
        for (1..directory_count + 1) |id| {
            const name = try std.fmt.allocPrint(a, "legacy-{d}", .{id});
            defer a.free(name);
            try temporary.dir.createDir(std.testing.io, name, .default_dir);
            const path = try temporary.dir.realPathFileAlloc(std.testing.io, name, a);
            defer a.free(path);
            var identity: [8]u8 = undefined;
            std.mem.writeInt(u64, &identity, id, .big);
            try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{.{ .statement = .{
                .sql = "INSERT INTO workspaces(id,epoch,kind,visible,recent_order,canonical_root,display_name,project_removed) VALUES(?1,?2,'manual',1,?1,?3,?4,?5)",
                .params = &.{ .{ .blob = &identity }, .{ .blob = first_id }, .{ .blob = path }, .{ .blob = name }, .{ .integer = @intFromBool(id != 1) } },
            } }}));
        }
    }
    const Restore = struct {
        fn load(context: ?*anyopaque) !?wire.RecoveredState {
            const history: *Store = @ptrCast(@alignCast(context.?));
            return history.load(std.testing.allocator, 1);
        }
    };
    const control = try a.create(product.Runtime);
    defer a.destroy(control);
    try product.TestSupport.initHistoryFixture(a, control, limits, .{
        .task_persistence = .{ .enabled = true, .context = &store, .restore_fn = Restore.load },
    });
    defer control.deinit();
    try std.testing.expect(!store.restore_failed);
    const output = try a.alloc(u8, 1024 * 1024);
    defer a.free(output);
    const bytes = try control.writeViewFixture(output, .{ .management = .skills });
    const decoded = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer decoded.deinit();
    const directories = decoded.value.object.get("workspaces").?.array.items;
    try std.testing.expectEqual(directory_count, directories.len);
    for (directories) |entry| {
        const id = try std.fmt.parseInt(u64, entry.object.get("id").?.string, 10);
        try std.testing.expectEqual(id == 1, entry.object.get("projectEntry").?.bool);
        try std.testing.expectEqualStrings("available", entry.object.get("authorization").?.string);
    }
    _ = try control.openWorkspace(.{ .workspace_root = root, .intent = .directory, .trust = .explicitly_trusted });
}

test "SQLite history newer schema cannot be replaced through recovery" {
    for ([_]bool{ false, true }) |json_marker| {
        const a = std.testing.allocator;
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
        defer a.free(directory);
        const path = try std.fs.path.join(a, &.{ directory, file_name });
        defer a.free(path);
        {
            var store = try Store.init(std.testing.io, a, directory);
            defer store.deinit();
            if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        }
        const newer = product.history_migrations[0..product.history_migrations.len].* ++ [_]sql.Migration{.{ .version = product.history_migrations.len + 1, .name = "future_history", .sql = if (json_marker) "-- Typed JSON acceptance changed, no DDL required.\nSELECT 1;" else "CREATE TABLE future_history(value INTEGER NOT NULL) STRICT;" }};
        const database = try sqlite.Database.create(std.testing.io, a, .{ .file = path }, &newer);
        try database.destroy();
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        try std.testing.expectError(error.VersionUnknown, store.loadFixtureAlloc(a));
        try std.testing.expect(store.incompatible);
        try std.testing.expectEqual(wire.Commit.failed, commitFixture(&store, "not a candidate", false));
        try std.testing.expectEqual(wire.Commit.failed, recoverFixture(&store, "not a candidate"));
        const reopened = try sqlite.Database.create(std.testing.io, a, .{ .file = path }, &newer);
        try reopened.destroy();
    }
}

test "SQLite history from before 0014 refuses a store whose Run keeps more than 32 Tool records" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "message");
    const tools = try arena.allocator().alloc(wire.ToolWire, 40);
    for (tools, 0..) |*tool, index| tool.* = .{
        .id = try std.fmt.allocPrint(arena.allocator(), "tool-{d}", .{index + 1}),
        .order = index + 1,
        .name = "Bash",
        .input = "{}",
        .progress = "",
        .content = "ok",
        .state = "completed",
        .is_error = false,
        .elapsed_ms = 1,
        .input_truncated = false,
        .progress_truncated = false,
        .content_truncated = false,
        .redacted = false,
    };
    state.tasks[0].runs[0].tools = tools;
    state.tasks[0].runs[0].next_activity_order = tools.len + 1;
    const saved = saved: {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
        break :saved (try store.loadFixtureAlloc(a)).?;
    };
    defer a.free(saved);
    {
        // The last build before 0014 knows the migrations up to 0013 and
        // would take a Run with more than 32 records for a corrupt store.
        const unbounded = 13;
        try std.testing.expectEqualStrings("unbounded_run_tools", product.history_migrations[unbounded].name);
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        store.migrations = product.history_migrations[0..unbounded];
        try std.testing.expectError(error.VersionUnknown, store.loadFixtureAlloc(a));
        try std.testing.expect(store.incompatible);
        try std.testing.expectEqual(wire.Commit.failed, commitFixture(&store, saved, true));
        try std.testing.expectEqual(wire.Commit.failed, recoverFixture(&store, saved));
    }
    // It wrote and quarantined nothing: no backup or stage file appears and
    // this build reads the same history under the same migrations.
    var listing = try temporary.dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer listing.close(std.testing.io);
    var entries = listing.iterate();
    while (try entries.next(std.testing.io)) |entry| {
        try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".bak"));
        try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".tmp"));
    }
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    const reloaded = (try store.loadFixtureAlloc(a)).?;
    defer a.free(reloaded);
    try std.testing.expectEqualStrings(saved, reloaded);
    try std.testing.expectEqual(@as(u32, product.history_migrations.len), store.database.?.schemaVersion());
}

test "SQLite history keeps all 1000 Tool records of a Run through commit and reopen" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const state = try testHistory(scratch, 1, 1, "message");
    const large = try scratch.alloc(u8, 256 * 1024);
    @memset(large, 'y');
    const tools = try scratch.alloc(wire.ToolWire, 1000);
    for (tools, 1..) |*tool, position| {
        const path = try std.fmt.allocPrint(scratch, "src/file-{d}.zig", .{position});
        const refs = try scratch.alloc(wire.FileReferenceWire, 1);
        refs[0] = .{
            .id = try std.fmt.allocPrint(scratch, "file-1-1-{d}-1", .{position}),
            .title = "file",
            .display_path = path,
            .kind = "read",
            .locator_kind = "workspace_path",
            .locator = path,
        };
        tool.* = .{
            .id = try std.fmt.allocPrint(scratch, "tool-{d}", .{position}),
            .order = position,
            .name = "Read",
            .input = "{}",
            .progress = "",
            .content = if (position == 500) large else "ok",
            .state = if (position == 250) "failed" else "completed",
            .is_error = position == 250,
            .elapsed_ms = position,
            .input_truncated = false,
            .progress_truncated = false,
            .content_truncated = false,
            .redacted = false,
            .file_refs = refs,
        };
    }
    state.tasks[0].runs[0].tools = tools;
    state.tasks[0].runs[0].next_activity_order = tools.len + 1;
    const saved = saved: {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        const bytes = try wire.encodeAlloc(scratch, state, .{}, store.limits);
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
        break :saved (try store.loadFixtureAlloc(a)).?;
    };
    defer a.free(saved);
    // A new Store reads every record back from SQLite, as a cold start does.
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    var restored = (try store.load(a, 1)).?;
    defer restored.deinit();
    const run = restored.value.tasks[0].runs[0];
    try std.testing.expectEqual(@as(usize, 1000), run.tools.len);
    for ([_]u64{ 33, 250, 500, 1000 }) |position| {
        const tool = for (run.tools) |entry| {
            if (entry.order == position) break entry;
        } else return error.MissingToolRecord;
        var expected: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "tool-{d}", .{position}), tool.id);
        try std.testing.expectEqual(position, tool.elapsed_ms);
        try std.testing.expectEqualStrings(if (position == 250) "failed" else "completed", tool.state);
        try std.testing.expectEqual(@as(usize, if (position == 500) large.len else 2), tool.content.len);
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "src/file-{d}.zig", .{position}), tool.file_refs.?[0].display_path);
    }
    const reloaded = try wire.encodeAlloc(a, restored.value, restored.preserved, store.limits);
    defer a.free(reloaded);
    try std.testing.expectEqualStrings(saved, reloaded);
}

test "SQLite history recovery publication unknown is confirmed before a newer candidate" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "message");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    var bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    store.publish_sync_fault = true;
    try std.testing.expectEqual(wire.Commit.outcome_unknown, recoverFixture(&store, bytes));
    try std.testing.expect(store.pending_publication != null);
    const token = store.pending_publication.?;
    var wrong_token = token;
    wrong_token[0] ^= 1;
    try std.testing.expectEqual(wire.Commit.outcome_unknown, store.resolve(wrong_token));
    try std.testing.expectEqual(wire.Commit.outcome_unknown, store.resolve(token));
    state.tasks[0].title = "newer in-memory change";
    bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    store.publish_sync_fault = false;
    try std.testing.expectEqual(wire.Commit.committed, store.resolve(token));
    try std.testing.expect(store.pending_publication == null);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    const loaded = try product.loadHistory(arena.allocator(), std.testing.allocator, store.database.?.capability(), store.limits);
    try std.testing.expectEqualStrings("newer in-memory change", loaded.value.tasks[0].title);
}

test "SQLite history preserves opaque records while saving unrelated Task changes" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = try testHistory(arena.allocator(), 1, 1, "message");
    state.next_task_id = 301;
    state.next_task_recent_order = 301;
    const retained: wire.PreservedFrames = .{ .retained = &.{.{ .kind = .task, .id = 300, .order = 300, .payload = "{\"future\":true}" }} };
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    const original = try wire.encodeAlloc(arena.allocator(), state, retained, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, original, true));
    state.tasks[0].title = "updated";
    const changed = try wire.encodeAlloc(arena.allocator(), state, retained, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, changed, true));
    const loaded = try product.loadHistory(arena.allocator(), std.testing.allocator, store.database.?.capability(), store.limits);
    try std.testing.expectEqualStrings("updated", loaded.value.tasks[0].title);
    try std.testing.expectEqualStrings(retained.retained[0].payload, loaded.preserved.retained[0].payload);
}

test "SQLite history credential rotation releases retired owned copies" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    for (0..140) |generation| {
        var buffer: [64]u8 = undefined;
        const value = try std.fmt.bufPrint(&buffer, "rotating-owned-credential-{d}", .{generation});
        try std.testing.expect(store.syncCredentials(&.{value}, true, .{}).ready.?);
        var retained: usize = 0;
        for (store.credentials.items) |slot| if (slot.length != 0) {
            retained += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), retained);
    }
    try std.testing.expect(store.syncCredentials(&.{}, true, .{}).ready.?);
    for (store.credentials.items) |slot| try std.testing.expectEqual(@as(usize, 0), slot.length);
}

test "SQLite history partial quarantine prevents reimport and preserves the old WAL" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "memory facts");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try store.legacy.commit(bytes);
    const evidence = recovery_prefix ++ "interrupted." ++ file_name ++ ".bak";
    try store.legacy.dir.writeFile(std.testing.io, .{ .sub_path = evidence, .data = "old database evidence" });
    try store.legacy.dir.writeFile(std.testing.io, .{ .sub_path = file_name ++ "-wal", .data = "old WAL evidence" });
    try std.testing.expectError(error.RecoveryPending, store.loadFixtureAlloc(a));
    try std.testing.expect(!try store.exists(file_name));
    try std.testing.expectEqual(wire.Commit.committed, recoverFixture(&store, bytes));
    try std.testing.expect(try store.exists(evidence));
    const loaded = try product.loadHistory(arena.allocator(), std.testing.allocator, store.database.?.capability(), store.limits);
    try std.testing.expectEqualStrings("memory facts", loaded.value.tasks[0].runs[0].assistant);
}

test "SQLite history import ignores legacy recovery temp beside a valid legacy store" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    const bytes = try wire.encodeAlloc(arena.allocator(), try testHistory(arena.allocator(), 1, 1, "import me"), .{}, store.limits);
    try store.legacy.commit(bytes);
    const legacy_temp = ".workbench-history.recovery.interrupted.tmp";
    try store.legacy.dir.writeFile(std.testing.io, .{ .sub_path = legacy_temp, .data = "legacy staged bytes" });
    try std.testing.expect(!try store.hasSqlRecoveryEvidence());
    var restored = (try store.load(a, 1)).?;
    defer restored.deinit();
    try std.testing.expectEqualStrings("import me", restored.value.tasks[0].runs[0].assistant);
    try std.testing.expect(try store.exists(legacy_temp));
    const legacy = (try store.legacy.loadAlloc(a)).?;
    defer a.free(legacy);
    try std.testing.expectEqualSlices(u8, bytes, legacy);
}

test "SQLite history import of a legacy store that lost a record owns no directory already on disk" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]bool{ false, true }) |damaged| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
        defer a.free(directory);
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        const intact = try wire.encodeAlloc(arena.allocator(), try testHistory(arena.allocator(), 1, 1, "import me"), .{}, store.limits);
        // A frame whose header no longer reads: whatever Task it held is
        // named nowhere.
        const bytes = if (damaged) try std.mem.concat(arena.allocator(), u8, &.{ intact, "MWTF" ++ [_]u8{0xaa} ** 32 }) else intact;
        try store.legacy.commit(bytes);
        var restored = (try store.load(a, 42)).?;
        defer restored.deinit();
        try std.testing.expectEqualStrings("import me", restored.value.tasks[0].runs[0].assistant);
        try std.testing.expectEqual(@as(u64, if (damaged) 42 else 1), restored.value.owned_task_floor);
    }
}

test "SQLite history staged recovery cannot be mistaken for legacy recovery or empty history" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    const sql_temp = recovery_prefix ++ "interrupted.tmp";
    try store.legacy.dir.writeFile(std.testing.io, .{ .sub_path = sql_temp, .data = "SQL staged bytes" });
    const legacy = try store.legacy.loadAlloc(a);
    defer if (legacy) |bytes| a.free(bytes);
    try std.testing.expect(legacy == null);
    try std.testing.expect(try store.hasSqlRecoveryEvidence());
    try std.testing.expectError(error.RecoveryPending, store.load(a, 1));
    try std.testing.expect(!try store.exists(file_name));
    try std.testing.expect(try store.exists(sql_temp));
}

test "SQLite history reopens a poisoned maintenance connection before retry" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "late-known-value");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    var bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    store.database.?.test_hooks.fail_maintenance_sync = true;
    try std.testing.expect(!store.syncCredentials(&.{"late-known-value"}, true, .{}).ready.?);
    try std.testing.expect(store.requires_reopen);
    state.tasks[0].runs[0].assistant = "***";
    state.tasks[0].runs[0].input.text = "***";
    bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    try std.testing.expect(!store.requires_reopen);
}

test "SQLite history that cannot be opened or upgraded stays as it was, and is taken once it can" {
    const a = std.testing.allocator;
    for ([_]anyerror{ error.StorageFull, error.OutOfMemory, error.Busy, error.PathUnavailable, error.MigrationFailed, error.Unexpected }) |fault| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
        defer a.free(directory);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const bytes = try wire.encodeAlloc(arena.allocator(), try testHistory(arena.allocator(), 1, 1, "kept words"), .{}, product.persistenceLimits(.{}, 0));
        {
            var store = try Store.init(std.testing.io, a, directory);
            defer store.deinit();
            if (try store.loadFixtureAlloc(a)) |loaded| a.free(loaded);
            try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
        }
        const before = try temporary.dir.readFileAlloc(std.testing.io, file_name, a, .limited(16 * 1024 * 1024));
        defer a.free(before);
        for ([_]bool{ false, true }) |again| {
            var store = try Store.init(std.testing.io, a, directory);
            defer store.deinit();
            store.open_fault = fault;
            try std.testing.expectError(fault, store.loadFixtureAlloc(a));
            try std.testing.expect(store.restore_failed and !store.damaged);
            try std.testing.expectEqual(again, store.unread_before);
            var state = (try wire.decodeRecovering(a, bytes, store.limits));
            defer state.deinit();
            var candidate: wire.Candidate = .{ .value = state.value, .preserved = state.preserved };
            // The second start may give it up, but it reads again by then.
            if (again) store.open_fault = null;
            try std.testing.expectEqual(wire.Commit.failed, store.recover(&candidate));
            try std.testing.expectEqual(again, candidate.readable);
            if (!again) {
                const after = try temporary.dir.readFileAlloc(std.testing.io, file_name, a, .limited(16 * 1024 * 1024));
                defer a.free(after);
                try std.testing.expectEqualSlices(u8, before, after);
            }
        }
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        try std.testing.expect(try store.exists(unread_name));
        var restored = (try store.load(a, 1)).?;
        defer restored.deinit();
        try std.testing.expectEqualStrings("kept words", restored.value.tasks[0].runs[0].assistant);
        try std.testing.expect(!try store.exists(unread_name));
    }
}

test "SQLite history that was not taken gets no credential maintenance" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bytes = try wire.encodeAlloc(arena.allocator(), try testHistory(arena.allocator(), 1, 1, "late-known-value"), .{}, product.persistenceLimits(.{}, 0));
    {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        if (try store.loadFixtureAlloc(a)) |loaded| a.free(loaded);
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    }
    {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        // Everything was read, and the disk refused the last step.
        store.publish_sync_fault = true;
        try std.testing.expectError(error.SyncFailed, store.loadFixtureAlloc(a));
        store.publish_sync_fault = false;
        try std.testing.expect(!store.syncCredentials(&.{"late-known-value"}, true, .{}).ready.?);
        store.credential("late-known-value", true);
        try std.testing.expectEqual(wire.Commit.failed, commitFixture(&store, bytes, true));
        try std.testing.expect(store.instance() == null);
    }
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    var restored = (try store.load(a, 1)).?;
    defer restored.deinit();
    try std.testing.expectEqualStrings("late-known-value", restored.value.tasks[0].runs[0].assistant);
}

test "SQLite recovery failures never reuse a closed connection or retire a valid legacy store" {
    const a = std.testing.allocator;
    for (0..2) |fault| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
        defer a.free(directory);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        var state = try testHistory(aa, 1, 1, "legacy facts");
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        const original = try wire.encodeAlloc(aa, state, .{}, store.limits);
        try store.legacy.commit(original);
        if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        state.tasks[0].title = "after failed recovery";
        const bytes = try wire.encodeAlloc(aa, state, .{}, store.limits);
        store.recovery_fault = if (fault == 0) .after_close else .after_quarantine;
        try std.testing.expectEqual(wire.Commit.failed, recoverFixture(&store, bytes));
        try std.testing.expect(store.database == null);
        const retained = (try store.legacy.loadAlloc(a)).?;
        defer a.free(retained);
        try std.testing.expectEqualSlices(u8, original, retained);
        // An intact canonical can be reopened. A partly quarantined one must
        // stay blocked until explicit recovery, never initialize an empty DB.
        try std.testing.expectEqual(if (fault == 0) wire.Commit.committed else wire.Commit.failed, commitFixture(&store, bytes, true));
        store.recovery_fault = .none;
        try std.testing.expectEqual(wire.Commit.committed, recoverFixture(&store, bytes));
        const loaded = try product.loadHistory(aa, std.testing.allocator, store.database.?.capability(), store.limits);
        try std.testing.expectEqualStrings("after failed recovery", loaded.value.tasks[0].title);
        const still_retained = (try store.legacy.loadAlloc(a)).?;
        defer a.free(still_retained);
        try std.testing.expectEqualSlices(u8, original, still_retained);
    }
}

test "SQLite explicit recovery retires only the failed legacy import source" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    try store.legacy.dir.writeFile(std.testing.io, .{ .sub_path = wire.file_name, .data = "not a history file" });
    _ = store.loadFixtureAlloc(a) catch null;
    try std.testing.expect(store.legacy_import_failed);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 0, 0, "");
    const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, store.limits);
    try std.testing.expectEqual(wire.Commit.committed, recoverFixture(&store, bytes));
    try std.testing.expect(!try store.exists(wire.file_name));
    try std.testing.expect(try store.hasSqlRecoveryEvidence());
}

test "SQLite large single Task backfills beyond batch bytes and recovers above 32 MiB" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const body = try aa.alloc(u8, 128 * 1024);
    @memset(body, 'x');
    var state = try testHistory(aa, 1, 136, body);
    const all_runs = state.tasks[0].runs;
    {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
        state.tasks[0].runs = all_runs[0..1];
        state.tasks[0].next_run_generation = 2;
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, try wire.encodeAlloc(aa, state, .{}, store.limits), true));
        state.tasks[0].runs = all_runs;
        state.tasks[0].next_run_generation = 137;
        var bytes = try wire.encodeAlloc(a, state, .{}, store.limits);
        defer a.free(bytes);
        try std.testing.expect(bytes.len > 32 * 1024 * 1024);
        var decoded = try wire.decodeRecovering(a, bytes, store.limits);
        defer decoded.deinit();
        try std.testing.expect(!decoded.degraded);
        try std.testing.expectEqual(@as(usize, 136), decoded.value.tasks[0].runs.len);
        store.database.?.test_hooks.commit_failure = error.IoFailed;
        try std.testing.expectEqual(wire.Commit.failed, commitFixture(&store, bytes, true));
        // One unrelated receipt change must carry every previously failed Run.
        state.tasks[0].completion_seen_run_id = 136;
        a.free(bytes);
        bytes = try wire.encodeAlloc(a, state, .{}, store.limits);
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
        try std.testing.expectEqual(wire.Commit.committed, recoverFixture(&store, bytes));
    }
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    const bytes = (try store.loadFixtureAlloc(a)).?;
    defer a.free(bytes);
    var loaded = try wire.decodeRecovering(a, bytes, store.limits);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 136), loaded.value.tasks[0].runs.len);
    try std.testing.expectEqual(@as(?u64, 136), loaded.value.tasks[0].completion_seen_run_id);
    try std.testing.expectEqualSlices(u8, body, loaded.value.tasks[0].runs[135].assistant);
}

test "SQLite history ignores a changed or corrupt retired source and releases SQL credential leases" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var state = try testHistory(aa, 1, 1, "late-known-value");
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    if (try store.loadFixtureAlloc(a)) |bytes| a.free(bytes);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, try wire.encodeAlloc(aa, state, .{}, store.limits), true));
    const retired_source = "corrupted import source: late-known-value";
    try store.legacy.dir.writeFile(std.testing.io, .{ .sub_path = wire.file_name, .data = retired_source });
    try std.testing.expect(store.syncCredentials(&.{"late-known-value"}, true, .{}).ready.?);
    const clean = try product.loadHistory(aa, std.testing.allocator, store.database.?.capability(), store.limits);
    try std.testing.expect(std.mem.indexOf(u8, clean.value.tasks[0].runs[0].assistant, "late-known-value") == null);
    state.tasks[0].runs[0].input.text = "safe input";
    state.tasks[0].runs[0].assistant = "safe answer";
    state.tasks[0].title = "SQL remains authoritative";
    const bytes = try wire.encodeAlloc(aa, state, .{}, store.limits);
    for (0..3) |_| try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
    try std.testing.expect(store.pending == null);
    try std.testing.expect(store.syncCredentials(&.{}, true, .{}).ready.?);
    try std.testing.expectEqual(@as(usize, 0), store.credentials.items.len);
    try std.testing.expectEqual(wire.Commit.committed, recoverFixture(&store, bytes));
    try std.testing.expect(try store.exists(wire.file_name));
    if (try store.loadFixtureAlloc(a)) |reloaded| a.free(reloaded);
    try std.testing.expect(store.syncCredentials(&.{}, true, .{}).ready.?);
    const unchanged = (try store.legacy.loadAlloc(a)).?;
    defer a.free(unchanged);
    try std.testing.expectEqualSlices(u8, retired_source, unchanged);
    const loaded = try product.loadHistory(aa, std.testing.allocator, store.database.?.capability(), store.limits);
    try std.testing.expectEqualStrings("SQL remains authoritative", loaded.value.tasks[0].title);
}

test "SQLite history restarts without opening an unreadable retired source" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(directory);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const state = try testHistory(arena.allocator(), 1, 1, "SQL survives retired source");
    const bytes = try wire.encodeAlloc(arena.allocator(), state, .{}, product.persistenceLimits(.{}, 16));
    {
        var store = try Store.init(std.testing.io, a, directory);
        defer store.deinit();
        if (try store.loadFixtureAlloc(a)) |loaded| a.free(loaded);
        try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, bytes, true));
        // Opening this name as the former canonical file must fail. SQL
        // startup and credential maintenance must not attempt to open it.
        try store.legacy.dir.createDir(std.testing.io, wire.file_name, .default_dir);
    }
    var store = try Store.init(std.testing.io, a, directory);
    defer store.deinit();
    const loaded = (try store.loadFixtureAlloc(a)).?;
    defer a.free(loaded);
    var restored = try wire.decodeRecovering(a, loaded, store.limits);
    defer restored.deinit();
    try std.testing.expectEqualStrings("SQL survives retired source", restored.value.tasks[0].runs[0].assistant);
    try std.testing.expect(store.syncCredentials(&.{"new-credential"}, true, .{}).ready.?);
    try std.testing.expectEqual(wire.Commit.committed, commitFixture(&store, loaded, true));
}

const relocation_old_root = "/Users/someone/Library/Application Support/Old Data";
const relocation_new_root = "/Users/someone/Library/Application Support/Product/Data";

fn seedRelocationHistory(store: *Store) !void {
    const a = std.testing.allocator;
    // Rows written as a build from before migration 12 wrote them; `load`
    // brings the database up to date first.
    const database = try sqlite.Database.create(std.testing.io, a, .{ .file = store.path }, product.history_migrations[0..11]);
    defer database.destroy() catch unreachable;
    const first_id = "\x00\x00\x00\x00\x00\x00\x00\x01";
    const second_id = "\x00\x00\x00\x00\x00\x00\x00\x02";
    const next_id = "\x00\x00\x00\x00\x00\x00\x00\x03";
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.capability().mutate(&.{
        .{ .statement = .{
            .sql = "INSERT INTO history_state(singleton,default_permission_profile,next_workspace_id,next_workspace_recent_order,next_task_id,next_task_recent_order,failures_json) VALUES(1,'approval_required',?1,?1,?2,?2,'[]')",
            .params = &.{ .{ .blob = next_id }, .{ .blob = first_id } },
        } },
        .{ .statement = .{
            .sql = "INSERT INTO workspaces(id,epoch,kind,visible,recent_order,canonical_root,display_name,project_removed) VALUES(?1,?1,'manual',1,?1,?2,?3,0)",
            .params = &.{ .{ .blob = first_id }, .{ .blob = relocation_old_root ++ "/workspaces/0123456789abcdef" }, .{ .blob = "moved" } },
        } },
        .{ .statement = .{
            .sql = "INSERT INTO workspaces(id,epoch,kind,visible,recent_order,canonical_root,display_name,project_removed) VALUES(?1,?2,'manual',1,?1,?3,?4,0)",
            .params = &.{ .{ .blob = second_id }, .{ .blob = first_id }, .{ .blob = "/Users/someone/Documents/project" }, .{ .blob = "elsewhere" } },
        } },
    }));
}

const RootRows = struct {
    roots: [4][]u8 = undefined,
    count: usize = 0,
    fn receive(context: *anyopaque, row: sql.Row) void {
        const self: *RootRows = @ptrCast(@alignCast(context));
        const value = row.value(0);
        const bytes = switch (value) {
            .blob => |b| b,
            .text => |t| t,
            else => "",
        };
        self.roots[self.count] = std.testing.allocator.dupe(u8, bytes) catch unreachable;
        self.count += 1;
    }
    fn deinit(self: *RootRows) void {
        for (self.roots[0..self.count]) |root| std.testing.allocator.free(root);
    }
};

fn queryRoots(store: *Store, text: []const u8) !RootRows {
    var rows: RootRows = .{};
    try std.testing.expectEqual(sql.QueryOutcome.ok, store.database.?.capability().query(text, &.{}, .{ .context = &rows, .receive_fn = RootRows.receive }));
    return rows;
}

test "SQLite history follows a moved data root once and records the move in the same commit" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    {
        var store = try Store.init(std.testing.io, a, root);
        defer store.deinit();
        try seedRelocationHistory(&store);
    }
    for (0..2) |_| {
        var store = try Store.init(std.testing.io, a, root);
        defer store.deinit();
        store.relocation = .{ .old_root = relocation_old_root, .new_root = relocation_new_root };
        var restored = (try store.load(a, 1)).?;
        defer restored.deinit();
        try std.testing.expectEqual(Store.RelocationOutcome.relocated, store.relocation_outcome);
        try std.testing.expectEqualStrings(relocation_new_root ++ "/workspaces/0123456789abcdef", restored.value.workspaces[0].canonical_root);
        try std.testing.expectEqualStrings("/Users/someone/Documents/project", restored.value.workspaces[1].canonical_root);

        var stored = try queryRoots(&store, "SELECT canonical_root FROM workspaces ORDER BY id");
        defer stored.deinit();
        try std.testing.expectEqual(@as(usize, 2), stored.count);
        try std.testing.expectEqualStrings(relocation_new_root ++ "/workspaces/0123456789abcdef", stored.roots[0]);
        var recorded = try queryRoots(&store, "SELECT old_root FROM data_root_relocations");
        defer recorded.deinit();
        // The second launch finds nothing to move and records nothing twice.
        try std.testing.expectEqual(@as(usize, 1), recorded.count);
        try std.testing.expectEqualStrings(relocation_old_root, recorded.roots[0]);
        // Handed over with history, for readers of the paths it cannot move.
        try std.testing.expectEqual(@as(usize, 1), restored.relocations.len);
        try std.testing.expectEqualStrings(relocation_old_root, restored.relocations[0].old_root);
        try std.testing.expectEqualStrings(relocation_new_root, restored.relocations[0].new_root);
    }
    {
        // Later launches have nothing to move and still hand the move over.
        var store = try Store.init(std.testing.io, a, root);
        defer store.deinit();
        var restored = (try store.load(a, 1)).?;
        defer restored.deinit();
        try std.testing.expectEqual(Store.RelocationOutcome.none, store.relocation_outcome);
        try std.testing.expectEqual(@as(usize, 1), restored.relocations.len);
        try std.testing.expectEqualStrings(relocation_new_root, restored.relocations[0].new_root);
    }
}

test "SQLite history hands over its paths unchanged when the relocation fails, and moves them on a later launch" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    {
        var store = try Store.init(std.testing.io, a, root);
        defer store.deinit();
        try seedRelocationHistory(&store);
    }
    {
        var store = try Store.init(std.testing.io, a, root);
        defer store.deinit();
        store.relocation = .{ .old_root = relocation_old_root, .new_root = relocation_new_root };
        store.relocation_fault = true;
        var restored = (try store.load(a, 1)).?;
        defer restored.deinit();
        try std.testing.expectEqual(Store.RelocationOutcome.failed, store.relocation_outcome);
        try std.testing.expectEqualStrings(relocation_old_root ++ "/workspaces/0123456789abcdef", restored.value.workspaces[0].canonical_root);
        var recorded = try queryRoots(&store, "SELECT old_root FROM data_root_relocations");
        defer recorded.deinit();
        try std.testing.expectEqual(@as(usize, 0), recorded.count);
        try std.testing.expectEqual(@as(usize, 0), restored.relocations.len);
    }
    {
        var store = try Store.init(std.testing.io, a, root);
        defer store.deinit();
        store.relocation = .{ .old_root = relocation_old_root, .new_root = relocation_new_root };
        var restored = (try store.load(a, 1)).?;
        defer restored.deinit();
        try std.testing.expectEqual(Store.RelocationOutcome.relocated, store.relocation_outcome);
        try std.testing.expectEqualStrings(relocation_new_root ++ "/workspaces/0123456789abcdef", restored.value.workspaces[0].canonical_root);
    }
}

test "SQLite history refuses a recorded data root move that is not one" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    {
        var store = try Store.init(std.testing.io, a, root);
        defer store.deinit();
        try seedRelocationHistory(&store);
    }
    {
        var store = try Store.init(std.testing.io, a, root);
        defer store.deinit();
        var restored = (try store.load(a, 1)).?;
        restored.deinit();
        // Only Product Control's relocation writes this table, and never a
        // relative root.
        try std.testing.expectEqual(sql.MutationOutcome.committed, store.database.?.capability().mutate(&.{
            .{ .statement = .{
                .sql = "INSERT INTO data_root_relocations(old_root,new_root) VALUES(?1,?2)",
                .params = &.{ .{ .blob = "Old Data" }, .{ .blob = relocation_new_root } },
            } },
        }));
    }
    var store = try Store.init(std.testing.io, a, root);
    defer store.deinit();
    try std.testing.expectError(error.Invalid, store.load(a, 1));
}
