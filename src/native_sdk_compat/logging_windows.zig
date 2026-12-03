const std = @import("std");

const Handle = std.os.windows.HMODULE;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?Handle;
extern "kernel32" fn GetProcAddress(Handle, [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(Handle) callconv(.winapi) i32;
extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;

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

pub fn version(buffer: []u8) ?[]const u8 {
    // The signed loader ships beside the executable. Keep the lookup out of
    // the working directory and use the same default browser folder as the SDK.
    const loader = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("WebView2Loader.dll"), null, 0x200 | 0x800) orelse return null;
    defer _ = FreeLibrary(loader);
    const Query = *const fn (?[*:0]const u16, *?[*:0]u16) callconv(.winapi) i32;
    const query: Query = @ptrCast(@alignCast(GetProcAddress(loader, "GetAvailableCoreWebView2BrowserVersionString") orelse return null));
    var value: ?[*:0]u16 = null;
    if (query(null, &value) < 0) return null;
    const wide = value orelse return null;
    defer CoTaskMemFree(wide);
    // The API may suffix the numeric version with a space and channel name.
    for (buffer, 0..) |*out, i| {
        if (wide[i] == 0 or wide[i] == ' ') return buffer[0..i];
        out.* = std.math.cast(u8, wide[i]) orelse return null;
    }
    return null;
}
