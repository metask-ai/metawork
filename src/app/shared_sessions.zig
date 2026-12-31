//! Whether, and where, this build shares its sessions with MetaCodes.
//!
//! AgentCore says which directory the products share; no rule for it is
//! repeated here. The window decides (`Decision`) whether to use it, and
//! hands the execution process the directory (`--sessions-root=`) together
//! with what closes it to the model (`--sessions-closed=`). That process works
//! out neither: it gives AgentCore both as they came, or does not run. Where
//! the directory cannot be used nothing is handed over, and new Tasks are kept
//! in MetaWork alone. The log says where it is chosen from and why it is not
//! used (`app.shared_sessions_resolved`).
//!
//! A development or automation build keeps to a directory of its own, inside
//! AgentCore's state directory. A development build follows METASK_HOME only
//! where METAWORK_DEV_METASK_HOME names the same, so not one that it merely
//! inherited; an automation build never does. Neither writes a person's own
//! sessions unasked.
//!
//! Nothing here creates or opens the directory.

const std = @import("std");
const builtin = @import("builtin");
const agent = @import("metawork_agent");
const product_control = @import("metawork_product_control");
const log = @import("metawork_log_contract");
const thread_start = @import("metawork_thread");
const app_identity = @import("metawork_app_identity");
const execution_host = @import("app_execution_host");
const data_directories = @import("data_directories.zig");
const app_settings = @import("settings.zig");
const volume = @import("volume.zig");

/// How AgentCore names MetaWork as a session's writer.
pub const writer_product = "metawork";

pub const Source = enum {
    /// Chosen by this build for itself; no one else's directory.
    isolated,
    metask_home,
    user_default,
};

/// Why sessions are not shared: any of them, or with the last two only those of
/// new Tasks. MetaWork runs the same without sharing.
pub const Reason = enum {
    no_home,
    not_absolute,
    not_utf8,
    /// It has no ordinary spelling, or no write rule covers it: what cannot be
    /// closed to the model is not shared.
    unsupported_path,
    /// Its write rules are too long, or do not fit beside the others.
    write_rules_too_large,
    /// Too long to resolve, or to hand to the execution process.
    path_too_long,
    /// Not on this machine's own disk.
    network_path,
    /// The system does not say where it leads or what it is on, or not in time.
    unresolved,
    /// It is, holds, or lies in MetaWork's data directory.
    overlaps_data,
    /// It is, holds, or lies in the installation, which an update or an
    /// uninstall removes.
    overlaps_installation,
    /// MetaCodes is set up to keep its sessions in another directory.
    metacodes_elsewhere,
    /// MetaCodes went back to its earlier directory: it cannot write this one.
    metacodes_fell_back,
};

/// Whether a new Task's session goes into the shared directory, and if not,
/// why. It says nothing about a Task already shared: that one stays where it is
/// and is opened, continued and handed over as long as the directory itself is
/// usable (`Resolution`). The paths live as long as the `Decision`.
pub const NewTasks = union(enum) {
    shared,
    not_shared: NotShared,

    pub const NotShared = struct {
        reason: Reason,
        /// The directory MetaCodes uses when that is the reason, else the one
        /// asked for. Null when there is nothing that can be shown.
        path: ?[]const u8,
    };
};

/// A directory and who chose it. The source decides whether it may lie in the
/// data directory; how the path is spelled never does.
const Candidate = union(Source) {
    isolated: []const u8,
    metask_home: []const u8,
    user_default: []const u8,

    fn path(self: Candidate) []const u8 {
        return switch (self) {
            inline else => |value| value,
        };
    }
};

pub const Places = struct {
    /// Both canonical, as `Paths` and the operating system give them.
    data_root: []const u8,
    /// Null until `judgeOnDisk` has it, and in tests that leave it out.
    installation: ?[]const u8,
    /// The command words whose rules share AgentCore's room with the write
    /// rules.
    command_words: []const []const u8 = &.{},
};

pub const Resolution = struct {
    source: Source,
    outcome: union(enum) {
        shared: Shared,
        unavailable: Unavailable,
    },

    pub const Shared = struct {
        directory: []u8,
        /// The write patterns that close it: what was checked, and what the
        /// execution process gives AgentCore.
        closed: [][]u8,
        /// Evidence that MetaCodes does not use the directory. It stays
        /// usable; new Tasks keep out of it.
        elsewhere: ?Elsewhere = null,
    };

    pub const Elsewhere = struct {
        reason: Reason,
        path: ?[]u8,

        fn deinit(self: Elsewhere, allocator: std.mem.Allocator) void {
            if (self.path) |path| allocator.free(path);
        }
    };

    pub const Unavailable = struct {
        reason: Reason,
        /// What was asked for, for Settings to show beside the reason. Never
        /// logged. Null when there is nothing that can be shown.
        path: ?[]u8,
        /// Where it really is, when the disk said so before it was refused.
        real: ?[]u8 = null,
        /// It is or holds MetaWork's data directory, and so the Workspaces
        /// MetaWork makes for its Tasks.
        holds_data: bool = false,
    };

    fn refused(allocator: std.mem.Allocator, source: Source, why: Reason, path: ?[]const u8) Resolution {
        const shown: ?[]u8 = if (path) |value| allocator.dupe(u8, value) catch null else null;
        return .{ .source = source, .outcome = .{ .unavailable = .{ .reason = why, .path = shown } } };
    }

    pub fn deinit(self: *Resolution, allocator: std.mem.Allocator) void {
        switch (self.outcome) {
            .shared => |value| {
                allocator.free(value.directory);
                data_directories.freePatterns(allocator, value.closed);
                if (value.elsewhere) |elsewhere| elsewhere.deinit(allocator);
            },
            .unavailable => |value| for ([_]?[]u8{ value.path, value.real }) |path| if (path) |text| allocator.free(text),
        }
        self.* = undefined;
    }

    pub fn directory(self: *const Resolution) ?[]const u8 {
        return switch (self.outcome) {
            .shared => |value| value.directory,
            .unavailable => null,
        };
    }

    /// Where it really is.
    fn realDirectory(self: *const Resolution) ?[]const u8 {
        return switch (self.outcome) {
            .shared => self.forExecution().?.place(),
            .unavailable => null,
        };
    }

    /// The directory and its rules, for the execution process.
    pub fn forExecution(self: *const Resolution) ?execution_host.SharedSessions {
        return switch (self.outcome) {
            .shared => |value| .{ .given = value.directory, .closed = value.closed },
            .unavailable => null,
        };
    }

    pub fn reason(self: *const Resolution) ?Reason {
        return switch (self.outcome) {
            .shared => null,
            .unavailable => |value| value.reason,
        };
    }

    pub fn newTasks(self: *const Resolution) NewTasks {
        return switch (self.outcome) {
            .shared => |value| if (value.elsewhere) |elsewhere|
                .{ .not_shared = .{ .reason = elsewhere.reason, .path = elsewhere.path } }
            else
                .shared,
            .unavailable => |value| .{ .not_shared = .{ .reason = value.reason, .path = value.path } },
        };
    }

    /// What the log says: any reason, for new Tasks alone too.
    fn loggedReason(self: *const Resolution) ?Reason {
        return switch (self.newTasks()) {
            .shared => null,
            .not_shared => |value| value.reason,
        };
    }
};

const Proposal = union(enum) {
    /// Both are the caller's.
    candidate: struct { place: Candidate, elsewhere: ?Resolution.Elsewhere = null },
    refused: Resolution,
};

/// A build's own shared sessions, in the directory registered for AgentCore.
/// Beside the long results AgentCore keeps there, which are cleaned up
/// (storage_cleanup.zig); these are not.
pub fn isolatedDirectory(allocator: std.mem.Allocator, core_directory: []const u8) std.mem.Allocator.Error![]u8 {
    return std.fs.path.join(allocator, &.{ core_directory, "shared-sessions" });
}

/// Where the shared directory is by the rule both products follow
/// (docs/agentcore-integration.md), for when AgentCore does not say. Only to
/// keep out of it: what is used is always AgentCore's own answer. Null without
/// a full path.
fn usualDirectory(allocator: std.mem.Allocator, named: ?[]const u8, user_home: ?[]const u8) std.mem.Allocator.Error!?[]u8 {
    if (named) |home| {
        if (!std.fs.path.isAbsolute(home) or !std.unicode.utf8ValidateSlice(home)) return null;
        return try std.fs.path.join(allocator, &.{ home, "sessions" });
    }
    return try std.fs.path.join(allocator, &.{ user_home orelse return null, ".metask", "sessions" });
}

/// AgentCore's account of the directories, or a test's.
pub const Describe = struct {
    context: ?*const anyopaque = null,
    ask_fn: *const fn (?*const anyopaque, std.mem.Allocator) agent.saved_session.DirectoriesError!agent.SessionDirectories,

    pub const agent_core: Describe = .{ .ask_fn = askAgentCore };

    fn askAgentCore(_: ?*const anyopaque, allocator: std.mem.Allocator) agent.saved_session.DirectoriesError!agent.SessionDirectories {
        return agent.describeSessionDirectories(allocator);
    }
};

/// METASK_HOME, where it names a directory, right or wrong. AgentCore treats
/// an empty one as unset, and on Windows one that has no UTF-8 form.
fn namedHome(environment: *const std.process.Environ.Map) ?[]const u8 {
    const value = environment.get("METASK_HOME") orelse return null;
    if (value.len == 0) return null;
    return if (builtin.os.tag == .windows and !std.unicode.utf8ValidateSlice(value)) null else value;
}

/// Only what `proposedSource` follows is kept as named. AgentCore answers for
/// METASK_HOME alone, so a development build is asked with both variables
/// (scripts/dev.mjs sets the one from the other).
fn followedHome(kind: app_identity.ArtifactKind, environment: *const std.process.Environ.Map) ?[]const u8 {
    const named = namedHome(environment) orelse return null;
    return switch (kind) {
        .release => named,
        .development => if (std.mem.eql(u8, named, environment.get("METAWORK_DEV_METASK_HOME") orelse return null)) named else null,
        .automation => null,
    };
}

fn proposedSource(kind: app_identity.ArtifactKind, named: ?[]const u8) Source {
    return if (named != null) .metask_home else if (kind == .release) .user_default else .isolated;
}

/// The place the products share, as AgentCore tells it, for a build that does
/// not keep to its own. It may wait on a disk that does not answer: the
/// application calls it only on `Decision`'s own thread.
fn propose(io: std.Io, allocator: std.mem.Allocator, expected: Source, named: ?[]const u8, describe: Describe) std.mem.Allocator.Error!Proposal {
    const shown = if (named) |value| (if (std.unicode.utf8ValidateSlice(value)) value else null) else null;
    var told = describe.ask_fn(describe.context, allocator) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.DirectoriesUnavailable => .{ .refused = .refused(allocator, expected, .unresolved, shown) },
    };
    defer told.deinit();
    const found = switch (told.shared) {
        .found => |found| found,
        .failed => |failure| return .{ .refused = .refused(allocator, expected, switch (failure) {
            .no_home => .no_home,
            .not_absolute => .not_absolute,
            .not_utf8 => .not_utf8,
            .unsupported_path => .unsupported_path,
            .path_too_long => .path_too_long,
            .other => .unresolved,
        }, shown) },
    };
    // Both read the same variables. Should they not agree on who named the
    // directory, a development build could write a person's own sessions.
    if (found.source != @as(agent.SessionDirectories.Source, if (named != null) .metask_home else .default_shared))
        return .{ .refused = .refused(allocator, expected, .unresolved, found.path) };
    // MetaCodes would use a relative home; no Host can hand one over.
    if (!std.fs.path.isAbsolute(found.path)) return .{ .refused = .refused(allocator, expected, .not_absolute, found.path) };
    const elsewhere = try metacodesElsewhere(io, allocator, found.path, told.in_use);
    errdefer if (elsewhere) |value| value.deinit(allocator);
    const path = try allocator.dupe(u8, found.path);
    return .{ .candidate = .{ .place = if (named != null) .{ .metask_home = path } else .{ .user_default = path }, .elsewhere = elsewhere } };
}

