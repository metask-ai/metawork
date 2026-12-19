//! The memory file format: one note per `<id>.md`, a generated `MEMORY.md`
//! index beside it, and the two small JSON files of the store. It follows
//! the MetaCodes memdir layout (frontmatter `name`, `description`,
//! `metadata.type`, index lines `- [Title](file.md) — hook`) and adds
//! `metadata.updated` and the format version `metadata.metawork`.
//!
//! Decoding is strict: a file is accepted only when encoding what it decodes
//! to gives back the same bytes, so there is one way to write each note.

const std = @import("std");
const fs = @import("metawork_fs_contract");

pub const format_version = 1;
pub const max_notes_per_scope = 100;
/// Hard limits, in bytes. The tool's guidance speaks of about 100 and about
/// 2,000 characters; these are what the store enforces.
pub const max_description_bytes = 300;
pub const max_text_bytes = 8 * 1024;
pub const max_id_bytes = 64;
/// The largest note file: the text, the description and the frontmatter,
/// with every byte of both escaped as JSON at worst.
pub const max_file_bytes = max_text_bytes + 6 * max_description_bytes + 1024;
pub const max_scope_file_bytes = 16 * 1024;
pub const max_settings_file_bytes = 256;

pub const index_name = "MEMORY.md";
pub const settings_name = "settings.json";
pub const scope_name = "scope.json";
pub const note_suffix = ".md";
/// A note named this would share its file with the index on a filesystem
/// that ignores case (Windows, and macOS by default).
pub const reserved_id = "memory";

pub const Type = enum {
    user,
    feedback,
    project,
    reference,

    pub fn parse(text: []const u8) ?Type {
        return std.meta.stringToEnum(Type, text);
    }
};

pub const IdDefect = enum { reserved, empty, too_long, invalid_character, leading_hyphen, reserved_device };

/// Whether `id` may name a note: 1 to 64 lowercase letters, digits and
/// hyphens, not starting with a hyphen, not `memory` in any case, and a
/// file name both platforms accept.
pub fn validateId(id: []const u8) ?IdDefect {
    if (std.ascii.eqlIgnoreCase(id, reserved_id)) return .reserved;
    if (id.len == 0) return .empty;
    if (id.len > max_id_bytes) return .too_long;
    for (id) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-' => {},
        else => return .invalid_character,
    };
    if (id[0] == '-') return .leading_hyphen;
    var storage: [max_id_bytes + note_suffix.len]u8 = undefined;
    if (fs.validateName(fileName(id, &storage)) != null) return .reserved_device;
    return null;
}

/// `<id>.md`, in `storage`.
pub fn fileName(id: []const u8, storage: *[max_id_bytes + note_suffix.len]u8) []const u8 {
    @memcpy(storage[0..id.len], id);
    @memcpy(storage[id.len..][0..note_suffix.len], note_suffix);
    return storage[0 .. id.len + note_suffix.len];
}

/// The id a note file name carries, when it is one.
pub fn idOfFile(name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, note_suffix)) return null;
    const id = name[0 .. name.len - note_suffix.len];
    return if (validateId(id) == null) id else null;
}

/// Whether a directory entry is the index, whatever its case.
pub fn isIndexName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, index_name);
}

pub const FieldDefect = enum {
    description_empty,
    description_too_long,
    description_not_one_line,
    text_empty,
    text_too_long,
    invalid_utf8,
};

pub const Fields = struct {
    type: Type,
    description: []const u8,
    text: []const u8,
};

pub fn validateFields(fields: Fields) ?FieldDefect {
    if (!std.unicode.utf8ValidateSlice(fields.description) or !std.unicode.utf8ValidateSlice(fields.text)) return .invalid_utf8;
    if (std.mem.trim(u8, fields.description, " \t").len == 0) return .description_empty;
    if (fields.description.len > max_description_bytes) return .description_too_long;
    if (std.mem.indexOfAny(u8, fields.description, "\r\n") != null) return .description_not_one_line;
    if (std.mem.trim(u8, fields.text, " \t\r\n").len == 0) return .text_empty;
    if (fields.text.len > max_text_bytes) return .text_too_long;
    return null;
}

