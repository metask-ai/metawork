//! Product-owned feedback report format. Application supplies the network,
//! the environment facts and the session files; this module decides what a
//! report carries, how it is framed and what the service's answer means.
const std = @import("std");

pub const endpoint = "https://support.metask-ai.com/v1/feedback";
pub const product = "metawork";

pub const Limits = struct {
    pub const description_bytes = 64 * 1024;
    pub const token_bytes = 128;
    pub const request_id_bytes = 256;
    pub const key_min_bytes = 16;
    pub const key_max_bytes = 64;
    pub const response_bytes = 4096;
    pub const report_id_bytes = 64;
    pub const crash_bytes = 8 * 1024;
    /// A staged session, whether one transcript or every file of an export;
    /// a larger session is not attached.
    pub const transcript_bytes = 32 * 1024 * 1024;
    /// The start of a staged file shown before the user confirms.
    pub const preview_bytes = 128 * 1024;
};

pub const Kind = enum { suggestion, @"error", bug };

/// Where an error report's diagnostics came from. Every field is a closed
/// identifier or a number: no message text and no conversation content.
pub const Source = enum { run, connection, crash };

pub const Diagnostics = struct {
    source: Source,
    category: ?[]const u8 = null,
    code: ?[]const u8 = null,
    http_status: ?u16 = null,
    request_id: ?[]const u8 = null,
    attempts: ?u32 = null,
};

pub const Environment = struct {
    version: []const u8,
    build: []const u8,
    os: []const u8,
    os_version: []const u8,
    arch: []const u8,
    agentcore_version: []const u8,
    abi_revision: u32,
};

pub const Report = struct {
    kind: Kind,
    description: []const u8,
    environment: Environment,
    model: ?[]const u8 = null,
    diagnostics: ?Diagnostics = null,
    /// The AgentCore saved session whose export the report carries.
    session_id: ?[]const u8 = null,
};

/// One Renderer request: upload the report, or save it as a local archive
/// when the service cannot take it. The session the user chose to attach was
/// staged under the same key beforehand, one of two ways: `session` names the
/// export AgentCore wrote of the Task's saved session, `transcript_bytes` the
/// projected and redacted transcript of a Task that has none. Nothing else of
/// a session leaves the device, and never a checkpoint.
pub const Delivery = enum { upload, archive };

pub const Submission = struct {
    delivery: Delivery,
    request_id: u64,
    kind: Kind,
    description: []const u8,
    model: ?[]const u8 = null,
    diagnostics: ?Diagnostics = null,
    key: []const u8,
    transcript_bytes: ?u64 = null,
    session: bool = false,
    crash: bool = false,
};

pub const Attachment = struct {
    name: []const u8,
    bytes: []const u8,
};

pub const transcript_name = "transcript.jsonl";
pub const crash_name = "crash.txt";

/// The characters the service accepts in `product`, `version` and
/// `session_id`. Diagnostics identifiers use the same set.
pub fn validToken(value: []const u8, max: usize) bool {
    if (value.len == 0 or value.len > max) return false;
    for (value) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', ':', '+', '@', '/', '-' => {},
        else => return false,
    };
    return true;
}

