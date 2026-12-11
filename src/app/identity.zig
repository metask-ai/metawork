//! Application's build-time artifact identity, projected from `app.zon` and
//! the build's artifact options: kind, version, commit, runner id, data
//! directory names and credential service names. Only Application imports
//! it; Product receives what it needs from Application's composition.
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

pub const bundle_id = app_manifest.id;
pub const version = app_manifest.version;
pub const commit = artifact_options.commit;
pub const build_kind: enum(u8) { development, distribution, automation } =
    if (artifact_kind == .automation) .automation else if (artifact_options.distribution) .distribution else .development;
pub const automatic_update_checks = artifact_options.automatic_update_checks;
pub const sdk_updates = @hasField(@TypeOf(app_manifest), "updates");
pub const macos_data_directory_name = "MetaWork Dev";
pub const windows_data_directory_name = "MetaWork";
pub const automation_data_directory_name = "MetaWork Automation";
pub const automation_runner_bundle_id = bundle_id ++ ".automation";
pub const development_account_credential_service = bundle_id ++ ".account";
pub const automation_account_credential_service = bundle_id ++ ".automation.account";
pub const development_custom_provider_credential_service =
    development_account_credential_service ++ ".custom-providers";
pub const automation_custom_provider_credential_service =
    automation_account_credential_service ++ ".custom-providers";
pub const development_mcp_credential_service = bundle_id ++ ".mcp";
pub const automation_mcp_credential_service = bundle_id ++ ".automation.mcp";

pub fn runnerBundleId() []const u8 {
    return switch (artifact_kind) {
        .development => bundle_id,
        .automation => automation_runner_bundle_id,
        .release => @compileError("MetaWork release identity is not configured"),
    };
}

pub fn dataDirectoryName(os_tag: std.Target.Os.Tag) []const u8 {
    return switch (artifact_kind) {
        .development => if (os_tag == .macos)
            macos_data_directory_name
        else
            windows_data_directory_name,
        .automation => automation_data_directory_name,
        .release => @compileError("MetaWork release data directory is not configured"),
    };
}

pub fn accountCredentialService() []const u8 {
    return switch (artifact_kind) {
        .development => development_account_credential_service,
        .automation => automation_account_credential_service,
        .release => @compileError("MetaWork release Account credential service is not configured"),
    };
}

pub fn mcpCredentialService() []const u8 {
    return switch (artifact_kind) {
        .development => development_mcp_credential_service,
        .automation => automation_mcp_credential_service,
        .release => @compileError("MetaWork release MCP credential service is not configured"),
    };
}

pub fn customProviderCredentialService() []const u8 {
    return switch (artifact_kind) {
        .development => development_custom_provider_credential_service,
        .automation => automation_custom_provider_credential_service,
        .release => @compileError("MetaWork release Custom Provider credential service is not configured"),
    };
}

test "MCP credentials use a product-owned service" {
    try std.testing.expect(std.mem.endsWith(u8, mcpCredentialService(), ".mcp"));
}

test "Custom Provider credentials preserve their product-owned service identity" {
    try std.testing.expect(std.mem.endsWith(
        u8,
        customProviderCredentialService(),
        ".account.custom-providers",
    ));
}

test "artifact namespaces preserve development and isolate automation" {
    try std.testing.expectEqualStrings("com.metask.metawork.dev", bundle_id);
    switch (artifact_kind) {
        .development => {
            try std.testing.expectEqualStrings(bundle_id, runnerBundleId());
            try std.testing.expectEqualStrings("MetaWork", dataDirectoryName(.windows));
            try std.testing.expectEqualStrings("MetaWork Dev", dataDirectoryName(.macos));
            try std.testing.expectEqualStrings(
                "com.metask.metawork.dev.account",
                accountCredentialService(),
            );
            try std.testing.expectEqualStrings(
                "com.metask.metawork.dev.mcp",
                mcpCredentialService(),
            );
        },
        .automation => {
            try std.testing.expectEqualStrings(
                "com.metask.metawork.dev.automation",
                runnerBundleId(),
            );
            try std.testing.expectEqualStrings(
                "MetaWork Automation",
                dataDirectoryName(.windows),
            );
            try std.testing.expectEqualStrings(
                "com.metask.metawork.dev.automation.account",
                accountCredentialService(),
            );
            try std.testing.expectEqualStrings(
                "com.metask.metawork.dev.automation.mcp",
                mcpCredentialService(),
            );
        },
        .release => unreachable,
    }
}
