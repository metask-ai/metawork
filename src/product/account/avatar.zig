//! The signed-in account's picture: the bytes Account downloaded and keeps in
//! memory, whose account and which version they are, and whether a download
//! for them is underway or failed. Nothing here is written to disk, logged or
//! persisted. Pure: no thread, no transport, no clock.

const std = @import("std");
const contract = @import("metawork_account_contract");
const metadata = @import("metawork_image_metadata");

pub const Image = struct { width: u32, height: u32 };

/// A picture Account keeps: one whole, static WebP file within the size and
/// edge it allows, with nothing after the image. Metask re-encodes every
/// picture to a static WebP, so anything else is not one of its avatars.
pub fn check(bytes: []const u8) ?Image {
    if (bytes.len == 0 or bytes.len > contract.Limits.avatar_bytes) return null;
    const info = metadata.read(bytes) catch return null;
    if (info.format != .webp or info.animated or info.encoded_len != bytes.len) return null;
    if (info.size.width > contract.Limits.avatar_edge or info.size.height > contract.Limits.avatar_edge) return null;
    return .{ .width = info.size.width, .height = info.size.height };
}

/// What a download came back with.
pub const Outcome = union(enum) {
    /// Owned bytes `check` accepted, allocated with the State's allocator.
    ready: struct { bytes: []u8, image: Image },
    /// 404: Metask has another picture by now, or none.
    missing,
    /// 401, by the gateway's code: Account judges it like any other.
    unauthorized: contract.Unauthorized,
    failed: contract.ErrorCode,
};

fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        fn set(self: *Self, value: []const u8) void {
            std.debug.assert(value.len <= capacity);
            @memcpy(self.bytes[0..value.len], value);
            self.len = value.len;
        }

        fn eql(self: *const Self, value: []const u8) bool {
            return std.mem.eql(u8, self.bytes[0..self.len], value);
        }
    };
}

pub const Decision = enum {
    /// What is held, or underway, is the picture asked for.
    keep,
    /// The account has no picture: nothing is shown.
    clear,
    /// A download of the picture asked for is due.
    start,
};

pub const State = struct {
    allocator: std.mem.Allocator,
    account_id: Text(contract.Limits.account_id_bytes) = .{},
    version: Text(contract.Limits.avatar_version_bytes) = .{},
    phase: enum { none, loading, ready, failed } = .none,
    /// The download underway, or the last one; 0 before any.
    job: u64 = 0,
    /// The identity loads counted when the download for this version failed:
    /// only a later load may ask for it again.
    failed_at_load: u64 = 0,
    /// What is shown, which may be the account's previous picture while the
    /// next one loads.
    shown: ?struct { bytes: []u8, image: Image, revision: u64 } = null,
    next_revision: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *State) void {
        _ = self.clear();
        self.* = undefined;
    }

    /// What the identity now verified asks of the picture. `loads` counts the
    /// identities loaded so far: a version that failed is asked for again
    /// only after a later identity named it again.
    pub fn decide(self: *const State, account_id: []const u8, version: []const u8, loads: u64) Decision {
        if (version.len == 0) return if (self.phase == .none and self.shown == null) .keep else .clear;
        if (!self.account_id.eql(account_id) or !self.version.eql(version)) return .start;
        return switch (self.phase) {
            .none => .start,
            .loading, .ready => .keep,
            .failed => if (loads > self.failed_at_load) .start else .keep,
        };
    }

    /// A download of `version` begins. Another account's picture is no
    /// longer shown; the same account's stays until the new one is here.
    /// True when what is shown changed.
    pub fn begin(self: *State, account_id: []const u8, version: []const u8) struct { job: u64, changed: bool } {
        var changed = false;
        if (!self.account_id.eql(account_id)) changed = self.dropShown();
        self.account_id.set(account_id);
        self.version.set(version);
        self.phase = .loading;
        self.job +%= 1;
        if (self.job == 0) self.job = 1;
        return .{ .job = self.job, .changed = changed };
    }

    /// The download `job` succeeded: its bytes are now what is shown, under
    /// a revision never used before. Takes the bytes in any case.
    pub fn complete(self: *State, job: u64, bytes: []u8, image: Image) bool {
        if (self.phase != .loading or job != self.job) {
            self.allocator.free(bytes);
            return false;
        }
        _ = self.dropShown();
        self.shown = .{ .bytes = bytes, .image = image, .revision = self.next_revision };
        self.next_revision +%= 1;
        if (self.next_revision == 0) self.next_revision = 1;
        self.phase = .ready;
        return true;
    }

    /// The download `job` failed: the neutral picture is shown, not an older
    /// one. True when what is shown changed.
    pub fn fail(self: *State, job: u64, loads: u64) bool {
        if (self.phase != .loading or job != self.job) return false;
        self.phase = .failed;
        self.failed_at_load = loads;
        return self.dropShown();
    }

    /// Nothing is held: signed out, another account, or no picture. True
    /// when what is shown changed.
    pub fn clear(self: *State) bool {
        self.account_id.len = 0;
        self.version.len = 0;
        self.phase = .none;
        return self.dropShown();
    }

    /// Whether what is held, shown or underway is this account's.
    pub fn belongsTo(self: *const State, account_id: []const u8) bool {
        return self.account_id.eql(account_id);
    }

    pub fn loading(self: *const State) bool {
        return self.phase == .loading;
    }

    pub fn revision(self: *const State) ?u64 {
        return if (self.shown) |shown| shown.revision else null;
    }

    /// The picture `revision` names, borrowed until the State next changes.
    pub fn lend(self: *const State, wanted: u64) ?contract.Avatar {
        const shown = self.shown orelse return null;
        if (shown.revision != wanted) return null;
        return .{ .bytes = shown.bytes, .width = shown.image.width, .height = shown.image.height };
    }

    fn dropShown(self: *State) bool {
        const shown = self.shown orelse return false;
        self.allocator.free(shown.bytes);
        self.shown = null;
        return true;
    }
};

