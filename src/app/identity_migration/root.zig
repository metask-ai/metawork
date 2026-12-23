//! Transition T3, registered as 正式版身份迁移 in
//! docs/transition-compatibility.md: a release build's one-time move of a
//! 0.3.x installation's data and credentials from the identity those
//! releases ran as (legacy.zig) to the release identity. Only the release
//! build runs it, from the one row of `startup_migrations` in src/app.zig:
//! development and automation builds have identities of their own.
//! Remove when: 90 days have passed since <V>, the release that switches
//! to the release identity, and at least two public releases have shipped
//! after it.
//! Upgrading from 0.3.x after removal: install the last release before the
//! removal and open it once first.
//! Remove together: this directory; its row in `startup_migrations`
//! (src/app.zig) and the `identity_migration` Files client
//! (src/app/fs_clients.zig, never reused); its guard entries in
//! scripts/architecture-boundaries.test.mjs; the test-identity-migration
//! step's migration tests; the combined test with the storage layout
//! migration; the entry in docs/transition-compatibility.md. Keep the
//! history's data_root_relocations and what reads it, and the owners'
//! read-only credential listings if anything else uses them.
//! Left on users' machines after removal: `<data>/.metawork-identity.json`,
//! a few hundred bytes nothing reads.
//!
//! Each launch, until the record says it is complete:
//!
//! 1. Before anything creates the data root or takes its lease (macOS
//!    only): `Application Support/MetaWork Dev` becomes
//!    `Application Support/MetaWork/Data` by one rename, under the old
//!    root's lease, with the record written into it first (data_root.zig).
//!    While another process holds the old root the launch stops, asking to
//!    quit the older MetaWork, and creates nothing at the new location.
//! 2. Holding the data root's lease, before any store opens: the record is
//!    read or started. A root that moved without a settings directory, so
//!    that no release keeping the user settings in the Host ever ran on it,
//!    gets the ones whose choice is lost (`fillLostSettings`). A root that
//!    moved and whose history has not followed yet becomes a relocation
//!    request for Task history.
//! 3. Task history loads and, in the same commit, moves the paths it
//!    recorded and records the move (Product Control); the record notes it.
//! 4. Once the credential store answers, before any owner reads a
//!    credential: on Windows each owner's credentials move from the old
//!    services to the release ones (credentials.zig). On macOS reading an
//!    old keychain entry asks the user, so none is read: the old entries
//!    that exist are left for the user, by owner and by entry, and the user
//!    imports them when they agree to (legacy_import.zig).
//!
//! Every step either finishes or leaves its work for the next launch, and
//! each one can tell from the disk and the credential store what is left;
//! the record keeps the old root's path, which nothing else remembers. On
//! macOS that path also follows from the layout, so a record that cannot be
//! read after the move does not leave history behind.
//!
//! When both roots exist, the new one is the data root and the old one is
//! left whole and never read. Account's credentials still move: its two
//! account names do not come from any file in a data root, and the user
//! stays signed in. Models' and MCP's credentials are listed from the new
//! root's files, so what only the old root's files refer to stays under the
//! old services, with the data that refers to it.
//!
//! The storage layout migration (storage PR F, not merged yet) joins
//! `startup_migrations` under this contract: the data root moves first, then
//! the layout migrates inside the current root, then history follows the
//! moved root and the credentials move. This module decides only where the
//! data root is and never reads the layout; steps 3 and 4 read through the
//! owners' current code, so they find the files wherever the layout put
//! them; neither migration reads or writes the other's progress. Whichever
//! of the two merges later brings the combined test: a 0.3.7 data root
//! through both, with a crash injected between every two steps.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");
const app_identity = @import("metawork_app_identity");
const account_store = @import("account_credential_store");
const models_providers = @import("product_models_providers");
const mcp_configuration = @import("metawork_product_mcp").contract;
const product_control = @import("metawork_product_control");
const startup = @import("../startup_migration.zig");
const app_paths = @import("../paths.zig");
const app_settings = @import("../settings.zig");
const data_directories = @import("../data_directories.zig");
const mcp_startup = @import("../mcp_startup.zig");
const legacy = @import("legacy.zig");
const record_api = @import("record.zig");
const data_root = @import("data_root.zig");
const credentials = @import("credentials.zig");
const credentials_macos = @import("credentials_macos.zig");
const legacy_import = @import("legacy_import.zig");
const faults_api = @import("faults.zig");

pub const migration: startup.Migration = .{
    .fs_client = .identity_migration,
    .before_data_root = beforeDataRoot,
    .after_lease = afterLease,
    .after_history = afterHistory,
    .before_credentials = beforeCredentials,
};

