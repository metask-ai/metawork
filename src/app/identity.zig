//! Application's build-time artifact identity, projected from `app.zon` and
//! the build's artifact options: kind, version, commit, runner id, data
//! directory names and credential service names. Only Application imports
//! it; Product receives what it needs from Application's composition.
//!
//! One table gives every value for each artifact kind. The release identity
//! is spelled out once; development derives from it and automation from
//! development, so no other value is written as a literal (an architecture
//! guard keeps it so). `app.zon` names the release identity: the installed
//! distribution is the release build, and only packaging reads the id there.
const std = @import("std");
const app_manifest = @import("app_manifest_zon");
const artifact_options = @import("metawork_artifact_options");

pub const ArtifactKind = enum {
    development,
    release,
    automation,
};

pub const artifact_kind = std.meta.stringToEnum(
    ArtifactKind,
    artifact_options.kind,
) orelse @compileError("invalid MetaWork artifact kind");

/// The Bundle ID the installed product carries, and the product's name on
/// disk. The only identity values written out.
pub const release_bundle_id = "com.metask.metawork";
pub const release_data_directory_name = "MetaWork";

pub const development_bundle_id = release_bundle_id ++ ".dev";
pub const automation_bundle_id = development_bundle_id ++ ".automation";
const development_data_directory_name = release_data_directory_name ++ " Dev";
const automation_data_directory_name = release_data_directory_name ++ " Automation";

/// What `app.zon` names: the Bundle ID of the app bundle, the installer's
/// app_id and the signature. Packaging reads it there.
pub const bundle_id = app_manifest.id;

comptime {
    // Installed MetaWork runs as this identity. Naming another one in
    // app.zon would ship a package its installations do not recognize.
    if (!std.mem.eql(u8, bundle_id, release_bundle_id))
        @compileError("app.zon .id must be the release Bundle ID");
}

pub const version = app_manifest.version;
pub const commit = artifact_options.commit;
/// The release build is the installed distribution: there is no
/// distribution of another identity, and no release build that is not one.
pub const build_kind: enum(u8) { development, distribution, automation } = switch (artifact_kind) {
    .development => .development,
    .release => .distribution,
    .automation => .automation,
};
pub const automatic_update_checks = artifact_options.automatic_update_checks;
/// Whether this build's runner configures the Native SDK updater: only the
/// release build that opts into official checks (build.zig strips app.zon's
/// `.updates` for every other build).
pub const sdk_updates = @hasField(@TypeOf(app_manifest), "updates");
/// The one key an acceptance build's updater trusts in place of app.zon's
/// (`-Dupdate-test-key`), or empty for every other build.
pub const update_test_key = artifact_options.update_test_key;

pub fn runnerBundleIdFor(kind: ArtifactKind) []const u8 {
    return switch (kind) {
        .release => release_bundle_id,
        .development => development_bundle_id,
        .automation => automation_bundle_id,
    };
}

/// The directory under the platform's application data location, the same
/// on every platform. Development and automation builds never share the
/// release build's data.
pub fn dataDirectoryNameFor(kind: ArtifactKind) []const u8 {
    return switch (kind) {
        .release => release_data_directory_name,
        .development => development_data_directory_name,
        .automation => automation_data_directory_name,
    };
}

/// A level below that directory for the data root: release data on macOS
/// lives in `Application Support/MetaWork/Data`, beside the Office
/// dependencies, as it does on Windows.
pub fn dataRootSubdirectoryFor(kind: ArtifactKind, os_tag: std.Target.Os.Tag) ?[]const u8 {
    return if (kind == .release and os_tag == .macos) "Data" else null;
}

pub fn accountCredentialServiceFor(kind: ArtifactKind) []const u8 {
    return switch (kind) {
        inline else => |tag| comptime runnerBundleIdFor(tag) ++ ".account",
    };
}

/// Models' custom-provider keys. The release service is named for its owner;
/// development and automation keep the name they have always had.
pub fn customProviderCredentialServiceFor(kind: ArtifactKind) []const u8 {
    return switch (kind) {
        .release => release_bundle_id ++ ".models",
        inline .development, .automation => |tag| comptime accountCredentialServiceFor(tag) ++ ".custom-providers",
    };
}

