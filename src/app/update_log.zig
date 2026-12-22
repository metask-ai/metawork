//! The Application's read-only view of the SDK updater: it records the
//! status fields the SDK reports and never asks the engine for anything.
//! The engine calls this sink while holding its posting lock, so a post may
//! only copy what it reads and hand records to the log queue; any request to
//! the engine from here would deadlock. What happened before `attach` (the
//! start-up check begins when the runner configures the engine) is not
//! reconstructed: the first record is the status the SDK posts on attach.
const std = @import("std");
const log = @import("metawork_log_contract");
const engine = @import("native_sdk").updater.engine;

/// The status record's `state` words. The SDK writes its `failed` state as
/// `error`; every other word is the engine state's own name.
pub const State = enum { unsupported, idle, checking, up_to_date, available, downloading, ready, @"error" };
pub const Authorization = enum { required, pending };
/// The channels app.zon lists. A word outside them is recorded as absent.
pub const Channel = enum { stable };

const max_version_bytes = 64;

const VersionPair = struct {
    from: []const u8,
    to: []const u8,

    /// `<word> <from> <to>`, as the SDK writes a switch's result.
    fn parse(value: []const u8, comptime word: []const u8) ?VersionPair {
        if (!std.mem.startsWith(u8, value, word ++ " ")) return null;
        const pair = value[word.len + 1 ..];
        const gap = std.mem.indexOfScalar(u8, pair, ' ') orelse return null;
        return .{ .from = pair[0..gap], .to = pair[gap + 1 ..] };
    }
};

const Status = struct {
    state: ?State = null,
    installed: ?[]const u8 = null,
    channel: ?Channel = null,
    version: ?[]const u8 = null,
    failure: ?engine.Failure = null,
    reason: ?engine.Unsupported = null,
    authorization: ?Authorization = null,
    /// The result of the switch before this launch; the SDK writes at most
    /// one of the two.
    last_updated: ?VersionPair = null,
    install_failed: ?VersionPair = null,

    fn parse(bytes: []const u8) Status {
        var status: Status = .{};
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const key = line[0..space];
            const value = line[space + 1 ..];
            if (std.mem.eql(u8, key, "state")) {
                status.state = std.meta.stringToEnum(State, value);
            } else if (std.mem.eql(u8, key, "installed")) {
                status.installed = value;
            } else if (std.mem.eql(u8, key, "channel")) {
                status.channel = std.meta.stringToEnum(Channel, value);
            } else if (std.mem.eql(u8, key, "version")) {
                status.version = value;
            } else if (std.mem.eql(u8, key, "error")) {
                status.failure = std.meta.stringToEnum(engine.Failure, value);
            } else if (std.mem.eql(u8, key, "reason")) {
                status.reason = std.meta.stringToEnum(engine.Unsupported, value);
            } else if (std.mem.eql(u8, key, "authorization")) {
                status.authorization = std.meta.stringToEnum(Authorization, value);
            } else if (std.mem.eql(u8, key, "last")) {
                status.last_updated = VersionPair.parse(value, "updated");
            } else if (std.mem.eql(u8, key, "install")) {
                status.install_failed = VersionPair.parse(value, "failed");
            }
        }
        return status;
    }
};

/// The five fields whose change makes a new `update.state` record.
const Recorded = struct {
    state: ?State,
    version_buffer: [max_version_bytes]u8 = undefined,
    version_len: ?usize,
    failure: ?engine.Failure,
    reason: ?engine.Unsupported,
    authorization: ?Authorization,

    fn of(status: Status) Recorded {
        var recorded: Recorded = .{
            .state = status.state,
            .version_len = null,
            .failure = status.failure,
            .reason = status.reason,
            .authorization = status.authorization,
        };
        if (status.version) |text| {
            const len = @min(text.len, max_version_bytes);
            @memcpy(recorded.version_buffer[0..len], text[0..len]);
            recorded.version_len = len;
        }
        return recorded;
    }

    fn eql(self: *const Recorded, other: *const Recorded) bool {
        if (self.state != other.state or self.failure != other.failure or
            self.reason != other.reason or self.authorization != other.authorization) return false;
        const a = self.version_len orelse return other.version_len == null;
        const b = other.version_len orelse return false;
        return std.mem.eql(u8, self.version_buffer[0..a], other.version_buffer[0..b]);
    }
};

