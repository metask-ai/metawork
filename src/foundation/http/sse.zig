//! Server-sent event stream decoding, byte by byte, into storage the caller
//! owns. A protocol codec: it holds no handle, opens no connection and starts
//! no effect. Any owner may import it.
//!
//! The decoder follows the HTML Standard, 9.2.5 "Parsing an event stream" and
//! 9.2.6 "Interpreting an event stream":
//! - one leading byte order mark, EF BB BF, is dropped; part of one is
//!   ordinary bytes;
//! - lines end at CRLF, LF or CR;
//! - a blank line dispatches the event, and a line that starts with a colon is
//!   a comment;
//! - any other line is a field. Its name runs to the first colon and its value
//!   follows it, less one leading space; a line without a colon is a name with
//!   an empty value. Names are compared literally;
//! - `event` sets the event type and `data` appends its value and an LF to the
//!   data. Other fields are ignored;
//! - a blank line reports an event when the data is not empty, without its
//!   last LF and typed `message` when no type was set. Either way it empties
//!   the data and the type;
//! - an event the stream ends before is discarded: the caller stops feeding.
//!
//! The standard decodes the stream as UTF-8 first. Here bytes go in and bytes
//! come out, and decoding the values it uses is the caller's job. Working on
//! bytes gives the same result: every byte the format reacts to is ASCII, a
//! UTF-8 decoder never consumes an ASCII byte while it replaces a bad
//! sequence, and a field name with any other byte is none the format defines.
//!
//! The standard's buffers grow without bound. Here they are storage the caller
//! gives, and that is the only difference:
//! - data that does not fit is an `overflow` at the byte that does not fit.
//!   The storage holds the data as it will be reported: the LF the standard
//!   appends after each value is stored before the next one instead, so the
//!   last is never stored. `data:\ndata:\n\n` reports "\n", and without data
//!   storage it overflows at its second colon;
//! - an event type that does not fit reads as `null`: not known, never cut
//!   short.
//!
//! What a result means for the stream is the caller's decision: `overflow` may
//! end the stream or skip one event.

const std = @import("std");

pub const Storage = struct {
    /// The current event's data, as it will be reported.
    data: []u8,
    /// The current event's type. At least as long as `message`, so the type
    /// the standard gives by default also fits when an event names it.
    event_type: []u8,
};

pub const Event = struct {
    /// `message` when the event set no type or an empty one; `null` when the
    /// type does not fit its storage; otherwise the type as received. When
    /// several `event` lines precede the blank line, the last one wins.
    event_type: ?[]const u8,
    /// The `data` values joined by LF, at the start of the data storage.
    data: []const u8,
};

pub const Skipped = struct {
    /// The skipped event's type, read the same way as `Event.event_type`,
    /// including `event` lines that came after the overflow.
    event_type: ?[]const u8,
};

/// Slices in a result stay valid until the next call on the decoder.
pub const Result = union(enum) {
    /// The byte was consumed; nothing was dispatched.
    pending,
    /// A blank line dispatched an event.
    event: Event,
    /// A blank line ended the event that `skipEvent` dropped.
    skipped: Skipped,
    /// This byte would have taken the event's data past its storage. The byte
    /// is consumed and is not fed again. Before the next `feed` the caller
    /// either calls `skipEvent` or stops using the decoder: a byte fed while
    /// the overflow is undecided could be neither framed nor dropped without
    /// losing the stream's place, so feeding first is a contract violation,
    /// checked in safe builds.
    overflow,
};

