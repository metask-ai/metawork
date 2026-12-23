//! Transition T4, part of 正式版身份迁移 in docs/transition-compatibility.md:
//! the old macOS keychain entries the identity migration leaves for the
//! user. Reading an entry another program created makes macOS ask the user,
//! so the migration reads none at startup; it notes, by owner and by entry,
//! which old entries exist (`Record.waiting`), and the user imports them
//! when they agree to.
//!
//! The values the user typed in, Models' keys and the secrets entered into
//! MCP connections, can be imported. The user asks for it once (the Bridge
//! command `metawork.identity.legacyCredentials`), and at the next launch,
//! before any owner reads a credential, the main program reads each old
//! value through the store, which makes macOS ask the user once per entry;
//! the migration's own mover then writes, checks and retires it. Owners
//! therefore never see a credential change under them. What the user
//! declines stays waiting and can be asked for again. Account's refresh
//! token and MCP's OAuth authorizations are never imported: signing in and
//! authorizing again replace them without a keychain dialog.
//!
//! Every launch also settles the list without reading anything: an old
//! entry whose value the new service already holds, or that its owner no
//! longer refers to, is retired and leaves the list; one that is gone just
//! leaves it. Where a damaged file of the owner was set aside, not referring
//! to an entry says nothing. An owner is done once nothing of it waits.
//!
//! Only the release build on macOS can have anything waiting.
//! Remove when: 90 days have passed since <V>, the release that switches
//! to the release identity, and at least two public releases have shipped
//! after it.
//! Upgrading from 0.3.x after removal: install the last release before the
//! removal and open it once first.
//! Remove together: this file and credentials_macos.zig; their calls in
//! root.zig and the Bridge host in src/app.zig; the record's `waiting` and
//! import fields; the command `metawork.identity.legacyCredentials`
//! (src/bridge/commands.zig, app.zon, src/bridge/dispatcher.zig,
//! frontend/src/contracts/ and frontend/src/services/client.ts); the Renderer
//! feature frontend/src/features/legacy-import/ with its two uses in
//! frontend/src/app/App.tsx and its texts; the guard entries.
//! Left on users' machines after removal: the old entries still waiting,
//! under the retired services.
const std = @import("std");
const native_sdk = @import("native_sdk");
const log = @import("metawork_log_contract");
const account_store = @import("account_credential_store");
const config_file = @import("config_file");
const models_providers = @import("product_models_providers");
const mcp_configuration = @import("metawork_product_mcp").contract;
const startup = @import("../startup_migration.zig");
const mcp_startup = @import("../mcp_startup.zig");
const root = @import("root.zig");
const record_api = @import("record.zig");
const credentials = @import("credentials.zig");
const credentials_macos = @import("credentials_macos.zig");

const max_secret = native_sdk.platform.max_credential_secret_bytes;

pub const Action = enum {
    describe,
    /// Import at the next launch.
    request,
    /// Answer the notice without importing; the import stays available.
    dismiss,
};

pub const Description = struct {
    /// Old values that can be imported: waiting, still there, and with no
    /// value under the new service.
    items: u32 = 0,
    /// The one-time notice is still to be shown.
    notice: bool = false,
    /// The import is arranged for the next launch.
    requested: bool = false,
    /// Account's sign-in was left behind and not replaced yet.
    sign_in: bool = false,
};

/// Describes what waits, and records the user's answer to it. Reads no old
/// value: whether an old entry is there comes from `presence`.
pub fn run(context: startup.BeforeCredentials, services: root.Services, store: credentials.Store, presence: credentials.Presence, action: Action) !Description {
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
        const owner_services: credentials.Services = @field(services, @tagName(owner));
        for (try importable(a, context, owner, @field(record.waiting, @tagName(owner)))) |account| {
            if (try holds(store, owner_services.new, account)) continue;
            if (try presence.present_fn(presence.context, .{ .service = owner_services.old, .account = account }))
                description.items += 1;
        }
    }
    description.sign_in = record.waiting.account.len != 0 and !try holds(store, services.account.new, account_store.refresh_token_account);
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

