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
    /// A staged transcript; larger sessions are exported, not uploaded.
    pub const transcript_bytes = 32 * 1024 * 1024;
    /// One request the service accepts.
    pub const upload_bytes = 64 * 1024 * 1024;
    /// Kept free in a request for the report, its framing and the headers.
    pub const upload_reserve = 256 * 1024;
};

pub const Kind = enum { suggestion, @"error", bug };

/// Where an error report's diagnostics came from. Every field is a closed
/// identifier or a number: no message text and no conversation content.
/// `crash` is a previous run whose fault was recorded; `abnormal_exit` is
/// one that ended without a clean exit and without a fault record, such as
/// a process the system killed.
pub const Source = enum { run, connection, crash, abnormal_exit };

/// How a previous launch that did not exit cleanly ended.
pub const ExitCause = enum {
    /// It left a fault record.
    crash,
    /// It left none, and the user has signed in to the system anew since:
    /// signed out, shut down or restarted, which ends a launch as well.
    session_ended,
    /// It left none, and the user is still signed in as they were: ended
    /// from outside, or gone before it could write one.
    unknown,
};

/// What MetaWork reports a previous exit as on its own, or null when it does
/// not. Only a release reports, and only a release's exit: which build runs
/// now says nothing about the one that ended. Whether the user allows it is
/// asked apart, when the report goes.
pub fn exitSource(running_release: bool, ended_release: bool, cause: ExitCause) ?Source {
    if (!running_release or !ended_release) return null;
    return switch (cause) {
        .crash => .crash,
        .unknown => .abnormal_exit,
        .session_ended => null,
    };
}

pub const Diagnostics = struct {
    source: Source,
    category: ?[]const u8 = null,
    code: ?[]const u8 = null,
    http_status: ?u16 = null,
    request_id: ?[]const u8 = null,
    attempts: ?u32 = null,
};

/// The build a report is about: the running one, or the one that ended.
pub const Environment = struct {
    version: []const u8,
    build: []const u8,
    os: []const u8,
    os_version: []const u8,
    arch: []const u8,
    /// Null when the build that ended is another version, whose AgentCore
    /// nothing left behind names.
    agentcore_version: ?[]const u8,
    abi_revision: ?u32,
};

/// What a report the user sends is about, as identifiers only.
pub const Subject = struct {
    /// This launch's log session, which every log line names.
    log_session: ?[]const u8 = null,
    task_id: ?u64 = null,
    run_id: ?u64 = null,
};

/// Why a report the user sends carries no logs. It is sent all the same.
pub const LogsOmitted = enum {
    /// This launch has no log directory.
    unavailable,
    /// The directory or a file in it could not be read.
    unreadable,
    /// Even the files being written do not fit the report.
    too_large,
    /// There was no memory to pack them.
    failed,
};

pub const Logs = union(enum) {
    /// `complete` is false when a process did not finish writing its log in
    /// time, so its last records may be missing.
    attached: struct { complete: bool },
    omitted: LogsOmitted,
};

pub const Report = struct {
    kind: Kind,
    description: []const u8,
    environment: Environment,
    model: ?[]const u8 = null,
    diagnostics: ?Diagnostics = null,
    subject: Subject = .{},
    /// Only a report the user sends carries logs; null for one MetaWork
    /// sends on its own.
    logs: ?Logs = null,
};

/// One Renderer request: upload the report, or save it as a local archive
/// when the service cannot take it. `transcript_bytes` names the session the
/// user chose to attach, staged under the same key beforehand; only that
/// projected and redacted transcript leaves the device, never a checkpoint.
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
    /// The previous run's crash summary, which only an automatic report
    /// carries.
    crash: bool = false,
    /// Sent by MetaWork on its own, under the user's automatic reporting
    /// setting: no logs, no session and no description.
    automatic: bool = false,
    /// The Task, and Run, the user reported from.
    task_id: ?u64 = null,
    run_id: ?u64 = null,

    /// Whether these fields belong together. An automatic report carries
    /// closed diagnostics or the crash summary and nothing the user wrote or
    /// chose; a crash summary goes only that way.
    pub fn coherent(self: Submission) bool {
        if (self.run_id != null and self.task_id == null) return false;
        if (self.crash and !self.automatic) return false;
        // Only the Host reports a previous run that did not exit cleanly.
        if (self.diagnostics) |diagnostics| if (diagnostics.source == .crash or diagnostics.source == .abnormal_exit) return false;
        if (!self.automatic) return true;
        return self.delivery == .upload and self.kind == .@"error" and self.description.len == 0 and
            self.transcript_bytes == null and self.task_id == null and
            (self.crash or self.diagnostics != null);
    }
};

