const std = @import("std");
const http = @import("metawork_http_contract");

pub const Level = enum { @"error", warn, info, debug };
pub const Process = enum { ui, execution, renderer };
pub const Session = [16]u8;
pub const max_line = 4096;

// All on-disk event names are registered here.
pub const Event = enum {
    @"legacy.metawork",
    @"log.header",
    @"log.dropped",
    @"bridge.display_language",
    @"app.started",
    @"app.exited",
    @"app.shutdown_received",
    @"app.instance_handoff",
    @"app.tray_command",
    @"app.window_created",
    @"app.window_closed",
    @"execution.catalog_release_failed",
};

fn validWord(word: []const u8) bool {
    if (word.len == 0 or !std.ascii.isLower(word[0]) or word[word.len - 1] == '_') return false;
    for (word) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') return false;
    return true;
}

comptime {
    for (std.enums.values(Event)) |event| {
        var parts = std.mem.splitScalar(u8, @tagName(event), '.');
        if (!validWord(parts.next().?) or !validWord(parts.next() orelse "") or parts.next() != null)
            @compileError("invalid registered log event");
    }
}

// Comptime text is carried by its type. A pointer to a runtime array (even
// a const pointer with exactly the same type as a literal) cannot enter here.
pub fn literal(comptime value: []const u8) Literal(value) {
    return .{};
}

fn Literal(comptime value: []const u8) type {
    return struct {
        pub const log_literal = value;
    };
}

// A validated field cannot be initialized with a raw byte slice. Only
// constructors below create this representation from text of known provenance.
const CheckedText = struct {
    const Byte = enum(u8) { _ };
    encoded: []const Byte,

    fn init(text: []const u8) CheckedText {
        return .{ .encoded = @ptrCast(text) };
    }

    fn bytes(self: CheckedText) []const u8 {
        return @ptrCast(self.encoded);
    }
};

pub const Version = struct {
    value: CheckedText,
    pub fn init(value: []const u8) ?Version {
        if (value.len == 0 or value.len > 96 or !std.ascii.isDigit(value[0])) return null;
        for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '+') return null;
        return .{ .value = .init(value) };
    }
};

pub const LanguageTag = struct {
    value: CheckedText,
    pub const max_bytes = 35;

    pub fn init(text: []const u8) LanguageTag {
        return .{ .value = .init(if (wellFormed(text)) text else "invalid") };
    }

    pub fn bytes(self: LanguageTag) []const u8 {
        return self.value.bytes();
    }

    fn alphabetic(s: []const u8) bool {
        for (s) |c| if (!std.ascii.isAlphabetic(c)) return false;
        return true;
    }

    // RFC 5646 section 2.1. Validate syntax without a registry lookup.
    fn wellFormed(text: []const u8) bool {
        if (text.len == 0 or text.len > max_bytes) return false;
        var parts: [(max_bytes + 1) / 2][]const u8 = undefined;
        var count: usize = 0;
        var split = std.mem.splitScalar(u8, text, '-');
        while (split.next()) |part| {
            if (part.len == 0 or part.len > 8) return false;
            for (part) |c| if (!std.ascii.isAlphanumeric(c)) return false;
            parts[count] = part;
            count += 1;
        }
        const primary = parts[0];
        if (std.ascii.eqlIgnoreCase(primary, "x")) return count > 1;
        // Irregular grandfathered tags are the exceptions to the grammar below.
        for ([_][]const u8{ "en-GB-oed", "i-ami", "i-bnn", "i-default", "i-enochian", "i-hak", "i-klingon", "i-lux", "i-mingo", "i-navajo", "i-pwn", "i-tao", "i-tay", "i-tsu", "sgn-BE-FR", "sgn-BE-NL", "sgn-CH-DE" }) |tag|
            if (std.ascii.eqlIgnoreCase(tag, text)) return true;
        if (primary.len < 2 or !alphabetic(primary)) return false;
        var i: usize = 1;
        if (primary.len <= 3) {
            while (i < count and i <= 3 and parts[i].len == 3 and alphabetic(parts[i])) i += 1;
        }
        if (i < count and parts[i].len == 4 and alphabetic(parts[i])) i += 1;
        if (i < count) {
            const region = parts[i];
            if ((region.len == 2 and alphabetic(region)) or (region.len == 3 and
                std.ascii.isDigit(region[0]) and std.ascii.isDigit(region[1]) and std.ascii.isDigit(region[2]))) i += 1;
        }
        const first_variant = i;
        while (i < count and (parts[i].len >= 5 or (parts[i].len == 4 and std.ascii.isDigit(parts[i][0])))) : (i += 1) {
            for (parts[first_variant..i]) |prior| if (std.ascii.eqlIgnoreCase(prior, parts[i])) return false;
        }
        var extensions = std.StaticBitSet(128).initEmpty();
        while (i < count) {
            const singleton = parts[i];
            if (singleton.len != 1) return false;
            const key = std.ascii.toLower(singleton[0]);
            i += 1;
            if (key == 'x') return i < count;
            if (extensions.isSet(key) or i == count or parts[i].len == 1) return false;
            extensions.set(key);
            while (i < count and parts[i].len > 1) i += 1;
        }
        return true;
    }
};

