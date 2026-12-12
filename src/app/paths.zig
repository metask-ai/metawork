const std = @import("std");
const builtin = @import("builtin");
const native_sdk = @import("native_sdk");
const app_identity = @import("metawork_app_identity");

const path_capacity = 4096;

/// Where the platform keeps application data for a directory named `name`
/// (macOS `~/Library/Application Support/<name>`), resolved as `Paths.init`
/// resolves the data directory, without creating or opening anything. For a
/// startup step that decides about the data root before `init` creates it.
pub fn resolveDataDirectory(env_map: *std.process.Environ.Map, name: []const u8, buffer: []u8) ![]const u8 {
    return native_sdk.app_dirs.resolveOne(
        .{ .name = name },
        native_sdk.app_dirs.currentPlatform(),
        native_sdk.debug.envFromMap(env_map),
        .data,
        buffer,
    );
}

// Paths owns the backing storage for every returned slice. Keep this value at
// one stable address for its full lifetime and pass it only by pointer.
pub const Paths = struct {
    allocator: std.mem.Allocator = undefined,
    data_buffer: [path_capacity]u8 = undefined,
    automatic_workspace_buffer: [path_capacity]u8 = undefined,
    account_buffer: [path_capacity]u8 = undefined,
    workbench_buffer: [path_capacity]u8 = undefined,
    checkpoints_buffer: [path_capacity]u8 = undefined,
    attachments_buffer: [path_capacity]u8 = undefined,
    attachments_len: usize = 0,
    file_change_blobs_buffer: [path_capacity]u8 = undefined,
    skill_staging_buffer: [path_capacity]u8 = undefined,
    mcp_buffer: [path_capacity]u8 = undefined,
    data_len: usize = 0,
    automatic_workspace_len: ?usize = null,
    account_len: usize = 0,
    workbench_len: usize = 0,
    checkpoints_len: usize = 0,
    file_change_blobs_len: usize = 0,
    skill_staging_len: usize = 0,
    mcp_len: usize = 0,
    canonical_user_home: ?[:0]u8 = null,

    pub fn init(
        self: *Paths,
        io: std.Io,
        allocator: std.mem.Allocator,
        env_map: *std.process.Environ.Map,
        configured_user_home: ?[]const u8,
    ) !void {
        self.* = .{ .allocator = allocator };

        const resolved_directory = try native_sdk.app_dirs.resolveOne(
            .{ .name = dataDirectoryName(builtin.os.tag) },
            native_sdk.app_dirs.currentPlatform(),
            native_sdk.debug.envFromMap(env_map),
            .data,
            &self.data_buffer,
        );
        var root_buffer: [path_capacity]u8 = undefined;
        const resolved_data = if (app_identity.dataRootSubdirectory(builtin.os.tag)) |subdirectory|
            try native_sdk.app_dirs.join(
                native_sdk.app_dirs.currentPlatform(),
                &root_buffer,
                &.{ resolved_directory, subdirectory },
            )
        else
            resolved_directory;
        const data_dir = try std.Io.Dir.cwd().createDirPathOpen(
            io,
            resolved_data,
            .{
                .open_options = .{ .follow_symlinks = false },
                .permissions = directoryPermissions(),
            },
        );
        data_dir.close(io);
        const canonical_data = try std.Io.Dir.realPathFileAbsoluteAlloc(
            io,
            resolved_data,
            allocator,
        );
        defer allocator.free(canonical_data);
        if (canonical_data.len > self.data_buffer.len) return error.NameTooLong;
        @memcpy(self.data_buffer[0..canonical_data.len], canonical_data);
        self.data_len = canonical_data.len;

        const automatic_workspace = native_sdk.app_dirs.join(
            native_sdk.app_dirs.currentPlatform(),
            &self.automatic_workspace_buffer,
            &.{ self.dataDir(), automatic_workspace_directory },
        ) catch null;
        self.automatic_workspace_len = if (automatic_workspace) |value| value.len else null;

        self.account_len = (try native_sdk.app_dirs.join(
            native_sdk.app_dirs.currentPlatform(),
            &self.account_buffer,
            &.{ self.dataDir(), "account" },
        )).len;
        self.workbench_len = (try native_sdk.app_dirs.join(
            native_sdk.app_dirs.currentPlatform(),
            &self.workbench_buffer,
            &.{ self.dataDir(), "workbench" },
        )).len;
        self.checkpoints_len = (try native_sdk.app_dirs.join(
            native_sdk.app_dirs.currentPlatform(),
            &self.checkpoints_buffer,
            &.{ self.workbenchDir(), "checkpoints" },
        )).len;
        self.file_change_blobs_len = (try native_sdk.app_dirs.join(
            native_sdk.app_dirs.currentPlatform(),
            &self.file_change_blobs_buffer,
            &.{ self.workbenchDir(), "file-change-blobs" },
        )).len;
        self.attachments_len = (try native_sdk.app_dirs.join(native_sdk.app_dirs.currentPlatform(), &self.attachments_buffer, &.{ self.workbenchDir(), "attachments" })).len;
        self.skill_staging_len = (try native_sdk.app_dirs.join(
            native_sdk.app_dirs.currentPlatform(),
            &self.skill_staging_buffer,
            &.{ self.workbenchDir(), "skill-staging" },
        )).len;
        self.mcp_len = (try native_sdk.app_dirs.join(
            native_sdk.app_dirs.currentPlatform(),
            &self.mcp_buffer,
            &.{ self.dataDir(), "mcp" },
        )).len;

        self.canonical_user_home = if (configured_user_home) |home|
            resolveCanonicalDirectory(io, allocator, home)
        else
            resolveCanonicalUserHome(io, allocator, env_map);
    }

    pub fn deinit(self: *Paths) void {
        if (self.canonical_user_home) |home| self.allocator.free(home);
        self.canonical_user_home = null;
    }

    pub fn dataDir(self: *const Paths) []const u8 {
        return self.data_buffer[0..self.data_len];
    }

    pub fn automaticWorkspaceSystemRoot(self: *const Paths) ?[]const u8 {
        const len = self.automatic_workspace_len orelse return null;
        return self.automatic_workspace_buffer[0..len];
    }

    pub fn accountDir(self: *const Paths) []const u8 {
        return self.account_buffer[0..self.account_len];
    }

    pub fn workbenchDir(self: *const Paths) []const u8 {
        return self.workbench_buffer[0..self.workbench_len];
    }

    pub fn skillStagingDir(self: *const Paths) []const u8 {
        return self.skill_staging_buffer[0..self.skill_staging_len];
    }

    pub fn checkpointsDir(self: *const Paths) []const u8 {
        return self.checkpoints_buffer[0..self.checkpoints_len];
    }

    pub fn attachmentsDir(self: *const Paths) []const u8 {
        return self.attachments_buffer[0..self.attachments_len];
    }

    pub fn fileChangeBlobsDir(self: *const Paths) []const u8 {
        return self.file_change_blobs_buffer[0..self.file_change_blobs_len];
    }

    pub fn mcpDir(self: *const Paths) []const u8 {
        return self.mcp_buffer[0..self.mcp_len];
    }
};

