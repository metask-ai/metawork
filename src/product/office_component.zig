//! The Office Python component: its locked inputs, its state and the user's
//! actions on it. Product decides the state; Application runs the jobs it
//! starts. Callers request actions on a revision, never supply a package
//! location or an interpreter.
const std = @import("std");
const builtin = @import("builtin");

pub const target = switch (builtin.os.tag) {
    .macos => "macos-",
    .windows => "windows-",
    else => "unsupported-",
} ++ @tagName(builtin.cpu.arch);

pub const Input = struct {
    name: []const u8,
    bytes: u64,
    sha256: []const u8,
    mirror: []const u8,
    upstream: []const u8,
};

const File = struct { bytes: u64, sha256: []const u8, url: []const u8 };
const Platform = struct { runtime: []const u8, wheels: []const []const u8, installedBytes: u64, indexSha256: []const u8 };
const Lock = struct {
    schema: u8,
    /// The date the lock was made, `YYYY.MM.DD`: the version the component
    /// reports. Its identity is still the digest of the inputs below and of
    /// the inventory each target installs.
    version: []const u8,
    python: []const u8,
    inputs: std.json.ArrayHashMap(File),
    targets: std.json.ArrayHashMap(Platform),
};

/// The download site keeps each upstream original under its own name, in
/// paths that name neither the application nor the component.
pub const mirror_runtime_prefix = "https://downloads.metask-ai.com/python/cpython/";
pub const mirror_wheel_prefix = "https://downloads.metask-ai.com/python/wheels/";
pub const runtime_prefix = "https://github.com/astral-sh/python-build-standalone/releases/download/";
pub const wheel_prefix = "https://files.pythonhosted.org/packages/";

pub const Spec = struct {
    version: []const u8,
    python: []const u8,
    bytes: u64,
    installedBytes: u64,
    sha256: []const u8,
    indexSha256: []const u8,
    executable: []const u8,
    site: []const u8,
    inputs: []const Input,

    pub fn selected(a: std.mem.Allocator, raw: []const u8) !Spec {
        const lock = try std.json.parseFromSliceLeaky(Lock, a, raw, .{});
        if (lock.schema != 3) return error.InvalidManifest;
        if (lock.version.len == 0 or lock.version.len > 32) return error.InvalidManifest;
        for (lock.version) |c| if (!(std.ascii.isDigit(c) or c == '.')) return error.InvalidManifest;
        const platform = lock.targets.map.get(target) orelse return error.UnsupportedTarget;
        if (platform.wheels.len == 0 or platform.wheels.len > 32 or platform.installedBytes == 0 or platform.installedBytes > 512 * 1024 * 1024) return error.InvalidManifest;
        var digest: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&digest, platform.indexSha256);
        if (platform.indexSha256.len != 64) return error.InvalidManifest;
        const files = try a.alloc(Input, 1 + platform.wheels.len);
        var sum: u64 = 0;
        // What is installed: the inputs and the tree assembled from them, so
        // a generation assembled under other rules is another component,
        // installed anew, and not a damaged one.
        var identity = std.crypto.hash.sha2.Sha256.init(.{});
        identity.update("office-runtime/3/");
        identity.update(target);
        identity.update(&digest);
        for (files, 0..) |*input, i| {
            const name = if (i == 0) platform.runtime else platform.wheels[i - 1];
            if (name.len == 0 or name.len > 200) return error.InvalidManifest;
            for (name) |c| if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-+_.", c) != null)) return error.InvalidManifest;
            const file = lock.inputs.map.get(name) orelse return error.InvalidManifest;
            if (file.bytes == 0 or file.bytes > 128 * 1024 * 1024 or file.sha256.len != 64 or
                !std.mem.startsWith(u8, file.url, if (i == 0) runtime_prefix else wheel_prefix) or
                !std.mem.endsWith(u8, name, if (i == 0) "-install_only_stripped.tar.gz" else ".whl")) return error.InvalidManifest;
            _ = try std.fmt.hexToBytes(&digest, file.sha256);
            identity.update(&.{0});
            identity.update(name);
            identity.update(&digest);
            input.* = .{ .name = name, .bytes = file.bytes, .sha256 = file.sha256, .upstream = file.url, .mirror = try mirrorUrl(a, if (i == 0) mirror_runtime_prefix else mirror_wheel_prefix, name) };
            sum += file.bytes;
        }
        const patch = std.mem.lastIndexOfScalar(u8, lock.python, '.') orelse return error.InvalidManifest;
        const series = lock.python[0..patch];
        const windows = builtin.os.tag == .windows;
        return .{
            .version = lock.version,
            .python = lock.python,
            .bytes = sum,
            .inputs = files,
            .installedBytes = platform.installedBytes,
            .indexSha256 = platform.indexSha256,
            .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(identity.finalResult(), .lower)),
            .executable = if (windows) "python/python.exe" else try std.mem.concat(a, u8, &.{ "python/bin/python", series }),
            .site = if (windows) "python/Lib/site-packages" else try std.mem.concat(a, u8, &.{ "python/lib/python", series, "/site-packages" }),
        };
    }
};

