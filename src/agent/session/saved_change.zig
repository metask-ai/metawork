//! Renaming, archiving and deleting a saved Session that is not open here.
//! AgentCore takes the Session's lock for each, so nobody else has it then.
//!
//! AgentCore answers "no such session" also when it cannot reach the
//! directory it looks in. Here that answer comes only with the directory seen
//! to be there, and the same one the Session was saved in.

const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("metask_agentcore");
const saved_session = @import("saved_session.zig");
const shared_access = @import("shared_access.zig");
const permission_facts = @import("permission_facts.zig");
const wire = sdk.types;

pub const Id = [24]u8;

/// AgentCore's name of one version of a Conversation, by value.
pub const Version = struct {
    pub const max_bytes = 256;
    bytes: [max_bytes]u8 = @splat(0),
    len: u16 = 0,

    pub fn of(text: []const u8) ?Version {
        if (text.len == 0 or text.len > max_bytes) return null;
        var self: Version = .{ .len = @intCast(text.len) };
        @memcpy(self.bytes[0..text.len], text);
        return self;
    }

    pub fn slice(self: *const Version) []const u8 {
        return self.bytes[0..@min(self.len, max_bytes)];
    }
};

pub const Place = struct {
    /// The Task's own directory. AgentCore finds a Session by it.
    cwd: []const u8,
    id: Id,
};

pub const Target = struct {
    place: Place,
    /// The shared directory the Session was saved in.
    root: []const u8,
};

pub const Rename = struct {
    title: []const u8,
    /// Whose title is left there instead of this one.
    yields_to: YieldsTo,

    pub const YieldsTo = enum {
        nobody,
        /// One a person gave.
        user,
        /// Also one the model gave.
        anyone,
    };
};

/// A title the Session was given, by value.
pub const Title = struct {
    pub const max_bytes = shared_access.max_title_bytes;
    bytes: [max_bytes]u8 = @splat(0),
    len: u16 = 0,
    by_user: bool,

    pub fn of(text: []const u8, by_user: bool) ?Title {
        if (text.len == 0 or text.len > max_bytes) return null;
        var self: Title = .{ .len = @intCast(text.len), .by_user = by_user };
        @memcpy(self.bytes[0..text.len], text);
        return self;
    }

    pub fn slice(self: *const Title) []const u8 {
        return self.bytes[0..@min(self.len, max_bytes)];
    }
};

pub const Change = union(enum) {
    rename: Rename,
    set_archived: bool,
    /// Only while the Conversation is still this version. Never left out, so
    /// that nothing unseen is deleted.
    delete: Version,
};

/// The first AgentCore that compares the version. An earlier one does not
/// know the field and deletes whatever is there.
const compares_version_since = 38;

pub const Outcome = union(enum) {
    done,
    /// Not there, in a directory that is. `deleted`: AgentCore keeps a mark
    /// that somebody deleted it. Without that it may be the directory.
    missing: struct { deleted: bool },
    in_use,
    handing_over,
    /// Nothing was deleted. The version there now, when AgentCore named it.
    content_changed: ?Version,
    /// Nothing was written: the Session has this title, which the one asked for
    /// yields to.
    titled: Title,
    newer_format,
    /// A Run, or the opening of the Session, is in the way.
    busy,
    root_unavailable,
    root_moved,
    /// `cwd` is gone.
    workspace_missing,
    /// Refused, with nothing changed.
    failed,
    /// It may or may not have happened.
    unknown,

    /// The answer of an execution process that is gone: it may have died
    /// after AgentCore did it.
    pub const link_unreachable: std.meta.Tag(Outcome) = .unknown;
};

