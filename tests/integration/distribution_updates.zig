const std = @import("std");
const identity = @import("app_identity");
const manifest = @import("runner_manifest");

// Run with -Dartifact=release -Dautomatic-update-check=true: the release build
// that opts into official checks is the only one whose runner configures the
// Native SDK updater, from app.zon's `.updates`. Every other build's runner
// reads app.zon without it (build.zig), so none of them reaches the feed.
test "the release build hands updates to the Native SDK updater" {
    try std.testing.expectEqual(.distribution, identity.build_kind);
    try std.testing.expect(identity.automatic_update_checks);
    try std.testing.expect(identity.sdk_updates);
    try std.testing.expectEqualStrings("app", manifest.updates.mode);
    try std.testing.expect(manifest.updates.check_on_start);
    try std.testing.expectEqualStrings(
        "https://downloads.metask-ai.com/metawork/updates/{channel}/{target}/native-update.json",
        manifest.updates.feed_url,
    );
    try std.testing.expectEqual(@as(usize, 1), manifest.updates.channels.len);
    try std.testing.expectEqualStrings("stable", manifest.updates.channels[0]);
}

// Run with -Dupdate-test-key=<key> as well: an acceptance build trusts that
// key alone, so only a test feed signed for it installs anything.
test "an acceptance build trusts its test key alone" {
    if (identity.update_test_key.len == 0) return error.SkipZigTest;
    try std.testing.expectEqualStrings(identity.update_test_key, manifest.updates.public_key);
    try std.testing.expectEqual(@as(usize, 0), manifest.updates.public_keys.len);
}