/// The old and new service of each owner's credentials.
pub const Services = struct {
    account: credentials.Services,
    models: credentials.Services,
    mcp: credentials.Services,
};

pub const release_services: Services = .{
    .account = .{ .old = legacy.account_credential_service, .new = app_identity.accountCredentialServiceFor(.release) },
    .models = .{ .old = legacy.models_credential_service, .new = app_identity.customProviderCredentialServiceFor(.release) },
    .mcp = .{ .old = legacy.mcp_credential_service, .new = app_identity.mcpCredentialServiceFor(.release) },
};

pub fn macosLayout(parent: []const u8) data_root.Layout {
    return .{
        .parent = parent,
        .legacy_name = legacy.macos_data_directory_name,
        .release_name = app_identity.release_data_directory_name,
        .release_subdirectory = app_identity.dataRootSubdirectoryFor(.release, .macos).?,
    };
}

fn beforeDataRoot(context: startup.BeforeDataRoot) startup.Decision {
    if (builtin.os.tag != .macos) return .proceed;
    return beforeDataRootMacos(context);
}

fn beforeDataRootMacos(context: startup.BeforeDataRoot) startup.Decision {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    // Resolved as the data root is; if this fails, so does the data root,
    // with the error startup always gave.
    const release_directory = app_paths.resolveDataDirectory(context.env_map, app_identity.release_data_directory_name, &buffer) catch return .proceed;
    const parent = std.fs.path.dirname(release_directory) orelse return .proceed;
    const report = data_root.prepare(context.allocator, context.io, context.files, macosLayout(parent), .{});
    data_root_report = report;
    return decide(report);
}

/// What the data root step did, kept until the log is installed.
var data_root_report: ?data_root.Report = null;

pub fn decide(report: data_root.Report) startup.Decision {
    return switch (report.outcome) {
        .deferred => |deferral| .{ .stop = .{
            .failure = switch (deferral.reason) {
                .legacy_running => .older_version_running,
                .failed => .data_move_failed,
            },
            .detail = deferral.detail,
        } },
        else => .proceed,
    };
}

pub fn logDataRoot(sink: ?log.Sink, report: data_root.Report) void {
    const outcome: ?log.IdentityMigrationOutcome = switch (report.outcome) {
        .moved => .moved,
        .moved_by_another => .moved_by_another,
        .ready_beside_legacy => .beside_legacy,
        .fresh, .ready => null,
        // A stopped launch never gets here; its launch line says why.
        .deferred => null,
    };
    if (outcome) |value| log.identityMigration(sink, .data_root, value, 0, 0, null);
    if (report.unexamined) |err| log.identityMigration(sink, .data_root, .skipped, 0, 0, err);
}

/// The old root of a pending relocation, kept until history has loaded.
var relocation_old_root: [std.fs.max_path_bytes]u8 = undefined;

fn afterLease(context: startup.AfterLease) ?product_control.HistoryRelocation {
    if (data_root_report) |report| logDataRoot(context.sink, report);
    data_root_report = null;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const legacy_root = if (builtin.os.tag == .macos) legacyRootOf(&buffer, context.data_dir) else null;
    return afterLeaseSteps(context, legacy_root, null) catch |err| {
        log.identityMigration(context.sink, .record, .retry, 0, 0, err);
        return null;
    };
}

/// Where a macOS data root at `<parent>/MetaWork/Data` was before it moved:
/// `<parent>/MetaWork Dev`. Null for any other data root.
pub fn legacyRootOf(buffer: []u8, data_dir: []const u8) ?[]const u8 {
    const layout = macosLayout("");
    if (!std.mem.eql(u8, std.fs.path.basename(data_dir), layout.release_subdirectory)) return null;
    const release_directory = std.fs.path.dirname(data_dir) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(release_directory), layout.release_name)) return null;
    const parent = std.fs.path.dirname(release_directory) orelse return null;
    return std.fmt.bufPrint(buffer, "{s}" ++ std.fs.path.sep_str ++ "{s}", .{ parent, layout.legacy_name }) catch null;
}