const Observer = struct {
    log_sink: ?log.Sink = null,
    recorded: ?Recorded = null,
    switch_recorded: bool = false,

    fn engineSink(self: *Observer) engine.Sink {
        return .{ .context = self, .post = post };
    }

    fn post(context: *anyopaque, bytes: []const u8) engine.Posted {
        const self: *Observer = @ptrCast(@alignCast(context));
        self.observe(bytes);
        return .delivered;
    }

    fn observe(self: *Observer, bytes: []const u8) void {
        const sink = self.log_sink orelse return;
        const status = Status.parse(bytes);
        // Every status of this launch repeats the switch's result.
        if (!self.switch_recorded) {
            if (status.last_updated) |update| {
                self.switch_recorded = true;
                sink.record(.info, .@"update.installed", .{
                    .from_version = version(update.from),
                    .to_version = version(update.to),
                });
            } else if (status.install_failed) |attempt| {
                self.switch_recorded = true;
                sink.record(.warn, .@"update.install_failed", .{
                    .from_version = version(attempt.from),
                    .to_version = version(attempt.to),
                });
            }
        }
        const next = Recorded.of(status);
        if (self.recorded) |*previous| if (previous.eql(&next)) return;
        self.recorded = next;
        // `authorization` is the SDK's `required`/`pending` word for a
        // protected macOS install, not a credential.
        sink.record(if (status.state == .@"error") .warn else .info, .@"update.state", .{
            .state = status.state,
            .version = version(status.version),
            .installed = version(status.installed),
            .channel = status.channel,
            .@"error" = status.failure,
            .reason = status.reason,
            .authorization = status.authorization,
        });
    }
};

fn version(text: ?[]const u8) ?log.Version {
    return log.Version.init(text orelse return null);
}

var observer: Observer = .{};

/// Starts recording the updater's status. The SDK posts the current status
/// right away. Called once, from `App.start`, before any window opens a
/// channel; the engine has room for four sinks.
pub fn attach(sink: log.Sink) void {
    observer = .{ .log_sink = sink };
    engine.attach(observer.engineSink()) catch {};
}

/// Stops recording. Returns after any post in flight has finished.
pub fn detach() void {
    engine.detach(observer.engineSink());
    observer = .{};
}

test "every state, failure and reason the SDK writes parses" {
    inline for (@typeInfo(engine.State).@"enum".fields) |field| {
        const word = if (std.mem.eql(u8, field.name, "failed")) "error" else field.name;
        try std.testing.expect(std.meta.stringToEnum(State, word) != null);
    }
    try std.testing.expectEqual(@typeInfo(engine.State).@"enum".fields.len, @typeInfo(State).@"enum".fields.len);
}

test "a status record parses into the fields the log keeps" {
    const status = Status.parse("state error\ninstalled 0.4.0\nchannel stable\ndowngrade\nversion 0.4.1\nsize 1000\nerror network\nauthorization pending\nlast updated 0.3.9 0.4.0\n");
    try std.testing.expectEqual(State.@"error", status.state.?);
    try std.testing.expectEqualStrings("0.4.0", status.installed.?);
    try std.testing.expectEqual(Channel.stable, status.channel.?);
    try std.testing.expectEqualStrings("0.4.1", status.version.?);
    try std.testing.expectEqual(engine.Failure.network, status.failure.?);
    try std.testing.expectEqual(Authorization.pending, status.authorization.?);
    try std.testing.expectEqualStrings("0.3.9", status.last_updated.?.from);
    try std.testing.expectEqualStrings("0.4.0", status.last_updated.?.to);
    try std.testing.expect(status.install_failed == null);
    const blocked = Status.parse("state ready\ninstalled 0.4.0\nchannel stable\nversion 0.4.1\nsize 1000\ninstall failed 0.4.0 0.4.1\n");
    try std.testing.expectEqual(State.ready, blocked.state.?);
    try std.testing.expectEqualStrings("0.4.0", blocked.install_failed.?.from);
    try std.testing.expectEqualStrings("0.4.1", blocked.install_failed.?.to);
    try std.testing.expect(blocked.last_updated == null);
    const unsupported = Status.parse("state unsupported\ninstalled 0.4.0\nreason not_installed\n");
    try std.testing.expectEqual(engine.Unsupported.not_installed, unsupported.reason.?);
    try std.testing.expect(unsupported.version == null and unsupported.channel == null);
}

