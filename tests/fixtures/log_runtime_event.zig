const log = @import("metawork_log_contract");

export fn runtimeEvent(sink: *const log.Sink, started: bool) void {
    const event: log.Event = if (started) .@"app.started" else .@"app.exited";
    sink.record(.info, event, .{});
}
