//! What MetaWork's permission decision needs to know about a request's
//! target that only the side running the tools can establish: the file a
//! path argument names once the operating system resolves it, the host a
//! URL really reaches, and what an MCP server's last complete listing
//! declared of the tool (the connector reads it; `src/agent/mcp/tool_observation.zig`).
//!
//! The Agent establishes these facts on AgentCore's loop thread while the
//! request waits for its answer, and Product decides from them without I/O.
//! Paths are taken the way the tool itself takes them (AgentCore trims, expands
//! `~` and `~/`, joins a relative path to the Workspace and folds `.` and `..`
//! lexically), then resolved by the OS: case, 8.3 short names, junctions,
//! symbolic links, trailing dots and the `::$DATA` stream all end up as the
//! file they open. Hard links are not told apart. A URL's host is read the
//! way curl, AgentCore's fetcher, reads it, and a URL the two might read
//! differently has no host at all.
//!
//! The module uses std and the operating system only, so it compiles alone
//! for every target MetaWork ships.

const std = @import("std");
const builtin = @import("builtin");

/// What parts the names of a path in a command. On POSIX a backslash belongs to
/// a name.
pub const name_separators = if (builtin.os.tag == .windows) "/\\" else "/";

pub fn isNameSeparator(byte: u8) bool {
    return std.mem.indexOfScalar(u8, name_separators, byte) != null;
}

/// What a command that names the shared sessions directory holds: the last two
/// names of its path, each with what parts it from the one before. The absolute
/// path ends in it, and so does one from `~` or from a variable. The rule that
/// has AgentCore ask cannot write a `*` of the path's own, so what is behind
/// the last one is taken. Null when that leaves nothing to look for.
pub fn sharedSessionsTail(directory: []const u8) ?[]const u8 {
    var end = directory.len;
    while (end > 0 and isNameSeparator(directory[end - 1])) end -= 1;
    var start = end;
    var names: usize = 0;
    var at = end;
    while (at > 0 and names < 2) {
        at -= 1;
        if (!isNameSeparator(directory[at])) continue;
        start = at;
        names += 1;
    }
    var tail = directory[start..end];
    if (std.mem.lastIndexOfScalar(u8, tail, '*')) |star| tail = tail[star + 1 ..];
    for (tail) |byte| if (byte < 0x20) return null;
    return if (tail.len == 0) null else tail;
}

/// The directory right above the shared sessions, as `sharedSessionsTail` has
/// it. Only `.metask`, which is made to hold them: a command on the whole of it
/// reaches them, as a search in it does. A directory of another name may be
/// anything, and most commands on it are about something else. Null then.
pub fn sharedSessionsAbove(directory: []const u8) ?[]const u8 {
    const tail = sharedSessionsTail(directory) orelse return null;
    const last = std.mem.lastIndexOfAny(u8, tail, name_separators) orelse return null;
    if (last == 0 or !isNameSeparator(tail[0]) or !std.mem.eql(u8, tail[1..last], ".metask")) return null;
    return tail[0..last];
}

/// What is behind the directory above where a command means all of it, for the
/// rules that have AgentCore ask. With another name behind it, such as
/// `.metask/skills`, the command is about that.
pub const above_ends = [_][]const u8{ "", " ", "\"", "'" };

/// Whether a command names the shared sessions `directory` in its text, or the
/// whole of the one above, by what made AgentCore ask. Like the sensitive words,
/// it reads text only: another spelling is not seen.
pub fn namesSharedSessions(command: []const u8, directory: []const u8) bool {
    const tail = sharedSessionsTail(directory) orelse return false;
    const above = sharedSessionsAbove(directory);
    for (name_separators) |separator| for (0..command.len) |start| {
        if (spelledAt(command[start..], tail, separator)) return true;
        const word = above orelse continue;
        if (spelledAt(command[start..], word, separator) and endsThere(command[start + word.len ..])) return true;
    };
    return false;
}

fn spelledAt(text: []const u8, word: []const u8, separator: u8) bool {
    if (text.len < word.len) return false;
    for (word, text[0..word.len]) |wanted, byte|
        if (byte != if (isNameSeparator(wanted)) separator else wanted) return false;
    return true;
}

/// Whether no other name follows. AgentCore takes a command apart before it
/// compares, so what parts two commands ends a path here as well.
fn endsThere(rest: []const u8) bool {
    const behind = if (rest.len > 0 and isNameSeparator(rest[0])) rest[1..] else rest;
    return behind.len == 0 or std.mem.indexOfScalar(u8, " \t\r\n\"'`;&|()<>", behind[0]) != null;
}

pub const PathState = enum {
    /// The final path names an existing file.
    file,
    /// The final path names an existing directory.
    directory,
    /// Nothing exists there; the final path is the nearest existing
    /// ancestor's, with the rest of the path appended.
    missing,
    /// The OS refused to say what the path opens (access denied, a sharing
    /// conflict); nothing is known past the opened spelling. Also arguments
    /// that do not decode as one object, or a path field that is not a
    /// string: the tool might take them differently.
    unresolved,
    /// The arguments decode, and have none of the fields the tool takes its
    /// path from: the tool refuses them before it opens anything.
    absent,
    /// A UNC path or a network drive outside the Workspace: resolving it would
    /// wait on the network, so it is not resolved.
    network,
    /// A device or NT namespace path (`\\?\`, `\\.\`, `\??\`).
    device,
    /// An NTFS stream other than the unnamed one (`file:name`).
    stream,
    /// One of this Session's own results, kept by AgentCore (Grep `artifact_id`).
    artifact,
};

