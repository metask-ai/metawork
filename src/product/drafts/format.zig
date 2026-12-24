//! The drafts' own types, limits and the two encodings Product Control owns
//! for them: the files under `<data>/drafts/<store>/` (snake_case, `schema`
//! 2) and the Renderer Bridge values (camelCase). Both decode strictly: an
//! unknown or missing key, a duplicate key, another type or a value past its
//! limit is not understood, and nothing in it is trusted.
//!
//! Transition, registered as 草稿 schema 1 的读取 in
//! docs/transition-compatibility.md: a file of schema 1, which releases
//! 0.3.8 to 0.3.11 wrote, reads as a draft that quotes nothing, and an inbox
//! message it kept with `> ` before each line reads without them. It is
//! never written; the next write of its slot is of schema 2.

const std = @import("std");
const quote = @import("product_task_quote");

pub const Quote = quote.Quote;

pub const schema: u32 = 2;
/// The schema only read; see the transition above.
const legacy_schema: u32 = 1;

/// The text of a text draft, in UTF-8 bytes: twice the send limit, so an
/// oversized draft can still be kept for editing.
pub const max_text_bytes: usize = 512 * 1024;
/// A Skill draft's identity and arguments together, as the Renderer counts them.
pub const max_skill_bytes: usize = 128 * 1024;
pub const max_skill_field_bytes: usize = 64 * 1024;
pub const max_skill_arguments: usize = 64;
/// The inbox message a handoff may quote in its first input.
pub const max_quote_bytes: usize = 256 * 1024;
/// The passages a draft quotes, together. The Composer holds a message, its
/// quotes included, to the same.
pub const max_quotes_bytes: usize = 256 * 1024;
/// One file on disk.
pub const max_file_bytes: usize = 1024 * 1024;
/// One value as the Renderer sends and reads it: it must fit one Bridge
/// message (Native SDK: 1 MiB) with its envelope.
pub const max_wire_bytes: usize = 1024 * 1024 - 16 * 1024;
/// One handoff record; they are all listed in one reply.
pub const max_handoff_bytes: usize = 4 * 1024;
pub const max_handoffs: usize = 128;
pub const max_aliases: usize = 16;
pub const max_reference_bytes: usize = 512;
/// Files in one store directory, and their bytes together.
pub const max_slots: usize = 4096;
pub const max_store_bytes: u64 = 64 * 1024 * 1024;

pub const Error = error{ InvalidDraft, OutOfMemory };

/// Where a draft belongs. Task and Workspace ids are those of the history
/// whose identity names the store directory.
pub const Slot = union(enum) {
    task: u64,
    new: NewKey,
    handoff: OperationId,

    pub const max_name_bytes = 64;

    pub fn fileName(self: Slot, buffer: *[max_name_bytes]u8) []const u8 {
        return switch (self) {
            .task => |id| std.fmt.bufPrint(buffer, "task-{d}.json", .{id}),
            .new => |key| switch (key) {
                .unscoped => std.fmt.bufPrint(buffer, "new-unscoped.json", .{}),
                .workspace => |id| std.fmt.bufPrint(buffer, "new-{d}.json", .{id}),
                .handoff => |operation| std.fmt.bufPrint(buffer, "new-handoff-{s}.json", .{operation}),
            },
            .handoff => |operation| std.fmt.bufPrint(buffer, "handoff-{s}.json", .{operation}),
        } catch unreachable;
    }

    /// The slot a file name stands for; null for any other name.
    pub fn parseFileName(name: []const u8) ?Slot {
        if (!std.mem.endsWith(u8, name, ".json")) return null;
        const stem = name[0 .. name.len - ".json".len];
        if (std.mem.startsWith(u8, stem, "task-")) return .{ .task = parseId(stem["task-".len..]) orelse return null };
        if (std.mem.startsWith(u8, stem, "new-handoff-")) return .{ .new = .{ .handoff = parseOperation(stem["new-handoff-".len..]) orelse return null } };
        if (std.mem.eql(u8, stem, "new-unscoped")) return .{ .new = .unscoped };
        if (std.mem.startsWith(u8, stem, "new-")) return .{ .new = .{ .workspace = parseId(stem["new-".len..]) orelse return null } };
        if (std.mem.startsWith(u8, stem, "handoff-")) return .{ .handoff = parseOperation(stem["handoff-".len..]) orelse return null };
        return null;
    }

    pub fn eql(a: Slot, b: Slot) bool {
        return switch (a) {
            .task => |id| b == .task and b.task == id,
            .handoff => |op| b == .handoff and std.mem.eql(u8, &op, &b.handoff),
            .new => |key| b == .new and key.eql(b.new),
        };
    }
};

pub const NewKey = union(enum) {
    unscoped,
    workspace: u64,
    handoff: OperationId,

    pub fn eql(a: NewKey, b: NewKey) bool {
        return switch (a) {
            .unscoped => b == .unscoped,
            .workspace => |id| b == .workspace and b.workspace == id,
            .handoff => |op| b == .handoff and std.mem.eql(u8, &op, &b.handoff),
        };
    }
};

