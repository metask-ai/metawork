//! Server-sent event stream decoding, byte by byte, into storage the caller
//! owns. A protocol codec: it holds no handle, opens no connection and starts
//! no effect. Any owner may import it.
//!
//! The decoder frames events the way an event stream is interpreted: lines end
//! at CR, LF or CRLF; one leading UTF-8 byte order mark is dropped; lines that
//! start with `:` are comments; a field without a colon has an empty value;
//! one space after the colon is dropped; `data` lines are joined by LF and a
//! blank line ends the event, which is reported when it had at least one
//! `data` field, empty or not. Fields other than `data` and `event` (`id`,
//! `retry` and unknown names) are ignored.
//!
//! The caller gives the storage for an event's data and for its name. The
//! output holds the data as reported: the LF before every `data` line after
//! the first takes a byte when that line starts, and no trailing LF is kept.
//! So `data:\ndata:\n\n` reports `"\n"`, and without output it overflows at
//! its second colon.
//!
//! Two rules are the codec's own:
//! - An event name longer than the caller's name storage is reported as
//!   `null`, where the standard delivers any type. How long a name can be
//!   told apart is the caller's choice of storage.
//! - A stream that starts with part of a byte order mark is `invalid`.
//!
//! What a result means for the stream is the caller's decision: `overflow`
//! may end the stream or skip one event, `invalid` may end it or reconnect.

const std = @import("std");

pub const Event = struct {
    /// `""` when the event had no `event` field, which the standard reads as
    /// the default type; `null` when the name is longer than the caller's
    /// name storage; otherwise the name as received, in that storage. When
    /// several `event` lines precede the blank line, the last one wins.
    name: ?[]const u8,
    /// The `data` lines joined by LF, at the start of the caller's output.
    data: []const u8,
};

pub const Skipped = struct {
    /// The skipped event's name, read the same way as `Event.name`, including
    /// `event` lines that came after the overflow.
    name: ?[]const u8,
};

/// Slices in a result stay valid until the next call on the decoder.
pub const Result = union(enum) {
    /// The byte was consumed; no event ended.
    pending,
    /// A blank line ended an event with at least one `data` field.
    event: Event,
    /// A blank line ended the event that `skipEvent` dropped.
    skipped: Skipped,
    /// This byte would have taken the event's data past the output. The byte
    /// is consumed and is not fed again. Before the next `feed` the caller
    /// either calls `skipEvent` or stops using the decoder: a byte fed while
    /// the overflow is undecided could be neither framed nor dropped without
    /// losing the stream's place, so feeding first is a contract violation,
    /// checked in safe builds.
    overflow,
    /// The stream started with part of a byte order mark. Every further
    /// `feed` reports `invalid` again.
    invalid,
};

