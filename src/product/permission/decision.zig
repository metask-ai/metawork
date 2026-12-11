//! MetaWork's own permission decision for one AgentCore permission request.
//!
//! AgentCore asks; Product decides here what it can without a person, and
//! hands the rest to the reviewer or the card. The function is pure: no I/O,
//! no allocation, no other owner's state. Product freezes the request and the
//! facts on the main thread when it adopts the request, and answers Core with
//! allow_once or deny_once only — never a Core Session grant, which Core
//! clears on every rule update and at the first decision after a mode switch.
//!
//! Order (the first that applies wins):
//!   1. Hard limits, in every mode: a built-in Write or Edit into a protected
//!      directory (MetaWork's own data, less the automatic Workspaces kept
//!      there) is denied.
//!   2. Remembered denials of this Task, in every mode.
//!   3. Full access: Core only calls back here for its own safety ceiling
//!      (protected paths, credential stores) until MetaWork routes calls with
//!      ask rules of its own, and that ceiling stays a person's call.
//!   4. Hard to undo, or a write whose file cannot be keyed: never answered
//!      from a remembered allow.
//!   5. Remembered allows of this Task.
//!   6. Otherwise a person (or the reviewer) decides.

const std = @import("std");
const builtin = @import("builtin");
const agent = @import("metawork_agent_contract");

pub const Mode = enum { approval_required, full_access };
pub const Effect = enum { allow, deny };
pub const GrantKind = enum { exact_call, file_target };

/// A remembered answer, borrowed for one decision.
pub const Grant = struct {
    id: u64,
    effect: Effect,
    kind: GrantKind,
    tool_namespace: agent.PermissionToolNamespace,
    tool_name: []const u8,
    tool_binding: []const u8,
    /// Arguments digest for `exact_call`; normalized path key for `file_target`.
    key: []const u8,
};

pub const Request = struct {
    tool_namespace: agent.PermissionToolNamespace,
    tool_name: []const u8,
    tool_binding: []const u8,
    arguments_digest: []const u8,
    hard_to_undo: bool,
    /// A built-in Write or Edit: it changes the file `write_target_key` names.
    writes_file: bool = false,
    /// Normalized key of Core's `file_target` candidate, when it offered one.
    file_target_key: ?[]const u8 = null,
    /// Normalized key of the file a built-in Write or Edit would change; null
    /// when it cannot be keyed, and then no remembered allow answers it.
    write_target_key: ?[]const u8 = null,
};

pub const Facts = struct {
    mode: Mode,
    /// Normalized keys of directories no built-in tool may write into.
    protected_roots: []const []const u8 = &.{},
    /// Normalized keys of directories inside a protected one that stay
    /// writable (MetaWork's automatic Workspaces live in its data).
    writable_roots: []const []const u8 = &.{},
    grants: []const Grant = &.{},
};

pub const Source = union(enum) {
    hard_limit,
    grant: u64,
};

pub const Outcome = union(enum) {
    allow: Source,
    deny: Source,
    /// The reviewer or a person decides.
    ask,
};

pub fn decide(request: Request, facts: Facts) Outcome {
    if (request.write_target_key) |key| {
        if (protected(key, facts)) return .{ .deny = .hard_limit };
    }
    for (facts.grants) |grant| if (grant.effect == .deny and matches(grant, request)) return .{ .deny = .{ .grant = grant.id } };
    if (facts.mode == .full_access) return .ask;
    if (request.hard_to_undo) return .ask;
    // A write whose file cannot be keyed cannot be shown to stay out of the
    // protected directories.
    if (request.writes_file and request.write_target_key == null) return .ask;
    for (facts.grants) |grant| if (grant.effect == .allow and matches(grant, request)) return .{ .allow = .{ .grant = grant.id } };
    return .ask;
}

fn protected(key: []const u8, facts: Facts) bool {
    for (facts.writable_roots) |root| if (underRoot(key, root)) return false;
    for (facts.protected_roots) |root| if (underRoot(key, root)) return true;
    return false;
}

fn matches(grant: Grant, request: Request) bool {
    if (grant.tool_namespace != request.tool_namespace or
        !std.mem.eql(u8, grant.tool_name, request.tool_name) or
        !std.mem.eql(u8, grant.tool_binding, request.tool_binding))
        return false;
    return switch (grant.kind) {
        .exact_call => request.arguments_digest.len != 0 and std.mem.eql(u8, grant.key, request.arguments_digest),
        .file_target => if (request.file_target_key) |key| std.mem.eql(u8, grant.key, key) else false,
    };
}

