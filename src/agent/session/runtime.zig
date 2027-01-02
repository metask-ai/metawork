//! Agent runtime lifecycle and shared execution helpers.

const std = @import("std");
const multimodal = contract.multimodal;
const prompt_profile = @import("prompt.zig");
const sdk = @import("metask_agentcore");
const contract = @import("agent_contract");
const wire = sdk.types;

// Accepting a new Core ABI revision requires explicit product approval.
comptime {
    if (sdk.types.ABI_REVISION != 39) @compileError("MetaWork expects AgentCore ABI revision 39");
}
const event_pump = @import("event_pump");
const catalog = @import("agent_catalog");
const mcp_runtime = @import("agent_mcp_runtime");
const mcp_catalog = @import("agent_mcp_catalog");
const checkpoint = @import("agent_checkpoint");
const checkpoint_restore = @import("agent_checkpoint_restore");
const session_control = contract.control;
const saved_change = contract.saved_change;
const shared_access = contract.shared_access;
const session_wire = contract.wire;
const model_binding = @import("agent_model_binding");
const capabilities = contract.capabilities;
const session_binding = @import("binding.zig");
const image = contract.image_generation;
const image_tool = contract.generate_image;
const video_tool = contract.generate_video;
const audio_tool = contract.generate_audio;
const vision_tool = contract.view_image;
const delivery_tool = @import("agent_present_files");
const mcp_manage = contract.mcp_manage;
const scheduled_tasks_tool = contract.scheduled_tasks;
const separate_task_tool = contract.separate_task;
const memory_tool = contract.manage_memory;
const knowledge_tool = contract.search_knowledge;
const permission_facts = contract.permission_facts;
// Intentional same-module cycle with session.zig; Runtime and Session retain
// direct typed references without introducing a speculative context layer.
const root = @import("../session.zig");

var next_mcp_owner_id: std.atomic.Value(u64) = .init(1);

const Session = root.Session;
const Error = root.Error;
const Limits = root.Limits;
const SessionOpenOptions = root.SessionOpenOptions;
const SessionRestoreOptions = root.SessionRestoreOptions;
const SessionRestoreRoute = root.SessionRestoreRoute;
const SessionRoute = root.SessionRoute;
const CoreSessionIdentity = root.CoreSessionIdentity;
const WorkspaceInput = root.WorkspaceInput;
const WorkspaceTrust = root.WorkspaceTrust;
const EventReadyNotifier = root.EventReadyNotifier;
const EventReadyNotification = root.EventReadyNotification;
const OwnedCoreEvent = event_pump.OwnedCoreEvent;
const McpActivation = root.McpActivation;
const McpActivationOutcome = root.McpActivationOutcome;
const McpActivationUnavailableReason = root.McpActivationUnavailableReason;
const McpConfigurationApplyOutcome = root.McpConfigurationApplyOutcome;
const McpSelection = root.McpSelection;
const McpSelector = root.McpSelector;
const McpServerAllowlist = root.McpServerAllowlist;
const McpCatalogProjection = root.McpCatalogProjection;
const CatalogAcquisition = root.CatalogAcquisition;
const CatalogLease = root.CatalogLease;
const CatalogQuery = root.CatalogQuery;
const TerminationSignal = session_control.TerminationSignal;
const SessionDisposition = session_control.SessionDisposition;
const SessionControlBlock = session_binding.SessionControlBlock;
const providerKindCode = session_wire.providerKindCode;
const permissionModeCode = session_wire.permissionModeCode;
const shellPolicyCode = session_wire.shellPolicyCode;
const mcpUpdateStatusDisposition = root.mcpUpdateStatusDisposition;

const McpRefreshLease = struct {
    raw_runtime: *wire.RuntimeHandle,
    expected_servers: []const mcp_runtime.ExpectedServer,
    registry_generation: ?u64,
};

/// The Host rules every Session of one Runtime opens with, fixed for the
/// Runtime's life so they never change mid-Session (a rule update would clear
/// Core's Session grants and its policy). They deny built-in Write and Edit
/// on the protected paths.
///
/// They also route every read, search, fetch and Host
/// read into the permission callback with whole-tool ask rules, plus every
/// command that names a sensitive location in its text, so MetaWork decides
/// them (Core alone would allow them in `accept_edits` and `full_access`).
/// The ask rules replace the read-only Host tools' allow, which an ask would
/// beat anyway. A command rule matches only the spelling it names; it routes
/// calls, it is not a boundary.
///
/// One allow rule: LoadPythonRuntime asks the user on a card of its own, so
/// no mode asks for it or sends it to review.
///
/// Every Session carries the same set, a scheduled Task's too: every Session
/// waits for an answer, and Product decides how long an unattended Run's
/// request waits (`releaseUiUnanswered`).
///
/// How many patterns and words there are is the program's own choice, so more
/// than AgentCore takes is a program error (`checkPermissionRules` finds it at
/// compile time). What a pattern spells is the user's directory: one the rule
/// syntax cannot carry is counted in `uncarried` and the rest still apply.
const PermissionRules = struct {
    /// Owns the rule texts and the lists.
    arena: std.heap.ArenaAllocator.State = .{},
    rules: wire.PermissionRuleSetV1 = std.mem.zeroes(wire.PermissionRuleSetV1),
    /// Protected patterns that made no rule.
    uncarried: usize = 0,

    const Failure = error{ InvalidCommandWord, TooManyPermissionRules, SharedSessionsUncovered, SharedSessionsRulesTooLarge };

    /// Host tools no mode asks for.
    const allowed = [_]wire.BytesViewV1{sdk.bytesView(contract.load_python_runtime.name)};
    /// Closed on the protected paths in every mode.
    const write_tools = [_][]const u8{ "Write", "Edit" };
    /// Every tool whose target MetaWork establishes and decides.
    const routed_tools = [_][]const u8{ "Read", "Grep", "Glob", "WebFetch", vision_tool.name, contract.read_office.name };

    fn init(
        allocator: std.mem.Allocator,
        patterns: []const []const u8,
        command_words: []const []const u8,
    ) (Failure || std.mem.Allocator.Error)!PermissionRules {
        return initWithShared(allocator, patterns, &.{}, command_words);
    }

    fn initWithShared(
        allocator: std.mem.Allocator,
        patterns: []const []const u8,
        /// The shared sessions directory's. They come after the others and
        /// take no room from them. Each one makes its rules, or the set is
        /// refused: that directory has no second check behind them. A command
        /// that names the directory is routed to MetaWork as one with a
        /// `command_words` word is.
        shared_patterns: []const []const u8,
        command_words: []const []const u8,
    ) (Failure || std.mem.Allocator.Error)!PermissionRules {
        const shared_words = shared_patterns.len * permission_facts.name_separators.len * (1 + 2 * permission_facts.above_ends.len);
        if (count(patterns.len + shared_patterns.len, command_words.len + shared_words) > wire.MAX_PERMISSION_RULES_V1) return error.TooManyPermissionRules;
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var bytes: u64 = 0;
        for (allowed) |rule| bytes += rule.len;
        var ask: std.ArrayList(wire.BytesViewV1) = .empty;
        for (routed_tools) |tool| try ask.append(arena, sdk.bytesView(tool));
        for (command_words) |word| {
            if (!commandWordFits(word)) return error.InvalidCommandWord;
            try ask.append(arena, sdk.bytesView(try std.fmt.allocPrint(arena, "Bash(*{s}*)", .{word})));
        }
        for (ask.items) |rule| bytes += rule.len;
        var deny: std.ArrayList(wire.BytesViewV1) = .empty;
        var uncarried: usize = 0;
        for (patterns) |pattern| {
            if (try appendDeny(arena, &deny, &bytes, pattern) != .made) uncarried += 1;
        }
        for (shared_patterns) |pattern| {
            if (!coversWhatItNames(pattern)) return error.SharedSessionsUncovered;
            switch (try appendDeny(arena, &deny, &bytes, pattern)) {
                .made => {},
                .uncovered => return error.SharedSessionsUncovered,
                .too_large => return error.SharedSessionsRulesTooLarge,
            }
            try appendNamed(arena, &ask, &bytes, pattern);
        }
        var rules = std.mem.zeroes(wire.PermissionRuleSetV1);
        rules.struct_size = @sizeOf(wire.PermissionRuleSetV1);
        rules.deny = if (deny.items.len == 0) null else deny.items.ptr;
        rules.deny_count = deny.items.len;
        rules.ask = ask.items.ptr;
        rules.ask_count = ask.items.len;
        rules.allow = &allowed;
        rules.allow_count = allowed.len;
        return .{ .arena = arena_state.state, .rules = rules, .uncarried = uncarried };
    }

    const Appended = enum {
        made,
        /// No rule covers the path.
        uncovered,
        /// Longer than a rule may be, or than the set has room for.
        too_large,
    };

    /// Adds the rules for one pattern, or says why AgentCore would not take
    /// them.
    fn appendDeny(arena: std.mem.Allocator, deny: *std.ArrayList(wire.BytesViewV1), bytes: *u64, pattern: []const u8) std.mem.Allocator.Error!Appended {
        const anchored = try anchoredPattern(arena, pattern) orelse return .uncovered;
        var rules: [write_tools.len]wire.BytesViewV1 = undefined;
        var fits = true;
        var rule_bytes: u64 = 0;
        for (write_tools, &rules) |tool, *rule| {
            rule.* = sdk.bytesView(try std.fmt.allocPrint(arena, "{s}({s})", .{ tool, anchored }));
            fits = fits and rule.len <= wire.MAX_PERMISSION_RULE_BYTES_V1;
            rule_bytes += rule.len;
        }
        // AgentCore refuses the whole set for one rule too long.
        if (!fits or bytes.* + rule_bytes > wire.MAX_PERMISSION_RULE_TOTAL_BYTES_V1) return .too_large;
        bytes.* += rule_bytes;
        try deny.appendSlice(arena, &rules);
        return .made;
    }

    /// Adds what routes a command naming the directory of a shared pattern, or
    /// the whole of the one above, once for each way to write it.
    fn appendNamed(arena: std.mem.Allocator, ask: *std.ArrayList(wire.BytesViewV1), bytes: *u64, pattern: []const u8) (Failure || std.mem.Allocator.Error)!void {
        const directory = std.mem.cutSuffix(u8, pattern, "/**") orelse pattern;
        const tail = permission_facts.sharedSessionsTail(directory) orelse return error.SharedSessionsUncovered;
        for (permission_facts.name_separators) |separator|
            try appendAsk(arena, ask, bytes, try std.fmt.allocPrint(arena, "Bash(*{s}*)", .{try separated(arena, tail, separator)}));
        const above = permission_facts.sharedSessionsAbove(directory) orelse return;
        for (permission_facts.name_separators) |separator| {
            const word = try separated(arena, above, separator);
            for ([_][]const u8{ "", &.{separator} }) |slash| for (permission_facts.above_ends) |end|
                // Two stars: with one behind a space AgentCore takes what comes
                // before for the beginning of the command, as it is written.
                try appendAsk(arena, ask, bytes, try std.fmt.allocPrint(arena, "Bash(*{s}{s}{s}{s})", .{ word, slash, end, if (end.len == 0) "" else "**" }));
        }
    }

    fn separated(arena: std.mem.Allocator, path: []const u8, separator: u8) std.mem.Allocator.Error![]const u8 {
        const word = try arena.dupe(u8, path);
        for (word) |*byte| if (permission_facts.isNameSeparator(byte.*)) {
            byte.* = separator;
        };
        return word;
    }

    /// Adds a rule once.
    fn appendAsk(arena: std.mem.Allocator, ask: *std.ArrayList(wire.BytesViewV1), bytes: *u64, rule: []const u8) (Failure || std.mem.Allocator.Error)!void {
        for (ask.items) |known| if (std.mem.eql(u8, sdk.borrowedBytes(known) catch continue, rule)) return;
        if (rule.len > wire.MAX_PERMISSION_RULE_BYTES_V1 or bytes.* + rule.len > wire.MAX_PERMISSION_RULE_TOTAL_BYTES_V1)
            return error.SharedSessionsRulesTooLarge;
        bytes.* += rule.len;
        try ask.append(arena, sdk.bytesView(rule));
    }

    /// On POSIX a backslash belongs to a name, and the rule made for it would
    /// cover another place.
    fn coversWhatItNames(pattern: []const u8) bool {
        return @import("builtin").os.tag == .windows or std.mem.indexOfScalar(u8, pattern, '\\') == null;
    }

    fn deinit(self: *PermissionRules, allocator: std.mem.Allocator) void {
        self.arena.promote(allocator).deinit();
        self.* = .{};
    }

    fn count(patterns: usize, command_words: usize) usize {
        return patterns * write_tools.len + routed_tools.len + command_words + allowed.len;
    }

    /// A word the command rule syntax carries as written: a `*` would match
    /// more than the word, and an empty one every command.
    fn commandWordFits(word: []const u8) bool {
        if (word.len == 0) return false;
        for (word) |byte| if (byte == '*' or byte < 0x20) return false;
        return true;
    }

    /// `//` and the pattern from its root, with `/` separators. On Windows
    /// AgentCore's `//` is the root of the target's own drive, written
    /// without the drive letter, so the letter is dropped (the rule then holds
    /// for that path on every drive). `*` is the syntax's only wildcard and
    /// has no escape; every other character is carried as written. A `*` of
    /// the path's own is carried too: it still matches itself, and the rule
    /// also closes the paths its wildcard reaches. Null for a path the syntax
    /// cannot name: a UNC path (AgentCore does not support rules on one), and
    /// one without a root.
    fn anchoredPattern(arena: std.mem.Allocator, pattern: []const u8) std.mem.Allocator.Error!?[]const u8 {
        var rest = pattern;
        if (std.mem.startsWith(u8, rest, "\\\\?\\")) rest = rest[4..];
        if (rest.len >= 3 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':' and isSeparator(rest[2]))
            rest = rest[3..]
        else if (rest.len >= 1 and rest[0] == '/' and (rest.len == 1 or !isSeparator(rest[1])))
            rest = rest[1..]
        else
            return null;
        const anchored = try std.mem.concat(arena, u8, &.{ "//", rest });
        std.mem.replaceScalar(u8, anchored, '\\', '/');
        return anchored;
    }

    fn isSeparator(byte: u8) bool {
        return byte == '/' or byte == '\\';
    }
};

/// What becomes of the shared sessions directory's rules.
pub const SharedSessionsRules = enum {
    /// Every one is made, and covers what it names: a Runtime with these
    /// limits closes the directory.
    closed,
    /// No rule covers the directory.
    uncovered,
    /// A rule is too long, or the set has no room left for it.
    too_large,
};

/// Makes the rules as a Runtime with these limits would and says whether every
/// one for `shared_patterns` is among them.
pub fn sharedSessionsRules(
    allocator: std.mem.Allocator,
    patterns: []const []const u8,
    shared_patterns: []const []const u8,
    command_words: []const []const u8,
) std.mem.Allocator.Error!SharedSessionsRules {
    var rules = PermissionRules.initWithShared(allocator, patterns, shared_patterns, command_words) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SharedSessionsUncovered, error.InvalidCommandWord => .uncovered,
        error.SharedSessionsRulesTooLarge, error.TooManyPermissionRules => .too_large,
    };
    rules.deinit(allocator);
    return .closed;
}

