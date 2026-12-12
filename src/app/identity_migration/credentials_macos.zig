//! Reading the retired identity's keychain entries on macOS through the
//! helper the release bundle carries as `Contents/MacOS/dev`, signed with the
//! retired identity's Bundle ID (keychain_helper/). The keychain lets the
//! code its entries were created by read them without asking the user; the
//! release identity would have to ask, once per entry. This is the calling
//! side; the protocol both sides speak is helper_protocol.zig.
//!
//! Without a helper, or when it refuses, the values stay where they are and
//! the owner is left for the user (credentials.ReadError.NeedsUser): the
//! migration never reads them itself, which would ask the user mid-startup.
//! A helper that fails to start, answers what this side cannot read, or does
//! not answer within `response_timeout_ms` is ended, and the next launch
//! tries again (credentials.ReadError.StoreFailed).
const std = @import("std");
const builtin = @import("builtin");
const native_sdk = @import("native_sdk");
const process_spawn = @import("app_process_spawn");
const credentials = @import("credentials.zig");
const protocol = @import("helper_protocol.zig");
const legacy = @import("legacy.zig");

pub const helper_name = protocol.helper_name;
pub const max_line_bytes = protocol.max_line_bytes;

comptime {
    std.debug.assert(protocol.max_secret_bytes == native_sdk.platform.max_credential_secret_bytes);
}

/// Only the retired services, and only the account names their owners make.
pub fn allowed(key: credentials.Key) bool {
    return protocol.allowed(key.service, key.account);
}

/// One request line out, one response line back.
pub const Transport = struct {
    context: *anyopaque,
    exchange_fn: *const fn (*anyopaque, []const u8) anyerror![]const u8,
};

pub const HelperReader = struct {
    allocator: std.mem.Allocator,
    /// Null when the bundle carries no helper.
    transport: ?Transport,

    pub fn reader(self: *HelperReader) credentials.LegacyReader {
        return .{ .context = self, .read_fn = read };
    }

    fn read(context: *anyopaque, key: credentials.Key, buffer: []u8) credentials.ReadError!?[]const u8 {
        const self: *HelperReader = @ptrCast(@alignCast(context));
        const transport = self.transport orelse return error.NeedsUser;
        if (!allowed(key)) return error.NeedsUser;
        const request = protocol.encodeRequest(self.allocator, key.service, key.account) catch return error.StoreFailed;
        defer self.allocator.free(request);
        const line = transport.exchange_fn(transport.context, request) catch return error.StoreFailed;
        return protocol.decodeResponse(self.allocator, line, buffer) catch |err| switch (err) {
            // Only an answer that it will not read leaves the value to the user.
            error.Refused => error.NeedsUser,
            else => error.StoreFailed,
        };
    }
};

pub const response_timeout_ms: i64 = 5000;

/// The helper as a child process, started on first use and ended by
/// `deinit`, or as soon as it fails or stops answering: startup runs on the
/// main thread and never waits on it longer than `timeout_ms` per entry.
pub const ProcessTransport = struct {
    io: std.Io,
    path: []const u8,
    timeout_ms: i64 = response_timeout_ms,
    child: ?std.process.Child = null,
    failed: bool = false,
    line: [max_line_bytes + 1]u8 = undefined,

    pub fn transport(self: *ProcessTransport) Transport {
        return .{ .context = self, .exchange_fn = exchange };
    }

    pub fn deinit(self: *ProcessTransport) void {
        if (self.child) |*child| {
            if (child.stdin) |stdin| {
                stdin.close(self.io);
                child.stdin = null;
            }
            child.kill(self.io);
        }
        self.child = null;
        // Responses carry the old values.
        std.crypto.secureZero(u8, &self.line);
    }

    fn exchange(context: *anyopaque, request: []const u8) anyerror![]const u8 {
        const self: *ProcessTransport = @ptrCast(@alignCast(context));
        if (self.failed) return error.HelperUnavailable;
        errdefer {
            self.failed = true;
            self.deinit();
        }
        if (self.child == null) self.child = try process_spawn.spawn(self.io, .{
            .argv = &.{self.path},
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .create_no_window = true,
        });
        try self.child.?.stdin.?.writeStreamingAll(self.io, request);
        return self.readLine();
    }

    /// One response line, within the timeout.
    fn readLine(self: *ProcessTransport) ![]const u8 {
        // The helper exists only in the macOS bundle.
        if (builtin.os.tag == .windows) return error.Unsupported;
        const fd = self.child.?.stdout.?.handle;
        const started = std.Io.Clock.Timestamp.now(self.io, .awake).raw.nanoseconds;
        var length: usize = 0;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.line[0..length], '\n')) |end| return self.line[0..end];
            if (length == self.line.len) return error.ResponseTooLong;
            const elapsed_ns = std.Io.Clock.Timestamp.now(self.io, .awake).raw.nanoseconds - started;
            const left_ms = self.timeout_ms - @as(i64, @intCast(@divTrunc(elapsed_ns, std.time.ns_per_ms)));
            if (left_ms <= 0) return error.Timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, @intCast(left_ms)) == 0) return error.Timeout;
            const count = try std.posix.read(fd, self.line[length..]);
            if (count == 0) return error.EndOfStream;
            length += count;
        }
    }
};