/// The evidence that MetaCodes keeps its sessions somewhere other than
/// `shared`. Not knowing is none: MetaCodes may not be installed, or never have
/// run. Two spellings of one place are the same place.
fn metacodesElsewhere(io: std.Io, allocator: std.mem.Allocator, shared: []const u8, in_use: agent.SessionDirectories.InUse) std.mem.Allocator.Error!?Resolution.Elsewhere {
    switch (in_use) {
        .unknown => return null,
        .fell_back => |path| return .{ .reason = .metacodes_fell_back, .path = if (path) |value| try allocator.dupe(u8, value) else null },
        .configured => |path| {
            if (std.mem.eql(u8, path, shared)) return null;
            var theirs = try finalPlace(io, allocator, path) orelse return null;
            defer theirs.deinit(allocator);
            var ours = try finalPlace(io, allocator, shared) orelse return null;
            defer ours.deinit(allocator);
            if (holds(theirs.path, ours.path) and holds(ours.path, theirs.path)) return null;
            return .{ .reason = .metacodes_elsewhere, .path = try allocator.dupe(u8, path) };
        },
    }
}

const VolumeOf = *const fn ([]const u8) volume.Kind;

/// Looks at the disk. On a volume whose server is gone any of this can hang:
/// the application calls it only on `Decision`'s own thread.
fn judge(io: std.Io, allocator: std.mem.Allocator, candidate: Candidate, places: Places, volume_of: VolumeOf) std.mem.Allocator.Error!Resolution {
    const path = candidate.path();
    return switch (try examine(io, allocator, candidate, places, volume_of)) {
        .objection => |objection| {
            var resolution: Resolution = .refused(allocator, candidate, objection.why, path);
            resolution.outcome.unavailable.real = objection.real;
            resolution.outcome.unavailable.holds_data = objection.holds_data;
            return resolution;
        },
        .closed => |patterns| {
            errdefer data_directories.freePatterns(allocator, patterns);
            return .{ .source = candidate, .outcome = .{ .shared = .{ .directory = try allocator.dupe(u8, path), .closed = patterns } } };
        },
    };
}

/// The patterns that close the directory or why it is not shared; the caller's.
const Examined = union(enum) {
    closed: [][]u8,
    /// The last two as `Resolution.Unavailable` has them.
    objection: struct { why: Reason, real: ?[]u8 = null, holds_data: bool = false },
};

/// Where the directory really is, for whatever then refuses it.
const Examination = struct {
    allocator: std.mem.Allocator,
    place: []const u8,
    holds_data: bool,

    fn refuse(self: Examination, why: Reason) std.mem.Allocator.Error!Examined {
        return .{ .objection = .{ .why = why, .real = try self.allocator.dupe(u8, self.place), .holds_data = self.holds_data } };
    }
};

fn examine(io: std.Io, allocator: std.mem.Allocator, candidate: Candidate, places: Places, volume_of: VolumeOf) std.mem.Allocator.Error!Examined {
    const path = candidate.path();
    // The window's answer and what the execution process is told must be one.
    if (path.len > execution_host.max_root_bytes) return .{ .objection = .{ .why = .path_too_long } };
    if (onShare(path)) return .{ .objection = .{ .why = .network_path } };
    // Windows tells a mapped drive by its letter, without asking its server.
    // Where that leads is asked all the same: a file opened there is named by
    // its server and share, never by the letter.
    const mapped = if (builtin.os.tag == .windows and path.len >= 2 and path[1] == ':') refusedVolume(volume_of(path)) else null;
    var place = try finalPlace(io, allocator, path) orelse return .{ .objection = .{ .why = mapped orelse .unresolved } };
    defer place.deinit(allocator);
    // Before anything refuses it: that is so whatever the reason is.
    const holds_data = if (try finalPlace(io, allocator, places.data_root)) |found| held: {
        var data = found;
        defer data.deinit(allocator);
        break :held holds(place.path, data.path);
    } else false;
    const examination: Examination = .{ .allocator = allocator, .place = place.path, .holds_data = holds_data };
    if (mapped) |why| return examination.refuse(why);
    if (onShare(place.path)) return examination.refuse(.network_path);
    if (refusedVolume(volume_of(place.existing()))) |why| return examination.refuse(why);
    if (place.path.len > execution_host.max_root_bytes) return examination.refuse(.path_too_long);
    if (candidate != .isolated) for ([_]struct { ?[]const u8, Reason }{
        .{ places.data_root, .overlaps_data },
        .{ places.installation, .overlaps_installation },
    }) |entry| {
        var other = try finalPlace(io, allocator, entry[0] orelse continue) orelse return examination.refuse(.unresolved);
        defer other.deinit(allocator);
        if (holds(place.path, other.path) or holds(other.path, place.path)) return examination.refuse(entry[1]);
    };
    const patterns = try patternsFor(allocator, path, place.path);
    errdefer data_directories.freePatterns(allocator, patterns);
    const why: ?Reason = switch (try closes(allocator, places.data_root, patterns, places.command_words)) {
        .closed => null,
        .uncovered => .unsupported_path,
        .too_large => .write_rules_too_large,
    };
    if (why) |reason| {
        const refusal = try examination.refuse(reason);
        data_directories.freePatterns(allocator, patterns);
        return refusal;
    }
    return .{ .closed = patterns };
}

fn refusedVolume(kind: volume.Kind) ?Reason {
    return switch (kind) {
        .local => null,
        .network => .network_path,
        .unknown => .unresolved,
    };
}

/// Whether AgentCore gets every one of `patterns` beside the rules the
/// execution process gives it anyway: those of the same data directory and the
/// same command words.
fn closes(allocator: std.mem.Allocator, data_root: []const u8, patterns: []const []const u8, command_words: []const []const u8) std.mem.Allocator.Error!agent.SharedSessionsRules {
    const data = try data_directories.agentDenyPatterns(allocator, data_root);
    defer data_directories.freePatterns(allocator, data);
    return agent.sharedSessionsRules(allocator, data, patterns, command_words);
}

fn onShare(path: []const u8) bool {
    return builtin.os.tag == .windows and path.len >= 2 and isSeparator(path[0]) and isSeparator(path[1]);
}

/// Whether `path` starts with a drive letter that is not one of this machine's
/// own disks now: it is mapped, or nothing yet. Windows says so without asking
/// any server, and at every call, as a drive may be connected later.
fn maybeShare(path: []const u8) bool {
    return builtin.os.tag == .windows and path.len >= 2 and path[1] == ':' and volume.kindOf(path) != .local;
}

fn isSeparator(byte: u8) bool {
    return byte == '/' or (builtin.os.tag == .windows and byte == '\\');
}

/// Whether `inner` is `outer` or lies in it. Of final names the parts that
/// exist are spelled as the disk has them; the rest is compared without case
/// where the platform's disks usually ignore it, and any separator is one.
fn holds(outer: []const u8, inner: []const u8) bool {
    var length = outer.len;
    while (length > 0 and isSeparator(outer[length - 1])) length -= 1;
    if (inner.len < length) return false;
    for (outer[0..length], inner[0..length]) |left, right| {
        if (isSeparator(left) and isSeparator(right)) continue;
        const same = switch (builtin.os.tag) {
            .windows, .macos => std.ascii.toLower(left) == std.ascii.toLower(right),
            else => left == right,
        };
        if (!same) return false;
    }
    return inner.len == length or isSeparator(inner[length]);
}