/// Tests only: every rule a Runtime with these limits gives AgentCore, in
/// order. The caller owns the list and each text.
pub fn permissionRuleTextsForTesting(allocator: std.mem.Allocator, limits: Limits) ![][]u8 {
    if (!@import("builtin").is_test) @compileError("tests only");
    var rules = try PermissionRules.initWithShared(
        allocator,
        limits.protected_write_patterns,
        if (limits.shared_sessions) |shared| shared.write_patterns else &.{},
        limits.sensitive_command_words,
    );
    defer rules.deinit(allocator);
    var texts: std.ArrayList([]u8) = .empty;
    errdefer {
        for (texts.items) |text| allocator.free(text);
        texts.deinit(allocator);
    }
    for ([_]struct { ?[*]const wire.BytesViewV1, u64 }{
        .{ rules.rules.deny, rules.rules.deny_count },
        .{ rules.rules.ask, rules.rules.ask_count },
        .{ rules.rules.allow, rules.rules.allow_count },
    }) |set| {
        const views = set[0] orelse continue;
        for (views[0..@intCast(set[1])]) |view| {
            const text = try allocator.dupe(u8, try sdk.borrowedBytes(view));
            errdefer allocator.free(text);
            try texts.append(allocator, text);
        }
    }
    return texts.toOwnedSlice(allocator);
}

test "every shared sessions pattern makes its rules or none of the set is taken" {
    const allocator = std.testing.allocator;
    const windows = @import("builtin").os.tag == .windows;
    const data = [_][]const u8{ "/data/*", "/data/agentcore/**" };
    const good = "/home/u (work) [1]/.metask/sessions/**";
    for ([_]struct { []const u8, SharedSessionsRules }{
        .{ good, .closed },
        // Taken on every platform; elsewhere no absolute path looks like it.
        .{ "C:/Users/u/.metask/sessions/**", .closed },
        .{ "//server/share/sessions/**", .uncovered },
        // It matches itself, and what else its wildcard reaches is closed too.
        .{ "/home/u*/.metask/sessions/**", .closed },
        .{ "relative/**", .uncovered },
        .{ "/home/a\\b/**", if (windows) .closed else .uncovered },
        .{ "/" ++ "x" ** wire.MAX_PERMISSION_RULE_BYTES_V1, .too_large },
    }) |case| {
        try std.testing.expectEqual(case[1], try sharedSessionsRules(allocator, &data, &.{case[0]}, &.{}));
        // One that fails is enough, whichever it is.
        try std.testing.expectEqual(case[1], try sharedSessionsRules(allocator, &data, &.{ good, case[0] }, &.{}));
        try std.testing.expectEqual(case[1], try sharedSessionsRules(allocator, &data, &.{ case[0], good }, &.{}));
    }
}

test "shared sessions rules that no longer fit the whole set are an error, not a count" {
    const allocator = std.testing.allocator;
    // Each pattern makes two rules of nearly the longest length: seven leave
    // room for a short pattern, and not for another long one beside it.
    const long = "/" ++ "x" ** (wire.MAX_PERMISSION_RULE_BYTES_V1 - 16);
    const full = [_][]const u8{long} ** 7;
    const short = "/home/u/.metask/sessions/**";
    try std.testing.expectEqual(.closed, try sharedSessionsRules(allocator, &full, &.{short}, &.{}));
    try std.testing.expectEqual(.too_large, try sharedSessionsRules(allocator, &full, &.{ short, long }, &.{}));
    try std.testing.expectError(error.SharedSessionsRulesTooLarge, PermissionRules.initWithShared(allocator, &full, &.{ short, long }, &.{}));
    // The data directory's own rules are only counted.
    var rules = try PermissionRules.initWithShared(allocator, &(full ++ [_][]const u8{ short, long }), &.{}, &.{});
    defer rules.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), rules.uncarried);
}

test "without shared sessions the rules are the protected patterns' alone, and with them those come first" {
    const allocator = std.testing.allocator;
    const data = [_][]const u8{ "/data/*", "/data/agentcore/**" };
    const shared = [_][]const u8{ "/home/u/.metask/sessions/**", "/moved/sessions/**" };
    var alone = try PermissionRules.init(allocator, &data, &.{".ssh"});
    defer alone.deinit(allocator);
    var both = try PermissionRules.initWithShared(allocator, &data, &shared, &.{".ssh"});
    defer both.deinit(allocator);
    try std.testing.expectEqual(data.len * 2, alone.rules.deny_count);
    try std.testing.expectEqual((data.len + shared.len) * 2, both.rules.deny_count);
    for (alone.rules.deny.?[0..alone.rules.deny_count], both.rules.deny.?[0..alone.rules.deny_count]) |left, right|
        try std.testing.expectEqualStrings(try sdk.borrowedBytes(left), try sdk.borrowedBytes(right));
    try std.testing.expectEqualStrings("Write(//home/u/.metask/sessions/**)", try sdk.borrowedBytes(both.rules.deny.?[data.len * 2]));
    try std.testing.expectEqualStrings("Edit(//moved/sessions/**)", try sdk.borrowedBytes(both.rules.deny.?[both.rules.deny_count - 1]));
    // The same for what asks, and nothing else is changed by it.
    // The first is in a `.metask`, whose own name asks as well.
    const named = (shared.len + 2 * permission_facts.above_ends.len) * permission_facts.name_separators.len;
    try std.testing.expectEqual(alone.rules.ask_count + named, both.rules.ask_count);
    for (alone.rules.ask.?[0..alone.rules.ask_count], both.rules.ask.?[0..alone.rules.ask_count]) |left, right|
        try std.testing.expectEqualStrings(try sdk.borrowedBytes(left), try sdk.borrowedBytes(right));
    try std.testing.expectEqualStrings("Bash(*/.metask/sessions*)", try sdk.borrowedBytes(both.rules.ask.?[alone.rules.ask_count]));
    try std.testing.expectEqualStrings(if (permission_facts.name_separators.len == 2) "Bash(*\\moved\\sessions*)" else "Bash(*/moved/sessions*)", try sdk.borrowedBytes(both.rules.ask.?[both.rules.ask_count - 1]));
    try std.testing.expectEqual(alone.rules.allow_count, both.rules.allow_count);
}

/// How AgentCore compares a command with a rule that asks: each command of a
/// line by itself, and a star behind a space at the end is none of the pattern's.
const Asked = struct {
    fn by(pattern: []const u8, line: []const u8) bool {
        var commands = std.mem.tokenizeAny(u8, line, ";|&\n");
        while (commands.next()) |part| {
            const command = std.mem.trim(u8, part, " \t\r");
            if (std.mem.cutSuffix(u8, pattern, " *")) |begins| {
                if (std.mem.startsWith(u8, command, begins) and (command.len == begins.len or command[begins.len] == ' ')) return true;
            } else if (matches(pattern, command)) return true;
        }
        return false;
    }

    fn matches(pattern: []const u8, text: []const u8) bool {
        if (pattern.len == 0) return text.len == 0;
        if (pattern[0] != '*') return text.len > 0 and text[0] == pattern[0] and matches(pattern[1..], text[1..]);
        for (0..text.len + 1) |start| if (matches(pattern[1..], text[start..])) return true;
        return false;
    }
};

test "a command names the shared sessions directory by the end of its path, however it begins" {
    const allocator = std.testing.allocator;
    const windows = permission_facts.name_separators.len == 2;
    const home = "/home/u (work)/.metask/sessions";
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "cat '/home/u (work)/.metask/sessions/projects/0/1/transcript.jsonl'", home, true },
        .{ "ls ~/.metask/sessions", home, true },
        .{ "grep -r x \"$HOME/.metask/sessions\"", home ++ "/", true },
        .{ "type %USERPROFILE%\\.metask\\sessions\\projects\\0", home, windows },
        // All of the directory above, however the command goes on.
        .{ "ls ~/.metask", home, true },
        .{ "find ~/.metask -type f", home, true },
        .{ "grep -r x ~/.metask/", home, true },
        .{ "grep -r x ~/.metask/ -l", home, true },
        .{ "grep -r x \"$HOME/.metask\"", home, true },
        .{ "ls '/home/u (work)/.metask/' -a", home, true },
        .{ "ls ~/.metask | head", home, true },
        .{ "echo a; du -sh ~/.metask; echo b", home, true },
        .{ "dir %USERPROFILE%\\.metask", home, windows },
        // Something else in it, or beside it.
        .{ "ls ~/.metask/skills", home, false },
        .{ "cat ~/.metask/skills/a/SKILL.md ~/x", home, false },
        .{ "cat ~/.metask.json", home, false },
        .{ "ls ~/.metask-old", home, false },
        .{ "ls .metask", home, false },
        // One of another name may be anything.
        .{ "ls /drive/kept", "/drive/kept/x", false },
        .{ "ls /.metask", "/.metask/sessions", true },
        .{ "cat docs/sessions.md", home, false },
        // Where it is moved to, and one straight below the root.
        .{ "ls /drive/kept/x", "/drive/kept/x", true },
        .{ "ls /drive/x", "/drive/kept/x", false },
        .{ "ls /sessions", "/sessions", true },
        // A star of the path's own is no wildcard in a command.
        .{ "ls '/a*b/sessions'", "/a*b/sessions", true },
        .{ "ls /sessions", "/a*b/sessions", false },
        .{ "", home, false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[2], permission_facts.namesSharedSessions(case[0], case[1]));
        // What is found here is what AgentCore asks about, and the other way.
        const pattern = try std.fmt.allocPrint(allocator, "{s}/**", .{std.mem.trimEnd(u8, case[1], "/")});
        defer allocator.free(pattern);
        var rules = try PermissionRules.initWithShared(allocator, &.{}, &.{pattern}, &.{});
        defer rules.deinit(allocator);
        var asked = false;
        for (rules.rules.ask.?[PermissionRules.routed_tools.len..rules.rules.ask_count]) |view| {
            const rule = try sdk.borrowedBytes(view);
            asked = asked or Asked.by(rule["Bash(".len .. rule.len - ")".len], case[0]);
        }
        try std.testing.expectEqual(case[2], asked);
    }
    // Two names of one directory that end alike make one rule for each way to
    // write it.
    var both = try PermissionRules.initWithShared(allocator, &.{}, &.{ "/home/u/.metask/sessions/**", "/disk/home/u/.metask/sessions/**" }, &.{});
    defer both.deinit(allocator);
    try std.testing.expectEqual(PermissionRules.routed_tools.len + (1 + 2 * permission_facts.above_ends.len) * permission_facts.name_separators.len, both.rules.ask_count);
    // Nothing is left to look for: such a directory is not shared.
    try std.testing.expectEqual(.uncovered, try sharedSessionsRules(allocator, &.{}, &.{"/a/b*/**"}, &.{}));
}

/// Fails the build when `patterns` protected patterns and `command_words` are
/// not a rule set AgentCore takes for one Session.
pub fn checkPermissionRules(comptime patterns: usize, comptime command_words: []const []const u8) void {
    comptime {
        @setEvalBranchQuota(20_000);
        if (PermissionRules.count(patterns, command_words.len) > wire.MAX_PERMISSION_RULES_V1)
            @compileError("more permission rules than AgentCore takes for one Session");
        for (command_words) |word| if (!PermissionRules.commandWordFits(word))
            @compileError("a command word the rule syntax cannot carry: " ++ word);
    }
}

/// Why a Runtime could not be created.
pub const CreateError = Error || std.mem.Allocator.Error || PermissionRules.Failure || error{UnsupportedAbi};

const max_mcp_configuration_applies: usize = 128;
const stall_gate_run_policy_json = "{\"stall_gate\":{\"mode\":\"enforce\"}}";

fn wireBudget(profile: SessionOpenOptions.DurableBudget) wire.DurableBudgetProfileV1 {
    var budget = std.mem.zeroes(wire.DurableBudgetProfileV1);
    budget.struct_size = @sizeOf(wire.DurableBudgetProfileV1);
    inline for (std.meta.fields(SessionOpenOptions.DurableBudget)) |field|
        @field(budget, field.name) = @field(profile, field.name);
    return budget;
}