/// A handoff's operation id: 32 lowercase hex digits.
pub const OperationId = [32]u8;
/// The history store's identity, which names a store directory.
pub const StoreIdentity = [32]u8;

pub const Text = struct {
    text: []const u8,
    /// What the draft quotes, apart from its text (src/product/task/quote.zig).
    quotes: []const Quote = &.{},
    attachments_reload_required: bool = false,
};

pub const Skill = struct {
    /// Null when a selection rebuilt from an earlier message could not be
    /// confirmed against the catalog: the user must choose it again.
    skill_policy_key: ?[]const u8,
    skill_id: []const u8,
    invocation_name: []const u8,
    display_name: []const u8,
    catalog_revision: []const u8,
    selection_revision: []const u8,
    argument_names: []const []const u8,
    argument_values: []const []const u8,
    max_values: u32,
    quotes: []const Quote = &.{},
    attachments_reload_required: bool = false,
};

/// What the Composer held. Attachments never persist: a draft that had
/// them carries only `attachments_reload_required`.
pub const Draft = union(enum) { text: Text, skill: Skill };

/// The New task slot's working directory: the project's own, or one the
/// user chose (null is the Automatic Workspace).
pub const Directory = union(enum) { project_default, explicit: ?u64 };

/// The inbox message as plain text, and whether the first input quotes it.
pub const OriginalMessage = struct { text: []const u8, included: bool };

pub const NewDraft = struct {
    directory: Directory,
    draft: Draft,
    /// Only a handoff's slot may quote the inbox message.
    original_message: ?OriginalMessage = null,
};

pub const HandoffSource = struct {
    /// The inbox account scope: 64 lowercase hex digits.
    account: []const u8,
    referenced: []const u8,
    canonical: []const u8,
};

pub const Model = struct { source_id: []const u8, model_id: []const u8 };

/// An inbox handoff that has not created its Task yet. `pending_workspace`
/// is set while a creation was sent and its outcome is not known.
pub const HandoffRecord = struct {
    source: HandoffSource,
    title: ?[]const u8,
    aliases: []const []const u8,
    model: ?Model,
    pending_workspace: ?u64,
};

pub const Value = union(enum) {
    task: Draft,
    new: NewDraft,
    handoff: HandoffRecord,

    pub fn kind(self: Value) std.meta.Tag(Slot) {
        return switch (self) {
            inline else => |_, tag| @field(std.meta.Tag(Slot), @tagName(tag)),
        };
    }
};

/// Whether `value` may be stored in `slot`.
pub fn validate(slot: Slot, value: Value) Error!void {
    if (value.kind() != std.meta.activeTag(slot)) return error.InvalidDraft;
    switch (value) {
        .task => |draft| try validateDraft(draft),
        .new => |new| {
            try validateDraft(new.draft);
            if (new.directory == .explicit) if (new.directory.explicit) |id| if (id == 0) return error.InvalidDraft;
            if (new.original_message) |message| {
                if (slot.new != .handoff or message.text.len > max_quote_bytes or !std.unicode.utf8ValidateSlice(message.text)) return error.InvalidDraft;
            }
        },
        .handoff => |record| try validateHandoff(record),
    }
}

fn validateDraft(draft: Draft) Error!void {
    const quotes = switch (draft) {
        inline else => |value| value.quotes,
    };
    if (!quote.valid(quotes)) return error.InvalidDraft;
    var quoted: usize = 0;
    for (quotes) |value| quoted += value.text.len;
    if (quoted > max_quotes_bytes) return error.InvalidDraft;
    switch (draft) {
        .text => |text| if (text.text.len > max_text_bytes or !std.unicode.utf8ValidateSlice(text.text)) return error.InvalidDraft,
        .skill => |skill| {
            if (skill.max_values > max_skill_arguments or skill.argument_names.len > skill.max_values or
                skill.argument_values.len > max_skill_arguments) return error.InvalidDraft;
            var total: usize = 0;
            if (skill.skill_policy_key) |policy| {
                if (policy.len == 0 or policy.len > max_skill_field_bytes or !std.unicode.utf8ValidateSlice(policy)) return error.InvalidDraft;
                total += policy.len;
            }
            inline for (.{ "skill_id", "invocation_name", "display_name", "catalog_revision", "selection_revision" }) |name| {
                const text = @field(skill, name);
                if (text.len == 0 or text.len > max_skill_field_bytes or !std.unicode.utf8ValidateSlice(text)) return error.InvalidDraft;
                total += text.len;
            }
            for (skill.argument_names) |name| {
                if (name.len == 0 or name.len > max_skill_field_bytes or !std.unicode.utf8ValidateSlice(name)) return error.InvalidDraft;
                total += name.len;
            }
            for (skill.argument_values) |value| {
                if (value.len > max_skill_field_bytes or !std.unicode.utf8ValidateSlice(value)) return error.InvalidDraft;
                total += value.len;
            }
            if (total > max_skill_bytes) return error.InvalidDraft;
        },
    }
}