pub const Attachment = struct {
    name: []const u8,
    bytes: []const u8,
};

pub const transcript_name = "transcript.jsonl";
pub const crash_name = "crash.txt";
pub const logs_name = "logs.zip";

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
    if (report.subject.log_session) |session| if (!validToken(session, Limits.token_bytes)) return error.InvalidReport;
    if (report.subject.run_id != null and report.subject.task_id == null) return error.InvalidReport;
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
    inline for (.{ "version", "build", "os", "os_version", "arch" }) |field| {
        try json.objectField(field);
        try json.write(@field(report.environment, field));
    }
    inline for (.{ "agentcore_version", "abi_revision" }) |field| if (@field(report.environment, field)) |value| {
        try json.objectField(field);
        try json.write(value);
    };
    if (report.model) |model| {
        try json.objectField("model");
        try json.write(model);
    }
    if (report.subject.log_session) |session| {
        try json.objectField("log_session");
        try json.write(session);
    }
    inline for (.{ "task_id", "run_id" }) |field| if (@field(report.subject, field)) |id| {
        var digits: [20]u8 = undefined;
        try json.objectField(field);
        try json.write(std.fmt.bufPrint(&digits, "{d}", .{id}) catch unreachable);
    };
    if (report.logs) |logs| {
        try json.objectField("logs");
        try json.beginObject();
        try json.objectField("state");
        try json.write(@tagName(logs));
        switch (logs) {
            .attached => |attached| {
                try json.objectField("complete");
                try json.write(attached.complete);
            },
            .omitted => |reason| {
                try json.objectField("reason");
                try json.write(@tagName(reason));
            },
        }
        try json.endObject();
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
        writeHeader(writer, local_header, .stored(entry, crc.*), null) catch return error.OutOfMemory;
        writer.writeAll(entry.bytes) catch return error.OutOfMemory;
    }
    const directory_start = output.written().len;
    for (entries.items, offsets, crcs) |entry, offset, crc|
        writeHeader(writer, central_header, .stored(entry, crc), offset) catch return error.OutOfMemory;
    const directory_end = output.written().len;
    if (directory_end > std.math.maxInt(u32)) return error.ArchiveTooLarge;
    writeEnd(writer, entries.items.len, directory_start, directory_end) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