pub const Decoder = struct {
    const Mode = enum { decoding, overflowed, skipping };
    const LineKind = enum { pending, data, event, other, comment };
    const byte_order_mark = "\xef\xbb\xbf";
    /// Room for the longest field names the format defines, `event` and
    /// `retry`; a longer name is never a field the decoder acts on.
    const field_name_capacity = "retry".len;

    storage: Storage,
    mode: Mode = .decoding,
    stream_start: bool = true,
    mark_len: u2 = 0,
    ignore_lf_after_cr: bool = false,

    line_kind: LineKind = .pending,
    line_has_bytes: bool = false,
    in_value: bool = false,
    skip_value_space: bool = false,
    field_name: [field_name_capacity]u8 = undefined,
    field_name_len: usize = 0,
    field_name_too_long: bool = false,

    data_len: usize = 0,
    saw_data: bool = false,
    event_type_len: usize = 0,
    event_type_too_long: bool = false,

    pub fn init(storage: Storage) Decoder {
        std.debug.assert(storage.event_type.len >= "message".len);
        return .{ .storage = storage };
    }

    pub fn feed(self: *Decoder, byte: u8) Result {
        switch (self.mode) {
            .decoding, .skipping => {},
            // The caller must decide about the overflow first (`Result.overflow`).
            .overflowed => unreachable,
        }
        if (!self.stream_start) return self.step(byte);
        if (byte == byte_order_mark[self.mark_len]) {
            self.mark_len += 1;
            if (self.mark_len == byte_order_mark.len) self.stream_start = false;
            return .pending;
        }
        // Not a byte order mark: the bytes held back so far are ordinary.
        // They open the first line's field name, so they report nothing.
        self.stream_start = false;
        for (byte_order_mark[0..self.mark_len]) |held|
            std.debug.assert(self.step(held) == .pending);
        return self.step(byte);
    }

    /// Drops the event that overflowed. Its remaining bytes, from the byte
    /// after the one that overflowed, are still framed, and the blank line
    /// that ends it reports `skipped`; later events decode as usual. Only
    /// valid right after `overflow`, before any other `feed`.
    pub fn skipEvent(self: *Decoder) void {
        std.debug.assert(self.mode == .overflowed);
        self.mode = .skipping;
    }

    fn step(self: *Decoder, byte: u8) Result {
        if (byte == '\n' and self.ignore_lf_after_cr) {
            self.ignore_lf_after_cr = false;
            return .pending;
        }
        self.ignore_lf_after_cr = byte == '\r';
        if (byte == '\r' or byte == '\n') return self.endLine();
        self.line_has_bytes = true;
        if (self.line_kind == .comment) return .pending;
        if (!self.in_value) {
            if (byte != ':') {
                if (self.field_name_len < self.field_name.len) {
                    self.field_name[self.field_name_len] = byte;
                    self.field_name_len += 1;
                } else self.field_name_too_long = true;
                return .pending;
            }
            self.in_value = true;
            if (self.field_name_len == 0) {
                self.line_kind = .comment;
                return .pending;
            }
            self.classifyField();
            const stored = self.beginValue();
            self.skip_value_space = true;
            return if (stored) .pending else self.overflow();
        }
        if (self.skip_value_space) {
            self.skip_value_space = false;
            if (byte == ' ') return .pending;
        }
        switch (self.line_kind) {
            .data => if (!self.appendData(byte)) return self.overflow(),
            .event => if (self.event_type_len < self.storage.event_type.len) {
                self.storage.event_type[self.event_type_len] = byte;
                self.event_type_len += 1;
            } else {
                self.event_type_too_long = true;
            },
            .pending, .other, .comment => {},
        }
        return .pending;
    }

    fn endLine(self: *Decoder) Result {
        if (!self.line_has_bytes) return self.endEvent();
        var stored = true;
        if (!self.in_value) {
            self.classifyField();
            stored = self.beginValue();
        }
        self.resetLine();
        return if (stored) .pending else self.overflow();
    }

    fn endEvent(self: *Decoder) Result {
        self.resetLine();
        const event_type: ?[]const u8 = if (self.event_type_too_long)
            null
        else if (self.event_type_len == 0)
            "message"
        else
            self.storage.event_type[0..self.event_type_len];
        const result: Result = switch (self.mode) {
            .skipping => .{ .skipped = .{ .event_type = event_type } },
            .decoding => if (self.saw_data) .{ .event = .{
                .event_type = event_type,
                .data = self.storage.data[0..self.data_len],
            } } else .pending,
            .overflowed => unreachable,
        };
        self.mode = .decoding;
        self.data_len = 0;
        self.saw_data = false;
        self.event_type_len = 0;
        self.event_type_too_long = false;
        return result;
    }

    fn classifyField(self: *Decoder) void {
        const field = self.field_name[0..self.field_name_len];
        self.line_kind = if (self.field_name_too_long)
            .other
        else if (std.mem.eql(u8, field, "data"))
            .data
        else if (std.mem.eql(u8, field, "event"))
            .event
        else
            .other;
    }

    /// Starts a field's value. Returns false when the LF that joins a second
    /// `data` value does not fit.
    fn beginValue(self: *Decoder) bool {
        switch (self.line_kind) {
            .data => {
                const stored = !self.saw_data or self.appendData('\n');
                self.saw_data = true;
                return stored;
            },
            .event => {
                self.event_type_len = 0;
                self.event_type_too_long = false;
            },
            .pending, .other, .comment => {},
        }
        return true;
    }

    fn appendData(self: *Decoder, byte: u8) bool {
        if (self.mode == .skipping) return true;
        if (self.data_len == self.storage.data.len) return false;
        self.storage.data[self.data_len] = byte;
        self.data_len += 1;
        return true;
    }

    fn overflow(self: *Decoder) Result {
        self.mode = .overflowed;
        return .overflow;
    }

    fn resetLine(self: *Decoder) void {
        self.line_kind = .pending;
        self.line_has_bytes = false;
        self.in_value = false;
        self.skip_value_space = false;
        self.field_name_len = 0;
        self.field_name_too_long = false;
    }
};

