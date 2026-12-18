//! Application's half of the Office Python component: the jobs Product's
//! `Runtime` starts. The installer downloads, verifies, assembles, publishes
//! and recovers, on one worker, and reports each job's stages and end by job
//! id. It decides no state: Product Control holds the Runtime, and
//! `Coordinator` carries commands and reports between the two.
const std = @import("std");
const builtin = @import("builtin");
const model = @import("metawork_product_office_component");
const download = @import("office_component_download.zig");
const log = @import("metawork_log_contract");
const Io = std.Io;
const Dir = Io.Dir;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

/// The directory in the data directory that holds every product component.
pub const directory_name = "components";

/// Wakes the main thread to collect what a job reported.
pub const Wake = struct {
    context: ?*anyopaque = null,
    wake_fn: ?*const fn (?*anyopaque) anyerror!void = null,

    fn signal(self: Wake) void {
        if (self.wake_fn) |wake| wake(self.context) catch {};
    }
};

/// Hands the commands of the Runtime Product Control holds to the installer,
/// and the installer's reports back, on the main thread. It holds no state
/// of its own, the way the update coordinator runs update jobs.
pub const Coordinator = struct {
    installer: Installer,
    management: model.Management,

    pub fn init(a: Allocator, io: Io, data_dir: []const u8, input_lock: []const u8, fetcher: download.Fetcher, wake: Wake, management: model.Management, sink: ?log.Sink) !Coordinator {
        return .{ .installer = try Installer.init(a, io, data_dir, input_lock, fetcher, wake, sink), .management = management };
    }

    /// Starts recovery once the Coordinator has its final address.
    pub fn start(self: *Coordinator) void {
        const command = self.management.recover_fn(self.management.context, self.installer.description()) orelse return;
        self.installer.run(command);
    }

    pub fn deinit(self: *Coordinator) void {
        self.installer.deinit();
    }

    pub fn request(self: *Coordinator, revision: u32, action: model.Action) bool {
        const answer = self.management.request_fn(self.management.context, self.nowMs(), revision, action);
        if (answer.command) |command| self.installer.run(command);
        return answer.accepted;
    }

    /// How Product Control runs the commands its Runtime starts, and finds
    /// the interpreter of the generation it reports ready. Valid while the
    /// Coordinator is neither moved nor deinitialized.
    pub fn jobs(self: *Coordinator) model.Jobs {
        return .{ .context = self, .run_fn = runCommand, .interpreter_fn = interpreterOf };
    }
    fn runCommand(context: *anyopaque, command: model.Command) void {
        const self: *Coordinator = @ptrCast(@alignCast(context));
        self.installer.run(command);
    }
    fn interpreterOf(context: *anyopaque, gen: model.Generation, buffer: []u8) ?[]const u8 {
        const self: *Coordinator = @ptrCast(@alignCast(context));
        return self.installer.interpreter(gen, buffer);
    }

    /// After a wake: hand each report to Product.
    pub fn drain(self: *Coordinator) void {
        var buffer: [Installer.mailbox_capacity + 1]Installer.Posted = undefined;
        for (self.installer.take(&buffer)) |posted| {
            if (posted.event == .finished) self.installer.collect(posted.event.finished);
            self.management.report_fn(self.management.context, self.nowMs(), posted.job, posted.event, posted.cause);
            if (posted.event == .finished) self.installer.settle(posted.job);
        }
    }

    fn nowMs(self: *const Coordinator) u64 {
        return @intCast(@max(0, Io.Timestamp.now(self.installer.io, .awake).toMilliseconds()));
    }
};

/// When the installer cannot start, Product still learns that the component
/// is unavailable instead of showing verifying for good: a failed recovery,
/// for storage, the component directory being what could not be opened.
pub fn reportUnavailable(a: Allocator, management: model.Management, input_lock: []const u8, now_ms: u64) void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const spec = model.Spec.selected(arena.allocator(), input_lock) catch null;
    const description: model.Description = if (spec) |locked|
        .{ .version = locked.version, .python = locked.python, .bytes = locked.bytes, .installed_bytes = locked.installedBytes }
    else
        .{ .version = "", .python = "", .bytes = 0, .installed_bytes = 0 };
    const command = management.recover_fn(management.context, description) orelse return;
    management.report_fn(management.context, now_ms, command.recover, .{ .finished = .{ .failed = .storage } }, null);
}