/// `legacy_root` is where a moved data root came from, when the platform's
/// layout tells it (macOS); it stands in for a record that cannot be read
/// after the move, so history still follows.
pub fn afterLeaseSteps(context: startup.AfterLease, legacy_root: ?[]const u8, faults: ?*faults_api.Faults) !?product_control.HistoryRelocation {
    var arena = std.heap.ArenaAllocator.init(context.allocator);
    defer arena.deinit();
    var dir = try openRoot(context.io, context.data_dir);
    defer dir.close(context.io);
    record_api.sweep(context.io, context.files, dir);
    var unreadable = false;
    const existing = record_api.read(arena.allocator(), context.io, context.files, dir) catch |err| switch (err) {
        error.Unreadable => blk: {
            try record_api.setAside(context.io, context.files, dir, faults);
            log.identityMigration(context.sink, .record, .set_aside, 0, 0, null);
            unreadable = true;
            break :blk null;
        },
        else => return err,
    };
    const record = existing orelse blk: {
        var started: record_api.Record = .{};
        // A record lost after the move would leave history behind. A missing
        // record is a launch that never moved the root, and starts plain.
        if (unreadable) if (legacy_root) |root| {
            started.old_root = root;
            started.paths = .pending;
            // Whether the old root had a settings directory went with the
            // record; the settings file is what is left to go by.
            if (!try settingsFileExists(context.io, dir)) started.settings = .pending;
        };
        try record_api.write(context.allocator, context.io, context.files, dir, started, faults);
        break :blk started;
    };
    if (record.completed) return null;
    if (record.settings == .pending) {
        var filled = record;
        if (fillLostSettings(context, dir, &filled, faults)) {
            log.identityMigration(context.sink, .settings, .done, 0, 0, null);
        } else |err| switch (err) {
            error.InjectedCrash => return err,
            // The rest of this launch's migration does not wait for it.
            else => log.identityMigration(context.sink, .settings, .retry, 0, 0, err),
        }
    }
    if (record.paths != .pending) return null;
    const old_root = record.old_root.?;
    if (old_root.len > relocation_old_root.len) return error.NameTooLong;
    @memcpy(relocation_old_root[0..old_root.len], old_root);
    return .{ .old_root = relocation_old_root[0..old_root.len], .new_root = context.data_dir };
}

/// What a moved root's user settings become when no release that keeps
/// them in the Host ever ran on it (record.zig, `Settings`). The model setup
/// introduction opened on its own at a first launch of those releases, so
/// someone with a data root has handled it. Automatic error reports stay
/// undecided, so they take their default, on; the display language follows
/// the system.
pub const lost_settings: app_settings.Values = .{
    .model_setup_introduced = true,
};

/// Fills in what the user has not decided, through the settings owner,
/// before its store opens for this launch; then notes it in the record. A
/// decision the user makes in between is never replaced.
fn fillLostSettings(context: startup.AfterLease, dir: std.Io.Dir, record: *record_api.Record, faults: ?*faults_api.Faults) !void {
    {
        const directory = try data_directories.path(context.allocator, context.data_dir, .settings);
        defer context.allocator.free(directory);
        var store = app_settings.Store.open(context.allocator, context.io, context.files, directory, context.sink);
        defer store.deinit();
        try faults_api.step(faults);
        try store.fillUndecided(lost_settings);
    }
    record.settings = .done;
    record.settle();
    try record_api.write(context.allocator, context.io, context.files, dir, record.*, faults);
}

