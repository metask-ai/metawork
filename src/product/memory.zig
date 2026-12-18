//! Cross-task memory: notes the model and the user keep across Tasks, in
//! `<data>/memory/` (docs/product-architecture.md, 记忆). Product Control
//! holds the store and is its only caller; the store is the only writer.
//!
//! This module is the format, the limits and the store. It reaches the disk
//! only through the Foundation fs port Application injects.

pub const format = @import("memory/format.zig");
pub const store = @import("memory/store.zig");

pub const Store = store.Store;
pub const Scope = store.Scope;
pub const CredentialCheck = store.CredentialCheck;

test {
    @import("std").testing.refAllDecls(@This());
    _ = format;
    _ = store;
}