pub const Installer = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    root: Dir,
    root_path: []const u8,
    spec: model.Spec,
    fetcher: download.Fetcher,
    log_sink: ?log.Sink,
    wake: Wake,
    /// Orders cancellation with the commit, and guards the mailbox.
    mutex: Io.Mutex = .init,
    cancel: Io.Event = .unset,
    /// Set by the commit, which reports the job's end itself.
    committed: bool = false,
    mailbox: [mailbox_capacity]Posted = undefined,
    mailbox_len: usize = 0,
    received: std.atomic.Value(u64) = .init(0),
    /// The job on the worker, written before it starts.
    working: model.Job = 0,
    last_wake: ?Io.Timestamp = null,
    // Main thread only.
    thread: ?std.Thread = null,
    job: ?model.Job = null,
    reported: u64 = 0,
    /// The generation the last collected job verified.
    verified: ?Gen = null,
    /// Test seams: publication renames refused as if a scanner held a handle,
    /// how long such refusals are retried, and the longest a local step runs.
    rename_faults: u8 = 0,
    rename_budget_ms: u64 = 5000,
    /// Only a stuck child should reach this: assembling and listing took 15 s
    /// on a fast desktop, and scanners slow it further. Cancellation does not
    /// wait for it; it is checked every 100 ms.
    step_limit_ms: i64 = 300_000,

    pub const Posted = struct { job: model.Job, event: model.Event, cause: ?model.Cause = null };
    const mailbox_capacity = 8;
    const Work = union(enum) { recover, install: bool };

    pub fn init(a: Allocator, io: Io, data_dir: []const u8, input_lock: []const u8, fetcher: download.Fetcher, wake: Wake, sink: ?log.Sink) !Installer {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const spec = try model.Spec.selected(arena.allocator(), input_lock);
        const path = try std.fs.path.join(arena.allocator(), &.{ data_dir, directory_name, "office-python" });
        const root = try Dir.cwd().createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true, .follow_symlinks = false } });
        return .{ .arena = arena, .io = io, .root = root, .root_path = path, .spec = spec, .fetcher = fetcher, .log_sink = sink, .wake = wake };
    }

    pub fn description(self: *const Installer) model.Description {
        return .{ .version = self.spec.version, .python = self.spec.python, .bytes = self.spec.bytes, .installed_bytes = self.spec.installedBytes };
    }

    pub fn deinit(self: *Installer) void {
        self.mutex.lockUncancelable(self.io);
        self.cancel.set(self.io);
        self.mutex.unlock(self.io);
        if (self.thread) |t| t.join();
        self.root.close(self.io);
        self.arena.deinit();
    }

    /// Runs what the Runtime started, on the main thread.
    pub fn run(self: *Installer, command: model.Command) void {
        switch (command) {
            .cancel => |job| {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.job != null and self.job.? == job) self.cancel.set(self.io);
            },
            .recover => |job| self.spawn(job, .recover),
            .install => |work| self.spawn(work.job, .{ .install = work.reuse }),
        }
    }

    fn spawn(self: *Installer, job: model.Job, work: Work) void {
        if (self.thread) |t| t.join(); // its end was already collected
        self.thread = null;
        self.mutex.lockUncancelable(self.io);
        self.cancel = .unset;
        self.committed = false;
        self.working = job;
        self.mutex.unlock(self.io);
        self.job = job;
        self.received.store(0, .release);
        self.reported = 0;
        self.thread = std.Thread.spawn(.{}, runJob, .{ self, job, work }) catch |err| {
            self.postFinished(job, .{ .failed = .storage }, .{ .err = err });
            return;
        };
    }

    /// What the worker reported since the last call, progress first.
    pub fn take(self: *Installer, out: *[mailbox_capacity + 1]Posted) []Posted {
        var count: usize = 0;
        if (self.job) |job| {
            const bytes = self.received.load(.acquire);
            if (bytes != self.reported) {
                self.reported = bytes;
                out[0] = .{ .job = job, .event = .{ .progress = bytes } };
                count = 1;
            }
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        @memcpy(out[count..][0..self.mailbox_len], self.mailbox[0..self.mailbox_len]);
        count += self.mailbox_len;
        self.mailbox_len = 0;
        return out[0..count];
    }

    /// Notes what a job that ended verified, before Product hears of it.
    pub fn collect(self: *Installer, result: model.Result) void {
        self.verified = if (result == .ready) result.ready else null;
    }

    /// The absolute path of `gen`'s interpreter, only while it is the
    /// generation the last collected job verified.
    pub fn interpreter(self: *const Installer, gen: Gen, buffer: []u8) ?[]const u8 {
        const verified = self.verified orelse return null;
        if (!std.mem.eql(u8, &verified, &gen) or !std.fs.path.isAbsolute(self.root_path)) return null;
        var writer = Io.Writer.fixed(buffer);
        writer.print("{s}/{s}/{s}", .{ std.mem.trimEnd(u8, self.root_path, "/\\"), &gen, self.spec.executable }) catch return null;
        const path = writer.buffered();
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, path, '/', '\\');
        return path;
    }

    /// Joins the job whose end was collected.
    pub fn settle(self: *Installer, job: model.Job) void {
        if (self.job == null or self.job.? != job) return;
        if (self.thread) |t| t.join();
        self.thread = null;
        self.job = null;
    }

    fn post(self: *Installer, job: model.Job, event: model.Event) void {
        self.mutex.lockUncancelable(self.io);
        self.postLocked(job, event);
        self.mutex.unlock(self.io);
        self.wake.signal();
    }
    fn postLocked(self: *Installer, job: model.Job, event: model.Event) void {
        self.postLockedCause(job, event, null);
    }
    /// A finished job that failed carries the error behind its reason.
    fn postFinished(self: *Installer, job: model.Job, result: model.Result, cause: ?model.Cause) void {
        self.mutex.lockUncancelable(self.io);
        self.postLockedCause(job, .{ .finished = result }, cause);
        self.mutex.unlock(self.io);
        self.wake.signal();
    }
    fn postLockedCause(self: *Installer, job: model.Job, event: model.Event, cause: ?model.Cause) void {
        std.debug.assert(self.mailbox_len < self.mailbox.len);
        self.mailbox[self.mailbox_len] = .{ .job = job, .event = event, .cause = cause };
        self.mailbox_len += 1;
    }

    fn runJob(self: *Installer, job: model.Job, work: Work) void {
        var http_status: ?u16 = null;
        var cause: ?model.Cause = null;
        const result: model.Result = switch (work) {
            .recover => self.recover() catch |err| failed: {
                cause = .{ .err = err };
                break :failed self.ended(err, .{ .repair = .storage });
            },
            .install => |reuse| self.install(reuse, &http_status) catch |err| failed: {
                cause = .{ .err = err, .http_status = http_status };
                break :failed self.ended(err, .{ .failed = failure(err) });
            },
        };
        if (result == .cancelled) cause = null;
        self.mutex.lockUncancelable(self.io);
        const committed = self.committed;
        if (!committed) self.postLockedCause(job, .{ .finished = result }, cause);
        self.mutex.unlock(self.io);
        if (!committed) self.wake.signal();
    }

    fn ended(self: *Installer, err: anyerror, otherwise: model.Result) model.Result {
        return if (self.cancel.isSet() or err == error.Cancelled) .cancelled else otherwise;
    }

    fn failure(err: anyerror) model.Failure {
        return switch (err) {
            error.Network => .network,
            error.LocalTimeout => .timeout,
            error.Checksum => .checksum,
            error.BadArchive => .archive,
            error.NoSpaceLeft, error.DiskQuota => .no_space,
            error.ImportFailed => .imports,
            error.Blocked => .blocked,
            else => .storage,
        };
    }

    fn stage(self: *Installer, phase: model.Phase) !void {
        try self.checkCancel();
        self.post(self.working, .{ .stage = phase });
    }
    fn checkCancel(self: *Installer) !void {
        if (self.cancel.isSet()) return error.Cancelled;
    }

    /// Progress is collected on wakes, at most a few a second.
    fn noteProgress(self: *Installer, bytes: u64) void {
        self.received.store(bytes, .release);
        const now = Io.Timestamp.now(self.io, .awake);
        if (self.last_wake) |last| if (last.durationTo(now).toMilliseconds() < 200) return;
        self.last_wake = now;
        self.wake.signal();
    }

    fn tryInstallLock(self: *Installer) !?Io.File {
        const file = try self.root.createFile(self.io, "install.lock", .{
            .read = true,
            .truncate = false,
            .resolve_beneath = true,
            .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
        });
        errdefer file.close(self.io);
        if (try file.tryLock(self.io, .exclusive)) return file;
        file.close(self.io);
        return null;
    }
    fn acquireInstallLock(self: *Installer) !Io.File {
        while (true) {
            try self.checkCancel();
            if (try self.tryInstallLock()) |lock| return lock;
            try Io.sleep(self.io, .fromMilliseconds(50), .awake);
        }
    }

    const prefix = "generation-";
    const retired_prefix = "retired-";
    const Gen = model.Generation;
    comptime {
        std.debug.assert(@sizeOf(Gen) == prefix.len + 32);
    }
    fn generation(raw: []const u8) ?Gen {
        if (raw.len != @sizeOf(Gen) or !std.mem.startsWith(u8, raw, prefix)) return null;
        var bytes: [16]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, raw[prefix.len..]) catch return null;
        return raw[0..@sizeOf(Gen)].*;
    }
    fn retiredName(raw: []const u8) bool {
        var bytes: [16]u8 = undefined;
        if (raw.len != retired_prefix.len + 32 or !std.mem.startsWith(u8, raw, retired_prefix)) return false;
        _ = std.fmt.hexToBytes(&bytes, raw[retired_prefix.len..]) catch return false;
        return true;
    }
    fn validMarker(raw: []const u8) bool {
        var hash: [32]u8 = undefined;
        if (raw.len != 64) return false;
        _ = std.fmt.hexToBytes(&hash, raw) catch return false;
        return true;
    }

    const Found = union(enum) { absent, published: Gen, repair: model.Failure };

    /// Startup recovery under the install lock: clean up interrupted and
    /// retired work, then check the published generation without reading
    /// its contents. Contents are digested only when a generation is
    /// assembled, before it is published, and when it is repaired.
    fn recover(self: *Installer) !model.Result {
        const lock = try self.acquireInstallLock();
        defer lock.close(self.io);
        const gen = switch (try self.inspect()) {
            .absent => return .absent,
            .repair => |reason| return .{ .repair = reason },
            .published => |gen| gen,
        };
        self.checkPublished(&gen) catch |err| {
            if (err == error.Cancelled) return err;
            return .{ .repair = .checksum };
        };
        // Left by an installation that stopped right after publishing.
        self.root.deleteTree(self.io, downloads_name) catch {};
        return .{ .ready = gen };
    }

    /// What `current` names, after removing interrupted staging and retiring
    /// idle generations.
    fn inspect(self: *Installer) !Found {
        var buf: [128]u8 = undefined;
        self.root.deleteTree(self.io, "staging") catch {};
        var active: ?Gen = if (self.root.readFile(self.io, "current", &buf)) |data| generation(data) orelse
            return .{ .repair = .storage } // Preserve generations until a repaired pointer is published.
        else |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        var found: Found = .absent;
        if (active) |gen| {
            if (self.root.openDir(self.io, &gen, .{ .follow_symlinks = false })) |d| {
                defer d.close(self.io);
                var sha: [128]u8 = undefined;
                const marker = d.readFile(self.io, "owner.sha256", &sha) catch "";
                if (std.mem.eql(u8, marker, self.spec.sha256)) {
                    found = .{ .published = gen };
                } else if (validMarker(marker)) {
                    try self.root.deleteFile(self.io, "current");
                    active = null;
                } else found = .{ .repair = .storage };
            } else |_| found = .{ .repair = .storage };
        }
        try self.retire(active);
        return found;
    }

    /// Generations other than `active` that carry an ownership mark and that
    /// no interpreter uses are renamed out of the generation namespace before
    /// they are deleted, so a deletion cut short is never taken for one.
    fn retire(self: *Installer, active: ?Gen) !void {
        var names: [64]Gen = undefined;
        var count: usize = 0;
        var it = self.root.iterate();
        while (try it.next(self.io)) |entry| {
            // Quitting stops the cleanup; the next startup does the rest.
            if (self.cancel.isSet()) return;
            if (entry.kind != .directory) continue;
            if (retiredName(entry.name)) {
                self.root.deleteTree(self.io, entry.name) catch {};
                continue;
            }
            const gen = generation(entry.name) orelse continue;
            if (active != null and std.mem.eql(u8, &gen, &active.?)) continue;
            if (count < names.len) {
                names[count] = gen;
                count += 1;
            }
        }
        for (names[0..count]) |gen| {
            if (self.cancel.isSet()) return;
            if (!self.retirable(&gen)) continue;
            var retired: [retired_prefix.len + 32]u8 = undefined;
            @memcpy(retired[0..retired_prefix.len], retired_prefix);
            @memcpy(retired[retired_prefix.len..], gen[prefix.len..]);
            self.root.rename(&gen, self.root, &retired, self.io) catch continue;
            self.root.deleteTree(self.io, &retired) catch continue; // a later startup removes the rest
            if (self.log_sink) |s| s.record(.info, .@"component.retired", .{ .component = log.literal("office-python"), .target = log.literal(model.target) });
        }
    }

    fn retirable(self: *Installer, gen: []const u8) bool {
        var d = self.root.openDir(self.io, gen, .{ .follow_symlinks = false }) catch return false;
        defer d.close(self.io);
        var mark: [80]u8 = undefined;
        const owned = if (d.readFile(self.io, "owner.sha256", &mark)) |m| validMarker(m) else |_| false;
        if (!owned) return false;
        // Keep any explicit lease through retirement. Ordinary Shell jobs
        // launch the interpreter directly and are identified by its OS image.
        const lease = d.openFile(self.io, "in-use", .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return false,
        };
        defer if (lease) |file| file.close(self.io);
        return self.interpreterIdle(d);
    }

    const image_reference = "interpreter.ref";
    extern "c" fn metawork_office_generation_idle(directory: [*:0]const u8, reference: [*:0]const u8) bool;

    fn interpreterIdle(self: *Installer, dir: Dir) bool {
        switch (builtin.os.tag) {
            .macos => {
                const path = dir.realPathFileAlloc(self.io, ".", self.arena.child_allocator) catch return false;
                defer self.arena.child_allocator.free(path);
                const ref_path = std.fmt.allocPrintSentinel(self.arena.child_allocator, "{s}/{s}", .{ path, image_reference }, 0) catch return false;
                defer self.arena.child_allocator.free(ref_path);
                return metawork_office_generation_idle(path, ref_path);
            },
            .windows => {
                // A mapped executable image refuses FILE_WRITE_DATA. Probe before
                // recursive deletion, which could otherwise remove its libraries first.
                for ([_][]const u8{ self.spec.executable, "python/pythonw.exe" }) |path| {
                    const image = dir.openFile(self.io, path, .{ .mode = .write_only, .follow_symlinks = false }) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => return false,
                    };
                    image.close(self.io);
                }
                return true;
            },
            else => return false,
        }
    }

    /// Bytecode Python writes beside a module it imports unless run with
    /// `-B`. It is derived from the verified sources, so an unlisted one is
    /// not damage; every other file must match the inventory. Python writes
    /// it to `<name>.pyc.<id>` first, which an interrupted write leaves. The
    /// archive's own bytecode is never unpacked, so none is listed either.
    fn bytecodeCache(path: []const u8) bool {
        const parent = std.fs.path.dirnamePosix(path) orelse return false;
        if (!std.mem.eql(u8, std.fs.path.basenamePosix(parent), "__pycache__")) return false;
        if (std.mem.endsWith(u8, path, ".pyc")) return true;
        const marker = std.mem.lastIndexOf(u8, path, ".pyc.") orelse return false;
        const id = path[marker + ".pyc.".len ..];
        if (id.len == 0) return false;
        for (id) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }

    /// What the runtime archive holds that the component leaves out: pip,
    /// with which a script could install into the verified tree and so make
    /// it fail verification, and ensurepip, which would bring pip back.
    /// `omitted` in scripts/office-component/stage_inputs.py keeps the
    /// locked inventory in step.
    fn omitted(path: []const u8) bool {
        for ([_][]const u8{ "python/bin/", "python/Scripts/" }) |launchers| if (std.mem.startsWith(u8, path, launchers)) {
            const name = path[launchers.len..];
            return std.mem.indexOfScalar(u8, name, '/') == null and std.mem.startsWith(u8, name, "pip");
        };
        var parts = std.mem.splitScalar(u8, path, '/');
        var parent: []const u8 = "";
        while (parts.next()) |part| {
            if (parts.peek() == null) break; // the file's own name
            if (std.mem.eql(u8, parent, "site-packages") and (std.mem.eql(u8, part, "pip") or
                (std.mem.startsWith(u8, part, "pip-") and std.mem.endsWith(u8, part, ".dist-info")))) return true;
            if (std.mem.eql(u8, part, "ensurepip") and (std.mem.eql(u8, parent, "Lib") or std.mem.startsWith(u8, parent, "python3"))) return true;
            parent = part;
        }
        return false;
    }

    /// Verified inputs, named by their SHA-256, kept from a download until
    /// a generation is published, so that a retry after a failure or a
    /// cancellation downloads only what it does not have. A file being
    /// downloaded is `<sha256>.partial` and is never resumed. Anything else
    /// here, and everything once a generation is current, is removed.
    const downloads_name = "downloads";
    const partial_suffix = ".partial";

    /// Whether the verified input is already here; a file of that name with
    /// other bytes is removed.
    fn downloaded(self: *Installer, downloads: Dir, input: *const model.Input) !bool {
        // As in `verifyGeneration`: std 0.16 panics on the first read of a
        // Windows file opened without following links.
        const file = downloads.openFile(self.io, input.sha256, .{ .follow_symlinks = builtin.os.tag == .windows }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        if ((try file.stat(self.io)).kind != .file) {
            file.close(self.io);
            return error.BadArchive;
        }
        const matches = matches: {
            defer file.close(self.io);
            if ((try file.stat(self.io)).size != input.bytes) break :matches false;
            var hash = Sha256.init(.{});
            var buf: [65536]u8 = undefined;
            var offset: u64 = 0;
            while (true) {
                try self.checkCancel();
                const n = try file.readPositionalAll(self.io, &buf, offset);
                if (n == 0) break;
                hash.update(buf[0..n]);
                offset += n;
            }
            break :matches std.mem.eql(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower), input.sha256);
        };
        if (!matches) try downloads.deleteFile(self.io, input.sha256);
        return matches;
    }

    /// Removes what the current lock does not name, and partial downloads.
    fn pruneDownloads(self: *Installer, downloads: Dir) !void {
        var stale: std.ArrayList([]const u8) = .empty;
        defer {
            for (stale.items) |name| self.arena.child_allocator.free(name);
            stale.deinit(self.arena.child_allocator);
        }
        var it = downloads.iterate();
        while (try it.next(self.io)) |entry| {
            const locked = for (self.spec.inputs) |input| {
                if (std.mem.eql(u8, entry.name, input.sha256)) break entry.kind == .file;
            } else false;
            if (!locked) try stale.append(self.arena.child_allocator, try self.arena.child_allocator.dupe(u8, entry.name));
        }
        for (stale.items) |name| try downloads.deleteTree(self.io, name);
    }

    /// Written beside the inventory right after full verification: the size
    /// of every listed file, so that startup can check them from metadata.
    const sizes_name = "sizes.json";

    fn bookkeeping(path: []const u8) bool {
        for ([_][]const u8{ "inventory.json", "owner.sha256", "in-use", sizes_name }) |name| if (std.mem.eql(u8, path, name)) return true;
        return builtin.os.tag == .macos and std.mem.eql(u8, path, image_reference);
    }

    /// Records the sizes of the files just verified.
    fn recordSizes(self: *Installer, gen: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer arena.deinit();
        const tmp = arena.allocator();
        const dir = try self.root.openDir(self.io, gen, .{ .follow_symlinks = false });
        defer dir.close(self.io);
        const index = try dir.readFileAlloc(self.io, "inventory.json", tmp, .limited(4 * 1024 * 1024));
        const entries = try std.json.parseFromSliceLeaky(std.json.Value, tmp, index, .{});
        if (entries != .object) return error.BadArchive;
        var out: Io.Writer.Allocating = .init(tmp);
        try out.writer.writeByte('{');
        var it = entries.object.iterator();
        var first = true;
        while (it.next()) |entry| {
            const stat = try dir.statFile(self.io, entry.key_ptr.*, .{ .follow_symlinks = false });
            if (!first) try out.writer.writeByte(',');
            first = false;
            try std.json.Stringify.value(entry.key_ptr.*, .{}, &out.writer);
            try out.writer.print(":{d}", .{stat.size});
        }
        try out.writer.writeByte('}');
        const sizes = out.written();
        var current: [4096]u8 = undefined;
        if (sizes.len <= current.len) if (dir.readFile(self.io, sizes_name, &current)) |existing| {
            if (std.mem.eql(u8, existing, sizes)) return;
        } else |_| {};
        // Replaced whole, so an interrupted write leaves the previous record.
        var file = try dir.createFileAtomic(self.io, sizes_name, .{ .replace = true });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, sizes);
        try file.file.sync(self.io);
        try file.replace(self.io);
    }

    /// The startup check: the inventory is the locked one, and every listed
    /// file exists with its recorded size. Only metadata is read, so a
    /// same-size change to a file's contents is not found here; using the
    /// interpreter finds it.
    fn checkPublished(self: *Installer, gen: []const u8) !void {
        const a = self.arena.child_allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();
        const dir = try self.root.openDir(self.io, gen, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(self.io);
        const index = try dir.readFileAlloc(self.io, "inventory.json", tmp, .limited(4 * 1024 * 1024));
        var sum: [32]u8 = undefined;
        Sha256.hash(index, &sum, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), self.spec.indexSha256)) return error.Checksum;
        const entries = try std.json.parseFromSliceLeaky(std.json.Value, tmp, index, .{});
        const recorded = try dir.readFileAlloc(self.io, sizes_name, tmp, .limited(4 * 1024 * 1024));
        const sizes = try std.json.parseFromSliceLeaky(std.json.Value, tmp, recorded, .{});
        if (entries != .object or sizes != .object or sizes.object.count() != entries.object.count()) return error.Checksum;
        var total: u64 = 0;
        var sizes_it = sizes.object.iterator();
        while (sizes_it.next()) |entry| {
            if (entry.value_ptr.* != .integer or entry.value_ptr.integer < 0 or !entries.object.contains(entry.key_ptr.*)) return error.Checksum;
            total = std.math.add(u64, total, @intCast(entry.value_ptr.integer)) catch return error.Checksum;
        }
        if (total != self.spec.installedBytes) return error.Checksum;
        var walk = try dir.walk(a);
        defer walk.deinit();
        var count: usize = 0;
        while (try walk.next(self.io)) |entry| {
            try self.checkCancel();
            if (entry.kind == .directory) continue;
            if (entry.kind != .file) return error.BadArchive;
            const path = try tmp.dupe(u8, entry.path);
            if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
            if (bookkeeping(path)) continue;
            const expected = sizes.object.get(path) orelse if (bytecodeCache(path)) continue else return error.Checksum;
            const stat = try entry.dir.statFile(self.io, entry.basename, .{ .follow_symlinks = false });
            if (stat.size != @as(u64, @intCast(expected.integer))) return error.Checksum;
            count += 1;
        }
        if (count != entries.object.count()) return error.Checksum;
    }

    fn verifyGeneration(self: *Installer, gen: []const u8) !void {
        const a = self.arena.child_allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();
        const dir = try self.root.openDir(self.io, gen, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(self.io);
        const index = try dir.readFileAlloc(self.io, "inventory.json", tmp, .limited(4 * 1024 * 1024));
        var sum: [32]u8 = undefined;
        Sha256.hash(index, &sum, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), self.spec.indexSha256)) return error.Checksum;
        const entries = try std.json.parseFromSliceLeaky(std.json.Value, tmp, index, .{});
        if (entries != .object) return error.BadArchive;
        var walk = try dir.walk(a);
        defer walk.deinit();
        var count: usize = 0;
        var total: u64 = 0;
        while (try walk.next(self.io)) |entry| {
            try self.checkCancel();
            if (entry.kind == .directory) continue;
            if (entry.kind != .file) return error.BadArchive;
            const path = try tmp.dupe(u8, entry.path);
            if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
            if (bookkeeping(path)) continue;
            const expected = entries.object.get(path) orelse if (bytecodeCache(path)) continue else return error.Checksum;
            if (expected != .string) return error.BadArchive;
            // The walk has already refused links. On Windows, std 0.16 opens a
            // no-follow file for asynchronous I/O while marking it synchronous,
            // and its first read panics; so only POSIX opens without following.
            const file = try entry.dir.openFile(self.io, entry.basename, .{ .follow_symlinks = builtin.os.tag == .windows });
            defer file.close(self.io);
            var hash = Sha256.init(.{});
            var buf: [65536]u8 = undefined;
            var offset: u64 = 0;
            while (true) {
                const n = try file.readPositionalAll(self.io, &buf, offset);
                if (n == 0) break;
                total += n;
                if (total > self.spec.installedBytes) return error.BadArchive;
                hash.update(buf[0..n]);
                offset += n;
            }
            if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower), expected.string)) return error.Checksum;
            count += 1;
        }
        if (count != entries.object.count()) return error.Checksum;
        if (builtin.os.tag == .macos) {
            // Link only after verifying the original bytes. This also upgrades a
            // verified pre-existing installation without changing its identity.
            dir.hardLink(self.spec.executable, dir, image_reference, self.io, .{}) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    const image = try dir.statFile(self.io, self.spec.executable, .{ .follow_symlinks = false });
                    const ref = try dir.statFile(self.io, image_reference, .{ .follow_symlinks = false });
                    if (ref.kind != .file or ref.inode != image.inode) return error.Checksum;
                },
                else => return err,
            };
        }
    }

    fn probe(self: *Installer, directory: []const u8) !void {
        const a = self.arena.child_allocator;
        const exe = try std.fs.path.join(a, &.{ self.root_path, directory, self.spec.executable });
        defer a.free(exe);
        const term = try self.runStep(&.{ exe, "-I", "-B", "-c", "import docx, pptx, openpyxl, xlsxwriter, lxml.etree, PIL._imaging" });
        if (term != .exited or term.exited != 0) return error.ImportFailed;
    }

    /// Runs one local step of the installation. Cancellation and the step's
    /// time limit end the child at once; neither waits for it to finish.
    fn runStep(self: *Installer, argv: []const []const u8) !std.process.Child.Term {
        const a = self.arena.child_allocator;
        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .create_no_window = true,
        }) catch |err| return switch (err) {
            // The system refused to run the interpreter: an execution policy,
            // a scanner, or a damaged image.
            error.AccessDenied, error.PermissionDenied, error.InvalidExe => error.Blocked,
            error.FileNotFound => error.BadArchive,
            else => err,
        };
        defer child.kill(self.io);
        var streams_buffer: Io.File.MultiReader.Buffer(2) = undefined;
        var streams: Io.File.MultiReader = undefined;
        streams.init(a, self.io, streams_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer streams.deinit();
        const begun = Io.Timestamp.now(self.io, .awake);
        while (true) {
            try self.checkCancel();
            if (begun.durationTo(.now(self.io, .awake)).toMilliseconds() > self.step_limit_ms) return error.LocalTimeout;
            streams.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.EndOfStream => break,
                else => return err,
            };
            // Only the end of the output matters.
            streams.reader(0).tossBuffered();
            streams.reader(1).tossBuffered();
        }
        const term = try child.wait(self.io);
        if (comptime builtin.os.tag == .macos) {
            // A code signature or quarantine refusal kills the process outright.
            if (term == .signal and term.signal == .KILL) return error.Blocked;
        }
        return term;
    }

    /// `http_status` learns the status of a download the service refused.
    fn install(self: *Installer, reuse: bool, http_status: *?u16) !model.Result {
        const lock = try self.acquireInstallLock();
        defer lock.close(self.io);
        if (reuse) {
            var buf: [128]u8 = undefined;
            if (self.root.readFile(self.io, "current", &buf)) |pointer| {
                if (generation(pointer)) |gen| {
                    const owner = self.root.openDir(self.io, &gen, .{ .follow_symlinks = false }) catch null;
                    const matches = if (owner) |d| matched: {
                        defer d.close(self.io);
                        var mark: [64]u8 = undefined;
                        break :matched std.mem.eql(u8, d.readFile(self.io, "owner.sha256", &mark) catch "", self.spec.sha256);
                    } else false;
                    if (matches) if (self.verifyGeneration(&gen)) |_| {
                        try self.recordSizes(&gen);
                        self.root.deleteTree(self.io, downloads_name) catch {};
                        return .{ .ready = gen };
                    } else |err| if (err == error.Cancelled) return err;
                }
            } else |err| if (err != error.FileNotFound) return err;
        }
        try self.root.deleteTree(self.io, "staging");
        try self.root.createDir(self.io, "staging", .default_dir);
        defer self.root.deleteTree(self.io, "staging") catch {};
        var dir = try self.root.openDir(self.io, "staging", .{ .follow_symlinks = false });
        defer dir.close(self.io);
        try dir.createDir(self.io, "payload", .default_dir);
        try self.root.createDirPath(self.io, downloads_name);
        var downloads = try self.root.openDir(self.io, downloads_name, .{ .iterate = true, .follow_symlinks = false });
        defer downloads.close(self.io);
        try self.pruneDownloads(downloads);
        const a = self.arena.child_allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();
        const payload_path = try dir.realPathFileAlloc(self.io, "payload", tmp);
        const downloads_path = try downloads.realPathFileAlloc(self.io, ".", tmp);
        const runtime_path = try std.fs.path.join(tmp, &.{ payload_path, self.spec.executable });
        var payload = try dir.openDir(self.io, "payload", .{ .follow_symlinks = false });
        defer payload.close(self.io);
        var completed: u64 = 0;
        for (self.spec.inputs) |*input| {
            if (!try self.downloaded(downloads, input)) {
                const partial = try std.mem.concat(tmp, u8, &.{ input.sha256, partial_suffix });
                const fetched = fetched: {
                    const file = try downloads.createFile(self.io, partial, .{ .exclusive = true, .read = true });
                    defer file.close(self.io);
                    break :fetched self.fetchInput(input, file, completed, http_status);
                };
                // Nothing resumes a partial file.
                fetched catch |err| {
                    downloads.deleteFile(self.io, partial) catch {};
                    return err;
                };
                try downloads.rename(partial, downloads, input.sha256, self.io);
            }
            completed += input.bytes;
            self.noteProgress(completed);
        }
        try self.stage(.installing);
        const runtime_bytes = unpacked: {
            const runtime = try downloads.openFile(self.io, self.spec.inputs[0].sha256, .{});
            defer runtime.close(self.io);
            break :unpacked try self.unpack(runtime, payload);
        };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(tmp, &.{ runtime_path, "-I", "-B", "-S", "-c", @embedFile("office_wheels.py"), payload_path, self.spec.site, try std.fmt.allocPrint(tmp, "{d}", .{self.spec.installedBytes - runtime_bytes}) });
        for (self.spec.inputs[1..]) |wheel| try argv.append(tmp, try std.fs.path.join(tmp, &.{ downloads_path, wheel.sha256 }));
        // office_wheels.py names what went wrong. Any other end means the
        // interpreter itself could not run the step.
        switch (try self.runStep(argv.items)) {
            .exited => |code| switch (code) {
                0 => {},
                10 => return error.BadArchive,
                11 => return error.NoSpaceLeft,
                12 => return error.StorageFailed,
                else => return error.ImportFailed,
            },
            else => return error.ImportFailed,
        }
        try self.stage(.verifying);
        try self.verifyGeneration("staging/payload");
        try self.recordSizes("staging/payload");
        try self.checkCancel();
        try self.probe("staging/payload");
        try payload.writeFile(self.io, .{ .sub_path = "owner.sha256", .data = self.spec.sha256 });
        const gen = try self.publish(dir);
        // The current generation holds all the inputs gave it.
        self.root.deleteTree(self.io, downloads_name) catch {};
        return .{ .ready = gen };
    }

    /// Moves the verified payload to a new generation, then makes it current.
    /// Only replacing `current` commits, and it is ordered with cancellation;
    /// the commit reports the job's end itself.
    fn publish(self: *Installer, staging: Dir) !Gen {
        var nonce: [16]u8 = undefined;
        self.io.random(&nonce);
        var gen: Gen = undefined;
        @memcpy(gen[0..prefix.len], prefix);
        gen[prefix.len..].* = std.fmt.bytesToHex(nonce, .lower);
        try self.moveIntoPlace(staging, &gen);
        errdefer self.root.deleteTree(self.io, &gen) catch {};
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            try self.checkCancel();
            var pointer = try self.root.createFileAtomic(self.io, "current", .{ .replace = true });
            defer pointer.deinit(self.io);
            try pointer.file.writeStreamingAll(self.io, &gen);
            try pointer.file.sync(self.io);
            try pointer.replace(self.io);
            self.committed = true;
            self.postLocked(self.working, .{ .finished = .{ .ready = gen } });
        }
        self.wake.signal();
        return gen;
    }

    /// On Windows a scanner or the indexer may still hold a handle in the
    /// payload just written and refuse the rename for a moment. That refusal
    /// is retried with backoff, within a bounded total.
    fn moveIntoPlace(self: *Installer, staging: Dir, gen: []const u8) !void {
        var delay_ms: u64 = 25;
        var waited_ms: u64 = 0;
        while (true) {
            const moved = if (self.rename_faults > 0) refused: {
                self.rename_faults -= 1;
                break :refused error.AccessDenied;
            } else staging.rename("payload", self.root, gen, self.io);
            moved catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied, error.FileBusy, error.AntivirusInterference => {
                    if (waited_ms >= self.rename_budget_ms) return err;
                    try self.checkCancel();
                    const pause = @min(delay_ms, self.rename_budget_ms - waited_ms);
                    try Io.sleep(self.io, .fromMilliseconds(@intCast(pause)), .awake);
                    waited_ms += pause;
                    delay_ms = @min(delay_ms * 2, 1000);
                    continue;
                },
                else => return err,
            };
            return;
        }
    }

    /// Reads one input from the site, then from its locked upstream when the
    /// site is unreachable or serves other bytes. A site that answers sends
    /// nothing upstream.
    fn fetchInput(self: *Installer, input: *const model.Input, file: Io.File, completed: u64, http_status: *?u16) !void {
        self.fetch(input, .mirror, file, completed, http_status) catch |err| switch (err) {
            error.Network, error.Checksum => {
                try self.checkCancel();
                try file.setLength(self.io, 0);
                self.received.store(completed, .release);
                try self.fetch(input, .upstream, file, completed, http_status);
            },
            else => return err,
        };
    }

    fn fetch(self: *Installer, input: *const model.Input, source: download.Source, file: Io.File, completed: u64, http_status: *?u16) !void {
        var buffer: [65536]u8 = undefined;
        var sink = Download{ .interface = .{ .vtable = &.{ .drain = Download.drain }, .buffer = &buffer }, .owner = self, .file = file, .limit = input.bytes, .completed = completed };
        const status = self.fetcher.fetch(input, source, &sink.interface, &self.cancel) catch |err| return sink.failure orelse switch (err) {
            error.Cancelled => error.Cancelled,
            error.Network => error.Network,
        };
        http_status.* = status;
        if (status != 200) return error.Network;
        sink.interface.flush() catch return sink.failure orelse error.WriteFailed;
        if (sink.count != input.bytes or !std.mem.eql(u8, &std.fmt.bytesToHex(sink.sha.finalResult(), .lower), input.sha256)) return error.Checksum;
    }

    fn unpack(self: *Installer, file: Io.File, dir: Dir) !u64 {
        var input_buffer: [16384]u8 = undefined;
        var input = file.reader(self.io, &input_buffer);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var decoder: std.compress.flate.Decompress = .init(&input.interface, .gzip, &window);
        var names: [512]u8 = undefined;
        var links: [512]u8 = undefined;
        var it: std.tar.Iterator = .init(&decoder.reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
        var bytes: u64 = 0;
        var files: usize = 0;
        while (it.next() catch return error.BadArchive) |entry| {
            try self.checkCancel();
            files += 1;
            if (files > 16384) return error.BadArchive;
            // The pinned distributions contain convenience aliases. Only
            // materialize regular files below the private interpreter root.
            if (entry.kind == .directory or entry.kind == .sym_link) continue;
            if (entry.kind != .file or entry.link_name.len != 0 or !std.mem.startsWith(u8, entry.name, "python/") or entry.size > self.spec.installedBytes - bytes) return error.BadArchive;
            const path = entry.name;
            if (path.len == 0 or std.mem.indexOfAny(u8, path, "\\:\x00") != null) return error.BadArchive;
            var parts = std.mem.splitScalar(u8, path, '/');
            while (parts.next()) |p| if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return error.BadArchive;
            // Bytecode an archive ships is stale once unpacked: its header
            // holds the build machine's source times, so Python would rewrite
            // it in place. Python derives its own; see `bytecodeCache`.
            if (bytecodeCache(path) or omitted(path)) continue;
            if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(self.io, parent);
            const out = try dir.createFile(self.io, path, .{ .exclusive = true });
            defer out.close(self.io);
            var remaining = entry.size;
            var buffer: [32768]u8 = undefined;
            while (remaining > 0) {
                try self.checkCancel();
                const chunk = buffer[0..@min(buffer.len, remaining)];
                decoder.reader.readSliceAll(chunk) catch return error.BadArchive;
                try out.writePositionalAll(self.io, chunk, entry.size - remaining);
                remaining -= chunk.len;
            }
            if (builtin.os.tag != .windows and entry.mode & 0o111 != 0) try out.setPermissions(self.io, .fromMode(0o755));
            it.unread_file_bytes = 0;
            bytes += entry.size;
        }
        return bytes;
    }
};