/// `logs.zip`: log files added one after another and compressed through
/// one compressor straight into the zip. Adding stops with TooLarge once
/// the finished zip would pass `limit`.
pub const LogZip = struct {
    const flate = std.compress.flate;
    const Entry = struct { header: ZipHeader, offset: u32 };

    allocator: std.mem.Allocator,
    limit: u64,
    output: std.Io.Writer.Allocating,
    window: []u8,
    compressor: *flate.Compress,
    entries: std.ArrayList(Entry) = .empty,
    /// The central directory and end record still to be written.
    trailer: u64 = end_record_bytes,

    pub fn init(allocator: std.mem.Allocator, limit: u64) std.mem.Allocator.Error!LogZip {
        var output = try std.Io.Writer.Allocating.initCapacity(allocator, 64 * 1024);
        errdefer output.deinit();
        const window = try allocator.alloc(u8, flate.max_window_len);
        errdefer allocator.free(window);
        return .{ .allocator = allocator, .limit = limit, .output = output, .window = window, .compressor = try allocator.create(flate.Compress) };
    }

    pub fn deinit(self: *LogZip) void {
        for (self.entries.items) |entry| self.allocator.free(entry.header.name);
        self.entries.deinit(self.allocator);
        self.allocator.destroy(self.compressor);
        self.allocator.free(self.window);
        self.output.deinit();
    }

    pub fn add(self: *LogZip, name: []const u8, bytes: []const u8) (error{TooLarge} || std.mem.Allocator.Error)!void {
        if (bytes.len > std.math.maxInt(u32) or name.len > std.math.maxInt(u16) or
            self.entries.items.len == std.math.maxInt(u16) or self.output.written().len > std.math.maxInt(u32))
            return error.TooLarge;
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        const offset = self.output.written().len;
        const writer = &self.output.writer;
        // The CRC and the sizes are filled in once the file is compressed.
        var header: ZipHeader = .{ .name = owned, .deflated = true, .crc = 0, .compressed = 0, .size = 0 };
        writeHeader(writer, local_header, header, null) catch return error.OutOfMemory;
        const start = self.output.written().len;
        self.compressor.* = flate.Compress.init(writer, self.window, .raw, .default) catch return error.OutOfMemory;
        self.compressor.writer.writeAll(bytes) catch return error.OutOfMemory;
        self.compressor.finish() catch return error.OutOfMemory;
        const compressed = self.output.written().len - start;
        const trailer = self.trailer + central_header_bytes + name.len;
        if (self.output.written().len + trailer > self.limit or compressed > std.math.maxInt(u32)) return error.TooLarge;
        header.crc = std.hash.Crc32.hash(bytes);
        header.compressed = @intCast(compressed);
        header.size = @intCast(bytes.len);
        const local = self.output.written()[offset..];
        std.mem.writeInt(u32, local[14..18], header.crc, .little);
        std.mem.writeInt(u32, local[18..22], header.compressed, .little);
        std.mem.writeInt(u32, local[22..26], header.size, .little);
        self.entries.appendAssumeCapacity(.{ .header = header, .offset = @intCast(offset) });
        self.trailer = trailer;
    }

    /// The finished zip, which the caller frees.
    pub fn finish(self: *LogZip) (error{TooLarge} || std.mem.Allocator.Error)![]u8 {
        const writer = &self.output.writer;
        const directory_start = self.output.written().len;
        for (self.entries.items) |entry|
            writeHeader(writer, central_header, entry.header, entry.offset) catch return error.OutOfMemory;
        const directory_end = self.output.written().len;
        if (directory_end > std.math.maxInt(u32)) return error.TooLarge;
        writeEnd(writer, self.entries.items.len, directory_start, directory_end) catch return error.OutOfMemory;
        return self.output.toOwnedSlice();
    }
};

/// The room left for `logs.zip` in one request of at most `limit` bytes
/// beside the report and the other attachments.
pub fn logRoom(limit: u64, other_attachments: u64) u64 {
    return limit -| Limits.upload_reserve -| other_attachments;
}

const local_header = 0x04034b50;
const central_header = 0x02014b50;
const central_header_bytes = 46;
const end_record_bytes = 22;

const ZipHeader = struct {
    name: []const u8,
    deflated: bool = false,
    crc: u32,
    compressed: u32,
    size: u32,

    fn stored(entry: Attachment, crc: u32) ZipHeader {
        const size: u32 = @intCast(entry.bytes.len);
        return .{ .name = entry.name, .crc = crc, .compressed = size, .size = size };
    }
};

fn writeHeader(writer: *std.Io.Writer, signature: u32, header: ZipHeader, central_offset: ?u32) std.Io.Writer.Error!void {
    try writer.writeInt(u32, signature, .little);
    if (central_offset != null) try writer.writeInt(u16, 20, .little);
    // Version needed, UTF-8 names, stored or deflated, no timestamp.
    for ([_]u16{ 20, 0x0800, if (header.deflated) 8 else 0, 0, 0x21 }) |value| try writer.writeInt(u16, value, .little);
    for ([_]u32{ header.crc, header.compressed, header.size }) |value| try writer.writeInt(u32, value, .little);
    try writer.writeInt(u16, @intCast(header.name.len), .little);
    try writer.writeInt(u16, 0, .little);
    if (central_offset) |offset| {
        for ([_]u16{ 0, 0, 0 }) |value| try writer.writeInt(u16, value, .little);
        try writer.writeInt(u32, 0, .little);
        try writer.writeInt(u32, offset, .little);
    }
    try writer.writeAll(header.name);
}

