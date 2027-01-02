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
//!      there) is denied, by the path as spelled or as the OS resolves it.
//!   2. Remembered denials of this Task, in every mode.
//!   3. MetaWork's own routine tools (`routine_host_tools`), in every mode:
//!      allowed. GenerateVideo and ManageMcp's add and remove still ask.
//!   4. Reads (Read, Grep, Glob, ViewImage, ReadOffice): allowed in full access;
//!      otherwise a read whose arguments name no path is allowed (and the tool
//!      refuses it), a target MetaWork cannot verify goes to a person, a target
//!      in a sensitive place (or a search reaching one) is allowed by a
//!      remembered allow for that path or goes to a person, and any other read
//!      is allowed.
//!   5. Fetches: allowed in full access; a URL MetaWork and curl might read
//!      differently goes to a person; a host the user wrote in this Task, or
//!      one this Task remembered, is allowed; others go to the reviewer or a
//!      person, who may remember the host for the Task.
//!   6. Built-in Bash in full access: allowed when routed by MetaWork's own
//!      sensitive-word rule (`command_place != null`) and it does not reach an
//!      OS credential store; commands without a sensitive-word match (raised by
//!      AgentCore's own safety ceiling), reaching a credential store, writing a
//!      stored password into a file as AgentCore reads them, or whose arguments
//!      cannot be inspected fall through and still ask a person.
//!   7. MCP tools: installing the server and ticking the tool authorized it,
//!      so outside full access a call AgentCore asked about by its own mode is
//!      allowed. Not allowed here: a tool the server's last complete listing
//!      declared destructive, which is asked about every time and never
//!      remembered; one no such listing described, or whose destructive hint
//!      is malformed; and arguments that hold a path to a sensitive place or
//!      cannot be read.
//!   8. Hard to undo, or a write whose file cannot be keyed: never answered
//!      from a remembered allow.
//!   9. Remembered allows of this Task, in every mode.
//!  10. Otherwise a person (or the reviewer) decides; in full access, what
//!      still reaches here is AgentCore's own safety ceiling (protected file
//!      writes, or stored passwords written into files) or costlier host
//!      tools, which stay a person's call; outside full access, a command or
//!      MCP arguments naming a sensitive place always goes to a person.

const std = @import("std");
const builtin = @import("builtin");
const agent = @import("metawork_agent_contract");
pub const sensitive = @import("sensitive.zig");
/// Commands whose remembered allow the card cannot state in full.
pub const command_programs = @import("command_programs.zig");
/// Shell commands reaching OS credential stores.
pub const credential_store = @import("credential_store.zig");

pub const Mode = enum { approval_required, full_access };
pub const Effect = enum { allow, deny };
pub const GrantKind = enum { exact_call, file_target, sensitive_read, domain };

/// How a read reaches what it names. A remembered place answers the same
/// access only: listing names is not reading contents.
pub const ReadAccess = enum {
    /// Read, ViewImage, ReadOffice: one file's contents.
    read,
    /// Glob: the names under a root.
    list,
    /// Grep: the contents under a root, matching lines shown.
    search,
};

/// A remembered answer, borrowed for one decision.
pub const Grant = struct {
    id: u64,
    effect: Effect,
    kind: GrantKind,
    tool_namespace: agent.PermissionToolNamespace,
    tool_name: []const u8,
    tool_binding: []const u8,
    /// Arguments digest for `exact_call`; normalized path key for
    /// `file_target` and `sensitive_read`; host for `domain`.
    key: []const u8,
    /// The access a `sensitive_read` covers.
    access: ?ReadAccess = null,
};

/// What a read reaches, from the facts the Agent established.
pub const Read = struct {
    access: ReadAccess = .read,
    /// False when MetaWork cannot verify where the path leads: a network,
    /// device or stream spelling, a path the OS would not resolve, or a path
    /// argument MetaWork cannot read the way the tool would.
    resolved: bool,
    /// AgentCore's own results for this Session: nothing on disk is named.
    artifact: bool = false,
    /// The arguments have no path field: the tool refuses them before it
    /// opens anything, so nothing is read.
    no_path: bool = false,
    /// Key of the path as the tool opens it.
    opened_key: ?[]const u8 = null,
    /// Key of the OS's final name for it.
    final_key: ?[]const u8 = null,

    fn key(self: Read) ?[]const u8 {
        return self.final_key orelse self.opened_key;
    }
};

pub const Fetch = struct {
    /// Null when the URL is not one MetaWork and curl read alike.
    host: ?[]const u8,
};

/// One annotation hint as the MCP server declared it.
pub const Hint = enum { absent, yes, no, invalid };

/// What an MCP server's last complete listing declared of the tool, and how
/// the call was asked about.
pub const Mcp = struct {
    /// False when no complete listing described the tool: nothing is known.
    observed: bool,
    destructive: Hint = .absent,
    /// AgentCore offered its Session choice: the ask is its mode's own, not
    /// its safety ceiling or an explicit rule, which MetaWork must not
    /// answer.
    asked_by_mode: bool = false,
    /// What the arguments name (`argumentsPlace`). A person decides a call
    /// whose arguments hold a path to a sensitive place, or cannot be read; the
    /// reviewer is not asked.
    arguments: ArgumentsPlace = .none,
};

/// What MCP arguments hold, as `argumentsPlace` reads them.
pub const ArgumentsPlace = union(enum) {
    /// No sensitive place, or the arguments were not read.
    none,
    place: sensitive.Id,
    /// The arguments do not decode, or nest deeper than MetaWork reads.
    unreadable,
};

/// What MetaWork reads of an MCP request: the Agent's facts, and whether
/// AgentCore offered its Session choice. A definition digest that is not 64
/// lower-case hex digits is not one MetaWork keys anything by, so nothing is
/// observed.
pub fn mcpRequest(target: ?agent.permission_facts.McpTarget, responses: []const agent.PermissionChoice) Mcp {
    const asked_by_mode = std.mem.indexOfScalar(agent.PermissionChoice, responses, .allow_session) != null;
    const facts = target orelse return .{ .observed = false, .asked_by_mode = asked_by_mode };
    if (!facts.observed or !definitionDigest(facts.digest)) return .{ .observed = false, .asked_by_mode = asked_by_mode };
    return .{
        .observed = true,
        .destructive = hint(facts.destructive),
        .asked_by_mode = asked_by_mode,
    };
}

fn hint(value: agent.permission_facts.McpHint) Hint {
    return switch (value) {
        .absent => .absent,
        .yes => .yes,
        .no => .no,
        .invalid => .invalid,
    };
}

