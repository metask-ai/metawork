//! The memory store in `<data>/memory/`: the global notes in `global/`, and
//! each project's notes in `projects/<project key>/` with its `scope.json`;
//! and the switch, in a configuration file of its own. Every file goes
//! through the Foundation fs port (docs/filesystem.md).
//!
//! The store is the only writer. Its owner calls it from one thread, so
//! writes happen one at a time in the order they arrive. A note's file is
//! the truth: a save, update or delete has happened once the file has; the
//! `MEMORY.md` beside it is derived, rebuilt after each write and at open,
//! and a failure to write it never fails the note.
//!
//! A file that cannot be decoded, or that holds a credential, is not a note:
//! it stays on disk untouched, out of the index, and can only be deleted.

const std = @import("std");
const config_file = @import("config_file");
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");
const format = @import("format.zig");

const global_name = "global";
const projects_name = "projects";
const prefix = fs.Prefix.init("memory");

pub const Files = fs.Files;
/// The most of an existing index read to compare it with what it should be.
const max_index_bytes = 128 * 1024;

/// Whether some text holds a credential the Host keeps. Such a note is never
/// written, indexed or shown.
pub const CredentialCheck = struct {
    context: *anyopaque,
    contains_fn: *const fn (*anyopaque, []const u8) bool,

    pub fn contains(self: CredentialCheck, text: []const u8) bool {
        return self.contains_fn(self.context, text);
    }
};

pub const Scope = union(enum) {
    global,
    project: format.ProjectKey,

    pub fn eql(self: Scope, other: Scope) bool {
        return switch (self) {
            .global => other == .global,
            .project => |key| other == .project and key.eql(other.project),
        };
    }
};

/// Where a new note goes: the global scope, or a project's, with what its
/// `scope.json` should say.
pub const Target = union(enum) {
    global,
    project: struct { key: format.ProjectKey, root: []const u8, name: []const u8 },

    fn scope(self: Target) Scope {
        return switch (self) {
            .global => .global,
            .project => |project| .{ .project = project.key },
        };
    }
};

/// Why a file in a scope is not a note.
pub const Unreadable = enum { invalid_name, invalid_format, too_large, read_failed };

pub const SettingsState = enum {
    /// The file holds the user's choice.
    saved,
    /// No choice was made: the product default applies.
    default,
    /// The file is there but cannot be read; the product default applies
    /// and no choice is saved until the next start reads it again.
    unreadable,
};

/// On when the user made no readable choice (docs/product-architecture.md §4.8).
pub const default_enabled = true;

pub const SaveOutcome = union(enum) {
    saved: format.Version,
    invalid_id: format.IdDefect,
    invalid_fields: format.FieldDefect,
    contains_credential,
    scope_full,
    exists,
    unavailable,
    failed,
    outcome_unknown,
};

pub const UpdateOutcome = union(enum) {
    saved: format.Version,
    missing,
    /// The note changed since the caller read it.
    conflict: format.Version,
    /// The file is not a note; it can only be deleted.
    not_editable,
    invalid_fields: format.FieldDefect,
    contains_credential,
    unavailable,
    failed,
    outcome_unknown,
};

pub const DeleteOutcome = union(enum) {
    deleted,
    missing,
    conflict: format.Version,
    unavailable,
    failed,
    outcome_unknown,
};

pub const SettingsOutcome = enum { saved, unavailable, failed };

pub const View = union(enum) {
    ready: struct { note: format.Note, version: format.Version },
    missing,
    contains_credential,
    unreadable: Unreadable,
    unavailable,
};

/// Every scope and every file in it. Points into the caller's arena.
pub const Listing = struct {
    enabled: bool,
    settings: SettingsState,
    scopes: []const ScopeListing,
};

pub const ScopeListing = struct {
    scope: Scope,
    /// From a project's `scope.json`; null for the global scope or when the
    /// file is missing or unreadable.
    root: ?[]const u8,
    name: ?[]const u8,
    entries: []const EntryListing,
};

pub const EntryListing = struct {
    file: []const u8,
    version: format.Version,
    state: union(enum) {
        ready: struct { id: []const u8, type: format.Type, description: []const u8, updated: format.Timestamp },
        contains_credential,
        unreadable: Unreadable,
    },
};