/// A note's identity for edits: the first 8 bytes of the SHA-256 of its
/// file. It is not stored; any change to the file changes it.
pub const Version = struct {
    bytes: [8]u8,

    pub fn of(file_bytes: []const u8) Version {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(file_bytes, &digest, .{});
        return .{ .bytes = digest[0..8].* };
    }

    pub fn eql(self: Version, other: Version) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }

    pub fn text(self: Version) [16]u8 {
        return std.fmt.bytesToHex(self.bytes, .lower);
    }

    pub fn parse(value: []const u8) ?Version {
        if (value.len != 16) return null;
        for (value) |byte| switch (byte) {
            '0'...'9', 'a'...'f' => {},
            else => return null,
        };
        var result: Version = .{ .bytes = undefined };
        _ = std.fmt.hexToBytes(&result.bytes, value) catch return null;
        return result;
    }
};

/// A UTC time to the second, written `YYYY-MM-DDTHH:MM:SSZ`.
pub const Timestamp = struct {
    seconds: u64,

    pub const text_bytes = 20;

    pub fn text(self: Timestamp) [text_bytes]u8 {
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = self.seconds };
        const year_day = epoch.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const day_seconds = epoch.getDaySeconds();
        var out: [text_bytes]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
            year_day.year,
            month_day.month.numeric(),
            @as(u32, month_day.day_index) + 1,
            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
        }) catch unreachable;
        return out;
    }

    /// Accepts exactly the form `text` writes, for a year from 1970 to 9999.
    pub fn parse(value: []const u8) ?Timestamp {
        if (value.len != text_bytes) return null;
        if (value[4] != '-' or value[7] != '-' or value[10] != 'T' or value[13] != ':' or value[16] != ':' or value[19] != 'Z') return null;
        const year = digits(value[0..4]) orelse return null;
        const month = digits(value[5..7]) orelse return null;
        const day = digits(value[8..10]) orelse return null;
        const hour = digits(value[11..13]) orelse return null;
        const minute = digits(value[14..16]) orelse return null;
        const second = digits(value[17..19]) orelse return null;
        if (year < 1970 or month < 1 or month > 12 or hour > 23 or minute > 59 or second > 59) return null;
        const full_year: std.time.epoch.Year = @intCast(year);
        if (day < 1 or day > std.time.epoch.getDaysInMonth(full_year, @enumFromInt(month))) return null;
        var days: u64 = 0;
        var y: std.time.epoch.Year = 1970;
        while (y < full_year) : (y += 1) days += std.time.epoch.getDaysInYear(y);
        var m: u4 = 1;
        while (m < month) : (m += 1) days += std.time.epoch.getDaysInMonth(full_year, @enumFromInt(m));
        days += day - 1;
        const result: Timestamp = .{ .seconds = days * std.time.s_per_day + hour * 3600 + minute * 60 + second };
        // Round trip, so only the canonical form is accepted.
        if (!std.mem.eql(u8, &result.text(), value)) return null;
        return result;
    }

    fn digits(value: []const u8) ?u32 {
        var result: u32 = 0;
        for (value) |byte| {
            if (byte < '0' or byte > '9') return null;
            result = result * 10 + (byte - '0');
        }
        return result;
    }
};

pub const Note = struct {
    id: []const u8,
    fields: Fields,
    updated: Timestamp,
};

/// The file a note is written as. Owned by `allocator`.
pub fn encode(allocator: std.mem.Allocator, note: Note) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    writeNote(writer, note) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeNote(writer: *std.Io.Writer, note: Note) std.Io.Writer.Error!void {
    try writer.writeAll("---\nname: ");
    try std.json.Stringify.value(note.id, .{}, writer);
    try writer.writeAll("\ndescription: ");
    try std.json.Stringify.value(note.fields.description, .{}, writer);
    try writer.writeAll("\nmetadata:\n  type: ");
    try std.json.Stringify.value(@tagName(note.fields.type), .{}, writer);
    try writer.writeAll("\n  updated: ");
    try std.json.Stringify.value(&note.updated.text(), .{}, writer);
    try writer.print("\n  metawork: {d}\n---\n\n", .{format_version});
    try writer.writeAll(note.fields.text);
}

pub const DecodeError = error{ InvalidNote, OutOfMemory };

