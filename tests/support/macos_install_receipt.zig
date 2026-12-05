const std = @import("std");
const app = @import("metawork_app");
const sdk = @import("native_sdk");
pub const std_options = @import("desktop").std_options;

var sdk_take: @FieldType(sdk.updater.engine.Backend, "take_last_update") = undefined;

fn observeTake(context: *anyopaque, output: []u8) ?[]const u8 {
    const result = sdk_take(context, output);
    std.debug.print("take_last_update=[{s}]\n", .{result orelse "null"});
    return result;
}

test "startup with a macOS SDK install receipt" {
    const env = std.testing.environ;
    const bundle = env.getPosix("METAWORK_RECEIPT_TEST_BUNDLE") orelse return error.MissingBundle;
    const data = env.getPosix("METAWORK_RECEIPT_TEST_DATA") orelse return error.MissingProductData;
    const version = env.getPosix("METAWORK_RECEIPT_TEST_VERSION") orelse "0.2.8";
    const kind = env.getPosix("METAWORK_RECEIPT_TEST_KIND") orelse "release";
    var backend = sdk.updater.macos.backend(bundle, version);
    sdk_take = backend.take_last_update;
    backend.take_last_update = observeTake;
    const records = try app.testInstallReceiptStartup(backend, data, if (std.mem.eql(u8, kind, "release")) version else null);
    var installed: usize = 0;
    var mismatched: usize = 0;
    for (0..records.count) |i| switch (records.entries[i].event) {
        .@"update.install_finished" => {
            try records.expect(i, .@"update.install_finished", .info, .{ .stage = "install", .result = "installed", .version = "0.2.8", .origin = null });
            installed += 1;
        },
        .@"update.receipt_version_mismatch" => {
            try records.expect(i, .@"update.receipt_version_mismatch", .info, .{ .from_version = "0.2.7", .to_version = "0.2.8", .running_version = version });
            mismatched += 1;
        },
        else => return error.UnexpectedReceiptEvent,
    };
    std.debug.print("install/installed={d} mismatch={d}\n", .{ installed, mismatched });
}
