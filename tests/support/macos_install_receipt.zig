const std = @import("std");
const app = @import("metawork_app");
const sdk = @import("native_sdk");
pub const std_options = @import("desktop").std_options;

test "startup with a macOS SDK install receipt" {
    const env = std.testing.environ;
    const bundle = env.getPosix("METAWORK_RECEIPT_TEST_BUNDLE") orelse return error.MissingBundle;
    const data = env.getPosix("METAWORK_RECEIPT_TEST_DATA") orelse return error.MissingProductData;
    const version = env.getPosix("METAWORK_RECEIPT_TEST_VERSION") orelse "0.2.8";
    const kind = env.getPosix("METAWORK_RECEIPT_TEST_KIND") orelse "release";
    const count = try app.testInstallReceiptStartup(sdk.updater.macos.backend(bundle, version), data, if (std.mem.eql(u8, kind, "release")) version else null);
    std.debug.print("install/installed={d}\n", .{count});
}