fn definitionDigest(digest: []const u8) bool {
    if (digest.len != 64) return false;
    for (digest) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

/// Deepest nesting of arguments this module reads; deeper is unreadable.
const max_argument_depth: usize = 64;

/// The first sensitive place a string in MCP arguments is a path to: the
/// place itself or something in it. Only a string that is a path as a whole
/// counts, absolute or under the user's home (`~/`). Text that mentions a
/// path does not, nor does a directory above a place, which tools are given
/// as the place to work in, nor an object's keys. Like a command's words, it
/// reads text only: a relative path, a URL and a command line are not judged.
pub fn argumentsPlace(allocator: std.mem.Allocator, arguments_json: []const u8, roots: sensitive.Roots) std.mem.Allocator.Error!ArgumentsPlace {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments_json, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .unreadable;
    defer parsed.deinit();
    return valuePlace(parsed.value, roots, 0);
}

fn valuePlace(value: std.json.Value, roots: sensitive.Roots, depth: usize) ArgumentsPlace {
    if (depth > max_argument_depth) return .unreadable;
    switch (value) {
        .string => |text| if (textPlace(text, roots)) |place| return .{ .place = place },
        .array => |array| for (array.items) |item| {
            const found = valuePlace(item, roots, depth + 1);
            if (found != .none) return found;
        },
        .object => |object| for (object.values()) |item| {
            const found = valuePlace(item, roots, depth + 1);
            if (found != .none) return found;
        },
        else => {},
    }
    return .none;
}

fn textPlace(text: []const u8, roots: sensitive.Roots) ?sensitive.Id {
    // Several lines are text, whatever the first one looks like.
    if (std.mem.indexOfAny(u8, text, "\r\n") != null) return null;
    var buffer: [4096]u8 = undefined;
    const under_home = std.mem.startsWith(u8, text, "~/") or std.mem.startsWith(u8, text, "~\\");
    const key = if (under_home)
        pathKey(&buffer, std.mem.trimStart(u8, text[2..], "/\\"), roots.home orelse return null, .{})
    else
        pathKey(&buffer, text, null, .{});
    return sensitive.place(roots, key orelse return null);
}

pub const Request = struct {
    tool_namespace: agent.PermissionToolNamespace,
    tool_name: []const u8,
    tool_binding: []const u8,
    arguments_digest: []const u8,
    hard_to_undo: bool,
    /// A built-in Write or Edit: it changes the file `write_target_key` names.
    writes_file: bool = false,
    /// Normalized key of Core's `file_target` candidate, when it offered one:
    /// the file itself, every link on the way followed.
    file_target_key: ?[]const u8 = null,
    /// Normalized key of the file a built-in Write or Edit would change; null
    /// when it cannot be keyed, and then no remembered allow answers it.
    write_target_key: ?[]const u8 = null,
    /// Key of the OS's final name for that file, when the Agent resolved it.
    write_final_key: ?[]const u8 = null,
    /// Key of the path as the call spells it, no link followed.
    write_opened_key: ?[]const u8 = null,
    /// A read: Read, Grep, Glob, ViewImage or ReadOffice.
    read: ?Read = null,
    /// A WebFetch.
    fetch: ?Fetch = null,
    /// The sensitive place a Bash command names in its text.
    command_place: ?sensitive.Id = null,
    /// True when a built-in Bash command reaches an OS credential store,
    /// AgentCore says it would write a stored password into a file, or its
    /// arguments could not be inspected (fail closed).
    reaches_credential_store: bool = false,
    /// An MCP tool.
    mcp: ?Mcp = null,
    /// What a ManageMcp call does, when its arguments decode.
    manage_mcp: ?agent.mcp_manage.Action = null,
    /// A ManageScheduledTasks call.
    scheduled_tasks: ?ScheduledTasksCall = null,
    /// A SeparateTask call.
    separate_task: ?SeparateTaskCall = null,
};

pub const ScheduledTasksCall = struct {
    /// What the call does, when its arguments decode.
    action: ?agent.scheduled_tasks.Action,
    /// Raised in a scheduled run, which nobody may be watching.
    unattended: bool,
};

pub const SeparateTaskCall = struct {
    /// What the call does, when its arguments decode.
    action: ?agent.separate_task.Action,
    /// The user sent the message its turn works on (`task_policy.sentByUser`),
    /// which is when Control carries it out at all.
    sent_by_user: bool,
};

pub const Facts = struct {
    mode: Mode,
    /// Normalized keys of directories no built-in tool may write into.
    protected_roots: []const []const u8 = &.{},
    /// Normalized keys of directories inside a protected one that stay
    /// writable (MetaWork's automatic Workspaces live in its data).
    writable_roots: []const []const u8 = &.{},
    grants: []const Grant = &.{},
    /// The sensitive places, resolved.
    places: sensitive.Roots = .{},
    /// Hosts the user wrote in this Task's own messages.
    user_hosts: []const []const u8 = &.{},
};

pub const Source = union(enum) {
    hard_limit,
    grant: u64,
    /// A read that reaches no sensitive place or names no path, a fetch in
    /// full access, or ManageMcp's list, which reads only what the MCP page
    /// shows.
    routine,
    /// One of MetaWork's own routine tools (`routine_host_tools`).
    routine_host_tool,
    /// A fetch of a host the user wrote in this Task.
    user_named_host,
    /// An MCP tool the user installed and ticked, asked about only by
    /// AgentCore's mode.
    mcp_tool,
};

/// Why a request needs a person, when MetaWork knows a reason to show.
pub const Reason = union(enum) {
    sensitive_location: sensitive.Id,
    /// A path MetaWork cannot verify (`Read.resolved` false).
    unverifiable_path,
    sensitive_command: sensitive.Id,
    /// A URL MetaWork and curl might read differently.
    unverifiable_url,
};

/// A remembered answer MetaWork offers for the Task, beyond Core's own
/// candidate (which `exact_call` and `file_target` take).
pub const Remember = union(enum) {
    sensitive_read: struct { place: sensitive.Id, key: []const u8, access: ReadAccess },
    domain: []const u8,
};

pub const Ask = struct {
    reason: ?Reason = null,
    /// False: a person decides; the reviewer is not asked.
    reviewable: bool = true,
    remember: ?Remember = null,
    /// False: nothing about this answer is remembered, allow or deny. A tool
    /// its server declared destructive is asked about every time.
    rememberable: bool = true,
};

pub const Outcome = union(enum) {
    allow: Source,
    deny: Source,
    /// The reviewer or a person decides.
    ask: Ask,
};

/// MetaWork's own tools whose effect is routine, allowed in every mode once
/// no denial applies, with nobody asked:
/// - PresentFiles shows the person files the Task already holds;
/// - LoadPythonRuntime only says where the Office component is; its card
///   asks before anything is downloaded, in every mode;
/// - GenerateImage and GenerateAudio write a new file into the Workspace,
///   which a Task writes to without asking in manual approval too, and spend
///   the credit the person asked them to spend.
/// GenerateVideo costs far more and runs far longer, and still asks; so do
/// ManageMcp's add and remove. Only the Host namespace's tools are these: a
/// same-named MCP or built-in tool is not (as in `hostToolPermissionContext`).
/// ManageMemory writes only MetaWork's own memory notes, which the
/// conversation's card shows and Settings undoes; a Run without memory never
/// reaches it. SearchKnowledge only reads the user's own knowledge spaces, once
/// they started using them.
pub const routine_host_tools = [_][]const u8{ "PresentFiles", "LoadPythonRuntime", "GenerateImage", "GenerateAudio", "ManageMemory", "SearchKnowledge" };

fn routineHostTool(request: Request) bool {
    if (request.tool_namespace != .host) return false;
    for (routine_host_tools) |name| if (std.mem.eql(u8, request.tool_name, name)) return true;
    return false;
}

pub fn decide(request: Request, facts: Facts) Outcome {
    for ([_]?[]const u8{ request.write_target_key, request.write_final_key, request.write_opened_key }) |candidate| {
        if (candidate) |key| if (protected(key, facts)) return .{ .deny = .hard_limit };
    }
    for (facts.grants) |grant| if (grant.effect == .deny and matches(grant, request)) return .{ .deny = .{ .grant = grant.id } };
    if (routineHostTool(request)) return .{ .allow = .routine_host_tool };
    if (request.read) |read| return decideRead(read, facts);
    if (request.scheduled_tasks) |call| {
        // A scheduled run never makes or changes a scheduled task: that
        // would let a plan copy itself.
        if (call.unattended) return .{ .deny = .hard_limit };
        // A list reads only what the Scheduled Tasks page shows. Every other
        // call makes, changes or removes a plan that later runs unattended:
        // asked every time, nothing remembered.
        if (call.action == .list) return .{ .allow = .routine };
        return .{ .ask = .{ .rememberable = false } };
    }
    if (request.separate_task) |call| {
        // A read gives back only what the user can open themselves. Nobody is
        // asked about a call that can do nothing: Control refuses one from a
        // turn the user did not send, whatever is answered here, and the tool
        // one whose arguments do not decode. Each says why.
        if (call.action != .start or !call.sent_by_user) return .{ .allow = .routine };
        // Only the user lets one start: no reviewer, in no mode, and nothing
        // remembered. Full access asks about nothing.
        return if (facts.mode == .full_access) .{ .allow = .routine } else .{ .ask = .{ .reviewable = false, .rememberable = false } };
    }
    if (request.manage_mcp) |action| switch (action) {
        .list => return .{ .allow = .routine },
        // A removal retires the server's credentials and grants; it is
        // asked about every time, like a tool its server declares
        // destructive.
        .remove => return .{ .ask = .{ .rememberable = false } },
        .add => {},
    };
    if (request.fetch) |fetch| return decideFetch(fetch, facts);
    // In full access, AgentCore still routes Bash commands matching MetaWork's
    // fixed sensitive-word rules so a live mid-Run switch back to manual takes
    // effect on the very next call. Auto-allow only those routed commands
    // (`command_place != null`) unless they also reach an OS credential store,
    // as MetaWork or AgentCore reads them, or could not be inspected; an
    // unrouted Bash request (`command_place == null`) in full access could only
    // have come from AgentCore's own safety ceiling and stays a person's call.
    if (facts.mode == .full_access and
        request.tool_namespace == .builtin and
        std.mem.eql(u8, request.tool_name, "Bash") and
        request.command_place != null and
        !request.reaches_credential_store)
    {
        return .{ .allow = .routine };
    }
    // A person decides what a command or an MCP tool's arguments name.
    const command: Ask = if (request.command_place) |place|
        .{ .reason = .{ .sensitive_command = place }, .reviewable = false }
    else if (request.mcp) |mcp| switch (mcp.arguments) {
        .none => .{},
        .place => |place| .{ .reason = .{ .sensitive_location = place }, .reviewable = false },
        .unreadable => .{ .reviewable = false },
    } else .{};
    if (request.mcp) |mcp| if (mcp.observed) {
        // Whatever else it declares.
        if (mcp.destructive == .yes) {
            var ask = command;
            ask.rememberable = false;
            return .{ .ask = ask };
        }
        // A malformed hint leaves unknown whether the server meant to declare
        // the tool destructive.
        if (facts.mode != .full_access and mcp.destructive != .invalid and mcp.asked_by_mode and mcp.arguments == .none)
            return .{ .allow = .mcp_tool };
    };
    if (request.hard_to_undo) return .{ .ask = command };
    // A write whose file cannot be keyed cannot be shown to stay out of the
    // protected directories.
    if (request.writes_file and request.write_target_key == null) return .{ .ask = command };
    for (facts.grants) |grant| if (grant.effect == .allow and matches(grant, request)) return .{ .allow = .{ .grant = grant.id } };
    return .{ .ask = command };
}

fn decideRead(read: Read, facts: Facts) Outcome {
    if (facts.mode == .full_access) return .{ .allow = .routine };
    if (read.artifact or read.no_path) return .{ .allow = .routine };
    if (!read.resolved) return .{ .ask = .{ .reason = .unverifiable_path, .reviewable = false } };
    const place = readPlace(read, facts.places) orelse return .{ .allow = .routine };
    const key = read.key().?;
    for (facts.grants) |grant| {
        if (grant.effect == .allow and grant.kind == .sensitive_read and grant.access == read.access and std.mem.eql(u8, grant.key, key))
            return .{ .allow = .{ .grant = grant.id } };
    }
    return .{ .ask = .{
        .reason = .{ .sensitive_location = place },
        .reviewable = false,
        .remember = .{ .sensitive_read = .{ .place = place, .key = key, .access = read.access } },
    } };
}

/// The place a read reaches by its final path or by the path as opened: a
/// junction out of a place, or into one, is caught either way.
fn readPlace(read: Read, roots: sensitive.Roots) ?sensitive.Id {
    for ([_]?[]const u8{ read.final_key, read.opened_key }) |candidate| {
        const key = candidate orelse continue;
        const found = if (read.access != .read) sensitive.reachedBySearch(roots, key) else sensitive.place(roots, key);
        if (found) |place| return place;
    }
    return null;
}

fn decideFetch(fetch: Fetch, facts: Facts) Outcome {
    if (facts.mode == .full_access) return .{ .allow = .routine };
    const host = fetch.host orelse return .{ .ask = .{ .reason = .unverifiable_url, .reviewable = false } };
    for (facts.user_hosts) |user_host| if (std.mem.eql(u8, user_host, host)) return .{ .allow = .user_named_host };
    for (facts.grants) |grant| {
        if (grant.effect == .allow and grant.kind == .domain and std.mem.eql(u8, grant.key, host))
            return .{ .allow = .{ .grant = grant.id } };
    }
    return .{ .ask = .{ .remember = .{ .domain = host } } };
}

fn protected(key: []const u8, facts: Facts) bool {
    for (facts.writable_roots) |root| if (underRoot(key, root)) return false;
    for (facts.protected_roots) |root| if (underRoot(key, root)) return true;
    return false;
}

fn matches(grant: Grant, request: Request) bool {
    // A place is remembered for every read, a host for every fetch.
    switch (grant.kind) {
        .sensitive_read => return if (request.read) |read|
            grant.access == read.access and (if (read.key()) |key| std.mem.eql(u8, grant.key, key) else false)
        else
            false,
        .domain => return if (request.fetch) |fetch|
            (if (fetch.host) |host| std.mem.eql(u8, grant.key, host) else false)
        else
            false,
        .exact_call, .file_target => {},
    }
    if (grant.tool_namespace != request.tool_namespace or
        !std.mem.eql(u8, grant.tool_name, request.tool_name) or
        !std.mem.eql(u8, grant.tool_binding, request.tool_binding))
        return false;
    return switch (grant.kind) {
        .exact_call => request.arguments_digest.len != 0 and std.mem.eql(u8, grant.key, request.arguments_digest),
        // A denial holds for the file and for the path as the call spells it.
        .file_target => (if (request.file_target_key) |key| std.mem.eql(u8, grant.key, key) else false) or
            (grant.effect == .deny and if (request.write_opened_key) |key| std.mem.eql(u8, grant.key, key) else false),
        .sensitive_read, .domain => unreachable,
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

const asked: Outcome = .{ .ask = .{} };

fn testRequest(name: []const u8, digest: []const u8) Request {
    return .{ .tool_namespace = .builtin, .tool_name = name, .tool_binding = "", .arguments_digest = digest, .hard_to_undo = false };
}

fn testGrant(id: u64, effect: Effect, kind: GrantKind, name: []const u8, key: []const u8) Grant {
    return .{ .id = id, .effect = effect, .kind = kind, .tool_namespace = .builtin, .tool_name = name, .tool_binding = "", .key = key };
}

test "MetaWork's routine tools run unasked in every mode, after any denial; costlier and same-named tools still ask" {
    for ([_]Mode{ .approval_required, .full_access }) |mode| for (routine_host_tools) |name| {
        var request = testRequest(name, "d1");
        request.tool_namespace = .host;
        // Even a request Core marks hard to undo: the rule is the tool's.
        for ([_]bool{ false, true }) |hard_to_undo| {
            request.hard_to_undo = hard_to_undo;
            try testing.expectEqual(Outcome{ .allow = .routine_host_tool }, decide(request, .{ .mode = mode }));
        }
        request.hard_to_undo = false;
        // A denial remembered for this call comes first.
        var grants = [_]Grant{testGrant(3, .deny, .exact_call, name, "d1")};
        grants[0].tool_namespace = .host;
        try testing.expectEqual(Outcome{ .deny = .{ .grant = 3 } }, decide(request, .{ .mode = mode, .grants = &grants }));
        // A same-named built-in or MCP tool is not MetaWork's.
        for ([_]agent.PermissionToolNamespace{ .builtin, .mcp }) |namespace| {
            request.tool_namespace = namespace;
            try testing.expect(decide(request, .{ .mode = mode }) == .ask);
        }
    };
    for ([_][]const u8{ "GenerateVideo", "SomethingElse" }) |name| {
        var request = testRequest(name, "d1");
        request.tool_namespace = .host;
        try testing.expectEqual(asked, decide(request, .{ .mode = .approval_required }));
    }
}

test "a remembered allow answers only the same tool with the same arguments" {
    const grants = [_]Grant{testGrant(7, .allow, .exact_call, "Bash", "aa")};
    const facts: Facts = .{ .mode = .approval_required, .grants = &grants };
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 7 } }, decide(testRequest("Bash", "aa"), facts));
    try testing.expectEqual(asked, decide(testRequest("Bash", "bb"), facts));
    try testing.expectEqual(asked, decide(testRequest("Write", "aa"), facts));
    var other_binding = testRequest("Bash", "aa");
    other_binding.tool_binding = "mcp-1";
    try testing.expectEqual(asked, decide(other_binding, facts));
    var empty = testRequest("Bash", "");
    empty.arguments_digest = "";
    const empty_grant = [_]Grant{testGrant(8, .allow, .exact_call, "Bash", "")};
    try testing.expectEqual(asked, decide(empty, .{ .mode = .approval_required, .grants = &empty_grant }));
}