/// Whether `key` names `root` itself or something under it. Both are keys
/// from `pathKey`, so separators and case already agree.
pub fn underRoot(key: []const u8, root: []const u8) bool {
    if (root.len == 0 or !std.mem.startsWith(u8, key, root)) return false;
    if (key.len == root.len) return true;
    return root[root.len - 1] == '/' or key[root.len] == '/';
}

/// The file systems MetaWork ships on ignore case by default.
pub const fold_case = builtin.os.tag == .windows or builtin.os.tag == .macos;
const windows_paths = builtin.os.tag == .windows;

pub const PathStyle = struct {
    windows: bool = windows_paths,
    fold_case: bool = fold_case,
};

/// A lexical comparison key for a path: separators unified to `/`, `.` and
/// `..` resolved, a relative path taken from `base`, the Windows long-path
/// prefix dropped, trailing dots and spaces of Windows segments dropped (the
/// Win32 layer drops them too), and ASCII case folded where the file system
/// ignores it. No I/O: 8.3 short names, junctions, symbolic and hard links
/// are not resolved, so the key can differ from the file the OS opens.
/// Returns null when the path cannot be keyed (empty, drive-relative, or
/// longer than `buffer`).
pub fn pathKey(buffer: []u8, path: []const u8, base: ?[]const u8, style: PathStyle) ?[]const u8 {
    if (path.len == 0) return null;
    var writer: KeyWriter = .{ .buffer = buffer, .style = style };
    const rest = writer.root(path) orelse blk: {
        const base_path = base orelse return null;
        const base_rest = writer.root(base_path) orelse return null;
        writer.segments(base_rest) orelse return null;
        break :blk path;
    };
    writer.segments(rest) orelse return null;
    return writer.finish();
}

const KeyWriter = struct {
    buffer: []u8,
    style: PathStyle,
    len: usize = 0,
    /// Length of the root prefix (`/`, `c:/`, or `//server/share/`), which `..` never removes.
    root_len: usize = 0,

    fn put(self: *KeyWriter, byte: u8) ?void {
        if (self.len == self.buffer.len) return null;
        self.buffer[self.len] = if (self.style.fold_case) std.ascii.toLower(byte) else byte;
        self.len += 1;
    }

    fn isSeparator(self: *const KeyWriter, byte: u8) bool {
        return byte == '/' or (self.style.windows and byte == '\\');
    }

    /// Writes the root of an absolute path and returns what follows it, or
    /// null when `path` is relative.
    fn root(self: *KeyWriter, raw: []const u8) ?[]const u8 {
        var path = raw;
        if (self.style.windows) {
            if (std.mem.startsWith(u8, path, "\\\\?\\") or std.mem.startsWith(u8, path, "//?/")) {
                path = path[4..];
                if (path.len >= 4 and std.ascii.eqlIgnoreCase(path[0..3], "UNC") and self.isSeparator(path[3])) {
                    path = path[4..];
                    return self.uncRoot(path);
                }
            }
            if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and self.isSeparator(path[2])) {
                self.len = 0;
                _ = self.put(path[0]) orelse return null;
                _ = self.put(':') orelse return null;
                _ = self.put('/') orelse return null;
                self.root_len = self.len;
                return path[3..];
            }
            if (path.len >= 2 and self.isSeparator(path[0]) and self.isSeparator(path[1])) return self.uncRoot(path[2..]);
            return null;
        }
        if (path.len >= 1 and path[0] == '/') {
            self.len = 0;
            _ = self.put('/') orelse return null;
            self.root_len = 1;
            return path[1..];
        }
        return null;
    }

    fn uncRoot(self: *KeyWriter, path: []const u8) ?[]const u8 {
        // `//server/share/` is the root; a bare server is not a path.
        var parts: usize = 0;
        var index: usize = 0;
        self.len = 0;
        _ = self.put('/') orelse return null;
        _ = self.put('/') orelse return null;
        while (parts < 2) {
            const start = index;
            while (index < path.len and !self.isSeparator(path[index])) index += 1;
            if (index == start) return null;
            for (path[start..index]) |byte| _ = self.put(byte) orelse return null;
            _ = self.put('/') orelse return null;
            parts += 1;
            if (index < path.len) index += 1 else if (parts < 2) return null;
        }
        self.root_len = self.len;
        return path[index..];
    }

    fn segments(self: *KeyWriter, path: []const u8) ?void {
        var start: usize = 0;
        var index: usize = 0;
        while (true) : (index += 1) {
            const at_end = index == path.len;
            if (!at_end and !self.isSeparator(path[index])) continue;
            const raw = path[start..index];
            start = index + 1;
            if (std.mem.eql(u8, raw, "..")) {
                self.parent();
            } else if (raw.len != 0 and !std.mem.eql(u8, raw, ".")) {
                // Win32 drops trailing dots and spaces from a name; a name of
                // only those names nothing and is skipped like `.`.
                const segment = if (self.style.windows) std.mem.trimEnd(u8, raw, ". ") else raw;
                if (segment.len != 0) {
                    if (self.len > self.root_len) _ = self.put('/') orelse return null;
                    for (segment) |byte| _ = self.put(byte) orelse return null;
                }
            }
            if (at_end) return;
        }
    }

    fn parent(self: *KeyWriter) void {
        while (self.len > self.root_len and self.buffer[self.len - 1] != '/') self.len -= 1;
        if (self.len > self.root_len) self.len -= 1;
    }

    fn finish(self: *KeyWriter) []const u8 {
        // A root keeps its trailing separator; anything below it has none.
        return self.buffer[0..self.len];
    }
};