const testing = std.testing;

/// The type storage most tests give: 16-byte types fit, 17-byte ones do not.
const test_type_capacity = 16;

/// What feeding a whole input reports, in order, with the index of the byte
/// that produced each non-pending result.
const Observed = struct {
    const Kind = enum { event, skipped, overflow };
    /// What a test expects.
    const Entry = struct {
        index: usize,
        kind: Kind,
        event_type: ?[]const u8 = null,
        data: []const u8 = "",
    };
    /// What was seen. Only lengths are kept, so an `Observed` can be returned
    /// by value: its bytes are read back from whichever copy is compared.
    const Record = struct {
        index: usize,
        kind: Kind,
        type_len: ?usize,
        data_len: usize,
    };

    records: [16]Record = undefined,
    types: [16][test_type_capacity]u8 = undefined,
    data: [16][256]u8 = undefined,
    len: usize = 0,

    fn record(self: *Observed, index: usize, result: Result) void {
        const kind: Kind, const event_type: ?[]const u8, const data: []const u8 =
            switch (result) {
                .pending => return,
                .event => |event| .{ .event, event.event_type, event.data },
                .skipped => |skipped| .{ .skipped, skipped.event_type, "" },
                .overflow => .{ .overflow, null, "" },
            };
        const slot = self.len;
        self.len += 1;
        if (event_type) |value| @memcpy(self.types[slot][0..value.len], value);
        @memcpy(self.data[slot][0..data.len], data);
        self.records[slot] = .{
            .index = index,
            .kind = kind,
            .type_len = if (event_type) |value| value.len else null,
            .data_len = data.len,
        };
    }
};

/// Feeds every byte. After an overflow it calls `skipEvent` when `skip` is
/// set and stops otherwise.
fn decode(data_len: usize, input: []const u8, skip: bool) Observed {
    var data: [256]u8 = undefined;
    var event_type: [test_type_capacity]u8 = undefined;
    var decoder = Decoder.init(.{ .data = data[0..data_len], .event_type = &event_type });
    var observed: Observed = .{};
    for (input, 0..) |byte, index| {
        const result = decoder.feed(byte);
        observed.record(index, result);
        if (result == .overflow) {
            if (!skip) break;
            decoder.skipEvent();
        }
    }
    return observed;
}

