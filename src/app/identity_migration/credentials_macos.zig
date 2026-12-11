//! Reading the retired identity's keychain entries on macOS through the
//! helper the release bundle carries as `Contents/MacOS/dev`, signed with the
//! retired identity's Bundle ID. The keychain lets the code its entries were
//! created by read them without asking the user; the release identity would
//! have to ask, once per entry. This is the calling side and the protocol;
//! the helper itself checks that its caller is the release MetaWork, accepts
//! only the services and account names below, and only reads.
//!
//! Protocol (version 1), one line of JSON each way per entry, over the
//! helper's standard input and output; closing its input ends it:
//!
//!   request   {"version":1,"service":"<service>","account":"<account>"}
//!   response  {"version":1,"status":"found","value":"<base64>"}
//!             {"version":1,"status":"absent"}
//!             {"version":1,"status":"refused"}
//!
//! Without a helper, or when it refuses, the values stay where they are and
//! the owner is left for the user (credentials.ReadError.NeedsUser): the
//! migration never reads them itself, which would ask the user mid-startup.
const std = @import("std");
const native_sdk = @import("native_sdk");
const process_spawn = @import("app_process_spawn");
const account_store = @import("account_credential_store");
const models_ports = @import("product_models_ports");
const credentials = @import("credentials.zig");
const legacy = @import("legacy.zig");

/// The locators MCP makes for the credentials it stores.
const mcp_locator_prefix = "v1/";

pub const protocol_version: u32 = 1;
pub const helper_name = "dev";
pub const max_line_bytes = 64 + 4 * (native_sdk.platform.max_credential_secret_bytes + 2) / 3;

pub const Request = struct {
    version: u32 = protocol_version,
    service: []const u8,
    account: []const u8,
};

pub const Status = enum { found, absent, refused };

pub const Response = struct {
    version: u32 = protocol_version,
    status: Status,
    value: ?[]const u8 = null,
};

/// Only the retired services, and only the account names their owners make.
pub fn allowed(key: credentials.Key) bool {
    if (std.mem.eql(u8, key.service, legacy.account_credential_service))
        return std.mem.eql(u8, key.account, account_store.refresh_token_account) or
            std.mem.eql(u8, key.account, account_store.refresh_in_flight_account);
    if (std.mem.eql(u8, key.service, legacy.models_credential_service))
        return models_ports.validCredentialSlot(key.account);
    if (std.mem.eql(u8, key.service, legacy.mcp_credential_service))
        return hexSuffixed(key.account, mcp_locator_prefix);
    return false;
}

fn hexSuffixed(account: []const u8, prefix: []const u8) bool {
    if (account.len != prefix.len + 32 or !std.mem.startsWith(u8, account, prefix)) return false;
    for (account[prefix.len..]) |byte| if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) return false;
    return true;
}

pub fn encodeRequest(allocator: std.mem.Allocator, key: credentials.Key) ![]u8 {
    const line = try std.json.Stringify.valueAlloc(allocator, Request{ .service = key.service, .account = key.account }, .{});
    defer allocator.free(line);
    return std.mem.concat(allocator, u8, &.{ line, "\n" });
}

/// The value is decoded into `buffer`.
pub fn decodeResponse(allocator: std.mem.Allocator, line: []const u8, buffer: []u8) !?[]const u8 {
    const parsed = try std.json.parseFromSlice(Response, allocator, line, .{ .ignore_unknown_fields = false });
    defer parsed.deinit();
    if (parsed.value.version != protocol_version) return error.UnsupportedVersion;
    return switch (parsed.value.status) {
        .absent => if (parsed.value.value == null) null else error.InvalidResponse,
        .refused => error.Refused,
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
        const request = encodeRequest(self.allocator, key) catch return error.StoreFailed;
        defer self.allocator.free(request);
        const line = transport.exchange_fn(transport.context, request) catch return error.NeedsUser;
        return decodeResponse(self.allocator, line, buffer) catch |err| switch (err) {
            error.Refused => error.NeedsUser,
            else => error.NeedsUser,
        };
    }
};

/// The helper as a child process, started on first use and ended by
/// `deinit`.
pub const ProcessTransport = struct {
    io: std.Io,
    path: []const u8,
    child: ?std.process.Child = null,
    failed: bool = false,
    read_buffer: [max_line_bytes + 1]u8 = undefined,
    reader: ?std.Io.File.Reader = null,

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
        self.reader = null;
        // Responses carry the old values.
        std.crypto.secureZero(u8, &self.read_buffer);
    }

    fn exchange(context: *anyopaque, request: []const u8) anyerror![]const u8 {
        const self: *ProcessTransport = @ptrCast(@alignCast(context));
        if (self.failed) return error.HelperUnavailable;
        errdefer {
            self.failed = true;
            self.deinit();
        }
        if (self.child == null) {
            self.child = try process_spawn.spawn(self.io, .{
                .argv = &.{self.path},
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
                .create_no_window = true,
            });
            self.reader = self.child.?.stdout.?.reader(self.io, &self.read_buffer);
        }
        try self.child.?.stdin.?.writeStreamingAll(self.io, request);
        return self.reader.?.interface.takeDelimiterExclusive('\n');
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

test "identity migration helper protocol accepts only the retired services and their owners' names" {
    try testing.expect(allowed(.{ .service = legacy.account_credential_service, .account = "metask-refresh-token" }));
    try testing.expect(allowed(.{ .service = legacy.models_credential_service, .account = "custom-provider-0123456789abcdef0123456789abcdef" }));
    try testing.expect(allowed(.{ .service = legacy.mcp_credential_service, .account = "v1/0123456789abcdef0123456789abcdef" }));
    try testing.expect(!allowed(.{ .service = legacy.mcp_credential_service, .account = "files/token" }));
    try testing.expect(!allowed(.{ .service = legacy.models_credential_service, .account = "custom-provider-0123456789ABCDEF0123456789abcdef" }));
    try testing.expect(!allowed(.{ .service = legacy.account_credential_service, .account = "custom-provider-0123456789abcdef0123456789abcdef" }));
    try testing.expect(!allowed(.{ .service = "metawork-rm-test.other", .account = "metask-refresh-token" }));
}

test "identity migration helper protocol round trips a request and every response" {
    const a = testing.allocator;
    const request = try encodeRequest(a, .{ .service = legacy.mcp_credential_service, .account = "v1/0123456789abcdef0123456789abcdef" });
    defer a.free(request);
    try testing.expect(std.mem.endsWith(u8, request, "\n"));
    const parsed = try std.json.parseFromSlice(Request, a, request[0 .. request.len - 1], .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("v1/0123456789abcdef0123456789abcdef", parsed.value.account);

    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("secret-value", (try decodeResponse(a, "{\"version\":1,\"status\":\"found\",\"value\":\"c2VjcmV0LXZhbHVl\"}", &buffer)).?);
    try testing.expect(try decodeResponse(a, "{\"version\":1,\"status\":\"absent\"}", &buffer) == null);
    try testing.expectError(error.Refused, decodeResponse(a, "{\"version\":1,\"status\":\"refused\"}", &buffer));
    try testing.expectError(error.UnsupportedVersion, decodeResponse(a, "{\"version\":2,\"status\":\"absent\"}", &buffer));
    try testing.expectError(error.InvalidResponse, decodeResponse(a, "{\"version\":1,\"status\":\"found\"}", &buffer));
}

test "identity migration helper reader leaves every value for the user without a helper or on refusal" {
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