const Place = struct {
    path: []u8,
    /// How much of `path` exists; zero when only the root does.
    existing_len: usize,

    fn existing(self: *const Place) []const u8 {
        return if (self.existing_len == 0) "/" else self.path[0..self.existing_len];
    }

    fn deinit(self: *Place, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

/// Whether the system says that nothing has this name. A link has it even when
/// it leads nowhere; with a separator behind it, it would be followed. Nothing
/// can have a name longer than the system takes.
fn isAbsent(io: std.Io, path: []const u8) bool {
    var end = path.len;
    while (end > 1 and isSeparator(path[end - 1])) end -= 1;
    _ = std.Io.Dir.cwd().statFile(io, path[0..end], .{ .follow_symlinks = false }) catch |err| return err == error.FileNotFound or err == error.NameTooLong;
    return false;
}

fn isDirectory(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

/// Where `path` leads, links followed: the system's name for the part that
/// exists, and the rest as spelled. Null when no part resolves, when the system
/// will not say of a part whether it is there or what exists is no directory to
/// make the rest in, or when a link stands in it that
/// leads nowhere: where that comes to lie is up to whoever makes its target.
/// Null also when the rest climbs out of a directory that does not exist yet.
/// (Windows folds `..` before it looks, so there it never comes to that.)
fn finalPlace(io: std.Io, allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!?Place {
    var end = path.len;
    while (true) {
        if (try agent.permission_facts.finalName(allocator, path[0..end])) |base| {
            defer allocator.free(base);
            // In a file there is nothing, and nothing can be made.
            if (end != path.len and !isDirectory(io, base)) return null;
            var place: std.ArrayList(u8) = .empty;
            defer place.deinit(allocator);
            try place.appendSlice(allocator, std.mem.trimEnd(u8, base, "/"));
            const existing_len = place.items.len;
            var rest = std.mem.tokenizeAny(u8, path[end..], if (builtin.os.tag == .windows) "/\\" else "/");
            while (rest.next()) |name| {
                if (std.mem.eql(u8, name, "..")) return null;
                if (std.mem.eql(u8, name, ".")) continue;
                try place.append(allocator, '/');
                try place.appendSlice(allocator, name);
            }
            if (place.items.len == 0) try place.append(allocator, '/');
            return .{ .path = try place.toOwnedSlice(allocator), .existing_len = existing_len };
        }
        if (!isAbsent(io, path[0..end])) return null;
        // The parent, its separator kept when it is a root.
        var parent = end;
        while (parent > 0 and isSeparator(path[parent - 1])) parent -= 1;
        while (parent > 0 and !isSeparator(path[parent - 1])) parent -= 1;
        if (parent == 0 or parent == end) return null;
        end = parent;
    }
}

/// What Product Control is told of the shared directory for Tasks created now.
/// The person decides first whether they are shared at all; what was found out
/// about the directory counts after that. A Task that is shared already does not
/// ask here. On the main thread, as the settings are.
pub const ForNewTasks = struct {
    decision: *Decision,
    settings: *const app_settings.Store,

    /// `Decision.newTaskRoot`, and null without waiting where they are not to be
    /// shared.
    pub fn root(context: *anyopaque) ?[]const u8 {
        const self: *const ForNewTasks = @ptrCast(@alignCast(context));
        return if (self.settings.sharesNewTasks()) Decision.newTaskRoot(self.decision) else null;
    }

    /// `Decision.shownReason`, after the person's own.
    pub fn notShared(self: *const ForNewTasks) ?product_control.NewTasksNotShared {
        if (self.settings.sharesNewTasks()) return self.decision.shownReason();
        return .{ .reason = .turned_off, .path = self.decision.shownDirectory() };
    }

    /// `Decision.directoryNames`, whether or not new Tasks are shared: earlier
    /// ones are in it. On any thread.
    pub fn directory(context: *anyopaque) product_control.SharedDirectory {
        const self: *const ForNewTasks = @ptrCast(@alignCast(context));
        return self.decision.directoryNames();
    }
};

/// The window's one decision for as long as it runs. AgentCore is asked and
/// the disk looked at on a thread of the decision's own, so neither holds the
/// window up; whoever first needs the answer waits for what is left of the
/// limit, and past it does without the directory for now. An execution process
/// may then already run without it, so the answer that comes later is kept
/// (`lateAnswer`) and counts only from `adopt` on: from then on for everything
/// at once, and for good (late_sharing.zig). A conclusion reached in time stands.
pub const Decision = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sink: ?log.Sink,
    judge_fn: JudgeFn,
    limit_ms: u64,
    started: std.Io.Timestamp,
    describe: Describe,
    source: Source,
    /// METASK_HOME as given, to ask about and to show.
    named: ?[]const u8,
    /// Null until AgentCore has told it. Only the thread sets it, under
    /// `mutex`.
    candidate: ?Candidate,
    /// `usualDirectory`.
    expected: ?[]const u8,
    data_root: []const u8,
    command_words: []const []const u8,
    mutex: std.Io.Mutex = .init,
    judged: std.Io.Event = .unset,
    conclusion: ?Resolution,
    /// `conclusion` is only what is done until there is an answer.
    provisional: bool = false,
    /// The answer that came after a provisional conclusion.
    late: ?Resolution = null,
    /// `late` is the conclusion.
    adopted: bool = false,
    /// Nothing more is to be expected of this run.
    hopeless: bool = false,
    /// Told once there is a conclusion, and once there is a late answer, under
    /// `mutex`.
    notifier: ?agent.EventReadyNotifier = null,
    /// The window, and the thread while there is one. The last to leave frees.
    holders: std.atomic.Value(u8) = .init(1),

    /// From the start of the window until it goes on without an answer.
    pub const default_limit_ms: u64 = 2_000;

    pub const JudgeFn = *const fn (std.mem.Allocator, std.Io, Candidate, Places) std.mem.Allocator.Error!Resolution;

    pub const Inputs = struct {
        kind: app_identity.ArtifactKind,
        environment: *const std.process.Environ.Map,
        /// AgentCore's registered directory (data_directories.zig), where a
        /// build that keeps to its own sessions has them. A directory inside
        /// it needs no entry of its own.
        core_directory: []const u8,
        /// By its canonical path; null when there is none.
        user_home: ?[]const u8 = null,
        /// The whole data directory, only to keep the sessions apart from it.
        data_root: []const u8,
        /// Kept for as long as the program runs.
        command_words: []const []const u8 = &.{},
        sink: ?log.Sink,
        limit_ms: u64 = default_limit_ms,
        /// Tests only: stand in for AgentCore, which reads this process's own
        /// environment, and for the disk.
        describe: Describe = .agent_core,
        judge_fn: JudgeFn = judgeOnDisk,
    };

    /// Null when there is no memory to decide with: nothing is shared for the
    /// whole run then, and nothing is read, resolved or started.
    pub fn begin(allocator: std.mem.Allocator, io: std.Io, inputs: Inputs) ?*Decision {
        return start(allocator, io, inputs) catch {
            report(inputs.sink, null, .unresolved);
            return null;
        };
    }

    fn start(allocator: std.mem.Allocator, io: std.Io, inputs: Inputs) std.mem.Allocator.Error!*Decision {
        const self = try allocator.create(Decision);
        errdefer allocator.destroy(self);
        const data_root = try allocator.dupe(u8, inputs.data_root);
        errdefer allocator.free(data_root);
        const named: ?[]const u8 = if (followedHome(inputs.kind, inputs.environment)) |value| try allocator.dupe(u8, value) else null;
        errdefer if (named) |value| allocator.free(value);
        const source = proposedSource(inputs.kind, named);
        const expected = if (source == .isolated) null else try usualDirectory(allocator, named, inputs.user_home);
        errdefer if (expected) |value| allocator.free(value);
        const own: ?Candidate = if (source == .isolated) .{ .isolated = try isolatedDirectory(allocator, inputs.core_directory) } else null;
        self.* = .{
            .allocator = allocator,
            .io = io,
            .sink = inputs.sink,
            .judge_fn = inputs.judge_fn,
            .limit_ms = inputs.limit_ms,
            .started = .now(io, .awake),
            .describe = inputs.describe,
            .source = source,
            .named = named,
            .candidate = own,
            .expected = expected,
            .data_root = data_root,
            .command_words = inputs.command_words,
            .conclusion = null,
        };
        self.holders.store(2, .monotonic);
        if (thread_start.spawn(.{ .stack_size = thread_stack_bytes }, look, .{self})) |thread| {
            thread.detach();
        } else |_| {
            self.holders.store(1, .monotonic);
            self.conclude(null);
        }
        return self;
    }

    /// Room for the platform's path buffers, reserved and used as needed.
    const thread_stack_bytes = 2 * 1024 * 1024;

    fn look(self: *Decision) void {
        const found: ?Resolution = self.find() catch null;
        if (self.holders.load(.acquire) == 1) {
            // The window has gone, and what it lent with it.
            if (found) |value| drop(self.allocator, value);
        } else {
            self.conclude(found);
        }
        self.release();
    }

    fn find(self: *Decision) std.mem.Allocator.Error!Resolution {
        // A build that keeps to its own directory does not ask about MetaCodes.
        var elsewhere: ?Resolution.Elsewhere = null;
        defer if (elsewhere) |value| value.deinit(self.allocator);
        if (self.candidate == null) switch (try propose(self.io, self.allocator, self.source, self.named, self.describe)) {
            .refused => |refused| return refused,
            .candidate => |candidate| {
                elsewhere = candidate.elsewhere;
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.candidate = candidate.place;
            },
        };
        var resolution = try self.judge_fn(self.allocator, self.io, self.candidate.?, .{
            .data_root = self.data_root,
            .installation = null,
            .command_words = self.command_words,
        });
        if (resolution.outcome == .shared) {
            resolution.outcome.shared.elsewhere = elsewhere;
            elsewhere = null;
        }
        return resolution;
    }

    fn drop(allocator: std.mem.Allocator, resolution: Resolution) void {
        var value = resolution;
        value.deinit(allocator);
    }

    fn elapsedMs(self: *Decision) u64 {
        return @intCast(@max(0, self.started.durationTo(.now(self.io, .awake)).toMilliseconds()));
    }

    /// The answer, `unresolved` without one. Takes `found`.
    fn conclude(self: *Decision, found: ?Resolution) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const answer = found orelse self.unresolved();
        if (self.conclusion == null) {
            self.settleOn(answer);
        } else {
            self.late = answer;
            self.wake();
        }
        self.judged.set(self.io);
    }

    /// Nobody waits past the limit: it goes on without the directory for now,
    /// unless there is a conclusion.
    fn doWithout(self: *Decision) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.conclusion != null) return;
        self.provisional = true;
        self.settleOn(self.unresolved());
    }

    fn unresolved(self: *const Decision) Resolution {
        return .refused(self.allocator, self.source, .unresolved, if (self.candidate) |candidate| candidate.path() else null);
    }

    fn settleOn(self: *Decision, conclusion: Resolution) void {
        self.conclusion = conclusion;
        report(self.sink, conclusion.source, conclusion.loggedReason());
        self.wake();
    }

    /// Only a wake: what it leads to happens later, on the main thread.
    fn wake(self: *Decision) void {
        if (self.notifier) |notifier| _ = notifier.notify_fn(notifier.context);
    }

    /// The conclusion, the same at every call but for the one change `adopt`
    /// makes. Waits for the thread at most until the limit. What it gives stays
    /// as long as the decision, also after that change.
    pub fn settle(self: *Decision) *const Resolution {
        if (!execution_host.setWithin(self.io, &self.judged, self.limit_ms -| self.elapsedMs())) self.doWithout();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.adopted) &self.late.? else &self.conclusion.?;
    }

    /// The answer that came after the window had gone on without one, until it
    /// is adopted.
    pub fn lateAnswer(self: *Decision) ?*const Resolution {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.adopted) null else if (self.late) |*late| late else null;
    }

    /// Makes the late answer the conclusion: where new Tasks go, which directory
    /// is watched and what an execution process is given change together.
    pub fn adopt(self: *Decision) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.adopted) return;
        self.adopted = true;
        report(self.sink, self.late.?.source, self.late.?.loggedReason());
    }

    /// Whether to go on expecting an answer that this run can use.
    pub fn expect(self: *Decision, more: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.hopeless = !more;
    }

    /// The window went on without an answer and has adopted none yet.
    pub fn isProvisional(self: *Decision) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.provisional and !self.adopted;
    }

    /// What there is to say of the directory itself to someone whose Task is in
    /// it. Waits for nothing: until there is a conclusion, nothing.
    pub fn folder(self: *Decision) product_control.SharedFolder {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const conclusion = if (self.adopted) &self.late.? else if (self.conclusion) |*value| value else return .usable;
        if (conclusion.directory() != null) return .usable;
        return if (self.provisional and !self.adopted and !self.hopeless) .confirming else .not_this_run;
    }

    /// Whether a Task created now is to be shared. Waits as `settle` does.
    pub fn newTasks(self: *Decision) NewTasks {
        return self.settle().newTasks();
    }

    /// Whom to tell once there is a conclusion or a late answer; nobody any
    /// more after null.
    pub fn notify(self: *Decision, notifier: ?agent.EventReadyNotifier) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.notifier = notifier;
    }

    /// Why new Tasks are not shared, for Settings, once it is known: this waits
    /// for nothing. That the answer is still to come is shown, and that this run
    /// has to do without. What a person can put right in the same way is one
    /// reason here; the log keeps them apart.
    pub fn shownReason(self: *Decision) ?product_control.NewTasksNotShared {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const conclusion = if (self.adopted) &self.late.? else if (self.conclusion) |*value| value else return null;
        const not_shared = switch (conclusion.newTasks()) {
            .shared => return null,
            .not_shared => |value| value,
        };
        if (self.provisional and !self.adopted) return .{ .path = not_shared.path, .reason = if (self.hopeless) .unconfirmed else .confirming };
        return .{ .path = not_shared.path, .reason = switch (not_shared.reason) {
            .metacodes_elsewhere => .metacodes_elsewhere,
            .metacodes_fell_back => .metacodes_fell_back,
            .network_path => .network_path,
            .unresolved => if (self.provisional) .unconfirmed else .cannot_open,
            .no_home => .no_home,
            .not_absolute => .not_absolute,
            .not_utf8, .unsupported_path, .write_rules_too_large, .path_too_long => .path_unusable,
            .overlaps_data, .overlaps_installation => .overlaps_metawork,
        } };
    }

    /// What the directory is called and where it is, for whoever keeps the model
    /// from reading it unasked. Waits for nothing: until there is a conclusion
    /// there are no names, and no execution process either. One this run does
    /// not use is named all the same, as MetaCodes may use it and Tasks may be in
    /// it; one nobody could name is `expected` in its usual place. On any thread.
    pub fn directoryNames(self: *Decision) product_control.SharedDirectory {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var names = self.namesNow();
        if (names.real == null) if (names.named orelse names.expected) |path| {
            names.maybe_share = maybeShare(path);
        };
        return names;
    }

    fn namesNow(self: *const Decision) product_control.SharedDirectory {
        const known = if (self.late) |*value| value else if (self.conclusion) |*value| value else return .{ .expected = self.apart(if (self.candidate) |candidate| candidate.path() else self.expected) };
        return switch (known.outcome) {
            .shared => |value| .{ .named = value.directory, .real = known.realDirectory() },
            .unavailable => |value| switch (value.reason) {
                // There is none, or none that has a full path.
                .no_home, .not_absolute, .not_utf8 => .{},
                // The data keeps its own rule, and what a Task makes in its
                // Workspace there stays the Task's.
                else => if (value.holds_data)
                    .{}
                else if (self.askedFor(value)) |name|
                    (if (self.apart(name) == null) .{} else .{ .named = name, .real = value.real })
                else
                    .{ .expected = self.apart(self.expected) },
            },
        };
    }

    /// `path`, unless by its spelling it is or holds the data directory, which
    /// `holds_data` tells only once the disk has answered.
    fn apart(self: *const Decision, path: ?[]const u8) ?[]const u8 {
        return if (holds(path orelse return null, self.data_root)) null else path;
    }

    /// The directory as a person is shown it, once it is known to be usable.
    fn shownDirectory(self: *Decision) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const known = if (self.late) |*value| value else if (self.conclusion) |*value| value else return null;
        return (product_control.SharedDirectory{ .named = known.directory(), .real = known.realDirectory() }).shown();
    }

    /// The full path of a directory that is not used, as far as it was said.
    fn askedFor(self: *const Decision, answer: Resolution.Unavailable) ?[]const u8 {
        // AgentCore may have said it only after the limit.
        if (self.candidate) |candidate| return candidate.path();
        // METASK_HOME says it as well, and the answer then shows only that.
        if (self.named != null) return self.expected;
        const path = answer.path orelse return null;
        return if (std.fs.path.isAbsolute(path)) path else null;
    }

    /// `newTasks` as Product Control asks for it: the shared directory's real
    /// path for a Task created now, or null to keep it in MetaWork alone.
    pub fn newTaskRoot(context: *anyopaque) ?[]const u8 {
        const self: *Decision = @ptrCast(@alignCast(context));
        const conclusion = self.settle();
        return if (conclusion.newTasks() == .shared) conclusion.realDirectory() else null;
    }

    /// Where the shared directory really is, also when only new Tasks keep out
    /// of it. Null without one.
    pub fn realRoot(self: *Decision) ?[]const u8 {
        return self.settle().realDirectory();
    }

    /// The directory in use, as the thread that watches it asks for it. A
    /// Task's own is compared with this, letter by letter, so it is the same
    /// real path a new Task is given, not the path as it was named.
    pub fn watchedRoot(context: ?*anyopaque) ?[]const u8 {
        const self: *Decision = @ptrCast(@alignCast(context orelse return null));
        return self.realRoot();
    }

    /// `settle` as the execution client asks for it: the directory and its
    /// rules, also when only new Tasks keep out of it.
    pub fn settleShared(context: *anyopaque) ?execution_host.SharedSessions {
        const self: *Decision = @ptrCast(@alignCast(context));
        return self.settle().forExecution();
    }

    /// The window is done with it. A thread still held by the disk stays, and
    /// frees what it was given if it ever comes back.
    pub fn release(self: *Decision) void {
        if (self.holders.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.allocator;
        if (self.conclusion) |*settled| settled.deinit(allocator);
        if (self.late) |*late| late.deinit(allocator);
        if (self.candidate) |candidate| allocator.free(candidate.path());
        if (self.named) |value| allocator.free(value);
        if (self.expected) |value| allocator.free(value);
        allocator.free(self.data_root);
        allocator.destroy(self);
    }
};