/// The site path of a locked file name, percent-encoded as upstream writes
/// it: `+` becomes `%2B`. Names hold only letters, digits and `-+_.`.
fn mirrorUrl(a: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, prefix);
    for (name) |c| if (c == '+') try out.appendSlice(a, "%2B") else try out.append(a, c);
    return out.toOwnedSlice(a);
}

pub fn isMirror(url: []const u8) bool {
    return std.mem.startsWith(u8, url, mirror_runtime_prefix) or std.mem.startsWith(u8, url, mirror_wheel_prefix);
}

pub const Phase = enum { not_installed, downloading, verifying, installing, ready, cancelled, failed, repair_required };
/// Why an installation stopped. `timeout` is a local step that ran past its
/// limit; `blocked` is the system refusing to run the interpreter.
pub const Failure = enum { network, checksum, archive, no_space, storage, imports, blocked, timeout };
/// Where a failure came from: the download service, or this computer.
pub const FailureSource = enum { service, environment };
pub const Action = enum { install, repair, reinstall, cancel };
pub const Snapshot = struct {
    phase: Phase = .not_installed,
    reason: ?Failure = null,
    revision: u32 = 1,
    version: []const u8,
    python: []const u8,
    bytes: u64,
    installedBytes: u64,
    received: u64 = 0,
    /// The stage a cancelled job had reached: downloading, verifying or
    /// installing. Null in every other phase.
    cancelled_stage: ?Phase = null,

    /// Where the current failure came from, if there is one. A checksum
    /// that no longer matches what is installed is this computer's; one
    /// that does not match a download is the service's.
    pub fn failureSource(self: Snapshot) ?FailureSource {
        const reason = self.reason orelse return null;
        return switch (reason) {
            .network, .archive => .service,
            .checksum => if (self.phase == .repair_required) .environment else .service,
            .no_space, .storage, .imports, .blocked, .timeout => .environment,
        };
    }

    pub fn busy(self: Snapshot) bool {
        return switch (self.phase) {
            .downloading, .verifying, .installing => true,
            else => false,
        };
    }
    pub fn allows(self: Snapshot, action: Action) bool {
        return switch (action) {
            .cancel => self.busy(),
            .install => self.phase == .not_installed or self.phase == .cancelled or self.phase == .failed,
            .repair => self.phase == .repair_required,
            .reinstall => self.phase == .ready,
        };
    }
};

/// One piece of work Application runs for the component. Its id ties every
/// report to it; a report for any other id is stale.
pub const Job = u64;

/// What Application is asked to do.
pub const Command = union(enum) {
    /// Clean up interrupted and retired work, then verify what is published.
    recover: Job,
    /// Publish a verified generation. With `reuse`, a published generation
    /// that still verifies in full is kept instead of downloading again.
    install: struct { job: Job, reuse: bool },
    cancel: Job,
};