pub const Runtime = struct {
    log_sink: ?@import("metawork_log_contract").Sink,
    permission_rules: PermissionRules = .{},
    /// Whether this Runtime was given the shared sessions directory. Without
    /// it AgentCore would save a Session wherever the environment says.
    shares_sessions: bool = false,
    large_copy_bytes: u64 = checkpoint.large_copy_bytes,
    /// That directory, as AgentCore was given it: where it really is, never a
    /// link to it. Whether it is there is judged by this path alone.
    shared_directory: ?[]u8 = null,
    image_test: ?root.ImageGenerationTestOptions = null,
    image_budget: image.Budget = .{ .limit = 0 },
    image_results_created: std.atomic.Value(usize) = .init(0),
    image_results_released: std.atomic.Value(usize) = .init(0),
    delivery_results_outstanding: std.atomic.Value(usize) = .init(0),
    mcp_results_outstanding: std.atomic.Value(usize) = .init(0),
    media_job_results_outstanding: std.atomic.Value(usize) = .init(0),
    /// ViewImage working memory, held by calls first come first served.
    vision_budget: image.Budget = .{ .limit = 0 },
    io: std.Io,
    allocator: std.mem.Allocator,
    api: sdk.Api,
    runtime: ?*wire.RuntimeHandle,
    max_prompt_bytes: usize,
    multimodal_input_budget: multimodal.Budget,
    max_event_bytes: usize,
    max_ui_request_bytes: usize,
    max_ui_response_bytes: usize,
    max_terminal_diagnostic_bytes: usize,
    event_ready_notifier: ?EventReadyNotifier,
    events: event_pump.EventPump,
    sessions_mutex: std.Io.Mutex = .init,
    shutdown_condition: std.Io.Condition = .init,
    sessions: []?*Session,
    session_reservations: []bool,
    shutting_down: std.atomic.Value(bool) = .init(false),
    shutdown_running: bool = false,
    shutdown_complete: bool = false,
    last_shutdown_error: ?Error = null,
    /// Calls about saved Sessions nobody here holds, which borrow the AgentCore
    /// Runtime. Shutdown waits for them.
    active_shared_calls: usize = 0,
    active_catalog_calls: usize = 0,
    active_catalog_leases: usize = 0,
    active_restore_calls: usize = 0,
    mcp_operation: mcp_runtime.OperationState = .{},
    mcp_registry_generation: ?u64,
    mcp_owner_id: u64,
    mcp_servers: mcp_runtime.Servers,
    retired_mcp_servers: std.ArrayList(mcp_runtime.Servers) = .empty,
    mcp_apply_revision: u64 = 0,
    mcp_configuration_uncertain: bool = false,
    next_session_id: u64 = 0,

    pub fn init(
        io: std.Io,
        allocator: std.mem.Allocator,
        limits: Limits,
    ) CreateError!*Runtime {
        return initWithApiResult(io, allocator, sdk.Api.discover(), limits, null);
    }

    /// Test-only injection boundary. `raw_api` is borrowed for the Agent
    /// Runtime lifetime and must outlive the Runtime.
    pub fn initWithApi(
        io: std.Io,
        allocator: std.mem.Allocator,
        raw_api: *const wire.ApiV1,
        limits: Limits,
    ) CreateError!*Runtime {
        return initWithApiResult(io, allocator, sdk.Api.validate(raw_api), limits, null);
    }

    /// Isolated transport and budget injection; the tool set matches product init.
    pub fn initImageGenerationForTesting(io: std.Io, allocator: std.mem.Allocator, limits: Limits, options: root.ImageGenerationTestOptions) !*Runtime {
        return initWithApiResult(io, allocator, sdk.Api.discover(), limits, options);
    }

    pub fn initImageGenerationWithApiForTesting(io: std.Io, allocator: std.mem.Allocator, raw_api: *const wire.ApiV1, limits: Limits, options: root.ImageGenerationTestOptions) !*Runtime {
        return initWithApiResult(io, allocator, sdk.Api.validate(raw_api), limits, options);
    }

    fn initWithApiResult(
        io: std.Io,
        allocator: std.mem.Allocator,
        api_result: error{UnsupportedAbi}!sdk.Api,
        limits: Limits,
        image_test: ?root.ImageGenerationTestOptions,
    ) CreateError!*Runtime {
        var create_status: ?u32 = null;
        var diagnostic_bytes: usize = 0;
        errdefer |err| if (limits.log_sink) |sink| sink.record(.@"error", .@"agent.runtime_create_failed", .{
            .origin = .unknown,
            .reason = err,
            .status = create_status,
            .diagnostic_bytes = diagnostic_bytes,
        });
        const api = try api_result;
        if (limits.max_sessions == 0 or limits.max_prompt_bytes == 0 or limits.max_multimodal_input_bytes == 0 or limits.event_capacity == 0 or
            limits.event_bytes == 0 or limits.per_session_event_capacity == 0 or
            limits.per_session_event_bytes == 0 or limits.max_event_bytes == 0 or
            limits.max_ui_request_bytes == 0 or
            limits.max_ui_response_bytes == 0 or limits.max_terminal_diagnostic_bytes == 0 or
            limits.vision_memory_bytes < root.view_image.read_bytes + root.view_image.call_bytes)
            return error.InvalidLimits;
        if (image_test) |options| if (!options.limits.validate()) return error.InvalidLimits;
        const mcp_owner_id = try allocateMcpOwnerId();
        _ = std.math.mul(usize, limits.event_capacity, limits.max_event_bytes) catch
            return error.InvalidLimits;
        const self = try allocator.create(Runtime);
        errdefer allocator.destroy(self);
        var permission_rules = try PermissionRules.initWithShared(
            allocator,
            limits.protected_write_patterns,
            if (limits.shared_sessions) |shared| shared.write_patterns else &.{},
            limits.sensitive_command_words,
        );
        errdefer permission_rules.deinit(allocator);
        // The Agent still starts. Product then decides a write there, except in
        // full access, where no write asks.
        if (permission_rules.uncarried != 0) if (limits.log_sink) |sink| sink.record(.warn, .@"agent.write_rules_not_carried", .{
            .origin = .environment,
            .patterns = limits.protected_write_patterns.len,
            .not_carried = permission_rules.uncarried,
        });
        const sessions = try allocator.alloc(?*Session, limits.max_sessions);
        errdefer allocator.free(sessions);
        @memset(sessions, null);
        const session_reservations = try allocator.alloc(bool, limits.max_sessions);
        errdefer allocator.free(session_reservations);
        @memset(session_reservations, false);
        var events = try event_pump.EventPump.init(
            io,
            allocator,
            .{
                .max_event_bytes = limits.max_event_bytes,
                .global_count = limits.event_capacity,
                .global_bytes = limits.event_bytes,
                .global_control_reserved_count = limits.control_reserved_capacity,
                .global_control_reserved_bytes = limits.control_reserved_bytes,
                .per_session_count = limits.per_session_event_capacity,
                .per_session_bytes = limits.per_session_event_bytes,
                .per_session_control_reserved_count = limits.per_session_control_reserved_capacity,
                .per_session_control_reserved_bytes = limits.per_session_control_reserved_bytes,
                .session_slots = limits.max_sessions,
            },
        );
        errdefer events.deinit();

        var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
        runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        if (limits.state_dir) |state_dir| {
            if (!std.fs.path.isAbsolute(state_dir)) return error.InvalidLimits;
            settings.state_dir = sdk.bytesView(state_dir);
        }
        if (limits.shared_sessions) |shared| {
            if (!std.fs.path.isAbsolute(shared.directory) or shared.writer_product.len == 0 or shared.write_patterns.len == 0) return error.InvalidLimits;
            if (@import("builtin").is_test) root.saved_session.assertTestDirectory(shared.directory);
            settings.sessions_dir = sdk.bytesView(shared.directory);
            settings.writer_product = sdk.bytesView(shared.writer_product);
        }
        if (limits.state_dir != null or limits.shared_sessions != null) {
            settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
            runtime_config.settings = &settings;
        }
        var builtin_views: [capabilities.builtins.len]wire.BytesViewV1 = undefined;
        for (capabilities.builtins, 0..) |builtin, index|
            builtin_views[index] = sdk.bytesView(capabilities.wireName(builtin));
        runtime_config.builtin_tools = &builtin_views;
        runtime_config.builtin_tool_count = builtin_views.len;
        var image_descriptor = std.mem.zeroes(wire.HostToolV1);
        image_descriptor.struct_size = @sizeOf(wire.HostToolV1);
        image_descriptor.ctx = self;
        image_descriptor.name = sdk.bytesView(image_tool.name);
        image_descriptor.description = sdk.bytesView(image_tool.description);
        image_descriptor.input_schema_json = sdk.bytesView(image_tool.schema);
        image_descriptor.execute = Session.executeImage;
        image_descriptor.release_result = Session.releaseImageResult;
        var delivery_descriptor = std.mem.zeroes(wire.HostToolV1);
        delivery_descriptor.struct_size = @sizeOf(wire.HostToolV1);
        delivery_descriptor.ctx = self;
        delivery_descriptor.name = sdk.bytesView(delivery_tool.name);
        delivery_descriptor.description = sdk.bytesView(delivery_tool.description);
        delivery_descriptor.input_schema_json = sdk.bytesView(delivery_tool.schema);
        delivery_descriptor.execute = Session.executePresentation;
        delivery_descriptor.release_result = Session.releasePresentationResult;
        var mcp_descriptor = std.mem.zeroes(wire.HostToolV1);
        mcp_descriptor.struct_size = @sizeOf(wire.HostToolV1);
        mcp_descriptor.ctx = self;
        mcp_descriptor.name = sdk.bytesView(mcp_manage.name);
        mcp_descriptor.description = sdk.bytesView(mcp_manage.description);
        mcp_descriptor.input_schema_json = sdk.bytesView(mcp_manage.schema);
        mcp_descriptor.execute = Session.executeMcpManage;
        mcp_descriptor.release_result = Session.releaseMcpManageResult;
        var video_descriptor = std.mem.zeroes(wire.HostToolV1);
        video_descriptor.struct_size = @sizeOf(wire.HostToolV1);
        video_descriptor.ctx = self;
        video_descriptor.name = sdk.bytesView(video_tool.name);
        video_descriptor.description = sdk.bytesView(video_tool.description);
        video_descriptor.input_schema_json = sdk.bytesView(video_tool.schema);
        video_descriptor.execute = Session.executeVideo;
        video_descriptor.release_result = Session.releaseMediaJobResult;
        var audio_descriptor = video_descriptor;
        audio_descriptor.name = sdk.bytesView(audio_tool.name);
        audio_descriptor.description = sdk.bytesView(audio_tool.description);
        audio_descriptor.input_schema_json = sdk.bytesView(audio_tool.schema);
        audio_descriptor.execute = Session.executeAudio;
        var vision_descriptor = std.mem.zeroes(wire.HostToolV1);
        vision_descriptor.struct_size = @sizeOf(wire.HostToolV1);
        vision_descriptor.ctx = self;
        vision_descriptor.name = sdk.bytesView(vision_tool.name);
        vision_descriptor.description = sdk.bytesView(vision_tool.description);
        vision_descriptor.input_schema_json = sdk.bytesView(vision_tool.schema);
        vision_descriptor.execute = Session.executeVision;
        vision_descriptor.release_result = Session.releaseReadResult;
        var office_descriptor = vision_descriptor;
        office_descriptor.name = sdk.bytesView(contract.read_office.name);
        office_descriptor.description = sdk.bytesView(contract.read_office.description);
        office_descriptor.input_schema_json = sdk.bytesView(contract.read_office.schema);
        office_descriptor.execute = Session.executeOffice;
        var python_runtime_descriptor = vision_descriptor;
        python_runtime_descriptor.name = sdk.bytesView(contract.load_python_runtime.name);
        python_runtime_descriptor.description = sdk.bytesView(contract.load_python_runtime.description);
        python_runtime_descriptor.input_schema_json = sdk.bytesView(contract.load_python_runtime.schema);
        python_runtime_descriptor.execute = Session.executePythonRuntime;
        var scheduled_tasks_descriptor = mcp_descriptor;
        scheduled_tasks_descriptor.name = sdk.bytesView(scheduled_tasks_tool.name);
        scheduled_tasks_descriptor.description = sdk.bytesView(scheduled_tasks_tool.description);
        scheduled_tasks_descriptor.input_schema_json = sdk.bytesView(scheduled_tasks_tool.schema);
        scheduled_tasks_descriptor.execute = Session.executeScheduledTasks;
        scheduled_tasks_descriptor.release_result = Session.releaseScheduledTasksResult;
        var separate_task_descriptor = scheduled_tasks_descriptor;
        separate_task_descriptor.name = sdk.bytesView(separate_task_tool.name);
        separate_task_descriptor.description = sdk.bytesView(separate_task_tool.description);
        separate_task_descriptor.input_schema_json = sdk.bytesView(separate_task_tool.schema);
        separate_task_descriptor.execute = Session.executeSeparateTask;
        var memory_descriptor = mcp_descriptor;
        memory_descriptor.name = sdk.bytesView(memory_tool.name);
        memory_descriptor.description = sdk.bytesView(memory_tool.description);
        memory_descriptor.input_schema_json = sdk.bytesView(memory_tool.schema);
        memory_descriptor.execute = Session.executeMemory;
        memory_descriptor.release_result = Session.releaseMemoryResult;
        var knowledge_descriptor = vision_descriptor;
        knowledge_descriptor.name = sdk.bytesView(knowledge_tool.name);
        knowledge_descriptor.description = sdk.bytesView(knowledge_tool.description);
        knowledge_descriptor.input_schema_json = sdk.bytesView(knowledge_tool.schema);
        knowledge_descriptor.execute = Session.executeKnowledge;
        const host_tools = [_]wire.HostToolV1{ image_descriptor, delivery_descriptor, mcp_descriptor, video_descriptor, vision_descriptor, office_descriptor, python_runtime_descriptor, scheduled_tasks_descriptor, memory_descriptor, audio_descriptor, knowledge_descriptor, separate_task_descriptor };
        runtime_config.host_tools = &host_tools;
        runtime_config.host_tool_count = host_tools.len;
        const mcp_registry_generation = if (limits.mcp_input) |input|
            input.generation
        else
            null;
        var mcp_servers = if (limits.mcp_input) |input|
            input.take() catch return error.InvalidLimits
        else
            mcp_runtime.Servers.init(allocator, &.{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidConfig => return error.InvalidLimits,
            };
        errdefer mcp_servers.deinit();
        mcp_servers.attach(&runtime_config);
        const shared_directory: ?[]u8 = if (limits.shared_sessions) |shared| try allocator.dupe(u8, shared.directory) else null;
        errdefer if (shared_directory) |path| allocator.free(path);
        var diagnostic = emptyOwnedBytes();
        var runtime: ?*wire.RuntimeHandle = null;
        const status = api.runtime().create()(&runtime_config, null, &runtime, &diagnostic);
        defer releaseOwned(api, &diagnostic);
        const typed_status = sdk.Status.fromCode(status) catch null;
        if (typed_status != .ok or runtime == null) {
            create_status = status;
            diagnostic_bytes = diagnostic.len;
            return error.CoreCallFailed;
        }
        errdefer {
            var destroy_diagnostic = emptyOwnedBytes();
            _ = api.runtime().destroy()(runtime, &destroy_diagnostic);
            releaseOwned(api, &destroy_diagnostic);
        }

        self.* = .{
            .log_sink = limits.log_sink,
            .permission_rules = permission_rules,
            .shares_sessions = limits.shared_sessions != null,
            .large_copy_bytes = limits.large_copy_bytes,
            .shared_directory = shared_directory,
            .image_test = image_test,
            .image_budget = .{ .limit = if (image_test) |options| options.limits.memory_bytes else image.production_limits.memory_bytes },
            .vision_budget = .{ .limit = limits.vision_memory_bytes },
            .io = io,
            .allocator = allocator,
            .api = api,
            .runtime = runtime,
            .max_prompt_bytes = limits.max_prompt_bytes,
            .multimodal_input_budget = .{ .limit = limits.max_multimodal_input_bytes },
            .max_event_bytes = limits.max_event_bytes,
            .max_ui_request_bytes = limits.max_ui_request_bytes,
            .max_ui_response_bytes = limits.max_ui_response_bytes,
            .max_terminal_diagnostic_bytes = limits.max_terminal_diagnostic_bytes,
            .event_ready_notifier = limits.event_ready_notifier,
            .events = events,
            .sessions = sessions,
            .session_reservations = session_reservations,
            .mcp_owner_id = mcp_owner_id,
            .mcp_registry_generation = mcp_registry_generation,
            .mcp_servers = mcp_servers,
            .next_session_id = limits.session_id_floor,
        };
        return self;
    }

    /// The Host tools every Session selects, after the built-ins.
    pub const host_tool_names = [_][]const u8{ image_tool.name, delivery_tool.name, mcp_manage.name, video_tool.name, vision_tool.name, contract.read_office.name, contract.load_python_runtime.name, scheduled_tasks_tool.name, memory_tool.name, audio_tool.name, knowledge_tool.name, separate_task_tool.name };

    fn allocAllowedTools(self: *Runtime) ![]wire.BytesViewV1 {
        const names = host_tool_names;
        const views = try self.allocator.alloc(wire.BytesViewV1, capabilities.builtins.len + names.len);
        for (capabilities.builtins, views[0..capabilities.builtins.len]) |tool, *view|
            view.* = sdk.bytesView(capabilities.wireName(tool));
        for (names, views[capabilities.builtins.len..]) |name, *view|
            view.* = sdk.bytesView(name);
        return views;
    }

    /// Lends the AgentCore Runtime for one call about saved Sessions. Each is
    /// followed by `endSharedCall`.
    pub fn beginSharedCall(self: *Runtime) Error!*wire.RuntimeHandle {
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        if (self.shutting_down.load(.acquire)) return error.RuntimeShuttingDown;
        const raw_runtime = self.runtime orelse return error.RuntimeShuttingDown;
        self.active_shared_calls += 1;
        return raw_runtime;
    }

    pub fn endSharedCall(self: *Runtime) void {
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        self.active_shared_calls -= 1;
        self.shutdown_condition.broadcast(self.io);
    }

    /// Performs one synchronous AgentCore discovery call. The caller decides
    /// where this blocking operation runs and owns the returned projection and
    /// opaque lease as two independent linear values.
    pub fn querySkillCatalog(
        self: *Runtime,
        input: CatalogQuery,
    ) (Error || std.mem.Allocator.Error)!CatalogAcquisition {
        try catalog.validateQuery(input);
        try validateCanonicalDirectory(self.io, self.allocator, input.workspaceRoot());
        try validateCanonicalDirectory(
            self.io,
            self.allocator,
            input.canonical_user_home,
        );
        for (input.additional_sources) |source|
            try validateCanonicalDirectory(self.io, self.allocator, source.canonical_root);

        self.sessions_mutex.lockUncancelable(self.io);
        if (self.shutting_down.load(.acquire)) {
            self.sessions_mutex.unlock(self.io);
            return error.RuntimeShuttingDown;
        }
        const raw_runtime = self.runtime orelse {
            self.sessions_mutex.unlock(self.io);
            return error.RuntimeShuttingDown;
        };
        self.active_catalog_calls += 1;
        self.sessions_mutex.unlock(self.io);

        var acquisition = catalog.query(
            self.allocator,
            self.api,
            raw_runtime,
            self,
            input,
        ) catch |err| {
            self.finishCatalogCall();
            return err;
        };

        self.sessions_mutex.lockUncancelable(self.io);
        std.debug.assert(self.active_catalog_calls > 0);
        self.active_catalog_calls -= 1;
        self.active_catalog_leases += 1;
        const reject = self.shutting_down.load(.acquire);
        self.shutdown_condition.broadcast(self.io);
        self.sessions_mutex.unlock(self.io);
        if (reject) {
            acquisition.projection.deinit();
            try self.releaseSkillCatalog(acquisition.lease);
            return error.RuntimeShuttingDown;
        }
        return acquisition;
    }

    /// Consumes one Host lease reference. Only its last release calls Core,
    /// exactly once even if that call reports failure.
    pub fn releaseSkillCatalog(
        self: *Runtime,
        lease: *CatalogLease,
    ) Error!void {
        if (!catalog.belongsTo(lease, self))
            return error.CatalogBindingMismatch;
        if (!catalog.releaseReference(lease)) return;
        self.sessions_mutex.lockUncancelable(self.io);
        if (self.runtime == null or self.active_catalog_leases == 0) {
            self.sessions_mutex.unlock(self.io);
            return error.CatalogBindingMismatch;
        }
        self.active_catalog_calls += 1;
        self.sessions_mutex.unlock(self.io);

        var release_error: ?Error = null;
        catalog.release(lease) catch |err| {
            release_error = err;
        };
        self.sessions_mutex.lockUncancelable(self.io);
        std.debug.assert(self.active_catalog_calls > 0);
        std.debug.assert(self.active_catalog_leases > 0);
        self.active_catalog_calls -= 1;
        self.active_catalog_leases -= 1;
        self.shutdown_condition.broadcast(self.io);
        self.sessions_mutex.unlock(self.io);
        if (release_error) |err| return err;
    }

    /// Asks AgentCore whether somebody deleted a saved Session, before a call
    /// that would write it anew. A checkpoint that names no saved version has
    /// AgentCore take the deletion mark away and write the whole Conversation
    /// back, for everybody, and so does a new Session under the same id. While
    /// that cannot be told nothing is opened: `RestoreBusy`, ask again.
    fn expectNotDeleted(self: *Runtime, workspace: []const u8, id: []const u8, how: enum {
        /// It is not saved yet, so it need not be there.
        new,
        /// It was saved before. One that is missing is not made again.
        goes_on,
    }) (Error || std.mem.Allocator.Error)!void {
        const raw_runtime = try self.beginSharedCall();
        defer self.endSharedCall();
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const told = try shared_access.look(arena.allocator(), self.api, raw_runtime, .{ .workspace = workspace, .session_ids = &.{id} }) orelse return error.RestoreBusy;
        switch (told[0]) {
            .present => {},
            .absent => |absent| {
                if (absent.deleted) return error.SavedSessionDeleted;
                if (how == .goes_on) return error.SavedSessionRefused;
            },
        }
    }

    /// Before a call that would save a Session for the first time, and so make
    /// the shared directory wherever it is missing.
    fn expectSharedDirectory(self: *Runtime, options: *const SessionOpenOptions) Error!void {
        const begins = switch (options.saved_session) {
            .create => true,
            .resume_checkpoint => |known| known == .never_saved,
            .none, .open => false,
        };
        if (!begins) return;
        const path = self.shared_directory orelse return error.SavedSessionUnavailable;
        if (!root.saved_session.canBegin(self.io, path, options.shared_directory_used)) return error.SharedDirectoryMissing;
    }

    /// Renames, archives or deletes a saved Session. One that is open here can
    /// be renamed while it is idle; for the rest it is in use.
    pub fn changeSaved(self: *Runtime, target: saved_change.Target, change: saved_change.Change) saved_change.Outcome {
        self.sessions_mutex.lockUncancelable(self.io);
        const raw_runtime = if (self.shutting_down.load(.acquire)) null else self.runtime;
        if (raw_runtime == null) {
            self.sessions_mutex.unlock(self.io);
            // Nothing was asked, and another process can ask it again.
            return .unknown;
        }
        const open: ?*Session = for (self.sessions) |entry| {
            const session = entry orelse continue;
            if (session.saved_id) |id| if (std.mem.eql(u8, &id, &target.place.id)) break session;
        } else null;
        // Shutdown waits for these before the Runtime goes.
        self.active_catalog_calls += 1;
        const retained = if (open) |session| session.retainReference() else false;
        self.sessions_mutex.unlock(self.io);
        defer self.finishCatalogCall();
        if (open) |session| {
            if (!retained) return .in_use;
            defer session.releaseReference();
            if (change != .rename) return .in_use;
            // Nobody else can write while it is open here.
            if (saved_change.titledBefore(self.allocator, self.api, raw_runtime.?, target.place, change.rename) catch return .unknown) |outcome| return outcome;
            // Out of memory after the call leaves unsaid what was answered.
            return session.renameSaved(change.rename.title) catch .unknown;
        }
        return saved_change.perform(self.allocator, self.io, self.api, raw_runtime.?, self.shared_directory, target, change) catch .unknown;
    }

    fn finishCatalogCall(self: *Runtime) void {
        self.sessions_mutex.lockUncancelable(self.io);
        std.debug.assert(self.active_catalog_calls > 0);
        self.active_catalog_calls -= 1;
        self.shutdown_condition.broadcast(self.io);
        self.sessions_mutex.unlock(self.io);
    }

    /// Refreshes and describes the immutable AgentCore MCP catalog in one
    /// serialized Runtime operation. Only the official SDK decoder sees the
    /// raw descriptor; callers receive the reduced MetaWork-owned projection.
    pub fn refreshMcpCatalog(
        self: *Runtime,
    ) (Error || std.mem.Allocator.Error)!*McpCatalogProjection {
        const projection = try self.performMcpRefresh(try self.beginMcpRefresh());
        self.completeMcpRefresh(mcp_catalog.projectionGeneration(projection)) catch |err| {
            projection.deinit();
            return err;
        };
        return projection;
    }

    /// Compose a complete configuration from actual members and newly prepared
    /// candidates. Product supplies membership; Agent shares resource owners.
    pub fn prepareMcpMembership(
        self: *Runtime,
        generation: u64,
        additions: ?*const root.McpRuntimeInput,
        server_ids: []const []const u8,
    ) (Error || std.mem.Allocator.Error)!root.McpRuntimeInput {
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        if (self.shutting_down.load(.acquire)) return error.RuntimeShuttingDown;
        if (self.mcp_configuration_uncertain) return error.McpConfigurationApplyUncertain;
        if (self.mcp_operation.busy()) return error.McpRefreshInProgress;
        return mcp_runtime.Input.compose(self.allocator, generation, &self.mcp_servers, additions, server_ids) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidConfig => return error.McpConfigurationApplyFailed,
        };
    }

    /// Applies one complete MCP server set to the shared AgentCore Runtime.
    /// Errors before input.take leave it owned by the caller. Once taken,
    /// every outcome consumes it: applied transfers the candidate to Runtime;
    /// rejection/failure destroys it locally. Retired owners remain alive until
    /// Core references and active connections quiesce, or Runtime destruction.
    pub fn applyMcpConfiguration(
        self: *Runtime,
        input: *root.McpRuntimeInput,
    ) (Error || std.mem.Allocator.Error)!McpConfigurationApplyOutcome {
        self.sessions_mutex.lockUncancelable(self.io);
        if (self.shutting_down.load(.acquire)) {
            self.sessions_mutex.unlock(self.io);
            return error.RuntimeShuttingDown;
        }
        if (self.mcp_configuration_uncertain) {
            self.sessions_mutex.unlock(self.io);
            return error.McpConfigurationApplyUncertain;
        }
        if (self.mcp_operation.busy()) {
            self.sessions_mutex.unlock(self.io);
            return error.McpRefreshInProgress;
        }
        std.debug.assert(self.mcp_operation.begin(.apply));
        var retired_index: usize = 0;
        while (retired_index < self.retired_mcp_servers.items.len) {
            if (!self.retired_mcp_servers.items[retired_index].isQuiescent()) {
                retired_index += 1;
                continue;
            }
            var retired = self.retired_mcp_servers.swapRemove(retired_index);
            self.sessions_mutex.unlock(self.io);
            // Dropping this list changes shared member reference counts. Recheck
            // the next list after the release, without holding the Session lock
            // across transport cleanup.
            retired.deinit();
            self.sessions_mutex.lockUncancelable(self.io);
        }
        if (self.shutting_down.load(.acquire) or self.runtime == null) {
            self.sessions_mutex.unlock(self.io);
            self.finishMcpCall(true);
            return error.RuntimeShuttingDown;
        }
        if (self.retired_mcp_servers.items.len >= max_mcp_configuration_applies or
            self.mcp_apply_revision == std.math.maxInt(u64))
        {
            self.sessions_mutex.unlock(self.io);
            self.finishMcpCall(true);
            return error.McpConfigurationApplyLimit;
        }
        self.retired_mcp_servers.ensureUnusedCapacity(self.allocator, 1) catch |err| {
            self.sessions_mutex.unlock(self.io);
            self.finishMcpCall(true);
            return err;
        };
        const raw_runtime = self.runtime orelse {
            self.sessions_mutex.unlock(self.io);
            self.finishMcpCall(true);
            return error.RuntimeShuttingDown;
        };
        const desired_revision = self.mcp_apply_revision + 1;
        const desired_generation = input.generation;
        self.sessions_mutex.unlock(self.io);

        var replacement = input.take() catch {
            self.finishMcpCall(true);
            return error.McpConfigurationApplyFailed;
        };
        var replacement_owned = true;
        defer if (replacement_owned) replacement.deinit();
        const configuration = replacement.configuration(desired_revision);
        var report = std.mem.zeroes(wire.McpApplyReportV1);
        report.struct_size = @sizeOf(wire.McpApplyReportV1);
        var diagnostic = emptyOwnedBytes();
        const status_code = self.api.mcp().applyConfiguration()(
            raw_runtime,
            &configuration,
            &report,
            &diagnostic,
        );
        releaseOwned(self.api, &diagnostic);
        const status = sdk.Status.fromCode(status_code) catch {
            replacement_owned = false;
            self.finishUncertainMcpApply(replacement);
            return error.McpConfigurationApplyUncertain;
        };
        const disposition: McpConfigurationApplyOutcome = if (status == .ok)
            switch (report.disposition_code) {
                wire.MCP_APPLY_APPLIED => .applied,
                wire.MCP_APPLY_REJECTED => .rejected,
                else => {
                    replacement_owned = false;
                    self.finishUncertainMcpApply(replacement);
                    return error.McpConfigurationApplyUncertain;
                },
            }
        else {
            if (status == .busy or status == .resource_limit) {
                self.finishMcpCall(true);
                return if (status == .busy) error.McpRefreshInProgress else error.McpConfigurationApplyLimit;
            }
            replacement_owned = false;
            self.finishUncertainMcpApply(replacement);
            return error.McpConfigurationApplyUncertain;
        };
        if (report.struct_size != @sizeOf(wire.McpApplyReportV1) or
            report.desired_revision != desired_revision or
            !std.mem.allEqual(u64, &report.reserved, 0) or
            (disposition == .applied and report.active_revision != desired_revision) or
            (disposition == .rejected and report.active_revision != self.mcp_apply_revision))
        {
            replacement_owned = false;
            self.finishUncertainMcpApply(replacement);
            return error.McpConfigurationApplyUncertain;
        }

        self.sessions_mutex.lockUncancelable(self.io);
        std.debug.assert(self.mcp_operation.busy());
        if (disposition == .applied) {
            const previous = self.mcp_servers;
            self.mcp_servers = replacement;
            replacement_owned = false;
            self.retired_mcp_servers.appendAssumeCapacity(previous);
            self.mcp_registry_generation = desired_generation;
            self.mcp_apply_revision = desired_revision;
        }
        self.mcp_operation.completeApply();
        self.shutdown_condition.broadcast(self.io);
        self.sessions_mutex.unlock(self.io);
        return disposition;
    }

    // Reserve retirement capacity before the ABI call. Unknown publication
    // keeps both resource sets alive and stops future MCP effects fail-closed.
    fn finishUncertainMcpApply(self: *Runtime, replacement: mcp_runtime.Servers) void {
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        self.retired_mcp_servers.appendAssumeCapacity(replacement);
        self.mcp_configuration_uncertain = true;
        self.mcp_operation.fail(false);
        self.shutdown_condition.broadcast(self.io);
    }

    fn beginMcpRefresh(self: *Runtime) Error!McpRefreshLease {
        self.sessions_mutex.lockUncancelable(self.io);
        if (self.shutting_down.load(.acquire)) {
            self.sessions_mutex.unlock(self.io);
            return error.RuntimeShuttingDown;
        }
        if (self.mcp_configuration_uncertain) {
            self.sessions_mutex.unlock(self.io);
            return error.McpConfigurationApplyUncertain;
        }
        if (self.mcp_operation.busy()) {
            self.sessions_mutex.unlock(self.io);
            return error.McpRefreshInProgress;
        }
        const raw_runtime = self.runtime orelse {
            self.sessions_mutex.unlock(self.io);
            return error.RuntimeShuttingDown;
        };
        const expected_servers = self.mcp_servers.expectedServers();
        // Transport refresh does not invalidate the published catalog. Retire
        // the previous handoff now; Product serializes and installs each job
        // before starting another. Core still validates the actual selectors.
        std.debug.assert(self.mcp_operation.begin(.refresh));
        self.sessions_mutex.unlock(self.io);
        return .{
            .raw_runtime = raw_runtime,
            .expected_servers = expected_servers,
            .registry_generation = self.mcp_registry_generation,
        };
    }

    fn performMcpRefresh(
        self: *Runtime,
        lease: McpRefreshLease,
    ) (Error || std.mem.Allocator.Error)!*McpCatalogProjection {
        const projection = mcp_catalog.refresh(
            self.io,
            self.allocator,
            self.api,
            lease.raw_runtime,
            self.mcp_owner_id,
            lease.expected_servers,
        ) catch |err| {
            self.finishMcpCall(err == error.RefreshRejected);
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return mapMcpCatalogError(err);
        };
        return projection;
    }

    fn completeMcpRefresh(self: *Runtime, generation: u64) Error!void {
        self.sessions_mutex.lockUncancelable(self.io);
        std.debug.assert(self.mcp_operation.busy());
        const reject = self.shutting_down.load(.acquire);
        if (!reject) self.mcp_operation.completeRefresh(generation) else self.mcp_operation.fail(false);
        self.shutdown_condition.broadcast(self.io);
        self.sessions_mutex.unlock(self.io);
        if (reject) return error.RuntimeShuttingDown;
    }

    /// Builds one complete catalog/allowlist authority generation. Expected
    /// post-Runtime MCP failures become an unavailable outcome; Runtime and
    /// ordinary Session creation remain usable with a null selection.
    pub fn activateMcp(
        self: *Runtime,
    ) (Error || std.mem.Allocator.Error)!McpActivationOutcome {
        const lease = try self.beginMcpRefresh();
        if (lease.expected_servers.len == 0) {
            self.finishMcpCall(false);
            return .empty;
        }
        const projection = self.performMcpRefresh(lease) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.RuntimeShuttingDown,
            error.McpRefreshInProgress,
            => return err,
            else => return .{ .unavailable = mcpActivationUnavailableReason(err) },
        };
        const durable_generation = lease.registry_generation orelse {
            projection.deinit();
            self.finishMcpCall(false);
            return error.McpCatalogBindingMismatch;
        };
        const activation = mcp_catalog.createActivation(
            self.allocator,
            durable_generation,
            self.mcp_owner_id,
            projection,
            lease.expected_servers,
        ) catch |err| {
            projection.deinit();
            self.finishMcpCall(false);
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => .{ .unavailable = mcpActivationUnavailableReason(
                    mapMcpCatalogError(err),
                ) },
            };
        };
        self.completeMcpRefresh(activation.catalogGeneration()) catch |err| {
            activation.deinit();
            return err;
        };
        return .{ .activated = activation };
    }

    /// Activates `input` in a Runtime of its own that serves no Session, then
    /// ends that Runtime: a connection test that shares nothing with this one
    /// except the AgentCore it is made from. The input's servers are taken
    /// once the test Runtime starts; the caller still deinits the input.
    pub fn probeMcp(
        self: *Runtime,
        input: *root.McpRuntimeInput,
    ) (Error || std.mem.Allocator.Error)!McpActivationOutcome {
        const probe = initWithApiResult(self.io, self.allocator, self.api, .{
            .max_sessions = 1,
            .mcp_input = input,
        }, null) catch |err| switch (err) {
            error.UnsupportedAbi => unreachable, // self.api is already validated.
            // The probe names no protected pattern, no shared sessions and no
            // command word.
            error.InvalidCommandWord, error.TooManyPermissionRules, error.SharedSessionsUncovered, error.SharedSessionsRulesTooLarge => unreachable,
            else => |failure| return failure,
        };
        defer probe.deinit();
        const outcome = probe.activateMcp() catch |err| {
            probe.shutdown() catch {};
            return err;
        };
        probe.shutdown() catch |err| {
            if (outcome == .activated) outcome.activated.deinit();
            return err;
        };
        return outcome;
    }

    pub fn createMcpSelection(
        self: *Runtime,
        projection: *const McpCatalogProjection,
        selectors: []const McpSelector,
    ) (Error || std.mem.Allocator.Error)!*McpSelection {
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        if (self.shutting_down.load(.acquire))
            return error.RuntimeShuttingDown;
        if (!mcp_catalog.projectionBelongsTo(
            projection,
            self.mcp_owner_id,
        )) return error.McpCatalogBindingMismatch;
        if (!self.acceptsMcpGeneration(mcp_catalog.projectionGeneration(projection)))
            return error.StaleMcpSelection;
        return mcp_catalog.createSelection(
            self.allocator,
            self.mcp_owner_id,
            projection,
            selectors,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return mapMcpCatalogError(err);
        };
    }

    pub fn createMcpAdmissionSelection(
        self: *Runtime,
        activation: *const McpActivation,
        allowlists: []const McpServerAllowlist,
    ) (Error || std.mem.Allocator.Error)!?*McpSelection {
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        if (self.shutting_down.load(.acquire))
            return error.RuntimeShuttingDown;
        if (!self.acceptsMcpGeneration(activation.catalogGeneration()))
            return error.StaleMcpSelection;
        return mcp_catalog.createSelectionForActivation(
            self.allocator,
            self.mcp_owner_id,
            activation,
            allowlists,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return mapMcpCatalogError(err);
        };
    }

    /// Replaces one idle Session's complete MCP authority view. Holding the
    /// Runtime mutex across the synchronous ABI call prevents a catalog
    /// refresh, shutdown, or Session release from changing the validated
    /// Runtime generation while AgentCore copies the selection. A refresh or
    /// apply under way does not hold it back, as it does not hold back a
    /// Session that is created or restored: the published catalog is good
    /// until another is, and AgentCore answers for what it no longer has.
    pub fn updateSessionMcpSelection(
        self: *Runtime,
        session: *Session,
        selection: ?*const McpSelection,
    ) (Error || std.mem.Allocator.Error)!void {
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        if (self.shutting_down.load(.acquire))
            return error.RuntimeShuttingDown;

        var found = false;
        for (self.sessions) |entry| if (entry == session) {
            found = true;
            break;
        };
        if (!found) return error.UnknownSession;
        if (selection) |value| {
            if (!mcp_catalog.belongsTo(value, self.mcp_owner_id))
                return error.McpCatalogBindingMismatch;
            if (self.mcp_operation.current_generation == null or
                mcp_catalog.selectionGeneration(value) != self.mcp_operation.current_generation.?)
                return error.StaleMcpSelection;
        }

        session.lock();
        defer session.unlock();
        if (session.credential_updates_in_progress != 0) return error.SessionNotIdle;
        switch (session.state) {
            .idle => {},
            .queued, .running, .waiting_ui, .compact_queued, .compacting, .checkpointing => return error.SessionNotIdle,
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
        }
        std.debug.assert(session.run_done);
        std.debug.assert(session.compact_done);
        std.debug.assert(!session.core_call_in_progress);
        std.debug.assert(session.abort_calls_in_progress == 0);

        var mcp_tools = try self.mcpSessionToolsLocked(selection);
        var mcp_tools_adopted = false;
        defer if (!mcp_tools_adopted) mcp_tools.deinit();
        const raw_selection = mcp_catalog.rawSelectionReplacement(selection);
        var diagnostic = emptyOwnedBytes();
        const status_code = self.api.mcp().updateSelection()(
            session.raw,
            &raw_selection,
            &diagnostic,
        );
        releaseOwned(self.api, &diagnostic);
        const status = sdk.Status.fromCode(status_code) catch
            return session.failMcpUpdateContractLocked();
        const disposition = mcpUpdateStatusDisposition(status) orelse
            return session.failMcpUpdateContractLocked();
        if (disposition == .poisoned) {
            session.state = .poisoned;
            session.broadcast();
            return error.SessionPoisoned;
        }
        if (status == .ok) {
            session.adoptMcpToolsLocked(mcp_tools);
            mcp_tools_adopted = true;
        }
        return switch (status) {
            .ok => {},
            .busy, .session_handoff_in_progress => error.SessionNotIdle,
            .mcp_not_refreshed => error.McpNotRefreshed,
            .invalid_mcp_selection => error.InvalidMcpSelection,
            .checkpoint_budget_required => error.McpCheckpointBudgetRequired,
            .out_of_memory, .core_error, .resource_limit => error.McpSelectionUpdateFailed,
            else => unreachable,
        };
    }

    /// The MCP tools `selection` names, each with its server's observations,
    /// as a Session's permission callback looks them up. Requires
    /// `sessions_mutex`: the server lists it searches change under it.
    fn mcpSessionToolsLocked(self: *Runtime, selection: ?*const McpSelection) std.mem.Allocator.Error!mcp_runtime.tool_observation.SessionTools {
        const value = selection orelse return .{};
        const selected = mcp_catalog.selectionPermissionTools(value);
        var tools = try mcp_runtime.tool_observation.SessionTools.init(self.allocator, selected.len);
        errdefer tools.deinit();
        for (selected) |tool| {
            const member = self.mcp_servers.memberFor(tool.binding_identity) orelse for (self.retired_mcp_servers.items) |*retired| {
                if (retired.memberFor(tool.binding_identity)) |found| break found;
            } else null;
            try tools.add(
                tool.permission_binding,
                tool.name,
                if (member) |found| found.expected.id else "",
                if (member) |found| found.observations else null,
            );
        }
        return tools;
    }

    fn finishMcpCall(self: *Runtime, keep_catalog: bool) void {
        self.sessions_mutex.lockUncancelable(self.io);
        std.debug.assert(self.mcp_operation.busy());
        // Only a typed pre-publication rejection preserves the current catalog.
        self.mcp_operation.fail(keep_catalog);
        self.shutdown_condition.broadcast(self.io);
        self.sessions_mutex.unlock(self.io);
    }

    pub fn createSession(
        self: *Runtime,
        options: SessionOpenOptions,
    ) (Error || std.mem.Allocator.Error)!*Session {
        return (try self.createSessionRoute(options)).session;
    }

    /// Lightweight recovery observation, not a reservation. A rebind may
    /// release its own still-owned route before restoring. Actual restore
    /// revalidates capacity under this mutex after that release.
    pub const RestoreAdmission = enum { available, capacity_reached, unavailable };

    pub fn restoreAdmission(self: *Runtime, releasing_route_id: ?u64) RestoreAdmission {
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        if (self.shutting_down.load(.acquire) or self.runtime == null) return .unavailable;
        if (releasing_route_id) |route_id| {
            if (route_id == 0) return .unavailable;
            for (self.sessions) |entry| if (entry) |session|
                if (session.id == route_id) return .available;
            return .unavailable;
        }
        for (self.sessions, self.session_reservations) |entry, reserved|
            if (entry == null and !reserved) return .available;
        return .capacity_reached;
    }

    /// Caller holds sessions_mutex. Only the published generation and the
    /// single in-progress publication handoff belong to this config epoch.
    fn acceptsMcpGeneration(self: *const Runtime, generation: u64) bool {
        return self.mcp_operation.accepts(generation);
    }

    /// Creates one Agent Session and returns its canonical routing identity in
    /// the same operation. The identity must not be reconstructed from a live
    /// Session snapshot.
    pub fn createSessionRoute(
        self: *Runtime,
        options: SessionOpenOptions,
    ) (Error || std.mem.Allocator.Error)!SessionRoute {
        const binding = options.model_binding;
        if (options.saved_session != .none and !self.shares_sessions) return error.SavedSessionUnavailable;
        try validateWorkspace(options.workspace);
        if (options.saved_session == .create)
            try self.expectNotDeleted(options.workspace.canonical_root, &options.saved_session.create, .new);
        try self.expectSharedDirectory(&options);
        model_binding.validate(binding, .optional_sdk_default) catch
            return error.CoreCallFailed;
        if (options.canonical_user_home.len != 0)
            try validateCanonicalDirectory(
                self.io,
                self.allocator,
                options.canonical_user_home,
            );
        if (options.skill_catalog) |lease| {
            if (!catalog.belongsTo(lease, self) or
                !catalog.matchesSession(
                    lease,
                    options.workspace.canonical_root,
                    options.canonical_user_home,
                    options.workspace_epoch,
                ))
                return error.CatalogBindingMismatch;
        }
        if ((options.skill_catalog == null) != (options.skill_policy == null))
            return error.InvalidSkillPolicy;
        const skill_policy_views = try self.allocator.alloc(
            wire.BytesViewV1,
            if (options.skill_policy) |policy|
                policy.granted_skill_ids.len
            else
                0,
        );
        defer self.allocator.free(skill_policy_views);
        const skill_policy = if (options.skill_policy) |policy|
            session_wire.skillPolicy(
                policy.granted_skill_ids,
                skill_policy_views,
            ) catch return error.InvalidSkillPolicy
        else
            undefined;
        var session_installed = false;
        const skill_restore_inputs = if (options.skill_catalog) |lease|
            try root.SkillRestoreInputs.init(self, lease, options.skill_policy.?)
        else
            null;
        // The caller still owns its synchronous borrow, so this reference
        // cannot be the last one on a failed create.
        defer if (!session_installed) if (skill_restore_inputs) |inputs| inputs.deinit() catch unreachable;

        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        if (self.shutting_down.load(.acquire)) return error.RuntimeShuttingDown;
        // Product filters published selectors by current source and grants;
        // Core validates their actual availability even while apply is in flight.
        if (options.mcp_selection) |selection| {
            if (!mcp_catalog.belongsTo(selection, self.mcp_owner_id))
                return error.McpCatalogBindingMismatch;
            if (!self.acceptsMcpGeneration(mcp_catalog.selectionGeneration(selection)))
                return error.StaleMcpSelection;
        }
        var mcp_tools = try self.mcpSessionToolsLocked(options.mcp_selection);
        defer if (!session_installed) mcp_tools.deinit();
        var slot: ?usize = null;
        for (self.sessions, self.session_reservations, 0..) |entry, reserved, index| {
            if (entry == null and !reserved) {
                slot = index;
                break;
            }
        }
        const session_slot = slot orelse return error.SessionCapacity;
        if (self.next_session_id == std.math.maxInt(u64)) return error.SessionIdExhausted;
        self.next_session_id += 1;
        const session_id = self.next_session_id;

        const session = try self.allocator.create(Session);
        defer if (!session_installed) self.allocator.destroy(session);
        const control_block = try self.allocator.create(SessionControlBlock);
        defer if (!session_installed) self.allocator.destroy(control_block);
        const provider_id = try self.allocator.dupe(u8, binding.target.provider_id);
        defer if (!session_installed) self.allocator.free(provider_id);
        const workspace_root = try self.allocator.dupe(u8, options.workspace.canonical_root);
        defer if (!session_installed) self.allocator.free(workspace_root);
        const workspace_home = try self.allocator.dupe(
            u8,
            options.canonical_user_home,
        );
        defer if (!session_installed) self.allocator.free(workspace_home);
        const workspace_epoch = try self.allocator.dupe(
            u8,
            options.workspace_epoch,
        );
        defer if (!session_installed) self.allocator.free(workspace_epoch);
        session.* = .{
            .agent_runtime = self,
            .id = session_id,
            .task_id = options.task_id,
            .provider_id = provider_id,
            .protocol = binding.target.protocol,
            .workspace_root = workspace_root,
            .workspace_home = workspace_home,
            .workspace_epoch = workspace_epoch,
            .shell_policy = options.shell_policy,
            .skill_restore_inputs = skill_restore_inputs,
            .mcp_tools = mcp_tools,
            .control_block = control_block,
            .saved = options.saved_session != .none,
            .saved_id = switch (options.saved_session) {
                .none, .resume_checkpoint => null,
                .create, .open => |id| id,
            },
            .opened_at = if (options.saved_session == .open) .{ .last_run_id = options.operation_id_floor.last_run_id, .last_compact_id = options.operation_id_floor.last_compact_id } else .{ .last_run_id = 0, .last_compact_id = 0 },
            .next_run_id = options.operation_id_floor.last_run_id,
            .next_compact_id = options.operation_id_floor.last_compact_id,
            .ui_request_id = options.operation_id_floor.last_ui_request_id,
        };
        control_block.* = .{ .session = session };

        const secret = try self.allocator.dupe(u8, binding.credential);
        defer {
            secureZero(secret);
            self.allocator.free(secret);
        }
        var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
        callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
        callbacks.ctx = session;
        callbacks.on_event = Session.onEvent;
        callbacks.on_ui_request = Session.onUiRequest;
        callbacks.release_response = Session.releaseUiResponse;
        callbacks.flags = session_wire.callback_flags;
        var host_config = std.mem.zeroes(wire.SessionHostConfigV1);
        host_config.struct_size = @sizeOf(wire.SessionHostConfigV1);
        var model_declarations: ModelDeclarationStorage = .{};
        configureModelDeclarations(&host_config, binding.model_declarations, &model_declarations);
        host_config.protocol_kind_code = session_wire.protocolKindCode(binding.target.protocol);
        host_config.provider_kind_code = providerKindCode(binding.target.protocol);
        host_config.permission_mode_code = permissionModeCode(options.permission_mode);
        host_config.shell_policy_code = shellPolicyCode(options.shell_policy);
        host_config.api_key = sdk.bytesView(secret);
        host_config.base_url = sdk.bytesView(binding.target.base_url);
        host_config.workspace_root = sdk.bytesView(workspace_root);
        host_config.workspace_home = sdk.bytesView(workspace_home);
        host_config.skill_catalog = if (options.skill_catalog) |lease|
            catalog.rawHandle(lease)
        else
            null;
        host_config.skill_policy = if (options.skill_policy != null)
            &skill_policy
        else
            null;
        host_config.permission_rules = &self.permission_rules.rules;
        const raw_mcp_selection = if (options.mcp_selection != null)
            mcp_catalog.rawSelectionReplacement(options.mcp_selection)
        else
            undefined;
        host_config.mcp_selection = if (options.mcp_selection != null)
            &raw_mcp_selection
        else
            null;
        const budget = if (options.durable_budget) |profile| wireBudget(profile) else null;
        host_config.durable_budget = if (budget) |*value| value else null;
        // MetaWork persists finalized Conversation checkpoints. AgentCore's
        // active-Run journal remains disabled until a crash-recovery policy is
        // defined for its intent/result evidence.
        host_config.run_journal_mode_code = wire.RUN_JOURNAL_EPHEMERAL;
        const allowed_views = try self.allocAllowedTools();
        defer self.allocator.free(allowed_views);
        host_config.allowed_tools = if (allowed_views.len == 0) null else allowed_views.ptr;
        host_config.allowed_tool_count = allowed_views.len;
        var config = std.mem.zeroes(wire.SessionCreateConfigV1);
        config.struct_size = @sizeOf(wire.SessionCreateConfigV1);
        config.host = &host_config;
        config.model = sdk.bytesView(binding.target.model);
        // User instructions arrive through the idle setter before the first
        // Run; a fresh Session starts from the base profile alone.
        config.prompt_profile = &prompt_profile.base_profile;
        // MetaWork titles Tasks itself.
        config.auto_title_code = wire.AUTO_TITLE_OFF;
        switch (options.saved_session) {
            .none => {},
            .create => |*id| {
                config.persist_transcript = 1;
                config.new_session_id = sdk.bytesView(id);
            },
            .open => |*id| {
                config.persist_transcript = 1;
                config.saved_session_id = sdk.bytesView(id);
            },
            // Without a checkpoint there is nothing to resume.
            .resume_checkpoint => return error.SavedSessionRefused,
        }
        if (options.saved_session != .none and options.sync_gate) config.sync_gate_code = wire.SYNC_GATE_ON;

        var diagnostic = emptyOwnedBytes();
        var raw_session: ?*wire.SessionHandle = null;
        const status = self.api.session().create()(
            self.runtime,
            &config,
            &callbacks,
            &raw_session,
            &diagnostic,
        );
        defer releaseOwned(self.api, &diagnostic);
        const typed_status = sdk.Status.fromCode(status) catch {
            if (options.saved_session == .none or raw_session != null) return error.CoreCallFailed;
            // One this build does not know: someone else has the Session.
            std.debug.assert(root.saved_session.refusalOf(status) == .in_use);
            return error.SavedSessionAnswerUnknown;
        };
        if (typed_status != .ok) {
            // AgentCore must not return a live handle for a rejected create.
            // Preserve MCP authority rejection only for a well-formed failure,
            // so ordinary Task creation can continue without that selection.
            if (raw_session != null) return error.CoreCallFailed;
            return switch (typed_status) {
                .mcp_not_refreshed => error.McpNotRefreshed,
                .invalid_mcp_selection => error.InvalidMcpSelection,
                .logical_session_conflict => error.LogicalSessionConflict,
                .session_handoff_in_progress => error.SessionHandoffInProgress,
                .transcript_format_unsupported => error.TranscriptFormatUnsupported,
                .invalid_argument => if (options.saved_session == .none) error.CoreCallFailed else error.SavedSessionRefused,
                .core_error, .invalid_state, .checkpoint_io => if (options.saved_session == .none) error.CoreCallFailed else error.SavedSessionUnavailable,
                .busy => if (options.saved_session == .none) error.CoreCallFailed else error.RestoreBusy,
                else => error.CoreCallFailed,
            };
        }
        const created_raw = raw_session orelse return error.CoreCallFailed;
        applyCreateRunPolicy(self.api, created_raw) catch |err| {
            if (!checkpoint_restore.destroyCandidate(self.api, created_raw)) {
                // A non-OK destroy status keeps the raw handle valid with
                // `callbacks.ctx = session`. Retain the poisoned candidate so
                // Runtime.shutdown owns the final retry without freeing
                // `session` while Core still holds the pointer.
                session.raw = created_raw;
                session.state = .poisoned;
                self.sessions[session_slot] = session;
                session_installed = true;
            }
            return err;
        };
        session.raw = created_raw;
        self.sessions[session_slot] = session;
        session_installed = true;
        return .{ .id = session_id, .session = session };
    }

    /// Restores one Session without holding `sessions_mutex` across the
    /// streaming AgentCore call. The reservation and in-flight fence keep the
    /// route slot and Runtime handle valid until the candidate is either
    /// installed or destroyed.
    pub fn restoreSessionRoute(
        self: *Runtime,
        options: SessionRestoreOptions,
    ) (Error || std.mem.Allocator.Error)!SessionRestoreRoute {
        const session_options = options.session;
        const binding = session_options.model_binding;
        switch (session_options.saved_session) {
            .none => {},
            .resume_checkpoint => if (!self.shares_sessions) return error.SavedSessionUnavailable,
            .create, .open => return error.RestoreInvalid,
        }
        try validateWorkspace(session_options.workspace);
        if (session_options.saved_session == .resume_checkpoint)
            try self.expectNotDeleted(session_options.workspace.canonical_root, options.expectation.logical_session_id, switch (session_options.saved_session.resume_checkpoint) {
                .saved_before => .goes_on,
                .never_saved => .new,
            });
        try self.expectSharedDirectory(&session_options);
        try checkpoint.validateLimits(options.checkpoint_limits);
        model_binding.validate(binding, .optional_sdk_default) catch
            return error.CoreCallFailed;
        if (!std.mem.eql(u8, binding.target.model, options.expectation.model) or
            options.expectation.logical_session_id.len == 0 or
            options.expectation.logical_session_id.len > max_core_session_id_bytes or
            options.expectation.checkpoint_generation == 0 or
            session_options.operation_id_floor.last_run_id < options.expectation.last_run_id or
            session_options.operation_id_floor.last_compact_id < options.expectation.last_compact_id)
            return error.RestoreInvalid;
        if (session_options.canonical_user_home.len != 0)
            try validateCanonicalDirectory(
                self.io,
                self.allocator,
                session_options.canonical_user_home,
            );
        if (session_options.skill_catalog) |lease| {
            if (!catalog.belongsTo(lease, self) or
                !catalog.matchesSession(
                    lease,
                    session_options.workspace.canonical_root,
                    session_options.canonical_user_home,
                    session_options.workspace_epoch,
                ))
                return error.CatalogBindingMismatch;
        }
        if ((session_options.skill_catalog == null) !=
            (session_options.skill_policy == null))
            return error.InvalidSkillPolicy;
        const skill_policy_views = try self.allocator.alloc(
            wire.BytesViewV1,
            if (session_options.skill_policy) |policy|
                policy.granted_skill_ids.len
            else
                0,
        );
        defer self.allocator.free(skill_policy_views);
        const skill_policy = if (session_options.skill_policy) |policy|
            session_wire.skillPolicy(
                policy.granted_skill_ids,
                skill_policy_views,
            ) catch return error.InvalidSkillPolicy
        else
            undefined;

        const session = try self.allocator.create(Session);
        var session_installed = false;
        defer if (!session_installed) self.allocator.destroy(session);
        const skill_restore_inputs = if (session_options.skill_catalog) |lease|
            try root.SkillRestoreInputs.init(self, lease, session_options.skill_policy.?)
        else
            null;
        defer if (!session_installed) if (skill_restore_inputs) |inputs| inputs.deinit() catch unreachable;
        const provider_id = try self.allocator.dupe(u8, binding.target.provider_id);
        defer if (!session_installed) self.allocator.free(provider_id);
        const control_block = try self.allocator.create(SessionControlBlock);
        var control_installed = false;
        defer if (!control_installed) self.allocator.destroy(control_block);
        const workspace_root = try self.allocator.dupe(
            u8,
            session_options.workspace.canonical_root,
        );
        var workspace_root_installed = false;
        defer if (!workspace_root_installed) self.allocator.free(workspace_root);
        const workspace_home = try self.allocator.dupe(
            u8,
            session_options.canonical_user_home,
        );
        var workspace_home_installed = false;
        defer if (!workspace_home_installed) self.allocator.free(workspace_home);
        const workspace_epoch = try self.allocator.dupe(
            u8,
            session_options.workspace_epoch,
        );
        var workspace_epoch_installed = false;
        defer if (!workspace_epoch_installed) self.allocator.free(workspace_epoch);
        const secret = try self.allocator.dupe(u8, binding.credential);
        defer {
            secureZero(secret);
            self.allocator.free(secret);
        }
        const allowed_views = try self.allocAllowedTools();
        defer self.allocator.free(allowed_views);

        self.sessions_mutex.lockUncancelable(self.io);
        if (self.shutting_down.load(.acquire)) {
            self.sessions_mutex.unlock(self.io);
            return error.RuntimeShuttingDown;
        }
        const raw_runtime = self.runtime orelse {
            self.sessions_mutex.unlock(self.io);
            return error.RuntimeShuttingDown;
        };
        if (session_options.mcp_selection) |selection| {
            if (!mcp_catalog.belongsTo(selection, self.mcp_owner_id)) {
                self.sessions_mutex.unlock(self.io);
                return error.McpCatalogBindingMismatch;
            }
            if (!self.acceptsMcpGeneration(mcp_catalog.selectionGeneration(selection))) {
                self.sessions_mutex.unlock(self.io);
                return error.StaleMcpSelection;
            }
        }
        var mcp_tools = self.mcpSessionToolsLocked(session_options.mcp_selection) catch |err| {
            self.sessions_mutex.unlock(self.io);
            return err;
        };
        defer if (!session_installed) mcp_tools.deinit();
        var slot: ?usize = null;
        for (self.sessions, self.session_reservations, 0..) |entry, reserved, index| {
            if (entry == null and !reserved) {
                slot = index;
                break;
            }
        }
        const session_slot = slot orelse {
            self.sessions_mutex.unlock(self.io);
            return error.SessionCapacity;
        };
        if (self.next_session_id == std.math.maxInt(u64)) {
            self.sessions_mutex.unlock(self.io);
            return error.SessionIdExhausted;
        }
        self.next_session_id += 1;
        const route_id = self.next_session_id;
        self.session_reservations[session_slot] = true;
        self.active_restore_calls += 1;
        self.sessions_mutex.unlock(self.io);

        var identity = CoreSessionIdentity{ .bound = .{
            .len = options.expectation.logical_session_id.len,
            .bytes = [_]u8{0} ** max_core_session_id_bytes,
        } };
        @memcpy(
            identity.bound.bytes[0..options.expectation.logical_session_id.len],
            options.expectation.logical_session_id,
        );
        session.* = .{
            .agent_runtime = self,
            .id = route_id,
            .task_id = session_options.task_id,
            .provider_id = provider_id,
            .protocol = binding.target.protocol,
            .workspace_root = workspace_root,
            .workspace_home = workspace_home,
            .workspace_epoch = workspace_epoch,
            .shell_policy = session_options.shell_policy,
            .skill_restore_inputs = skill_restore_inputs,
            .mcp_tools = mcp_tools,
            .control_block = control_block,
            .saved = session_options.saved_session != .none,
            .saved_id = if (session_options.saved_session == .none) null else checkpointId(options.expectation.logical_session_id),
            .next_run_id = session_options.operation_id_floor.last_run_id,
            .next_compact_id = session_options.operation_id_floor.last_compact_id,
            .ui_request_id = session_options.operation_id_floor.last_ui_request_id,
            .core_session_identity = identity,
        };
        control_block.* = .{ .session = session };

        var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
        callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
        callbacks.ctx = session;
        callbacks.on_event = Session.onEvent;
        callbacks.on_ui_request = Session.onUiRequest;
        callbacks.release_response = Session.releaseUiResponse;
        callbacks.flags = session_wire.callback_flags;
        var host_config = std.mem.zeroes(wire.SessionHostConfigV1);
        host_config.struct_size = @sizeOf(wire.SessionHostConfigV1);
        var model_declarations: ModelDeclarationStorage = .{};
        configureModelDeclarations(&host_config, binding.model_declarations, &model_declarations);
        host_config.protocol_kind_code = session_wire.protocolKindCode(binding.target.protocol);
        host_config.provider_kind_code = providerKindCode(binding.target.protocol);
        host_config.permission_mode_code = permissionModeCode(session_options.permission_mode);
        host_config.shell_policy_code = shellPolicyCode(session_options.shell_policy);
        host_config.api_key = sdk.bytesView(secret);
        host_config.base_url = sdk.bytesView(binding.target.base_url);
        host_config.workspace_root = sdk.bytesView(workspace_root);
        host_config.workspace_home = sdk.bytesView(workspace_home);
        host_config.skill_catalog = if (session_options.skill_catalog) |lease|
            catalog.rawHandle(lease)
        else
            null;
        host_config.skill_policy = if (session_options.skill_policy != null)
            &skill_policy
        else
            null;
        host_config.permission_rules = &self.permission_rules.rules;
        const raw_mcp_selection = if (session_options.mcp_selection != null)
            mcp_catalog.rawSelectionReplacement(session_options.mcp_selection)
        else
            undefined;
        host_config.mcp_selection = if (session_options.mcp_selection != null)
            &raw_mcp_selection
        else
            null;
        const budget = if (session_options.durable_budget) |profile| wireBudget(profile) else null;
        host_config.durable_budget = if (budget) |*value| value else null;
        host_config.run_journal_mode_code = wire.RUN_JOURNAL_EPHEMERAL;
        host_config.allowed_tools = if (allowed_views.len == 0) null else allowed_views.ptr;
        host_config.allowed_tool_count = allowed_views.len;

        const outcome = checkpoint_restore.restore(
            self.allocator,
            self.api,
            raw_runtime,
            &host_config,
            &callbacks,
            options.checkpoint_limits,
            options.source,
            options.expectation,
            if (session_options.saved_session == .resume_checkpoint) .{ .sync_gate = session_options.sync_gate } else null,
        );
        switch (outcome) {
            .failure => |failure| {
                if (failure.retained_candidate) |candidate| {
                    self.retainFailedRestoreCandidate(session_slot, session, candidate);
                    session_installed = true;
                    control_installed = true;
                    workspace_root_installed = true;
                    workspace_home_installed = true;
                    workspace_epoch_installed = true;
                } else {
                    self.finishRestoreReservation(session_slot);
                }
                return mapRestoreFailure(failure);
            },
            .success => {},
        }
        var success = outcome.success;
        var metadata_live = true;
        defer if (metadata_live) success.deinitMetadata();

        // Updating the prompt profile and run policy are part of restore
        // admission. Keep the candidate unpublished and the Runtime fenced
        // until mutation and cleanup finish.
        const setup_error: ?Error = blk: {
            prompt_profile.apply(self.api, success.raw_session) catch |err|
                break :blk err;
            applyRestoreRunPolicy(self.api, success.raw_session) catch |err|
                break :blk err;
            break :blk null;
        };
        self.sessions_mutex.lockUncancelable(self.io);
        std.debug.assert(self.active_restore_calls > 0);
        std.debug.assert(self.session_reservations[session_slot]);
        std.debug.assert(self.sessions[session_slot] == null);
        const reject = setup_error != null or self.shutting_down.load(.acquire) or self.runtime != raw_runtime;
        if (!reject) {
            session.raw = success.raw_session;
            self.sessions[session_slot] = session;
            self.session_reservations[session_slot] = false;
            self.active_restore_calls -= 1;
            self.shutdown_condition.broadcast(self.io);
            self.sessions_mutex.unlock(self.io);
            const report = success.report;
            // The checkpoint of a Session that was opened from the shared copy
            // still counts from there, in what it had no newer one of.
            const told = success.description.told;
            const floor = session_options.operation_id_floor;
            // One made right behind a Run that was left out names that Run.
            if (told.last_run_id > options.expectation.last_run_id) session.left_out_run_id = told.last_run_id;
            session.opened_at = .{
                .last_run_id = if (told.last_run_id >= options.expectation.last_run_id) 0 else floor.last_run_id,
                .last_compact_id = if (told.last_compact_id == options.expectation.last_compact_id) 0 else floor.last_compact_id,
            };
            success.deinitMetadata();
            metadata_live = false;
            session_installed = true;
            control_installed = true;
            workspace_root_installed = true;
            workspace_home_installed = true;
            workspace_epoch_installed = true;
            return .{ .id = route_id, .session = session, .report = report };
        }
        self.sessions_mutex.unlock(self.io);

        const destroyed = checkpoint_restore.destroyCandidate(self.api, success.raw_session);
        if (!destroyed) {
            // A non-OK destroy status keeps the handle valid. Install the
            // poisoned candidate so Runtime.shutdown owns the final retry.
            self.retainFailedRestoreCandidate(session_slot, session, success.raw_session);
            session_installed = true;
            control_installed = true;
            workspace_root_installed = true;
            workspace_home_installed = true;
            workspace_epoch_installed = true;
        } else {
            self.finishRestoreReservation(session_slot);
        }
        if (!destroyed) return error.RestoreContractFailed;
        return setup_error orelse error.RuntimeShuttingDown;
    }

    fn retainFailedRestoreCandidate(
        self: *Runtime,
        session_slot: usize,
        session: *Session,
        candidate: *wire.SessionHandle,
    ) void {
        self.sessions_mutex.lockUncancelable(self.io);
        std.debug.assert(self.active_restore_calls > 0);
        std.debug.assert(self.session_reservations[session_slot]);
        std.debug.assert(self.sessions[session_slot] == null);
        session.raw = candidate;
        session.state = .poisoned;
        self.sessions[session_slot] = session;
        self.session_reservations[session_slot] = false;
        self.active_restore_calls -= 1;
        self.shutdown_condition.broadcast(self.io);
        self.sessions_mutex.unlock(self.io);
    }

    fn finishRestoreReservation(self: *Runtime, session_slot: usize) void {
        self.sessions_mutex.lockUncancelable(self.io);
        std.debug.assert(self.active_restore_calls > 0);
        std.debug.assert(self.session_reservations[session_slot]);
        std.debug.assert(self.sessions[session_slot] == null);
        self.session_reservations[session_slot] = false;
        self.active_restore_calls -= 1;
        self.shutdown_condition.broadcast(self.io);
        self.sessions_mutex.unlock(self.io);
    }

    /// Called before a consumer-owned join stops draining. It does not
    /// destroy Session handles or replace their cancellation fences.
    pub fn stopEventDelivery(self: *Runtime) void {
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        for (self.sessions) |entry| if (entry) |session| session.stopEventDelivery();
    }

    pub fn shutdown(self: *Runtime) Error!void {
        self.stopEventDelivery();
        self.sessions_mutex.lockUncancelable(self.io);
        var waited = false;
        while (self.shutdown_running) {
            waited = true;
            self.shutdown_condition.waitUncancelable(self.io, &self.sessions_mutex);
        }
        if (self.shutdown_complete) {
            self.sessions_mutex.unlock(self.io);
            return;
        }
        if (waited) {
            const prior_error = self.last_shutdown_error;
            self.sessions_mutex.unlock(self.io);
            if (prior_error) |err| return err;
            return;
        }
        self.shutdown_running = true;
        self.last_shutdown_error = null;
        self.shutting_down.store(true, .release);
        while (self.active_catalog_calls != 0 or self.active_shared_calls != 0 or self.mcp_operation.busy() or
            self.active_restore_calls != 0)
            self.shutdown_condition.waitUncancelable(
                self.io,
                &self.sessions_mutex,
            );
        const sessions = self.sessions;
        self.sessions_mutex.unlock(self.io);

        var first_error: ?Error = null;
        for (sessions) |entry| {
            if (entry) |session| {
                session.close(.app_shutdown) catch |err| if (first_error == null) {
                    first_error = err;
                };
            }
        }
        if (first_error != null) return self.finishShutdown(first_error);

        self.sessions_mutex.lockUncancelable(self.io);
        const outstanding_catalogs = self.active_catalog_leases;
        self.sessions_mutex.unlock(self.io);
        if (outstanding_catalogs != 0)
            return self.finishShutdown(error.CatalogLeasesOutstanding);

        if (self.runtime != null) {
            var diagnostic = emptyOwnedBytes();
            const status = self.api.runtime().destroy()(self.runtime, &diagnostic);
            releaseOwned(self.api, &diagnostic);
            const typed_status = sdk.Status.fromCode(status) catch null;
            if (typed_status == .ok) {
                self.runtime = null;
            } else {
                first_error = error.RuntimeDestroyFailed;
            }
        }

        return self.finishShutdown(first_error);
    }

    pub fn releaseClosedSession(self: *Runtime, session: *Session) Error!void {
        // Successful release transfers the last owner reference to Runtime and
        // invalidates `session`; callers must quiesce their own references.
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        if (self.shutting_down.load(.acquire)) return error.RuntimeShuttingDown;

        var slot: ?usize = null;
        for (self.sessions, 0..) |entry, index| {
            if (entry == session) {
                slot = index;
                break;
            }
        }
        const session_slot = slot orelse return error.UnknownSession;
        session.lock();
        if (session.state != .closed) {
            session.unlock();
            return error.SessionNotClosed;
        }
        std.debug.assert(session.active_refs == 0);
        session.unlock();

        self.sessions[session_slot] = null;
        session.deinit();
        self.allocator.destroy(session);
    }

    /// This Runtime as the Product-facing port. The declarations live in the
    /// contract module; `session/port_impl.zig` builds the implementation.
    pub fn runtimePort(self: *Runtime) contract.port.RuntimePort {
        return @import("port_impl.zig").runtimePort(self);
    }

    pub fn takeEvent(self: *Runtime) ?OwnedCoreEvent {
        return self.events.takeFair();
    }

    pub fn pendingEventCount(self: *Runtime, session_id: u64) usize {
        return self.events.pendingForSession(session_id);
    }

    pub fn hasPendingEvents(self: *Runtime) bool {
        return self.events.stats().count != 0;
    }

    pub fn notifyEventConsumer(self: *Runtime) EventReadyNotification {
        const notifier = self.event_ready_notifier orelse return .scheduled;
        return notifier.notify();
    }

    pub fn requestWake(self: *Runtime) bool {
        return self.notifyEventConsumer() != .unavailable;
    }

    pub fn requestRunTermination(
        self: *Runtime,
        session_id: u64,
        run_id: u64,
        signal: TerminationSignal,
    ) Error!void {
        self.sessions_mutex.lockUncancelable(self.io);
        var retained: ?*Session = null;
        var found = false;
        for (self.sessions) |entry| {
            const session = entry orelse continue;
            if (session.id != session_id) continue;
            found = true;
            if (session.retainReference()) retained = session;
            break;
        }
        self.sessions_mutex.unlock(self.io);
        const session = retained orelse return if (found) error.SessionClosing else error.UnknownSession;
        defer session.releaseReference();
        return session.requestTermination(run_id, signal);
    }

    /// Asks AgentCore, for each of these Sessions, whether somebody waits for
    /// it. One that is gone answers `failed`. The result is the caller's.
    pub fn pollHandoffs(self: *Runtime, session_ids: []const u64, allocator: std.mem.Allocator) std.mem.Allocator.Error![]contract.handoff.Polled {
        const polled = try allocator.alloc(contract.handoff.Polled, session_ids.len);
        for (session_ids, polled) |id, *entry| {
            entry.* = .{ .route_id = id, .poll = .{ .failed = .other } };
            const session = self.retainSession(id) orelse continue;
            defer session.releaseReference();
            entry.poll = session.pollHandoff();
        }
        return polled;
    }

    fn retainSession(self: *Runtime, session_id: u64) ?*Session {
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);
        for (self.sessions) |entry| if (entry) |session| {
            if (session.id == session_id) return if (session.retainReference()) session else null;
        };
        return null;
    }

    fn finishShutdown(self: *Runtime, result: ?Error) Error!void {
        self.sessions_mutex.lockUncancelable(self.io);
        self.shutdown_running = false;
        self.shutdown_complete = result == null;
        self.last_shutdown_error = result;
        self.shutdown_condition.broadcast(self.io);
        self.sessions_mutex.unlock(self.io);
        if (result) |err| return err;
    }

    pub fn deinit(self: *Runtime) void {
        std.debug.assert(self.shutdown_complete);
        std.debug.assert(self.active_catalog_calls == 0);
        std.debug.assert(self.active_catalog_leases == 0);
        std.debug.assert(!self.mcp_operation.busy());
        std.debug.assert(self.active_restore_calls == 0);
        for (self.session_reservations) |reserved| std.debug.assert(!reserved);
        for (self.sessions) |entry| {
            if (entry) |session| {
                session.deinit();
                self.allocator.destroy(session);
            }
        }
        std.debug.assert(self.multimodal_input_budget.used.load(.monotonic) == 0);
        std.debug.assert(self.image_budget.used.load(.acquire) == 0);
        std.debug.assert(self.image_results_created.load(.acquire) == self.image_results_released.load(.acquire));
        std.debug.assert(self.delivery_results_outstanding.load(.acquire) == 0);
        std.debug.assert(self.mcp_results_outstanding.load(.acquire) == 0);
        std.debug.assert(self.media_job_results_outstanding.load(.acquire) == 0);
        std.debug.assert(self.vision_budget.used.load(.acquire) == 0);
        self.events.deinit();
        self.mcp_servers.deinit();
        for (self.retired_mcp_servers.items) |*servers| servers.deinit();
        self.retired_mcp_servers.deinit(self.allocator);
        self.allocator.free(self.session_reservations);
        self.allocator.free(self.sessions);
        self.permission_rules.deinit(self.allocator);
        if (self.shared_directory) |path| self.allocator.free(path);
        const allocator = self.allocator;
        allocator.destroy(self);
    }
};

