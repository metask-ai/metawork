//! The operating system's time zone, by its IANA name. Product reads it when
//! a scheduled task is made from a conversation without a zone; the
//! Scheduled Tasks page uses the Renderer's own zone instead.
//!
//! Windows names zones by registry key; the CLDR table maps key and region
//! to an IANA name. Elsewhere /etc/localtime links into a zoneinfo tree.
const std = @import("std");
const builtin = @import("builtin");
const tempora = @import("tempora");

/// Writes the IANA name into `buffer`. Null when the system does not say,
/// or names a zone no IANA name maps to: the caller asks rather than guesses.
pub fn read(io: std.Io, buffer: []u8) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        var info_buffer: [256]u8 = undefined;
        const info = tempora.Timezone.windows.current_timezone_info(&info_buffer) catch return null;
        const name = tempora.Timezone.cldr.windows_registry_key_to_iana(info.registry_key, info.region) orelse return null;
        return copy(name, buffer);
    }
    var link: [1024]u8 = undefined;
    const len = std.Io.Dir.readLinkAbsolute(io, "/etc/localtime", &link) catch return null;
    return copy(nameFromZoneinfoPath(link[0..len]) orelse return null, buffer);
}

/// The IANA name in a path into a zoneinfo tree, such as
/// `/var/db/timezone/zoneinfo/Asia/Shanghai`. The `posix/` and `right/`
/// variants name the same zones.
pub fn nameFromZoneinfoPath(path: []const u8) ?[]const u8 {
    const marker = "zoneinfo/";
    const at = std.mem.lastIndexOf(u8, path, marker) orelse return null;
    var name = path[at + marker.len ..];
    for ([_][]const u8{ "posix/", "right/" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) name = name[prefix.len..];
    }
    if (name.len == 0) return null;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "/_-+", byte) == null) return null;
    }
    return name;
}

fn copy(name: []const u8, buffer: []u8) ?[]const u8 {
    if (name.len == 0 or name.len > buffer.len) return null;
    @memcpy(buffer[0..name.len], name);
    return buffer[0..name.len];
}

test "a zoneinfo link names its IANA zone" {
    try std.testing.expectEqualStrings("Asia/Shanghai", nameFromZoneinfoPath("/var/db/timezone/zoneinfo/Asia/Shanghai").?);
    try std.testing.expectEqualStrings("America/New_York", nameFromZoneinfoPath("../usr/share/zoneinfo/posix/America/New_York").?);
    try std.testing.expectEqualStrings("Etc/GMT+5", nameFromZoneinfoPath("/usr/share/zoneinfo/right/Etc/GMT+5").?);
    try std.testing.expectEqual(@as(?[]const u8, null), nameFromZoneinfoPath("/etc/localtime"));
    try std.testing.expectEqual(@as(?[]const u8, null), nameFromZoneinfoPath("/usr/share/zoneinfo/"));
    try std.testing.expectEqual(@as(?[]const u8, null), nameFromZoneinfoPath("/usr/share/zoneinfo/Bad Zone"));
}

test "Windows registry keys map to IANA names through CLDR" {
    try std.testing.expectEqualStrings("Asia/Shanghai", tempora.Timezone.cldr.windows_registry_key_to_iana("China Standard Time", "CN").?);
    try std.testing.expectEqualStrings("America/New_York", tempora.Timezone.cldr.windows_registry_key_to_iana("Eastern Standard Time", "US").?);
}