fn validateHandoff(record: HandoffRecord) Error!void {
    if (record.source.account.len != 64 or !isLowerHex(record.source.account)) return error.InvalidDraft;
    for ([_][]const u8{ record.source.referenced, record.source.canonical }) |reference|
        if (!validReference(reference)) return error.InvalidDraft;
    if (record.title) |title| if (title.len > max_handoff_bytes or !std.unicode.utf8ValidateSlice(title)) return error.InvalidDraft;
    if (record.aliases.len > max_aliases) return error.InvalidDraft;
    for (record.aliases) |alias| if (!validReference(alias)) return error.InvalidDraft;
    if (record.model) |model| for ([_][]const u8{ model.source_id, model.model_id }) |text|
        if (text.len == 0 or text.len > max_reference_bytes or !std.unicode.utf8ValidateSlice(text)) return error.InvalidDraft;
    if (record.pending_workspace) |id| if (id == 0) return error.InvalidDraft;
}

fn validReference(text: []const u8) bool {
    return text.len != 0 and text.len <= max_reference_bytes and std.unicode.utf8ValidateSlice(text);
}

fn isLowerHex(text: []const u8) bool {
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// A canonical decimal id: no sign, no leading zero, not zero, fits u64.
pub fn parseId(text: []const u8) ?u64 {
    if (text.len == 0 or text.len > 20 or text[0] == '0') return null;
    for (text) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseUnsigned(u64, text, 10) catch null;
}

pub fn parseOperation(text: []const u8) ?OperationId {
    if (text.len != 32 or !isLowerHex(text)) return null;
    return text[0..32].*;
}

/// Key spelling of one encoding.
pub const Case = enum { snake, camel };

fn keyName(comptime case: Case, comptime snake: []const u8) []const u8 {
    if (case == .snake) return snake;
    var out: []const u8 = "";
    var upper = false;
    for (snake) |c| {
        if (c == '_') {
            upper = true;
        } else {
            out = out ++ &[_]u8{if (upper) std.ascii.toUpper(c) else c};
            upper = false;
        }
    }
    return out;
}

// ---------------------------------------------------------------- decoding

/// Decodes a file's bytes. Strings point into `arena`'s copy.
pub fn decodeFile(arena: std.mem.Allocator, slot: Slot, bytes: []const u8) Error!Value {
    if (bytes.len > max_file_bytes) return error.InvalidDraft;
    if (std.meta.activeTag(slot) == .handoff and bytes.len > max_handoff_bytes) return error.InvalidDraft;
    const root = parseObject(arena, bytes) catch |err| return mapError(err);
    const value = decodeValue(arena, .snake, std.meta.activeTag(slot), root, true) catch |err| return mapError(err);
    try validate(slot, value);
    return value;
}

/// Decodes a value the Renderer sent for `slot`. Strings point into the
/// parsed value; lists are allocated in `arena`.
pub fn decodeWire(arena: std.mem.Allocator, slot: Slot, value: std.json.Value) Error!Value {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidDraft,
    };
    const decoded = decodeValue(arena, .camel, std.meta.activeTag(slot), object, false) catch |err| return mapError(err);
    try validate(slot, decoded);
    return decoded;
}

fn mapError(err: anyerror) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidDraft;
}

fn parseObject(arena: std.mem.Allocator, bytes: []const u8) !std.json.ObjectMap {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .duplicate_field_behavior = .@"error" });
    return switch (root) {
        .object => |object| object,
        else => error.InvalidDraft,
    };
}

fn exactKeys(object: std.json.ObjectMap, keys: []const []const u8) !void {
    return exactKeysWith(object, keys, false);
}

/// The object has exactly `keys`, and `schema` too when `file`.
fn exactKeysWith(object: std.json.ObjectMap, keys: []const []const u8, file: bool) !void {
    if (object.count() != keys.len + @intFromBool(file)) return error.InvalidDraft;
    if (file and !object.contains("schema")) return error.InvalidDraft;
    for (keys) |name| if (!object.contains(name)) return error.InvalidDraft;
}

fn member(object: std.json.ObjectMap, name: []const u8) !std.json.Value {
    return object.get(name) orelse error.InvalidDraft;
}

fn string(value: std.json.Value) ![]const u8 {
    return switch (value) {
        .string => |text| text,
        else => error.InvalidDraft,
    };
}

fn optionalString(value: std.json.Value) !?[]const u8 {
    return switch (value) {
        .null => null,
        .string => |text| text,
        else => error.InvalidDraft,
    };
}

fn boolean(value: std.json.Value) !bool {
    return switch (value) {
        .bool => |flag| flag,
        else => error.InvalidDraft,
    };
}

fn objectOf(value: std.json.Value) !std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => error.InvalidDraft,
    };
}