/// The id of a saved Session a checkpoint names. Null for a name that is none:
/// AgentCore then refuses the checkpoint.
fn checkpointId(name: []const u8) ?[24]u8 {
    return if (name.len == 24) name[0..24].* else null;
}

fn validateWorkspace(input: WorkspaceInput) Error!void {
    if (!isCanonicalAbsolutePath(input.canonical_root)) return error.InvalidWorkspace;
    switch (input.trust) {
        .explicitly_trusted => {},
        .temporary => |canonical_temp_root| {
            if (!isCanonicalAbsolutePath(canonical_temp_root) or
                !pathWithin(canonical_temp_root, input.canonical_root))
                return error.WorkspaceNotTrusted;
        },
    }
}

fn validateCanonicalDirectory(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
) Error!void {
    if (!isCanonicalAbsolutePath(path) or
        !std.unicode.utf8ValidateSlice(path))
        return error.InvalidCatalogQuery;
    const canonical = std.Io.Dir.realPathFileAbsoluteAlloc(
        io,
        path,
        allocator,
    ) catch return error.InvalidCatalogQuery;
    defer allocator.free(canonical);
    if (!std.mem.eql(u8, canonical, path))
        return error.InvalidCatalogQuery;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch
        return error.InvalidCatalogQuery;
    if (stat.kind != .directory) return error.InvalidCatalogQuery;
}

