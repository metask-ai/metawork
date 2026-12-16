//! LoadPythonRuntime: where the product-managed Office Python is, as
//! Product found it when the Run started. The tool takes no path, URL or
//! command and starts nothing; whether a download may start is the user's
//! answer on the product card.
const std = @import("std");

pub const name = "LoadPythonRuntime";
pub const description = "Get MetaWork's own Python, with python-docx, python-pptx, openpyxl, XlsxWriter, lxml, Pillow and the standard library; it has no pandas or numpy, and installing anything into it breaks it. Call this before any Python script that works on files: reading and analyzing Word, PowerPoint, Excel, CSV or TSV files (layouts, masters, styles, colors, shape positions and charts included), creating, editing or calculating. Run the script through the shell with the python it returns; never use a system python for these files. The user's own Python projects keep their own environment. This call never starts a download. Only ready returns an executable. Any other status means stop and tell the user: awaiting_confirmation, downloading, verifying, installing, failed, repair_required and cancelled are handled on the download card in this conversation, and the user continues from there; declined means the user chose not to download it for this request, so do what you can without it; unattended means no one can answer in this run, so it must first be installed from a conversation.";
pub const schema =
    \\{"type":"object","properties":{},"additionalProperties":false}
;

/// The component's state the Run started with, in the model's words.
/// `awaiting_confirmation` is a component that is not installed while the
/// user can answer the card; `declined`, a card the user answered no to;
/// `unattended`, any state but ready while no one can answer.
pub const Status = enum { ready, awaiting_confirmation, downloading, verifying, installing, failed, repair_required, cancelled, declined, unattended };
pub const Reason = enum { network, checksum, archive, no_space, storage, imports, blocked, timeout };

/// The answer the model reads. `python` and `version` come only with
/// `ready`, `reason` only with `failed` and `repair_required`.
pub const Outcome = struct {
    status: Status,
    reason: ?Reason = null,
    python: ?[]const u8 = null,
    version: ?[]const u8 = null,

    pub fn json(self: Outcome, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        return std.json.Stringify.valueAlloc(allocator, self, .{ .emit_null_optional_fields = false });
    }
};

/// The Run has no answer to give: its Office effects are missing, or it is
/// ending.
pub const Failure = enum { unavailable, cancelled };

test "the schema takes no argument" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, schema, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("properties").?.object.count());
    try std.testing.expect(!parsed.value.object.get("additionalProperties").?.bool);
}

test "the answer carries only the fields its status has" {
    const a = std.testing.allocator;
    const cases = [_]struct { outcome: Outcome, json: []const u8 }{
        .{ .outcome = .{ .status = .ready, .python = "C:\\Data\\components\\python\\python.exe", .version = "2026.12.12" }, .json = "{\"status\":\"ready\",\"python\":\"C:\\\\Data\\\\components\\\\python\\\\python.exe\",\"version\":\"2026.12.12\"}" },
        .{ .outcome = .{ .status = .awaiting_confirmation }, .json = "{\"status\":\"awaiting_confirmation\"}" },
        .{ .outcome = .{ .status = .failed, .reason = .network }, .json = "{\"status\":\"failed\",\"reason\":\"network\"}" },
        .{ .outcome = .{ .status = .repair_required, .reason = .checksum }, .json = "{\"status\":\"repair_required\",\"reason\":\"checksum\"}" },
        .{ .outcome = .{ .status = .unattended }, .json = "{\"status\":\"unattended\"}" },
        .{ .outcome = .{ .status = .declined }, .json = "{\"status\":\"declined\"}" },
    };
    for (cases) |case| {
        const text = try case.outcome.json(a);
        defer a.free(text);
        try std.testing.expectEqualStrings(case.json, text);
    }
}