test "ManageScheduledTasks lists without asking, asks every write and refuses unattended calls" {
    var list = testRequest(agent.scheduled_tasks.name, "d1");
    list.tool_namespace = .host;
    list.scheduled_tasks = .{ .action = .list, .unattended = false };
    try std.testing.expectEqual(Outcome{ .allow = .routine }, decide(list, .{ .mode = .approval_required }));
    for ([_]?agent.scheduled_tasks.Action{ .create, .update, .delete, null }) |action| {
        var write = list;
        write.scheduled_tasks = .{ .action = action, .unattended = false };
        const grants = [_]Grant{testGrant(1, .allow, .exact_call, agent.scheduled_tasks.name, "d1")};
        try std.testing.expectEqual(Outcome{ .ask = .{ .rememberable = false } }, decide(write, .{ .mode = .approval_required, .grants = &grants }));
    }
    for ([_]?agent.scheduled_tasks.Action{ .list, .create, .update, .delete, null }) |action| {
        var unattended = list;
        unattended.scheduled_tasks = .{ .action = action, .unattended = true };
        try std.testing.expectEqual(Outcome{ .deny = .hard_limit }, decide(unattended, .{ .mode = .approval_required }));
    }
}

test "only a person lets a separate Task start, and a call that can do nothing asks nobody" {
    var start = testRequest(agent.separate_task.name, "d1");
    start.tool_namespace = .host;
    start.separate_task = .{ .action = .start, .sent_by_user = true };
    const grants = [_]Grant{testGrant(1, .allow, .exact_call, agent.separate_task.name, "d1")};
    try testing.expectEqual(Outcome{ .ask = .{ .reviewable = false, .rememberable = false } }, decide(start, .{ .mode = .approval_required, .grants = &grants }));
    try testing.expectEqual(Outcome{ .allow = .routine }, decide(start, .{ .mode = .full_access }));
    for ([_]SeparateTaskCall{
        .{ .action = .read, .sent_by_user = true },
        .{ .action = null, .sent_by_user = true },
        .{ .action = .start, .sent_by_user = false },
    }) |call| {
        var other = start;
        other.separate_task = call;
        try testing.expectEqual(Outcome{ .allow = .routine }, decide(other, .{ .mode = .approval_required }));
    }
}