const testing = std.testing;

fn testRequest(name: []const u8, digest: []const u8) Request {
    return .{ .tool_namespace = .builtin, .tool_name = name, .tool_binding = "", .arguments_digest = digest, .hard_to_undo = false };
}

fn testGrant(id: u64, effect: Effect, kind: GrantKind, name: []const u8, key: []const u8) Grant {
    return .{ .id = id, .effect = effect, .kind = kind, .tool_namespace = .builtin, .tool_name = name, .tool_binding = "", .key = key };
}

test "a remembered allow answers only the same tool with the same arguments" {
    const grants = [_]Grant{testGrant(7, .allow, .exact_call, "Bash", "aa")};
    const facts: Facts = .{ .mode = .approval_required, .grants = &grants };
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 7 } }, decide(testRequest("Bash", "aa"), facts));
    try testing.expectEqual(Outcome.ask, decide(testRequest("Bash", "bb"), facts));
    try testing.expectEqual(Outcome.ask, decide(testRequest("Write", "aa"), facts));
    var other_binding = testRequest("Bash", "aa");
    other_binding.tool_binding = "mcp-1";
    try testing.expectEqual(Outcome.ask, decide(other_binding, facts));
    var empty = testRequest("Bash", "");
    empty.arguments_digest = "";
    const empty_grant = [_]Grant{testGrant(8, .allow, .exact_call, "Bash", "")};
    try testing.expectEqual(Outcome.ask, decide(empty, .{ .mode = .approval_required, .grants = &empty_grant }));
}

test "a file grant answers the same tool on the same file, whatever the arguments" {
    const grants = [_]Grant{testGrant(3, .allow, .file_target, "Edit", "c:/w/a.txt")};
    var request = testRequest("Edit", "digest-1");
    request.file_target_key = "c:/w/a.txt";
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 3 } }, decide(request, .{ .mode = .approval_required, .grants = &grants }));
    request.file_target_key = "c:/w/b.txt";
    try testing.expectEqual(Outcome.ask, decide(request, .{ .mode = .approval_required, .grants = &grants }));
    var write = testRequest("Write", "digest-1");
    write.file_target_key = "c:/w/a.txt";
    try testing.expectEqual(Outcome.ask, decide(write, .{ .mode = .approval_required, .grants = &grants }));
    request.file_target_key = null;
    try testing.expectEqual(Outcome.ask, decide(request, .{ .mode = .approval_required, .grants = &grants }));
}

test "deny wins over allow, and a remembered denial holds in full access" {
    const grants = [_]Grant{
        testGrant(1, .allow, .exact_call, "Bash", "aa"),
        testGrant(2, .deny, .exact_call, "Bash", "aa"),
    };
    try testing.expectEqual(Outcome{ .deny = .{ .grant = 2 } }, decide(testRequest("Bash", "aa"), .{ .mode = .approval_required, .grants = &grants }));
    try testing.expectEqual(Outcome{ .deny = .{ .grant = 2 } }, decide(testRequest("Bash", "aa"), .{ .mode = .full_access, .grants = &grants }));
}

test "hard to undo is never answered from a remembered allow, but a denial still holds" {
    const allow = [_]Grant{testGrant(1, .allow, .exact_call, "Bash", "aa")};
    var request = testRequest("Bash", "aa");
    request.hard_to_undo = true;
    try testing.expectEqual(Outcome.ask, decide(request, .{ .mode = .approval_required, .grants = &allow }));
    const deny = [_]Grant{testGrant(2, .deny, .exact_call, "Bash", "aa")};
    try testing.expectEqual(Outcome{ .deny = .{ .grant = 2 } }, decide(request, .{ .mode = .approval_required, .grants = &deny }));
}