fn expectEntries(expected: []const Observed.Entry, observed: Observed) !void {
    try testing.expectEqual(expected.len, observed.len);
    for (expected, observed.records[0..observed.len], 0..) |want, got, slot| {
        try testing.expectEqual(want.index, got.index);
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqual(want.event_type == null, got.type_len == null);
        if (want.event_type) |event_type|
            try testing.expectEqualStrings(event_type, observed.types[slot][0..got.type_len.?]);
        try testing.expectEqualStrings(want.data, observed.data[slot][0..got.data_len]);
    }
}

fn expectEvent(result: Result) !Event {
    return switch (result) {
        .event => |event| event,
        else => error.TestUnexpectedResult,
    };
}

fn expectEvents(input: []const u8, expected: []const Observed.Entry) !void {
    try expectEntries(expected, decode(256, input, false));
}

test "SSE lines end at CRLF, LF or CR, and a CR swallows the LF after it" {
    try expectEvents("data: a\n\n", &.{.{ .index = 8, .kind = .event, .event_type = "message", .data = "a" }});
    try expectEvents("data: a\r\r", &.{.{ .index = 8, .kind = .event, .event_type = "message", .data = "a" }});
    try expectEvents("data: a\r\n\r\n", &.{.{ .index = 9, .kind = .event, .event_type = "message", .data = "a" }});
    // Mixed endings in one stream; the LF after a CR never ends a second line.
    try expectEvents(
        "data: a\r\ndata: b\rdata: c\n\r\ndata: d\n\r",
        &.{
            .{ .index = 25, .kind = .event, .event_type = "message", .data = "a\nb\nc" },
            .{ .index = 35, .kind = .event, .event_type = "message", .data = "d" },
        },
    );

    // The CR and its LF in two calls still end one line: the second LF is the
    // blank line.
    var data: [8]u8 = undefined;
    var event_type: ["message".len]u8 = undefined;
    var decoder = Decoder.init(.{ .data = &data, .event_type = &event_type });
    for ("data: a\r") |byte| try testing.expectEqual(Result.pending, decoder.feed(byte));
    try testing.expectEqual(Result.pending, decoder.feed('\n'));
    const event = try expectEvent(decoder.feed('\n'));
    try testing.expectEqualStrings("a", event.data);
}

test "SSE drops one whole byte order mark and keeps any other as ordinary bytes" {
    try expectEvents("\xef\xbb\xbfdata: a\n\n", &.{.{ .index = 11, .kind = .event, .event_type = "message", .data = "a" }});
    // Part of a mark opens the first line's field name, so `data` is unknown.
    try expectEvents("\xef\xbbdata: a\n\n", &.{});
    try expectEvents("\xefdata: a\n\n", &.{});
    // On a line of its own it is an unknown field, and the next line decodes.
    try expectEvents("\xef\xbb\ndata: a\n\n", &.{.{ .index = 11, .kind = .event, .event_type = "message", .data = "a" }});
    // Only one mark is dropped, and only at the start of the stream.
    try expectEvents("\xef\xbb\xbf\xef\xbb\xbfdata: a\n\n", &.{});
    try expectEvents("data: \xef\xbb\xbf\n\n", &.{.{ .index = 10, .kind = .event, .event_type = "message", .data = "\xef\xbb\xbf" }});
}

test "SSE ignores comments and unknown fields" {
    try expectEvents(
        ": heartbeat\n" ++
            ":\n" ++
            "unknown: x\n" ++
            "Data: x\n" ++
            "data: a\n" ++
            ": between data lines\n" ++
            "data: b\n\n",
        &.{.{ .index = 70, .kind = .event, .event_type = "message", .data = "a\nb" }},
    );
    // A comment alone is not an event.
    try expectEvents(": ping\n\n", &.{});
}

test "SSE joins data values with LF and drops one space after the colon" {
    try expectEvents(
        "data:a\ndata: b\ndata:  c\ndata:\ndata: d\n\n",
        &.{.{ .index = 38, .kind = .event, .event_type = "message", .data = "a\nb\n c\n\nd" }},
    );
}

