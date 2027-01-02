//! Product Task history capability, wire projection, strict codec, and restore.
//! Workspace-frame assembly, global projection accounting, durable commit
//! orchestration, revision publication, and snapshot encoding remain outside.

const std = @import("std");
const no_follow_file = @import("no_follow_file");
const builtin = @import("builtin");
const agent = @import("metawork_agent_contract");
const checkpoint_record = @import("product_task_checkpoint_record");
const checkpoint_store = @import("product_task_checkpoint_store");
const shared_session = @import("product_task_shared_session");
const task_state = @import("product_task_state");
const legacy_outputs = @import("legacy_outputs.zig");
const terminal_rules = @import("product_task_terminal");
pub const security = @import("history_security.zig");
pub const relocation = @import("history_relocation.zig");
test {
    _ = security;
    _ = relocation;
}

/// Callback-scoped text buffer used while reconstructing Task history. The
/// persistence leaf owns this wire-to-memory contract; callers never retain
/// or inspect the enclosing live Task aggregate through it.
pub const RestoreText = task_state.TrackedText;

// Hard-cut persistence format. This deliberately has no migration/version
// contract: the fixed frame layout and magic identify the sole active format.
pub const max_store_bytes: usize = 16 * 1024 * 1024;
/// Bounded in-process handoff; this is not a database file-size limit.
pub const max_snapshot_bytes: usize = 2 * 1024 * 1024 * 1024;
pub const max_failure_records: usize = 1024;
pub const max_failure_reason_bytes: usize = 256;
pub const file_name = "workbench-history.store";
const lock_file_name = ".workbench-history.lock";
const frame_magic = "MWTF";
const frame_header_bytes: usize = 36;
const record_meta: u8 = 1;
const record_workspace: u8 = 2;
const record_task: u8 = 3;
const record_task_failure: u8 = 4;

pub const Error = error{
    TaskStoreEmpty,
    TaskStoreTooLarge,
    TaskStoreCorrupt,
    TaskStoreEncodeFailed,
    TaskIdentityExhausted,
};

pub const RecoveryError = Error || std.mem.Allocator.Error;

pub const FileStoreError = std.mem.Allocator.Error || error{
    DirectoryUnavailable,
    WriterAlreadyActive,
    ReadFailed,
    WriteFailed,
    PersistenceOutcomeUnknown,
};

pub const Commit = enum {
    committed,
    failed,
    outcome_unknown,
};

pub const CommitToken = [32]u8;

/// Borrowed for a synchronous call. Token/failure are outputs; records are read-only.
pub const HeaderScope = struct {
    task_ids: []const u64,
    /// Creation also allocates counters and touches the chosen workspace.
    created_workspace: ?u64 = null,
};

pub const FailureOrigin = @import("metawork_log_contract").Origin;

pub const Candidate = struct {
    failure_origin: FailureOrigin = .unknown,
    value: StateWire,
    header_scope: ?HeaderScope = null,
    preserved: PreservedFrames = .{},
    token: ?CommitToken = null,
    failure: ?ValidationFailure = null,
    /// Output of a recovery that failed: the history on disk can be read
    /// now, so it was not replaced. The next start takes it.
    readable: bool = false,
    /// Output: the rows the store holds once this candidate is written. For
    /// diagnostics only.
    rows: usize = 0,
};

/// Used only by existing cross-thread history jobs, not synchronous commits.
pub const OwnedCandidate = struct {
    arena: *std.heap.ArenaAllocator,
    candidate: Candidate,

    pub fn capture(allocator: std.mem.Allocator, candidate: Candidate) !OwnedCandidate {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = .init(allocator);
        errdefer {
            arena.deinit();
            allocator.destroy(arena);
        }
        return .{ .arena = arena, .candidate = try copy(arena.allocator(), candidate) };
    }

    fn copy(allocator: std.mem.Allocator, value: anytype) std.mem.Allocator.Error!@TypeOf(value) {
        const T = @TypeOf(value);
        return switch (@typeInfo(T)) {
            .pointer => |p| if (p.size == .slice) blk: {
                const items = try allocator.dupe(p.child, value);
                if (p.child != u8) for (items) |*item| {
                    item.* = try copy(allocator, item.*);
                };
                break :blk items;
            } else @compileError("Owned history input must not retain a borrowed pointer"),
            .@"struct" => |s| blk: {
                var result = value;
                inline for (s.fields) |field| @field(result, field.name) = try copy(allocator, @field(value, field.name));
                break :blk result;
            },
            .optional => if (value) |item| try copy(allocator, item) else null,
            .array => |array| if (array.child == u8) value else @compileError("Review owned history array element ownership"),
            .int, .float, .bool, .@"enum" => value,
            else => @compileError("Review owned history input ownership for this type"),
        };
    }

    fn wipe(value: anytype) void {
        switch (@typeInfo(@TypeOf(value))) {
            .pointer => |p| if (p.size == .slice) {
                if (p.child == u8) std.crypto.secureZero(u8, @constCast(value)) else for (value) |item| wipe(item);
            },
            .@"struct" => |s| inline for (s.fields) |field| wipe(@field(value, field.name)),
            .optional => if (value) |item| wipe(item),
            else => {},
        }
    }

    pub fn deinit(self: *OwnedCandidate) void {
        const allocator = self.arena.child_allocator;
        wipe(self.candidate);
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }
};

test "owned history job input does not alias its source" {
    const a = std.testing.allocator;
    var source = std.heap.ArenaAllocator.init(a);
    const text = try source.allocator().dupe(u8, "source field");
    const failures = try source.allocator().dupe(TaskFailureWire, &.{.{ .task_id = 1, .recent_order = 1, .reason = text }});
    var owned = try OwnedCandidate.capture(a, .{ .value = .{ .next_workspace_id = 1, .next_workspace_recent_order = 1, .next_task_id = 2, .next_task_recent_order = 2, .workspaces = &.{}, .tasks = &.{}, .failures = failures } });
    defer owned.deinit();
    @memset(text, 'z');
    source.deinit();
    try std.testing.expectEqualStrings("source field", owned.candidate.value.failures[0].reason);
}

/// What a credential sync found. `ready` is null when a write or readback
/// holds the store: whether it is ready is not known now; the holder scrubs
/// before it releases, and the next sync reads what it found.
pub const CredentialStatus = struct { epoch: u64, ready: ?bool };
pub const CredentialScrub = struct {
    context: ?*anyopaque = null,
    apply_fn: ?*const fn (?*anyopaque, []const u8) bool = null,
    pub fn apply(self: CredentialScrub, secret: []const u8) bool {
        return if (self.apply_fn) |apply_fn| apply_fn(self.context, secret) else true;
    }
};

pub const RecoveryFault = enum {
    none,
    install_failed,
    interrupted_after_quarantine,
};

pub const InvariantScope = enum {
    state,
    task,
};

pub const InvariantCode = enum {
    invalid_workbench_state,
    invalid_task_record,
};

pub const ValidationFailure = struct {
    scope: InvariantScope,
    entity_id: u64,
    code: InvariantCode,
};

/// Application-bound durable effect and startup restore facts. The Product
/// Task persistence kernel owns the requirement; the concrete file resource
/// and commit execution remain outside this module.
pub const Capability = struct {
    context: ?*anyopaque = null,
    enabled: bool = false,
    restore_fn: ?*const fn (?*anyopaque) anyerror!?RecoveredState = null,
    instance_fn: ?*const fn (?*anyopaque) ?[32]u8 = null,
    restore_failed: bool = false,
    /// With `restore_failed`: the history was read and cannot be used.
    /// Otherwise it could not be read.
    restore_damaged: bool = false,
    /// With `restore_failed`: the start before this one could not read the
    /// history either.
    restore_unread_before: bool = false,
    restore_degraded: bool = false,
    restore_incompatible: bool = false,
    // Callback-scoped acquisition/retirement notice. Concrete history storage
    // owns any bounded copy needed until sanitizing retired disk versions.
    credentials_fn: ?*const fn (?*anyopaque, []const []const u8, bool, CredentialScrub) CredentialStatus = null,
    security_epoch: u64 = 1,
    generation_commit_fn: ?*const fn (?*anyopaque, *Candidate, u64, bool) Commit = null,

    commit_fn: *const fn (
        context: ?*anyopaque,
        candidate: *Candidate,
    ) Commit = unsupportedCommit,
    confirmed_commit_fn: *const fn (?*anyopaque, *Candidate) Commit = unsupportedCommit,
    resolve_commit_fn: *const fn (?*anyopaque, CommitToken) Commit = unsupportedResolve,
    recover_fn: *const fn (
        context: ?*anyopaque,
        candidate: *Candidate,
    ) Commit = unsupportedCommit,

    pub fn credentials(self: Capability, values: []const []const u8, complete: bool, scrub: CredentialScrub) CredentialStatus {
        return if (self.credentials_fn) |notify| notify(self.context, values, complete, scrub) else .{ .epoch = self.security_epoch, .ready = true };
    }

    pub fn commit(self: Capability, candidate: *Candidate) Commit {
        candidate.failure_origin = .unknown;
        if (!self.enabled) return .failed;
        if (self.generation_commit_fn) |commit_generation| return commit_generation(self.context, candidate, self.security_epoch, false);
        return self.commit_fn(self.context, candidate);
    }

    pub fn commitConfirmed(self: Capability, candidate: *Candidate) Commit {
        candidate.failure_origin = .unknown;
        if (!self.enabled) return .failed;
        if (self.generation_commit_fn) |commit_generation| return commit_generation(self.context, candidate, self.security_epoch, true);
        return self.confirmed_commit_fn(self.context, candidate);
    }

    pub fn resolveCommit(self: Capability, token: CommitToken) Commit {
        if (!self.enabled) return .outcome_unknown;
        return self.resolve_commit_fn(self.context, token);
    }

    pub fn recover(self: Capability, candidate: *Candidate) Commit {
        candidate.failure_origin = .unknown;
        if (!self.enabled) return .failed;
        return self.recover_fn(self.context, candidate);
    }

    fn unsupportedResolve(_: ?*anyopaque, _: CommitToken) Commit {
        return .outcome_unknown;
    }

    fn unsupportedCommit(_: ?*anyopaque, _: *Candidate) Commit {
        return .failed;
    }
};

pub const Health = enum {
    unavailable,
    ready,
    degraded,
    read_failed,
    corrupt,
    write_failed,
    outcome_unknown,

    pub fn operational(self: Health) bool {
        return self.allowsWrite(.healthy_only);
    }

    pub fn allowsWrite(self: Health, mode: enum { healthy_only, retry_failed, after_readback }) bool {
        return switch (self) {
            .ready, .degraded => true,
            .write_failed => mode != .healthy_only,
            .outcome_unknown => mode == .after_readback,
            .unavailable, .read_failed, .corrupt => false,
        };
    }
};

/// Owns the data-root writer lock from before restore until Host shutdown.
/// The lock file contains no PID or lease data; only the OS lock is authority.
pub const FileStore = struct {
    io: std.Io,
    dir: std.Io.Dir,
    lock_file: std.Io.File,
    recovery_fault: RecoveryFault = .none,
    confirmation_sync_fault: bool = false,
    uncertain_commit: ?struct { previous: ?[32]u8, candidate: [32]u8 } = null,

    pub fn init(io: std.Io, absolute_directory: []const u8) FileStoreError!FileStore {
        if (!std.fs.path.isAbsolute(absolute_directory))
            return error.DirectoryUnavailable;
        const dir = std.Io.Dir.cwd().createDirPathOpen(
            io,
            absolute_directory,
            .{
                .open_options = .{ .follow_symlinks = false },
                .permissions = directoryPermissions(),
            },
        ) catch return error.DirectoryUnavailable;
        errdefer dir.close(io);
        const lock_file = openOrCreateLock(io, dir) catch |err| switch (err) {
            error.WouldBlock => return error.WriterAlreadyActive,
            else => return error.DirectoryUnavailable,
        };
        return .{ .io = io, .dir = dir, .lock_file = lock_file };
    }

    pub fn deinit(self: *FileStore) void {
        self.lock_file.close(self.io);
        self.dir.close(self.io);
        self.* = undefined;
    }

    pub fn loadAlloc(self: *FileStore, allocator: std.mem.Allocator) FileStoreError!?[]u8 {
        const file = no_follow_file.open(
            self.dir,
            self.io,
            file_name,
            .{ .follow_symlinks = false, .resolve_beneath = true },
        ) catch |err| switch (err) {
            error.FileNotFound => return if (self.hasRecoveryArtifact())
                error.ReadFailed
            else
                null,
            else => return error.ReadFailed,
        };
        defer file.close(self.io);
        const length = file.length(self.io) catch return error.ReadFailed;
        if (length == 0 or length > max_store_bytes) return error.ReadFailed;
        const bytes = try allocator.alloc(u8, @intCast(length));
        errdefer allocator.free(bytes);
        const read = file.readPositionalAll(self.io, bytes, 0) catch
            return error.ReadFailed;
        if (read != length) return error.ReadFailed;
        return bytes;
    }

    pub fn commit(self: *FileStore, bytes: []const u8) FileStoreError!void {
        if (self.uncertain_commit != null) return error.PersistenceOutcomeUnknown;
        if (bytes.len == 0 or bytes.len > max_store_bytes)
            return error.WriteFailed;
        var random: [8]u8 = undefined;
        std.Io.randomSecure(self.io, &random) catch return error.WriteFailed;
        const random_hex = std.fmt.bytesToHex(random, .lower);
        var temp_name_storage: [64]u8 = undefined;
        var name_writer = std.Io.Writer.fixed(&temp_name_storage);
        name_writer.print(".workbench-history.{s}.tmp", .{random_hex}) catch
            return error.WriteFailed;
        const temp_name = name_writer.buffered();
        const file = self.dir.createFile(
            self.io,
            temp_name,
            .{
                .exclusive = true,
                .permissions = privateFilePermissions(),
                .resolve_beneath = true,
            },
        ) catch return error.WriteFailed;
        var file_open = true;
        var temp_exists = true;
        defer {
            if (file_open) file.close(self.io);
            if (temp_exists) self.dir.deleteFile(self.io, temp_name) catch {};
        }
        file.writeStreamingAll(self.io, bytes) catch return error.WriteFailed;
        file.sync(self.io) catch return error.WriteFailed;
        file.close(self.io);
        file_open = false;
        self.dir.rename(temp_name, self.dir, file_name, self.io) catch
            return error.WriteFailed;
        temp_exists = false;
        if (!self.syncCommit()) return error.PersistenceOutcomeUnknown;
    }

    /// Approval transactions require an observed canonical outcome before
    /// publishing authority. This never repeats an indeterminate write.
    pub fn commitConfirmed(self: *FileStore, allocator: std.mem.Allocator, bytes: []const u8) Commit {
        if (self.uncertain_commit != null) return .failed;
        const previous = self.loadAlloc(allocator) catch return .failed;
        defer if (previous) |value| allocator.free(value);
        self.commit(bytes) catch |err| {
            if (err != error.PersistenceOutcomeUnknown) return .failed;
            self.uncertain_commit = .{
                .previous = if (previous) |value| historyDigest(value) else null,
                .candidate = historyDigest(bytes),
            };
            return self.resolveCommit(allocator, bytes);
        };
        return .committed;
    }

    /// Reobserve the same candidate without writing or quarantining history.
    /// The OS writer lock and Product's single-writer barrier keep this witness
    /// bound to exactly one pending transaction until it is resolved.
    pub fn resolveCommit(self: *FileStore, allocator: std.mem.Allocator, bytes: []const u8) Commit {
        const witness = self.uncertain_commit orelse return .outcome_unknown;
        if (!std.mem.eql(u8, &witness.candidate, &historyDigest(bytes))) return .outcome_unknown;
        const canonical = self.loadAlloc(allocator) catch return .outcome_unknown;
        defer if (canonical) |value| allocator.free(value);
        const result: Commit = if (canonical) |value| result: {
            const digest = historyDigest(value);
            if (std.mem.eql(u8, &digest, &witness.candidate)) break :result .committed;
            if (witness.previous) |previous| if (std.mem.eql(u8, &digest, &previous)) break :result .failed;
            break :result .outcome_unknown;
        } else if (witness.previous == null) .failed else .outcome_unknown;
        if (result == .outcome_unknown) return .outcome_unknown;
        if (!self.syncCommit()) return .outcome_unknown;
        self.uncertain_commit = null;
        return result;
    }

    /// Fully stages and syncs the replacement before moving the current
    /// canonical into quarantine. A definite install failure restores the
    /// canonical; an interrupted/indeterminate window leaves recovery
    /// artifacts that make the next load fail closed instead of masquerading
    /// as an empty first launch.
    pub fn recover(self: *FileStore, bytes: []const u8) FileStoreError!void {
        if (self.uncertain_commit != null) return error.PersistenceOutcomeUnknown;
        if (bytes.len == 0 or bytes.len > max_store_bytes)
            return error.WriteFailed;
        var random: [8]u8 = undefined;
        std.Io.randomSecure(self.io, &random) catch return error.WriteFailed;
        const random_hex = std.fmt.bytesToHex(random, .lower);
        var temp_name_storage: [80]u8 = undefined;
        var temp_name_writer = std.Io.Writer.fixed(&temp_name_storage);
        temp_name_writer.print(
            ".workbench-history.recovery.{s}.tmp",
            .{random_hex},
        ) catch return error.WriteFailed;
        const temp_name = temp_name_writer.buffered();
        var quarantine_name_storage: [80]u8 = undefined;
        var name_writer = std.Io.Writer.fixed(&quarantine_name_storage);
        name_writer.print(
            ".workbench-history.recovery.{s}.bak",
            .{random_hex},
        ) catch return error.WriteFailed;
        const quarantine_name = name_writer.buffered();

        const replacement = self.dir.createFile(
            self.io,
            temp_name,
            .{
                .exclusive = true,
                .permissions = privateFilePermissions(),
                .resolve_beneath = true,
            },
        ) catch return error.WriteFailed;
        var replacement_open = true;
        var temp_exists = true;
        defer {
            if (replacement_open) replacement.close(self.io);
            if (temp_exists) self.dir.deleteFile(self.io, temp_name) catch {};
        }
        replacement.writeStreamingAll(self.io, bytes) catch
            return error.WriteFailed;
        replacement.sync(self.io) catch return error.WriteFailed;
        replacement.close(self.io);
        replacement_open = false;
        if (!self.syncPath(temp_name)) return error.WriteFailed;

        var quarantined = true;
        self.dir.rename(
            file_name,
            self.dir,
            quarantine_name,
            self.io,
        ) catch |err| switch (err) {
            error.FileNotFound => quarantined = false,
            else => return error.WriteFailed,
        };
        if (quarantined and !self.syncPath(quarantine_name)) {
            if (!self.restoreCanonical(quarantine_name))
                return error.PersistenceOutcomeUnknown;
            return error.WriteFailed;
        }

        if (self.recovery_fault == .interrupted_after_quarantine) {
            // Test-only fault semantics mirror process death: defers do not
            // get a chance to unlink the already durable staged replacement.
            temp_exists = false;
            return error.PersistenceOutcomeUnknown;
        }

        const install_failed = self.recovery_fault == .install_failed;
        if (install_failed) {
            if (quarantined and !self.restoreCanonical(quarantine_name))
                return error.PersistenceOutcomeUnknown;
            return error.WriteFailed;
        }
        self.dir.rename(temp_name, self.dir, file_name, self.io) catch {
            if (quarantined and !self.restoreCanonical(quarantine_name))
                return error.PersistenceOutcomeUnknown;
            return error.WriteFailed;
        };
        temp_exists = false;
        if (!self.syncPath(file_name)) return error.PersistenceOutcomeUnknown;
    }

    fn restoreCanonical(self: *FileStore, quarantine_name: []const u8) bool {
        self.dir.rename(
            quarantine_name,
            self.dir,
            file_name,
            self.io,
        ) catch return false;
        return self.syncPath(file_name);
    }

    fn hasRecoveryArtifact(self: *FileStore) bool {
        var iterable = self.dir.openDir(
            self.io,
            ".",
            .{ .iterate = true, .follow_symlinks = false },
        ) catch return true;
        defer iterable.close(self.io);
        var iterator = iterable.iterate();
        while (iterator.next(self.io) catch return true) |entry| {
            if (entry.kind != .file) continue;
            if (std.mem.startsWith(
                u8,
                entry.name,
                ".workbench-history.recovery.",
            ) and (std.mem.endsWith(u8, entry.name, ".tmp") or
                std.mem.endsWith(u8, entry.name, ".bak"))) return true;
        }
        return false;
    }

    fn syncPath(self: *FileStore, name: []const u8) bool {
        if (builtin.os.tag == .windows) {
            const file = self.dir.openFile(
                self.io,
                name,
                .{
                    .mode = .read_write,
                    .allow_directory = false,
                    .follow_symlinks = false,
                    .resolve_beneath = true,
                },
            ) catch return false;
            defer file.close(self.io);
            file.sync(self.io) catch return false;
            return true;
        }
        const directory_file: std.Io.File = .{
            .handle = self.dir.handle,
            .flags = .{ .nonblocking = false },
        };
        directory_file.sync(self.io) catch return false;
        return true;
    }

    fn syncCommit(self: *FileStore) bool {
        if (self.confirmation_sync_fault) return false;
        return self.syncPath(file_name);
    }
};

fn historyDigest(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn resolveCanonicalCommit(previous: ?[]const u8, candidate: []const u8, canonical: ?[]const u8) Commit {
    if (canonical) |actual| {
        if (std.mem.eql(u8, actual, candidate)) return .committed;
        if (previous) |old| if (std.mem.eql(u8, actual, old)) return .failed;
    } else if (previous == null) return .failed;
    return .outcome_unknown;
}

fn openOrCreateLock(io: std.Io, dir: std.Io.Dir) !std.Io.File {
    const existing = dir.openFile(
        io,
        lock_file_name,
        .{
            .mode = .read_write,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .follow_symlinks = false,
            .resolve_beneath = true,
        },
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |file| return file;
    return dir.createFile(
        io,
        lock_file_name,
        .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = privateFilePermissions(),
            .resolve_beneath = true,
        },
    ) catch |err| switch (err) {
        error.PathAlreadyExists => return dir.openFile(
            io,
            lock_file_name,
            .{
                .mode = .read_write,
                .lock = .exclusive,
                .lock_nonblocking = true,
                .follow_symlinks = false,
                .resolve_beneath = true,
            },
        ),
        else => return err,
    };
}

fn directoryPermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
}

fn privateFilePermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
}

pub const Limits = struct {
    max_pending_inputs_per_task: usize = 64,
    max_workspaces: usize,
    max_tasks: usize,
    max_runs_per_task: usize,
    max_compacts_per_task: usize,
    max_commentary_segments_per_run: usize,
    max_file_refs_per_tool: usize,
    max_file_changes_per_run: usize = 256,
    max_ui_history_per_task: usize,
    max_workspace_bytes: usize,
    max_task_title_bytes: usize,
    max_user_message_bytes: usize,
    max_attachments_per_run: usize = 8,
    max_assistant_message_bytes: usize,
    max_tool_field_bytes: usize,
    max_file_ref_field_bytes: usize,
    max_file_change_field_bytes: usize = 4096,
    max_file_change_diff_bytes: usize = 256 * 1024,
    max_execution_model_bytes: usize,
    max_terminal_diagnostic_bytes: usize,
};

pub const StateWire = struct {
    default_permission_profile: []const u8 = "approval_required",
    default_approval_mode: ?[]const u8 = null,
    next_workspace_id: u64,
    next_workspace_recent_order: u64,
    next_task_id: u64,
    next_task_recent_order: u64,
    /// The lowest Task number whose blob directories this history owns.
    /// Lower numbers name directories an earlier history of the same data
    /// directory wrote; nothing here deletes them. A history from before the
    /// floor existed owns every number, as it always did.
    owned_task_floor: u64 = 1,
    workspaces: []WorkspaceWire,
    tasks: []TaskWire,
    failures: []TaskFailureWire = &.{},
};

/// The floor of a history that cannot prove any number free.
pub const no_owned_tasks: u64 = std.math.maxInt(u64);

/// The lowest Task number that nothing in the data directory still claims.
/// Blob directories and schedule records outlive the history that numbered
/// them, so a number they hold is never handed out again.
pub const TaskNumberReservation = struct {
    /// The lowest number every source read so far leaves free. Saturates:
    /// a claim at the top of the range leaves no number to allocate.
    next: u64 = 1,
    /// Every source that can hold a blob directory was read.
    complete: bool = true,

    /// `highest` is the highest number the source claims, 0 for none, or
    /// null when the source could not be read.
    pub fn claim(self: *TaskNumberReservation, highest: ?u64) void {
        const value = highest orelse {
            self.complete = false;
            return;
        };
        self.next = @max(self.next, value +| 1);
    }

    /// The floor of a history that starts now: every claimed number stays
    /// with whoever claimed it. With a source unread no number is provably
    /// free, so the new history owns none.
    pub fn newHistoryFloor(self: TaskNumberReservation) u64 {
        return if (self.complete) self.next else no_owned_tasks;
    }
};

test "a Task number reservation keeps every claimed number and owns nothing it could not read" {
    var reservation: TaskNumberReservation = .{};
    try std.testing.expectEqual(@as(u64, 1), reservation.newHistoryFloor());
    reservation.claim(0);
    reservation.claim(41);
    reservation.claim(7);
    try std.testing.expectEqual(@as(u64, 42), reservation.next);
    try std.testing.expectEqual(@as(u64, 42), reservation.newHistoryFloor());
    reservation.claim(null);
    try std.testing.expectEqual(@as(u64, 42), reservation.next);
    try std.testing.expectEqual(no_owned_tasks, reservation.newHistoryFloor());

    // A claim at the top of the range is kept, not wrapped: nothing is left
    // to allocate rather than reusing a number.
    var top: TaskNumberReservation = .{};
    top.claim(std.math.maxInt(u64) - 1);
    try std.testing.expectEqual(std.math.maxInt(u64), top.next);
    top.claim(std.math.maxInt(u64));
    try std.testing.expectEqual(std.math.maxInt(u64), top.next);
}

/// Original frames carried beside the understood history. They are never part
/// of `StateWire`: this build cannot model them, it only writes them back.
pub const PreservedFrames = struct {
    /// Tasks restored only by ignoring unknown fields. Their original payload
    /// replaces the projection on encode so newer fields survive this build.
    read_only_tasks: []const ReadOnlyPayload = &.{},
    /// Frames this build cannot restore, written back byte-for-byte.
    retained: []const RetainedRecord = &.{},
};

pub const TaskFailureWire = struct {
    task_id: u64,
    recent_order: u64,
    reason: []const u8,
};

pub const RetainedKind = enum { workspace, task };

/// A current-format frame this build cannot restore. It is never interpreted;
/// keeping it lets a build that understands the record recover it intact.
pub const RetainedRecord = struct {
    kind: RetainedKind,
    id: u64,
    order: u64,
    payload: []const u8,
};

pub const ReadOnlyPayload = struct {
    task_id: u64,
    recent_order: u64,
    payload: []const u8,
};

pub const RecoveredState = struct {
    arena: *std.heap.ArenaAllocator,
    value: StateWire,
    preserved: PreservedFrames = .{},
    /// Original frames parallel to `value.workspaces` and `value.tasks`, so a
    /// record that later fails restore is retained instead of dropped.
    workspace_frames: []const RetainedRecord = &.{},
    task_frames: []const RetainedRecord = &.{},
    dropped_workspaces: usize = 0,
    dropped_tasks: usize = 0,
    degraded: bool = false,
    /// A record was dropped without its Task number kept anywhere: the
    /// recovered history cannot name every Task it held.
    lost_records: bool = false,
    /// Where the data root moved as a whole, oldest move first. The paths
    /// history keeps already follow; readers resolve the old paths that the
    /// conversation and AgentCore keep through these.
    relocations: []const relocation.Relocation = &.{},

    pub fn deinit(self: *@This()) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }
};

pub const WorkspaceWire = struct {
    id: u64,
    epoch: u64,
    kind: []const u8,
    canonical_root: []const u8,
    display_name: []const u8,
    visible: bool,
    recent_order: u64,
    project_entry: bool = false,
    project_pinned: bool = false,
};

const LegacyWorkspaceWire = struct {
    id: u64,
    epoch: u64,
    kind: []const u8 = "manual",
    canonical_root: []const u8,
    display_name: []const u8,
    visible: bool,
    recent_order: u64,
    project_removed: bool = false,

    fn current(self: @This()) WorkspaceWire {
        return .{ .id = self.id, .epoch = self.epoch, .kind = self.kind, .canonical_root = self.canonical_root, .display_name = self.display_name, .visible = self.visible, .recent_order = self.recent_order, .project_entry = std.mem.eql(u8, self.kind, "manual") and self.visible and !self.project_removed };
    }
};

pub const TaskWire = struct {
    presentation_format: ?u8 = null,
    next_presentation_order: ?u64 = null,
    id: u64,
    recent_order: u64,
    completion_seen_run_id: ?u64 = null,
    project_id: ?u64 = null,
    handoff: ?task_state.HandoffLink = null,
    creation_receipt: ?[32]u8 = null,
    started_by: ?task_state.StartedBy = null,
    workspace_id: u64,
    workspace_epoch: u64,
    workspace_root: []const u8,
    title: []const u8,
    title_redacted: bool,
    /// As `DurableTaskRecord` has it.
    title_by_user: ?bool = null,
    archived: bool,
    pinned: bool = false,
    permission_profile: []const u8,
    permission_interaction: []const u8,
    permission_review_delegated: bool = false,
    approval_revision: u64 = 1,
    last_live_profile_run_id: ?u64 = null,
    binding: BindingWire,
    model_intent: ?ModelIntentWire = null,
    /// A `KeptReasoningEffort` by name; null as `DurableTaskRecord` has it.
    reasoning_effort: ?[]const u8 = null,
    next_run_generation: u64,
    /// The highest compaction boundary this Task has observed. Positions at
    /// or below it were summarized away and can no longer be named.
    compact_boundary: u64 = 0,
    active_operation: ?OperationWire,
    runs: []RunWire,
    input_submissions: []InputSubmissionWire = &.{},
    compacts: []CompactWire,
    ui_history: []UiRecordWire,
    /// Remembered answers of this Task, in creation order.
    permission_grants: []PermissionGrantWire = &.{},
    checkpoint: ?CheckpointWire = null,
    checkpoint_anchor: []const u8 = "none",
    checkpoint_attempt: []const u8 = "none",
    /// `shared` goes with a binding, `none` and `detached_copy` without one.
    share_state: []const u8 = "none",
    shared: ?SharedSessionWire = null,
    foreign_segments: []ForeignSegmentWire = &.{},

    /// Older framed imports lack the live selection fact. Use the same
    /// conservative bound as the v18 SQL migration for those records only.
    pub fn lastLiveProfileRunId(self: *const TaskWire) u64 {
        if (self.last_live_profile_run_id) |id| return id;
        const checkpoint = self.checkpoint orelse return 0;
        if (self.approval_revision <= 1) return 0;
        var newest: u64 = 0;
        for (self.runs) |run| {
            if (run.id > checkpoint.session.last_run_id) newest = @max(newest, run.id);
        }
        return newest;
    }
};

pub const SharedSessionWire = struct {
    session_id: []const u8,
    origin: []const u8,
    root: []const u8,
    published: bool = false,
    deleting: bool = false,
    synced: ?SyncedWire = null,
    own: ?OwnCopyWire = null,
};
pub const SyncedWire = struct { title: []const u8, archived: bool };
pub const OwnCopyWire = struct {
    content_id: []const u8,
    count: u64,
    /// Lowercase hexadecimal, as every digest here.
    tail_digest: ?[]const u8 = null,
};
pub const ForeignSegmentWire = struct {
    after_run_id: ?u64 = null,
    first_message: u64,
    last_message: u64,
    kind: []const u8,
};

pub const CheckpointWire = struct {
    blob: CheckpointBlobWire,
    session: CheckpointSessionWire,
    anchor: CheckpointAnchorWire,
    /// Null when nothing measured the Conversation under this model, and for
    /// a checkpoint written before this was recorded.
    context: ?CheckpointContextWire = null,
};

pub const CheckpointBlobWire = struct {
    generation: u64,
    byte_size: u64,
    digest: []const u8,
};

pub const CheckpointSessionWire = struct {
    logical_session_id: []const u8,
    last_run_id: u64,
    last_compact_id: u64,
    model: []const u8,
    /// Null for a checkpoint written before the count was recorded.
    message_count: ?u64 = null,
    /// Null where AgentCore named the two above.
    told: ?CheckpointToldWire = null,
};

pub const CheckpointToldWire = struct { last_run_id: u64, last_compact_id: u64 };

pub const CheckpointContextWire = struct {
    source_id: []const u8,
    used_tokens: u64,
    window_tokens: u64,
};

pub const CheckpointAnchorWire = struct {
    terminal: CheckpointTerminalWire,
    binding_epoch: u64,
};

pub const CheckpointTerminalWire = struct {
    kind: []const u8,
    id: u64,
};

test "checkpoint wire contains only blob, session binding, commit anchor, and context" {
    const record_fields = std.meta.fields(CheckpointWire);
    try std.testing.expectEqual(@as(usize, 4), record_fields.len);
    try std.testing.expectEqualStrings("blob", record_fields[0].name);
    try std.testing.expectEqualStrings("session", record_fields[1].name);
    try std.testing.expectEqualStrings("anchor", record_fields[2].name);
    try std.testing.expectEqualStrings("context", record_fields[3].name);

    const session_fields = std.meta.fields(CheckpointSessionWire);
    try std.testing.expectEqual(@as(usize, 6), session_fields.len);
    inline for (
        session_fields,
        .{ "logical_session_id", "last_run_id", "last_compact_id", "model", "message_count", "told" },
    ) |field, expected| try std.testing.expectEqualStrings(expected, field.name);
}

pub const ModelIntentWire = struct {
    source_id: []const u8,
    model_id: []const u8,
    revision: u64,
};

pub const BindingWire = struct {
    epoch: u64,
    execution_generation: u64,
    protocol: []const u8,
    model: []const u8,
};

pub const OperationWire = struct { kind: []const u8, id: u64 };

pub const ModelErrorWire = struct {
    source: ?task_state.RunModelError.Source = null,
    run_id: u64,
    category: agent.ModelError.Category,
    code: ?[]const u8,
    type: ?[]const u8,
    message: []const u8,
    http_status: ?u16,
    request_id: ?[]const u8,
    retry: agent.ModelError.Retry,
    retry_after_ms: ?u64,
    attempts: u32,
    truncated: bool,
    host_redacted: bool,
    host_truncated: bool,

    pub fn fromRecord(record: *const task_state.RunModelError) ModelErrorWire {
        const value = record.detail.view();
        return .{
            .source = record.source,
            .run_id = value.run_id,
            .category = value.category,
            .code = value.code,
            .type = value.type,
            .message = value.message,
            .http_status = value.http_status,
            .request_id = value.request_id,
            .retry = value.retry,
            .retry_after_ms = value.retry_after_ms,
            .attempts = value.attempts,
            .truncated = value.truncated,
            .host_redacted = record.host_redacted,
            .host_truncated = record.host_truncated,
        };
    }

    pub fn toRecord(self: ModelErrorWire) error{InvalidModelError}!task_state.RunModelError {
        return .{ .source = self.source, .detail = try agent.ModelError.init(.{
            .run_id = self.run_id,
            .category = self.category,
            .code = self.code,
            .type = self.type,
            .message = self.message,
            .http_status = self.http_status,
            .request_id = self.request_id,
            .retry = self.retry,
            .retry_after_ms = self.retry_after_ms,
            .attempts = self.attempts,
            .truncated = self.truncated,
        }), .host_redacted = self.host_redacted, .host_truncated = self.host_truncated };
    }
};

/// The name of a tool a recovery note calls unknown (#701): a JSON string
/// only, never the bytes of an array, which std.json would otherwise read
/// into a slice.
pub const UnfinishedToolName = struct {
    value: []const u8,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !UnfinishedToolName {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .value = try std.json.innerParse([]const u8, allocator, source, options) };
    }

    pub fn jsonStringify(self: UnfinishedToolName, writer: anytype) !void {
        try writer.write(self.value);
    }
};

pub const RunWire = struct {
    id: u64,
    coverage: []const u8,
    /// The Conversation position this Run's input took, read from `describe`
    /// at submission. Null for history written before it was recorded.
    conversation_position: ?u64 = null,
    /// The Run whose rewind took this one's turn out of the Conversation.
    superseded_by_run_id: ?u64 = null,
    /// The earlier Run whose lost turn this one continues (#701).
    recovery_source_run_id: ?u64 = null,
    /// Why the execution process that took this Run's turn went, when it did.
    execution_loss: ?[]const u8 = null,
    /// Whether the Agent began this Run, handing Core its input (#701):
    /// true once it did, false when a terminal proves it never did (stopped
    /// before it began, a failed begin, an executor that did not take it),
    /// null while unknown and in history from before it was kept.
    core_received_input: ?bool = null,
    shared_copy: []const u8 = "unknown",
    /// Core compacted the Conversation by itself during this Run.
    context_compacted: bool = false,
    /// Tools that never reported a result, by name, from history that kept
    /// only their names (#701). `tools` keeps their records now, as running.
    unfinished_tools: []const UnfinishedToolName = &.{},
    generation: u64,
    execution_generation: u64,
    execution_protocol: []const u8,
    execution_model: []const u8,
    permission_profile: []const u8,
    permission_interaction: []const u8,
    input: RunInputWire,
    submission: ?SubmissionWire = null,
    additional_inputs: []AdditionalInputWire = &.{},
    assistant: []const u8,
    assistant_redacted: bool,
    commentary_ends: []const u64,
    assistant_output_kind: ?[]const u8,
    assistant_output_start: ?u64,
    elapsed_ms: ?u64 = null,
    submitted_at_unix_ms: ?u64 = null,
    finished_at_unix_ms: ?u64 = null,
    phase: []const u8,
    outcome: ?[]const u8,
    cause: ?[]const u8,
    usage: UsageWire,
    tools: []ToolWire,
    thinking: []ThinkingWire = &.{},
    file_change_observation: ?[]const u8 = null,
    file_changes: ?[]FileChangeWire = null,
    outputs: []OutputWire = &.{},
    updated_outputs: []const UpdatedOutput = &.{},
    media_jobs: []const MediaJobWire = &.{},
    diagnostic: []const u8,
    diagnostic_truncated: bool,
    diagnostic_redacted: bool,
    model_error: ?ModelErrorWire = null,
    /// Present only with cause `environment_unavailable`; absent in records
    /// saved before it existed.
    environment_fault: ?EnvironmentFaultWire = null,
    event_projection_failure: ?[]const u8,
    next_activity_order: u64,
};

/// AgentCore's breaker fault: the tool and code it reported, as the Agent
/// bounded them. Count and limit are not kept: a saved fault ended its Run.
pub const EnvironmentFaultWire = struct {
    tool: []const u8,
    code: []const u8,

    fn fromRecord(value: *const agent.EnvironmentFault) EnvironmentFaultWire {
        return .{ .tool = value.toolName(), .code = value.codeName() };
    }

    fn toRecord(self: EnvironmentFaultWire) error{Invalid}!agent.EnvironmentFault {
        if (!terminal_rules.faultTextsLegal(self.tool, self.code)) return error.Invalid;
        // Restored as AgentCore's own breaker observation: it ended the Run.
        return .init(self.tool, self.code, 1, 1);
    }
};

/// A Run's output as history keeps it, in the one shape written now: what it
/// is, where it shows and its bytes as last read. `kind` and `anchor` are
/// always present, null only for a record read from older history and
/// written back; `size_bytes` and `sha256` are null together, only for media
/// generated before every output was read.
pub const OutputWire = struct {
    id: []const u8,
    locator: []const u8,
    kind: ?[]const u8,
    anchor: ?task_state.PresentationAnchor,
    size_bytes: ?u64,
    sha256: ?[]const u8,
    redacted: bool,
    /// Absent before migration 45.
    renamed: ?Renamed = null,

    /// What it was called before a later Run, `run_id`, first renamed it.
    pub const Renamed = struct { from: []const u8, run_id: u64 };

    const Current = struct {
        id: []const u8,
        locator: []const u8,
        kind: ?[]const u8,
        anchor: ?task_state.PresentationAnchor,
        size_bytes: ?u64,
        sha256: ?[]const u8,
        redacted: bool,
        renamed: ?Renamed = null,
    };

    /// One of the two shapes, each read strictly: a record that names `kind`
    /// or `anchor` is the current shape, any other the older one
    /// (`legacy_outputs.Delivery`).
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !OutputWire {
        const value = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, value, options);
    }

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, value: std.json.Value, options: std.json.ParseOptions) !OutputWire {
        if (value != .object) return error.UnexpectedToken;
        var strict = options;
        strict.ignore_unknown_fields = false;
        if (value.object.contains("kind") or value.object.contains("anchor")) {
            const current = try std.json.innerParseFromValue(Current, allocator, value, strict);
            return .{ .id = current.id, .locator = current.locator, .kind = current.kind, .anchor = current.anchor, .size_bytes = current.size_bytes, .sha256 = current.sha256, .redacted = current.redacted, .renamed = current.renamed };
        }
        const legacy = try std.json.innerParseFromValue(legacy_outputs.Delivery, allocator, value, strict);
        return .{ .id = legacy.id, .locator = legacy.locator, .kind = null, .anchor = null, .size_bytes = legacy.size_bytes, .sha256 = legacy.sha256, .redacted = legacy.redacted };
    }
};

fn freeOutputWires(allocator: std.mem.Allocator, outputs: []OutputWire) void {
    for (outputs) |output| {
        allocator.free(@constCast(output.id));
        if (output.sha256) |digest| allocator.free(@constCast(digest));
    }
    allocator.free(outputs);
}

fn projectOutputs(allocator: std.mem.Allocator, run: *const task_state.RunRecord) ![]OutputWire {
    const outputs = try allocator.alloc(OutputWire, run.outputs.items.len);
    errdefer allocator.free(outputs);
    var count: usize = 0;
    errdefer for (outputs[0..count]) |output| {
        allocator.free(@constCast(output.id));
        if (output.sha256) |digest| allocator.free(@constCast(digest));
    };
    for (run.outputs.items) |output| {
        const id = try allocator.dupe(u8, &std.fmt.bytesToHex(output.id, .lower));
        errdefer allocator.free(id);
        const digest = if (output.digest) |value| try allocator.dupe(u8, &std.fmt.bytesToHex(value.sha256, .lower)) else null;
        outputs[count] = .{
            .id = id,
            .locator = if (output.redacted) "" else output.locator,
            .kind = if (output.kind) |kind| @tagName(kind) else null,
            .anchor = output.anchor,
            .size_bytes = if (output.digest) |value| value.size_bytes else null,
            .sha256 = digest,
            .redacted = output.redacted,
            .renamed = if (output.renamed) |renamed| (if (output.redacted or renamed.redacted) null else .{ .from = renamed.from, .run_id = renamed.run_id }) else null,
        };
        count += 1;
    }
    return outputs;
}

fn outputIdentity(comptime len: usize, value: []const u8) error{Invalid}![len]u8 {
    if (value.len != len * 2) return error.Invalid;
    for (value) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return error.Invalid;
    var bytes: [len]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, value) catch return error.Invalid;
    return bytes;
}

/// The facts every record must hold together: a kind is missing only beside
/// bytes, and bytes are missing only for an image or a video. History from
/// before one record per path may hold a path twice in a Run.
fn validateOutputs(outputs: []const OutputWire) error{Invalid}!void {
    if (outputs.len > agent.max_outputs_per_run) return error.Invalid;
    for (outputs, 0..) |output, index| {
        const id = try outputIdentity(16, output.id);
        if (std.mem.allEqual(u8, &id, 0)) return error.Invalid;
        const kind = if (output.kind) |text| parseEnum(task_state.OutputKind, text) orelse return error.Invalid else null;
        if ((output.size_bytes == null) != (output.sha256 == null)) return error.Invalid;
        if (output.sha256) |digest| {
            _ = try outputIdentity(32, digest);
        } else if (kind != task_state.OutputKind.image and kind != task_state.OutputKind.video) return error.Invalid;
        if (kind == null and output.sha256 == null) return error.Invalid;
        if (output.redacted) {
            if (output.locator.len != 0 or output.renamed != null) return error.Invalid;
        } else {
            agent.validateOutputPath(output.locator) catch return error.Invalid;
        }
        if (output.renamed) |renamed| {
            if (renamed.run_id == 0) return error.Invalid;
            agent.validateOutputPath(renamed.from) catch return error.Invalid;
        }
        for (outputs[0..index]) |previous| {
            if (std.mem.eql(u8, previous.id, output.id)) return error.Invalid;
        }
    }
}

/// A job of the gateway's whose file the Run was not given.
pub const MediaJobWire = struct {
    kind: []const u8,
    id: []const u8,
    submitted_at_unix_ms: u64,
    lost: bool,

    fn toRecord(self: MediaJobWire) error{Invalid}!task_state.MediaJob {
        return .{
            .kind = parseEnum(agent.MediaJobKind, self.kind) orelse return error.Invalid,
            .id = agent.MediaJobId.init(self.id) catch return error.Invalid,
            .submitted_at_unix_ms = self.submitted_at_unix_ms,
            .lost = self.lost,
        };
    }
};

fn projectMediaJobs(allocator: std.mem.Allocator, run: *const task_state.RunRecord) std.mem.Allocator.Error![]const MediaJobWire {
    const jobs = try allocator.alloc(MediaJobWire, run.media_jobs.items.len);
    for (jobs, run.media_jobs.items) |*saved, *job| saved.* = .{
        .kind = @tagName(job.kind),
        .id = job.id.view(),
        .submitted_at_unix_ms = job.submitted_at_unix_ms,
        .lost = job.lost,
    };
    return jobs;
}

fn validateMediaJobs(jobs: []const MediaJobWire) error{Invalid}!void {
    if (jobs.len > agent.max_outputs_per_run) return error.Invalid;
    for (jobs, 0..) |job, index| {
        _ = try job.toRecord();
        for (jobs[0..index]) |earlier| if (std.mem.eql(u8, earlier.id, job.id)) return error.Invalid;
    }
}

pub const UpdatedOutput = task_state.UpdatedOutput;
pub const RunCopy = shared_session.RunCopy;

fn validateUpdatedOutputs(outputs: []const UpdatedOutput) error{Invalid}!void {
    for (outputs) |output| {
        const bytes = try outputIdentity(16, &output.id);
        if (std.mem.allEqual(u8, &bytes, 0)) return error.Invalid;
        if (output.content) |content| _ = try outputIdentity(32, &content.sha256);
        if ((output.content == null) != (outputs[0].content == null)) return error.Invalid;
    }
}

pub const SubmissionWire = struct {
    presentation_state: ?[]const u8 = null,
    presentation_order: ?u64 = null,
    operation_id: []const u8,
    received_at_unix_ms: ?u64 = null,
    anchor_run_id: ?u64 = null,
    after_output_count: u32 = 0,
};

// Stable history tags. Changing the runtime enum must not change these spellings.
pub const InputFailureReason = enum {
    session_releasing,
    session_capacity,
    session_close_failed,
    binding_changed,
    binding_unavailable,
    models_catalog_failed,
    metask_authorization_required,
    session_poisoned,
    checkpoint_unavailable,
    execution_rebind_required,
    task_unavailable,
    workspace_unavailable,
    workspace_changed,
    workspace_removing,
    catalog_loading,
    catalog_unavailable,
    stale_catalog,
    skill_not_found,
    skill_unavailable,
    invalid_skill_arguments,
    missing_instruction,
    unsupported_input,
    capacity_reached,
    shutting_down,
    invalid_input,
    resource_limit,
    checkpoint_budget_required,
    admission_failed,
    rewind_compacted,
    rewind_position_rejected,
    rewind_failed,

    fn fromRuntime(reason: task_state.SendInputReason) ?InputFailureReason {
        return switch (reason) {
            .models_catalog_loading,
            // A Metask renewal is a fact of this process; after a restart
            // the failure stays without a stale cause.
            .metask_authorization_recovering,
            .metask_connection_unavailable,
            .task_busy,
            .unsupported_attachment,
            .run_changed,
            .run_not_ready,
            .run_stopping,
            .too_late,
            .continuation_cancelled,
            .approval_mode_change,
            // Like an approval change, this one retires queued text and hands
            // it back for an explicit resend; nothing about it outlives the
            // process that decided it.
            .edit_and_rerun,
            .combined_input_too_large,
            .checkpoint_failed,
            .schedule_failed,
            // The queued message waited behind a Run of this process.
            .previous_run_ended,
            .continue_unavailable,
            // The shared conversation is looked at again after a restart.
            .conversation_moved_on,
            .edit_continued_elsewhere,
            .shared_conversation_unavailable,
            .model_not_changed,
            .edit_model_not_changed,
            => null,
            inline else => |tag| @field(InputFailureReason, @tagName(tag)),
        };
    }

    fn runtimeReason(self: InputFailureReason) task_state.SendInputReason {
        return switch (self) {
            inline else => |tag| @field(task_state.SendInputReason, @tagName(tag)),
        };
    }
};

pub const InputSubmissionWire = struct {
    submission: SubmissionWire,
    input: RunInputWire,
    state: []const u8,
    /// An edited earlier message: the position the Conversation rewinds to
    /// before this submission starts its Run.
    rewind_to_position: ?u64 = null,
    failure_reason: ?InputFailureReason = null,
    blocking_task_id: ?u64 = null,
};

pub const AdditionalInputWire = struct {
    id: u64,
    after_output_count: u32,
    operation_id: []const u8,
    text: []const u8,
    redacted: bool,
    sequence: ?u32,
    adopted_turn: ?u32,
    order: ?u64,
    state: []const u8,
    transferred_to_run_id: ?u64 = null,
    submission: ?SubmissionWire = null,
    quotes: ?[]const QuoteWire = null,
};

/// A passage a message quotes. A message without any has no `quotes`, which
/// is also how every message written before they existed reads.
pub const QuoteWire = struct {
    source: []const u8,
    text: []const u8,
};

pub const RunInputWire = struct {
    kind: []const u8,
    text: ?[]const u8,
    skill_id: ?[]const u8,
    catalog_revision: ?[]const u8,
    invocation_name: ?[]const u8,
    display_name: ?[]const u8,
    argument_values: ?[][]const u8,
    attachments: ?[]AttachmentWire = null,
    redacted: bool,
    quotes: ?[]const QuoteWire = null,
    /// Only of a goal's round: the Run of the message that set the goal.
    goal_run_id: ?u64 = null,
    /// Only of a message that set a goal, and only while that is open.
    goal_open: ?bool = null,
};

pub const AttachmentWire = struct {
    kind: []const u8,
    format: ?[]const u8 = null,
    display_name: []const u8,
    size_bytes: u64,
    redacted: bool,
    /// Present only for an accepted image whose derivative was stored. Absent
    /// in every row written before this identity existed, which is why it
    /// carries a default: those rows still decode, and their chips stay plain.
    media: ?AttachmentMediaWire = null,
    referenced: ?bool = null,
    original_name: ?[]const u8 = null,
};

/// The logical identity of an accepted image's Product-owned bytes. These are
/// store names and the derivative's own facts, never a user-visible path, the
/// message body or the model-input preview.
pub const AttachmentMediaWire = struct {
    original_name: []const u8,
    thumbnail_name: []const u8,
    thumbnail_size_bytes: u32,
    thumbnail_width: u32,
    thumbnail_height: u32,
};

pub const ThinkingWire = struct {
    order: u64,
    after_output_count: u32,
    text: []const u8,
    redacted: bool,
    truncated: bool,
    elapsed_ms: ?u64,
    bytes: u64,
};

pub const ToolWire = struct {
    after_output_count: ?u32 = null,
    id: []const u8,
    order: u64,
    name: []const u8,
    mcp_tool_name: ?[]const u8 = null,
    input: []const u8,
    progress: []const u8,
    content: []const u8,
    state: []const u8,
    is_error: bool,
    elapsed_ms: u64,
    input_truncated: bool,
    progress_truncated: bool,
    content_truncated: bool,
    redacted: bool,
    file_refs: ?[]FileReferenceWire = null,
};

pub const FileReferencePositionWire = struct {
    line: u32,
    column: u32,
};

pub const FileReferenceRangeWire = struct {
    start: FileReferencePositionWire,
    end: FileReferencePositionWire,
};

pub const FileReferenceWire = struct {
    presentation_state: ?[]const u8 = null,
    presentation_anchor: ?task_state.PresentationAnchor = null,
    generated_image: bool = false,
    generated_video: ?bool = null,

    id: []const u8,
    title: []const u8,
    display_path: []const u8,
    kind: []const u8,
    locator_kind: []const u8,
    locator: []const u8,
    range: ?FileReferenceRangeWire = null,

    const legacy_video_state = "generated_video";

    pub fn isGeneratedVideo(self: FileReferenceWire) bool {
        return self.generated_video orelse false;
    }

    pub fn normalizeLegacyVideo(self: *FileReferenceWire) void {
        if (self.generated_video == null and std.mem.eql(u8, self.presentation_state orelse "", legacy_video_state)) {
            self.generated_video = true;
            self.presentation_state = "anchored";
        }
    }
};

pub const FileChangeArtifactWire = struct {
    run_generation: u64,
    change_order: u64,
    digest: []const u8,
    byte_size: u64,
};

pub const FileChangeWire = struct {
    id: []const u8,
    order: u64,
    kind: []const u8,
    status: []const u8,
    display_path: []const u8,
    from_display_path: ?[]const u8,
    before_bytes: u64,
    after_bytes: u64,
    artifact: ?FileChangeArtifactWire,
    diff_complete: bool,
    redacted: bool,
};

pub const UsageWire = struct {
    input_tokens: u64,
    output_tokens: u64,
    cache_read_input_tokens: u64,
    cache_creation_input_tokens: u64,
};

pub const CompactWire = struct {
    id: u64,
    coverage: []const u8,
    after_run_id: u64,
    phase: []const u8,
    cause: ?[]const u8,
    before_context_tokens: u64,
    after_context_tokens: u64,
    usage: UsageWire,
    diagnostic: []const u8,
    diagnostic_truncated: bool,
    diagnostic_redacted: bool,
};

pub const ReviewWire = struct {
    outcome: []const u8,
    cause: ?[]const u8,
    reason: ?[]const u8,
    /// How long the request was under review; absent before version 28.
    duration_ms: ?u64 = null,
    /// What the reviewer's model reported using; absent when it never replied.
    usage: ?UsageWire = null,
};

pub const UiRecordWire = struct {
    after_output_count: ?u32 = null,
    request_id: u64,
    run_id: u64,
    order: u64,
    kind: []const u8,
    state: []const u8,
    detail: []const u8,
    item_count: u32,
    detail_truncated: bool,
    redacted: bool,
    agent_request_id: []const u8 = "",
    /// The order of the call it asked about, once that call was reported.
    /// Null in every record written before migration 40.
    tool_order: ?u64 = null,
    permission: ?PermissionSummaryWire = null,
    answered_by: ?[]const u8 = null,
    review_reason: ?[]const u8 = null,
    review: ?ReviewWire = null,
    review_authority: ?task_state.UiRecord.ReviewAuthority = null,
    grant_id: ?u64 = null,
    policy_basis: ?[]const u8 = null,
};

/// One remembered answer. `schema` is the rule schema of the record.
pub const PermissionGrantWire = struct {
    schema: u8,
    id: u64,
    effect: []const u8,
    kind: []const u8,
    tool_namespace: []const u8,
    tool_name: []const u8,
    tool_binding: []const u8,
    key: []const u8,
    /// The sensitive place of a `sensitive_read`; null for other kinds.
    place: ?[]const u8 = null,
    /// The access a `sensitive_read` covers; null for other kinds.
    access: ?[]const u8 = null,
    run_id: u64,
    request_id: u64,
};

pub const permission_grant_schema: u8 = 1;

pub const PermissionSummaryWire = struct {
    request_id: []const u8,
    matched_rule_id: []const u8,
    tool_namespace: []const u8,
    tool_name: []const u8,
    tool_binding: []const u8,
    canonical_arguments_digest: []const u8 = "",
    decision: []const u8,
    source: []const u8,
    policy_generation: u64,
    used_session_rule: bool,
    callback_outcome: ?[]const u8,
};

pub const CheckpointPersistenceOverride = struct {
    task_id: u64,
    record: *const checkpoint_record.Record,
    anchor: task_state.CheckpointAnchor,
};

/// Owns every temporary allocation needed to encode one canonical history
/// snapshot. Root Workspace frames are assembled by the composition owner and
/// transferred into this scratch together with Product Task projections.
pub const TaskStateWireScratch = struct {
    allocator: std.mem.Allocator,
    state: StateWire,
    allocated_workspaces: []WorkspaceWire,
    allocated_tasks: []TaskWire,
    allocated_failures: []TaskFailureWire,
    allocated_read_only_tasks: []ReadOnlyPayload = &.{},
    preserved: PreservedFrames = .{},

    pub fn deinit(self: *TaskStateWireScratch) void {
        deinitTaskWires(self.allocator, self.state.tasks);
        self.allocator.free(self.allocated_tasks);
        self.allocator.free(self.allocated_workspaces);
        self.allocator.free(self.allocated_failures);
        self.allocator.free(self.allocated_read_only_tasks);
        self.* = undefined;
    }
};

pub fn deinitTaskWires(allocator: std.mem.Allocator, tasks: []TaskWire) void {
    for (tasks) |task| {
        for (task.runs) |run| {
            freeOutputWires(allocator, run.outputs);
            freeInputWire(allocator, run.input);
            for (run.tools) |tool|
                if (tool.file_refs) |references| allocator.free(references);
            freeAdditionalWires(allocator, run.additional_inputs);
            allocator.free(run.thinking);
            allocator.free(run.tools);
            allocator.free(run.unfinished_tools);
            allocator.free(run.media_jobs);
            if (run.file_changes) |changes| {
                for (changes) |change| if (change.artifact) |artifact|
                    allocator.free(@constCast(artifact.digest));
                allocator.free(changes);
            }
        }
        for (task.input_submissions) |record| freeInputWire(allocator, record.input);
        allocator.free(task.input_submissions);
        allocator.free(task.runs);
        allocator.free(task.compacts);
        allocator.free(task.ui_history);
        allocator.free(task.permission_grants);
        if (task.checkpoint) |checkpoint|
            allocator.free(@constCast(checkpoint.blob.digest));
        allocator.free(task.foreign_segments);
        if (task.shared) |shared| if (shared.own) |own| if (own.tail_digest) |digest| allocator.free(digest);
    }
}

pub fn projectTask(
    allocator: std.mem.Allocator,
    task: *task_state.Task,
    checkpoint_override: ?CheckpointPersistenceOverride,
) std.mem.Allocator.Error!TaskWire {
    const checkpoint: ?*const checkpoint_record.Record = if (checkpoint_override) |override|
        if (override.task_id == task.durable.id)
            override.record
        else if (task.durable.checkpoint) |*value| value else null
    else if (task.durable.checkpoint) |*value| value else null;
    const override_applies = if (checkpoint_override) |override|
        override.task_id == task.durable.id
    else
        false;
    const checkpoint_anchor = if (override_applies)
        checkpoint_override.?.anchor
    else
        task.durable.checkpoint_anchor;
    const checkpoint_attempt = if (override_applies)
        task_state.CheckpointAttempt.none
    else
        task.durable.checkpoint_attempt;
    const checkpoint_digest = if (checkpoint) |value| blk: {
        const digest = try allocator.alloc(u8, checkpoint_store.digest_bytes * 2);
        const encoded = std.fmt.bytesToHex(value.blob.digest, .lower);
        @memcpy(digest, &encoded);
        break :blk digest;
    } else null;
    errdefer if (checkpoint_digest) |digest| allocator.free(digest);

    const run_count = countPresent(task_state.RunRecord, task.durable.runs);
    const runs = try allocator.alloc(RunWire, run_count);
    errdefer allocator.free(runs);
    var run_index: usize = 0;
    errdefer for (runs[0..run_index]) |run| {
        freeOutputWires(allocator, run.outputs);
        freeInputWire(allocator, run.input);
        for (run.tools) |tool|
            if (tool.file_refs) |references| allocator.free(references);
        freeAdditionalWires(allocator, run.additional_inputs);
        allocator.free(run.thinking);
        allocator.free(run.tools);
        allocator.free(run.unfinished_tools);
        allocator.free(run.media_jobs);
        if (run.file_changes) |changes| {
            for (changes) |change| if (change.artifact) |artifact|
                allocator.free(@constCast(artifact.digest));
            allocator.free(changes);
        }
    };
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        runs[run_index] = try projectRun(allocator, run);
        run_index += 1;
    }

    const compact_count = countPresent(task_state.CompactRecord, task.durable.compacts);
    const compacts = try allocator.alloc(CompactWire, compact_count);
    errdefer allocator.free(compacts);
    var compact_index: usize = 0;
    for (task.durable.compacts) |*entry| {
        const compact = &(entry.* orelse continue);
        const projection = task_state.compactProjectionFacts(compact);
        const terminal = projection.terminal;
        const diagnostic = if (terminal) |payload|
            compact.terminal_diagnostic[0..payload.diagnostic_len]
        else
            "";
        compacts[compact_index] = .{
            .id = compact.id,
            .coverage = @tagName(compact.coverage),
            .after_run_id = compact.after_run_id,
            .phase = @tagName(projection.phase),
            .cause = if (terminal) |payload|
                if (payload.cause) |cause| @tagName(cause) else null
            else
                null,
            .before_context_tokens = if (terminal) |payload| payload.before_context_tokens else 0,
            .after_context_tokens = if (terminal) |payload| payload.after_context_tokens else 0,
            .usage = usageWire(if (terminal) |payload| payload.usage else .{}),
            .diagnostic = diagnostic,
            .diagnostic_truncated = if (terminal) |payload| payload.diagnostic_truncated else false,
            .diagnostic_redacted = if (terminal) |payload| payload.diagnostic_redacted else false,
        };
        compact_index += 1;
    }

    const ui_history = try allocator.alloc(UiRecordWire, task.durable.ui_history_count);
    errdefer allocator.free(ui_history);
    const ui_start = if (task.durable.ui_history_count == task.durable.ui_history.len)
        task.durable.ui_history_next
    else
        0;
    for (ui_history, 0..) |*target, offset| {
        const index = (ui_start + offset) % task.durable.ui_history.len;
        const record = &(task.durable.ui_history[index] orelse unreachable);
        target.* = .{
            .request_id = record.request_id,
            .run_id = record.run_id,
            .order = record.order,
            .kind = @tagName(record.kind),
            .state = @tagName(record.state),
            .after_output_count = record.after_output_count,
            .answered_by = if (record.answered_by) |source| @tagName(source) else null,
            .grant_id = record.grant_id,
            .policy_basis = if (record.policy_basis) |basis| @tagName(basis) else null,
            .review_reason = record.reviewReason(),
            .review_authority = record.review_authority,
            .review = if (record.review) |*review| .{
                .outcome = @tagName(review.outcome),
                .cause = if (review.cause) |cause| @tagName(cause) else null,
                .reason = review.reasonText(),
                .duration_ms = review.duration_ms,
                .usage = if (review.usage) |usage| .{
                    .input_tokens = usage.input_tokens,
                    .output_tokens = usage.output_tokens,
                    .cache_read_input_tokens = usage.cache_read_input_tokens,
                    .cache_creation_input_tokens = usage.cache_creation_input_tokens,
                } else null,
            } else null,
            .detail = record.detailSlice(),
            .item_count = record.item_count,
            .detail_truncated = record.detail_truncated,
            .redacted = record.redacted,
            .agent_request_id = record.agent_request_id[0..record.agent_request_id_len],
            .tool_order = record.tool_order,
            .permission = if (record.permission) |*permission|
                permissionSummaryWire(permission)
            else
                null,
        };
    }

    var submission_count: usize = 0;
    for (task.input_submissions.items) |record| {
        if (submissionKept(task, &record)) submission_count += 1;
    }
    const submissions = try allocator.alloc(InputSubmissionWire, submission_count);
    errdefer allocator.free(submissions);
    var submission_index: usize = 0;
    errdefer for (submissions[0..submission_index]) |record| freeInputWire(allocator, record.input);
    for (task.input_submissions.items) |*record| {
        if (!submissionKept(task, record)) continue;
        submissions[submission_index] = .{
            .submission = submissionWire(&record.submission),
            .input = try projectInput(allocator, record.input),
            .state = @tagName(record.state),
            .failure_reason = if (record.state == .failed and record.reason != null)
                InputFailureReason.fromRuntime(record.reason.?)
            else
                null,
            .blocking_task_id = record.blocking_task_id,
        };
        submission_index += 1;
    }

    const grants = try allocator.alloc(PermissionGrantWire, task.durable.permission_grants.items.items.len);
    errdefer allocator.free(grants);
    for (grants, task.durable.permission_grants.items.items) |*target, *grant| target.* = .{
        .schema = permission_grant_schema,
        .id = grant.id,
        .effect = @tagName(grant.effect),
        .kind = @tagName(grant.kind),
        .tool_namespace = @tagName(grant.tool_namespace),
        .tool_name = grant.toolName(),
        .tool_binding = grant.toolBinding(),
        .key = grant.key,
        .place = if (grant.place) |place| @tagName(place) else null,
        .access = if (grant.access) |access| @tagName(access) else null,
        .run_id = grant.run_id,
        .request_id = grant.request_id,
    };

    const segments = try allocator.alloc(ForeignSegmentWire, task.durable.foreign_segments.items.len);
    errdefer allocator.free(segments);
    for (segments, task.durable.foreign_segments.items) |*target, segment| target.* = .{
        .after_run_id = segment.after_run_id,
        .first_message = segment.first_message,
        .last_message = segment.last_message,
        .kind = @tagName(segment.kind),
    };
    const shared = try projectShared(allocator, &task.durable.shared);

    return .{
        .share_state = @tagName(task.durable.shared),
        .shared = shared,
        .foreign_segments = segments,
        .id = task.durable.id,
        .presentation_format = 1,
        .next_presentation_order = task.durable.next_presentation_order,
        .recent_order = task.durable.recent_order,
        .completion_seen_run_id = task.durable.completion_seen_run_id,
        .project_id = task.durable.project_id,
        .handoff = task.durable.handoff,
        .creation_receipt = task.durable.creation_receipt,
        .started_by = task.durable.started_by,
        .workspace_id = task.durable.workspace_id,
        .workspace_epoch = task.durable.workspace_epoch,
        .workspace_root = task.durable.workspace_root,
        .title = task.durable.title,
        .title_redacted = task.durable.title_redacted,
        .title_by_user = task.durable.title_by_user,
        .archived = task.durable.archived,
        .pinned = task.durable.pinned,
        .permission_profile = @tagName(task.durable.permission_profile),
        .permission_interaction = @tagName(task.durable.permission_interaction),
        .permission_review_delegated = task.durable.permission_review_delegated,
        .approval_revision = task.durable.approval_revision,
        .last_live_profile_run_id = task.durable.last_live_profile_run_id,
        .model_intent = if (task.durable.model_intent) |intent| .{
            .source_id = intent.source_id,
            .model_id = intent.model_id,
            .revision = intent.revision,
        } else null,
        .reasoning_effort = if (task.durable.reasoning_effort) |kept| @tagName(kept) else null,
        .binding = .{
            .epoch = task.durable.binding_epoch,
            .execution_generation = task.durable.execution_generation,
            .protocol = @tagName(task.durable.execution_protocol),
            .model = task.durable.execution_model,
        },
        .next_run_generation = task.durable.next_run_generation,
        .compact_boundary = task.durable.compact_boundary,
        .active_operation = switch (task.runtime.active_operation) {
            .none => null,
            .run => |id| .{ .kind = "run", .id = id },
            .compact => |id| .{ .kind = "compact", .id = id },
            .restore => null,
        },
        .runs = runs,
        .input_submissions = submissions,
        .compacts = compacts,
        .ui_history = ui_history,
        .permission_grants = grants,
        .checkpoint = if (checkpoint) |value| .{
            .blob = .{
                .generation = value.blob.generation,
                .byte_size = value.blob.byte_size,
                .digest = checkpoint_digest.?,
            },
            .session = .{
                .logical_session_id = value.session.logical_session_id,
                .last_run_id = value.session.last_run_id,
                .last_compact_id = value.session.last_compact_id,
                .model = value.session.model,
                .message_count = value.session.message_count,
                .told = if (value.session.told) |told| .{ .last_run_id = told.last_run_id, .last_compact_id = told.last_compact_id } else null,
            },
            .anchor = .{
                .terminal = .{
                    .kind = @tagName(value.anchor.terminal),
                    .id = value.anchor.terminal.id(),
                },
                .binding_epoch = value.anchor.binding_epoch,
            },
            .context = if (value.context) |context| .{
                .source_id = context.source_id,
                .used_tokens = context.used_tokens,
                .window_tokens = context.window_tokens,
            } else null,
        } else null,
        .checkpoint_anchor = @tagName(checkpoint_anchor),
        .checkpoint_attempt = @tagName(checkpoint_attempt),
    };
}

/// Borrows everything but the digest, which the caller frees with the Task.
fn projectShared(allocator: std.mem.Allocator, state: *const shared_session.State) std.mem.Allocator.Error!?SharedSessionWire {
    const binding = state.bindingConst() orelse return null;
    return .{
        .session_id = &binding.session_id,
        .origin = @tagName(binding.origin),
        .root = binding.root,
        .published = binding.published,
        .deleting = binding.deleting,
        .synced = if (binding.synced) |synced| .{ .title = synced.title, .archived = synced.archived } else null,
        .own = if (binding.own) |own| .{
            .content_id = own.content_id,
            .count = own.count,
            .tail_digest = if (own.tail_digest) |digest| try allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) else null,
        } else null,
    };
}

/// The binding `wire` holds, the caller's. `Invalid` when it is not one.
fn sharedFromWire(allocator: std.mem.Allocator, wire: TaskWire) error{ OutOfMemory, Invalid }!shared_session.State {
    const kind = parseEnum(std.meta.Tag(shared_session.State), wire.share_state) orelse return error.Invalid;
    const saved = wire.shared orelse return switch (kind) {
        .none => .none,
        .detached_copy => .detached_copy,
        .shared => error.Invalid,
    };
    if (kind != .shared or saved.root.len == 0 or saved.root.len > max_shared_root_bytes) return error.Invalid;
    var binding: shared_session.Binding = try .init(
        allocator,
        shared_session.parseSessionId(saved.session_id) orelse return error.Invalid,
        parseEnum(shared_session.Origin, saved.origin) orelse return error.Invalid,
        saved.root,
    );
    errdefer binding.deinit(allocator);
    binding.published = saved.published;
    binding.deleting = saved.deleting;
    if (saved.synced) |synced| try binding.setSynced(allocator, synced.title, synced.archived);
    if (saved.own) |own| {
        if (!shared_session.validContentId(own.content_id)) return error.Invalid;
        const digest: ?[32]u8 = if (own.tail_digest) |text| digest: {
            var bytes: [32]u8 = undefined;
            if (text.len != 64) return error.Invalid;
            _ = std.fmt.hexToBytes(&bytes, text) catch return error.Invalid;
            if (!std.mem.eql(u8, &std.fmt.bytesToHex(bytes, .lower), text)) return error.Invalid;
            break :digest bytes;
        } else null;
        try binding.setOwn(allocator, own.content_id, own.count, digest);
    }
    return .{ .shared = binding };
}

/// The longest directory the execution process can be given.
const max_shared_root_bytes = 4096;

fn segmentsFromWire(allocator: std.mem.Allocator, wire: []const ForeignSegmentWire) error{ OutOfMemory, Invalid }!std.ArrayList(shared_session.Segment) {
    if (wire.len > shared_session.max_segments) return error.Invalid;
    var segments: std.ArrayList(shared_session.Segment) = .empty;
    errdefer segments.deinit(allocator);
    try segments.ensureTotalCapacityPrecise(allocator, wire.len);
    for (wire) |saved| {
        const segment: shared_session.Segment = .{
            .after_run_id = saved.after_run_id,
            .first_message = saved.first_message,
            .last_message = saved.last_message,
            .kind = parseEnum(shared_session.SegmentKind, saved.kind) orelse return error.Invalid,
        };
        if (!segment.valid(segments.getLastOrNull())) return error.Invalid;
        segments.appendAssumeCapacity(segment);
    }
    return segments;
}

/// Whether history keeps this submission: not once a Run took it, and never
/// a retry or a goal's round, which holds nothing the user wrote and would come
/// back as an empty message. The turn a retry was for offers it again.
fn submissionKept(task: *const task_state.Task, record: *const task_state.InputSubmission) bool {
    return record.input.isMessage() and !task_state.submissionHasExecution(task, record.submission.operationId());
}

fn projectInput(allocator: std.mem.Allocator, record: task_state.RunInputRecord) std.mem.Allocator.Error!RunInputWire {
    var argument_values: ?[][]const u8 = null;
    errdefer if (argument_values) |values| allocator.free(values);
    var attachments: ?[]AttachmentWire = null;
    errdefer if (attachments) |items| allocator.free(items);
    const quotes = try projectQuotes(allocator, record.quoted());
    errdefer if (quotes) |items| allocator.free(items);
    var wire: RunInputWire = switch (record) {
        .retry => .{
            .kind = "retry",
            .text = null,
            .skill_id = null,
            .catalog_revision = null,
            .invocation_name = null,
            .display_name = null,
            .argument_values = null,
            .attachments = null,
            .redacted = false,
        },
        .goal => |goal| .{
            .kind = "goal",
            .text = null,
            .skill_id = null,
            .catalog_revision = null,
            .invocation_name = null,
            .display_name = null,
            .argument_values = null,
            .redacted = false,
            .goal_run_id = goal.run_id,
        },
        .text => |text| .{
            .kind = "text",
            .text = text.value,
            .skill_id = null,
            .catalog_revision = null,
            .invocation_name = null,
            .display_name = null,
            .argument_values = null,
            .attachments = null,
            .redacted = text.redacted,
            .goal_open = if (text.goal_open) true else null,
        },
        .multimodal => |multimodal| input: {
            const items = try allocator.alloc(AttachmentWire, multimodal.attachments.len);
            // The record outlives this projection, so the stored names are
            // borrowed from it rather than copied into the wire's allocation.
            for (items, multimodal.attachments) |*target, *item| target.* = .{
                .kind = @tagName(item.kind),
                .format = if (item.format) |format| @tagName(format) else null,
                .display_name = item.display_name,
                .size_bytes = item.size_bytes,
                .redacted = item.redacted,
                .referenced = if (item.referenced) true else null,
                .original_name = if (item.original_name) |*name| name else null,
                .media = if (item.media) |*media| .{
                    .original_name = &media.original_name,
                    .thumbnail_name = &media.thumbnail_name,
                    .thumbnail_size_bytes = media.thumbnail_size_bytes,
                    .thumbnail_width = media.thumbnail_width,
                    .thumbnail_height = media.thumbnail_height,
                } else null,
            };
            attachments = items;
            const skill = multimodal.skill;
            break :input .{
                .kind = "multimodal",
                .text = multimodal.text,
                .skill_id = if (skill) |value| value.skill_id else null,
                .catalog_revision = if (skill) |value| value.catalog_revision else null,
                .invocation_name = if (skill) |value| value.invocation_name else null,
                .display_name = if (skill) |value| value.display_name else null,
                .argument_values = null,
                .attachments = items,
                .redacted = multimodal.redacted,
                .goal_open = if (multimodal.goal_open) true else null,
            };
        },
        .skill => |skill| input: {
            const values = try allocator.alloc([]const u8, skill.argument_values.len);
            for (values, skill.argument_values) |*target, value| target.* = value;
            argument_values = values;
            break :input .{
                .kind = "skill",
                .text = null,
                .skill_id = skill.skill_id,
                .catalog_revision = skill.catalog_revision,
                .invocation_name = skill.invocation_name,
                .display_name = skill.display_name,
                .argument_values = values,
                .attachments = null,
                .redacted = skill.redacted,
            };
        },
    };
    wire.quotes = quotes;
    return wire;
}

/// Borrows the texts from the record, which outlives the projection.
fn projectQuotes(allocator: std.mem.Allocator, records: []const task_state.quote.Record) std.mem.Allocator.Error!?[]const QuoteWire {
    if (records.len == 0) return null;
    const items = try allocator.alloc(QuoteWire, records.len);
    for (items, records) |*target, record| target.* = .{ .source = @tagName(record.source), .text = record.text };
    return items;
}

fn restoreQuotes(projection: RestoreProjection, wire: ?[]const QuoteWire) RestoreError![]task_state.quote.Record {
    const items = wire orelse return &.{};
    const records = try projection.allocator.alloc(task_state.quote.Record, items.len);
    errdefer projection.allocator.free(records);
    var initialized: usize = 0;
    errdefer for (records[0..initialized]) |record| projection.free(record.text);
    for (items, records) |item, *record| {
        record.* = .{
            .source = parseEnum(task_state.quote.Source, item.source) orelse return error.TaskStoreCorrupt,
            .text = try projection.copy(item.text, projection.limits.max_user_message_bytes),
        };
        initialized += 1;
    }
    return records;
}

fn freeRestoredQuotes(projection: RestoreProjection, records: []const task_state.quote.Record) void {
    for (records) |record| projection.free(record.text);
    projection.allocator.free(records);
}

/// Messages merged into one Run keep all their quotes, so a Run's input may
/// hold more than one message may.
fn validateQuotes(wire: ?[]const QuoteWire, messages: usize, limits: Limits) !void {
    const items = wire orelse return;
    if (items.len == 0 or items.len > messages * task_state.quote.max_per_message) return error.Invalid;
    for (items) |item| {
        if (parseEnum(task_state.quote.Source, item.source) == null or
            !validText(item.text, limits.max_user_message_bytes, false)) return error.Invalid;
    }
}

fn freeInputWire(allocator: std.mem.Allocator, input: RunInputWire) void {
    if (input.quotes) |items| allocator.free(items);
    if (input.argument_values) |values| allocator.free(values);
    if (input.attachments) |items| allocator.free(items);
}

fn freeAdditionalWires(allocator: std.mem.Allocator, wires: []const AdditionalInputWire) void {
    for (wires) |record| if (record.quotes) |items| allocator.free(items);
    allocator.free(wires);
}

fn submissionWire(record: *const task_state.Submission) SubmissionWire {
    return .{ .presentation_state = if (record.presentation_order != null) "anchored" else "legacy", .presentation_order = record.presentation_order, .operation_id = record.operationId(), .received_at_unix_ms = record.received_at_unix_ms, .anchor_run_id = record.anchor_run_id, .after_output_count = record.after_output_count };
}

fn restoreSubmission(record: SubmissionWire) RestoreError!task_state.Submission {
    if (record.operation_id.len == 0 or record.operation_id.len > 64) return error.TaskStoreCorrupt;
    for (record.operation_id) |byte| if (byte < 0x21 or byte > 0x7e) return error.TaskStoreCorrupt;
    if (record.received_at_unix_ms) |time| if (time == 0 or time > task_state.max_displayable_unix_ms) return error.TaskStoreCorrupt;
    if (record.anchor_run_id) |id| if (id == 0) return error.TaskStoreCorrupt;
    var result: task_state.Submission = .{ .presentation_order = record.presentation_order, .operation_id_len = @intCast(record.operation_id.len), .received_at_unix_ms = record.received_at_unix_ms, .anchor_run_id = record.anchor_run_id, .after_output_count = record.after_output_count };
    @memcpy(result.operation_id[0..record.operation_id.len], record.operation_id);
    return result;
}

fn projectRun(
    allocator: std.mem.Allocator,
    run: *task_state.RunRecord,
) std.mem.Allocator.Error!RunWire {
    var additional_count: usize = 0;
    for (run.additional_inputs) |entry| if (entry != null) {
        additional_count += 1;
    };
    const additional_inputs = try allocator.alloc(AdditionalInputWire, additional_count);
    errdefer allocator.free(additional_inputs);
    var additional_index: usize = 0;
    errdefer for (additional_inputs[0..additional_index]) |item| if (item.quotes) |items| allocator.free(items);
    for (run.additional_inputs) |*entry| if (entry.*) |*record| {
        additional_inputs[additional_index] = .{
            .id = record.id,
            .after_output_count = record.after_output_count,
            .operation_id = record.operationId(),
            .text = record.text,
            .redacted = record.redacted,
            .sequence = record.sequence,
            .adopted_turn = record.adopted_turn,
            .order = record.order,
            .state = @tagName(record.state),
            .transferred_to_run_id = record.transferred_to_run_id,
            .submission = if (record.submission) |*value| submissionWire(value) else null,
            .quotes = try projectQuotes(allocator, record.quotes),
        };
        additional_index += 1;
    };
    const thinking = try allocator.alloc(ThinkingWire, run.thinking.items.len);
    errdefer allocator.free(thinking);
    for (thinking, run.thinking.items) |*saved, block| saved.* = .{
        .order = block.order,
        .after_output_count = block.after_output_count,
        .text = block.visible(),
        .redacted = block.redacted,
        .truncated = block.truncated,
        .elapsed_ms = block.elapsed_ms,
        .bytes = block.bytes,
    };
    const tool_count = countPresent(task_state.ToolView, run.tools) + run.unfinished_tools.len;
    const tools = try allocator.alloc(ToolWire, tool_count);
    errdefer allocator.free(tools);
    var tool_index: usize = 0;
    errdefer for (tools[0..tool_index]) |tool|
        if (tool.file_refs) |references| allocator.free(references);
    for (run.tools) |*entry| if (entry.*) |*tool| {
        tools[tool_index] = try projectTool(allocator, tool);
        tool_index += 1;
    };
    for (run.unfinished_tools) |*tool| {
        tools[tool_index] = try projectTool(allocator, tool);
        tool_index += 1;
    }
    // Back to where each was read from among the others.
    if (run.unfinished_tools.len != 0) std.mem.sort(ToolWire, tools, {}, struct {
        fn before(_: void, a: ToolWire, b: ToolWire) bool {
            return a.order < b.order;
        }
    }.before);

    const file_changes = if (run.file_change_observation != null) blk: {
        const count = countPresent(task_state.FileChangeView, run.file_changes);
        const changes = try allocator.alloc(FileChangeWire, count);
        errdefer allocator.free(changes);
        var change_index: usize = 0;
        errdefer for (changes[0..change_index]) |change| if (change.artifact) |artifact|
            allocator.free(@constCast(artifact.digest));
        for (run.file_changes) |entry| {
            const change = entry orelse continue;
            const artifact = if (change.artifact) |value| artifact: {
                const digest = try allocator.alloc(u8, value.digest.len * 2);
                const encoded = std.fmt.bytesToHex(value.digest, .lower);
                @memcpy(digest, &encoded);
                break :artifact FileChangeArtifactWire{
                    .run_generation = value.run_generation,
                    .change_order = value.change_order,
                    .digest = digest,
                    .byte_size = value.byte_size,
                };
            } else null;
            changes[change_index] = .{
                .id = change.id,
                .order = change.order,
                .kind = @tagName(change.kind),
                .status = @tagName(change.status),
                .display_path = change.display_path,
                .from_display_path = change.from_display_path,
                .before_bytes = change.before_bytes,
                .after_bytes = change.after_bytes,
                .artifact = artifact,
                .diff_complete = change.diff_complete,
                .redacted = change.redacted,
            };
            change_index += 1;
        }
        break :blk changes;
    } else null;
    errdefer if (file_changes) |changes| {
        for (changes) |change| if (change.artifact) |artifact|
            allocator.free(@constCast(artifact.digest));
        allocator.free(changes);
    };

    const outputs = try projectOutputs(allocator, run);
    errdefer freeOutputWires(allocator, outputs);
    const input = try projectInput(allocator, run.input);
    errdefer freeInputWire(allocator, input);
    const projection = task_state.runProjectionFacts(run);
    const terminal = projection.terminal;
    const terminal_payload = if (terminal != null) task_state.terminalPayload(run) else null;
    const file_change_observation = if (run.file_change_observation) |value|
        if (terminal != null and value == .collecting)
            task_state.FileChangeObservation.incomplete
        else
            value
    else
        null;
    const media_jobs = try projectMediaJobs(allocator, run);
    errdefer allocator.free(media_jobs);
    // Allocated last: nothing after it can fail and leave it behind.
    const unfinished_tools = try allocator.alloc(UnfinishedToolName, run.unfinished_tool_names.len);
    for (unfinished_tools, run.unfinished_tool_names) |*saved, name| saved.* = .{ .value = name };
    return .{
        .id = run.id,
        .coverage = @tagName(run.coverage),
        .conversation_position = run.conversation_position,
        .superseded_by_run_id = run.superseded_by_run_id,
        .recovery_source_run_id = run.recovery_source_run_id,
        .execution_loss = if (task_state.executionLoss(run)) |cause| @tagName(cause) else null,
        .shared_copy = @tagName(run.shared_copy),
        .core_received_input = switch (run.core_handoff.load(.acquire)) {
            .handed => true,
            .not_handed => false,
            .unknown => null,
        },
        .context_compacted = run.context_compacted,
        .unfinished_tools = unfinished_tools,
        .generation = run.generation,
        .execution_generation = run.execution_generation,
        .execution_protocol = @tagName(run.execution_protocol),
        .execution_model = run.execution_model,
        .permission_profile = @tagName(run.permission_profile),
        .permission_interaction = @tagName(run.permission_interaction),
        .input = input,
        .submission = if (run.submission) |*value| submissionWire(value) else null,
        .additional_inputs = additional_inputs,
        .assistant = run.assistant.list.items[0..run.assistant.committed_len],
        .assistant_redacted = run.assistant_redacted,
        .commentary_ends = run.commentary_ends[0..run.commentary_count],
        .assistant_output_kind = if (run.assistant_output_kind) |kind| @tagName(kind) else null,
        .assistant_output_start = if (run.assistant_output_start) |start| @intCast(start) else null,
        .elapsed_ms = run.elapsed_ms,
        .submitted_at_unix_ms = run.submitted_at_unix_ms,
        .finished_at_unix_ms = run.finished_at_unix_ms,
        .phase = @tagName(projection.phase),
        .outcome = if (terminal) |value| @tagName(value.outcome) else null,
        .cause = if (terminal) |value|
            if (value.cause) |cause| @tagName(cause) else null
        else
            null,
        .usage = usageWire(run.usage),
        .thinking = thinking,
        .tools = tools,
        .file_change_observation = if (file_change_observation) |value|
            @tagName(value)
        else
            null,
        .file_changes = file_changes,
        .outputs = outputs,
        .updated_outputs = run.updated_outputs,
        .media_jobs = media_jobs,
        .diagnostic = if (terminal_payload) |payload|
            run.terminal_diagnostic[0..payload.diagnostic_len]
        else
            "",
        .diagnostic_truncated = if (terminal_payload) |payload| payload.diagnostic_truncated else false,
        .diagnostic_redacted = if (terminal_payload) |payload| payload.diagnostic_redacted else false,
        .model_error = if (terminal_payload) |payload| if (payload.model_error) |value| ModelErrorWire.fromRecord(value) else null else null,
        .environment_fault = if (terminal_payload) |payload| if (payload.environment_fault) |*value| EnvironmentFaultWire.fromRecord(value) else null else null,
        .event_projection_failure = if (run.event_projection_failure) |failure| @tagName(failure) else null,
        .next_activity_order = run.next_activity_order,
    };
}

fn projectTool(allocator: std.mem.Allocator, tool: *const task_state.ToolView) std.mem.Allocator.Error!ToolWire {
    const file_ref_count = if (tool.file_refs) |references|
        countPresent(task_state.FileReferenceView, references)
    else
        0;
    const file_refs = if (file_ref_count != 0)
        try allocator.alloc(FileReferenceWire, file_ref_count)
    else
        null;
    if (file_refs) |references| {
        var file_ref_index: usize = 0;
        for (tool.file_refs.?) |reference_entry| {
            const reference = reference_entry orelse continue;
            references[file_ref_index] = .{
                .id = reference.id,
                .title = reference.title,
                .display_path = reference.display_path,
                .kind = reference.kind,
                .locator_kind = @tagName(reference.locator_kind),
                .locator = reference.locator,
                .range = if (reference.range) |range| .{
                    .start = .{ .line = range.start.line, .column = range.start.column },
                    .end = .{ .line = range.end.line, .column = range.end.column },
                } else null,
            };
            file_ref_index += 1;
        }
    }
    return .{
        .id = tool.id,
        .order = tool.order,
        .after_output_count = tool.after_output_count,
        .name = tool.name,
        .mcp_tool_name = tool.mcp_tool_name,
        .input = tool.input,
        .progress = tool.progress,
        .content = tool.content,
        .state = @tagName(tool.state),
        .is_error = tool.is_error,
        .elapsed_ms = tool.elapsed_ms,
        .input_truncated = tool.input_truncated,
        .progress_truncated = tool.progress_truncated,
        .content_truncated = tool.content_truncated,
        .redacted = tool.redacted,
        .file_refs = file_refs,
    };
}

fn permissionSummaryWire(permission: *const task_state.PermissionSummary) PermissionSummaryWire {
    return .{
        .request_id = permission.requestId(),
        .matched_rule_id = permission.matchedRuleId(),
        .tool_namespace = @tagName(permission.tool_namespace),
        .tool_name = permission.toolName(),
        .tool_binding = permission.toolBinding(),
        .canonical_arguments_digest = permission.canonicalArgumentsDigest(),
        .decision = @tagName(permission.decision),
        .source = @tagName(permission.source),
        .policy_generation = permission.policy_generation,
        .used_session_rule = permission.used_session_rule,
        .callback_outcome = if (permission.callback_outcome) |outcome| @tagName(outcome) else null,
    };
}

fn usageWire(usage: task_state.UsageView) UsageWire {
    return .{
        .input_tokens = usage.input_tokens,
        .output_tokens = usage.output_tokens,
        .cache_read_input_tokens = usage.cache_read_input_tokens,
        .cache_creation_input_tokens = usage.cache_creation_input_tokens,
    };
}

fn countPresent(comptime T: type, entries: []const ?T) usize {
    var count: usize = 0;
    for (entries) |entry| {
        if (entry != null) count += 1;
    }
    return count;
}

pub const ProjectionError = std.mem.Allocator.Error || error{ProjectionCapacity};
pub const RestoreError = Error || ProjectionError;

/// Callback-scoped access to the composition-owned bounded projection arena.
/// Persistence owns Task reconstruction semantics, while the caller retains
/// the global byte budget and all allocation accounting.
pub const RestoreProjection = struct {
    context: *anyopaque,
    allocator: std.mem.Allocator,
    limits: Limits,
    copy_fn: *const fn (
        context: *anyopaque,
        value: []const u8,
        max: usize,
    ) ProjectionError![]u8,
    alloc_fn: *const fn (
        context: *anyopaque,
        capacity: usize,
    ) ProjectionError![]u8,
    append_text_fn: *const fn (
        context: *anyopaque,
        target: *task_state.TrackedText,
        suffix: []const u8,
        max: usize,
    ) ProjectionError!void,
    free_fn: *const fn (context: *anyopaque, value: []u8) void,
    free_text_fn: *const fn (
        context: *anyopaque,
        target: *task_state.TrackedText,
    ) void,

    reserve_bytes_fn: *const fn (*anyopaque, usize) error{ProjectionCapacity}!void,
    release_bytes_fn: *const fn (*anyopaque, usize) void,

    pub fn copy(self: RestoreProjection, value: []const u8, max: usize) ProjectionError![]u8 {
        return self.copy_fn(self.context, value, max);
    }

    fn alloc(self: RestoreProjection, capacity: usize) ProjectionError![]u8 {
        return self.alloc_fn(self.context, capacity);
    }

    fn appendText(
        self: RestoreProjection,
        target: *task_state.TrackedText,
        suffix: []const u8,
        max: usize,
    ) ProjectionError!void {
        return self.append_text_fn(self.context, target, suffix, max);
    }

    pub fn free(self: RestoreProjection, value: []u8) void {
        self.free_fn(self.context, value);
    }

    fn freeText(self: RestoreProjection, target: *task_state.TrackedText) void {
        self.free_text_fn(self.context, target);
    }
};

/// Runs the real restore checks without adopting its interrupted projection.
/// Used by framed recovery and strict SQL validation; input facts stay intact.
pub fn validateRestorableTask(allocator: std.mem.Allocator, value: TaskWire, limits: Limits) RestoreError!void {
    try validateActivityIdentities(allocator, value);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var restore = Restore{ .allocator = arena.allocator() };
    _ = try restoreTask(.{
        .context = &restore,
        .allocator = restore.allocator,
        .limits = limits,
        .copy_fn = Restore.copy,
        .alloc_fn = Restore.alloc,
        .append_text_fn = Restore.append,
        .free_fn = Restore.free,
        .free_text_fn = Restore.freeText,
        .reserve_bytes_fn = Restore.reserveBytes,
        .release_bytes_fn = Restore.releaseBytes,
    }, value);
}

/// A Run's Tool records carry unique ids and activity orders, and no File
/// Change or approval of that Run reuses a Tool order. Sets keep this linear in
/// the size of the Run; allocation failure stays OutOfMemory and is never
/// reported as an invalid store. Order collisions between File Changes and
/// approvals have never been part of the stored contract and are not checked.
fn validateActivityIdentities(allocator: std.mem.Allocator, task: TaskWire) (Error || std.mem.Allocator.Error)!void {
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    defer ids.deinit(allocator);
    var orders: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer orders.deinit(allocator);
    for (task.runs) |run| {
        ids.clearRetainingCapacity();
        orders.clearRetainingCapacity();
        const count = std.math.cast(u32, run.tools.len) orelse return error.TaskStoreCorrupt;
        try ids.ensureTotalCapacity(allocator, count);
        try orders.ensureTotalCapacity(allocator, count);
        for (run.tools) |tool| {
            if (ids.getOrPutAssumeCapacity(tool.id).found_existing or
                orders.getOrPutAssumeCapacity(tool.order).found_existing)
                return error.TaskStoreCorrupt;
        }
        for (run.thinking) |block| {
            if ((try orders.getOrPut(allocator, block.order)).found_existing) return error.TaskStoreCorrupt;
        }
        if (run.file_changes) |changes| for (changes) |change| {
            if (orders.contains(change.order)) return error.TaskStoreCorrupt;
        };
        for (task.ui_history) |record| {
            if (record.run_id == run.id and orders.contains(record.order))
                return error.TaskStoreCorrupt;
        }
    }
}

const Restore = struct {
    allocator: std.mem.Allocator,

    fn reserveBytes(_: *anyopaque, _: usize) error{ProjectionCapacity}!void {}
    fn releaseBytes(_: *anyopaque, _: usize) void {}

    fn from(context: *anyopaque) *@This() {
        return @ptrCast(@alignCast(context));
    }
    fn copy(context: *anyopaque, value: []const u8, max: usize) ProjectionError![]u8 {
        if (value.len > max) return error.ProjectionCapacity;
        return from(context).allocator.dupe(u8, value);
    }
    fn alloc(context: *anyopaque, capacity: usize) ProjectionError![]u8 {
        return from(context).allocator.alloc(u8, capacity);
    }
    fn append(context: *anyopaque, target: *RestoreText, suffix: []const u8, max: usize) ProjectionError!void {
        if (target.list.items.len > max or suffix.len > max - target.list.items.len) return error.ProjectionCapacity;
        try target.list.appendSlice(from(context).allocator, suffix);
    }
    fn free(context: *anyopaque, value: []u8) void {
        from(context).allocator.free(value);
    }
    fn freeText(context: *anyopaque, target: *RestoreText) void {
        target.list.deinit(from(context).allocator);
        target.* = .{};
    }
};

pub fn restoreTask(
    projection: RestoreProjection,
    wire: TaskWire,
) RestoreError!task_state.Task {
    validatePresentation(projection.allocator, wire, projection.limits) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.TaskStoreCorrupt;
    const checkpoint_anchor = parseEnum(task_state.CheckpointAnchor, wire.checkpoint_anchor) orelse
        return error.TaskStoreCorrupt;
    const checkpoint_attempt = parseEnum(task_state.CheckpointAttempt, wire.checkpoint_attempt) orelse
        return error.TaskStoreCorrupt;
    var checkpoint = if (wire.checkpoint) |value|
        try restoreCheckpointRecord(projection.allocator, wire.id, value, projection.limits)
    else
        null;
    errdefer if (checkpoint) |*value| value.deinit(projection.allocator);
    if ((checkpoint == null and checkpoint_anchor == .available) or
        (checkpoint != null and checkpoint_anchor == .none))
        return error.TaskStoreCorrupt;
    if (checkpoint) |value| {
        value.validateBinding(wire.id, wire.binding.epoch) catch
            return error.TaskStoreCorrupt;
        const terminal_found = switch (value.anchor.terminal) {
            .run => |terminal_id| blk: {
                for (wire.runs) |run| {
                    if (run.id != terminal_id) continue;
                    break :blk persistedTerminalRunPhase(run.phase) and
                        std.mem.eql(u8, run.execution_model, value.session.model);
                }
                break :blk false;
            },
            .compact => |terminal_id| blk: {
                for (wire.compacts) |compact| if (compact.id == terminal_id)
                    break :blk persistedTerminalCompactPhase(compact.phase);
                break :blk false;
            },
            // An approval checkpoint owns its model fact. The Task model may
            // change before the next Run checkpoint; restore uses this record
            // as the Core expectation and then sets the Task model.
            .approval => |revision| revision <= wire.approval_revision,
        };
        if (!terminal_found) return error.TaskStoreCorrupt;
    }

    const execution_protocol = parseEnum(task_state.Protocol, wire.binding.protocol) orelse
        return error.TaskStoreCorrupt;
    const permission_profile = parseEnum(
        task_state.PermissionProfile,
        wire.permission_profile,
    ) orelse return error.TaskStoreCorrupt;
    const permission_interaction = parseEnum(
        task_state.PermissionInteraction,
        wire.permission_interaction,
    ) orelse return error.TaskStoreCorrupt;
    const execution_model = try projection.copy(
        wire.binding.model,
        projection.limits.max_execution_model_bytes,
    );
    errdefer projection.free(execution_model);
    var model_intent = if (wire.model_intent) |intent|
        task_state.ModelIntent.init(projection.allocator, .{ .source_id = intent.source_id, .model_id = intent.model_id }, intent.revision) catch |err| switch (err) {
            error.InvalidModelIntent => return error.TaskStoreCorrupt,
            error.OutOfMemory => return error.OutOfMemory,
        }
    else
        null;
    errdefer if (model_intent) |*intent| intent.deinit(projection.allocator);
    const reasoning_effort: ?task_state.KeptReasoningEffort = if (wire.reasoning_effort) |name|
        std.meta.stringToEnum(task_state.KeptReasoningEffort, name) orelse return error.TaskStoreCorrupt
    else
        null;
    const handoff = if (wire.handoff) |link| try link.clone(projection.allocator) else null;
    errdefer if (handoff) |link| link.deinit(projection.allocator);
    const workspace_root = try projection.copy(
        wire.workspace_root,
        projection.limits.max_workspace_bytes,
    );
    errdefer projection.free(workspace_root);
    const title = try projection.copy(wire.title, projection.limits.max_task_title_bytes);
    errdefer projection.free(title);

    const runs = try projection.allocator.alloc(
        ?task_state.RunRecord,
        wire.runs.len,
    );
    errdefer projection.allocator.free(runs);
    @memset(runs, null);
    var restored_runs: usize = 0;
    errdefer for (runs[0..restored_runs]) |*entry| {
        const run = &(entry.* orelse continue);
        deinitRestoredRun(projection, run);
    };
    for (wire.runs, 0..) |run, index| {
        runs[index] = try restoreRun(projection, wire.id, run);
        restored_runs += 1;
    }
    const completion_seen_run_id = wire.completion_seen_run_id orelse
        legacyCompletionSeenRunId(runs);

    const compacts = try projection.allocator.alloc(
        ?task_state.CompactRecord,
        wire.compacts.len,
    );
    errdefer projection.allocator.free(compacts);
    @memset(compacts, null);
    var restored_compacts: usize = 0;
    errdefer for (compacts[0..restored_compacts]) |*entry| {
        const compact = &(entry.* orelse continue);
        deinitRestoredCompact(projection, compact);
    };
    for (wire.compacts, 0..) |compact, index| {
        compacts[index] = try restoreCompact(projection, compact);
        restored_compacts += 1;
    }

    const ui_history = try projection.allocator.alloc(
        ?task_state.UiRecord,
        wire.ui_history.len,
    );
    errdefer projection.allocator.free(ui_history);
    @memset(ui_history, null);
    for (wire.ui_history, 0..) |record, index|
        ui_history[index] = restoreUiRecord(record);
    var submissions: std.ArrayList(task_state.InputSubmission) = .empty;
    errdefer {
        for (submissions.items) |*record| {
            deinitRestoredRunInput(projection, &record.input);
            projection.release_bytes_fn(projection.context, task_state.additional_input_projection_bytes);
        }
        submissions.deinit(projection.allocator);
    }
    if (wire.input_submissions.len > projection.limits.max_pending_inputs_per_task) return error.TaskStoreCorrupt;
    for (wire.input_submissions) |record| {
        const metadata = try restoreSubmission(record.submission);
        var input = try restoreRunInput(projection, record.input);
        errdefer deinitRestoredRunInput(projection, &input);
        try projection.reserve_bytes_fn(projection.context, task_state.additional_input_projection_bytes);
        errdefer projection.release_bytes_fn(projection.context, task_state.additional_input_projection_bytes);
        const State = @FieldType(task_state.InputSubmission, "state");
        const state: State = if (std.mem.eql(u8, record.state, "waiting")) .interrupted else parseEnum(State, record.state) orelse return error.TaskStoreCorrupt;
        try submissions.append(projection.allocator, .{
            .submission = metadata,
            .input = input,
            .payload = null,
            .state = state,
            .reason = if (record.failure_reason) |reason| reason.runtimeReason() else null,
            .blocking_task_id = record.blocking_task_id,
        });
    }
    var grants: task_state.PermissionGrants = .{};
    errdefer grants.deinit(projection.allocator);
    if (wire.permission_grants.len > task_state.permission_grant_capacity) return error.TaskStoreCorrupt;
    try grants.items.ensureTotalCapacityPrecise(projection.allocator, wire.permission_grants.len);
    for (wire.permission_grants) |record| {
        const grant = restorePermissionGrant(projection.allocator, record) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Invalid => error.TaskStoreCorrupt,
        };
        grants.items.appendAssumeCapacity(grant);
        grants.next_id = @max(grants.next_id, grant.id + 1);
    }
    var shared = sharedFromWire(projection.allocator, wire) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => error.TaskStoreCorrupt,
    };
    errdefer shared.deinit(projection.allocator);
    const resumes_deletion = if (shared.bindingConst()) |binding| binding.deleting else false;
    var segments = segmentsFromWire(projection.allocator, wire.foreign_segments) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => error.TaskStoreCorrupt,
    };
    errdefer segments.deinit(projection.allocator);
    return .{
        .durable = .{
            .id = wire.id,
            .next_presentation_order = wire.next_presentation_order orelse 1,
            .recent_order = wire.recent_order,
            .completion_seen_run_id = completion_seen_run_id,
            .execution_generation = wire.binding.execution_generation,
            .execution_protocol = execution_protocol,
            .execution_model = execution_model,
            .permission_profile = permission_profile,
            .permission_interaction = permission_interaction,
            .permission_review_delegated = wire.permission_review_delegated,
            .approval_revision = wire.approval_revision,
            .last_live_profile_run_id = wire.lastLiveProfileRunId(),
            .model_intent = model_intent,
            .reasoning_effort = reasoning_effort,
            .binding_epoch = wire.binding.epoch,
            .project_id = wire.project_id,
            .handoff = handoff,
            .creation_receipt = wire.creation_receipt,
            .started_by = wire.started_by,
            .workspace_id = wire.workspace_id,
            .workspace_epoch = wire.workspace_epoch,
            .workspace_root = workspace_root,
            .title = title,
            .title_redacted = wire.title_redacted,
            .title_by_user = wire.title_by_user,
            .archived = wire.archived,
            .pinned = wire.pinned,
            .runs = runs,
            .compacts = compacts,
            .next_run_generation = wire.next_run_generation,
            .compact_boundary = wire.compact_boundary,
            .ui_history = ui_history,
            .ui_history_count = wire.ui_history.len,
            .ui_history_next = wire.ui_history.len,
            .permission_grants = grants,
            .checkpoint = checkpoint,
            .checkpoint_anchor = checkpoint_anchor,
            .checkpoint_attempt = checkpoint_attempt,
            .shared = shared,
            .foreign_segments = segments,
        },
        .runtime = .{},
        .input_submissions = submissions,
        // MetaWork ended between the mark and the record: the deletion goes on
        // with the shared copy, which may be gone already.
        .deletion = if (resumes_deletion) .deleting else .idle,
        .shared_progress = if (resumes_deletion) .{ .deletion = .marked, .resumed = true, .title_unseen = true } else .{ .title_unseen = true, .archive_unasked = true },
    };
}

fn restoreCheckpointRecord(
    allocator: std.mem.Allocator,
    task_id: u64,
    wire: CheckpointWire,
    limits: Limits,
) RestoreError!checkpoint_record.Record {
    var digest: [checkpoint_store.digest_bytes]u8 = undefined;
    if (wire.blob.digest.len != digest.len * 2) return error.TaskStoreCorrupt;
    _ = std.fmt.hexToBytes(&digest, wire.blob.digest) catch return error.TaskStoreCorrupt;
    const canonical_digest = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &canonical_digest, wire.blob.digest))
        return error.TaskStoreCorrupt;
    if (wire.blob.byte_size == 0 or
        wire.session.logical_session_id.len == 0 or
        wire.session.logical_session_id.len > 4096 or
        wire.session.model.len == 0 or
        wire.session.model.len > limits.max_execution_model_bytes or
        wire.anchor.binding_epoch == 0 or
        wire.anchor.terminal.id == 0)
        return error.TaskStoreCorrupt;
    if (wire.context) |context| if (context.source_id.len == 0 or context.window_tokens == 0)
        return error.TaskStoreCorrupt;
    const logical_session_id = try allocator.dupe(u8, wire.session.logical_session_id);
    errdefer allocator.free(logical_session_id);
    const model = try allocator.dupe(u8, wire.session.model);
    errdefer allocator.free(model);
    const context: ?checkpoint_record.Context = if (wire.context) |value| .{
        .source_id = try allocator.dupe(u8, value.source_id),
        .used_tokens = value.used_tokens,
        .window_tokens = value.window_tokens,
    } else null;
    errdefer if (context) |value| allocator.free(value.source_id);
    const terminal: checkpoint_record.Terminal = if (std.mem.eql(
        u8,
        wire.anchor.terminal.kind,
        "run",
    ))
        .{ .run = wire.anchor.terminal.id }
    else if (std.mem.eql(u8, wire.anchor.terminal.kind, "compact"))
        .{ .compact = wire.anchor.terminal.id }
    else if (std.mem.eql(u8, wire.anchor.terminal.kind, "approval"))
        .{ .approval = wire.anchor.terminal.id }
    else
        return error.TaskStoreCorrupt;
    return .{
        .blob = .{
            .task_id = task_id,
            .generation = wire.blob.generation,
            .byte_size = wire.blob.byte_size,
            .digest = digest,
        },
        .session = .{
            .logical_session_id = logical_session_id,
            .last_run_id = wire.session.last_run_id,
            .last_compact_id = wire.session.last_compact_id,
            .model = model,
            .message_count = wire.session.message_count,
            .told = if (wire.session.told) |told| .{ .last_run_id = told.last_run_id, .last_compact_id = told.last_compact_id } else null,
        },
        .anchor = .{
            .terminal = terminal,
            .binding_epoch = wire.anchor.binding_epoch,
        },
        .context = context,
    };
}

fn restoreRun(projection: RestoreProjection, task_id: u64, wire: RunWire) RestoreError!task_state.RunRecord {
    if (wire.additional_inputs.len > agent.max_submitted_inputs) return error.TaskStoreCorrupt;
    const additional = try projection.allocator.alloc(?task_state.AdditionalInput, wire.additional_inputs.len);
    errdefer projection.allocator.free(additional);
    @memset(additional, null);
    var restored_additional: usize = 0;
    errdefer for (additional[0..restored_additional]) |entry| {
        projection.free(entry.?.text);
        freeRestoredQuotes(projection, entry.?.quotes);
        projection.release_bytes_fn(projection.context, task_state.additional_input_projection_bytes);
    };
    for (wire.additional_inputs, 0..) |record, index| {
        if (record.operation_id.len == 0 or record.operation_id.len > 64) return error.TaskStoreCorrupt;
        const input_state = parseEnum(task_state.AdditionalInputState, record.state) orelse return error.TaskStoreCorrupt;
        try projection.reserve_bytes_fn(projection.context, task_state.additional_input_projection_bytes);
        errdefer projection.release_bytes_fn(projection.context, task_state.additional_input_projection_bytes);
        const text = try projection.copy(record.text, projection.limits.max_user_message_bytes);
        errdefer projection.free(text);
        const quotes = try restoreQuotes(projection, record.quotes);
        errdefer freeRestoredQuotes(projection, quotes);
        var message: task_state.AdditionalInput = .{
            .id = record.id,
            .after_output_count = record.after_output_count,
            .operation_id_len = @intCast(record.operation_id.len),
            .text = text,
            .quotes = quotes,
            .redacted = record.redacted,
            .sequence = record.sequence,
            .adopted_turn = record.adopted_turn,
            .order = record.order,
            .state = if (input_state == .pending) .unknown else input_state,
            .transferred_to_run_id = record.transferred_to_run_id,
            .submission = if (record.submission) |metadata| try restoreSubmission(metadata) else null,
        };
        @memcpy(message.operation_id[0..message.operation_id_len], record.operation_id);
        additional[index] = message;
        restored_additional += 1;
    }
    const persisted_coverage = parseEnum(
        task_state.ConversationCoverage,
        wire.coverage,
    ) orelse return error.TaskStoreCorrupt;
    var input = try restoreRunInput(projection, wire.input);
    errdefer deinitRestoredRunInput(projection, &input);
    var assistant: task_state.TrackedText = .{};
    errdefer if (assistant.list.capacity != 0) projection.freeText(&assistant);
    try projection.appendText(
        &assistant,
        wire.assistant,
        projection.limits.max_assistant_message_bytes,
    );
    assistant.committed_len = assistant.list.items.len;
    const assistant_output_kind = if (wire.assistant_output_kind) |kind|
        parseEnum(task_state.AssistantOutputKind, kind) orelse return error.TaskStoreCorrupt
    else
        null;
    const assistant_output_start = if (wire.assistant_output_start) |start|
        std.math.cast(usize, start) orelse return error.TaskStoreCorrupt
    else
        null;
    if ((assistant_output_kind == null) != (assistant_output_start == null))
        return error.TaskStoreCorrupt;
    if (assistant_output_start) |start| {
        if (start > assistant.committed_len or
            !std.unicode.utf8ValidateSlice(assistant.list.items[0..start]))
            return error.TaskStoreCorrupt;
    }
    if (wire.commentary_ends.len > projection.limits.max_commentary_segments_per_run or
        !validCommentaryEnds(
            wire.assistant,
            wire.commentary_ends,
            assistant_output_start orelse assistant.committed_len,
        ))
        return error.TaskStoreCorrupt;
    const commentary_ends = try projection.allocator.alloc(
        u64,
        wire.commentary_ends.len,
    );
    errdefer projection.allocator.free(commentary_ends);
    @memcpy(commentary_ends[0..wire.commentary_ends.len], wire.commentary_ends);
    const interrupted = !persistedTerminalRunPhase(wire.phase);
    if (wire.diagnostic.len > projection.limits.max_terminal_diagnostic_bytes) return error.TaskStoreCorrupt;
    const diagnostic = try projection.alloc(wire.diagnostic.len);
    errdefer projection.free(diagnostic);
    @memcpy(diagnostic[0..wire.diagnostic.len], wire.diagnostic);
    if (wire.unfinished_tools.len > task_state.max_unfinished_tool_names) return error.TaskStoreCorrupt;
    const unfinished_tool_names = try projection.allocator.alloc([]u8, wire.unfinished_tools.len);
    var restored_names: usize = 0;
    errdefer {
        for (unfinished_tool_names[0..restored_names]) |name| projection.free(name);
        projection.allocator.free(unfinished_tool_names);
    }
    for (wire.unfinished_tools) |name| {
        if (name.value.len == 0) return error.TaskStoreCorrupt;
        unfinished_tool_names[restored_names] = try projection.copy(name.value, projection.limits.max_tool_field_bytes);
        restored_names += 1;
    }
    // A tool that never reported a result is no longer running, and nothing
    // shows it; its record stays apart for a recovery note (#720).
    var unfinished_count: usize = 0;
    for (wire.tools) |tool| unfinished_count += @intFromBool(std.mem.eql(u8, tool.state, "running"));
    const unfinished_tools = try projection.allocator.alloc(task_state.ToolView, unfinished_count);
    var restored_unfinished: usize = 0;
    errdefer {
        for (unfinished_tools[0..restored_unfinished]) |*tool| deinitRestoredTool(projection, tool);
        projection.allocator.free(unfinished_tools);
    }
    const tools = try projection.allocator.alloc(
        ?task_state.ToolView,
        wire.tools.len - unfinished_count,
    );
    errdefer projection.allocator.free(tools);
    @memset(tools, null);
    var restored_tools: usize = 0;
    errdefer for (tools[0..restored_tools]) |*entry| {
        const tool = &(entry.* orelse continue);
        deinitRestoredTool(projection, tool);
    };
    for (wire.tools) |tool| {
        if (std.mem.eql(u8, tool.state, "running")) {
            unfinished_tools[restored_unfinished] = try restoreTool(projection, tool);
            restored_unfinished += 1;
        } else {
            tools[restored_tools] = try restoreTool(projection, tool);
            restored_tools += 1;
        }
    }
    const file_change_count = if (wire.file_changes) |changes| changes.len else 0;
    if (file_change_count > projection.limits.max_file_changes_per_run) return error.TaskStoreCorrupt;
    const file_changes = try projection.allocator.alloc(
        ?task_state.FileChangeView,
        file_change_count,
    );
    errdefer projection.allocator.free(file_changes);
    @memset(file_changes, null);
    var restored_file_changes: usize = 0;
    errdefer for (file_changes[0..restored_file_changes]) |*entry| {
        const change = &(entry.* orelse continue);
        deinitRestoredFileChange(projection, change);
    };
    if ((wire.file_change_observation == null) != (wire.file_changes == null))
        return error.TaskStoreCorrupt;
    if (wire.file_changes) |changes| {
        for (changes) |change| {
            file_changes[restored_file_changes] = try restoreFileChange(
                projection,
                wire.generation,
                change,
            );
            restored_file_changes += 1;
        }
    }
    validateUpdatedOutputs(wire.updated_outputs) catch return error.TaskStoreCorrupt;
    const updated_outputs = try projection.allocator.dupe(UpdatedOutput, wire.updated_outputs);
    errdefer projection.allocator.free(updated_outputs);
    validateMediaJobs(wire.media_jobs) catch return error.TaskStoreCorrupt;
    var media_jobs: std.ArrayList(task_state.MediaJob) = try .initCapacity(projection.allocator, wire.media_jobs.len);
    errdefer media_jobs.deinit(projection.allocator);
    for (wire.media_jobs) |job| media_jobs.appendAssumeCapacity(job.toRecord() catch return error.TaskStoreCorrupt);
    var outputs = try restoreOutputs(projection, task_id, wire);
    errdefer deinitRestoredOutputs(projection, &outputs);
    const model_error_storage: ?*task_state.RunModelError = if (wire.model_error) |value| saved: {
        const detail = value.toRecord() catch return error.TaskStoreCorrupt;
        const storage = try projection.allocator.create(task_state.RunModelError);
        storage.* = detail;
        break :saved storage;
    } else null;
    errdefer if (model_error_storage) |storage| projection.allocator.destroy(storage);
    const phase: task_state.RunPhase = if (interrupted)
        .interrupted
    else
        parseEnum(task_state.RunPhase, wire.phase) orelse return error.TaskStoreCorrupt;
    const outcome: task_state.RunOutcome = if (interrupted)
        .interrupted
    else
        parseEnum(
            task_state.RunOutcome,
            wire.outcome orelse return error.TaskStoreCorrupt,
        ) orelse return error.TaskStoreCorrupt;
    const cause: ?task_state.RunCause = if (interrupted or wire.cause == null)
        null
    else
        parseEnum(task_state.RunCause, wire.cause.?) orelse return error.TaskStoreCorrupt;
    var thinking: std.ArrayList(task_state.ThinkingBlock) = .empty;
    errdefer {
        for (thinking.items) |*block| projection.freeText(&block.text);
        thinking.deinit(projection.allocator);
    }
    try thinking.ensureTotalCapacity(projection.allocator, wire.thinking.len);
    var thinking_capacity: usize = 0;
    for (wire.thinking) |saved| {
        const block = thinking.addOneAssumeCapacity();
        block.* = .{ .order = saved.order, .after_output_count = saved.after_output_count, .elapsed_ms = saved.elapsed_ms, .bytes = saved.bytes, .truncated = saved.truncated, .redacted = saved.redacted };
        try projection.appendText(&block.text, saved.text, saved.text.len);
        thinking_capacity += block.text.list.capacity;
        block.text.committed_len = block.text.list.items.len;
        block.redacted = block.redacted or !std.mem.eql(u8, saved.text, block.visible());
    }
    const execution_model = try projection.copy(
        wire.execution_model,
        projection.limits.max_execution_model_bytes,
    );
    errdefer projection.free(execution_model);
    const recovery_source_run_id = if (wire.recovery_source_run_id) |source| source: {
        if (source == 0 or source >= wire.id) return error.TaskStoreCorrupt;
        break :source source;
    } else null;
    const execution_loss: ?task_state.ExecutionLoss = if (wire.execution_loss) |value| loss: {
        if (!task_state.executionLossBelongsTo(outcome, cause)) return error.TaskStoreCorrupt;
        break :loss parseEnum(task_state.ExecutionLoss, value) orelse return error.TaskStoreCorrupt;
    } else null;
    // Only the saved fact says: no phase is read for it, and history from
    // before it was kept stays unknown, which offers no continue.
    const core_handoff: task_state.CoreHandoff = if (wire.core_received_input) |received|
        if (received) .handed else .not_handed
    else
        .unknown;
    return .{
        .id = wire.id,
        .coverage = if (persisted_coverage == .pending) .excluded else persisted_coverage,
        .conversation_position = wire.conversation_position,
        .superseded_by_run_id = wire.superseded_by_run_id,
        .recovery_source_run_id = recovery_source_run_id,
        .execution_loss = execution_loss,
        .shared_copy = parseEnum(shared_session.RunCopy, wire.shared_copy) orelse return error.TaskStoreCorrupt,
        .core_handoff = .init(core_handoff),
        .core_handoff_saved = true,
        .context_compacted = wire.context_compacted,
        .unfinished_tools = unfinished_tools,
        .unfinished_tool_names = unfinished_tool_names,
        .generation = wire.generation,
        .execution_generation = wire.execution_generation,
        .execution_protocol = parseEnum(task_state.Protocol, wire.execution_protocol) orelse
            return error.TaskStoreCorrupt,
        .execution_model = execution_model,
        .execution_model_owned = true,
        .permission_profile = parseEnum(
            task_state.PermissionProfile,
            wire.permission_profile,
        ) orelse return error.TaskStoreCorrupt,
        .permission_interaction = parseEnum(
            task_state.PermissionInteraction,
            wire.permission_interaction,
        ) orelse return error.TaskStoreCorrupt,
        .input = input,
        .submission = if (wire.submission) |metadata| try restoreSubmission(metadata) else null,
        .additional_inputs = additional,
        .assistant = assistant,
        .assistant_redacted = wire.assistant_redacted,
        .commentary_ends = commentary_ends,
        .commentary_count = wire.commentary_ends.len,
        .assistant_output_kind = assistant_output_kind,
        .assistant_output_start = assistant_output_start,
        .elapsed_ms = wire.elapsed_ms,
        .submitted_at_unix_ms = wire.submitted_at_unix_ms,
        .finished_at_unix_ms = wire.finished_at_unix_ms,
        .active_phase = .queued,
        .thinking = thinking,
        .thinking_capacity = thinking_capacity,
        .tools = tools,
        .file_change_observation = if (wire.file_change_observation) |value|
            if (interrupted)
                .incomplete
            else
                parseEnum(task_state.FileChangeObservation, value) orelse
                    return error.TaskStoreCorrupt
        else
            null,
        .file_changes = file_changes,
        .outputs = outputs,
        .updated_outputs = updated_outputs,
        .media_jobs = media_jobs,
        .file_changes_known_loss = interrupted or
            (wire.file_change_observation != null and
                std.mem.eql(u8, wire.file_change_observation.?, "incomplete")),
        .usage = usageFromWire(wire.usage),
        .terminal_publication = .init(.published),
        .terminal_payload = .{
            .exclude_on_product_terminal = false,
            .phase = phase,
            .outcome = outcome,
            .cause = cause,
            .session_disposition_at_completion = .reusable,
            .diagnostic_len = wire.diagnostic.len,
            .diagnostic_truncated = wire.diagnostic_truncated,
            .diagnostic_redacted = wire.diagnostic_redacted,
            .model_error = model_error_storage,
            .environment_fault = if (wire.environment_fault) |value|
                value.toRecord() catch return error.TaskStoreCorrupt
            else
                null,
        },
        .terminal_observed = true,
        .event_stream_finalized = true,
        .event_projection_failure = if (wire.event_projection_failure) |failure|
            parseEnum(task_state.EventProjectionFailure, failure) orelse
                return error.TaskStoreCorrupt
        else
            null,
        .terminal_diagnostic = diagnostic,
        .model_error_storage = model_error_storage,
        .next_activity_order = wire.next_activity_order,
    };
}

fn legacyCompletionSeenRunId(runs: []?task_state.RunRecord) u64 {
    var latest: ?*const task_state.RunRecord = null;
    for (runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (task_state.productTerminalFacts(run) == null) continue;
        if (latest == null or run.id > latest.?.id) latest = run;
    }
    const run = latest orelse return 0;
    return if (task_state.productTerminalFacts(run).?.outcome == .completed)
        run.id
    else
        0;
}

/// A stored identity is decoded strictly or the row is corrupt: only MetaWork
/// writes these names, so a shape that is not the one it mints is not something
/// to repair, round down or guess at. A row that simply has no identity is not
/// a corrupt row -- every attachment written before it existed is like that.
fn restoreAttachmentMedia(
    kind: task_state.AttachmentKind,
    wire: AttachmentMediaWire,
) RestoreError!task_state.AttachmentMedia {
    if (kind != .image) return error.TaskStoreCorrupt;
    return task_state.AttachmentMedia.decode(
        wire.original_name,
        wire.thumbnail_name,
        wire.thumbnail_size_bytes,
        wire.thumbnail_width,
        wire.thumbnail_height,
    ) catch error.TaskStoreCorrupt;
}

fn restoreRunInput(
    projection: RestoreProjection,
    wire: RunInputWire,
) RestoreError!task_state.RunInputRecord {
    if (std.mem.eql(u8, wire.kind, "retry")) return .retry;
    if (std.mem.eql(u8, wire.kind, "goal")) return .{ .goal = .{ .run_id = wire.goal_run_id orelse return error.TaskStoreCorrupt } };
    const quotes = try restoreQuotes(projection, wire.quotes);
    errdefer freeRestoredQuotes(projection, quotes);
    if (std.mem.eql(u8, wire.kind, "text")) return .{ .text = .{
        .value = try projection.copy(
            wire.text orelse return error.TaskStoreCorrupt,
            projection.limits.max_user_message_bytes,
        ),
        .quotes = quotes,
        .redacted = wire.redacted,
        .goal_open = wire.goal_open orelse false,
    } };
    if (std.mem.eql(u8, wire.kind, "multimodal")) {
        const wire_items = wire.attachments orelse return error.TaskStoreCorrupt;
        const items = try projection.allocator.alloc(
            task_state.AttachmentRecord,
            wire_items.len,
        );
        errdefer projection.allocator.free(items);
        var initialized: usize = 0;
        errdefer for (items[0..initialized]) |item| projection.free(item.display_name);
        for (wire_items, items) |wire_item, *item| {
            const kind = parseEnum(task_state.AttachmentKind, wire_item.kind) orelse
                return error.TaskStoreCorrupt;
            const format = if (wire_item.format) |value|
                parseEnum(task_state.AttachmentFormat, value) orelse
                    return error.TaskStoreCorrupt
            else
                null;
            if ((kind == .image) != (format != null)) return error.TaskStoreCorrupt;
            const media = if (wire_item.media) |wire_media|
                try restoreAttachmentMedia(kind, wire_media)
            else
                null;
            if (media != null and wire_item.original_name != null) return error.TaskStoreCorrupt;
            const original_name = if (wire_item.original_name) |name| task_state.decodeMediaName(name) catch return error.TaskStoreCorrupt else null;
            // Writing records a reference as true and leaves the field out
            // otherwise; false is not a form this store ever wrote.
            if (wire_item.referenced == false) return error.TaskStoreCorrupt;
            item.* = .{
                .kind = kind,
                .format = format,
                .display_name = try projection.copy(
                    wire_item.display_name,
                    projection.limits.max_tool_field_bytes,
                ),
                .size_bytes = wire_item.size_bytes,
                .redacted = wire_item.redacted,
                .media = media,
                .original_name = original_name,
                .referenced = wire_item.referenced orelse false,
            };
            initialized += 1;
        }
        const text = if (wire.text) |value|
            try projection.copy(value, projection.limits.max_user_message_bytes)
        else
            null;
        errdefer if (text) |value| projection.free(value);
        const skill = try restoreSelectedSkill(projection, wire);
        return .{ .multimodal = .{
            .text = text,
            .attachments = items,
            .skill = skill,
            .quotes = quotes,
            .redacted = wire.redacted,
            .goal_open = wire.goal_open orelse false,
        } };
    }
    if (!std.mem.eql(u8, wire.kind, "skill")) return error.TaskStoreCorrupt;
    const values_wire = wire.argument_values orelse return error.TaskStoreCorrupt;
    const values = try projection.allocator.alloc([]u8, values_wire.len);
    errdefer projection.allocator.free(values);
    var initialized: usize = 0;
    errdefer for (values[0..initialized]) |value| projection.free(value);
    for (values_wire, values) |value, *target| {
        target.* = try projection.copy(value, projection.limits.max_user_message_bytes);
        initialized += 1;
    }
    const skill_id = try projection.copy(
        wire.skill_id orelse return error.TaskStoreCorrupt,
        projection.limits.max_tool_field_bytes,
    );
    errdefer projection.free(skill_id);
    const catalog_revision = try projection.copy(
        wire.catalog_revision orelse return error.TaskStoreCorrupt,
        projection.limits.max_tool_field_bytes,
    );
    errdefer projection.free(catalog_revision);
    const invocation_name = try projection.copy(
        wire.invocation_name orelse return error.TaskStoreCorrupt,
        projection.limits.max_tool_field_bytes,
    );
    errdefer projection.free(invocation_name);
    const display_name = try projection.copy(
        wire.display_name orelse return error.TaskStoreCorrupt,
        projection.limits.max_tool_field_bytes,
    );
    errdefer projection.free(display_name);
    return .{ .skill = .{
        .skill_id = skill_id,
        .catalog_revision = catalog_revision,
        .invocation_name = invocation_name,
        .display_name = display_name,
        .argument_values = values,
        .quotes = quotes,
        .redacted = wire.redacted,
    } };
}

/// A Run's outputs from history, read strictly and never written back while
/// reading. Older history's two other shapes read through `legacy_outputs`:
/// a delivery with no kind or place reads with neither, and shows at the end
/// of the reply; a Host generation's marked reference reads as an output.
fn restoreOutputs(projection: RestoreProjection, task_id: u64, wire: RunWire) RestoreError!std.ArrayList(task_state.OutputRecord) {
    validateOutputs(wire.outputs) catch return error.TaskStoreCorrupt;
    var outputs: std.ArrayList(task_state.OutputRecord) = .empty;
    errdefer deinitRestoredOutputs(projection, &outputs);
    try outputs.ensureTotalCapacityPrecise(projection.allocator, wire.outputs.len);
    for (wire.outputs) |output| {
        const locator = try projection.copy(output.locator, agent.OutputReceipt.max_path_bytes);
        errdefer projection.free(locator);
        const from = if (output.renamed) |renamed| try projection.copy(renamed.from, agent.OutputReceipt.max_path_bytes) else null;
        outputs.appendAssumeCapacity(.{
            .id = outputIdentity(16, output.id) catch unreachable,
            .locator = locator,
            .kind = if (output.kind) |kind| parseEnum(task_state.OutputKind, kind).? else null,
            .anchor = output.anchor,
            .digest = if (output.sha256) |digest| .{ .size_bytes = output.size_bytes.?, .sha256 = outputIdentity(32, digest) catch unreachable } else null,
            .redacted = output.redacted or !std.mem.eql(u8, locator, output.locator),
            .renamed = if (output.renamed) |renamed| .{ .from = from.?, .run_id = renamed.run_id, .redacted = !std.mem.eql(u8, from.?, renamed.from) } else null,
        });
    }
    try legacy_outputs.appendGenerated(projection, task_id, wire, &outputs);
    return outputs;
}

fn deinitRestoredOutputs(projection: RestoreProjection, outputs: *std.ArrayList(task_state.OutputRecord)) void {
    for (outputs.items) |output| {
        projection.free(output.locator);
        if (output.renamed) |renamed| projection.free(renamed.from);
    }
    outputs.deinit(projection.allocator);
}

fn restoreTool(projection: RestoreProjection, wire: ToolWire) RestoreError!task_state.ToolView {
    const id = try projection.copy(wire.id, projection.limits.max_tool_field_bytes);
    errdefer projection.free(id);
    const name = try projection.copy(wire.name, projection.limits.max_tool_field_bytes);
    errdefer projection.free(name);
    const mcp_tool_name = if (wire.mcp_tool_name) |value| try projection.copy(value, task_state.max_mcp_tool_name_bytes) else null;
    errdefer if (mcp_tool_name) |value| projection.free(value);
    const input = try projection.copy(wire.input, projection.limits.max_tool_field_bytes);
    errdefer projection.free(input);
    const progress = try projection.copy(wire.progress, projection.limits.max_tool_field_bytes);
    errdefer projection.free(progress);
    const content = try projection.copy(wire.content, projection.limits.max_tool_field_bytes);
    errdefer projection.free(content);
    const state = parseEnum(task_state.ToolState, wire.state) orelse
        return error.TaskStoreCorrupt;
    const file_refs = try projection.allocator.alloc(
        ?task_state.FileReferenceView,
        if (wire.file_refs) |references| references.len else 0,
    );
    errdefer {
        for (file_refs) |*entry|
            if (entry.*) |*reference| deinitRestoredFileReference(projection, reference);
        projection.allocator.free(file_refs);
    }
    @memset(file_refs, null);
    if (wire.file_refs) |references| {
        if (references.len > projection.limits.max_file_refs_per_tool)
            return error.TaskStoreCorrupt;
        for (references, 0..) |reference, index|
            file_refs[index] = try restoreFileReference(projection, reference);
    }
    var redacted = wire.redacted or !std.mem.eql(u8, id, wire.id) or !std.mem.eql(u8, name, wire.name);
    if (mcp_tool_name) |value| redacted = redacted or !std.mem.eql(u8, value, wire.mcp_tool_name.?);
    if (wire.file_refs) |refs| for (refs, 0..) |reference, index| {
        inline for (.{ "id", "title", "display_path", "kind", "locator" }) |field|
            redacted = redacted or !std.mem.eql(u8, @field(file_refs[index].?, field), @field(reference, field));
    };
    return .{
        .route_digest = [_]u8{0} ** task_state.tool_route_digest_bytes,
        .id = id,
        .order = wire.order,
        .after_output_count = wire.after_output_count,
        .name = name,
        .mcp_tool_name = mcp_tool_name,
        .input = input,
        .progress = progress,
        .content = content,
        .file_refs = file_refs,
        .state = state,
        .is_error = wire.is_error,
        .elapsed_ms = wire.elapsed_ms,
        .input_truncated = wire.input_truncated,
        .progress_truncated = wire.progress_truncated,
        .content_truncated = wire.content_truncated,
        .redacted = redacted,
    };
}

fn restoreFileReference(
    projection: RestoreProjection,
    wire: FileReferenceWire,
) RestoreError!task_state.FileReferenceView {
    const locator_kind = parseEnum(task_state.FileReferenceLocatorKind, wire.locator_kind) orelse
        return error.TaskStoreCorrupt;
    // A Host generation's marker, read from older history, made the file an
    // output of the Run (`restoreOutputs`); the reference itself is ordinary.
    var reference = task_state.FileReferenceView{
        .id = undefined,
        .title = undefined,
        .display_path = undefined,
        .kind = undefined,
        .locator_kind = locator_kind,
        .locator = undefined,
        .range = if (wire.range) |range| .{
            .start = .{ .line = range.start.line, .column = range.start.column },
            .end = .{ .line = range.end.line, .column = range.end.column },
        } else null,
    };
    reference.id = try projection.copy(wire.id, projection.limits.max_file_ref_field_bytes);
    errdefer projection.free(reference.id);
    reference.title = try projection.copy(wire.title, projection.limits.max_file_ref_field_bytes);
    errdefer projection.free(reference.title);
    reference.display_path = try projection.copy(wire.display_path, projection.limits.max_file_ref_field_bytes);
    errdefer projection.free(reference.display_path);
    reference.kind = try projection.copy(wire.kind, projection.limits.max_file_ref_field_bytes);
    errdefer projection.free(reference.kind);
    reference.locator = try projection.copy(wire.locator, projection.limits.max_file_ref_field_bytes);
    return reference;
}

fn restoreFileChange(
    projection: RestoreProjection,
    run_generation: u64,
    wire: FileChangeWire,
) RestoreError!task_state.FileChangeView {
    const id = try projection.copy(wire.id, projection.limits.max_file_change_field_bytes);
    errdefer projection.free(id);
    const display_path = try projection.copy(
        wire.display_path,
        projection.limits.max_file_change_field_bytes,
    );
    errdefer projection.free(display_path);
    const from_display_path = if (wire.from_display_path) |path|
        try projection.copy(path, projection.limits.max_file_change_field_bytes)
    else
        null;
    errdefer if (from_display_path) |path| projection.free(path);
    const artifact: ?task_state.FileChangeArtifact = if (wire.artifact) |value| artifact: {
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        if (value.digest.len != digest.len * 2 or value.byte_size == 0 or
            value.run_generation != run_generation or value.change_order != wire.order)
            return error.TaskStoreCorrupt;
        _ = std.fmt.hexToBytes(&digest, value.digest) catch return error.TaskStoreCorrupt;
        const canonical = std.fmt.bytesToHex(digest, .lower);
        if (!std.mem.eql(u8, &canonical, value.digest)) return error.TaskStoreCorrupt;
        break :artifact .{
            .run_generation = value.run_generation,
            .change_order = value.change_order,
            .digest = digest,
            .byte_size = value.byte_size,
        };
    } else null;
    return .{
        .route_digest = [_]u8{0} ** task_state.file_change_route_digest_bytes,
        .id = id,
        .order = wire.order,
        .kind = parseEnum(task_state.FileChangeKind, wire.kind) orelse
            return error.TaskStoreCorrupt,
        .status = parseEnum(task_state.FileChangeStatus, wire.status) orelse
            return error.TaskStoreCorrupt,
        .display_path = display_path,
        .from_display_path = from_display_path,
        .before_bytes = wire.before_bytes,
        .after_bytes = wire.after_bytes,
        .artifact = artifact,
        .diff_complete = wire.diff_complete,
        .redacted = wire.redacted,
    };
}

fn restoreCompact(
    projection: RestoreProjection,
    wire: CompactWire,
) RestoreError!task_state.CompactRecord {
    const persisted_coverage = parseEnum(
        task_state.ConversationCoverage,
        wire.coverage,
    ) orelse return error.TaskStoreCorrupt;
    const interrupted = !persistedTerminalCompactPhase(wire.phase);
    if (wire.diagnostic.len > projection.limits.max_terminal_diagnostic_bytes) return error.TaskStoreCorrupt;
    const diagnostic = try projection.alloc(wire.diagnostic.len);
    errdefer projection.free(diagnostic);
    @memcpy(diagnostic[0..wire.diagnostic.len], wire.diagnostic);
    return .{
        .id = wire.id,
        .coverage = if (persisted_coverage == .pending) .excluded else persisted_coverage,
        .after_run_id = wire.after_run_id,
        .terminal_publication = .init(.published),
        .terminal_payload = .{
            .exclude_on_product_terminal = false,
            .phase = if (interrupted)
                .interrupted
            else
                parseEnum(task_state.CompactPhase, wire.phase) orelse
                    return error.TaskStoreCorrupt,
            .cause = if (interrupted or wire.cause == null)
                null
            else
                parseEnum(task_state.CompactCause, wire.cause.?) orelse
                    return error.TaskStoreCorrupt,
            .before_context_tokens = wire.before_context_tokens,
            .after_context_tokens = wire.after_context_tokens,
            .usage = usageFromWire(wire.usage),
            .session_disposition_at_completion = .reusable,
            .diagnostic_len = wire.diagnostic.len,
            .diagnostic_truncated = wire.diagnostic_truncated,
            .diagnostic_redacted = wire.diagnostic_redacted,
        },
        .terminal_observed = true,
        .terminal_diagnostic = diagnostic,
    };
}

fn restorePermissionGrant(allocator: std.mem.Allocator, wire: PermissionGrantWire) (std.mem.Allocator.Error || error{Invalid})!task_state.PermissionGrant {
    try validatePermissionGrant(wire);
    var grant: task_state.PermissionGrant = .{
        .id = wire.id,
        .effect = parseEnum(task_state.PermissionGrant.Effect, wire.effect).?,
        .kind = parseEnum(task_state.PermissionGrant.Kind, wire.kind).?,
        .tool_namespace = parseEnum(agent.PermissionToolNamespace, wire.tool_namespace).?,
        .key = undefined,
        .place = if (wire.place) |place| parseEnum(task_state.PermissionGrant.Place, place).? else null,
        .access = if (wire.access) |access| parseEnum(task_state.PermissionGrant.Access, access).? else null,
        .run_id = wire.run_id,
        .request_id = wire.request_id,
    };
    @memcpy(grant.tool_name[0..wire.tool_name.len], wire.tool_name);
    grant.tool_name_len = wire.tool_name.len;
    @memcpy(grant.tool_binding[0..wire.tool_binding.len], wire.tool_binding);
    grant.tool_binding_len = wire.tool_binding.len;
    grant.key = try allocator.dupe(u8, wire.key);
    return grant;
}

fn validatePermissionGrant(wire: PermissionGrantWire) error{Invalid}!void {
    if (wire.schema != permission_grant_schema or wire.id == 0 or wire.run_id == 0 or wire.request_id == 0)
        return error.Invalid;
    _ = parseEnum(task_state.PermissionGrant.Effect, wire.effect) orelse return error.Invalid;
    const kind = parseEnum(task_state.PermissionGrant.Kind, wire.kind) orelse return error.Invalid;
    _ = parseEnum(agent.PermissionToolNamespace, wire.tool_namespace) orelse return error.Invalid;
    const storable = task_state.PermissionGrant.storableText;
    if (!storable(wire.tool_name, task_state.permission_summary_field_capacity, false) or
        !storable(wire.tool_binding, task_state.permission_summary_field_capacity, true) or
        !storable(wire.key, task_state.permission_grant_key_capacity, false))
        return error.Invalid;
    const place = if (wire.place) |value| parseEnum(task_state.PermissionGrant.Place, value) orelse return error.Invalid else null;
    const access = if (wire.access) |value| parseEnum(task_state.PermissionGrant.Access, value) orelse return error.Invalid else null;
    if ((kind == .sensitive_read) != (place != null) or (kind == .sensitive_read) != (access != null)) return error.Invalid;
    switch (kind) {
        // Core's canonical arguments digest: SHA-256 in lowercase hex. A
        // credential scan may have masked part of it (`*` or `?`); such a
        // grant stays valid history and simply never matches again.
        .exact_call => {
            if (wire.key.len != 64) return error.Invalid;
            for (wire.key) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f') and byte != '*' and byte != '?') return error.Invalid;
        },
        .file_target, .sensitive_read => {},
        // A host as MetaWork reads it from a URL: lower case, no port, no
        // trailing dot. A credential scan's mask keeps it valid history that
        // never matches again.
        .domain => {
            if (wire.key.len > agent.permission_facts.max_host_bytes) return error.Invalid;
            for (wire.key) |byte| if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '.' or byte == '-' or byte == '_' or
                byte == '[' or byte == ']' or byte == ':' or byte == '*' or byte == '?')) return error.Invalid;
        },
    }
}

fn restoreUiRecord(wire: UiRecordWire) task_state.UiRecord {
    var result: task_state.UiRecord = .{
        .request_id = wire.request_id,
        .run_id = wire.run_id,
        .order = wire.order,
        .kind = parseEnum(task_state.UiRecordKind, wire.kind) orelse unreachable,
        .after_output_count = wire.after_output_count,
        .state = parseEnum(task_state.UiRecordState, wire.state) orelse unreachable,
        .item_count = wire.item_count,
        .detail_truncated = wire.detail_truncated,
        .redacted = wire.redacted,
        .tool_order = wire.tool_order,
    };
    result.review_authority = wire.review_authority;
    result.grant_id = wire.grant_id;
    result.policy_basis = if (wire.policy_basis) |basis| parseEnum(task_state.UiRecord.PolicyBasis, basis).? else null;
    if (wire.answered_by) |source| {
        result.answered_by = if (std.mem.eql(u8, source, "reviewer")) .reviewer else if (std.mem.eql(u8, source, "policy")) .policy else .user;
    } else if (result.state != .cancelled and result.state != .unanswered and result.state != .skipped_for_input) {
        // Previously supported history could only contain user answers.
        // A cancelled, unanswered or skipped request names no one: nobody
        // answered.
        result.answered_by = .user;
    }
    if (wire.review) |review| {
        var audit = task_state.UiRecord.Review{
            .outcome = parseEnum(task_state.UiRecord.ReviewOutcome, review.outcome).?,
            .cause = if (review.cause) |cause| parseEnum(task_state.UiRecord.ReviewCause, cause).? else null,
            .duration_ms = review.duration_ms,
            .usage = if (review.usage) |usage| .{
                .input_tokens = usage.input_tokens,
                .output_tokens = usage.output_tokens,
                .cache_read_input_tokens = usage.cache_read_input_tokens,
                .cache_creation_input_tokens = usage.cache_creation_input_tokens,
            } else null,
        };
        if (review.reason) |reason| {
            @memcpy(audit.reason[0..reason.len], reason);
            audit.reason_len = reason.len;
        }
        result.review = audit;
    }
    if (wire.review_reason) |reason| {
        @memcpy(result.review_reason[0..reason.len], reason);
        result.review_reason_len = reason.len;
    }
    @memcpy(result.agent_request_id[0..wire.agent_request_id.len], wire.agent_request_id);
    result.agent_request_id_len = wire.agent_request_id.len;
    if (wire.permission) |permission| {
        var summary = task_state.PermissionSummary{
            .decision = parseEnum(agent.PermissionDecision, permission.decision) orelse unreachable,
            .source = parseEnum(agent.PermissionDecisionSource, permission.source) orelse unreachable,
            .policy_generation = permission.policy_generation,
            .used_session_rule = permission.used_session_rule,
            .callback_outcome = if (permission.callback_outcome) |outcome|
                parseEnum(agent.PermissionCallbackOutcome, outcome) orelse unreachable
            else
                null,
            .tool_namespace = parseEnum(agent.PermissionToolNamespace, permission.tool_namespace) orelse unreachable,
        };
        @memcpy(summary.request_id[0..permission.request_id.len], permission.request_id);
        summary.request_id_len = permission.request_id.len;
        @memcpy(summary.matched_rule_id[0..permission.matched_rule_id.len], permission.matched_rule_id);
        summary.matched_rule_id_len = permission.matched_rule_id.len;
        @memcpy(summary.tool_name[0..permission.tool_name.len], permission.tool_name);
        summary.tool_name_len = permission.tool_name.len;
        @memcpy(summary.tool_binding[0..permission.tool_binding.len], permission.tool_binding);
        summary.tool_binding_len = permission.tool_binding.len;
        @memcpy(
            summary.canonical_arguments_digest[0..permission.canonical_arguments_digest.len],
            permission.canonical_arguments_digest,
        );
        summary.canonical_arguments_digest_len = permission.canonical_arguments_digest.len;
        result.permission = summary;
    }
    @memcpy(result.detail[0..wire.detail.len], wire.detail);
    result.detail_len = wire.detail.len;
    return result;
}

fn usageFromWire(usage: UsageWire) task_state.UsageView {
    return .{
        .input_tokens = usage.input_tokens,
        .output_tokens = usage.output_tokens,
        .cache_read_input_tokens = usage.cache_read_input_tokens,
        .cache_creation_input_tokens = usage.cache_creation_input_tokens,
    };
}

pub fn parseEnum(comptime T: type, value: []const u8) ?T {
    return std.meta.stringToEnum(T, value);
}

pub fn persistedTerminalRunPhase(value: []const u8) bool {
    const phase = parseEnum(task_state.RunPhase, value) orelse return false;
    return task_state.isTerminalPhase(phase);
}

fn persistedTerminalCompactPhase(value: []const u8) bool {
    const phase = parseEnum(task_state.CompactPhase, value) orelse return false;
    return task_state.isTerminalCompactPhase(phase);
}

fn deinitRestoredFileReference(
    projection: RestoreProjection,
    reference: *task_state.FileReferenceView,
) void {
    projection.free(reference.id);
    projection.free(reference.title);
    projection.free(reference.display_path);
    projection.free(reference.kind);
    projection.free(reference.locator);
    reference.* = undefined;
}

fn deinitRestoredFileChange(
    projection: RestoreProjection,
    change: *task_state.FileChangeView,
) void {
    projection.free(change.id);
    projection.free(change.display_path);
    if (change.from_display_path) |path| projection.free(path);
    change.* = undefined;
}

fn deinitRestoredTool(projection: RestoreProjection, tool: *task_state.ToolView) void {
    projection.free(tool.id);
    projection.free(tool.name);
    if (tool.mcp_tool_name) |name| projection.free(name);
    projection.free(tool.input);
    projection.free(tool.progress);
    projection.free(tool.content);
    if (tool.file_refs) |references| {
        for (references) |*entry|
            if (entry.*) |*reference| deinitRestoredFileReference(projection, reference);
        projection.allocator.free(references);
    }
    tool.* = undefined;
}

/// A multimodal row names its Skill with the four identity fields a Skill row
/// uses (#201): all four or none. Rows written before then carry none.
fn restoreSelectedSkill(
    projection: RestoreProjection,
    wire: RunInputWire,
) RestoreError!?task_state.SelectedSkillRecord {
    const skill_id_wire = wire.skill_id orelse {
        if (wire.catalog_revision != null or wire.invocation_name != null or wire.display_name != null)
            return error.TaskStoreCorrupt;
        return null;
    };
    const skill_id = try projection.copy(skill_id_wire, projection.limits.max_tool_field_bytes);
    errdefer projection.free(skill_id);
    const catalog_revision = try projection.copy(
        wire.catalog_revision orelse return error.TaskStoreCorrupt,
        projection.limits.max_tool_field_bytes,
    );
    errdefer projection.free(catalog_revision);
    const invocation_name = try projection.copy(
        wire.invocation_name orelse return error.TaskStoreCorrupt,
        projection.limits.max_tool_field_bytes,
    );
    errdefer projection.free(invocation_name);
    const display_name = try projection.copy(
        wire.display_name orelse return error.TaskStoreCorrupt,
        projection.limits.max_tool_field_bytes,
    );
    return .{
        .skill_id = skill_id,
        .catalog_revision = catalog_revision,
        .invocation_name = invocation_name,
        .display_name = display_name,
    };
}

fn deinitRestoredRunInput(
    projection: RestoreProjection,
    input: *task_state.RunInputRecord,
) void {
    freeRestoredQuotes(projection, input.quoted());
    switch (input.*) {
        .retry, .goal => {},
        .text => |text| projection.free(text.value),
        .multimodal => |multimodal| {
            if (multimodal.text) |text| projection.free(text);
            for (multimodal.attachments) |item| projection.free(item.display_name);
            projection.allocator.free(multimodal.attachments);
            if (multimodal.skill) |skill| {
                projection.free(skill.skill_id);
                projection.free(skill.catalog_revision);
                projection.free(skill.invocation_name);
                projection.free(skill.display_name);
            }
        },
        .skill => |skill| {
            projection.free(skill.skill_id);
            projection.free(skill.catalog_revision);
            projection.free(skill.invocation_name);
            projection.free(skill.display_name);
            for (skill.argument_values) |value| projection.free(value);
            projection.allocator.free(skill.argument_values);
        },
    }
    input.* = undefined;
}

fn deinitRestoredRun(projection: RestoreProjection, run: *task_state.RunRecord) void {
    std.debug.assert(run.execution == null);
    for (run.unfinished_tools) |*tool| deinitRestoredTool(projection, tool);
    projection.allocator.free(run.unfinished_tools);
    for (run.unfinished_tool_names) |name| projection.free(name);
    projection.allocator.free(run.unfinished_tool_names);
    for (run.tools) |*entry| {
        const tool = &(entry.* orelse continue);
        deinitRestoredTool(projection, tool);
    }
    projection.allocator.free(run.tools);
    for (run.thinking.items) |*block| projection.freeText(&block.text);
    run.thinking.deinit(projection.allocator);
    for (run.file_changes) |*entry| {
        const change = &(entry.* orelse continue);
        deinitRestoredFileChange(projection, change);
    }
    projection.allocator.free(run.file_changes);
    deinitRestoredOutputs(projection, &run.outputs);
    projection.allocator.free(run.updated_outputs);
    run.media_jobs.deinit(projection.allocator);
    projection.allocator.free(run.commentary_ends);
    deinitRestoredRunInput(projection, &run.input);
    for (run.additional_inputs) |entry| if (entry) |record| {
        projection.free(record.text);
        freeRestoredQuotes(projection, record.quotes);
        projection.release_bytes_fn(projection.context, task_state.additional_input_projection_bytes);
    };
    projection.allocator.free(run.additional_inputs);
    if (run.assistant.list.capacity != 0) projection.freeText(&run.assistant);
    if (run.execution_model_owned)
        projection.free(@constCast(run.execution_model));
    projection.free(run.terminal_diagnostic);
    if (run.model_error_storage) |storage| {
        std.crypto.secureZero(u8, std.mem.asBytes(storage));
        projection.allocator.destroy(storage);
    }
    run.* = undefined;
}

fn deinitRestoredCompact(
    projection: RestoreProjection,
    compact: *task_state.CompactRecord,
) void {
    projection.free(compact.terminal_diagnostic);
    compact.* = undefined;
}

// std.json also accepts byte arrays for slices. The new authorization setting
// must be a JSON string, never a coercion from an array or numeric token.
const ApprovalModeText = struct {
    value: []const u8,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ApprovalModeText {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .value = try std.json.innerParse([]const u8, allocator, source, options) };
    }

    pub fn jsonStringify(self: ApprovalModeText, writer: anytype) !void {
        try writer.write(self.value);
    }
};

const MetaWire = struct {
    default_permission_profile: []const u8,
    default_approval_mode: ?ApprovalModeText = null,
    next_workspace_id: u64,
    next_workspace_recent_order: u64,
    next_task_id: u64,
    next_task_recent_order: u64,
};

/// The history a data directory starts with: no Workspace or Task, and new
/// Tasks in the first-install mode, written out. A history without a mode was
/// written before the mode was kept and reads as the mode its profile implies
/// (`recoveredDefaults`), so an upgrade keeps what it held.
pub fn newHistory(owned_task_floor: u64) StateWire {
    const mode = task_state.ApprovalMode.first_install;
    return .{
        .default_permission_profile = @tagName(mode.profile()),
        .default_approval_mode = @tagName(mode),
        .next_workspace_id = 1,
        .next_workspace_recent_order = 1,
        .next_task_id = 1,
        .next_task_recent_order = 1,
        .owned_task_floor = owned_task_floor,
        .workspaces = &.{},
        .tasks = &.{},
    };
}

test "a new history starts new Tasks in the first-install mode" {
    const fresh = newHistory(7);
    try std.testing.expectEqualStrings("auto_review", fresh.default_approval_mode.?);
    try std.testing.expectEqualStrings("approval_required", fresh.default_permission_profile);
    try std.testing.expectEqual(@as(u64, 7), fresh.owned_task_floor);
    const defaults = recoveredDefaults(fresh);
    try std.testing.expectEqual(task_state.ApprovalMode.auto_review, defaults.mode);
    try std.testing.expect(!defaults.degraded);
}

/// Preferences follow Runtime recovery policy, independently of Task facts.
pub fn recoveredDefaults(state: StateWire) struct { mode: task_state.ApprovalMode, degraded: bool } {
    var degraded = false;
    const profile = parseEnum(task_state.PermissionProfile, state.default_permission_profile) orelse profile: {
        degraded = true;
        break :profile task_state.PermissionProfile.approval_required;
    };
    const mode = if (state.default_approval_mode) |value|
        parseEnum(task_state.ApprovalMode, value) orelse mode: {
            degraded = true;
            break :mode task_state.ApprovalMode.fromFacts(profile, false);
        }
    else
        task_state.ApprovalMode.fromFacts(profile, false);
    return .{ .mode = mode, .degraded = degraded };
}

/// Only import normalizes retired metadata; ordinary SQL candidates stay strict.
pub fn normalizeRecoveredDefaults(state: *StateWire) bool {
    const defaults = recoveredDefaults(state.*);
    state.default_permission_profile = @tagName(defaults.mode.profile());
    if (state.default_approval_mode != null or defaults.degraded)
        state.default_approval_mode = @tagName(defaults.mode);
    return defaults.degraded;
}

test "approval mode metadata only accepts JSON strings" {
    for ([_][]const u8{ "0", "\"0\"", "[97,117,116,111,95,114,101,118,105,101,119]" }) |invalid| {
        const json = try std.fmt.allocPrint(std.testing.allocator, "{{\"default_permission_profile\":\"approval_required\",\"default_approval_mode\":{s},\"next_workspace_id\":1,\"next_workspace_recent_order\":1,\"next_task_id\":1,\"next_task_recent_order\":1}}", .{invalid});
        defer std.testing.allocator.free(json);
        if (std.json.parseFromSlice(MetaWire, std.testing.allocator, json, .{})) |parsed_value| {
            var parsed = parsed_value;
            defer parsed.deinit();
            try std.testing.expect(parseEnum(task_state.ApprovalMode, parsed.value.default_approval_mode.?.value) == null);
        } else |err| {
            try std.testing.expectEqual(error.UnexpectedToken, err);
        }
    }
    var valid = try std.json.parseFromSlice(ApprovalModeText, std.testing.allocator, "\"auto_review\"", .{});
    defer valid.deinit();
    try std.testing.expectEqualStrings("auto_review", valid.value.value);
}

/// What is wrong with `state`, or null. Running out of memory while checking
/// says nothing about it.
pub fn validateCandidate(allocator: std.mem.Allocator, state: *const StateWire, limits: Limits) std.mem.Allocator.Error!?ValidationFailure {
    for (state.tasks) |task| {
        validateTask(allocator, task, limits) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{
            .scope = .task,
            .entity_id = task.id,
            .code = .invalid_task_record,
        };
    }
    validate(allocator, state, limits) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{
        .scope = .state,
        .entity_id = 0,
        .code = .invalid_workbench_state,
    };
    return null;
}

/// Diagnostic work is only needed after a rejected prepare, not twice on saves.
pub fn diagnoseCandidate(allocator: std.mem.Allocator, state: *const StateWire, limits: Limits) ?ValidationFailure {
    if (validateCandidate(allocator, state, limits) catch return null) |failure| return failure;
    for (state.tasks) |task| validateRestorableTask(allocator, task, limits) catch |err| {
        if (err == error.OutOfMemory) return null;
        return .{ .scope = .task, .entity_id = task.id, .code = .invalid_task_record };
    };
    return null;
}

pub fn encodeAlloc(allocator: std.mem.Allocator, state: StateWire, preserved: PreservedFrames, limits: Limits) (Error || std.mem.Allocator.Error)![]u8 {
    if (try validateCandidate(allocator, &state, limits) != null) return error.TaskStoreEncodeFailed;
    for (state.tasks) |task| validateActivityIdentities(allocator, task) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.TaskStoreEncodeFailed,
    };
    if (state.failures.len > max_failure_records) return error.TaskStoreTooLarge;
    var capacity: usize = 64 * 1024;
    while (true) {
        const output = try allocator.alloc(u8, capacity);
        const encoded = encodeUncheckedImpl(output, state, preserved) catch |err| {
            std.crypto.secureZero(u8, output);
            allocator.free(output);
            if (err == error.TaskStoreTooLarge or capacity == max_snapshot_bytes) return err;
            capacity = @min(capacity * 2, max_snapshot_bytes);
            continue;
        };
        defer {
            std.crypto.secureZero(u8, output);
            allocator.free(output);
        }
        return allocator.dupe(u8, encoded);
    }
}

pub fn encode(output: []u8, state: StateWire, limits: Limits) Error![]const u8 {
    return encodePreserving(output, state, .{}, limits);
}

pub fn encodePreserving(
    output: []u8,
    state: StateWire,
    preserved: PreservedFrames,
    limits: Limits,
) Error![]const u8 {
    if ((validateCandidate(std.heap.page_allocator, &state, limits) catch return error.TaskStoreEncodeFailed) != null)
        return error.TaskStoreEncodeFailed;
    return encodeUncheckedImpl(output, state, preserved);
}

fn encodeUncheckedImpl(output: []u8, state: StateWire, preserved: PreservedFrames) Error![]const u8 {
    if (output.len == 0) return error.TaskStoreEncodeFailed;
    var offset: usize = 0;
    appendRecord(output, &offset, record_meta, 0, 0, MetaWire{
        .default_permission_profile = state.default_permission_profile,
        .default_approval_mode = if (state.default_approval_mode) |mode| .{ .value = mode } else null,
        .next_workspace_id = state.next_workspace_id,
        .next_workspace_recent_order = state.next_workspace_recent_order,
        .next_task_id = state.next_task_id,
        .next_task_recent_order = state.next_task_recent_order,
    }) catch |err| return err;
    for (state.workspaces) |workspace|
        appendRecord(output, &offset, record_workspace, workspace.id, workspace.recent_order, LegacyWorkspaceWire{
            .id = workspace.id,
            .epoch = workspace.epoch,
            .kind = workspace.kind,
            .canonical_root = workspace.canonical_root,
            .display_name = workspace.display_name,
            .visible = workspace.visible,
            .recent_order = workspace.recent_order,
            .project_removed = !workspace.project_entry,
        }) catch |err|
            return err;
    for (preserved.retained) |record| if (record.kind == .workspace)
        try appendRawRecord(output, &offset, record_workspace, record.id, record.order, record.payload);
    for (state.tasks) |task| {
        if (findReadOnlyPayload(preserved.read_only_tasks, task.id)) |original| {
            try appendRawRecord(output, &offset, record_task, original.task_id, original.recent_order, original.payload);
            continue;
        }
        var current = task;
        current.last_live_profile_run_id = task.lastLiveProfileRunId();
        appendRecord(output, &offset, record_task, task.id, task.recent_order, current) catch |err|
            return err;
    }
    for (preserved.retained) |record| if (record.kind == .task)
        try appendRawRecord(output, &offset, record_task, record.id, record.order, record.payload);
    if (state.failures.len > max_failure_records) return error.TaskStoreTooLarge;
    for (state.failures) |failure| {
        if (failure.task_id == 0 or failure.recent_order == 0 or
            !validText(failure.reason, max_failure_reason_bytes, false))
            return error.TaskStoreEncodeFailed;
        appendRecord(output, &offset, record_task_failure, failure.task_id, failure.recent_order, failure) catch |err|
            return err;
    }
    if (offset > max_snapshot_bytes) return error.TaskStoreTooLarge;
    return output[0..offset];
}

pub fn decode(
    allocator: std.mem.Allocator,
    input: []const u8,
    limits: Limits,
) RecoveryError!RecoveredState {
    var recovered = decodeRecovering(allocator, input, limits) catch |err| return err;
    if (recovered.degraded or recovered.dropped_workspaces != 0 or recovered.dropped_tasks != 0) {
        recovered.deinit();
        return error.TaskStoreCorrupt;
    }
    errdefer recovered.deinit();
    if (try validateCandidate(allocator, &recovered.value, limits) != null) return error.TaskStoreCorrupt;
    return recovered;
}

pub const testing = if (builtin.is_test) struct {
    // Actual owner enums, not a second list of accepted string spellings.
    // SQL fixtures exercise each value in a Product-valid aggregate.
    pub const relational_enums = .{
        .{ "tasks", "protocol", task_state.Protocol },
        .{ "tasks", "permission_profile", task_state.PermissionProfile },
        .{ "tasks", "permission_interaction", task_state.PermissionInteraction },
        .{ "history_state", "default_approval_mode", task_state.ApprovalMode },
        .{ "tasks", "checkpoint_anchor", task_state.CheckpointAnchor },
        .{ "tasks", "checkpoint_attempt", task_state.CheckpointAttempt },
        .{ "runs", "phase", task_state.RunPhase },
        .{ "runs", "outcome", task_state.RunOutcome },
        .{ "runs", "cause", task_state.RunCause },
        .{ "runs", "coverage", task_state.ConversationCoverage },
        .{ "runs", "assistant_output_kind", task_state.AssistantOutputKind },
        .{ "runs", "file_change_observation", task_state.FileChangeObservation },
        .{ "runs", "event_projection_failure", task_state.EventProjectionFailure },
        .{ "run_tools", "state", task_state.ToolState },
        .{ "run_file_changes", "kind", task_state.FileChangeKind },
        .{ "run_file_changes", "status", task_state.FileChangeStatus },
    };
    pub const json_enums = .{
        .{ "compact_phase", task_state.CompactPhase },
        .{ "compact_cause", task_state.CompactCause },
        .{ "additional_state", task_state.AdditionalInputState },
        .{ "attachment_kind", task_state.AttachmentKind },
        .{ "attachment_format", task_state.AttachmentFormat },
        .{ "locator_kind", task_state.FileReferenceLocatorKind },
        .{ "ui_kind", task_state.UiRecordKind },
        .{ "ui_state", task_state.UiRecordState },
        .{ "submission_state", @FieldType(task_state.InputSubmission, "state") },
        .{ "permission_decision", agent.PermissionDecision },
        .{ "permission_source", agent.PermissionDecisionSource },
        .{ "permission_callback", agent.PermissionCallbackOutcome },
        .{ "permission_namespace", agent.PermissionToolNamespace },
    };

    pub fn setConfirmationSyncFailure(store: *FileStore, failed: bool) void {
        store.confirmation_sync_fault = failed;
    }

    pub fn setRecoveryFault(store: *FileStore, fault: RecoveryFault) void {
        store.recovery_fault = fault;
    }

    pub fn encodeUnchecked(output: []u8, state: StateWire) Error![]const u8 {
        return encodeUncheckedImpl(output, state, .{});
    }

    /// Rewrites every Task frame as a newer build would, with one more field.
    pub fn addTaskField(output: []u8, input: []const u8, field: []const u8) Error![]const u8 {
        var input_offset: usize = 0;
        var output_offset: usize = 0;
        while (input_offset < input.len) {
            const header = input[input_offset..][0..frame_header_bytes];
            const payload_len = std.mem.readInt(u32, header[24..28], .little);
            const payload = input[input_offset + frame_header_bytes ..][0..payload_len];
            input_offset += frame_header_bytes + payload_len;
            if (header[5] != record_task) {
                try appendRawRecord(output, &output_offset, header[5], std.mem.readInt(u64, header[8..16], .little), std.mem.readInt(u64, header[16..24], .little), payload);
                continue;
            }
            const edited_start = output_offset + frame_header_bytes;
            const edited = std.fmt.bufPrint(output[edited_start..], "{{{s},{s}", .{ field, payload[1..] }) catch
                return error.TaskStoreTooLarge;
            writeFrameHeader(output[output_offset..edited_start], record_task, std.mem.readInt(u64, header[8..16], .little), std.mem.readInt(u64, header[16..24], .little), edited);
            output_offset = edited_start + edited.len;
        }
        return output[0..output_offset];
    }
} else struct {};

pub fn decodeRecovering(
    allocator: std.mem.Allocator,
    input: []const u8,
    limits: Limits,
) RecoveryError!RecoveredState {
    if (input.len == 0) return error.TaskStoreEmpty;
    if (input.len > max_snapshot_bytes) return error.TaskStoreTooLarge;

    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    const arena_allocator = arena.allocator();
    var workspace_values: std.ArrayList(WorkspaceWire) = .empty;
    var workspace_frames: std.ArrayList(RetainedRecord) = .empty;
    var task_values: std.ArrayList(TaskWire) = .empty;
    var task_frames: std.ArrayList(RetainedRecord) = .empty;
    var task_read_only: std.ArrayList(bool) = .empty;
    var retained_values: std.ArrayList(RetainedRecord) = .empty;
    var failure_values: std.ArrayList(TaskFailureWire) = .empty;
    var next_workspace_id: u64 = 1;
    var next_workspace_recent_order: u64 = 1;
    var next_task_id: u64 = 1;
    var next_task_recent_order: u64 = 1;
    var default_permission_profile: []const u8 = "approval_required";
    var default_approval_mode: ?[]const u8 = null;
    var max_workspace_id: u64 = 0;
    var max_workspace_recent_order: u64 = 0;
    var max_task_id: u64 = 0;
    var max_task_recent_order: u64 = 0;
    var dropped_workspaces: usize = 0;
    var dropped_tasks: usize = 0;
    var dropped_failures: usize = 0;
    var degraded = false;
    var lost_records = false;
    var metadata_seen = false;
    var saw_frame = false;
    var offset: usize = 0;
    while (offset < input.len) {
        const has_magic = input.len - offset >= frame_magic.len and
            std.mem.eql(u8, input[offset .. offset + frame_magic.len], frame_magic);
        if (!has_magic) {
            degraded = true;
            lost_records = true;
            offset = findNextFrame(input, offset + 1) orelse break;
            continue;
        }
        // A recognizable current-format frame is enough to establish that
        // this is a salvageable store, even when its header or payload is
        // damaged. Unknown/retired formats still fail closed below.
        saw_frame = true;
        if (input.len - offset < frame_header_bytes) {
            degraded = true;
            lost_records = true;
            break;
        }
        const header = input[offset .. offset + frame_header_bytes];
        const kind = header[5];
        const id = std.mem.readInt(u64, header[8..16], .little);
        const order = std.mem.readInt(u64, header[16..24], .little);
        const payload_len = std.mem.readInt(u32, header[24..28], .little);
        const header_checksum = std.mem.readInt(u32, header[28..32], .little);
        const payload_checksum = std.mem.readInt(u32, header[32..36], .little);
        if (std.hash.Crc32.hash(header[0..28]) != header_checksum) {
            degraded = true;
            lost_records = true;
            offset = findNextFrame(input, offset + 1) orelse break;
            continue;
        }
        switch (kind) {
            record_workspace => {
                max_workspace_id = @max(max_workspace_id, id);
                max_workspace_recent_order = @max(max_workspace_recent_order, order);
            },
            record_task => {
                max_task_id = @max(max_task_id, id);
                max_task_recent_order = @max(max_task_recent_order, order);
            },
            else => {},
        }
        const payload_start = offset + frame_header_bytes;
        const payload_end = std.math.add(usize, payload_start, payload_len) catch {
            degraded = true;
            lost_records = true;
            offset = findNextFrame(input, offset + 1) orelse break;
            continue;
        };
        if (header[4] != 0 or payload_len > max_snapshot_bytes or payload_end > input.len) {
            degraded = true;
            lost_records = true;
            if (payload_end <= input.len) offset = payload_end else offset = findNextFrame(input, offset + 1) orelse break;
            continue;
        }
        const payload = input[payload_start..payload_end];
        if (std.hash.Crc32.hash(payload) != payload_checksum) {
            degraded = true;
            switch (kind) {
                record_workspace => dropped_workspaces += 1,
                record_task => {
                    dropped_tasks += 1;
                    try appendTaskFailure(
                        arena_allocator,
                        &failure_values,
                        &dropped_failures,
                        id,
                        order,
                        "payload_checksum",
                    );
                },
                else => {},
            }
            offset = payload_end;
            continue;
        }
        switch (kind) {
            record_meta => {
                // Metadata only carries counters and defaults. Fields from a
                // newer build are ignored; an unreadable frame falls back to
                // record high-water marks instead of failing the whole store.
                const meta = std.json.parseFromSliceLeaky(
                    MetaWire,
                    arena_allocator,
                    payload,
                    .{ .ignore_unknown_fields = true },
                ) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    degraded = true;
                    offset = payload_end;
                    continue;
                };
                if (metadata_seen or
                    meta.next_workspace_id == 0 or meta.next_workspace_recent_order == 0 or
                    meta.next_task_id == 0 or meta.next_task_recent_order == 0)
                {
                    degraded = true;
                    offset = payload_end;
                    continue;
                }
                metadata_seen = true;
                default_permission_profile = meta.default_permission_profile;
                default_approval_mode = if (meta.default_approval_mode) |mode| mode.value else null;
                next_workspace_id = meta.next_workspace_id;
                next_workspace_recent_order = meta.next_workspace_recent_order;
                next_task_id = meta.next_task_id;
                next_task_recent_order = meta.next_task_recent_order;
            },
            record_workspace => {
                const frame = RetainedRecord{
                    .kind = .workspace,
                    .id = id,
                    .order = order,
                    .payload = try arena_allocator.dupe(u8, payload),
                };
                const workspace = std.json.parseFromSliceLeaky(
                    LegacyWorkspaceWire,
                    arena_allocator,
                    payload,
                    .{ .ignore_unknown_fields = false },
                ) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    degraded = true;
                    try retained_values.append(arena_allocator, frame);
                    offset = payload_end;
                    continue;
                };
                try workspace_values.append(arena_allocator, workspace.current());
                try workspace_frames.append(arena_allocator, frame);
            },
            record_task => {
                const frame = RetainedRecord{
                    .kind = .task,
                    .id = id,
                    .order = order,
                    .payload = try arena_allocator.dupe(u8, payload),
                };
                // A Task that only gains unknown fields stays readable; any
                // other decode failure keeps the record untouched.
                var read_only = false;
                const task = std.json.parseFromSliceLeaky(
                    TaskWire,
                    arena_allocator,
                    payload,
                    .{ .ignore_unknown_fields = false },
                ) catch |err| lenient: {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    read_only = true;
                    break :lenient std.json.parseFromSliceLeaky(
                        TaskWire,
                        arena_allocator,
                        payload,
                        .{ .ignore_unknown_fields = true },
                    ) catch |lenient_err| {
                        if (lenient_err == error.OutOfMemory) return error.OutOfMemory;
                        degraded = true;
                        try retained_values.append(arena_allocator, frame);
                        offset = payload_end;
                        continue;
                    };
                };
                for (task.runs) |run| for (run.tools) |tool| {
                    if (tool.file_refs) |refs| for (refs) |*ref| ref.normalizeLegacyVideo();
                };
                if (task.id != id or task.recent_order != order) {
                    dropped_tasks += 1;
                    degraded = true;
                    try appendTaskFailure(
                        arena_allocator,
                        &failure_values,
                        &dropped_failures,
                        id,
                        order,
                        "task_identity_mismatch",
                    );
                    offset = payload_end;
                    continue;
                }
                if (read_only) degraded = true;
                try task_values.append(arena_allocator, task);
                try task_frames.append(arena_allocator, frame);
                try task_read_only.append(arena_allocator, read_only);
            },
            record_task_failure => {
                if (failure_values.items.len >= max_failure_records) {
                    dropped_failures += 1;
                    degraded = true;
                    offset = payload_end;
                    continue;
                }
                const failure = std.json.parseFromSliceLeaky(
                    TaskFailureWire,
                    arena_allocator,
                    payload,
                    .{ .ignore_unknown_fields = false },
                ) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    dropped_failures += 1;
                    degraded = true;
                    offset = payload_end;
                    continue;
                };
                if (failure.task_id == 0 or failure.task_id != id or
                    failure.recent_order != order or
                    !validText(failure.reason, max_failure_reason_bytes, false))
                {
                    dropped_failures += 1;
                    degraded = true;
                    offset = payload_end;
                    continue;
                }
                try failure_values.append(arena_allocator, failure);
            },
            else => {
                degraded = true;
                lost_records = true;
            },
        }
        offset = payload_end;
    }

    // Metadata is an optimization for the next-id counters, not the
    // authority for the recovered projection. Derive counters from valid
    // record high-water marks when metadata is missing or damaged. A store
    // with no recognizable current-format frame remains an unknown/retired
    // format and is rejected rather than silently treated as empty.
    if (!saw_frame) return error.TaskStoreCorrupt;
    // Every record rejected below is retained byte-for-byte: this build may
    // not understand it, but it must never be the build that erases it.
    const workspace_storage = workspace_values.items;
    const workspace_frame_storage = workspace_frames.items;
    const task_storage = task_values.items;
    const task_frame_storage = task_frames.items;
    const task_read_only_storage = task_read_only.items;
    var workspace_len: usize = 0;
    for (workspace_storage, workspace_frame_storage) |workspace, frame| {
        if (workspace_len >= limits.max_workspaces or
            std.meta.isError(validateRecoveredWorkspace(workspace, limits, workspace_storage[0..workspace_len])))
        {
            degraded = true;
            try retained_values.append(arena_allocator, frame);
            continue;
        }
        workspace_storage[workspace_len] = workspace;
        workspace_frame_storage[workspace_len] = frame;
        workspace_len += 1;
    }
    var task_len: usize = 0;
    for (task_storage, task_frame_storage, task_read_only_storage) |task, frame, read_only| {
        if (task_len >= limits.max_tasks) {
            degraded = true;
            try retained_values.append(arena_allocator, frame);
            continue;
        }
        validateRecoveredTask(arena_allocator, task, limits, workspace_storage[0..workspace_len], task_storage[0..task_len]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                degraded = true;
                try retained_values.append(arena_allocator, frame);
                continue;
            },
        };
        validateRestorableTask(arena_allocator, task, limits) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                degraded = true;
                try retained_values.append(arena_allocator, frame);
                continue;
            },
        };
        var imported = task;
        if (findRecoveredWorkspace(workspace_storage[0..workspace_len], task.workspace_id)) |workspace| {
            imported.project_id = if (std.mem.eql(u8, workspace.kind, "manual")) workspace.id else null;
        }
        task_storage[task_len] = imported;
        task_frame_storage[task_len] = frame;
        task_read_only_storage[task_len] = read_only;
        task_len += 1;
    }

    // Automatic Workspaces are valid only with exactly one restorable Task.
    // Otherwise the whole automatic scope is retained together; its Tasks are
    // retained by the missing-Workspace pass below.
    var filtered_workspace_len: usize = 0;
    for (workspace_storage[0..workspace_len], workspace_frame_storage[0..workspace_len]) |workspace, frame| {
        if (std.mem.eql(u8, workspace.kind, "automatic")) {
            var count: usize = 0;
            for (task_storage[0..task_len]) |task| {
                if (task.workspace_id == workspace.id) count += 1;
            }
            if (count != 1) {
                degraded = true;
                try retained_values.append(arena_allocator, frame);
                continue;
            }
        }
        workspace_storage[filtered_workspace_len] = workspace;
        workspace_frame_storage[filtered_workspace_len] = frame;
        filtered_workspace_len += 1;
    }
    workspace_len = filtered_workspace_len;

    var filtered_task_len: usize = 0;
    var read_only_values: std.ArrayList(ReadOnlyPayload) = .empty;
    for (
        task_storage[0..task_len],
        task_frame_storage[0..task_len],
        task_read_only_storage[0..task_len],
    ) |task, frame, read_only| {
        if (findRecoveredWorkspace(workspace_storage[0..workspace_len], task.workspace_id) == null) {
            degraded = true;
            try retained_values.append(arena_allocator, frame);
            continue;
        }
        if (read_only) try read_only_values.append(arena_allocator, .{
            .task_id = frame.id,
            .recent_order = frame.order,
            .payload = frame.payload,
        });
        task_storage[filtered_task_len] = task;
        task_frame_storage[filtered_task_len] = frame;
        filtered_task_len += 1;
    }
    task_len = filtered_task_len;

    const state = StateWire{
        .default_permission_profile = default_permission_profile,
        .default_approval_mode = default_approval_mode,
        .next_workspace_id = try nextFromHighWater(next_workspace_id, max_workspace_id),
        .next_workspace_recent_order = try nextFromHighWater(next_workspace_recent_order, max_workspace_recent_order),
        .next_task_id = try nextFromHighWater(next_task_id, max_task_id),
        .next_task_recent_order = try nextFromHighWater(next_task_recent_order, max_task_recent_order),
        .workspaces = workspace_storage[0..workspace_len],
        .tasks = task_storage[0..task_len],
        .failures = failure_values.items,
    };
    return .{
        .arena = arena,
        .value = state,
        .preserved = .{
            .read_only_tasks = read_only_values.items,
            .retained = retained_values.items,
        },
        .workspace_frames = workspace_frame_storage[0..workspace_len],
        .task_frames = task_frame_storage[0..task_len],
        .dropped_workspaces = dropped_workspaces,
        .dropped_tasks = dropped_tasks,
        .degraded = degraded or dropped_failures != 0 or failure_values.items.len != 0,
        .lost_records = lost_records or dropped_failures != 0,
    };
}

fn appendTaskFailure(
    allocator: std.mem.Allocator,
    failures: *std.ArrayList(TaskFailureWire),
    dropped_failures: *usize,
    task_id: u64,
    recent_order: u64,
    reason: []const u8,
) !void {
    // A failure record is itself a Task-scoped fact. If the damaged frame no
    // longer carries a trustworthy identity, count it dropped and never
    // manufacture an invalid record that could poison restore.
    if (task_id == 0 or recent_order == 0) {
        dropped_failures.* += 1;
        return;
    }
    if (failures.items.len < max_failure_records) {
        try failures.append(allocator, .{
            .task_id = task_id,
            .recent_order = recent_order,
            .reason = reason,
        });
    } else {
        dropped_failures.* += 1;
    }
}

fn appendRecord(
    output: []u8,
    offset: *usize,
    kind: u8,
    id: u64,
    order: u64,
    value: anytype,
) Error!void {
    if (output.len -| offset.* < frame_header_bytes) return error.TaskStoreEncodeFailed;
    const header_start = offset.*;
    offset.* += frame_header_bytes;
    var writer = std.Io.Writer.fixed(output[offset.*..]);
    std.json.Stringify.value(value, .{}, &writer) catch return error.TaskStoreEncodeFailed;
    const payload = writer.buffered();
    if (payload.len > max_snapshot_bytes or payload.len > std.math.maxInt(u32))
        return error.TaskStoreTooLarge;
    writeFrameHeader(output[header_start .. header_start + frame_header_bytes], kind, id, order, payload);
    offset.* += payload.len;
}

/// Re-frames a retained payload without decoding it, so its bytes are kept
/// exactly as the writing build produced them.
fn appendRawRecord(
    output: []u8,
    offset: *usize,
    kind: u8,
    id: u64,
    order: u64,
    payload: []const u8,
) Error!void {
    if (payload.len > max_snapshot_bytes or payload.len > std.math.maxInt(u32))
        return error.TaskStoreTooLarge;
    if (output.len -| offset.* < frame_header_bytes + payload.len) return error.TaskStoreEncodeFailed;
    writeFrameHeader(output[offset.* .. offset.* + frame_header_bytes], kind, id, order, payload);
    offset.* += frame_header_bytes;
    @memcpy(output[offset.* .. offset.* + payload.len], payload);
    offset.* += payload.len;
}

fn writeFrameHeader(header: []u8, kind: u8, id: u64, order: u64, payload: []const u8) void {
    @memcpy(header[0..4], frame_magic);
    header[4] = 0;
    header[5] = kind;
    std.mem.writeInt(u16, header[6..8], 0, .little);
    std.mem.writeInt(u64, header[8..16], id, .little);
    std.mem.writeInt(u64, header[16..24], order, .little);
    std.mem.writeInt(u32, header[24..28], @intCast(payload.len), .little);
    std.mem.writeInt(u32, header[28..32], std.hash.Crc32.hash(header[0..28]), .little);
    std.mem.writeInt(u32, header[32..36], std.hash.Crc32.hash(payload), .little);
}

fn findReadOnlyPayload(values: []const ReadOnlyPayload, task_id: u64) ?ReadOnlyPayload {
    for (values) |value| if (value.task_id == task_id) return value;
    return null;
}

fn findNextFrame(input: []const u8, start: usize) ?usize {
    if (start >= input.len) return null;
    const relative = std.mem.indexOf(u8, input[start..], frame_magic) orelse return null;
    return start + relative;
}

fn nextFromHighWater(current: u64, max_seen: u64) Error!u64 {
    if (max_seen == std.math.maxInt(u64)) return error.TaskIdentityExhausted;
    if (current == 0) return if (max_seen == 0) 1 else max_seen + 1;
    return if (max_seen >= current) max_seen + 1 else current;
}

fn validateRecoveredWorkspace(
    workspace: WorkspaceWire,
    limits: Limits,
    previous: []const WorkspaceWire,
) !void {
    if (workspace.id == 0 or workspace.epoch == 0 or
        !oneOf(workspace.kind, &.{ "manual", "automatic" }) or
        (std.mem.eql(u8, workspace.kind, "manual") and workspace.recent_order == 0) or
        !validText(workspace.canonical_root, limits.max_workspace_bytes, false) or
        !std.fs.path.isAbsolute(workspace.canonical_root) or
        !validText(workspace.display_name, limits.max_workspace_bytes, false))
        return error.Invalid;
    for (previous) |value|
        if (value.id == workspace.id or
            std.mem.eql(u8, value.canonical_root, workspace.canonical_root))
            return error.Invalid;
}

fn validateRecoveredTask(
    allocator: std.mem.Allocator,
    task: TaskWire,
    limits: Limits,
    workspaces: []const WorkspaceWire,
    previous: []const TaskWire,
) !void {
    if (task.id == 0 or task.recent_order == 0 or task.workspace_id == 0 or
        task.workspace_epoch == 0 or
        !validText(task.workspace_root, limits.max_workspace_bytes, false) or
        !validText(task.title, limits.max_task_title_bytes, true) or
        task.binding.epoch == 0 or task.binding.execution_generation == 0 or
        !oneOf(task.binding.protocol, &.{ "openai_responses", "anthropic_messages", "openai_chat_completions", "gemini_native" }) or
        !validBinding(task.binding, limits.max_tool_field_bytes) or
        task.runs.len > limits.max_runs_per_task or
        task.compacts.len > limits.max_compacts_per_task or
        task.ui_history.len > limits.max_ui_history_per_task)
        return error.Invalid;
    const workspace = findRecoveredWorkspace(workspaces, task.workspace_id) orelse
        return error.Invalid;
    if (task.workspace_epoch > workspace.epoch or
        !std.mem.eql(u8, workspace.canonical_root, task.workspace_root))
        return error.Invalid;
    for (previous) |value| if (value.id == task.id) return error.Invalid;
    try validateTask(allocator, task, limits);
}

fn findRecoveredWorkspace(workspaces: []const WorkspaceWire, id: u64) ?WorkspaceWire {
    for (workspaces) |workspace| if (workspace.id == id) return workspace;
    return null;
}

fn nextAfter(current: u64, workspaces: []const WorkspaceWire, ids: bool) u64 {
    var result = current;
    for (workspaces) |workspace| {
        const value = if (ids) workspace.id else workspace.recent_order;
        if (value >= result) result = value +| 1;
    }
    return if (result == 0) 1 else result;
}

fn nextAfterTask(current: u64, tasks: []const TaskWire, ids: bool) u64 {
    var result = current;
    for (tasks) |task| {
        const value = if (ids) task.id else task.recent_order;
        if (value >= result) result = value +| 1;
    }
    return if (result == 0) 1 else result;
}

fn validate(allocator: std.mem.Allocator, state: *const StateWire, limits: Limits) !void {
    if (state.default_approval_mode) |mode| {
        const parsed = parseEnum(task_state.ApprovalMode, mode) orelse return error.Invalid;
        if (!std.mem.eql(u8, @tagName(parsed.profile()), state.default_permission_profile)) return error.Invalid;
    }
    if (!validPermissionProfile(state.default_permission_profile) or
        state.next_workspace_id == 0 or state.next_workspace_recent_order == 0 or state.next_task_id == 0 or
        state.next_task_recent_order == 0 or state.owned_task_floor == 0 or state.workspaces.len > limits.max_workspaces or
        state.tasks.len > limits.max_tasks)
        return error.Invalid;
    var max_workspace_id: u64 = 0;
    var max_workspace_order: u64 = 0;
    for (state.workspaces, 0..) |workspace, index| {
        if (workspace.id == 0 or workspace.epoch == 0 or
            !oneOf(workspace.kind, &.{ "manual", "automatic" }) or
            (std.mem.eql(u8, workspace.kind, "manual") and workspace.recent_order == 0) or
            !validText(workspace.canonical_root, limits.max_workspace_bytes, false) or
            !std.fs.path.isAbsolute(workspace.canonical_root) or
            !validText(workspace.display_name, limits.max_workspace_bytes, false))
            return error.Invalid;
        if (workspace.project_entry and (!workspace.visible or !std.mem.eql(u8, workspace.kind, "manual"))) return error.Invalid;
        if (workspace.project_pinned and !workspace.project_entry) return error.Invalid;
        for (state.workspaces[0..index]) |previous|
            if (previous.id == workspace.id or
                std.mem.eql(u8, previous.canonical_root, workspace.canonical_root))
                return error.Invalid;
        max_workspace_id = @max(max_workspace_id, workspace.id);
        max_workspace_order = @max(max_workspace_order, workspace.recent_order);
    }
    if (state.next_workspace_id <= max_workspace_id or
        state.next_workspace_recent_order <= max_workspace_order)
        return error.Invalid;
    var max_task_id: u64 = 0;
    var max_task_order: u64 = 0;
    for (state.tasks, 0..) |task, index| {
        if (task.id == 0 or task.recent_order == 0 or task.workspace_id == 0 or task.workspace_epoch == 0 or
            !validText(task.workspace_root, limits.max_workspace_bytes, false) or
            !validText(task.title, limits.max_task_title_bytes, true) or
            !validPermissionProfile(task.permission_profile) or
            !validPermissionInteraction(task.permission_interaction) or
            task.binding.epoch == 0 or task.binding.execution_generation == 0 or
            !oneOf(task.binding.protocol, &.{ "openai_responses", "anthropic_messages", "openai_chat_completions", "gemini_native" }) or
            !validBinding(task.binding, limits.max_execution_model_bytes) or
            task.runs.len > limits.max_runs_per_task or
            task.compacts.len > limits.max_compacts_per_task or
            task.ui_history.len > limits.max_ui_history_per_task)
            return error.Invalid;
        const workspace = findWorkspace(state.workspaces, task.workspace_id) orelse
            return error.Invalid;
        if (task.project_id) |project_id| {
            const project = findWorkspace(state.workspaces, project_id) orelse return error.Invalid;
            if (!std.mem.eql(u8, project.kind, "manual")) return error.Invalid;
        }
        if (task.workspace_epoch > workspace.epoch or
            !std.mem.eql(u8, workspace.canonical_root, task.workspace_root))
            return error.Invalid;
        for (state.tasks[0..index]) |previous|
            if (previous.id == task.id) return error.Invalid;
        try validateTask(allocator, task, limits);
        max_task_id = @max(max_task_id, task.id);
        max_task_order = @max(max_task_order, task.recent_order);
    }
    if (state.next_task_id <= max_task_id or state.next_task_recent_order <= max_task_order)
        return error.Invalid;
    for (state.workspaces) |workspace| {
        if (!std.mem.eql(u8, workspace.kind, "automatic")) continue;
        if (workspace.visible or workspace.recent_order != 0 or workspace.project_entry)
            return error.Invalid;
        var task_count: usize = 0;
        for (state.tasks) |task|
            if (task.workspace_id == workspace.id) {
                task_count += 1;
            };
        if (task_count != 1) return error.Invalid;
    }
}

fn validatePresentation(allocator: std.mem.Allocator, task: TaskWire, limits: Limits) !void {
    if (task.presentation_format) |format| {
        if (format != 1 or task.next_presentation_order == null or task.next_presentation_order.? == 0) return error.Invalid;
    } else if (task.next_presentation_order != null) return error.Invalid;
    var seen: std.AutoHashMap(u64, void) = .init(allocator);
    defer seen.deinit();
    for (task.input_submissions) |record| try validatePresentationItem(task, record.submission.presentation_state, record.submission.presentation_order, record.submission.after_output_count, limits, &seen);
    for (task.runs) |run| {
        if (run.submission) |record| try validatePresentationItem(task, record.presentation_state, record.presentation_order, record.after_output_count, limits, &seen);
        for (run.additional_inputs) |input| {
            if (input.submission) |record| try validatePresentationItem(task, record.presentation_state, record.presentation_order, record.after_output_count, limits, &seen);
        }
        // The images and videos history marked on their Tools' references.
        var generated: usize = 0;
        for (run.tools) |tool| if (tool.file_refs) |refs| {
            for (refs) |ref| {
                const video = ref.isGeneratedVideo();
                if (std.mem.eql(u8, ref.presentation_state orelse "", FileReferenceWire.legacy_video_state)) return error.Invalid;
                if (!ref.generated_image and !video) {
                    if (ref.presentation_anchor != null) return error.Invalid;
                    continue;
                }
                if (video and (ref.generated_image or ref.presentation_anchor == null or
                    !std.mem.eql(u8, ref.locator_kind, "workspace_path") or
                    !std.mem.endsWith(u8, ref.locator, ".mp4"))) return error.Invalid;
                generated += 1;
                if (generated > agent.max_generated_outputs_per_run) return error.Invalid;
                try validatePresentationItem(task, ref.presentation_state, if (ref.presentation_anchor) |a| a.presentation_order else null, if (ref.presentation_anchor) |a| a.after_output_count else 0, limits, &seen);
            }
        };
        for (run.outputs) |output| if (output.anchor) |anchor|
            try validatePresentationItem(task, "anchored", anchor.presentation_order, anchor.after_output_count, limits, &seen);
    }
}

fn validatePresentationItem(task: TaskWire, state: ?[]const u8, order: ?u64, count: u32, limits: Limits, seen: *std.AutoHashMap(u64, void)) !void {
    if (count > limits.max_commentary_segments_per_run + 1) return error.Invalid;
    if (task.presentation_format == null) {
        if (state != null or order != null) return error.Invalid;
        return;
    }
    const tag = state orelse return error.Invalid;
    if (std.mem.eql(u8, tag, "legacy")) {
        if (order != null) return error.Invalid;
        return;
    }
    if (!std.mem.eql(u8, tag, "anchored")) return error.Invalid;
    const value = order orelse return error.Invalid;
    if (value == 0 or value >= task.next_presentation_order.?) return error.Invalid;
    const entry = try seen.getOrPut(value);
    if (entry.found_existing) return error.Invalid;
}

fn validateTask(allocator: std.mem.Allocator, task: TaskWire, limits: Limits) !void {
    if (task.handoff) |link| if (!link.valid()) return error.Invalid;
    if (task.started_by) |by| if (by.task_id == 0 or by.run_id == 0 or by.task_id == task.id) return error.Invalid;
    try validatePresentation(allocator, task, limits);
    if (task.input_submissions.len > limits.max_pending_inputs_per_task) return error.Invalid;
    for (task.input_submissions, 0..) |record, index| {
        _ = restoreSubmission(record.submission) catch return error.Invalid;
        if (record.submission.after_output_count > limits.max_commentary_segments_per_run + 1 or
            !oneOf(record.state, &.{ "waiting", "failed", "cancelled", "interrupted" })) return error.Invalid;
        if (record.failure_reason != null and !std.mem.eql(u8, record.state, "failed")) return error.Invalid;
        if ((record.failure_reason == .session_close_failed) != (record.blocking_task_id != null) or
            record.blocking_task_id == 0) return error.Invalid;
        try validateRunInput(record.input, limits);
        // Never kept: the turn it was for offers it again (`submissionKept`).
        if (oneOf(record.input.kind, &.{ "retry", "goal" })) return error.Invalid;
        for (task.input_submissions[0..index]) |previous| if (std.mem.eql(u8, previous.submission.operation_id, record.submission.operation_id)) return error.Invalid;
    }
    if (task.approval_revision == 0) return error.Invalid;
    if (task.permission_grants.len > task_state.permission_grant_capacity) return error.Invalid;
    for (task.permission_grants, 0..) |grant, index| {
        try validatePermissionGrant(grant);
        for (task.permission_grants[0..index]) |previous| if (previous.id == grant.id) return error.Invalid;
    }
    {
        var shared = try sharedFromWire(allocator, task);
        shared.deinit(allocator);
        var segments = try segmentsFromWire(allocator, task.foreign_segments);
        segments.deinit(allocator);
    }
    if (task.model_intent) |intent| {
        if (!task_state.ModelIntent.valid(.{ .source_id = intent.source_id, .model_id = intent.model_id }, intent.revision))
            return error.Invalid;
    }
    if (task.reasoning_effort) |name| if (std.meta.stringToEnum(task_state.KeptReasoningEffort, name) == null) return error.Invalid;
    // A schedule's auto-review mode delegates its Task too.
    if (task.permission_review_delegated and
        !std.mem.eql(u8, task.permission_profile, "approval_required"))
        return error.Invalid;
    var max_generation: u64 = 0;
    var active_count: usize = 0;
    var completion_seen_valid = task.completion_seen_run_id == null or
        task.completion_seen_run_id.? == 0;
    for (task.runs, 0..) |run, index| {
        // A continuation names an earlier Run of this same Task, as a
        // transferred insertion names its target (#701).
        if (run.recovery_source_run_id) |source_id| {
            if (source_id == 0 or source_id >= run.id) return error.Invalid;
            var found = false;
            for (task.runs) |source| if (source.id == source_id) {
                found = true;
            };
            if (!found) return error.Invalid;
        } else if (std.mem.eql(u8, run.input.kind, "retry")) return error.Invalid;
        if (run.input.goal_run_id) |goal_run_id| {
            for (task.runs[0..index]) |message| {
                if (message.id == goal_run_id and message.id < run.id and oneOf(message.input.kind, &.{ "text", "multimodal" })) break;
            } else return error.Invalid;
        }
        if (run.execution_loss) |value| {
            const outcome = if (run.outcome) |name| parseEnum(task_state.RunOutcome, name) else null;
            const cause = if (run.cause) |name| parseEnum(task_state.RunCause, name) else null;
            if (outcome == null or !task_state.executionLossBelongsTo(outcome.?, cause) or
                parseEnum(task_state.ExecutionLoss, value) == null) return error.Invalid;
        }
        const shared_copy = parseEnum(shared_session.RunCopy, run.shared_copy) orelse return error.Invalid;
        if (shared_copy != .unknown and !terminalRunPhase(run.phase)) return error.Invalid;
        if (run.unfinished_tools.len > task_state.max_unfinished_tool_names) return error.Invalid;
        for (run.unfinished_tools) |name| if (!validText(name.value, limits.max_tool_field_bytes, false)) return error.Invalid;
        if (run.submission) |metadata| {
            _ = restoreSubmission(metadata) catch return error.Invalid;
        }
        for (run.additional_inputs) |record| if (record.submission) |metadata| {
            _ = restoreSubmission(metadata) catch return error.Invalid;
        };
        if (run.id == 0 or run.generation == 0 or run.execution_generation == 0 or
            !oneOf(run.coverage, &.{ "pending", "covered", "excluded" }) or
            !oneOf(run.execution_protocol, &.{ "openai_responses", "anthropic_messages", "openai_chat_completions", "gemini_native" }) or
            !validText(run.execution_model, limits.max_execution_model_bytes, false) or
            !validPermissionProfile(run.permission_profile) or
            !validPermissionInteraction(run.permission_interaction) or
            // Only a Task a schedule created has an unattended Run: its
            // occurrence's. A Run the user started in it is attended, and so
            // was every Run of history written before Runs said so.
            (std.mem.eql(u8, task.permission_interaction, "interactive") and
                !std.mem.eql(u8, run.permission_interaction, "interactive")) or
            ((!terminalRunPhase(run.phase) or run.execution_generation == task.binding.execution_generation) and !std.mem.eql(u8, run.execution_protocol, task.binding.protocol)) or
            !validText(run.assistant, limits.max_assistant_message_bytes, true) or
            !terminal_rules.diagnosticLegal(run.diagnostic, limits.max_terminal_diagnostic_bytes) or
            run.next_activity_order == 0)
            return error.Invalid;
        if (run.additional_inputs.len > agent.max_submitted_inputs) return error.Invalid;
        if (run.model_error) |value| {
            if (!terminalRunPhase(run.phase)) return error.Invalid;
            _ = value.toRecord() catch return error.Invalid;
        }
        if (run.environment_fault) |value| {
            const cause = if (run.cause) |name| parseEnum(task_state.RunCause, name) else null;
            if (!terminal_rules.faultBelongsTo(cause)) return error.Invalid;
            _ = try value.toRecord();
        }
        var previous_input_id: u64 = 0;
        var previous_sequence: u32 = 0;
        for (run.additional_inputs) |record| {
            // A discarded provisional tail can leave an anchor beyond the
            // surviving output. Bound by capacity, not current output length.
            if (record.after_output_count > limits.max_commentary_segments_per_run + 1)
                return error.Invalid;
            if (record.id <= previous_input_id or record.operation_id.len == 0 or record.operation_id.len > 64 or
                !validText(record.text, limits.max_user_message_bytes, true) or
                !oneOf(record.state, &.{ "pending", "adopted", "unadopted", "unknown", "transferred" })) return error.Invalid;
            try validateQuotes(record.quotes, 1, limits);
            if (record.transferred_to_run_id) |target_id| {
                if (!std.mem.eql(u8, record.state, "transferred") or target_id <= run.id or
                    run.outcome == null or !std.mem.eql(u8, run.outcome.?, "completed"))
                    return error.Invalid;
                var found = false;
                for (task.runs) |target| if (target.id == target_id) {
                    found = true;
                };
                if (!found) return error.Invalid;
            } else if (std.mem.eql(u8, record.state, "transferred")) return error.Invalid;
            for (record.operation_id) |byte| if (byte < 0x21 or byte > 0x7e) return error.Invalid;
            previous_input_id = record.id;
            if (record.sequence) |sequence| {
                if (sequence <= previous_sequence or sequence > agent.max_submitted_inputs) return error.Invalid;
                previous_sequence = sequence;
            } else if (oneOf(record.state, &.{ "adopted", "unadopted", "transferred" })) return error.Invalid;
            if ((record.adopted_turn == null) != (record.order == null)) return error.Invalid;
            if (record.adopted_turn) |turn| if (turn == 0 or record.order.? == 0 or
                record.order.? >= run.next_activity_order or !std.mem.eql(u8, record.state, "adopted")) return error.Invalid;
        }
        if ((run.assistant_output_kind == null) != (run.assistant_output_start == null))
            return error.Invalid;
        if (run.submitted_at_unix_ms) |submitted_at|
            if (submitted_at == 0 or
                submitted_at > task_state.max_displayable_unix_ms)
                return error.Invalid;
        if (run.finished_at_unix_ms) |finished_at|
            if (finished_at == 0 or
                finished_at > task_state.max_displayable_unix_ms or
                !persistedTerminalRunPhase(run.phase))
                return error.Invalid;
        if (run.elapsed_ms != null and !persistedTerminalRunPhase(run.phase))
            return error.Invalid;
        if (run.assistant_output_kind) |kind|
            if (!oneOf(kind, &.{ "final", "partial" })) return error.Invalid;
        if (run.assistant_output_start) |start_wire| {
            const start = std.math.cast(usize, start_wire) orelse return error.Invalid;
            if (start > run.assistant.len or
                !std.unicode.utf8ValidateSlice(run.assistant[0..start]))
                return error.Invalid;
        }
        const commentary_end = if (run.assistant_output_start) |start_wire|
            std.math.cast(usize, start_wire) orelse return error.Invalid
        else
            run.assistant.len;
        if (run.commentary_ends.len > limits.max_commentary_segments_per_run or
            !validCommentaryEnds(run.assistant, run.commentary_ends, commentary_end))
            return error.Invalid;
        if (run.event_projection_failure) |failure|
            if (!oneOf(failure, &.{ "consumer_rejected", "dependency_contract_failure" }))
                return error.Invalid;
        for (task.runs[0..index]) |previous|
            if (previous.id == run.id or previous.generation == run.generation or
                (previous.execution_generation == run.execution_generation and !std.mem.eql(u8, previous.execution_protocol, run.execution_protocol)))
                return error.Invalid;
        try validateRunInput(run.input, limits);
        // Identity and activity order collisions are checked with sets in
        // validateActivityIdentities, which can allocate and report memory.
        for (run.tools) |tool| {
            if (!validText(tool.id, limits.max_tool_field_bytes, false) or
                tool.order == 0 or (tool.after_output_count orelse 0) > limits.max_commentary_segments_per_run + 1 or
                !validText(tool.name, limits.max_tool_field_bytes, false) or
                (tool.mcp_tool_name != null and !task_state.validMcpToolName(tool.mcp_tool_name.?)) or
                !validText(tool.input, limits.max_tool_field_bytes, true) or
                !validText(tool.progress, limits.max_tool_field_bytes, true) or
                !validText(tool.content, limits.max_tool_field_bytes, true) or
                !oneOf(tool.state, &.{ "running", "completed", "failed" }) or
                (std.mem.eql(u8, tool.state, "failed") != tool.is_error))
                return error.Invalid;
            if (tool.file_refs) |references| {
                if (references.len > limits.max_file_refs_per_tool) return error.Invalid;
                for (references) |reference| {
                    if (!validText(reference.id, limits.max_file_ref_field_bytes, false) or
                        !validText(reference.title, limits.max_file_ref_field_bytes, true) or
                        !validText(reference.display_path, limits.max_file_ref_field_bytes, true) or
                        !validText(reference.kind, limits.max_file_ref_field_bytes, true) or
                        !oneOf(reference.locator_kind, &.{ "workspace_path", "absolute_path", "uri" }) or
                        !validText(reference.locator, limits.max_file_ref_field_bytes, false))
                        return error.Invalid;
                    if (reference.range) |range| {
                        if (range.start.line == 0 or range.start.column == 0 or
                            range.end.line == 0 or range.end.column == 0 or
                            range.end.line < range.start.line or
                            (range.end.line == range.start.line and range.end.column < range.start.column))
                            return error.Invalid;
                    }
                }
            }
        }
        try validateOutputs(run.outputs);
        try validateUpdatedOutputs(run.updated_outputs);
        try validateMediaJobs(run.media_jobs);
        if ((run.file_change_observation == null) != (run.file_changes == null))
            return error.Invalid;
        if (run.file_change_observation) |observation| {
            if (!oneOf(observation, &.{ "collecting", "complete", "incomplete" }) or
                run.file_changes.?.len > limits.max_file_changes_per_run)
                return error.Invalid;
            for (run.file_changes.?, 0..) |change, change_index| {
                if (!validFileChangeId(change.id, task.id, run.generation, change.order) or
                    change.order == 0 or change.order >= run.next_activity_order or
                    !oneOf(change.kind, &.{ "created", "modified", "deleted", "moved" }) or
                    !oneOf(change.status, &.{ "applied", "partial" }) or
                    !validText(change.display_path, limits.max_file_change_field_bytes, false) or
                    (change.from_display_path != null) != std.mem.eql(u8, change.kind, "moved"))
                    return error.Invalid;
                if (change.from_display_path) |from|
                    if (!validText(from, limits.max_file_change_field_bytes, false))
                        return error.Invalid;
                if (change.artifact) |artifact| {
                    if (artifact.run_generation != run.generation or
                        artifact.change_order != change.order or
                        artifact.byte_size == 0 or
                        artifact.byte_size > limits.max_file_change_diff_bytes or
                        artifact.digest.len != std.crypto.hash.sha2.Sha256.digest_length * 2 or
                        !isLowerHex(artifact.digest))
                        return error.Invalid;
                    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
                    _ = std.fmt.hexToBytes(&digest, artifact.digest) catch
                        return error.Invalid;
                    const canonical = std.fmt.bytesToHex(digest, .lower);
                    if (!std.mem.eql(u8, &canonical, artifact.digest))
                        return error.Invalid;
                }
                for (run.file_changes.?[0..change_index]) |previous|
                    if (std.mem.eql(u8, previous.id, change.id) or
                        previous.order == change.order)
                        return error.Invalid;
            }
        }
        const terminal = terminalRunPhase(run.phase);
        if (terminal) {
            if (!validRunTerminalState(run.phase, run.outcome))
                return error.Invalid;
            if (task.completion_seen_run_id != null and
                task.completion_seen_run_id.? == run.id and
                run.outcome != null and
                std.mem.eql(u8, run.outcome.?, "completed"))
                completion_seen_valid = true;
            if (run.file_change_observation) |observation|
                if (std.mem.eql(u8, observation, "collecting"))
                    return error.Invalid;
        } else {
            if (!oneOf(run.phase, &.{ "queued", "running", "waiting_ui", "stopping" }) or
                run.outcome != null or run.cause != null or
                !std.mem.eql(u8, run.coverage, "pending"))
                return error.Invalid;
            if (run.file_change_observation) |observation|
                if (std.mem.eql(u8, observation, "complete"))
                    return error.Invalid;
            active_count += 1;
        }
        if (run.cause) |cause| if (!oneOf(cause, &.{
            "user_cancel",
            "approval_mode_change",
            "account_logout",
            "edit_and_rerun",
            "timeout",
            "session_close",
            "app_shutdown",
            "event_pipeline_failure",
            "event_payload_too_large",
            "queue_capacity_failure",
            "ui_pipeline_failure",
            "permission_required",
            "agent_failure",
            "provider_failure",
            "tool_failure",
            "environment_unavailable",
            "image_input_unsupported",
            "dependency_contract_failure",
            "stale_catalog",
            "skill_not_found",
            "invalid_skill_arguments",
            "skill_policy_violation",
            "skill_unavailable",
            "conversation_too_large",
            "checkpoint_item_too_large",
            "admission_budget_unknown",
            "max_turns",
            "resource_limit",
        })) return error.Invalid;
        max_generation = @max(max_generation, run.generation);
    }
    if (!completion_seen_valid) return error.Invalid;
    if (task.next_run_generation < max_generation) return error.Invalid;
    for (task.compacts, 0..) |compact, index| {
        if (compact.id == 0 or compact.after_run_id == 0 or
            !oneOf(compact.coverage, &.{ "pending", "covered", "excluded" }) or
            !terminal_rules.diagnosticLegal(compact.diagnostic, limits.max_terminal_diagnostic_bytes))
            return error.Invalid;
        for (task.compacts[0..index]) |previous|
            if (previous.id == compact.id) return error.Invalid;
        const after_run = findRun(task.runs, compact.after_run_id) orelse
            return error.Invalid;
        if (!terminalRunPhase(after_run.phase)) return error.Invalid;
        if (!terminalCompactPhase(compact.phase)) {
            if (!oneOf(compact.phase, &.{ "queued", "compacting", "stopping" }))
                return error.Invalid;
            if (compact.cause != null or
                !std.mem.eql(u8, compact.coverage, "pending"))
                return error.Invalid;
            active_count += 1;
        } else {
            const failed = std.mem.eql(u8, compact.phase, "aborted") or
                std.mem.eql(u8, compact.phase, "failed");
            if (failed != (compact.cause != null)) return error.Invalid;
            if (compact.cause) |cause|
                if (!oneOf(cause, &.{ "user_cancel", "account_logout", "session_close", "app_shutdown", "resource_limit", "agent_failure", "dependency_contract_failure" }))
                    return error.Invalid;
        }
    }
    if (active_count > 1 or ((task.active_operation == null) != (active_count == 0)) or
        (task.archived and active_count != 0))
        return error.Invalid;
    if (task.active_operation) |operation| {
        if (operation.id == 0 or !oneOf(operation.kind, &.{ "run", "compact" }))
            return error.Invalid;
        if (std.mem.eql(u8, operation.kind, "run")) {
            const run = findRun(task.runs, operation.id) orelse return error.Invalid;
            if (terminalRunPhase(run.phase)) return error.Invalid;
        } else {
            const compact = findCompact(task.compacts, operation.id) orelse
                return error.Invalid;
            if (terminalCompactPhase(compact.phase)) return error.Invalid;
        }
    }
    for (task.ui_history, 0..) |record, index| {
        if (record.request_id == 0 or record.run_id == 0 or record.order == 0 or
            (record.after_output_count orelse 0) > limits.max_commentary_segments_per_run + 1 or
            !oneOf(record.kind, &.{"permission"}) or
            !oneOf(record.state, &.{ "allowed_once", "allowed_always", "denied", "denied_session", "cancelled", "unanswered", "skipped_for_input" }) or
            !validText(record.detail, 512, true) or findRun(task.runs, record.run_id) == null)
            return error.Invalid;
        if (!validText(record.agent_request_id, 128, true)) return error.Invalid;
        // The call is reported after it was asked about.
        if (record.tool_order) |order| if (order <= record.order) return error.Invalid;
        try validateReviewAudit(record, task);
        if (record.permission) |permission| {
            if (!std.mem.eql(u8, record.kind, "permission") or
                !std.mem.eql(u8, record.agent_request_id, permission.request_id) or
                !validText(permission.request_id, 128, false) or
                !validText(permission.matched_rule_id, 128, true) or
                !validText(permission.tool_namespace, 32, false) or
                !validText(permission.tool_name, 128, false) or
                !validText(permission.tool_binding, 128, false) or
                !validText(permission.canonical_arguments_digest, 128, true) or
                !validText(permission.decision, 16, false) or
                !validText(permission.source, 64, false) or
                !oneOf(permission.tool_namespace, &.{ "builtin", "host", "mcp" }) or
                !oneOf(permission.decision, &.{ "allow", "ask", "deny" }) or
                !oneOf(permission.source, &.{ "core_safety", "active_skill", "explicit_deny", "session_deny", "explicit_ask", "explicit_allow", "session_allow", "builtin_classification", "mode_fallback", "callback" }))
                return error.Invalid;
            if (permission.callback_outcome) |outcome|
                if (!oneOf(outcome, &.{ "answered", "user_cancelled", "unavailable", "contract_failure" }))
                    return error.Invalid;
        }
        for (task.ui_history[0..index]) |previous|
            if (previous.request_id == record.request_id or
                (previous.run_id == record.run_id and previous.order == record.order))
                return error.Invalid;
    }
    for (task.runs) |run| {
        var max_activity_order: u64 = 0;
        var thinking_bytes: usize = 0;
        for (run.thinking) |block| {
            if (block.after_output_count > limits.max_commentary_segments_per_run + 1 or block.order <= max_activity_order or block.bytes == 0 or block.bytes < block.text.len or
                !validText(block.text, task_state.thinking_block_limit, true)) return error.Invalid;
            max_activity_order = block.order;
            thinking_bytes += block.text.len;
            if (thinking_bytes > task_state.thinking_run_limit) return error.Invalid;
        }
        for (run.tools) |tool| max_activity_order = @max(max_activity_order, tool.order);
        for (task.ui_history) |record| {
            if (record.run_id == run.id)
                max_activity_order = @max(max_activity_order, record.tool_order orelse record.order);
        }
        if (run.next_activity_order <= max_activity_order) return error.Invalid;
    }
}

fn validateReviewAudit(record: UiRecordWire, task: TaskWire) error{Invalid}!void {
    if (record.review_authority) |authority| {
        if (!std.mem.eql(u8, record.answered_by orelse "", "reviewer") or authority.approval_revision == 0 or
            authority.approval_revision > task.approval_revision or authority.policy_generation == 0) return error.Invalid;
        if (record.permission) |permission| if (authority.policy_generation != permission.policy_generation) return error.Invalid;
    }
    if (record.review) |review| {
        const outcome = parseEnum(task_state.UiRecord.ReviewOutcome, review.outcome) orelse return error.Invalid;
        if (review.cause) |cause| _ = parseEnum(task_state.UiRecord.ReviewCause, cause) orelse return error.Invalid;
        if (review.reason) |reason| {
            if (!validText(reason, 512, false) or std.mem.trim(u8, reason, " \t\r\n").len == 0) return error.Invalid;
            for (reason) |byte| if (byte < 0x20 or byte == 0x7f) return error.Invalid;
        }
        if ((outcome == .failed or outcome == .not_started or outcome == .superseded) and review.reason != null) return error.Invalid;
        if ((outcome == .allow_once or outcome == .deny or outcome == .needs_user) and review.reason == null) return error.Invalid;
        // A request that never reached the reviewer has no review time and
        // no usage; one that was superseded ended before any reply counted.
        if (outcome == .not_started and (review.duration_ms != null or review.usage != null)) return error.Invalid;
        if (outcome == .superseded and (review.cause != null or review.usage != null)) return error.Invalid;
        // The reviewer's own decisions and concerns are replies: they
        // report what they used whenever a duration is known (version 28 on).
        if ((outcome == .allow_once or outcome == .deny or outcome == .needs_user) and review.duration_ms != null and review.usage == null) return error.Invalid;
        // Superseded: something other than the reviewer ended the request
        // first, a person's answer or nobody's (a stop, a close, or an
        // unattended Run's request released unanswered). The reviewer's own
        // answers carry its decision and policy answers carry no review,
        // both checked here and below, so no attribution check of its own.
        if (record.answered_by != null and std.mem.eql(u8, record.answered_by.?, "reviewer")) {
            if (!std.mem.eql(u8, review.outcome, if (std.mem.eql(u8, record.state, "denied")) "deny" else "allow_once")) return error.Invalid;
            if (record.review_reason == null or review.reason == null or !std.mem.eql(u8, record.review_reason.?, review.reason.?)) return error.Invalid;
        }
    }
    if (record.grant_id) |id| if (id == 0) return error.Invalid;
    const basis = if (record.policy_basis) |value| parseEnum(task_state.UiRecord.PolicyBasis, value) orelse return error.Invalid else null;
    if ((basis != null) != std.mem.eql(u8, record.answered_by orelse "", "policy")) return error.Invalid;
    const source = record.answered_by orelse {
        if (record.review_reason != null or record.grant_id != null) return error.Invalid;
        // Nobody answered: only an unattended Run's wait ends that way.
        if (std.mem.eql(u8, record.state, "unanswered")) {
            const run = findRun(task.runs, record.run_id) orelse return error.Invalid;
            if (!std.mem.eql(u8, run.permission_interaction, "noninteractive")) return error.Invalid;
        }
        return;
    };
    if (oneOf(record.state, &.{ "unanswered", "skipped_for_input" })) return error.Invalid;
    if (std.mem.eql(u8, source, "user")) {
        if (record.state.len == 0 or std.mem.eql(u8, record.state, "cancelled") or
            record.review_reason != null) return error.Invalid;
        // Only a remembered answer creates a grant.
        if (record.grant_id != null and !oneOf(record.state, &.{ "allowed_always", "denied_session" })) return error.Invalid;
        return;
    }
    if (std.mem.eql(u8, source, "policy")) {
        // Answered by MetaWork's decision layer: from a grant, or a hard
        // limit (no grant). Never remembered, never reviewed.
        if (!oneOf(record.state, &.{ "allowed_once", "denied" }) or record.review_reason != null or
            record.review != null or record.review_authority != null) return error.Invalid;
        switch (basis.?) {
            .grant => if (record.grant_id == null) return error.Invalid,
            .hard_limit => if (record.grant_id != null or !std.mem.eql(u8, record.state, "denied")) return error.Invalid,
            .user_named_host => if (record.grant_id != null or !std.mem.eql(u8, record.state, "allowed_once")) return error.Invalid,
        }
        return;
    }
    if (record.grant_id != null) return error.Invalid;
    if (!std.mem.eql(u8, source, "reviewer") or
        !oneOf(record.state, &.{ "allowed_once", "denied" })) return error.Invalid;
    const run = findRun(task.runs, record.run_id) orelse return error.Invalid;
    if (record.review_authority == null and !std.mem.eql(u8, run.permission_profile, "approval_required")) return error.Invalid;
    // In an unattended Run the reviewer never denies: a step it would
    // refuse goes to a person, so only its allowances are its answers.
    if (std.mem.eql(u8, run.permission_interaction, "noninteractive") and
        !std.mem.eql(u8, record.state, "allowed_once")) return error.Invalid;
    const reason = record.review_reason orelse return error.Invalid;
    if (!validText(reason, task_state.ui_record_detail_capacity, false) or
        std.mem.trim(u8, reason, " \t\r\n").len == 0) return error.Invalid;
    for (reason) |byte| if (byte < 0x20 or byte == 0x7f) return error.Invalid;
}

fn validPermissionProfile(value: []const u8) bool {
    return oneOf(value, &.{ "approval_required", "full_access" });
}

fn validPermissionInteraction(value: []const u8) bool {
    return oneOf(value, &.{ "interactive", "noninteractive" });
}

fn validRunTerminalState(phase: []const u8, outcome: ?[]const u8) bool {
    const run_phase = parseEnum(task_state.RunPhase, phase) orelse return false;
    const run_outcome = parseEnum(task_state.RunOutcome, outcome orelse return false) orelse return false;
    return terminal_rules.phaseOutcomeLegal(run_phase, run_outcome);
}

fn validateRunInput(input: RunInputWire, limits: Limits) !void {
    const goal = std.mem.eql(u8, input.kind, "goal");
    if (goal != (input.goal_run_id != null)) return error.Invalid;
    // Writing records it as true and leaves the field out otherwise.
    if (input.goal_open) |open|
        if (!open or input.skill_id != null or !oneOf(input.kind, &.{ "text", "multimodal" })) return error.Invalid;
    if (goal or std.mem.eql(u8, input.kind, "retry")) {
        if (input.text != null or input.skill_id != null or input.catalog_revision != null or
            input.invocation_name != null or input.display_name != null or
            input.argument_values != null or input.attachments != null or input.redacted or input.quotes != null)
            return error.Invalid;
        return;
    }
    try validateQuotes(input.quotes, agent.max_submitted_inputs, limits);
    if (std.mem.eql(u8, input.kind, "text")) {
        if (input.skill_id != null or input.catalog_revision != null or
            input.invocation_name != null or input.display_name != null or
            input.argument_values != null or input.attachments != null)
            return error.Invalid;
        if (!validText(input.text orelse return error.Invalid, limits.max_user_message_bytes, false))
            return error.Invalid;
        return;
    }
    if (std.mem.eql(u8, input.kind, "multimodal")) {
        // A selected Skill (#201) names itself with all four identity fields;
        // a multimodal message never carries Skill arguments.
        if (input.argument_values != null) return error.Invalid;
        if (input.skill_id) |skill_id| {
            if (!validText(skill_id, limits.max_tool_field_bytes, false) or
                !validText(input.catalog_revision orelse return error.Invalid, limits.max_tool_field_bytes, false) or
                !validText(input.invocation_name orelse return error.Invalid, limits.max_tool_field_bytes, false) or
                !validText(input.display_name orelse return error.Invalid, limits.max_tool_field_bytes, false))
                return error.Invalid;
        } else if (input.catalog_revision != null or input.invocation_name != null or input.display_name != null)
            return error.Invalid;
        if (input.text) |text|
            if (!validText(text, limits.max_user_message_bytes, false))
                return error.Invalid;
        const items = input.attachments orelse return error.Invalid;
        if (items.len == 0 or items.len > limits.max_attachments_per_run)
            return error.Invalid;
        for (items) |item| {
            if (!validText(item.display_name, limits.max_tool_field_bytes, false) or
                item.size_bytes == 0)
                return error.Invalid;
            if (std.mem.eql(u8, item.kind, "image")) {
                const format = item.format orelse return error.Invalid;
                if (!oneOf(format, &.{ "png", "jpeg", "webp" })) return error.Invalid;
            } else if (!std.mem.eql(u8, item.kind, "file") or item.format != null) {
                return error.Invalid;
            }
        }
        return;
    }
    if (!std.mem.eql(u8, input.kind, "skill") or input.text != null or
        input.attachments != null)
        return error.Invalid;
    if (!validText(input.skill_id orelse return error.Invalid, limits.max_tool_field_bytes, false) or
        !validText(input.catalog_revision orelse return error.Invalid, limits.max_tool_field_bytes, false) or
        !validText(input.invocation_name orelse return error.Invalid, limits.max_tool_field_bytes, false) or
        !validText(input.display_name orelse return error.Invalid, limits.max_tool_field_bytes, false))
        return error.Invalid;
    const values = input.argument_values orelse return error.Invalid;
    if (values.len > 64) return error.Invalid;
    for (values) |value|
        if (!validText(value, limits.max_user_message_bytes, true))
            return error.Invalid;
}

fn validBinding(binding: BindingWire, max: usize) bool {
    return validText(binding.model, max, false);
}

fn validText(value: []const u8, max: usize, allow_empty: bool) bool {
    return (allow_empty or value.len != 0) and value.len <= max and
        std.unicode.utf8ValidateSlice(value);
}

fn validFileChangeId(
    value: []const u8,
    task_id: u64,
    run_generation: u64,
    order: u64,
) bool {
    var storage: [task_state.file_change_product_id_capacity]u8 = undefined;
    const expected = std.fmt.bufPrint(
        &storage,
        "change-{d}-{d}-{d}",
        .{ task_id, run_generation, order },
    ) catch return false;
    return std.mem.eql(u8, value, expected);
}

test "persisted file change identity must match its product route" {
    try std.testing.expect(validFileChangeId("change-7-3-19", 7, 3, 19));
    try std.testing.expect(!validFileChangeId("change-7-3-18", 7, 3, 19));
    try std.testing.expect(!validFileChangeId("opaque", 7, 3, 19));
}

fn validCommentaryEnds(
    assistant: []const u8,
    ends: []const u64,
    expected_end: usize,
) bool {
    var previous: usize = 0;
    for (ends) |end_wire| {
        const end = std.math.cast(usize, end_wire) orelse return false;
        if (end < previous or end > assistant.len or
            !std.unicode.utf8ValidateSlice(assistant[previous..end]))
            return false;
        previous = end;
    }
    return previous == expected_end;
}

fn oneOf(value: []const u8, options: []const []const u8) bool {
    for (options) |option| if (std.mem.eql(u8, value, option)) return true;
    return false;
}

fn isLowerHex(value: []const u8) bool {
    for (value) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f'))
        return false;
    return true;
}

fn terminalRunPhase(phase: []const u8) bool {
    return oneOf(phase, &.{ "completed", "stopped", "cancelled", "interrupted", "failed" });
}

fn terminalCompactPhase(phase: []const u8) bool {
    return oneOf(phase, &.{ "compacted", "no_change", "degraded", "aborted", "interrupted", "failed" });
}

fn findWorkspace(items: []const WorkspaceWire, id: u64) ?WorkspaceWire {
    for (items) |item| if (item.id == id) return item;
    return null;
}

fn findRun(items: []const RunWire, id: u64) ?RunWire {
    for (items) |item| if (item.id == id) return item;
    return null;
}

fn findCompact(items: []const CompactWire, id: u64) ?CompactWire {
    for (items) |item| if (item.id == id) return item;
    return null;
}

test "task store hard cut rejects retired JSON envelopes" {
    const retired =
        \\{"schema_version":1,"next_workspace_id":1,"next_workspace_recent_order":1,"next_task_id":1,"next_task_recent_order":1,"workspaces":[],"tasks":[]}
    ;
    try std.testing.expectError(error.TaskStoreCorrupt, decode(std.testing.allocator, retired, testLimits()));
}

test "task store hard cut rejects the retired provider binding" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 1,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
    }};
    var tasks = [_]TaskWire{.{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "task",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{
            .epoch = 1,
            .execution_generation = 1,
            .protocol = "openai_chat_completions",
            .model = "gpt-test",
        },
        .next_run_generation = 0,
        .active_operation = null,
        .runs = &.{},
        .compacts = &.{},
        .ui_history = &.{},
    }};
    var bytes: [64 * 1024]u8 = undefined;
    const encoded = try encode(&bytes, .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, testLimits());
    const protocol_field = "\"protocol\"";
    const provider_field = "\"provider\"";
    const field_index = std.mem.indexOf(u8, encoded, protocol_field) orelse
        return error.TestUnexpectedResult;
    @memcpy(
        bytes[field_index .. field_index + protocol_field.len],
        provider_field,
    );

    var frame_offset: usize = 0;
    var task_frame_found = false;
    while (frame_offset + frame_header_bytes <= encoded.len) {
        const header: *[frame_header_bytes]u8 = @ptrCast(&bytes[frame_offset]);
        const payload_len = std.mem.readInt(u32, header[24..28], .little);
        const payload_start = frame_offset + frame_header_bytes;
        const payload_end = payload_start + payload_len;
        if (field_index >= payload_start and field_index < payload_end) {
            try std.testing.expectEqual(record_task, header[5]);
            std.mem.writeInt(
                u32,
                header[32..36],
                std.hash.Crc32.hash(bytes[payload_start..payload_end]),
                .little,
            );
            task_frame_found = true;
            break;
        }
        frame_offset = payload_end;
    }
    try std.testing.expect(task_frame_found);
    try std.testing.expectError(
        error.TaskStoreCorrupt,
        decode(std.testing.allocator, bytes[0..encoded.len], testLimits()),
    );
}

test "task store falls back to defaults when metadata is unreadable" {
    const RetiredMetaWire = struct {
        next_workspace_id: u64,
        next_workspace_recent_order: u64,
        next_task_id: u64,
        next_task_recent_order: u64,
    };
    var output: [1024]u8 = undefined;
    var offset: usize = 0;
    try appendRecord(&output, &offset, record_meta, 0, 0, RetiredMetaWire{
        .next_workspace_id = 1,
        .next_workspace_recent_order = 1,
        .next_task_id = 1,
        .next_task_recent_order = 1,
    });
    var recovered = try decodeRecovering(std.testing.allocator, output[0..offset], testLimits());
    defer recovered.deinit();
    try std.testing.expect(recovered.degraded);
    try std.testing.expectEqualStrings("approval_required", recovered.value.default_permission_profile);
    try std.testing.expectEqual(@as(?[]const u8, null), recovered.value.default_approval_mode);
    try std.testing.expectEqual(@as(u64, 1), recovered.value.next_task_id);
}

test "task store preserves history bound to an older Workspace epoch" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 2,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
    }};
    var tasks = [_]TaskWire{.{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
        .next_run_generation = 0,
        .active_operation = null,
        .runs = &.{},
        .compacts = &.{},
        .ui_history = &.{},
    }};
    var output: [64 * 1024]u8 = undefined;
    const state = try encode(&output, .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, testLimits());
    var parsed = try decode(std.testing.allocator, state, testLimits());
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 2), parsed.value.workspaces[0].epoch);
    try std.testing.expectEqual(@as(u64, 1), parsed.value.tasks[0].workspace_epoch);
}

test "framed imports arrive unpinned and a project pin needs its entry" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 1,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
        .project_entry = true,
    }};
    var tasks = [_]TaskWire{.{
        .id = 1,
        .recent_order = 1,
        .project_id = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "task",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
        .next_run_generation = 0,
        .active_operation = null,
        .runs = &.{},
        .compacts = &.{},
        .ui_history = &.{},
    }};
    var state: StateWire = .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    };
    var bytes: [64 * 1024]u8 = undefined;
    const encoded = try encode(&bytes, state, testLimits());
    var recovered = try decodeRecovering(std.testing.allocator, encoded, testLimits());
    defer recovered.deinit();
    try std.testing.expect(!recovered.value.tasks[0].pinned);
    try std.testing.expect(recovered.value.workspaces[0].project_entry);
    try std.testing.expect(!recovered.value.workspaces[0].project_pinned);

    tasks[0].pinned = true;
    workspaces[0].project_pinned = true;
    try std.testing.expect(try validateCandidate(std.testing.allocator, &state, testLimits()) == null);
    workspaces[0].project_entry = false;
    try std.testing.expect(try validateCandidate(std.testing.allocator, &state, testLimits()) != null);
    state.workspaces[0].project_pinned = false;
    try std.testing.expect(try validateCandidate(std.testing.allocator, &state, testLimits()) == null);
}

test "damaged metadata does not block valid Task recovery" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 1,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
    }};
    var tasks = [_]TaskWire{.{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "task",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
        .next_run_generation = 0,
        .active_operation = null,
        .runs = &.{},
        .compacts = &.{},
        .ui_history = &.{},
    }};
    var bytes: [64 * 1024]u8 = undefined;
    const encoded = try encode(&bytes, .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, testLimits());
    const metadata_payload_start = frame_header_bytes;
    bytes[metadata_payload_start] ^= 0xff;

    var recovered = try decodeRecovering(std.testing.allocator, bytes[0..encoded.len], testLimits());
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, 1), recovered.value.workspaces.len);
    try std.testing.expectEqual(@as(usize, 1), recovered.value.tasks.len);
    try std.testing.expectEqual(@as(u64, 2), recovered.value.next_task_id);
    try std.testing.expect(recovered.degraded);
}

test "damaged current-format frames recover an empty projection" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 1,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
    }};
    var tasks = [_]TaskWire{.{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "task",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
        .next_run_generation = 0,
        .active_operation = null,
        .runs = &.{},
        .compacts = &.{},
        .ui_history = &.{},
    }};
    var bytes: [64 * 1024]u8 = undefined;
    const encoded = try encode(&bytes, .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, testLimits());
    var cursor: usize = 0;
    while (cursor < encoded.len) {
        try std.testing.expectEqualStrings(frame_magic, encoded[cursor .. cursor + 4]);
        const payload_len = std.mem.readInt(
            u32,
            @as(*const [4]u8, @ptrCast(encoded[cursor + 24 .. cursor + 28].ptr)),
            .little,
        );
        bytes[cursor + frame_header_bytes] ^= 0xff;
        cursor += frame_header_bytes + payload_len;
    }

    var recovered = try decodeRecovering(std.testing.allocator, bytes[0..encoded.len], testLimits());
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, 0), recovered.value.workspaces.len);
    try std.testing.expectEqual(@as(usize, 0), recovered.value.tasks.len);
    try std.testing.expectEqual(@as(u64, 2), recovered.value.next_task_id);
    try std.testing.expect(recovered.degraded);
    try std.testing.expectEqual(@as(usize, 1), recovered.dropped_workspaces);
    try std.testing.expectEqual(@as(usize, 1), recovered.dropped_tasks);
}

test "a Task frame dropped without its number is a lost record; one kept as a failure is not" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 1,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
    }};
    var tasks = [_]TaskWire{.{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "task",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
        .next_run_generation = 0,
        .active_operation = null,
        .runs = &.{},
        .compacts = &.{},
        .ui_history = &.{},
    }};
    var bytes: [64 * 1024]u8 = undefined;
    const encoded = try encode(&bytes, .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, testLimits());
    var task_frame: ?usize = null;
    var cursor: usize = 0;
    while (cursor < encoded.len) {
        if (bytes[cursor + 5] == record_task) task_frame = cursor;
        const payload_len = std.mem.readInt(u32, @as(*const [4]u8, @ptrCast(encoded[cursor + 24 .. cursor + 28].ptr)), .little);
        cursor += frame_header_bytes + payload_len;
    }
    const frame = task_frame.?;
    {
        var clean = try decodeRecovering(std.testing.allocator, encoded, testLimits());
        defer clean.deinit();
        try std.testing.expect(!clean.lost_records);
    }
    // A damaged payload under an intact header: Task 1 is still named, by a
    // failure record.
    bytes[frame + frame_header_bytes] ^= 0xff;
    {
        var named = try decodeRecovering(std.testing.allocator, bytes[0..encoded.len], testLimits());
        defer named.deinit();
        try std.testing.expect(!named.lost_records);
        try std.testing.expectEqual(@as(usize, 1), named.value.failures.len);
        try std.testing.expectEqual(@as(u64, 1), named.value.failures[0].task_id);
    }
    bytes[frame + frame_header_bytes] ^= 0xff;
    // A damaged header: nothing names the Task any more.
    bytes[frame + 8] ^= 0xff;
    var lost = try decodeRecovering(std.testing.allocator, bytes[0..encoded.len], testLimits());
    defer lost.deinit();
    try std.testing.expect(lost.lost_records);
    try std.testing.expectEqual(@as(usize, 0), lost.value.tasks.len);
    try std.testing.expectEqual(@as(usize, 0), lost.value.failures.len);
}

test "one damaged Task frame does not poison surviving history" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 1,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
    }};
    var tasks = [_]TaskWire{
        .{
            .id = 1,
            .recent_order = 1,
            .workspace_id = 1,
            .workspace_epoch = 1,
            .workspace_root = "/tmp/repo",
            .title = "first",
            .title_redacted = false,
            .archived = false,
            .permission_profile = "approval_required",
            .permission_interaction = "interactive",
            .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
            .next_run_generation = 0,
            .active_operation = null,
            .runs = &.{},
            .compacts = &.{},
            .ui_history = &.{},
        },
        .{
            .id = 2,
            .recent_order = 2,
            .workspace_id = 1,
            .workspace_epoch = 1,
            .workspace_root = "/tmp/repo",
            .title = "second",
            .title_redacted = false,
            .archived = false,
            .permission_profile = "approval_required",
            .permission_interaction = "interactive",
            .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
            .next_run_generation = 0,
            .active_operation = null,
            .runs = &.{},
            .compacts = &.{},
            .ui_history = &.{},
        },
    };
    var bytes: [64 * 1024]u8 = undefined;
    const encoded = try encode(&bytes, .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 3,
        .next_task_recent_order = 3,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, testLimits());
    var task_frame_count: usize = 0;
    var cursor: usize = 0;
    while (cursor < encoded.len) {
        try std.testing.expectEqualStrings(frame_magic, encoded[cursor .. cursor + 4]);
        const kind = encoded[cursor + 5];
        const payload_len = std.mem.readInt(
            u32,
            @as(*const [4]u8, @ptrCast(encoded[cursor + 24 .. cursor + 28].ptr)),
            .little,
        );
        if (kind == record_task) {
            task_frame_count += 1;
            if (task_frame_count == 2) {
                const payload_start = cursor + frame_header_bytes;
                bytes[payload_start] ^= 0xff;
                break;
            }
        }
        cursor += frame_header_bytes + payload_len;
    }
    try std.testing.expectEqual(@as(usize, 2), task_frame_count);
    var recovered = try decodeRecovering(std.testing.allocator, bytes[0..encoded.len], testLimits());
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, 1), recovered.value.tasks.len);
    try std.testing.expectEqual(@as(u64, 1), recovered.value.tasks[0].id);
    try std.testing.expectEqual(@as(u64, 3), recovered.value.next_task_id);
    try std.testing.expect(recovered.degraded);
    try std.testing.expectEqual(@as(usize, 1), recovered.dropped_tasks);
    try std.testing.expectEqual(@as(usize, 1), recovered.value.failures.len);
    try std.testing.expectEqual(@as(u64, 2), recovered.value.failures[0].task_id);
    try std.testing.expectEqualStrings("payload_checksum", recovered.value.failures[0].reason);
}

fn unreadableTestTask(id: u64, workspace_id: u64, root: []const u8) TaskWire {
    return .{
        .id = id,
        .recent_order = id,
        .workspace_id = workspace_id,
        .workspace_epoch = 1,
        .workspace_root = root,
        .title = "kept",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
        .next_run_generation = 0,
        .active_operation = null,
        .runs = &.{},
        .compacts = &.{},
        .ui_history = &.{},
    };
}

fn unreadableTestMeta() MetaWire {
    return .{
        .default_permission_profile = "approval_required",
        .next_workspace_id = 3,
        .next_workspace_recent_order = 2,
        .next_task_id = 3,
        .next_task_recent_order = 3,
    };
}

test "a Task with unknown fields is restored read-only and written back unchanged" {
    const workspace = LegacyWorkspaceWire{ .id = 1, .epoch = 1, .kind = "manual", .canonical_root = "/tmp/repo", .display_name = "repo", .visible = true, .recent_order = 1 };
    var json_buffer: [4096]u8 = undefined;
    var json_writer = std.Io.Writer.fixed(&json_buffer);
    try std.json.Stringify.value(unreadableTestTask(1, 1, "/tmp/repo"), .{}, &json_writer);
    const json = json_writer.buffered();
    var payload_buffer: [4096]u8 = undefined;
    const payload = try std.fmt.bufPrint(&payload_buffer, "{{\"newer_field\":1,{s}", .{json[1..]});

    var output: [16 * 1024]u8 = undefined;
    var offset: usize = 0;
    try appendRecord(&output, &offset, record_meta, 0, 0, unreadableTestMeta());
    try appendRecord(&output, &offset, record_workspace, workspace.id, workspace.recent_order, workspace);
    try appendRawRecord(&output, &offset, record_task, 1, 1, payload);

    var recovered = try decodeRecovering(std.testing.allocator, output[0..offset], testLimits());
    defer recovered.deinit();
    try std.testing.expect(recovered.degraded);
    try std.testing.expectEqual(@as(usize, 1), recovered.value.tasks.len);
    try std.testing.expectEqual(@as(usize, 0), recovered.preserved.retained.len);
    try std.testing.expectEqual(@as(usize, 1), recovered.preserved.read_only_tasks.len);
    try std.testing.expectEqualStrings(payload, recovered.preserved.read_only_tasks[0].payload);

    var encoded_buffer: [16 * 1024]u8 = undefined;
    const encoded = try encodePreserving(&encoded_buffer, recovered.value, recovered.preserved, testLimits());
    try std.testing.expect(std.mem.indexOf(u8, encoded, payload) != null);
    var reread = try decodeRecovering(std.testing.allocator, encoded, testLimits());
    defer reread.deinit();
    try std.testing.expectEqual(@as(usize, 1), reread.preserved.read_only_tasks.len);
    try std.testing.expectEqualStrings(payload, reread.preserved.read_only_tasks[0].payload);
}

test "an unrestorable Task and its automatic Workspace are written back unchanged" {
    const manual = LegacyWorkspaceWire{ .id = 1, .epoch = 1, .kind = "manual", .canonical_root = "/tmp/repo", .display_name = "repo", .visible = true, .recent_order = 1 };
    const automatic = LegacyWorkspaceWire{ .id = 2, .epoch = 1, .kind = "automatic", .canonical_root = "/tmp/auto", .display_name = "auto", .visible = false, .recent_order = 0 };
    var json_buffer: [4096]u8 = undefined;
    var json_writer = std.Io.Writer.fixed(&json_buffer);
    try std.json.Stringify.value(unreadableTestTask(1, 2, "/tmp/auto"), .{}, &json_writer);
    const json = json_writer.buffered();
    // A required field is gone, so not even the lenient decode can read it.
    var payload_buffer: [4096]u8 = undefined;
    const removed = std.mem.replace(u8, json, "\"title\":\"kept\",", "", &payload_buffer);
    try std.testing.expectEqual(@as(usize, 1), removed);
    const payload = payload_buffer[0 .. json.len - "\"title\":\"kept\",".len];
    var automatic_buffer: [1024]u8 = undefined;
    var automatic_writer = std.Io.Writer.fixed(&automatic_buffer);
    try std.json.Stringify.value(automatic, .{}, &automatic_writer);
    const automatic_payload = automatic_writer.buffered();

    var output: [16 * 1024]u8 = undefined;
    var offset: usize = 0;
    try appendRecord(&output, &offset, record_meta, 0, 0, unreadableTestMeta());
    try appendRecord(&output, &offset, record_workspace, manual.id, manual.recent_order, manual);
    try appendRawRecord(&output, &offset, record_workspace, automatic.id, automatic.recent_order, automatic_payload);
    try appendRawRecord(&output, &offset, record_task, 1, 1, payload);
    try appendRecord(&output, &offset, record_task, 2, 2, unreadableTestTask(2, 1, "/tmp/repo"));

    var recovered = try decodeRecovering(std.testing.allocator, output[0..offset], testLimits());
    defer recovered.deinit();
    try std.testing.expect(recovered.degraded);
    try std.testing.expectEqual(@as(usize, 1), recovered.value.workspaces.len);
    try std.testing.expectEqual(@as(usize, 1), recovered.value.tasks.len);
    try std.testing.expectEqual(@as(u64, 2), recovered.value.tasks[0].id);
    try std.testing.expectEqual(@as(usize, 2), recovered.preserved.retained.len);

    var encoded_buffer: [16 * 1024]u8 = undefined;
    const encoded = try encodePreserving(&encoded_buffer, recovered.value, recovered.preserved, testLimits());
    try std.testing.expect(std.mem.indexOf(u8, encoded, payload) != null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, automatic_payload) != null);
    var reread = try decodeRecovering(std.testing.allocator, encoded, testLimits());
    defer reread.deinit();
    try std.testing.expectEqual(@as(usize, 2), reread.preserved.retained.len);
    try std.testing.expectEqual(@as(usize, 1), reread.value.tasks.len);
    try std.testing.expectEqual(@as(u64, 3), reread.value.next_task_id);
}

test "a retired PDF Task is isolated without blocking valid Task recovery" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 1,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
    }};
    var legacy_attachments = [_]AttachmentWire{.{
        .kind = "pdf",
        .format = "pdf",
        .display_name = "legacy.pdf",
        .size_bytes = 128,
        .redacted = false,
    }};
    var legacy_runs = [_]RunWire{.{
        .id = 1,
        .coverage = "excluded",
        .generation = 1,
        .execution_generation = 1,
        .execution_protocol = "openai_chat_completions",
        .execution_model = "m",
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .input = .{
            .kind = "multimodal",
            .text = "legacy",
            .skill_id = null,
            .catalog_revision = null,
            .invocation_name = null,
            .display_name = null,
            .argument_values = null,
            .attachments = &legacy_attachments,
            .redacted = false,
        },
        .assistant = "done",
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
    }};
    var tasks = [_]TaskWire{
        .{
            .id = 1,
            .recent_order = 1,
            .workspace_id = 1,
            .workspace_epoch = 1,
            .workspace_root = "/tmp/repo",
            .title = "legacy PDF",
            .title_redacted = false,
            .archived = false,
            .permission_profile = "approval_required",
            .permission_interaction = "interactive",
            .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
            .next_run_generation = 1,
            .active_operation = null,
            .runs = &legacy_runs,
            .compacts = &.{},
            .ui_history = &.{},
        },
        .{
            .id = 2,
            .recent_order = 2,
            .workspace_id = 1,
            .workspace_epoch = 1,
            .workspace_root = "/tmp/repo",
            .title = "valid",
            .title_redacted = false,
            .archived = false,
            .permission_profile = "approval_required",
            .permission_interaction = "interactive",
            .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
            .next_run_generation = 0,
            .active_operation = null,
            .runs = &.{},
            .compacts = &.{},
            .ui_history = &.{},
        },
    };
    var bytes: [64 * 1024]u8 = undefined;
    const encoded = try encodeUncheckedImpl(&bytes, .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 3,
        .next_task_recent_order = 3,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, .{});

    var recovered = try decodeRecovering(std.testing.allocator, encoded, testLimits());
    defer recovered.deinit();
    try std.testing.expect(recovered.degraded);
    try std.testing.expectEqual(@as(usize, 0), recovered.dropped_tasks);
    try std.testing.expectEqual(@as(usize, 1), recovered.value.tasks.len);
    try std.testing.expectEqual(@as(u64, 2), recovered.value.tasks[0].id);
    try std.testing.expectEqual(@as(usize, 0), recovered.value.failures.len);
    try std.testing.expectEqual(@as(usize, 1), recovered.preserved.retained.len);
    try std.testing.expectEqual(RetainedKind.task, recovered.preserved.retained[0].kind);
    try std.testing.expectEqual(@as(u64, 1), recovered.preserved.retained[0].id);
}

test "corrupt Task identity cannot manufacture a global failure" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 1,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
    }};
    var tasks = [_]TaskWire{.{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "first",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
        .next_run_generation = 0,
        .active_operation = null,
        .runs = &.{},
        .compacts = &.{},
        .ui_history = &.{},
    }};
    var bytes: [64 * 1024]u8 = undefined;
    const encoded = try encode(&bytes, .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, testLimits());
    var cursor: usize = 0;
    while (cursor < encoded.len) {
        const kind = encoded[cursor + 5];
        const payload_len = std.mem.readInt(
            u32,
            @as(*const [4]u8, @ptrCast(encoded[cursor + 24 .. cursor + 28].ptr)),
            .little,
        );
        if (kind == record_task) {
            std.mem.writeInt(
                u64,
                @as(*[8]u8, @ptrCast(bytes[cursor + 8 .. cursor + 16].ptr)),
                0,
                .little,
            );
            std.mem.writeInt(
                u32,
                @as(*[4]u8, @ptrCast(bytes[cursor + 28 .. cursor + 32].ptr)),
                std.hash.Crc32.hash(bytes[cursor .. cursor + 28]),
                .little,
            );
            break;
        }
        cursor += frame_header_bytes + payload_len;
    }
    var recovered = try decodeRecovering(std.testing.allocator, bytes[0..encoded.len], testLimits());
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, 0), recovered.value.tasks.len);
    try std.testing.expectEqual(@as(u64, 2), recovered.value.next_task_id);
    try std.testing.expect(recovered.degraded);
    try std.testing.expectEqual(@as(usize, 1), recovered.dropped_tasks);
    try std.testing.expectEqual(@as(usize, 0), recovered.value.failures.len);
}

test "task store round-trips immutable per-run execution generations and protocols across binding adoption" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 1,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
    }};
    var runs: [2]RunWire = undefined;
    runs[0] = .{
        .id = 1,
        .coverage = "covered",
        .generation = 1,
        .execution_generation = 13,
        .execution_protocol = "anthropic_messages",
        .execution_model = "model",
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .input = .{
            .kind = "text",
            .text = "before adoption",
            .skill_id = null,
            .catalog_revision = null,
            .invocation_name = null,
            .display_name = null,
            .argument_values = null,
            .redacted = false,
        },
        .assistant = "note done",
        .assistant_redacted = false,
        .commentary_ends = &.{5},
        .assistant_output_kind = "final",
        .assistant_output_start = 5,
        .elapsed_ms = 13_000,
        .submitted_at_unix_ms = 1_789_436_300_000,
        .finished_at_unix_ms = 1_789_436_313_000,
        .phase = "completed",
        .outcome = "completed",
        .cause = null,
        .usage = .{
            .input_tokens = 1,
            .output_tokens = 1,
            .cache_read_input_tokens = 0,
            .cache_creation_input_tokens = 0,
        },
        .tools = &.{},
        .diagnostic = "",
        .diagnostic_truncated = false,
        .diagnostic_redacted = false,
        .event_projection_failure = null,
        .next_activity_order = 1,
    };
    runs[1] = runs[0];
    runs[1].id = 2;
    runs[1].coverage = "excluded";
    runs[1].generation = 2;
    runs[1].execution_generation = 17;
    runs[1].execution_protocol = "openai_chat_completions";
    runs[1].input.text = "after adoption";
    runs[1].elapsed_ms = null;
    runs[1].submitted_at_unix_ms = null;
    runs[1].event_projection_failure = "dependency_contract_failure";
    var tasks = [_]TaskWire{.{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "task",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{
            .epoch = 2,
            .execution_generation = 17,
            .protocol = "openai_chat_completions",
            .model = "model",
        },
        .next_run_generation = 2,
        .active_operation = null,
        .runs = &runs,
        .compacts = &.{},
        .ui_history = &.{},
    }};
    var output: [64 * 1024]u8 = undefined;
    const bytes = try encode(&output, .{
        .default_permission_profile = "full_access",
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, testLimits());
    var retired_payload: [64 * 1024]u8 = undefined;
    @memcpy(retired_payload[0..bytes.len], bytes);
    var cursor: usize = 0;
    while (cursor < bytes.len) {
        const payload_len = std.mem.readInt(
            u32,
            @as(*const [4]u8, @ptrCast(retired_payload[cursor + 24 .. cursor + 28].ptr)),
            .little,
        );
        const payload_start = cursor + frame_header_bytes;
        const payload_end = payload_start + payload_len;
        if (retired_payload[cursor + 5] == record_task) {
            const field = std.mem.indexOf(
                u8,
                retired_payload[payload_start..payload_end],
                "\"coverage\"",
            ) orelse return error.TestUnexpectedResult;
            retired_payload[payload_start + field + "\"coverag".len] = 'X';
            std.mem.writeInt(
                u32,
                @as(*[4]u8, @ptrCast(retired_payload[cursor + 32 .. cursor + 36].ptr)),
                std.hash.Crc32.hash(retired_payload[payload_start..payload_end]),
                .little,
            );
            break;
        }
        cursor = payload_end;
    }
    try std.testing.expectError(
        error.TaskStoreCorrupt,
        decode(std.testing.allocator, retired_payload[0..bytes.len], testLimits()),
    );
    var decoded = try decode(std.testing.allocator, bytes, testLimits());
    defer decoded.deinit();
    try std.testing.expectEqualStrings(
        "full_access",
        decoded.value.default_permission_profile,
    );
    try std.testing.expectEqualStrings(
        "approval_required",
        decoded.value.tasks[0].permission_profile,
    );
    try std.testing.expectEqualStrings(
        "interactive",
        decoded.value.tasks[0].permission_interaction,
    );
    try std.testing.expectEqualStrings(
        "approval_required",
        decoded.value.tasks[0].runs[0].permission_profile,
    );
    try std.testing.expectEqualStrings(
        "interactive",
        decoded.value.tasks[0].runs[0].permission_interaction,
    );
    try std.testing.expectEqual(@as(u64, 17), decoded.value.tasks[0].binding.execution_generation);
    try std.testing.expectEqual(@as(u64, 13), decoded.value.tasks[0].runs[0].execution_generation);
    try std.testing.expectEqual(@as(u64, 17), decoded.value.tasks[0].runs[1].execution_generation);
    try std.testing.expectEqualStrings("anthropic_messages", decoded.value.tasks[0].runs[0].execution_protocol);
    try std.testing.expectEqualStrings("openai_chat_completions", decoded.value.tasks[0].runs[1].execution_protocol);
    try std.testing.expectEqualStrings("covered", decoded.value.tasks[0].runs[0].coverage);
    try std.testing.expectEqualStrings("excluded", decoded.value.tasks[0].runs[1].coverage);
    try std.testing.expectEqualStrings(
        "final",
        decoded.value.tasks[0].runs[0].assistant_output_kind.?,
    );
    try std.testing.expectEqual(@as(?u64, 5), decoded.value.tasks[0].runs[0].assistant_output_start);
    try std.testing.expectEqual(
        @as(?u64, 13_000),
        decoded.value.tasks[0].runs[0].elapsed_ms,
    );
    try std.testing.expectEqual(
        @as(?u64, null),
        decoded.value.tasks[0].runs[1].elapsed_ms,
    );
    try std.testing.expectEqual(
        @as(?u64, 1_789_436_300_000),
        decoded.value.tasks[0].runs[0].submitted_at_unix_ms,
    );
    try std.testing.expectEqual(
        @as(?u64, null),
        decoded.value.tasks[0].runs[1].submitted_at_unix_ms,
    );
    try std.testing.expectEqual(
        @as(?u64, 1_789_436_313_000),
        decoded.value.tasks[0].runs[0].finished_at_unix_ms,
    );
    try std.testing.expectEqualSlices(
        u64,
        &.{5},
        decoded.value.tasks[0].runs[0].commentary_ends,
    );
    try std.testing.expectEqualStrings(
        "dependency_contract_failure",
        decoded.value.tasks[0].runs[1].event_projection_failure.?,
    );
    // Different protocols require different execution identities. Neither a
    // current nor a historical generation may describe two protocols.
    const state: StateWire = .{
        .default_permission_profile = "full_access",
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    };
    runs[1].execution_protocol = "gemini_native";
    try std.testing.expectError(error.TaskStoreEncodeFailed, encode(&output, state, testLimits()));
    runs[1].execution_protocol = "openai_chat_completions";
    runs[0].execution_generation = 17;
    try std.testing.expectError(error.TaskStoreEncodeFailed, encode(&output, state, testLimits()));
    runs[0].execution_generation = 13;
    runs[1].execution_generation = 13;
    tasks[0].binding.execution_generation = 19;
    try std.testing.expectError(error.TaskStoreEncodeFailed, encode(&output, state, testLimits()));
}

test "task store rejects states that would violate the product contract" {
    var workspaces = [_]WorkspaceWire{.{
        .id = 1,
        .epoch = 1,
        .kind = "manual",
        .canonical_root = "/tmp/repo",
        .display_name = "repo",
        .visible = true,
        .recent_order = 1,
    }};
    var tools = [_]ToolWire{.{
        .id = "tool-1",
        .order = 1,
        .name = "Read",
        .input = "",
        .progress = "",
        .content = "done",
        .state = "completed",
        .is_error = false,
        .elapsed_ms = 1,
        .input_truncated = false,
        .progress_truncated = false,
        .content_truncated = false,
        .redacted = false,
    }};
    var runs = [_]RunWire{.{
        .id = 1,
        .coverage = "covered",
        .generation = 1,
        .execution_generation = 1,
        .execution_protocol = "openai_chat_completions",
        .execution_model = "model",
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .input = .{
            .kind = "text",
            .text = "inspect",
            .skill_id = null,
            .catalog_revision = null,
            .invocation_name = null,
            .display_name = null,
            .argument_values = null,
            .redacted = false,
        },
        .assistant = "done",
        .assistant_redacted = false,
        .commentary_ends = &.{},
        .assistant_output_kind = "final",
        .assistant_output_start = 0,
        .phase = "completed",
        .outcome = "completed",
        .cause = null,
        .usage = .{
            .input_tokens = 1,
            .output_tokens = 1,
            .cache_read_input_tokens = 0,
            .cache_creation_input_tokens = 0,
        },
        .tools = &tools,
        .diagnostic = "",
        .diagnostic_truncated = false,
        .diagnostic_redacted = false,
        .event_projection_failure = null,
        .next_activity_order = 3,
    }};
    var compacts = [_]CompactWire{.{
        .id = 2,
        .coverage = "covered",
        .after_run_id = 1,
        .phase = "compacted",
        .cause = null,
        .before_context_tokens = 10,
        .after_context_tokens = 5,
        .usage = .{
            .input_tokens = 0,
            .output_tokens = 0,
            .cache_read_input_tokens = 0,
            .cache_creation_input_tokens = 0,
        },
        .diagnostic = "",
        .diagnostic_truncated = false,
        .diagnostic_redacted = false,
    }};
    var ui_history = [_]UiRecordWire{.{
        .request_id = 1,
        .run_id = 1,
        .order = 2,
        .kind = "permission",
        .state = "allowed_once",
        .detail = "Read",
        .item_count = 0,
        .detail_truncated = false,
        .redacted = false,
    }};
    var tasks = [_]TaskWire{.{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "task",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{
            .epoch = 1,
            .execution_generation = 1,
            .protocol = "openai_chat_completions",
            .model = "model",
        },
        .next_run_generation = 1,
        .active_operation = null,
        .runs = &runs,
        .compacts = &compacts,
        .ui_history = &ui_history,
    }};
    var state: StateWire = .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    };
    try validate(std.testing.allocator, &state, testLimits());

    runs[0].coverage = "unknown";
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    runs[0].coverage = "covered";
    compacts[0].coverage = "unknown";
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    compacts[0].coverage = "covered";
    try validate(std.testing.allocator, &state, testLimits());

    tasks[0].completion_seen_run_id = 1;
    try validate(std.testing.allocator, &state, testLimits());
    tasks[0].completion_seen_run_id = 2;
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    tasks[0].completion_seen_run_id = 0;
    try validate(std.testing.allocator, &state, testLimits());

    runs[0].assistant = "note done";
    runs[0].assistant_output_start = 5;
    runs[0].commentary_ends = &.{5};
    try validate(std.testing.allocator, &state, testLimits());
    runs[0].commentary_ends = &.{ 3, 3, 5 };
    try validate(std.testing.allocator, &state, testLimits());
    runs[0].commentary_ends = &.{ 4, 3, 5 };
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    runs[0].commentary_ends = &.{4};
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    runs[0].assistant = "done";
    runs[0].assistant_output_start = 0;
    runs[0].commentary_ends = &.{};

    runs[0].assistant_output_start = 5;
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    runs[0].assistant_output_start = 0;

    runs[0].assistant_output_kind = null;
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    runs[0].assistant_output_kind = "final";

    runs[0].assistant = "好";
    runs[0].assistant_output_start = 1;
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    runs[0].assistant = "done";
    runs[0].assistant_output_start = 0;

    runs[0].assistant_output_kind = "commentary";
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    runs[0].assistant_output_kind = "final";

    runs[0].event_projection_failure = "unknown";
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    runs[0].event_projection_failure = null;

    tasks[0].completion_seen_run_id = 1;
    runs[0].event_projection_failure = "consumer_rejected";
    try validate(std.testing.allocator, &state, testLimits());
    runs[0].event_projection_failure = "dependency_contract_failure";
    runs[0].phase = "failed";
    runs[0].outcome = "dependency_contract_failure";
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    runs[0].phase = "completed";
    runs[0].outcome = "completed";
    tasks[0].completion_seen_run_id = 0;
    runs[0].event_projection_failure = null;

    var mixed_tasks = [_]TaskWire{ tasks[0], tasks[0] };
    mixed_tasks[1].id = 0;
    state.tasks = &mixed_tasks;
    var mixed_output: [64 * 1024]u8 = undefined;
    try std.testing.expectError(
        error.TaskStoreEncodeFailed,
        encode(&mixed_output, state, testLimits()),
    );
    const mixed_bytes = try testing.encodeUnchecked(&mixed_output, state);
    var recovered = try decodeRecovering(
        std.testing.allocator,
        mixed_bytes,
        testLimits(),
    );
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, 1), recovered.value.tasks.len);
    try std.testing.expectEqual(@as(usize, 1), recovered.preserved.retained.len);
    state.tasks = &tasks;

    workspaces[0].recent_order = 0;
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    workspaces[0].recent_order = 1;

    tasks[0].recent_order = 0;
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    tasks[0].recent_order = 1;

    runs[0].outcome = "failed";
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    runs[0].outcome = "completed";

    tools[0].state = "failed";
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    tools[0].state = "completed";

    compacts[0].after_run_id = 99;
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    compacts[0].after_run_id = 1;

    compacts[0].cause = "user_cancel";
    try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    compacts[0].cause = null;

    // A connector's tool keeps a name of 1 to 256 bytes that can be shown.
    tools[0].mcp_tool_name = "x" ** task_state.max_mcp_tool_name_bytes;
    try validate(std.testing.allocator, &state, testLimits());
    for ([_][]const u8{ "", " ", "a\nb", "\xff", "x" ** (task_state.max_mcp_tool_name_bytes + 1) }) |name| {
        tools[0].mcp_tool_name = name;
        try std.testing.expectError(error.Invalid, validate(std.testing.allocator, &state, testLimits()));
    }
    tools[0].mcp_tool_name = null;

    // An approval reusing a Tool order is an activity identity collision.
    ui_history[0].order = 1;
    try validate(std.testing.allocator, &state, testLimits());
    try std.testing.expectError(error.TaskStoreCorrupt, validateActivityIdentities(std.testing.allocator, tasks[0]));
    try std.testing.expectError(error.TaskStoreCorrupt, validateRestorableTask(std.testing.allocator, tasks[0], testLimits()));
    ui_history[0].order = 2;
    try validateActivityIdentities(std.testing.allocator, tasks[0]);
}

test "activity identities are checked with sets and never report memory as corruption" {
    const tool = ToolWire{
        .id = "tool-1",
        .order = 1,
        .name = "Read",
        .input = "",
        .progress = "",
        .content = "",
        .state = "completed",
        .is_error = false,
        .elapsed_ms = 1,
        .input_truncated = false,
        .progress_truncated = false,
        .content_truncated = false,
        .redacted = false,
    };
    var tools: [3]ToolWire = .{ tool, tool, tool };
    tools[1].id = "tool-2";
    tools[1].order = 2;
    tools[2].id = "tool-3";
    tools[2].order = 3;
    var changes = [_]FileChangeWire{.{ .id = "change-1-1-4", .order = 4, .kind = "modified", .status = "applied", .display_path = "a.txt", .from_display_path = null, .before_bytes = 1, .after_bytes = 2, .artifact = null, .diff_complete = false, .redacted = false }};
    var runs = [_]RunWire{.{
        .id = 1,
        .generation = 1,
        .coverage = "covered",
        .execution_generation = 1,
        .execution_protocol = "anthropic_messages",
        .execution_model = "model",
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .input = .{ .kind = "text", .text = "", .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .redacted = false },
        .assistant = "",
        .assistant_redacted = false,
        .commentary_ends = &.{},
        .assistant_output_kind = "final",
        .assistant_output_start = 0,
        .phase = "completed",
        .outcome = "completed",
        .cause = null,
        .usage = .{ .input_tokens = 0, .output_tokens = 0, .cache_read_input_tokens = 0, .cache_creation_input_tokens = 0 },
        .tools = &tools,
        .file_change_observation = "complete",
        .file_changes = &changes,
        .diagnostic = "",
        .diagnostic_truncated = false,
        .diagnostic_redacted = false,
        .event_projection_failure = null,
        .next_activity_order = 5,
    }};
    var ui_history = [_]UiRecordWire{.{ .request_id = 9, .run_id = 1, .order = 5, .kind = "permission", .state = "allowed_once", .detail = "", .item_count = 0, .detail_truncated = false, .redacted = false }};
    const task = TaskWire{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "anthropic_messages", .model = "model" },
        .next_run_generation = 2,
        .active_operation = null,
        .runs = &runs,
        .compacts = &.{},
        .ui_history = &ui_history,
    };
    try validateActivityIdentities(std.testing.allocator, task);

    // Each collision is found wherever it sits in the Run.
    tools[2].id = "tool-1";
    try std.testing.expectError(error.TaskStoreCorrupt, validateActivityIdentities(std.testing.allocator, task));
    tools[2].id = "tool-3";
    tools[2].order = 1;
    try std.testing.expectError(error.TaskStoreCorrupt, validateActivityIdentities(std.testing.allocator, task));
    tools[2].order = 3;
    changes[0].order = 2;
    try std.testing.expectError(error.TaskStoreCorrupt, validateActivityIdentities(std.testing.allocator, task));
    changes[0].order = 4;
    ui_history[0].order = 3;
    try std.testing.expectError(error.TaskStoreCorrupt, validateActivityIdentities(std.testing.allocator, task));
    // A File Change and an approval sharing an order was never checked.
    ui_history[0].order = 4;
    try validateActivityIdentities(std.testing.allocator, task);

    // Allocation failure is reported as memory, not as an invalid store.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, validateActivityIdentities(failing.allocator(), task));
    try std.testing.expectError(error.OutOfMemory, validateRestorableTask(failing.allocator(), task, testLimits()));
    tools[2].id = "tool-1";
    failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, validateActivityIdentities(failing.allocator(), task));
}

test "task file store holds one writer and atomically replaces bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var absolute_storage: [std.fs.max_path_bytes]u8 = undefined;
    const absolute_len = try tmp.dir.realPath(std.testing.io, &absolute_storage);
    const absolute = absolute_storage[0..absolute_len];
    var first = try FileStore.init(std.testing.io, absolute);
    defer first.deinit();
    try std.testing.expectError(
        error.WriterAlreadyActive,
        FileStore.init(std.testing.io, absolute),
    );
    try first.commit("{\"schema_version\":1}");
    try first.commit("{\"schema_version\":2}");
    const restored = (try first.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings("{\"schema_version\":2}", restored);
}

test "task file store recovery quarantines the previous canonical bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var absolute_storage: [std.fs.max_path_bytes]u8 = undefined;
    const absolute_len = try tmp.dir.realPath(std.testing.io, &absolute_storage);
    var store = try FileStore.init(
        std.testing.io,
        absolute_storage[0..absolute_len],
    );
    defer store.deinit();
    const previous = "{\"schema_version\":7}";
    const replacement = "{\"schema_version\":1}";
    try store.commit(previous);
    try store.recover(replacement);

    const restored = (try store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings(replacement, restored);

    var iterable = try tmp.dir.openDir(
        std.testing.io,
        ".",
        .{ .iterate = true, .follow_symlinks = false },
    );
    defer iterable.close(std.testing.io);
    var iterator = iterable.iterate();
    var quarantine_name: ?[]u8 = null;
    defer if (quarantine_name) |name| std.testing.allocator.free(name);
    while (try iterator.next(std.testing.io)) |entry| {
        if (entry.kind == .file and std.mem.startsWith(
            u8,
            entry.name,
            ".workbench-history.recovery.",
        )) {
            try std.testing.expect(quarantine_name == null);
            quarantine_name = try std.testing.allocator.dupe(u8, entry.name);
        }
    }
    const name = quarantine_name orelse return error.TestExpectedEqual;
    const quarantine = try no_follow_file.open(
        tmp.dir,
        std.testing.io,
        name,
        .{ .follow_symlinks = false },
    );
    defer quarantine.close(std.testing.io);
    var quarantine_bytes: [previous.len]u8 = undefined;
    try std.testing.expectEqual(
        @as(usize, previous.len),
        try quarantine.readPositionalAll(std.testing.io, &quarantine_bytes, 0),
    );
    try std.testing.expectEqualStrings(previous, &quarantine_bytes);
}

test "task file store recovery restores canonical after definite install failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var absolute_storage: [std.fs.max_path_bytes]u8 = undefined;
    const absolute_len = try tmp.dir.realPath(std.testing.io, &absolute_storage);
    var store = try FileStore.init(
        std.testing.io,
        absolute_storage[0..absolute_len],
    );
    defer store.deinit();
    const previous = "{\"schema_version\":7}";
    try store.commit(previous);
    testing.setRecoveryFault(&store, .install_failed);
    try std.testing.expectError(
        error.WriteFailed,
        store.recover("{\"schema_version\":1}"),
    );
    const restored = (try store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings(previous, restored);
}

test "interrupted task file store recovery never appears as first launch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var absolute_storage: [std.fs.max_path_bytes]u8 = undefined;
    const absolute_len = try tmp.dir.realPath(std.testing.io, &absolute_storage);
    {
        var store = try FileStore.init(
            std.testing.io,
            absolute_storage[0..absolute_len],
        );
        defer store.deinit();
        try store.commit("{\"schema_version\":7}");
        testing.setRecoveryFault(&store, .interrupted_after_quarantine);
        try std.testing.expectError(
            error.PersistenceOutcomeUnknown,
            store.recover("{\"schema_version\":1}"),
        );
        try std.testing.expectError(
            error.ReadFailed,
            store.loadAlloc(std.testing.allocator),
        );
    }
    var reopened = try FileStore.init(
        std.testing.io,
        absolute_storage[0..absolute_len],
    );
    defer reopened.deinit();
    try std.testing.expectError(
        error.ReadFailed,
        reopened.loadAlloc(std.testing.allocator),
    );
}

test "task file store ignores the retired pre-release file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "workbench-state.json",
        .data = "retired",
    });
    var absolute_storage: [std.fs.max_path_bytes]u8 = undefined;
    const absolute_len = try tmp.dir.realPath(std.testing.io, &absolute_storage);
    var store = try FileStore.init(
        std.testing.io,
        absolute_storage[0..absolute_len],
    );
    defer store.deinit();

    try std.testing.expectEqual(null, try store.loadAlloc(std.testing.allocator));
}

test "legacy permission summary without canonical digest remains readable" {
    var parsed = try std.json.parseFromSlice(
        PermissionSummaryWire,
        std.testing.allocator,
        "{\"request_id\":\"request-1\",\"matched_rule_id\":\"\",\"tool_namespace\":\"builtin\",\"tool_name\":\"Bash\",\"tool_binding\":\"binding-1\",\"decision\":\"allow\",\"source\":\"callback\",\"policy_generation\":1,\"used_session_rule\":false,\"callback_outcome\":\"answered\"}",
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("", parsed.value.canonical_arguments_digest);
}

fn reviewTestRun() RunWire {
    return .{
        .id = 1,
        .coverage = "excluded",
        .generation = 1,
        .execution_generation = 1,
        .execution_protocol = "openai_chat_completions",
        .execution_model = "m",
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .input = .{
            .kind = "text",
            .text = "inspect",
            .skill_id = null,
            .catalog_revision = null,
            .invocation_name = null,
            .display_name = null,
            .argument_values = null,
            .redacted = false,
        },
        .assistant = "done",
        .assistant_redacted = false,
        .commentary_ends = &.{},
        .assistant_output_kind = "final",
        .assistant_output_start = 0,
        .phase = "completed",
        .outcome = "completed",
        .cause = null,
        .core_received_input = true,
        .usage = .{
            .input_tokens = 1,
            .output_tokens = 1,
            .cache_read_input_tokens = 0,
            .cache_creation_input_tokens = 0,
        },
        .tools = &.{},
        .diagnostic = "",
        .diagnostic_truncated = false,
        .diagnostic_redacted = false,
        .event_projection_failure = null,
        .next_activity_order = 3,
    };
}

fn reviewTestTask() TaskWire {
    return .{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
        .next_run_generation = 0,
        .active_operation = null,
        .runs = &.{},
        .compacts = &.{},
        .ui_history = &.{},
    };
}

test "permission review delegation persists only for approval-required Tasks, scheduled ones included" {
    var workspaces = [_]WorkspaceWire{.{ .id = 1, .epoch = 1, .kind = "manual", .canonical_root = "/tmp/repo", .display_name = "repo", .visible = true, .recent_order = 1 }};
    var tasks = [_]TaskWire{reviewTestTask()};
    tasks[0].permission_review_delegated = true;
    var output: [64 * 1024]u8 = undefined;
    const bytes = try encode(&output, .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, testLimits());
    var parsed = try decode(std.testing.allocator, bytes, testLimits());
    defer parsed.deinit();
    try std.testing.expect(parsed.value.tasks[0].permission_review_delegated);
    tasks[0].permission_profile = "full_access";
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, tasks[0], testLimits()));
    // A schedule's auto-review mode.
    tasks[0].permission_profile = "approval_required";
    tasks[0].permission_interaction = "noninteractive";
    try validateTask(std.testing.allocator, tasks[0], testLimits());
}

test "only a scheduled Task holds an unattended Run, and only an unattended Run holds an unanswered request" {
    var runs = [_]RunWire{ reviewTestRun(), reviewTestRun() };
    runs[1].id = 2;
    runs[1].generation = 2;
    var task = reviewTestTask();
    task.next_run_generation = 2;
    task.runs = &runs;
    // An attended Task's Runs are all attended.
    runs[0].permission_interaction = "noninteractive";
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    // A scheduled Task: its occurrence's Run is unattended, a Run the user
    // started is not, and history written before Runs said so has every
    // Run unattended.
    task.permission_interaction = "noninteractive";
    try validateTask(std.testing.allocator, task, testLimits());
    runs[1].permission_interaction = "noninteractive";
    try validateTask(std.testing.allocator, task, testLimits());
    runs[1].permission_interaction = "interactive";

    var records = [_]UiRecordWire{.{
        .request_id = 1,
        .run_id = 1,
        .order = 1,
        .kind = "permission",
        .state = "unanswered",
        .detail = "{}",
        .item_count = 0,
        .detail_truncated = false,
        .redacted = false,
    }};
    task.ui_history = &records;
    try validateTask(std.testing.allocator, task, testLimits());
    // A restart keeps nobody as its source, so the next commit of this
    // history writes it back as it was read.
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var restored = try restoreTestTask(&arena, task);
        try std.testing.expect(restored.durable.ui_history[0].?.answered_by == null);
        const projected = try projectTask(arena.allocator(), &restored, null);
        try std.testing.expect(projected.ui_history[0].answered_by == null);
        try validateTask(std.testing.allocator, projected, testLimits());
    }
    // The reviewer handed it to a person, who did not answer.
    records[0].review = .{ .outcome = "needs_user", .cause = "reviewer_concern", .reason = "Sends data out." };
    try validateTask(std.testing.allocator, task, testLimits());
    records[0].review = null;
    // Nobody answers in an attended Run: it waits until somebody does.
    records[0].run_id = 2;
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    // An inserted message drops a step in either kind of Run, and nobody is
    // its source after a restart either.
    records[0].state = "skipped_for_input";
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const restored = try restoreTestTask(&arena, task);
        try std.testing.expectEqual(task_state.UiRecordState.skipped_for_input, restored.durable.ui_history[0].?.state);
        try std.testing.expect(restored.durable.ui_history[0].?.answered_by == null);
    }
    records[0].run_id = 1;
    // Nobody answered, so nobody is named as the answer's source.
    for ([_][]const u8{ "unanswered", "skipped_for_input" }) |state| for ([_][]const u8{ "user", "reviewer", "policy" }) |source| {
        records[0].state = state;
        records[0].answered_by = source;
        try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    };

    // In an unattended Run the reviewer allows; it never denies, because a
    // step it would refuse goes to a person.
    records[0] = .{
        .request_id = 1,
        .run_id = 1,
        .order = 1,
        .kind = "permission",
        .state = "allowed_once",
        .detail = "{}",
        .item_count = 0,
        .detail_truncated = false,
        .redacted = false,
        .answered_by = "reviewer",
        .review_reason = "Bounded.",
        .review = .{ .outcome = "allow_once", .cause = null, .reason = "Bounded." },
    };
    try validateTask(std.testing.allocator, task, testLimits());
    records[0].state = "denied";
    records[0].review = .{ .outcome = "deny", .cause = null, .reason = "Bounded." };
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    // In an attended Run of the same Task it may.
    records[0].run_id = 2;
    try validateTask(std.testing.allocator, task, testLimits());
}

test "permission review audit restores bounded reviewer reasons and rejects invalid attribution" {
    var runs = [_]RunWire{reviewTestRun()};
    var task = reviewTestTask();
    task.runs = &runs;
    var wire = UiRecordWire{
        .request_id = 1,
        .run_id = 1,
        .order = 1,
        .kind = "permission",
        .state = "allowed_once",
        .detail = "Bash",
        .item_count = 0,
        .detail_truncated = false,
        .redacted = true,
        .answered_by = "reviewer",
        .review_reason = "Bounded *** operation.",
        .after_output_count = 1,
    };
    try validateReviewAudit(wire, task);
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, wire, .{});
    defer std.testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(UiRecordWire, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const record = restoreUiRecord(parsed.value);
    try std.testing.expectEqual(.reviewer, record.answered_by.?);
    try std.testing.expectEqualStrings(wire.review_reason.?, record.reviewReason().?);
    try std.testing.expectEqual(@as(?u32, 1), record.after_output_count);
    for ([_][]const u8{ "allowed_always", "denied_session", "cancelled" }) |state| {
        wire.state = state;
        try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    }
    wire.state = "denied";
    for ([_]?[]const u8{ null, "", " ", "line\nbreak", "\xff", "a" ** (task_state.ui_record_detail_capacity + 1) }) |reason| {
        wire.review_reason = reason;
        try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    }
    wire.review_reason = "ok";
    for ([_]?[]const u8{ null, "user", "0", "unknown" }) |source| {
        wire.answered_by = source;
        try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    }
}

test "remembered grants and policy answers restore exactly and reject what history cannot hold" {
    const a = std.testing.allocator;
    var runs = [_]RunWire{reviewTestRun()};
    var task = reviewTestTask();
    task.runs = &runs;
    const grants = [_]PermissionGrantWire{
        .{ .schema = permission_grant_schema, .id = 3, .effect = "deny", .kind = "exact_call", .tool_namespace = "builtin", .tool_name = "Bash", .tool_binding = "", .key = "3" ** 64, .run_id = 1, .request_id = 1 },
        .{ .schema = permission_grant_schema, .id = 4, .effect = "allow", .kind = "file_target", .tool_namespace = "builtin", .tool_name = "Write", .tool_binding = "", .key = "c:/w/a.txt", .run_id = 1, .request_id = 2 },
        .{ .schema = permission_grant_schema, .id = 5, .effect = "allow", .kind = "sensitive_read", .tool_namespace = "builtin", .tool_name = "Read", .tool_binding = "", .key = "c:/users/me/.ssh/config", .place = "ssh", .access = "read", .run_id = 1, .request_id = 3 },
        .{ .schema = permission_grant_schema, .id = 6, .effect = "deny", .kind = "domain", .tool_namespace = "builtin", .tool_name = "WebFetch", .tool_binding = "", .key = "example.com", .run_id = 1, .request_id = 4 },
    };
    for (grants) |grant| {
        const json = try std.json.Stringify.valueAlloc(a, grant, .{});
        defer a.free(json);
        var parsed = try std.json.parseFromSlice(PermissionGrantWire, a, json, .{});
        defer parsed.deinit();
        const restored = try restorePermissionGrant(a, parsed.value);
        defer a.free(restored.key);
        try std.testing.expectEqual(grant.id, restored.id);
        try std.testing.expectEqualStrings(grant.key, restored.key);
        try std.testing.expectEqualStrings(grant.tool_name, restored.toolName());
        try std.testing.expectEqualStrings(grant.effect, @tagName(restored.effect));
        try std.testing.expectEqualStrings(grant.kind, @tagName(restored.kind));
        if (grant.place) |place| try std.testing.expectEqualStrings(place, @tagName(restored.place.?)) else try std.testing.expect(restored.place == null);
        if (grant.access) |access| try std.testing.expectEqualStrings(access, @tagName(restored.access.?)) else try std.testing.expect(restored.access == null);
    }
    // A read remembered while `.claude` was a sensitive place still restores.
    var retired_place = grants[2];
    retired_place.key = "c:/users/me/.claude/settings.json";
    retired_place.place = "ai_tools";
    const retired = try restorePermissionGrant(a, retired_place);
    defer a.free(retired.key);
    try std.testing.expectEqual(.ai_tools, retired.place.?);
    // A sensitive read names its place, and only it does; a host is a host.
    var placeless = grants[2];
    placeless.place = null;
    try std.testing.expectError(error.Invalid, validatePermissionGrant(placeless));
    var unknown_place = grants[2];
    unknown_place.place = "anywhere";
    try std.testing.expectError(error.Invalid, validatePermissionGrant(unknown_place));
    // ... and the access it covers; no other kind names one.
    var accessless = grants[2];
    accessless.access = null;
    try std.testing.expectError(error.Invalid, validatePermissionGrant(accessless));
    var unknown_access = grants[2];
    unknown_access.access = "write";
    try std.testing.expectError(error.Invalid, validatePermissionGrant(unknown_access));
    var accessed_host = grants[3];
    accessed_host.access = "read";
    try std.testing.expectError(error.Invalid, validatePermissionGrant(accessed_host));
    var placed_call = grants[0];
    placed_call.place = "ssh";
    try std.testing.expectError(error.Invalid, validatePermissionGrant(placed_call));
    for ([_][]const u8{ "Example.com", "example.com/x", "user@example.com", "exa mple.com" }) |host| {
        var bad_host = grants[3];
        bad_host.key = host;
        try std.testing.expectError(error.Invalid, validatePermissionGrant(bad_host));
    }
    // A credential scan may mask part of a digest: still history, never a match.
    var masked = grants[0];
    masked.key = "3" ** 60 ++ "****";
    try validatePermissionGrant(masked);
    const Mutation = struct { field: enum { schema, id, effect, kind, namespace, name, key }, text: []const u8 = "" };
    for ([_]Mutation{
        .{ .field = .schema },                      .{ .field = .id },
        .{ .field = .effect, .text = "always" },    .{ .field = .kind, .text = "folder" },
        .{ .field = .namespace, .text = "plugin" }, .{ .field = .name, .text = "" },
        .{ .field = .key, .text = "3" ** 63 },      .{ .field = .key, .text = "G" ** 64 },
        .{ .field = .key, .text = "" },
    }) |mutation| {
        var bad = grants[0];
        switch (mutation.field) {
            .schema => bad.schema = permission_grant_schema + 1,
            .id => bad.id = 0,
            .effect => bad.effect = mutation.text,
            .kind => bad.kind = mutation.text,
            .namespace => bad.tool_namespace = mutation.text,
            .name => bad.tool_name = mutation.text,
            .key => bad.key = mutation.text,
        }
        try std.testing.expectError(error.Invalid, validatePermissionGrant(bad));
    }
    var control_key = grants[1];
    control_key.key = "c:/w/a\nb";
    try std.testing.expectError(error.Invalid, validatePermissionGrant(control_key));

    var wire = UiRecordWire{
        .request_id = 2,
        .run_id = 1,
        .order = 1,
        .kind = "permission",
        .state = "allowed_once",
        .detail = "Write",
        .item_count = 0,
        .detail_truncated = false,
        .redacted = false,
        .answered_by = "policy",
        .grant_id = 4,
        .policy_basis = "grant",
        .after_output_count = 1,
    };
    try validateReviewAudit(wire, task);
    const json = try std.json.Stringify.valueAlloc(a, wire, .{});
    defer a.free(json);
    var parsed = try std.json.parseFromSlice(UiRecordWire, a, json, .{});
    defer parsed.deinit();
    const record = restoreUiRecord(parsed.value);
    try std.testing.expectEqual(.policy, record.answered_by.?);
    try std.testing.expectEqual(@as(?u64, 4), record.grant_id);
    try std.testing.expectEqual(.grant, record.policy_basis.?);
    // A policy answer names its basis, and only a policy answer does.
    wire.policy_basis = null;
    try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    wire.policy_basis = "whim";
    try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    // A hard limit denies without a grant; a grant answer always names one.
    wire.policy_basis = "hard_limit";
    wire.state = "denied";
    wire.grant_id = null;
    try validateReviewAudit(wire, task);
    wire.state = "allowed_once";
    try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    // A host the user wrote allows without a grant.
    wire.policy_basis = "user_named_host";
    try validateReviewAudit(wire, task);
    wire.state = "denied";
    try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    wire.state = "allowed_once";
    wire.grant_id = 4;
    try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    wire.policy_basis = "grant";
    wire.grant_id = null;
    try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    wire.grant_id = 4;
    for ([_][]const u8{ "allowed_always", "denied_session", "cancelled" }) |state| {
        wire.state = state;
        try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    }
    wire.state = "allowed_once";
    wire.review_reason = "Remembered";
    try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    wire.review_reason = null;
    wire.grant_id = 0;
    try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    // Only the user's remembered answer creates a grant.
    wire.answered_by = "user";
    wire.grant_id = 4;
    wire.state = "allowed_always";
    try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
    wire.policy_basis = null;
    try validateReviewAudit(wire, task);
    wire.state = "allowed_once";
    try std.testing.expectError(error.Invalid, validateReviewAudit(wire, task));
}

test "input anchors require explicit history fields but may outlive discarded output" {
    const json = "{\"id\":1,\"operation_id\":\"input-1\",\"text\":\"follow up\",\"redacted\":false,\"sequence\":1,\"adopted_turn\":null,\"order\":null,\"state\":\"unadopted\"}";
    try std.testing.expectError(error.MissingField, std.json.parseFromSlice(AdditionalInputWire, std.testing.allocator, json, .{}));
    var inputs = [_]AdditionalInputWire{.{
        .id = 1,
        .after_output_count = 2,
        .operation_id = "input-1",
        .text = "follow up",
        .redacted = false,
        .sequence = 1,
        .adopted_turn = null,
        .order = null,
        .state = "unadopted",
    }};
    var runs = [_]RunWire{reviewTestRun()};
    runs[0].additional_inputs = &inputs;
    var task = reviewTestTask();
    task.runs = &runs;
    task.next_run_generation = 1;
    // Only one final output survives; the second provisional slot was lost.
    try validateTask(std.testing.allocator, task, testLimits());
    inputs[0].after_output_count = @intCast(testLimits().max_commentary_segments_per_run + 2);
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));

    runs[0] = reviewTestRun();
    const old_json = try std.json.Stringify.valueAlloc(std.testing.allocator, runs[0], .{});
    defer std.testing.allocator.free(old_json);
    var value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, old_json, .{});
    defer value.deinit();
    try std.testing.expect(value.value.object.swapRemove("additional_inputs"));
    const previous = try std.json.Stringify.valueAlloc(std.testing.allocator, value.value, .{});
    defer std.testing.allocator.free(previous);
    var parsed = try std.json.parseFromSlice(RunWire, std.testing.allocator, previous, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed.value.additional_inputs.len);
}

test "input transfers require an actual later Run and old inputs have no transfer" {
    var inputs = [_]AdditionalInputWire{.{
        .id = 1,
        .after_output_count = 1,
        .operation_id = "sent",
        .text = "follow up",
        .redacted = false,
        .sequence = 1,
        .adopted_turn = null,
        .order = null,
        .state = "transferred",
        .transferred_to_run_id = 2,
    }};
    var runs = [_]RunWire{ reviewTestRun(), reviewTestRun() };
    runs[0].additional_inputs = &inputs;
    runs[1].id = 2;
    runs[1].generation = 2;
    var task = reviewTestTask();
    task.runs = &runs;
    task.next_run_generation = 2;
    try validateTask(std.testing.allocator, task, testLimits());
    for ([_]?u64{ null, 0, 1, 3 }) |target| {
        inputs[0].transferred_to_run_id = target;
        try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    }
    inputs[0].transferred_to_run_id = 2;
    inputs[0].state = "unadopted";
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    const old = "{\"id\":1,\"after_output_count\":1,\"operation_id\":\"old\",\"text\":\"follow up\",\"redacted\":false,\"sequence\":1,\"adopted_turn\":null,\"order\":null,\"state\":\"unadopted\"}";
    var parsed = try std.json.parseFromSlice(AdditionalInputWire, std.testing.allocator, old, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.transferred_to_run_id == null);
}

test "permission review absent fields preserve previous user history without delegation" {
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, reviewTestTask(), .{});
    defer std.testing.allocator.free(json);
    var value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer value.deinit();
    try std.testing.expect(value.value.object.swapRemove("permission_review_delegated"));
    const previous = try std.json.Stringify.valueAlloc(std.testing.allocator, value.value, .{});
    defer std.testing.allocator.free(previous);
    var parsed_task = try std.json.parseFromSlice(TaskWire, std.testing.allocator, previous, .{});
    defer parsed_task.deinit();
    try std.testing.expect(!parsed_task.value.permission_review_delegated);
    var parsed = try std.json.parseFromSlice(UiRecordWire, std.testing.allocator, "{\"request_id\":1,\"run_id\":1,\"order\":1,\"kind\":\"permission\",\"state\":\"allowed_once\",\"detail\":\"ok\",\"item_count\":0,\"detail_truncated\":false,\"redacted\":false}", .{});
    defer parsed.deinit();
    try validateReviewAudit(parsed.value, reviewTestTask());
    const record = restoreUiRecord(parsed.value);
    try std.testing.expectEqual(.user, record.answered_by.?);
    try std.testing.expect(record.reviewReason() == null);
    try std.testing.expect(record.after_output_count == null);
    parsed.value.state = "cancelled";
    try std.testing.expect(restoreUiRecord(parsed.value).answered_by == null);
}

/// Restores into a caller-owned arena, the way framed recovery validation
/// does, so a test can read the restored facts back.
fn restoreTestTask(arena: *std.heap.ArenaAllocator, wire: TaskWire) RestoreError!task_state.Task {
    const restore = try arena.allocator().create(Restore);
    restore.* = .{ .allocator = arena.allocator() };
    return restoreTask(.{
        .context = restore,
        .allocator = restore.allocator,
        .limits = testLimits(),
        .copy_fn = Restore.copy,
        .alloc_fn = Restore.alloc,
        .append_text_fn = Restore.append,
        .free_fn = Restore.free,
        .free_text_fn = Restore.freeText,
        .reserve_bytes_fn = Restore.reserveBytes,
        .release_bytes_fn = Restore.releaseBytes,
    }, wire);
}

fn mediaTestTask(attachments: []AttachmentWire) TaskWire {
    return .{
        .id = 1,
        .recent_order = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .workspace_root = "/tmp/repo",
        .title = "sent an image",
        .title_redacted = false,
        .archived = false,
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .binding = .{ .epoch = 1, .execution_generation = 1, .protocol = "openai_chat_completions", .model = "m" },
        .next_run_generation = 2,
        .active_operation = null,
        .runs = mediaTestRuns(attachments),
        .compacts = &.{},
        .ui_history = &.{},
    };
}

fn mediaTestRuns(attachments: []AttachmentWire) []RunWire {
    media_test_runs = [_]RunWire{.{
        .id = 1,
        .coverage = "covered",
        .generation = 1,
        .execution_generation = 1,
        .execution_protocol = "openai_chat_completions",
        .execution_model = "m",
        .permission_profile = "approval_required",
        .permission_interaction = "interactive",
        .input = .{
            .kind = "multimodal",
            .text = "look at this",
            .skill_id = null,
            .catalog_revision = null,
            .invocation_name = null,
            .display_name = null,
            .argument_values = null,
            .attachments = attachments,
            .redacted = false,
        },
        .assistant = "done",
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
    }};
    return &media_test_runs;
}

var media_test_runs: [1]RunWire = undefined;

const accepted_media_wire: AttachmentMediaWire = .{
    .original_name = "0123456789abcdef0123456789abcdef",
    .thumbnail_name = "fedcba9876543210fedcba9876543210",
    .thumbnail_size_bytes = 2048,
    .thumbnail_width = 256,
    .thumbnail_height = 171,
};

test "accepted image and file attachments keep their original identities across a restore" {
    var attachments = [_]AttachmentWire{
        .{ .kind = "image", .format = "jpeg", .display_name = "shot.jpg", .size_bytes = 4096, .redacted = false, .media = accepted_media_wire },
        .{ .kind = "file", .format = null, .display_name = "notes.txt", .size_bytes = 12, .redacted = false, .original_name = "10101010101010101010101010101010" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const restored = try restoreTestTask(&arena, mediaTestTask(&attachments));
    const items = restored.durable.runs[0].?.input.multimodal.attachments;
    const media = items[0].media.?;
    // The names come back byte for byte: this is what a restarted app uses to
    // address the original and its derivative, where `resource_id` cannot.
    try std.testing.expectEqualStrings(accepted_media_wire.original_name, &media.original_name);
    try std.testing.expectEqualStrings(accepted_media_wire.thumbnail_name, &media.thumbnail_name);
    try std.testing.expectEqual(@as(u32, 2048), media.thumbnail_size_bytes);
    try std.testing.expectEqual(@as(u32, 256), media.thumbnail_width);
    try std.testing.expectEqual(@as(u32, 171), media.thumbnail_height);
    // A file attachment never carries one, and the identity never reaches the
    // projection as text, so there is nothing to redact in it.
    try std.testing.expect(items[1].media == null);
    try std.testing.expectEqualStrings(attachments[1].original_name.?, &items[1].original_name.?);
    attachments[0].original_name = attachments[1].original_name;
    try std.testing.expectError(error.TaskStoreCorrupt, restoreTestTask(&arena, mediaTestTask(&attachments)));
    try std.testing.expect(!try security.contains(std.testing.allocator, accepted_media_wire, "0123456789abcdef0123456789abcdef"));
}

test "a stored reference mark is true or absent, never false" {
    var attachments = [_]AttachmentWire{.{ .kind = "file", .format = null, .display_name = "notes.txt", .size_bytes = 12, .redacted = false, .referenced = true }};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const restored = try restoreTestTask(&arena, mediaTestTask(&attachments));
    try std.testing.expect(restored.durable.runs[0].?.input.multimodal.attachments[0].referenced);
    // Writing leaves the field out for an attachment that was not referenced.
    attachments[0].referenced = false;
    try std.testing.expectError(error.TaskStoreCorrupt, restoreTestTask(&arena, mediaTestTask(&attachments)));
}

test "a stored identity that MetaWork would not mint is a corrupt record" {
    for ([_]AttachmentMediaWire{
        .{ .original_name = "0123456789ABCDEF0123456789abcdef", .thumbnail_name = accepted_media_wire.thumbnail_name, .thumbnail_size_bytes = 2048, .thumbnail_width = 256, .thumbnail_height = 171 },
        .{ .original_name = "0123456789abcdef0123456789abcde", .thumbnail_name = accepted_media_wire.thumbnail_name, .thumbnail_size_bytes = 2048, .thumbnail_width = 256, .thumbnail_height = 171 },
        .{ .original_name = accepted_media_wire.original_name, .thumbnail_name = "../../etc/passwd0123456789abcdef", .thumbnail_size_bytes = 2048, .thumbnail_width = 256, .thumbnail_height = 171 },
        .{ .original_name = accepted_media_wire.original_name, .thumbnail_name = accepted_media_wire.thumbnail_name, .thumbnail_size_bytes = 0, .thumbnail_width = 256, .thumbnail_height = 171 },
        .{ .original_name = accepted_media_wire.original_name, .thumbnail_name = accepted_media_wire.thumbnail_name, .thumbnail_size_bytes = task_state.attachment_media_max_thumbnail_bytes + 1, .thumbnail_width = 256, .thumbnail_height = 171 },
        .{ .original_name = accepted_media_wire.original_name, .thumbnail_name = accepted_media_wire.thumbnail_name, .thumbnail_size_bytes = 2048, .thumbnail_width = 0, .thumbnail_height = 171 },
        .{ .original_name = accepted_media_wire.original_name, .thumbnail_name = accepted_media_wire.thumbnail_name, .thumbnail_size_bytes = 2048, .thumbnail_width = task_state.attachment_media_max_thumbnail_side + 1, .thumbnail_height = 171 },
    }) |media| {
        var attachments = [_]AttachmentWire{.{ .kind = "image", .format = "jpeg", .display_name = "shot.jpg", .size_bytes = 4096, .redacted = false, .media = media }};
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectError(error.TaskStoreCorrupt, restoreTestTask(&arena, mediaTestTask(&attachments)));
    }
    // A file attachment cannot own an image identity either.
    var mismatched = [_]AttachmentWire{.{ .kind = "file", .format = null, .display_name = "notes.txt", .size_bytes = 12, .redacted = false, .media = accepted_media_wire }};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.TaskStoreCorrupt, restoreTestTask(&arena, mediaTestTask(&mismatched)));
}

test "a stored message keeps what it quotes, and one written before quotes has none" {
    const quotes = [_]QuoteWire{ .{ .source = "assistant", .text = "a\nb" }, .{ .source = "inbox", .text = "Ana" } };
    var attachments = [_]AttachmentWire{.{ .kind = "file", .format = null, .display_name = "sales.xlsx", .size_bytes = 2403, .redacted = false }};
    var arguments = [_][]const u8{"sum it"};
    const multimodal = mediaTestTask(&attachments).runs[0].input;
    var text = multimodal;
    text.kind = "text";
    text.attachments = null;
    var skill = text;
    skill.kind = "skill";
    skill.text = null;
    skill.skill_id = "id";
    skill.catalog_revision = "1";
    skill.invocation_name = "xlsx";
    skill.display_name = "XLSX";
    skill.argument_values = &arguments;
    for ([_]RunInputWire{ text, multimodal, skill }) |kind| {
        var task = mediaTestTask(&attachments);
        task.runs[0].input = kind;
        task.runs[0].input.quotes = &quotes;
        try validateRunInput(task.runs[0].input, testLimits());
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const restored = try restoreTestTask(&arena, task);
        const kept = restored.durable.runs[0].?.input.quoted();
        try std.testing.expectEqual(@as(usize, 2), kept.len);
        try std.testing.expectEqual(task_state.quote.Source.inbox, kept[1].source);
        const wire = try projectInput(std.testing.allocator, restored.durable.runs[0].?.input);
        defer freeInputWire(std.testing.allocator, wire);
        try std.testing.expectEqualStrings(kind.kind, wire.kind);
        try std.testing.expectEqualStrings("a\nb", wire.quotes.?[0].text);
        try std.testing.expectEqualStrings("inbox", wire.quotes.?[1].source);
        // The row says so only when there is something.
        try std.testing.expect(try security.contains(std.testing.allocator, wire, "Ana"));
        task.runs[0].input.quotes = null;
        const plain = try restoreTestTask(&arena, task);
        try std.testing.expectEqual(@as(usize, 0), plain.durable.runs[0].?.input.quoted().len);
    }
    for ([_][]const QuoteWire{
        &.{},
        &.{.{ .source = "tool", .text = "a" }},
        &.{.{ .source = "user", .text = "" }},
        &.{.{ .source = "user", .text = "\xff" }},
    }) |invalid| try std.testing.expectError(error.Invalid, validateQuotes(invalid, 1, testLimits()));
    for (std.enums.values(task_state.quote.Source)) |source|
        try validateQuotes(&.{.{ .source = @tagName(source), .text = "a" }}, 1, testLimits());
    const nine: [task_state.quote.max_per_message + 1]QuoteWire = @splat(quotes[0]);
    try std.testing.expectError(error.Invalid, validateQuotes(&nine, 1, testLimits()));
    try validateQuotes(&nine, 2, testLimits());
    // As 0.3.11 wrote it, without the key at all.
    const old =
        \\{"kind":"text","text":"hi","skill_id":null,"catalog_revision":null,"invocation_name":null,"display_name":null,"argument_values":null,"attachments":null,"redacted":false}
    ;
    const parsed = try std.json.parseFromSlice(RunInputWire, std.testing.allocator, old, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.quotes == null);
}

test "a stored Task keeps who started it, and names neither itself nor nobody" {
    var attachments = [_]AttachmentWire{.{ .kind = "file", .format = null, .display_name = "sales.xlsx", .size_bytes = 2403, .redacted = false }};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var task = mediaTestTask(&attachments);
    try std.testing.expectEqual(null, (try restoreTestTask(&arena, task)).durable.started_by);
    const by: task_state.StartedBy = .{ .task_id = task.id + 1, .run_id = 4 };
    task.started_by = by;
    try validateTask(std.testing.allocator, task, testLimits());
    try std.testing.expectEqual(by, (try restoreTestTask(&arena, task)).durable.started_by.?);
    for ([_]task_state.StartedBy{ .{ .task_id = task.id, .run_id = 4 }, .{ .task_id = 0, .run_id = 4 }, .{ .task_id = by.task_id, .run_id = 0 } }) |invalid| {
        task.started_by = invalid;
        try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    }
}

test "a multimodal row names its selected Skill with all four identity fields or none" {
    const skill_id = "0123456789abcdef" ** 4;
    var attachments = [_]AttachmentWire{.{ .kind = "file", .format = null, .display_name = "sales.xlsx", .size_bytes = 2403, .redacted = false }};
    {
        var task = mediaTestTask(&attachments);
        task.runs[0].input.skill_id = skill_id;
        task.runs[0].input.catalog_revision = "catalog-7";
        task.runs[0].input.invocation_name = "xlsx";
        task.runs[0].input.display_name = "XLSX";
        try validateRunInput(task.runs[0].input, testLimits());
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const restored = try restoreTestTask(&arena, task);
        const input = restored.durable.runs[0].?.input.multimodal;
        const skill = input.skill.?;
        try std.testing.expectEqualStrings(skill_id, skill.skill_id);
        try std.testing.expectEqualStrings("catalog-7", skill.catalog_revision);
        try std.testing.expectEqualStrings("xlsx", skill.invocation_name);
        try std.testing.expectEqualStrings("XLSX", skill.display_name);
        try std.testing.expectEqualStrings("look at this", input.text.?);
        // And it projects back into the same four fields, with no arguments.
        const wire = try projectInput(std.testing.allocator, restored.durable.runs[0].?.input);
        defer freeInputWire(std.testing.allocator, wire);
        try std.testing.expectEqualStrings("multimodal", wire.kind);
        try std.testing.expectEqualStrings(skill_id, wire.skill_id.?);
        try std.testing.expectEqualStrings("catalog-7", wire.catalog_revision.?);
        try std.testing.expectEqualStrings("xlsx", wire.invocation_name.?);
        try std.testing.expectEqualStrings("XLSX", wire.display_name.?);
        try std.testing.expect(wire.argument_values == null);
    }
    {
        // Rows written before #201 carry none, and stay a plain message.
        const task = mediaTestTask(&attachments);
        try validateRunInput(task.runs[0].input, testLimits());
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const restored = try restoreTestTask(&arena, task);
        try std.testing.expect(restored.durable.runs[0].?.input.multimodal.skill == null);
    }
    for (0..4) |missing| {
        var task = mediaTestTask(&attachments);
        task.runs[0].input.skill_id = if (missing == 0) null else skill_id;
        task.runs[0].input.catalog_revision = if (missing == 1) null else "catalog-7";
        task.runs[0].input.invocation_name = if (missing == 2) null else "xlsx";
        task.runs[0].input.display_name = if (missing == 3) null else "XLSX";
        try std.testing.expectError(error.Invalid, validateRunInput(task.runs[0].input, testLimits()));
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectError(error.TaskStoreCorrupt, restoreTestTask(&arena, task));
    }
    // A multimodal message never carries Skill arguments.
    var values = [_][]const u8{"x"};
    var task = mediaTestTask(&attachments);
    task.runs[0].input.skill_id = skill_id;
    task.runs[0].input.catalog_revision = "catalog-7";
    task.runs[0].input.invocation_name = "xlsx";
    task.runs[0].input.display_name = "XLSX";
    task.runs[0].input.argument_values = &values;
    try std.testing.expectError(error.Invalid, validateRunInput(task.runs[0].input, testLimits()));
}

fn testLimits() Limits {
    return .{
        .max_workspaces = 4,
        .max_tasks = 4,
        .max_runs_per_task = 4,
        .max_compacts_per_task = 4,
        .max_commentary_segments_per_run = 16,
        .max_file_refs_per_tool = 4,
        .max_ui_history_per_task = 4,
        .max_workspace_bytes = 1024,
        .max_task_title_bytes = 512,
        .max_user_message_bytes = 4096,
        .max_assistant_message_bytes = 4096,
        .max_tool_field_bytes = 4096,
        .max_file_ref_field_bytes = 1024,
        .max_execution_model_bytes = 512,
        .max_terminal_diagnostic_bytes = 512,
    };
}

test "Task model intent survives framed history independently of installed binding" {
    var tasks = [_]TaskWire{reviewTestTask()};
    tasks[0].model_intent = .{ .source_id = "other-connection", .model_id = "next-model", .revision = 7 };
    tasks[0].reasoning_effort = "xhigh";
    var workspaces = [_]WorkspaceWire{.{ .id = 1, .epoch = 1, .kind = "manual", .canonical_root = "/tmp/repo", .display_name = "repo", .visible = true, .recent_order = 1 }};
    var output: [64 * 1024]u8 = undefined;
    const bytes = try encode(&output, .{ .next_workspace_id = 2, .next_workspace_recent_order = 2, .next_task_id = 2, .next_task_recent_order = 2, .workspaces = &workspaces, .tasks = &tasks }, testLimits());
    var parsed = try decode(std.testing.allocator, bytes, testLimits());
    defer parsed.deinit();
    const restored = parsed.value.tasks[0];
    try std.testing.expectEqualStrings("other-connection", restored.model_intent.?.source_id);
    try std.testing.expectEqualStrings("next-model", restored.model_intent.?.model_id);
    try std.testing.expectEqual(@as(u64, 7), restored.model_intent.?.revision);
    try std.testing.expectEqualStrings("xhigh", restored.reasoning_effort.?);
    try std.testing.expectEqualStrings("m", restored.binding.model);
    try std.testing.expectEqual(@as(u64, 1), restored.binding.epoch);
}

test "failed input history round trips its reason and validates Session blockers" {
    for (std.meta.tags(InputFailureReason)) |reason|
        try std.testing.expectEqual(reason, InputFailureReason.fromRuntime(reason.runtimeReason()).?);
    try std.testing.expectEqual(null, InputFailureReason.fromRuntime(.models_catalog_loading));
    try std.testing.expectEqual(null, InputFailureReason.fromRuntime(.run_changed));

    var tasks = [_]TaskWire{reviewTestTask()};
    var submissions = [_]InputSubmissionWire{.{
        .submission = .{ .operation_id = "rejected-message" },
        .input = .{ .kind = "text", .text = "A failed message", .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .redacted = false },
        .state = "failed",
        .failure_reason = .session_close_failed,
        .blocking_task_id = 1,
    }};
    tasks[0].input_submissions = &submissions;
    var workspaces = [_]WorkspaceWire{.{ .id = 1, .epoch = 1, .kind = "manual", .canonical_root = "/tmp/repo", .display_name = "repo", .visible = true, .recent_order = 1 }};
    var output: [64 * 1024]u8 = undefined;
    const bytes = try encode(&output, .{ .next_workspace_id = 2, .next_workspace_recent_order = 2, .next_task_id = 2, .next_task_recent_order = 2, .workspaces = &workspaces, .tasks = &tasks }, testLimits());
    var parsed = try decode(std.testing.allocator, bytes, testLimits());
    defer parsed.deinit();
    try std.testing.expectEqual(.session_close_failed, parsed.value.tasks[0].input_submissions[0].failure_reason.?);
    try std.testing.expectEqual(@as(?u64, 1), parsed.value.tasks[0].input_submissions[0].blocking_task_id);
    submissions[0].blocking_task_id = null;
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, tasks[0], testLimits()));
    submissions[0].failure_reason = null;
    try validateTask(std.testing.allocator, tasks[0], testLimits());
}

test "legacy Task missing model intent preserves unknown source" {
    const allocator = std.testing.allocator;
    const bytes = try std.json.Stringify.valueAlloc(allocator, reviewTestTask(), .{});
    defer allocator.free(bytes);
    const legacy = try std.mem.replaceOwned(u8, allocator, bytes, "\"model_intent\":null,", "");
    defer allocator.free(legacy);
    try std.testing.expect(legacy.len < bytes.len);
    var parsed = try std.json.parseFromSlice(TaskWire, allocator, legacy, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.model_intent == null);
    try validateTask(std.testing.allocator, parsed.value, testLimits());
    try std.testing.expectEqualStrings("m", parsed.value.binding.model);
}

test "Task model intent rejects malformed identity and zero revision, and its effort any unknown name" {
    const invalid = [_]ModelIntentWire{
        .{ .source_id = "", .model_id = "model", .revision = 1 },
        .{ .source_id = "source", .model_id = "", .revision = 1 },
        .{ .source_id = "source", .model_id = "model", .revision = 0 },
        .{ .source_id = "source", .model_id = "bad\nmodel", .revision = 1 },
        .{ .source_id = "source", .model_id = "\xff", .revision = 1 },
        .{ .source_id = "source", .model_id = "m" ** 257, .revision = 1 },
    };
    var task = reviewTestTask();
    for (invalid) |intent| {
        task.model_intent = intent;
        try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    }
    task.model_intent = null;
    for ([_][]const u8{ "", "none", "turbo", "High" }) |name| {
        task.reasoning_effort = name;
        try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    }
    for ([_]?[]const u8{ null, "unset", "minimal", "max" }) |name| {
        task.reasoning_effort = name;
        try validateTask(std.testing.allocator, task, testLimits());
    }
    const extra = "{\"source_id\":\"source\",\"model_id\":\"model\",\"revision\":1,\"credential\":\"forbidden\"}";
    try std.testing.expectError(error.UnknownField, std.json.parseFromSlice(ModelIntentWire, std.testing.allocator, extra, .{}));
}

test "mixed permission history survives current Task mode changes and audit follows the owning Run" {
    var runs = [_]RunWire{ reviewTestRun(), reviewTestRun() };
    runs[1].id = 2;
    runs[1].generation = 2;
    runs[1].permission_profile = "full_access";
    var tasks = [_]TaskWire{reviewTestTask()};
    tasks[0].permission_profile = "full_access";
    tasks[0].runs = &runs;
    tasks[0].next_run_generation = 2;
    var workspaces = [_]WorkspaceWire{.{ .id = 1, .epoch = 1, .kind = "manual", .canonical_root = "/tmp/repo", .display_name = "repo", .visible = true, .recent_order = 1 }};
    var output: [64 * 1024]u8 = undefined;
    const bytes = try encode(&output, .{ .next_workspace_id = 2, .next_workspace_recent_order = 2, .next_task_id = 2, .next_task_recent_order = 2, .workspaces = &workspaces, .tasks = &tasks }, testLimits());
    var parsed = try decode(std.testing.allocator, bytes, testLimits());
    defer parsed.deinit();
    try std.testing.expectEqualStrings("approval_required", parsed.value.tasks[0].runs[0].permission_profile);
    try std.testing.expectEqualStrings("full_access", parsed.value.tasks[0].runs[1].permission_profile);
    var record = UiRecordWire{ .request_id = 1, .run_id = 1, .order = 1, .kind = "permission", .state = "allowed_once", .detail = "Bash", .item_count = 0, .detail_truncated = false, .redacted = false, .answered_by = "reviewer", .review_reason = "Owned Run authority." };
    try validateReviewAudit(record, tasks[0]);
    record.run_id = 2;
    try std.testing.expectError(error.Invalid, validateReviewAudit(record, tasks[0]));
    record.run_id = 3;
    try std.testing.expectError(error.Invalid, validateReviewAudit(record, tasks[0]));
}

test "approval canonical readback distinguishes committed, previous, and unconfirmed bytes" {
    try std.testing.expectEqual(Commit.committed, resolveCanonicalCommit("old", "new", "new"));
    try std.testing.expectEqual(Commit.failed, resolveCanonicalCommit("old", "new", "old"));
    try std.testing.expectEqual(Commit.outcome_unknown, resolveCanonicalCommit("old", "new", "other"));
    try std.testing.expectEqual(Commit.outcome_unknown, resolveCanonicalCommit("old", "new", null));
    try std.testing.expectEqual(Commit.failed, resolveCanonicalCommit(null, "new", null));
}

test "confirmed approval history commit uses the real canonical FileStore" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var absolute_storage: [std.fs.max_path_bytes]u8 = undefined;
    const absolute_len = try tmp.dir.realPath(std.testing.io, &absolute_storage);
    var store = try FileStore.init(std.testing.io, absolute_storage[0..absolute_len]);
    defer store.deinit();
    try std.testing.expectEqual(Commit.committed, store.commitConfirmed(std.testing.allocator, "old"));
    try std.testing.expectEqual(Commit.committed, store.commitConfirmed(std.testing.allocator, "new"));
    const canonical = (try store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(canonical);
    try std.testing.expectEqualStrings("new", canonical);
}

test "legacy Task without approval revision restores the initial CAS revision" {
    const allocator = std.testing.allocator;
    const bytes = try std.json.Stringify.valueAlloc(allocator, reviewTestTask(), .{});
    defer allocator.free(bytes);
    const legacy = try std.mem.replaceOwned(u8, allocator, bytes, "\"approval_revision\":1,", "");
    defer allocator.free(legacy);
    try std.testing.expect(legacy.len < bytes.len);
    var parsed = try std.json.parseFromSlice(TaskWire, allocator, legacy, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 1), parsed.value.approval_revision);
    try validateTask(std.testing.allocator, parsed.value, testLimits());
    parsed.value.approval_revision = 0;
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, parsed.value, testLimits()));
}

test "indeterminate approval history retains its witness and resolves without another write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var absolute: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &absolute);
    var store = try FileStore.init(std.testing.io, absolute[0..len]);
    defer store.deinit();
    try store.commit("previous");
    testing.setConfirmationSyncFailure(&store, true);
    try std.testing.expectEqual(Commit.outcome_unknown, store.commitConfirmed(std.testing.allocator, "candidate"));
    try std.testing.expect(store.uncertain_commit != null);
    try std.testing.expectError(error.PersistenceOutcomeUnknown, store.commit("overwrite"));
    try std.testing.expectError(error.PersistenceOutcomeUnknown, store.recover("quarantine"));
    try std.testing.expectEqual(Commit.outcome_unknown, store.resolveCommit(std.testing.allocator, "different candidate"));
    testing.setConfirmationSyncFailure(&store, false);
    try std.testing.expectEqual(Commit.committed, store.resolveCommit(std.testing.allocator, "candidate"));
    try std.testing.expect(store.uncertain_commit == null);
    const canonical = (try store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(canonical);
    try std.testing.expectEqualStrings("candidate", canonical);
    try std.testing.expectEqual(Commit.outcome_unknown, store.resolveCommit(std.testing.allocator, "candidate"));
    try store.commit("next");
}

test "canonical approval resolution distinguishes the prior record from an unrelated record" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var absolute: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &absolute);
    var store = try FileStore.init(std.testing.io, absolute[0..len]);
    defer store.deinit();
    try store.commit("previous");
    testing.setConfirmationSyncFailure(&store, true);
    try std.testing.expectEqual(Commit.outcome_unknown, store.commitConfirmed(std.testing.allocator, "candidate"));
    testing.setConfirmationSyncFailure(&store, false);
    // Simulate observation of a foreign record or the pre-commit record at
    // the filesystem boundary. Production writes remain closed by the witness.
    for ([_][]const u8{ "unrelated", "previous" }) |value| {
        const file = try store.dir.createFile(store.io, file_name, .{});
        try file.writeStreamingAll(store.io, value);
        try file.sync(store.io);
        file.close(store.io);
        try std.testing.expectEqual(if (std.mem.eql(u8, value, "previous")) Commit.failed else Commit.outcome_unknown, store.resolveCommit(std.testing.allocator, "candidate"));
    }
    try std.testing.expect(store.uncertain_commit == null);
    const canonical = (try store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(canonical);
    try std.testing.expectEqualStrings("previous", canonical);
    try std.testing.expectEqual(Commit.outcome_unknown, (Capability{ .enabled = true }).resolveCommit(@splat(1)));
}

test "Output metadata validates identities, kinds, bytes, safe locators, redaction, duplicates and capacity" {
    var values = [_]OutputWire{.{ .id = "01" ** 16, .locator = "成果/report.docx", .kind = "file", .anchor = .{ .after_output_count = 1, .presentation_order = 3 }, .size_bytes = 42, .sha256 = "ab" ** 32, .redacted = false }};
    try validateOutputs(&values);
    for ([_][]const u8{ "", "0" ** 32, "A" ** 32, "01" ** 15, "01" ** 17 }) |id| {
        values[0].id = id;
        try std.testing.expectError(error.Invalid, validateOutputs(&values));
    }
    values[0].id = "01" ** 16;
    for ([_][]const u8{ "AB" ** 32, "zz" ** 32, "ab" ** 31 }) |digest| {
        values[0].sha256 = digest;
        try std.testing.expectError(error.Invalid, validateOutputs(&values));
    }
    values[0].sha256 = "ab" ** 32;
    values[0].kind = "document";
    try std.testing.expectError(error.Invalid, validateOutputs(&values));
    // A kind is missing only beside bytes; bytes only for an image or a video.
    values[0].kind = null;
    try validateOutputs(&values);
    values[0].size_bytes = null;
    values[0].sha256 = null;
    try std.testing.expectError(error.Invalid, validateOutputs(&values));
    values[0].kind = "file";
    try std.testing.expectError(error.Invalid, validateOutputs(&values));
    // Audio was never recorded without its bytes.
    values[0].kind = "audio";
    try std.testing.expectError(error.Invalid, validateOutputs(&values));
    values[0].kind = "video";
    try validateOutputs(&values);
    values[0].sha256 = "ab" ** 32;
    try std.testing.expectError(error.Invalid, validateOutputs(&values));
    values[0].size_bytes = 42;
    for ([_][]const u8{ "", "../x", "C:/x", "/x", "a//b", "a:stream" }) |path| {
        values[0].locator = path;
        try std.testing.expectError(error.Invalid, validateOutputs(&values));
    }
    values[0].locator = "成果/report-v1.docx";
    values[0].renamed = .{ .from = "成果/report.docx", .run_id = 2 };
    try validateOutputs(&values);
    for ([_]OutputWire.Renamed{ .{ .from = "../x", .run_id = 2 }, .{ .from = "***/x", .run_id = 2 }, .{ .from = "x", .run_id = 0 } }) |renamed| {
        values[0].renamed = renamed;
        try std.testing.expectError(error.Invalid, validateOutputs(&values));
    }
    // A hidden output has no name of any time.
    values[0].renamed = .{ .from = "x", .run_id = 2 };
    values[0].redacted = true;
    values[0].locator = "";
    try std.testing.expectError(error.Invalid, validateOutputs(&values));
    values[0].renamed = null;
    values[0].locator = "masked";
    try std.testing.expectError(error.Invalid, validateOutputs(&values));
    values[0].locator = "";
    try validateOutputs(&values);
    var duplicate = [_]OutputWire{ values[0], values[0] };
    try std.testing.expectError(error.Invalid, validateOutputs(&duplicate));
    var excess = [_]OutputWire{values[0]} ** (agent.max_outputs_per_run + 1);
    try std.testing.expectError(error.Invalid, validateOutputs(&excess));
}

test "An output record reads in the current shape or, strictly, in the shape written before kinds and places" {
    const legacy =
        \\[{"id":"01010101010101010101010101010101","locator":"old.docx","size_bytes":4,"sha256":"abababababababababababababababababababababababababababababababab","redacted":false}]
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const read = try std.json.parseFromSliceLeaky([]OutputWire, arena.allocator(), legacy, .{});
    try std.testing.expectEqual(@as(?[]const u8, null), read[0].kind);
    try std.testing.expect(read[0].anchor == null);
    try std.testing.expectEqual(@as(?u64, 4), read[0].size_bytes);
    try validateOutputs(read);
    // Written back, it takes the current shape and reads the same.
    const written = try std.json.Stringify.valueAlloc(arena.allocator(), read, .{});
    try std.testing.expect(std.mem.indexOf(u8, written, "\"kind\":null,\"anchor\":null") != null);
    const again = try std.json.parseFromSliceLeaky([]OutputWire, arena.allocator(), written, .{});
    try std.testing.expectEqualDeep(read[0], again[0]);
    // One key more or less than either shape is refused, even when the
    // rest of the history is read leniently.
    for ([_][]const u8{
        \\[{"id":"01010101010101010101010101010101","locator":"x","size_bytes":4,"sha256":"ab","redacted":false,"extra":1}]
        ,
        \\[{"id":"01010101010101010101010101010101","locator":"x","size_bytes":4,"redacted":false}]
        ,
        \\[{"id":"01010101010101010101010101010101","locator":"x","kind":"file","size_bytes":4,"sha256":"ab","redacted":false}]
        ,
        \\[{"id":"01010101010101010101010101010101","locator":"x","kind":"file","anchor":null,"size_bytes":4,"sha256":"ab","redacted":false,"generated":true}]
        ,
        \\[{"id":"01010101010101010101010101010101","locator":"x","kind":"file","anchor":null,"size_bytes":4,"sha256":"ab","redacted":false,"renamed":{"from":"y","run_id":2,"extra":1}}]
        ,
    }) |text| {
        try std.testing.expect(std.meta.isError(std.json.parseFromSliceLeaky([]OutputWire, arena.allocator(), text, .{ .ignore_unknown_fields = true })));
    }
}

test "A Host-generated reference in older history reads as an output of its Run, the same every time" {
    var memory: RestoreTestMemory = .{ .allocator = std.testing.allocator };
    const projection = memory.projection();
    var wire = reviewTestRun();
    var image_refs = [_]FileReferenceWire{.{ .generated_image = true, .presentation_state = "anchored", .presentation_anchor = .{ .after_output_count = 1, .presentation_order = 4 }, .id = "ref-1", .title = "", .display_path = "generated-images/a.png", .kind = "image", .locator_kind = "workspace_path", .locator = "generated-images/a.png" }};
    var video_refs = [_]FileReferenceWire{.{ .generated_video = true, .presentation_state = "anchored", .presentation_anchor = .{ .after_output_count = 1, .presentation_order = 5 }, .id = "ref-2", .title = "", .display_path = "clips/v.mp4", .kind = "video", .locator_kind = "workspace_path", .locator = "clips/v.mp4" }};
    // A path the Run already holds is not read twice.
    var again_refs = [_]FileReferenceWire{.{ .generated_image = true, .id = "ref-3", .title = "", .display_path = "delivered.png", .kind = "image", .locator_kind = "workspace_path", .locator = "delivered.png" }};
    var tools = [_]ToolWire{ testToolWire("call-1", &image_refs), testToolWire("call-2", &video_refs), testToolWire("call-3", &again_refs) };
    wire.tools = &tools;
    var delivered = [_]OutputWire{.{ .id = "07" ** 16, .locator = "delivered.png", .kind = null, .anchor = null, .size_bytes = 8, .sha256 = "cd" ** 32, .redacted = false }};
    wire.outputs = &delivered;
    var first = try restoreRun(projection, 7, wire);
    defer deinitRestoredRun(projection, &first);
    try std.testing.expectEqual(@as(usize, 3), first.outputs.items.len);
    const image = first.outputs.items[1];
    try std.testing.expectEqualStrings("generated-images/a.png", image.locator);
    try std.testing.expectEqual(task_state.OutputKind.image, image.kind.?);
    try std.testing.expectEqual(@as(u64, 4), image.anchor.?.presentation_order);
    try std.testing.expect(image.digest == null);
    try std.testing.expectEqual(task_state.OutputKind.video, first.outputs.items[2].kind.?);
    // The reference itself is ordinary now.
    try std.testing.expectEqualStrings("generated-images/a.png", first.tools[0].?.file_refs.?[0].?.locator);
    var second = try restoreRun(projection, 7, wire);
    defer deinitRestoredRun(projection, &second);
    try std.testing.expectEqualSlices(u8, &image.id, &second.outputs.items[1].id);
    try std.testing.expect(!std.mem.allEqual(u8, &image.id, 0));
    // Written back, the Run keeps the same output, and no marker.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const projected = try projectRun(arena.allocator(), &first);
    try std.testing.expectEqual(@as(usize, 3), projected.outputs.len);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(image.id, .lower), projected.outputs[1].id);
    for (projected.tools) |tool| for (tool.file_refs.?) |reference| {
        try std.testing.expect(!reference.generated_image and reference.generated_video == null and reference.presentation_anchor == null);
    };
    var restored_again = try restoreRun(projection, 7, projected);
    defer deinitRestoredRun(projection, &restored_again);
    try std.testing.expectEqual(@as(usize, 3), restored_again.outputs.items.len);
    try std.testing.expectEqualSlices(u8, &image.id, &restored_again.outputs.items[1].id);
}

fn testToolWire(id: []const u8, refs: []FileReferenceWire) ToolWire {
    return .{ .order = 1, .after_output_count = 0, .id = id, .name = "GenerateImage", .input = "{}", .progress = "", .content = "", .state = "completed", .is_error = false, .elapsed_ms = 1, .input_truncated = false, .progress_truncated = false, .content_truncated = false, .redacted = false, .file_refs = refs };
}

fn outputProjectionAllocationCase(allocator: std.mem.Allocator) !void {
    var locator = [_]u8{'x'};
    var records = [_]task_state.OutputRecord{
        .{ .id = @splat(1), .locator = &locator, .kind = .file, .anchor = null, .digest = .{ .size_bytes = 1, .sha256 = @splat(2) } },
        .{ .id = @splat(3), .locator = &locator, .kind = .image, .anchor = null, .digest = null, .redacted = true },
    };
    var run: task_state.RunRecord = undefined;
    run.outputs = .fromOwnedSlice(&records);
    const values = try projectOutputs(allocator, &run);
    defer freeOutputWires(allocator, values);
    try std.testing.expectEqualStrings("x", values[0].locator);
    try std.testing.expectEqualStrings("", values[1].locator);
    try validateOutputs(values);
}

test "Output wire projection never persists redacted locators and cleans partial allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, outputProjectionAllocationCase, .{});
}

test "Run history without Outputs retains its original fields and restores an empty set" {
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, reviewTestRun(), .{});
    defer std.testing.allocator.free(encoded);
    var value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded, .{});
    defer value.deinit();
    try std.testing.expect(value.value.object.swapRemove("outputs"));
    const legacy = try std.json.Stringify.valueAlloc(std.testing.allocator, value.value, .{});
    defer std.testing.allocator.free(legacy);
    var parsed = try std.json.parseFromSlice(RunWire, std.testing.allocator, legacy, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed.value.outputs.len);
    try std.testing.expectEqualStrings("done", parsed.value.assistant);
    var task = reviewTestTask();
    task.next_run_generation = 1;
    task.runs = @constCast(&[_]RunWire{parsed.value});
    try validateTask(std.testing.allocator, task, testLimits());
}

test "presentation format distinguishes legacy from missing anchors and preserves high water" {
    var task = reviewTestTask();
    var run = reviewTestRun();
    var runs = [_]RunWire{run};
    task.runs = &runs;
    try validatePresentation(std.testing.allocator, task, testLimits());
    task.presentation_format = 1;
    try std.testing.expectError(error.Invalid, validatePresentation(std.testing.allocator, task, testLimits()));
    task.next_presentation_order = 4;
    run.submission = .{ .operation_id = "message", .presentation_state = "anchored", .presentation_order = 3, .after_output_count = @intCast(testLimits().max_commentary_segments_per_run + 1) };
    runs[0] = run;
    try validatePresentation(std.testing.allocator, task, testLimits());
    const restored = try restoreSubmission(run.submission.?);
    try std.testing.expectEqual(@as(?u64, 3), restored.presentation_order);
    const projected = submissionWire(&restored);
    try std.testing.expectEqualStrings("anchored", projected.presentation_state.?);
    task.next_presentation_order = 3;
    try std.testing.expectError(error.Invalid, validatePresentation(std.testing.allocator, task, testLimits()));
    task.next_presentation_order = 4;
    run.submission.?.presentation_order = null;
    runs[0] = run;
    try std.testing.expectError(error.Invalid, validatePresentation(std.testing.allocator, task, testLimits()));
    run.submission.?.presentation_state = "legacy";
    runs[0] = run;
    try validatePresentation(std.testing.allocator, task, testLimits());
    run.submission.?.presentation_state = null;
    runs[0] = run;
    try std.testing.expectError(error.Invalid, validatePresentation(std.testing.allocator, task, testLimits()));
}

test "a Run's generated images and videos read up to their one bound together, as history written under the old bounds does" {
    const bound = agent.max_generated_outputs_per_run;
    // Never below what history was written under: four images and a video.
    try std.testing.expect(bound >= 5);
    try std.testing.expect(agent.max_outputs_per_run >= agent.max_shown_outputs_per_run + 5);
    var refs: [bound + 1]FileReferenceWire = undefined;
    var tools: [bound + 1]ToolWire = undefined;
    var paths: [bound + 1][16]u8 = undefined;
    for (&refs, &tools, &paths, 0..) |*ref, *tool, *path, index| {
        // Every third a video: more than one in a Run.
        const video = index % 3 == 0;
        const locator = std.fmt.bufPrint(path, "g/{d}.{s}", .{ index, if (video) "mp4" else "png" }) catch unreachable;
        ref.* = .{ .generated_image = !video, .generated_video = if (video) true else null, .presentation_state = "anchored", .presentation_anchor = .{ .after_output_count = 0, .presentation_order = index + 1 }, .id = "ref", .title = "", .display_path = locator, .kind = if (video) "video" else "image", .locator_kind = "workspace_path", .locator = locator };
        tool.* = testToolWire("call", ref[0..1]);
    }
    var task = reviewTestTask();
    task.presentation_format = 1;
    task.next_presentation_order = bound + 2;
    var run = reviewTestRun();
    run.submission = .{ .operation_id = "message", .presentation_state = "legacy", .presentation_order = null, .after_output_count = 0 };
    var runs = [_]RunWire{run};
    task.runs = &runs;
    // What the old bounds allowed: four images, then a video.
    var old_bounds = [_]ToolWire{ tools[1], tools[2], tools[4], tools[5], tools[0] };
    run.tools = &old_bounds;
    runs[0] = run;
    try validatePresentation(std.testing.allocator, task, testLimits());
    run.tools = tools[0..bound];
    runs[0] = run;
    try validatePresentation(std.testing.allocator, task, testLimits());
    run.tools = &tools;
    runs[0] = run;
    try std.testing.expectError(error.Invalid, validatePresentation(std.testing.allocator, task, testLimits()));
}

// Exercises the real restoration owner with allocation failure injection.
const RestoreTestMemory = struct {
    allocator: std.mem.Allocator,
    fn from(context: *anyopaque) *@This() {
        return @ptrCast(@alignCast(context));
    }
    fn copy(context: *anyopaque, value: []const u8, max: usize) ProjectionError![]u8 {
        if (value.len > max) return error.ProjectionCapacity;
        return from(context).allocator.dupe(u8, value);
    }
    fn alloc(context: *anyopaque, size: usize) ProjectionError![]u8 {
        return from(context).allocator.alloc(u8, size);
    }
    fn append(context: *anyopaque, target: *task_state.TrackedText, value: []const u8, max: usize) ProjectionError!void {
        if (value.len > max -| target.list.items.len) return error.ProjectionCapacity;
        try target.list.appendSlice(from(context).allocator, value);
    }
    fn free(context: *anyopaque, value: []u8) void {
        from(context).allocator.free(value);
    }
    fn freeText(context: *anyopaque, value: *task_state.TrackedText) void {
        value.list.deinit(from(context).allocator);
        value.* = .{};
    }
    fn reserve(_: *anyopaque, _: usize) error{ProjectionCapacity}!void {}
    fn release(_: *anyopaque, _: usize) void {}
    fn projection(self: *@This()) RestoreProjection {
        return .{ .context = self, .allocator = self.allocator, .limits = testLimits(), .copy_fn = copy, .alloc_fn = alloc, .append_text_fn = append, .free_fn = free, .free_text_fn = freeText, .reserve_bytes_fn = reserve, .release_bytes_fn = release };
    }
};

fn restoreHistoryAllocationCase(allocator: std.mem.Allocator, with_model_error: bool) !void {
    var memory: RestoreTestMemory = .{ .allocator = allocator };
    const projection = memory.projection();
    var wire = reviewTestRun();
    wire.diagnostic = "safe diagnostic";
    if (with_model_error) wire.model_error = .{
        .run_id = std.math.maxInt(u64),
        .category = .rate_limited,
        .message = "服务拒绝",
        .code = "future-code",
        .type = "",
        .request_id = null,
        .http_status = 200,
        .retry = .unknown,
        .retry_after_ms = std.math.maxInt(u64),
        .attempts = 2,
        .truncated = true,
        .host_redacted = true,
        .host_truncated = false,
    };
    var inputs = [_]AdditionalInputWire{.{ .id = 1, .after_output_count = 0, .operation_id = "input-1", .text = "constraint", .redacted = false, .sequence = null, .adopted_turn = null, .order = null, .state = "unknown" }};
    wire.additional_inputs = &inputs;
    var restored = try restoreRun(projection, 1, wire);
    defer deinitRestoredRun(projection, &restored);
    try std.testing.expect(restored.execution == null);
    try std.testing.expectEqual(@as(usize, 1), restored.additional_inputs.len);
    try std.testing.expectEqual(@as(usize, 0), restored.tools.len);
    try std.testing.expectEqual(@as(usize, 0), restored.file_changes.len);
    try std.testing.expectEqual(@as(usize, 0), restored.commentary_ends.len);
    try std.testing.expectEqual(wire.diagnostic.len, restored.terminal_diagnostic.len);
    try std.testing.expectEqualStrings("constraint", restored.additional_inputs[0].?.text);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const projected = try projectRun(arena.allocator(), &restored);
    const before = try std.json.Stringify.valueAlloc(allocator, wire, .{});
    defer allocator.free(before);
    const after = try std.json.Stringify.valueAlloc(allocator, projected, .{});
    defer allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "why a message was not taken in is read back whole: its code, its words and that nothing was sent" {
    const allocator = std.testing.allocator;
    var memory: RestoreTestMemory = .{ .allocator = allocator };
    const projection = memory.projection();
    var wire = reviewTestRun();
    wire.model_error = .{
        .run_id = 7,
        .category = .context_window,
        .message = "The message is about 402K tokens. The model takes at most 197K tokens.",
        .code = "message_exceeds_context_window",
        .type = null,
        .request_id = null,
        .http_status = null,
        .retry = .not_retryable,
        .retry_after_ms = null,
        .attempts = 0,
        .truncated = false,
        .host_redacted = false,
        .host_truncated = false,
    };
    var restored = try restoreRun(projection, 1, wire);
    defer deinitRestoredRun(projection, &restored);
    const kept = restored.terminal_payload.model_error.?.detail.view();
    try std.testing.expectEqualStrings(wire.model_error.?.code.?, kept.code.?);
    try std.testing.expectEqualStrings(wire.model_error.?.message, kept.message);
    try std.testing.expectEqual(0, kept.attempts);
}

test "a Run carries an execution loss only where every layer allows one" {
    // The same table the Renderer's decoder is tested against
    // (scripts/app-contract.test.mjs), and the rule history's triggers hold.
    const Case = struct { phase: []const u8, outcome: []const u8, cause: ?[]const u8, executionLoss: ?[]const u8, legal: bool };
    const cases = try std.json.parseFromSlice([]const Case, std.testing.allocator, @embedFile("execution_loss_terminals.fixture"), .{});
    defer cases.deinit();
    try std.testing.expect(cases.value.len >= 8);
    var memory: RestoreTestMemory = .{ .allocator = std.testing.allocator };
    const projection = memory.projection();
    for (cases.value) |case| {
        var runs = [_]RunWire{reviewTestRun()};
        runs[0].phase = case.phase;
        runs[0].outcome = case.outcome;
        runs[0].cause = case.cause;
        runs[0].execution_loss = case.executionLoss;
        runs[0].assistant = "";
        runs[0].assistant_output_kind = null;
        runs[0].assistant_output_start = null;
        var task = reviewTestTask();
        task.next_run_generation = runs[0].generation;
        task.completion_seen_run_id = null;
        task.runs = &runs;
        if (case.legal) {
            try validateTask(std.testing.allocator, task, testLimits());
            var restored = try restoreRun(projection, 1, runs[0]);
            defer deinitRestoredRun(projection, &restored);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const projected = try projectRun(arena.allocator(), &restored);
            try std.testing.expectEqual(case.executionLoss == null, projected.execution_loss == null);
        } else {
            try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
            try std.testing.expectError(error.TaskStoreCorrupt, restoreRun(projection, 1, runs[0]));
        }
    }
}

test "a continuation names an earlier Run of its own Task" {
    var runs = [_]RunWire{ reviewTestRun(), reviewTestRun() };
    runs[1].id = 2;
    runs[1].generation = 2;
    runs[1].recovery_source_run_id = 1;
    var task = reviewTestTask();
    task.next_run_generation = 2;
    task.runs = &runs;
    try validateTask(std.testing.allocator, task, testLimits());
    for ([_]u64{ 0, 2, 3, 9 }) |source| {
        runs[1].recovery_source_run_id = source;
        try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    }
    // The unreported tools earlier history kept are a bounded list of names.
    runs[1].recovery_source_run_id = 1;
    runs[1].unfinished_tools = &.{.{ .value = "" }};
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    const many: [task_state.max_unfinished_tool_names + 1]UnfinishedToolName = @splat(.{ .value = "Bash" });
    runs[1].unfinished_tools = &many;
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    runs[1].unfinished_tools = many[0..task_state.max_unfinished_tool_names];
    try validateTask(std.testing.allocator, task, testLimits());
    // Each name is a JSON string, wherever the wire is read from: the bytes
    // of an array are refused, as an identity's are.
    const names = try std.json.parseFromSlice([]const UnfinishedToolName, std.testing.allocator, "[\"Bash\",\"Write\"]", .{});
    defer names.deinit();
    try std.testing.expectEqualStrings("Write", names.value[1].value);
    try std.testing.expectError(error.UnexpectedToken, std.json.parseFromSlice([]const UnfinishedToolName, std.testing.allocator, "[[66,97,115,104]]", .{}));
    const written = try std.json.Stringify.valueAlloc(std.testing.allocator, names.value, .{});
    defer std.testing.allocator.free(written);
    try std.testing.expectEqualStrings("[\"Bash\",\"Write\"]", written);
}

test "a goal's round is kept as a Run that names the message, and never as a waiting message" {
    const round: RunInputWire = .{ .kind = "goal", .text = null, .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .redacted = false, .goal_run_id = 1 };
    var runs = [_]RunWire{ reviewTestRun(), reviewTestRun(), reviewTestRun() };
    for (runs[1..], 2..) |*run, id| {
        run.id = id;
        run.generation = id;
        run.input = round;
    }
    var task = reviewTestTask();
    task.next_run_generation = 3;
    task.runs = &runs;
    try validateTask(std.testing.allocator, task, testLimits());
    // As it is written and read again. Rows from before have no such field.
    var memory: RestoreTestMemory = .{ .allocator = std.testing.allocator };
    const projection = memory.projection();
    var restored = try restoreRun(projection, 1, runs[2]);
    defer deinitRestoredRun(projection, &restored);
    try std.testing.expectEqual(1, restored.input.goal.run_id);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualDeep(round, (try projectRun(arena.allocator(), &restored)).input);
    const written = try std.json.Stringify.valueAlloc(std.testing.allocator, round, .{});
    defer std.testing.allocator.free(written);
    const read = try std.json.parseFromSlice(RunInputWire, std.testing.allocator, written, .{});
    defer read.deinit();
    try std.testing.expectEqual(@as(?u64, 1), read.value.goal_run_id);
    const older = try std.json.parseFromSlice(RunInputWire, std.testing.allocator, "{\"kind\":\"text\",\"text\":\"/goal x\",\"skill_id\":null,\"catalog_revision\":null,\"invocation_name\":null,\"display_name\":null,\"argument_values\":null,\"redacted\":false}", .{});
    defer older.deinit();
    try std.testing.expectEqual(@as(?u64, null), older.value.goal_run_id);
    // It names an earlier message of the Task, and holds nothing else.
    for ([_]?u64{ null, 0, 2, 3, 9 }) |id| {
        runs[2].input.goal_run_id = id;
        try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    }
    runs[2].input = round;
    runs[2].input.text = "x";
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    runs[2].input = runs[0].input;
    runs[2].input.goal_run_id = 1;
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    runs[2].input = round;
    var submissions = [_]InputSubmissionWire{.{ .submission = .{ .operation_id = "goal-2-7", .received_at_unix_ms = null, .anchor_run_id = null, .after_output_count = 0 }, .input = round, .state = "waiting" }};
    task.input_submissions = &submissions;
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
}

test "a message that set a goal keeps the mark that it is open, and only such a message has one" {
    var runs = [_]RunWire{reviewTestRun()};
    runs[0].input = .{ .kind = "text", .text = "/goal x", .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .redacted = false, .goal_open = true };
    var task = reviewTestTask();
    task.next_run_generation = runs[0].generation;
    task.runs = &runs;
    try validateTask(std.testing.allocator, task, testLimits());
    var memory: RestoreTestMemory = .{ .allocator = std.testing.allocator };
    const projection = memory.projection();
    var restored = try restoreRun(projection, 1, runs[0]);
    defer deinitRestoredRun(projection, &restored);
    try std.testing.expect(restored.input.text.goal_open);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualDeep(runs[0].input, (try projectRun(arena.allocator(), &restored)).input);
    // Once it is over, and in every row from before, there is none.
    restored.input.text.goal_open = false;
    try std.testing.expectEqual(null, (try projectRun(arena.allocator(), &restored)).input.goal_open);
    const older = try std.json.parseFromSlice(RunInputWire, std.testing.allocator, "{\"kind\":\"text\",\"text\":\"/goal x\",\"skill_id\":null,\"catalog_revision\":null,\"invocation_name\":null,\"display_name\":null,\"argument_values\":null,\"redacted\":false}", .{});
    defer older.deinit();
    try std.testing.expectEqual(null, older.value.goal_open);
    runs[0].input.goal_open = false;
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    runs[0].input.goal_open = true;
    runs[0].input.skill_id = "s";
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
}

test "a retry is kept as a Run with a source and nothing written, and never as a waiting message" {
    const retry: RunInputWire = .{ .kind = "retry", .text = null, .skill_id = null, .catalog_revision = null, .invocation_name = null, .display_name = null, .argument_values = null, .redacted = false };
    var runs = [_]RunWire{ reviewTestRun(), reviewTestRun() };
    runs[1].id = 2;
    runs[1].generation = 2;
    runs[1].recovery_source_run_id = 1;
    runs[1].input = retry;
    var task = reviewTestTask();
    task.next_run_generation = 2;
    task.runs = &runs;
    try validateTask(std.testing.allocator, task, testLimits());
    // Restored and saved again as it was.
    var memory: RestoreTestMemory = .{ .allocator = std.testing.allocator };
    const projection = memory.projection();
    var restored = try restoreRun(projection, 1, runs[1]);
    defer deinitRestoredRun(projection, &restored);
    try std.testing.expect(restored.input == .retry);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualDeep(retry, (try projectRun(arena.allocator(), &restored)).input);
    // Without a source nothing says what it retried; with any content it is
    // not a retry.
    runs[1].recovery_source_run_id = null;
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    runs[1].recovery_source_run_id = 1;
    runs[1].input.text = "";
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    runs[1].input = retry;
    runs[1].input.redacted = true;
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
    runs[1].input = retry;
    var submissions = [_]InputSubmissionWire{.{ .submission = .{ .operation_id = "retry-1", .received_at_unix_ms = null, .anchor_run_id = null, .after_output_count = 0 }, .input = retry, .state = "waiting" }};
    task.input_submissions = &submissions;
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, task, testLimits()));
}

test "a Run ended by the environment-fault breaker keeps the fault AgentCore named" {
    var memory: RestoreTestMemory = .{ .allocator = std.testing.allocator };
    const projection = memory.projection();
    var runs = [_]RunWire{reviewTestRun()};
    runs[0].phase = "failed";
    runs[0].outcome = "failed";
    runs[0].cause = "environment_unavailable";
    runs[0].environment_fault = .{ .tool = "mcp__metateam__0123456789abcdef", .code = "instance_unavailable" };
    var restored = try restoreRun(projection, 1, runs[0]);
    defer deinitRestoredRun(projection, &restored);
    const fault = restored.terminal_payload.environment_fault.?;
    try std.testing.expectEqualStrings("mcp__metateam__0123456789abcdef", fault.toolName());
    try std.testing.expectEqualStrings("instance_unavailable", fault.codeName());
    try std.testing.expect(fault.tripped());
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const projected = try projectRun(arena.allocator(), &restored);
    const before = try std.json.Stringify.valueAlloc(std.testing.allocator, runs[0], .{});
    defer std.testing.allocator.free(before);
    const after = try std.json.Stringify.valueAlloc(std.testing.allocator, projected, .{});
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);

    var workspaces = [_]WorkspaceWire{.{ .id = 1, .epoch = 1, .kind = "manual", .canonical_root = "/tmp/repo", .display_name = "repo", .visible = true, .recent_order = 1 }};
    var tasks = [_]TaskWire{reviewTestTask()};
    tasks[0].runs = &runs;
    // A completion is acknowledged only for a completed Run.
    tasks[0].completion_seen_run_id = null;
    tasks[0].next_run_generation = runs[0].generation;
    var output: [64 * 1024]u8 = undefined;
    const bytes = try encode(&output, .{
        .next_workspace_id = 2,
        .next_workspace_recent_order = 2,
        .next_task_id = 2,
        .next_task_recent_order = 2,
        .workspaces = &workspaces,
        .tasks = &tasks,
    }, testLimits());
    var parsed = try decode(std.testing.allocator, bytes, testLimits());
    defer parsed.deinit();
    try std.testing.expectEqualStrings("environment_unavailable", parsed.value.tasks[0].runs[0].cause.?);
    try std.testing.expectEqualStrings("instance_unavailable", parsed.value.tasks[0].runs[0].environment_fault.?.code);

    // A fault belongs only to the breaker's cause, and stays within the
    // Agent's bounds.
    runs[0].cause = "tool_failure";
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, tasks[0], testLimits()));
    runs[0].cause = "environment_unavailable";
    runs[0].environment_fault = .{ .tool = "", .code = "working_dir_unavailable" };
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, tasks[0], testLimits()));
    runs[0].environment_fault = .{ .tool = "x" ** 65, .code = "working_dir_unavailable" };
    try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, tasks[0], testLimits()));
    // The breaker's cause without a fault is a valid record.
    runs[0].environment_fault = null;
    try validateTask(std.testing.allocator, tasks[0], testLimits());
}

// Which terminal values of a Run history accepts. Task's acceptance must only
// ever store what passes here: these rows are the bound it is held to.
test "terminal values history accepts are pinned (S2 table)" {
    const Row = struct {
        name: []const u8,
        cause: []const u8 = "environment_unavailable",
        fault: ?EnvironmentFaultWire = null,
        diagnostic: []const u8 = "",
        valid: bool,
    };
    const limits = testLimits();
    const over_limit = "x" ** (agent.EnvironmentFault.text_bytes + 1);
    const at_limit = "x" ** agent.EnvironmentFault.text_bytes;
    const long_diagnostic = try std.testing.allocator.alloc(u8, limits.max_terminal_diagnostic_bytes + 1);
    defer std.testing.allocator.free(long_diagnostic);
    @memset(long_diagnostic, 'd');
    for ([_]Row{
        .{ .name = "fault", .fault = .{ .tool = "Bash", .code = "working_dir_unavailable" }, .valid = true },
        .{ .name = "fault at the text bound", .fault = .{ .tool = at_limit, .code = at_limit }, .valid = true },
        .{ .name = "fault without a code", .fault = .{ .tool = "Bash", .code = "" }, .valid = true },
        .{ .name = "fault without a tool", .fault = .{ .tool = "", .code = "working_dir_unavailable" }, .valid = false },
        .{ .name = "fault tool over the bound", .fault = .{ .tool = over_limit, .code = "x" }, .valid = false },
        .{ .name = "fault code over the bound", .fault = .{ .tool = "Bash", .code = over_limit }, .valid = false },
        .{ .name = "fault tool that is not UTF-8", .fault = .{ .tool = "Ba\xffsh", .code = "x" }, .valid = false },
        .{ .name = "fault of another cause", .cause = "tool_failure", .fault = .{ .tool = "Bash", .code = "x" }, .valid = false },
        .{ .name = "breaker cause without a fault", .valid = true },
        .{ .name = "diagnostic", .diagnostic = "plain", .valid = true },
        .{ .name = "diagnostic ending in part of a character", .diagnostic = "abc\xc3", .valid = false },
        .{ .name = "diagnostic holding a byte that is not UTF-8", .diagnostic = "abc\xffdef", .valid = false },
        .{ .name = "diagnostic over its bound", .diagnostic = long_diagnostic, .valid = false },
    }) |row| {
        errdefer std.debug.print("history terminal row {s}\n", .{row.name});
        var runs = [_]RunWire{reviewTestRun()};
        runs[0].phase = "failed";
        runs[0].outcome = "failed";
        runs[0].cause = row.cause;
        runs[0].environment_fault = row.fault;
        runs[0].diagnostic = row.diagnostic;
        var tasks = [_]TaskWire{reviewTestTask()};
        tasks[0].runs = &runs;
        tasks[0].completion_seen_run_id = null;
        tasks[0].next_run_generation = runs[0].generation;
        if (row.valid) try validateTask(std.testing.allocator, tasks[0], limits) else try std.testing.expectError(error.Invalid, validateTask(std.testing.allocator, tasks[0], limits));
    }
}

test "restored history allocates actual contents without Run execution and preserves wire facts under OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, restoreHistoryAllocationCase, .{false});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, restoreHistoryAllocationCase, .{true});
    // This is a history record memory bound, independent of the input capacity.
    try std.testing.expect(@sizeOf(task_state.RunRecord) < 4096);
}

test "a review audit keeps its time and usage, and refuses combinations no review produces" {
    var runs = [_]RunWire{reviewTestRun()};
    var task = reviewTestTask();
    task.runs = &runs;
    const spent: UsageWire = .{ .input_tokens = 11, .output_tokens = 7, .cache_read_input_tokens = 3, .cache_creation_input_tokens = 2 };
    var record = UiRecordWire{
        .request_id = 1,
        .run_id = 1,
        .order = 1,
        .kind = "permission",
        .state = "allowed_once",
        .detail = "Bash",
        .item_count = 0,
        .detail_truncated = false,
        .redacted = false,
        .answered_by = "user",
        .review = .{ .outcome = "needs_user", .cause = "reviewer_concern", .reason = "Confirm this publication.", .duration_ms = 3_250, .usage = spent },
    };
    try validateReviewAudit(record, task);
    const restored = restoreUiRecord(record);
    try std.testing.expectEqual(@as(?u64, 3_250), restored.review.?.duration_ms);
    try std.testing.expectEqual(@as(u64, 11), restored.review.?.usage.?.input_tokens);
    try std.testing.expectEqual(@as(u64, 2), restored.review.?.usage.?.cache_creation_input_tokens);
    // Written before version 28: neither field.
    record.review = .{ .outcome = "needs_user", .cause = "reviewer_concern", .reason = "Confirm this publication." };
    try validateReviewAudit(record, task);
    // A decision that reports its time reports what its reply used.
    record.review = .{ .outcome = "needs_user", .cause = "reviewer_concern", .reason = "Confirm this publication.", .duration_ms = 3_250 };
    try std.testing.expectError(error.Invalid, validateReviewAudit(record, task));
    // A failure may have spent tokens, or not.
    record.review = .{ .outcome = "failed", .cause = "invalid_response", .reason = null, .duration_ms = 60_000, .usage = spent };
    try validateReviewAudit(record, task);
    record.review = .{ .outcome = "failed", .cause = "timeout", .reason = null, .duration_ms = 60_000 };
    try validateReviewAudit(record, task);
    // Never reviewed: no time, no usage.
    record.review = .{ .outcome = "not_started", .cause = "sensitive_location", .reason = null, .duration_ms = 1 };
    try std.testing.expectError(error.Invalid, validateReviewAudit(record, task));
    record.review = .{ .outcome = "not_started", .cause = "sensitive_location", .reason = null, .usage = spent };
    try std.testing.expectError(error.Invalid, validateReviewAudit(record, task));
    // Superseded: a person answered first, or the Run ended.
    record.review = .{ .outcome = "superseded", .cause = null, .reason = null, .duration_ms = 1_500 };
    try validateReviewAudit(record, task);
    try std.testing.expectEqual(task_state.UiRecord.ReviewOutcome.superseded, restoreUiRecord(record).review.?.outcome);
    record.state = "cancelled";
    record.answered_by = null;
    try validateReviewAudit(record, task);
    record.state = "allowed_once";
    record.answered_by = "user";
    for ([_]ReviewWire{
        .{ .outcome = "superseded", .cause = "state_changed", .reason = null },
        .{ .outcome = "superseded", .cause = null, .reason = "No reason." },
        .{ .outcome = "superseded", .cause = null, .reason = null, .usage = spent },
    }) |review| {
        record.review = review;
        try std.testing.expectError(error.Invalid, validateReviewAudit(record, task));
    }
    // An unattended request released unanswered while the reviewer held
    // it (its plan came due again): nobody answered, the review is void.
    runs[0].permission_interaction = "noninteractive";
    record.state = "unanswered";
    record.answered_by = null;
    record.review = .{ .outcome = "superseded", .cause = null, .reason = null, .duration_ms = 900 };
    try validateReviewAudit(record, task);
    record.review = .{ .outcome = "needs_user", .cause = "reviewer_concern", .reason = "Confirm.", .duration_ms = 900, .usage = spent };
    try validateReviewAudit(record, task);
    runs[0].permission_interaction = "interactive";
    record.state = "allowed_once";
    // Never on the reviewer's own answer, nor on a policy answer.
    record.review = .{ .outcome = "superseded", .cause = null, .reason = null };
    record.answered_by = "reviewer";
    record.review_reason = "Bounded.";
    try std.testing.expectError(error.Invalid, validateReviewAudit(record, task));
    record.answered_by = "policy";
    record.review_reason = null;
    record.policy_basis = "grant";
    record.grant_id = 4;
    try std.testing.expectError(error.Invalid, validateReviewAudit(record, task));
}

test "permission handoff summary survives user and cancellation history without reviewer attribution" {
    var runs = [_]RunWire{reviewTestRun()};
    var task = reviewTestTask();
    task.runs = &runs;
    var record = UiRecordWire{
        .request_id = 1,
        .run_id = 1,
        .order = 1,
        .kind = "permission",
        .state = "allowed_once",
        .detail = "Bash",
        .item_count = 0,
        .detail_truncated = false,
        .redacted = false,
        .answered_by = "user",
        .review = .{ .outcome = "needs_user", .cause = "reviewer_concern", .reason = "Confirm this publication." },
    };
    try validateReviewAudit(record, task);
    const restored = restoreUiRecord(record);
    try std.testing.expect(restored.reviewReason() == null);
    try std.testing.expectEqualStrings("Confirm this publication.", restored.review.?.reasonText().?);
    record.state = "cancelled";
    record.answered_by = null;
    try validateReviewAudit(record, task);
    record.review_reason = "Must not attribute a user answer to the reviewer.";
    try std.testing.expectError(error.Invalid, validateReviewAudit(record, task));
    record.review_reason = null;
    record.review.?.reason = "bad\nreason";
    try std.testing.expectError(error.Invalid, validateReviewAudit(record, task));
    record.review = .{ .outcome = "failed", .cause = "timeout", .reason = null };
    try validateReviewAudit(record, task);
}