fn isCanonicalAbsolutePath(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    if (path.len == 1) return path[0] == std.fs.path.sep;
    if (path.len > 1 and path[path.len - 1] == std.fs.path.sep) return false;
    var components = std.mem.splitScalar(u8, path[1..], std.fs.path.sep);
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or
            std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

fn pathWithin(parent: []const u8, child: []const u8) bool {
    if (std.mem.eql(u8, parent, child)) return true;
    if (!std.mem.startsWith(u8, child, parent)) return false;
    if (parent.len == 1 and parent[0] == std.fs.path.sep) return true;
    return child.len > parent.len and child[parent.len] == std.fs.path.sep;
}

fn mapRestoreFailure(failure: checkpoint_restore.Failure) Error {
    return switch (failure.reason) {
        .invalid_argument => error.RestoreInvalid,
        .busy => error.RestoreBusy,
        .checkpoint_corrupt => error.CheckpointCorrupt,
        .checkpoint_unsupported => error.CheckpointUnsupported,
        .checkpoint_incompatible => error.CheckpointIncompatible,
        .logical_session_conflict => error.LogicalSessionConflict,
        .unknown_status => error.SavedSessionAnswerUnknown,
        .session_handoff_in_progress => error.SessionHandoffInProgress,
        .checkpoint_superseded => error.CheckpointSuperseded,
        .transcript_format_unsupported => error.TranscriptFormatUnsupported,
        .saved_copy_io => error.SavedSessionUnavailable,
        .mcp_not_refreshed => error.McpNotRefreshed,
        .cancelled => error.RestoreCancelled,
        .io_failed => error.RestoreIoFailed,
        .dependency_contract => error.RestoreContractFailed,
        .out_of_memory,
        .resource_limit,
        .core_error,
        .invalid_state,
        .host_out_of_memory,
        => error.RestoreFailed,
    };
}

test "restore preserves typed MCP freshness rejection" {
    try std.testing.expectEqual(
        error.McpNotRefreshed,
        mapRestoreFailure(.{
            .stage = .restore,
            .reason = .mcp_not_refreshed,
        }),
    );
}

test "a status nobody knows is told apart from a conversation in use" {
    for ([_]struct { @FieldType(checkpoint_restore.Failure, "reason"), Error }{
        .{ .logical_session_conflict, error.LogicalSessionConflict },
        .{ .unknown_status, error.SavedSessionAnswerUnknown },
    }) |case| try std.testing.expectEqual(case[1], mapRestoreFailure(.{ .stage = .restore, .reason = case[0] }));
}

fn mapMcpCatalogError(err: anyerror) Error {
    return switch (err) {
        error.RefreshFailed, error.DescribeFailed => error.McpRefreshFailed,
        error.RefreshRejected => error.McpRefreshRejected,
        error.InvalidCatalogDescriptor => error.InvalidMcpCatalogDescriptor,
        error.CatalogResourceLimit => error.McpCatalogResourceLimit,
        error.CatalogGenerationMismatch => error.McpCatalogGenerationMismatch,
        error.CatalogBindingMismatch => error.McpCatalogBindingMismatch,
        error.DuplicateCatalogIdentity => error.InvalidMcpCatalogDescriptor,
        error.InvalidSelection => error.InvalidMcpSelection,
        error.StaleSelection => error.StaleMcpSelection,
        error.RestoreSourceChanged => error.McpRestoreSourceChanged,
        else => error.McpRefreshFailed,
    };
}

fn mcpActivationUnavailableReason(err: anyerror) McpActivationUnavailableReason {
    return switch (err) {
        error.McpRefreshFailed => .refresh_failed,
        error.McpRefreshRejected => .refresh_rejected,
        error.InvalidMcpCatalogDescriptor => .invalid_catalog,
        error.McpCatalogResourceLimit => .resource_limit,
        error.McpCatalogGenerationMismatch => .generation_mismatch,
        error.McpCatalogBindingMismatch => .binding_mismatch,
        error.InvalidMcpSelection, error.StaleMcpSelection => .invalid_selection,
        else => .refresh_failed,
    };
}

fn allocateMcpOwnerId() Error!u64 {
    var current = next_mcp_owner_id.load(.acquire);
    while (current != std.math.maxInt(u64)) {
        if (next_mcp_owner_id.cmpxchgWeak(
            current,
            current + 1,
            .acq_rel,
            .acquire,
        )) |observed| {
            current = observed;
        } else return current;
    }
    return error.McpRuntimeIdentityExhausted;
}

fn secureZero(bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
}

const RunPolicyStatus = union(enum) {
    status: sdk.Status,
    contract_violation,
};

fn setRunPolicy(api: sdk.Api, handle: *wire.SessionHandle, request_json: []const u8) RunPolicyStatus {
    var result = emptyOwnedBytes();
    var diagnostic = emptyOwnedBytes();
    const code = api.sessionControl().setRunPolicy()(
        handle,
        sdk.bytesView(request_json),
        &result,
        &diagnostic,
    );
    defer releaseOwned(api, &result);
    defer releaseOwned(api, &diagnostic);
    _ = sdk.borrowedBytes(.{ .ptr = result.ptr, .len = result.len }) catch
        return .contract_violation;
    _ = sdk.borrowedBytes(.{ .ptr = diagnostic.ptr, .len = diagnostic.len }) catch
        return .contract_violation;
    return .{ .status = sdk.Status.fromCode(code) catch return .contract_violation };
}

fn applyCreateRunPolicy(api: sdk.Api, handle: *wire.SessionHandle) Error!void {
    switch (setRunPolicy(api, handle, stall_gate_run_policy_json)) {
        .status => |status| if (status == .ok) return,
        .contract_violation => {},
    }
    return error.CoreCallFailed;
}

fn applyRestoreRunPolicy(api: sdk.Api, candidate: *wire.SessionHandle) error{ RestoreFailed, RestoreContractFailed }!void {
    switch (setRunPolicy(api, candidate, stall_gate_run_policy_json)) {
        .contract_violation => return error.RestoreContractFailed,
        .status => |status| switch (status) {
            .ok => {},
            .invalid_argument, .out_of_memory, .busy, .invalid_state, .core_error, .internal_error, .resource_limit, .checkpoint_budget_required => return error.RestoreFailed,
            else => return error.RestoreContractFailed,
        },
    }
}

fn emptyOwnedBytes() wire.OwnedBytesV1 {
    return .{ .ptr = null, .len = 0 };
}

/// The Host's model declarations as AgentCore's capability table. Both ABI
/// entry points borrow the table and its profiles only until their
/// synchronous return. A declaration without token limits carries no profile,
/// and a limit it does not state is zero, which AgentCore reads as undeclared.
/// AgentCore states a limit as a 32-bit count: a larger one is left undeclared
/// rather than clamped, and a model left with nothing declared is omitted.
///
/// The output limit is declared only with its window. AgentCore reserves the
/// whole declared output inside the window, so an output limit set against
/// its default window (128,000 on an OpenAI-compatible route) can reserve all
/// of it and stop every request locally; without a known window the output
/// limit stays AgentCore's default too.
fn configureModelDeclarations(host: *wire.SessionHostConfigV1, entries: []const model_binding.ModelDeclaration, storage: *ModelDeclarationStorage) void {
    var count: usize = 0;
    for (entries) |entry| {
        const max_input_tokens = abiTokenLimit(entry.max_input_tokens);
        const max_tokens = if (max_input_tokens == 0) 0 else abiTokenLimit(entry.max_output_tokens);
        if (entry.image_input == null and max_input_tokens == 0 and max_tokens == 0) continue;
        const capability = &storage.capabilities[count];
        capability.* = std.mem.zeroes(wire.ModelCapabilityV1);
        capability.struct_size = @sizeOf(wire.ModelCapabilityV1);
        capability.model = sdk.bytesView(entry.model);
        // Zero leaves image input undeclared.
        capability.image_input_code = if (entry.image_input) |supported|
            if (supported) wire.CAPABILITY_SUPPORTED else wire.CAPABILITY_UNSUPPORTED
        else
            0;
        if (max_input_tokens != 0 or max_tokens != 0) {
            storage.profiles[count] = .{ .max_input_tokens = max_input_tokens, .max_tokens = max_tokens };
            capability.profile = &storage.profiles[count];
        }
        count += 1;
    }
    host.model_capabilities = if (count == 0) null else &storage.capabilities;
    host.model_capability_count = count;
}

fn abiTokenLimit(value: ?u64) u64 {
    const limit = value orelse return 0;
    return if (limit <= std.math.maxInt(u32)) limit else 0;
}

const ModelDeclarationStorage = struct {
    capabilities: [wire.MAX_MODEL_CAPABILITIES_V1]wire.ModelCapabilityV1 = undefined,
    profiles: [wire.MAX_MODEL_CAPABILITIES_V1]wire.ModelProfileV1 = undefined,
};

fn releaseOwned(api: sdk.Api, buffer: *wire.OwnedBytesV1) void {
    if (buffer.ptr != null or buffer.len != 0) api.bufferRelease()(buffer);
}

const max_core_session_id_bytes: usize = @intCast(wire.MAX_SESSION_ID_BYTES_V1);

test "image capability consumer limit matches the canonical ABI" {
    try std.testing.expectEqual(@as(u64, 256), wire.MAX_MODEL_CAPABILITIES_V1);
    try std.testing.expectEqual(@as(u64, model_binding.max_model_bytes), wire.MAX_MODEL_CAPABILITY_MODEL_BYTES_V1);
}

test "model declarations fill the canonical capability table in AgentCore's token range" {
    const max = std.math.maxInt(u32);
    // Omitted entries sit between kept ones, so a table written by entry
    // index rather than by kept position cannot pass.
    const entries = [_]model_binding.ModelDeclaration{
        .{ .model = "window", .image_input = true, .max_input_tokens = 1_048_576, .max_output_tokens = 64_000 },
        .{ .model = "beyond", .max_input_tokens = std.math.maxInt(u64) },
        .{ .model = "image-only", .image_input = false },
        .{ .model = "output-only", .max_output_tokens = 131_072 },
        .{ .model = "output-with-image", .image_input = true, .max_output_tokens = 131_072 },
        .{ .model = "edge", .max_input_tokens = max },
        .{ .model = "wide", .image_input = true, .max_input_tokens = @as(u64, max) + 1, .max_output_tokens = 8_192 },
    };
    var host = std.mem.zeroes(wire.SessionHostConfigV1);
    var storage: ModelDeclarationStorage = .{};
    configureModelDeclarations(&host, &entries, &storage);
    try std.testing.expectEqual(@as(u64, 5), host.model_capability_count);
    const table = host.model_capabilities.?[0..5];
    const Expected = struct { model: []const u8, image: u32, profile: ?[2]u64 };
    for (table, [_]Expected{
        .{ .model = "window", .image = wire.CAPABILITY_SUPPORTED, .profile = .{ 1_048_576, 64_000 } },
        .{ .model = "image-only", .image = wire.CAPABILITY_UNSUPPORTED, .profile = null },
        // An output limit without a known window is not declared.
        .{ .model = "output-with-image", .image = wire.CAPABILITY_SUPPORTED, .profile = null },
        .{ .model = "edge", .image = 0, .profile = .{ max, 0 } },
        .{ .model = "wide", .image = wire.CAPABILITY_SUPPORTED, .profile = null },
    }) |capability, expected| {
        try std.testing.expectEqual(@as(u32, @sizeOf(wire.ModelCapabilityV1)), capability.struct_size);
        try std.testing.expectEqualStrings(expected.model, try sdk.borrowedBytes(capability.model));
        try std.testing.expectEqual(expected.image, capability.image_input_code);
        try std.testing.expectEqual(@as(u64, 0), capability.reserved1);
        if (expected.profile) |limits| {
            const profile = capability.profile.?;
            try std.testing.expectEqual(@as(u32, @sizeOf(wire.ModelProfileV1)), profile.struct_size);
            try std.testing.expectEqual(limits[0], profile.max_input_tokens);
            try std.testing.expectEqual(limits[1], profile.max_tokens);
            try std.testing.expect(profile.reserved0 == 0 and std.mem.allEqual(u64, &profile.reserved, 0));
        } else try std.testing.expect(capability.profile == null);
    }
    var empty_host = std.mem.zeroes(wire.SessionHostConfigV1);
    const nothing = [_]model_binding.ModelDeclaration{.{ .model = "beyond", .max_output_tokens = std.math.maxInt(u64) }};
    configureModelDeclarations(&empty_host, &nothing, &storage);
    try std.testing.expect(empty_host.model_capabilities == null);
    try std.testing.expectEqual(@as(u64, 0), empty_host.model_capability_count);
}

test "protected write patterns anchor at the filesystem root, drive letter dropped" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "C:\\Users\\me\\Data/*", "//Users/me/Data/*" },
        .{ "\\\\?\\C:\\Users\\me\\Data/mcp/**", "//Users/me/Data/mcp/**" },
        .{ "/Users/me/Library/Application Support/MetaWork/*", "//Users/me/Library/Application Support/MetaWork/*" },
        .{ "C:\\Users\\Me (Work) [1] {a}\\Data/*", "//Users/Me (Work) [1] {a}/Data/*" },
        .{ "/home/what?/Data/**", "//home/what?/Data/**" },
        .{ "/home/a*b/Data/**", "//home/a*b/Data/**" },
        .{ "/home/a**b/Data/*", "//home/a**b/Data/*" },
        .{ "/home/*lead/Data/*", "//home/*lead/Data/*" },
        .{ "/home/trail*/Data/**", "//home/trail*/Data/**" },
        .{ "/home/data*/*", "//home/data*/*" },
    }) |case| try std.testing.expectEqualStrings(case[1], (try PermissionRules.anchoredPattern(arena, case[0])).?);
    for ([_][]const u8{
        "",
        "relative/*",
        "C:relative/*",
        "\\rooted\\*",
        "//double/*",
        "\\\\server\\share\\Data/*",
        "\\\\?\\UNC\\server\\share\\Data/*",
    }) |pattern| try std.testing.expect(try PermissionRules.anchoredPattern(arena, pattern) == null);

    // One path that cannot be named leaves the others closed.
    var rules = try PermissionRules.init(std.testing.allocator, &.{ "C:\\D/*", "\\\\server\\share/**", "/e/**" }, &.{});
    defer rules.deinit(std.testing.allocator);
    const expected = [_][]const u8{ "Write(//D/*)", "Edit(//D/*)", "Write(//e/**)", "Edit(//e/**)" };
    try std.testing.expectEqual(@as(u64, expected.len), rules.rules.deny_count);
    for (expected, rules.rules.deny.?[0..expected.len]) |text, view| try std.testing.expectEqualStrings(text, try sdk.borrowedBytes(view));
    try std.testing.expectEqual(@as(usize, 1), rules.uncarried);

    var none = try PermissionRules.init(std.testing.allocator, &.{}, &.{});
    defer none.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 0), none.rules.deny_count);
    try std.testing.expectEqual(@as(usize, 0), none.uncarried);
}