pub fn mcpCredentialServiceFor(kind: ArtifactKind) []const u8 {
    return switch (kind) {
        inline else => |tag| comptime runnerBundleIdFor(tag) ++ ".mcp",
    };
}

pub fn runnerBundleId() []const u8 {
    return runnerBundleIdFor(artifact_kind);
}

pub fn dataDirectoryName() []const u8 {
    return dataDirectoryNameFor(artifact_kind);
}

pub fn dataRootSubdirectory(os_tag: std.Target.Os.Tag) ?[]const u8 {
    return dataRootSubdirectoryFor(artifact_kind, os_tag);
}

pub fn accountCredentialService() []const u8 {
    return accountCredentialServiceFor(artifact_kind);
}

pub fn mcpCredentialService() []const u8 {
    return mcpCredentialServiceFor(artifact_kind);
}

pub fn customProviderCredentialService() []const u8 {
    return customProviderCredentialServiceFor(artifact_kind);
}

const testing = std.testing;

test "only the release build with official checks configures the SDK updater" {
    try std.testing.expectEqual(build_kind == .distribution and automatic_update_checks, sdk_updates);
}

test "identity table: development and automation values are byte for byte the ones before the table" {
    try testing.expectEqualStrings("com.metask.metawork.dev", runnerBundleIdFor(.development));
    try testing.expectEqualStrings("com.metask.metawork.dev.account", accountCredentialServiceFor(.development));
    try testing.expectEqualStrings("com.metask.metawork.dev.account.custom-providers", customProviderCredentialServiceFor(.development));
    try testing.expectEqualStrings("com.metask.metawork.dev.mcp", mcpCredentialServiceFor(.development));
    try testing.expectEqualStrings("MetaWork Dev", dataDirectoryNameFor(.development));

    try testing.expectEqualStrings("com.metask.metawork.dev.automation", runnerBundleIdFor(.automation));
    try testing.expectEqualStrings("com.metask.metawork.dev.automation.account", accountCredentialServiceFor(.automation));
    try testing.expectEqualStrings("com.metask.metawork.dev.automation.account.custom-providers", customProviderCredentialServiceFor(.automation));
    try testing.expectEqualStrings("com.metask.metawork.dev.automation.mcp", mcpCredentialServiceFor(.automation));
    try testing.expectEqualStrings("MetaWork Automation", dataDirectoryNameFor(.automation));
    for ([_]ArtifactKind{ .development, .automation }) |kind| for ([_]std.Target.Os.Tag{ .macos, .windows }) |os| {
        try testing.expect(dataRootSubdirectoryFor(kind, os) == null);
    };
}

test "identity table: release values" {
    try testing.expectEqualStrings("com.metask.metawork", runnerBundleIdFor(.release));
    try testing.expectEqualStrings("com.metask.metawork.account", accountCredentialServiceFor(.release));
    try testing.expectEqualStrings("com.metask.metawork.models", customProviderCredentialServiceFor(.release));
    try testing.expectEqualStrings("com.metask.metawork.mcp", mcpCredentialServiceFor(.release));
    try testing.expectEqualStrings("MetaWork", dataDirectoryNameFor(.release));
    try testing.expectEqualStrings("Data", dataRootSubdirectoryFor(.release, .macos).?);
    try testing.expect(dataRootSubdirectoryFor(.release, .windows) == null);
}

test "identity table: app.zon names the release identity, and only the release build is installed" {
    try testing.expectEqualStrings(release_bundle_id, bundle_id);
    try testing.expectEqual(artifact_kind == .release, build_kind == .distribution);
    switch (artifact_kind) {
        .development => try testing.expectEqualStrings(development_bundle_id, runnerBundleId()),
        .automation => try testing.expectEqualStrings(automation_bundle_id, runnerBundleId()),
        .release => try testing.expectEqualStrings(bundle_id, runnerBundleId()),
    }
}
