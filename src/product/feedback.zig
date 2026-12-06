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
    /// A reproduction bundle as downloaded: the service's own request limit.
    pub const bundle_bytes = 64 * 1024 * 1024;
    /// One session file of a bundle once unpacked.
    pub const bundle_file_bytes = 64 * 1024 * 1024;
    pub const bundle_report_bytes = 2 * 1024 * 1024;
    /// More entries than a report can have attachments is not a bundle.
    pub const bundle_entries = 64;
    pub const origin_facts = 32;
    pub const origin_name_bytes = 64;
    pub const origin_value_bytes = 256;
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

const reports_url = "https://support.metask-ai.com/api/reports/";

/// Where a maintainer's launch carries the service's admin token: the
/// variable the MetaCodes CLI reads for the same purpose.
pub const admin_token_environment = "METACODES_FEEDBACK_TOKEN";

/// A report id as the service issues it, safe as one URL path segment.
pub fn validReportId(id: []const u8) bool {
    if (id.len <= 3 or id.len > Limits.report_id_bytes or !std.mem.startsWith(u8, id, "FB-")) return false;
    for (id) |byte| switch (byte) {
        'A'...'Z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

/// Where the service hands a maintainer what a report carried.
pub fn bundleUrl(buffer: []u8, id: []const u8) ?[]const u8 {
    if (!validReportId(id)) return null;
    return std.fmt.bufPrint(buffer, reports_url ++ "{s}/bundle", .{id}) catch null;
}

pub const meta_name = "meta.json";

/// What a reproduction needs of a bundle: the report, and the session files
/// AgentCore saves a reported session from. Anything else it holds is left.
pub const Bundle = struct {
    report_json: []u8,
    transcript: ?[]u8 = null,
    meta: ?[]u8 = null,

    pub fn deinit(self: *Bundle, allocator: std.mem.Allocator) void {
        allocator.free(self.report_json);
        if (self.transcript) |bytes| allocator.free(bytes);
        if (self.meta) |bytes| allocator.free(bytes);
        self.* = undefined;
    }
};

pub const BundleError = error{ InvalidBundle, BundleTooLarge } || std.mem.Allocator.Error;

const BundleEntry = enum {
    report,
    transcript,
    meta,

    const names = [_]struct { []const u8, BundleEntry }{
        .{ "report.json", .report },
        .{ "files/" ++ transcript_name, .transcript },
        .{ "files/" ++ meta_name, .meta },
    };

    fn named(name: []const u8) ?BundleEntry {
        for (names) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
        return null;
    }

    fn limit(self: BundleEntry) usize {
        return if (self == .report) Limits.bundle_report_bytes else Limits.bundle_file_bytes;
    }
};

/// Reads a bundle the service wrote, held whole in memory. Entries are found
/// through the central directory and only by their exact names, so no path of
/// the archive is ever used as one; each is unpacked to the size the
/// directory declares, which is checked before anything is allocated, and
/// its checksum is verified.
pub fn readBundle(allocator: std.mem.Allocator, zip: []const u8) BundleError!Bundle {
    const end_len = 22;
    if (zip.len < end_len or zip.len > Limits.bundle_bytes) return if (zip.len < end_len) error.InvalidBundle else error.BundleTooLarge;
    // The end record is last, after at most a 64 KiB comment.
    var end = zip.len - end_len;
    const lowest = zip.len -| (end_len + std.math.maxInt(u16));
    while (std.mem.readInt(u32, zip[end..][0..4], .little) != 0x06054b50 or
        end + end_len + std.mem.readInt(u16, zip[end + 20 ..][0..2], .little) != zip.len)
    {
        if (end == lowest) return error.InvalidBundle;
        end -= 1;
    }
    const record = zip[end..][0..end_len];
    const count = std.mem.readInt(u16, record[10..12], .little);
    const directory_len: usize = std.mem.readInt(u32, record[12..16], .little);
    const directory_start: usize = std.mem.readInt(u32, record[16..20], .little);
    // One disk, and none of the zip64 escapes a bundle this size never needs.
    if (std.mem.readInt(u32, record[4..8], .little) != 0 or count != std.mem.readInt(u16, record[8..10], .little) or
        count == 0 or count > Limits.bundle_entries or directory_start > end or directory_len != end - directory_start)
        return error.InvalidBundle;

    var found: [BundleEntry.names.len]?[]u8 = @splat(null);
    errdefer for (found) |bytes| if (bytes) |owned| allocator.free(owned);
    var directory = zip[directory_start..end];
    for (0..count) |_| {
        const header_len = 46;
        if (directory.len < header_len or std.mem.readInt(u32, directory[0..4], .little) != 0x02014b50) return error.InvalidBundle;
        const name_len: usize = std.mem.readInt(u16, directory[28..30], .little);
        const skipped = name_len + std.mem.readInt(u16, directory[30..32], .little) + std.mem.readInt(u16, directory[32..34], .little);
        if (directory.len - header_len < skipped) return error.InvalidBundle;
        const header = directory[0..header_len];
        const name = directory[header_len..][0..name_len];
        directory = directory[header_len + skipped ..];
        const entry = BundleEntry.named(name) orelse continue;
        const slot = &found[@intFromEnum(entry)];
        if (slot.* != null) return error.InvalidBundle;
        slot.* = try unpack(allocator, zip[0..directory_start], header, entry.limit());
    }
    if (directory.len != 0) return error.InvalidBundle;
    return .{
        .report_json = found[@intFromEnum(BundleEntry.report)] orelse return error.InvalidBundle,
        .transcript = found[@intFromEnum(BundleEntry.transcript)],
        .meta = found[@intFromEnum(BundleEntry.meta)],
    };
}

/// One entry's bytes, from the file data before the central directory.
fn unpack(allocator: std.mem.Allocator, data: []const u8, header: *const [46]u8, limit: usize) BundleError![]u8 {
    const flags = std.mem.readInt(u16, header[8..10], .little);
    const method = std.mem.readInt(u16, header[10..12], .little);
    const checksum = std.mem.readInt(u32, header[16..20], .little);
    const packed_len: usize = std.mem.readInt(u32, header[20..24], .little);
    const len: usize = std.mem.readInt(u32, header[24..28], .little);
    const offset: usize = std.mem.readInt(u32, header[42..46], .little);
    // Encrypted entries and methods the service does not write are refused.
    if (flags & 1 != 0 or (method != 0 and method != 8) or (method == 0 and packed_len != len)) return error.InvalidBundle;
    if (len > limit) return error.BundleTooLarge;
    const local_len = 30;
    if (data.len < local_len or offset > data.len - local_len or std.mem.readInt(u32, data[offset..][0..4], .little) != 0x04034b50) return error.InvalidBundle;
    const local = data[offset..][0..local_len];
    const start = offset + local_len + std.mem.readInt(u16, local[26..28], .little) + std.mem.readInt(u16, local[28..30], .little);
    if (start > data.len or packed_len > data.len - start) return error.InvalidBundle;
    const stored = data[start..][0..packed_len];

    const bytes = try allocator.alloc(u8, len);
    errdefer allocator.free(bytes);
    if (method == 0) {
        @memcpy(bytes, stored);
    } else {
        var input: std.Io.Reader = .fixed(stored);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var inflate: std.compress.flate.Decompress = .init(&input, .raw, &window);
        var output: std.Io.Writer = .fixed(bytes);
        inflate.reader.streamExact(&output, len) catch return error.InvalidBundle;
        // More than the directory declared is not this entry.
        var extra: [1]u8 = undefined;
        if ((inflate.reader.readSliceShort(&extra) catch return error.InvalidBundle) != 0) return error.InvalidBundle;
    }
    if (std.hash.Crc32.hash(bytes) != checksum) return error.InvalidBundle;
    return bytes;
}

/// What a reproduced Task shows of the report it came from. The service
/// keeps `client` and `diagnostics` as the reporting product sent them, so
/// every value here is untrusted text: only scalar fields are kept, each
/// under a plain name and cut to a bounded length.
pub const Origin = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    kind: Kind,
    created_at: []const u8,
    version: []const u8,
    model: ?[]const u8,
    client: []const Fact,
    diagnostics: []const Fact,

    pub const Fact = struct { name: []const u8, value: []const u8 };

    pub fn deinit(self: *Origin) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn writeJson(self: *const Origin, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var json: std.json.Stringify = .{ .writer = writer };
        try json.write(.{
            .reportId = self.id,
            .kind = @tagName(self.kind),
            .createdAt = self.created_at,
            .version = self.version,
            .model = self.model,
            .client = self.client,
            .diagnostics = self.diagnostics,
        });
    }
};

/// Reads a bundle's `report.json`, which must be the report that was asked for.
pub fn readOrigin(allocator: std.mem.Allocator, report_json: []const u8, id: []const u8) (error{InvalidBundle} || std.mem.Allocator.Error)!Origin {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();
    const root = switch (std.json.parseFromSliceLeaky(std.json.Value, scratch, report_json, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidBundle) {
        .object => |object| object,
        else => return error.InvalidBundle,
    };
    if (!validReportId(id) or !std.mem.eql(u8, originText(root.get("id")) orelse return error.InvalidBundle, id)) return error.InvalidBundle;
    const client = try originFacts(scratch, root.get("client"));
    return .{
        .arena = arena,
        .id = try scratch.dupe(u8, id),
        .kind = std.meta.stringToEnum(Kind, originText(root.get("kind")) orelse return error.InvalidBundle) orelse return error.InvalidBundle,
        .created_at = bounded(originText(root.get("created_at")) orelse ""),
        .version = originFact(client, "version") orelse return error.InvalidBundle,
        .model = originFact(client, "model"),
        .client = client,
        .diagnostics = try originFacts(scratch, root.get("diagnostics")),
    };
}

fn originText(value: ?std.json.Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn originFact(facts: []const Origin.Fact, name: []const u8) ?[]const u8 {
    for (facts) |fact| if (std.mem.eql(u8, fact.name, name)) return fact.value;
    return null;
}

/// `text` cut where a character ends, within the length a fact may have.
fn bounded(text: []const u8) []const u8 {
    if (text.len <= Limits.origin_value_bytes) return text;
    var end: usize = Limits.origin_value_bytes;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

fn originFacts(arena: std.mem.Allocator, value: ?std.json.Value) std.mem.Allocator.Error![]const Origin.Fact {
    const object = switch (value orelse return &.{}) {
        .object => |object| object,
        else => return &.{},
    };
    var facts: std.ArrayList(Origin.Fact) = .empty;
    var fields = object.iterator();
    while (fields.next()) |field| {
        if (facts.items.len == Limits.origin_facts) break;
        const name = field.key_ptr.*;
        if (name.len == 0 or name.len > Limits.origin_name_bytes) continue;
        const plain = for (name) |byte| switch (byte) {
            'A'...'Z', 'a'...'z', '0'...'9', '_', '.', '-' => {},
            else => break false,
        } else true;
        if (!plain) continue;
        const text = switch (field.value_ptr.*) {
            .string => |text| bounded(text),
            .integer => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
            .float => |number| try std.fmt.allocPrint(arena, "{d}", .{number}),
            .number_string => |text| bounded(text),
            .bool => |flag| if (flag) "true" else "false",
            .null, .array, .object => continue,
        };
        try facts.append(arena, .{ .name = name, .value = text });
    }
    return facts.toOwnedSlice(arena);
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

/// The bundle feedback-service (7064bce) answered for a report MetaWork's
/// upload would make, with `transcript.jsonl`, `meta.json` and `spans.jsonl`
/// attached: deflated entries whose sizes follow their data.
const service_bundle = blk: {
    const hex =
        "504b0304140008000800000000000000000000000000000000000b0000007265706f72742e6a736f6e7c93cd6edb3010" ++
        "84ef7e0a42e75ae09f482ac71c7a6e811c8a1685b12457361b4934483a415be4dd0bca521ca0697512664733df92d0ef" ++
        "1d214df0cd1d693edeef39e58a71aaf65feeefbb87cfdda7e6439dbb8450d01fa0545f35ed19df53f540bb3bd1df49da" ++
        "52adbf5ebd8f615ed2ece578153c6697c2b98438571d7d28e8493921794e713e92218cb8d68c01e75a51a10869ce29fa" ++
        "8bab42336181e7981e172321cd13a6bc06d256b472d3ed258c4b7dc21121e3a6c75cc5095ccc37e9f02685ab966d1348" ++
        "ee54ed505fd46b361c712e2e267cfb1d6d9969e9abc58643c2a7b0b209b6ea53f438d6c8e338edbb56343b425eeaacf1" ++
        "018e73cc25b87c5b3cc74b7258fde9326fd90e0a1e63fab9c850f03086a91ee5363f95723ee402e5529324ef571d4ac1" ++
        "e95caa285e6b33e6ca78b8de3cad0f032e0503c358efb4a59dd066896ec0b978797b2fb564a19be38cb755a01470a709" ++
        "e7a5ebdbe2bd2e444833c384db45b63f72dcd6aa71e1571d497a534ec03b55ed8343c67a2e8de1be97de18db53831e06" ++
        "df0348a93c07e12993cc0d9251d7d3be574e75a87acd351b58a55bf9de81c96798f34233fe8523dea171203c53c282a5" ++
        "5d270c335c73ae98a49d3283b038680470cc6887d66b65b4416a95c01ea5e4a253ffa72909e6ebaff20f2466de3d224e" ++
        "a946cf2d583128c92c58db09f4fdc09852541869b4d54a02328f5e78e53a64d63af04a58146685da11f27df7b2fb3300" ++
        "504b070877d6159f1702000010040000504b0304140008000800000000000000000000000000000000000f0000006669" ++
        "6c65732f6d6574612e6a736f6e002800d7ff7b226d6f64656c223a22676c6d2d352e33222c22636f6d706163745f626f" ++
        "756e64617279223a307d0300504b07085f8e68d12f00000028000000504b030414000800080000000000000000000000" ++
        "0000000000001100000066696c65732f7370616e732e6a736f6e6c000300fcff7b7d0a0300504b070806b0a1dd0a0000" ++
        "0003000000504b0304140008000800000000000000000000000000000000001600000066696c65732f7472616e736372" ++
        "6970742e6a736f6e6c8ccc310ac2401085e13ea7585e1d3cc09ec34e528cee9304876c98998821ecdd4544c1ceea6f7e" ++
        "be1d5695c8589d861e853add692cc8612b7b9cb55e6e8e7cda11dbf23a838f40ff4e86514a8a9169ae41471b5af735c5" ++
        "7df290397ee1aba8ff211f3f6872d992e832ca016d68dd7300504b0708541a5e8a70000000b4000000504b0102140014" ++
        "00080008000000000077d6159f17020000100400000b00000000000000000000000000000000007265706f72742e6a73" ++
        "6f6e504b01021400140008000800000000005f8e68d12f000000280000000f0000000000000000000000000050020000" ++
        "66696c65732f6d6574612e6a736f6e504b010214001400080008000000000006b0a1dd0a000000030000001100000000" ++
        "000000000000000000bc02000066696c65732f7370616e732e6a736f6e6c504b0102140014000800080000000000541a" ++
        "5e8a70000000b400000016000000000000000000000000000503000066696c65732f7472616e7363726970742e6a736f" ++
        "6e6c504b05060000000004000400f9000000b90300000000";
    @setEvalBranchQuota(hex.len * 8);
    var bytes: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch unreachable;
    const final = bytes;
    break :blk final;
};
const service_report_id = "FB-20261206-XBB5TQ5P";
const service_transcript = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"read the notes\"}]}\n" ++
    "{\"role\":\"assistant\",\"delivered\":false,\"blocks\":[{\"type\":\"text\",\"text\":\"The notes say alpha.\"}]}\n";

test "feedback reads the session files and the report out of the service's bundle" {
    var bundle = try readBundle(testing.allocator, &service_bundle);
    defer bundle.deinit(testing.allocator);
    try testing.expectEqualStrings(service_transcript, bundle.transcript.?);
    try testing.expectEqualStrings("{\"model\":\"glm-5.3\",\"compact_boundary\":0}", bundle.meta.?);

    var origin = try readOrigin(testing.allocator, bundle.report_json, service_report_id);
    defer origin.deinit();
    var json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    try origin.writeJson(&json.writer);
    try testing.expectEqualStrings("{\"reportId\":\"" ++ service_report_id ++ "\",\"kind\":\"bug\",\"createdAt\":\"2026-12-06T05:39:40.077Z\",\"version\":\"0.3.4\",\"model\":\"glm-5.3\"," ++
        "\"client\":[{\"name\":\"product\",\"value\":\"metawork\"},{\"name\":\"version\",\"value\":\"0.3.4\"},{\"name\":\"build\",\"value\":\"release\"},{\"name\":\"os\",\"value\":\"macos\"}," ++
        "{\"name\":\"os_version\",\"value\":\"26.1\"},{\"name\":\"arch\",\"value\":\"aarch64\"},{\"name\":\"agentcore_version\",\"value\":\"0.18.0\"},{\"name\":\"abi_revision\",\"value\":\"31\"},{\"name\":\"model\",\"value\":\"glm-5.3\"}]," ++
        "\"diagnostics\":[{\"name\":\"source\",\"value\":\"run\"},{\"name\":\"category\",\"value\":\"rate_limited\"},{\"name\":\"http_status\",\"value\":\"429\"},{\"name\":\"attempts\",\"value\":\"3\"}]}", json.written());
    // The report in the bundle has to be the one that was asked for.
    try testing.expectError(error.InvalidBundle, readOrigin(testing.allocator, bundle.report_json, "FB-20261206-OTHERONE"));
}

test "feedback reads back the archive it writes and a bundle with no session" {
    const zip = try archive(testing.allocator, "{\"id\":\"FB-1\"}", &.{
        .{ .name = transcript_name, .bytes = "{\"role\":\"user\",\"blocks\":[]}\n" },
        .{ .name = crash_name, .bytes = "\x00\x01\x02" },
    });
    defer testing.allocator.free(zip);
    var bundle = try readBundle(testing.allocator, zip);
    defer bundle.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"id\":\"FB-1\"}", bundle.report_json);
    try testing.expectEqualStrings("{\"role\":\"user\",\"blocks\":[]}\n", bundle.transcript.?);
    try testing.expect(bundle.meta == null);

    const bare = try archive(testing.allocator, "{}", &.{});
    defer testing.allocator.free(bare);
    var without = try readBundle(testing.allocator, bare);
    defer without.deinit(testing.allocator);
    try testing.expect(without.transcript == null);
}

test "feedback refuses a bundle that is cut, altered, repeated or larger than it says" {
    const good = try archive(testing.allocator, "{\"id\":\"FB-1\"}", &.{.{ .name = transcript_name, .bytes = "0123456789" }});
    defer testing.allocator.free(good);
    const copy = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(copy);

    // Every proper prefix lacks its end record or part of what it points at.
    for (0..good.len) |len| try testing.expectError(error.InvalidBundle, readBundle(testing.allocator, good[0..len]));
    // A changed byte of the content no longer matches its checksum.
    const content = std.mem.indexOf(u8, copy, "0123456789").?;
    copy[content] = 'x';
    try testing.expectError(error.InvalidBundle, readBundle(testing.allocator, copy));
    @memcpy(copy, good);
    // A second entry under a name already read is refused, not chosen between.
    const twice = try archive(testing.allocator, "{}", &.{ .{ .name = transcript_name, .bytes = "a" }, .{ .name = transcript_name, .bytes = "b" } });
    defer testing.allocator.free(twice);
    try testing.expectError(error.InvalidBundle, readBundle(testing.allocator, twice));
    // An entry is taken by its exact name only; a path that would resolve
    // to one is some other entry and is left alone.
    const elsewhere = try archive(testing.allocator, "{}", &.{.{ .name = "../report.json", .bytes = "not the report" }});
    defer testing.allocator.free(elsewhere);
    var plain = try readBundle(testing.allocator, elsewhere);
    defer plain.deinit(testing.allocator);
    try testing.expectEqualStrings("{}", plain.report_json);
    // The same goes for the service's bundle with a byte of its deflated data changed.
    var altered = service_bundle;
    altered[60] ^= 0x10;
    try testing.expectError(error.InvalidBundle, readBundle(testing.allocator, &altered));
    // An entry that declares more than a session file may hold is not unpacked.
    const header = std.mem.lastIndexOf(u8, copy, "PK\x01\x02").?;
    for ([_]usize{ 20, 24 }) |field| std.mem.writeInt(u32, copy[header + field ..][0..4], Limits.bundle_file_bytes + 1, .little);
    try testing.expectError(error.BundleTooLarge, readBundle(testing.allocator, copy));
}

test "feedback reads no altered bundle past its own bounds" {
    var altered = service_bundle;
    for (0..altered.len) |index| for ([_]u8{ 0x01, 0x80, 0xff }) |mask| {
        altered[index] ^= mask;
        defer altered[index] ^= mask;
        var bundle = readBundle(testing.allocator, &altered) catch continue;
        bundle.deinit(testing.allocator);
    };
}

test "feedback report ids are the service's and facts of a report stay plain and bounded" {
    var url: [128]u8 = undefined;
    try testing.expectEqualStrings("https://support.metask-ai.com/api/reports/FB-20261203-ABCDEFGH/bundle", bundleUrl(&url, "FB-20261203-ABCDEFGH").?);
    for ([_][]const u8{ "", "FB-", "20261203-ABCDEFGH", "FB-2026/../x", "FB-abc", "FB-A?b", "FB-" ++ "A" ** 64 }) |id| try testing.expect(bundleUrl(&url, id) == null);

    const long = "汉" ** 100;
    const report = "{\"id\":\"FB-1A\",\"kind\":\"error\",\"created_at\":\"t\",\"client\":{\"version\":\"0.3.4\",\"abi_revision\":31,\"<b>\":\"x\",\"nested\":{\"a\":1},\"note\":\"" ++ long ++ "\"},\"diagnostics\":null}";
    var origin = try readOrigin(testing.allocator, report, "FB-1A");
    defer origin.deinit();
    try testing.expect(origin.model == null);
    try testing.expectEqual(@as(usize, 3), origin.client.len);
    try testing.expectEqualStrings("31", originFact(origin.client, "abi_revision").?);
    try testing.expectEqualStrings("汉" ** 85, originFact(origin.client, "note").?);
    try testing.expectEqual(@as(usize, 0), origin.diagnostics.len);
    for ([_][]const u8{ "[]", "{\"id\":\"FB-1A\",\"kind\":\"bug\",\"client\":{}}", "{\"id\":\"FB-1A\",\"kind\":\"crash\",\"client\":{\"version\":\"1\"}}", "not json" }) |invalid|
        try testing.expectError(error.InvalidBundle, readOrigin(testing.allocator, invalid, "FB-1A"));
}