/// Decodes the note in `bytes`, read from the file `name`. The result
/// borrows from `arena`.
pub fn decode(arena: std.mem.Allocator, name: []const u8, bytes: []const u8) DecodeError!Note {
    const id = idOfFile(name) orelse return error.InvalidNote;
    if (bytes.len > max_file_bytes) return error.InvalidNote;
    var rest = bytes;
    const decoded_id = try field(arena, &rest, "---\nname: ");
    const description = try field(arena, &rest, "description: ");
    const type_text = try field(arena, &rest, "metadata:\n  type: ");
    const updated_text = try field(arena, &rest, "  updated: ");
    const tail = std.fmt.comptimePrint("  metawork: {d}\n---\n\n", .{format_version});
    if (!std.mem.startsWith(u8, rest, tail)) return error.InvalidNote;
    const note: Note = .{
        .id = id,
        .fields = .{
            .type = Type.parse(type_text) orelse return error.InvalidNote,
            .description = description,
            .text = rest[tail.len..],
        },
        .updated = Timestamp.parse(updated_text) orelse return error.InvalidNote,
    };
    if (!std.mem.eql(u8, decoded_id, id)) return error.InvalidNote;
    if (validateFields(note.fields) != null) return error.InvalidNote;
    const canonical = try encode(arena, note);
    if (!std.mem.eql(u8, canonical, bytes)) return error.InvalidNote;
    return note;
}

/// Reads `label` and the JSON string after it, to the end of its line.
fn field(arena: std.mem.Allocator, rest: *[]const u8, comptime label: []const u8) DecodeError![]const u8 {
    if (!std.mem.startsWith(u8, rest.*, label)) return error.InvalidNote;
    const line_end = std.mem.indexOfScalarPos(u8, rest.*, label.len, '\n') orelse return error.InvalidNote;
    const quoted = rest.*[label.len..line_end];
    const value = std.json.parseFromSliceLeaky([]const u8, arena, quoted, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidNote,
    };
    rest.* = rest.*[line_end + 1 ..];
    return value;
}

/// What a project scope's directory says about the project, for Settings
/// after the project itself is gone.
pub const ScopeInfo = struct {
    schema: u32,
    root: []const u8,
    name: []const u8,
};

pub fn encodeScopeInfo(allocator: std.mem.Allocator, root: []const u8, name: []const u8) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, ScopeInfo{ .schema = 1, .root = root, .name = name }, .{});
}

pub fn decodeScopeInfo(arena: std.mem.Allocator, bytes: []const u8) DecodeError!ScopeInfo {
    const info = std.json.parseFromSliceLeaky(ScopeInfo, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidNote,
    };
    if (info.schema != 1 or info.root.len == 0 or info.name.len == 0) return error.InvalidNote;
    return info;
}

pub const Settings = struct {
    schema: u32,
    enabled: bool,
};

pub fn encodeSettings(allocator: std.mem.Allocator, enabled: bool) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, Settings{ .schema = 1, .enabled = enabled }, .{});
}

pub fn decodeSettings(arena: std.mem.Allocator, bytes: []const u8) DecodeError!Settings {
    const settings = std.json.parseFromSliceLeaky(Settings, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidNote,
    };
    if (settings.schema != 1) return error.InvalidNote;
    return settings;
}

/// A project scope's directory name: 32 lowercase hex digits.
pub const ProjectKey = struct {
    bytes: [16]u8,

    /// The key of the project whose Manual Workspace has this canonical
    /// identity: the first 16 bytes of its SHA-256.
    pub fn of(canonical_identity: []const u8) ProjectKey {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(canonical_identity, &digest, .{});
        return .{ .bytes = digest[0..16].* };
    }

    pub fn eql(self: ProjectKey, other: ProjectKey) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }

    pub fn text(self: ProjectKey) [32]u8 {
        return std.fmt.bytesToHex(self.bytes, .lower);
    }

    pub fn parse(value: []const u8) ?ProjectKey {
        if (value.len != 32) return null;
        for (value) |byte| switch (byte) {
            '0'...'9', 'a'...'f' => {},
            else => return null,
        };
        var result: ProjectKey = .{ .bytes = undefined };
        _ = std.fmt.hexToBytes(&result.bytes, value) catch return null;
        return result;
    }
};