pub const PathTarget = struct {
    /// The absolute path the tool opens, `/`-separated, before the OS resolves
    /// anything. Empty when the arguments name no path the tool would open.
    opened: []const u8 = &.{},
    /// The OS's own name for what `opened` reaches, `/`-separated. Empty
    /// unless `state` is `file`, `directory` or `missing`.
    final: []const u8 = &.{},
    state: PathState = .unresolved,
};

pub const UrlTarget = struct {
    /// Lower-case ASCII host without a trailing dot. Empty when the URL is not
    /// one MetaWork and curl are known to read alike.
    host: []const u8 = &.{},
};

/// One annotation hint as the MCP server declared it.
pub const McpHint = enum {
    /// No annotations, or no such hint in them.
    absent,
    yes,
    no,
    /// Annotations that are not an object, or a hint that is not a boolean.
    invalid,
};

pub const McpTarget = struct {
    /// MetaWork's registry identity of the server whose tool is asked for.
    /// Empty when the Session selected no tool by the request's binding.
    server: []const u8 = &.{},
    /// False when no complete listing of the server named the tool (or named
    /// it twice, differently): nothing below is then known.
    observed: bool = false,
    read_only: McpHint = .absent,
    destructive: McpHint = .absent,
    /// Lower-case hex SHA-256 of the tool's definition as listed; empty when
    /// not observed.
    digest: []const u8 = &.{},
};

pub const Target = union(enum) {
    none,
    path: PathTarget,
    url: UrlTarget,
    mcp: McpTarget,
};

pub const Facts = struct {
    target: Target = .none,

    pub fn clone(self: Facts, allocator: std.mem.Allocator) std.mem.Allocator.Error!Facts {
        return .{ .target = switch (self.target) {
            .none => .none,
            .path => |path| blk: {
                const opened = try allocator.dupe(u8, path.opened);
                errdefer allocator.free(opened);
                break :blk .{ .path = .{ .opened = opened, .final = try allocator.dupe(u8, path.final), .state = path.state } };
            },
            .url => |url| .{ .url = .{ .host = try allocator.dupe(u8, url.host) } },
            .mcp => |mcp| blk: {
                const server = try allocator.dupe(u8, mcp.server);
                errdefer allocator.free(server);
                break :blk .{ .mcp = .{
                    .server = server,
                    .observed = mcp.observed,
                    .read_only = mcp.read_only,
                    .destructive = mcp.destructive,
                    .digest = try allocator.dupe(u8, mcp.digest),
                } };
            },
        } };
    }

    pub fn deinit(self: *Facts, allocator: std.mem.Allocator) void {
        switch (self.target) {
            .none => {},
            .path => |path| {
                allocator.free(path.opened);
                allocator.free(path.final);
            },
            .url => |url| allocator.free(url.host),
            .mcp => |mcp| {
                allocator.free(mcp.server);
                allocator.free(mcp.digest);
            },
        }
        self.* = .{};
    }
};

pub const Namespace = enum { builtin, host, mcp };

/// Which argument names the tool's target, and how the tool takes it.
pub const Kind = enum {
    /// Built-in Read: `file_path`.
    read,
    /// Built-in Grep and Glob: `path`, the Workspace when absent.
    search,
    /// Built-in Write and Edit: `file_path` (Write also takes `path`).
    write,
    /// Built-in WebFetch: `url`.
    fetch,
    /// MetaWork's own ViewImage and ReadOffice: `path`, not trimmed, no `~`.
    host_read,
};

pub fn kind(namespace: Namespace, name: []const u8) ?Kind {
    switch (namespace) {
        .builtin => {
            if (std.mem.eql(u8, name, "Read")) return .read;
            if (std.mem.eql(u8, name, "Grep") or std.mem.eql(u8, name, "Glob")) return .search;
            if (std.mem.eql(u8, name, "Write") or std.mem.eql(u8, name, "Edit")) return .write;
            if (std.mem.eql(u8, name, "WebFetch")) return .fetch;
            return null;
        },
        .host => {
            if (std.mem.eql(u8, name, "ViewImage") or std.mem.eql(u8, name, "ReadOffice")) return .host_read;
            return null;
        },
        .mcp => return null,
    }
}

pub const Context = struct {
    /// The Workspace AgentCore runs the tools in.
    workspace_root: []const u8,
    /// The home AgentCore expands `~` to.
    home: []const u8,
};

/// The facts for one request. `.none` for a tool whose target this module
/// does not establish; a target it cannot read from the arguments is a path
/// with nothing opened, or a URL without a host. Arguments without the path
/// field at all name no path (`absent`), which is not the same as a path
/// field this module cannot read (`unresolved`).
pub fn establish(
    allocator: std.mem.Allocator,
    namespace: Namespace,
    tool_name: []const u8,
    arguments_json: []const u8,
    context: Context,
) std.mem.Allocator.Error!Facts {
    const tool_kind = kind(namespace, tool_name) orelse return .{};
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments_json, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => unread(tool_kind),
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return unread(tool_kind),
    };
    switch (tool_kind) {
        .fetch => {
            const url = stringField(object, "url") orelse return unread(tool_kind);
            var buffer: [max_host_bytes]u8 = undefined;
            const host = urlHost(&buffer, url) orelse "";
            return .{ .target = .{ .url = .{ .host = try allocator.dupe(u8, host) } } };
        },
        .search => if (std.mem.eql(u8, tool_name, "Grep") and object.get("artifact_id") != null and object.get("path") == null)
            return .{ .target = .{ .path = .{ .state = .artifact } } },
        else => {},
    }
    const raw: []const u8 = switch (tool_kind) {
        .read => stringField(object, "file_path"),
        .search => if (object.get("path")) |value| switch (value) {
            .string => |text| text,
            .null => ".",
            else => null,
        } else ".",
        .write => stringField(object, "file_path") orelse if (std.mem.eql(u8, tool_name, "Write")) stringField(object, "path") else null,
        .host_read => stringField(object, "path"),
        .fetch => unreachable,
    } orelse return if (namesNoPath(tool_kind, tool_name, object)) .{ .target = .{ .path = .{ .state = .absent } } } else unread(tool_kind);
    return .{ .target = .{ .path = try resolvePath(allocator, raw, tool_kind != .host_read, context) } };
}

