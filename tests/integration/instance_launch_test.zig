//! A later launch reaches the primary through the Native SDK's
//! single-instance ownership, scoped to the data root. The launches are real
//! processes (instance_launch_fixture.zig); this test process is the
//! primary. A process claims once, so this file holds one test.

const std = @import("std");
const instance = @import("metawork_app_instance");
const fixture = @import("instance_launch_fixture");

fn launch(io: std.Io, path: []const u8, args: []const []const u8) !u8 {
    var argv: [4][]const u8 = undefined;
    argv[0] = path;
    @memcpy(argv[1..][0..args.len], args);
    var child = try std.process.spawn(io, .{
        .argv = argv[0 .. 1 + args.len],
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    });
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => error.LaunchCrashed,
    };
}

fn drainUntil(io: std.Io, launches: *instance.Launches, record: *instance.Record, count: usize) !usize {
    var seen: usize = 0;
    for (0..200) |_| {
        seen += launches.drain(record);
        if (seen >= count) return seen;
        try io.sleep(.fromMilliseconds(25), .awake);
    }
    return seen;
}

test "single-instance hands a later launch and its metawork link to the primary of its data root only" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const path = std.process.Environ.getAlloc(std.testing.environ, allocator, "METAWORK_INSTANCE_LAUNCH_FIXTURE") catch
        return error.InstanceLaunchFixtureMissing;
    defer allocator.free(path);
    var own = std.testing.tmpDir(.{});
    defer own.cleanup();
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    const own_root = try own.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(own_root);
    const other_root = try other.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(other_root);

    try std.testing.expect(instance.claim(io, allocator, .{ .vector = &.{} }, own_root) == .primary);
    var launches = try instance.Launches.open(allocator);
    defer launches.deinit();
    try std.testing.expect(launches.started);

    // A later launch on the same data root is delivered with its arguments,
    // so a protocol link opened while MetaWork runs reaches the primary.
    try std.testing.expectEqual(@as(u8, 0), try launch(io, path, &.{ own_root, "metawork://open" }));
    // A record holds a whole launch, up to the SDK's 256 KiB bound.
    const record = try allocator.create(instance.Record);
    defer allocator.destroy(record);
    record.len = 0;
    try std.testing.expectEqual(@as(usize, 1), try drainUntil(io, &launches, record, 1));
    try std.testing.expect(std.mem.indexOf(u8, record.slice(), "metawork://open") != null);

    // A launch on another data root, such as a test's temporary one, owns
    // that root itself and is never handed to this primary.
    try std.testing.expectEqual(@as(u8, fixture.exit_primary), try launch(io, path, &.{other_root}));
    try std.testing.expectEqual(@as(usize, 0), launches.drain(null));
}