const Download = struct {
    interface: Io.Writer,
    owner: *Installer,
    file: Io.File,
    count: u64 = 0,
    limit: u64,
    completed: u64,
    failure: ?anyerror = null,
    sha: Sha256 = Sha256.init(.{}),
    fn consume(self: *Download, data: []const u8) !void {
        try self.owner.checkCancel();
        if (data.len > self.limit - self.count) return error.Checksum;
        try self.file.writePositionalAll(self.owner.io, data, self.count);
        self.sha.update(data);
        self.count += data.len;
        self.owner.noteProgress(self.completed + self.count);
    }
    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Download = @alignCast(@fieldParentPtr("interface", w));
        self.consume(w.buffered()) catch |err| {
            self.failure = err;
            return error.WriteFailed;
        };
        w.end = 0;
        var bytes: usize = 0;
        for (data, 0..) |s, i| for (0..if (i + 1 == data.len) splat else 1) |_| {
            self.consume(s) catch |err| {
                self.failure = err;
                return error.WriteFailed;
            };
            bytes += s.len;
        };
        return bytes;
    }
};

/// Serves the locked inputs from a directory, or fails as told.
pub const TestFetcher = struct {
    input_dir: ?[]const u8 = null,
    reject: bool = false,
    pause: bool = false,
    full: bool = false,
    /// Every request after this many fails, as a connection that drops.
    fail_after: ?usize = null,
    mirror_calls: usize = 0,
    upstream_calls: usize = 0,

    pub fn fetcher(self: *TestFetcher) download.Fetcher {
        return .{ .context = self, .fetch_fn = fetch };
    }
    fn calls(self: *const TestFetcher) usize {
        return self.mirror_calls + self.upstream_calls;
    }
    fn fetch(context: *anyopaque, input: *const model.Input, source: download.Source, sink: *Io.Writer, cancel: *Io.Event) download.Error!u16 {
        const self: *TestFetcher = @ptrCast(@alignCast(context));
        // The installer's own sink, whose owner carries the Io.
        const dest: *Download = @alignCast(@fieldParentPtr("interface", sink));
        const io = dest.owner.io;
        switch (source) {
            .mirror => self.mirror_calls += 1,
            .upstream => self.upstream_calls += 1,
        }
        if (self.fail_after) |allowed| if (self.calls() > allowed) return error.Network;
        if (self.pause) {
            while (!cancel.isSet()) Io.sleep(io, .fromMilliseconds(1), .awake) catch return error.Cancelled;
            return error.Cancelled;
        }
        if (self.full) {
            dest.failure = error.NoSpaceLeft;
            return error.Network;
        }
        if (self.reject) {
            sink.writeAll("incomplete") catch return error.Network;
            return 200;
        }
        const directory = self.input_dir orelse return error.Network;
        const dir = Dir.cwd().openDir(io, directory, .{}) catch return error.Network;
        defer dir.close(io);
        const file = dir.openFile(io, input.name, .{}) catch return error.Network;
        defer file.close(io);
        var buffer: [65536]u8 = undefined;
        var reader = file.reader(io, &buffer);
        _ = reader.interface.streamRemaining(sink) catch return error.Network;
        return 200;
    }
};