pub fn dataDirectoryName(os_tag: @TypeOf(builtin.os.tag)) []const u8 {
    return app_identity.dataDirectoryName(os_tag);
}

/// The automatic Workspace system root's name inside the data directory.
pub const automatic_workspace_directory = "workspaces";

/// The directories inside the data directory that hold MetaWork's own state:
/// history, the user's settings, Composer drafts, credentials, MCP
/// configuration, AgentCore state, the built-in Office Skill, product
/// components, downloaded installers and fault records. The Agent denies built-in Write and Edit
/// into each of them, and into every file directly in the data directory.
/// The automatic Workspace system root
/// is not among them: Tasks write there. Product's own check covers the
/// whole data directory less that root, so a directory missing here is still
/// guarded wherever Product decides.
pub const protected_data_directories = [_][]const u8{ "account", "agentcore", "builtin-office", "components", "drafts", "faults", "logs", "mcp", "settings", "updates", "workbench" };

/// The directories inside the data directory a Task may not read without a
/// person: every protected one but the built-in Office Skill, whose
/// instructions and scripts the model reads by design. A Task's own
/// attachments, kept under `workbench`, stay readable to it (Product).
pub const sensitive_data_directories = blk: {
    var list: [protected_data_directories.len - 1][]const u8 = undefined;
    var index: usize = 0;
    for (protected_data_directories) |directory| {
        if (std.mem.eql(u8, directory, builtin_office_directory)) continue;
        list[index] = directory;
        index += 1;
    }
    break :blk list;
};

