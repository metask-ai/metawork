const log = @import("metawork_log_contract");

export fn runtimeString(pointer: [*]const u8, len: usize) usize {
    return log.Fields.init(.{ .message = pointer[0..len] }).len;
}
