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
    /// The log files a report carries, before compression.
    pub const log_bytes = 50 * 1024 * 1024;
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
    /// setting: no account, no logs, no session and no description.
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

/// One file in a zip: stored as is, or as a raw deflate stream of `size`
/// bytes whose CRC-32 is `crc`.
pub const ZipEntry = struct {
    name: []const u8,
    data: []const u8,
    deflated: bool = false,
    crc: u32,
    size: u64,

    pub fn stored(name: []const u8, bytes: []const u8) ZipEntry {
        return .{ .name = name, .data = bytes, .crc = std.hash.Crc32.hash(bytes), .size = bytes.len };
    }

    /// The bytes the entry takes in a zip, both of its headers included.
    pub fn footprint(self: ZipEntry) u64 {
        return zip_local_header + zip_central_header + 2 * self.name.len + self.data.len;
    }
};

const zip_local_header = 30;
const zip_central_header = 46;
const zip_end_record = 22;

/// `bytes` compressed as one zip entry. Its `data` is the caller's to free.
pub fn deflate(allocator: std.mem.Allocator, name: []const u8, bytes: []const u8) std.mem.Allocator.Error!ZipEntry {
    const flate = std.compress.flate;
    var output = try std.Io.Writer.Allocating.initCapacity(allocator, @max(64, bytes.len / 8));
    defer output.deinit();
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    const compressor = try allocator.create(flate.Compress);
    defer allocator.destroy(compressor);
    compressor.* = flate.Compress.init(&output.writer, window, .raw, .default) catch return error.OutOfMemory;
    compressor.writer.writeAll(bytes) catch return error.OutOfMemory;
    compressor.finish() catch return error.OutOfMemory;
    return .{ .name = name, .data = try output.toOwnedSlice(), .deflated = true, .crc = std.hash.Crc32.hash(bytes), .size = bytes.len };
}

pub fn zipSize(entries: []const ZipEntry) u64 {
    var total: u64 = zip_end_record;
    for (entries) |entry| total += entry.footprint();
    return total;
}

/// A zip of `entries` in order, without timestamps.
pub fn zip(allocator: std.mem.Allocator, entries: []const ZipEntry) (error{ArchiveTooLarge} || std.mem.Allocator.Error)![]u8 {
    const total = zipSize(entries);
    if (entries.len > std.math.maxInt(u16) or total > std.math.maxInt(u32)) return error.ArchiveTooLarge;
    for (entries) |entry| if (entry.size > std.math.maxInt(u32) or entry.name.len > std.math.maxInt(u16)) return error.ArchiveTooLarge;
    var output = try std.Io.Writer.Allocating.initCapacity(allocator, @intCast(total));
    defer output.deinit();
    const writer = &output.writer;
    const offsets = try allocator.alloc(u32, entries.len);
    defer allocator.free(offsets);
    for (entries, offsets) |entry, *offset| {
        offset.* = @intCast(output.written().len);
        writeHeader(writer, 0x04034b50, entry, null) catch return error.OutOfMemory;
        writer.writeAll(entry.data) catch return error.OutOfMemory;
    }
    const directory_start = output.written().len;
    for (entries, offsets) |entry, offset|
        writeHeader(writer, 0x02014b50, entry, offset) catch return error.OutOfMemory;
    const directory_end = output.written().len;
    const count: u16 = @intCast(entries.len);
    writer.writeInt(u32, 0x06054b50, .little) catch return error.OutOfMemory;
    for ([_]u16{ 0, 0, count, count }) |value| writer.writeInt(u16, value, .little) catch return error.OutOfMemory;
    writer.writeInt(u32, @intCast(directory_end - directory_start), .little) catch return error.OutOfMemory;
    writer.writeInt(u32, @intCast(directory_start), .little) catch return error.OutOfMemory;
    writer.writeInt(u16, 0, .little) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

/// A stored (uncompressed) zip with the same layout as the service's
/// reproduction bundle: `report.json`, then `files/<name>`.
pub fn archive(allocator: std.mem.Allocator, report_json: []const u8, attachments: []const Attachment) (error{ArchiveTooLarge} || std.mem.Allocator.Error)![]u8 {
    const entries = try allocator.alloc(ZipEntry, attachments.len + 1);
    defer allocator.free(entries);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    entries[0] = .stored("report.json", report_json);
    for (attachments, entries[1..]) |attachment, *entry| {
        const name = try std.fmt.allocPrint(allocator, "files/{s}", .{attachment.name});
        names.append(allocator, name) catch |err| {
            allocator.free(name);
            return err;
        };
        entry.* = .stored(name, attachment.bytes);
    }
    return zip(allocator, entries);
}

fn writeHeader(writer: *std.Io.Writer, signature: u32, entry: ZipEntry, central_offset: ?u32) std.Io.Writer.Error!void {
    try writer.writeInt(u32, signature, .little);
    if (central_offset != null) try writer.writeInt(u16, 20, .little);
    // Version needed, UTF-8 names, stored or deflated, no timestamp.
    for ([_]u16{ 20, 0x0800, if (entry.deflated) 8 else 0, 0, 0x21 }) |value| try writer.writeInt(u16, value, .little);
    for ([_]u32{ entry.crc, @intCast(entry.data.len), @intCast(entry.size) }) |value| try writer.writeInt(u32, value, .little);
    try writer.writeInt(u16, @intCast(entry.name.len), .little);
    try writer.writeInt(u16, 0, .little);
    if (central_offset) |offset| {
        for ([_]u16{ 0, 0, 0 }) |value| try writer.writeInt(u16, value, .little);
        try writer.writeInt(u32, 0, .little);
        try writer.writeInt(u32, offset, .little);
    }
    try writer.writeAll(entry.name);
}

/// One file in the log directory, as Application listed it.
pub const LogFile = struct {
    name: []const u8,
    bytes: u64,
    /// The last write; newer files go first.
    modified_ns: i96,
    /// A rotated archive. The others are the files a process writes, or
    /// wrote last before it ended.
    archive: bool,
};

pub const LogPlan = struct {
    /// Indices into the listing in the order they go into the report; the
    /// first `kept` go in.
    order: []usize,
    kept: usize,

    pub fn files(self: LogPlan) []const usize {
        return self.order[0..self.kept];
    }

    pub fn omitted(self: LogPlan) usize {
        return self.order.len - self.kept;
    }

    pub fn deinit(self: LogPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.order);
    }
};