/// A static lossless 2 x 3 WebP, the shape `metadata` reads.
pub const test_webp = "RIFF\x12\x00\x00\x00WEBPVP8L\x05\x00\x00\x00\x2f\x01\x80\x00\x00\x00";

fn testBytes(value: []const u8) ![]u8 {
    return std.testing.allocator.dupe(u8, value);
}

test "only a whole static WebP within the bounds is a picture" {
    const image = check(test_webp).?;
    try std.testing.expectEqual(@as(u32, 2), image.width);
    try std.testing.expectEqual(@as(u32, 3), image.height);
    // Another format, a damaged signature, trailing bytes, an animation,
    // nothing, and a file past the size Account keeps are all no picture.
    const png = "\x89PNG\r\n\x1a\n" ++ "\x00" ** 40;
    var damaged = test_webp.*;
    damaged[8] = 'X';
    const animated = "RIFF\x16\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x02\x00\x00\x00\x01\x00\x00\x00\x00\x00";
    for ([_][]const u8{ "", png, &damaged, test_webp ++ "tail", animated, test_webp[0 .. test_webp.len - 1] }) |bytes|
        try std.testing.expect(check(bytes) == null);
    const oversized = try std.testing.allocator.alloc(u8, contract.Limits.avatar_bytes + 1);
    defer std.testing.allocator.free(oversized);
    @memcpy(oversized[0..test_webp.len], test_webp);
    try std.testing.expect(check(oversized) == null);
    // An image wider than the edge Account keeps, however small its file.
    var wide = test_webp.*;
    // VP8L stores width - 1 in the low 14 bits: this one is one too wide.
    std.mem.writeInt(u32, wide[21..25], contract.Limits.avatar_edge, .little);
    try std.testing.expect(check(&wide) == null);
}

test "a picture is downloaded once per version and replaced only by its successor" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    try std.testing.expectEqual(Decision.keep, state.decide("a", "", 1));
    try std.testing.expectEqual(Decision.start, state.decide("a", "v1", 1));
    const first = state.begin("a", "v1");
    try std.testing.expect(!first.changed);
    try std.testing.expectEqual(Decision.keep, state.decide("a", "v1", 1));
    try std.testing.expect(state.revision() == null);
    try std.testing.expect(state.complete(first.job, try testBytes(test_webp), .{ .width = 2, .height = 3 }));
    const shown = state.revision().?;
    try std.testing.expectEqualStrings(test_webp, state.lend(shown).?.bytes);
    try std.testing.expect(state.lend(shown + 1) == null);
    // A renewed identity naming the same version keeps it.
    try std.testing.expectEqual(Decision.keep, state.decide("a", "v1", 2));
    // A new version keeps the old picture shown until its own arrives.
    const second = state.begin("a", "v2");
    try std.testing.expect(!second.changed);
    try std.testing.expectEqual(shown, state.revision().?);
    try std.testing.expect(state.complete(second.job, try testBytes(test_webp), .{ .width = 2, .height = 3 }));
    try std.testing.expect(state.revision().? > shown);
    // A late result of an older download is discarded.
    try std.testing.expect(!state.complete(first.job, try testBytes(test_webp), .{ .width = 2, .height = 3 }));
    // No picture any more: nothing is shown.
    try std.testing.expectEqual(Decision.clear, state.decide("a", "", 3));
    try std.testing.expect(state.clear());
    try std.testing.expect(state.revision() == null);
}

test "another account never sees the previous account's picture" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    const first = state.begin("a", "v1");
    try std.testing.expect(state.complete(first.job, try testBytes(test_webp), .{ .width = 2, .height = 3 }));
    const revision = state.revision().?;
    const other = state.begin("b", "v1");
    try std.testing.expect(other.changed);
    try std.testing.expect(state.revision() == null and state.lend(revision) == null);
    try std.testing.expect(state.complete(other.job, try testBytes(test_webp), .{ .width = 2, .height = 3 }));
    // Revisions never repeat, so a request for the old one finds nothing.
    try std.testing.expect(state.revision().? != revision);
}

test "a failed version is asked for again only after a later identity" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    const first = state.begin("a", "v1");
    try std.testing.expect(state.complete(first.job, try testBytes(test_webp), .{ .width = 2, .height = 3 }));
    const next = state.begin("a", "v2");
    // A failure shows the neutral picture rather than an outdated one.
    try std.testing.expect(state.fail(next.job, 4));
    try std.testing.expect(state.revision() == null);
    try std.testing.expectEqual(Decision.keep, state.decide("a", "v2", 4));
    try std.testing.expectEqual(Decision.start, state.decide("a", "v2", 5));
    try std.testing.expect(!state.fail(next.job, 5));
}