/// Whether some text looks like a secret by its shape: a token with a
/// well-known prefix, or a PEM private key. Long runs of hex or base64 are
/// not refused: commit hashes and digests are ordinary project facts.
pub fn looksLikeCredential(text: []const u8) bool {
    if (std.mem.indexOf(u8, text, "-----BEGIN") != null and std.mem.indexOf(u8, text, "PRIVATE KEY-----") != null) return true;
    const prefixes = [_][]const u8{ "sk-", "sk_", "ghp_", "github_pat_", "xoxb-", "AKIA", "eyJ" };
    var start: usize = 0;
    while (start < text.len) {
        while (start < text.len and !tokenByte(text[start])) start += 1;
        var end = start;
        while (end < text.len and tokenByte(text[end])) end += 1;
        const token = text[start..end];
        for (prefixes) |prefix| {
            if (std.mem.startsWith(u8, token, prefix) and token.len >= prefix.len + minTokenTail(prefix)) return true;
        }
        start = end;
    }
    return false;
}

fn tokenByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.';
}

/// How much must follow a prefix for the token to count: enough that a word
/// like `sk-learn` or `AKIA` alone is not a key.
fn minTokenTail(prefix: []const u8) usize {
    if (std.mem.eql(u8, prefix, "AKIA")) return 16;
    if (std.mem.eql(u8, prefix, "eyJ")) return 32;
    return 16;
}

/// One index line per note, in the order given: `- [<id>](<id>.md) — <description>`.
pub fn writeIndex(writer: *std.Io.Writer, notes: []const Note) std.Io.Writer.Error!void {
    for (notes) |note| try writer.print("- [{s}]({s}" ++ note_suffix ++ ") \u{2014} {s}\n", .{ note.id, note.id, note.fields.description });
}

/// Newest first, then by id.
pub fn newestFirst(_: void, a: Note, b: Note) bool {
    if (a.updated.seconds != b.updated.seconds) return a.updated.seconds > b.updated.seconds;
    return std.mem.order(u8, a.id, b.id) == .lt;
}

const testing = std.testing;

test "ids are lowercase words, never the index's name in any case" {
    try testing.expect(validateId("table-format") == null);
    try testing.expect(validateId("a") == null);
    for ([_][]const u8{ "memory", "Memory", "MEMORY", "mEmOrY" }) |id| try testing.expectEqual(IdDefect.reserved, validateId(id).?);
    try testing.expectEqual(IdDefect.empty, validateId("").?);
    try testing.expectEqual(IdDefect.invalid_character, validateId("Table").?);
    try testing.expectEqual(IdDefect.invalid_character, validateId("a_b").?);
    try testing.expectEqual(IdDefect.leading_hyphen, validateId("-a").?);
    try testing.expectEqual(IdDefect.too_long, validateId("a" ** 65).?);
    try testing.expectEqual(IdDefect.reserved_device, validateId("con").?);
    try testing.expectEqual(IdDefect.reserved_device, validateId("com1").?);
    try testing.expect(isIndexName("MEMORY.md") and isIndexName("memory.md") and isIndexName("Memory.MD"));
    try testing.expect(idOfFile("memory.md") == null);
    try testing.expectEqualStrings("a-b", idOfFile("a-b.md").?);
}

test "a note encodes as memdir frontmatter and decodes only in that form" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const note: Note = .{
        .id = "table-format",
        .fields = .{ .type = .user, .description = "表格默认给 xlsx，不要 \"csv\"", .text = "用户要求表格默认交付 xlsx 文件。\n" },
        .updated = .{ .seconds = 1797566400 },
    };
    const bytes = try encode(arena, note);
    try testing.expectEqualStrings(
        "---\nname: \"table-format\"\ndescription: \"表格默认给 xlsx，不要 \\\"csv\\\"\"\nmetadata:\n  type: \"user\"\n  updated: \"2026-12-18T04:00:00Z\"\n  metawork: 1\n---\n\n用户要求表格默认交付 xlsx 文件。\n",
        bytes,
    );
    const decoded = try decode(arena, "table-format.md", bytes);
    try testing.expectEqualStrings(note.fields.description, decoded.fields.description);
    try testing.expectEqualStrings(note.fields.text, decoded.fields.text);
    try testing.expectEqual(note.updated.seconds, decoded.updated.seconds);
    // The name must match the file, and nothing but the canonical form passes.
    try testing.expectError(error.InvalidNote, decode(arena, "other.md", bytes));
    try testing.expectError(error.InvalidNote, decode(arena, "memory.md", bytes));
    const crlf = try std.mem.replaceOwned(u8, arena, bytes, "\n", "\r\n");
    try testing.expectError(error.InvalidNote, decode(arena, "table-format.md", crlf));
    const unquoted = try std.mem.replaceOwned(u8, arena, bytes, "type: \"user\"", "type: user");
    try testing.expectError(error.InvalidNote, decode(arena, "table-format.md", unquoted));
    const extra = try std.mem.replaceOwned(u8, arena, bytes, "  metawork: 1\n", "  metawork: 1\n  extra: \"x\"\n");
    try testing.expectError(error.InvalidNote, decode(arena, "table-format.md", extra));
    const version2 = try std.mem.replaceOwned(u8, arena, bytes, "metawork: 1", "metawork: 2");
    try testing.expectError(error.InvalidNote, decode(arena, "table-format.md", version2));
    const escaped = try std.mem.replaceOwned(u8, arena, bytes, "\"user\"", "\"\\u0075ser\"");
    try testing.expectError(error.InvalidNote, decode(arena, "table-format.md", escaped));
    try testing.expectError(error.InvalidNote, decode(arena, "table-format.md", bytes[0..60]));
}