fn judgeOnDisk(allocator: std.mem.Allocator, io: std.Io, candidate: Candidate, known: Places) std.mem.Allocator.Error!Resolution {
    // An installation that cannot be named cannot be kept apart from.
    const installed = installation(allocator, io) catch
        return .refused(allocator, candidate, .unresolved, candidate.path());
    defer allocator.free(installed);
    var places = known;
    places.installation = installed;
    return judge(io, allocator, candidate, places, volume.kindOf);
}

/// Says once at every start where the shared sessions are chosen from, and why
/// they are not shared. No path is logged.
fn report(sink: ?log.Sink, source: ?Source, why: ?Reason) void {
    if (sink) |target| target.record(if (why == null) .info else .warn, .@"app.shared_sessions_resolved", .{
        .source = source,
        .reason = why,
        .origin = @as(?log.Origin, if (why == null) null else .environment),
    });
}

/// The directory an uninstall or an update takes away: the bundle on macOS,
/// and on Windows the folder holding `app`, which has the launcher and the
/// uninstaller too. For a copy no installer made, the executable's own folder.
fn installation(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    const directory = try std.process.executableDirPathAlloc(io, allocator);
    defer allocator.free(directory);
    return installationOf(allocator, io, builtin.os.tag, directory);
}

fn installationOf(allocator: std.mem.Allocator, io: std.Io, os_tag: std.Target.Os.Tag, directory: []const u8) ![]u8 {
    const image = std.fs.path.dirname(directory) orelse return allocator.dupe(u8, directory);
    switch (os_tag) {
        .macos => if (std.fs.path.dirname(image)) |bundle| {
            if (std.mem.endsWith(u8, bundle, ".app")) return allocator.dupe(u8, bundle);
        },
        .windows => if (std.ascii.eqlIgnoreCase(std.fs.path.basename(image), "app")) {
            const manifest = try std.fs.path.join(allocator, &.{ image, "native-install.json" });
            defer allocator.free(manifest);
            if (std.Io.Dir.cwd().access(io, manifest, .{})) |_| {
                if (std.fs.path.dirname(image)) |root| return allocator.dupe(u8, root);
            } else |_| {}
        },
        else => {},
    }
    return allocator.dupe(u8, directory);
}

/// Whether `shared`, as the execution process was handed it, still says what
/// the window saw: the patterns name the directory and where it leads now. A
/// link pointed elsewhere since would leave its new place open to the model.
pub fn stillLeads(io: std.Io, allocator: std.mem.Allocator, shared: execution_host.SharedSessions) std.mem.Allocator.Error!bool {
    var place = try finalPlace(io, allocator, shared.given) orelse return false;
    defer place.deinit(allocator);
    const now = try patternsFor(allocator, shared.given, place.path);
    defer data_directories.freePatterns(allocator, now);
    if (now.len != shared.closed.len) return false;
    for (now, shared.closed) |left, right| if (!std.mem.eql(u8, left, right)) return false;
    return true;
}

/// What closes the shared sessions directory to built-in Write and Edit:
/// everything in it, by the name given and by where it leads. That covers each
/// session's `transcript.jsonl`, `meta.json`, `session.lock`,
/// `handoff.request`, `handoff.reply` and `tool-results`. The directory lies
/// outside the data directory, or inside AgentCore's, so it has no entry of
/// its own in the registry. Freed with `data_directories.freePatterns`.
fn patternsFor(allocator: std.mem.Allocator, given_path: []const u8, final_path: []const u8) std.mem.Allocator.Error![][]u8 {
    var patterns: std.ArrayList([]u8) = .empty;
    errdefer {
        for (patterns.items) |pattern| allocator.free(pattern);
        patterns.deinit(allocator);
    }
    try patterns.ensureTotalCapacityPrecise(allocator, execution_host.max_sessions_closed);
    const given = try writePattern(allocator, builtin.os.tag, given_path);
    patterns.appendAssumeCapacity(given);
    const final = try writePattern(allocator, builtin.os.tag, final_path);
    if (std.mem.eql(u8, final, given)) allocator.free(final) else patterns.appendAssumeCapacity(final);
    return patterns.toOwnedSlice(allocator);
}

/// The rule for everything in `path`: on Windows with `/` and an upper-case
/// drive letter, as the system's final names have them and the environment may
/// not, so that one place spelled two ways is one rule.
fn writePattern(allocator: std.mem.Allocator, os_tag: std.Target.Os.Tag, path: []const u8) std.mem.Allocator.Error![]u8 {
    const pattern = try std.fmt.allocPrint(allocator, "{s}/**", .{std.mem.trimEnd(u8, path, "/\\")});
    if (os_tag == .windows) {
        std.mem.replaceScalar(u8, pattern, '\\', '/');
        if (pattern.len >= 2 and pattern[1] == ':') pattern[0] = std.ascii.toUpper(pattern[0]);
    }
    return pattern;
}

const testing = std.testing;

/// Stands in for AgentCore: answers as it does, in its own JSON, from the
/// environment a test gives instead of this process's.
pub fn answerFrom(environment: *const std.process.Environ.Map) Describe {
    const Answer = struct {
        fn ask(context: ?*const anyopaque, allocator: std.mem.Allocator) agent.saved_session.DirectoriesError!agent.SessionDirectories {
            const map: *const std.process.Environ.Map = @ptrCast(@alignCast(context.?));
            const Root = struct { path: ?[]const u8 = null, source: ?[]const u8 = null, @"error": ?[]const u8 = null };
            var arena_state: std.heap.ArenaAllocator = .init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const root: Root = if (namedHome(map)) |named|
                if (std.fs.path.isAbsolute(named))
                    .{ .path = try std.fs.path.join(arena, &.{ named, "sessions" }), .source = "metask_home" }
                else
                    .{ .@"error" = "StateRootNotAbsolute" }
            else if (map.get("HOME")) |home|
                .{ .path = try std.fs.path.join(arena, &.{ home, ".metask", "sessions" }), .source = "default_shared" }
            else
                .{ .@"error" = "NoStateRoot" };
            var told = root;
            // Each byte that is not UTF-8 is replaced.
            if (root.path) |path| told.path = try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(path)});
            const encoded = try std.json.Stringify.valueAlloc(arena, .{
                .shared_sessions_root = told,
                .metacodes_sessions_root = told,
                .unmoved_legacy_sessions = "none",
            }, .{});
            return agent.saved_session.decodeDirectories(allocator, encoded);
        }
    };
    return .{ .context = environment, .ask_fn = Answer.ask };
}

fn onLocalDisk(_: []const u8) volume.Kind {
    return .local;
}

/// The whole question at once, on this machine's disk. A development build is
/// asked to follow `metask_home`.
fn resolveNative(allocator: std.mem.Allocator, kind: app_identity.ArtifactKind, metask_home: ?[]const u8, home: ?[]const u8, places: Places) !Resolution {
    const core = try data_directories.path(allocator, places.data_root, .agentcore);
    defer allocator.free(core);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    if (metask_home) |value| for ([_][]const u8{ "METASK_HOME", "METAWORK_DEV_METASK_HOME" }) |name| try environment.put(name, value);
    if (home) |value| try environment.put("HOME", value);
    const named = followedHome(kind, &environment);
    const source = proposedSource(kind, named);
    const proposal: Proposal = if (source == .isolated)
        .{ .candidate = .{ .place = .{ .isolated = try isolatedDirectory(allocator, core) } } }
    else
        try propose(testing.io, allocator, source, named, answerFrom(&environment));
    return switch (proposal) {
        .candidate => |candidate| {
            defer allocator.free(candidate.place.path());
            defer if (candidate.elsewhere) |elsewhere| elsewhere.deinit(allocator);
            return judge(testing.io, allocator, candidate.place, places, volume.kindOf);
        },
        .refused => |resolution| resolution,
    };
}

const Disk = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn init(directories: []const []const u8) !Disk {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for (directories) |name| try tmp.dir.createDirPath(testing.io, name);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
        return .{ .tmp = tmp, .arena = arena, .root = root };
    }

    fn deinit(self: *Disk) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// With the platform's separators, as the environment would have it.
    fn path(self: *Disk, names: []const []const u8) ![]const u8 {
        const relative = try std.fs.path.join(self.arena.allocator(), names);
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, relative });
    }

    /// A link to a directory; a junction on Windows, which needs no privilege.
    /// The name goes through the platform's join: cmd reads `/` as a switch.
    fn link(self: *Disk, target: []const u8, names: []const []const u8) !void {
        const name = try std.fs.path.join(self.arena.allocator(), names);
        if (builtin.os.tag != .windows) return self.tmp.dir.symLink(testing.io, target, name, .{ .is_directory = true });
        const result = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ "cmd.exe", "/d", "/c", "mklink", "/J", name, target },
            .cwd = .{ .path = self.root },
            .create_no_window = true,
        });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        try testing.expect(result.term == .exited and result.term.exited == 0);
    }
};

const Fields = struct { source: ?Source, reason: ?Reason, origin: ?log.Origin };

test "shared sessions: without memory to decide with nothing is looked at and nothing handed over" {
    const Never = struct {
        var asked: bool = false;
        fn judgeNever(allocator: std.mem.Allocator, _: std.Io, candidate: Candidate, _: Places) std.mem.Allocator.Error!Resolution {
            asked = true;
            return .refused(allocator, candidate, .unresolved, null);
        }
    };
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("METASK_HOME", "/metask");
    var records: log.testing.Records = .{};
    try testing.expect(Decision.begin(testing.failing_allocator, testing.io, .{
        .kind = .release,
        .environment = &environment,
        .describe = answerFrom(&environment),
        .core_directory = "/data/agentcore",
        .data_root = "/data",
        .sink = records.sink(),
        .judge_fn = Never.judgeNever,
    }) == null);
    try testing.expect(!Never.asked);
    try testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"app.shared_sessions_resolved", .warn, Fields{ .source = null, .reason = .unresolved, .origin = .environment });
}

test "shared sessions: the disk is looked at beside the window, and the answer is kept" {
    var disk = try Disk.init(&.{ "data", "home" });
    defer disk.deinit();
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", try disk.path(&.{"home"}));
    var records: log.testing.Records = .{};
    const decision = Decision.begin(testing.allocator, testing.io, .{
        .kind = .release,
        .environment = &environment,
        .describe = answerFrom(&environment),
        .core_directory = "/data/agentcore",
        .data_root = try disk.path(&.{"data"}),
        .sink = records.sink(),
        .limit_ms = 60_000,
    }).?;
    const settled = decision.settle();
    try testing.expectEqualStrings(try disk.path(&.{ "home", ".metask", "sessions" }), settled.directory().?);
    try testing.expect(settled == decision.settle());
    const handed = Decision.settleShared(decision).?;
    try testing.expectEqualStrings(settled.directory().?, handed.given);
    // Whoever keeps the model from reading it unasked has both its names.
    try testing.expectEqualStrings(handed.given, decision.directoryNames().named.?);
    try testing.expectEqualStrings(handed.place(), decision.directoryNames().real.?);
    try testing.expectEqual(settled.outcome.shared.closed.ptr, @as([*]const []u8, @ptrCast(handed.closed.ptr)));
    try testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"app.shared_sessions_resolved", .info, Fields{ .source = .user_default, .reason = null, .origin = null });
    // Nothing was created.
    try testing.expectError(error.FileNotFound, disk.tmp.dir.access(testing.io, "home/.metask", .{}));
    waitForThread(decision);
    decision.release();
}

