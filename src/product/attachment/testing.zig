//! Small containers used by Product tests with a deterministic pixel decoder.
const std = @import("std");
const Size = @import("metawork_image_pixels").Size;
pub const png = "\x89PNG\r\n\x1a\n" ++
    "\x00\x00\x00\x0dIHDR\x00\x00\x00\x08\x00\x00\x00\x04\x08\x06\x00\x00\x00\xb3\xcd\x7e\xf0" ++
    "\x00\x00\x00\x0cIDAT\x78\x9c\x63\x60\x18\x78\x00\x00\x00\x84\x00\x01\x3c\xa6\x7b\x59" ++
    "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
pub const jpeg = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00" ++ "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9";
pub const webp = "RIFF\x12\x00\x00\x00WEBPVP8L\x05\x00\x00\x00\x2f\x02\x40\x00\x00\x00";
pub fn decode(_: ?*anyopaque, bytes: []const u8, buffer: []u8, _: usize) anyerror!Size {
    const info = try @import("metawork_image_container").inspect(bytes);
    if (info.pixels() > buffer.len / 4) return error.ImageTooLarge;
    @memset(buffer[0..@intCast(info.pixels() * 4)], 0x80);
    return .{ .width = info.width, .height = info.height };
}
