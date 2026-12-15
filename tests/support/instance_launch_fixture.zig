//! Child process for the single-instance handoff test: one launch that
//! claims a data root the way MetaWork does and reports the outcome as its
//! exit code. A secondary exits with the SDK's code for its result.

const std = @import("std");
const instance = @import("metawork_app_instance");

pub const exit_primary = 100;
pub const exit_standalone = 101;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.MissingDataRoot;
    switch (instance.claim(init.io, init.gpa, init.minimal.args, args[1])) {
        .primary => std.process.exit(exit_primary),
        .standalone => std.process.exit(exit_standalone),
        .secondary => |result| std.process.exit(result.exitCode()),
    }
}
