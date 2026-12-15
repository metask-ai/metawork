//! Application's process-wide instance coordination on the Native SDK's
//! single-instance ownership.
//!
//! Each canonical data root has one owner. A launch claims it through
//! `native_sdk.single_instance` with the data root itself as the scope, so
//! launches on different data roots, such as a test's temporary one, never
//! meet. A later launch on the same root hands its working directory and
//! arguments, a `metawork://` link among them, to the owner and exits; the
//! owner activates its main window and reads nothing else from the launch.
//!
//! The SDK delivers a later launch only on its `native-sdk.app.launches`
//! channel source, and only SDK Effects open channel sources. This is the
//! one file that uses Effects, for that one source and nothing else; the
//! architecture guard holds both.
//!
//! Ownership does not authorize writing the data root: the data-root lease
//! does (instance_lease.zig).

const std = @import("std");
const native_sdk = @import("native_sdk");
const system_alert = @import("metawork_system_alert");

pub const NotifyResult = native_sdk.single_instance.NotifyResult;

pub const Claim = union(enum) {
    /// This process owns the data root and receives its later launches.
    primary,
    /// The SDK could not take ownership. The lease alone decides who writes;
    /// a later launch is not handed to this process.
    standalone,
    /// Another process owns the data root. `.delivered` means it has this
    /// launch; any other result means it does not.
    secondary: NotifyResult,
};

/// The process's one claim. Call it before anything opens the data root's
/// stores: a secondary exits without touching them.
pub fn claim(io: std.Io, gpa: std.mem.Allocator, args: std.process.Args, canonical_data_root: []const u8) Claim {
    const outcome = native_sdk.single_instance.claim(io, gpa, args, .{ .root = canonical_data_root }) orelse
        return .standalone;
    return switch (outcome) {
        .primary => .primary,
        .standalone => .standalone,
        .secondary => |result| .{ .secondary = result },
    };
}

const launch_source = "native-sdk.app.launches";
const launch_channel = 1;
const Msg = union(enum) { launch: native_sdk.EffectChannelEvent };
const Effects = native_sdk.Effects(Msg);

/// The most recent launch record a drain saw, for tests. It holds a whole
/// record (`max_launch_bytes`, 256 KiB), so keep it off the stack.
pub const Record = struct {
    bytes: [native_sdk.single_instance.max_launch_bytes]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Record) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// The primary's receiver of later launches. Open it right after the claim,
/// before the Runtime exists: until `bind`, launches wait in the channel, so
/// a launch made while this process starts is not lost.
pub const Launches = struct {
    effects: *Effects,
    allocator: std.mem.Allocator,
    /// False when the SDK refused the source, as for a process without
    /// ownership on Windows. Later launches are then not handed over.
    started: bool,

    pub fn open(allocator: std.mem.Allocator) std.mem.Allocator.Error!Launches {
        const effects = try allocator.create(Effects);
        effects.* = Effects.init(allocator);
        const channel = effects.openChannel(.{ .key = launch_channel, .on_event = Effects.channelMsg(.launch) });
        const started = effects.startChannelSource(launch_channel, channel, launch_source, "").state == .started;
        return .{ .effects = effects, .allocator = allocator, .started = started };
    }

    /// On the main thread once the Runtime is live. The services must stay
    /// alive until `close`.
    pub fn bind(self: *Launches, services: *const native_sdk.platform.PlatformServices) void {
        self.effects.bindServices(services);
    }

    /// Takes every launch delivered so far and returns how many there were.
    pub fn drain(self: *Launches, last: ?*Record) usize {
        var batch = self.effects.drainBoundary();
        var count: usize = 0;
        while (self.effects.takeMsgWithin(&batch)) |msg| switch (msg) {
            .launch => |event| if (event.kind == .data) {
                count += 1;
                if (last) |record| {
                    record.len = @min(event.bytes.len, record.bytes.len);
                    @memcpy(record.bytes[0..record.len], event.bytes[0..record.len]);
                }
            },
        };
        return count;
    }

    /// Stops receiving. Call it in the Runtime's stop hook, while the bound
    /// services are alive; a later call does nothing.
    pub fn close(self: *Launches) void {
        self.effects.deinit();
    }

    pub fn deinit(self: *Launches) void {
        self.effects.deinit();
        self.allocator.destroy(self.effects);
        self.* = undefined;
    }
};