test "fields have byte limits and one-line descriptions" {
    try testing.expect(validateFields(.{ .type = .project, .description = "d", .text = "t" }) == null);
    try testing.expectEqual(FieldDefect.description_empty, validateFields(.{ .type = .user, .description = " ", .text = "t" }).?);
    try testing.expectEqual(FieldDefect.description_not_one_line, validateFields(.{ .type = .user, .description = "a\nb", .text = "t" }).?);
    try testing.expectEqual(FieldDefect.description_too_long, validateFields(.{ .type = .user, .description = "a" ** (max_description_bytes + 1), .text = "t" }).?);
    try testing.expectEqual(FieldDefect.text_empty, validateFields(.{ .type = .user, .description = "d", .text = "\n " }).?);
    try testing.expectEqual(FieldDefect.text_too_long, validateFields(.{ .type = .user, .description = "d", .text = "a" ** (max_text_bytes + 1) }).?);
    try testing.expectEqual(FieldDefect.invalid_utf8, validateFields(.{ .type = .user, .description = "d", .text = "\xff" }).?);
}

test "timestamps round trip and reject other forms" {
    const t: Timestamp = .{ .seconds = 951782400 }; // 2000-02-29
    try testing.expectEqualStrings("2000-02-29T00:00:00Z", &t.text());
    try testing.expectEqual(t.seconds, Timestamp.parse("2000-02-29T00:00:00Z").?.seconds);
    try testing.expect(Timestamp.parse("2001-02-29T00:00:00Z") == null);
    try testing.expect(Timestamp.parse("2000-02-29T00:00:00+08:00") == null);
    try testing.expect(Timestamp.parse("2000-2-29T00:00:00Z") == null);
}

test "versions and project keys are fixed-width lowercase hex" {
    const v = Version.of("a");
    try testing.expect(Version.parse(&v.text()).?.eql(v));
    try testing.expect(Version.parse("ABCDEF0123456789") == null);
    const k = ProjectKey.of("C:\\Work\\Report");
    try testing.expect(ProjectKey.parse(&k.text()).?.eql(k));
    try testing.expect(ProjectKey.parse("0" ** 31) == null);
}

test "credential shapes: known prefixes and PEM keys, not hashes or digests" {
    try testing.expect(looksLikeCredential("my key is sk-abcdefghijklmnop1234"));
    try testing.expect(looksLikeCredential("token ghp_0123456789abcdefABCDEF"));
    try testing.expect(looksLikeCredential("AKIAIOSFODNN7EXAMPLE"));
    try testing.expect(looksLikeCredential("-----BEGIN RSA PRIVATE KEY-----\nabc"));
    try testing.expect(!looksLikeCredential("we use sk-learn for this"));
    try testing.expect(!looksLikeCredential("released at commit 9fceb02d0ae598e95dc970b74767f19372d61af8"));
    try testing.expect(!looksLikeCredential("sha256 e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"));
    try testing.expect(!looksLikeCredential("AKIA is the AWS access key prefix"));
}

test "index lines follow the memdir form" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeIndex(&out.writer, &.{.{ .id = "a", .fields = .{ .type = .user, .description = "first", .text = "x" }, .updated = .{ .seconds = 0 } }});
    try testing.expectEqualStrings("- [a](a.md) \u{2014} first\n", out.written());
}