test "ManageMcp's list is answered in every mode and a remove is asked every time" {
    var list = testRequest(agent.mcp_manage.name, "d1");
    list.tool_namespace = .host;
    list.manage_mcp = .list;
    for ([_]Mode{ .approval_required, .full_access }) |mode|
        try testing.expectEqual(Outcome{ .allow = .routine }, decide(list, .{ .mode = mode }));
    var remove = list;
    remove.manage_mcp = .remove;
    const grants = [_]Grant{testGrant(1, .allow, .exact_call, agent.mcp_manage.name, "d1")};
    var granted = grants;
    granted[0].tool_namespace = .host;
    const removal = decide(remove, .{ .mode = .approval_required, .grants = &granted });
    try testing.expect(removal == .ask and !removal.ask.rememberable);
    var add = list;
    add.manage_mcp = .add;
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(add, .{ .mode = .approval_required, .grants = &granted }));
}

test "a file grant answers the same tool on the same file, whatever the arguments" {
    const grants = [_]Grant{testGrant(3, .allow, .file_target, "Edit", "c:/w/a.txt")};
    var request = testRequest("Edit", "digest-1");
    request.file_target_key = "c:/w/a.txt";
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 3 } }, decide(request, .{ .mode = .approval_required, .grants = &grants }));
    request.file_target_key = "c:/w/b.txt";
    try testing.expectEqual(asked, decide(request, .{ .mode = .approval_required, .grants = &grants }));
    var write = testRequest("Write", "digest-1");
    write.file_target_key = "c:/w/a.txt";
    try testing.expectEqual(asked, decide(write, .{ .mode = .approval_required, .grants = &grants }));
    request.file_target_key = null;
    try testing.expectEqual(asked, decide(request, .{ .mode = .approval_required, .grants = &grants }));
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
    try testing.expectEqual(asked, decide(request, .{ .mode = .approval_required, .grants = &allow }));
    const deny = [_]Grant{testGrant(2, .deny, .exact_call, "Bash", "aa")};
    try testing.expectEqual(Outcome{ .deny = .{ .grant = 2 } }, decide(request, .{ .mode = .approval_required, .grants = &deny }));
}

