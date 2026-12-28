//! One bounded Host-side aggregation window, shared by all Renderer documents.
const std = @import("std");
const log = @import("metawork_log_contract");

pub const Kind = enum { @"error", unhandledrejection, render, module };
pub const Name = enum {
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
    TaskDetailContractError,
    AppScopeSupersededError,

    pub const Source = enum { standard, owned_private, owned_public };

    pub fn source(self: Name) Source {
        return switch (self) {
            .Unknown, .Error, .SyntaxError, .TypeError, .RangeError, .ReferenceError, .URIError, .EvalError, .AggregateError, .AbortError, .DOMException => .standard,
            .RendererBridgeContractError => .owned_private,
            .AttachmentCleanupError, .BridgeCommandTimeoutError, .PreviewCapacityError, .PreviewImageSecurityError, .TaskDetailContractError, .AppScopeSupersededError => .owned_public,
        };
    }
};

pub const Report = struct {
    kind: Kind,
    name: Name,
    location: ?log.RendererLocation,
    messageBytes: u32,
    message: ?[]const u8,
    /// The Task whose content was refused.
    taskId: ?[]const u8,

    pub fn validate(value: Report) !void {
        if (value.message) |text| {
            if (value.name.source() != .owned_public or text.len > 512 or text.len > value.messageBytes or
                (text.len < value.messageBytes and (value.messageBytes <= 512 or text.len < 509)) or
                log.RendererText.init(text) == null) return error.InvalidBridgePayload;
        }
    }
};

const Entry = struct {
    kind: Kind,
    location: ?log.RendererLocation,
    task_id: ?u64,
    repeats: u32 = 0,
};

pub const Window = struct {
    entries: [20]Entry = undefined,
    len: usize = 0,
    overflow: u32 = 0,
    deadline_ns: u64 = 0,

    pub fn add(self: *Window, sink: log.Sink, value: Report, task_id: ?u64) void {
        for (self.entries[0..self.len]) |*entry| {
            if (value.kind == entry.kind and std.meta.eql(value.location, entry.location) and task_id == entry.task_id) {
                entry.repeats +|= 1;
                return;
            }
        }
        if (self.len == self.entries.len) {
            self.overflow +|= 1;
            return;
        }
        self.entries[self.len] = .{ .kind = value.kind, .location = value.location, .task_id = task_id };
        self.len += 1;
        const message: ?log.RendererText = if (value.message) |prefix| blk: {
            var text = log.RendererText.init(prefix).?;
            text.truncated = prefix.len < value.messageBytes;
            break :blk text;
        } else null;
        sink.record(.@"error", .@"renderer.error", .{
            .origin = log.Origin.internal,
            .task_id = task_id,
            .kind = value.kind,
            .name = value.name,
            .location = value.location,
            .message = message,
            .message_bytes = value.messageBytes,
            .repeat_count = 0,
            .overflow_count = 0,
        });
    }

    pub fn flush(self: *Window, sink: log.Sink) void {
        for (self.entries[0..self.len]) |entry| {
            if (entry.repeats != 0) sink.record(.@"error", .@"renderer.error", .{
                .origin = log.Origin.internal,
                .task_id = entry.task_id,
                .kind = entry.kind,
                .location = entry.location,
                .repeat_count = entry.repeats,
            });
        }
        if (self.overflow != 0) sink.record(.@"error", .@"renderer.error", .{
            .origin = log.Origin.internal,
            .overflow_count = self.overflow,
        });
        self.len = 0;
        self.overflow = 0;
    }
};