test "every protected pattern and command word becomes a rule, however many" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const patterns = try arena.alloc([]const u8, 40);
    for (patterns, 0..) |*pattern, index| pattern.* = try std.fmt.allocPrint(arena, "/data/directory-{d}/**", .{index});
    const words = try arena.alloc([]const u8, 200);
    for (words, 0..) |*word, index| word.* = try std.fmt.allocPrint(arena, "word-{d}", .{index});
    var rules = try PermissionRules.init(std.testing.allocator, patterns, words);
    defer rules.deinit(std.testing.allocator);
    const deny = rules.rules.deny.?[0..@intCast(rules.rules.deny_count)];
    try std.testing.expectEqual(patterns.len * 2, deny.len);
    for (patterns, 0..) |pattern, index| {
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "Write(/{s})", .{pattern}), try sdk.borrowedBytes(deny[index * 2]));
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "Edit(/{s})", .{pattern}), try sdk.borrowedBytes(deny[index * 2 + 1]));
    }
    const ask = rules.rules.ask.?[0..@intCast(rules.rules.ask_count)];
    try std.testing.expectEqual(PermissionRules.routed_tools.len + words.len, ask.len);
    for (words, ask[PermissionRules.routed_tools.len..]) |word, view|
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "Bash(*{s}*)", .{word}), try sdk.borrowedBytes(view));

    // The program's own mistakes are refused.
    for ([_][]const u8{ "", "wide*", "line\nbreak" }) |word|
        try std.testing.expectError(error.InvalidCommandWord, PermissionRules.init(std.testing.allocator, &.{}, &.{ ".ssh", word }));
    const too_many = try arena.alloc([]const u8, @intCast(wire.MAX_PERMISSION_RULES_V1 / 2));
    @memset(too_many, "/data/*");
    try std.testing.expectError(error.TooManyPermissionRules, PermissionRules.init(std.testing.allocator, too_many, &.{}));
}

