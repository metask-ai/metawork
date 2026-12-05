//! Application-owned single-instance activation contract and pending queue.
//!
//! The platform compatibility seam transports these bounded frames. This
//! module validates application identity and owns the only product effect:
//! coalescing a compatible request into one main-window activation.

const std = @import("std");

const product = @import("metawork_product_identity");

pub const protocol_revision: u16 = 2;
pub const BuildKind = @TypeOf(product.build_kind);
pub const max_version = 64;
pub const max_path = 4096;
pub const Build = struct {
    version: []const u8 = product.version,
    commit: []const u8 = product.commit,
    kind: BuildKind = product.build_kind,

    pub fn eql(a: Build, b: Build) bool {
        return a.commit.len != 0 and a.kind == b.kind and std.mem.eql(u8, a.version, b.version) and std.mem.eql(u8, a.commit, b.commit);
    }

    fn valid(self: Build) bool {
        if (self.version.len == 0 or self.version.len > max_version) return false;
        for (self.version) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '+') return false;
        if (self.commit.len == 0) return self.kind != .distribution;
        if (self.commit.len != 40) return false;
        for (self.commit) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
        return true;
    }
};

pub const LaunchIdentity = struct {
    build: Build = .{},
    path: []const u8,
    interactive: bool = true,
};
pub const max_args: usize = 64;
pub const max_arg_bytes: usize = 4 * 1024;
pub const max_args_bytes: usize = 32 * 1024;
pub const max_cwd_bytes: usize = 4 * 1024;
pub const max_frame_bytes: usize = 64 * 1024;

const request_magic = "MWACTV01";
const response_magic = "MWACK001";
const digest_bytes = 32;
pub const request_header_bytes = payload_len_offset + @sizeOf(u32);
pub const response_frame_bytes = 16 + max_version + 40;

const revision_offset = request_magic.len;
const artifact_offset = revision_offset + @sizeOf(u16);
const root_offset = artifact_offset + digest_bytes;
const argc_offset = root_offset + digest_bytes;
const cwd_len_offset = argc_offset + @sizeOf(u16);
const payload_len_offset = cwd_len_offset + @sizeOf(u16);

pub const Identity = struct {
    artifact: [digest_bytes]u8,
    data_root: [digest_bytes]u8,

    pub fn init(artifact: []const u8, canonical_data_root: []const u8) Identity {
        var result: Identity = undefined;
        std.crypto.hash.sha2.Sha256.hash(artifact, &result.artifact, .{});
        std.crypto.hash.sha2.Sha256.hash(canonical_data_root, &result.data_root, .{});
        return result;
    }
};

pub const Status = enum(u8) {
    accepted = 1,
    stopping = 2,
    incompatible = 3,
    rejected = 4,
    switch_prompted,
    interaction_required,
    invalid_target,
    busy,
};

pub const EncodeError = error{
    TooManyArguments,
    ArgumentTooLarge,
    ArgumentsTooLarge,
    WorkingDirectoryTooLarge,
    InvalidArgument,
    InvalidWorkingDirectory,
    InvalidIdentity,
    FrameTooLarge,
    BufferTooSmall,
};

pub const DecodeError = error{
    Malformed,
    UnsupportedRevision,
    IdentityMismatch,
    TooManyArguments,
    ArgumentTooLarge,
    ArgumentsTooLarge,
    WorkingDirectoryTooLarge,
    FrameTooLarge,
};

pub const DecodedRequest = struct {
    frame: []const u8,
    cwd: []const u8,
    argc: usize,
    arguments_offset: usize,
    launch: LaunchIdentity,

    pub fn argument(self: DecodedRequest, wanted: usize) ?[]const u8 {
        if (wanted >= self.argc) return null;
        var cursor = self.arguments_offset;
        for (0..self.argc) |index| {
            const length = readU32(self.frame[cursor..][0..4]);
            cursor += 4;
            const value = self.frame[cursor..][0..length];
            if (index == wanted) return value;
            cursor += length;
        }
        return null;
    }
};