/// Application's name for one published generation of the component. Product
/// only carries it back to ask for that generation's interpreter (`Jobs`).
pub const Generation = [43]u8;

/// How a job ended.
pub const Result = union(enum) {
    /// Nothing is published.
    absent,
    /// The generation that verified.
    ready: Generation,
    repair: Failure,
    failed: Failure,
    cancelled,
};

/// The error behind a failure as the job met it, and the status of a
/// download the service refused, for the failure's one record.
pub const Cause = struct { err: anyerror, http_status: ?u16 = null };

/// What Application reports about a job.
pub const Event = union(enum) {
    stage: Phase,
    progress: u64,
    finished: Result,
};

/// The locked component the Runtime describes.
pub const Description = struct {
    version: []const u8,
    python: []const u8,
    bytes: u64,
    installed_bytes: u64,
};

/// How Application reaches the Runtime Product Control holds, on the main
/// thread. Times are milliseconds on Application's clock.
pub const Management = struct {
    context: *anyopaque,
    /// Once, at startup: the Runtime learns the locked component and starts
    /// recovery. Null while Product is shutting down.
    recover_fn: *const fn (*anyopaque, Description) ?Command,
    request_fn: *const fn (*anyopaque, u64, u32, Action) Answer,
    /// A finished job that failed passes the error behind its reason.
    report_fn: *const fn (*anyopaque, u64, Job, Event, ?Cause) void,
};

pub const Answer = struct {
    accepted: bool,
    /// Work to hand to Application; null when nothing new starts.
    command: ?Command = null,
};

/// How Product Control reaches the jobs Application runs, on the main thread.
pub const Jobs = struct {
    context: *anyopaque,
    run_fn: *const fn (*anyopaque, Command) void,
    /// The absolute path of `generation`'s interpreter, written to `buffer`.
    /// Null unless it is the generation Application last verified.
    interpreter_fn: *const fn (*anyopaque, Generation, []u8) ?[]const u8,
};

