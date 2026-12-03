//! One bounded Host-side aggregation window, shared by all Renderer documents.
const std = @import("std");
const log = @import("metawork_log_contract");

const Kind = enum { @"error", unhandledrejection, render, module };
const Name = enum {
    Unknown,
    Error,
    SyntaxError,
    TypeError,
    RangeError,
    ReferenceError,
    URIError,
    EvalError,
    AggregateError,
    AbortError,
    DOMException,
    AttachmentCleanupError,
    BridgeCommandTimeoutError,
    PreviewCapacityError,
    PreviewImageSecurityError,
    RendererBridgeContractError,
    WorkbenchScopeSupersededError,

    fn publicMessage(self: Name) bool {
        return switch (self) {
            .AttachmentCleanupError, .BridgeCommandTimeoutError, .PreviewCapacityError, .PreviewImageSecurityError, .WorkbenchScopeSupersededError => true,
            else => false,
        };
    }
};

pub const Report = struct {
    kind: Kind,
    name: Name,
    location: ?log.RendererLocation,
    messageBytes: u32,
    message: ?[]const u8,

    pub fn validate(value: Report) !void {
        if (value.message) |text| {
            if (!value.name.publicMessage() or text.len > 512 or text.len > value.messageBytes or
                (text.len < value.messageBytes and (value.messageBytes <= 512 or text.len < 509)) or
                log.RendererText.init(text) == null) return error.InvalidBridgePayload;
        }
    }
};

const Entry = struct {
    kind: Kind,
    name: Name,
    location: ?log.RendererLocation,
    message_bytes: u32,
    prefix: [512]u8 = undefined,
    prefix_len: ?usize = null,
    repeats: u32 = 0,

    fn record(self: *const Entry, sink: log.Sink, overflow: u32) void {
        const message: ?log.RendererText = if (self.prefix_len) |len| blk: {
            var text = log.RendererText.init(self.prefix[0..len]).?;
            text.truncated = len < self.message_bytes;
            break :blk text;
        } else null;
        sink.record(.@"error", .@"renderer.error", .{
            .origin = log.Origin.internal,
            .kind = self.kind,
            .name = self.name,
            .location = self.location,
            .message = message,
            .message_bytes = self.message_bytes,
            .repeat_count = self.repeats,
            .overflow_count = overflow,
        });
    }
};

pub const Window = struct {
    entries: [20]Entry = undefined,
    len: usize = 0,
    overflow: u32 = 0,
    deadline_ns: u64 = 0,

    pub fn add(self: *Window, value: Report) void {
        for (self.entries[0..self.len]) |*entry| {
            if (value.kind == entry.kind and std.meta.eql(value.location, entry.location)) {
                entry.repeats +|= 1;
                return;
            }
        }
        if (self.len == self.entries.len) {
            self.overflow +|= 1;
            return;
        }
        const entry = &self.entries[self.len];
        entry.* = .{ .kind = value.kind, .name = value.name, .location = value.location, .message_bytes = value.messageBytes };
        if (value.message) |text| {
            @memcpy(entry.prefix[0..text.len], text);
            entry.prefix_len = text.len;
        }
        self.len += 1;
    }

    pub fn flush(self: *Window, sink: log.Sink) void {
        for (self.entries[0..self.len], 0..) |*entry, i| entry.record(sink, if (i == 0) self.overflow else 0);
        self.len = 0;
        self.overflow = 0;
    }
};
