//! Exact model-facing tool shape and bounded callback result encoding.
const std = @import("std");
const image = @import("image_generation.zig");

pub const name = "GenerateImage";
pub const description = "Generate one new image (PNG, JPEG, or WebP) from a prompt and save it in the current workspace. Every invocation is a new generation intent and may be charged, including identical prompts. Available only when the host supplies image execution configuration. A failed or interrupted call may already have generated or charged for an image; do not automatically retry. Make another call only for an explicit new generation intent. The result is a saved file reference, not a claim that you have viewed the image. The saved image becomes a result of this turn automatically. If it is material for another file, such as a picture in a presentation, present that other file instead.";
pub const schema =
    \\{"type":"object","properties":{"prompt":{"type":"string","description":"Describe the requested image."}},"required":["prompt"],"additionalProperties":false}
;

pub fn prompt(allocator: std.mem.Allocator, arguments: []const u8, limit: usize) ![]u8 {
    if (arguments.len > limit * 6 + 64) return error.InvalidArguments;
    const parsed = std.json.parseFromSlice(struct { prompt: []const u8 }, allocator, arguments, .{
        .duplicate_field_behavior = .@"error",
        .max_value_len = limit,
    }) catch return error.InvalidArguments;
    defer parsed.deinit();
    const value = parsed.value.prompt;
    if (value.len == 0 or value.len > limit or std.mem.trim(u8, value, " \r\n\t").len == 0 or
        !std.unicode.utf8ValidateSlice(value)) return error.InvalidArguments;
    return allocator.dupe(u8, value);
}

/// A failure names its `reason` beside its status when it has one.
pub fn result(buffer: []u8, outcome: image.Outcome, reason: ?image.Reason) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    switch (outcome) {
        .saved => |*receipt| try std.json.Stringify.value(.{
            .status = "saved",
            .path = receipt.pathView(),
            .media_type = receipt.format.mediaType(),
            .size_bytes = receipt.size_bytes,
        }, .{}, &writer),
        .failed => |failure| try std.json.Stringify.value(.{
            .status = @tagName(failure),
            .reason = if (reason) |value| @tagName(value) else null,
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
    for ([_][]const u8{ "{}", "{\"prompt\":\" \"}", "{\"prompt\":1}", "{\"prompt\":\"a\",\"model\":\"other\"}", "{\"prompt\":\"a\",\"prompt\":\"b\"}" }) |value|
        try std.testing.expectError(error.InvalidArguments, prompt(std.testing.allocator, value, 64));
    const value = try prompt(std.testing.allocator, "{\"prompt\":\"http://example.test/ is part of the picture\"}", 64);
    defer std.testing.allocator.free(value);
    try std.testing.expect(std.mem.startsWith(u8, value, "http://"));
}

test "GenerateImage every valid receipt fits the minimum result budget including JSON escaping" {
    const path = [_]u8{1} ** image.Receipt.max_path_bytes;
    const receipt = try image.Receipt.init(&path, std.math.maxInt(usize), .jpeg);
    var buffer: [image.min_result_bytes]u8 = undefined;
    const encoded = try result(&buffer, .{ .saved = receipt }, null);
    const decoded = try std.json.parseFromSlice(struct { status: []const u8, path: []const u8, media_type: []const u8, size_bytes: usize }, std.testing.allocator, encoded, .{});
    defer decoded.deinit();
    try std.testing.expectEqualSlices(u8, &path, decoded.value.path);
    try std.testing.expectEqual(std.math.maxInt(usize), decoded.value.size_bytes);
    const failure = try image.OutputFailure.init(.cleanup_incomplete, &path);
    const failed = try result(&buffer, .{ .output_failure = failure }, null);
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
    try std.testing.expectEqualStrings("{\"status\":\"provider_rejected\"}", try result(&buffer, .{ .failed = .provider_rejected }, null));
    try std.testing.expectEqualStrings("{\"status\":\"download_failed\"}", try result(&buffer, .{ .failed = .download_failed }, null));
    for ([_]struct { image.Failure, image.Reason, []const u8 }{
        .{ .provider_rejected, .insufficient_balance, "{\"status\":\"provider_rejected\",\"reason\":\"insufficient_balance\"}" },
        .{ .provider_rejected, .quota_exhausted, "{\"status\":\"provider_rejected\",\"reason\":\"quota_exhausted\"}" },
        .{ .provider_rejected, .content_rejected, "{\"status\":\"provider_rejected\",\"reason\":\"content_rejected\"}" },
        .{ .outcome_unknown, .timeout, "{\"status\":\"outcome_unknown\",\"reason\":\"timeout\"}" },
        .{ .not_sent, .timeout, "{\"status\":\"not_sent\",\"reason\":\"timeout\"}" },
        .{ .download_failed, .timeout, "{\"status\":\"download_failed\",\"reason\":\"timeout\"}" },
    }) |case| try std.testing.expectEqualStrings(case[2], try result(&buffer, .{ .failed = case[0] }, case[1]));
}

test "GenerateImage says the saved image is already a result and its material's file is presented" {
    for ([_][]const u8{ "result of this turn automatically", "present that other file", "material for another file", "may be charged", "do not automatically retry" }) |required|
        try std.testing.expect(std.mem.indexOf(u8, description, required) != null);
    for ([_][]const u8{ "wanted the image itself", "hand the saved file over", "DeliverFile", "deliver" }) |retired|
        try std.testing.expect(std.mem.indexOf(u8, description, retired) == null);
}