test "full access leaves ungranted Core safety prompts to a person, honors remembered grants, and keeps hard limits" {
    const grants = [_]Grant{testGrant(1, .allow, .exact_call, "Write", "aa")};
    var request = testRequest("Write", "aa");
    request.writes_file = true;
    request.write_target_key = "c:/w/a.txt";
    // Without a grant, Core's safety ceiling still asks a person.
    try testing.expectEqual(asked, decide(request, .{ .mode = .full_access }));
    // A remembered non-hard-to-undo Task grant answers in full_access too.
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(request, .{ .mode = .full_access, .grants = &grants }));
    // Hard-to-undo never uses a remembered allow in full_access either.
    request.hard_to_undo = true;
    try testing.expectEqual(asked, decide(request, .{ .mode = .full_access, .grants = &grants }));
    request.hard_to_undo = false;
    request.write_target_key = "c:/data/workbench/x";
    const roots = [_][]const u8{"c:/data"};
    try testing.expectEqual(Outcome{ .deny = .hard_limit }, decide(request, .{ .mode = .full_access, .protected_roots = &roots, .grants = &grants }));
    try testing.expectEqual(Outcome{ .deny = .hard_limit }, decide(request, .{ .mode = .approval_required, .protected_roots = &roots, .grants = &grants }));
    request.write_target_key = "c:/database/x";
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(request, .{ .mode = .approval_required, .protected_roots = &roots, .grants = &grants }));
    // Automatic Workspaces inside the data directory stay writable.
    const writable = [_][]const u8{"c:/data/workspaces"};
    request.write_target_key = "c:/data/workspaces/w1/a.txt";
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(request, .{ .mode = .approval_required, .protected_roots = &roots, .writable_roots = &writable, .grants = &grants }));
    request.write_target_key = "c:/data/workspaces-old/a.txt";
    try testing.expectEqual(Outcome{ .deny = .hard_limit }, decide(request, .{ .mode = .approval_required, .protected_roots = &roots, .writable_roots = &writable, .grants = &grants }));
    // A write whose file cannot be keyed is left to a person in every mode.
    request.write_target_key = null;
    try testing.expectEqual(asked, decide(request, .{ .mode = .approval_required, .protected_roots = &roots, .grants = &grants }));
    try testing.expectEqual(asked, decide(request, .{ .mode = .full_access, .protected_roots = &roots, .grants = &grants }));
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

const test_places = [_]sensitive.Root{
    .{ .id = .ssh, .key = "c:/users/me/.ssh" },
    .{ .id = .metawork_data, .key = "c:/data/workbench" },
};

fn readRequest(read: Read) Request {
    var request = testRequest("Read", "dd");
    request.read = read;
    return request;
}

test "a read outside every place is allowed in every mode, a place goes to a person" {
    const facts: Facts = .{ .mode = .approval_required, .places = .{ .roots = &test_places } };
    try testing.expectEqual(Outcome{ .allow = .routine }, decide(readRequest(.{ .resolved = true, .opened_key = "c:/w/a.txt", .final_key = "c:/w/a.txt" }), facts));
    const ssh = decide(readRequest(.{ .resolved = true, .opened_key = "c:/w/link/id_rsa", .final_key = "c:/users/me/.ssh/id_rsa" }), facts);
    try testing.expectEqual(sensitive.Id.ssh, ssh.ask.reason.?.sensitive_location);
    try testing.expect(!ssh.ask.reviewable);
    try testing.expectEqualStrings("c:/users/me/.ssh/id_rsa", ssh.ask.remember.?.sensitive_read.key);
    // A path as opened into a place counts even when the OS names it elsewhere.
    const opened = decide(readRequest(.{ .resolved = true, .opened_key = "c:/users/me/.ssh/config", .final_key = "d:/keys/config" }), facts);
    try testing.expectEqual(sensitive.Id.ssh, opened.ask.reason.?.sensitive_location);
    // Full access allows reads directly (including during a mid-Run switch
    // before rules sync), while remembered denials still win.
    var full = facts;
    full.mode = .full_access;
    try testing.expectEqual(Outcome{ .allow = .routine }, decide(readRequest(.{ .resolved = true, .final_key = "c:/users/me/.ssh/x" }), full));
    try testing.expectEqual(Outcome{ .allow = .routine }, decide(readRequest(.{ .resolved = true, .final_key = "c:/w/a.txt" }), full));
    try testing.expectEqual(Outcome{ .allow = .routine }, decide(readRequest(.{ .resolved = false }), full));
    try testing.expectEqual(Outcome{ .allow = .routine }, decide(readRequest(.{ .resolved = false, .artifact = true }), facts));
}

test "a read that names no path is the tool's to refuse in every mode, and a remembered denial still wins" {
    const grants = [_]Grant{testGrant(6, .deny, .exact_call, "Read", "dd")};
    for ([_]Mode{ .approval_required, .full_access }) |mode| {
        var facts: Facts = .{ .mode = mode, .places = .{ .roots = &test_places } };
        for ([_]ReadAccess{ .read, .list, .search }) |access|
            try testing.expectEqual(Outcome{ .allow = .routine }, decide(readRequest(.{ .access = access, .resolved = false, .no_path = true }), facts));
        // A path MetaWork cannot verify goes to a person in approval_required,
        // and runs directly in full_access.
        const odd = decide(readRequest(.{ .resolved = false }), facts);
        if (mode == .approval_required) {
            try testing.expect(odd.ask.reason.? == .unverifiable_path);
            try testing.expect(!odd.ask.reviewable);
            try testing.expect(odd.ask.remember == null);
        } else {
            try testing.expectEqual(Outcome{ .allow = .routine }, odd);
        }
        facts.grants = &grants;
        try testing.expectEqual(Outcome{ .deny = .{ .grant = 6 } }, decide(readRequest(.{ .resolved = false, .no_path = true }), facts));
    }
}

test "a search reaches the places inside its root, and this Task's attachments are read by design" {
    var facts: Facts = .{ .mode = .approval_required, .places = .{ .roots = &test_places, .exception = "c:/data/workbench/attachments/7" } };
    try testing.expectEqual(sensitive.Id.ssh, decide(readRequest(.{ .access = .search, .resolved = true, .final_key = "c:/users/me" }), facts).ask.reason.?.sensitive_location);
    try testing.expectEqual(Outcome{ .allow = .routine }, decide(readRequest(.{ .resolved = true, .final_key = "c:/users/me" }), facts));
    try testing.expectEqual(Outcome{ .allow = .routine }, decide(readRequest(.{ .resolved = true, .final_key = "c:/data/workbench/attachments/7/a.png" }), facts));
    try testing.expectEqual(sensitive.Id.metawork_data, decide(readRequest(.{ .resolved = true, .final_key = "c:/data/workbench/attachments/8/a.png" }), facts).ask.reason.?.sensitive_location);
    facts.places.exception = null;
    try testing.expectEqual(sensitive.Id.metawork_data, decide(readRequest(.{ .resolved = true, .final_key = "c:/data/workbench/attachments/7/a.png" }), facts).ask.reason.?.sensitive_location);
}