pub fn validKey(value: []const u8) bool {
    if (value.len < Limits.key_min_bytes or value.len > Limits.key_max_bytes) return false;
    for (value) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

pub const ValidationError = error{InvalidReport};

pub fn validate(report: Report) ValidationError!void {
    if (report.description.len > Limits.description_bytes or !std.unicode.utf8ValidateSlice(report.description))
        return error.InvalidReport;
    if (report.kind != .@"error" and std.mem.trim(u8, report.description, " \t\r\n").len == 0) return error.InvalidReport;
    if (report.model) |model| if (!validToken(model, Limits.token_bytes)) return error.InvalidReport;
    if (report.session_id) |id| if (!validToken(id, Limits.token_bytes)) return error.InvalidReport;
    const diagnostics = report.diagnostics orelse return;
    if (report.kind == .suggestion) return error.InvalidReport;
    for ([_]?[]const u8{ diagnostics.category, diagnostics.code }) |value|
        if (value) |text| if (!validToken(text, Limits.token_bytes)) return error.InvalidReport;
    if (diagnostics.request_id) |text| if (!validToken(text, Limits.request_id_bytes)) return error.InvalidReport;
}

pub fn encodeReport(allocator: std.mem.Allocator, report: Report) (ValidationError || std.mem.Allocator.Error)![]u8 {
    try validate(report);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    writeReport(&output.writer, report) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

fn writeReport(writer: *std.Io.Writer, report: Report) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("kind");
    try json.write(@tagName(report.kind));
    try json.objectField("description");
    try json.write(report.description);
    try json.objectField("client");
    try json.beginObject();
    try json.objectField("product");
    try json.write(product);
    inline for (.{ "version", "build", "os", "os_version", "arch", "agentcore_version" }) |field| {
        try json.objectField(field);
        try json.write(@field(report.environment, field));
    }
    try json.objectField("abi_revision");
    try json.write(report.environment.abi_revision);
    if (report.model) |model| {
        try json.objectField("model");
        try json.write(model);
    }
    try json.endObject();
    if (report.diagnostics) |diagnostics| {
        try json.objectField("diagnostics");
        try json.beginObject();
        try json.objectField("source");
        try json.write(@tagName(diagnostics.source));
        inline for (.{ "category", "code", "http_status", "request_id", "attempts" }) |field| {
            if (@field(diagnostics, field)) |value| {
                try json.objectField(field);
                try json.write(value);
            }
        }
        try json.endObject();
    }
    if (report.session_id) |id| {
        try json.objectField("session_id");
        try json.write(id);
    }
    try json.endObject();
}

/// One `multipart/form-data` body: the report, then each file in order.
/// The boundary is random per report, so no file can contain it by chance.
pub fn multipart(allocator: std.mem.Allocator, boundary: []const u8, report_json: []const u8, attachments: []const Attachment) std.mem.Allocator.Error![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const writer = &output.writer;
    writer.print("--{s}\r\nContent-Disposition: form-data; name=\"report\"\r\nContent-Type: application/json\r\n\r\n{s}\r\n", .{ boundary, report_json }) catch return error.OutOfMemory;
    for (attachments) |attachment| {
        writer.print("--{s}\r\nContent-Disposition: form-data; name=\"attachment\"; filename=\"{s}\"\r\nContent-Type: application/octet-stream\r\n\r\n", .{ boundary, attachment.name }) catch return error.OutOfMemory;
        writer.writeAll(attachment.bytes) catch return error.OutOfMemory;
        writer.writeAll("\r\n") catch return error.OutOfMemory;
    }
    writer.print("--{s}--\r\n", .{boundary}) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

pub const Outcome = enum { sent, too_large, rate_limited, rejected, unavailable };

pub const ReportId = struct {
    bytes: [Limits.report_id_bytes]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const ReportId) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Answer = struct {
    outcome: Outcome,
    id: ?ReportId = null,
};

/// What the service's answer means for the user. Only an accepted report
/// names its id; any other status is the whole fact.
pub fn classify(allocator: std.mem.Allocator, status: u16, body: []const u8) Answer {
    return switch (status) {
        200, 201 => accepted(allocator, body),
        413 => .{ .outcome = .too_large },
        429 => .{ .outcome = .rate_limited },
        400, 415 => .{ .outcome = .rejected },
        else => .{ .outcome = .unavailable },
    };
}

fn accepted(allocator: std.mem.Allocator, body: []const u8) Answer {
    const Body = struct { id: []const u8, duplicate: bool = false };
    const parsed = std.json.parseFromSlice(Body, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return .{ .outcome = .unavailable };
    defer parsed.deinit();
    const id = parsed.value.id;
    if (!validToken(id, Limits.report_id_bytes)) return .{ .outcome = .unavailable };
    var result: ReportId = .{ .len = id.len };
    @memcpy(result.bytes[0..id.len], id);
    return .{ .outcome = .sent, .id = result };
}

/// A stored (uncompressed) zip with the same layout as the service's
/// reproduction bundle: `report.json`, then `files/<name>`.
pub fn archive(allocator: std.mem.Allocator, report_json: []const u8, attachments: []const Attachment) (error{ArchiveTooLarge} || std.mem.Allocator.Error)![]u8 {
    var entries: std.ArrayList(Attachment) = .empty;
    defer entries.deinit(allocator);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try entries.append(allocator, .{ .name = "report.json", .bytes = report_json });
    for (attachments) |attachment| {
        const name = try std.fmt.allocPrint(allocator, "files/{s}", .{attachment.name});
        errdefer allocator.free(name);
        try names.append(allocator, name);
        try entries.append(allocator, .{ .name = name, .bytes = attachment.bytes });
    }

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const writer = &output.writer;
    const offsets = try allocator.alloc(u32, entries.items.len);
    defer allocator.free(offsets);
    const crcs = try allocator.alloc(u32, entries.items.len);
    defer allocator.free(crcs);
    for (entries.items, offsets, crcs) |entry, *offset, *crc| {
        if (entry.bytes.len > std.math.maxInt(u32) or output.written().len > std.math.maxInt(u32)) return error.ArchiveTooLarge;
        offset.* = @intCast(output.written().len);
        crc.* = std.hash.Crc32.hash(entry.bytes);
        writeHeader(writer, 0x04034b50, entry, crc.*, null) catch return error.OutOfMemory;
        writer.writeAll(entry.bytes) catch return error.OutOfMemory;
    }
    const directory_start = output.written().len;
    for (entries.items, offsets, crcs) |entry, offset, crc|
        writeHeader(writer, 0x02014b50, entry, crc, offset) catch return error.OutOfMemory;
    const directory_end = output.written().len;
    if (directory_end > std.math.maxInt(u32)) return error.ArchiveTooLarge;
    const count: u16 = @intCast(entries.items.len);
    writer.writeInt(u32, 0x06054b50, .little) catch return error.OutOfMemory;
    for ([_]u16{ 0, 0, count, count }) |value| writer.writeInt(u16, value, .little) catch return error.OutOfMemory;
    writer.writeInt(u32, @intCast(directory_end - directory_start), .little) catch return error.OutOfMemory;
    writer.writeInt(u32, @intCast(directory_start), .little) catch return error.OutOfMemory;
    writer.writeInt(u16, 0, .little) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

fn writeHeader(writer: *std.Io.Writer, signature: u32, entry: Attachment, crc: u32, central_offset: ?u32) std.Io.Writer.Error!void {
    const size: u32 = @intCast(entry.bytes.len);
    try writer.writeInt(u32, signature, .little);
    if (central_offset != null) try writer.writeInt(u16, 20, .little);
    // Version needed, UTF-8 names, stored, no timestamp.
    for ([_]u16{ 20, 0x0800, 0, 0, 0x21 }) |value| try writer.writeInt(u16, value, .little);
    for ([_]u32{ crc, size, size }) |value| try writer.writeInt(u32, value, .little);
    try writer.writeInt(u16, @intCast(entry.name.len), .little);
    try writer.writeInt(u16, 0, .little);
    if (central_offset) |offset| {
        for ([_]u16{ 0, 0, 0 }) |value| try writer.writeInt(u16, value, .little);
        try writer.writeInt(u32, 0, .little);
        try writer.writeInt(u32, offset, .little);
    }
    try writer.writeAll(entry.name);
}

const testing = std.testing;
const test_environment: Environment = .{
    .version = "0.3.2",
    .build = "development",
    .os = "macos",
    .os_version = "26.1",
    .arch = "aarch64",
    .agentcore_version = "0.18.0",
    .abi_revision = 30,
};

test "feedback report carries environment and closed diagnostics only" {
    const json = try encodeReport(testing.allocator, .{
        .kind = .@"error",
        .description = "",
        .environment = test_environment,
        .model = "glm-5.3",
        .diagnostics = .{ .source = .run, .category = "rate_limited", .code = "rate_limit", .http_status = 429, .request_id = "req-1", .attempts = 3 },
    });
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        \\{"kind":"error","description":"","client":{"product":"metawork","version":"0.3.2","build":"development","os":"macos","os_version":"26.1","arch":"aarch64","agentcore_version":"0.18.0","abi_revision":30,"model":"glm-5.3"},"diagnostics":{"source":"run","category":"rate_limited","code":"rate_limit","http_status":429,"request_id":"req-1","attempts":3}}
    , json);
}

test "feedback report names the saved session whose export it carries" {
    const json = try encodeReport(testing.allocator, .{ .kind = .bug, .description = "wrong file", .environment = test_environment, .session_id = "000001a2431a8119c7b05378" });
    defer testing.allocator.free(json);
    try testing.expect(std.mem.endsWith(u8, json, ",\"session_id\":\"000001a2431a8119c7b05378\"}"));
    try testing.expectError(error.InvalidReport, encodeReport(testing.allocator, .{ .kind = .bug, .description = "wrong file", .environment = test_environment, .session_id = "a b" }));
}

test "feedback report rejects free text in diagnostics and empty user reports" {
    const free_text: Report = .{ .kind = .@"error", .description = "", .environment = test_environment, .diagnostics = .{ .source = .run, .code = "see my file secret.txt" } };
    try testing.expectError(error.InvalidReport, encodeReport(testing.allocator, free_text));
    const empty: Report = .{ .kind = .bug, .description = " \n", .environment = test_environment };
    try testing.expectError(error.InvalidReport, encodeReport(testing.allocator, empty));
    const suggestion_with_diagnostics: Report = .{ .kind = .suggestion, .description = "more themes", .environment = test_environment, .diagnostics = .{ .source = .crash } };
    try testing.expectError(error.InvalidReport, encodeReport(testing.allocator, suggestion_with_diagnostics));
    const invalid_utf8: Report = .{ .kind = .bug, .description = "\xff", .environment = test_environment };
    try testing.expectError(error.InvalidReport, encodeReport(testing.allocator, invalid_utf8));
}

test "feedback keys and tokens accept only the service character set" {
    try testing.expect(validKey("0f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607"));
    try testing.expect(!validKey("short"));
    try testing.expect(!validKey("0f3a5c1e 7b2d 4e8f 9a10 b2c3d4e5f607"));
    try testing.expect(validToken("FB-20261203-ABCDEFGH", Limits.report_id_bytes));
    try testing.expect(!validToken("a\"b", Limits.token_bytes));
    try testing.expect(!validToken("", Limits.token_bytes));
}

test "feedback multipart frames the report and every attachment" {
    const body = try multipart(testing.allocator, "b0", "{}", &.{.{ .name = transcript_name, .bytes = "{\"role\":\"user\"}\n" }});
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("--b0\r\nContent-Disposition: form-data; name=\"report\"\r\nContent-Type: application/json\r\n\r\n{}\r\n" ++
        "--b0\r\nContent-Disposition: form-data; name=\"attachment\"; filename=\"transcript.jsonl\"\r\nContent-Type: application/octet-stream\r\n\r\n{\"role\":\"user\"}\n\r\n" ++
        "--b0--\r\n", body);
}

test "feedback classifies the service answer" {
    const created = classify(testing.allocator, 201, "{\"id\":\"FB-20261203-ABCDEFGH\",\"duplicate\":false}");
    try testing.expectEqual(Outcome.sent, created.outcome);
    try testing.expectEqualStrings("FB-20261203-ABCDEFGH", created.id.?.slice());
    try testing.expectEqual(Outcome.sent, classify(testing.allocator, 200, "{\"id\":\"FB-1\",\"duplicate\":true}").outcome);
    try testing.expectEqual(Outcome.too_large, classify(testing.allocator, 413, "").outcome);
    try testing.expectEqual(Outcome.rate_limited, classify(testing.allocator, 429, "").outcome);
    try testing.expectEqual(Outcome.rejected, classify(testing.allocator, 400, "{\"error\":\"bad\"}").outcome);
    try testing.expectEqual(Outcome.unavailable, classify(testing.allocator, 502, "").outcome);
    try testing.expectEqual(Outcome.unavailable, classify(testing.allocator, 201, "{\"id\":\"<script>\"}").outcome);
    try testing.expectEqual(Outcome.unavailable, classify(testing.allocator, 201, "not json").outcome);
}

test "feedback archive is a stored zip the standard reader extracts" {
    const zip = try archive(testing.allocator, "{\"kind\":\"bug\"}", &.{
        .{ .name = transcript_name, .bytes = "{\"role\":\"user\",\"blocks\":[]}\n" },
        .{ .name = crash_name, .bytes = "\x00\x01\x02" },
    });
    defer testing.allocator.free(zip);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bundle.zip", .data = zip });
    try tmp.dir.createDir(testing.io, "out", .default_dir);
    var out = try tmp.dir.openDir(testing.io, "out", .{});
    defer out.close(testing.io);
    const file = try tmp.dir.openFile(testing.io, "bundle.zip", .{});
    defer file.close(testing.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(testing.io, &buffer);
    try std.zip.extract(out, &reader, .{});
    var read_buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("{\"kind\":\"bug\"}", try out.readFile(testing.io, "report.json", &read_buffer));
    try testing.expectEqualStrings("\x00\x01\x02", try out.readFile(testing.io, "files/crash.txt", &read_buffer));
}