pub fn encodeRequest(
    output: []u8,
    identity: Identity,
    cwd: []const u8,
    args: []const []const u8,
    launch: LaunchIdentity,
) EncodeError![]const u8 {
    if (args.len > max_args) return error.TooManyArguments;
    if (cwd.len > max_cwd_bytes) return error.WorkingDirectoryTooLarge;
    if (std.mem.indexOfScalar(u8, cwd, 0) != null)
        return error.InvalidWorkingDirectory;

    var args_bytes: usize = 0;
    if (!launch.build.valid() or !validPath(launch.path)) return error.InvalidIdentity;
    var payload_bytes = cwd.len + 6 + launch.build.version.len + launch.build.commit.len + launch.path.len;
    for (args) |arg| {
        if (arg.len > max_arg_bytes) return error.ArgumentTooLarge;
        if (std.mem.indexOfScalar(u8, arg, 0) != null)
            return error.InvalidArgument;
        args_bytes = std.math.add(usize, args_bytes, arg.len) catch
            return error.ArgumentsTooLarge;
        if (args_bytes > max_args_bytes) return error.ArgumentsTooLarge;
        payload_bytes = std.math.add(usize, payload_bytes, 4 + arg.len) catch
            return error.FrameTooLarge;
    }
    const frame_bytes = std.math.add(
        usize,
        request_header_bytes,
        payload_bytes,
    ) catch return error.FrameTooLarge;
    if (frame_bytes > max_frame_bytes) return error.FrameTooLarge;
    if (output.len < frame_bytes) return error.BufferTooSmall;

    @memcpy(output[0..request_magic.len], request_magic);
    writeU16(output[revision_offset..][0..2], protocol_revision);
    @memcpy(output[artifact_offset..][0..digest_bytes], &identity.artifact);
    @memcpy(output[root_offset..][0..digest_bytes], &identity.data_root);
    writeU16(output[argc_offset..][0..2], @intCast(args.len));
    writeU16(output[cwd_len_offset..][0..2], @intCast(cwd.len));
    writeU32(output[payload_len_offset..][0..4], @intCast(payload_bytes));

    var cursor: usize = request_header_bytes;
    cursor += putBuild(output[cursor..], launch.build);
    output[cursor] = @intFromBool(launch.interactive);
    writeU16(output[cursor + 1 ..][0..2], @intCast(launch.path.len));
    cursor += 3;
    @memcpy(output[cursor..][0..launch.path.len], launch.path);
    cursor += launch.path.len;
    @memcpy(output[cursor..][0..cwd.len], cwd);
    cursor += cwd.len;
    for (args) |arg| {
        writeU32(output[cursor..][0..4], @intCast(arg.len));
        cursor += 4;
        @memcpy(output[cursor..][0..arg.len], arg);
        cursor += arg.len;
    }
    std.debug.assert(cursor == frame_bytes);
    return output[0..frame_bytes];
}