/// Why a launch ended before it could run, as the person is told.
pub const Failure = enum {
    startup_failed,
    /// An older MetaWork holds the data root's lease.
    older_version_running,
    /// The owner did not take this launch.
    primary_unresponsive,
    /// The macOS identity migration could not move the data root.
    data_move_failed,
};

pub fn failureMessage(failure: Failure, chinese: bool) []const u8 {
    if (chinese) return switch (failure) {
        .startup_failed => "MetaWork 启动失败。请重试，或查看应用日志。",
        .older_version_running => "另一个较旧版本的 MetaWork 正在运行。请先从托盘退出它，再打开这个版本。",
        .primary_unresponsive => "正在运行的 MetaWork 没有响应。请返回该窗口，或退出后重试。",
        .data_move_failed => "MetaWork 没能把旧版本的数据移到新位置，数据仍在原处。请确认 ~/Library/Application Support 下的 MetaWork 文件夹可以访问，然后重新打开 MetaWork。",
    };
    return switch (failure) {
        .startup_failed => "MetaWork could not start. Try again. If the problem continues, check the application log.",
        .older_version_running => "An older version of MetaWork is running. Quit it from the tray before opening this version.",
        .primary_unresponsive => "MetaWork is already running but could not be activated. Return to the running app or quit it and try again.",
        .data_move_failed => "MetaWork could not move the earlier version's data to its new location; the data is where it was. Check that the MetaWork folder in ~/Library/Application Support can be opened, then open MetaWork again.",
    };
}

/// A system message box, for a launch that has no window.
pub fn showFailure(failure: Failure, chinese: bool) void {
    system_alert.showError("MetaWork", failureMessage(failure, chinese));
}

/// Why a startup migration stopped a launch before its claim.
pub const EarlyFailure = enum { older_version_running, data_move_failed };

/// What a launch that did not become the primary records, in its own log
/// file.
pub const LaunchReport = struct {
    stage: enum { startup, startup_migration, claim, lease } = .startup,
    result: enum { handed_over, not_delivered, failed } = .failed,
    notify: ?NotifyResult = null,
    failure: ?Failure = null,
    detail: ?anyerror = null,

    pub fn stopBeforeClaim(self: *LaunchReport, failure: EarlyFailure, detail: ?anyerror) void {
        self.stage = .startup_migration;
        self.failure = switch (failure) {
            .older_version_running => .older_version_running,
            .data_move_failed => .data_move_failed,
        };
        self.detail = detail;
    }
};

test "single-instance failure texts distinguish startup from an existing primary" {
    for ([_]bool{ false, true }) |chinese| {
        for (std.enums.values(Failure)) |failure| try std.testing.expect(failureMessage(failure, chinese).len != 0);
        try std.testing.expect(!std.mem.eql(u8, failureMessage(.startup_failed, chinese), failureMessage(.primary_unresponsive, chinese)));
    }
    try std.testing.expect(std.mem.indexOf(u8, failureMessage(.startup_failed, false), "already running") == null);
    try std.testing.expect(std.mem.indexOf(u8, failureMessage(.primary_unresponsive, false), "already running") != null);
}

test "single-instance early stops keep the migration's reason" {
    var report: LaunchReport = .{};
    report.stopBeforeClaim(.data_move_failed, error.AccessDenied);
    try std.testing.expectEqual(.startup_migration, report.stage);
    try std.testing.expectEqual(Failure.data_move_failed, report.failure.?);
    try std.testing.expectEqual(error.AccessDenied, report.detail.?);
    report.stopBeforeClaim(.older_version_running, null);
    try std.testing.expectEqual(Failure.older_version_running, report.failure.?);
}