/// Whether the arguments leave out every field the tool takes its path
/// from. A field that is there but not a string is read, not left out.
fn namesNoPath(tool_kind: Kind, tool_name: []const u8, object: std.json.ObjectMap) bool {
    return switch (tool_kind) {
        // AgentCore's Read falls back to `path` when it opens the file. Its
        // check that `file_path` is there refuses such a call first, but a
        // `path` is still a path, and stays one MetaWork cannot verify.
        .read => !object.contains("file_path") and !object.contains("path"),
        .write => !object.contains("file_path") and !(std.mem.eql(u8, tool_name, "Write") and object.contains("path")),
        .host_read => !object.contains("path"),
        // A search without a path searches the Workspace; a fetch is a URL.
        .search, .fetch => false,
    };
}

fn unread(tool_kind: Kind) Facts {
    return .{ .target = switch (tool_kind) {
        .fetch => .{ .url = .{} },
        else => .{ .path = .{} },
    } };
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (object.get(name) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

const windows_paths = builtin.os.tag == .windows;

fn isSeparator(byte: u8) bool {
    return byte == '/' or (windows_paths and byte == '\\');
}

/// Takes `raw` the way the tool does and asks the OS what it reaches.
fn resolvePath(allocator: std.mem.Allocator, raw: []const u8, core_rules: bool, context: Context) std.mem.Allocator.Error!PathTarget {
    // AgentCore trims; MetaWork's own readers take the argument as written.
    const spelled = if (core_rules) std.mem.trim(u8, raw, " \t\r\n") else raw;
    if (windows_paths) {
        if (deviceSpelling(spelled)) return .{ .state = .device };
        if (spelled.len >= 2 and isSeparator(spelled[0]) and isSeparator(spelled[1])) return .{ .state = .network };
        if (streamSpelling(spelled)) return .{ .state = .stream };
    }
    const opened = try openedPath(allocator, spelled, core_rules, context);
    errdefer allocator.free(opened);
    if (opened.len == 0) return .{ .opened = opened };
    if (windows_paths and remoteDrive(opened) and !underWorkspace(opened, context.workspace_root))
        return .{ .opened = opened, .state = .network };
    var final = try finalPath(allocator, opened);
    if (onShare(final.path)) {
        // A link out to a network share: resolving it once already waited on
        // the network, and a share can reach this computer's own disks
        // (`\\localhost\C$`). Only a Workspace that itself lives on that
        // share reads it routinely.
        const inside = withinNetworkWorkspace(allocator, final.path, context.workspace_root) catch |err| {
            final.deinit(allocator);
            return err;
        };
        if (!inside) {
            final.deinit(allocator);
            return .{ .opened = opened, .state = .network };
        }
    }
    return .{ .opened = opened, .final = final.path, .state = final.state };
}

/// A final path on a network share (`//server/share/...`).
fn onShare(path: []const u8) bool {
    return path.len > 2 and path[0] == '/' and path[1] == '/';
}

fn withinNetworkWorkspace(allocator: std.mem.Allocator, final: []const u8, workspace_root: []const u8) std.mem.Allocator.Error!bool {
    if (workspace_root.len == 0) return false;
    const workspace = try finalName(allocator, workspace_root) orelse return false;
    defer allocator.free(workspace);
    return networkInside(final, workspace);
}

/// Whether `final` lies in `workspace` and both are on a network share.
fn networkInside(final: []const u8, workspace: []const u8) bool {
    if (!onShare(final) or !onShare(workspace)) return false;
    const root = std.mem.trimEnd(u8, workspace, "/");
    if (final.len < root.len or !std.ascii.eqlIgnoreCase(final[0..root.len], root)) return false;
    return final.len == root.len or final[root.len] == '/';
}

/// `\\?\`, `\\.\`, `\??\` and their forward-slash forms.
fn deviceSpelling(path: []const u8) bool {
    if (path.len < 4) return false;
    const a = path[0];
    const b = path[1];
    const c = path[2];
    const d = path[3];
    if (isSeparator(a) and isSeparator(b) and (c == '?' or c == '.') and isSeparator(d)) return true;
    return isSeparator(a) and b == '?' and c == '?' and isSeparator(d);
}

/// A colon past a drive letter names an NTFS stream. The unnamed stream,
/// `::$DATA`, opens the file itself and is resolved like any other spelling.
fn streamSpelling(path: []const u8) bool {
    const rest = if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') path[2..] else path;
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return false;
    return !std.ascii.eqlIgnoreCase(rest[colon..], "::$DATA");
}

/// The absolute, lexically folded path the tool opens. AgentCore's rules:
/// `~` and `~/` become the home (`~\` does not), a relative path joins the
/// Workspace, and `.` and `..` fold without touching the disk. Empty when
/// there is no home to expand or no Workspace to join.
fn openedPath(allocator: std.mem.Allocator, spelled: []const u8, core_rules: bool, context: Context) std.mem.Allocator.Error![]u8 {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    var path = spelled;
    if (core_rules and (std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/"))) {
        if (context.home.len == 0) return allocator.alloc(u8, 0);
        try joined.appendSlice(allocator, context.home);
        try joined.append(allocator, '/');
        try joined.appendSlice(allocator, path[1..]);
        path = joined.items;
    }
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) {
        if (context.workspace_root.len == 0) return allocator.alloc(u8, 0);
        var relative: std.ArrayList(u8) = .empty;
        defer relative.deinit(allocator);
        try relative.appendSlice(allocator, context.workspace_root);
        try relative.append(allocator, '/');
        try relative.appendSlice(allocator, path);
        return fold(allocator, relative.items);
    }
    return fold(allocator, path);
}

/// AgentCore's lexical fold: separators unified to `/`, empty and `.`
/// segments dropped, `..` removes the segment before it and stops at the root.
fn fold(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]u8 {
    var drive: []const u8 = "";
    var body = path;
    if (windows_paths and path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') {
        drive = path[0..2];
        body = path[2..];
    }
    const rooted = (body.len > 0 and isSeparator(body[0])) or drive.len > 0;
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);
    var it = std.mem.tokenizeAny(u8, body, if (windows_paths) "/\\" else "/");
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (segments.items.len > 0 and !std.mem.eql(u8, segments.items[segments.items.len - 1], "..")) {
                _ = segments.pop();
                continue;
            }
            if (rooted) continue;
        }
        try segments.append(allocator, segment);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, drive);
    if (rooted) try out.append(allocator, '/');
    for (segments.items, 0..) |segment, index| {
        if (index > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, segment);
    }
    return out.toOwnedSlice(allocator);
}

