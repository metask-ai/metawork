//! Narrow Application compatibility seam for app-instance coordination.
//!
//! Native SDK 0.9.2 has no single-instance or second-launch activation API.
//! This seam owns only the data-root lease, local transport, peer boundary,
//! and fixed pre-Runtime failure prompt. Application owns request semantics,
//! queuing, main-thread wake, and window effects.

const builtin = @import("builtin");
const std = @import("std");

const Platform = switch (builtin.os.tag) {
    .windows => @import("app_single_instance/windows.zig"),
    .macos => @import("app_single_instance/macos.zig"),
    else => struct {
        pub const Server = struct {
            pub fn init(
                _: std.mem.Allocator,
                _: []const u8,
                _: Handler,
            ) !@This() {
                return error.Unavailable;
            }
            pub fn stop(_: *@This()) void {}
            pub fn deinit(_: *@This()) void {}
        };
        pub fn forward(
            _: std.mem.Allocator,
            _: []const u8,
            _: []const u8,
            _: []u8,
            _: Deadline,
        ) !usize {
            return error.Unavailable;
        }
        pub fn reportFailure(_: Failure, _: bool) void {}
    },
};

pub const lock_file_name = ".metawork-instance.lock";
pub const max_transport_request_bytes: usize = 64 * 1024;
pub const max_transport_response_bytes: usize = 256;

pub const ForwardError = std.mem.Allocator.Error || error{
    InvalidFrame,
    EndpointUnavailable,
    TransferFailed,
    ResponseTimeout,
    SecurityUnavailable,
    EndpointNameTooLong,
    NoSpaceLeft,
    InvalidUtf8,
    Unavailable,
};

pub const Failure = enum {
    startup_failed,
    legacy,
    development_occupied,
    after_exit_timeout,
    interaction_required,
    invalid_target,
    incompatible,
    primary_unresponsive,
    rejected,
    data_move_failed,
};

pub const failure_messages = struct {
    pub const startup_failed =
        "MetaWork could not start. Try again. If the problem continues, check the application log.";
    pub const incompatible =
        "Another MetaWork version is already running. Quit it before opening this version.";
    pub const primary_unresponsive =
        "MetaWork is already running but could not be activated. Return to the running app or quit it and try again.";
    pub const rejected =
        "MetaWork is already running and rejected this launch request.";
};

pub fn failureMessage(failure: Failure, chinese: bool) [:0]const u8 {
    if (chinese) return switch (failure) {
        .invalid_target => "只能切换到已安装的 MetaWork。请先退出正在运行的版本，再打开此版本。",
        .interaction_required => "切换版本需要在主窗口中确认。",
        .legacy => "另一个较旧版本的 MetaWork 正在运行。请先从托盘退出它，再打开这个版本。",
        .after_exit_timeout => "旧版本还没有退出。请退出旧版本，再打开 MetaWork。",
        .development_occupied => "请先退出正在运行的 MetaWork，再启动开发版。",
        .startup_failed => "MetaWork 启动失败。请重试，或查看应用日志。",
        .primary_unresponsive => "正在运行的 MetaWork 没有响应。请返回该窗口，或退出后重试。",
        .rejected => "正在运行的 MetaWork 拒绝了此次启动。请先退出该版本，再重试。",
        .incompatible => "正在运行的 MetaWork 协议不兼容。请先退出该版本。",
        .data_move_failed => "MetaWork 没能把旧版本的数据移到新位置，数据仍在原处。请确认 ~/Library/Application Support 下的 MetaWork 文件夹可以访问，然后重新打开 MetaWork。",
    };
    return switch (failure) {
        .invalid_target => "Only an installed MetaWork can be a switch target. Quit the running app before opening this build.",
        .interaction_required => "Switching versions requires confirmation in the main window.",
        .legacy => "An older version of MetaWork is running. Quit it from the tray before opening this version.",
        .after_exit_timeout => "The previous version has not exited. Quit it before opening MetaWork again.",
        .development_occupied => "Quit the running MetaWork before starting the development build.",
        .startup_failed => failure_messages.startup_failed,
        .incompatible => failure_messages.incompatible,
        .primary_unresponsive => failure_messages.primary_unresponsive,
        .rejected => failure_messages.rejected,
        .data_move_failed => "MetaWork could not move the earlier version's data to its new location; the data is where it was. Check that the MetaWork folder in ~/Library/Application Support can be opened, then open MetaWork again.",
    };
}

pub const Deadline = struct {
    io: std.Io,
    end: std.Io.Clock.Timestamp,

    pub fn init(io: std.Io) Deadline {
        return .{ .io = io, .end = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(3000) }) };
    }
    pub fn remaining(self: Deadline) u32 {
        return @intCast(std.math.clamp(self.end.durationFromNow(self.io).raw.toMilliseconds(), 0, 3000));
    }
};