pub const Model = struct {
    id: CheckedText,
    protocol: CheckedText,
    pub fn init(id: []const u8, protocol: anytype) ?Model {
        if (!validId(id, true)) return null;
        return .{ .id = .init(id), .protocol = .init(@tagName(protocol)) };
    }
};

pub const RequestId = struct {
    value: CheckedText,
    pub fn init(value: []const u8) ?RequestId {
        return if (validId(value, false)) .{ .value = .init(value) } else null;
    }
};

fn validId(value: []const u8, model: bool) bool {
    if (value.len == 0 or value.len > 256) return false;
    for ([_][]const u8{ "sk-", "ghp_", "github_pat_", "xoxb-" }) |prefix|
        if (std.mem.startsWith(u8, value, prefix)) return false;
    var dotted = false;
    for (value, 0..) |c, i| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') continue;
        // Dotted model versions (e.g. gpt-4.1) are common. A hostname
        // or literal IPv4 address has no place in either identifier.
        if (!model or c != '.' or i == 0 or i + 1 == value.len or
            !std.ascii.isDigit(value[i - 1]) or !std.ascii.isDigit(value[i + 1])) return false;
        dotted = true;
    }
    if (dotted) {
        if (std.Io.net.IpAddress.parseIp4(value, 0)) |_| return false else |_| {}
    }
    return true;
}

pub const PathFeatures = struct {
    bytes: usize,
    non_ascii: bool,
    spaces: bool,
    location: Location,
    over_limit: bool,

    pub const Location = enum { workspace, external, onedrive, network, system };
    pub fn init(path: []const u8, location: Location, over_limit: bool) PathFeatures {
        return .{ .bytes = path.len, .non_ascii = for (path) |c| {
            if (!std.ascii.isAscii(c)) break true;
        } else false, .spaces = std.mem.indexOfScalar(u8, path, ' ') != null, .location = location, .over_limit = over_limit };
    }
};

pub const HttpSummary = struct {
    consumer: CheckedText,
    phase: http.Phase,
    status: ?u16,
    cause: ?http.Cause,
    retried: bool,
    reused: bool,
    pub fn init(consumer: anytype, phase: http.Phase, status: ?u16, cause: ?http.Cause, retried: bool, reused: bool) HttpSummary {
        return .{ .consumer = .init(@tagName(consumer)), .phase = phase, .status = status, .cause = cause, .retried = retried, .reused = reused };
    }
};