/// Until the decision's thread has let go, so that the test may end.
pub fn waitForThread(decision: *Decision) void {
    while (decision.holders.load(.acquire) != 1) std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
}

test "shared sessions: whether new Tasks are shared is the person's to say, and changes nothing of the directory" {
    const fs_engine = @import("metawork_fs_engine");
    const config_file = @import("config_file");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var engine: fs_engine.Engine = undefined;
    engine.init(testing.io);
    defer engine.deinit();
    const data = try config_file.testing.Directory.of(tmp.dir);
    var store = app_settings.openForTest(engine.files(0), data.path(), null);
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    for ([_]bool{ true, false }) |local| {
        errdefer std.debug.print("on this machine's own disk: {}\n", .{local});
        HeldDisk.reset();
        const decision = Decision.begin(testing.allocator, testing.io, .{
            .kind = .development,
            .environment = &environment,
            .core_directory = "/data/agentcore",
            .data_root = "/data",
            .sink = null,
            .limit_ms = 60_000,
            .judge_fn = HeldDisk.judgeHeld,
        }).?;
        defer {
            HeldDisk.tell(decision, local);
            decision.release();
        }
        var sharing: ForNewTasks = .{ .decision = decision, .settings = &store };
        // Turned off, nobody waits for a disk that does not answer, and it is
        // said at once.
        try store.commit(.{ .share_new_tasks = false });
        try testing.expect(ForNewTasks.root(&sharing) == null);
        try testing.expectEqual(.turned_off, sharing.notShared().?.reason);
        try testing.expect(ForNewTasks.directory(&sharing).expected != null);
        HeldDisk.tell(decision, local);
        try testing.expect(ForNewTasks.root(&sharing) == null);
        const off = sharing.notShared().?;
        try testing.expectEqual(.turned_off, off.reason);
        // What is shared already goes on: the directory is what it was.
        if (local) try testing.expectEqualStrings(decision.directoryNames().shown().?, off.path.?) else try testing.expect(off.path == null);
        try testing.expectEqual(local, Decision.settleShared(decision) != null);
        try testing.expectEqual(local, Decision.watchedRoot(decision) != null);
        if (Decision.settleShared(decision)) |handed| try testing.expectEqualStrings(handed.given, ForNewTasks.directory(&sharing).named.?);
        // Turned on, what was found out counts, from the next Task on.
        try store.commit(.{ .share_new_tasks = true });
        try testing.expectEqual(local, ForNewTasks.root(&sharing) != null);
        const on = sharing.notShared();
        if (local) try testing.expect(on == null) else try testing.expectEqual(.network_path, on.?.reason);
    }
}

/// A disk that answers only when a test lets it.
pub const HeldDisk = struct {
    var asked: std.Io.Event = .unset;
    var answer: std.Io.Event = .unset;
    /// Whether it then turns out to be this machine's own.
    var local: bool = true;

    fn reset() void {
        asked = .unset;
        answer = .unset;
        local = true;
    }

    /// A window on such a disk, which goes on without it after a moment.
    pub fn begin(environment: *const std.process.Environ.Map) *Decision {
        reset();
        return Decision.begin(testing.allocator, testing.io, .{
            .kind = .development,
            .environment = environment,
            .core_directory = "/data/agentcore",
            .data_root = "/data",
            .sink = null,
            .limit_ms = 20,
            .judge_fn = judgeHeld,
        }).?;
    }

    /// Returns once the decision has it. Again, or later, it does nothing.
    pub fn tell(decision: *Decision, is_local: bool) void {
        if (!answer.isSet()) local = is_local;
        answer.set(testing.io);
        waitForThread(decision);
    }

    fn judgeHeld(allocator: std.mem.Allocator, io: std.Io, candidate: Candidate, _: Places) std.mem.Allocator.Error!Resolution {
        asked.set(io);
        answer.waitUncancelable(io);
        if (!local) return .refused(allocator, candidate, .network_path, candidate.path());
        const directory = try allocator.dupe(u8, candidate.path());
        errdefer allocator.free(directory);
        return .{ .source = candidate, .outcome = .{ .shared = .{ .directory = directory, .closed = try patternsFor(allocator, directory, directory) } } };
    }
};

test "shared sessions: a disk that does not answer in time is not shared, and its late answer changes nothing until it is adopted" {
    HeldDisk.reset();
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    const asked_for = if (builtin.os.tag == .windows) "Z:\\gone" else "/Volumes/gone";
    try environment.put("METASK_HOME", asked_for);
    var records: log.testing.Records = .{};
    const decision = Decision.begin(testing.allocator, testing.io, .{
        .kind = .release,
        .environment = &environment,
        .describe = answerFrom(&environment),
        .core_directory = "/data/agentcore",
        .data_root = "/data",
        .sink = records.sink(),
        .limit_ms = 20,
        .judge_fn = HeldDisk.judgeHeld,
    }).?;
    // The window went on: the thread is where the disk holds it.
    HeldDisk.asked.waitUncancelable(testing.io);
    // The first execution process is started without the directory.
    try testing.expect(Decision.settleShared(decision) == null);
    const settled = decision.settle();
    try testing.expectEqual(Reason.unresolved, settled.reason().?);
    const wanted = try std.fs.path.join(testing.allocator, &.{ asked_for, "sessions" });
    defer testing.allocator.free(wanted);
    try testing.expectEqualStrings(wanted, settled.outcome.unavailable.path.?);
    // Tasks may be in it: it is named, though not where it really is.
    try testing.expectEqualStrings(wanted, decision.directoryNames().named.?);
    try testing.expect(decision.directoryNames().real == null);
    // On Windows its letter is no disk of this machine: what is on a share may be
    // in it.
    try testing.expectEqual(builtin.os.tag == .windows, decision.directoryNames().maybe_share);

    HeldDisk.answer.set(testing.io);
    waitForThread(decision);
    // And so is the next one.
    try testing.expect(Decision.settleShared(decision) == null);
    try testing.expect(settled == decision.settle());
    try testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"app.shared_sessions_resolved", .warn, Fields{ .source = .metask_home, .reason = .unresolved, .origin = .environment });

    // Its names count at once: that takes nothing from anybody.
    try testing.expect(decision.directoryNames().real != null);
    try testing.expect(!decision.directoryNames().maybe_share);
    // Then it counts for everything, and what was lent before is still there.
    const late = decision.lateAnswer().?;
    decision.adopt();
    decision.adopt();
    try testing.expect(late == decision.settle());
    try testing.expect(decision.lateAnswer() == null);
    try testing.expectEqualStrings(wanted, Decision.settleShared(decision).?.given);
    try testing.expectEqualStrings(Decision.newTaskRoot(decision).?, Decision.watchedRoot(decision).?);
    try testing.expectEqualStrings(wanted, settled.outcome.unavailable.path.?);
    try testing.expectEqual(@as(usize, 2), records.count);
    try records.expect(1, .@"app.shared_sessions_resolved", .info, Fields{ .source = .metask_home, .reason = null, .origin = null });
    decision.release();
}

test "shared sessions: a directory AgentCore did not name in time is known by METASK_HOME, or only expected, until it is named" {
    const Slow = struct {
        var answer: std.Io.Event = .unset;
        var path: ?[]const u8 = null;

        fn ask(_: ?*const anyopaque, allocator: std.mem.Allocator) agent.saved_session.DirectoriesError!agent.SessionDirectories {
            answer.waitUncancelable(testing.io);
            const encoded = std.json.Stringify.valueAlloc(allocator, .{
                .shared_sessions_root = .{ .path = path orelse return error.DirectoriesUnavailable, .source = "default_shared", .@"error" = null },
                .metacodes_sessions_root = .{ .path = null, .source = null, .@"error" = "NoStateRoot" },
                .unmoved_legacy_sessions = "none",
            }, .{}) catch return error.OutOfMemory;
            defer allocator.free(encoded);
            return agent.saved_session.decodeDirectories(allocator, encoded);
        }
    };
    const home = if (builtin.os.tag == .windows) "C:\\Users\\u" else "/home/u";
    const metask = if (builtin.os.tag == .windows) "D:\\metask" else "/drive/metask";
    const usual = try std.fs.path.join(testing.allocator, &.{ home, ".metask", "sessions" });
    defer testing.allocator.free(usual);
    const chosen = try std.fs.path.join(testing.allocator, &.{ metask, "sessions" });
    defer testing.allocator.free(chosen);
    for ([_]struct { named: ?[]const u8, home: ?[]const u8, says: bool }{
        .{ .named = null, .home = home, .says = true },
        .{ .named = null, .home = home, .says = false },
        .{ .named = null, .home = null, .says = false },
        .{ .named = metask, .home = home, .says = false },
        // Not a place anybody could keep out of.
        .{ .named = "metask", .home = home, .says = false },
    }, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        HeldDisk.reset();
        Slow.answer = .unset;
        Slow.path = if (case.says) usual else null;
        var environment = std.process.Environ.Map.init(testing.allocator);
        defer environment.deinit();
        if (case.named) |value| try environment.put("METASK_HOME", value);
        const decision = Decision.begin(testing.allocator, testing.io, .{
            .kind = .release,
            .environment = &environment,
            .describe = .{ .ask_fn = Slow.ask },
            .core_directory = "/data/agentcore",
            .user_home = case.home,
            .data_root = "/data",
            .sink = null,
            .limit_ms = 20,
            .judge_fn = HeldDisk.judgeHeld,
        }).?;
        defer {
            Slow.answer.set(testing.io);
            HeldDisk.tell(decision, true);
            decision.release();
        }
        // The first Run's process starts without it.
        try testing.expect(Decision.settleShared(decision) == null);
        const chose = case.named != null and std.fs.path.isAbsolute(case.named.?);
        for ([_]bool{ false, true }) |said| {
            if (said) {
                Slow.answer.set(testing.io);
                if (case.says) HeldDisk.asked.waitUncancelable(testing.io) else waitForThread(decision);
            }
            const given = decision.directoryNames();
            try testing.expect(given.real == null);
            if (chose or (said and case.says)) {
                try testing.expectEqualStrings(if (chose) chosen else usual, given.named.?);
                try testing.expect(given.expected == null);
            } else {
                try testing.expect(given.named == null);
                if (case.named == null and case.home != null)
                    try testing.expectEqualStrings(usual, given.expected.?)
                else
                    try testing.expect(given.expected == null);
            }
        }
        HeldDisk.answer.set(testing.io);
        waitForThread(decision);
    }
}

test "shared sessions: an answer past the limit counts when nobody had to do without it" {
    HeldDisk.reset();
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("METASK_HOME", if (builtin.os.tag == .windows) "Z:\\slow" else "/Volumes/slow");
    const decision = Decision.begin(testing.allocator, testing.io, .{
        .kind = .release,
        .environment = &environment,
        .describe = answerFrom(&environment),
        .core_directory = "/data/agentcore",
        .data_root = "/data",
        .sink = null,
        .limit_ms = 0,
        .judge_fn = HeldDisk.judgeHeld,
    }).?;
    HeldDisk.answer.set(testing.io);
    waitForThread(decision);
    try testing.expect(decision.settle().directory() != null);
    decision.release();
}

test "shared sessions: a window that leaves first leaves nothing behind" {
    HeldDisk.reset();
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("METASK_HOME", if (builtin.os.tag == .windows) "Z:\\gone" else "/Volumes/gone");
    var counted: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const decision = Decision.begin(counted.allocator(), testing.io, .{
        .kind = .release,
        .environment = &environment,
        .describe = answerFrom(&environment),
        .core_directory = "/data/agentcore",
        .data_root = "/data",
        .sink = null,
        .judge_fn = HeldDisk.judgeHeld,
    }).?;
    HeldDisk.asked.waitUncancelable(testing.io);
    decision.release();
    HeldDisk.answer.set(testing.io);
    // The thread frees what it held, the late answer included.
    while (@atomicLoad(usize, &counted.deallocations, .acquire) != @atomicLoad(usize, &counted.allocations, .acquire))
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
}

