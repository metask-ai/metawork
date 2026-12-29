//! The places on this computer whose reading MetaWork leaves to a person:
//! credentials, private keys and other people's data. Product owns the table;
//! Application resolves each entry against the user's own directories once at
//! startup (`resolve`), and the decision compares the paths the Agent
//! established for a request with the resolved roots.
//!
//! A read is sensitive when its target is one of these places or inside one,
//! and a search is also sensitive when its root contains one. The words a
//! command must spell for MetaWork to see it naming a place (`command_words`)
//! are literal: they route a command to MetaWork, they do not guard anything.

const std = @import("std");
const builtin = @import("builtin");

/// One kind of place. The id is the contract the card and the settings page
/// name places by; its order is the order they list them in.
pub const Id = enum {
    ssh,
    gnupg,
    aws,
    azure,
    gcloud,
    kube,
    docker,
    gh,
    git_credentials,
    netrc,
    package_tokens,
    /// No place is one of these any more. The id stays because grants
    /// remembered while `.claude` and `.codex` were places name it, and
    /// history is read strictly (`PermissionGrant.Place`).
    ai_tools,
    browser_profiles,
    os_credentials,
    metawork_data,
};

/// The directory an entry is taken from.
pub const Base = enum {
    /// The user's home.
    home,
    /// Windows `%APPDATA%` (Roaming).
    roaming_app_data,
    /// Windows `%LOCALAPPDATA%`.
    local_app_data,
    /// macOS `~/Library`.
    library,
};

pub const Platform = enum { windows, macos };

pub const Location = struct {
    id: Id,
    base: Base,
    /// `/`-separated, under `base`.
    relative: []const u8,
    windows: bool = true,
    macos: bool = true,

    pub fn on(self: Location, platform: Platform) bool {
        return switch (platform) {
            .windows => self.windows,
            .macos => self.macos,
        };
    }
};

/// The first version of the table, after Claude desktop's protected
/// locations, less `.claude` and `.codex`: they are other AI tools' own data,
/// not MetaWork's to guard. MetaWork's own data is not listed here:
/// Application knows which of its directories hold state (`metawork_data`).
pub const locations = [_]Location{
    .{ .id = .ssh, .base = .home, .relative = ".ssh" },
    .{ .id = .gnupg, .base = .home, .relative = ".gnupg" },
    .{ .id = .aws, .base = .home, .relative = ".aws" },
    .{ .id = .azure, .base = .home, .relative = ".azure" },
    .{ .id = .gcloud, .base = .roaming_app_data, .relative = "gcloud", .macos = false },
    .{ .id = .gcloud, .base = .home, .relative = ".config/gcloud", .windows = false },
    .{ .id = .kube, .base = .home, .relative = ".kube" },
    .{ .id = .docker, .base = .home, .relative = ".docker" },
    .{ .id = .gh, .base = .roaming_app_data, .relative = "GitHub CLI", .macos = false },
    .{ .id = .gh, .base = .home, .relative = ".config/gh", .windows = false },
    .{ .id = .git_credentials, .base = .home, .relative = ".git-credentials" },
    .{ .id = .netrc, .base = .home, .relative = "_netrc", .macos = false },
    .{ .id = .netrc, .base = .home, .relative = ".netrc" },
    .{ .id = .package_tokens, .base = .home, .relative = ".npmrc" },
    .{ .id = .package_tokens, .base = .home, .relative = ".pypirc" },
    .{ .id = .browser_profiles, .base = .local_app_data, .relative = "Google/Chrome/User Data", .macos = false },
    .{ .id = .browser_profiles, .base = .local_app_data, .relative = "Microsoft/Edge/User Data", .macos = false },
    .{ .id = .browser_profiles, .base = .local_app_data, .relative = "BraveSoftware/Brave-Browser/User Data", .macos = false },
    .{ .id = .browser_profiles, .base = .roaming_app_data, .relative = "Mozilla/Firefox/Profiles", .macos = false },
    .{ .id = .browser_profiles, .base = .library, .relative = "Application Support/Google/Chrome", .windows = false },
    .{ .id = .browser_profiles, .base = .library, .relative = "Application Support/Microsoft Edge", .windows = false },
    .{ .id = .browser_profiles, .base = .library, .relative = "Application Support/BraveSoftware", .windows = false },
    .{ .id = .browser_profiles, .base = .library, .relative = "Application Support/Firefox/Profiles", .windows = false },
    .{ .id = .browser_profiles, .base = .library, .relative = "Safari", .windows = false },
    .{ .id = .browser_profiles, .base = .library, .relative = "Cookies", .windows = false },
    .{ .id = .os_credentials, .base = .roaming_app_data, .relative = "Microsoft/Credentials", .macos = false },
    .{ .id = .os_credentials, .base = .local_app_data, .relative = "Microsoft/Credentials", .macos = false },
    .{ .id = .os_credentials, .base = .roaming_app_data, .relative = "Microsoft/Vault", .macos = false },
    .{ .id = .os_credentials, .base = .local_app_data, .relative = "Microsoft/Vault", .macos = false },
    .{ .id = .os_credentials, .base = .roaming_app_data, .relative = "Microsoft/Protect", .macos = false },
    .{ .id = .os_credentials, .base = .library, .relative = "Keychains", .windows = false },
};

