const std = @import("std");
const identity = @import("product_identity");

test "distribution runner omits the SDK update feed" {
    try std.testing.expectEqual(.distribution, identity.build_kind);
    try std.testing.expect(identity.automatic_update_checks);
    try std.testing.expect(!@hasField(@TypeOf(@import("runner_manifest")), "updates"));
}

test "distribution checks the browser manifest and opens the newer installer on request" {
    try std.testing.expectEqual(.distribution, identity.build_kind);
    try std.testing.expect(identity.automatic_update_checks);
    try @import("metawork_app").testDistributionBrowserDownload();
}