test "SSE field names that only start with data or event are unknown" {
    // One byte past each name, then 17 bytes: none is a data or event line.
    try expectEvents(
        "datax: lost\n" ++
            "eventx: lost\n" ++
            "dataXXXXXXXXXXXXX: lost\n" ++
            "eventXXXXXXXXXXXX: lost\n" ++
            "data: kept\n\n",
        &.{.{ .index = 84, .kind = .event, .event_type = "message", .data = "kept" }},
    );
}

test "SSE takes a whole line without a colon as a field name with an empty value" {
    // `data` appends an empty value; `event` empties the type, so the event
    // is a message.
    try expectEvents(
        "event: other\n" ++
            "event\n" ++
            "data\n" ++
            "data: a\n\n",
        &.{.{ .index = 32, .kind = .event, .event_type = "message", .data = "\na" }},
    );
}

test "SSE dispatches an event with any data field, empty ones included, and none without" {
    try expectEvents(
        "data:\n\n" ++
            "data\n\n" ++
            "data:\ndata:\n\n" ++
            "event: message\ndata:\n\n" ++
            "data: a\n\n" ++
            "event: x\n\n",
        &.{
            .{ .index = 6, .kind = .event, .event_type = "message", .data = "" },
            .{ .index = 12, .kind = .event, .event_type = "message", .data = "" },
            .{ .index = 25, .kind = .event, .event_type = "message", .data = "\n" },
            .{ .index = 47, .kind = .event, .event_type = "message", .data = "" },
            .{ .index = 56, .kind = .event, .event_type = "message", .data = "a" },
        },
    );
}

test "SSE event types: message by default, as set, the last line wins, and null past the storage" {
    try expectEvents(
        "event: message\ndata: a\n\n" ++
            "event: abcdefghijklmnop\ndata: b\n\n" ++
            "event: abcdefghijklmnopq\ndata: c\n\n" ++
            "event: messageXXXXXXXXXX\ndata: d\n\n" ++
            "event: short\nevent: abcdefghijklmnopq\ndata: e\n\n" ++
            "event: abcdefghijklmnopq\nevent: short\ndata: f\n\n" ++
            "event:\ndata: g\n\n",
        &.{
            .{ .index = 23, .kind = .event, .event_type = "message", .data = "a" },
            .{ .index = 56, .kind = .event, .event_type = "abcdefghijklmnop", .data = "b" },
            .{ .index = 90, .kind = .event, .data = "c" },
            .{ .index = 124, .kind = .event, .data = "d" },
            .{ .index = 171, .kind = .event, .data = "e" },
            .{ .index = 218, .kind = .event, .event_type = "short", .data = "f" },
            .{ .index = 234, .kind = .event, .event_type = "message", .data = "g" },
        },
    );
    // The type of one event does not carry over to the next.
    try expectEvents(
        "event: read\ndata: a\n\ndata: b\n\n",
        &.{
            .{ .index = 20, .kind = .event, .event_type = "read", .data = "a" },
            .{ .index = 29, .kind = .event, .event_type = "message", .data = "b" },
        },
    );
}

test "SSE types fill the smallest storage, message included, and null one byte past it" {
    var data: [8]u8 = undefined;
    var event_type: ["message".len]u8 = undefined;
    var decoder = Decoder.init(.{ .data = &data, .event_type = &event_type });
    for ([_]struct { input: []const u8, event_type: ?[]const u8 }{
        .{ .input = "event: message\ndata: a\n\n", .event_type = "message" },
        .{ .input = "event: messagex\ndata: b\n\n", .event_type = null },
        .{ .input = "event: read\ndata: c\n\n", .event_type = "read" },
        .{ .input = "data: d\n\n", .event_type = "message" },
    }) |case| {
        for (case.input[0 .. case.input.len - 1]) |byte|
            try testing.expectEqual(Result.pending, decoder.feed(byte));
        const event = try expectEvent(decoder.feed(case.input[case.input.len - 1]));
        if (case.event_type) |expected|
            try testing.expectEqualStrings(expected, event.event_type.?)
        else
            try testing.expect(event.event_type == null);
    }
}