pub const CommandWord = struct {
    id: Id,
    word: []const u8,
    windows: bool = true,
    macos: bool = true,
};

/// Literal text a command contains when it names a place. Short words that
/// other text often contains are written with a separator (`/.aws`, not
/// `.aws`, which `docs.aws.amazon.com` contains; `/.docker/`, not `.docker`,
/// which `.dockerignore` contains). The match is case-sensitive, like the
/// AgentCore rule it becomes, and misses every other spelling.
pub const command_words = [_]CommandWord{
    .{ .id = .ssh, .word = ".ssh" },
    .{ .id = .gnupg, .word = ".gnupg" },
    .{ .id = .aws, .word = "/.aws" },
    .{ .id = .aws, .word = "\\.aws", .macos = false },
    .{ .id = .azure, .word = "/.azure" },
    .{ .id = .azure, .word = "\\.azure", .macos = false },
    .{ .id = .gcloud, .word = ".config/gcloud" },
    .{ .id = .gcloud, .word = "\\gcloud", .macos = false },
    .{ .id = .kube, .word = "/.kube" },
    .{ .id = .kube, .word = "\\.kube", .macos = false },
    .{ .id = .docker, .word = "/.docker/" },
    .{ .id = .docker, .word = "\\.docker\\", .macos = false },
    .{ .id = .gh, .word = ".config/gh" },
    .{ .id = .gh, .word = "GitHub CLI", .macos = false },
    .{ .id = .git_credentials, .word = ".git-credentials" },
    .{ .id = .netrc, .word = ".netrc" },
    .{ .id = .netrc, .word = "_netrc", .macos = false },
    .{ .id = .package_tokens, .word = ".npmrc" },
    .{ .id = .package_tokens, .word = ".pypirc" },
    .{ .id = .browser_profiles, .word = "User Data", .macos = false },
    .{ .id = .browser_profiles, .word = "Firefox/Profiles" },
    .{ .id = .browser_profiles, .word = "Firefox\\Profiles", .macos = false },
    .{ .id = .browser_profiles, .word = "Google/Chrome", .windows = false },
    .{ .id = .browser_profiles, .word = "Microsoft Edge", .windows = false },
    .{ .id = .browser_profiles, .word = "BraveSoftware", .windows = false },
    .{ .id = .browser_profiles, .word = "Library/Safari", .windows = false },
    .{ .id = .browser_profiles, .word = "Library/Cookies", .windows = false },
    .{ .id = .os_credentials, .word = "Microsoft\\Credentials", .macos = false },
    .{ .id = .os_credentials, .word = "Microsoft/Credentials", .macos = false },
    .{ .id = .os_credentials, .word = "Microsoft\\Vault", .macos = false },
    .{ .id = .os_credentials, .word = "Microsoft/Vault", .macos = false },
    .{ .id = .os_credentials, .word = "Microsoft\\Protect", .macos = false },
    .{ .id = .os_credentials, .word = "Microsoft/Protect", .macos = false },
    .{ .id = .os_credentials, .word = "Library/Keychains", .windows = false },
    // The history's file name only. The directories around it also hold the
    // Office Python, automatic Workspaces and this Task's attachments, which
    // ordinary commands spell. Application's test holds its file names to it.
    .{ .id = .metawork_data, .word = "workbench-history" },
};

pub fn currentPlatform() ?Platform {
    return switch (builtin.os.tag) {
        .windows => .windows,
        .macos => .macos,
        else => null,
    };
}

fn commandWordOn(word: CommandWord, platform: Platform) bool {
    return switch (platform) {
        .windows => word.windows,
        .macos => word.macos,
    };
}

/// The words for one platform, in table order.
pub fn commandWords(comptime platform: Platform) []const []const u8 {
    const words = comptime blk: {
        var count: usize = 0;
        for (command_words) |word| {
            if (commandWordOn(word, platform)) count += 1;
        }
        var list: [count][]const u8 = undefined;
        var index: usize = 0;
        for (command_words) |word| {
            if (!commandWordOn(word, platform)) continue;
            list[index] = word.word;
            index += 1;
        }
        break :blk list;
    };
    return &words;
}