fn writeEnd(writer: *std.Io.Writer, count: usize, directory_start: usize, directory_end: usize) std.Io.Writer.Error!void {
    try writer.writeInt(u32, 0x06054b50, .little);
    for ([_]u16{ 0, 0, @intCast(count), @intCast(count) }) |value| try writer.writeInt(u16, value, .little);
    try writer.writeInt(u32, @intCast(directory_end - directory_start), .little);
    try writer.writeInt(u32, @intCast(directory_start), .little);
    try writer.writeInt(u16, 0, .little);
}

const testing = std.testing;
const test_environment: Environment = .{
    .version = "0.3.2",
    .build = "development",
    .os = "macos",
    .os_version = "26.1",
    .arch = "aarch64",
    .agentcore_version = "0.20.0",
    .abi_revision = 31,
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
        \\{"kind":"error","description":"","client":{"product":"metawork","version":"0.3.2","build":"development","os":"macos","os_version":"26.1","arch":"aarch64","agentcore_version":"0.20.0","abi_revision":31,"model":"glm-5.3"},"diagnostics":{"source":"run","category":"rate_limited","code":"rate_limit","http_status":429,"request_id":"req-1","attempts":3}}
    , json);
}

test "a previous exit is reported for a release alone, as a crash or as an exit nobody can explain" {
    for (std.enums.values(ExitCause)) |cause| for ([_]bool{ false, true }) |running| for ([_]bool{ false, true }) |ended| {
        const expected: ?Source = if (!running or !ended) null else switch (cause) {
            .crash => .crash,
            .unknown => .abnormal_exit,
            .session_ended => null,
        };
        try testing.expectEqual(expected, exitSource(running, ended, cause));
    };
}

test "a report on another version leaves out the AgentCore nobody can name" {
    var environment = test_environment;
    environment.agentcore_version = null;
    environment.abi_revision = null;
    const json = try encodeReport(testing.allocator, .{ .kind = .@"error", .description = "", .environment = environment, .diagnostics = .{ .source = .crash } });
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        \\{"kind":"error","description":"","client":{"product":"metawork","version":"0.3.2","build":"development","os":"macos","os_version":"26.1","arch":"aarch64"},"diagnostics":{"source":"crash"}}
    , json);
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
    const bundle = try archive(testing.allocator, "{\"kind\":\"bug\"}", &.{
        .{ .name = transcript_name, .bytes = "{\"role\":\"user\",\"blocks\":[]}\n" },
        .{ .name = crash_name, .bytes = "\x00\x01\x02" },
    });
    defer testing.allocator.free(bundle);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bundle.zip", .data = bundle });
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

test "a report the user sends names the launch, the Task and Run, and what became of the logs" {
    const attached = try encodeReport(testing.allocator, .{
        .kind = .bug,
        .description = "wrong file",
        .environment = test_environment,
        .subject = .{ .log_session = "0123456789abcdef0123456789abcdef", .task_id = 3, .run_id = 7 },
        .logs = .{ .attached = .{ .complete = false } },
    });
    defer testing.allocator.free(attached);
    try testing.expect(std.mem.indexOf(u8, attached, "\"abi_revision\":31,\"log_session\":\"0123456789abcdef0123456789abcdef\",\"task_id\":\"3\",\"run_id\":\"7\",\"logs\":{\"state\":\"attached\",\"complete\":false}}") != null);
    const omitted = try encodeReport(testing.allocator, .{
        .kind = .suggestion,
        .description = "more themes",
        .environment = test_environment,
        .logs = .{ .omitted = .unreadable },
    });
    defer testing.allocator.free(omitted);
    try testing.expect(std.mem.indexOf(u8, omitted, "\"logs\":{\"state\":\"omitted\",\"reason\":\"unreadable\"}}") != null);
    try testing.expect(std.mem.indexOf(u8, omitted, "task_id") == null);
    const run_without_task: Report = .{ .kind = .bug, .description = "x", .environment = test_environment, .subject = .{ .run_id = 7 } };
    try testing.expectError(error.InvalidReport, encodeReport(testing.allocator, run_without_task));
    const free_session: Report = .{ .kind = .bug, .description = "x", .environment = test_environment, .subject = .{ .log_session = "a b" } };
    try testing.expectError(error.InvalidReport, encodeReport(testing.allocator, free_session));
}