test {
    _ = download;
}

/// Product's Runtime alone, in place of Product Control, driving a
/// Coordinator: for the tests here and the process-boundary test host.
pub const TestHarness = struct {
    allocator: Allocator,
    runtime: model.Runtime = .{},
    coordinator: Coordinator = undefined,

    pub fn create(a: Allocator, io: Io, data_dir: []const u8, input_lock: []const u8, fetcher: download.Fetcher, sink: ?log.Sink) !*TestHarness {
        const self = try a.create(TestHarness);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a };
        self.coordinator = try Coordinator.init(a, io, data_dir, input_lock, fetcher, .{}, self.management(), sink);
        return self;
    }
    pub fn management(self: *TestHarness) model.Management {
        return .{ .context = self, .recover_fn = recover, .request_fn = request_, .report_fn = report };
    }
    pub fn destroy(self: *TestHarness) void {
        self.coordinator.deinit();
        self.allocator.destroy(self);
    }
    pub fn start(self: *TestHarness) void {
        self.coordinator.start();
    }
    pub fn request(self: *TestHarness, revision: u32, action: model.Action) bool {
        return self.coordinator.request(revision, action);
    }
    pub fn drain(self: *TestHarness) void {
        self.coordinator.drain();
    }
    pub fn snapshot(self: *const TestHarness) model.Snapshot {
        return self.runtime.snapshot();
    }

    fn recover(context: *anyopaque, description: model.Description) ?model.Command {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        return self.runtime.recover(description);
    }
    fn request_(context: *anyopaque, _: u64, revision: u32, action: model.Action) model.Answer {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        return self.runtime.request(revision, action);
    }
    fn report(context: *anyopaque, _: u64, job: model.Job, event: model.Event, _: ?model.Cause) void {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        _ = self.runtime.report(job, event);
    }
};