pub const Decoder = struct {
    const Mode = enum { decoding, overflowed, skipping, invalid };
    const LineKind = enum { pending, data, event, other, comment };
    const byte_order_mark = "\xef\xbb\xbf";
    /// Room for the longest field names the format defines, `event` and
    /// `retry`; a longer name is never a field the decoder acts on.
    const field_name_capacity = "retry".len;

    output: []u8,
    event_name: []u8,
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
    event_name_len: usize = 0,
    event_name_too_long: bool = false,

    /// Event data is written to the start of `output`, and an event whose data
    /// does not fit is an `overflow`. Event names are written to `event_name`,
    /// and a name that does not fit is reported as `null`.
    pub fn init(output: []u8, event_name: []u8) Decoder {
        return .{ .output = output, .event_name = event_name };
    }

    pub fn feed(self: *Decoder, byte: u8) Result {
        switch (self.mode) {
            .decoding, .skipping => {},
            // The caller must decide about the overflow first (`Result.overflow`).
            .overflowed => unreachable,
            .invalid => return .invalid,
        }
        if (self.stream_start) {
            if (self.mark_len != 0) {
                if (byte != byte_order_mark[self.mark_len]) {
                    self.mode = .invalid;
                    return .invalid;
                }
                self.mark_len += 1;
                if (self.mark_len == byte_order_mark.len) self.stream_start = false;
                return .pending;
            }
            if (byte == byte_order_mark[0]) {
                self.mark_len = 1;
                return .pending;
            }
            self.stream_start = false;
        }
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
            .event => if (self.event_name_len < self.event_name.len) {
                self.event_name[self.event_name_len] = byte;
                self.event_name_len += 1;
            } else {
                self.event_name_too_long = true;
            },
            .pending, .other, .comment => {},
        }
        return .pending;
    }

    /// Drops the event that overflowed. Its remaining bytes, from the byte
    /// after the one that overflowed, are still framed, and the blank line
    /// that ends it reports `skipped`; later events decode as usual. Only
    /// valid right after `overflow`, before any other `feed`.
    pub fn skipEvent(self: *Decoder) void {
        std.debug.assert(self.mode == .overflowed);
        self.mode = .skipping;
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
        const name: ?[]const u8 = if (self.event_name_too_long)
            null
        else
            self.event_name[0..self.event_name_len];
        const result: Result = switch (self.mode) {
            .skipping => .{ .skipped = .{ .name = name } },
            .decoding => if (self.saw_data)
                .{ .event = .{ .name = name, .data = self.output[0..self.data_len] } }
            else
                .pending,
            .overflowed, .invalid => unreachable,
        };
        self.mode = .decoding;
        self.data_len = 0;
        self.saw_data = false;
        self.event_name_len = 0;
        self.event_name_too_long = false;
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
    /// `data` line does not fit.
    fn beginValue(self: *Decoder) bool {
        switch (self.line_kind) {
            .data => {
                const stored = !self.saw_data or self.appendData('\n');
                self.saw_data = true;
                return stored;
            },
            .event => {
                self.event_name_len = 0;
                self.event_name_too_long = false;
            },
            .pending, .other, .comment => {},
        }
        return true;
    }

    fn appendData(self: *Decoder, byte: u8) bool {
        if (self.mode == .skipping) return true;
        if (self.data_len == self.output.len) return false;
        self.output[self.data_len] = byte;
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

/// The name storage most tests give: 16-byte names fit, 17-byte ones do not.
const test_name_capacity = 16;

/// What feeding a whole input reports, in order, with the index of the byte
/// that produced each non-pending result.
const Observed = struct {
    const Kind = enum { event, skipped, overflow, invalid };
    /// What a test expects.
    const Entry = struct {
        index: usize,
        kind: Kind,
        name: ?[]const u8 = null,
        data: []const u8 = "",
    };
    /// What was seen. Only lengths are kept, so an `Observed` can be returned
    /// by value: its bytes are read back from whichever copy is compared.
    const Record = struct {
        index: usize,
        kind: Kind,
        name_len: ?usize,
        data_len: usize,
    };

    records: [16]Record = undefined,
    names: [16][test_name_capacity]u8 = undefined,
    data: [16][256]u8 = undefined,
    len: usize = 0,

    fn record(self: *Observed, index: usize, result: Result) void {
        const kind: Kind = switch (result) {
            .pending => return,
            .event => .event,
            .skipped => .skipped,
            .overflow => .overflow,
            .invalid => .invalid,
        };
        const slot = self.len;
        self.len += 1;
        const name: ?[]const u8, const data: []const u8 = switch (result) {
            .event => |event| .{ event.name, event.data },
            .skipped => |skipped| .{ skipped.name, "" },
            else => .{ null, "" },
        };
        if (name) |value| @memcpy(self.names[slot][0..value.len], value);
        @memcpy(self.data[slot][0..data.len], data);
        self.records[slot] = .{
            .index = index,
            .kind = kind,
            .name_len = if (name) |value| value.len else null,
            .data_len = data.len,
        };
    }
};

/// Feeds every byte. After an overflow it calls `skipEvent` when `skip` is
/// set and stops otherwise; it stops at `invalid`.
fn decode(output_len: usize, input: []const u8, skip: bool) Observed {
    var storage: [256]u8 = undefined;
    var names: [test_name_capacity]u8 = undefined;
    var decoder = Decoder.init(storage[0..output_len], &names);
    var observed: Observed = .{};
    for (input, 0..) |byte, index| {
        const result = decoder.feed(byte);
        observed.record(index, result);
        switch (result) {
            .overflow => if (skip) decoder.skipEvent() else break,
            .invalid => break,
            else => {},
        }
    }
    return observed;
}

fn expectEntries(expected: []const Observed.Entry, observed: Observed) !void {
    try testing.expectEqual(expected.len, observed.len);
    for (expected, observed.records[0..observed.len], 0..) |want, got, slot| {
        try testing.expectEqual(want.index, got.index);
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqual(want.name == null, got.name_len == null);
        if (want.name) |name|
            try testing.expectEqualStrings(name, observed.names[slot][0..got.name_len.?]);
        try testing.expectEqualStrings(want.data, observed.data[slot][0..got.data_len]);
    }
}

fn expectEvents(input: []const u8, expected: []const Observed.Entry) !void {
    try expectEntries(expected, decode(256, input, false));
}

test "SSE events end at a blank line after CR, LF or CRLF line endings" {
    try expectEvents("data: a\n\n", &.{.{ .index = 8, .kind = .event, .name = "", .data = "a" }});
    try expectEvents("data: a\r\r", &.{.{ .index = 8, .kind = .event, .name = "", .data = "a" }});
    try expectEvents("data: a\r\n\r\n", &.{.{ .index = 9, .kind = .event, .name = "", .data = "a" }});
    // Mixed endings in one stream; the LF after a CR never ends a second line.
    try expectEvents(
        "data: a\r\ndata: b\rdata: c\n\r\ndata: d\n\r",
        &.{
            .{ .index = 25, .kind = .event, .name = "", .data = "a\nb\nc" },
            .{ .index = 35, .kind = .event, .name = "", .data = "d" },
        },
    );
}

test "SSE drops a whole byte order mark and rejects a partial one" {
    try expectEvents("\xef\xbb\xbfdata: a\n\n", &.{.{ .index = 11, .kind = .event, .name = "", .data = "a" }});
    try expectEvents("\xef\xbbdata: a\n\n", &.{.{ .index = 2, .kind = .invalid }});
    try expectEvents("\xefdata: a\n\n", &.{.{ .index = 1, .kind = .invalid }});
    // Only the first bytes of the stream can be a mark; later the same bytes
    // are ordinary data.
    try expectEvents("data: \xef\xbb\n\n", &.{.{ .index = 9, .kind = .event, .name = "", .data = "\xef\xbb" }});

    var storage: [8]u8 = undefined;
    var names: [4]u8 = undefined;
    var decoder = Decoder.init(&storage, &names);
    try testing.expectEqual(Result.pending, decoder.feed(0xef));
    try testing.expectEqual(Result.invalid, decoder.feed('d'));
    try testing.expectEqual(Result.invalid, decoder.feed('\n'));
}

test "SSE ignores comments, id, retry and unknown fields" {
    try expectEvents(
        ": heartbeat\n" ++
            ":\n" ++
            "id: 7\n" ++
            "retry: 1000\n" ++
            "unknown: x\n" ++
            "data: a\n" ++
            ": between data lines\n" ++
            "data: b\n\n",
        &.{.{ .index = 80, .kind = .event, .name = "", .data = "a\nb" }},
    );
    // A comment alone is not an event.
    try expectEvents(": ping\n\n", &.{});
}

test "SSE joins data lines with LF and drops one space after the colon" {
    try expectEvents(
        "data:a\ndata: b\ndata:  c\ndata:\ndata: d\n\n",
        &.{.{ .index = 38, .kind = .event, .name = "", .data = "a\nb\n c\n\nd" }},
    );
}

test "SSE field names that only start with data or event name no field" {
    // One byte past each name, then 17 bytes: none is a data or event line.
    try expectEvents(
        "datax: lost\n" ++
            "eventx: lost\n" ++
            "dataXXXXXXXXXXXXX: lost\n" ++
            "eventXXXXXXXXXXXX: lost\n" ++
            "data: kept\n\n",
        &.{.{ .index = 84, .kind = .event, .name = "", .data = "kept" }},
    );
}

test "SSE fields without a colon have an empty value" {
    // `data` without a colon is an empty data line; `event` resets the name.
    try expectEvents(
        "event: other\n" ++
            "event\n" ++
            "data\n" ++
            "data: a\n\n",
        &.{.{ .index = 32, .kind = .event, .name = "", .data = "\na" }},
    );
}

test "SSE reports every event with a data field, empty data included, and none without" {
    try expectEvents(
        "data:\n\n" ++
            "data\n\n" ++
            "data:\ndata:\n\n" ++
            "event: message\ndata:\n\n" ++
            "data: a\n\n" ++
            "event: x\n\n",
        &.{
            .{ .index = 6, .kind = .event, .name = "", .data = "" },
            .{ .index = 12, .kind = .event, .name = "", .data = "" },
            .{ .index = 25, .kind = .event, .name = "", .data = "\n" },
            .{ .index = 47, .kind = .event, .name = "message", .data = "" },
            .{ .index = 56, .kind = .event, .name = "", .data = "a" },
        },
    );
}

test "SSE event names: default, filling the storage, longer, and the last line wins" {
    try expectEvents(
        "event: message\ndata: a\n\n" ++
            "event: abcdefghijklmnop\ndata: b\n\n" ++
            "event: abcdefghijklmnopq\ndata: c\n\n" ++
            "event: messageXXXXXXXXXX\ndata: d\n\n" ++
            "event: short\nevent: abcdefghijklmnopq\ndata: e\n\n" ++
            "event: abcdefghijklmnopq\nevent: short\ndata: f\n\n" ++
            "event:\ndata: g\n\n",
        &.{
            .{ .index = 23, .kind = .event, .name = "message", .data = "a" },
            .{ .index = 56, .kind = .event, .name = "abcdefghijklmnop", .data = "b" },
            .{ .index = 90, .kind = .event, .data = "c" },
            .{ .index = 124, .kind = .event, .data = "d" },
            .{ .index = 171, .kind = .event, .data = "e" },
            .{ .index = 218, .kind = .event, .name = "short", .data = "f" },
            .{ .index = 234, .kind = .event, .name = "", .data = "g" },
        },
    );
}

test "SSE event names fit the caller's name storage or read as null" {
    var output: [8]u8 = undefined;
    var names: [4]u8 = undefined;
    var decoder = Decoder.init(&output, &names);
    for ([_]struct { input: []const u8, name: ?[]const u8 }{
        .{ .input = "event: read\ndata: a\n\n", .name = "read" },
        .{ .input = "event: hello\ndata: b\n\n", .name = null },
        .{ .input = "data: c\n\n", .name = "" },
    }) |case| {
        for (case.input[0 .. case.input.len - 1]) |byte|
            try testing.expectEqual(Result.pending, decoder.feed(byte));
        const event = switch (decoder.feed(case.input[case.input.len - 1])) {
            .event => |event| event,
            else => return error.TestUnexpectedResult,
        };
        if (case.name) |name|
            try testing.expectEqualStrings(name, event.name.?)
        else
            try testing.expect(event.name == null);
    }
}

test "SSE reports overflow at the byte that does not fit" {
    // The fifth data byte.
    try expectEntries(
        &.{.{ .index = 10, .kind = .overflow }},
        decode(4, "data: 12345\n\n", false),
    );
    // The LF that would join a second data line: at its colon...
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
        &.{.{ .index = 11, .kind = .event, .name = "", .data = "1234" }},
        decode(4, "data: 1234\n\n", false),
    );
    // Without output, any data byte overflows.
    try expectEntries(
        &.{.{ .index = 6, .kind = .overflow }},
        decode(0, "data: 1\n\n", false),
    );

    // The LF that joins two empty data lines takes room too: without output
    // it overflows at the second colon; one byte holds the whole event.
    try expectEntries(
        &.{.{ .index = 10, .kind = .overflow }},
        decode(0, "data:\ndata:\n\n", false),
    );
    try expectEntries(
        &.{.{ .index = 12, .kind = .event, .name = "", .data = "\n" }},
        decode(1, "data:\ndata:\n\n", false),
    );
}

test "SSE consumes the byte that overflows and frames the next one after skipEvent" {
    // `skipEvent` comes before any other byte; the blank line right after the
    // overflowing byte ends the skipped event, and the next event decodes.
    try expectEntries(
        &.{
            .{ .index = 10, .kind = .overflow },
            .{ .index = 12, .kind = .skipped, .name = "" },
            .{ .index = 21, .kind = .event, .name = "", .data = "a" },
        },
        decode(4, "data: 12345\n\ndata: a\n\n", true),
    );
}

test "SSE skips an overflowed event, reports its final name and decodes the next" {
    try expectEntries(
        &.{
            .{ .index = 25, .kind = .overflow },
            .{ .index = 50, .kind = .skipped, .name = "read" },
            .{ .index = 62, .kind = .event, .name = "", .data = "next" },
        },
        decode(
            4,
            "event: message\ndata: 12345678\nevent: read\ndata: 9\n\n" ++
                "data: next\n\n",
            true,
        ),
    );
    // A name that came only before the overflow is kept.
    try expectEntries(
        &.{
            .{ .index = 25, .kind = .overflow },
            .{ .index = 30, .kind = .skipped, .name = "message" },
        },
        decode(4, "event: message\ndata: 12345678\n\n", true),
    );
    // Overflow on a line that ends without a colon still frames the next line.
    try expectEntries(
        &.{
            .{ .index = 15, .kind = .overflow },
            .{ .index = 41, .kind = .skipped },
            .{ .index = 53, .kind = .event, .name = "", .data = "next" },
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
            .{ .index = 17, .kind = .skipped, .name = "" },
            .{ .index = 31, .kind = .event, .name = "", .data = "next" },
        },
        decode(4, "data: 1234\ndata\r\n\r\ndata: next\r\n\r\n", true),
    );
}
