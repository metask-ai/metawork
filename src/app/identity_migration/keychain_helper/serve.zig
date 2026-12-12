//! What the helper does, apart from the macOS calls (macos.zig): answer one
//! request line at a time from its input until the input ends, reading only
//! the names the protocol allows, and only for the program it was packaged
//! into. Platform-independent, so every platform tests it.
const std = @import("std");
const protocol = @import("identity_migration_helper_protocol");

/// What reading one keychain entry found.
pub const Read = union(enum) {
    /// The value, in the buffer the read was given.
    found: []const u8,
    absent,
    /// Only the user can release it: its access list does not include the
    /// helper, or the keychain is locked.
    refused,
    /// Anything else; the helper stops without answering, and the caller
    /// tries again at its next launch.
    failed,
};

/// The keychain, read-only: one entry by service and account, never a list.
pub const Keychain = struct {
    context: *anyopaque,
    read_fn: *const fn (*anyopaque, service: []const u8, account: []const u8, buffer: []u8) Read,
};

/// The signing identifier of the program this helper was packaged into: the
/// helper's own, without the `.<helper name>` the packager appended. Null
/// when its own identifier does not end that way.
pub fn ownerIdentifier(own: []const u8) ?[]const u8 {
    const suffix = "." ++ protocol.helper_name;
    if (own.len <= suffix.len or !std.mem.endsWith(u8, own, suffix)) return null;
    const owner = own[0 .. own.len - suffix.len];
    return if (plainName(owner)) owner else null;
}

/// The code requirement the caller must satisfy: the owner's identifier,
/// signed by Apple's chain for the helper's own team. Null when a value is
/// not one a requirement may quote, or `buffer` is too small.
pub fn ownerRequirement(buffer: []u8, identifier: []const u8, team: []const u8) ?[]const u8 {
    if (!plainName(identifier) or !plainName(team)) return null;
    return std.fmt.bufPrint(buffer, "identifier \"{s}\" and anchor apple generic and certificate leaf[subject.OU] = \"{s}\"", .{ identifier, team }) catch null;
}

/// Letters, digits, dots and hyphens: what identifiers and team ids are made
/// of, and nothing a requirement would read as syntax.
fn plainName(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-') return false;
    return true;
}

/// The longest request line: names are short, and a longer line is not a
/// request.
pub const max_request_bytes = 1024;

pub const Error = error{
    /// The input sent what is not a request of this version.
    InvalidRequest,
    /// A line longer than any request.
    RequestTooLong,
    /// The keychain failed in a way only a later attempt can tell.
    KeychainFailed,
} || std.Io.Reader.Error || std.Io.Writer.Error || std.mem.Allocator.Error;

/// Answers each request from `input` on `output` until `input` ends. A
/// caller that is not the owner gets `refused` for everything, and so does a
/// name outside the protocol's list; the keychain is then never read.
pub fn serve(allocator: std.mem.Allocator, input: *std.Io.Reader, output: *std.Io.Writer, keychain: Keychain, caller_is_owner: bool) Error!void {
    var value: [protocol.max_secret_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &value);
    while (true) {
        const text = input.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.RequestTooLong,
            error.ReadFailed => return error.ReadFailed,
        } orelse return;
        if (text.len > max_request_bytes) return error.RequestTooLong;
        const request = protocol.decodeRequest(allocator, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidRequest,
        };
        defer request.deinit();
        const service = request.value.service;
        const account = request.value.account;
        const read: Read = if (caller_is_owner and protocol.allowed(service, account))
            keychain.read_fn(keychain.context, service, account, &value)
        else
            .refused;
        const response = switch (read) {
            .found => |bytes| try protocol.encodeResponse(allocator, .found, bytes),
            .absent => try protocol.encodeResponse(allocator, .absent, null),
            .refused => try protocol.encodeResponse(allocator, .refused, null),
            .failed => return error.KeychainFailed,
        };
        defer {
            std.crypto.secureZero(u8, response);
            allocator.free(response);
        }
        try output.writeAll(response);
        try output.flush();
    }
}

const testing = std.testing;
const models_service = protocol.retired_services.models;
const slot = "custom-provider-0123456789abcdef0123456789abcdef";

const FakeKeychain = struct {
    reads: usize = 0,
    answer: Read = .absent,
    fn keychain(self: *FakeKeychain) Keychain {
        return .{ .context = self, .read_fn = read };
    }
    fn read(context: *anyopaque, _: []const u8, _: []const u8, buffer: []u8) Read {
        const self: *FakeKeychain = @ptrCast(@alignCast(context));
        self.reads += 1;
        return switch (self.answer) {
            .found => |bytes| blk: {
                @memcpy(buffer[0..bytes.len], bytes);
                break :blk .{ .found = buffer[0..bytes.len] };
            },
            else => self.answer,
        };
    }
};