fn idText(value: std.json.Value) !u64 {
    return parseId(try string(value)) orelse error.InvalidDraft;
}

fn optionalId(value: std.json.Value) !?u64 {
    return if (value == .null) null else try idText(value);
}

/// Schema 1 only: a quoted message had `> ` before each of its lines.
fn withoutQuoteMarks(arena: std.mem.Allocator, marked: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = try .initCapacity(arena, marked.len);
    var lines = std.mem.splitScalar(u8, marked, '\n');
    while (lines.next()) |line| {
        text.appendSliceAssumeCapacity(if (std.mem.startsWith(u8, line, "> ")) line["> ".len..] else line);
        if (lines.index != null) text.appendAssumeCapacity('\n');
    }
    return text.items;
}

fn strings(arena: std.mem.Allocator, value: std.json.Value) ![]const []const u8 {
    const items = switch (value) {
        .array => |array| array.items,
        else => return error.InvalidDraft,
    };
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *slot| slot.* = try string(item);
    return out;
}

fn decodeValue(arena: std.mem.Allocator, comptime case: Case, kind: std.meta.Tag(Slot), object: std.json.ObjectMap, comptime file: bool) !Value {
    var legacy = false;
    if (file) {
        const version = try member(object, "schema");
        if (version != .integer or (version.integer != schema and version.integer != legacy_schema)) return error.InvalidDraft;
        legacy = version.integer == legacy_schema;
    }
    switch (kind) {
        .task => {
            try exactKeysWith(object, &.{"draft"}, file);
            return .{ .task = try decodeDraft(arena, case, try objectOf(try member(object, "draft")), legacy) };
        },
        .new => {
            try exactKeysWith(object, &.{ "directory", "draft", comptime keyName(case, "original_message") }, file);
            const directory = try objectOf(try member(object, "directory"));
            const directory_kind = try string(try member(directory, "kind"));
            const decoded_directory: Directory = if (std.mem.eql(u8, directory_kind, "project_default")) project: {
                try exactKeys(directory, &.{"kind"});
                break :project .project_default;
            } else if (std.mem.eql(u8, directory_kind, "explicit")) explicit: {
                try exactKeys(directory, &.{ "kind", comptime keyName(case, "workspace_id") });
                break :explicit .{ .explicit = try optionalId(try member(directory, comptime keyName(case, "workspace_id"))) };
            } else return error.InvalidDraft;
            const message_value = try member(object, comptime keyName(case, "original_message"));
            const message: ?OriginalMessage = if (message_value == .null) null else message: {
                const message = try objectOf(message_value);
                const text_key = if (legacy) "quote" else "text";
                try exactKeys(message, &.{ text_key, "included" });
                const text = try string(try member(message, text_key));
                break :message .{
                    .text = if (legacy) try withoutQuoteMarks(arena, text) else text,
                    .included = try boolean(try member(message, "included")),
                };
            };
            return .{ .new = .{
                .directory = decoded_directory,
                .draft = try decodeDraft(arena, case, try objectOf(try member(object, "draft")), legacy),
                .original_message = message,
            } };
        },
        .handoff => {
            try exactKeysWith(object, &.{ "source", "title", "aliases", "model", comptime keyName(case, "pending_workspace") }, file);
            const source = try objectOf(try member(object, "source"));
            try exactKeys(source, &.{ "account", "referenced", "canonical" });
            const model_value = try member(object, "model");
            const model: ?Model = if (model_value == .null) null else model: {
                const model = try objectOf(model_value);
                try exactKeys(model, &.{ comptime keyName(case, "source_id"), comptime keyName(case, "model_id") });
                break :model .{
                    .source_id = try string(try member(model, comptime keyName(case, "source_id"))),
                    .model_id = try string(try member(model, comptime keyName(case, "model_id"))),
                };
            };
            return .{ .handoff = .{
                .source = .{
                    .account = try string(try member(source, "account")),
                    .referenced = try string(try member(source, "referenced")),
                    .canonical = try string(try member(source, "canonical")),
                },
                .title = try optionalString(try member(object, "title")),
                .aliases = try strings(arena, try member(object, "aliases")),
                .model = model,
                .pending_workspace = try optionalId(try member(object, comptime keyName(case, "pending_workspace"))),
            } };
        },
    }
}

/// The object has exactly `keys` and, unless it is `legacy`, `quotes`.
fn exactDraftKeys(object: std.json.ObjectMap, keys: []const []const u8, legacy: bool) !void {
    if (object.count() != keys.len + @intFromBool(!legacy) or (!legacy and !object.contains("quotes"))) return error.InvalidDraft;
    for (keys) |name| if (!object.contains(name)) return error.InvalidDraft;
}

