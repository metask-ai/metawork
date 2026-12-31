//! The presentation tool's request and result codec. The file check and
//! Product's record have other owners; a path the model names never makes a
//! receipt by itself.
const std = @import("std");
const output = @import("agent_output_receipt");

pub const name = "PresentFiles";
pub const description = "Show existing files in the current workspace to the user as results of this turn. Each file appears in your reply: images and videos inline, other files as cards. Call this for every file the user has to open to use what you produced, such as a document, web page, spreadsheet, presentation, PDF, image or video, including an existing document you edited. Do not call it when your reply already gives the result, for code, configuration or text edits the user reviews as file changes, or for process files such as scripts, drafts, temporary data and logs. Present a file once it is ready; if you change it later in this turn, the user sees the latest version without presenting it again. Pass files that are ready together in one call. Supply workspace-relative paths using forward slashes. This only shows the files; it does not create, edit, convert, check, upload or send them.";
pub const schema =
    \\{"type":"object","properties":{"paths":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":32,"description":"Workspace-relative paths of the files to show, using forward slashes."}},"required":["paths"],"additionalProperties":false}
;
/// Paths one call may name.
pub const max_paths_per_call = 32;
/// Calls of one Session that may read files at the same time.
pub const max_active_calls = 2;
/// Results of one Session's calls that Core may hold before releasing them.
pub const max_held_results = 8;
/// Distinct files a Run's presentations may show.
pub const max_shown_per_run = output.max_shown_per_run;

pub const Input = output.Input;
pub const Inspection = output.Inspection;
pub const Receipt = output.OutputReceipt;
pub const Failure = output.Failure;
pub const Outcome = union(enum) { verified: Receipt, failed: Failure };
pub const validatePath = output.validatePath;

/// Why a whole call showed nothing, before or instead of any path's check.
pub const CallFailure = enum {
    /// Not 1 to 32 strings of at most a path's length.
    invalid_arguments,
    /// This Task has no Workspace file capability.
    unavailable,
    cancelled,
    /// Too many calls or results at once, or no memory for this one.
    busy,

    pub fn text(self: CallFailure) []const u8 {
        return switch (self) {
            .invalid_arguments => "paths must list 1 to 32 workspace-relative file paths",
            .unavailable => "files cannot be shown in this task",
            .cancelled => "cancelled",
            .busy => "too many files are being shown right now; try again",
        };
    }

    /// The check failure the Host's log records for it.
    pub fn failure(self: CallFailure) Failure {
        return switch (self) {
            .invalid_arguments => .invalid_arguments,
            .unavailable => .unavailable,
            .cancelled => .cancelled,
            .busy => .capacity,
        };
    }
};

/// Why one path was not shown, in the model's terms.
pub fn reason(failure: Failure) []const u8 {
    return switch (failure) {
        .invalid_arguments => "not a workspace-relative path using forward slashes",
        .missing => "no such file in the workspace",
        .restricted => "not a regular file inside the workspace",
        .too_large => "larger than 256 MiB",
        .changed => "the file kept changing while it was read; present it again once it is written",
        .capacity => std.fmt.comptimePrint("this turn already shows {d} files; no more can be shown in this turn", .{output.max_shown_per_run}),
        .unavailable, .cancelled, .read_failed => "the file could not be read",
    };
}

const PathText = struct {
    value: []const u8,
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !PathText {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .value = try std.json.innerParse([]const u8, allocator, source, options) };
    }
};

/// The paths one call names, in its order, each once. Parsing is strict:
/// anything but 1 to 32 strings of at most a path's length is refused as a
/// whole. Whether each string is a path is checked one by one.
pub const Paths = struct {
    arena: std.heap.ArenaAllocator,
    items: []const []const u8,

    pub fn deinit(self: *Paths) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn pathsArgument(allocator: std.mem.Allocator, arguments: []const u8) error{ InvalidArguments, OutOfMemory }!Paths {
    if (arguments.len > max_paths_per_call * (Receipt.max_path_bytes * 6 + 8) + 64) return error.InvalidArguments;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(struct { paths: []const PathText }, arena.allocator(), arguments, .{
        .duplicate_field_behavior = .@"error",
        .max_value_len = Receipt.max_path_bytes,
        .allocate = .alloc_always,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidArguments;
    if (parsed.paths.len == 0 or parsed.paths.len > max_paths_per_call) return error.InvalidArguments;
    const items = try arena.allocator().alloc([]const u8, parsed.paths.len);
    var count: usize = 0;
    for (parsed.paths) |path| {
        for (items[0..count]) |earlier| {
            if (std.mem.eql(u8, earlier, path.value)) break;
        } else {
            items[count] = path.value;
            count += 1;
        }
    }
    return .{ .arena = arena, .items = items[0..count] };
}

/// What became of one path of a call: shown, or why not.
pub const PathResult = struct {
    path: []const u8,
    failure: ?Failure,
};

/// The most a call's result can take: every path at most a path's length,
/// each byte escaped at its widest, with the longest reason.
pub const max_result_bytes = blk: {
    var longest: usize = 0;
    for (std.enums.values(Failure)) |value| longest = @max(longest, reason(value).len);
    const entry = "{\"path\":,\"reason\":\"\"},".len + 2 + Receipt.max_path_bytes * 6 + longest;
    break :blk "{\"shown\":[],\"not_shown\":[]}".len + max_paths_per_call * entry;
};

/// `{"shown":[…]}`, with `"not_shown":[{"path","reason"}…]` when any path
/// was not shown. Nothing else: no sizes, digests or identities.
pub fn result(writer: *std.Io.Writer, paths: []const PathResult) std.Io.Writer.Error!void {
    try writer.writeAll("{\"shown\":[");
    var first = true;
    for (paths) |entry| if (entry.failure == null) {
        if (!first) try writer.writeByte(',');
        first = false;
        try std.json.Stringify.encodeJsonString(entry.path, .{}, writer);
    };
    try writer.writeByte(']');
    first = true;
    for (paths) |entry| if (entry.failure) |failure| {
        try writer.writeAll(if (first) ",\"not_shown\":[" else ",");
        first = false;
        try writer.writeAll("{\"path\":");
        try std.json.Stringify.encodeJsonString(entry.path, .{}, writer);
        try writer.writeAll(",\"reason\":");
        try std.json.Stringify.encodeJsonString(reason(failure), .{}, writer);
        try writer.writeByte('}');
    };
    if (!first) try writer.writeByte(']');
    try writer.writeByte('}');
}

/// `{"error":"…"}` for a call that showed nothing as a whole.
pub fn callError(writer: *std.Io.Writer, failure: CallFailure) std.Io.Writer.Error!void {
    try writer.writeAll("{\"error\":");
    try std.json.Stringify.encodeJsonString(failure.text(), .{}, writer);
    try writer.writeByte('}');
}

test "a call names 1 to 32 path strings and nothing else, each once" {
    for ([_][]const u8{ "{}", "{\"paths\":[]}", "{\"paths\":\"a\"}", "{\"paths\":[97]}", "{\"paths\":[[97]]}", "{\"paths\":[null]}", "{\"path\":\"a\"}", "{\"paths\":[\"a\"],\"sha256\":\"fake\"}", "{\"paths\":[\"a\"],\"paths\":[\"b\"]}" }) |value|
        try std.testing.expectError(error.InvalidArguments, pathsArgument(std.testing.allocator, value));
    var too_many: std.ArrayList(u8) = .empty;
    defer too_many.deinit(std.testing.allocator);
    try too_many.appendSlice(std.testing.allocator, "{\"paths\":[");
    for (0..max_paths_per_call + 1) |index| try too_many.print(std.testing.allocator, "{s}\"f{d}\"", .{ if (index == 0) "" else ",", index });
    try too_many.appendSlice(std.testing.allocator, "]}");
    try std.testing.expectError(error.InvalidArguments, pathsArgument(std.testing.allocator, too_many.items));
    const overlong = "{\"paths\":[\"" ++ "a" ** (Receipt.max_path_bytes + 1) ++ "\"]}";
    try std.testing.expectError(error.InvalidArguments, pathsArgument(std.testing.allocator, overlong));
    // A string that is no path is the call's to report, path by path.
    var paths = try pathsArgument(std.testing.allocator, "{\"paths\":[\"成果/final report.docx\",\"../x\",\"成果/final report.docx\",\"charts/q4.png\"]}");
    defer paths.deinit();
    try std.testing.expectEqual(@as(usize, 3), paths.items.len);
    try std.testing.expectEqualStrings("成果/final report.docx", paths.items[0]);
    try std.testing.expectEqualStrings("../x", paths.items[1]);
    try std.testing.expectEqualStrings("charts/q4.png", paths.items[2]);
    try std.testing.expectError(error.InvalidArguments, validatePath(paths.items[1]));
}

test "a result says which paths were shown and why the others were not, and nothing about the bytes" {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try result(&writer, &.{ .{ .path = "report.pdf", .failure = null }, .{ .path = "charts/q4.png", .failure = null } });
    try std.testing.expectEqualStrings("{\"shown\":[\"report.pdf\",\"charts/q4.png\"]}", writer.buffered());
    writer = .fixed(&buffer);
    try result(&writer, &.{ .{ .path = "report.pdf", .failure = null }, .{ .path = "charts/q5.png", .failure = .missing } });
    try std.testing.expectEqualStrings("{\"shown\":[\"report.pdf\"],\"not_shown\":[{\"path\":\"charts/q5.png\",\"reason\":\"no such file in the workspace\"}]}", writer.buffered());
    writer = .fixed(&buffer);
    try result(&writer, &.{.{ .path = "a.png", .failure = .capacity }});
    try std.testing.expectEqualStrings("{\"shown\":[],\"not_shown\":[{\"path\":\"a.png\",\"reason\":\"this turn already shows 64 files; no more can be shown in this turn\"}]}", writer.buffered());
    writer = .fixed(&buffer);
    try callError(&writer, .unavailable);
    try std.testing.expectEqualStrings("{\"error\":\"files cannot be shown in this task\"}", writer.buffered());
    for (std.enums.values(Failure)) |value| {
        const text = reason(value);
        for ([_][]const u8{ "sha256", "size", "delivery", "delivered", "status" }) |retired|
            try std.testing.expect(std.mem.indexOf(u8, text, retired) == null);
    }
}

test "the widest result of a call fits the bound" {
    const paths = try std.testing.allocator.alloc(PathResult, max_paths_per_call);
    defer std.testing.allocator.free(paths);
    const path = "\x01" ** Receipt.max_path_bytes;
    for (paths) |*entry| entry.* = .{ .path = path, .failure = .changed };
    var counting: std.Io.Writer.Discarding = .init(&.{});
    try result(&counting.writer, paths);
    try std.testing.expect(counting.fullCount() <= max_result_bytes);
    try std.testing.expect(counting.fullCount() > max_result_bytes / 2);
}

test "the description says what showing does and leaves timing to the Host" {
    for ([_][]const u8{
        "results of this turn",
        "has to open",
        "process files",
        "Present a file once it is ready",
        "without presenting it again",
        "Pass files that are ready together in one call",
        "does not create, edit, convert, check, upload or send",
    }) |required| try std.testing.expect(std.mem.indexOf(u8, description, required) != null);
    // No final-version rule, no word on generated media, no bookkeeping; no
    // order: a model shows files in creation order whatever the wording asks.
    for ([_][]const u8{ "final version", "GenerateImage", "SHA-256", "delivered", "call once per file", "explicit delivery", "after checking", "verified", "most important", "answers the request", " first" }) |retired|
        try std.testing.expect(std.mem.indexOf(u8, description, retired) == null);
}

fn argumentAllocationCase(allocator: std.mem.Allocator) !void {
    var paths = try pathsArgument(allocator, "{\"paths\":[\"report.docx\",\"chart.png\"]}");
    defer paths.deinit();
    try std.testing.expectEqual(@as(usize, 2), paths.items.len);
}

test "argument allocation failures release partial state" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, argumentAllocationCase, .{});
}
