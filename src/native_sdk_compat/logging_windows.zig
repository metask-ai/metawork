const std = @import("std");

const Handle = std.os.windows.HMODULE;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?Handle;
extern "kernel32" fn GetProcAddress(Handle, [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(Handle) callconv(.winapi) i32;
extern "ole32" fn CoTaskMemFree(?*anyopaque) callconv(.winapi) void;

pub fn version(buffer: []u8) ?[]const u8 {
    // The signed loader ships beside the executable. Keep the lookup out of
    // the working directory and use the same default browser folder as the SDK.
    const loader = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("WebView2Loader.dll"), null, 0x200 | 0x800) orelse return null;
    defer _ = FreeLibrary(loader);
    const Query = *const fn (?[*:0]const u16, *?[*:0]u16) callconv(.winapi) i32;
    const query: Query = @ptrCast(GetProcAddress(loader, "GetAvailableCoreWebView2BrowserVersionString") orelse return null);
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