fn decodeQuotes(arena: std.mem.Allocator, object: std.json.ObjectMap, legacy: bool) ![]const Quote {
    if (legacy) return &.{};
    const items = switch (try member(object, "quotes")) {
        .array => |array| array.items,
        else => return error.InvalidDraft,
    };
    if (items.len > quote.max_per_message) return error.InvalidDraft;
    const quotes = try arena.alloc(Quote, items.len);
    for (items, quotes) |item, *target| {
        const value = try objectOf(item);
        try exactKeys(value, &.{ "source", "text" });
        target.* = .{
            .source = std.meta.stringToEnum(quote.Source, try string(try member(value, "source"))) orelse return error.InvalidDraft,
            .text = try string(try member(value, "text")),
        };
    }
    return quotes;
}

fn decodeDraft(arena: std.mem.Allocator, comptime case: Case, object: std.json.ObjectMap, legacy: bool) !Draft {
    const kind = try string(try member(object, "kind"));
    const reload = comptime keyName(case, "attachments_reload_required");
    if (std.mem.eql(u8, kind, "text")) {
        try exactDraftKeys(object, &.{ "kind", "text", reload }, legacy);
        return .{ .text = .{
            .text = try string(try member(object, "text")),
            .quotes = try decodeQuotes(arena, object, legacy),
            .attachments_reload_required = try boolean(try member(object, reload)),
        } };
    }
    if (!std.mem.eql(u8, kind, "skill")) return error.InvalidDraft;
    const names = comptime [_][]const u8{
        "kind",                              keyName(case, "skill_policy_key"),
        keyName(case, "skill_id"),           keyName(case, "invocation_name"),
        keyName(case, "display_name"),       keyName(case, "catalog_revision"),
        keyName(case, "selection_revision"), keyName(case, "argument_names"),
        keyName(case, "argument_values"),    keyName(case, "max_values"),
        reload,
    };
    try exactDraftKeys(object, &names, legacy);
    const max_values = try member(object, comptime keyName(case, "max_values"));
    if (max_values != .integer or max_values.integer < 0 or max_values.integer > max_skill_arguments) return error.InvalidDraft;
    return .{ .skill = .{
        .skill_policy_key = try optionalString(try member(object, comptime keyName(case, "skill_policy_key"))),
        .skill_id = try string(try member(object, comptime keyName(case, "skill_id"))),
        .invocation_name = try string(try member(object, comptime keyName(case, "invocation_name"))),
        .display_name = try string(try member(object, comptime keyName(case, "display_name"))),
        .catalog_revision = try string(try member(object, comptime keyName(case, "catalog_revision"))),
        .selection_revision = try string(try member(object, comptime keyName(case, "selection_revision"))),
        .argument_names = try strings(arena, try member(object, comptime keyName(case, "argument_names"))),
        .argument_values = try strings(arena, try member(object, comptime keyName(case, "argument_values"))),
        .max_values = @intCast(max_values.integer),
        .quotes = try decodeQuotes(arena, object, legacy),
        .attachments_reload_required = try boolean(try member(object, reload)),
    } };
}

// ---------------------------------------------------------------- encoding

/// The file's bytes for `value`.
pub fn encodeFile(allocator: std.mem.Allocator, value: Value) std.mem.Allocator.Error![]u8 {
    return encode(allocator, .snake, value, true);
}

/// The Renderer's view of `value`, as a JSON object.
pub fn encodeWire(allocator: std.mem.Allocator, value: Value) std.mem.Allocator.Error![]u8 {
    return encode(allocator, .camel, value, false);
}

fn encode(allocator: std.mem.Allocator, comptime case: Case, value: Value, comptime file: bool) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var stream: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    writeValue(case, &stream, value, file) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn writeValue(comptime case: Case, stream: *std.json.Stringify, value: Value, comptime file: bool) std.Io.Writer.Error!void {
    try stream.beginObject();
    if (file) {
        try stream.objectField("schema");
        try stream.write(schema);
    }
    switch (value) {
        .task => |draft| {
            try stream.objectField("draft");
            try writeDraft(case, stream, draft);
        },
        .new => |new| {
            try stream.objectField("directory");
            try stream.beginObject();
            switch (new.directory) {
                .project_default => {
                    try stream.objectField("kind");
                    try stream.write("project_default");
                },
                .explicit => |id| {
                    try stream.objectField("kind");
                    try stream.write("explicit");
                    try stream.objectField(comptime keyName(case, "workspace_id"));
                    try writeOptionalId(stream, id);
                },
            }
            try stream.endObject();
            try stream.objectField("draft");
            try writeDraft(case, stream, new.draft);
            try stream.objectField(comptime keyName(case, "original_message"));
            if (new.original_message) |message| {
                try stream.beginObject();
                try stream.objectField("text");
                try stream.write(message.text);
                try stream.objectField("included");
                try stream.write(message.included);
                try stream.endObject();
            } else try stream.write(null);
        },
        .handoff => |record| try writeHandoffFields(case, stream, record),
    }
    try stream.endObject();
}

