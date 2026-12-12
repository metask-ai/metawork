//! Transition T4, part of 正式版身份迁移 in docs/transition-compatibility.md:
//! importing, with the user's consent, the old credentials the identity
//! migration could not read on its own. On macOS the migration reads old
//! keychain entries only through the helper (keychain_helper/); an entry the
//! helper may not read without asking the user leaves its owner to the user
//! (`user_action` in the record).
//!
//! The values the user typed in, Models' keys and MCP's secrets, can then be
//! imported. The user asks for it once (the Bridge command
//! `metawork.identity.legacyCredentials`), and at the next launch, before
//! any owner reads a credential, the main program reads each old value
//! itself, which makes macOS ask the user once per entry; the migration's
//! own mover then writes, checks and retires it. Owners therefore never see
//! a credential change under them. What the user declines stays missing,
//! and the import can be asked for again. Account's refresh token and MCP's
//! OAuth grants are never imported: signing in and authorizing again replace
//! them without asking for keychain access.
//!
//! Only the switched release build on macOS can have anything to import.
//! Remove when: two public releases (<V+1>, <V+2>) have shipped after <V>,
//! the release that switches to the release identity.
//! Upgrading from 0.3.x after removal: install <V+2> and open it once first.
//! Remove together: this file; its call in root.zig and its Bridge host in
//! src/app.zig; the record's import fields; the command
//! `metawork.identity.legacyCredentials` (src/bridge/commands.zig, app.zon,
//! src/bridge/dispatcher.zig, frontend/src/bridge/); the Renderer feature
//! frontend/src/features/legacy-import/ with its two uses in
//! frontend/src/app/App.tsx and its texts; the guard entries. The keychain
//! helper goes in the same change (keychain_helper/main.zig).
//! Left on users' machines after removal: the entries left for the user that
//! were never imported, under the retired services.
const std = @import("std");
const native_sdk = @import("native_sdk");
const log = @import("metawork_log_contract");
const models_providers = @import("product_models_providers");
const mcp_configuration = @import("metawork_product_mcp").contract;
const startup = @import("../startup_migration.zig");
const mcp_startup = @import("../mcp_startup.zig");
const root = @import("root.zig");
const record_api = @import("record.zig");
const credentials = @import("credentials.zig");

pub const Action = enum {
    describe,
    /// Import at the next launch.
    request,
    /// Answer the notice without importing; the import stays available.
    dismiss,
};

pub const Description = struct {
    /// Old values that wait for the user's consent: the owners' entries
    /// left for the user that have no value under the new service.
    items: u32 = 0,
    /// The one-time notice is still to be shown.
    notice: bool = false,
    /// The import is arranged for the next launch.
    requested: bool = false,
    /// Account's sign-in was left behind and not replaced yet.
    sign_in: bool = false,
};

