//! The system message box a launch shows when it stops before it has a
//! window (instance.zig): the operating system draws it, so it works before
//! any UI toolkit or WebView starts. instance.zig supplies every word;
//! nothing is localized or remembered here. Windows waits until the person
//! dismisses the box; macOS hands the notice to the system, which keeps it
//! up after the process exits.
const std = @import("std");
const builtin = @import("builtin");

/// Shows `message` under `title` as an error. A text that cannot be encoded,
/// or a system that has no such box, shows nothing.
pub fn showError(title: []const u8, message: []const u8) void {
    switch (builtin.os.tag) {
        .windows => windowsShow(title, message),
        .macos => macosShow(title, message),
        else => {},
    }
}

extern "user32" fn MessageBoxW(?*anyopaque, [*:0]const u16, [*:0]const u16, u32) callconv(.winapi) i32;

fn windowsShow(title: []const u8, message: []const u8) void {
    const allocator = std.heap.page_allocator;
    const wide_title = std.unicode.utf8ToUtf16LeAllocZ(allocator, title) catch return;
    defer allocator.free(wide_title);
    const wide_message = std.unicode.utf8ToUtf16LeAllocZ(allocator, message) catch return;
    defer allocator.free(wide_message);
    const mb_ok: u32 = 0;
    const mb_iconerror: u32 = 0x10;
    const mb_setforeground: u32 = 0x0001_0000;
    _ = MessageBoxW(null, wide_message.ptr, wide_title.ptr, mb_ok | mb_iconerror | mb_setforeground);
}

const CFStringRef = *const anyopaque;
extern "CoreFoundation" fn CFStringCreateWithBytes(?*const anyopaque, [*]const u8, isize, u32, u8) ?CFStringRef;
extern "CoreFoundation" fn CFRelease(*const anyopaque) void;
extern "CoreFoundation" fn CFUserNotificationDisplayNotice(f64, usize, ?*const anyopaque, ?*const anyopaque, ?*const anyopaque, ?CFStringRef, ?CFStringRef, ?CFStringRef) i32;

fn macosShow(title: []const u8, message: []const u8) void {
    const utf8_encoding: u32 = 0x0800_0100;
    const stop_alert_level: usize = 0;
    const header = CFStringCreateWithBytes(null, title.ptr, @intCast(title.len), utf8_encoding, 0) orelse return;
    defer CFRelease(header);
    const body = CFStringCreateWithBytes(null, message.ptr, @intCast(message.len), utf8_encoding, 0) orelse return;
    defer CFRelease(body);
    // A null button title is the system's own "OK".
    _ = CFUserNotificationDisplayNotice(0, stop_alert_level, null, null, null, header, body, null);
}