pub const Handler = struct {
    state: *anyopaque,
    handle_fn: *const fn (*anyopaque, []const u8, []u8) usize,

    pub fn handle(self: Handler, request: []const u8, response: []u8) usize {
        return self.handle_fn(self.state, request, response);
    }
};

pub const LeaseResult = union(enum) {
    acquired: Lease,
    occupied,
};

pub const Lease = struct {
    io: std.Io,
    dir: std.Io.Dir,
    file: std.Io.File,

    pub fn deinit(self: *Lease) void {
        self.file.close(self.io);
        self.dir.close(self.io);
        self.* = undefined;
    }
};

pub fn tryAcquireLease(io: std.Io, canonical_data_root: []const u8) !LeaseResult {
    if (!std.fs.path.isAbsolute(canonical_data_root)) return error.InvalidDataRoot;
    const dir = std.Io.Dir.openDirAbsolute(io, canonical_data_root, .{
        .follow_symlinks = false,
    }) catch return error.DataRootUnavailable;
    errdefer dir.close(io);
    const file = openOrCreateLock(io, dir) catch |err| switch (err) {
        error.WouldBlock => return .occupied,
        else => return error.LeaseUnavailable,
    };
    return .{ .acquired = .{ .io = io, .dir = dir, .file = file } };
}

pub const Server = Platform.Server;
pub const platform = Platform;

pub fn forward(
    allocator: std.mem.Allocator,
    canonical_data_root: []const u8,
    request: []const u8,
    response: []u8,
    deadline: Deadline,
) ForwardError!usize {
    if (request.len == 0 or request.len > max_transport_request_bytes or
        response.len < max_transport_response_bytes)
        return error.InvalidFrame;
    return Platform.forward(
        allocator,
        canonical_data_root,
        request,
        response[0..max_transport_response_bytes],
        deadline,
    );
}

pub fn reportFailure(failure: Failure, chinese: bool) void {
    Platform.reportFailure(failure, chinese);
}

fn openOrCreateLock(io: std.Io, dir: std.Io.Dir) !std.Io.File {
    const existing = dir.openFile(io, lock_file_name, .{
        .mode = .read_write,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |file| return file;
    return dir.createFile(io, lock_file_name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = privateFilePermissions(),
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return dir.openFile(io, lock_file_name, .{
            .mode = .read_write,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }),
        else => return err,
    };
}

fn privateFilePermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
}

test "fixed failure categories distinguish startup from an existing primary" {
    try std.testing.expectEqualStrings(
        failure_messages.startup_failed,
        failureMessage(.startup_failed, false),
    );
    try std.testing.expectEqualStrings(
        failure_messages.primary_unresponsive,
        failureMessage(.primary_unresponsive, false),
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        failureMessage(.startup_failed, false),
        "already running",
    ) == null);
}

test "data-root lease rejects a second writer and recovers after close" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var first = switch (try tryAcquireLease(std.testing.io, root)) {
        .acquired => |lease| lease,
        .occupied => return error.UnexpectedOccupiedLease,
    };
    try std.testing.expect((try tryAcquireLease(std.testing.io, root)) == .occupied);
    first.deinit();
    var second = switch (try tryAcquireLease(std.testing.io, root)) {
        .acquired => |lease| lease,
        .occupied => return error.UnexpectedOccupiedLease,
    };
    second.deinit();
}

test "selected platform transport surface is semantically complete" {
    std.testing.refAllDecls(Platform);
}

fn echoRequest(_: *anyopaque, request: []const u8, response: []u8) usize {
    if (response.len < request.len) return 0;
    @memcpy(response[0..request.len], request);
    return request.len;
}

test "local transport forwards one bounded frame to the primary" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var marker: u8 = 0;
    var server = try Server.init(std.testing.allocator, root, .{
        .state = &marker,
        .handle_fn = echoRequest,
    });
    defer server.deinit();
    var response: [max_transport_response_bytes]u8 = undefined;
    const request = "activation-frame";
    const response_len = try forward(
        std.testing.allocator,
        root,
        request,
        &response,
        .init(std.testing.io),
    );
    try std.testing.expectEqualStrings(request, response[0..response_len]);
}

test "Windows listener stop always wakes an idle synchronous accept" {
    if (builtin.os.tag != .windows) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var marker: u8 = 0;
    for (0..64) |_| {
        var server = try Server.init(std.testing.allocator, root, .{
            .state = &marker,
            .handle_fn = echoRequest,
        });
        server.deinit();
    }
}