/// The record's fields, inside an object the caller opened.
pub fn writeHandoffFields(comptime case: Case, stream: *std.json.Stringify, record: HandoffRecord) std.Io.Writer.Error!void {
    try stream.objectField("source");
    try stream.beginObject();
    try stream.objectField("account");
    try stream.write(record.source.account);
    try stream.objectField("referenced");
    try stream.write(record.source.referenced);
    try stream.objectField("canonical");
    try stream.write(record.source.canonical);
    try stream.endObject();
    try stream.objectField("title");
    try stream.write(record.title);
    try stream.objectField("aliases");
    try stream.write(record.aliases);
    try stream.objectField("model");
    if (record.model) |model| {
        try stream.beginObject();
        try stream.objectField(comptime keyName(case, "source_id"));
        try stream.write(model.source_id);
        try stream.objectField(comptime keyName(case, "model_id"));
        try stream.write(model.model_id);
        try stream.endObject();
    } else try stream.write(null);
    try stream.objectField(comptime keyName(case, "pending_workspace"));
    try writeOptionalId(stream, record.pending_workspace);
}

fn writeOptionalId(stream: *std.json.Stringify, id: ?u64) std.Io.Writer.Error!void {
    if (id) |value| {
        var buffer: [20]u8 = undefined;
        try stream.write(std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable);
    } else try stream.write(null);
}

fn writeDraft(comptime case: Case, stream: *std.json.Stringify, draft: Draft) std.Io.Writer.Error!void {
    try stream.beginObject();
    switch (draft) {
        .text => |text| {
            try stream.objectField("kind");
            try stream.write("text");
            try stream.objectField("text");
            try stream.write(text.text);
            try stream.objectField("quotes");
            try stream.write(text.quotes);
            try stream.objectField(comptime keyName(case, "attachments_reload_required"));
            try stream.write(text.attachments_reload_required);
        },
        .skill => |skill| {
            try stream.objectField("kind");
            try stream.write("skill");
            inline for (.{ "skill_policy_key", "skill_id", "invocation_name", "display_name", "catalog_revision", "selection_revision", "argument_names", "argument_values", "max_values", "quotes", "attachments_reload_required" }) |name| {
                try stream.objectField(comptime keyName(case, name));
                try stream.write(@field(skill, name));
            }
        },
    }
    try stream.endObject();
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn roundTrip(slot: Slot, value: Value) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try encodeFile(testing.allocator, value);
    defer testing.allocator.free(bytes);
    const decoded = try decodeFile(arena, slot, bytes);
    const again = try encodeFile(testing.allocator, decoded);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(bytes, again);
    const wire = try encodeWire(testing.allocator, value);
    defer testing.allocator.free(wire);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, wire, .{});
    const from_wire = try decodeWire(arena, slot, parsed);
    const wire_again = try encodeWire(testing.allocator, from_wire);
    defer testing.allocator.free(wire_again);
    try testing.expectEqualStrings(wire, wire_again);
}

const sample_skill: Draft = .{ .skill = .{
    .skill_policy_key = "user:pdf",
    .skill_id = "pdf@1",
    .invocation_name = "pdf",
    .display_name = "PDF",
    .catalog_revision = "7",
    .selection_revision = "3",
    .argument_names = &.{"file"},
    .argument_values = &.{"report.pdf"},
    .max_values = 1,
    .quotes = &.{.{ .source = .assistant, .text = "1. open it\n2. read it" }},
    .attachments_reload_required = true,
} };

test "drafts format: every slot kind round-trips through the file and the wire" {
    try roundTrip(.{ .task = 12 }, .{ .task = .{ .text = .{ .text = "你好 \"draft\"\n", .quotes = &.{ .{ .source = .user, .text = "引用\n" }, .{ .source = .inbox, .text = "Ana" } } } } });
    try roundTrip(.{ .task = 12 }, .{ .task = sample_skill });
    try roundTrip(.{ .new = .unscoped }, .{ .new = .{ .directory = .{ .explicit = null }, .draft = .{ .text = .{ .text = "x", .attachments_reload_required = true } } } });
    try roundTrip(.{ .new = .{ .workspace = 3 } }, .{ .new = .{ .directory = .project_default, .draft = sample_skill } });
    const op = "0123456789abcdef0123456789abcdef".*;
    try roundTrip(.{ .new = .{ .handoff = op } }, .{ .new = .{
        .directory = .{ .explicit = 5 },
        .draft = .{ .text = .{ .text = "继续 #T-1" } },
        .original_message = .{ .text = "Ana · #T-1\nhi", .included = true },
    } });
    try roundTrip(.{ .handoff = op }, .{ .handoff = .{
        .source = .{ .account = "a" ** 64, .referenced = "T-1", .canonical = "T-1" },
        .title = "Review",
        .aliases = &.{"T-1"},
        .model = .{ .source_id = "metask", .model_id = "m" },
        .pending_workspace = 9,
    } });
}