test "a remembered place answers the same access to that exact path, and a denial wins" {
    var grants = [_]Grant{testGrant(4, .allow, .sensitive_read, "ViewImage", "c:/users/me/.ssh/config")};
    grants[0].access = .read;
    const facts: Facts = .{ .mode = .approval_required, .places = .{ .roots = &test_places }, .grants = &grants };
    // Any tool reading the file's contents.
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 4 } }, decide(readRequest(.{ .resolved = true, .final_key = "c:/users/me/.ssh/config" }), facts));
    try testing.expect(decide(readRequest(.{ .resolved = true, .final_key = "c:/users/me/.ssh/id_rsa" }), facts) == .ask);
    grants[0].effect = .deny;
    try testing.expectEqual(Outcome{ .deny = .{ .grant = 4 } }, decide(readRequest(.{ .resolved = true, .final_key = "c:/users/me/.ssh/config" }), facts));
}

test "a place remembered for listing names does not answer a search of its contents" {
    var grants = [_]Grant{testGrant(5, .allow, .sensitive_read, "Glob", "c:/users/me/.ssh")};
    grants[0].access = .list;
    const facts: Facts = .{ .mode = .approval_required, .places = .{ .roots = &test_places }, .grants = &grants };
    var glob = readRequest(.{ .access = .list, .resolved = true, .final_key = "c:/users/me/.ssh" });
    glob.tool_name = "Glob";
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 5 } }, decide(glob, facts));
    var grep = readRequest(.{ .access = .search, .resolved = true, .final_key = "c:/users/me/.ssh" });
    grep.tool_name = "Grep";
    const asked_grep = decide(grep, facts);
    try testing.expectEqual(ReadAccess.search, asked_grep.ask.remember.?.sensitive_read.access);
    try testing.expect(decide(readRequest(.{ .resolved = true, .final_key = "c:/users/me/.ssh" }), facts) == .ask);
    // A remembered denial holds for its own access only, too.
    grants[0].effect = .deny;
    try testing.expectEqual(Outcome{ .deny = .{ .grant = 5 } }, decide(glob, facts));
    try testing.expect(decide(grep, facts) == .ask);
}

fn fetchRequest(host: ?[]const u8) Request {
    var request = testRequest("WebFetch", "ff");
    request.fetch = .{ .host = host };
    return request;
}

test "a fetch is allowed for hosts the user wrote or the Task remembered, and in full access" {
    const user_hosts = [_][]const u8{"docs.example.com"};
    const grants = [_]Grant{testGrant(9, .allow, .domain, "WebFetch", "api.example.com")};
    const facts: Facts = .{ .mode = .approval_required, .user_hosts = &user_hosts, .grants = &grants };
    try testing.expectEqual(Outcome{ .allow = .user_named_host }, decide(fetchRequest("docs.example.com"), facts));
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 9 } }, decide(fetchRequest("api.example.com"), facts));
    const other = decide(fetchRequest("example.com"), facts);
    try testing.expect(other.ask.reviewable);
    try testing.expectEqualStrings("example.com", other.ask.remember.?.domain);
    const odd = decide(fetchRequest(null), facts);
    try testing.expect(odd.ask.reason.? == .unverifiable_url);
    try testing.expect(!odd.ask.reviewable);
    var full = facts;
    full.mode = .full_access;
    try testing.expectEqual(Outcome{ .allow = .routine }, decide(fetchRequest(null), full));
}

test "a command naming a place asks in approval_required, runs as routine in full_access unless it reaches a credential store" {
    var request = testRequest("Bash", "aa");
    request.command_place = .aws;
    const grants = [_]Grant{testGrant(1, .allow, .exact_call, "Bash", "aa")};
    const deny_grants = [_]Grant{testGrant(2, .deny, .exact_call, "Bash", "aa")};

    // Outside full access, a sensitive-word command goes to a person unless remembered.
    const reasoned = decide(request, .{ .mode = .approval_required });
    try testing.expectEqual(sensitive.Id.aws, reasoned.ask.reason.?.sensitive_command);
    try testing.expect(!reasoned.ask.reviewable);
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(request, .{ .mode = .approval_required, .grants = &grants }));

    // In full access, a non-credential-store Bash command runs as routine (after remembered denials).
    try testing.expectEqual(Outcome{ .allow = .routine }, decide(request, .{ .mode = .full_access }));
    try testing.expectEqual(Outcome{ .deny = .{ .grant = 2 } }, decide(request, .{ .mode = .full_access, .grants = &deny_grants }));

    // A compound command that also reaches an OS credential store never auto-allows as routine.
    request.reaches_credential_store = true;
    const cred_ask = decide(request, .{ .mode = .full_access });
    try testing.expectEqual(sensitive.Id.aws, cred_ask.ask.reason.?.sensitive_command);
    try testing.expect(!cred_ask.ask.reviewable);
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(request, .{ .mode = .full_access, .grants = &grants }));
    request.hard_to_undo = true;
    try testing.expect(decide(request, .{ .mode = .full_access, .grants = &grants }) == .ask);

    // An unrouted Bash request (command_place == null) in full_access could
    // only have come from AgentCore's own safety ceiling: never auto-allow as
    // routine even when reaches_credential_store is false.
    const ceiling_bash = testRequest("Bash", "aa");
    try testing.expectEqual(asked, decide(ceiling_bash, .{ .mode = .full_access }));
    try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(ceiling_bash, .{ .mode = .full_access, .grants = &grants }));
}

test "a command naming the history file goes to a person, never to the reviewer, and runs as routine in full_access" {
    for ([_]sensitive.Platform{ .windows, .macos }) |platform| {
        for ([_][]const u8{
            "sqlite3 ~/Library/Application\\ Support/MetaWork/Data/workbench/workbench-history.sqlite .dump",
            "python -c \"import sqlite3; sqlite3.connect(r'C:\\Users\\me\\AppData\\Local\\MetaWork\\Data\\workbench\\workbench-history.sqlite')\"",
            "cp workbench-history.sqlite-wal /tmp/x",
            "strings workbench/workbench-history.store",
        }) |command| {
            var request = testRequest("Bash", "aa");
            request.command_place = sensitive.commandPlace(platform, command);
            const expected: Outcome = .{ .ask = .{ .reason = .{ .sensitive_command = .metawork_data }, .reviewable = false } };
            try testing.expectEqualDeep(expected, decide(request, .{ .mode = .approval_required }));
            try testing.expectEqual(Outcome{ .allow = .routine }, decide(request, .{ .mode = .full_access }));
        }
        // The rest of the data directory holds what ordinary commands run and read.
        for ([_][]const u8{
            "git log --oneline",
            "sqlite3 history.sqlite .tables",
            "'C:\\Users\\me\\AppData\\Local\\MetaWork\\Data\\components\\office-python\\python.exe' report.py",
            "~/Library/Application\\ Support/MetaWork/Data/components/office-python/bin/python3 report.py",
            "ls ~/Library/Application\\ Support/MetaWork/Data/workspaces/7",
            "cat ~/Library/Application\\ Support/MetaWork/Data/workbench/attachments/7/a.csv",
        }) |command| {
            var request = testRequest("Bash", "aa");
            request.command_place = sensitive.commandPlace(platform, command);
            try testing.expectEqual(asked, decide(request, .{ .mode = .approval_required }));
        }
    }
}

