//! LoadPythonRuntime: where the product-managed Office Python is. The tool
//! takes no path, URL or command and starts nothing; while the Python is not
//! installed the call waits in its Session for the user's answer on the
//! product card, which the Host finds by looking (`Waiting`) and gives back.
const std = @import("std");

pub const name = "LoadPythonRuntime";
pub const description = "Get MetaWork's own Python, with python-docx, python-pptx, openpyxl, XlsxWriter, lxml, Pillow and the standard library; it has no pandas or numpy, and installing anything into it breaks it. Call this before any Python script that works on files: reading and analyzing Word, PowerPoint, Excel, CSV or TSV files (layouts, masters, styles, colors, shape positions and charts included), creating, editing or calculating. Run the script through the shell with the python it returns; never use a system python for these files. The user's own Python projects keep their own environment. If it is not installed yet, this call asks the user to download it, and returns once it is installed or the user chose not to. ready: run your scripts with the returned python. declined: the user chose not to download it; do what you can without it, say what you could not do, and do not ask for it again unless the user brings it up. user_message: the user added a message before choosing; read it first, and call this again only if you still need it. unattended: no one can answer in this run; do what you can without it, and say that it must first be installed from a conversation. unavailable: MetaWork cannot provide it now; do what you can without it, and tell the user.";
pub const schema =
    \\{"type":"object","properties":{},"additionalProperties":false}
;

/// `user_message` is a call that ended because the user added a message
/// before choosing; `unavailable`, a Python nothing can install now.
pub const Status = enum { ready, declined, user_message, unattended, unavailable };

/// The answer the model reads. `python` and `version` come only with
/// `ready`.
pub const Outcome = struct {
    status: Status,
    python: ?[]const u8 = null,
    version: ?[]const u8 = null,

    pub fn json(self: Outcome, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        return std.json.Stringify.valueAlloc(allocator, self, .{ .emit_null_optional_fields = false });
    }
};

/// A call that waits for the Host's answer.
pub const Waiting = struct {
    run_id: u64,
    /// One per call: a Run that asks again asks anew.
    request_id: u64,
    /// How many of the messages the user added to the Run the model had
    /// read when it called.
    input_adopted_count: u32,
};

/// The Run is ending: there is no answer.
pub const Failure = enum { cancelled };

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
        .{ .outcome = .{ .status = .declined }, .json = "{\"status\":\"declined\"}" },
    };
    for (cases) |case| {
        const text = try case.outcome.json(a);
        defer a.free(text);
        try std.testing.expectEqualStrings(case.json, text);
    }
}