fn underWorkspace(path: []const u8, workspace_root: []const u8) bool {
    if (workspace_root.len == 0) return false;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (workspace_root.len > buffer.len) return false;
    for (workspace_root, buffer[0..workspace_root.len]) |byte, *out| out.* = if (byte == '\\') '/' else byte;
    const root = std.mem.trimEnd(u8, buffer[0..workspace_root.len], "/");
    if (path.len < root.len or !std.ascii.eqlIgnoreCase(path[0..root.len], root)) return false;
    return path.len == root.len or path[root.len] == '/';
}

/// The OS's name for what `file` has open, `/`-separated; null when the OS
/// would not say.
pub fn openedName(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File) std.mem.Allocator.Error!?[]u8 {
    if (builtin.os.tag == .windows) return windows_platform.nameOf(allocator, file.handle);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = file.realPath(io, &buffer) catch return null;
    return try allocator.dupe(u8, buffer[0..length]);
}

/// The OS's name for an existing `path`, `/`-separated; null when nothing
/// exists there or the OS would not say.
pub fn finalName(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!?[]u8 {
    return switch (try platform.resolve(allocator, path)) {
        .found => |found| found.path,
        .missing, .network, .refused => null,
    };
}

const Final = struct {
    path: []u8,
    state: PathState,

    fn deinit(self: *Final, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

/// The OS's name for what `opened` reaches. A missing path resolves its
/// nearest existing ancestor and keeps the rest as spelled.
fn finalPath(allocator: std.mem.Allocator, opened: []const u8) std.mem.Allocator.Error!Final {
    var end = opened.len;
    while (true) {
        const probe = opened[0..end];
        switch (try platform.resolve(allocator, probe)) {
            .found => |found| {
                if (end == opened.len) return .{ .path = found.path, .state = if (found.directory) .directory else .file };
                defer allocator.free(found.path);
                const rest = std.mem.trimStart(u8, opened[end..], "/");
                const base = std.mem.trimEnd(u8, found.path, "/");
                const joined = try std.mem.concat(allocator, u8, &.{ base, "/", rest });
                return .{ .path = joined, .state = .missing };
            },
            .missing => {
                const parent = std.mem.lastIndexOfScalar(u8, probe, '/') orelse return .{ .path = try allocator.alloc(u8, 0), .state = .missing };
                // A root that does not exist (an unknown drive) resolves nothing.
                if (parent == 0 or (parent == 2 and probe[1] == ':')) {
                    if (parent + 1 == end) return .{ .path = try allocator.alloc(u8, 0), .state = .missing };
                    end = parent + 1;
                    continue;
                }
                end = parent;
            },
            .network => return .{ .path = try allocator.alloc(u8, 0), .state = .network },
            .refused => return .{ .path = try allocator.alloc(u8, 0), .state = .unresolved },
        }
    }
}

const Resolved = union(enum) {
    found: struct { path: []u8, directory: bool },
    missing,
    network,
    refused,
};

const platform = if (builtin.os.tag == .windows) windows_platform else if (builtin.link_libc) posix_platform else unsupported_platform;

const unsupported_platform = struct {
    fn resolve(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!Resolved {
        _ = allocator;
        _ = path;
        return .refused;
    }
};

const windows_platform = struct {
    const HANDLE = std.os.windows.HANDLE;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn GetFinalPathNameByHandleW(file: HANDLE, buffer: [*]u16, length: u32, flags: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetFileInformationByHandle(file: HANDLE, information: *FileInformation) callconv(.winapi) i32;
    extern "kernel32" fn GetDriveTypeW(root: [*:0]const u16) callconv(.winapi) u32;
    extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;

    const FileInformation = extern struct {
        attributes: u32,
        created: [2]u32,
        accessed: [2]u32,
        written: [2]u32,
        volume_serial: u32,
        size_high: u32,
        size_low: u32,
        links: u32,
        index_high: u32,
        index_low: u32,
    };

    const read_attributes: u32 = 0x80;
    const share_all: u32 = 0x1 | 0x2 | 0x4;
    const open_existing: u32 = 3;
    /// Required to open a directory; opens a file the same way.
    const backup_semantics: u32 = 0x02000000;
    const attribute_directory: u32 = 0x10;
    const drive_remote: u32 = 4;
    const invalid_handle: usize = std.math.maxInt(usize);

    fn resolve(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!Resolved {
        const wide = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => .refused,
        };
        defer allocator.free(wide);
        // Attribute access only: no data access, so another opener's share
        // mode cannot block it, and nothing is read.
        const file = CreateFileW(wide.ptr, read_attributes, share_all, null, open_existing, backup_semantics, null);
        if (@intFromPtr(file) == invalid_handle) return switch (GetLastError()) {
            2, 3, 123, 161 => .missing, // file, path, name, bad path name
            53, 67, 1222 => .network, // bad net path, bad net name, no network
            else => .refused,
        };
        defer _ = CloseHandle(file);
        var information: FileInformation = undefined;
        if (GetFileInformationByHandle(file, &information) == 0) return .refused;
        const name = try nameOf(allocator, file) orelse return .refused;
        return .{ .found = .{ .path = name, .directory = information.attributes & attribute_directory != 0 } };
    }

    fn nameOf(allocator: std.mem.Allocator, file: HANDLE) std.mem.Allocator.Error!?[]u8 {
        var buffer: [32768]u16 = undefined;
        const length = GetFinalPathNameByHandleW(file, &buffer, buffer.len, 0);
        if (length == 0 or length >= buffer.len) return null;
        var name: []const u16 = buffer[0..length];
        const unc_prefix = [_]u16{ '\\', '\\', '?', '\\', 'U', 'N', 'C', '\\' };
        const long_prefix = [_]u16{ '\\', '\\', '?', '\\' };
        var unc = false;
        if (std.mem.startsWith(u16, name, &unc_prefix)) {
            name = name[unc_prefix.len..];
            unc = true;
        } else if (std.mem.startsWith(u16, name, &long_prefix)) name = name[long_prefix.len..];
        const utf8 = std.unicode.wtf16LeToWtf8Alloc(allocator, name) catch return error.OutOfMemory;
        defer allocator.free(utf8);
        const out = try std.mem.concat(allocator, u8, &.{ if (unc) "//" else "", utf8 });
        for (out) |*byte| if (byte.* == '\\') {
            byte.* = '/';
        };
        return out;
    }

    fn remote(path: []const u8) bool {
        if (path.len < 2 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':') return false;
        const root = [_:0]u16{ path[0], ':', '\\' };
        return GetDriveTypeW(&root) == drive_remote;
    }
};

fn remoteDrive(path: []const u8) bool {
    return if (builtin.os.tag == .windows) windows_platform.remote(path) else false;
}

const posix_platform = struct {
    fn resolve(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!Resolved {
        const path_z = try allocator.dupeZ(u8, path);
        defer allocator.free(path_z);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = std.c.realpath(path_z.ptr, &buffer) orelse return switch (std.c.errno(@as(c_int, -1))) {
            .NOENT, .NOTDIR => .missing,
            else => .refused,
        };
        const name = std.mem.sliceTo(resolved, 0);
        var stat: std.c.Stat = undefined;
        if (std.c.fstatat(std.c.AT.FDCWD, resolved, &stat, 0) != 0) return .refused;
        return .{ .found = .{ .path = try allocator.dupe(u8, name), .directory = std.c.S.ISDIR(stat.mode) } };
    }
};

/// The longest host this module keeps: a DNS name, or a bracketed IPv6
/// literal.
pub const max_host_bytes = 256;

/// The host `url` reaches when AgentCore hands it to curl, lower-cased and
/// without a trailing dot. Null unless the URL is `http://` or `https://`
/// followed by a plain authority that curl and this parser read alike:
/// no user information, backslash, percent escape, space or control byte;
/// a decimal port of at most 65535; a host that is a DNS name, a canonical
/// dotted-quad IPv4 address or a bracketed IPv6 literal. curl turns other
/// numeric spellings (`2130706433`, `0x7f.1`, `0177.0.0.1`, `127.1`) into
/// addresses of its own, so they have no host here. A non-ASCII name is
/// converted to its ASCII form where the platform converts it the way curl
/// does (Windows), and has no host elsewhere.
pub fn urlHost(buffer: *[max_host_bytes]u8, url: []const u8) ?[]const u8 {
    const after_scheme = if (std.mem.startsWith(u8, url, "http://"))
        url["http://".len..]
    else if (std.mem.startsWith(u8, url, "https://"))
        url["https://".len..]
    else
        return null;
    const authority_end = std.mem.indexOfAny(u8, after_scheme, "/?#") orelse after_scheme.len;
    const authority = after_scheme[0..authority_end];
    // A host, a colon and a five-digit port at most.
    if (authority.len == 0 or authority.len > max_host_bytes + 6) return null;
    for (authority) |byte| if (byte <= 0x20 or byte == 0x7f or byte == '@' or byte == '\\' or byte == '%') return null;
    var host: []const u8 = authority;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        host = authority[0 .. close + 1];
        if (!validPort(authority[close + 1 ..])) return null;
        if (host.len > buffer.len or host.len < 4) return null;
        for (host[1 .. host.len - 1]) |byte| if (!(std.ascii.isHex(byte) or byte == ':' or byte == '.')) return null;
        for (host, buffer[0..host.len]) |byte, *out| out.* = std.ascii.toLower(byte);
        return buffer[0..host.len];
    }
    if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        if (!validPort(authority[colon..])) return null;
        host = authority[0..colon];
    }
    var ascii_buffer: [max_host_bytes]u8 = undefined;
    const ascii = if (isAscii(host)) host else idnToAscii(&ascii_buffer, host) orelse return null;
    if (ascii.len == 0 or ascii.len > buffer.len) return null;
    for (ascii, buffer[0..ascii.len]) |byte, *out| out.* = std.ascii.toLower(byte);
    var name = buffer[0..ascii.len];
    if (name[name.len - 1] == '.') name = name[0 .. name.len - 1];
    if (name.len == 0 or name.len > 253) return null;
    var labels = std.mem.splitScalar(u8, name, '.');
    var count: usize = 0;
    var last: []const u8 = "";
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return null;
        for (label) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_')) return null;
        count += 1;
        last = label;
    }
    // A name whose last label is numeric is an IPv4 spelling: only the
    // canonical dotted quad reaches the address it shows.
    if (allDigits(last) or std.mem.startsWith(u8, last, "0x")) {
        if (!canonicalIpv4(name)) return null;
    }
    return name;
}

fn validPort(rest: []const u8) bool {
    if (rest.len == 0) return true;
    if (rest[0] != ':' or rest.len < 2 or rest.len > 6) return false;
    if (!allDigits(rest[1..])) return false;
    const value = std.fmt.parseInt(u32, rest[1..], 10) catch return false;
    return value <= 65535;
}

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn isAscii(text: []const u8) bool {
    for (text) |byte| if (byte >= 0x80) return false;
    return true;
}

fn canonicalIpv4(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 4 or !allDigits(part) or part.len > 3) return false;
        if (part.len > 1 and part[0] == '0') return false;
        const value = std.fmt.parseInt(u16, part, 10) catch return false;
        if (value > 255) return false;
    }
    return count == 4;
}

/// curl on Windows converts names with WinIDN: `IdnToAscii` with no flags.
fn idnToAscii(buffer: *[max_host_bytes]u8, host: []const u8) ?[]const u8 {
    if (builtin.os.tag != .windows) return null;
    // The host comes from the model: bound it before converting, since the
    // conversion writes without checking its output's room.
    if (host.len > max_host_bytes or !std.unicode.utf8ValidateSlice(host)) return null;
    var wide: [max_host_bytes]u16 = undefined;
    const needed = std.unicode.calcUtf16LeLen(host) catch return null;
    if (needed > wide.len) return null;
    const wide_len = std.unicode.utf8ToUtf16Le(&wide, host) catch return null;
    var out: [max_host_bytes]u16 = undefined;
    const length = idn.IdnToAscii(0, &wide, @intCast(wide_len), &out, @intCast(out.len));
    if (length <= 0) return null;
    for (out[0..@intCast(length)], buffer[0..@intCast(length)]) |unit, *byte| {
        if (unit >= 0x80) return null;
        byte.* = @intCast(unit);
    }
    return buffer[0..@intCast(length)];
}

const idn = struct {
    extern "kernel32" fn IdnToAscii(flags: u32, unicode: [*]const u16, unicode_len: i32, ascii: [*]u16, ascii_len: i32) callconv(.winapi) i32;
};

const testing = std.testing;

fn expectHost(expected: ?[]const u8, url: []const u8) !void {
    var buffer: [max_host_bytes]u8 = undefined;
    const actual = urlHost(&buffer, url);
    if (expected) |value| {
        try testing.expect(actual != null);
        try testing.expectEqualStrings(value, actual.?);
    } else try testing.expect(actual == null);
}

test "a URL has a host only where curl reaches the host it shows" {
    try expectHost("example.com", "https://example.com/a?b#c");
    try expectHost("example.com", "http://EXAMPLE.Com.:8080/");
    try expectHost("127.0.0.1", "http://127.0.0.1:3000/");
    try expectHost("localhost", "http://localhost");
    try expectHost("[::1]", "http://[::1]:80/x");
    // curl reaches the host after `@`, or before `#`/`?`, or a number of its own.
    try expectHost(null, "http://allowed.test@evil.test/");
    try expectHost(null, "http://allowed.test:80\\@evil.test/");
    try expectHost("evil.test", "http://evil.test#@allowed.test/");
    try expectHost("evil.test", "http://evil.test?@allowed.test/");
    try expectHost(null, "http://2130706433/");
    try expectHost(null, "http://0x7f.1/");
    try expectHost(null, "http://0177.0.0.1/");
    try expectHost(null, "http://127.1/");
    try expectHost(null, "http://allowed%2etest/");
    try expectHost(null, "http://a b/");
    try expectHost(null, "http:///x");
    try expectHost(null, "HTTP://example.com/");
    try expectHost(null, "ftp://example.com/");
    try expectHost(null, "http://example.com:99999/");
    try expectHost(null, "http://example.com:/");
    try expectHost(null, "http://exa..mple.com/");
    try expectHost(null, "http://ex!ample.com/");
}

test "a non-ASCII host is converted the way curl converts it, or has no host" {
    var buffer: [max_host_bytes]u8 = undefined;
    const actual = urlHost(&buffer, "http://b\xc3\xbccher.test/");
    if (builtin.os.tag == .windows) {
        try testing.expectEqualStrings("xn--bcher-kva.test", actual.?);
    } else try testing.expect(actual == null);
}

test "a host too long for the conversion buffer has no host instead of overrunning it" {
    var buffer: [max_host_bytes]u8 = undefined;
    // 300 two-byte characters: more UTF-16 units than the buffer holds.
    const long_unicode = "http://" ++ ("\xc3\xa9" ** 300) ++ ".test/";
    try testing.expect(urlHost(&buffer, long_unicode) == null);
    // A long ASCII name followed by one non-ASCII character.
    const long_mixed = "http://" ++ ("a" ** 250) ++ "\xc3\xa9.test/";
    try testing.expect(urlHost(&buffer, long_mixed) == null);
    try testing.expect(urlHost(&buffer, "http://" ++ ("a" ** 600) ++ "/") == null);
    var direct: [max_host_bytes]u8 = undefined;
    try testing.expect(idnToAscii(&direct, "\xc3\xa9" ** 300) == null);
    try testing.expect(idnToAscii(&direct, ("a" ** 255) ++ "\xc3\xa9") == null);
}

test "a final path on a network share is network unless the Workspace lives on that share" {
    try testing.expect(onShare("//localhost/C$/Users/me/.ssh/id_rsa"));
    try testing.expect(!onShare("C:/Users/me"));
    try testing.expect(!onShare("/Users/me"));
    try testing.expect(!networkInside("//localhost/C$/Users/me/.ssh/id_rsa", "C:/work"));
    try testing.expect(networkInside("//srv/share/work/a.txt", "//SRV/share/work"));
    try testing.expect(networkInside("//srv/share/work", "//srv/share/work/"));
    try testing.expect(!networkInside("//srv/share/workspace-2/a.txt", "//srv/share/work"));
    try testing.expect(!networkInside("//other/share/work/a.txt", "//srv/share/work"));
}

test "the opened path follows AgentCore: trim, home, Workspace, lexical fold" {
    const allocator = testing.allocator;
    const context: Context = if (windows_paths)
        .{ .workspace_root = "C:\\work\\space", .home = "C:\\Users\\me" }
    else
        .{ .workspace_root = "/work/space", .home = "/Users/me" };
    const cases = if (windows_paths) [_][2][]const u8{
        .{ "  a\\b.txt ", "C:/work/space/a/b.txt" },
        .{ "~/x", "C:/Users/me/x" },
        .{ "~", "C:/Users/me" },
        .{ "~\\x", "C:/work/space/~/x" },
        .{ "..\\..\\..\\..\\etc", "C:/etc" },
        .{ "C:\\a\\.\\b\\..\\c", "C:/a/c" },
        .{ "", "C:/work/space" },
    } else [_][2][]const u8{
        .{ "  a/b.txt ", "/work/space/a/b.txt" },
        .{ "~/x", "/Users/me/x" },
        .{ "~", "/Users/me" },
        .{ "../../../../etc", "/etc" },
        .{ "/a/./b/../c", "/a/c" },
        .{ "", "/work/space" },
    };
    for (cases) |case| {
        const opened = try openedPath(allocator, std.mem.trim(u8, case[0], " \t\r\n"), true, context);
        defer allocator.free(opened);
        try testing.expectEqualStrings(case[1], opened);
    }
    // MetaWork's own readers neither trim nor expand `~`.
    const host_read = try openedPath(allocator, "~/x", false, context);
    defer allocator.free(host_read);
    try testing.expect(std.mem.endsWith(u8, host_read, "space/~/x"));
}

test "odd Windows spellings are named before anything is opened" {
    if (!windows_paths) return error.SkipZigTest;
    try testing.expect(deviceSpelling("\\\\?\\C:\\x"));
    try testing.expect(deviceSpelling("//./pipe/x"));
    try testing.expect(deviceSpelling("\\??\\C:\\x"));
    try testing.expect(!deviceSpelling("C:\\x"));
    try testing.expect(streamSpelling("C:\\x\\id_rsa:zone"));
    try testing.expect(!streamSpelling("C:\\x\\id_rsa::$DATA"));
    try testing.expect(!streamSpelling("C:\\x\\id_rsa"));
    const allocator = testing.allocator;
    const context: Context = .{ .workspace_root = "C:\\w", .home = "C:\\h" };
    // Nothing is opened, so nothing is allocated.
    try testing.expectEqual(PathState.network, (try resolvePath(allocator, "\\\\server\\share\\x", true, context)).state);
    try testing.expectEqual(PathState.device, (try resolvePath(allocator, "\\\\?\\C:\\x", true, context)).state);
    try testing.expectEqual(PathState.stream, (try resolvePath(allocator, "C:\\x\\a:b", true, context)).state);
}

test "the OS resolves case, missing tails and directories to the file they reach" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "Keys/Inner");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Keys/Inner/id_rsa", .data = "x" });
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const context: Context = .{ .workspace_root = root, .home = root };

    // An open file has the name its path resolves to.
    const opened = try tmp.dir.openFile(testing.io, "Keys/Inner/id_rsa", .{});
    defer opened.close(testing.io);
    const opened_name = (try openedName(allocator, testing.io, opened)).?;
    defer allocator.free(opened_name);
    const path = try std.fs.path.join(allocator, &.{ root, "Keys/Inner/id_rsa" });
    defer allocator.free(path);
    if (try finalName(allocator, path)) |final| {
        defer allocator.free(final);
        try testing.expectEqualStrings(final, opened_name);
    }

    var file = try establish(allocator, .builtin, "Read", "{\"file_path\":\"keys/inner/ID_RSA\"}", context);
    defer file.deinit(allocator);
    const file_target = file.target.path;
    if (fold_case) {
        try testing.expectEqual(PathState.file, file_target.state);
        try testing.expect(std.mem.endsWith(u8, file_target.final, "/Keys/Inner/id_rsa"));
    }

    var missing = try establish(allocator, .builtin, "Read", "{\"file_path\":\"Keys/Inner/new/key\"}", context);
    defer missing.deinit(allocator);
    try testing.expectEqual(PathState.missing, missing.target.path.state);
    try testing.expect(std.mem.endsWith(u8, missing.target.path.final, "/Keys/Inner/new/key"));

    var search = try establish(allocator, .builtin, "Glob", "{\"pattern\":\"*\"}", context);
    defer search.deinit(allocator);
    try testing.expectEqual(PathState.directory, search.target.path.state);

    var artifact = try establish(allocator, .builtin, "Grep", "{\"pattern\":\"x\",\"artifact_id\":\"a1\"}", context);
    defer artifact.deinit(allocator);
    try testing.expectEqual(PathState.artifact, artifact.target.path.state);

    var unreadable = try establish(allocator, .builtin, "Read", "{\"file_path\":7}", context);
    defer unreadable.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), unreadable.target.path.opened.len);
    try testing.expectEqual(PathState.unresolved, unreadable.target.path.state);

    var other = try establish(allocator, .builtin, "Bash", "{\"command\":\"ls\"}", context);
    defer other.deinit(allocator);
    try testing.expect(other.target == .none);

    var fetch = try establish(allocator, .builtin, "WebFetch", "{\"url\":\"https://Example.com/x\",\"prompt\":\"p\"}", context);
    defer fetch.deinit(allocator);
    try testing.expectEqualStrings("example.com", fetch.target.url.host);

    var copy = try fetch.clone(allocator);
    defer copy.deinit(allocator);
    try testing.expectEqualStrings("example.com", copy.target.url.host);
}

