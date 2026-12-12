//! The protocol between the identity migration and the macOS helper that
//! reads the retired identity's keychain entries (keychain_helper/), one
//! definition for both sides: the caller (credentials_macos.zig) builds
//! requests and reads answers with it, the helper reads requests and builds
//! answers with it, and both accept the same names.
//!
//! Version 1, one line of JSON each way per entry, over the helper's
//! standard input and output; closing its input ends it:
//!
//!   request   {"version":1,"service":"<service>","account":"<account>"}
//!   response  {"version":1,"status":"found","value":"<base64>"}
//!             {"version":1,"status":"absent"}
//!             {"version":1,"status":"refused"}
//!
//! `refused` means the value can be read only with the user's consent, or
//! the helper does not serve this caller or this name. A helper that cannot
//! answer at all writes nothing more and exits.
const std = @import("std");
const account_store = @import("account_credential_store");
const models_ports = @import("product_models_ports");
const legacy = @import("legacy.zig");

pub const version: u32 = 1;
/// The helper's file name in `Contents/MacOS`, and the last label of its
/// signing identifier: the packager signs an embedded program as
/// `<Bundle ID>.<name>`, so the release bundle's helper is signed as the
/// retired identity, whose keychain entries it can then read.
pub const helper_name = "dev";
/// The longest value a credential holds (the Native SDK's limit).
pub const max_secret_bytes: usize = 5 * 512;
/// The longest line either side writes.
pub const max_line_bytes = 64 + 4 * (max_secret_bytes + 2) / 3;

/// The locators MCP makes for the credentials it stores.
const mcp_locator_prefix = "v1/";

/// The services the helper reads: those the retired identity named.
pub const retired_services = struct {
    pub const account = legacy.account_credential_service;
    pub const models = legacy.models_credential_service;
    pub const mcp = legacy.mcp_credential_service;
};

pub const Request = struct {
    version: u32 = version,
    service: []const u8,
    account: []const u8,
};

pub const Status = enum { found, absent, refused };

pub const Response = struct {
    version: u32 = version,
    status: Status,
    value: ?[]const u8 = null,
};

/// Only the retired services, and only the account names their owners make.
pub fn allowed(service: []const u8, account: []const u8) bool {
    if (std.mem.eql(u8, service, legacy.account_credential_service))
        return std.mem.eql(u8, account, account_store.refresh_token_account) or
            std.mem.eql(u8, account, account_store.refresh_in_flight_account);
    if (std.mem.eql(u8, service, legacy.models_credential_service))
        return models_ports.validCredentialSlot(account);
    if (std.mem.eql(u8, service, legacy.mcp_credential_service))
        return hexSuffixed(account, mcp_locator_prefix);
    return false;
}

fn hexSuffixed(account: []const u8, prefix: []const u8) bool {
    if (account.len != prefix.len + 32 or !std.mem.startsWith(u8, account, prefix)) return false;
    for (account[prefix.len..]) |byte| if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) return false;
    return true;
}

pub fn encodeRequest(allocator: std.mem.Allocator, service: []const u8, account: []const u8) ![]u8 {
    return line(allocator, Request{ .service = service, .account = account });
}