/// Immutable encoded fields, copied into the queue before caller storage expires.
/// Reserve room for the bounded envelope (including the largest sequence number).
pub const Fields = struct {
    bytes: [max_line - 256]u8 = undefined,
    len: usize,

    pub fn init(values: anytype) Fields {
        return encode(values, false);
    }

    /// The sole untyped ingress, for Application's audited std.log adapter.
    pub fn legacy(message: []const u8, was_truncated: bool) Fields {
        return encode(.{ .message = Legacy{ .value = message } }, was_truncated);
    }

    pub fn json(self: *const Fields) []const u8 {
        return self.bytes[0..self.len];
    }

    const Legacy = struct { value: []const u8 };

    fn encode(values: anytype, was_truncated: bool) Fields {
        var result: Fields = .{ .len = 0 };
        if (result.render(values, max_line, was_truncated)) return result;
        // Cap all strings at the largest length that fits. Only the longest
        // values shrink, even if two fields tie or contain JSON escapes.
        var low: usize = 0;
        var high: usize = max_line;
        while (low < high) {
            const middle = (low + high + 1) / 2;
            if (result.render(values, middle, true)) low = middle else high = middle - 1;
        }
        if (!result.render(values, low, true)) unreachable;
        return result;
    }

    fn render(self: *Fields, values: anytype, cap: usize, marked: bool) bool {
        var w = std.Io.Writer.fixed(&self.bytes);
        var stream: std.json.Stringify = .{ .writer = &w };
        stream.beginObject() catch return false;
        const members = @typeInfo(@TypeOf(values)).@"struct".fields;
        if (members.len > 20) @compileError("too many log fields");
        inline for (members) |field| {
            if (comptime field.name.len > 48 or std.mem.eql(u8, field.name, "truncated")) @compileError("invalid log field name");
            stream.objectField(field.name) catch return false;
            writeValue(&stream, @field(values, field.name), cap) catch return false;
        }
        if (marked) {
            stream.objectField("truncated") catch return false;
            stream.write(true) catch return false;
        }
        stream.endObject() catch return false;
        self.len = w.end;
        return true;
    }

    fn writeValue(stream: *std.json.Stringify, value: anytype, cap: usize) std.Io.Writer.Error!void {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .int, .comptime_int, .bool => try stream.write(value),
            .@"enum", .enum_literal => try writeText(stream, @tagName(value), cap),
            .error_set => try writeText(stream, @errorName(value), cap),
            .optional => if (value) |present| try writeValue(stream, present, cap) else try stream.write(null),
            .@"struct" => {
                if (T == Legacy) return writeText(stream, value.value, cap);
                if (T == Version or T == LanguageTag or T == RequestId) return writeText(stream, value.value.bytes(), cap);
                if (T == CheckedText) return writeText(stream, value.bytes(), cap);
                if (T == PathFeatures or T == HttpSummary or T == Model) {
                    try stream.beginObject();
                    inline for (@typeInfo(T).@"struct".fields) |field| {
                        try stream.objectField(field.name);
                        try writeValue(stream, @field(value, field.name), cap);
                    }
                    return stream.endObject();
                }
                if (@hasDecl(T, "log_literal")) {
                    if (T == Literal(T.log_literal)) return writeText(stream, T.log_literal, cap);
                }
                @compileError("unsupported log field type");
            },
            else => @compileError("runtime strings are not log fields; use a dedicated constructor"),
        }
    }

    fn writeText(stream: *std.json.Stringify, value: []const u8, cap: usize) !void {
        var n = @min(value.len, cap);
        while (n > 0 and n < value.len and value[n] & 0xc0 == 0x80) n -= 1;
        if (n < value.len and cap == max_line) return error.WriteFailed;
        try stream.write(value[0..n]);
    }
};

pub const Sink = struct {
    context: *anyopaque,
    emit_log_fn: *const fn (*anyopaque, Level, Event, *const Fields) void,

    pub fn submitLegacy(self: Sink, level: Level, fields: *const Fields) void {
        self.emit_log_fn(self.context, level, .@"legacy.metawork", fields);
    }

    pub fn record(self: Sink, level: Level, comptime event: Event, values: anytype) void {
        if (level != .debug) self.emit_log_fn(self.context, level, event, &Fields.init(values));
    }
};