pub fn decodeRequest(
    frame: []const u8,
    expected: Identity,
) DecodeError!DecodedRequest {
    if (frame.len < request_header_bytes or frame.len > max_frame_bytes)
        return error.FrameTooLarge;
    if (!std.mem.eql(u8, frame[0..request_magic.len], request_magic))
        return error.Malformed;
    if (readU16(frame[revision_offset..][0..2]) != protocol_revision)
        return error.UnsupportedRevision;
    if (!std.mem.eql(
        u8,
        frame[artifact_offset..][0..digest_bytes],
        &expected.artifact,
    ) or !std.mem.eql(
        u8,
        frame[root_offset..][0..digest_bytes],
        &expected.data_root,
    )) return error.IdentityMismatch;

    const argc: usize = readU16(frame[argc_offset..][0..2]);
    const cwd_len: usize = readU16(frame[cwd_len_offset..][0..2]);
    const payload_len: usize = readU32(frame[payload_len_offset..][0..4]);
    if (argc > max_args) return error.TooManyArguments;
    if (cwd_len > max_cwd_bytes) return error.WorkingDirectoryTooLarge;
    if (payload_len != frame.len - request_header_bytes or cwd_len > payload_len)
        return error.Malformed;

    const metadata = frame[request_header_bytes..];
    const build = try getBuild(metadata);
    const end = buildSize(build);
    if (end + 3 > metadata.len or metadata[end] > 1) return error.Malformed;
    const path_end = end + 3 + readU16(metadata[end + 1 ..][0..2]);
    if (path_end + cwd_len > metadata.len) return error.Malformed;
    const path = metadata[end + 3 .. path_end];
    if (!validPath(path)) return error.Malformed;
    const cwd = metadata[path_end..][0..cwd_len];
    if (std.mem.indexOfScalar(u8, cwd, 0) != null)
        return error.Malformed;
    var cursor = request_header_bytes + path_end + cwd_len;
    var args_bytes: usize = 0;
    for (0..argc) |_| {
        if (cursor + 4 > frame.len) return error.Malformed;
        const length: usize = readU32(frame[cursor..][0..4]);
        cursor += 4;
        if (length > max_arg_bytes) return error.ArgumentTooLarge;
        if (cursor + length > frame.len) return error.Malformed;
        if (std.mem.indexOfScalar(u8, frame[cursor..][0..length], 0) != null)
            return error.Malformed;
        args_bytes = std.math.add(usize, args_bytes, length) catch
            return error.ArgumentsTooLarge;
        if (args_bytes > max_args_bytes) return error.ArgumentsTooLarge;
        cursor += length;
    }
    if (cursor != frame.len) return error.Malformed;
    return .{
        .launch = .{ .build = build, .path = path, .interactive = metadata[end] == 1 },
        .frame = frame,
        .cwd = cwd,
        .argc = argc,
        .arguments_offset = request_header_bytes + path_end + cwd_len,
    };
}

fn validPath(path: []const u8) bool {
    return path.len != 0 and path.len <= max_path and std.fs.path.isAbsolute(path) and
        std.mem.indexOfScalar(u8, path, 0) == null and std.unicode.utf8ValidateSlice(path);
}

fn buildSize(build: Build) usize {
    return 3 + build.version.len + build.commit.len;
}

fn putBuild(output: []u8, build: Build) usize {
    output[0] = @intFromEnum(build.kind);
    output[1] = @intCast(build.version.len);
    output[2] = @intCast(build.commit.len);
    const end = 3 + build.version.len;
    @memcpy(output[3..end], build.version);
    @memcpy(output[end..][0..build.commit.len], build.commit);
    return buildSize(build);
}

fn getBuild(bytes: []const u8) DecodeError!Build {
    if (bytes.len < 3) return error.Malformed;
    const end = 3 + @as(usize, bytes[1]);
    if (end + bytes[2] > bytes.len) return error.Malformed;
    const build: Build = .{ .kind = std.enums.fromInt(BuildKind, bytes[0]) orelse return error.Malformed, .version = bytes[3..end], .commit = bytes[end..][0..bytes[2]] };
    if (!build.valid()) return error.Malformed;
    return build;
}

pub const Reply = struct { status: Status, revision: u16, build: ?Build };

pub fn isLegacyRequest(frame: []const u8) bool {
    return frame.len >= request_header_bytes and std.mem.startsWith(u8, frame, request_magic) and readU16(frame[8..10]) == 1;
}

pub fn encodeResponse(output: *[response_frame_bytes]u8, status: Status, legacy: bool) []const u8 {
    @memcpy(output[0..8], response_magic);
    writeU16(output[8..10], if (legacy) 1 else protocol_revision);
    output[10] = @intFromEnum(if (legacy) Status.incompatible else status);
    output[11] = 0;
    if (legacy) return output[0..12];
    const n = putBuild(output[12..], .{});
    return output[0 .. 12 + n];
}