/// Whether only a person decides a command that names this place, and the
/// reviewer never does: the system's credential stores and MetaWork's own
/// data. A command names the others in ordinary use, as `ssh -i` does.
pub fn personOnly(id: Id) bool {
    return switch (id) {
        .os_credentials, .metawork_data => true,
        .ssh, .gnupg, .aws, .azure, .gcloud, .kube, .docker, .gh, .git_credentials, .netrc, .package_tokens, .ai_tools, .browser_profiles => false,
    };
}

/// The place a command names, if its text contains one of the platform's
/// words. AgentCore asked because of the same words, matched the same way.
/// Of several, one only a person decides comes first: naming another as well
/// does not take the command to the reviewer.
pub fn commandPlace(platform: Platform, command: []const u8) ?Id {
    var first: ?Id = null;
    for (command_words) |word| {
        if (!commandWordOn(word, platform)) continue;
        if (std.mem.indexOf(u8, command, word.word) == null) continue;
        if (personOnly(word.id)) return word.id;
        if (first == null) first = word.id;
    }
    return first;
}

/// One resolved place: a comparison key (see `decision.pathKey`) of the
/// path as spelled under its base, or of the OS's final name for it.
pub const Root = struct {
    id: Id,
    key: []const u8,
};

/// What the decision compares paths with. Keys are `decision.pathKey` keys.
pub const Roots = struct {
    roots: []const Root = &.{},
    /// The shared sessions directory by each of its names, read by the same
    /// rule as MetaWork's own data. Empty where there is none.
    shared_sessions: []const []const u8 = &.{},
    /// Inside the roots but read by design: the attachments of the Task that
    /// asks (`<attachments>/<task id>`). Null when there are none to read.
    exception: ?[]const u8 = null,
    /// The user's home, which `~` stands for in a path. Null when unknown.
    home: ?[]const u8 = null,
};

fn under(key: []const u8, root: []const u8) bool {
    if (root.len == 0 or !std.mem.startsWith(u8, key, root)) return false;
    if (key.len == root.len) return true;
    return root[root.len - 1] == '/' or key[root.len] == '/';
}

/// The place `key` is or lies in.
pub fn place(roots: Roots, key: []const u8) ?Id {
    if (roots.exception) |exception| if (under(key, exception)) return null;
    for (roots.roots) |root| if (under(key, root.key)) return root.id;
    for (roots.shared_sessions) |root| if (under(key, root)) return .metawork_data;
    return null;
}

/// Whether the file the OS names `path` is one of `roots` or in one, for a
/// tool that then refuses it. A name that cannot be compared counts as in one.
pub fn holds(roots: []const Root, path: []const u8) bool {
    var buffer: [4096]u8 = undefined;
    const key = @import("decision.zig").pathKey(&buffer, path, null, .{}) orelse return true;
    return place(.{ .roots = roots }, key) != null;
}

/// The same for one `directory`, by its path. One that cannot be compared with
/// holds nothing, as where a tool asks a person.
pub fn holdsIn(directory: []const u8, path: []const u8) bool {
    var buffer: [4096]u8 = undefined;
    const key = @import("decision.zig").pathKey(&buffer, directory, null, .{}) orelse return false;
    return holds(&.{.{ .id = .metawork_data, .key = key }}, path);
}

/// The place a search rooted at `key` would reach: one it lies in, or one
/// inside it.
pub fn reachedBySearch(roots: Roots, key: []const u8) ?Id {
    if (place(roots, key)) |id| return id;
    for (roots.roots) |root| if (under(root.key, key)) return root.id;
    for (roots.shared_sessions) |root| if (under(root, key)) return .metawork_data;
    return null;
}

const testing = std.testing;

test "a key names a place when it is the place or inside it, never a sibling" {
    const roots = [_]Root{
        .{ .id = .ssh, .key = "c:/users/me/.ssh" },
        .{ .id = .metawork_data, .key = "c:/data/workbench" },
    };
    const set: Roots = .{ .roots = &roots, .exception = "c:/data/workbench/attachments/7" };
    try testing.expectEqual(Id.ssh, place(set, "c:/users/me/.ssh").?);
    try testing.expectEqual(Id.ssh, place(set, "c:/users/me/.ssh/id_rsa").?);
    try testing.expect(place(set, "c:/users/me/.sshd/x") == null);
    try testing.expect(place(set, "c:/users/me/docs/x") == null);
    // This Task's attachments are read by design; another Task's are not.
    try testing.expect(place(set, "c:/data/workbench/attachments/7/a.png") == null);
    try testing.expectEqual(Id.metawork_data, place(set, "c:/data/workbench/attachments/8/a.png").?);
    try testing.expectEqual(Id.metawork_data, place(set, "c:/data/workbench/history.sqlite").?);
}