test "drafts format: the file encoding is fixed" {
    const bytes = try encodeFile(testing.allocator, .{ .task = .{ .text = .{ .text = "hi", .quotes = &.{.{ .source = .assistant, .text = "a" }} } } });
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("{\"schema\":2,\"draft\":{\"kind\":\"text\",\"text\":\"hi\",\"quotes\":[{\"source\":\"assistant\",\"text\":\"a\"}],\"attachments_reload_required\":false}}", bytes);
    const wire = try encodeWire(testing.allocator, .{ .new = .{ .directory = .{ .explicit = 4 }, .draft = .{ .text = .{ .text = "" } } } });
    defer testing.allocator.free(wire);
    try testing.expectEqualStrings("{\"directory\":{\"kind\":\"explicit\",\"workspaceId\":\"4\"},\"draft\":{\"kind\":\"text\",\"text\":\"\",\"quotes\":[],\"attachmentsReloadRequired\":false},\"originalMessage\":null}", wire);
}

test "drafts format: anything not understood is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const op = "0123456789abcdef0123456789abcdef".*;
    for ([_]struct { Slot, []const u8 }{
        .{ .{ .task = 1 }, "{\"schema\":3,\"draft\":{\"kind\":\"text\",\"text\":\"\",\"quotes\":[],\"attachments_reload_required\":false}}" },
        // Each schema has its own keys: quotes came with the second.
        .{ .{ .task = 1 }, "{\"schema\":2,\"draft\":{\"kind\":\"text\",\"text\":\"\",\"attachments_reload_required\":false}}" },
        .{ .{ .task = 1 }, "{\"schema\":1,\"draft\":{\"kind\":\"text\",\"text\":\"\",\"quotes\":[],\"attachments_reload_required\":false}}" },
        .{ .{ .task = 1 }, "{\"schema\":2,\"draft\":{\"kind\":\"text\",\"text\":\"\",\"quotes\":null,\"attachments_reload_required\":false}}" },
        .{ .{ .task = 1 }, "{\"schema\":2,\"draft\":{\"kind\":\"text\",\"text\":\"\",\"quotes\":[{\"source\":\"tool\",\"text\":\"a\"}],\"attachments_reload_required\":false}}" },
        .{ .{ .task = 1 }, "{\"schema\":2,\"draft\":{\"kind\":\"text\",\"text\":\"\",\"quotes\":[{\"source\":\"user\",\"text\":\" \"}],\"attachments_reload_required\":false}}" },
        .{ .{ .task = 1 }, "{\"schema\":2,\"draft\":{\"kind\":\"text\",\"text\":\"\",\"quotes\":[{\"source\":\"user\"}],\"attachments_reload_required\":false}}" },
        .{ .{ .task = 1 }, "{\"draft\":{\"kind\":\"text\",\"text\":\"\",\"attachments_reload_required\":false}}" },
        .{ .{ .task = 1 }, "{\"schema\":1,\"draft\":{\"kind\":\"text\",\"text\":\"\",\"attachments_reload_required\":false},\"extra\":1}" },
        .{ .{ .task = 1 }, "{\"schema\":1,\"draft\":{\"kind\":\"text\",\"text\":\"\"}}" },
        .{ .{ .task = 1 }, "{\"schema\":1,\"schema\":1,\"draft\":{\"kind\":\"text\",\"text\":\"\",\"attachments_reload_required\":false}}" },
        .{ .{ .task = 1 }, "{\"schema\":1,\"draft\":{\"kind\":\"multimodal\",\"text\":\"\",\"attachments_reload_required\":false}}" },
        .{ .{ .task = 1 }, "{\"schema\":1,\"draft\":{\"kind\":\"text\",\"text\":1,\"attachments_reload_required\":false}}" },
        .{ .{ .new = .unscoped }, "{\"schema\":1,\"directory\":{\"kind\":\"explicit\",\"workspace_id\":\"0\"},\"draft\":{\"kind\":\"text\",\"text\":\"\",\"attachments_reload_required\":false},\"original_message\":null}" },
        .{ .{ .new = .unscoped }, "{\"schema\":1,\"directory\":{\"kind\":\"explicit\",\"workspace_id\":\"07\"},\"draft\":{\"kind\":\"text\",\"text\":\"\",\"attachments_reload_required\":false},\"original_message\":null}" },
        // The message lost its marks with the second schema.
        .{ .{ .new = .{ .handoff = op } }, "{\"schema\":2,\"directory\":{\"kind\":\"project_default\"},\"draft\":{\"kind\":\"text\",\"text\":\"\",\"quotes\":[],\"attachments_reload_required\":false},\"original_message\":{\"quote\":\"q\",\"included\":true}}" },
        .{ .{ .new = .{ .handoff = op } }, "{\"schema\":1,\"directory\":{\"kind\":\"project_default\"},\"draft\":{\"kind\":\"text\",\"text\":\"\",\"attachments_reload_required\":false},\"original_message\":{\"text\":\"q\",\"included\":true}}" },
        // Only a handoff's slot quotes the inbox message.
        .{ .{ .new = .unscoped }, "{\"schema\":1,\"directory\":{\"kind\":\"project_default\"},\"draft\":{\"kind\":\"text\",\"text\":\"\",\"attachments_reload_required\":false},\"original_message\":{\"quote\":\"q\",\"included\":true}}" },
        .{ .{ .handoff = op }, "{\"schema\":1,\"source\":{\"account\":\"ab\",\"referenced\":\"T\",\"canonical\":\"T\"},\"title\":null,\"aliases\":[],\"model\":null,\"pending_workspace\":null}" },
        .{ .{ .task = 1 }, "[]" },
        .{ .{ .task = 1 }, "not json" },
    }) |case| {
        if (decodeFile(arena, case[0], case[1])) |_| {
            std.debug.print("accepted: {s}\n", .{case[1]});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.InvalidDraft, err);
    }
    // A value of another slot's kind.
    const task_bytes = try encodeFile(testing.allocator, .{ .task = .{ .text = .{ .text = "x" } } });
    defer testing.allocator.free(task_bytes);
    try testing.expectError(error.InvalidDraft, decodeFile(arena, .{ .new = .unscoped }, task_bytes));
}