pub fn decodeResponse(frame: []const u8) DecodeError!Reply {
    if (frame.len < 12 or !std.mem.startsWith(u8, frame, response_magic) or frame[11] != 0) return error.Malformed;
    const revision = readU16(frame[8..10]);
    const status = std.enums.fromInt(Status, frame[10]) orelse return error.Malformed;
    if (revision == 1 and status == .incompatible and frame.len == 12)
        return .{ .revision = 1, .status = status, .build = null };
    if (revision != protocol_revision) return error.UnsupportedRevision;
    const build = try getBuild(frame[12..]);
    if (frame.len != 12 + buildSize(build)) return error.Malformed;
    return .{ .revision = revision, .status = status, .build = build };
}

pub const Notifier = struct {
    context: ?*anyopaque,
    notify_fn: *const fn (?*anyopaque) bool,

    fn notify(self: Notifier) bool {
        return self.notify_fn(self.context);
    }
};

pub const ActivationQueue = struct {
    io: std.Io,
    identity: Identity,
    notifier: ?Notifier = null,
    mutex: std.Io.Mutex = .init,
    pending: bool = false,
    stopping: bool = false,

    pub fn init(io: std.Io, identity: Identity) ActivationQueue {
        return .{ .io = io, .identity = identity };
    }

    /// Publish only after Native startup. The listener copies the callback
    /// under this same lock, ordering its platform reads after startup writes.
    pub fn bindWakeAndDrain(self: *ActivationQueue, notifier: Notifier) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return false;
        std.debug.assert(self.notifier == null);
        self.notifier = notifier;
        const result = self.pending;
        self.pending = false;
        return result;
    }

    /// Called serially by the transport listener. Main-thread bind/drain/stop
    /// may interleave, but there is never another in-flight accept to revoke.
    pub fn accept(self: *ActivationQueue, frame: []const u8) Status {
        const decoded = decodeRequest(frame, self.identity) catch |err| return switch (err) {
            error.UnsupportedRevision, error.IdentityMismatch => .incompatible,
            else => .rejected,
        };
        if (!(Build{}).eql(decoded.launch.build)) return .incompatible;
        self.mutex.lockUncancelable(self.io);
        if (self.stopping) {
            self.mutex.unlock(self.io);
            return .stopping;
        }
        const was_pending = self.pending;
        self.pending = true;
        const notifier = self.notifier;
        self.mutex.unlock(self.io);
        // Before binding, startup owns delivery through bindWakeAndDrain.
        const ready = notifier orelse return .accepted;
        // Keep the SDK call outside our lock. A delivered wake can drain this
        // demand before an explicit enqueue error returns.
        if (ready.notify()) return .accepted;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return .stopping;
        if (!self.pending) return .accepted;
        // Revoke only this unconsumed request, preserving earlier accepted
        // demand. Do not replay it or report success without a wake.
        self.pending = was_pending;
        return .rejected;
    }

    pub fn drain(self: *ActivationQueue) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const result = self.pending;
        self.pending = false;
        return result;
    }

    pub fn stop(self: *ActivationQueue) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stopping = true;
        self.pending = false;
        self.notifier = null;
    }
};

fn writeU16(output: *[2]u8, value: u16) void {
    std.mem.writeInt(u16, output, value, .little);
}

fn writeU32(output: *[4]u8, value: u32) void {
    std.mem.writeInt(u32, output, value, .little);
}

fn readU16(input: *const [2]u8) u16 {
    return std.mem.readInt(u16, input, .little);
}

fn readU32(input: *const [4]u8) u32 {
    return std.mem.readInt(u32, input, .little);
}

fn ignoreNotify(_: ?*anyopaque) bool {
    return true;
}