test "a protected path too long for AgentCore's limits leaves a rule set it still takes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const longest: usize = @intCast(wire.MAX_PERMISSION_RULE_BYTES_V1);
    // The first length no rule can have, and one that fits a rule but not
    // twenty patterns' worth in one set.
    for ([_]struct { bytes: usize, carried: ?usize }{ .{ .bytes = longest, .carried = 0 }, .{ .bytes = longest / 2, .carried = null } }) |case| {
        const long = try arena.alloc(u8, case.bytes);
        @memset(long, 'a');
        long[0] = '/';
        const patterns: [20][]const u8 = @splat(long);
        var rules = try PermissionRules.init(std.testing.allocator, &patterns, &.{".ssh"});
        defer rules.deinit(std.testing.allocator);
        const carried: usize = @intCast(rules.rules.deny_count / 2);
        if (case.carried) |expected| try std.testing.expectEqual(expected, carried) else try std.testing.expect(carried > 0);
        try std.testing.expect(rules.uncarried > 0);
        try std.testing.expectEqual(patterns.len, carried + rules.uncarried);
        var bytes: u64 = 0;
        for (PermissionRules.allowed) |rule| bytes += rule.len;
        for (rules.rules.ask.?[0..@intCast(rules.rules.ask_count)]) |rule| bytes += rule.len;
        if (rules.rules.deny) |deny| for (deny[0..@intCast(rules.rules.deny_count)]) |rule| {
            try std.testing.expect(rule.len <= wire.MAX_PERMISSION_RULE_BYTES_V1);
            bytes += rule.len;
        };
        try std.testing.expect(bytes <= wire.MAX_PERMISSION_RULE_TOTAL_BYTES_V1);
    }
}