fn awaitTest(c: *TestHarness) !void {
    for (0..60000) |_| {
        c.drain();
        if (!c.snapshot().busy()) return;
        try Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    }
    return error.InstallTimeout;
}

fn testComponent(path: []const u8, fetcher: *TestFetcher, sink: ?log.Sink) !*TestHarness {
    return TestHarness.create(std.testing.allocator, std.testing.io, path, @embedFile("office_input_lock"), fetcher.fetcher(), sink);
}

test "Office component consent, cancellation, bad digest, storage failure and crash cleanup" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "components/office-python/staging/partial");
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var fetcher: TestFetcher = .{ .pause = true };
    const c = try testComponent(path, &fetcher, null);
    defer c.destroy();
    try std.testing.expectEqual(model.Phase.verifying, c.snapshot().phase);
    c.start();
    try awaitTest(c);
    try std.testing.expectEqual(model.Phase.not_installed, c.snapshot().phase);
    try std.testing.expectEqual(0, fetcher.calls());
    try std.testing.expectError(error.FileNotFound, c.coordinator.installer.root.access(io, "staging", .{}));
    const revision = c.snapshot().revision;
    try std.testing.expect(c.request(revision, .install));
    try std.testing.expect(c.request(revision, .install)); // shares the running job
    try std.testing.expect(c.request(c.snapshot().revision, .cancel));
    try awaitTest(c);
    try std.testing.expectEqual(model.Phase.cancelled, c.snapshot().phase);
    try std.testing.expect(!c.request(c.snapshot().revision, .cancel));
    try std.testing.expectEqual(model.Phase.cancelled, c.snapshot().phase);
    fetcher.pause = false;
    fetcher.reject = true;
    try std.testing.expect(c.request(c.snapshot().revision, .install));
    try awaitTest(c);
    try std.testing.expectEqual(model.Failure.checksum, c.snapshot().reason.?);
    fetcher.full = true;
    try std.testing.expect(c.request(c.snapshot().revision, .install));
    try awaitTest(c);
    try std.testing.expectEqual(model.Failure.no_space, c.snapshot().reason.?);
    try std.testing.expectError(error.FileNotFound, c.coordinator.installer.root.access(io, "current", .{}));
}

test "Office component mirror paths are generic and spell names as upstream does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const spec = try model.Spec.selected(arena.allocator(), @embedFile("office_input_lock"));
    for (spec.inputs, 0..) |input, i| {
        try std.testing.expect(std.mem.startsWith(u8, input.mirror, if (i == 0) model.mirror_runtime_prefix else model.mirror_wheel_prefix));
        try std.testing.expect(model.isMirror(input.mirror) and !model.isMirror(input.upstream));
        try std.testing.expect(std.mem.indexOf(u8, input.mirror, "metawork") == null and std.mem.indexOf(u8, input.mirror, "office") == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, input.mirror, '+') == null);
        const base = input.mirror[std.mem.lastIndexOfScalar(u8, input.mirror, '/').? + 1 ..];
        try std.testing.expectEqualStrings(input.upstream[std.mem.lastIndexOfScalar(u8, input.upstream, '/').? + 1 ..], base);
        const decoded = try arena.allocator().dupe(u8, base);
        try std.testing.expectEqualStrings(input.name, std.Uri.percentDecodeInPlace(decoded));
    }
    try std.testing.expect(std.mem.indexOf(u8, spec.inputs[0].mirror, "%2B") != null);
}

/// The site and upstream as one scripted fetcher.
const ScriptedSite = struct {
    mirror_status: u16 = 200,
    mirror_body: []const u8,
    upstream_body: []const u8,
    mirror_calls: usize = 0,
    upstream_calls: usize = 0,

    fn fetcher(self: *ScriptedSite) download.Fetcher {
        return .{ .context = self, .fetch_fn = fetch };
    }
    fn fetch(context: *anyopaque, _: *const model.Input, source: download.Source, sink: *Io.Writer, _: *Io.Event) download.Error!u16 {
        const self: *ScriptedSite = @ptrCast(@alignCast(context));
        switch (source) {
            .mirror => {
                self.mirror_calls += 1;
                if (self.mirror_status != 200) return self.mirror_status;
                sink.writeAll(self.mirror_body) catch return error.Network;
            },
            .upstream => {
                self.upstream_calls += 1;
                sink.writeAll(self.upstream_body) catch return error.Network;
            },
        }
        return 200;
    }
};

test "Office component reads an input from its upstream only when the site fails or serves other bytes" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    const data = "locked upstream bytes";
    var digest: [32]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const input: model.Input = .{
        .name = "example-1.0-py3-none-any.whl",
        .bytes = data.len,
        .sha256 = &hex,
        .mirror = model.mirror_wheel_prefix ++ "example-1.0-py3-none-any.whl",
        .upstream = model.wheel_prefix ++ "ab/cd/example-1.0-py3-none-any.whl",
    };
    const Case = struct { site: ScriptedSite, upstream_calls: usize };
    for ([_]Case{
        // The site answers: nothing is requested upstream.
        .{ .site = .{ .mirror_body = data, .upstream_body = "" }, .upstream_calls = 0 },
        .{ .site = .{ .mirror_status = 404, .mirror_body = "", .upstream_body = data }, .upstream_calls = 1 },
        .{ .site = .{ .mirror_status = 302, .mirror_body = "", .upstream_body = data }, .upstream_calls = 1 },
        .{ .site = .{ .mirror_body = "other upstream bytes!", .upstream_body = data }, .upstream_calls = 1 },
        .{ .site = .{ .mirror_body = "a longer body than the locked one", .upstream_body = data }, .upstream_calls = 1 },
    }) |case| {
        var site = case.site;
        var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), site.fetcher(), .{}, null);
        defer installer.deinit();
        const file = try tmp.dir.createFile(io, "input", .{ .read = true, .truncate = true });
        defer file.close(io);
        var http_status: ?u16 = null;
        try installer.fetchInput(&input, file, 7, &http_status);
        var buffer: [64]u8 = undefined;
        try std.testing.expectEqualStrings(data, buffer[0..try file.readPositionalAll(io, &buffer, 0)]);
        try std.testing.expectEqual(@as(usize, 1), site.mirror_calls);
        try std.testing.expectEqual(case.upstream_calls, site.upstream_calls);
        try std.testing.expectEqual(@as(u64, 7 + data.len), installer.received.load(.acquire));
    }
    var both: ScriptedSite = .{ .mirror_status = 503, .mirror_body = "", .upstream_body = "other upstream bytes!" };
    var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), both.fetcher(), .{}, null);
    defer installer.deinit();
    const file = try tmp.dir.createFile(io, "input", .{ .read = true, .truncate = true });
    defer file.close(io);
    var http_status: ?u16 = null;
    try std.testing.expectError(error.Checksum, installer.fetchInput(&input, file, 0, &http_status));
}