/// The component's state and the user's actions on it. It runs on the main
/// thread and does no I/O: Application runs each job it starts and reports
/// back by job id.
pub const Runtime = struct {
    /// Before recovery reports, the installed state is not known yet.
    view: Snapshot = .{ .phase = .verifying, .version = "", .python = "", .bytes = 0, .installedBytes = 0 },
    version: [64]u8 = undefined,
    version_len: usize = 0,
    python: [32]u8 = undefined,
    python_len: usize = 0,
    job: ?Job = null,
    kind: enum { recover, install } = .recover,
    next: Job = 1,
    /// The generation the last job verified, while the component is ready.
    verified: ?Generation = null,
    /// When the current installation began, for the state log.
    install_started_ms: ?u64 = null,

    pub fn recover(self: *Runtime, description: Description) Command {
        std.debug.assert(self.job == null);
        self.version_len = copy(&self.version, description.version);
        self.python_len = copy(&self.python, description.python);
        self.view.bytes = description.bytes;
        self.view.installedBytes = description.installed_bytes;
        self.kind = .recover;
        self.view.phase = .verifying;
        return .{ .recover = self.begin() };
    }

    fn copy(buffer: []u8, text: []const u8) usize {
        const len = @min(buffer.len, text.len);
        @memcpy(buffer[0..len], text[0..len]);
        return len;
    }

    /// A user action at `now_ms`: an installation it starts is timed from
    /// then.
    pub fn requestAt(self: *Runtime, now_ms: u64, revision: u32, action: Action) Answer {
        const answer = self.request(revision, action);
        if (answer.command) |command| if (command == .install) {
            self.install_started_ms = now_ms;
        };
        return answer;
    }

    /// How long the current installation has run; 0 before one began.
    pub fn installElapsedMs(self: *const Runtime, now_ms: u64) i64 {
        const started = self.install_started_ms orelse return 0;
        return @intCast(now_ms -| started);
    }

    /// A user action on the revision the user saw.
    pub fn request(self: *Runtime, revision: u32, action: Action) Answer {
        if (action == .cancel) {
            // Cancelling a finished job changes nothing; repeating it while
            // the job runs asks for the same cancellation again.
            if (self.job == null or revision != self.view.revision or !self.view.busy()) return .{ .accepted = false };
            return .{ .accepted = true, .command = .{ .cancel = self.job.? } };
        }
        // A second installation request shares the one already running.
        if (self.job != null and self.kind == .install) return .{ .accepted = true };
        if (self.job != null or revision != self.view.revision or !self.view.allows(action)) return .{ .accepted = false };
        self.kind = .install;
        self.view.revision +%= 1;
        self.view.phase = .downloading;
        self.view.reason = null;
        self.view.received = 0;
        self.view.cancelled_stage = null;
        self.verified = null;
        // Installing and repairing keep a published generation that verifies
        // in full; only reinstalling always assembles a new one.
        return .{ .accepted = true, .command = .{ .install = .{ .job = self.begin(), .reuse = action != .reinstall } } };
    }

    /// False when the report is for a job that is not the current one.
    pub fn report(self: *Runtime, job: Job, event: Event) bool {
        if (self.job == null or self.job.? != job) return false;
        switch (event) {
            .stage => |phase| switch (phase) {
                .downloading, .verifying, .installing => self.view.phase = phase,
                else => {},
            },
            .progress => |bytes| self.view.received = @min(bytes, self.view.bytes),
            .finished => |result| {
                self.job = null;
                self.verified = if (result == .ready) result.ready else null;
                self.view.cancelled_stage = if (result == .cancelled) self.view.phase else null;
                self.view.reason = switch (result) {
                    .repair, .failed => |reason| reason,
                    else => null,
                };
                self.view.phase = switch (result) {
                    .absent => .not_installed,
                    .ready => .ready,
                    .repair => .repair_required,
                    .failed => .failed,
                    .cancelled => .cancelled,
                };
            },
        }
        return true;
    }

    /// What a Task's card offers the user: what the state allows, but
    /// never reinstalling, and cancelling only an installation, not the
    /// verification at startup.
    pub fn offers(self: *const Runtime, action: Action) bool {
        return switch (action) {
            .reinstall => false,
            .cancel => self.job != null and self.kind == .install and self.view.busy(),
            .install, .repair => self.view.allows(action),
        };
    }

    /// The generation to run while the component is ready.
    pub fn ready(self: *const Runtime) ?Generation {
        return if (self.view.phase == .ready) self.verified else null;
    }

    /// Valid while the Runtime is neither changed nor moved.
    pub fn snapshot(self: *const Runtime) Snapshot {
        var view = self.view;
        view.version = self.version[0..self.version_len];
        view.python = self.python[0..self.python_len];
        return view;
    }

    fn begin(self: *Runtime) Job {
        const job = self.next;
        self.next += 1;
        self.job = job;
        return job;
    }
};

const test_description: Description = .{ .version = "2026.12.12", .python = "3.14.11", .bytes = 1000, .installed_bytes = 4000 };
const test_generation: Generation = ("generation-" ++ "a" ** 32).*;

fn testLock(a: std.mem.Allocator, schema: []const u8, version: []const u8) ![]const u8 {
    const runtime = "cpython-3.14.11+20261211-x-install_only_stripped.tar.gz";
    const digest = "\"" ++ ("ab" ** 32) ++ "\"";
    const template = "{\"schema\":@S@,\"version\":\"@V@\",\"python\":\"3.14.11\",\"inputs\":{" ++
        "\"" ++ runtime ++ "\":{\"bytes\":10,\"sha256\":" ++ digest ++ ",\"url\":\"" ++ runtime_prefix ++ "20261211/cpython-3.14.11%2B20261211-x-install_only_stripped.tar.gz\"}," ++
        "\"a-1.0-py3-none-any.whl\":{\"bytes\":5,\"sha256\":" ++ digest ++ ",\"url\":\"" ++ wheel_prefix ++ "ab/a-1.0-py3-none-any.whl\"}}," ++
        "\"targets\":{\"" ++ target ++ "\":{\"runtime\":\"" ++ runtime ++ "\",\"wheels\":[\"a-1.0-py3-none-any.whl\"],\"installedBytes\":100,\"indexSha256\":" ++ digest ++ "}}}";
    return std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, template, "@S@", schema), "@V@", version);
}