test "activation request round trips bounded argv and cwd" {
    const identity = Identity.init("com.metask.metawork.dev", "C:/Data/MetaWork");
    var storage: [max_frame_bytes]u8 = undefined;
    const frame = try encodeRequest(&storage, identity, "C:/workspace", &.{ "metawork.exe", "--example", "value" }, .{ .path = test_executable });
    const decoded = try decodeRequest(frame, identity);
    try std.testing.expectEqualStrings("C:/workspace", decoded.cwd);
    try std.testing.expectEqual(@as(usize, 3), decoded.argc);
    try std.testing.expectEqualStrings("metawork.exe", decoded.argument(0).?);
    try std.testing.expectEqualStrings("--example", decoded.argument(1).?);
    try std.testing.expectEqualStrings("value", decoded.argument(2).?);
    try std.testing.expect(decoded.argument(3) == null);
}

test "activation request header has no implicit padding" {
    try std.testing.expectEqual(@as(usize, 82), request_header_bytes);
    try std.testing.expectEqual(
        payload_len_offset + @sizeOf(u32),
        request_header_bytes,
    );
    const identity = Identity.init("development", "C:/Data/MetaWork");
    var storage = [_]u8{0xa5} ** max_frame_bytes;
    const frame = try encodeRequest(&storage, identity, "C:/", &.{"metawork"}, .{ .path = test_executable });
    try std.testing.expectEqual(
        request_header_bytes + 6 + product.version.len + product.commit.len + test_executable.len + "C:/".len + @sizeOf(u32) + "metawork".len,
        frame.len,
    );
}

test "activation request rejects revision identity and malformed payload" {
    const identity = Identity.init("development", "C:/Data/MetaWork");
    var storage: [max_frame_bytes]u8 = undefined;
    const frame = try encodeRequest(&storage, identity, "C:/", &.{"metawork"}, .{ .path = test_executable });

    var wrong_revision = storage;
    writeU16(wrong_revision[revision_offset..][0..2], protocol_revision + 1);
    try std.testing.expectError(
        error.UnsupportedRevision,
        decodeRequest(wrong_revision[0..frame.len], identity),
    );
    try std.testing.expectError(
        error.IdentityMismatch,
        decodeRequest(frame, Identity.init("automation", "C:/Data/MetaWork")),
    );
    try std.testing.expectError(
        error.Malformed,
        decodeRequest(frame[0 .. frame.len - 1], identity),
    );
}

test "activation queue acknowledges only compatible requests and coalesces" {
    const identity = Identity.init("development", "C:/Data/MetaWork");
    var queue = ActivationQueue.init(std.testing.io, identity);
    try std.testing.expect(!queue.bindWakeAndDrain(.{
        .context = null,
        .notify_fn = ignoreNotify,
    }));
    var storage: [max_frame_bytes]u8 = undefined;
    const frame = try encodeRequest(&storage, identity, "C:/", &.{"metawork"}, .{ .path = test_executable });
    try std.testing.expectEqual(Status.accepted, queue.accept(frame));
    try std.testing.expectEqual(Status.accepted, queue.accept(frame));
    try std.testing.expect(queue.drain());
    try std.testing.expect(!queue.drain());

    queue.stop();
    try std.testing.expectEqual(Status.stopping, queue.accept(frame));
    try std.testing.expectEqual(
        Status.incompatible,
        queue.accept(try encodeRequest(&storage, Identity.init("automation", "C:/Data/MetaWork"), "C:/", &.{"metawork"}, .{ .path = test_executable })),
    );
}