/// A small published generation, the way an installation leaves one, with
/// the installer's expectations narrowed to it.
const SmallGeneration = struct {
    const name = "generation-0123456789abcdef0123456789abcdef";
    const module = "python/Lib/mod.py";
    const source = "VALUE = 1\n";
    index: [64]u8 = undefined,

    fn publish(self: *SmallGeneration, installer: *Installer) !void {
        const io = installer.io;
        const dir = try installer.root.createDirPathOpen(io, name ++ "/python/Lib", .{});
        dir.close(io);
        const gen = try installer.root.openDir(io, name, .{});
        defer gen.close(io);
        try gen.writeFile(io, .{ .sub_path = module, .data = source });
        var digest: [32]u8 = undefined;
        Sha256.hash(source, &digest, .{});
        var inventory: [128]u8 = undefined;
        const index = try std.fmt.bufPrint(&inventory, "{{\"{s}\":\"{s}\"}}", .{ module, std.fmt.bytesToHex(digest, .lower) });
        try gen.writeFile(io, .{ .sub_path = "inventory.json", .data = index });
        try gen.writeFile(io, .{ .sub_path = Installer.sizes_name, .data = std.fmt.comptimePrint("{{\"{s}\":{d}}}", .{ module, source.len }) });
        try gen.writeFile(io, .{ .sub_path = "owner.sha256", .data = installer.spec.sha256 });
        try installer.root.writeFile(io, .{ .sub_path = "current", .data = name });
        Sha256.hash(index, &digest, .{});
        self.index = std.fmt.bytesToHex(digest, .lower);
    }

    fn narrow(self: *const SmallGeneration, installer: *Installer) void {
        installer.spec.indexSha256 = &self.index;
        installer.spec.installedBytes = source.len;
        installer.spec.executable = module;
    }

    /// A launch of the Host over the same data directory.
    fn relaunch(self: *const SmallGeneration, path: []const u8) !model.Phase {
        var fetcher: TestFetcher = .{};
        const c = try testComponent(path, &fetcher, null);
        defer c.destroy();
        self.narrow(&c.coordinator.installer);
        c.start();
        try awaitTest(c);
        return c.snapshot().phase;
    }
};

test "Office component names the interpreter of the generation it verified, and no other" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var small: SmallGeneration = .{};
    {
        var fetcher: TestFetcher = .{};
        var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, null);
        defer installer.deinit();
        try small.publish(&installer);
    }
    var fetcher: TestFetcher = .{};
    const c = try testComponent(path, &fetcher, null);
    defer c.destroy();
    small.narrow(&c.coordinator.installer);
    const jobs = c.coordinator.jobs();
    var buffer: [4096]u8 = undefined;
    const gen: model.Generation = SmallGeneration.name.*;
    // Nothing is named before recovery has verified it.
    try std.testing.expect(jobs.interpreter_fn(jobs.context, gen, &buffer) == null);
    c.start();
    try awaitTest(c);
    try std.testing.expectEqual(model.Phase.ready, c.snapshot().phase);
    try std.testing.expectEqualStrings(SmallGeneration.name, &c.runtime.ready().?);
    const interpreter = jobs.interpreter_fn(jobs.context, c.runtime.ready().?, &buffer).?;
    try std.testing.expect(std.fs.path.isAbsolute(interpreter));
    const expected = try std.fs.path.join(a, &.{ path, directory_name, "office-python", SmallGeneration.name, SmallGeneration.module });
    defer a.free(expected);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, expected, '/', '\\');
    try std.testing.expectEqualStrings(expected, interpreter);
    try Dir.cwd().access(io, interpreter, .{});
    // Another generation, or a buffer too small for the path, names nothing.
    try std.testing.expect(jobs.interpreter_fn(jobs.context, ("generation-" ++ "f" ** 32).*, &buffer) == null);
    try std.testing.expect(jobs.interpreter_fn(jobs.context, gen, buffer[0..8]) == null);
    // A job that ends without a verified generation withdraws it.
    c.coordinator.installer.collect(.absent);
    try std.testing.expect(jobs.interpreter_fn(jobs.context, gen, &buffer) == null);
}

test "Office component stays ready after Python writes bytecode beside the modules it ran" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var small: SmallGeneration = .{};
    {
        var fetcher: TestFetcher = .{};
        var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, null);
        defer installer.deinit();
        try small.publish(&installer);
    }
    try std.testing.expectEqual(model.Phase.ready, try small.relaunch(path));
    const gen = try tmp.dir.openDir(io, "components/office-python/" ++ SmallGeneration.name, .{});
    defer gen.close(io);
    // What an interpreter run without -B leaves behind.
    try gen.createDirPath(io, "python/Lib/__pycache__");
    try gen.writeFile(io, .{ .sub_path = "python/Lib/__pycache__/mod.cpython-314.pyc", .data = "bytecode" });
    try std.testing.expectEqual(model.Phase.ready, try small.relaunch(path));
    // And the temporary name an interrupted bytecode write leaves.
    try gen.writeFile(io, .{ .sub_path = "python/Lib/__pycache__/mod.cpython-314.pyc.2512345678", .data = "partial" });
    try std.testing.expectEqual(model.Phase.ready, try small.relaunch(path));
    // Anything else not in the inventory is still damage.
    for ([_][]const u8{ "python/Lib/__pycache__/notes.txt", "python/Lib/stray.pyc", "python/Lib/__pycache__/nested/mod.pyc", "python/Lib/__pycache__/mod.pyc.tmp" }) |extra| {
        if (std.fs.path.dirnamePosix(extra)) |parent| try gen.createDirPath(io, parent);
        try gen.writeFile(io, .{ .sub_path = extra, .data = "extra" });
        try std.testing.expectEqual(model.Phase.repair_required, try small.relaunch(path));
        try gen.deleteFile(io, extra);
    }
    try std.testing.expectEqual(model.Phase.ready, try small.relaunch(path));
}

test "Office component startup finds a missing or resized file from metadata, and leaves contents to use" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var small: SmallGeneration = .{};
    {
        var fetcher: TestFetcher = .{};
        var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, null);
        defer installer.deinit();
        try small.publish(&installer);
    }
    const gen = try tmp.dir.openDir(io, "components/office-python/" ++ SmallGeneration.name, .{});
    defer gen.close(io);
    try std.testing.expectEqual(model.Phase.ready, try small.relaunch(path));
    // A listed file deleted, or of another size, needs repair.
    try gen.deleteFile(io, SmallGeneration.module);
    try std.testing.expectEqual(model.Phase.repair_required, try small.relaunch(path));
    try gen.writeFile(io, .{ .sub_path = SmallGeneration.module, .data = "VALUE = 12\n" });
    try std.testing.expectEqual(model.Phase.repair_required, try small.relaunch(path));
    // Intended trade-off: startup reads no contents, so a change that keeps
    // the size is not found here. Using the interpreter finds it, and the
    // content digest runs again on assembly and repair.
    try gen.writeFile(io, .{ .sub_path = SmallGeneration.module, .data = "VALUE = 2\n" });
    try std.testing.expectEqual(model.Phase.ready, try small.relaunch(path));
    // Without recorded sizes there is nothing to check against.
    try gen.writeFile(io, .{ .sub_path = SmallGeneration.module, .data = SmallGeneration.source });
    try gen.deleteFile(io, Installer.sizes_name);
    try std.testing.expectEqual(model.Phase.repair_required, try small.relaunch(path));
}

test "Office component records the sizes of a verified generation" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var fetcher: TestFetcher = .{};
    var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, null);
    defer installer.deinit();
    var small: SmallGeneration = .{};
    try small.publish(&installer);
    small.narrow(&installer);
    try installer.root.deleteFile(io, SmallGeneration.name ++ "/" ++ Installer.sizes_name);
    try installer.verifyGeneration(SmallGeneration.name);
    try installer.recordSizes(SmallGeneration.name);
    var buffer: [128]u8 = undefined;
    const record = SmallGeneration.name ++ "/" ++ Installer.sizes_name;
    try std.testing.expectEqualStrings("{\"python/Lib/mod.py\":10}", try installer.root.readFile(io, record, &buffer));
    try installer.checkPublished(SmallGeneration.name);
    // An unchanged record is left as it is; a changed one is replaced whole.
    const first = try installer.root.statFile(io, record, .{});
    try installer.recordSizes(SmallGeneration.name);
    try std.testing.expectEqual(first.inode, (try installer.root.statFile(io, record, .{})).inode);
    try installer.root.writeFile(io, .{ .sub_path = record, .data = "{\"python/Lib/mod.py\":11}" });
    try installer.recordSizes(SmallGeneration.name);
    try std.testing.expectEqualStrings("{\"python/Lib/mod.py\":10}", try installer.root.readFile(io, record, &buffer));
}

test "Office component that cannot start is reported unavailable instead of verifying" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The data directory is a file, so the component directory cannot exist.
    try tmp.dir.writeFile(io, .{ .sub_path = "not-a-directory", .data = "" });
    const blocked = try tmp.dir.realPathFileAlloc(io, "not-a-directory", a);
    defer a.free(blocked);
    var fetcher: TestFetcher = .{};
    var product: TestHarness = .{ .allocator = a };
    if (Coordinator.init(a, io, blocked, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, product.management(), null)) |started| {
        var coordinator = started;
        coordinator.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectEqual(model.Phase.verifying, product.snapshot().phase);
    reportUnavailable(a, product.management(), @embedFile("office_input_lock"), 5);
    try std.testing.expectEqual(model.Phase.failed, product.snapshot().phase);
    try std.testing.expectEqual(model.Failure.storage, product.snapshot().reason.?);
    try std.testing.expect(product.snapshot().version.len != 0);
    try std.testing.expect(product.snapshot().installedBytes != 0);
}

test "Office component startup refuses recorded sizes whose sum overflows" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var fetcher: TestFetcher = .{};
    var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, null);
    defer installer.deinit();
    const gen = "generation-44444444444444444444444444444444";
    try installer.root.createDirPath(io, gen);
    const index = "{\"a\":\"00\",\"b\":\"00\",\"c\":\"00\"}";
    try installer.root.writeFile(io, .{ .sub_path = gen ++ "/inventory.json", .data = index });
    const max = std.fmt.comptimePrint("{d}", .{std.math.maxInt(i64)});
    try installer.root.writeFile(io, .{ .sub_path = gen ++ "/" ++ Installer.sizes_name, .data = "{\"a\":" ++ max ++ ",\"b\":" ++ max ++ ",\"c\":" ++ max ++ "}" });
    var digest: [32]u8 = undefined;
    Sha256.hash(index, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    installer.spec.indexSha256 = &hex;
    try std.testing.expectError(error.Checksum, installer.checkPublished(gen));
}

test "Office component repair keeps a generation that verifies in full, without downloading" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var small: SmallGeneration = .{};
    {
        var fetcher: TestFetcher = .{};
        var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, null);
        defer installer.deinit();
        try small.publish(&installer);
        // Only the size record is lost; the contents are intact.
        try installer.root.deleteFile(io, SmallGeneration.name ++ "/" ++ Installer.sizes_name);
    }
    var fetcher: TestFetcher = .{};
    const c = try testComponent(path, &fetcher, null);
    defer c.destroy();
    small.narrow(&c.coordinator.installer);
    c.start();
    try awaitTest(c);
    try std.testing.expectEqual(model.Phase.repair_required, c.snapshot().phase);
    try std.testing.expect(c.request(c.snapshot().revision, .repair));
    try awaitTest(c);
    try std.testing.expectEqual(model.Phase.ready, c.snapshot().phase);
    try std.testing.expectEqual(@as(usize, 0), fetcher.calls());
    var pointer: [128]u8 = undefined;
    try std.testing.expectEqualStrings(SmallGeneration.name, try c.coordinator.installer.root.readFile(io, "current", &pointer));
    try c.coordinator.installer.checkPublished(SmallGeneration.name);
}

