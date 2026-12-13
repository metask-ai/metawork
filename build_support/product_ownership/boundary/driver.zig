//! G4 synthetic execution table: it passes the handle on and never reads it.
//! A `G4 violation` comment marks a line scripts/product-ownership.test.mjs
//! expects the handle guard to report; no other line may be reported.

const forwarders = @import("handle.zig");

fn execute(h: forwarders.Handle) u64 {
    return forwarders.controlOf(h).revision; // allowed: through the forwarder
}

fn sneak(h: forwarders.Handle) *forwarders.Control {
    return @ptrCast(@alignCast(h.opaque_control)); // G4 violation: the handle read outside its file
}

fn sneakByName(h: forwarders.Handle) *anyopaque {
    return @field(h, "opaque_control"); // G4 violation: the same read through @field
}

fn passOn(h: forwarders.Handle) forwarders.Handle {
    const copy = h; // allowed: the handle, not what it holds
    return copy;
}

comptime {
    _ = .{ execute, sneak, sneakByName, passOn };
}
