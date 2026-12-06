const std = @import("std");
const engine = @import("native_sdk").updater.engine;
const update = @import("metawork_product_update");

/// The SDK can call a sink from the caller or a worker. It has no public
/// detach operation, so the sink's address must outlive the Application.
const Mailbox = struct {
    mutex: std.atomic.Mutex = .unlocked,
    bytes: [engine.max_status_bytes]u8 = undefined,
    len: usize = 0,
    context: ?*anyopaque = null,
    wake: ?*const fn (?*anyopaque) anyerror!void = null,

    fn lock(self: *Mailbox) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn post(context: *anyopaque, record: []const u8) engine.Posted {
        const self: *Mailbox = @ptrCast(@alignCast(context));
        self.lock();
        const wake = self.wake orelse {
            self.mutex.unlock();
            return .closed;
        };
        std.debug.assert(record.len <= self.bytes.len);
        const host = self.context;
        @memcpy(self.bytes[0..record.len], record);
        self.len = record.len;
        self.mutex.unlock();
        wake(host) catch {};
        return .delivered;
    }
};

var mailbox: Mailbox = .{};

pub fn testPostStatus(record: []const u8) engine.Posted {
    return Mailbox.post(&mailbox, record);
}

pub fn attach(context: ?*anyopaque, wake: *const fn (?*anyopaque) anyerror!void) !void {
    mailbox.lock();
    mailbox.context = context;
    mailbox.wake = wake;
    mailbox.len = 0;
    mailbox.mutex.unlock();
    try engine.attach(.{ .context = &mailbox, .post = Mailbox.post });
}

pub fn close() void {
    mailbox.lock();
    mailbox.wake = null;
    mailbox.context = null;
    mailbox.len = 0;
    mailbox.mutex.unlock();
    // The runner calls finish on normal shutdown, before App.stop.
    _ = request("cancel", "");
    engine.join();
}

pub fn request(comptime verb: []const u8, payload: []const u8) struct { ok: bool, quit: bool } {
    var buffer: [engine.max_status_bytes]u8 = undefined;
    const result = engine.handleRequest(engine.request_prefix ++ verb, payload, &buffer);
    return .{ .ok = result.ok, .quit = result.quit };
}

pub const Channel = enum { stable, beta };

pub fn selectChannel(selected: Channel) bool {
    var buffer: [engine.max_status_bytes]u8 = undefined;
    const status = Status.parse(engine.handleRequest(engine.request_prefix ++ "status", "", &buffer).bytes);
    // The SDK discards staged files even when asked to select the same channel.
    if (status.state == .unsupported) return false;
    if (status.channel == selected) return true;
    return request("channel", @tagName(selected)).ok;
}

pub const Status = struct {
    state: engine.State = .unsupported,
    channel: ?Channel = null,
    version: ?update.Version = null,
    installed: ?update.Version = null,
    failure: update.InstallError = .none,

    pub fn parse(bytes: []const u8) Status {
        var status: Status = .{};
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const at = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const key = line[0..at];
            const value = line[at + 1 ..];
            if (std.mem.eql(u8, key, "authorization")) return .{};
            if (std.mem.eql(u8, key, "state"))
                status.state = if (std.mem.eql(u8, value, "error")) .failed else std.meta.stringToEnum(engine.State, value) orelse .unsupported;
            if (std.mem.eql(u8, key, "channel")) status.channel = std.meta.stringToEnum(Channel, value);
            if (std.mem.eql(u8, key, "version")) status.version = update.Version.parse(value) catch null;
            if (std.mem.eql(u8, key, "installed")) status.installed = update.Version.parse(value) catch null;
            if (std.mem.eql(u8, key, "error")) status.failure = switch (std.meta.stringToEnum(engine.Failure, value) orelse return .{}) {
                .network, .http_status => .network,
                .disk => .storage,
                else => .verification_failed,
            };
        }
        return status;
    }

    pub fn matches(self: *const Status, expected: []const u8) bool {
        const version = self.version orelse return false;
        return std.mem.eql(u8, version.text.slice(), expected);
    }

    pub fn install(self: Status) update.EngineInstall {
        const version = self.version orelse return .{};
        if (!version.newerThan(self.installed orelse return .{})) return .{};
        return .{ .version = version, .failure = self.failure, .state = switch (self.state) {
            .downloading => .downloading,
            .ready => .ready,
            .failed => .failed,
            else => .idle,
        } };
    }
};

pub fn take() ?Status {
    var buffer: [engine.max_status_bytes]u8 = undefined;
    mailbox.lock();
    const len = mailbox.len;
    @memcpy(buffer[0..len], mailbox.bytes[0..len]);
    mailbox.len = 0;
    mailbox.mutex.unlock();
    return if (len == 0) null else Status.parse(buffer[0..len]);
}

test "updates macOS maps authorized installations and signed feed failures to browser-only" {
    for ([_][]const u8{
        "state ready\ninstalled 1.0.0\nversion 2.0.0\nauthorization required\n",
        "state unsupported\nreason read_only\n",
        "state error\ninstalled 1.0.0\nerror signature_invalid\n",
    }) |record| try std.testing.expect(Status.parse(record).install().version == null);
    const failed = Status.parse("state error\ninstalled 1.0.0\nversion 2.0.0\nerror archive_digest\n");
    try std.testing.expectEqual(update.InstallError.verification_failed, failed.install().failure);
    try std.testing.expect(failed.matches("2.0.0"));
}