fn settingsFileExists(io: std.Io, dir: std.Io.Dir) !bool {
    _ = dir.statFile(io, app_settings.directory_name ++ std.fs.path.sep_str ++ app_settings.file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn afterHistory(context: startup.AfterHistory) void {
    afterHistorySteps(context, null) catch |err| log.identityMigration(context.sink, .paths, .retry, 0, 0, err);
}

pub fn afterHistorySteps(context: startup.AfterHistory, faults: ?*faults_api.Faults) !void {
    var arena = std.heap.ArenaAllocator.init(context.allocator);
    defer arena.deinit();
    var dir = try openRoot(context.io, context.data_dir);
    defer dir.close(context.io);
    var record = (try record_api.read(arena.allocator(), context.io, context.files, dir)) orelse return;
    if (record.completed or record.paths != .pending) return;
    switch (context.relocation) {
        .failed => log.identityMigration(context.sink, .paths, .retry, 0, 0, null),
        .relocated => {
            record.paths = .done;
            record.settle();
            try record_api.write(context.allocator, context.io, context.files, dir, record, faults);
            log.identityMigration(context.sink, .paths, .done, 0, 0, null);
        },
    }
}

fn beforeCredentials(context: startup.BeforeCredentials) void {
    var native: credentials.NativeStore = .{ .runtime = context.runtime };
    if (builtin.os.tag == .macos) return beforeCredentialsMacos(context, &native);
    beforeCredentialsSteps(context, release_services, native.store(), .{ .move = .{ .reader = native.reader(), .retire = .delete } }, null) catch |err|
        log.identityMigration(context.sink, .record, .retry, 0, 0, err);
}

/// No old value is read without the user: the old entries are noted and
/// left; each launch then retires what no longer waits, and imports what
/// the user asked for, reading through the store, which asks once per entry.
fn beforeCredentialsMacos(context: startup.BeforeCredentials, native: *credentials.NativeStore) void {
    var presence: credentials_macos.Presence = .{};
    beforeCredentialsSteps(context, release_services, native.store(), .{ .leave = presence.presence() }, null) catch |err|
        log.identityMigration(context.sink, .record, .retry, 0, 0, err);
    legacy_import.settle(context, release_services, native.store(), presence.presence()) catch |err|
        log.identityMigration(context.sink, .record, .retry, 0, 0, err);
    legacy_import.importAtLaunch(context, release_services, native.store(), native.reader(), presence.presence()) catch |err|
        log.identityMigration(context.sink, .record, .retry, 0, 0, err);
}

/// How old credentials are treated.
pub const How = union(enum) {
    /// Windows: the store answers for every service of the user.
    move: struct { reader: credentials.LegacyReader, retire: credentials.Retire },
    /// macOS: nothing old is read; what exists waits for the user.
    leave: credentials.Presence,
};

pub fn beforeCredentialsSteps(
    context: startup.BeforeCredentials,
    services: Services,
    store: credentials.Store,
    how: How,
    faults: ?*faults_api.Faults,
) !void {
    var arena = std.heap.ArenaAllocator.init(context.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try openRoot(context.io, context.data_dir);
    defer dir.close(context.io);
    var record = (try record_api.read(a, context.io, context.files, dir)) orelse return;
    if (record.completed) return;
    inline for (.{ .account, .models, .mcp }) |owner| {
        const state = &@field(record, @tagName(owner));
        if (state.* == .pending) {
            const owner_services: credentials.Services = @field(services, @tagName(owner));
            const step: log.IdentityMigrationStep = owner;
            if (ownerOps(a, context, owner)) |ops| {
                switch (how) {
                    .move => |moving| {
                        const report = try credentials.move(ops, owner_services, store, moving.reader, moving.retire, null, faults);
                        state.* = if (report.result == .done) .done else .pending;
                        log.identityMigration(context.sink, step, if (report.result == .done) .done else .retry, report.moved, report.conflicts, report.store_failure);
                    },
                    .leave => |presence| {
                        const left = try credentials.leave(a, ops, owner_services, store, presence, faults);
                        if (left.result == .done) {
                            @field(record.waiting, @tagName(owner)) = left.waiting;
                            state.* = if (left.waiting.len == 0) .done else .user_action;
                        }
                        log.identityMigration(context.sink, step, if (left.result == .retry) .retry else if (left.waiting.len == 0) .done else .user_action, 0, 0, left.store_failure);
                    },
                }
                if (state.* != .pending) try record_api.write(context.allocator, context.io, context.files, dir, record, faults);
            } else |err| {
                // The owner's own recovery rules take the file from here.
                log.identityMigration(context.sink, step, .retry, 0, 0, err);
            }
        }
    }
    const was_completed = record.completed;
    record.settle();
    if (record.completed and !was_completed) try record_api.write(context.allocator, context.io, context.files, dir, record, faults);
}

/// What each owner lists, read-only, through its own code.
fn ownerOps(a: std.mem.Allocator, context: startup.BeforeCredentials, comptime owner: @TypeOf(.enum_literal)) ![]const credentials.Op {
    switch (owner) {
        .account => {
            const ops = try a.create([1]credentials.Op);
            ops.* = credentials.accountOps(account_store.refresh_token_account, account_store.refresh_in_flight_account);
            return ops;
        },
        .models => {
            var dir = (try openOptional(context.io, context.models_dir)) orelse return &.{};
            defer dir.close(context.io);
            const accounts = (try models_providers.readCredentialAccounts(a, context.io, dir)) orelse return &.{};
            return credentials.moveOps(a, accounts.live, accounts.pending_deletion);
        },
        .mcp => {
            var dir = (try openOptional(context.io, context.mcp_dir)) orelse return &.{};
            defer dir.close(context.io);
            const locators = (try mcp_configuration.readCredentialLocators(a, context.io, dir, mcp_startup.configuration_limits)) orelse return &.{};
            return credentials.moveOps(a, locators, &.{});
        },
        else => @compileError("not a credential owner"),
    }
}

fn openRoot(io: std.Io, path: []const u8) !std.Io.Dir {
    return std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
}

fn openOptional(io: std.Io, path: []const u8) !?std.Io.Dir {
    return std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

test {
    _ = record_api;
    _ = credentials_macos;
    _ = legacy_import;
    _ = @import("tests.zig");
    // Startup reaches these only on macOS; every target compiles them.
    _ = &beforeDataRootMacos;
    _ = &beforeCredentialsMacos;
}
