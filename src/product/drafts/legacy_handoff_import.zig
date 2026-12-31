//! Transition, registered as 交接草稿的一次性导入 in
//! docs/transition-compatibility.md: the Host half of handing the inbox
//! handoff drafts that releases 0.3.0 up to the one before Host drafts kept
//! in the WebView's localStorage to the drafts store once.
//! Remove when: 90 days have passed since <V>, the release that switches
//! to the release identity, and at least two public releases have shipped
//! after it.
//! Upgrading from 0.3.x after removal: install the last release before the
//! removal and open it once first.
//! Remove together: this file, `legacy_handoff_import` in
//! src/product/drafts.zig, `importLegacy` in src/app/drafts_coordinator.zig,
//! the `metawork.drafts.importLegacy` command (src/bridge/commands.zig,
//! app.zon, src/bridge/dispatcher.zig, frontend/src/contracts/commands.ts,
//! frontend/src/services/client.ts), the Renderer half
//! (frontend/src/app/legacy-handoff-drafts-import.ts), their
//! guard entries and tests, and the entry in docs/transition-compatibility.md.
//! Left on users' machines after removal: the old localStorage keys in a
//! WebView profile that never ran an importing release.
//!
//! The Renderer reads the old keys and sends each handoff in the current
//! shape; this side only checks it and fills a handoff the store does not
//! have yet. One already there is kept as it is, so importing twice changes
//! nothing.

const std = @import("std");
const format = @import("format.zig");
const store_module = @import("store.zig");

pub const Item = struct {
    operation: format.OperationId,
    record: format.HandoffRecord,
    /// The handoff's New task slot, when the old release had written one.
    content: ?format.NewDraft,
};

pub const Outcome = enum { imported, present, invalid, unavailable, failed };

/// What `import` writes for one item, encoded ahead of the store call so
/// the store thread only writes.
pub const Prepared = struct {
    operation: format.OperationId,
    record: []const u8,
    content: ?[]const u8,
};

/// Checks one item and encodes its files; null when it is not valid.
pub fn prepare(allocator: std.mem.Allocator, item: Item) error{OutOfMemory}!?Prepared {
    format.validate(.{ .handoff = item.operation }, .{ .handoff = item.record }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidDraft => return null,
    };
    if (item.content) |content| format.validate(.{ .new = .{ .handoff = item.operation } }, .{ .new = content }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidDraft => return null,
    };
    const record = try format.encodeFile(allocator, .{ .handoff = item.record });
    errdefer allocator.free(record);
    const content = if (item.content) |value| try format.encodeFile(allocator, .{ .new = value }) else null;
    return .{ .operation = item.operation, .record = record, .content = content };
}

/// Fills one handoff the store does not have. The content goes first, so a
/// crash between the two leaves a slot without its record, which the next
/// prune removes, never a record whose draft was lost.
pub fn import(store: *store_module.Store, item: Prepared) Outcome {
    if (!store.available()) return .unavailable;
    if (store.contains(.{ .handoff = item.operation })) return .present;
    if (item.content) |bytes| switch (store.write(.{ .new = .{ .handoff = item.operation } }, bytes)) {
        .saved => {},
        .too_large => return .invalid,
        .quota_exceeded, .failed => return .failed,
        .unavailable => return .unavailable,
    };
    return switch (store.write(.{ .handoff = item.operation }, item.record)) {
        .saved => .imported,
        .too_large => .invalid,
        .quota_exceeded, .failed => .failed,
        .unavailable => .unavailable,
    };
}