const Entry = struct {
    arena: std.heap.ArenaAllocator,
    file: []const u8,
    version: format.Version,
    content: union(enum) { note: format.Note, unreadable: Unreadable },

    fn deinit(self: *Entry) void {
        self.arena.deinit();
    }
};

const Info = struct { root: []u8, name: []u8 };

const ScopeState = struct {
    scope: Scope,
    dir: std.Io.Dir,
    info: ?Info = null,
    entries: std.ArrayList(Entry) = .empty,
    /// Advances with every change to the scope's notes.
    revision: u64 = 0,
    /// `MEMORY.md` was not written after the last change.
    index_stale: bool = false,

    fn find(self: *ScopeState, file: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.file, file)) return index;
        }
        return null;
    }

    /// Any entry whose name a filesystem that ignores case would treat as
    /// `file`.
    fn findFolded(self: *ScopeState, file: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, index| {
            if (std.ascii.eqlIgnoreCase(entry.file, file)) return index;
        }
        return null;
    }

    fn noteCount(self: *const ScopeState) usize {
        var count: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.content == .note) count += 1;
        }
        return count;
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    files: fs.Files,
    credentials: CredentialCheck,
    log_sink: ?log.Sink,
    /// The switch, or why it cannot be used in this launch.
    settings_file: anyerror!config_file.File,
    /// `<data>/memory`; null while the store is unavailable.
    root: ?std.Io.Dir = null,
    enabled: bool = default_enabled,
    settings: SettingsState = .default,
    global: ?ScopeState = null,
    projects: std.ArrayList(ScopeState) = .empty,

    /// Reads every scope in `directory`, the store's own, which it takes over
    /// and closes; or an error where that directory could not be opened. The
    /// store keeps the handle, so it is opened without the right to list: on
    /// Windows a kept handle that listed its directory stops later flushes.
    /// Never fails: an unusable directory is reported and the store stays
    /// unavailable.
    pub fn open(
        allocator: std.mem.Allocator,
        io: std.Io,
        files: fs.Files,
        directory: anyerror!std.Io.Dir,
        settings_file: anyerror!config_file.File,
        credentials: CredentialCheck,
        log_sink: ?log.Sink,
    ) Store {
        var store: Store = .{ .allocator = allocator, .io = io, .files = files, .credentials = credentials, .log_sink = log_sink, .settings_file = settings_file };
        store.load(directory) catch |err| {
            store.close();
            log.storageOpenFailed(log_sink, .memory, err);
        };
        return store;
    }

    pub fn deinit(self: *Store) void {
        self.close();
        self.* = undefined;
    }

    pub fn available(self: *const Store) bool {
        return self.root != null;
    }

    fn close(self: *Store) void {
        if (self.global) |*state| self.closeScope(state);
        self.global = null;
        for (self.projects.items) |*state| self.closeScope(state);
        self.projects.deinit(self.allocator);
        self.projects = .empty;
        if (self.root) |dir| dir.close(self.io);
        self.root = null;
    }

    fn closeScope(self: *Store, state: *ScopeState) void {
        for (state.entries.items) |*entry| entry.deinit();
        state.entries.deinit(self.allocator);
        if (state.info) |info| self.freeInfo(info);
        state.dir.close(self.io);
    }

    fn freeInfo(self: *Store, info: Info) void {
        self.allocator.free(info.root);
        self.allocator.free(info.name);
    }

    fn load(self: *Store, directory: anyerror!std.Io.Dir) !void {
        self.root = try directory;
        self.loadSettings();
        const global_dir = try self.openScopeDir(self.root.?, global_name, true, null);
        self.global = .{ .scope = .global, .dir = global_dir };
        try self.loadScope(&self.global.?, self.root.?, global_name);
        const projects = self.files.openDir(self.io, self.root.?, projects_name, .{ .iterate = true }, null) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        defer projects.close(self.io);
        var it = projects.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            const key = format.ProjectKey.parse(entry.name) orelse continue;
            const dir = try self.files.openDir(self.io, projects, entry.name, .{}, null);
            try self.projects.ensureUnusedCapacity(self.allocator, 1);
            self.projects.appendAssumeCapacity(.{ .scope = .{ .project = key }, .dir = dir });
            const state = &self.projects.items[self.projects.items.len - 1];
            state.info = self.readInfo(dir);
            try self.loadScope(state, projects, entry.name);
        }
    }

    /// The handle the store keeps on a directory cannot list it.
    fn openScopeDir(self: *Store, parent: std.Io.Dir, name: []const u8, create: bool, diagnostic: ?*fs.Diagnostic) !std.Io.Dir {
        if (create) {
            const created = try self.files.ensureDir(self.io, parent, name, diagnostic);
            created.close(self.io);
        }
        return self.files.openDir(self.io, parent, name, .{}, diagnostic);
    }

    fn loadSettings(self: *Store) void {
        self.settings = self.readSettings() catch |err| unreadable: {
            log.storageOpenFailed(self.log_sink, .memory, err);
            break :unreadable .unreadable;
        };
    }

    fn readSettings(self: *Store) !SettingsState {
        const file = try self.settings_file;
        const bytes = try file.load(self.allocator, format.max_settings_file_bytes) orelse return .default;
        defer self.allocator.free(bytes);
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const settings = format.decodeSettings(arena_state.allocator(), bytes) catch |err| {
            if (err == error.OutOfMemory) return err;
            try file.setAside(err);
            return .default;
        };
        self.enabled = settings.enabled;
        return .saved;
    }

    fn readInfo(self: *Store, dir: std.Io.Dir) ?Info {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const bytes = self.readSmall(arena, dir, format.scope_name, format.max_scope_file_bytes) catch return null;
        const info = format.decodeScopeInfo(arena, bytes) catch return null;
        const root = self.allocator.dupe(u8, info.root) catch return null;
        const name = self.allocator.dupe(u8, info.name) catch {
            self.allocator.free(root);
            return null;
        };
        return .{ .root = root, .name = name };
    }

    const ReadError = fs.Error || error{ TooLarge, OutOfMemory, ReadFailed };

    /// Reads a whole file of at most `limit` bytes into `arena`.
    fn readSmall(self: *Store, arena: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, limit: usize) ReadError![]u8 {
        const file = try self.files.openFile(self.io, dir, name, .{}, null);
        defer file.close(self.io);
        const buffer = try arena.alloc(u8, limit + 1);
        const count = file.readPositionalAll(self.io, buffer, 0) catch return error.ReadFailed;
        if (count > limit) return error.TooLarge;
        return buffer[0..count];
    }

    /// Reads the files of the scope `name` in `parent`. They are listed
    /// through a handle of their own, closed at once, never through the one
    /// the store keeps: on Windows a directory listed through a handle that
    /// stays open was seen to refuse, until that handle closed, every open
    /// that adds an entry or deletes, so the flush after each write failed
    /// with InUse (docs/filesystem.md §5).
    fn loadScope(self: *Store, state: *ScopeState, parent: std.Io.Dir, name: []const u8) !void {
        _ = self.files.sweep(self.io, state.dir, prefix);
        const listing = try self.files.openDir(self.io, parent, name, .{ .iterate = true }, null);
        defer listing.close(self.io);
        var it = listing.iterate();
        while (try it.next(self.io)) |item| {
            if (item.kind != .file) continue;
            if (item.name.len == 0 or item.name[0] == '.') continue;
            if (format.isIndexName(item.name)) continue;
            if (!std.mem.endsWith(u8, item.name, format.note_suffix)) continue;
            var entry = try self.readEntry(state.dir, item.name);
            errdefer entry.deinit();
            try state.entries.append(self.allocator, entry);
        }
        self.writeIndex(state);
    }

    /// The file `name` as an entry: a note, or why it is not one.
    fn readEntry(self: *Store, dir: std.Io.Dir, name: []const u8) std.mem.Allocator.Error!Entry {
        var entry: Entry = .{ .arena = .init(self.allocator), .file = undefined, .version = undefined, .content = undefined };
        errdefer entry.deinit();
        const arena = entry.arena.allocator();
        entry.file = try arena.dupe(u8, name);
        const bytes = self.readSmall(arena, dir, name, format.max_file_bytes) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            entry.version = format.Version.of("");
            entry.content = .{ .unreadable = if (err == error.TooLarge) .too_large else .read_failed };
            return entry;
        };
        entry.version = format.Version.of(bytes);
        if (format.idOfFile(entry.file) == null) {
            entry.content = .{ .unreadable = .invalid_name };
            return entry;
        }
        // The note's id points into its file name, which the entry owns.
        const note = format.decode(arena, entry.file, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidNote => {
                entry.content = .{ .unreadable = .invalid_format };
                return entry;
            },
        };
        entry.content = .{ .note = note };
        return entry;
    }

    /// Whether a note holds a credential: one the Host keeps, or a known
    /// secret shape. Asked again at every read, since the Host's credentials
    /// change.
    fn holdsCredential(self: *const Store, fields: format.Fields) bool {
        return self.credentials.contains(fields.description) or self.credentials.contains(fields.text) or
            format.looksLikeCredential(fields.description) or format.looksLikeCredential(fields.text);
    }

    /// The notes of a scope that may be shown and indexed, newest first.
    /// Owned by `allocator`.
    fn cleanNotes(self: *const Store, allocator: std.mem.Allocator, state: *const ScopeState) std.mem.Allocator.Error![]format.Note {
        var notes: std.ArrayList(format.Note) = .empty;
        errdefer notes.deinit(allocator);
        for (state.entries.items) |entry| switch (entry.content) {
            .note => |note| if (!self.holdsCredential(note.fields)) try notes.append(allocator, note),
            .unreadable => {},
        };
        std.mem.sort(format.Note, notes.items, {}, format.newestFirst);
        return notes.toOwnedSlice(allocator);
    }

    /// Writes `MEMORY.md` when it differs from what the notes say. A failure
    /// leaves the scope marked for the next write or open; the notes stand.
    fn writeIndex(self: *Store, state: *ScopeState) void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const expected = self.renderIndex(arena, state) catch {
            state.index_stale = true;
            return;
        };
        if (self.readSmall(arena, state.dir, format.index_name, max_index_bytes)) |current| {
            if (std.mem.eql(u8, current, expected)) {
                state.index_stale = false;
                return;
            }
        } else |_| {}
        var diagnostic: fs.Diagnostic = undefined;
        self.files.replace(self.io, state.dir, format.index_name, prefix, expected, &diagnostic) catch |err| {
            state.index_stale = true;
            self.recordFailure(.index, err, diagnostic);
            return;
        };
        state.index_stale = false;
    }

    fn renderIndex(self: *Store, arena: std.mem.Allocator, state: *const ScopeState) ![]u8 {
        const notes = try self.cleanNotes(arena, state);
        var out: std.Io.Writer.Allocating = .init(arena);
        format.writeIndex(&out.writer, notes) catch return error.OutOfMemory;
        return out.written();
    }

    fn scopeState(self: *Store, scope: Scope) ?*ScopeState {
        switch (scope) {
            .global => return if (self.global) |*state| state else null,
            .project => |key| {
                for (self.projects.items) |*state| {
                    if (state.scope.project.eql(key)) return state;
                }
                return null;
            },
        }
    }

    /// The scope's revision, which advances with every change to its notes.
    pub fn revision(self: *Store, scope: Scope) u64 {
        const state = self.scopeState(scope) orelse return 0;
        return state.revision;
    }

    /// A note the model may read: one that decodes and holds no credential.
    pub const CleanNote = struct { note: format.Note, version: format.Version };

    /// A scope's notes that may be shown and indexed, newest first, each
    /// with its version; none for a scope that has no directory yet. Points
    /// into the store: valid until its next change.
    pub fn cleanEntries(self: *Store, arena: std.mem.Allocator, scope: Scope) std.mem.Allocator.Error![]CleanNote {
        const state = self.scopeState(scope) orelse return &.{};
        const clean = try self.cleanNotes(arena, state);
        const out = try arena.alloc(CleanNote, clean.len);
        for (clean, out) |note, *slot| {
            var storage: [format.max_id_bytes + format.note_suffix.len]u8 = undefined;
            const index = state.find(format.fileName(note.id, &storage)).?;
            slot.* = .{ .note = note, .version = state.entries.items[index].version };
        }
        return out;
    }

    pub fn list(self: *Store, arena: std.mem.Allocator) std.mem.Allocator.Error!Listing {
        var scopes: std.ArrayList(ScopeListing) = .empty;
        if (self.global) |*state| try scopes.append(arena, try self.listScope(arena, state));
        const order = try arena.alloc(*ScopeState, self.projects.items.len);
        for (self.projects.items, order) |*state, *slot| slot.* = state;
        std.mem.sort(*ScopeState, order, {}, projectOrder);
        for (order) |state| try scopes.append(arena, try self.listScope(arena, state));
        return .{ .enabled = self.enabled, .settings = self.settings, .scopes = scopes.items };
    }

    fn projectOrder(_: void, a: *ScopeState, b: *ScopeState) bool {
        const a_name = if (a.info) |info| info.name else "";
        const b_name = if (b.info) |info| info.name else "";
        switch (std.mem.order(u8, a_name, b_name)) {
            .lt => return true,
            .gt => return false,
            .eq => return std.mem.order(u8, &a.scope.project.bytes, &b.scope.project.bytes) == .lt,
        }
    }

    fn listScope(self: *Store, arena: std.mem.Allocator, state: *ScopeState) std.mem.Allocator.Error!ScopeListing {
        var entries: std.ArrayList(EntryListing) = .empty;
        const notes = try self.cleanNotes(arena, state);
        for (notes) |note| {
            var storage: [format.max_id_bytes + format.note_suffix.len]u8 = undefined;
            const index = state.find(format.fileName(note.id, &storage)).?;
            try entries.append(arena, .{
                .file = state.entries.items[index].file,
                .version = state.entries.items[index].version,
                .state = .{ .ready = .{ .id = note.id, .type = note.fields.type, .description = note.fields.description, .updated = note.updated } },
            });
        }
        var rest: std.ArrayList(EntryListing) = .empty;
        for (state.entries.items) |entry| switch (entry.content) {
            .note => |note| if (self.holdsCredential(note.fields))
                try rest.append(arena, .{ .file = entry.file, .version = entry.version, .state = .contains_credential }),
            .unreadable => |reason| try rest.append(arena, .{ .file = entry.file, .version = entry.version, .state = .{ .unreadable = reason } }),
        };
        std.mem.sort(EntryListing, rest.items, {}, byFile);
        try entries.appendSlice(arena, rest.items);
        return .{
            .scope = state.scope,
            .root = if (state.info) |info| info.root else null,
            .name = if (state.info) |info| info.name else null,
            .entries = entries.items,
        };
    }

    fn byFile(_: void, a: EntryListing, b: EntryListing) bool {
        return std.mem.order(u8, a.file, b.file) == .lt;
    }

    /// One note's text. Its strings point into `arena`.
    pub fn view(self: *Store, arena: std.mem.Allocator, scope: Scope, file: []const u8) std.mem.Allocator.Error!View {
        if (self.root == null) return .unavailable;
        const state = self.scopeState(scope) orelse return .missing;
        const index = state.find(file) orelse return .missing;
        const entry = &state.entries.items[index];
        return switch (entry.content) {
            .unreadable => |reason| .{ .unreadable = reason },
            .note => |note| if (self.holdsCredential(note.fields)) .contains_credential else .{ .ready = .{
                .note = .{
                    .id = try arena.dupe(u8, note.id),
                    .fields = .{
                        .type = note.fields.type,
                        .description = try arena.dupe(u8, note.fields.description),
                        .text = try arena.dupe(u8, note.fields.text),
                    },
                    .updated = note.updated,
                },
                .version = entry.version,
            } },
        };
    }

    /// Records the user's choice. A write that failed, or that nobody can say
    /// happened, keeps the choice in effect until the next start, where the
    /// file decides again.
    pub fn setEnabled(self: *Store, enabled: bool) std.mem.Allocator.Error!SettingsOutcome {
        if (self.root == null or self.settings == .unreadable) return .unavailable;
        const file = self.settings_file catch return .unavailable;
        const bytes = try format.encodeSettings(self.allocator, enabled);
        defer self.allocator.free(bytes);
        var diagnostic: fs.Diagnostic = undefined;
        file.save(self.allocator, bytes, &diagnostic).check() catch |err| {
            self.recordFailure(.settings, err, diagnostic);
            return .failed;
        };
        self.enabled = enabled;
        self.settings = .saved;
        return .saved;
    }

    /// Creates a note. Never replaces a file that is already there, whatever
    /// the case of its name.
    pub fn save(self: *Store, target: Target, id: []const u8, fields: format.Fields, now: format.Timestamp) std.mem.Allocator.Error!SaveOutcome {
        if (self.root == null) return .unavailable;
        if (format.validateId(id)) |defect| return .{ .invalid_id = defect };
        if (format.validateFields(fields)) |defect| return .{ .invalid_fields = defect };
        if (self.holdsCredential(fields)) return .contains_credential;
        const state = (try self.targetState(target)) orelse return .failed;
        var storage: [format.max_id_bytes + format.note_suffix.len]u8 = undefined;
        const file = format.fileName(id, &storage);
        if (state.findFolded(file) != null) return .exists;
        if (state.noteCount() >= format.max_notes_per_scope) return .scope_full;
        const bytes = try format.encode(self.allocator, .{ .id = id, .fields = fields, .updated = now });
        defer self.allocator.free(bytes);
        try state.entries.ensureUnusedCapacity(self.allocator, 1);
        var diagnostic: fs.Diagnostic = undefined;
        self.files.create(self.io, state.dir, file, prefix, bytes, &diagnostic) catch |err| switch (err) {
            error.AlreadyExists => return .exists,
            error.OutcomeUnknown => {
                self.recordFailure(.save, err, diagnostic);
                try self.reread(state, file);
                return .outcome_unknown;
            },
            else => {
                self.recordFailure(.save, err, diagnostic);
                return .failed;
            },
        };
        const entry = try self.entryOf(file, bytes);
        state.entries.appendAssumeCapacity(entry);
        self.changed(state);
        return .{ .saved = entry.version };
    }

    /// Replaces a note the caller read at `expected`.
    pub fn update(self: *Store, scope: Scope, file: []const u8, expected: format.Version, fields: format.Fields, now: format.Timestamp) std.mem.Allocator.Error!UpdateOutcome {
        if (self.root == null) return .unavailable;
        const state = self.scopeState(scope) orelse return .missing;
        const index = state.find(file) orelse return .missing;
        const current = &state.entries.items[index];
        if (!current.version.eql(expected)) return .{ .conflict = current.version };
        const id = switch (current.content) {
            .note => |note| note.id,
            .unreadable => return .not_editable,
        };
        if (format.validateFields(fields)) |defect| return .{ .invalid_fields = defect };
        if (self.holdsCredential(fields)) return .contains_credential;
        const bytes = try format.encode(self.allocator, .{ .id = id, .fields = fields, .updated = now });
        defer self.allocator.free(bytes);
        var replacement = try self.entryOf(file, bytes);
        errdefer replacement.deinit();
        var diagnostic: fs.Diagnostic = undefined;
        self.files.replace(self.io, state.dir, file, prefix, bytes, &diagnostic) catch |err| switch (err) {
            error.OutcomeUnknown => {
                replacement.deinit();
                self.recordFailure(.update, err, diagnostic);
                try self.reread(state, file);
                return .outcome_unknown;
            },
            else => {
                replacement.deinit();
                self.recordFailure(.update, err, diagnostic);
                return .failed;
            },
        };
        current.deinit();
        current.* = replacement;
        self.changed(state);
        return .{ .saved = replacement.version };
    }

    /// Deletes the file of a note, or of a file that is not one, that the
    /// caller saw at `expected`.
    pub fn delete(self: *Store, scope: Scope, file: []const u8, expected: format.Version) std.mem.Allocator.Error!DeleteOutcome {
        if (self.root == null) return .unavailable;
        const state = self.scopeState(scope) orelse return .missing;
        const index = state.find(file) orelse return .missing;
        const current = state.entries.items[index];
        if (!current.version.eql(expected)) return .{ .conflict = current.version };
        var diagnostic: fs.Diagnostic = undefined;
        self.files.remove(self.io, state.dir, file, &diagnostic) catch |err| switch (err) {
            error.NotFound => {},
            error.OutcomeUnknown => {
                self.recordFailure(.delete, err, diagnostic);
                try self.reread(state, file);
                return .outcome_unknown;
            },
            else => {
                self.recordFailure(.delete, err, diagnostic);
                return .failed;
            },
        };
        var removed = state.entries.orderedRemove(index);
        removed.deinit();
        self.changed(state);
        return .deleted;
    }

    fn changed(self: *Store, state: *ScopeState) void {
        state.revision +%= 1;
        self.writeIndex(state);
    }

    fn entryOf(self: *Store, file: []const u8, bytes: []const u8) std.mem.Allocator.Error!Entry {
        var entry: Entry = .{ .arena = .init(self.allocator), .file = undefined, .version = format.Version.of(bytes), .content = undefined };
        errdefer entry.deinit();
        const arena = entry.arena.allocator();
        entry.file = try arena.dupe(u8, file);
        const owned = try arena.dupe(u8, bytes);
        entry.content = .{
            .note = format.decode(arena, entry.file, owned) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Only an encoding of validated fields gets here.
                error.InvalidNote => unreachable,
            },
        };
        return entry;
    }

    /// After a write whose outcome is unknown: the store takes whatever the
    /// disk now holds for `file`.
    fn reread(self: *Store, state: *ScopeState, file: []const u8) std.mem.Allocator.Error!void {
        const existing = state.find(file);
        var fresh: ?Entry = blk: {
            const stat = state.dir.statFile(self.io, file, .{ .follow_symlinks = false }) catch break :blk null;
            if (stat.kind != .file) break :blk null;
            break :blk try self.readEntry(state.dir, file);
        };
        errdefer if (fresh) |*entry| entry.deinit();
        if (existing) |index| {
            var old = state.entries.items[index];
            if (fresh) |entry| {
                state.entries.items[index] = entry;
            } else _ = state.entries.orderedRemove(index);
            fresh = null;
            old.deinit();
        } else if (fresh) |entry| {
            try state.entries.append(self.allocator, entry);
            fresh = null;
        }
        self.changed(state);
    }

    /// The scope a new note goes to, made on its first note. A project's
    /// `scope.json` is written when missing or out of date; failing to write
    /// it loses only the project's name and folder in the listing.
    fn targetState(self: *Store, target: Target) std.mem.Allocator.Error!?*ScopeState {
        if (self.scopeState(target.scope())) |state| {
            switch (target) {
                .global => {},
                .project => |project| self.refreshInfo(state, project.root, project.name),
            }
            return state;
        }
        const project = switch (target) {
            .global => return null,
            .project => |project| project,
        };
        const root = self.root.?;
        var diagnostic: fs.Diagnostic = undefined;
        const parent = self.openScopeDir(root, projects_name, true, &diagnostic) catch |err| {
            self.recordFailure(.scope, err, diagnostic);
            return null;
        };
        defer parent.close(self.io);
        const dir = self.openScopeDir(parent, &project.key.text(), true, &diagnostic) catch |err| {
            self.recordFailure(.scope, err, diagnostic);
            return null;
        };
        self.projects.append(self.allocator, .{ .scope = .{ .project = project.key }, .dir = dir }) catch |err| {
            dir.close(self.io);
            return err;
        };
        const state = &self.projects.items[self.projects.items.len - 1];
        self.refreshInfo(state, project.root, project.name);
        return state;
    }

    fn refreshInfo(self: *Store, state: *ScopeState, root: []const u8, name: []const u8) void {
        if (state.info) |info| {
            if (std.mem.eql(u8, info.root, root) and std.mem.eql(u8, info.name, name)) return;
        }
        const bytes = format.encodeScopeInfo(self.allocator, root, name) catch return;
        defer self.allocator.free(bytes);
        var diagnostic: fs.Diagnostic = undefined;
        self.files.replace(self.io, state.dir, format.scope_name, prefix, bytes, &diagnostic) catch |err| {
            self.recordFailure(.scope, err, diagnostic);
            return;
        };
        const owned_root = self.allocator.dupe(u8, root) catch return;
        const owned_name = self.allocator.dupe(u8, name) catch {
            self.allocator.free(owned_root);
            return;
        };
        if (state.info) |info| self.freeInfo(info);
        state.info = .{ .root = owned_root, .name = owned_name };
    }

    const Operation = enum { save, update, delete, index, settings, scope };

    /// A write the file layer failed: the step where it stopped, the error
    /// it returned, and the step's own cause, which says why even when the
    /// error is `OutcomeUnknown`.
    fn recordFailure(self: *const Store, operation: Operation, err: fs.Error, diagnostic: fs.Diagnostic) void {
        const sink = self.log_sink orelse return;
        sink.record(.@"error", .@"memory.operation_failed", .{
            .operation = operation,
            .stage = diagnostic.step,
            .@"error" = err,
            .cause = diagnostic.cause,
            .origin = failureOrigin(diagnostic.cause),
        });
    }
};

fn failureOrigin(cause: fs.Cause) log.Origin {
    return switch (cause) {
        .no_space, .access_denied, .busy, .in_use, .cross_device, .not_found, .wrong_kind, .unsupported => .environment,
        .invalid_name, .already_exists, .not_empty, .held_by_this_process, .cancelled, .closed => .internal,
        .failed, .outcome_unknown => .unknown,
    };
}
