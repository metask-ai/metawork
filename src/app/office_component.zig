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
    unchecked: ?Gen = null,
    verified: ?Gen = null,
    task_view_changed: std.atomic.Value(bool) = .init(false),
    wake_context: ?*anyopaque = null,
    wake_fn: ?*const fn (?*anyopaque) bool = null,
    tickets: std.AutoHashMapUnmanaged(u64, model.Ticket) = .empty,
    observe_owner: bool = false,
    started: ?Io.Timestamp = null,

    pub fn init(a: Allocator, io: Io, data_dir: []const u8, input_lock: []const u8, transport: http.Transport, sink: ?log.Sink) !Coordinator {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const spec = try model.Spec.selected(arena.allocator(), input_lock);
        const path = try std.fs.path.join(arena.allocator(), &.{ data_dir, "components", "office-python" });
        const root = try Dir.cwd().createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true, .follow_symlinks = false } });
        errdefer root.close(io);
        var self = Coordinator{ .arena = arena, .io = io, .root = root, .root_path = path, .spec = spec, .transport = transport, .log_sink = sink, .cancellation = .{ .io = io }, .view = .{ .version = spec.version, .python = spec.python, .bytes = spec.bytes, .installedBytes = spec.installedBytes } };
        if (try self.tryInstallLock()) |lock| {
            defer lock.close(io);
            try self.recover(true);
        } else {
            self.observe_owner = true;
            self.view.phase = .verifying;
        }
        return self;
    }

    pub fn deinit(self: *Coordinator) void {
        self.cancellation.cancel();
        if (self.thread) |t| t.join();
        self.tickets.deinit(self.arena.child_allocator);
        self.root.close(self.io);
        self.arena.deinit();
    }

    pub fn snapshot(self: *Coordinator) model.Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.unchecked != null or self.observe_owner) {
            self.unchecked = null;
            const deferred_startup = self.observe_owner;
            self.observe_owner = false;
            self.thread = std.Thread.spawn(.{}, checkInstalled, .{ self, deferred_startup }) catch null;
            if (self.thread == null) self.transition(.failed, .storage);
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
        return self.requestLocked(revision, action);
    }

    fn requestLocked(self: *Coordinator, revision: u32, action: model.Action) bool {
        if (revision != self.view.revision or !self.view.allows(action)) return false;
        if (self.log_sink) |sink| sink.record(.info, .@"component.requested", .{
            .component = log.literal("office-python"),
            .target = log.literal(model.target),
            .version = log.Version.init(self.spec.version),
            .action = action,
        });
        if (action == .cancel) {
            self.cancellation.cancel();
            return true;
        }
        if (self.thread) |t| t.join(); // terminal state already published
        self.thread = null;
        self.received.store(0, .release);
        self.cancellation = .{ .io = self.io };
        self.started = Io.Timestamp.now(self.io, .awake);
        self.view.revision +%= 1;
        self.transition(.downloading, null);
        self.thread = std.Thread.spawn(.{}, worker, .{ self, action }) catch {
            self.transition(.failed, .storage);
            return false;
        };
        return true;
    }

    pub fn dependencies(self: *Coordinator, a: Allocator, task: u64, run_id: u64, interactive: bool) ![]u8 {
        _ = self.snapshot(); // starts only local startup verification
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const previous = self.tickets.get(task);
        if (previous) |ticket| if (ticket.run > run_id) return error.StaleRequest;
        const same = if (previous) |ticket| ticket.run == run_id else false;
        if (self.view.phase == .ready and !same) {
            const gen = self.verified orelse return error.Unavailable;
            const path = try std.fs.path.join(a, &.{ self.root_path, &gen, self.spec.executable });
            defer a.free(path);
            if (std.Io.Dir.cwd().access(self.io, path, .{})) |_| {
                if (self.tickets.remove(task)) self.taskViewChanged();
                return std.json.Stringify.valueAlloc(a, .{ .status = "ready", .version = self.spec.version, .python = path }, .{});
            } else |_| self.transition(.repair_required, .checksum);
        }
        if (!interactive) return std.json.Stringify.valueAlloc(a, .{ .status = "settings_required", .phase = self.view.phase }, .{});
        if (!same) {
            var random: [16]u8 = undefined;
            try self.io.randomSecure(&random);
            try self.tickets.put(self.arena.child_allocator, task, .{ .id = std.fmt.bytesToHex(random, .lower), .run = run_id });
            self.taskViewChanged();
        }
        const ticket = self.tickets.get(task).?;
        const status: []const u8 = switch (ticket.decision) {
            .declined => "declined",
            .consumed => "continued",
            .waiting => switch (self.view.phase) {
                .not_installed => "awaiting_confirmation",
                .ready => "awaiting_continue",
                else => @tagName(self.view.phase),
            },
        };
        return std.json.Stringify.valueAlloc(a, .{ .status = @as([]const u8, status), .requestId = @as([]const u8, &ticket.id), .reason = self.view.reason }, .{});
    }

    fn taskViewChanged(self: *Coordinator) void {
        self.task_view_changed.store(true, .release);
        if (self.wake_fn) |wake| _ = wake(self.wake_context);
    }

    pub fn host(self: *Coordinator) model.Host {
        return .{ .context = self, .describe_fn = Port.describe, .change_fn = Port.change, .card_fn = Port.card, .take_changed_fn = Port.takeChanged, .action_fn = Port.act, .restore_fn = Port.restore };
    }
    const Port = struct {
        fn coordinator(ctx: *anyopaque) *Coordinator {
            return @ptrCast(@alignCast(ctx));
        }
        fn describe(ctx: *anyopaque) model.Snapshot {
            return coordinator(ctx).snapshot();
        }
        fn change(ctx: *anyopaque, rev: u32, action: model.Action) bool {
            return coordinator(ctx).request(rev, action);
        }
        fn takeChanged(ctx: *anyopaque) bool {
            return coordinator(ctx).task_view_changed.swap(false, .acq_rel);
        }
        fn card(ctx: *anyopaque, task: u64) ?model.TaskCard {
            return coordinator(ctx).taskCard(task);
        }
        fn act(ctx: *anyopaque, task: u64, id: []const u8, rev: u32, action: model.TaskAction) bool {
            return coordinator(ctx).taskAction(task, id, rev, action);
        }
        fn restore(ctx: *anyopaque, task: u64, id: []const u8) void {
            coordinator(ctx).restoreContinuation(task, id);
        }
    };

    // Requests only belong to live Task records. The main thread owns this
    // lookup and never waits for an installation to perform housekeeping.
    pub fn discardDeletedTasks(self: *Coordinator, tasks: anytype) void {
        if (!self.mutex.tryLock()) return;
        defer self.mutex.unlock(self.io);
        var keys = self.tickets.keyIterator();
        while (keys.next()) |key| if (!tasks.taskExists(key.*)) {
            _ = self.tickets.remove(key.*);
        };
    }

    pub fn taskCard(self: *Coordinator, task: u64) ?model.TaskCard {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const ticket = self.tickets.get(task) orelse return null;
        if (ticket.decision != .waiting) return null;
        var view = self.view;
        view.received = self.received.load(.acquire);
        return .{ .run = ticket.run, .ticket = ticket.id, .component = view };
    }

    pub fn taskAction(self: *Coordinator, task: u64, id: []const u8, revision: u32, action: model.TaskAction) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const ticket = self.tickets.getPtr(task) orelse return false;
        if (revision != self.view.revision or ticket.decision != .waiting or !std.mem.eql(u8, id, &ticket.id)) return false;
        switch (action) {
            .install => return self.requestLocked(revision, .install),
            .repair => return self.requestLocked(revision, .repair),
            .cancel => return self.requestLocked(revision, .cancel),
            .decline => {
                if (self.view.busy()) return false;
                ticket.decision = .declined;
            },
            .@"continue" => {
                if (self.view.phase != .ready) return false;
                ticket.decision = .consumed;
            },
        }
        self.taskViewChanged();
        return true;
    }

    pub fn restoreContinuation(self: *Coordinator, task: u64, id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const ticket = self.tickets.getPtr(task) orelse return;
        if (std.mem.eql(u8, id, &ticket.id) and ticket.decision == .consumed) {
            ticket.decision = .waiting;
            self.taskViewChanged();
        }
    }

    fn markVerified(self: *Coordinator, gen: Gen) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.checkCancel();
        self.verified = gen;
        self.transition(.ready, null);
    }

    fn transition(self: *Coordinator, phase: model.Phase, reason: ?model.Failure) void {
        self.view.phase = phase;
        self.view.reason = reason;
        if (self.tickets.count() != 0) self.taskViewChanged();
        if (self.log_sink) |sink| sink.record(if (reason != null) .warn else .info, .@"component.state_changed", .{
            .component = log.literal("office-python"),
            .target = log.literal(model.target),
            .version = log.Version.init(self.spec.version),
            .stage = phase,
            .elapsed_ms = if (self.started) |start| start.durationTo(.now(self.io, .awake)).toMilliseconds() else @as(i64, 0),
            .origin = if (reason) |why| @as(log.Origin, switch (why) {
                .network, .archive => .external_service,
                .checksum => if (phase == .repair_required) .environment else .external_service,
                .no_space, .storage, .imports, .signature => .environment,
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
        if (self.cancellation.state.load(.acquire) != 0) return error.Cancelled;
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
    fn worker(self: *Coordinator, action: model.Action) void {
        self.install(action) catch |err| {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.cancellation.state.load(.acquire) != 0 or err == error.Cancelled) {
                self.transition(.cancelled, null);
            } else self.transition(.failed, switch (err) {
                error.Network, error.Timeout => .network,
                error.Checksum => .checksum,
                error.BadArchive => .archive,
                error.NoSpaceLeft, error.DiskQuota => .no_space,
                error.ImportFailed => .imports,
                error.Signature => .signature,
                else => .storage,
            });
        };
    }

    const prefix = "generation-";
    const Gen = [prefix.len + 32]u8;
    fn generation(raw: []const u8) ?Gen {
        if (raw.len != @sizeOf(Gen) or !std.mem.startsWith(u8, raw, prefix)) return null;
        var bytes: [16]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, raw[prefix.len..]) catch return null;
        return raw[0..@sizeOf(Gen)].*;
    }
    fn validMarker(raw: []const u8) bool {
        var hash: [32]u8 = undefined;
        if (raw.len != 64) return false;
        _ = std.fmt.hexToBytes(&hash, raw) catch return false;
        return true;
    }
    fn recover(self: *Coordinator, startup: bool) !void {
        var buf: [128]u8 = undefined;
        if (startup) self.root.deleteTree(self.io, "staging") catch {};
        var active: ?Gen = if (self.root.readFile(self.io, "current", &buf)) |data| generation(data) orelse {
            self.transition(.repair_required, .storage);
            return; // Preserve generations until a repaired pointer is published.
        } else |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (active) |gen| {
            if (self.root.openDir(self.io, &gen, .{ .follow_symlinks = false })) |d| {
                defer d.close(self.io);
                var sha: [128]u8 = undefined;
                const marker = d.readFile(self.io, "owner.sha256", &sha) catch "";
                if (std.mem.eql(u8, marker, self.spec.sha256)) {
                    self.unchecked = gen;
                    self.view.phase = .verifying;
                } else if (validMarker(marker)) {
                    try self.root.deleteFile(self.io, "current");
                    active = null;
                } else self.transition(.repair_required, .storage);
            } else |_| self.transition(.repair_required, .storage);
        }
        if (!startup) return;
        var it = self.root.iterate();
        while (try it.next(self.io)) |entry| {
            const gen = generation(entry.name) orelse continue;
            if (entry.kind != .directory or (active != null and std.mem.eql(u8, &gen, &active.?))) continue;
            var d = self.root.openDir(self.io, &gen, .{ .follow_symlinks = false }) catch continue;
            var mark: [80]u8 = undefined;
            const owned = if (d.readFile(self.io, "owner.sha256", &mark)) |m| validMarker(m) else |_| false;
            defer d.close(self.io);
            if (!owned) continue;
            // Keep any explicit lease through retirement. Ordinary Shell jobs
            // launch the interpreter directly and are identified by its OS image.
            const lease = d.openFile(self.io, "in-use", .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => continue,
            };
            defer if (lease) |file| file.close(self.io);
            if (self.interpreterIdle(d)) {
                self.root.deleteTree(self.io, &gen) catch continue;
                if (self.log_sink) |s| s.record(.info, .@"component.retired", .{ .component = log.literal("office-python"), .target = log.literal(model.target) });
            }
        }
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

    fn checkInstalled(self: *Coordinator, deferred_startup: bool) void {
        self.inspectInstalled(deferred_startup) catch |err| {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (err == error.Cancelled) self.transition(.cancelled, null) else self.transition(.repair_required, .checksum);
        };
    }

    fn inspectInstalled(self: *Coordinator, deferred_startup: bool) !void {
        const lock = try self.acquireInstallLock();
        defer lock.close(self.io);
        self.mutex.lockUncancelable(self.io);
        self.view.phase = .not_installed;
        self.recover(deferred_startup) catch {
            self.transition(.repair_required, .storage);
            self.mutex.unlock(self.io);
            return;
        };
        const current = self.unchecked;
        self.unchecked = null;
        self.mutex.unlock(self.io);
        const gen = current orelse return;
        try self.verifyGeneration(&gen);
        try self.markVerified(gen);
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
            const expected = entries.object.get(path) orelse return error.Checksum;
            if (expected != .string) return error.BadArchive;
            const file = try entry.dir.openFile(self.io, entry.basename, .{ .follow_symlinks = false });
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
        if (!try self.run(&.{ exe, "-I", "-B", "-c", "import docx, pptx, openpyxl, lxml.etree, PIL._imaging" })) return error.ImportFailed;
    }
    fn run(self: *Coordinator, argv: []const []const u8) !bool {
        const a = self.arena.child_allocator;
        const r = try std.process.run(a, self.io, .{
            .argv = argv,
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(8192),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        });
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        return r.term == .exited and r.term.exited == 0;
    }

    fn install(self: *Coordinator, action: model.Action) !void {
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
                        try self.markVerified(gen);
                        return;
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
            self.fetch(input, input.mirror, file, completed) catch |err| switch (err) {
                error.Network, error.Checksum => {
                    try self.checkCancel();
                    try file.setLength(self.io, 0);
                    self.received.store(completed, .release);
                    try self.fetch(input, input.upstream, file, completed);
                },
                else => return err,
            };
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
        if (!try self.run(argv.items)) return error.BadArchive;
        try self.stage(.verifying);
        try self.verifyGeneration("staging/payload");
        try self.checkCancel();
        try self.probe("staging/payload");
        try payload.writeFile(self.io, .{ .sub_path = "owner.sha256", .data = self.spec.sha256 });
        var nonce: [16]u8 = undefined;
        self.io.random(&nonce);
        var gen: Gen = undefined;
        @memcpy(gen[0..prefix.len], prefix);
        gen[prefix.len..].* = std.fmt.bytesToHex(nonce, .lower);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.checkCancel();
        try dir.rename("payload", self.root, &gen, self.io);
        errdefer self.root.deleteTree(self.io, &gen) catch {};
        var pointer = try self.root.createFileAtomic(self.io, "current", .{ .replace = true });
        defer pointer.deinit(self.io);
        try pointer.file.writeStreamingAll(self.io, &gen);
        try pointer.file.sync(self.io);
        try pointer.replace(self.io);
        self.verified = gen;
        self.transition(.ready, null);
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
        const total = self.completed + self.count;
        const previous = self.owner.received.swap(total, .acq_rel);
        if (previous >> 20 != total >> 20) {
            self.owner.mutex.lockUncancelable(self.owner.io);
            defer self.owner.mutex.unlock(self.owner.io);
            if (self.owner.tickets.count() != 0) self.owner.taskViewChanged();
        }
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
    calls: std.atomic.Value(usize) = .init(0),

    pub fn transport(self: *TestDownload) http.Transport {
        return .{ .context = self, .download_fn = download, .perform_fn = unused };
    }
    fn unused(_: *anyopaque, _: http.Request, _: []u8, _: *http.Cancellation, _: *?updates.CheckDiagnostic) http.Error!http.Response {
        return error.InvalidResponse;
    }
    fn download(ctx: *anyopaque, url: updates.Url, sink: *Io.Writer, cancel: *http.Cancellation) http.Error!u16 {
        const self: *TestDownload = @ptrCast(@alignCast(ctx));
        _ = self.calls.fetchAdd(1, .release);
        if (self.pause) {
            while (cancel.state.load(.acquire) == 0) Io.sleep(cancel.io, .fromMilliseconds(1), .awake) catch return error.Cancelled;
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
        const file = dir.openFile(cancel.io, std.fs.path.basename(url.slice()), .{}) catch return error.Network;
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

test "Office component task requests fence superseded runs, other tasks and declined downloads" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(path);
    var local: TestDownload = .{};
    var c = try Coordinator.init(a, std.testing.io, path, @embedFile("office_input_lock"), local.transport(), null);
    defer c.deinit();

    const background = try c.dependencies(a, 1, 1, false);
    defer a.free(background);
    try std.testing.expect(std.mem.indexOf(u8, background, "settings_required") != null);
    try std.testing.expect(c.taskCard(1) == null);
    a.free(try c.dependencies(a, 1, 2, true));
    const old = c.taskCard(1).?;
    a.free(try c.dependencies(a, 1, 3, true));
    const current = c.taskCard(1).?;
    try std.testing.expect(!c.taskAction(1, &old.ticket, old.component.revision, .install));
    try std.testing.expect(!c.taskAction(2, &current.ticket, current.component.revision, .install));
    try std.testing.expectError(error.StaleRequest, c.dependencies(a, 1, 2, true));
    try std.testing.expect(c.taskAction(1, &current.ticket, current.component.revision, .decline));
    try std.testing.expect(!c.taskAction(1, &current.ticket, current.component.revision, .install));
    const declined = try c.dependencies(a, 1, 3, true);
    defer a.free(declined);
    try std.testing.expect(std.mem.indexOf(u8, declined, "declined") != null);
    try std.testing.expectEqual(@as(usize, 0), local.calls.load(.acquire));
}

test "Office component Settings consent, cancellation, bad digest, storage failure and crash cleanup" {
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
    try std.testing.expectEqual(model.Phase.not_installed, c.snapshot().phase);
    try std.testing.expectEqual(0, download.calls.load(.acquire));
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
        try std.testing.expect(c.request(c.snapshot().revision, .install));
        try std.testing.expect(other.request(other.snapshot().revision, .install));
        try awaitTest(&c);
        try awaitTest(&other);
        try std.testing.expectEqual(model.Phase.ready, c.snapshot().phase);
        try std.testing.expectEqual(model.Phase.ready, other.snapshot().phase);
        try std.testing.expectEqual(c.spec.inputs.len, download.calls.load(.acquire) + other_download.calls.load(.acquire));
        var buf: [128]u8 = undefined;
        old = Coordinator.generation(try c.root.readFile(io, "current", &buf)).?;
        const name = try std.fs.path.join(a, &.{ &old, c.spec.executable });
        defer a.free(name);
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
        try held.root.access(io, &old, .{});
    }
    var c = try Coordinator.init(a, io, path, input_lock, download.transport(), null);
    defer c.deinit();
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
    var child = try std.process.spawn(io, .{ .argv = &.{ exe, "-I", "-B", "-c", hold_lock }, .cwd = .{ .path = c.root_path }, .stdin = .pipe, .stdout = .pipe, .stderr = .inherit });
    defer child.kill(io);
    var child_buffer: [32]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &child_buffer);
    try std.testing.expectEqual(@as(u8, 'R'), try reader.interface.takeByte());
    var observer = try Coordinator.init(a, io, path, input_lock, download.transport(), null);
    defer observer.deinit();
    try std.testing.expectEqual(model.Phase.verifying, observer.snapshot().phase);
    try observer.root.access(io, "staging/pending", .{});
    try child.stdin.?.writeStreamingAll(io, "x");
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 17 }, try child.wait(io));
    try awaitTest(&observer);
    try std.testing.expectEqual(model.Phase.ready, observer.snapshot().phase);
    try std.testing.expectError(error.FileNotFound, observer.root.access(io, "staging", .{}));
}