test "Office component reports the lock's version and keeps the inputs and inventory as its identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spec = try Spec.selected(a, try testLock(a, "3", "2026.12.12"));
    try std.testing.expectEqualStrings("2026.12.12", spec.version);
    try std.testing.expectEqualStrings("3.14.11", spec.python);
    try std.testing.expectEqual(@as(u64, 15), spec.bytes);
    // The interpreter and site paths follow the locked Python series.
    const windows = builtin.os.tag == .windows;
    try std.testing.expectEqualStrings(if (windows) "python/python.exe" else "python/bin/python3.14", spec.executable);
    try std.testing.expectEqualStrings(if (windows) "python/Lib/site-packages" else "python/lib/python3.14/site-packages", spec.site);
    // Relocking the same inputs on another day changes only what is reported.
    const relocked = try Spec.selected(a, try testLock(a, "3", "2027.1.5"));
    try std.testing.expectEqualStrings("2027.1.5", relocked.version);
    try std.testing.expectEqualStrings(spec.sha256, relocked.sha256);
    // The same inputs assembled into another tree are another component.
    const digest = "\"" ++ "ab" ** 32 ++ "\"";
    const reassembled = try Spec.selected(a, try std.mem.replaceOwned(u8, a, try testLock(a, "3", "2026.12.12"), "\"installedBytes\":100,\"indexSha256\":" ++ digest, "\"installedBytes\":100,\"indexSha256\":\"" ++ "cd" ** 32 ++ "\""));
    try std.testing.expect(!std.mem.eql(u8, spec.sha256, reassembled.sha256));
    for ([_][]const u8{ "", "3.14.11+20261211", "1" ** 33 }) |version|
        try std.testing.expectError(error.InvalidManifest, Spec.selected(a, try testLock(a, "3", version)));
    try std.testing.expectError(error.InvalidManifest, Spec.selected(a, try testLock(a, "2", "2026.12.12")));
}

fn testRuntime() Runtime {
    return .{};
}

test "Office component state starts verifying and settles on what recovery found" {
    var runtime = testRuntime();
    try std.testing.expectEqual(Phase.verifying, runtime.snapshot().phase);
    const recovery = runtime.recover(test_description);
    try std.testing.expectEqualStrings("2026.12.12", runtime.snapshot().version);
    try std.testing.expectEqual(@as(u64, 4000), runtime.snapshot().installedBytes);
    // Nothing can be installed until recovery has reported.
    try std.testing.expect(!runtime.request(1, .install).accepted);
    try std.testing.expect(runtime.report(recovery.recover, .{ .finished = .absent }));
    try std.testing.expectEqual(Phase.not_installed, runtime.snapshot().phase);
    try std.testing.expectEqual(@as(?Failure, null), runtime.snapshot().reason);

    var damaged = testRuntime();
    try std.testing.expect(damaged.report(damaged.recover(test_description).recover, .{ .finished = .{ .repair = .checksum } }));
    try std.testing.expectEqual(Phase.repair_required, damaged.snapshot().phase);
    try std.testing.expectEqual(Failure.checksum, damaged.snapshot().reason.?);
    try std.testing.expect(!damaged.request(1, .install).accepted);
    const repair = damaged.request(1, .repair);
    try std.testing.expect(repair.accepted);
    try std.testing.expect(repair.command.?.install.reuse);
}