test "Office component publication retries a rename refused for a moment, within its budget" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var fetcher: TestFetcher = .{};
    var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, null);
    defer installer.deinit();
    try installer.root.createDirPath(io, "staging/payload");
    try installer.root.writeFile(io, .{ .sub_path = "staging/payload/marker", .data = "verified" });
    var staging = try installer.root.openDir(io, "staging", .{});
    defer staging.close(io);
    installer.working = 3;
    installer.rename_faults = 2;
    const published = try installer.publish(staging);
    try std.testing.expectEqual(@as(u8, 0), installer.rename_faults);
    try std.testing.expect(installer.committed);
    // The commit itself reports the job's end.
    var buffer: [Installer.mailbox_capacity + 1]Installer.Posted = undefined;
    const posted = installer.take(&buffer);
    try std.testing.expectEqual(@as(usize, 1), posted.len);
    try std.testing.expectEqual(@as(model.Job, 3), posted[0].job);
    try std.testing.expectEqualStrings(&published, &posted[0].event.finished.ready);
    var pointer: [128]u8 = undefined;
    const first = Installer.generation(try installer.root.readFile(io, "current", &pointer)).?;
    try std.testing.expectEqualStrings(&published, &first);
    const marker = try std.fs.path.join(a, &.{ &first, "marker" });
    defer a.free(marker);
    try installer.root.access(io, marker, .{});

    // A refusal that outlasts the budget fails and leaves the pointer alone.
    try installer.root.createDirPath(io, "staging/payload");
    installer.rename_faults = 255;
    installer.rename_budget_ms = 60;
    try std.testing.expectError(error.AccessDenied, installer.publish(staging));
    try std.testing.expectEqualStrings(&first, try installer.root.readFile(io, "current", &pointer));
}

test "Office component retires an idle generation under another name and removes one cut short" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    const idle = "generation-11111111111111111111111111111111";
    const unmarked = "generation-22222222222222222222222222222222";
    const cut_short = "retired-33333333333333333333333333333333";
    var records: log.testing.Records = .{ .only = .@"component.retired" };
    var fetcher: TestFetcher = .{};
    const c = try testComponent(path, &fetcher, records.sink());
    defer c.destroy();
    const root = c.coordinator.installer.root;
    for ([_][]const u8{ idle, unmarked, cut_short }) |name| try root.createDirPath(io, name);
    try root.writeFile(io, .{ .sub_path = idle ++ "/owner.sha256", .data = "ab" ** 32 });
    // No process maps an image of this generation.
    try root.writeFile(io, .{ .sub_path = idle ++ "/" ++ Installer.image_reference, .data = "" });
    try root.writeFile(io, .{ .sub_path = cut_short ++ "/leftover", .data = "" });
    // Quitting stops the cleanup before it touches anything.
    c.coordinator.installer.cancel.set(io);
    try c.coordinator.installer.retire(null);
    try root.access(io, idle, .{});
    try root.access(io, cut_short, .{});
    c.coordinator.installer.cancel = .unset;
    c.start();
    try awaitTest(c);
    try std.testing.expectEqual(model.Phase.not_installed, c.snapshot().phase);
    try std.testing.expectError(error.FileNotFound, root.access(io, cut_short, .{}));
    try root.access(io, unmarked, .{});
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) {
        try std.testing.expectError(error.FileNotFound, root.access(io, idle, .{}));
        try std.testing.expectError(error.FileNotFound, root.access(io, "retired-11111111111111111111111111111111", .{}));
        try records.expect(0, .@"component.retired", .info, .{ .component = "office-python", .target = model.target });
    }
}

fn gzipTar(a: Allocator, build: *const fn (*std.tar.Writer) anyerror!void) ![]u8 {
    var out = try Io.Writer.Allocating.initCapacity(a, 4096);
    errdefer out.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compress = try std.compress.flate.Compress.init(&out.writer, &window, .gzip, .default);
    var archive: std.tar.Writer = .{ .underlying_writer = &compress.writer };
    try build(&archive);
    try archive.finishPedantically();
    try compress.finish();
    return out.toOwnedSlice();
}

test "Office component leaves pip, ensurepip and the pip launchers out of either runtime layout" {
    for ([_][]const u8{
        "python/Lib/site-packages/pip/__init__.py",
        "python/Lib/site-packages/pip-26.3.1.dist-info/METADATA",
        "python/Lib/ensurepip/_bundled/pip-26.3.1-py3-none-any.whl",
        "python/Scripts/pip.exe",
        "python/lib/python3.14/site-packages/pip/_internal/main.py",
        "python/lib/python3.14/site-packages/pip-26.3.1.dist-info/RECORD",
        "python/lib/python3.14/ensurepip/__main__.py",
        "python/bin/pip3",
        "python/bin/pip3.14",
    }) |path| try std.testing.expect(Installer.omitted(path));
    for ([_][]const u8{
        "python/python.exe",
        "python/bin/python3.14",
        "python/Lib/site-packages/pipeline.py",
        "python/Lib/site-packages/pipx/__init__.py",
        "python/Lib/site-packages/docx/pip/notes.txt",
        "python/Lib/test/test_ensurepip.py",
        "python/Lib/venv/__init__.py",
        "python/lib/python3.14/site-packages/lxml/etree.so",
        "python/Scripts/sub/pip.exe",
    }) |path| try std.testing.expect(!Installer.omitted(path));
}

test "Office component keeps verified downloads for a retry and drops what the lock does not name" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var fetcher: TestFetcher = .{};
    var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, null);
    defer installer.deinit();
    const Data = struct {
        bytes: []const u8,
        hex: [64]u8,
        fn of(bytes: []const u8) @This() {
            var digest: [32]u8 = undefined;
            Sha256.hash(bytes, &digest, .{});
            return .{ .bytes = bytes, .hex = std.fmt.bytesToHex(digest, .lower) };
        }
    };
    const kept = Data.of("a verified runtime");
    const damaged = Data.of("a wheel whose copy changed");
    const absent = Data.of("a wheel not downloaded yet");
    const inputs = [_]model.Input{
        .{ .name = "kept.tar.gz", .bytes = kept.bytes.len, .sha256 = &kept.hex, .mirror = "", .upstream = "" },
        .{ .name = "damaged.whl", .bytes = damaged.bytes.len, .sha256 = &damaged.hex, .mirror = "", .upstream = "" },
        .{ .name = "absent.whl", .bytes = absent.bytes.len, .sha256 = &absent.hex, .mirror = "", .upstream = "" },
    };
    installer.spec.inputs = &inputs;
    try installer.root.createDirPath(io, Installer.downloads_name);
    const downloads = try installer.root.openDir(io, Installer.downloads_name, .{ .iterate = true });
    defer downloads.close(io);
    try downloads.writeFile(io, .{ .sub_path = &kept.hex, .data = kept.bytes });
    var changed: [64]u8 = undefined;
    @memcpy(changed[0..damaged.bytes.len], damaged.bytes);
    changed[0] ^= 1;
    try downloads.writeFile(io, .{ .sub_path = &damaged.hex, .data = changed[0..damaged.bytes.len] });
    const partial = try std.mem.concat(a, u8, &.{ &absent.hex, Installer.partial_suffix });
    defer a.free(partial);
    try downloads.writeFile(io, .{ .sub_path = partial, .data = "half" });
    try downloads.writeFile(io, .{ .sub_path = "b" ** 64, .data = "an input of an earlier lock" });
    try downloads.createDir(io, "unexpected", .default_dir);
    try installer.pruneDownloads(downloads);
    var it = downloads.iterate();
    var names: usize = 0;
    while (try it.next(io)) |_| names += 1;
    try std.testing.expectEqual(@as(usize, 2), names);
    try std.testing.expect(try installer.downloaded(downloads, &inputs[0]));
    // Same length, other bytes: not used, and removed.
    try std.testing.expect(!try installer.downloaded(downloads, &inputs[1]));
    try std.testing.expectError(error.FileNotFound, downloads.access(io, &damaged.hex, .{}));
    try std.testing.expect(!try installer.downloaded(downloads, &inputs[2]));
    try downloads.access(io, &kept.hex, .{});
}

test "Office component unpacks only regular files below the interpreter root, without their bytecode" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var fetcher: TestFetcher = .{};
    var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, null);
    defer installer.deinit();
    const Case = struct { build: *const fn (*std.tar.Writer) anyerror!void, accepted: bool };
    const cases = [_]Case{
        .{ .accepted = false, .build = struct {
            fn f(w: *std.tar.Writer) anyerror!void {
                try w.writeFileBytes("python/../escape.txt", "x", .{});
            }
        }.f },
        .{ .accepted = false, .build = struct {
            fn f(w: *std.tar.Writer) anyerror!void {
                try w.writeFileBytes("/python/absolute.txt", "x", .{});
            }
        }.f },
        .{ .accepted = false, .build = struct {
            fn f(w: *std.tar.Writer) anyerror!void {
                try w.writeFileBytes("python/C:/drive.txt", "x", .{});
            }
        }.f },
        .{ .accepted = false, .build = struct {
            fn f(w: *std.tar.Writer) anyerror!void {
                try w.writeFileBytes("other/outside.txt", "x", .{});
            }
        }.f },
        // A link is never materialized, so nothing can be written through it.
        // Shipped bytecode is left out, and its bytes are not counted.
        .{
            .accepted = true,
            .build = struct {
                fn f(w: *std.tar.Writer) anyerror!void {
                    try w.writeLink("python/link", "../../outside", .{});
                    try w.writeFileBytes("python/Lib/__pycache__/ok.cpython-314.pyc", "bytecode", .{});
                    try w.writeFileBytes("python/ok.txt", "x", .{});
                    try w.writeFileBytes("python/Lib/__pycache__/notes.txt", "y", .{});
                    // pip and what would bring it back are left out too.
                    try w.writeFileBytes("python/Lib/site-packages/pip/__init__.py", "pip", .{});
                    try w.writeFileBytes("python/Lib/site-packages/pip-26.3.1.dist-info/RECORD", "pip", .{});
                    try w.writeFileBytes("python/Lib/ensurepip/__init__.py", "pip", .{});
                    try w.writeFileBytes("python/bin/pip3.14", "pip", .{});
                }
            }.f,
        },
    };
    for (cases, 0..) |case, i| {
        const bytes = try gzipTar(a, case.build);
        defer a.free(bytes);
        var name: [32]u8 = undefined;
        const archive_name = try std.fmt.bufPrint(&name, "case-{d}.tar.gz", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = archive_name, .data = bytes });
        const archive = try tmp.dir.openFile(io, archive_name, .{});
        defer archive.close(io);
        const payload_name = try std.fmt.bufPrint(&name, "payload-{d}", .{i});
        const payload = try tmp.dir.createDirPathOpen(io, payload_name, .{});
        defer payload.close(io);
        if (case.accepted) {
            try std.testing.expectEqual(@as(u64, 2), try installer.unpack(archive, payload));
            try payload.access(io, "python/ok.txt", .{});
            try payload.access(io, "python/Lib/__pycache__/notes.txt", .{});
            try std.testing.expectError(error.FileNotFound, payload.access(io, "python/link", .{}));
            try std.testing.expectError(error.FileNotFound, payload.access(io, "python/Lib/__pycache__/ok.cpython-314.pyc", .{}));
            for ([_][]const u8{ "python/Lib/site-packages/pip", "python/Lib/site-packages/pip-26.3.1.dist-info", "python/Lib/ensurepip", "python/bin/pip3.14" }) |left_out|
                try std.testing.expectError(error.FileNotFound, payload.access(io, left_out, .{}));
        } else try std.testing.expectError(error.BadArchive, installer.unpack(archive, payload));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "escape.txt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "outside", .{}));
}