test "only a change in the five compared fields makes a record, and the switch is recorded once" {
    var records: log.testing.Records = .{};
    var subject: Observer = .{ .log_sink = records.sink() };
    subject.observe("state checking\ninstalled 0.4.0\nchannel stable\nlast updated 0.3.9 0.4.0\n");
    subject.observe("state available\ninstalled 0.4.0\nchannel stable\nversion 0.4.1\nsize 9\nlast updated 0.3.9 0.4.0\n");
    // Progress alone is not a change.
    subject.observe("state downloading\ninstalled 0.4.0\nchannel stable\nversion 0.4.1\nsize 9\nreceived 1\npercent 11\nlast updated 0.3.9 0.4.0\n");
    subject.observe("state downloading\ninstalled 0.4.0\nchannel stable\nversion 0.4.1\nsize 9\nreceived 5\npercent 55\nlast updated 0.3.9 0.4.0\n");
    subject.observe("state error\ninstalled 0.4.0\nchannel stable\nversion 0.4.1\nsize 9\nerror network\nlast updated 0.3.9 0.4.0\n");
    try std.testing.expectEqual(@as(usize, 5), records.count);
    try records.expect(0, .@"update.installed", .info, .{ .from_version = "0.3.9", .to_version = "0.4.0" });
    try records.expect(1, .@"update.state", .info, .{ .state = "checking", .version = null, .installed = "0.4.0", .channel = "stable", .@"error" = null, .reason = null, .authorization = null });
    try records.expect(2, .@"update.state", .info, .{ .state = "available", .version = "0.4.1", .installed = "0.4.0", .channel = "stable" });
    try records.expect(3, .@"update.state", .info, .{ .state = "downloading", .version = "0.4.1", .installed = "0.4.0", .channel = "stable" });
    try records.expect(4, .@"update.state", .warn, .{ .state = "error", .version = "0.4.1", .installed = "0.4.0", .channel = "stable", .@"error" = "network" });
}

test "a switch a held file blocked is recorded once, as a warning, and the release is still ready" {
    var records: log.testing.Records = .{};
    var subject: Observer = .{ .log_sink = records.sink() };
    subject.observe("state ready\ninstalled 0.4.0\nversion 0.4.1\ninstall failed 0.4.0 0.4.1\n");
    subject.observe("state ready\ninstalled 0.4.0\nversion 0.4.1\ninstall failed 0.4.0 0.4.1\n");
    subject.observe("state idle\ninstalled 0.4.0\ninstall failed 0.4.0 0.4.1\n");
    try std.testing.expectEqual(@as(usize, 3), records.count);
    try records.expect(0, .@"update.install_failed", .warn, .{ .from_version = "0.4.0", .to_version = "0.4.1" });
    try records.expect(1, .@"update.state", .info, .{ .state = "ready", .version = "0.4.1", .installed = "0.4.0" });
    try records.expect(2, .@"update.state", .info, .{ .state = "idle", .version = null, .installed = "0.4.0" });
}

test "a protected install's authorization word is a change of its own" {
    var records: log.testing.Records = .{};
    var subject: Observer = .{ .log_sink = records.sink() };
    subject.observe("state available\ninstalled 0.4.0\nversion 0.4.1\nauthorization required\n");
    subject.observe("state available\ninstalled 0.4.0\nversion 0.4.1\nauthorization required\n");
    subject.observe("state available\ninstalled 0.4.0\nversion 0.4.1\nauthorization pending\n");
    try std.testing.expectEqual(@as(usize, 2), records.count);
    try records.expect(1, .@"update.state", .info, .{ .state = "available", .version = "0.4.1", .installed = "0.4.0", .authorization = "pending" });
}

test "the observer records the status posted on attach and what the engine posts until detached" {
    var fake: engine.testing.Backend = .{ .fetch_error = error.Network, .last_update = "0.3.9 1.0.0" };
    engine.configure(engine.testing.config(&fake, "unused-before-fetch"));
    defer engine.configure(.{});
    var records: log.testing.Records = .{};
    attach(records.sink());
    try std.testing.expectEqual(@as(usize, 2), records.count);
    try records.expect(0, .@"update.installed", .info, .{ .from_version = "0.3.9", .to_version = "1.0.0" });
    try records.expect(1, .@"update.state", .info, .{ .state = "idle", .installed = "1.0.0" });
    var output: [engine.max_status_bytes]u8 = undefined;
    try std.testing.expect(engine.handleRequest(engine.request_prefix ++ "check", "", &output).ok);
    engine.join();
    try std.testing.expectEqual(@as(usize, 4), records.count);
    try records.expect(2, .@"update.state", .info, .{ .state = "checking", .installed = "1.0.0" });
    try records.expect(3, .@"update.state", .warn, .{ .state = "error", .installed = "1.0.0", .@"error" = "network" });
    detach();
    _ = engine.handleRequest(engine.request_prefix ++ "check", "", &output);
    engine.join();
    try std.testing.expectEqual(@as(usize, 4), records.count);
}
