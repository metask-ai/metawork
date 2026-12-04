const std = @import("std");
const sdk = @import("native_sdk");
const update = @import("metawork_product_update");
const identity = @import("metawork_product_identity");

pub const Backend = sdk.updater.engine.Backend;
pub const Progress = sdk.updater.engine.Progress;

pub fn prepare(allocator: std.mem.Allocator, backend: Backend, input: *const update.InstallPreparation, progress: *Progress) update.InstallResult {
    if (progress.cancelled()) return .unavailable;
    if (backend.eligibility(backend.context) != null) return .unavailable;
    const archive = &input.artifact.macos;
    var key_text: [44]u8 = undefined;
    const key = std.base64.standard.Encoder.encode(&key_text, &input.key);
    var verified = sdk.updater.verifyEnvelope(allocator, archive.envelope.slice(), key) catch return .verification_failed;
    defer verified.deinit(allocator);
    const release = verified.release;
    const target: []const u8 = switch (archive.target.arch) {
        .arm64 => "macos-aarch64",
        .x64 => "macos-x86_64",
    };
    if (archive.target.os != .macos or
        !std.mem.eql(u8, release.bundle_id, identity.bundle_id) or
        !std.mem.eql(u8, release.version, input.version.text.slice()) or
        !std.mem.eql(u8, release.target, target) or
        !update.validDownloadUrl(release.archive_url) or
        release.archive_bytes > update.Limits.installer_bytes) return .verification_failed;
    var staging: sdk.updater.engine.Release = .{};
    staging.version_len = release.version.len;
    @memcpy(staging.version_buffer[0..staging.version_len], release.version);
    staging.url_len = release.archive_url.len;
    @memcpy(staging.url_buffer[0..staging.url_len], release.archive_url);
    staging.archive_bytes = release.archive_bytes;
    @memcpy(&staging.sha256, release.sha256);
    backend.stage(backend.context, &staging, .{}, progress) catch |err| {
        backend.discard(backend.context);
        return switch (err) {
            error.Network, error.HttpStatus => .network,
            error.ArchiveSize, error.ArchiveDigest, error.ArchiveInvalid => .verification_failed,
            error.Disk => .storage,
            error.Cancelled => .unavailable,
        };
    };
    if (progress.cancelled()) {
        backend.discard(backend.context);
        return .unavailable;
    }
    return .ready;
}