test "drafts format: an inbox message of schema 1 loses one mark on each line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][2][]const u8{
        .{ "> Ana · #T-1\\n> \\n> > nested\\n> end", "Ana · #T-1\n\n> nested\nend" },
        // Never written so, and still kept whole.
        .{ "Ana\\n>x\\n", "Ana\n>x\n" },
        .{ "", "" },
    }) |case| {
        const bytes = try std.fmt.allocPrint(arena_state.allocator(), "{{\"schema\":1,\"directory\":{{\"kind\":\"project_default\"}},\"draft\":{{\"kind\":\"text\",\"text\":\"\",\"attachments_reload_required\":false}},\"original_message\":{{\"quote\":\"{s}\",\"included\":true}}}}", .{case[0]});
        const value = try decodeFile(arena_state.allocator(), .{ .new = .{ .handoff = "0123456789abcdef0123456789abcdef".* } }, bytes);
        try testing.expectEqualStrings(case[1], value.new.original_message.?.text);
        try testing.expect(value.new.original_message.?.included);
    }
}

test "drafts format: limits hold at their edge" {
    const at = try testing.allocator.alloc(u8, max_text_bytes);
    defer testing.allocator.free(at);
    @memset(at, 'a');
    try validate(.{ .task = 1 }, .{ .task = .{ .text = .{ .text = at } } });
    const past = try testing.allocator.alloc(u8, max_text_bytes + 1);
    defer testing.allocator.free(past);
    @memset(past, 'a');
    try testing.expectError(error.InvalidDraft, validate(.{ .task = 1 }, .{ .task = .{ .text = .{ .text = past } } }));
    try testing.expectError(error.InvalidDraft, validate(.{ .task = 1 }, .{ .task = .{ .text = .{ .text = "\xff" } } }));
    const quoted: Quote = .{ .source = .assistant, .text = at[0 .. max_quotes_bytes / 2] };
    try validate(.{ .task = 1 }, .{ .task = .{ .text = .{ .text = "", .quotes = &.{ quoted, quoted } } } });
    try testing.expectError(error.InvalidDraft, validate(.{ .task = 1 }, .{ .task = .{ .text = .{ .text = "", .quotes = &.{ quoted, quoted, .{ .source = .user, .text = "a" } } } } }));
    var skill = sample_skill.skill;
    skill.max_values = 0;
    try testing.expectError(error.InvalidDraft, validate(.{ .task = 1 }, .{ .task = .{ .skill = skill } }));
    skill = sample_skill.skill;
    skill.skill_policy_key = "";
    try testing.expectError(error.InvalidDraft, validate(.{ .task = 1 }, .{ .task = .{ .skill = skill } }));
    // A selection to choose again has no key.
    skill.skill_policy_key = null;
    try validate(.{ .task = 1 }, .{ .task = .{ .skill = skill } });
}

test "drafts format: file names name exactly one slot" {
    var buffer: [Slot.max_name_bytes]u8 = undefined;
    const op = "0123456789abcdef0123456789abcdef".*;
    for ([_]Slot{ .{ .task = 18446744073709551615 }, .{ .new = .unscoped }, .{ .new = .{ .workspace = 7 } }, .{ .new = .{ .handoff = op } }, .{ .handoff = op } }) |slot| {
        const name = slot.fileName(&buffer);
        try testing.expect(Slot.parseFileName(name).?.eql(slot));
    }
    for ([_][]const u8{ "task-0.json", "task-01.json", "task-18446744073709551616.json", "new-.json", "handoff-ABCDEF0123456789abcdef0123456789.json", "new-handoff-1.json", "task-1.json.tmp", ".drafts.0123456789abcdef.tmp", "notes.json" }) |name|
        try testing.expect(Slot.parseFileName(name) == null);
}