test "full access leaves Core's safety ceiling to a person and keeps hard limits" {
    const grants = [_]Grant{testGrant(1, .allow, .exact_call, "Write", "aa")};
    var request = testRequest("Write", "aa");
    request.writes_file = true;
    request.write_target_key = "c:/w/a.txt";
    try testing.expectEqual(Outcome.ask, decide(request, .{ .mode = .full_access, .grants = &grants }));
    request.write_target_key = "c:/data/workbench/x";
    const roots = [_][]const u8{"c:/data"};
    try testing.expectEqual(Outcome{ .deny = .hard_limit }, decide(request, .{ .mode = .full_access, .protected_roots = &roots }));
    try testing.expectEqual(Outcome{ .deny = .hard_limit }, decide(request, .{ .mode = .approval_required, .protected_roots = &roots, .grants = &grants }));
    request.write_target_key = "c:/database/x";
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(request, .{ .mode = .approval_required, .protected_roots = &roots, .grants = &grants }));
    // Automatic Workspaces inside the data directory stay writable.
    const writable = [_][]const u8{"c:/data/workspaces"};
    request.write_target_key = "c:/data/workspaces/w1/a.txt";
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(request, .{ .mode = .approval_required, .protected_roots = &roots, .writable_roots = &writable, .grants = &grants }));
    request.write_target_key = "c:/data/workspaces-old/a.txt";
    try testing.expectEqual(Outcome{ .deny = .hard_limit }, decide(request, .{ .mode = .approval_required, .protected_roots = &roots, .writable_roots = &writable, .grants = &grants }));
    // A write whose file cannot be keyed is left to a person.
    request.write_target_key = null;
    try testing.expectEqual(Outcome.ask, decide(request, .{ .mode = .approval_required, .protected_roots = &roots, .grants = &grants }));
}

test "under a root means the root itself or past one of its separators" {
    try testing.expect(underRoot("c:/data", "c:/data"));
    try testing.expect(underRoot("c:/data/x", "c:/data"));
    try testing.expect(!underRoot("c:/database", "c:/data"));
    try testing.expect(underRoot("c:/anything", "c:/"));
    try testing.expect(!underRoot("c:/x", ""));
}

fn expectKey(expected: ?[]const u8, path: []const u8, base: ?[]const u8, style: PathStyle) !void {
    var buffer: [256]u8 = undefined;
    const actual = pathKey(&buffer, path, base, style);
    if (expected) |value| {
        try testing.expect(actual != null);
        try testing.expectEqualStrings(value, actual.?);
    } else try testing.expect(actual == null);
}

test "Windows path keys agree across spellings Win32 treats as one" {
    const win: PathStyle = .{ .windows = true, .fold_case = true };
    try expectKey("c:/users/me/data/x.txt", "C:\\Users\\Me\\Data\\x.txt", null, win);
    try expectKey("c:/users/me/data/x.txt", "c:/users/me/./data//x.txt", null, win);
    try expectKey("c:/users/me/data/x.txt", "C:\\Users\\Me\\Other\\..\\Data\\x.txt", null, win);
    try expectKey("c:/users/me/data/x.txt", "\\\\?\\C:\\Users\\Me\\Data\\x.txt", null, win);
    try expectKey("c:/users/me/data/x.txt", "C:\\Users\\Me\\Data. \\x.txt", null, win);
    try expectKey("c:/users/me/data/x.txt", "Data\\x.txt", "C:\\Users\\Me", win);
    try expectKey("c:/users/me/data/x.txt", "..\\Me\\Data\\x.txt", "C:\\Users\\Me", win);
    try expectKey("c:/", "C:\\..\\..", null, win);
    try expectKey("//server/share/dir/x", "\\\\Server\\Share\\Dir\\x", null, win);
    try expectKey("//server/share/x", "\\\\?\\UNC\\server\\share\\x", null, win);
    try expectKey("//server/share/", "\\\\server\\share\\..\\..", null, win);
    try expectKey(null, "\\\\server", null, win);
    try expectKey(null, "C:relative", null, win);
    try expectKey(null, "relative", null, win);
    try expectKey(null, "", "C:\\", win);
}

test "POSIX path keys keep case unless the file system folds it" {
    try expectKey("/Users/Me/x", "/Users/Me/./x", null, .{ .windows = false, .fold_case = false });
    try expectKey("/users/me/x", "/Users/Me/x", null, .{ .windows = false, .fold_case = true });
    try expectKey("/a/b\\c", "/a/b\\c", null, .{ .windows = false, .fold_case = false });
    try expectKey("/w/x", "x", "/w", .{ .windows = false, .fold_case = false });
    try expectKey("/", "/../..", null, .{ .windows = false, .fold_case = false });
}

test "a key longer than its buffer is refused, not truncated" {
    var buffer: [8]u8 = undefined;
    try testing.expect(pathKey(&buffer, "C:\\abcdefghij", null, .{ .windows = true, .fold_case = true }) == null);
}