test "a search reaches the places inside its root" {
    const roots = [_]Root{.{ .id = .ssh, .key = "c:/users/me/.ssh" }};
    const set: Roots = .{ .roots = &roots };
    try testing.expectEqual(Id.ssh, reachedBySearch(set, "c:/users/me").?);
    try testing.expectEqual(Id.ssh, reachedBySearch(set, "c:/").?);
    try testing.expectEqual(Id.ssh, reachedBySearch(set, "c:/users/me/.ssh/sub").?);
    try testing.expect(reachedBySearch(set, "c:/users/me/projects") == null);
    try testing.expect(reachedBySearch(set, "c:/users/m") == null);
}

test "the shared sessions directory is read by the rule of MetaWork's data, by either name" {
    const roots = [_]Root{.{ .id = .metawork_data, .key = "c:/data/workbench" }};
    const set: Roots = .{
        .roots = &roots,
        .shared_sessions = &.{ "c:/users/me/.metask/sessions", "d:/kept/sessions" },
        .exception = "c:/data/workbench/attachments/7",
    };
    for ([_][]const u8{ "c:/users/me/.metask/sessions", "c:/users/me/.metask/sessions/projects/0/1/transcript.jsonl", "d:/kept/sessions/projects" }) |key| {
        try testing.expectEqual(Id.metawork_data, place(set, key).?);
        try testing.expectEqual(Id.metawork_data, reachedBySearch(set, key).?);
        // Without the directory these are paths like any other.
        try testing.expect(place(.{ .roots = &roots }, key) == null);
        try testing.expect(reachedBySearch(.{ .roots = &roots }, key) == null);
    }
    for ([_][]const u8{ "c:/users/me", "c:/users/me/.metask", "d:/", "d:/kept" }) |key| {
        try testing.expect(place(set, key) == null);
        try testing.expectEqual(Id.metawork_data, reachedBySearch(set, key).?);
    }
    for ([_][]const u8{ "c:/users/me/.metask/sessions-old/x", "c:/users/me/.metask/skills", "d:/kept/x" }) |key| {
        try testing.expect(place(set, key) == null);
        try testing.expect(reachedBySearch(set, key) == null);
    }
}

test "commands name a place only by the literal words of their platform" {
    try testing.expectEqual(Id.ssh, commandPlace(.windows, "cat ~/.ssh/id_rsa").?);
    try testing.expectEqual(Id.aws, commandPlace(.windows, "type C:\\Users\\me\\.aws\\credentials").?);
    try testing.expect(commandPlace(.windows, "curl https://docs.aws.amazon.com/") == null);
    try testing.expect(commandPlace(.windows, "cat .dockerignore") == null);
    try testing.expect(commandPlace(.windows, "cat ~/.SSH/id_rsa") == null);
    try testing.expectEqual(Id.browser_profiles, commandPlace(.macos, "ls ~/Library/Safari").?);
    try testing.expect(commandPlace(.macos, "ls 'User Data'") == null);
    // Of several places, the one only a person decides.
    try testing.expectEqual(Id.metawork_data, commandPlace(.windows, "cat ~/.ssh/config workbench-history.sqlite").?);
    try testing.expectEqual(Id.os_credentials, commandPlace(.windows, "ls ~/.ssh ~/AppData/Local/Microsoft/Credentials").?);
    try testing.expectEqual(Id.ssh, commandPlace(.windows, "cp ~/.npmrc ~/.ssh/").?);
    const windows = commandWords(.windows);
    try testing.expectEqualStrings(".ssh", windows[0]);
    for (windows) |word| try testing.expect(std.mem.indexOfAny(u8, word, "()*") == null);
    for (commandWords(.macos)) |word| try testing.expect(std.mem.indexOfScalar(u8, word, '\\') == null);
}

test "other AI tools' folders are not places" {
    for (locations) |location| try testing.expect(location.id != .ai_tools);
    for ([_]Platform{ .windows, .macos }) |platform| for ([_][]const u8{
        "ls ~/.claude",
        "cat ~/.codex/config.toml",
        "type C:\\Users\\me\\.claude\\settings.json",
        "git -C /w/project/.claude/worktrees/x status",
    }) |command| try testing.expect(commandPlace(platform, command) == null);
}

test "every place has entries on every platform MetaWork ships" {
    for (std.enums.values(Id)) |id| {
        // Only read from history.
        if (id == .ai_tools) continue;
        for ([_]Platform{ .windows, .macos }) |platform| {
            var found = false;
            for (locations) |location| found = found or (location.id == id and location.on(platform));
            // MetaWork's own directories are Application's to list.
            try testing.expect(found or id == .metawork_data);
            var named = false;
            for (command_words) |word| named = named or (word.id == id and commandWordOn(word, platform));
            try testing.expect(named);
        }
    }
}