/// The helper beside the running executable, if the bundle carries one.
pub fn helperPath(io: std.Io, buffer: []u8) ?[]const u8 {
    var executable: [std.fs.max_path_bytes]u8 = undefined;
    const length = std.process.executablePath(io, &executable) catch return null;
    const directory = std.fs.path.dirname(executable[0..length]) orelse return null;
    const path = std.fmt.bufPrint(buffer, "{s}/{s}", .{ directory, helper_name }) catch return null;
    std.Io.Dir.cwd().access(io, path, .{}) catch return null;
    return path;
}

const testing = std.testing;

test "identity migration helper reader leaves a value for the user only without a helper or on refusal" {
    var missing: HelperReader = .{ .allocator = testing.allocator, .transport = null };
    var buffer: [64]u8 = undefined;
    const key: credentials.Key = .{ .service = legacy.account_credential_service, .account = "metask-refresh-token" };
    try testing.expectError(error.NeedsUser, missing.reader().read_fn(&missing, key, &buffer));

    const Refusing = struct {
        fn exchange(_: *anyopaque, _: []const u8) anyerror![]const u8 {
            return "{\"version\":1,\"status\":\"refused\"}";
        }
    };
    var refusing_context: u8 = 0;
    var refusing: HelperReader = .{ .allocator = testing.allocator, .transport = .{ .context = &refusing_context, .exchange_fn = Refusing.exchange } };
    try testing.expectError(error.NeedsUser, refusing.reader().read_fn(&refusing, key, &buffer));
    // A name the helper would refuse is never sent.
    try testing.expectError(error.NeedsUser, refusing.reader().read_fn(&refusing, .{ .service = legacy.mcp_credential_service, .account = "files/token" }, &buffer));
}

test "identity migration helper reader leaves a failed or unreadable answer to the next launch" {
    var buffer: [64]u8 = undefined;
    const key: credentials.Key = .{ .service = legacy.account_credential_service, .account = "metask-refresh-token" };
    const Failing = struct {
        fn exchange(_: *anyopaque, _: []const u8) anyerror![]const u8 {
            return error.BrokenPipe;
        }
        fn garbled(_: *anyopaque, _: []const u8) anyerror![]const u8 {
            return "{\"version\":1,\"status\":\"found\"}";
        }
    };
    var context: u8 = 0;
    var failing: HelperReader = .{ .allocator = testing.allocator, .transport = .{ .context = &context, .exchange_fn = Failing.exchange } };
    try testing.expectError(error.StoreFailed, failing.reader().read_fn(&failing, key, &buffer));
    var garbled: HelperReader = .{ .allocator = testing.allocator, .transport = .{ .context = &context, .exchange_fn = Failing.garbled } };
    try testing.expectError(error.StoreFailed, garbled.reader().read_fn(&garbled, key, &buffer));
}

test "identity migration helper that stops answering is ended within the timeout" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // A shell reads the request as a command and writes nothing back.
    var process: ProcessTransport = .{ .io = testing.io, .path = "/bin/sh", .timeout_ms = 200 };
    defer process.deinit();
    var helper: HelperReader = .{ .allocator = testing.allocator, .transport = process.transport() };
    var buffer: [64]u8 = undefined;
    const key: credentials.Key = .{ .service = legacy.account_credential_service, .account = "metask-refresh-token" };
    const started = std.Io.Clock.Timestamp.now(testing.io, .awake).raw.nanoseconds;
    try testing.expectError(error.StoreFailed, helper.reader().read_fn(&helper, key, &buffer));
    const elapsed_ms = @divTrunc(std.Io.Clock.Timestamp.now(testing.io, .awake).raw.nanoseconds - started, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 5000);
    try testing.expect(process.child == null);
    // Later entries fail at once instead of waiting again.
    try testing.expectError(error.StoreFailed, helper.reader().read_fn(&helper, key, &buffer));
}