test "Office component installation runs once per revision and reports progress" {
    var runtime = testRuntime();
    _ = runtime.report(runtime.recover(test_description).recover, .{ .finished = .absent });
    const revision = runtime.snapshot().revision;
    const answer = runtime.request(revision, .install);
    try std.testing.expect(answer.accepted);
    const job = answer.command.?.install.job;
    try std.testing.expect(answer.command.?.install.reuse);
    try std.testing.expectEqual(revision +% 1, runtime.snapshot().revision);
    try std.testing.expectEqual(Phase.downloading, runtime.snapshot().phase);
    // A repeated request shares the running job, whatever revision it saw.
    for ([_]Action{ .install, .reinstall, .repair }) |again| {
        const shared = runtime.request(revision, again);
        try std.testing.expect(shared.accepted);
        try std.testing.expectEqual(@as(?Command, null), shared.command);
    }
    try std.testing.expect(runtime.report(job, .{ .progress = 400 }));
    try std.testing.expectEqual(@as(u64, 400), runtime.snapshot().received);
    try std.testing.expect(runtime.report(job, .{ .progress = 5000 }));
    try std.testing.expectEqual(@as(u64, 1000), runtime.snapshot().received);
    try std.testing.expect(runtime.report(job, .{ .stage = .installing }));
    try std.testing.expect(runtime.report(job, .{ .stage = .ready })); // not a stage: ignored
    try std.testing.expectEqual(Phase.installing, runtime.snapshot().phase);
    try std.testing.expectEqual(@as(?Generation, null), runtime.ready());
    try std.testing.expect(runtime.report(job, .{ .finished = .{ .ready = test_generation } }));
    try std.testing.expectEqual(Phase.ready, runtime.snapshot().phase);
    // The generation that verified is the one to run.
    try std.testing.expectEqualStrings(&test_generation, &runtime.ready().?);
    // A stale revision is refused; reinstalling the current one starts anew.
    try std.testing.expect(!runtime.request(revision, .reinstall).accepted);
    const reinstall = runtime.request(runtime.snapshot().revision, .reinstall);
    try std.testing.expect(reinstall.command.?.install.job != job);
    try std.testing.expect(!reinstall.command.?.install.reuse);
    // While it runs, and after it fails, nothing is offered to run.
    try std.testing.expectEqual(@as(?Generation, null), runtime.ready());
    try std.testing.expect(runtime.report(reinstall.command.?.install.job, .{ .finished = .{ .failed = .network } }));
    try std.testing.expectEqual(@as(?Generation, null), runtime.ready());
}

test "Office component drops reports for any job but the current one" {
    var runtime = testRuntime();
    const recovery = runtime.recover(test_description).recover;
    _ = runtime.report(recovery, .{ .finished = .absent });
    try std.testing.expect(!runtime.report(recovery, .{ .finished = .{ .ready = test_generation } }));
    try std.testing.expectEqual(Phase.not_installed, runtime.snapshot().phase);
    const first = runtime.request(runtime.snapshot().revision, .install).command.?.install.job;
    _ = runtime.report(first, .{ .finished = .{ .failed = .network } });
    const second = runtime.request(runtime.snapshot().revision, .install).command.?.install.job;
    // The first job's late reports neither move nor end the second one.
    try std.testing.expect(!runtime.report(first, .{ .stage = .installing }));
    try std.testing.expect(!runtime.report(first, .{ .progress = 900 }));
    try std.testing.expect(!runtime.report(first, .{ .finished = .{ .ready = test_generation } }));
    try std.testing.expectEqual(Phase.downloading, runtime.snapshot().phase);
    try std.testing.expectEqual(@as(u64, 0), runtime.snapshot().received);
    try std.testing.expect(runtime.report(second, .{ .finished = .cancelled }));
    try std.testing.expectEqual(Phase.cancelled, runtime.snapshot().phase);
    // It says how far it got, until the next job starts.
    try std.testing.expectEqual(Phase.downloading, runtime.snapshot().cancelled_stage.?);
    const third = runtime.request(runtime.snapshot().revision, .install).command.?.install.job;
    try std.testing.expectEqual(@as(?Phase, null), runtime.snapshot().cancelled_stage);
    _ = runtime.report(third, .{ .stage = .installing });
    _ = runtime.report(third, .{ .finished = .cancelled });
    try std.testing.expectEqual(Phase.installing, runtime.snapshot().cancelled_stage.?);
    _ = runtime.report(runtime.request(runtime.snapshot().revision, .install).command.?.install.job, .{ .finished = .{ .failed = .network } });
    try std.testing.expectEqual(@as(?Phase, null), runtime.snapshot().cancelled_stage);
    try std.testing.expect(!runtime.report(999, .{ .finished = .{ .ready = test_generation } }));
}

