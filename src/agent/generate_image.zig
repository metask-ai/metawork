//! Exact model-facing tool shape and bounded callback result encoding.
const std = @import("std");
const image = @import("image_generation.zig");

pub const name = "GenerateImage";
pub const description = "Generate one new image (PNG, JPEG, or WebP) from a prompt and save it in the current workspace. Every invocation is a new generation intent and may be charged, including identical prompts. Available only when the host supplies image execution configuration. A failed or interrupted call may already have generated or charged for an image; do not automatically retry. Make another call only for an explicit new generation intent. The result is a saved file reference, not a claim that you have viewed the image. The saved image becomes a result of this turn automatically. If it is material for another file, such as a picture in a presentation, present that other file instead.";
pub const schema =
    \\{"type":"object","properties":{"prompt":{"type":"string","description":"Describe the requested image."},"aspect_ratio":{"type":"string","description":"Width to height, such as 16:9, between 1:8 and 8:1. Omit it unless the user asks for a shape."}},"required":["prompt"],"additionalProperties":false}
;

/// `prompt` is the caller's to free. Without a size the model decides it.
pub const Request = struct { prompt: []u8, size: ?image.Size = null };

pub fn maxArgumentsBytes(prompt_bytes: usize) usize {
    return prompt_bytes * 6 + 128;
}

pub fn request(allocator: std.mem.Allocator, arguments: []const u8, limit: usize) !Request {
    if (arguments.len > maxArgumentsBytes(limit)) return error.InvalidArguments;
    const parsed = std.json.parseFromSlice(struct { prompt: []const u8, aspect_ratio: ?[]const u8 = null }, allocator, arguments, .{
        .duplicate_field_behavior = .@"error",
        .max_value_len = limit,
    }) catch return error.InvalidArguments;
    defer parsed.deinit();
    const value = parsed.value.prompt;
    if (value.len == 0 or value.len > limit or std.mem.trim(u8, value, " \r\n\t").len == 0 or
        !std.unicode.utf8ValidateSlice(value)) return error.InvalidArguments;
    const size = if (parsed.value.aspect_ratio) |ratio| try sizeOf(ratio) else null;
    return .{ .prompt = try allocator.dupe(u8, value), .size = size };
}

/// The largest size of a `W:H` shape that the image models take: up to
/// 2048x2048 pixels, sides in multiples of 16, no longer than 8:1.
fn sizeOf(ratio: []const u8) !image.Size {
    const colon = std.mem.indexOfScalar(u8, ratio, ':') orelse return error.InvalidArguments;
    const width = std.fmt.parseInt(u32, ratio[0..colon], 10) catch return error.InvalidArguments;
    const height = std.fmt.parseInt(u32, ratio[colon + 1 ..], 10) catch return error.InvalidArguments;
    const least: u64 = @min(width, height);
    const most: u64 = @max(width, height);
    if (least == 0 or most > least * 8) return error.InvalidArguments;
    // Each side rounds down, the long one from the short one's rounded
    // length, so neither the pixels nor the shape passes its limit.
    const short = std.math.sqrt(2048 * 2048 * least / most) / 16 * 16;
    const long = short * most / least / 16 * 16;
    return if (width > height) .{ @intCast(long), @intCast(short) } else .{ @intCast(short), @intCast(long) };
}

/// What a result says beside its outcome.
pub const Facts = struct {
    /// A failure names its reason beside its status when it has one.
    reason: ?image.Reason = null,
    model: []const u8 = "",
    /// Of the saved picture.
    size: image.Size = .{ 0, 0 },
};

pub fn result(buffer: []u8, outcome: image.Outcome, facts: Facts) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    switch (outcome) {
        .saved => |*receipt| try std.json.Stringify.value(.{
            .status = "saved",
            .model = facts.model,
            .width = facts.size[0],
            .height = facts.size[1],
            .path = receipt.pathView(),
            .media_type = receipt.format.mediaType(),
            .size_bytes = receipt.size_bytes,
        }, .{}, &writer),
        .failed => |failure| try std.json.Stringify.value(.{
            .status = @tagName(failure),
            .reason = if (facts.reason) |value| @tagName(value) else null,
        }, .{ .emit_null_optional_fields = false }, &writer),
        .output_failure => |*failure| try std.json.Stringify.value(.{
            .status = "output_failed",
            .reason = @tagName(failure.code),
            .attempted_path = failure.pathView(),
        }, .{}, &writer),
    }
    return writer.buffered();
}

test "GenerateImage arguments reject execution configuration and duplicate keys" {
    for ([_][]const u8{ "{}", "{\"prompt\":\" \"}", "{\"prompt\":1}", "{\"prompt\":\"a\",\"model\":\"other\"}", "{\"prompt\":\"a\",\"prompt\":\"b\"}", "{\"prompt\":\"a\",\"aspect_ratio\":\"9:1\"}" }) |value|
        try std.testing.expectError(error.InvalidArguments, request(std.testing.allocator, value, 64));
    const value = try request(std.testing.allocator, "{\"prompt\":\"http://example.test/ is part of the picture\"}", 64);
    defer std.testing.allocator.free(value.prompt);
    try std.testing.expectEqualStrings("http://example.test/ is part of the picture", value.prompt);
    try std.testing.expectEqual(null, value.size);
}

