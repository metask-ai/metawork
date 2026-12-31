//! What an audio file is, from its first bytes: the containers every web
//! engine MetaWork runs in plays with the operating system's own decoders.
//! Pure: it reads only the slice it is given, allocates nothing and has no
//! platform effects. A container is a promise about its content, not a check
//! of it: what to do with one that does not decode stays with the caller.
//!
//! Chromium (WebView2) and WebKit (WKWebView) both play MP3, WAV, AAC in an
//! M4A and FLAC. Ogg, Opus and WebM audio are left out: WebKit plays them only
//! on recent systems. So are AIFF, CAF, AMR and WMA, which Chromium does not
//! play, and raw ADTS AAC, whose header is barely more than a sync word.
const std = @import("std");

/// As many first bytes as recognizing any format takes.
pub const header_bytes = 12;

pub const Format = enum {
    mp3,
    wav,
    m4a,
    flac,

    pub fn mediaType(self: Format) []const u8 {
        return switch (self) {
            .mp3 => "audio/mpeg",
            .wav => "audio/wav",
            .m4a => "audio/mp4",
            .flac => "audio/flac",
        };
    }

    pub fn fromMediaType(text: []const u8) ?Format {
        for (std.enums.values(Format)) |format| if (std.mem.eql(u8, text, format.mediaType())) return format;
        return null;
    }
};

/// The format `header`, a file's first bytes, begins; null for anything else
/// and for a file too short to be any.
pub fn recognize(header: []const u8) ?Format {
    if (header.len < header_bytes) return null;
    if (std.mem.eql(u8, header[0..4], "fLaC")) return .flac;
    if (std.mem.eql(u8, header[0..4], "RIFF") and std.mem.eql(u8, header[8..12], "WAVE")) return .wav;
    if (std.mem.eql(u8, header[4..8], "ftyp") and std.mem.eql(u8, header[8..12], "M4A ")) return .m4a;
    if (id3(header[0..10]) or layer3Frame(header[0..4])) return .mp3;
    return null;
}

/// The header of an ID3v2.2, 2.3 or 2.4 tag, whose size is written in bytes
/// with their top bit clear. Text that begins with the same letters names no
/// such version.
fn id3(header: *const [10]u8) bool {
    if (!std.mem.eql(u8, header[0..3], "ID3") or header[3] < 2 or header[3] > 4 or header[4] == 0xff) return false;
    for (header[6..10]) |byte| if (byte & 0x80 != 0) return false;
    return true;
}

/// An MPEG audio frame header of Layer III with no reserved value in it, and
/// with a bit rate: a free one says nothing of the frame's length.
fn layer3Frame(header: *const [4]u8) bool {
    if (header[0] != 0xff or header[1] & 0xe0 != 0xe0) return false;
    const version: u2 = @truncate(header[1] >> 3);
    const layer: u2 = @truncate(header[1] >> 1);
    const bit_rate: u4 = @truncate(header[2] >> 4);
    const sample_rate: u2 = @truncate(header[2] >> 2);
    return version != 1 and layer == 1 and bit_rate != 0 and bit_rate != 15 and sample_rate != 3;
}

test "an audio file is recognized by its first bytes and nothing else is one" {
    const Case = struct { []const u8, ?Format };
    for ([_]Case{
        .{ "ID3\x04\x00\x00\x00\x00\x02\x01rest", .mp3 },
        .{ "\xff\xfb\x90\x64\x00\x00\x00\x00\x00\x00\x00\x00", .mp3 },
        // MPEG-2 and MPEG-2.5 frames, as speech at a low sample rate has.
        .{ "\xff\xf3\x84\xc4\x00\x00\x00\x00\x00\x00\x00\x00", .mp3 },
        .{ "\xff\xe3\x18\xc4\x00\x00\x00\x00\x00\x00\x00\x00", .mp3 },
        .{ "RIFF\x24\x00\x00\x00WAVEfmt ", .wav },
        .{ "\x00\x00\x00\x20ftypM4A \x00\x00\x00\x00", .m4a },
        .{ "fLaC\x00\x00\x00\x22\x10\x00\x10\x00", .flac },
        // Containers and streams only one of the engines plays.
        .{ "OggS\x00\x02\x00\x00\x00\x00\x00\x00", null },
        .{ "\x1a\x45\xdf\xa3\x01\x00\x00\x00\x00\x00\x00\x1f", null },
        .{ "FORM\x00\x00\x00\x24AIFFCOMM", null },
        .{ "caff\x00\x01\x00\x00desc", null },
        .{ "#!AMR\n\x3c\x91\x17\x16\xbe\x66", null },
        // ADTS AAC and MPEG Layer II share the sync word, not the layer.
        .{ "\xff\xf1\x50\x80\x02\x1f\xfc\x00\x00\x00\x00\x00", null },
        .{ "\xff\xfd\x90\x64\x00\x00\x00\x00\x00\x00\x00\x00", null },
        // A UTF-16 byte order mark, a JPEG, other RIFF and ISO files.
        .{ "\xff\xfea\x00b\x00c\x00d\x00e\x00", null },
        .{ "\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01", null },
        .{ "RIFF\x24\x00\x00\x00WEBPVP8 ", null },
        .{ "\x00\x00\x00\x20ftypisom\x00\x00\x02\x00", null },
        .{ "\x00\x00\x00\x20ftypM4V \x00\x00\x00\x00", null },
        // Reserved version, bit rate and sample rate; a free bit rate.
        .{ "\xff\xeb\x90\x64\x00\x00\x00\x00\x00\x00\x00\x00", null },
        .{ "\xff\xfb\xf0\x64\x00\x00\x00\x00\x00\x00\x00\x00", null },
        .{ "\xff\xfb\x9c\x64\x00\x00\x00\x00\x00\x00\x00\x00", null },
        .{ "\xff\xfb\x00\x64\x00\x00\x00\x00\x00\x00\x00\x00", null },
        // Text that begins like a tag, and tags that are none.
        .{ "ID3 tags are read from the file", null },
        .{ "ID3\xff\x00\x00\x00\x00\x02\x01rest", null },
        .{ "ID3\x04\x00\x00\x80\x00\x02\x01rest", null },
        .{ "ID3\x04\x00", null },
        .{ "", null },
    }) |case| {
        errdefer std.debug.print("header {x}\n", .{case[0]});
        try std.testing.expectEqual(case[1], recognize(case[0]));
    }
}

test "a media type names its format and no other does" {
    for (std.enums.values(Format)) |format| try std.testing.expectEqual(format, Format.fromMediaType(format.mediaType()).?);
    for ([_][]const u8{ "", "audio/ogg", "video/mp4", "AUDIO/MPEG" }) |text| try std.testing.expect(Format.fromMediaType(text) == null);
}
