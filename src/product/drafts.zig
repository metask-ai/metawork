//! Composer drafts: what the user typed and has not sent, for one Task, one
//! New task slot or one inbox handoff. Product Control owns them and keeps
//! them per history store under `<data>/drafts/<store>/`, apart from the
//! history itself (docs/product-architecture.md, 草稿). Attachments never
//! persist; a draft that had them says they must be chosen again.
//!
//! This module is the format, the limits and the store. Application runs the
//! store on its drafts I/O thread (src/app/drafts_coordinator.zig).

pub const format = @import("drafts/format.zig");
pub const store = @import("drafts/store.zig");
/// Transition: see the module comment. Only the drafts coordinator uses it.
pub const legacy_handoff_import = @import("drafts/legacy_handoff_import.zig");

pub const Slot = format.Slot;
pub const Value = format.Value;
pub const Store = store.Store;

test {
    @import("std").testing.refAllDecls(@This());
    _ = format;
    _ = store;
    _ = legacy_handoff_import;
}
