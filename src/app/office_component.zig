//! Product-owned package state with one Application worker for transfer,
//! integrity verification and publication. Only the active pointer is mutable.
const std = @import("std");
const builtin = @import("builtin");
const model = @import("metawork_product_office_component");
const updates = @import("metawork_product_update");
const http = @import("update_http_transport.zig");
const log = @import("metawork_log_contract");
const Io = std.Io;
const Dir = Io.Dir;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

/// The directory in the data directory that holds every product component.
pub const directory_name = "components";

pub const Coordinator = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    root: Dir,
    root_path: []const u8,
    spec: model.Spec,
    transport: http.Transport,
    log_sink: ?log.Sink,
    mutex: Io.Mutex = .init,
    cancellation: http.Cancellation,
    received: std.atomic.Value(u64) = .init(0),
    view: model.Snapshot,
    thread: ?std.Thread = null,
    /// A job owns `thread` until it clears this, in the same critical section
    /// as its last state change; it touches the mutex no more after that.
    running: bool = false,
    /// The published generation awaiting its on-demand verification.
    unchecked: ?Gen = null,
    started: ?Io.Timestamp = null,
    /// Test seams: publication renames refused as if a scanner held a handle,
    /// and how long such refusals are retried.
    rename_faults: u8 = 0,
    rename_budget_ms: u64 = 5000,
    /// The longest a local step of the installation may run.
    step_limit_ms: i64 = 30_000,

    const Job = union(enum) { startup, verify, install: model.Action };
    const Outcome = union(enum) { absent, unchecked: Gen, repair: model.Failure, ready, committed };

    pub fn init(a: Allocator, io: Io, data_dir: []const u8, input_lock: []const u8, transport: http.Transport, sink: ?log.Sink) !Coordinator {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const spec = try model.Spec.selected(arena.allocator(), input_lock);
        const path = try std.fs.path.join(arena.allocator(), &.{ data_dir, directory_name, "office-python" });
        const root = try Dir.cwd().createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true, .follow_symlinks = false } });
        return .{ .arena = arena, .io = io, .root = root, .root_path = path, .spec = spec, .transport = transport, .log_sink = sink, .cancellation = .{ .io = io }, .view = .{ .phase = .verifying, .version = spec.version, .python = spec.python, .bytes = spec.bytes, .installedBytes = spec.installedBytes } };
    }

    /// Starts recovery on the worker once the Coordinator has its final
    /// address: wait for the install lock, clean up interrupted and retired
    /// work, then report what is installed. The calling thread never waits.
    pub fn start(self: *Coordinator) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.spawnJob(.startup);
    }

    pub fn deinit(self: *Coordinator) void {
        self.cancellation.cancel();
        if (self.thread) |t| t.join();
        self.root.close(self.io);
        self.arena.deinit();
    }

    pub fn snapshot(self: *Coordinator) model.Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.unchecked != null and !self.running) {
            self.unchecked = null;
            self.spawnJob(.verify);
        }
        var view = self.view;
        view.received = self.received.load(.acquire);
        return view;
    }

    // Actions arrive on the main thread. A worker holds mutex through the
    // atomic pointer replacement, making cancellation and publication ordered.
    pub fn request(self: *Coordinator, revision: u32, action: model.Action) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (revision != self.view.revision or !self.view.allows(action)) return false;
        if (action != .cancel and self.running) return false;
        if (self.log_sink) |sink| sink.record(.info, .@"component.requested", .{
            .component = log.literal("office-python"),
            .target = log.literal(model.target),
            .version = log.Version.init(self.spec.version),
            .action = action,
        });
        if (action == .cancel) {
            if (self.running) {
                self.cancellation.cancel();
            } else {
                // Verification was still waiting to be asked for.
                self.unchecked = null;
                self.transition(.cancelled, null);
            }
            return true;
        }
        self.received.store(0, .release);
        self.started = Io.Timestamp.now(self.io, .awake);
        self.view.revision +%= 1;
        self.transition(.downloading, null);
        self.spawnJob(.{ .install = action });
        return self.running;
    }

    /// Joins the finished job and runs the next one. Holds the mutex.
    fn spawnJob(self: *Coordinator, job: Job) void {
        if (self.thread) |t| t.join(); // its last critical section is over
        self.thread = null;
        self.cancellation = .{ .io = self.io };
        self.running = true;
        self.thread = std.Thread.spawn(.{}, runJob, .{ self, job }) catch {
            self.running = false;
            self.transition(.failed, .storage);
            return;
        };
    }

    fn runJob(self: *Coordinator, job: Job) void {
        const result: anyerror!Outcome = switch (job) {
            .startup => self.recoverAtStartup(),
            .verify => self.verifyPublished(),
            .install => |action| self.install(action),
        };
        // A commit already ended the job inside its critical section, and a
        // waiting request may be joining this thread while holding the mutex.
        if (result) |outcome| {
            if (outcome == .committed) return;
        } else |_| {}
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.running = false;
        const outcome = result catch |err| {
            if (self.cancellation.state.isSet() or err == error.Cancelled) {
                self.transition(.cancelled, null);
            } else switch (job) {
                .install => self.transition(.failed, failure(err)),
                .verify => self.transition(.repair_required, .checksum),
                .startup => self.transition(.repair_required, .storage),
            }
            return;
        };
        switch (outcome) {
            .absent => self.view.phase = .not_installed,
            .unchecked => |gen| self.unchecked = gen, // verified on demand
            .repair => |reason| self.transition(.repair_required, reason),
            .ready => self.transition(.ready, null),
            .committed => {},
        }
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

    fn transition(self: *Coordinator, phase: model.Phase, reason: ?model.Failure) void {
        self.view.phase = phase;
        self.view.reason = reason;
        if (self.log_sink) |sink| sink.record(if (reason != null) .warn else .info, .@"component.state_changed", .{
            .component = log.literal("office-python"),
            .target = log.literal(model.target),
            .version = log.Version.init(self.spec.version),
            .stage = phase,
            .elapsed_ms = if (self.started) |begun| begun.durationTo(.now(self.io, .awake)).toMilliseconds() else @as(i64, 0),
            .origin = if (reason) |why| @as(log.Origin, switch (why) {
                .network, .archive => .external_service,
                .checksum => if (phase == .repair_required) .environment else .external_service,
                .no_space, .storage, .imports, .blocked, .timeout => .environment,
            }) else @as(?log.Origin, null),
            .reason = reason,
            .bytes = self.received.load(.acquire),
        });
    }

    fn stage(self: *Coordinator, phase: model.Phase) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.checkCancel();
        self.transition(phase, null);
    }
    fn checkCancel(self: *Coordinator) !void {
        if (self.cancellation.state.isSet()) return error.Cancelled;
    }

    fn tryInstallLock(self: *Coordinator) !?Io.File {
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
    fn acquireInstallLock(self: *Coordinator) !Io.File {
        while (true) {
            try self.checkCancel();
            if (try self.tryInstallLock()) |lock| return lock;
            try Io.sleep(self.io, .fromMilliseconds(50), .awake);
        }
    }

    const prefix = "generation-";
    const retired_prefix = "retired-";
    const Gen = [prefix.len + 32]u8;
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

    fn recoverAtStartup(self: *Coordinator) !Outcome {
        const lock = try self.acquireInstallLock();
        defer lock.close(self.io);
        return self.inspect(true);
    }

    /// Another process may have published since startup, so the pointer is
    /// read again under the lock before its generation is verified.
    fn verifyPublished(self: *Coordinator) !Outcome {
        const lock = try self.acquireInstallLock();
        defer lock.close(self.io);
        const found = try self.inspect(false);
        const gen = switch (found) {
            .unchecked => |gen| gen,
            else => return found,
        };
        try self.verifyGeneration(&gen);
        return .ready;
    }

    /// What `current` names, under the install lock and without the mutex.
    /// At startup it also removes interrupted staging and retires idle
    /// generations.
    fn inspect(self: *Coordinator, startup: bool) !Outcome {
        var buf: [128]u8 = undefined;
        if (startup) self.root.deleteTree(self.io, "staging") catch {};
        var active: ?Gen = if (self.root.readFile(self.io, "current", &buf)) |data| generation(data) orelse
            return .{ .repair = .storage } // Preserve generations until a repaired pointer is published.
        else |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        var outcome: Outcome = .absent;
        if (active) |gen| {
            if (self.root.openDir(self.io, &gen, .{ .follow_symlinks = false })) |d| {
                defer d.close(self.io);
                var sha: [128]u8 = undefined;
                const marker = d.readFile(self.io, "owner.sha256", &sha) catch "";
                if (std.mem.eql(u8, marker, self.spec.sha256)) {
                    outcome = .{ .unchecked = gen };
                } else if (validMarker(marker)) {
                    try self.root.deleteFile(self.io, "current");
                    active = null;
                } else outcome = .{ .repair = .storage };
            } else |_| outcome = .{ .repair = .storage };
        }
        if (startup) try self.retire(active);
        return outcome;
    }

    /// Generations other than `active` that carry an ownership mark and that
    /// no interpreter uses are renamed out of the generation namespace before
    /// they are deleted, so a deletion cut short is never taken for one.
    fn retire(self: *Coordinator, active: ?Gen) !void {
        var names: [64]Gen = undefined;
        var count: usize = 0;
        var it = self.root.iterate();
        while (try it.next(self.io)) |entry| {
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
            if (!self.retirable(&gen)) continue;
            var retired: [retired_prefix.len + 32]u8 = undefined;
            @memcpy(retired[0..retired_prefix.len], retired_prefix);
            @memcpy(retired[retired_prefix.len..], gen[prefix.len..]);
            self.root.rename(&gen, self.root, &retired, self.io) catch continue;
            self.root.deleteTree(self.io, &retired) catch continue; // a later startup removes the rest
            if (self.log_sink) |s| s.record(.info, .@"component.retired", .{ .component = log.literal("office-python"), .target = log.literal(model.target) });
        }
    }

    fn retirable(self: *Coordinator, gen: []const u8) bool {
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

    fn interpreterIdle(self: *Coordinator, dir: Dir) bool {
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
    /// not damage; every other file must match the inventory.
    fn bytecodeCache(path: []const u8) bool {
        const parent = std.fs.path.dirnamePosix(path) orelse return false;
        return std.mem.eql(u8, std.fs.path.basenamePosix(parent), "__pycache__") and std.mem.endsWith(u8, path, ".pyc");
    }

    fn verifyGeneration(self: *Coordinator, gen: []const u8) !void {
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
            if (std.mem.eql(u8, path, "inventory.json") or std.mem.eql(u8, path, "owner.sha256") or std.mem.eql(u8, path, "in-use")) continue;
            if (builtin.os.tag == .macos and std.mem.eql(u8, path, image_reference)) continue;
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

    fn probe(self: *Coordinator, directory: []const u8) !void {
        const a = self.arena.child_allocator;
        const exe = try std.fs.path.join(a, &.{ self.root_path, directory, self.spec.executable });
        defer a.free(exe);
        const term = try self.runStep(&.{ exe, "-I", "-B", "-c", "import docx, pptx, openpyxl, lxml.etree, PIL._imaging" });
        if (term != .exited or term.exited != 0) return error.ImportFailed;
    }

    /// Runs one local step of the installation. Cancellation and the step's
    /// time limit end the child at once; neither waits for it to finish.
    fn runStep(self: *Coordinator, argv: []const []const u8) !std.process.Child.Term {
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

    fn install(self: *Coordinator, action: model.Action) !Outcome {
        const lock = try self.acquireInstallLock();
        defer lock.close(self.io);
        if (action == .install) {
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
                        return .ready;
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
        const a = self.arena.child_allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();
        const payload_path = try dir.realPathFileAlloc(self.io, "payload", tmp);
        const staging_path = try dir.realPathFileAlloc(self.io, ".", tmp);
        const runtime_path = try std.fs.path.join(tmp, &.{ payload_path, self.spec.executable });
        var payload = try dir.openDir(self.io, "payload", .{ .follow_symlinks = false });
        defer payload.close(self.io);
        var completed: u64 = 0;
        for (self.spec.inputs) |input| {
            const file = try dir.createFile(self.io, input.name, .{ .exclusive = true, .read = true });
            defer file.close(self.io);
            try self.fetchInput(input, file, completed);
            completed += input.bytes;
        }
        try self.stage(.installing);
        const runtime_bytes = unpacked: {
            const runtime = try dir.openFile(self.io, self.spec.inputs[0].name, .{});
            defer runtime.close(self.io);
            break :unpacked try self.unpack(runtime, payload);
        };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(tmp, &.{ runtime_path, "-I", "-B", "-S", "-c", @embedFile("office_wheels.py"), payload_path, self.spec.site, try std.fmt.allocPrint(tmp, "{d}", .{self.spec.installedBytes - runtime_bytes}) });
        for (self.spec.inputs[1..]) |wheel| try argv.append(tmp, try std.fs.path.join(tmp, &.{ staging_path, wheel.name }));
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
        try self.checkCancel();
        try self.probe("staging/payload");
        try payload.writeFile(self.io, .{ .sub_path = "owner.sha256", .data = self.spec.sha256 });
        try self.publish(dir);
        return .committed;
    }

    /// Moves the verified payload to a new generation, then makes it current.
    /// Only replacing `current` commits, and it is ordered with cancellation.
    fn publish(self: *Coordinator, staging: Dir) !void {
        var nonce: [16]u8 = undefined;
        self.io.random(&nonce);
        var gen: Gen = undefined;
        @memcpy(gen[0..prefix.len], prefix);
        gen[prefix.len..].* = std.fmt.bytesToHex(nonce, .lower);
        try self.moveIntoPlace(staging, &gen);
        errdefer self.root.deleteTree(self.io, &gen) catch {};
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.checkCancel();
        var pointer = try self.root.createFileAtomic(self.io, "current", .{ .replace = true });
        defer pointer.deinit(self.io);
        try pointer.file.writeStreamingAll(self.io, &gen);
        try pointer.file.sync(self.io);
        try pointer.replace(self.io);
        self.running = false;
        self.transition(.ready, null);
    }

    /// On Windows a scanner or the indexer may still hold a handle in the
    /// payload just written and refuse the rename for a moment. That refusal
    /// is retried with backoff, within a bounded total.
    fn moveIntoPlace(self: *Coordinator, staging: Dir, gen: []const u8) !void {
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
    /// site is unreachable or serves other bytes.
    fn fetchInput(self: *Coordinator, input: model.Input, file: Io.File, completed: u64) !void {
        self.fetch(input, input.mirror, file, completed) catch |err| switch (err) {
            error.Network, error.Checksum => {
                try self.checkCancel();
                try file.setLength(self.io, 0);
                self.received.store(completed, .release);
                try self.fetch(input, input.upstream, file, completed);
            },
            else => return err,
        };
    }

    fn fetch(self: *Coordinator, input: model.Input, url: []const u8, file: Io.File, completed: u64) !void {
        var buffer: [65536]u8 = undefined;
        var sink = Download{ .interface = .{ .vtable = &.{ .drain = Download.drain }, .buffer = &buffer }, .owner = self, .file = file, .limit = input.bytes, .completed = completed };
        const status = self.transport.download_fn(self.transport.context, try updates.Url.init(url), &sink.interface, &self.cancellation) catch |err| return sink.failure orelse switch (err) {
            error.Cancelled => error.Cancelled,
            else => error.Network,
        };
        if (status != 200) return error.Network;
        sink.interface.flush() catch return sink.failure orelse error.WriteFailed;
        if (sink.count != input.bytes or !std.mem.eql(u8, &std.fmt.bytesToHex(sink.sha.finalResult(), .lower), input.sha256)) return error.Checksum;
    }

    fn unpack(self: *Coordinator, file: Io.File, dir: Dir) !u64 {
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
    owner: *Coordinator,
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
        self.owner.received.store(self.completed + self.count, .release);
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

pub const TestDownload = struct {
    input_dir: ?[]const u8 = null,
    reject: bool = false,
    pause: bool = false,
    full: bool = false,
    calls: usize = 0,

    pub fn transport(self: *TestDownload) http.Transport {
        return .{ .context = self, .download_fn = download, .perform_fn = unused };
    }
    fn unused(_: *anyopaque, _: http.Request, _: []u8, _: *http.Cancellation, _: *?updates.CheckDiagnostic) http.Error!http.Response {
        return error.InvalidResponse;
    }
    fn download(ctx: *anyopaque, url: updates.Url, sink: *Io.Writer, cancel: *http.Cancellation) http.Error!u16 {
        const self: *TestDownload = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.pause) {
            while (!cancel.state.isSet()) Io.sleep(cancel.io, .fromMilliseconds(1), .awake) catch return error.Cancelled;
            return error.Cancelled;
        }
        if (self.full) {
            const dest: *Download = @alignCast(@fieldParentPtr("interface", sink));
            dest.failure = error.NoSpaceLeft;
            return error.InvalidResponse;
        }
        if (self.reject) {
            tryWrite(sink, "incomplete") catch return error.Network;
            return 200;
        }
        const directory = self.input_dir orelse return error.Network;
        const dir = Dir.cwd().openDir(cancel.io, directory, .{}) catch return error.Network;
        defer dir.close(cancel.io);
        var name_buffer: [256]u8 = undefined;
        const base = std.fs.path.basename(url.slice());
        if (base.len > name_buffer.len) return error.Network;
        @memcpy(name_buffer[0..base.len], base);
        const file = dir.openFile(cancel.io, std.Uri.percentDecodeInPlace(name_buffer[0..base.len]), .{}) catch return error.Network;
        defer file.close(cancel.io);
        var buffer: [65536]u8 = undefined;
        var reader = file.reader(cancel.io, &buffer);
        _ = reader.interface.streamRemaining(sink) catch return error.Network;
        return 200;
    }
    fn tryWrite(w: *Io.Writer, b: []const u8) !void {
        try w.writeAll(b);
    }
};

fn awaitTest(self: *Coordinator) !void {
    for (0..60000) |_| {
        if (!self.snapshot().busy()) return;
        try Io.sleep(self.io, .fromMilliseconds(2), .awake);
    }
    return error.InstallTimeout;
}

test "Office component consent, cancellation, bad digest, storage failure and crash cleanup" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "components/office-python/staging/partial");
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var download: TestDownload = .{ .pause = true };
    var c = try Coordinator.init(a, io, path, @embedFile("office_input_lock"), download.transport(), null);
    defer c.deinit();
    try std.testing.expectEqual(model.Phase.verifying, c.snapshot().phase);
    c.start();
    try awaitTest(&c);
    try std.testing.expectEqual(model.Phase.not_installed, c.snapshot().phase);
    try std.testing.expectEqual(0, download.calls);
    try std.testing.expectError(error.FileNotFound, c.root.access(io, "staging", .{}));
    const revision = c.snapshot().revision;
    try std.testing.expect(c.request(revision, .install));
    try std.testing.expect(!c.request(revision, .install));
    try std.testing.expect(c.request(c.snapshot().revision, .cancel));
    try awaitTest(&c);
    try std.testing.expectEqual(model.Phase.cancelled, c.snapshot().phase);
    download.pause = false;
    download.reject = true;
    try std.testing.expect(c.request(c.snapshot().revision, .install));
    try awaitTest(&c);
    try std.testing.expectEqual(model.Failure.checksum, c.snapshot().reason.?);
    download.full = true;
    try std.testing.expect(c.request(c.snapshot().revision, .install));
    try awaitTest(&c);
    try std.testing.expectEqual(model.Failure.no_space, c.snapshot().reason.?);
    try std.testing.expectError(error.FileNotFound, c.root.access(io, "current", .{}));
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

/// The site and upstream as one scripted transport.
const ScriptedSite = struct {
    mirror_status: u16 = 200,
    mirror_body: []const u8,
    upstream_body: []const u8,
    mirror_calls: usize = 0,
    upstream_calls: usize = 0,

    fn transport(self: *ScriptedSite) http.Transport {
        return .{ .context = self, .download_fn = download, .perform_fn = TestDownload.unused };
    }
    fn download(ctx: *anyopaque, url: updates.Url, sink: *Io.Writer, _: *http.Cancellation) http.Error!u16 {
        const self: *ScriptedSite = @ptrCast(@alignCast(ctx));
        const mirror = model.isMirror(url.slice());
        if (mirror) self.mirror_calls += 1 else self.upstream_calls += 1;
        if (mirror and self.mirror_status != 200) return self.mirror_status;
        sink.writeAll(if (mirror) self.mirror_body else self.upstream_body) catch return error.Network;
        return 200;
    }
};

test "Office component reads an input from its upstream when the site fails or serves other bytes" {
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
    for ([_]ScriptedSite{
        .{ .mirror_status = 404, .mirror_body = "", .upstream_body = data },
        .{ .mirror_body = "other upstream bytes!", .upstream_body = data },
        .{ .mirror_body = "a longer body than the locked one", .upstream_body = data },
    }) |scripted| {
        var site = scripted;
        var c = try Coordinator.init(a, io, path, @embedFile("office_input_lock"), site.transport(), null);
        defer c.deinit();
        const file = try tmp.dir.createFile(io, "input", .{ .read = true, .truncate = true });
        defer file.close(io);
        try c.fetchInput(input, file, 7);
        var buffer: [64]u8 = undefined;
        try std.testing.expectEqualStrings(data, buffer[0..try file.readPositionalAll(io, &buffer, 0)]);
        try std.testing.expectEqual(@as(usize, 1), site.mirror_calls);
        try std.testing.expectEqual(@as(usize, 1), site.upstream_calls);
        try std.testing.expectEqual(@as(u64, 7 + data.len), c.received.load(.acquire));
    }
    var both: ScriptedSite = .{ .mirror_status = 503, .mirror_body = "", .upstream_body = "other upstream bytes!" };
    var c = try Coordinator.init(a, io, path, @embedFile("office_input_lock"), both.transport(), null);
    defer c.deinit();
    const file = try tmp.dir.createFile(io, "input", .{ .read = true, .truncate = true });
    defer file.close(io);
    try std.testing.expectError(error.Checksum, c.fetchInput(input, file, 0));
}

/// A small published generation, the way an installation leaves one, with
/// the Coordinator's expectations narrowed to it.
const SmallGeneration = struct {
    const name = "generation-0123456789abcdef0123456789abcdef";
    const module = "python/Lib/mod.py";
    const source = "VALUE = 1\n";
    index: [64]u8 = undefined,

    fn publish(self: *SmallGeneration, c: *Coordinator) !void {
        const io = c.io;
        const dir = try c.root.createDirPathOpen(io, name ++ "/python/Lib", .{});
        dir.close(io);
        const gen = try c.root.openDir(io, name, .{});
        defer gen.close(io);
        try gen.writeFile(io, .{ .sub_path = module, .data = source });
        var digest: [32]u8 = undefined;
        Sha256.hash(source, &digest, .{});
        var inventory: [128]u8 = undefined;
        const index = try std.fmt.bufPrint(&inventory, "{{\"{s}\":\"{s}\"}}", .{ module, std.fmt.bytesToHex(digest, .lower) });
        try gen.writeFile(io, .{ .sub_path = "inventory.json", .data = index });
        try gen.writeFile(io, .{ .sub_path = "owner.sha256", .data = c.spec.sha256 });
        try c.root.writeFile(io, .{ .sub_path = "current", .data = name });
        Sha256.hash(index, &digest, .{});
        self.index = std.fmt.bytesToHex(digest, .lower);
    }

    fn narrow(self: *const SmallGeneration, c: *Coordinator) void {
        c.spec.indexSha256 = &self.index;
        c.spec.installedBytes = 1024;
        c.spec.executable = module;
    }

    /// A launch of the Host over the same data directory.
    fn relaunch(self: *const SmallGeneration, path: []const u8) !model.Phase {
        var download: TestDownload = .{};
        var c = try Coordinator.init(std.testing.allocator, std.testing.io, path, @embedFile("office_input_lock"), download.transport(), null);
        defer c.deinit();
        self.narrow(&c);
        c.start();
        try awaitTest(&c);
        return c.snapshot().phase;
    }
};

test "Office component stays ready after Python writes bytecode beside the modules it ran" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var small: SmallGeneration = .{};
    {
        var download: TestDownload = .{};
        var c = try Coordinator.init(a, io, path, @embedFile("office_input_lock"), download.transport(), null);
        defer c.deinit();
        try small.publish(&c);
    }
    try std.testing.expectEqual(model.Phase.ready, try small.relaunch(path));
    const gen = try tmp.dir.openDir(io, "components/office-python/" ++ SmallGeneration.name, .{});
    defer gen.close(io);
    // What an interpreter run without -B leaves behind.
    try gen.createDirPath(io, "python/Lib/__pycache__");
    try gen.writeFile(io, .{ .sub_path = "python/Lib/__pycache__/mod.cpython-313.pyc", .data = "bytecode" });
    try std.testing.expectEqual(model.Phase.ready, try small.relaunch(path));
    // Anything else not in the inventory is still damage.
    for ([_][]const u8{ "python/Lib/__pycache__/notes.txt", "python/Lib/stray.pyc", "python/Lib/__pycache__/nested/mod.pyc" }) |extra| {
        if (std.fs.path.dirnamePosix(extra)) |parent| try gen.createDirPath(io, parent);
        try gen.writeFile(io, .{ .sub_path = extra, .data = "extra" });
        try std.testing.expectEqual(model.Phase.repair_required, try small.relaunch(path));
        try gen.deleteFile(io, extra);
    }
    try std.testing.expectEqual(model.Phase.ready, try small.relaunch(path));
}

test "Office component publication retries a rename refused for a moment, within its budget" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var download: TestDownload = .{};
    var c = try Coordinator.init(a, io, path, @embedFile("office_input_lock"), download.transport(), null);
    defer c.deinit();
    try c.root.createDirPath(io, "staging/payload");
    try c.root.writeFile(io, .{ .sub_path = "staging/payload/marker", .data = "verified" });
    var staging = try c.root.openDir(io, "staging", .{});
    defer staging.close(io);
    c.rename_faults = 2;
    c.running = true;
    try c.publish(staging);
    try std.testing.expectEqual(@as(u8, 0), c.rename_faults);
    try std.testing.expect(!c.running);
    try std.testing.expectEqual(model.Phase.ready, c.view.phase);
    var pointer: [128]u8 = undefined;
    const first = Coordinator.generation(try c.root.readFile(io, "current", &pointer)).?;
    const marker = try std.fs.path.join(a, &.{ &first, "marker" });
    defer a.free(marker);
    try c.root.access(io, marker, .{});

    // A refusal that outlasts the budget fails and leaves the pointer alone.
    try c.root.createDirPath(io, "staging/payload");
    c.rename_faults = 255;
    c.rename_budget_ms = 60;
    try std.testing.expectError(error.AccessDenied, c.publish(staging));
    try std.testing.expectEqualStrings(&first, try c.root.readFile(io, "current", &pointer));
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
    var download: TestDownload = .{};
    var c = try Coordinator.init(a, io, path, @embedFile("office_input_lock"), download.transport(), records.sink());
    defer c.deinit();
    for ([_][]const u8{ idle, unmarked, cut_short }) |name| try c.root.createDirPath(io, name);
    try c.root.writeFile(io, .{ .sub_path = idle ++ "/owner.sha256", .data = "ab" ** 32 });
    // No process maps an image of this generation.
    try c.root.writeFile(io, .{ .sub_path = idle ++ "/" ++ Coordinator.image_reference, .data = "" });
    try c.root.writeFile(io, .{ .sub_path = cut_short ++ "/leftover", .data = "" });
    c.start();
    try awaitTest(&c);
    try std.testing.expectEqual(model.Phase.not_installed, c.snapshot().phase);
    try std.testing.expectError(error.FileNotFound, c.root.access(io, cut_short, .{}));
    try c.root.access(io, unmarked, .{});
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) {
        try std.testing.expectError(error.FileNotFound, c.root.access(io, idle, .{}));
        try std.testing.expectError(error.FileNotFound, c.root.access(io, "retired-11111111111111111111111111111111", .{}));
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

test "Office component unpacks only regular files below the interpreter root" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var download: TestDownload = .{};
    var c = try Coordinator.init(a, io, path, @embedFile("office_input_lock"), download.transport(), null);
    defer c.deinit();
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
        .{ .accepted = true, .build = struct {
            fn f(w: *std.tar.Writer) anyerror!void {
                try w.writeLink("python/link", "../../outside", .{});
                try w.writeFileBytes("python/ok.txt", "x", .{});
            }
        }.f },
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
            try std.testing.expectEqual(@as(u64, 1), try c.unpack(archive, payload));
            try payload.access(io, "python/ok.txt", .{});
            try std.testing.expectError(error.FileNotFound, payload.access(io, "python/link", .{}));
        } else try std.testing.expectError(error.BadArchive, c.unpack(archive, payload));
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
    var download: TestDownload = .{};
    var c = try Coordinator.init(a, io, path, @embedFile("office_input_lock"), download.transport(), null);
    defer c.deinit();
    // Not an executable image: Windows refuses its format, POSIX its mode.
    const fake = if (builtin.os.tag == .windows) "not-a-program.exe" else "not-a-program";
    try tmp.dir.writeFile(io, .{ .sub_path = fake, .data = "plain text\n" });
    const text = try std.fs.path.join(a, &.{ path, fake });
    defer a.free(text);
    try std.testing.expectError(error.Blocked, c.runStep(&.{text}));
    const missing = try std.fs.path.join(a, &.{ path, "missing-interpreter" });
    defer a.free(missing);
    try std.testing.expectError(error.BadArchive, c.runStep(&.{missing}));

    const waiting: []const []const u8 = if (builtin.os.tag == .windows) &.{ "ping", "-n", "60", "127.0.0.1" } else &.{ "sleep", "60" };
    c.step_limit_ms = 300;
    var begun = Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.LocalTimeout, c.runStep(waiting));
    try std.testing.expect(begun.durationTo(.now(io, .awake)).toMilliseconds() < 10_000);
    try std.testing.expectEqual(model.Failure.timeout, Coordinator.failure(error.LocalTimeout));

    // Cancelling, as quitting the application does, ends the child at once.
    c.step_limit_ms = 60_000;
    const Canceller = struct {
        fn run(target: *Coordinator) void {
            Io.sleep(target.io, .fromMilliseconds(200), .awake) catch {};
            target.cancellation.cancel();
        }
    };
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{&c});
    begun = Io.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Cancelled, c.runStep(waiting));
    thread.join();
    try std.testing.expect(begun.durationTo(.now(io, .awake)).toMilliseconds() < 10_000);
    try std.testing.expectEqual(model.Failure.blocked, Coordinator.failure(error.Blocked));
    try std.testing.expectEqual(model.Failure.imports, Coordinator.failure(error.ImportFailed));
    try std.testing.expectEqual(model.Failure.storage, Coordinator.failure(error.StorageFailed));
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
    const input_lock = @embedFile("office_input_lock");
    var download: TestDownload = .{ .input_dir = input_dir };
    var old: Coordinator.Gen = undefined;
    {
        var c = try Coordinator.init(a, io, path, input_lock, download.transport(), null);
        defer c.deinit();
        var other_download: TestDownload = .{ .input_dir = input_dir };
        var other = try Coordinator.init(a, io, path, input_lock, other_download.transport(), null);
        defer other.deinit();
        c.start();
        other.start();
        try awaitTest(&c);
        try awaitTest(&other);
        try std.testing.expect(c.request(c.snapshot().revision, .install));
        try std.testing.expect(other.request(other.snapshot().revision, .install));
        try awaitTest(&c);
        try awaitTest(&other);
        try std.testing.expectEqual(model.Phase.ready, c.snapshot().phase);
        try std.testing.expectEqual(model.Phase.ready, other.snapshot().phase);
        try std.testing.expectEqual(c.spec.inputs.len, download.calls + other_download.calls);
        var buf: [128]u8 = undefined;
        old = Coordinator.generation(try c.root.readFile(io, "current", &buf)).?;
        const name = try std.fs.path.join(a, &.{ &old, c.spec.executable });
        defer a.free(name);
        // A script run without -B writes bytecode into the generation; the
        // next launch still finds it ready.
        const exe = try std.fs.path.join(a, &.{ c.root_path, &old, c.spec.executable });
        defer a.free(exe);
        const ran = try std.process.run(a, io, .{ .argv = &.{ exe, "-I", "-c", "import docx, pptx, openpyxl, lxml.etree" } });
        defer a.free(ran.stdout);
        defer a.free(ran.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, ran.term);
        {
            var again = try Coordinator.init(a, io, path, input_lock, download.transport(), null);
            defer again.deinit();
            again.start();
            try awaitTest(&again);
            try std.testing.expectEqual(model.Phase.ready, again.snapshot().phase);
        }
        if (builtin.os.tag == .macos) {
            const installed = try c.root.openDir(io, &old, .{});
            defer installed.close(io);
            try installed.deleteFile(io, Coordinator.image_reference);
            try installed.writeFile(io, .{ .sub_path = Coordinator.image_reference, .data = "unrelated inode" });
            try std.testing.expectError(error.Checksum, c.verifyGeneration(&old));
            try installed.deleteFile(io, Coordinator.image_reference);
            try c.verifyGeneration(&old); // Existing verified installs gain a reference without a download.
        }
        try c.root.deleteFile(io, name);
    }
    {
        var records: log.testing.Records = .{ .only = .@"component.state_changed" };
        var c = try Coordinator.init(a, io, path, input_lock, download.transport(), records.sink());
        defer c.deinit();
        c.start();
        try awaitTest(&c);
        try records.expect(0, .@"component.state_changed", .warn, .{
            .stage = "repair_required",
            .reason = "checksum",
            .origin = "environment",
            .version = c.spec.version,
            .component = "office-python",
            .target = model.target,
        });
        try std.testing.expectEqual(model.Phase.repair_required, c.snapshot().phase);
        try std.testing.expect(c.request(c.snapshot().revision, .repair));
        try awaitTest(&c);
        try std.testing.expectEqual(model.Phase.ready, c.snapshot().phase);
        try c.root.access(io, &old, .{});
    }
    {
        const lease_name = try std.fs.path.join(a, &.{ "components", "office-python", &old, "in-use" });
        defer a.free(lease_name);
        const lease = try tmp.dir.createFile(io, lease_name, .{ .read = true, .lock = .shared });
        defer lease.close(io);
        var held = try Coordinator.init(a, io, path, input_lock, download.transport(), null);
        defer held.deinit();
        held.start();
        try awaitTest(&held);
        try held.root.access(io, &old, .{});
    }
    var c = try Coordinator.init(a, io, path, input_lock, download.transport(), null);
    defer c.deinit();
    c.start();
    try awaitTest(&c);
    try std.testing.expectEqual(model.Phase.ready, c.snapshot().phase);
    try std.testing.expectError(error.FileNotFound, c.root.access(io, &old, .{}));

    // A second process holds the same OS lock through a partial install, then
    // exits without cleaning it up. A newly launched owner must wait for it.
    var pointer: [128]u8 = undefined;
    const active = Coordinator.generation(try c.root.readFile(io, "current", &pointer)).?;
    const exe = try std.fs.path.join(a, &.{ c.root_path, &active, c.spec.executable });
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
    var child = try std.process.spawn(io, .{ .argv = &.{ exe, "-I", "-c", hold_lock }, .cwd = .{ .path = c.root_path }, .stdin = .pipe, .stdout = .pipe, .stderr = .inherit });
    defer child.kill(io);
    var child_buffer: [32]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &child_buffer);
    try std.testing.expectEqual(@as(u8, 'R'), try reader.interface.takeByte());
    var observer = try Coordinator.init(a, io, path, input_lock, download.transport(), null);
    defer observer.deinit();
    observer.start();
    try std.testing.expectEqual(model.Phase.verifying, observer.snapshot().phase);
    try observer.root.access(io, "staging/pending", .{});
    try child.stdin.?.writeStreamingAll(io, "x");
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 17 }, try child.wait(io));
    try awaitTest(&observer);
    try std.testing.expectEqual(model.Phase.ready, observer.snapshot().phase);
    try std.testing.expectError(error.FileNotFound, observer.root.access(io, "staging", .{}));
}
