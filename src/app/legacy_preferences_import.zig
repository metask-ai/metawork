//! Transition T6, registered as 用户设置的一次性导入 in
//! docs/transition-compatibility.md: the one-time import of the three
//! settings that releases before the Host kept them stored in the
//! Renderer's localStorage (display language, automatic error reports,
//! model setup introduction handled).
//! Remove when: two public releases (<V+1>, <V+2>) have shipped after <V>,
//! the release that switches to the release identity.
//! Upgrading from 0.3.x after removal: install <V+2> and open it once first.
//! Remove together: this file; its call in src/app.zig; the
//! metawork.settings.importLegacy command (src/bridge/commands.zig, app.zon,
//! frontend/src/contracts/commands.ts, the dispatcher handler and
//! SettingsHost.import_legacy_fn); frontend/src/app/legacy-preferences-import.ts
//! and its call; their guard entries and tests; the entry in
//! docs/transition-compatibility.md.
//! Left on users' machines after removal: the three old localStorage keys in
//! a WebView profile that never ran an importing release.

const std = @import("std");
const settings = @import("settings.zig");

/// Fills only what the user has not decided in the Host: a decision the
/// Host holds is never replaced by an older one from the Renderer.
/// Unavailable when nothing can be recorded, so the Renderer keeps the old
/// values and offers them again on the next launch.
pub fn import(store: *settings.Store, legacy: settings.Values) settings.CommitError!void {
    if (!store.view().available) return error.Unavailable;
    var candidate = store.values;
    var changed = false;
    if (candidate.display_language == null) if (legacy.display_language) |value| {
        candidate.display_language = value;
        changed = true;
    };
    if (candidate.automatic_error_reports == null) if (legacy.automatic_error_reports) |value| {
        candidate.automatic_error_reports = value;
        changed = true;
    };
    if (candidate.model_setup_introduced == null) if (legacy.model_setup_introduced) |value| {
        candidate.model_setup_introduced = value;
        changed = true;
    };
    if (changed) try store.commit(candidate);
}

const testing = std.testing;
const fs_engine = @import("metawork_fs_engine");

test "legacy preferences import fills only undecided settings" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var engine: fs_engine.Engine = undefined;
    engine.init(testing.io);
    defer engine.deinit();
    var store = settings.Store.open(testing.allocator, testing.io, engine.files(0), tmp.dir, null);
    defer store.deinit();
    try store.commit(.{ .display_language = .@"en-US" });
    try import(&store, .{ .display_language = .@"zh-CN", .automatic_error_reports = false, .model_setup_introduced = true });
    try testing.expectEqual(settings.Language.@"en-US", store.values.display_language.?);
    try testing.expectEqual(false, store.values.automatic_error_reports.?);
    try testing.expectEqual(true, store.values.model_setup_introduced.?);
    // A second import changes nothing the user has decided since.
    try store.commit(.{ .display_language = .@"en-US", .automatic_error_reports = true, .model_setup_introduced = true });
    try import(&store, .{ .automatic_error_reports = false });
    try testing.expect(store.automaticReportsAllowed());
}

test "legacy preferences import is refused while nothing can be recorded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = settings.directory_name, .data = "" });
    var engine: fs_engine.Engine = undefined;
    engine.init(testing.io);
    defer engine.deinit();
    var store = settings.Store.open(testing.allocator, testing.io, engine.files(0), tmp.dir, null);
    defer store.deinit();
    try testing.expectError(error.Unavailable, import(&store, .{ .automatic_error_reports = false }));
}
