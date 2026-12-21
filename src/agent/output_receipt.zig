//! The Workspace file check the Agent's file tools share, and what it reports.
//! File effects and Product commit are separate owners; a model-provided path
//! never constitutes a check result.
const std = @import("std");

/// Distinct files a Run's presentations and the user's additions may make
/// outputs of that Run. Every Run's outputs are in the Product snapshot, so
/// its budget sets this. What generation tools save is bounded apart.
pub const max_shown_per_run = 64;

/// Files GenerateImage and GenerateVideo may save in one Run, together. A
/// bound for the snapshot and history, not a limit anyone is meant to meet:
/// each generation takes tens of seconds and is charged.
pub const max_generated_per_run = 64;

/// What a file is, judged from its content by the Host's one rule.
pub const Kind = enum { image, video, file };

/// One stable read of a regular file in the Workspace.
pub const Facts = struct {
    size_bytes: u64,
    sha256: [32]u8,
    kind: Kind,
    /// When the file was last modified as it was read. With the size it says
    /// whether the file may have changed since, without reading it again.
    /// Never persisted.
    modified_ns: i96,
};

pub const Failure = enum { unavailable, invalid_arguments, capacity, cancelled, missing, restricted, changed, too_large, read_failed };

pub const Inspection = union(enum) {
    verified: Facts,
    failed: Failure,
};

/// Frozen Workspace file capability. The Application owner stays alive until
/// Run callbacks and Product event drain are quiescent; no aggregate is borrowed.
pub const Input = struct {
    context: *anyopaque,
    inspect_fn: *const fn (*anyopaque, []const u8, *const std.atomic.Value(bool)) Inspection,
};

/// What the Agent hands Product for a file that becomes an output of a Run:
/// a fresh identity, the workspace-relative path the tool named and the facts
/// one check of it found. Product decides where it shows and what it keeps.
pub const OutputReceipt = struct {
    pub const max_path_bytes = 512;
    id: [16]u8,
    path: [max_path_bytes]u8 = @splat(0),
    path_len: u16,
    size_bytes: u64,
    sha256: [32]u8,
    kind: Kind,
    /// See `Facts.modified_ns`. Never persisted.
    modified_ns: i96,

    pub fn init(id: [16]u8, path: []const u8, checked: Facts) error{ InvalidReceipt, InvalidArguments }!OutputReceipt {
        if (std.mem.allEqual(u8, &id, 0)) return error.InvalidReceipt;
        try validatePath(path);
        var value: OutputReceipt = .{
            .id = id,
            .path_len = @intCast(path.len),
            .size_bytes = checked.size_bytes,
            .sha256 = checked.sha256,
            .kind = checked.kind,
            .modified_ns = checked.modified_ns,
        };
        @memcpy(value.path[0..path.len], path);
        return value;
    }

    pub fn pathView(self: *const OutputReceipt) []const u8 {
        return self.path[0..self.path_len];
    }

    pub fn facts(self: *const OutputReceipt) Facts {
        return .{ .size_bytes = self.size_bytes, .sha256 = self.sha256, .kind = self.kind, .modified_ns = self.modified_ns };
    }

    pub fn validate(self: *const OutputReceipt) error{ InvalidReceipt, InvalidArguments }!void {
        if (std.mem.allEqual(u8, &self.id, 0) or self.path_len > self.path.len) return error.InvalidReceipt;
        try validatePath(self.pathView());
    }
};

/// A workspace-relative path using forward slashes, within what a receipt can
/// carry: no root, drive, alias, empty or dot segment.
pub fn validatePath(path: []const u8) error{InvalidArguments}!void {
    if (path.len == 0 or path.len > OutputReceipt.max_path_bytes or !std.unicode.utf8ValidateSlice(path)) return error.InvalidArguments;
    for (path) |byte| if (std.ascii.isControl(byte) or std.mem.indexOfScalar(u8, "\\:<>\"|?*", byte) != null) return error.InvalidArguments;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or part[part.len - 1] == '.' or part[part.len - 1] == ' ')
            return error.InvalidArguments;
    }
}

test "an output receipt is a bounded value with a nonzero identity and a valid path" {
    const facts: Facts = .{ .size_bytes = 3, .sha256 = @splat(2), .kind = .image, .modified_ns = 9 };
    const receipt = try OutputReceipt.init(@splat(1), "成果/a.png", facts);
    try std.testing.expectEqualStrings("成果/a.png", receipt.pathView());
    try std.testing.expectEqualDeep(facts, receipt.facts());
    try std.testing.expectError(error.InvalidReceipt, OutputReceipt.init(@splat(0), "a.png", facts));
    for ([_][]const u8{ "", "/a", "a//b", "../a", "a/./b", "C:/a", "a\\b", "a.", "a " }) |path|
        try std.testing.expectError(error.InvalidArguments, OutputReceipt.init(@splat(1), path, facts));
}
