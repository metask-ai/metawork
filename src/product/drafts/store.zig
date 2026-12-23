//! The drafts of one history store, in `<data>/drafts/<store>/`: one file
//! per slot, written through the Foundation fs port (docs/filesystem.md).
//! A file that cannot be decoded is set aside under a unique name and its
//! slot reads as empty; other store directories are never read or deleted.
//!
//! One thread uses a Store at a time: Application runs every call on the
//! drafts I/O thread, so the main thread never waits on the disk.

const std = @import("std");
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");
const format = @import("format.zig");

const prefix = fs.Prefix.init("drafts");
const quarantine_suffix = ".quarantine";

pub const Slot = format.Slot;
pub const Value = format.Value;

pub const WriteOutcome = enum { saved, too_large, quota_exceeded, unavailable, failed };
pub const RemoveOutcome = enum { removed, unavailable, failed };

/// What the store holds, for the Renderer's first look on a connection.
pub const Listing = struct {
    arena: std.heap.ArenaAllocator,
    tasks: []u64,
    projects: []format.NewKey,
    handoffs: []Handoff,

    pub const Handoff = struct { operation: format.OperationId, record: format.HandoffRecord };

    pub fn deinit(self: *Listing) void {
        self.arena.deinit();
    }
};

pub const Read = union(enum) {
    missing,
    unavailable,
    /// Points into the caller's arena.
    value: Value,
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    files: fs.Files,
    log_sink: ?log.Sink,
    identity: format.StoreIdentity,
    /// `<data>/drafts/<store>`; null while the store is unavailable.
    dir: ?std.Io.Dir = null,
    /// Every slot file and its size in bytes, by file name.
    sizes: std.StringHashMapUnmanaged(u64) = .empty,
    total_bytes: u64 = 0,
    handoffs: usize = 0,

    /// Opens or creates the store directory of `identity` in `directory`,
    /// where drafts are kept, and takes stock of its files. Closes
    /// `directory`; an error is why it could not be opened. Never fails: an unusable directory is
    /// reported and the store stays unavailable.
    pub fn open(
        allocator: std.mem.Allocator,
        io: std.Io,
        files: fs.Files,
        directory: anyerror!std.Io.Dir,
        identity: format.StoreIdentity,
        log_sink: ?log.Sink,
    ) Store {
        var store: Store = .{ .allocator = allocator, .io = io, .files = files, .log_sink = log_sink, .identity = identity };
        store.load(directory) catch |err| {
            store.close();
            log.storageOpenFailed(log_sink, .drafts, err);
        };
        return store;
    }

    pub fn deinit(self: *Store) void {
        self.close();
        self.* = undefined;
    }

    fn close(self: *Store) void {
        if (self.dir) |dir| dir.close(self.io);
        self.dir = null;
        var it = self.sizes.keyIterator();
        while (it.next()) |name| self.allocator.free(name.*);
        self.sizes.deinit(self.allocator);
        self.sizes = .empty;
        self.total_bytes = 0;
        self.handoffs = 0;
    }

    pub fn available(self: *const Store) bool {
        return self.dir != null;
    }

    fn load(self: *Store, directory: anyerror!std.Io.Dir) !void {
        const root = try directory;
        defer root.close(self.io);
        const created = try self.files.ensureDir(self.io, root, &self.identity, null);
        created.close(self.io);
        self.dir = try self.files.openDir(self.io, root, &self.identity, .{ .iterate = true }, null);
        const dir = self.dir.?;
        _ = self.files.sweep(self.io, dir, prefix);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            const slot = Slot.parseFileName(entry.name) orelse continue;
            const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch continue;
            try self.track(entry.name, stat.size);
            if (slot == .handoff) self.handoffs += 1;
        }
    }

    fn track(self: *Store, name: []const u8, bytes: u64) !void {
        const entry = try self.sizes.getOrPut(self.allocator, name);
        if (entry.found_existing) {
            self.total_bytes -= entry.value_ptr.*;
        } else {
            entry.key_ptr.* = self.allocator.dupe(u8, name) catch |err| {
                self.sizes.removeByPtr(entry.key_ptr);
                return err;
            };
        }
        entry.value_ptr.* = bytes;
        self.total_bytes += bytes;
    }

    fn untrack(self: *Store, name: []const u8) void {
        const entry = self.sizes.fetchRemove(name) orelse return;
        self.total_bytes -= entry.value;
        if (Slot.parseFileName(entry.key).? == .handoff) self.handoffs -= 1;
        self.allocator.free(entry.key);
    }

    pub fn contains(self: *const Store, slot: Slot) bool {
        var buffer: [Slot.max_name_bytes]u8 = undefined;
        return self.sizes.contains(slot.fileName(&buffer));
    }

    /// Everything the store holds: the slots by kind, and every handoff
    /// record decoded. A record that cannot be decoded is set aside.
    pub fn list(self: *Store) !Listing {
        var listing: Listing = .{ .arena = .init(self.allocator), .tasks = &.{}, .projects = &.{}, .handoffs = &.{} };
        errdefer listing.deinit();
        const arena = listing.arena.allocator();
        var tasks: std.ArrayList(u64) = .empty;
        var projects: std.ArrayList(format.NewKey) = .empty;
        var handoffs: std.ArrayList(Listing.Handoff) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        var it = self.sizes.keyIterator();
        while (it.next()) |name| try names.append(arena, try arena.dupe(u8, name.*));
        std.mem.sort([]const u8, names.items, {}, lessThan);
        for (names.items) |name| switch (Slot.parseFileName(name).?) {
            .task => |id| try tasks.append(arena, id),
            .new => |key| switch (key) {
                // A handoff's slot is reached through its record.
                .handoff => {},
                else => try projects.append(arena, key),
            },
            .handoff => |operation| switch (self.read(arena, .{ .handoff = operation })) {
                .value => |value| try handoffs.append(arena, .{ .operation = operation, .record = value.handoff }),
                .missing, .unavailable => {},
            },
        };
        listing.tasks = tasks.items;
        listing.projects = projects.items;
        listing.handoffs = handoffs.items;
        return listing;
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.order(u8, a, b) == .lt;
    }

    /// Reads one slot. A file that cannot be decoded is set aside and the
    /// slot reads as missing; a read failure leaves the file alone.
    pub fn read(self: *Store, arena: std.mem.Allocator, slot: Slot) Read {
        const dir = self.dir orelse return .unavailable;
        var buffer: [Slot.max_name_bytes]u8 = undefined;
        const name = slot.fileName(&buffer);
        if (!self.sizes.contains(name)) return .missing;
        const file = self.files.openFile(self.io, dir, name, .{}, null) catch |err| switch (err) {
            error.NotFound => {
                self.untrack(name);
                return .missing;
            },
            else => return .unavailable,
        };
        const bytes = blk: {
            defer file.close(self.io);
            const limit = format.max_file_bytes + 1;
            const bytes = arena.alloc(u8, limit) catch return .unavailable;
            const count = file.readPositionalAll(self.io, bytes, 0) catch return .unavailable;
            break :blk bytes[0..count];
        };
        const value = format.decodeFile(arena, slot, bytes) catch |err| switch (err) {
            error.OutOfMemory => return .unavailable,
            error.InvalidDraft => {
                self.quarantine(name, err);
                return .missing;
            },
        };
        return .{ .value = value };
    }

    /// Replaces one slot's file with `bytes`, an encoding of a validated
    /// value. Refuses what would pass the store's limits.
    pub fn write(self: *Store, slot: Slot, bytes: []const u8) WriteOutcome {
        const dir = self.dir orelse return .unavailable;
        if (bytes.len > format.max_file_bytes or (slot == .handoff and bytes.len > format.max_handoff_bytes)) return .too_large;
        var buffer: [Slot.max_name_bytes]u8 = undefined;
        const name = slot.fileName(&buffer);
        const previous = self.sizes.get(name);
        if (previous == null) {
            if (self.sizes.count() >= format.max_slots) return .quota_exceeded;
            if (slot == .handoff and self.handoffs >= format.max_handoffs) return .quota_exceeded;
        }
        if (self.total_bytes - (previous orelse 0) + bytes.len > format.max_store_bytes) return .quota_exceeded;
        // Room for the entry first, so a recorded file is always tracked.
        const owned: ?[]u8 = if (previous == null) self.allocator.dupe(u8, name) catch return .failed else null;
        self.sizes.ensureUnusedCapacity(self.allocator, 1) catch {
            if (owned) |key| self.allocator.free(key);
            return .failed;
        };
        self.files.replace(self.io, dir, name, prefix, bytes, null) catch {
            if (owned) |key| self.allocator.free(key);
            return .failed;
        };
        if (owned) |key| {
            self.sizes.putAssumeCapacityNoClobber(key, bytes.len);
            if (slot == .handoff) self.handoffs += 1;
        } else self.sizes.getPtr(name).?.* = bytes.len;
        self.total_bytes = self.total_bytes - (previous orelse 0) + bytes.len;
        return .saved;
    }

    pub fn remove(self: *Store, slot: Slot) RemoveOutcome {
        const dir = self.dir orelse return .unavailable;
        var buffer: [Slot.max_name_bytes]u8 = undefined;
        const name = slot.fileName(&buffer);
        if (!self.sizes.contains(name)) return .removed;
        self.files.remove(self.io, dir, name, null) catch |err| switch (err) {
            error.NotFound => {},
            else => return .failed,
        };
        self.untrack(name);
        return .removed;
    }

    /// What the history knows, for removing drafts nothing can reach.
    pub const Live = struct {
        /// Every Task of the history, ascending.
        tasks: []const u64,
        /// Every Workspace in the registry, ascending.
        workspaces: []const u64,

        /// Whether `slot` belongs to a Task or Workspace that is gone.
        fn lost(self: Live, slot: Slot) bool {
            return switch (slot) {
                .task => |id| std.sort.binarySearch(u64, self.tasks, id, order) == null,
                .new => |key| key == .workspace and std.sort.binarySearch(u64, self.workspaces, key.workspace, order) == null,
                .handoff => false,
            };
        }

        fn order(key: u64, item: u64) std.math.Order {
            return std.math.order(key, item);
        }
    };

    /// Removes the drafts of Tasks and Workspaces the history no longer
    /// has, with the copies set aside from them, and handoff slots left
    /// without their record. The caller asks only while the history was read
    /// completely.
    pub fn prune(self: *Store, live: Live) usize {
        if (self.dir == null) return 0;
        var doomed: std.ArrayList(Slot) = .empty;
        defer doomed.deinit(self.allocator);
        var it = self.sizes.keyIterator();
        while (it.next()) |name| {
            const slot = Slot.parseFileName(name.*).?;
            const orphan = switch (slot) {
                .new => |key| switch (key) {
                    .handoff => |operation| !self.contains(.{ .handoff = operation }),
                    else => live.lost(slot),
                },
                else => live.lost(slot),
            };
            if (orphan) doomed.append(self.allocator, slot) catch break;
        }
        var removed: usize = 0;
        for (doomed.items) |slot| {
            if (self.remove(slot) == .removed) removed += 1;
        }
        self.pruneCopies(live) catch {};
        return removed;
    }

    /// Best effort: a copy that stays is looked at again at the next start.
    fn pruneCopies(self: *Store, live: Live) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var doomed: std.ArrayList([]const u8) = .empty;
        {
            const listing = try self.dir.?.openDir(self.io, ".", .{ .iterate = true, .follow_symlinks = false });
            defer listing.close(self.io);
            var it = listing.iterate();
            while (try it.next(self.io)) |entry| {
                const slot = copiedSlot(entry.name) orelse continue;
                if (entry.kind == .file and live.lost(slot)) try doomed.append(arena, try arena.dupe(u8, entry.name));
            }
        }
        for (doomed.items) |name| self.files.remove(self.io, self.dir.?, name, null) catch {};
    }

    /// The slot whose file `quarantine` gave this name, or null.
    fn copiedSlot(name: []const u8) ?Slot {
        const tail = 1 + 16 + quarantine_suffix.len;
        if (name.len <= 1 + tail or name[0] != '.' or !std.mem.endsWith(u8, name, quarantine_suffix)) return null;
        var storage: [Slot.max_name_bytes]u8 = undefined;
        return Slot.parseFileName(std.fmt.bufPrint(&storage, "{s}.json", .{name[1 .. name.len - tail]}) catch return null);
    }

    /// Moves an undecodable file to `.<name>.<hex>.quarantine`, where no
    /// later read finds it and only `prune` deletes it.
    fn quarantine(self: *Store, name: []const u8, reason: anyerror) void {
        const dir = self.dir orelse return;
        var random: [8]u8 = undefined;
        std.Io.randomSecure(self.io, &random) catch return;
        var storage: [1 + Slot.max_name_bytes + 1 + 16 + quarantine_suffix.len]u8 = undefined;
        const stem = name[0 .. name.len - ".json".len];
        const target = std.fmt.bufPrint(&storage, ".{s}.{s}" ++ quarantine_suffix, .{ stem, std.fmt.bytesToHex(random, .lower) }) catch unreachable;
        self.files.move(self.io, dir, name, dir, target, .exclusive, null) catch |err| {
            if (self.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{ .store = log.Store.drafts, .stage = .move, .reason = err, .origin = log.Origin.unknown });
            return;
        };
        self.untrack(name);
        if (self.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{ .store = log.Store.drafts, .stage = .decode, .reason = reason, .origin = log.Origin.unknown });
    }
};