test "an automatic report carries closed diagnostics or the crash summary and nothing the user chose" {
    const key = "0f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607";
    const run_error: Submission = .{ .delivery = .upload, .request_id = 1, .kind = .@"error", .description = "", .key = key, .automatic = true, .diagnostics = .{ .source = .run } };
    try testing.expect(run_error.coherent());
    const crash: Submission = .{ .delivery = .upload, .request_id = 1, .kind = .@"error", .description = "", .key = key, .automatic = true, .crash = true };
    try testing.expect(crash.coherent());
    var changed = run_error;
    changed.description = "words";
    try testing.expect(!changed.coherent());
    changed = run_error;
    changed.transcript_bytes = 10;
    try testing.expect(!changed.coherent());
    changed = run_error;
    changed.task_id = 3;
    try testing.expect(!changed.coherent());
    changed = run_error;
    changed.delivery = .archive;
    try testing.expect(!changed.coherent());
    changed = run_error;
    changed.diagnostics = null;
    try testing.expect(!changed.coherent());
    // Only the Host reports a crash or an abnormal exit.
    changed = run_error;
    changed.diagnostics = .{ .source = .abnormal_exit };
    try testing.expect(!changed.coherent());
    // The crash summary goes only automatically, and a Run needs its Task.
    var user: Submission = .{ .delivery = .upload, .request_id = 1, .kind = .bug, .description = "x", .key = key, .task_id = 3, .run_id = 7 };
    try testing.expect(user.coherent());
    user.crash = true;
    try testing.expect(!user.coherent());
    user.crash = false;
    user.task_id = null;
    try testing.expect(!user.coherent());
}

fn extractTo(dir: std.Io.Dir, bytes: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = "bundle.zip", .data = bytes });
    try dir.createDir(testing.io, "out", .default_dir);
    var out = try dir.openDir(testing.io, "out", .{});
    defer out.close(testing.io);
    const file = try dir.openFile(testing.io, "bundle.zip", .{});
    defer file.close(testing.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(testing.io, &buffer);
    try std.zip.extract(out, &reader, .{});
}

test "log files go into logs.zip in the order given, compressed through one compressor" {
    const newest = "{\"event\":\"app.started\"}\n" ** 200;
    const older = "{\"event\":\"app.exited\"}\n" ** 50;
    var logs = try LogZip.init(testing.allocator, 1024 * 1024);
    defer logs.deinit();
    try logs.add("ui.log", newest);
    try logs.add("execution.8.log", "");
    try logs.add("ui.1765000000000.42.0.log", older);
    const bytes = try logs.finish();
    defer testing.allocator.free(bytes);
    try testing.expect(bytes.len < newest.len / 4);
    // Entries keep their order in the zip.
    const first = std.mem.indexOf(u8, bytes, "ui.log").?;
    const second = std.mem.indexOf(u8, bytes, "execution.8.log").?;
    const third = std.mem.indexOf(u8, bytes, "ui.1765000000000.42.0.log").?;
    try testing.expect(first < second and second < third);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try extractTo(tmp.dir, bytes);
    const extracted = try tmp.dir.readFileAlloc(testing.io, "out/ui.log", testing.allocator, .unlimited);
    defer testing.allocator.free(extracted);
    try testing.expectEqualStrings(newest, extracted);
    var buffer: [2048]u8 = undefined;
    try testing.expectEqualStrings(older, try tmp.dir.readFile(testing.io, "out/ui.1765000000000.42.0.log", &buffer));
    try testing.expectEqualStrings("", try tmp.dir.readFile(testing.io, "out/execution.8.log", &buffer));
}

test "logs.zip stops at its limit, which leaves room for the report and its other files" {
    var logs = try LogZip.init(testing.allocator, 256);
    defer logs.deinit();
    try logs.add("ui.log", "small\n");
    var noise: [4096]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(7);
    prng.random().bytes(&noise);
    try testing.expectError(error.TooLarge, logs.add("ui.1.1.0.log", &noise));
    try testing.expectEqual(@as(u64, 10 * 1024 * 1024), logRoom(64 * 1024 * 1024, 54 * 1024 * 1024 - Limits.upload_reserve));
    try testing.expectEqual(@as(u64, 0), logRoom(64 * 1024 * 1024, 64 * 1024 * 1024));
}