/// A request this version can read, or an error. The strings borrow the
/// returned value's arena.
pub fn decodeRequest(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(Request) {
    const parsed = try std.json.parseFromSlice(Request, allocator, text, .{ .ignore_unknown_fields = false });
    errdefer parsed.deinit();
    if (parsed.value.version != version) return error.UnsupportedVersion;
    return parsed;
}

/// `value` is present only when found.
pub fn encodeResponse(allocator: std.mem.Allocator, status: Status, value: ?[]const u8) ![]u8 {
    std.debug.assert((status == .found) == (value != null));
    var encoded: ?[]u8 = null;
    defer if (encoded) |bytes| {
        std.crypto.secureZero(u8, bytes);
        allocator.free(bytes);
    };
    if (value) |bytes| {
        const encoder = std.base64.standard.Encoder;
        encoded = try allocator.alloc(u8, encoder.calcSize(bytes.len));
        _ = encoder.encode(encoded.?, bytes);
    }
    return line(allocator, Response{ .status = status, .value = encoded });
}

/// The value of a response, decoded into `buffer`; null when absent.
pub fn decodeResponse(allocator: std.mem.Allocator, text: []const u8, buffer: []u8) !?[]const u8 {
    const parsed = try std.json.parseFromSlice(Response, allocator, text, .{ .ignore_unknown_fields = false });
    defer parsed.deinit();
    if (parsed.value.version != version) return error.UnsupportedVersion;
    return switch (parsed.value.status) {
        .absent => if (parsed.value.value == null) null else error.InvalidResponse,
        .refused => if (parsed.value.value == null) error.Refused else error.InvalidResponse,
        .found => blk: {
            const encoded = parsed.value.value orelse return error.InvalidResponse;
            const decoder = std.base64.standard.Decoder;
            const size = decoder.calcSizeForSlice(encoded) catch return error.InvalidResponse;
            if (size == 0 or size > buffer.len) return error.InvalidResponse;
            decoder.decode(buffer[0..size], encoded) catch return error.InvalidResponse;
            break :blk buffer[0..size];
        },
    };
}

fn line(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

const testing = std.testing;

test "identity migration helper protocol accepts only the retired services and their owners' names" {
    try testing.expect(allowed(legacy.account_credential_service, "metask-refresh-token"));
    try testing.expect(allowed(legacy.account_credential_service, "metask-refresh-in-flight"));
    try testing.expect(allowed(legacy.models_credential_service, "custom-provider-0123456789abcdef0123456789abcdef"));
    try testing.expect(allowed(legacy.mcp_credential_service, "v1/0123456789abcdef0123456789abcdef"));
    try testing.expect(!allowed(legacy.mcp_credential_service, "files/token"));
    try testing.expect(!allowed(legacy.mcp_credential_service, "v1/0123456789abcdef0123456789abcde"));
    try testing.expect(!allowed(legacy.models_credential_service, "custom-provider-0123456789ABCDEF0123456789abcdef"));
    try testing.expect(!allowed(legacy.account_credential_service, "custom-provider-0123456789abcdef0123456789abcdef"));
    try testing.expect(!allowed("metawork-rm-test.other", "metask-refresh-token"));
}

test "identity migration helper protocol round trips every request and response" {
    const a = testing.allocator;
    const request = try encodeRequest(a, legacy.mcp_credential_service, "v1/0123456789abcdef0123456789abcdef");
    defer a.free(request);
    try testing.expect(std.mem.endsWith(u8, request, "\n"));
    const parsed = try decodeRequest(a, request[0 .. request.len - 1]);
    defer parsed.deinit();
    try testing.expectEqualStrings(legacy.mcp_credential_service, parsed.value.service);
    try testing.expectEqualStrings("v1/0123456789abcdef0123456789abcdef", parsed.value.account);
    try testing.expectError(error.UnsupportedVersion, decodeRequest(a, "{\"version\":2,\"service\":\"s\",\"account\":\"a\"}"));
    if (decodeRequest(a, "{\"version\":1,\"service\":\"s\",\"account\":\"a\",\"list\":true}")) |unexpected| {
        unexpected.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}

    var buffer: [64]u8 = undefined;
    for ([_]struct { status: Status, value: ?[]const u8 }{
        .{ .status = .found, .value = "secret-value" },
        .{ .status = .absent, .value = null },
        .{ .status = .refused, .value = null },
    }) |case| {
        const response = try encodeResponse(a, case.status, case.value);
        defer a.free(response);
        try testing.expect(std.mem.endsWith(u8, response, "\n"));
        const text = response[0 .. response.len - 1];
        switch (case.status) {
            .found => try testing.expectEqualStrings("secret-value", (try decodeResponse(a, text, &buffer)).?),
            .absent => try testing.expect(try decodeResponse(a, text, &buffer) == null),
            .refused => try testing.expectError(error.Refused, decodeResponse(a, text, &buffer)),
        }
    }
    try testing.expectEqualStrings("secret-value", (try decodeResponse(a, "{\"version\":1,\"status\":\"found\",\"value\":\"c2VjcmV0LXZhbHVl\"}", &buffer)).?);
    try testing.expectError(error.UnsupportedVersion, decodeResponse(a, "{\"version\":2,\"status\":\"absent\"}", &buffer));
    try testing.expectError(error.InvalidResponse, decodeResponse(a, "{\"version\":1,\"status\":\"found\"}", &buffer));
    try testing.expectError(error.InvalidResponse, decodeResponse(a, "{\"version\":1,\"status\":\"refused\",\"value\":\"c2VjcmV0\"}", &buffer));
}

test "identity migration helper protocol fits the largest value in one line" {
    const a = testing.allocator;
    const value = [_]u8{0xff} ** max_secret_bytes;
    const response = try encodeResponse(a, .found, &value);
    defer a.free(response);
    try testing.expect(response.len <= max_line_bytes + 1);
}