/// Which log files a report carries, in order: the files processes write
/// first, then archives from the newest, within `Limits.log_bytes` before
/// compression. The archives left out are the oldest. Null when the files
/// being written alone exceed it.
pub fn planLogs(allocator: std.mem.Allocator, listing: []const LogFile) std.mem.Allocator.Error!?LogPlan {
    const order = try allocator.alloc(usize, listing.len);
    for (order, 0..) |*index, value| index.* = value;
    std.mem.sort(usize, order, listing, goesBefore);
    var total: u64 = 0;
    var kept: usize = 0;
    for (order) |index| {
        const file = listing[index];
        if (file.bytes > Limits.log_bytes - total) {
            if (file.archive) break;
            allocator.free(order);
            return null;
        }
        total += file.bytes;
        kept += 1;
    }
    return .{ .order = order, .kept = kept };
}

fn goesBefore(listing: []const LogFile, a: usize, b: usize) bool {
    const left = listing[a];
    const right = listing[b];
    if (left.archive != right.archive) return !left.archive;
    if (left.modified_ns != right.modified_ns) return left.modified_ns > right.modified_ns;
    return std.mem.order(u8, left.name, right.name) == .lt;
}

/// How far a process got writing its log before a report was packed.
pub const Flushed = enum {
    /// Everything it had recorded when the report was asked for is on disk.
    complete,
    /// It did not finish in time, so its last records may be missing.
    timed_out,
    /// No execution process was running, so none had anything to write.
    not_running,
    /// The process keeps no log.
    unavailable,
};

pub const LogBundle = struct {
    /// This launch's log session.
    session: []const u8,
    ui: Flushed,
    execution: Flushed,
    /// The facts every log file's startup header records, as a JSON object.
    system: []const u8,
    /// Files the plan left out for size.
    omitted: usize,

    pub fn complete(self: LogBundle) bool {
        return self.ui == .complete and (self.execution == .complete or self.execution == .not_running);
    }
};

/// A compressed log file, and whether it is an archive the bundle may leave
/// out for room.
pub const LogEntry = struct { entry: ZipEntry, archive: bool };

const manifest_bytes = 512;

/// The room left for `logs.zip` in one request beside the other attachments.
pub fn logRoom(other_attachments: u64) u64 {
    return (Limits.upload_bytes - Limits.upload_reserve) -| other_attachments;
}