/// `run` against the platform credential store. Main thread only.
pub fn runNative(context: startup.BeforeCredentials, action: Action) !Description {
    var native: credentials.NativeStore = .{ .runtime = context.runtime };
    var presence: credentials_macos.Presence = .{};
    return run(context, root.release_services, native.store(), presence.presence(), action);
}

/// Every launch, before any owner reads a credential: retires the waiting
/// old entries that no longer wait (the new service holds a value, or the
/// owner no longer refers to them), drops those that are gone, and marks an
/// owner done once nothing of it waits. Reads no old value.
pub fn settle(context: startup.BeforeCredentials, services: root.Services, store: credentials.Store, presence: credentials.Presence) !void {
    var arena = std.heap.ArenaAllocator.init(context.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try std.Io.Dir.cwd().openDir(context.io, context.data_dir, .{ .follow_symlinks = false });
    defer dir.close(context.io);
    var record = (try record_api.read(a, context.io, context.files, dir)) orelse return;
    var changed = false;
    inline for (.{ .account, .models, .mcp }) |owner| {
        const state = &@field(record, @tagName(owner));
        const waiting = &@field(record.waiting, @tagName(owner));
        if (state.* == .user_action) {
            const owner_services: credentials.Services = @field(services, @tagName(owner));
            const step: log.IdentityMigrationStep = owner;
            if (referred(a, context, owner)) |current| {
                // Account's halves stand or go together, by the token.
                const signed_in = owner == .account and try holds(store, owner_services.new, account_store.refresh_token_account);
                var kept: std.ArrayList([]const u8) = .empty;
                for (waiting.*) |account| {
                    const old: credentials.Key = .{ .service = owner_services.old, .account = account };
                    if (!try presence.present_fn(presence.context, old)) continue;
                    const replaced = if (owner == .account) signed_in else try holds(store, owner_services.new, account);
                    // An owner whose list is missing or incomplete keeps the
                    // old entries: a file set aside is recovery evidence, and
                    // so are they.
                    const dropped = if (current) |referred_now| !contains(referred_now, account) else false;
                    if (replaced or dropped) {
                        if (try retire(owner_services, store, presence, account)) continue;
                    }
                    try kept.append(a, account);
                }
                if (kept.items.len != waiting.len) {
                    changed = true;
                    waiting.* = kept.items;
                    if (kept.items.len == 0) {
                        state.* = .done;
                        log.identityMigration(context.sink, step, .done, 0, 0, null);
                    }
                }
            } else |err| log.identityMigration(context.sink, step, .user_action, 0, 0, err);
        }
    }
    if (changed) try record_api.write(context.allocator, context.io, context.files, dir, record, null);
}

/// At the launch after the user asked: each importable entry still waiting
/// is read through `reader` (the store, so macOS asks the user) and moved
/// like the migration moves it. Each one stands on its own. An entry whose
/// value the new service already holds is retired unread; one that is gone
/// leaves the list.
pub fn importAtLaunch(
    context: startup.BeforeCredentials,
    services: root.Services,
    store: credentials.Store,
    reader: credentials.LegacyReader,
    presence: credentials.Presence,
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
        const waiting = &@field(record.waiting, @tagName(owner));
        if (state.* == .user_action) {
            const owner_services: credentials.Services = @field(services, @tagName(owner));
            const step: log.IdentityMigrationStep = owner;
            if (importable(a, context, owner, waiting.*)) |accounts| {
                var moved: usize = 0;
                // Why the store refused the first entry it refused.
                var store_failure: ?credentials.StoreError = null;
                var kept: std.ArrayList([]const u8) = .empty;
                for (waiting.*) |account| {
                    const finished = if (!contains(accounts, account)) false else finished: {
                        const old: credentials.Key = .{ .service = owner_services.old, .account = account };
                        // Never asks for what is not there.
                        if (!try presence.present_fn(presence.context, old)) break :finished true;
                        // Nor for what already moved: that only goes.
                        if (try holds(store, owner_services.new, account))
                            break :finished try retire(owner_services, store, presence, account);
                        const report = try credentials.move(&.{.{ .move = account }}, owner_services, store, reader, .delete_or_overwrite, presence, null);
                        moved += report.moved;
                        if (store_failure == null) store_failure = report.store_failure;
                        break :finished report.result == .done;
                    };
                    if (!finished) try kept.append(a, account);
                }
                waiting.* = kept.items;
                if (kept.items.len == 0) state.* = .done;
                log.identityMigration(context.sink, step, if (kept.items.len == 0) .done else .user_action, moved, 0, store_failure);
            } else |err| log.identityMigration(context.sink, step, .user_action, 0, 0, err);
        }
    }
    try record_api.write(context.allocator, context.io, context.files, dir, record, null);
}