test "shared sessions: a METASK_HOME a development build only inherited is not followed" {
    const named = "/home/me/.metask";
    for ([_]struct { asked: ?[]const u8, follows: bool }{
        .{ .asked = null, .follows = false },
        .{ .asked = "", .follows = false },
        .{ .asked = "/work/metask", .follows = false },
        .{ .asked = named, .follows = true },
    }) |case| {
        var environment = std.process.Environ.Map.init(testing.allocator);
        defer environment.deinit();
        if (case.asked) |value| try environment.put("METAWORK_DEV_METASK_HOME", value);
        // Alone it says nothing: AgentCore would answer for another place.
        for (std.enums.values(app_identity.ArtifactKind)) |kind| try testing.expectEqual(null, followedHome(kind, &environment));
        try environment.put("METASK_HOME", named);
        try testing.expectEqual(case.follows, followedHome(.development, &environment) != null);
        try testing.expectEqualStrings(named, followedHome(.release, &environment).?);
        try testing.expectEqual(null, followedHome(.automation, &environment));
    }
    // However they are spelled, where the system takes any spelling for them.
    var spelled = std.process.Environ.Map.init(testing.allocator);
    defer spelled.deinit();
    for ([_][]const u8{ "Metask_Home", "MetaWork_Dev_Metask_Home" }) |name| try spelled.put(name, named);
    try testing.expectEqual(builtin.os.tag == .windows, followedHome(.development, &spelled) != null);
}