test "GenerateImage turns a ratio into the largest size every image model takes" {
    for ([_]struct { []const u8, image.Size }{
        .{ "1:1", .{ 2048, 2048 } },
        .{ "16:9", .{ 2720, 1536 } },
        .{ "9:16", .{ 1536, 2720 } },
        .{ "3:2", .{ 2496, 1664 } },
        .{ "21:9", .{ 3088, 1328 } },
        // The longest shapes stay within 8:1 when rounded.
        .{ "8:1", .{ 5760, 720 } },
        .{ "1:8", .{ 720, 5760 } },
        .{ "4294967295:4294967295", .{ 2048, 2048 } },
    }) |case| try std.testing.expectEqual(case[1], try sizeOf(case[0]));
    for ([_][]const u8{ "", "wide", "16", "16:0", "0:9", "-16:9", "16:9:1", "1.5:1", "9:1", "1:9" }) |ratio|
        try std.testing.expectError(error.InvalidArguments, sizeOf(ratio));
}

test "GenerateImage every valid result fits the minimum result budget including JSON escaping" {
    const path = [_]u8{1} ** image.Receipt.max_path_bytes;
    const receipt = try image.Receipt.init(&path, std.math.maxInt(usize), .jpeg);
    var buffer: [image.min_result_bytes]u8 = undefined;
    const facts: Facts = .{
        .model = "\"" ** image.max_model_bytes,
        .size = .{ std.math.maxInt(u32), std.math.maxInt(u32) },
    };
    const encoded = try result(&buffer, .{ .saved = receipt }, facts);
    const decoded = try std.json.parseFromSlice(struct { status: []const u8, model: []const u8, width: u32, height: u32, path: []const u8, media_type: []const u8, size_bytes: usize }, std.testing.allocator, encoded, .{});
    defer decoded.deinit();
    try std.testing.expectEqualStrings(facts.model, decoded.value.model);
    try std.testing.expectEqualSlices(u8, &path, decoded.value.path);
    try std.testing.expectEqual(std.math.maxInt(usize), decoded.value.size_bytes);
    const failure = try image.OutputFailure.init(.cleanup_incomplete, &path);
    const failed = try result(&buffer, .{ .output_failure = failure }, facts);
    const failure_json = try std.json.parseFromSlice(struct { status: []const u8, reason: []const u8, attempted_path: []const u8 }, std.testing.allocator, failed, .{});
    defer failure_json.deinit();
    try std.testing.expectEqualStrings("cleanup_incomplete", failure_json.value.reason);
    try std.testing.expectEqualSlices(u8, &path, failure_json.value.attempted_path);
    try std.testing.expect(!(image.Limits{ .result_bytes = 256 }).validate());
    var limits: image.Limits = .{};
    limits.memory_bytes = limits.workingBytes();
    try std.testing.expect(limits.validate());
}

test "GenerateImage failures name a reason only when they have one" {
    var buffer: [image.min_result_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("{\"status\":\"provider_rejected\"}", try result(&buffer, .{ .failed = .provider_rejected }, .{}));
    try std.testing.expectEqualStrings("{\"status\":\"download_failed\"}", try result(&buffer, .{ .failed = .download_failed }, .{}));
    for ([_]struct { image.Failure, image.Reason, []const u8 }{
        .{ .provider_rejected, .insufficient_balance, "{\"status\":\"provider_rejected\",\"reason\":\"insufficient_balance\"}" },
        .{ .provider_rejected, .quota_exhausted, "{\"status\":\"provider_rejected\",\"reason\":\"quota_exhausted\"}" },
        .{ .provider_rejected, .content_rejected, "{\"status\":\"provider_rejected\",\"reason\":\"content_rejected\"}" },
        .{ .outcome_unknown, .timeout, "{\"status\":\"outcome_unknown\",\"reason\":\"timeout\"}" },
        .{ .not_sent, .timeout, "{\"status\":\"not_sent\",\"reason\":\"timeout\"}" },
        .{ .download_failed, .timeout, "{\"status\":\"download_failed\",\"reason\":\"timeout\"}" },
    }) |case| try std.testing.expectEqualStrings(case[2], try result(&buffer, .{ .failed = case[0] }, .{ .reason = case[1] }));
}

test "GenerateImage says the saved image is already a result and its material's file is presented" {
    for ([_][]const u8{ "result of this turn automatically", "present that other file", "material for another file", "may be charged", "do not automatically retry" }) |required|
        try std.testing.expect(std.mem.indexOf(u8, description, required) != null);
    for ([_][]const u8{ "wanted the image itself", "hand the saved file over", "DeliverFile", "deliver" }) |retired|
        try std.testing.expect(std.mem.indexOf(u8, description, retired) == null);
}