/// Makes one change. `configured` is the shared directory AgentCore was given;
/// null when it was given none, and then it is never asked: it would look
/// wherever the environment says.
pub fn perform(
    allocator: std.mem.Allocator,
    io: std.Io,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    configured: ?[]const u8,
    target: Target,
    change: Change,
) std.mem.Allocator.Error!Outcome {
    const directory = configured orelse return .root_unavailable;
    switch (try rootState(allocator, io, directory, target.root)) {
        .usable => {},
        .unavailable => return .root_unavailable,
        .moved => return .root_moved,
    }
    if (change == .delete and api.raw.abi_revision < compares_version_since) return .failed;
    const request = try requestJson(allocator, target.place, change);
    defer allocator.free(request);
    if (change == .rename) if (try titledBefore(allocator, api, runtime, target.place, change.rename)) |outcome| return outcome;
    const transcript = api.transcript();
    const function = switch (change) {
        .rename => transcript.renameSession(),
        .set_archived => transcript.setArchived(),
        .delete => transcript.deleteSession(),
    };
    var reply = try saved_session.call(allocator, api, function, @as(?*wire.RuntimeHandle, runtime), request);
    defer reply.deinit(allocator);
    const outcome = try outcomeOf(allocator, &reply);
    if (outcome != .missing) return outcome;
    // The directory may have gone while AgentCore looked.
    switch (try rootState(allocator, io, directory, target.root)) {
        .usable => {},
        .unavailable => return .root_unavailable,
        .moved => return .root_moved,
    }
    return .{ .missing = .{ .deleted = try wasDeleted(allocator, api, runtime, target.place) } };
}

/// What the title there now says of writing another; null when it may be
/// written. AgentCore writes a title over whatever is there, so this is asked
/// last of all: only while nobody has the Session open can another application
/// still give one in between.
pub fn titledBefore(allocator: std.mem.Allocator, api: sdk.Api, runtime: *wire.RuntimeHandle, place: Place, rename: Rename) std.mem.Allocator.Error!?Outcome {
    if (rename.yields_to == .nobody) return null;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const looked = try shared_access.look(arena.allocator(), api, runtime, .{ .workspace = place.cwd, .session_ids = &.{&place.id} }) orelse return .unknown;
    return switch (looked[0]) {
        // AgentCore says so itself, and why.
        .absent => null,
        .present => |present| goesBefore(rename, present.title, present.title_by_user),
    };
}

fn goesBefore(rename: Rename, there: ?[]const u8, by_user: bool) ?Outcome {
    const title = there orelse return null;
    switch (rename.yields_to) {
        .nobody => return null,
        .user => if (!by_user) return null,
        .anyone => {},
    }
    if (std.mem.eql(u8, title, rename.title)) return .done;
    return .{ .titled = Title.of(title, by_user) orelse return null };
}

fn requestJson(allocator: std.mem.Allocator, place: Place, change: Change) std.mem.Allocator.Error![]u8 {
    return switch (change) {
        .rename => |rename| std.json.Stringify.valueAlloc(allocator, .{ .cwd = place.cwd, .session_id = @as([]const u8, &place.id), .custom_title = rename.title }, .{}),
        .set_archived => |archived| std.json.Stringify.valueAlloc(allocator, .{ .cwd = place.cwd, .session_id = @as([]const u8, &place.id), .archived = archived }, .{}),
        .delete => |*version| std.json.Stringify.valueAlloc(allocator, .{ .cwd = place.cwd, .session_id = @as([]const u8, &place.id), .expected_content_id = version.slice() }, .{}),
    } catch return error.OutOfMemory;
}

/// AgentCore's answer in these words. `missing` says nothing yet of a
/// deletion.
pub fn outcomeOf(allocator: std.mem.Allocator, reply: *const saved_session.Reply) std.mem.Allocator.Error!Outcome {
    const refused = switch (reply.*) {
        .ok => return .done,
        .contract_violation => return .unknown,
        .refused => |*refused| refused,
    };
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const kind = try refused.kind(arena.allocator()) orelse "";
    // One status says that somebody has the Session and that somebody had it.
    if (std.mem.eql(u8, kind, "content_changed")) return .{ .content_changed = try versionIn(arena.allocator(), refused.body) };
    if (std.mem.eql(u8, kind, "session_not_found")) return .{ .missing = .{ .deleted = false } };
    if (std.mem.eql(u8, kind, "invalid_cwd")) return .workspace_missing;
    return switch (refused.refusal) {
        .in_use => .in_use,
        .handing_over => .handing_over,
        .newer_format => .newer_format,
        .superseded => .failed,
        .other => if (refused.status_code == wire.STATUS_BUSY) .busy else .failed,
    };
}