test "activation queue defers startup requests until binding and never rebinds after stop" {
    const Spy = struct {
        calls: usize = 0,
        fn notify(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            return true;
        }
    };
    var spy: Spy = .{};
    const notifier: Notifier = .{ .context = &spy, .notify_fn = Spy.notify };
    const identity = Identity.init("development", "/isolated");
    var queue = ActivationQueue.init(std.testing.io, identity);
    var storage: [max_frame_bytes]u8 = undefined;
    const frame = try encodeRequest(&storage, identity, "/", &.{"metawork"}, .{ .path = test_executable });
    try std.testing.expectEqual(Status.accepted, queue.accept(frame));
    try std.testing.expectEqual(Status.accepted, queue.accept(frame));
    try std.testing.expectEqual(@as(usize, 0), spy.calls);
    try std.testing.expect(queue.bindWakeAndDrain(notifier));
    try std.testing.expect(!queue.drain());
    try std.testing.expectEqual(Status.accepted, queue.accept(frame));
    try std.testing.expectEqual(@as(usize, 1), spy.calls);
    try std.testing.expect(queue.drain());
    queue.stop();
    try std.testing.expect(!queue.bindWakeAndDrain(notifier));
    try std.testing.expectEqual(Status.stopping, queue.accept(frame));
    try std.testing.expectEqual(@as(usize, 1), spy.calls);
    try std.testing.expect(!queue.drain());

    var failed_start = ActivationQueue.init(std.testing.io, identity);
    try std.testing.expectEqual(Status.accepted, failed_start.accept(frame));
    failed_start.stop();
    try std.testing.expect(!failed_start.bindWakeAndDrain(notifier));
    try std.testing.expect(!failed_start.drain());
}

test "activation response round trips exact status" {
    inline for (std.meta.tags(Status)) |status| {
        var storage: [response_frame_bytes]u8 = undefined;
        try std.testing.expectEqual(status, (try decodeResponse(encodeResponse(&storage, status, false))).status);
    }
}

test "activation queue settles wake failures without losing or replaying demand" {
    const Spy = struct {
        queue: *ActivationQueue,
        mode: enum { succeed, fail, drain_then_fail, stop_then_fail } = .fail,
        calls: usize = 0,
        consumed: usize = 0,

        fn notify(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            switch (self.mode) {
                .succeed => return true,
                .fail => {},
                .drain_then_fail => {
                    if (self.queue.drain()) self.consumed += 1;
                },
                .stop_then_fail => self.queue.stop(),
            }
            return false;
        }
    };
    const identity = Identity.init("development", "/isolated");
    var storage: [max_frame_bytes]u8 = undefined;
    const frame = try encodeRequest(&storage, identity, "/", &.{"metawork"}, .{ .path = test_executable });
    inline for (.{ false, true }) |prior_pending| {
        inline for ([_]@FieldType(Spy, "mode"){ .fail, .drain_then_fail, .stop_then_fail }) |mode| {
            var queue = ActivationQueue.init(std.testing.io, identity);
            var spy: Spy = .{ .queue = &queue, .mode = .succeed };
            try std.testing.expect(!queue.bindWakeAndDrain(.{ .context = &spy, .notify_fn = Spy.notify }));
            if (prior_pending) try std.testing.expectEqual(Status.accepted, queue.accept(frame));
            const previous_calls = spy.calls;
            spy.mode = mode;
            const expected: Status = switch (mode) {
                .fail => .rejected,
                .drain_then_fail => .accepted,
                .stop_then_fail => .stopping,
                .succeed => unreachable,
            };
            try std.testing.expectEqual(expected, queue.accept(frame));
            try std.testing.expectEqual(previous_calls + 1, spy.calls);
            try std.testing.expectEqual(@as(usize, if (mode == .drain_then_fail) 1 else 0), spy.consumed);
            try std.testing.expectEqual(prior_pending and mode == .fail, queue.drain());
            try std.testing.expect(!queue.drain());
            spy.mode = .succeed;
            try std.testing.expectEqual(if (mode == .stop_then_fail) Status.stopping else Status.accepted, queue.accept(frame));
            try std.testing.expectEqual(mode != .stop_then_fail, queue.drain());
            try std.testing.expect(!queue.drain());
        }
    }
}

const test_executable = if (@import("builtin").os.tag == .windows) "C:/MetaWork/metawork.exe" else "/Applications/MetaWork.app/Contents/MacOS/metawork";
