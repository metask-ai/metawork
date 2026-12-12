//! Transition T4, part of 正式版身份迁移 in docs/transition-compatibility.md:
//! the program the macOS release bundle carries as `Contents/MacOS/dev`. The
//! packager signs it as `<Bundle ID>.dev`, which for the release bundle is
//! the retired identity, so the keychain lets it read the entries 0.3.x
//! releases created without asking the user; the release identity would
//! have to ask, once per entry. The identity migration
//! (credentials_macos.zig) starts it and asks it for each old entry over
//! helper_protocol.zig.
//!
//! Signed as the retired identity, it is a key to the entries that identity
//! made, so it does as little as it can:
//! - it serves only the process that started it, and only when that process
//!   is the program it was packaged into: signed with the helper's own
//!   identifier minus `.dev`, by the helper's own team, checked by audit
//!   token. Anyone else gets `refused` for everything;
//! - it reads only the retired services and the account names their owners
//!   make, one entry at a time: it never writes, deletes or lists;
//! - it never asks the user: what it cannot read without asking is
//!   `refused`, and the migration leaves it to the user.
//!
//! Remove when: two public releases (<V+1>, <V+2>) have shipped after <V>,
//! the release that switches to the release identity.
//! Upgrading from 0.3.x after removal: install <V+2> and open it once first.
//! Remove together: this directory and its line in build.zig; the `dev`
//! external_bin in app.zon, the packaging script's check of its signature
//! and its description in docs/macos-distribution.md (all added with the
//! switch); helper_protocol.zig, credentials_macos.zig, legacy_import.zig
//! and the import's Bridge command, Renderer feature and texts; their guard
//! entries in scripts/architecture-boundaries.test.mjs and
//! scripts/frontend-boundaries.test.mjs.
//! Left on users' machines after removal: the keychain entries under the
//! retired services that were not moved: shells overwritten where the old
//! entry could not be deleted, entries left for the user and never imported,
//! and entries the helper could not read.
const std = @import("std");
const serve = @import("serve.zig");
const macos = @import("macos.zig");

pub fn main(init: std.process.Init) !void {
    try macos.disallowInteraction();
    const caller_is_owner = macos.callerIsOwner();
    var keychain: macos.Keychain = .{};
    var input_buffer: [serve.max_request_bytes + 1]u8 = undefined;
    var output_buffer: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &output_buffer);
    var input = std.Io.File.stdin().readerStreaming(init.io, &input_buffer);
    var output = std.Io.File.stdout().writerStreaming(init.io, &output_buffer);
    try serve.serve(init.gpa, &input.interface, &output.interface, keychain.keychain(), caller_is_owner);
}