test "Office component cancellation is idempotent and never moves a finished job back" {
    var runtime = testRuntime();
    _ = runtime.report(runtime.recover(test_description).recover, .{ .finished = .absent });
    _ = runtime.request(runtime.snapshot().revision, .install);
    const current = runtime.snapshot().revision;
    const job = runtime.job.?;
    for (0..2) |_| {
        const cancel = runtime.request(current, .cancel);
        try std.testing.expect(cancel.accepted);
        try std.testing.expectEqual(job, cancel.command.?.cancel);
        // Only the job's own report ends it.
        try std.testing.expectEqual(Phase.downloading, runtime.snapshot().phase);
    }
    try std.testing.expect(!runtime.request(current -% 1, .cancel).accepted);
    // The job committed before the cancellation reached it.
    try std.testing.expect(runtime.report(job, .{ .finished = .{ .ready = test_generation } }));
    for (0..2) |_| {
        const late = runtime.request(current, .cancel);
        try std.testing.expect(!late.accepted);
        try std.testing.expectEqual(@as(?Command, null), late.command);
        try std.testing.expectEqual(Phase.ready, runtime.snapshot().phase);
    }
    // Recovery can be cancelled too, as quitting does.
    var starting = testRuntime();
    const recovery = starting.recover(test_description).recover;
    try std.testing.expectEqual(recovery, starting.request(1, .cancel).command.?.cancel);
}

test "Office component offers a Task's card what it allows, but no reinstall and no cancelled startup check" {
    var runtime = testRuntime();
    const recovery = runtime.recover(test_description).recover;
    // Verifying at startup is busy, yet the card cannot cancel it.
    for ([_]Action{ .install, .repair, .reinstall, .cancel }) |action| try std.testing.expect(!runtime.offers(action));
    _ = runtime.report(recovery, .{ .finished = .absent });
    try std.testing.expect(runtime.offers(.install));
    try std.testing.expect(!runtime.offers(.cancel));
    const job = runtime.request(runtime.snapshot().revision, .install).command.?.install.job;
    try std.testing.expect(runtime.offers(.cancel));
    try std.testing.expect(!runtime.offers(.install));
    _ = runtime.report(job, .{ .finished = .{ .ready = test_generation } });
    try std.testing.expect(runtime.snapshot().allows(.reinstall));
    for ([_]Action{ .install, .repair, .reinstall, .cancel }) |action| try std.testing.expect(!runtime.offers(action));
}

test "Office component says where each failure came from" {
    const Row = struct { reason: Failure, phase: Phase = .failed, source: FailureSource };
    for ([_]Row{
        .{ .reason = .network, .source = .service },
        .{ .reason = .archive, .source = .service },
        .{ .reason = .checksum, .source = .service },
        .{ .reason = .checksum, .phase = .repair_required, .source = .environment },
        .{ .reason = .no_space, .source = .environment },
        .{ .reason = .storage, .source = .environment },
        .{ .reason = .imports, .source = .environment },
        .{ .reason = .blocked, .source = .environment },
        .{ .reason = .timeout, .source = .environment },
    }) |row| {
        var view = (Runtime{}).snapshot();
        view.phase = row.phase;
        view.reason = row.reason;
        try std.testing.expectEqual(@as(?FailureSource, row.source), view.failureSource());
    }
    try std.testing.expectEqual(@as(?FailureSource, null), (Runtime{}).snapshot().failureSource());
}