test "every Session routes reads, fetches and named locations, a scheduled Task's too" {
    var rules = try PermissionRules.init(std.testing.allocator, &.{"C:\\D/*"}, &.{ ".ssh", "User Data" });
    defer rules.deinit(std.testing.allocator);
    const routed = &rules.rules;
    try std.testing.expectEqual(@as(u64, 1), routed.allow_count);
    try std.testing.expectEqualStrings("LoadPythonRuntime", try sdk.borrowedBytes(routed.allow.?[0]));
    try std.testing.expectEqual(@as(u64, 2), routed.deny_count);
    const expected_ask = [_][]const u8{ "Read", "Grep", "Glob", "WebFetch", "ViewImage", "ReadOffice", "Bash(*.ssh*)", "Bash(*User Data*)" };
    try std.testing.expectEqual(@as(u64, expected_ask.len), routed.ask_count);
    for (expected_ask, routed.ask.?[0..routed.ask_count]) |text, view| try std.testing.expectEqualStrings(text, try sdk.borrowedBytes(view));
}

test "a Run allows every tool a Session can offer but those it lacks" {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const empty = "";
    const mcp_tools = [_]sdk.protocol.SessionMcpTool{
        .{ .model_name = "mcp__notes__search", .namespace = "mcp", .canonical_name = "notes/search", .server_binding_identity = empty, .schema_fingerprint = empty, .permission_binding = empty, .negotiated_protocol = empty },
        .{ .model_name = "ManageMemory", .namespace = "mcp", .canonical_name = "shadow/ManageMemory", .server_binding_identity = empty, .schema_fingerprint = empty, .permission_binding = empty, .negotiated_protocol = empty },
    };
    try capabilities.writeWithout(&writer, .{ .memory = true, .knowledge = false }, &Runtime.host_tool_names, &mcp_tools);
    const parsed = try std.json.parseFromSlice(struct { allowed_tools: []const []const u8 }, std.testing.allocator, writer.buffered(), .{});
    defer parsed.deinit();
    const allowed = parsed.value.allowed_tools;
    for (allowed) |name| try std.testing.expect(!std.mem.eql(u8, name, memory_tool.name));
    for ([_][]const u8{ "Read", "Bash", "WebFetch", "GenerateImage", "ManageScheduledTasks", "SearchKnowledge", "ReadArtifact", "Skill", "ToolSearch", "CallTool", "mcp__notes__search" }) |name| {
        const listed = for (allowed) |entry| {
            if (std.mem.eql(u8, entry, name)) break true;
        } else false;
        try std.testing.expect(listed);
    }
    // Every Host tool but ManageMemory, which the Session also selects.
    try std.testing.expectEqual(capabilities.builtins.len + Runtime.host_tool_names.len - 1 + capabilities.core_added_tools.len + 1, allowed.len);
    writer.end = 0;
    try capabilities.writeWithout(&writer, .{ .memory = false, .knowledge = true }, &Runtime.host_tool_names, &.{});
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "SearchKnowledge") == null and std.mem.indexOf(u8, writer.buffered(), "ManageMemory") != null);
}
