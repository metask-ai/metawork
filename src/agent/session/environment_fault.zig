//! Bounded observation of AgentCore's environment-fault breaker for one Run.
//! AgentCore emits `environment_fault` for each tool result it classifies as
//! a fault retrying cannot fix, and ends the Run `tool_loop` once `count`
//! reaches `limit`. MetaWork keeps the tool and the code as AgentCore gave
//! them and never classifies faults itself. The fault's `detail` is not kept:
//! it names local paths, and nothing MetaWork shows needs it.

const std = @import("std");

pub const EnvironmentFault = struct {
    /// Longer than any AgentCore tool name (model-facing MCP aliases are at
    /// most 64 bytes) or error code. Longer values are cut at a character
    /// boundary; the observation is supplemental and never fails a Run.
    pub const text_bytes = 64;

    tool: Text,
    code: Text,
    count: u32,
    limit: u32,

    pub fn init(tool: []const u8, code: []const u8, count: u32, limit: u32) EnvironmentFault {
        return .{ .tool = .init(tool), .code = .init(code), .count = count, .limit = limit };
    }

    /// A fault AgentCore reported, or null when it names no tool or no code
    /// once bounded. Such a fault says nothing MetaWork can show or point
    /// at, so the Run is treated as if it had not been observed: AgentCore's
    /// `tool_loop` then ends the Run as any other controlled breaker does.
    /// The event itself stays valid; refusing it would poison the Session.
    pub fn observed(tool: []const u8, code: []const u8, count: u32, limit: u32) ?EnvironmentFault {
        const fault = init(tool, code, count, limit);
        if (fault.tool.len == 0 or fault.code.len == 0) return null;
        return fault;
    }

    /// AgentCore stopped the Run for this fault.
    pub fn tripped(self: *const EnvironmentFault) bool {
        return self.limit != 0 and self.count >= self.limit;
    }

    pub fn toolName(self: *const EnvironmentFault) []const u8 {
        return self.tool.slice();
    }

    pub fn codeName(self: *const EnvironmentFault) []const u8 {
        return self.code.slice();
    }

    /// The later of two observations in one Run: AgentCore counts up.
    pub fn keepLatest(current: ?EnvironmentFault, next: EnvironmentFault) EnvironmentFault {
        const previous = current orelse return next;
        return if (next.count >= previous.count) next else previous;
    }
};

pub const Text = struct {
    bytes: [EnvironmentFault.text_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn init(value: []const u8) Text {
        var end = @min(value.len, EnvironmentFault.text_bytes);
        while (end > 0 and !std.unicode.utf8ValidateSlice(value[0..end])) end -= 1;
        var result: Text = .{ .len = @intCast(end) };
        @memcpy(result.bytes[0..end], value[0..end]);
        return result;
    }

    pub fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
};

test "environment fault keeps tool and code, bounded at a character boundary" {
    const fault = EnvironmentFault.init("Bash", "working_dir_unavailable", 3, 3);
    try std.testing.expectEqualStrings("Bash", fault.toolName());
    try std.testing.expectEqualStrings("working_dir_unavailable", fault.codeName());
    try std.testing.expect(fault.tripped());
    try std.testing.expect(!EnvironmentFault.init("Bash", "x", 2, 3).tripped());
    try std.testing.expect(!EnvironmentFault.init("Bash", "x", 1, 0).tripped());

    const long = "工" ** 30; // 90 bytes, three per character
    const cut = EnvironmentFault.init(long, "", 1, 3);
    try std.testing.expectEqual(@as(usize, 63), cut.toolName().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut.toolName()));
}

test "a fault without a tool or a code is not observed" {
    try std.testing.expectEqualStrings("Bash", EnvironmentFault.observed("Bash", "spawn_failed", 3, 3).?.toolName());
    try std.testing.expectEqual(@as(?EnvironmentFault, null), EnvironmentFault.observed("", "spawn_failed", 3, 3));
    try std.testing.expectEqual(@as(?EnvironmentFault, null), EnvironmentFault.observed("Bash", "", 3, 3));
    try std.testing.expectEqual(@as(?EnvironmentFault, null), EnvironmentFault.observed("", "", 3, 3));
}

test "environment fault keeps the highest count of a Run" {
    const first = EnvironmentFault.init("Bash", "working_dir_unavailable", 1, 3);
    const third = EnvironmentFault.init("Bash", "spawn_failed", 3, 3);
    try std.testing.expectEqual(@as(u32, 1), EnvironmentFault.keepLatest(null, first).count);
    try std.testing.expectEqualStrings("spawn_failed", EnvironmentFault.keepLatest(first, third).codeName());
    try std.testing.expectEqualStrings("spawn_failed", EnvironmentFault.keepLatest(third, first).codeName());
}
