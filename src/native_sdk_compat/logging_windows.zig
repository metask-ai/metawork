const std = @import("std");

extern "kernel32" fn GetUserPreferredUILanguages(u32, *u32, ?[*]u16, *u32) callconv(.winapi) i32;

pub fn userInterfaceLanguage(buffer: []u8) ?[]const u8 {
    const mui_language_name = 8;
    var count: u32 = 0;
    var units: u32 = 0;
    if (GetUserPreferredUILanguages(mui_language_name, &count, null, &units) == 0 or units == 0) return null;
    const list = std.heap.page_allocator.alloc(u16, units) catch return null;
    defer std.heap.page_allocator.free(list);
    if (GetUserPreferredUILanguages(mui_language_name, &count, list.ptr, &units) == 0 or count == 0) return null;
    const name = std.mem.sliceTo(list[0..units], 0);
    if (name.len > buffer.len) return null;
    for (name, buffer[0..name.len]) |c, *out| out.* = std.math.cast(u8, c) orelse return null;
    return buffer[0..name.len];
}
