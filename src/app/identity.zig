//! Application's build-time artifact identity, projected from `app.zon` and
//! the build's artifact options: kind, version, commit, runner id, data
//! directory names and credential service names. Only Application imports
//! it; Product receives what it needs from Application's composition.
//!
//! One table gives every value for each artifact kind. The release identity
//! is spelled out once; development derives from it and automation from
//! development, so no other value is written as a literal (an architecture
//! guard keeps it so). Until the release identity switch, `app.zon` names
//! the development identity, which today's installers ship.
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
/// Whether `app.zon` already names the release identity. Changing `app.zon`
/// is the switch; everything that must change with it follows this value.
pub const switched_to_release_identity = std.mem.eql(u8, bundle_id, release_bundle_id);

comptime {
    if (!switched_to_release_identity and !std.mem.eql(u8, bundle_id, development_bundle_id))
        @compileError("app.zon .id must be the release or the development Bundle ID");
}

pub const version = app_manifest.version;
pub const commit = artifact_options.commit;
pub const build_kind: enum(u8) { development, distribution, automation } =
    if (artifact_kind == .automation) .automation else if (artifact_options.distribution) .distribution else .development;
pub const automatic_update_checks = artifact_options.automatic_update_checks;
pub const sdk_updates = @hasField(@TypeOf(app_manifest), "updates");

comptime {
    // An installed distribution runs as the identity its installer and its
    // signature carry; a build whose runner id differs cannot be packaged.
    if (artifact_options.distribution and !std.mem.eql(u8, runnerBundleIdFor(artifact_kind), bundle_id))
        @compileError("an installed distribution must run as the Bundle ID app.zon gives its installer and signature");
}

pub fn runnerBundleIdFor(kind: ArtifactKind) []const u8 {
    return switch (kind) {
        .release => release_bundle_id,
        .development => development_bundle_id,
        .automation => automation_bundle_id,
    };
}

/// The directory under the platform's application data location. Windows
/// development builds keep sharing the release directory until the switch:
/// until then the installers are development builds, and moving their
/// directory would move every user's data.
pub fn dataDirectoryNameFor(kind: ArtifactKind, os_tag: std.Target.Os.Tag, switched: bool) []const u8 {
    return switch (kind) {
        .release => release_data_directory_name,
        .development => if (os_tag == .macos or switched)
            development_data_directory_name
        else
            release_data_directory_name,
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

pub fn dataDirectoryName(os_tag: std.Target.Os.Tag) []const u8 {
    return dataDirectoryNameFor(artifact_kind, os_tag, switched_to_release_identity);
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

test "identity table: development and automation values are byte for byte the ones before the table" {
    try testing.expectEqualStrings("com.metask.metawork.dev", runnerBundleIdFor(.development));
    try testing.expectEqualStrings("com.metask.metawork.dev.account", accountCredentialServiceFor(.development));
    try testing.expectEqualStrings("com.metask.metawork.dev.account.custom-providers", customProviderCredentialServiceFor(.development));
    try testing.expectEqualStrings("com.metask.metawork.dev.mcp", mcpCredentialServiceFor(.development));
    try testing.expectEqualStrings("MetaWork Dev", dataDirectoryNameFor(.development, .macos, false));
    try testing.expectEqualStrings("MetaWork", dataDirectoryNameFor(.development, .windows, false));

    try testing.expectEqualStrings("com.metask.metawork.dev.automation", runnerBundleIdFor(.automation));
    try testing.expectEqualStrings("com.metask.metawork.dev.automation.account", accountCredentialServiceFor(.automation));
    try testing.expectEqualStrings("com.metask.metawork.dev.automation.account.custom-providers", customProviderCredentialServiceFor(.automation));
    try testing.expectEqualStrings("com.metask.metawork.dev.automation.mcp", mcpCredentialServiceFor(.automation));
    for ([_]std.Target.Os.Tag{ .macos, .windows }) |os| for ([_]bool{ false, true }) |switched| {
        try testing.expectEqualStrings("MetaWork Automation", dataDirectoryNameFor(.automation, os, switched));
    };
    for ([_]ArtifactKind{ .development, .automation }) |kind| for ([_]std.Target.Os.Tag{ .macos, .windows }) |os| {
        try testing.expect(dataRootSubdirectoryFor(kind, os) == null);
    };
}

test "identity table: release values" {
    try testing.expectEqualStrings("com.metask.metawork", runnerBundleIdFor(.release));
    try testing.expectEqualStrings("com.metask.metawork.account", accountCredentialServiceFor(.release));
    try testing.expectEqualStrings("com.metask.metawork.models", customProviderCredentialServiceFor(.release));
    try testing.expectEqualStrings("com.metask.metawork.mcp", mcpCredentialServiceFor(.release));
    for ([_]std.Target.Os.Tag{ .macos, .windows }) |os| for ([_]bool{ false, true }) |switched| {
        try testing.expectEqualStrings("MetaWork", dataDirectoryNameFor(.release, os, switched));
    };
    try testing.expectEqualStrings("Data", dataRootSubdirectoryFor(.release, .macos).?);
    try testing.expect(dataRootSubdirectoryFor(.release, .windows) == null);
}

test "identity table: Windows development builds get their own data directory with the switch, not before" {
    try testing.expectEqualStrings("MetaWork", dataDirectoryNameFor(.development, .windows, false));
    try testing.expectEqualStrings("MetaWork Dev", dataDirectoryNameFor(.development, .windows, true));
    try testing.expectEqualStrings("MetaWork Dev", dataDirectoryNameFor(.development, .macos, true));
    // The release directory never moves with the switch.
    try testing.expectEqualStrings("MetaWork", dataDirectoryNameFor(.release, .windows, true));
}

test "identity table: app.zon still names the development identity" {
    try testing.expect(!switched_to_release_identity);
    try testing.expectEqualStrings(development_bundle_id, bundle_id);
    switch (artifact_kind) {
        .development => try testing.expectEqualStrings(bundle_id, runnerBundleId()),
        .automation => try testing.expectEqualStrings(automation_bundle_id, runnerBundleId()),
        .release => try testing.expectEqualStrings(release_bundle_id, runnerBundleId()),
    }
}
