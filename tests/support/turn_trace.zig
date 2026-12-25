//! FOR ONE INVESTIGATION, NOT FOR MERGE. Where a turn is, when one that AgentCore
//! runs in a process of its own does not end: what each half was asked, what it
//! answered, and what it is still inside of. Every call through the ports is
//! kept in memory, and written only when somebody asks.
const std = @import("std");
const builtin = @import("builtin");

const io = if (builtin.is_test) std.testing.io else std.Io.Threaded.global_single_threaded.io();

pub fn nowMs() i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}

const Entry = struct { at_ms: i64, thread: std.Thread.Id, text: [72]u8, len: u8 };
pub const Open = struct { name: []const u8 = "", since_ms: i64 = 0, thread: std.Thread.Id = 0 };

var mutex: std.atomic.Mutex = .unlocked;
/// The last ones. A turn makes about a hundred.
var entries: [512]Entry = undefined;
var written: usize = 0;
var open: [64]Open = @splat(.{});
var last_left: usize = std.math.maxInt(usize);
/// Events AgentCore had ready, or something else worth a look: how often the
/// other side was woken for it, and when last.
var woken: std.atomic.Value(u32) = .init(0);
var woken_ms: std.atomic.Value(i64) = .init(0);

fn lock() void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

pub fn forget() void {
    lock();
    defer mutex.unlock();
    written = 0;
    last_left = std.math.maxInt(usize);
}

pub fn note(comptime format: []const u8, args: anytype) void {
    var entry: Entry = .{ .at_ms = nowMs(), .thread = std.Thread.getCurrentId(), .text = undefined, .len = 0 };
    const text: []const u8 = std.fmt.bufPrint(&entry.text, format, args) catch &entry.text;
    entry.len = @intCast(text.len);
    lock();
    defer mutex.unlock();
    entries[written % entries.len] = entry;
    written += 1;
}

pub fn enter(comptime name: []const u8) ?*Open {
    note("> " ++ name, .{});
    lock();
    defer mutex.unlock();
    for (&open) |*slot| if (slot.name.len == 0) {
        slot.* = .{ .name = name, .since_ms = nowMs(), .thread = std.Thread.getCurrentId() };
        return slot;
    };
    return null;
}

pub fn leave(comptime name: []const u8, slot: ?*Open) void {
    note("< " ++ name, .{});
    lock();
    defer mutex.unlock();
    if (slot) |value| value.* = .{};
}

/// Of `name`, as last noted; null: not yet.
pub fn when(name: []const u8) ?i64 {
    lock();
    defer mutex.unlock();
    var index = written;
    while (index > 0 and written - index < entries.len) {
        index -= 1;
        const entry = &entries[index % entries.len];
        if (std.mem.eql(u8, entry.text[0..entry.len], name)) return entry.at_ms;
    }
    return null;
}

pub fn wokenOnce() void {
    _ = woken.fetchAdd(1, .monotonic);
    woken_ms.store(nowMs(), .monotonic);
}

/// Everything kept, whole.
pub fn tell(who: []const u8) void {
    var text: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer text.deinit();
    write(&text.writer, who) catch {};
    std.debug.print("{s}", .{text.written()});
}

fn write(writer: *std.Io.Writer, who: []const u8) !void {
    lock();
    defer mutex.unlock();
    const now = nowMs();
    try writer.print("turn trace: {s} at {d}, {d} noted, woken {d} times, last at {d}\n", .{ who, now, written, woken.load(.monotonic), woken_ms.load(.monotonic) });
    for (&open) |*slot| if (slot.name.len != 0)
        try writer.print("turn trace: {s} is still inside {s}, thread {d}, for {d} ms\n", .{ who, slot.name, slot.thread, now - slot.since_ms });
    var index = written -| entries.len;
    while (index < written) : (index += 1) {
        const entry = &entries[index % entries.len];
        try writer.print("  {d} {s} {d} {s}\n", .{ entry.at_ms, who, entry.thread, entry.text[0..entry.len] });
    }
}

/// Asked many times a turn, and never waits.
const quiet = [_][]const u8{
    "retain_reference",     "release_reference",      "snapshot",           "conversation_bounds",
    "skill_policy_matches", "pending_ui_observation", "has_pending_events", "notify_event_consumer",
    "poll_handoffs",        "restore_admission",
};