test "Office component names a refused, a missing, a slow and a cancelled local step" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var fetcher: TestFetcher = .{};
    var installer = try Installer.init(a, io, path, @embedFile("office_input_lock"), fetcher.fetcher(), .{}, null);
    defer installer.deinit();
    // Not an executable image: Windows refuses its format, POSIX its mode.
    const fake = if (builtin.os.tag == .windows) "not-a-program.exe" else "not-a-program";
    try tmp.dir.writeFile(io, .{ .sub_path = fake, .data = "plain text\n" });
    const text = try std.fs.path.join(a, &.{ path, fake });
    defer a.free(text);
    try std.testing.expectError(error.Blocked, installer.runStep(&.{text}));
    const missing = try std.fs.path.join(a, &.{ path, "missing-interpreter" });
    defer a.free(missing);
    try std.testing.expectError(error.BadArchive, installer.runStep(&.{missing}));

    const waiting: []const []const u8 = if (builtin.os.tag == .windows) &.{ "ping", "-n", "60", "127.0.0.1" } else &.{ "sleep", "60" };
    installer.step_limit_ms = 300;
    var begun = Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.LocalTimeout, installer.runStep(waiting));
    try std.testing.expect(begun.durationTo(.now(io, .awake)).toMilliseconds() < 10_000);
    try std.testing.expectEqual(model.Failure.timeout, Installer.failure(error.LocalTimeout));

    // Cancelling, as quitting the application does, ends the child at once.
    installer.step_limit_ms = 60_000;
    const Canceller = struct {
        fn run(target: *Installer) void {
            Io.sleep(target.io, .fromMilliseconds(200), .awake) catch {};
            target.cancel.set(target.io);
        }
    };
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{&installer});
    begun = Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Cancelled, installer.runStep(waiting));
    thread.join();
    try std.testing.expect(begun.durationTo(.now(io, .awake)).toMilliseconds() < 10_000);
    try std.testing.expectEqual(model.Failure.blocked, Installer.failure(error.Blocked));
    try std.testing.expectEqual(model.Failure.imports, Installer.failure(error.ImportFailed));
    try std.testing.expectEqual(model.Failure.storage, Installer.failure(error.StorageFailed));
}

test "Office component retries a failed installation with the inputs it already verified" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const input_dir = std.process.Environ.getAlloc(std.testing.environ, a, "METAWORK_OFFICE_INPUT_DIR") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    defer a.free(input_dir);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    // The fifth input fails on the site and upstream alike.
    var fetcher: TestFetcher = .{ .input_dir = input_dir, .fail_after = 4 };
    const c = try testComponent(path, &fetcher, null);
    defer c.destroy();
    c.start();
    try awaitTest(c);
    try std.testing.expect(c.request(c.snapshot().revision, .install));
    try awaitTest(c);
    try std.testing.expectEqual(model.Phase.failed, c.snapshot().phase);
    try std.testing.expectEqual(model.Failure.network, c.snapshot().reason.?);
    const root = c.coordinator.installer.root;
    {
        const downloads = try root.openDir(io, Installer.downloads_name, .{ .iterate = true });
        defer downloads.close(io);
        var it = downloads.iterate();
        var kept: usize = 0;
        while (try it.next(io)) |entry| {
            try std.testing.expectEqual(@as(usize, 64), entry.name.len);
            kept += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), kept);
    }
    try std.testing.expectError(error.FileNotFound, root.access(io, "staging", .{}));
    fetcher = .{ .input_dir = input_dir };
    try std.testing.expect(c.request(c.snapshot().revision, .install));
    try awaitTest(c);
    try std.testing.expectEqual(model.Phase.ready, c.snapshot().phase);
    try std.testing.expectEqual(c.coordinator.installer.spec.inputs.len - 4, fetcher.calls());
    try std.testing.expectError(error.FileNotFound, root.access(io, Installer.downloads_name, .{}));
}

test "Office component installs and repairs the real pinned runtime and collects retired generations" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const input_dir = std.process.Environ.getAlloc(std.testing.environ, a, "METAWORK_OFFICE_INPUT_DIR") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    defer a.free(input_dir);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var fetcher: TestFetcher = .{ .input_dir = input_dir };
    var old: Installer.Gen = undefined;
    {
        const c = try testComponent(path, &fetcher, null);
        defer c.destroy();
        var other_fetcher: TestFetcher = .{ .input_dir = input_dir };
        const other = try testComponent(path, &other_fetcher, null);
        defer other.destroy();
        c.start();
        other.start();
        try awaitTest(c);
        try awaitTest(other);
        try std.testing.expect(c.request(c.snapshot().revision, .install));
        try std.testing.expect(other.request(other.snapshot().revision, .install));
        try awaitTest(c);
        try awaitTest(other);
        try std.testing.expectEqual(model.Phase.ready, c.snapshot().phase);
        try std.testing.expectEqual(model.Phase.ready, other.snapshot().phase);
        try std.testing.expectEqual(c.coordinator.installer.spec.inputs.len, fetcher.calls() + other_fetcher.calls());
        try std.testing.expectEqual(@as(usize, 0), fetcher.upstream_calls + other_fetcher.upstream_calls);
        var buf: [128]u8 = undefined;
        old = Installer.generation(try c.coordinator.installer.root.readFile(io, "current", &buf)).?;
        const name = try std.fs.path.join(a, &.{ &old, c.coordinator.installer.spec.executable });
        defer a.free(name);
        // A script run without -B writes bytecode into the generation; the
        // next launch still finds it ready.
        const exe = try std.fs.path.join(a, &.{ c.coordinator.installer.root_path, &old, c.coordinator.installer.spec.executable });
        defer a.free(exe);
        const ran = try std.process.run(a, io, .{ .argv = &.{ exe, "-I", "-c", "import docx, pptx, openpyxl, lxml.etree" } });
        defer a.free(ran.stdout);
        defer a.free(ran.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, ran.term);
        {
            const again = try testComponent(path, &fetcher, null);
            defer again.destroy();
            again.start();
            try awaitTest(again);
            try std.testing.expectEqual(model.Phase.ready, again.snapshot().phase);
        }
        if (builtin.os.tag == .macos) {
            const installed = try c.coordinator.installer.root.openDir(io, &old, .{});
            defer installed.close(io);
            try installed.deleteFile(io, Installer.image_reference);
            try installed.writeFile(io, .{ .sub_path = Installer.image_reference, .data = "unrelated inode" });
            try std.testing.expectError(error.Checksum, c.coordinator.installer.verifyGeneration(&old));
            try installed.deleteFile(io, Installer.image_reference);
            try c.coordinator.installer.verifyGeneration(&old); // Existing verified installs gain a reference without a download.
        }
        try c.coordinator.installer.root.deleteFile(io, name);
    }
    {
        // A missing interpreter is found at startup without reading contents.
        const c = try testComponent(path, &fetcher, null);
        defer c.destroy();
        c.start();
        try awaitTest(c);
        try std.testing.expectEqual(model.Phase.repair_required, c.snapshot().phase);
        try std.testing.expectEqual(model.Failure.checksum, c.snapshot().reason.?);
        try std.testing.expect(c.request(c.snapshot().revision, .repair));
        try awaitTest(c);
        try std.testing.expectEqual(model.Phase.ready, c.snapshot().phase);
        try c.coordinator.installer.root.access(io, &old, .{});
    }
    {
        const lease_name = try std.fs.path.join(a, &.{ "components", "office-python", &old, "in-use" });
        defer a.free(lease_name);
        const lease = try tmp.dir.createFile(io, lease_name, .{ .read = true, .lock = .shared });
        defer lease.close(io);
        const held = try testComponent(path, &fetcher, null);
        defer held.destroy();
        held.start();
        try awaitTest(held);
        try held.coordinator.installer.root.access(io, &old, .{});
    }
    const c = try testComponent(path, &fetcher, null);
    defer c.destroy();
    c.start();
    try awaitTest(c);
    try std.testing.expectEqual(model.Phase.ready, c.snapshot().phase);
    try std.testing.expectError(error.FileNotFound, c.coordinator.installer.root.access(io, &old, .{}));

    // A second process holds the same OS lock through a partial install, then
    // exits without cleaning it up. A newly launched owner must wait for it.
    var pointer: [128]u8 = undefined;
    const active = Installer.generation(try c.coordinator.installer.root.readFile(io, "current", &pointer)).?;
    const exe = try std.fs.path.join(a, &.{ c.coordinator.installer.root_path, &active, c.coordinator.installer.spec.executable });
    defer a.free(exe);
    const hold_lock =
        \\import os, pathlib, sys
        \\f = open("install.lock", "r+b")
        \\if os.name == "nt":
        \\    import msvcrt
        \\    msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
        \\else:
        \\    import fcntl
        \\    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        \\pathlib.Path("staging").mkdir()
        \\pathlib.Path("staging/pending").touch()
        \\print("R", flush=True)
        \\sys.stdin.buffer.read(1)
        \\os._exit(17)
    ;
    var child = try std.process.spawn(io, .{ .argv = &.{ exe, "-I", "-c", hold_lock }, .cwd = .{ .path = c.coordinator.installer.root_path }, .stdin = .pipe, .stdout = .pipe, .stderr = .inherit });
    defer child.kill(io);
    var child_buffer: [32]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &child_buffer);
    try std.testing.expectEqual(@as(u8, 'R'), try reader.interface.takeByte());
    const observer = try testComponent(path, &fetcher, null);
    defer observer.destroy();
    observer.start();
    observer.drain();
    try std.testing.expectEqual(model.Phase.verifying, observer.snapshot().phase);
    try observer.coordinator.installer.root.access(io, "staging/pending", .{});
    try child.stdin.?.writeStreamingAll(io, "x");
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 17 }, try child.wait(io));
    try awaitTest(observer);
    try std.testing.expectEqual(model.Phase.ready, observer.snapshot().phase);
    try std.testing.expectError(error.FileNotFound, observer.coordinator.installer.root.access(io, "staging", .{}));
}