/// Retires one old entry without reading it; false when the store failed,
/// and the entry keeps waiting.
fn retire(services: credentials.Services, store: credentials.Store, presence: credentials.Presence, account: []const u8) !bool {
    return try credentials.discard(account, services, store, presence, null) == .done;
}

fn holds(store: credentials.Store, service: []const u8, account: []const u8) !bool {
    var buffer: [max_secret]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    return try store.get_fn(store.context, .{ .service = service, .account = account }, &buffer) != null;
}

fn contains(accounts: []const []const u8, account: []const u8) bool {
    for (accounts) |candidate| if (std.mem.eql(u8, candidate, account)) return true;
    return false;
}

/// The waiting entries an owner can have imported: every Models key, and of
/// MCP only the secrets entered into a connection.
fn importable(a: std.mem.Allocator, context: startup.BeforeCredentials, comptime owner: @TypeOf(.enum_literal), waiting: []const []const u8) ![]const []const u8 {
    switch (owner) {
        .models => return waiting,
        .mcp => {
            var dir = (try openOptional(context.io, context.mcp_dir)) orelse return &.{};
            defer dir.close(context.io);
            const entered = (try mcp_configuration.readEnteredSecretLocators(a, context.io, dir, mcp_startup.configuration_limits)) orelse return &.{};
            var accounts: std.ArrayList([]const u8) = .empty;
            for (waiting) |account| if (contains(entered, account)) try accounts.append(a, account);
            return accounts.items;
        },
        else => @compileError("not an importing owner"),
    }
}

/// What an owner refers to now, read-only through its own code; null when
/// that cannot be all: it has no file, or an earlier one was set aside and
/// what only that one referred to was never removed by the user.
fn referred(a: std.mem.Allocator, context: startup.BeforeCredentials, comptime owner: @TypeOf(.enum_literal)) !?[]const []const u8 {
    switch (owner) {
        .account => {
            const accounts = try a.alloc([]const u8, 2);
            accounts[0] = account_store.refresh_token_account;
            accounts[1] = account_store.refresh_in_flight_account;
            return accounts;
        },
        .models => {
            var dir = (try openOptional(context.io, context.models_dir)) orelse return null;
            defer dir.close(context.io);
            if (try config_file.hasCopy(context.io, dir, .custom_models)) return null;
            const accounts = (try models_providers.readCredentialAccounts(a, context.io, dir)) orelse return null;
            return accounts.live;
        },
        .mcp => {
            var dir = (try openOptional(context.io, context.mcp_dir)) orelse return null;
            defer dir.close(context.io);
            for ([_]config_file.Config{ .connectors, .connector_change }) |config|
                if (try config_file.hasCopy(context.io, dir, config)) return null;
            return try mcp_configuration.readCredentialLocators(a, context.io, dir, mcp_startup.configuration_limits);
        },
        else => @compileError("not a credential owner"),
    }
}

fn openOptional(io: std.Io, path: []const u8) !?std.Io.Dir {
    return std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}