pub const builtin_office_directory = "builtin-office";

/// The Agent's deny patterns for `data_root`: `<data_root>/*` and
/// `<data_root>/<directory>/**` for each protected directory. Owned by the
/// caller, one allocation per pattern.
pub fn protectedWritePatterns(allocator: std.mem.Allocator, data_root: []const u8) std.mem.Allocator.Error![][]u8 {
    const patterns = try allocator.alloc([]u8, protected_data_directories.len + 1);
    var made: usize = 0;
    errdefer {
        for (patterns[0..made]) |pattern| allocator.free(pattern);
        allocator.free(patterns);
    }
    const root = std.mem.trimEnd(u8, data_root, "/\\");
    patterns[0] = try std.fmt.allocPrint(allocator, "{s}/*", .{root});
    made = 1;
    for (protected_data_directories) |directory| {
        patterns[made] = try std.fmt.allocPrint(allocator, "{s}/{s}/**", .{ root, directory });
        made += 1;
    }
    return patterns;
}

pub fn freeProtectedWritePatterns(allocator: std.mem.Allocator, patterns: [][]u8) void {
    for (patterns) |pattern| allocator.free(pattern);
    allocator.free(patterns);
}

fn resolveCanonicalUserHome(
    io: std.Io,
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
) ?[:0]u8 {
    const configured = switch (builtin.os.tag) {
        .windows => env_map.get("USERPROFILE"),
        else => env_map.get("HOME"),
    } orelse return null;
    return resolveCanonicalDirectory(io, allocator, configured);
}

fn resolveCanonicalDirectory(
    io: std.Io,
    allocator: std.mem.Allocator,
    configured: []const u8,
) ?[:0]u8 {
    if (configured.len == 0 or !std.fs.path.isAbsolute(configured) or
        !std.unicode.utf8ValidateSlice(configured))
        return null;
    const canonical = std.Io.Dir.realPathFileAbsoluteAlloc(
        io,
        configured,
        allocator,
    ) catch return null;
    const stat = std.Io.Dir.cwd().statFile(io, canonical, .{}) catch {
        allocator.free(canonical);
        return null;
    };
    if (stat.kind != .directory) {
        allocator.free(canonical);
        return null;
    }
    return canonical;
}

fn directoryPermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
}

test "every state directory Paths makes is protected; the automatic Workspace root is not" {
    for ([_][]const u8{ "account", "workbench", "mcp" }) |made| {
        var found = false;
        for (protected_data_directories) |directory| found = found or std.mem.eql(u8, directory, made);
        try std.testing.expect(found);
    }
    for (protected_data_directories) |directory|
        try std.testing.expect(!std.mem.eql(u8, directory, automatic_workspace_directory));
    const patterns = try protectedWritePatterns(std.testing.allocator, "C:\\Data\\");
    defer freeProtectedWritePatterns(std.testing.allocator, patterns);
    try std.testing.expectEqualStrings("C:\\Data/*", patterns[0]);
    try std.testing.expectEqualStrings("C:\\Data/account/**", patterns[1]);
    try std.testing.expectEqual(protected_data_directories.len + 1, patterns.len);
}

test "product and automation data roots are compile-time isolated" {
    try std.testing.expectEqualStrings(
        "com.metask.metawork.dev",
        app_identity.bundle_id,
    );
    for ([_]@TypeOf(builtin.os.tag){ .macos, .windows }) |os| try std.testing.expectEqualStrings(
        app_identity.dataDirectoryNameFor(app_identity.artifact_kind, os, app_identity.switched_to_release_identity),
        dataDirectoryName(os),
    );
    if (app_identity.artifact_kind == .automation) {
        try std.testing.expectEqualStrings("MetaWork Automation", dataDirectoryName(.macos));
        try std.testing.expectEqualStrings("MetaWork Automation", dataDirectoryName(.windows));
    } else {
        try std.testing.expectEqualStrings("MetaWork Dev", dataDirectoryName(.macos));
        try std.testing.expectEqualStrings("MetaWork", dataDirectoryName(.windows));
    }
}

test "canonical user home keeps its sentinel allocation through release" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try directory.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const home = resolveCanonicalDirectory(std.testing.io, std.testing.allocator, root) orelse return error.HomeUnavailable;
    defer std.testing.allocator.free(home);
    try std.testing.expectEqualStrings(root, home);
}