/// `port` with everything asked of it noted, the Sessions and the Runs it hands
/// out too. What a port does stays its own.
pub fn around(port: anytype) @TypeOf(port) {
    return Noted(@TypeOf(port)).around(port);
}

fn Noted(comptime Port: type) type {
    const VTable = @typeInfo(@FieldType(Port, "vtable")).pointer.child;
    return struct {
        var inner: ?*const VTable = null;
        var outer: VTable = undefined;

        fn around(port: Port) Port {
            if (inner == null) {
                outer = port.vtable.*;
                inline for (@typeInfo(VTable).@"struct".fields) |field| {
                    const skipped = comptime for (quiet) |name| {
                        if (std.mem.eql(u8, name, field.name)) break true;
                    } else false;
                    if (!skipped) @field(outer, field.name) = noted(field.name);
                }
                inner = port.vtable;
            }
            std.debug.assert(inner == port.vtable);
            var result = port;
            result.vtable = &outer;
            return result;
        }

        fn noted(comptime name: []const u8) @FieldType(VTable, name) {
            const Function = @typeInfo(@typeInfo(@FieldType(VTable, name)).pointer.child).@"fn";
            const R = Function.return_type.?;
            const count = Function.params.len;
            const P = struct {
                fn at(comptime index: usize) type {
                    return Function.params[index].type.?;
                }
            }.at;
            return switch (count) {
                1 => struct {
                    fn call(a: P(0)) R {
                        return pass(name, R, .{a});
                    }
                }.call,
                2 => struct {
                    fn call(a: P(0), b: P(1)) R {
                        return pass(name, R, .{ a, b });
                    }
                }.call,
                3 => struct {
                    fn call(a: P(0), b: P(1), c: P(2)) R {
                        return pass(name, R, .{ a, b, c });
                    }
                }.call,
                4 => struct {
                    fn call(a: P(0), b: P(1), c: P(2), d: P(3)) R {
                        return pass(name, R, .{ a, b, c, d });
                    }
                }.call,
                5 => struct {
                    fn call(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4)) R {
                        return pass(name, R, .{ a, b, c, d, e });
                    }
                }.call,
                6 => struct {
                    fn call(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4), g: P(5)) R {
                        return pass(name, R, .{ a, b, c, d, e, g });
                    }
                }.call,
                11 => struct {
                    fn call(a: P(0), b: P(1), c: P(2), d: P(3), e: P(4), g: P(5), h: P(6), i: P(7), j: P(8), k: P(9), l: P(10)) R {
                        return pass(name, R, .{ a, b, c, d, e, g, h, i, j, k, l });
                    }
                }.call,
                else => @compileError(name),
            };
        }

        fn pass(comptime name: []const u8, comptime R: type, args: anytype) R {
            if (comptime std.mem.eql(u8, name, "take_event")) {
                const event = @call(.auto, inner.?.take_event, args) orelse return null;
                note("event {d} of Run {d}: {s}", .{ event.sequence, event.run_id, switch (event.event.value) {
                    .known => |known| @tagName(known),
                    else => "unknown",
                } });
                return event;
            }
            if (comptime std.mem.eql(u8, name, "pending_event_count")) {
                const left = @call(.auto, inner.?.pending_event_count, args);
                // Without a last one it is asked before the end of a Run is told.
                if (args[2] == null) {
                    lock();
                    const same = last_left == left;
                    last_left = left;
                    mutex.unlock();
                    if (!same) note("events left: {d}", .{left});
                }
                return left;
            }
            const slot = enter(name);
            defer leave(name, slot);
            const answered = @call(.auto, @field(inner.?.*, name), args);
            if (comptime std.mem.endsWith(u8, name, "_session_route")) {
                var route = answered catch |err| {
                    note("{s}: {t}", .{ name, err });
                    return err;
                };
                route.session = Noted(@TypeOf(route.session)).around(route.session);
                return route;
            }
            if (comptime std.mem.eql(u8, name, "begin_run_outcome")) {
                var outcome = answered;
                if (outcome == .run) outcome.run = Noted(@TypeOf(outcome.run)).around(outcome.run);
                return outcome;
            }
            return answered;
        }
    };
}