fn versionIn(arena: std.mem.Allocator, body: []const u8) std.mem.Allocator.Error!?Version {
    const Body = struct { content_id: []const u8 };
    const parsed = std.json.parseFromSliceLeaky(Body, arena, body, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    return Version.of(parsed.content_id);
}

/// Whether AgentCore says that somebody deleted a Session. What it does not
/// say, or cannot be asked, is no deletion.
fn wasDeleted(allocator: std.mem.Allocator, api: sdk.Api, runtime: *wire.RuntimeHandle, place: Place) std.mem.Allocator.Error!bool {
    const ids = [_][]const u8{&place.id};
    const request = std.json.Stringify.valueAlloc(allocator, .{ .cwd = place.cwd, .session_ids = @as([]const []const u8, &ids) }, .{}) catch return error.OutOfMemory;
    defer allocator.free(request);
    var reply = try saved_session.call(allocator, api, api.transcript().sessionOccupancy(), @as(?*wire.RuntimeHandle, runtime), request);
    defer reply.deinit(allocator);
    if (reply != .ok) return false;
    return deletedIn(allocator, reply.ok);
}

fn deletedIn(allocator: std.mem.Allocator, encoded: []const u8) std.mem.Allocator.Error!bool {
    const Answer = struct { sessions: []const struct { exists: bool, deleted: bool = false } };
    const parsed = std.json.parseFromSlice(Answer, allocator, encoded, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    defer parsed.deinit();
    const sessions = parsed.value.sessions;
    return sessions.len == 1 and !sessions[0].exists and sessions[0].deleted;
}

/// Whether two paths are spelled the same. That answers without the disk; when
/// they are not, only `sameDirectory` can tell.
pub fn spelledAlike(one: []const u8, other: []const u8) bool {
    return std.mem.eql(u8, one, other);
}

pub const Same = enum { yes, no, unsaid };

/// Whether `saved_in` leads to the shared directory `in_use`. A Task keeps the
/// real path of the day it was made, and a directory moved since with a link
/// left in its place is still the same. The one comparison of a stored path
/// with the directory in use. It looks at the disk: not on the main thread.
pub fn sameDirectory(allocator: std.mem.Allocator, io: std.Io, in_use: []const u8, saved_in: []const u8) std.mem.Allocator.Error!Same {
    if (spelledAlike(in_use, saved_in)) return .yes;
    // What was not there when its path was taken is spelled as the user had
    // it, and one path is not always spelled one way.
    const here = try leadsTo(allocator, io, in_use) orelse return .unsaid;
    defer allocator.free(here);
    const there = try leadsTo(allocator, io, saved_in) orelse {
        // The link to a drive that is not connected leads nowhere now. While
        // the directory in use is there, it is not that one.
        const directory = std.Io.Dir.openDirAbsolute(io, in_use, .{}) catch return .unsaid;
        directory.close(io);
        return .no;
    };
    defer allocator.free(there);
    return if (switch (builtin.os.tag) {
        .windows, .macos => std.ascii.eqlIgnoreCase(here, there),
        else => std.mem.eql(u8, here, there),
    }) .yes else .no;
}

const RootState = enum { usable, unavailable, moved };

/// Whether `saved_in` is the directory in use and can be read, the one the
/// Sessions lie in included. The application gives both as the real path.
pub fn rootState(allocator: std.mem.Allocator, io: std.Io, configured: []const u8, saved_in: []const u8) std.mem.Allocator.Error!RootState {
    switch (try sameDirectory(allocator, io, configured, saved_in)) {
        .yes => {},
        .no => return .moved,
        .unsaid => return .unavailable,
    }
    const root = std.Io.Dir.openDirAbsolute(io, configured, .{ .iterate = true }) catch return .unavailable;
    defer root.close(io);
    var entries = root.iterate();
    _ = entries.next(io) catch return .unavailable;
    // Not there before the first Session is saved.
    const projects = root.openDir(io, "projects", .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) .usable else .unavailable;
    defer projects.close(io);
    var directories = projects.iterate();
    _ = directories.next(io) catch return .unavailable;
    return .usable;
}

/// Where `path` leads, with what is not there kept as it is spelled. Null when
/// the system does not say, or a link on the way leads nowhere: the drive it
/// is on may only be unplugged.
fn leadsTo(allocator: std.mem.Allocator, io: std.Io, path: []const u8) std.mem.Allocator.Error!?[]u8 {
    const separators = if (builtin.os.tag == .windows) "/\\" else "/";
    var end = path.len;
    while (true) {
        if (try permission_facts.finalName(allocator, path[0..end])) |base| {
            const rest = std.mem.trim(u8, path[end..], separators);
            if (rest.len == 0) return base;
            defer allocator.free(base);
            const joined = try std.mem.concat(allocator, u8, &.{ std.mem.trimEnd(u8, base, "/"), "/", rest });
            if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, joined, '\\', '/');
            return joined;
        }
        if (std.Io.Dir.cwd().statFile(io, path[0..end], .{ .follow_symlinks = false })) |_| return null else |err| if (err != error.FileNotFound) return null;
        const parent = std.mem.lastIndexOfAny(u8, path[0..end], separators) orelse return null;
        // A root keeps its separator.
        const root = parent == 0 or (builtin.os.tag == .windows and parent == 2 and path[1] == ':');
        const next = if (root) parent + 1 else parent;
        if (next == end) return null;
        end = next;
    }
}

const testing = std.testing;

fn refusal(status_code: u32, body: []const u8) saved_session.Reply {
    return .{ .refused = .{ .status_code = status_code, .refusal = saved_session.refusalOf(status_code), .body = @constCast(body) } };
}

test "one status, and who changed it or who has it" {
    const allocator = testing.allocator;
    const Tag = std.meta.Tag(Outcome);
    for ([_]struct { saved_session.Reply, Tag }{
        .{ .{ .ok = @constCast("{}") }, .done },
        .{ .contract_violation, .unknown },
        .{ refusal(wire.STATUS_LOGICAL_SESSION_CONFLICT, "{\"error\":\"session_open\"}"), .in_use },
        .{ refusal(wire.STATUS_LOGICAL_SESSION_CONFLICT, ""), .in_use },
        .{ refusal(wire.STATUS_LOGICAL_SESSION_CONFLICT, "{\"error\":\"content_changed\",\"content_id\":\"9:a:b\"}"), .content_changed },
        .{ refusal(wire.STATUS_SESSION_HANDOFF_IN_PROGRESS, "{\"error\":\"handoff_in_progress\"}"), .handing_over },
        .{ refusal(wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED, "{}"), .newer_format },
        .{ refusal(wire.STATUS_INVALID_ARGUMENT, "{\"error\":\"session_not_found\"}"), .missing },
        .{ refusal(wire.STATUS_INVALID_ARGUMENT, "{\"error\":\"invalid_cwd\"}"), .workspace_missing },
        .{ refusal(wire.STATUS_INVALID_ARGUMENT, "{\"error\":\"invalid_content_id\"}"), .failed },
        .{ refusal(wire.STATUS_CORE_ERROR, "{\"error\":\"transcript_delete_failed\"}"), .failed },
        .{ refusal(wire.STATUS_BUSY, ""), .busy },
        // A status this build does not know: somebody has it.
        .{ refusal(std.math.maxInt(u32), ""), .in_use },
    }) |case| try testing.expectEqual(case[1], std.meta.activeTag(try outcomeOf(allocator, &case[0])));
    const changed = refusal(wire.STATUS_LOGICAL_SESSION_CONFLICT, "{\"error\":\"content_changed\",\"content_id\":\"9:a:b\"}");
    try testing.expectEqualStrings("9:a:b", (try outcomeOf(allocator, &changed)).content_changed.?.slice());
}

test "a deletion always names the version it is for" {
    const place: Place = .{ .cwd = "/work \"here\"", .id = "0123456789abcdef01234567".* };
    const request = try requestJson(testing.allocator, place, .{ .delete = Version.of("none").? });
    defer testing.allocator.free(request);
    try testing.expectEqualStrings("{\"cwd\":\"/work \\\"here\\\"\",\"session_id\":\"0123456789abcdef01234567\",\"expected_content_id\":\"none\"}", request);
}

test "a title is written over the one there only when it need not yield to whoever gave that" {
    const Case = struct { Rename.YieldsTo, ?[]const u8, bool, ?std.meta.Tag(Outcome) };
    for ([_]Case{
        // Nobody gave one: AgentCore only guessed.
        .{ .nobody, null, false, null },
        .{ .user, null, false, null },
        .{ .anyone, null, false, null },
        .{ .nobody, "theirs", true, null },
        .{ .nobody, "theirs", false, null },
        .{ .user, "theirs", true, .titled },
        .{ .user, "theirs", false, null },
        .{ .anyone, "theirs", true, .titled },
        .{ .anyone, "theirs", false, .titled },
        // It is there already.
        .{ .user, "mine", true, .done },
        .{ .anyone, "mine", false, .done },
    }) |case| {
        const yields_to, const there, const by_user, const expected = case;
        errdefer std.debug.print("yields to {t}, there {?s}, by a person {}\n", .{ yields_to, there, by_user });
        const outcome = goesBefore(.{ .title = "mine", .yields_to = yields_to }, there, by_user);
        try testing.expectEqual(expected, if (outcome) |value| std.meta.activeTag(value) else null);
        if (expected) |tag| if (tag == .titled) {
            try testing.expectEqualStrings("theirs", outcome.?.titled.slice());
            try testing.expectEqual(by_user, outcome.?.titled.by_user);
        };
    }
}

test "a Session was deleted only when AgentCore says so" {
    const allocator = testing.allocator;
    try testing.expect(try deletedIn(allocator, "{\"sessions\":[{\"session_id\":\"a\",\"exists\":false,\"deleted\":true}]}"));
    for ([_][]const u8{
        // An AgentCore that does not know the field.
        "{\"sessions\":[{\"session_id\":\"a\",\"exists\":false}]}",
        "{\"sessions\":[{\"exists\":false,\"deleted\":false}]}",
        "{\"sessions\":[{\"exists\":true,\"deleted\":true}]}",
        "{\"sessions\":[{\"exists\":true}]}",
        "{\"sessions\":[]}",
        "{}",
        "",
    }) |encoded| try testing.expect(!try deletedIn(allocator, encoded));
}

test "a directory that is gone, unreadable or another one is told from an empty one" {
    const allocator = testing.allocator;
    const io = testing.io;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = buffer[0..try temporary.dir.realPath(io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "sessions" });
    defer allocator.free(root);
    const other = try std.fs.path.join(allocator, &.{ base, "other" });
    defer allocator.free(other);
    try testing.expectEqual(RootState.unavailable, try rootState(allocator, io, root, root));
    try testing.expectEqual(RootState.moved, try rootState(allocator, io, root, other));
    try temporary.dir.createDir(io, "sessions", .default_dir);
    try testing.expectEqual(RootState.usable, try rootState(allocator, io, root, root));
    try testing.expectEqual(RootState.moved, try rootState(allocator, io, root, other));
    try temporary.dir.createDir(io, "other", .default_dir);
    try testing.expectEqual(RootState.moved, try rootState(allocator, io, root, other));
    // It is gone, and was only spelled another way than where it is: nothing
    // moved. With a drive that is not there the link to it leads nowhere.
    const missing = try std.fs.path.join(allocator, &.{ base, "missing", "sessions" });
    defer allocator.free(missing);
    if (builtin.os.tag == .windows) {
        const saved = try allocator.dupe(u8, missing);
        defer allocator.free(saved);
        std.mem.replaceScalar(u8, saved, '\\', '/');
        try testing.expectEqual(RootState.unavailable, try rootState(allocator, io, missing, saved));
        saved[saved.len - 1] = 'x';
        try testing.expectEqual(RootState.moved, try rootState(allocator, io, missing, saved));
    } else {
        try temporary.dir.symLink(io, base, "same", .{ .is_directory = true });
        try temporary.dir.symLink(io, missing[0 .. missing.len - "/sessions".len], "unplugged", .{ .is_directory = true });
        for ([_][]const u8{ "same/missing/sessions", "unplugged/sessions" }) |name| {
            const configured = try std.fs.path.join(allocator, &.{ base, name });
            defer allocator.free(configured);
            try testing.expectEqual(RootState.unavailable, try rootState(allocator, io, configured, missing));
        }
    }
    // Moved to another place, with a link left where it was, it is the same
    // one. While that place is not there, nobody can say so.
    if (builtin.os.tag != .windows) {
        try temporary.dir.symLink(io, other, "left", .{ .is_directory = true });
        const left = try std.fs.path.join(allocator, &.{ base, "left" });
        defer allocator.free(left);
        try testing.expectEqual(Same.yes, try sameDirectory(allocator, io, other, left));
        try testing.expectEqual(Same.no, try sameDirectory(allocator, io, root, left));
        try testing.expectEqual(RootState.usable, try rootState(allocator, io, other, left));
        try temporary.dir.deleteDir(io, "other");
        try testing.expectEqual(Same.unsaid, try sameDirectory(allocator, io, other, left));
        try testing.expectEqual(RootState.unavailable, try rootState(allocator, io, other, left));
        try testing.expectEqual(Same.no, try sameDirectory(allocator, io, root, left));
    }
    // What the Sessions lie in is not a directory.
    try temporary.dir.writeFile(io, .{ .sub_path = "sessions/projects", .data = "" });
    try testing.expectEqual(RootState.unavailable, try rootState(allocator, io, root, root));
}