test "shared sessions: development keeps to a directory of its own unless it is asked to follow METASK_HOME, and automation always" {
    var disk = try Disk.init(&.{ "data", "home", "metask" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const places: Places = .{ .data_root = try disk.path(&.{"data"}), .installation = null };
    const home = try disk.path(&.{"home"});
    const metask = try disk.path(&.{"metask"});
    for ([_]app_identity.ArtifactKind{ .development, .automation }) |kind| {
        for ([_]?[]const u8{ null, "" }) |unset| {
            const own = try resolveNative(allocator, kind, unset, home, places);
            try testing.expectEqual(Source.isolated, own.source);
            try testing.expectEqualStrings(try disk.path(&.{ "data", "agentcore", "shared-sessions" }), own.directory().?);
        }
        // Whoever tests the application may have one set for themselves.
        const follows = kind == .development;
        const named = try resolveNative(allocator, kind, metask, home, places);
        try testing.expectEqual(if (follows) Source.metask_home else .isolated, named.source);
        try testing.expectEqualStrings(try if (follows) disk.path(&.{ "metask", "sessions" }) else disk.path(&.{ "data", "agentcore", "shared-sessions" }), named.directory().?);
    }
    const release = try resolveNative(allocator, .release, null, home, places);
    try testing.expectEqual(Source.user_default, release.source);
}

test "shared sessions: only the directory a build chose for itself may lie in the data directory" {
    var disk = try Disk.init(&.{ "data/agentcore/shared-sessions", "home" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const places: Places = .{ .data_root = try disk.path(&.{"data"}), .installation = null };
    const own = try disk.path(&.{ "data", "agentcore", "shared-sessions" });
    // The same path, character for character, from each source.
    try testing.expectEqualStrings(own, (try judge(testing.io, allocator, .{ .isolated = own }, places, onLocalDisk)).directory().?);
    try testing.expectEqual(Reason.overlaps_data, (try judge(testing.io, allocator, .{ .metask_home = own }, places, onLocalDisk)).reason().?);
    try testing.expectEqual(Reason.overlaps_data, (try judge(testing.io, allocator, .{ .user_default = own }, places, onLocalDisk)).reason().?);
    for ([_]app_identity.ArtifactKind{ .development, .release }) |kind| {
        const named = try resolveNative(allocator, kind, own, null, places);
        try testing.expectEqual(Source.metask_home, named.source);
        try testing.expectEqual(Reason.overlaps_data, named.reason().?);
    }
}

test "shared sessions: a directory that is, holds or lies in the data or the installation is not used" {
    var disk = try Disk.init(&.{ "sessions", "outer/sessions/data", "install/app/bin", "elsewhere", "home" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const elsewhere = try disk.path(&.{"elsewhere"});
    const install = try disk.path(&.{"install"});
    const cases = [_]struct { metask: []const u8, data: []const u8, installation: []const u8, expected: ?Reason }{
        // <root>/sessions is the data directory; holds it; lies in it.
        .{ .metask = disk.root, .data = try disk.path(&.{"sessions"}), .installation = install, .expected = .overlaps_data },
        .{ .metask = try disk.path(&.{"outer"}), .data = try disk.path(&.{ "outer", "sessions", "data" }), .installation = install, .expected = .overlaps_data },
        .{ .metask = try disk.path(&.{ "elsewhere", "deep", "not-there-yet" }), .data = elsewhere, .installation = install, .expected = .overlaps_data },
        .{ .metask = try disk.path(&.{ "install", "app" }), .data = elsewhere, .installation = install, .expected = .overlaps_installation },
        .{ .metask = install, .data = elsewhere, .installation = try disk.path(&.{ "install", "sessions" }), .expected = .overlaps_installation },
        // A neighbour whose name only starts the same.
        .{ .metask = try disk.path(&.{"elsewhere-too"}), .data = elsewhere, .installation = install, .expected = null },
        // It climbs out of a directory that does not exist: nowhere on POSIX,
        // while Windows drops the pair before it looks at the disk.
        .{ .metask = try disk.path(&.{ "missing", "..", "elsewhere" }), .data = elsewhere, .installation = install, .expected = if (builtin.os.tag == .windows) .overlaps_data else .unresolved },
        // And out of one that does.
        .{ .metask = try disk.path(&.{ "home", "..", "elsewhere" }), .data = elsewhere, .installation = install, .expected = .overlaps_data },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        const resolution = try resolveNative(allocator, .release, case.metask, null, .{ .data_root = case.data, .installation = case.installation });
        try testing.expectEqual(case.expected, resolution.reason());
        try testing.expectEqual(case.expected == null, resolution.directory() != null);
        // Settings can name what was refused.
        if (case.expected == null) continue;
        try testing.expectEqualStrings(try std.fs.path.join(allocator, &.{ case.metask, "sessions" }), resolution.outcome.unavailable.path.?);
        // Where it is stays known, and whether MetaWork's own Workspaces are in it.
        try testing.expectEqual(case.expected.? == .unresolved, resolution.outcome.unavailable.real == null);
        try testing.expectEqual(index < 2, resolution.outcome.unavailable.holds_data);
    }
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) {
        const spelled = try std.ascii.allocUpperString(allocator, try disk.path(&.{ "elsewhere", "not-there-yet" }));
        const resolution = try resolveNative(allocator, .release, spelled, null, .{ .data_root = elsewhere, .installation = null });
        try testing.expectEqual(Reason.overlaps_data, resolution.reason().?);
    }
}

test "shared sessions: links are compared by where they lead, and a linked .metask is used" {
    var disk = try Disk.init(&.{ "data", "home", "other-home", "moved", "elsewhere" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const places: Places = .{ .data_root = try disk.path(&.{"data"}), .installation = null };
    // Cleanup never walks through a junction: the links go first, also when
    // only one of them was made.
    defer if (builtin.os.tag == .windows) for ([_][]const u8{ "home/.metask", "other-home/.metask" }) |name|
        disk.tmp.dir.deleteDir(testing.io, name) catch {};
    try disk.link(try disk.path(&.{"moved"}), &.{ "home", ".metask" });
    try disk.link(try disk.path(&.{"data"}), &.{ "other-home", ".metask" });

    const linked = try resolveNative(allocator, .release, null, try disk.path(&.{"home"}), places);
    try testing.expectEqualStrings(try disk.path(&.{ "home", ".metask", "sessions" }), linked.directory().?);
    const into_data = try resolveNative(allocator, .release, null, try disk.path(&.{"other-home"}), places);
    try testing.expectEqual(Reason.overlaps_data, into_data.reason().?);

    // The write rules name the directory both ways.
    const patterns = linked.outcome.shared.closed;
    try testing.expectEqual(execution_host.max_sessions_closed, patterns.len);
    try testing.expectEqualStrings(try writePattern(allocator, builtin.os.tag, linked.directory().?), patterns[0]);
    const target = (try agent.permission_facts.finalName(allocator, try disk.path(&.{"moved"}))).?;
    try testing.expectEqualStrings(try std.fmt.allocPrint(allocator, "{s}/sessions/**", .{target}), patterns[1]);

    // Without a link there is one place and one rule.
    const plain = (try resolveNative(allocator, .release, try disk.path(&.{"moved"}), null, places)).outcome.shared.closed;
    try testing.expectEqual(@as(usize, 1), plain.len);
    try testing.expectEqualStrings(patterns[1], plain[0]);

    // Pointed elsewhere after the window looked, the execution process sees it.
    const handed: execution_host.SharedSessions = .{ .given = linked.directory().?, .closed = patterns };
    try testing.expect(try stillLeads(testing.io, allocator, handed));
    try disk.tmp.dir.createDirPath(testing.io, "moved/sessions");
    try testing.expect(try stillLeads(testing.io, allocator, handed));
    try testing.expect(!try stillLeads(testing.io, allocator, .{ .given = handed.given, .closed = patterns[0..1] }));
    if (builtin.os.tag == .windows) try disk.tmp.dir.deleteDir(testing.io, "home/.metask") else try disk.tmp.dir.deleteFile(testing.io, "home/.metask");
    try disk.link(try disk.path(&.{"elsewhere"}), &.{ "home", ".metask" });
    try testing.expect(!try stillLeads(testing.io, allocator, handed));
}

test "shared sessions: a place the system cannot tell is not shared" {
    var disk = try Disk.init(&.{ "data", "home", "closed-home", "gone" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const places: Places = .{ .data_root = try disk.path(&.{"data"}), .installation = null };
    // A link to what is not there: whoever makes that later decides where the
    // sessions go.
    try disk.link(try disk.path(&.{"gone"}), &.{ "home", ".metask" });
    try testing.expect((try resolveNative(allocator, .release, null, try disk.path(&.{"home"}), places)).directory() != null);
    try disk.tmp.dir.deleteDir(testing.io, "gone");
    const broken = try resolveNative(allocator, .release, null, try disk.path(&.{"home"}), places);
    try testing.expectEqual(Reason.unresolved, broken.reason().?);
    // A home that is a file: what is asked for in it is not merely absent.
    try disk.tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    const in_file = try resolveNative(allocator, .release, null, try disk.path(&.{"file"}), places);
    try testing.expectEqual(Reason.unresolved, in_file.reason().?);
    // A directory nobody may look into.
    if (builtin.os.tag == .windows or std.c.geteuid() == 0) return;
    const closed = try disk.path(&.{"closed-home"});
    var directory = try std.Io.Dir.openDirAbsolute(testing.io, closed, .{});
    defer directory.close(testing.io);
    try directory.setPermissions(testing.io, .fromMode(0));
    defer directory.setPermissions(testing.io, .fromMode(0o700)) catch {};
    const hidden = try resolveNative(allocator, .release, null, closed, places);
    try testing.expectEqual(Reason.unresolved, hidden.reason().?);
}

test "shared sessions: a new Task's directory and the one that is watched are the same, letter by letter" {
    var disk = try Disk.init(&.{ "data", "home", "moved/sessions" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    defer if (builtin.os.tag == .windows) disk.tmp.dir.deleteDir(testing.io, "home/.metask") catch {};
    try disk.link(try disk.path(&.{"moved"}), &.{ "home", ".metask" });
    const real = (try agent.permission_facts.finalName(allocator, try disk.path(&.{ "moved", "sessions" }))).?;
    const Spelled = struct {
        // As AgentCore has it on Windows, on any machine.
        fn windows(memory: std.mem.Allocator, _: std.Io, candidate: Candidate, _: Places) std.mem.Allocator.Error!Resolution {
            const given = "c:\\Users\\me\\.metask\\sessions";
            const closed = try memory.alloc([]u8, 1);
            errdefer memory.free(closed);
            closed[0] = try writePattern(memory, .windows, given);
            errdefer memory.free(closed[0]);
            return .{ .source = candidate, .outcome = .{ .shared = .{ .directory = try memory.dupe(u8, given), .closed = closed } } };
        }
    };
    for ([_]struct { judge_fn: Decision.JudgeFn, metask: ?[]const u8 = null, expected: []const u8 }{
        // `.metask` is a link: on Windows the separators differ as well.
        .{ .judge_fn = judgeOnDisk, .expected = real },
        .{ .judge_fn = judgeOnDisk, .metask = try disk.path(&.{ "home", ".metask" }), .expected = real },
        .{ .judge_fn = Spelled.windows, .expected = "C:/Users/me/.metask/sessions" },
    }) |case| {
        errdefer std.debug.print("expected {s}\n", .{case.expected});
        var environment = std.process.Environ.Map.init(testing.allocator);
        defer environment.deinit();
        try environment.put("HOME", try disk.path(&.{"home"}));
        if (case.metask) |value| try environment.put("METASK_HOME", value);
        const decision = Decision.begin(testing.allocator, testing.io, .{
            .kind = .release,
            .environment = &environment,
            .describe = answerFrom(&environment),
            .core_directory = "/data/agentcore",
            .data_root = try disk.path(&.{"data"}),
            .sink = null,
            .limit_ms = 60_000,
            .judge_fn = case.judge_fn,
        }).?;
        defer {
            waitForThread(decision);
            decision.release();
        }
        try testing.expectEqualStrings(case.expected, Decision.newTaskRoot(decision).?);
        try testing.expectEqualStrings(case.expected, Decision.watchedRoot(decision).?);
        // And the one the execution process looks at, and gives AgentCore.
        try testing.expectEqualStrings(case.expected, Decision.settleShared(decision).?.place());
    }
    try testing.expect(Decision.watchedRoot(null) == null);
}

test "shared sessions: one Windows path is one rule, however it is spelled" {
    const allocator = testing.allocator;
    for ([_][]const u8{ "c:\\Users\\me\\.metask\\sessions", "C:/Users/me/.metask/sessions", "C:\\Users/me\\.metask/sessions\\" }) |path| {
        const pattern = try writePattern(allocator, .windows, path);
        defer allocator.free(pattern);
        try testing.expectEqualStrings("C:/Users/me/.metask/sessions/**", pattern);
    }
    const posix = try writePattern(allocator, .macos, "/home/a\\b/.metask/sessions/");
    defer allocator.free(posix);
    try testing.expectEqualStrings("/home/a\\b/.metask/sessions/**", posix);
}

test "shared sessions: a directory whose every write rule cannot be given is not shared" {
    var disk = try Disk.init(&.{ "data", "home (work) [1]" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    var places: Places = .{ .data_root = try disk.path(&.{"data"}), .installation = null };
    const home = try disk.path(&.{"home (work) [1]"});
    const wanted = try disk.path(&.{ "home (work) [1]", ".metask", "sessions" });
    // What a rule carries as written is protected, and so shared.
    try testing.expectEqualStrings(wanted, (try resolveNative(allocator, .release, null, home, places)).directory().?);
    // The other rules leave no room for this directory's: with `Bash(**)`
    // around each, these take all but 16 bytes of AgentCore's 1 MiB.
    const words = try allocator.alloc([]const u8, 20);
    @memset(words, "x" ** 52_420);
    places.command_words = words;
    const crowded = try resolveNative(allocator, .release, null, home, places);
    try testing.expectEqual(Reason.write_rules_too_large, crowded.reason().?);
    try testing.expectEqualStrings(wanted, crowded.outcome.unavailable.path.?);
}

/// Whether a home named `name`, given or led to by a link, is refused because
/// no write rule covers it.
fn expectUncovered(name: []const u8) !void {
    var disk = try Disk.init(&.{ "data", "home", name });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const places: Places = .{ .data_root = try disk.path(&.{"data"}), .installation = null };
    const given = try resolveNative(allocator, .release, null, try disk.path(&.{name}), places);
    try testing.expectEqual(Reason.unsupported_path, given.reason().?);
    try testing.expectEqualStrings(try disk.path(&.{ name, ".metask", "sessions" }), given.outcome.unavailable.path.?);
    try disk.link(try disk.path(&.{name}), &.{ "home", ".metask" });
    const linked = try resolveNative(allocator, .release, null, try disk.path(&.{"home"}), places);
    try testing.expectEqual(Reason.unsupported_path, linked.reason().?);
}

test "shared sessions: no rule covers a directory with a backslash in its path" {
    // Between names on Windows, where it is the separator.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try expectUncovered("back\\slash");
}

test "shared sessions: a directory with a star in its path is shared, given or led to by a link" {
    // No Windows name has one.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var disk = try Disk.init(&.{ "data", "home", "star*" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const places: Places = .{ .data_root = try disk.path(&.{"data"}), .installation = null };
    const given = try resolveNative(allocator, .release, null, try disk.path(&.{"star*"}), places);
    try testing.expectEqualStrings(try disk.path(&.{ "star*", ".metask", "sessions" }), given.directory().?);
    try disk.link(try disk.path(&.{"star*"}), &.{ "home", ".metask" });
    const linked = try resolveNative(allocator, .release, null, try disk.path(&.{"home"}), places);
    try testing.expect(linked.directory() != null);
}

test "shared sessions: only this machine's own disk is shared" {
    var disk = try Disk.init(&.{ "data", "metask" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const places: Places = .{ .data_root = try disk.path(&.{"data"}), .installation = null };
    const path = try disk.path(&.{ "metask", "sessions" });
    const real = try std.fmt.allocPrint(allocator, "{s}/sessions", .{(try agent.permission_facts.finalName(allocator, try disk.path(&.{"metask"}))).?});
    const Answers = struct {
        var asked: []const u8 = "";
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        fn network(existing: []const u8) volume.Kind {
            @memcpy(buffer[0..existing.len], existing);
            asked = buffer[0..existing.len];
            return .network;
        }
        fn unknown(_: []const u8) volume.Kind {
            return .unknown;
        }
    };
    for (std.enums.values(Source)) |source| {
        const candidate: Candidate = switch (source) {
            inline else => |tag| @unionInit(Candidate, @tagName(tag), path),
        };
        const network = try judge(testing.io, allocator, candidate, places, Answers.network);
        try testing.expectEqual(Reason.network_path, network.reason().?);
        try testing.expectEqualStrings(path, network.outcome.unavailable.path.?);
        // The part that exists is asked about, on Windows the drive at first.
        if (builtin.os.tag != .windows) try testing.expectEqualStrings(try disk.path(&.{"metask"}), Answers.asked);
        const unknown = try judge(testing.io, allocator, candidate, places, Answers.unknown);
        try testing.expectEqual(Reason.unresolved, unknown.reason().?);
        // Where it really is stays known, refused by its letter or later.
        for ([_]Resolution{ network, unknown }) |refused| try testing.expectEqualStrings(real, refused.outcome.unavailable.real.?);
        try testing.expect((try judge(testing.io, allocator, candidate, places, onLocalDisk)).directory() != null);
    }
    // By its letter this disk is the machine's own, and a share has none.
    for ([_][]const u8{ path, "\\\\server\\share\\sessions" }) |own| try testing.expect(!maybeShare(own));
    // Both names reach whoever keeps the model from reading it.
    const Mapped = struct {
        fn judgeMapped(memory: std.mem.Allocator, io: std.Io, candidate: Candidate, known: Places) std.mem.Allocator.Error!Resolution {
            return judge(io, memory, candidate, known, Answers.network);
        }
    };
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("METASK_HOME", try disk.path(&.{"metask"}));
    const decision = Decision.begin(testing.allocator, testing.io, .{
        .kind = .release,
        .environment = &environment,
        .describe = answerFrom(&environment),
        .core_directory = "/data/agentcore",
        .data_root = places.data_root,
        .sink = null,
        .limit_ms = 60_000,
        .judge_fn = Mapped.judgeMapped,
    }).?;
    defer decision.release();
    waitForThread(decision);
    try testing.expectEqual(Reason.network_path, decision.settle().reason().?);
    try testing.expectEqualStrings(path, decision.directoryNames().named.?);
    try testing.expectEqualStrings(real, decision.directoryNames().real.?);
}

test "shared sessions: a directory that is or holds the data directory is not named, whatever else refuses it" {
    var disk = try Disk.init(&.{ "metask/sessions/data", "metask/sessions-old" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const Answers = struct {
        var kind: volume.Kind = undefined;
        fn answer(_: []const u8) volume.Kind {
            return kind;
        }
    };
    const path = try disk.path(&.{ "metask", "sessions" });
    for ([_]struct { data: []const u8, held: bool }{
        .{ .data = path, .held = true },
        .{ .data = try disk.path(&.{ "metask", "sessions", "data" }), .held = true },
        .{ .data = try disk.path(&.{ "metask", "sessions-old" }), .held = false },
    }) |case| for ([_]volume.Kind{ .network, .unknown }) |kind| {
        errdefer std.debug.print("{t}, data in {s}\n", .{ kind, case.data });
        Answers.kind = kind;
        const refused = try judge(testing.io, allocator, .{ .metask_home = path }, .{ .data_root = case.data, .installation = null }, Answers.answer);
        try testing.expectEqual(if (kind == .network) Reason.network_path else .unresolved, refused.reason().?);
        try testing.expectEqual(case.held, refused.outcome.unavailable.holds_data);
    };

    // While its disk does not answer, how both are spelled has to do. The
    // system and the environment need not agree on separators and case.
    const windows = builtin.os.tag == .windows;
    const metask = if (windows) "Z:\\Gone" else "/Volumes/gone";
    for ([_]struct { data: []const u8, held: bool }{
        .{ .data = if (windows) "z:/gone/sessions" else "/Volumes/gone/sessions", .held = true },
        .{ .data = if (windows) "z:/gone/sessions/MetaWork" else "/Volumes/gone/sessions/MetaWork", .held = true },
        .{ .data = if (windows) "z:/gone/sessions-old" else "/Volumes/gone/sessions-old", .held = false },
        .{ .data = if (windows) "z:/gone" else "/Volumes/gone", .held = false },
    }) |case| {
        errdefer std.debug.print("data in {s}\n", .{case.data});
        HeldDisk.reset();
        var environment = std.process.Environ.Map.init(testing.allocator);
        defer environment.deinit();
        try environment.put("METASK_HOME", metask);
        const decision = Decision.begin(testing.allocator, testing.io, .{
            .kind = .release,
            .environment = &environment,
            .describe = answerFrom(&environment),
            .core_directory = "/data/agentcore",
            .data_root = case.data,
            .sink = null,
            .limit_ms = 20,
            .judge_fn = HeldDisk.judgeHeld,
        }).?;
        // Also where this ends early: a thread left on the disk would go on in
        // the next test that has it answer.
        defer {
            HeldDisk.tell(decision, false);
            decision.release();
        }
        HeldDisk.asked.waitUncancelable(testing.io);
        // Nobody has asked for the conclusion yet, then without the disk, and
        // with an answer that does not say where it is.
        for ([_]enum { none, without, told }{ .none, .without, .told }) |known| {
            errdefer std.debug.print("known: {t}\n", .{known});
            switch (known) {
                .none => {},
                .without => _ = decision.settle(),
                .told => HeldDisk.tell(decision, false),
            }
            const given = decision.directoryNames();
            const name = if (known == .none) given.expected else given.named;
            try testing.expectEqual(case.held, name == null);
            try testing.expect(given.real == null);
        }
    }
}

test "shared sessions: a path the execution process cannot be given is not shared" {
    var disk = try Disk.init(&.{"data"});
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const places: Places = .{ .data_root = try disk.path(&.{"data"}), .installation = null };
    const long = try allocator.alloc(u8, execution_host.max_root_bytes + 1);
    @memset(long, 'x');
    const start = try disk.path(&.{"y"});
    @memcpy(long[0..start.len], start);
    // No single name is too long for the system: Windows takes 255 characters.
    for (long[start.len..], start.len..) |*byte, index| if (index % 200 == 0) {
        byte.* = std.fs.path.sep;
    };
    // The rule's own characters have to fit beside it.
    const fits = long[0 .. execution_host.max_root_bytes - 8];
    const taken = try judge(testing.io, allocator, .{ .metask_home = fits }, places, onLocalDisk);
    errdefer std.debug.print("not shared: {?t}\n", .{taken.reason()});
    try testing.expectEqualStrings(fits, taken.directory() orelse return error.NotShared);
    for ([_]Candidate{ .{ .isolated = long }, .{ .metask_home = long }, .{ .user_default = long } }) |candidate| {
        const refused = try judge(testing.io, allocator, candidate, places, onLocalDisk);
        try testing.expectEqual(Reason.path_too_long, refused.reason().?);
        try testing.expect(refused.directory() == null);
    }
}

test "shared sessions: what the environment does not settle is a reason, not a guess" {
    var disk = try Disk.init(&.{"data"});
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const places: Places = .{ .data_root = try disk.path(&.{"data"}), .installation = null };
    const nowhere = try resolveNative(allocator, .release, null, null, places);
    try testing.expectEqual(Source.user_default, nowhere.source);
    try testing.expectEqual(Reason.no_home, nowhere.reason().?);
    try testing.expect(nowhere.outcome.unavailable.path == null);
    const relative = try resolveNative(allocator, .release, "metask", disk.root, places);
    try testing.expectEqual(Source.metask_home, relative.source);
    try testing.expectEqual(Reason.not_absolute, relative.reason().?);
    try testing.expectEqualStrings("metask", relative.outcome.unavailable.path.?);
    if (builtin.os.tag != .windows) {
        // MetaCodes would use this one, so the default would be a second place.
        for ([_]app_identity.ArtifactKind{ .development, .release }) |kind| {
            const bytes = try resolveNative(allocator, kind, "/not-utf8-\xff", disk.root, places);
            try testing.expectEqual(Source.metask_home, bytes.source);
            try testing.expectEqual(Reason.not_utf8, bytes.reason().?);
            try testing.expect(bytes.outcome.unavailable.path == null);
        }
    } else {
        const share = try resolveNative(allocator, .release, "\\\\server\\share", null, places);
        try testing.expectEqual(Reason.network_path, share.reason().?);
        try testing.expectEqualStrings("\\\\server\\share\\sessions", share.outcome.unavailable.path.?);
    }
}

/// AgentCore giving one fixed answer; null cannot answer.
fn answering(encoded: *const ?[]const u8) Describe {
    const Fixed = struct {
        fn ask(context: ?*const anyopaque, allocator: std.mem.Allocator) agent.saved_session.DirectoriesError!agent.SessionDirectories {
            const answer: *const ?[]const u8 = @ptrCast(@alignCast(context.?));
            return agent.saved_session.decodeDirectories(allocator, answer.* orelse return error.DirectoriesUnavailable);
        }
    };
    return .{ .context = encoded, .ask_fn = Fixed.ask };
}

test "shared sessions: an answer that does not settle it is not shared" {
    const allocator = testing.allocator;
    const relative =
        \\{"shared_sessions_root":{"path":"home/.metask/sessions","source":"default_shared","error":null},
        \\ "metacodes_sessions_root":{"path":null,"source":null,"error":"NoStateRoot"},"unmoved_legacy_sessions":"none"}
    ;
    const cases = [_]struct { answer: ?[]const u8, named: ?[]const u8, reason: Reason, path: ?[]const u8 }{
        .{ .answer = null, .named = null, .reason = .unresolved, .path = null },
        .{ .answer = null, .named = "/metask", .reason = .unresolved, .path = "/metask" },
        .{ .answer = "{}", .named = null, .reason = .unresolved, .path = null },
        .{ .answer = relative, .named = null, .reason = .not_absolute, .path = "home/.metask/sessions" },
        // METASK_HOME is set here and AgentCore did not see it.
        .{ .answer = relative, .named = "/metask", .reason = .unresolved, .path = "home/.metask/sessions" },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        const source: Source = if (case.named != null) .metask_home else .user_default;
        const proposal = try propose(testing.io, allocator, source, case.named, answering(&case.answer));
        var refused = proposal.refused;
        defer refused.deinit(allocator);
        try testing.expectEqual(source, refused.source);
        try testing.expectEqual(case.reason, refused.reason().?);
        if (case.path) |path| try testing.expectEqualStrings(path, refused.outcome.unavailable.path.?) else try testing.expect(refused.outcome.unavailable.path == null);
    }
}

test "shared sessions: evidence that MetaCodes is elsewhere keeps new Tasks out and the directory in use" {
    var disk = try Disk.init(&.{ "data", "home/.metask/sessions", "other" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    const home = try disk.path(&.{"home"});
    const shared = try disk.path(&.{ "home", ".metask", "sessions" });
    const other = try disk.path(&.{"other"});
    const linked = try disk.path(&.{"linked"});
    defer if (builtin.os.tag == .windows) disk.tmp.dir.deleteDir(testing.io, "linked") catch {};
    try disk.link(shared, &.{"linked"});
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    const InUse = struct { state: []const u8, path: ?[]const u8 };
    const cases = [_]struct { in_use: ?InUse, reason: ?Reason = null, path: ?[]const u8 = null }{
        // Not knowing is no evidence, nor is an AgentCore that does not say.
        .{ .in_use = null },
        .{ .in_use = .{ .state = "unknown", .path = null } },
        .{ .in_use = .{ .state = "confirmed", .path = shared } },
        .{ .in_use = .{ .state = "unverified", .path = shared } },
        .{ .in_use = .{ .state = "unverified", .path = linked } },
        .{ .in_use = .{ .state = "confirmed", .path = other }, .reason = .metacodes_elsewhere, .path = other },
        .{ .in_use = .{ .state = "unverified", .path = other }, .reason = .metacodes_elsewhere, .path = other },
        .{ .in_use = .{ .state = "fallback", .path = other }, .reason = .metacodes_fell_back, .path = other },
        .{ .in_use = .{ .state = "fallback", .path = null }, .reason = .metacodes_fell_back },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        const root = .{ .path = shared, .source = "default_shared", .@"error" = @as(?[]const u8, null) };
        const answer: ?[]const u8 = if (case.in_use) |in_use|
            try std.json.Stringify.valueAlloc(allocator, .{ .shared_sessions_root = root, .metacodes_sessions_root = root, .metacodes_sessions_in_use = in_use, .unmoved_legacy_sessions = "none" }, .{})
        else
            try std.json.Stringify.valueAlloc(allocator, .{ .shared_sessions_root = root, .metacodes_sessions_root = root, .unmoved_legacy_sessions = "none" }, .{});
        var records: log.testing.Records = .{};
        const decision = Decision.begin(testing.allocator, testing.io, .{
            .kind = .release,
            .environment = &environment,
            .describe = answering(&answer),
            .core_directory = "/data/agentcore",
            .data_root = try disk.path(&.{"data"}),
            .sink = records.sink(),
            .limit_ms = 60_000,
        }).?;
        defer {
            waitForThread(decision);
            decision.release();
        }
        switch (decision.newTasks()) {
            .shared => try testing.expect(case.reason == null),
            .not_shared => |not_shared| {
                try testing.expectEqual(case.reason.?, not_shared.reason);
                if (case.path) |path| try testing.expectEqualStrings(path, not_shared.path.?) else try testing.expect(not_shared.path == null);
            },
        }
        // Settings shows what is evidence, and nothing without it.
        const shown = decision.shownReason();
        if (case.reason) |reason| {
            try testing.expectEqualStrings(@tagName(reason), @tagName(shown.?.reason));
            if (case.path) |path| try testing.expectEqualStrings(path, shown.?.path.?) else try testing.expect(shown.?.path == null);
        } else try testing.expect(shown == null);
        // The execution process gets the directory and its rules either way.
        const handed = Decision.settleShared(decision).?;
        try testing.expectEqualStrings(shared, handed.given);
        try testing.expect(handed.closed.len > 0);
        try testing.expect(decision.settle().reason() == null);
        try records.expect(0, .@"app.shared_sessions_resolved", if (case.reason == null) .info else .warn, Fields{
            .source = .user_default,
            .reason = case.reason,
            .origin = if (case.reason == null) null else .environment,
        });
    }
    // Without a usable directory new Tasks have the same reason as the rest.
    const answer: ?[]const u8 = null;
    const refused = (try propose(testing.io, allocator, .user_default, null, answering(&answer))).refused;
    try testing.expectEqual(Reason.unresolved, refused.newTasks().not_shared.reason);
}

test "shared sessions: the window is told once there is a reason to show, and waits for none" {
    const Wakes = struct {
        count: std.atomic.Value(u32) = .init(0),

        fn notify(context: ?*anyopaque) agent.EventReadyNotification {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.count.fetchAdd(1, .acq_rel);
            return .scheduled;
        }
    };
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    const own = try isolatedDirectory(testing.allocator, "/data/agentcore");
    defer testing.allocator.free(own);
    // Every reason is shown, as what a person can do about it.
    const Shown = product_control.NewTasksNotShared.Reason;
    for ([_]struct { Reason, Shown }{
        .{ .network_path, .network_path },
        .{ .unresolved, .cannot_open },
        .{ .no_home, .no_home },
        .{ .not_absolute, .not_absolute },
        .{ .not_utf8, .path_unusable },
        .{ .unsupported_path, .path_unusable },
        .{ .write_rules_too_large, .path_unusable },
        .{ .path_too_long, .path_unusable },
        .{ .overlaps_data, .overlaps_metawork },
        .{ .overlaps_installation, .overlaps_metawork },
    }) |case| {
        errdefer std.debug.print("reason {t}\n", .{case[0]});
        const SlowDisk = struct {
            var answer: std.Io.Event = .unset;
            var reason: Reason = undefined;

            fn judgeLater(allocator: std.mem.Allocator, io: std.Io, candidate: Candidate, _: Places) std.mem.Allocator.Error!Resolution {
                answer.waitUncancelable(io);
                return .refused(allocator, candidate, reason, candidate.path());
            }
        };
        SlowDisk.answer = .unset;
        SlowDisk.reason = case[0];
        const decision = Decision.begin(testing.allocator, testing.io, .{
            .kind = .development,
            .environment = &environment,
            .core_directory = "/data/agentcore",
            .data_root = "/data",
            .sink = null,
            .limit_ms = 60_000,
            .judge_fn = SlowDisk.judgeLater,
        }).?;
        var wakes: Wakes = .{};
        defer {
            decision.notify(null);
            SlowDisk.answer.set(testing.io);
            waitForThread(decision);
            decision.release();
        }
        decision.notify(.{ .context = &wakes, .notify_fn = Wakes.notify });
        try testing.expect(decision.shownReason() == null);
        try testing.expect(decision.directoryNames().named == null);
        try testing.expectEqualStrings(own, decision.directoryNames().expected.?);
        try testing.expectEqual(0, wakes.count.load(.acquire));
        SlowDisk.answer.set(testing.io);
        waitForThread(decision);
        // MetaCodes may use a directory MetaWork does not. Without a full path
        // there is nothing to keep out of.
        const given = decision.directoryNames();
        switch (case[0]) {
            .no_home, .not_absolute, .not_utf8 => try testing.expect(given.named == null),
            else => try testing.expectEqualStrings(own, given.named.?),
        }
        try testing.expect(given.expected == null);
        try testing.expect(decision.directoryNames().real == null);
        try testing.expectEqual(1, wakes.count.load(.acquire));
        const shown = decision.shownReason().?;
        try testing.expectEqual(case[1], shown.reason);
        try testing.expectEqualStrings(own, shown.path.?);
    }
}

test "shared sessions: AgentCore answers for this process as the tests' stand-in does" {
    var environment = try testing.environ.createMap(testing.allocator);
    defer environment.deinit();
    // The stand-in knows only HOME; on Windows AgentCore knows more places.
    if (builtin.os.tag == .windows and namedHome(&environment) == null) return error.SkipZigTest;
    var told = try agent.describeSessionDirectories(testing.allocator);
    defer told.deinit();
    const stand_in = answerFrom(&environment);
    var expected = try stand_in.ask_fn(stand_in.context, testing.allocator);
    defer expected.deinit();
    try testing.expectEqualDeep(expected.shared, told.shared);
}

test "shared sessions: the installation is what an uninstall takes away" {
    var disk = try Disk.init(&.{ "Programs/MetaWork/app/bin", "portable/app/bin", "loose/bin", "MetaWork.app/Contents/MacOS" });
    defer disk.deinit();
    const allocator = disk.arena.allocator();
    try disk.tmp.dir.writeFile(testing.io, .{ .sub_path = "Programs/MetaWork/app/native-install.json", .data = "{}" });
    for ([_]struct { std.Target.Os.Tag, []const []const u8, []const []const u8 }{
        .{ .windows, &.{ "Programs", "MetaWork", "app", "bin" }, &.{ "Programs", "MetaWork" } },
        .{ .windows, &.{ "portable", "app", "bin" }, &.{ "portable", "app", "bin" } },
        .{ .windows, &.{ "loose", "bin" }, &.{ "loose", "bin" } },
        .{ .macos, &.{ "MetaWork.app", "Contents", "MacOS" }, &.{"MetaWork.app"} },
        .{ .macos, &.{ "loose", "bin" }, &.{ "loose", "bin" } },
    }) |case|
        try testing.expectEqualStrings(try disk.path(case[2]), try installationOf(allocator, testing.io, case[0], try disk.path(case[1])));
}