/// `logs.zip`: `manifest.json` and `system.json`, then `files` in plan order.
/// Archives are left out from the end of that order, so the oldest first,
/// until the zip fits `room`; TooLarge when the rest alone does not.
pub fn logBundle(allocator: std.mem.Allocator, bundle: LogBundle, files: []const LogEntry, room: u64) (error{TooLarge} || std.mem.Allocator.Error)![]u8 {
    const system: ZipEntry = .stored("system.json", bundle.system);
    var size = zip_end_record + system.footprint() + ZipEntry.stored("manifest.json", "").footprint() + manifest_bytes;
    for (files) |file| size += file.entry.footprint();
    var kept = files.len;
    while (size > room) {
        if (kept == 0 or !files[kept - 1].archive) return error.TooLarge;
        kept -= 1;
        size -= files[kept].entry.footprint();
    }
    var manifest_buffer: [manifest_bytes]u8 = undefined;
    var manifest_writer = std.Io.Writer.fixed(&manifest_buffer);
    writeManifest(&manifest_writer, bundle, kept, bundle.omitted + files.len - kept) catch unreachable;
    const entries = try allocator.alloc(ZipEntry, kept + 2);
    defer allocator.free(entries);
    entries[0] = .stored("manifest.json", manifest_writer.buffered());
    entries[1] = system;
    for (files[0..kept], entries[2..]) |file, *entry| entry.* = file.entry;
    return zip(allocator, entries) catch |err| switch (err) {
        error.ArchiveTooLarge => error.TooLarge,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn writeManifest(writer: *std.Io.Writer, bundle: LogBundle, files: usize, omitted: usize) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("session");
    try json.write(bundle.session);
    try json.objectField("complete");
    try json.write(bundle.complete());
    try json.objectField("flushed");
    try json.beginObject();
    try json.objectField("ui");
    try json.write(@tagName(bundle.ui));
    try json.objectField("execution");
    try json.write(@tagName(bundle.execution));
    try json.endObject();
    try json.objectField("files");
    try json.write(files);
    try json.objectField("omitted");
    try json.write(omitted);
    if (!bundle.complete()) {
        try json.objectField("note");
        try json.write("A process did not finish writing its log in time, so its last records may be missing.");
    }
    try json.endObject();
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

test "feedback zips stored and deflated entries the standard reader extracts" {
    const text = "{\"event\":\"app.started\"}\n" ** 400;
    const deflated = try deflate(testing.allocator, "ui.log", text);
    defer testing.allocator.free(deflated.data);
    try testing.expect(deflated.data.len < text.len / 10);
    const bytes = try zip(testing.allocator, &.{ .stored("system.json", "{}"), deflated });
    defer testing.allocator.free(bytes);
    try testing.expectEqual(zipSize(&.{ .stored("system.json", "{}"), deflated }), bytes.len);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try extractTo(tmp.dir, bytes);
    const extracted = try tmp.dir.readFileAlloc(testing.io, "out/ui.log", testing.allocator, .unlimited);
    defer testing.allocator.free(extracted);
    try testing.expectEqualStrings(text, extracted);
}

test "the log plan puts the files being written first and leaves out the oldest archives past the budget" {
    const mib = 1024 * 1024;
    const listing = [_]LogFile{
        .{ .name = "ui.1.1.0.log", .bytes = 5 * mib, .modified_ns = 10, .archive = true },
        .{ .name = "execution.8.log", .bytes = 2 * mib, .modified_ns = 30, .archive = false },
        .{ .name = "ui.log", .bytes = 3 * mib, .modified_ns = 40, .archive = false },
        .{ .name = "ui.2.1.1.log", .bytes = 30 * mib, .modified_ns = 20, .archive = true },
        .{ .name = "execution.3.8.0.log", .bytes = 15 * mib, .modified_ns = 25, .archive = true },
    };
    const plan = (try planLogs(testing.allocator, &listing)).?;
    defer plan.deinit(testing.allocator);
    // 3 + 2 + 15 + 30 = 50 MiB fits; the oldest archive does not.
    try testing.expectEqualSlices(usize, &.{ 2, 1, 4, 3 }, plan.files());
    try testing.expectEqual(1, plan.omitted());

    const swollen = [_]LogFile{
        .{ .name = "ui.log", .bytes = 40 * mib, .modified_ns = 40, .archive = false },
        .{ .name = "ui.detail.log", .bytes = 20 * mib, .modified_ns = 30, .archive = false },
    };
    try testing.expectEqual(null, try planLogs(testing.allocator, &swollen));
}

test "the log bundle leaves out the oldest archives for room and says whether every process finished writing" {
    const current = try deflate(testing.allocator, "ui.log", "current\n" ** 64);
    defer testing.allocator.free(current.data);
    const newer = ZipEntry.stored("ui.2.1.1.log", "n" ** 4096);
    const older = ZipEntry.stored("ui.1.1.0.log", "o" ** 4096);
    const files = [_]LogEntry{ .{ .entry = current, .archive = false }, .{ .entry = newer, .archive = true }, .{ .entry = older, .archive = true } };
    const bundle: LogBundle = .{ .session = "0123456789abcdef0123456789abcdef", .ui = .complete, .execution = .timed_out, .system = "{\"os\":\"windows\"}", .omitted = 2 };
    // The manifest, the system summary and the zip's end fit in 1 KiB; the
    // oldest archive does not fit beside the rest.
    const room = 1024 + current.footprint() + newer.footprint();
    const bytes = try logBundle(testing.allocator, bundle, &files, room);
    defer testing.allocator.free(bytes);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try extractTo(tmp.dir, bytes);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqualStrings("{\"os\":\"windows\"}", try tmp.dir.readFile(testing.io, "out/system.json", &buffer));
    try tmp.dir.access(testing.io, "out/ui.2.1.1.log", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "out/ui.1.1.0.log", .{}));
    const manifest = try std.json.parseFromSlice(struct { session: []const u8, complete: bool, flushed: struct { ui: []const u8, execution: []const u8 }, files: usize, omitted: usize, note: []const u8 }, testing.allocator, try tmp.dir.readFile(testing.io, "out/manifest.json", &buffer), .{});
    defer manifest.deinit();
    try testing.expect(!manifest.value.complete);
    try testing.expectEqualStrings("timed_out", manifest.value.flushed.execution);
    try testing.expectEqual(2, manifest.value.files);
    try testing.expectEqual(3, manifest.value.omitted);
    try testing.expectError(error.TooLarge, logBundle(testing.allocator, bundle, &files, current.footprint()));
}