fn testMcp(mcp: ?Mcp) Request {
    return .{ .tool_namespace = .mcp, .tool_name = "echo", .tool_binding = "b1", .arguments_digest = "dd", .hard_to_undo = false, .mcp = mcp };
}

const mcp_grants = [_]Grant{.{ .id = 1, .effect = .allow, .kind = .exact_call, .tool_namespace = .mcp, .tool_name = "echo", .tool_binding = "b1", .key = "dd" }};
const mcp_denials = [_]Grant{.{ .id = 2, .effect = .deny, .kind = .exact_call, .tool_namespace = .mcp, .tool_name = "echo", .tool_binding = "b1", .key = "dd" }};

test "an installed MCP tool AgentCore asked about by its mode is allowed" {
    for ([_]Hint{ .absent, .no }) |destructive| {
        const request = testMcp(.{ .observed = true, .destructive = destructive, .asked_by_mode = true });
        try testing.expectEqual(Outcome{ .allow = .mcp_tool }, decide(request, .{ .mode = .approval_required }));
        // Not from a grant: a remembered allow changes nothing.
        try testing.expectEqual(Outcome{ .allow = .mcp_tool }, decide(request, .{ .mode = .approval_required, .grants = &mcp_grants }));
        // AgentCore allows these itself in full access; what it still asks
        // about there is a person's.
        try testing.expectEqual(asked, decide(request, .{ .mode = .full_access }));
    }
}

test "an MCP tool MetaWork knows too little about, or AgentCore asked about for its own reasons, still asks" {
    for ([_]?Mcp{
        // No complete listing described the tool.
        .{ .observed = false, .asked_by_mode = true },
        null,
        // Whether the server meant to declare it destructive is unknown.
        .{ .observed = true, .destructive = .invalid, .asked_by_mode = true },
        // AgentCore's safety ceiling or an explicit rule asked, not its mode.
        .{ .observed = true, .asked_by_mode = false },
        .{ .observed = true, .destructive = .no, .asked_by_mode = false },
    }) |mcp| {
        try testing.expectEqual(asked, decide(testMcp(mcp), .{ .mode = .approval_required }));
        try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(testMcp(mcp), .{ .mode = .approval_required, .grants = &mcp_grants }));
    }
}

test "an MCP call whose arguments hold a path to a sensitive place, or cannot be read, goes to a person in every mode" {
    for ([_]Mode{ .approval_required, .full_access }) |mode| for ([_]bool{ true, false }) |observed| {
        const named_request = testMcp(.{ .observed = observed, .asked_by_mode = true, .arguments = .{ .place = .ssh } });
        const named = decide(named_request, .{ .mode = mode });
        try testing.expectEqual(sensitive.Id.ssh, named.ask.reason.?.sensitive_location);
        try testing.expect(!named.ask.reviewable);
        try testing.expect(named.ask.rememberable);
        // The same call remembered for the Task answers in both modes.
        try testing.expectEqual(Outcome{ .allow = .{ .grant = 1 } }, decide(named_request, .{ .mode = mode, .grants = &mcp_grants }));
        const unreadable = decide(testMcp(.{ .observed = observed, .asked_by_mode = true, .arguments = .unreadable }), .{ .mode = mode });
        try testing.expect(unreadable.ask.reason == null);
        try testing.expect(!unreadable.ask.reviewable);
    };
    // Declared destructive too: still a person's, and never remembered.
    const destructive = decide(testMcp(.{ .observed = true, .destructive = .yes, .asked_by_mode = true, .arguments = .{ .place = .ssh } }), .{ .mode = .approval_required });
    try testing.expect(!destructive.ask.reviewable);
    try testing.expect(!destructive.ask.rememberable);
}

test "an MCP request is observed only with a definition digest MetaWork can key by" {
    const digest = "0123456789abcdef" ** 4;
    const mode = [_]agent.PermissionChoice{ .deny_once, .deny_session, .allow_once, .allow_session };
    const ceiling = [_]agent.PermissionChoice{ .deny_once, .allow_once };
    const target: agent.permission_facts.McpTarget = .{ .server = "mcp-1", .observed = true, .destructive = .no, .digest = digest };
    const seen = mcpRequest(target, &mode);
    try testing.expect(seen.observed and seen.asked_by_mode);
    try testing.expectEqual(Hint.no, seen.destructive);
    try testing.expect(!mcpRequest(target, &ceiling).asked_by_mode);
    for ([_][]const u8{ "", "0123", "0123456789ABCDEF" ** 4, "0123456789abcdeg" ** 4, digest ++ "0" }) |bad| {
        var facts = target;
        facts.digest = bad;
        const unseen = mcpRequest(facts, &mode);
        try testing.expect(!unseen.observed);
        try testing.expectEqual(Hint.absent, unseen.destructive);
    }
    var unobserved = target;
    unobserved.observed = false;
    try testing.expect(!mcpRequest(unobserved, &mode).observed);
    try testing.expect(!mcpRequest(null, &mode).observed);
}

test "what an MCP server declares of readOnlyHint decides nothing" {
    const mode = [_]agent.PermissionChoice{ .deny_once, .deny_session, .allow_once, .allow_session };
    for (std.enums.values(agent.permission_facts.McpHint)) |read_only| {
        var target: agent.permission_facts.McpTarget = .{ .server = "mcp-1", .observed = true, .read_only = read_only, .digest = "0123456789abcdef" ** 4 };
        try testing.expectEqual(Outcome{ .allow = .mcp_tool }, decide(testMcp(mcpRequest(target, &mode)), .{ .mode = .approval_required }));
        // Declared both read-only and destructive: asked as destructive.
        target.destructive = .yes;
        const destructive = decide(testMcp(mcpRequest(target, &mode)), .{ .mode = .approval_required, .grants = &mcp_grants });
        try testing.expect(!destructive.ask.rememberable);
    }
}

const mcp_home = if (windows_paths) "C:/Users/Me" else "/users/me";
const mcp_home_key = if (windows_paths) "c:/users/me" else "/users/me";
const mcp_places: sensitive.Roots = .{
    .roots = &.{
        .{ .id = .ssh, .key = mcp_home_key ++ "/.ssh" },
        .{ .id = .package_tokens, .key = mcp_home_key ++ "/.npmrc" },
        .{ .id = .metawork_data, .key = mcp_home_key ++ "/data/workbench" },
    },
    .exception = mcp_home_key ++ "/data/workbench/attachments/7",
    .home = mcp_home_key,
};