/// Describes what waits, and records the user's answer to it.
pub fn run(context: startup.BeforeCredentials, services: root.Services, store: credentials.Store, action: Action) !Description {
    var arena = std.heap.ArenaAllocator.init(context.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = std.Io.Dir.cwd().openDir(context.io, context.data_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer dir.close(context.io);
    var record = (try record_api.read(a, context.io, context.files, dir)) orelse return .{};
    var description: Description = .{ .requested = record.import_requested };
    inline for (.{ .models, .mcp }) |owner| {
        if (@field(record, @tagName(owner)) == .user_action) {
            const owner_services: credentials.Services = @field(services, @tagName(owner));
            for (try importAccounts(a, context, owner)) |account| {
                var buffer: [native_sdk.platform.max_credential_secret_bytes]u8 = undefined;
                defer std.crypto.secureZero(u8, &buffer);
                if (try store.get_fn(store.context, .{ .service = owner_services.new, .account = account }, &buffer) == null)
                    description.items += 1;
            }
        }
    }
    if (record.account == .user_action) {
        var buffer: [native_sdk.platform.max_credential_secret_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        description.sign_in = try store.get_fn(store.context, .{ .service = services.account.new, .account = account_token }, &buffer) == null;
    }
    const answered = record.import_notice_answered;
    switch (action) {
        .describe => {},
        .request => if (description.items != 0 and !(record.import_requested and answered)) {
            record.import_requested = true;
            record.import_notice_answered = true;
            try record_api.write(context.allocator, context.io, context.files, dir, record, null);
            description.requested = true;
        },
        .dismiss => if (!answered) {
            record.import_notice_answered = true;
            try record_api.write(context.allocator, context.io, context.files, dir, record, null);
        },
    }
    description.notice = description.items != 0 and !record.import_notice_answered;
    return description;
}

const account_token = @import("account_credential_store").refresh_token_account;

/// `run` against the platform credential store. Main thread only.
pub fn runNative(context: startup.BeforeCredentials, action: Action) !Description {
    var native: credentials.NativeStore = .{ .runtime = context.runtime };
    return run(context, root.release_services, native.store(), action);
}

/// At the launch after the user asked, before any owner reads a credential:
/// each value left for the user is read through `reader` (the main program,
/// so macOS asks the user) and moved like the migration moves it. Each one
/// stands on its own; an owner is done once all of its values are.
pub fn importAtLaunch(
    context: startup.BeforeCredentials,
    services: root.Services,
    store: credentials.Store,
    reader: credentials.LegacyReader,
) !void {
    var arena = std.heap.ArenaAllocator.init(context.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try std.Io.Dir.cwd().openDir(context.io, context.data_dir, .{ .follow_symlinks = false });
    defer dir.close(context.io);
    var record = (try record_api.read(a, context.io, context.files, dir)) orelse return;
    if (!record.import_requested) return;
    // Asked once: a value the user declines is not asked for again until
    // the user asks again.
    record.import_requested = false;
    try record_api.write(context.allocator, context.io, context.files, dir, record, null);
    inline for (.{ .models, .mcp }) |owner| {
        const state = &@field(record, @tagName(owner));
        if (state.* == .user_action) {
            const owner_services: credentials.Services = @field(services, @tagName(owner));
            const step: log.IdentityMigrationStep = owner;
            if (importAccounts(a, context, owner)) |accounts| {
                var moved: usize = 0;
                var left: usize = 0;
                for (accounts) |account| {
                    // What already moved is not read again: reading an old
                    // entry here asks the user.
                    var buffer: [native_sdk.platform.max_credential_secret_bytes]u8 = undefined;
                    defer std.crypto.secureZero(u8, &buffer);
                    if (try store.get_fn(store.context, .{ .service = owner_services.new, .account = account }, &buffer) != null) continue;
                    const report = try credentials.move(&.{.{ .move = account }}, owner_services, store, reader, .delete_or_overwrite, null);
                    moved += report.moved;
                    if (report.result != .done) left += 1;
                }
                if (left == 0) state.* = .done;
                log.identityMigration(context.sink, step, if (left == 0) .done else .user_action, moved, 0, null);
            } else |err| log.identityMigration(context.sink, step, .user_action, 0, 0, err);
        }
    }
    try record_api.write(context.allocator, context.io, context.files, dir, record, null);
}

/// The accounts an owner can have imported, read-only through its own code:
/// every key Models refers to, and MCP's secrets apart from OAuth grants.
fn importAccounts(a: std.mem.Allocator, context: startup.BeforeCredentials, comptime owner: @TypeOf(.enum_literal)) ![]const []const u8 {
    switch (owner) {
        .models => {
            var dir = (try openOptional(context.io, context.models_dir)) orelse return &.{};
            defer dir.close(context.io);
            const accounts = (try models_providers.readCredentialAccounts(a, context.io, dir)) orelse return &.{};
            return accounts.live;
        },
        .mcp => {
            var dir = (try openOptional(context.io, context.mcp_dir)) orelse return &.{};
            defer dir.close(context.io);
            const locators = (try mcp_configuration.readCredentialLocators(a, context.io, dir, mcp_startup.configuration_limits)) orelse return &.{};
            const grants = (try mcp_configuration.readOAuthGrantLocators(a, context.io, dir, mcp_startup.configuration_limits)) orelse &.{};
            return apartFrom(a, locators, grants);
        },
        else => @compileError("not an importing owner"),
    }
}

/// `locators` without those in `grants`, in their order.
fn apartFrom(a: std.mem.Allocator, locators: []const []const u8, grants: []const []const u8) ![]const []const u8 {
    var accounts: std.ArrayList([]const u8) = .empty;
    for (locators) |locator| {
        for (grants) |grant| {
            if (std.mem.eql(u8, grant, locator)) break;
        } else try accounts.append(a, locator);
    }
    return accounts.items;
}

fn openOptional(io: std.Io, path: []const u8) !?std.Io.Dir {
    return std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

test "identity migration imports MCP's secrets apart from its OAuth grants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const accounts = try apartFrom(arena.allocator(), &.{ "v1/header", "v1/access", "v1/client", "v1/refresh" }, &.{ "v1/access", "v1/refresh" });
    try std.testing.expectEqual(@as(usize, 2), accounts.len);
    try std.testing.expectEqualStrings("v1/header", accounts[0]);
    try std.testing.expectEqualStrings("v1/client", accounts[1]);
}
