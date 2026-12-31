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
//! Remove together: this file; its calls in src/app.zig, with
//! `App.legacy_offer` and `App.new_data_root`; `Permission.Answer.unknown`
//! (src/app/exit_report.zig); `Marker.new_data_root` and
//! `Options.new_data_root` (src/app/fault.zig) and `Lease.created`
//! (src/app/instance_lease.zig); the metawork.settings.importLegacy command (src/bridge/commands.zig, app.zon,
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

/// What came of the old values in this launch: the Renderer offers them, if
/// it kept any, before it first asks for the settings.
pub const Offer = enum { awaited, made, not_recorded };

/// Whether "not decided" may be taken for the default already, on. Until the
/// Renderer has connected, a user of an earlier release who turned automatic
/// reports off looks just like one who never decided, and nothing may go out
/// for them. Two facts tell the others apart before that. Any decision the
/// Host holds was recorded after such an offer, or by the macOS identity
/// migration, whose users' old choice nothing can reach and whose default
/// therefore stands (`lost_settings`). And a data root no earlier release
/// used has nothing to offer.
pub fn settled(store: *const settings.Store, new_data_root: bool, offer: Offer) bool {
    return switch (offer) {
        .made => true,
        .not_recorded => false,
        .awaited => new_data_root or !std.meta.eql(store.values, settings.Values{}),
    };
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

test "legacy preferences import not offered yet leaves the default undecided for whoever may have kept some" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var engine: fs_engine.Engine = undefined;
    engine.init(testing.io);
    defer engine.deinit();
    const directory: config_file.testing.Directory = try .of(tmp.dir);
    var store = settings.openForTest(engine.files(0), directory.path(), null);
    // An earlier release's data root and a new one, both without settings.
    try testing.expect(!settled(&store, false, .awaited));
    try testing.expect(settled(&store, true, .awaited));
    try testing.expect(settled(&store, false, .made));
    try testing.expect(!settled(&store, true, .not_recorded));
    // Whatever the Host holds came after an offer.
    try store.commit(.{ .model_setup_introduced = true });
    try testing.expect(settled(&store, false, .awaited));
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
