//! The Workspace file check the Agent's file tools share, and what it reports.
//! File effects and Product commit are separate owners; a model-provided path
//! never constitutes a check result.
const std = @import("std");

/// What a file is, judged from its content by Product Control's one rule.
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