test "arguments without the path field name no path; a path field read another way is unresolved" {
    const allocator = testing.allocator;
    const context: Context = .{ .workspace_root = if (windows_paths) "C:\\w" else "/w", .home = if (windows_paths) "C:\\h" else "/h" };
    const Case = struct { namespace: Namespace = .builtin, tool: []const u8 = "Read", arguments: []const u8, state: PathState };
    for ([_]Case{
        .{ .arguments = "{}", .state = .absent },
        .{ .arguments = "{\"offset\":1,\"limit\":5}", .state = .absent },
        .{ .namespace = .host, .tool = "ViewImage", .arguments = "{\"question\":\"q\"}", .state = .absent },
        .{ .namespace = .host, .tool = "ReadOffice", .arguments = "{}", .state = .absent },
        // Write takes `path` too; Edit does not.
        .{ .tool = "Write", .arguments = "{\"content\":\"x\"}", .state = .absent },
        .{ .tool = "Edit", .arguments = "{\"path\":\"a.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}", .state = .absent },
        .{ .tool = "Write", .arguments = "{\"path\":7,\"content\":\"x\"}", .state = .unresolved },
        // A field the tool might take differently, or arguments that do not
        // decode as one object.
        .{ .arguments = "{\"file_path\":123}", .state = .unresolved },
        .{ .arguments = "{\"file_path\":null}", .state = .unresolved },
        .{ .arguments = "{\"file_path\":\"a.txt\",\"file_path\":\"~/.ssh/id_rsa\"}", .state = .unresolved },
        .{ .arguments = "{\"file_path\":", .state = .unresolved },
        .{ .arguments = "[]", .state = .unresolved },
        .{ .arguments = "", .state = .unresolved },
        .{ .namespace = .host, .tool = "ViewImage", .arguments = "{\"path\":7}", .state = .unresolved },
        // Read also opens `path`, so a Read with one names a path; MetaWork's
        // own readers take `path` only.
        .{ .arguments = "{\"path\":\"~/.ssh/id_rsa\"}", .state = .unresolved },
        .{ .namespace = .host, .tool = "ReadOffice", .arguments = "{\"file_path\":\"a.xlsx\"}", .state = .absent },
    }) |case| {
        var facts = try establish(allocator, case.namespace, case.tool, case.arguments, context);
        defer facts.deinit(allocator);
        testing.expectEqual(case.state, facts.target.path.state) catch |err| {
            std.debug.print("{s} {s}\n", .{ case.tool, case.arguments });
            return err;
        };
        try testing.expectEqual(@as(usize, 0), facts.target.path.opened.len);
        try testing.expectEqual(@as(usize, 0), facts.target.path.final.len);
    }
    // A search without a path searches the Workspace, and a fetch without a
    // URL has no host: neither names no path.
    var search = try establish(allocator, .builtin, "Grep", "{\"pattern\":\"x\"}", context);
    defer search.deinit(allocator);
    try testing.expect(search.target.path.state != .absent);
    var fetch = try establish(allocator, .builtin, "WebFetch", "{\"prompt\":\"p\"}", context);
    defer fetch.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), fetch.target.url.host.len);
}

const fold_case = builtin.os.tag == .windows or builtin.os.tag == .macos;