test "SSE discards an event the stream ends before" {
    try expectEvents("event: x\ndata: a\ndata: b\n", &.{});
    try expectEvents("data: a\n\ndata: b", &.{.{ .index = 8, .kind = .event, .event_type = "message", .data = "a" }});
}

test "SSE reports overflow at the byte that does not fit" {
    // The fifth data byte.
    try expectEntries(
        &.{.{ .index = 10, .kind = .overflow }},
        decode(4, "data: 12345\n\n", false),
    );
    // The LF that would join a second data value: at its colon...
    try expectEntries(
        &.{.{ .index = 15, .kind = .overflow }},
        decode(4, "data: 1234\ndata: 5\n\n", false),
    );
    // ...or at the end of a `data` line without one.
    try expectEntries(
        &.{.{ .index = 15, .kind = .overflow }},
        decode(4, "data: 1234\ndata\n\n", false),
    );
    // Exactly full is not an overflow.
    try expectEntries(
        &.{.{ .index = 11, .kind = .event, .event_type = "message", .data = "1234" }},
        decode(4, "data: 1234\n\n", false),
    );
    // Without data storage, any data byte overflows, but an empty value fits.
    try expectEntries(
        &.{.{ .index = 6, .kind = .overflow }},
        decode(0, "data: 1\n\n", false),
    );
    try expectEntries(
        &.{.{ .index = 6, .kind = .event, .event_type = "message", .data = "" }},
        decode(0, "data:\n\n", false),
    );
    // The LF that joins two empty values takes room too: without storage it
    // overflows at the second colon; one byte holds the whole event.
    try expectEntries(
        &.{.{ .index = 10, .kind = .overflow }},
        decode(0, "data:\ndata:\n\n", false),
    );
    try expectEntries(
        &.{.{ .index = 12, .kind = .event, .event_type = "message", .data = "\n" }},
        decode(1, "data:\ndata:\n\n", false),
    );
}

test "SSE consumes the byte that overflows and frames the next one after skipEvent" {
    // `skipEvent` comes before any other byte; the blank line right after the
    // overflowing byte ends the skipped event, and the next event decodes.
    try expectEntries(
        &.{
            .{ .index = 10, .kind = .overflow },
            .{ .index = 12, .kind = .skipped, .event_type = "message" },
            .{ .index = 21, .kind = .event, .event_type = "message", .data = "a" },
        },
        decode(4, "data: 12345\n\ndata: a\n\n", true),
    );
}

test "SSE skips an overflowed event, reports its final type and decodes the next" {
    try expectEntries(
        &.{
            .{ .index = 25, .kind = .overflow },
            .{ .index = 50, .kind = .skipped, .event_type = "read" },
            .{ .index = 62, .kind = .event, .event_type = "message", .data = "next" },
        },
        decode(
            4,
            "event: message\ndata: 12345678\nevent: read\ndata: 9\n\n" ++
                "data: next\n\n",
            true,
        ),
    );
    // A type that came only before the overflow is kept.
    try expectEntries(
        &.{
            .{ .index = 25, .kind = .overflow },
            .{ .index = 30, .kind = .skipped, .event_type = "message" },
        },
        decode(4, "event: message\ndata: 12345678\n\n", true),
    );
    // Overflow on a line that ends without a colon still frames the next line.
    try expectEntries(
        &.{
            .{ .index = 15, .kind = .overflow },
            .{ .index = 41, .kind = .skipped },
            .{ .index = 53, .kind = .event, .event_type = "message", .data = "next" },
        },
        decode(
            4,
            "data: 1234\ndata\nevent: abcdefghijklmnopq\n\n" ++
                "data: next\n\n",
            true,
        ),
    );
    // A CR that overflows still swallows the LF after it.
    try expectEntries(
        &.{
            .{ .index = 15, .kind = .overflow },
            .{ .index = 17, .kind = .skipped, .event_type = "message" },
            .{ .index = 31, .kind = .event, .event_type = "message", .data = "next" },
        },
        decode(4, "data: 1234\ndata\r\n\r\ndata: next\r\n\r\n", true),
    );
}