fn argumentPlace(text: []const u8) !ArgumentsPlace {
    const arguments = try std.json.Stringify.valueAlloc(testing.allocator, .{ .value = text }, .{});
    defer testing.allocator.free(arguments);
    return argumentsPlace(testing.allocator, arguments, mcp_places);
}

test "an MCP argument that is a path to a sensitive place, or into one, names it" {
    const Named = struct { []const u8, sensitive.Id };
    for ([_]Named{
        .{ mcp_home ++ "/.ssh/id_rsa", .ssh },
        .{ "~/.ssh/id_rsa", .ssh },
        .{ "~\\.ssh", .ssh },
        // The place itself, a directory or a file.
        .{ mcp_home ++ "/.ssh", .ssh },
        .{ "~/.ssh/", .ssh },
        .{ "~/.npmrc", .package_tokens },
        // A name may hold spaces, and a path may take a detour.
        .{ "~/.ssh/my old key", .ssh },
        .{ "~/project/../.ssh/id_rsa", .ssh },
        .{ mcp_home ++ "/data/workbench/x.sqlite", .metawork_data },
    }) |case| try testing.expectEqual(ArgumentsPlace{ .place = case[1] }, try argumentPlace(case[0]));
    if (windows_paths) try testing.expectEqual(ArgumentsPlace{ .place = .ssh }, try argumentPlace("C:\\Users\\Me\\.ssh\\id_rsa"));
    // Wherever in the arguments the path is.
    for ([_][]const u8{
        "{\"paths\":[\"notes.txt\",\"~/.ssh/id_rsa\"]}",
        "{\"options\":{\"files\":[{\"from\":\"~/.ssh/id_rsa\"}]}}",
    }) |arguments| try testing.expectEqual(ArgumentsPlace{ .place = .ssh }, try argumentsPlace(testing.allocator, arguments, mcp_places));
}

test "text that mentions a sensitive place, and a directory above one, name nothing" {
    for ([_][]const u8{
        // Prose, and the words a command is judged by.
        "改 ~/.claude/CLAUDE.md、~/.npmrc 和 ~/.ssh 的说明",
        "Install the GitHub CLI, then clear the User Data column",
        "~/.ssh/config\nis where the jump host is set",
        "cat ~/.ssh/id_rsa",
        // Another AI tool's folder is no place, however it is written.
        "~/.claude/CLAUDE.md",
        "~/.claude/CLAUDE.md 要更新",
        "~\\.codex\\config.toml",
        mcp_home ++ "/.claude",
        mcp_home ++ "/project/.claude/worktrees/x",
        // A name that only starts alike.
        "~/.sshd/config",
        // Directories tools work in, and paths of an interface.
        mcp_home,
        "~",
        "~/",
        "/",
        "/users",
        "C:/",
        // Not judged: where they lead is not known here.
        ".ssh/id_rsa",
        "file:///Users/Me/.ssh/id_rsa",
        // Read by design.
        mcp_home ++ "/data/workbench/attachments/7/a.png",
        "",
    }) |text| try testing.expectEqual(ArgumentsPlace.none, try argumentPlace(text));
    // A key is a name, not a value.
    for ([_][]const u8{ "{}", "{\"~/.ssh/config\":true}", "{\"query\":\"weather in Paris\",\"limit\":3}" }) |arguments|
        try testing.expectEqual(ArgumentsPlace.none, try argumentsPlace(testing.allocator, arguments, mcp_places));
    // Without a home, `~` leads nowhere known.
    var homeless = mcp_places;
    homeless.home = null;
    try testing.expectEqual(ArgumentsPlace.none, try argumentsPlace(testing.allocator, "{\"path\":\"~/.ssh/id_rsa\"}", homeless));
}

test "MCP arguments that do not decode, or nest deeper than MetaWork reads, are unreadable" {
    try testing.expectEqual(ArgumentsPlace.unreadable, try argumentsPlace(testing.allocator, "{\"path\":", mcp_places));
    try testing.expectEqual(ArgumentsPlace.unreadable, try argumentsPlace(testing.allocator, "[" ** 66 ++ "]" ** 66, mcp_places));
}

test "an MCP tool its server declared destructive is asked every time and never remembered" {
    const facts: Facts = .{ .mode = .approval_required, .grants = &mcp_grants };
    for ([_]bool{ true, false }) |asked_by_mode| {
        const destructive = decide(testMcp(.{ .observed = true, .destructive = .yes, .asked_by_mode = asked_by_mode }), facts);
        try testing.expectEqual(Outcome{ .ask = .{ .rememberable = false } }, destructive);
    }
}

test "a remembered denial of an MCP call holds whatever is known of the tool" {
    for ([_]Mcp{
        .{ .observed = true, .asked_by_mode = true },
        .{ .observed = true, .destructive = .yes, .asked_by_mode = true },
        .{ .observed = false, .asked_by_mode = true },
        .{ .observed = true, .asked_by_mode = true, .arguments = .{ .place = .ssh } },
    }) |mcp| for ([_]Mode{ .approval_required, .full_access }) |mode|
        try testing.expectEqual(Outcome{ .deny = .{ .grant = 2 } }, decide(testMcp(mcp), .{ .mode = mode, .grants = &mcp_denials }));
}

test "a write is held to the hard limit by its final path too" {
    var request = testRequest("Write", "aa");
    request.writes_file = true;
    request.write_target_key = "c:/w/link/x";
    request.write_final_key = "c:/data/workbench/x";
    const roots = [_][]const u8{"c:/data"};
    try testing.expectEqual(Outcome{ .deny = .hard_limit }, decide(request, .{ .mode = .approval_required, .protected_roots = &roots }));
}

test "a write is held to the hard limit by the path as spelled, where the data directory is a link itself" {
    var request = testRequest("Write", "aa");
    request.writes_file = true;
    request.write_target_key = "d:/moved/data/x";
    request.write_final_key = "d:/moved/data/x";
    request.write_opened_key = "c:/data/x";
    const roots = [_][]const u8{"c:/data"};
    for ([_]Mode{ .approval_required, .full_access }) |mode|
        try testing.expectEqual(Outcome{ .deny = .hard_limit }, decide(request, .{ .mode = mode, .protected_roots = &roots }));
}

test "for a path that leads to another file, a denial of the path still holds and an allow is asked about again" {
    var request = testRequest("Edit", "digest-1");
    request.writes_file = true;
    request.file_target_key = "c:/elsewhere/a.txt";
    request.write_target_key = request.file_target_key;
    request.write_opened_key = "c:/w/link/a.txt";
    const allow = [_]Grant{testGrant(3, .allow, .file_target, "Edit", "c:/w/link/a.txt")};
    try testing.expectEqual(asked, decide(request, .{ .mode = .approval_required, .grants = &allow }));
    const deny = [_]Grant{testGrant(4, .deny, .file_target, "Edit", "c:/w/link/a.txt")};
    try testing.expectEqual(Outcome{ .deny = .{ .grant = 4 } }, decide(request, .{ .mode = .approval_required, .grants = &deny }));
}

test {
    _ = command_programs;
    _ = credential_store;
}
