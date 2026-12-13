//! G4 synthetic forwarders: the one file that turns the execution table's
//! handle back into Control.

pub const Control = struct { revision: u64 = 0 };
pub const Handle = struct { opaque_control: *anyopaque };

pub fn controlOf(h: Handle) *Control {
    return @ptrCast(@alignCast(h.opaque_control)); // allowed: this file is the conversion
}
