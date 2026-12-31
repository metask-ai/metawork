//! Exact model-facing tool shape and bounded callback result encoding.
const std = @import("std");
const image = @import("image_generation.zig");

pub const name = "GenerateImage";
pub const description = "Generate one new image (PNG, JPEG, or WebP) from a prompt, optionally editing existing images or using them as references, and save it as a new file in the current workspace. Every invocation is a new generation intent and may be charged, including identical prompts. Available only when the host supplies image execution configuration. A failed or interrupted call may already have generated or charged for an image; do not automatically retry. Make another call only for an explicit new generation intent. The result is a saved file reference, not a claim that you have viewed the image. The saved image becomes a result of this turn automatically. If it is material for another file, such as a picture in a presentation, present that other file instead.";
pub const schema =
    \\{"type":"object","properties":{"prompt":{"type":"string","description":"Describe the requested image."},"aspect_ratio":{"type":"string","description":"Width to height, such as 16:9, between 1:8 and 8:1. Omit it unless the user asks for a shape."},"images":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":3,"description":"1 to 3 existing images to edit or use as references, in order: paths of workspace files, or the file_path of attachments in this task. They are sent to the image model. Give them only when the user wants an existing image changed or used. In the prompt, call them image 1, image 2 and so on, and say what to change and what to keep."}},"required":["prompt"],"additionalProperties":false}
;

/// Without a size the model decides it. `images` are paths, in order.
pub const Request = struct { prompt: []const u8, size: ?image.Size = null, images: []const []const u8 = &.{} };
const max_path_bytes = 4096;

pub fn maxArgumentsBytes(prompt_bytes: usize) usize {
    return (prompt_bytes + image.max_input_images * max_path_bytes) * 6 + 256;
}

/// The result borrows from `arguments` and `arena`.
pub fn request(arena: std.mem.Allocator, arguments: []const u8, limit: usize) !Request {
    if (arguments.len > maxArgumentsBytes(limit)) return error.InvalidArguments;
    const value = std.json.parseFromSliceLeaky(struct { prompt: []const u8, aspect_ratio: ?[]const u8 = null, images: ?[]const []const u8 = null }, arena, arguments, .{
        .duplicate_field_behavior = .@"error",
        .max_value_len = @max(limit, max_path_bytes),
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidArguments;
    if (value.prompt.len == 0 or value.prompt.len > limit or std.mem.trim(u8, value.prompt, " \r\n\t").len == 0 or
        !std.unicode.utf8ValidateSlice(value.prompt)) return error.InvalidArguments;
    if (value.images) |paths| {
        if (paths.len == 0 or paths.len > image.max_input_images) return error.InvalidArguments;
        for (paths) |path| if (path.len == 0 or path.len > max_path_bytes or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.InvalidArguments;
    }
    return .{
        .prompt = value.prompt,
        .size = if (value.aspect_ratio) |ratio| try sizeOf(ratio) else null,
        .images = value.images orelse &.{},
    };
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
    /// Which picture the call named, from 1, that reason is about.
    image: ?usize = null,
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
            .image = facts.image,
            .hint = if (facts.reason) |value| value.hint() else null,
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
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "{}", "{\"prompt\":\" \"}", "{\"prompt\":1}", "{\"prompt\":\"a\",\"model\":\"other\"}", "{\"prompt\":\"a\",\"prompt\":\"b\"}", "{\"prompt\":\"a\",\"aspect_ratio\":\"9:1\"}", "{\"prompt\":\"a\",\"images\":[]}", "{\"prompt\":\"a\",\"images\":[\"1.png\",\"2.png\",\"3.png\",\"4.png\"]}", "{\"prompt\":\"a\",\"images\":[\"\"]}", "{\"prompt\":\"a\",\"images\":\"1.png\"}" }) |value|
        try std.testing.expectError(error.InvalidArguments, request(arena.allocator(), value, 64));
    const value = try request(arena.allocator(), "{\"prompt\":\"http://example.test/ is part of the picture\"}", 64);
    try std.testing.expectEqualStrings("http://example.test/ is part of the picture", value.prompt);
    try std.testing.expectEqual(null, value.size);
    try std.testing.expectEqual(0, value.images.len);
    const edit = try request(arena.allocator(), "{\"prompt\":\"a\",\"images\":[\"C:\\\\w\\\\a.png\",\"generated-images/b.png\"]}", 64);
    try std.testing.expectEqual(2, edit.images.len);
    try std.testing.expectEqualStrings("C:\\w\\a.png", edit.images[0]);
    try std.testing.expectEqualStrings("generated-images/b.png", edit.images[1]);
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
        .{ .provider_rejected, .images_unsupported, "{\"status\":\"provider_rejected\",\"reason\":\"images_unsupported\"}" },
    }) |case| try std.testing.expectEqualStrings(case[2], try result(&buffer, .{ .failed = case[0] }, .{ .reason = case[1] }));
    try std.testing.expectEqualStrings("{\"status\":\"not_sent\",\"reason\":\"path_denied\",\"image\":2}", try result(&buffer, .{ .failed = .not_sent }, .{ .reason = .path_denied, .image = 2 }));
    // This one's name alone would not tell the model what to do.
    try std.testing.expectEqualStrings("{\"status\":\"not_sent\",\"reason\":\"shared_sessions_unlocated\",\"image\":1,\"hint\":\"MetaWork could not find out where the conversations shared with MetaCodes are kept, and this workspace may contain them, so no image file of this workspace is sent. Nothing was sent or charged. An image the user attaches to a message can be used.\"}", try result(&buffer, .{ .failed = .not_sent }, .{ .reason = .shared_sessions_unlocated, .image = 1 }));
}

test "GenerateImage says the saved image is already a result and its material's file is presented" {
    for ([_][]const u8{ "result of this turn automatically", "present that other file", "material for another file", "may be charged", "do not automatically retry" }) |required|
        try std.testing.expect(std.mem.indexOf(u8, description, required) != null);
    for ([_][]const u8{ "wanted the image itself", "hand the saved file over", "DeliverFile", "deliver" }) |retired|
        try std.testing.expect(std.mem.indexOf(u8, description, retired) == null);
}