fn exchange(input: []const u8, keychain: *FakeKeychain, caller_is_owner: bool, output: *std.Io.Writer.Allocating) Error!void {
    var reader: std.Io.Reader = .fixed(input);
    return serve(testing.allocator, &reader, &output.writer, keychain.keychain(), caller_is_owner);
}

fn requestLine(service: []const u8, account: []const u8) ![]u8 {
    return protocol.encodeRequest(testing.allocator, service, account);
}

const found_line = "{\"version\":1,\"status\":\"found\",\"value\":\"c2VjcmV0LXZhbHVl\"}\n";
const absent_line = "{\"version\":1,\"status\":\"absent\"}\n";
const refused_line = "{\"version\":1,\"status\":\"refused\"}\n";

test "identity migration keychain helper answers each request for its owner and stops at the end of input" {
    const request = try requestLine(models_service, slot);
    defer testing.allocator.free(request);
    const twice = try std.mem.concat(testing.allocator, u8, &.{ request, request });
    defer testing.allocator.free(twice);
    var keychain: FakeKeychain = .{ .answer = .{ .found = "secret-value" } };
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try exchange(twice, &keychain, true, &output);
    try testing.expectEqual(@as(usize, 2), keychain.reads);
    try testing.expectEqualStrings(found_line ++ found_line, output.written());

    for ([_]Read{ .absent, .refused }) |answer| {
        var other: FakeKeychain = .{ .answer = answer };
        var answered: std.Io.Writer.Allocating = .init(testing.allocator);
        defer answered.deinit();
        try exchange(request, &other, true, &answered);
        try testing.expectEqualStrings(if (answer == .absent) absent_line else refused_line, answered.written());
    }
}

test "identity migration keychain helper refuses another caller and other names without reading" {
    var keychain: FakeKeychain = .{ .answer = .{ .found = "secret-value" } };
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    for ([_]struct { service: []const u8, account: []const u8, owner: bool }{
        .{ .service = models_service, .account = slot, .owner = false },
        .{ .service = "com.apple.example", .account = slot, .owner = true },
        .{ .service = models_service, .account = "anything", .owner = true },
        .{ .service = protocol.retired_services.account, .account = slot, .owner = true },
    }) |case| {
        const request = try requestLine(case.service, case.account);
        defer testing.allocator.free(request);
        try exchange(request, &keychain, case.owner, &output);
    }
    try testing.expectEqual(@as(usize, 0), keychain.reads);
    try testing.expectEqualStrings(refused_line ++ refused_line ++ refused_line ++ refused_line, output.written());
}

test "identity migration keychain helper stops without answering what it cannot answer" {
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    const request = try requestLine(models_service, slot);
    defer testing.allocator.free(request);
    var failing: FakeKeychain = .{ .answer = .failed };
    try testing.expectError(error.KeychainFailed, exchange(request, &failing, true, &output));

    var keychain: FakeKeychain = .{};
    const listing = try std.mem.concat(testing.allocator, u8, &.{ request[0 .. request.len - 2], ",\"limit\":\"all\"}\n" });
    defer testing.allocator.free(listing);
    const long = try std.mem.concat(testing.allocator, u8, &.{ "{\"version\":1,\"service\":\"", "x" ** max_request_bytes, "\",\"account\":\"a\"}\n" });
    defer testing.allocator.free(long);
    for ([_][]const u8{
        "not json\n",
        "{\"version\":2,\"service\":\"s\",\"account\":\"a\"}\n",
        // Listing is not part of the protocol.
        listing,
    }) |input| try testing.expectError(error.InvalidRequest, exchange(input, &keychain, true, &output));
    try testing.expectError(error.RequestTooLong, exchange(long, &keychain, true, &output));
    try testing.expectEqual(@as(usize, 0), keychain.reads);
    try testing.expectEqualStrings("", output.written());
}

test "identity migration keychain helper serves only the program it was packaged into" {
    try testing.expectEqualStrings("com.metask.metawork", ownerIdentifier("com.metask.metawork." ++ protocol.helper_name).?);
    try testing.expect(ownerIdentifier("com.metask.metawork") == null);
    try testing.expect(ownerIdentifier("." ++ protocol.helper_name) == null);
    try testing.expect(ownerIdentifier("com.metask.metawork.devtools") == null);
    try testing.expect(ownerIdentifier("com.metask.\"x\"." ++ protocol.helper_name) == null);
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "identifier \"com.metask.metawork\" and anchor apple generic and certificate leaf[subject.OU] = \"Z4T2BLNJ8X\"",
        ownerRequirement(&buffer, "com.metask.metawork", "Z4T2BLNJ8X").?,
    );
    try testing.expect(ownerRequirement(&buffer, "com.metask.metawork", "") == null);
    try testing.expect(ownerRequirement(&buffer, "com.metask.metawork\" or anchor apple \"", "Z4T2BLNJ8X") == null);
    var small: [16]u8 = undefined;
    try testing.expect(ownerRequirement(&small, "com.metask.metawork", "Z4T2BLNJ8X") == null);
}
