//! Transition T6, registered as 用户设置的一次性导入 in
//! docs/transition-compatibility.md: the one-time import of the three
//! settings that releases before the Host kept them stored in the
//! Renderer's localStorage (display language, automatic error reports,
//! model setup introduction handled).
//! Remove when: 90 days have passed since <V>, the release that switches
//! to the release identity, and at least two public releases have shipped
//! after it.
//! Upgrading from 0.3.x after removal: install the last release before the
//! removal and open it once first.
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
    return store.fillUndecided(legacy);
}

const testing = std.testing;
const fs_engine = @import("metawork_fs_engine");
const config_file = @import("config_file");

test "legacy preferences import fills only undecided settings" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var engine: fs_engine.Engine = undefined;
    engine.init(testing.io);
    defer engine.deinit();
    const directory: config_file.testing.Directory = try .of(tmp.dir);
    var store = settings.openForTest(engine.files(0), directory.path(), null);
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
    // Something is in the file's place that no store can read.
    try tmp.dir.createDir(testing.io, config_file.Config.settings.fileName(), .default_dir);
    var engine: fs_engine.Engine = undefined;
    engine.init(testing.io);
    defer engine.deinit();
    const directory: config_file.testing.Directory = try .of(tmp.dir);
    var store = settings.openForTest(engine.files(0), directory.path(), null);
    try testing.expectError(error.Unavailable, import(&store, .{ .automatic_error_reports = false }));
}
