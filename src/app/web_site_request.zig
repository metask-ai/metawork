//! The rules one request to a local web site is held to, and the response
//! heads it gets (docs/architecture.md, HTML 成果). Pure: the bytes of a
//! request head go in, a decision comes out; `web_site.zig` acts on it.
//!
//! The site serves one folder, or one file, on `127.0.0.1` to the
//! default browser and the Task panel's web pages, and guards it only
//! against other web pages (docs/product-architecture.md §4.3,
//! 打开文件和网页): the Host must be this listener, a request another site
//! starts is refused unless it is a top-level navigation, nothing answers
//! with CORS, and only the listed static types are served.
const std = @import("std");
const fs = @import("metawork_fs_contract");

/// The largest request head read; a longer one is refused.
pub const max_head_bytes = 32 * 1024;
/// The path part of a target, before decoding.
pub const max_path_bytes = 1024;
pub const max_depth = 32;
const index_name = "index.html";
/// What a decoded path may grow to: a directory request gains its index.
pub const max_decoded_bytes = max_path_bytes + 1 + index_name.len;

pub const Method = enum { get, head };

pub const Status = enum(u16) {
    ok = 200,
    partial_content = 206,
    bad_request = 400,
    forbidden = 403,
    not_found = 404,
    method_not_allowed = 405,
    range_not_satisfiable = 416,
    service_unavailable = 503,

    pub fn reason(self: Status) []const u8 {
        return switch (self) {
            .ok => "OK",
            .partial_content => "Partial Content",
            .bad_request => "Bad Request",
            .forbidden => "Forbidden",
            .not_found => "Not Found",
            .method_not_allowed => "Method Not Allowed",
            .range_not_satisfiable => "Range Not Satisfiable",
            .service_unavailable => "Service Unavailable",
        };
    }

    /// Whether the rules refused the request, rather than finding nothing
    /// to serve: what a stopped site counts.
    pub fn refusal(self: Status) bool {
        return switch (self) {
            .bad_request, .forbidden, .method_not_allowed => true,
            else => false,
        };
    }
};

/// A single byte range as the request wrote it.
pub const RangeSpec = union(enum) {
    /// `first-last`
    bounded: struct { first: u64, last: u64 },
    /// `first-`
    from: u64,
    /// `-length`
    suffix: u64,
};

pub const Request = struct {
    method: Method,
    /// The file below the site folder, decoded, `/`-separated. Every segment
    /// passed `validateName`; it lives in the caller's path storage.
    path: []const u8,
    range: ?RangeSpec,
    /// A page loads by it, rather than one asking for something it uses.
    loads_page: bool,
};

pub const Outcome = union(enum) {
    serve: Request,
    /// A file beside the only one a site serves, answered as one that is not
    /// there. Whether it is, nobody looks.
    beside,
    refuse: Status,
};

/// The site a request came to, as the rules know it.
pub const Site = struct {
    port: u16,
    /// Handed to a browser or a page yet; until then it answers 503.
    active: bool,
    /// The one file it serves; null when it serves its whole folder.
    only: ?[]const u8 = null,
};

/// What the rules decide for one request head.
pub fn judge(head: []const u8, site: Site, path_storage: *[max_decoded_bytes]u8) Outcome {
    if (!lineEndingsValid(head)) return .{ .refuse = .bad_request };
    const parsed = std.http.Server.Request.Head.parse(head) catch |err| return .{ .refuse = switch (err) {
        error.UnknownHttpMethod => .method_not_allowed,
        else => .bad_request,
    } };
    // A request that carries a body, or waits to be asked for one, is never
    // read on: answering it outright means no `100 Continue` goes out.
    if (parsed.expect != null or (parsed.content_length orelse 0) != 0 or
        parsed.transfer_encoding != .none or parsed.transfer_compression != .identity)
        return .{ .refuse = .bad_request };
    var headers: Headers = .{};
    headers.collect(head);
    if (!headers.hostIs(site.port)) return .{ .refuse = .bad_request };
    const method: Method = switch (parsed.method) {
        .GET => .get,
        .HEAD => .head,
        else => return .{ .refuse = .method_not_allowed },
    };
    if (!headers.fetchAllowed()) return .{ .refuse = .forbidden };
    if (!site.active) return .{ .refuse = .service_unavailable };
    const path = switch (decodeTarget(parsed.target, path_storage)) {
        .path => |value| value,
        .malformed => return .{ .refuse = .bad_request },
        .not_found => return .{ .refuse = .not_found },
    };
    // The decoded name, whole and to the letter: no other spelling of it,
    // and nothing beside it.
    if (site.only) |name| if (!std.mem.eql(u8, path, name)) {
        // A browser asks for this one by itself.
        return if (std.mem.eql(u8, path, "favicon.ico")) .{ .refuse = .not_found } else .beside;
    };
    return .{
        .serve = .{
            .method = method,
            .path = path,
            .range = if (method == .get and headers.range_count == 1 and !headers.if_range) parseRange(headers.range) else null,
            // A browser that does not say takes the one file for its page.
            .loads_page = headers.loadsPage() orelse (site.only != null),
        },
    };
}

/// Every line ends in CRLF and the head ends in an empty line. A bare CR or
/// LF is refused before anything splits the head.
fn lineEndingsValid(head: []const u8) bool {
    if (!std.mem.endsWith(u8, head, "\r\n\r\n")) return false;
    for (head, 0..) |byte, index| switch (byte) {
        '\r' => if (index + 1 >= head.len or head[index + 1] != '\n') return false,
        '\n' => if (index == 0 or head[index - 1] != '\r') return false,
        else => {},
    };
    return true;
}

const Headers = struct {
    host: []const u8 = "",
    host_count: usize = 0,
    fetch_site: ?[]const u8 = null,
    fetch_mode: ?[]const u8 = null,
    fetch_dest: ?[]const u8 = null,
    fetch_repeated: bool = false,
    range: []const u8 = "",
    range_count: usize = 0,
    if_range: bool = false,

    fn collect(self: *Headers, head: []const u8) void {
        var lines = std.mem.splitSequence(u8, head[0 .. head.len - 4], "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "host")) {
                self.host = value;
                self.host_count += 1;
            } else if (std.ascii.eqlIgnoreCase(name, "sec-fetch-site")) {
                self.fetch_repeated = self.fetch_repeated or self.fetch_site != null;
                self.fetch_site = value;
            } else if (std.ascii.eqlIgnoreCase(name, "sec-fetch-mode")) {
                self.fetch_repeated = self.fetch_repeated or self.fetch_mode != null;
                self.fetch_mode = value;
            } else if (std.ascii.eqlIgnoreCase(name, "sec-fetch-dest")) {
                self.fetch_repeated = self.fetch_repeated or self.fetch_dest != null;
                self.fetch_dest = value;
            } else if (std.ascii.eqlIgnoreCase(name, "range")) {
                self.range = value;
                self.range_count += 1;
            } else if (std.ascii.eqlIgnoreCase(name, "if-range")) {
                self.if_range = true;
            }
        }
    }

    /// Exactly one Host, naming this listener exactly: a page reached
    /// through another name (DNS rebinding among them) is not served.
    fn hostIs(self: *const Headers, port: u16) bool {
        if (self.host_count != 1) return false;
        var buffer: [loopback_host.len + 6]u8 = undefined;
        const expected = std.fmt.bufPrint(&buffer, loopback_host ++ ":{d}", .{port}) catch unreachable;
        return std.mem.eql(u8, self.host, expected);
    }

    /// Fetch Metadata: what this site's own pages ask for, and what the
    /// user opens directly, is served; what another site asks for is not,
    /// except a top-level navigation, which hands the other site nothing.
    /// Every other port on this machine is the same site, so `same-site`
    /// is refused too. A browser that sends none of this is let through.
    fn fetchAllowed(self: *const Headers) bool {
        if (self.fetch_repeated) return false;
        const site = self.fetch_site orelse return true;
        if (std.mem.eql(u8, site, "same-origin") or std.mem.eql(u8, site, "none")) return true;
        const mode = self.fetch_mode orelse return false;
        if (!std.mem.eql(u8, mode, "navigate")) return false;
        const dest = self.fetch_dest orelse return true;
        return std.mem.eql(u8, dest, "document");
    }

    /// Whether a page of its own loads by this request; null from a browser
    /// that sends no Fetch Metadata.
    fn loadsPage(self: *const Headers) ?bool {
        const mode = self.fetch_mode orelse return null;
        if (!std.mem.eql(u8, mode, "navigate")) return false;
        return std.mem.eql(u8, self.fetch_dest orelse return true, "document");
    }
};

pub const loopback_host = "127.0.0.1";

const Decoded = union(enum) {
    path: []const u8,
    malformed,
    not_found,
};

/// The target's path, split on its own `/` and each segment decoded once.
/// A directory (the path ends in `/`) is its `index.html`.
fn decodeTarget(target: []const u8, storage: *[max_decoded_bytes]u8) Decoded {
    if (target.len == 0 or target[0] != '/') return .malformed;
    const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
    if (path.len > max_path_bytes or std.mem.indexOfScalar(u8, path, '#') != null) return .malformed;
    var length: usize = 0;
    var depth: usize = 0;
    var segments = std.mem.splitScalar(u8, path[1..], '/');
    var name: []const u8 = "";
    while (segments.next()) |raw| {
        depth += 1;
        if (depth > max_depth) return .not_found;
        if (length != 0) {
            storage[length] = '/';
            length += 1;
        }
        const start = length;
        if (raw.len == 0) {
            // Only the last segment may be empty: it names a directory.
            if (segments.peek() != null) return .not_found;
            @memcpy(storage[length..][0..index_name.len], index_name);
            length += index_name.len;
        } else {
            length += decodeSegment(raw, storage[length..]) orelse return .malformed;
        }
        name = storage[start..length];
        if (!segmentAllowed(name)) return .not_found;
    }
    if (mimeType(name) == null) return .not_found;
    return .{ .path = storage[0..length] };
}

/// The file a page at `target` shows, named below its site's folder; null
/// when the target names none a site would serve.
pub fn fileNamed(target: []const u8, storage: *[max_decoded_bytes]u8) ?[]const u8 {
    return switch (decodeTarget(target[0 .. std.mem.indexOfScalar(u8, target, '#') orelse target.len], storage)) {
        .path => |path| path,
        .malformed, .not_found => null,
    };
}

/// Strict percent-decoding: `%` takes exactly two hex digits.
fn decodeSegment(raw: []const u8, out: []u8) ?usize {
    var read: usize = 0;
    var written: usize = 0;
    while (read < raw.len) : (written += 1) {
        if (raw[read] != '%') {
            out[written] = raw[read];
            read += 1;
            continue;
        }
        if (read + 2 >= raw.len) return null;
        const high = std.fmt.charToDigit(raw[read + 1], 16) catch return null;
        const low = std.fmt.charToDigit(raw[read + 2], 16) catch return null;
        out[written] = high * 16 + low;
        read += 3;
    }
    return written;
}

/// One name a site serves: a valid directory entry name on both platforms
/// (no separator, device name, short-name alias, reserved character or
/// trailing dot) that does not start with a dot.
fn segmentAllowed(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    return fs.validateName(name) == null;
}

/// Whether a request for the file `name` in a site's folder would be served.
pub fn entryAllowed(name: []const u8) bool {
    return segmentAllowed(name) and mimeType(name) != null;
}

/// The URL a site's entry page is opened at: `name` is the HTML file in the
/// site folder. Null when the name breaks the rules a request for it would
/// be held to: the browser would only get a 404.
pub fn entryUrl(port: u16, name: []const u8, out: []u8) ?[]const u8 {
    if (!entryAllowed(name)) return null;
    var writer = std.Io.Writer.fixed(out);
    writer.print("http://" ++ loopback_host ++ ":{d}/", .{port}) catch return null;
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~') {
            writer.writeByte(byte) catch return null;
        } else {
            writer.print("%{X:0>2}", .{byte}) catch return null;
        }
    }
    return writer.buffered();
}

/// The one list of types a site serves, each with its one media type. A
/// type not listed is not served.
const mime_types = [_]struct { []const u8, []const u8 }{
    .{ "html", "text/html" },
    .{ "htm", "text/html" },
    .{ "js", "text/javascript" },
    .{ "mjs", "text/javascript" },
    .{ "css", "text/css" },
    .{ "json", "application/json" },
    .{ "map", "application/json" },
    .{ "webmanifest", "application/manifest+json" },
    .{ "wasm", "application/wasm" },
    .{ "svg", "image/svg+xml" },
    .{ "png", "image/png" },
    .{ "jpg", "image/jpeg" },
    .{ "jpeg", "image/jpeg" },
    .{ "gif", "image/gif" },
    .{ "webp", "image/webp" },
    .{ "avif", "image/avif" },
    .{ "ico", "image/x-icon" },
    .{ "bmp", "image/bmp" },
    .{ "woff", "font/woff" },
    .{ "woff2", "font/woff2" },
    .{ "ttf", "font/ttf" },
    .{ "otf", "font/otf" },
    .{ "mp3", "audio/mpeg" },
    .{ "wav", "audio/wav" },
    .{ "ogg", "audio/ogg" },
    .{ "oga", "audio/ogg" },
    .{ "m4a", "audio/mp4" },
    .{ "aac", "audio/aac" },
    .{ "flac", "audio/flac" },
    .{ "opus", "audio/ogg" },
    .{ "mp4", "video/mp4" },
    .{ "m4v", "video/mp4" },
    .{ "webm", "video/webm" },
    .{ "mov", "video/quicktime" },
    // Plain text has no way to say its encoding; what MetaWork's Agent
    // writes is UTF-8.
    .{ "txt", "text/plain; charset=utf-8" },
    .{ "csv", "text/csv; charset=utf-8" },
    .{ "tsv", "text/tab-separated-values; charset=utf-8" },
    .{ "xml", "application/xml" },
    .{ "geojson", "application/geo+json" },
    .{ "pdf", "application/pdf" },
    .{ "gltf", "model/gltf+json" },
    .{ "glb", "model/gltf-binary" },
};

/// By the last extension, ignoring ASCII case.
pub fn mimeType(name: []const u8) ?[]const u8 {
    const extension = std.fs.path.extension(name);
    if (extension.len < 2) return null;
    for (mime_types) |entry| if (std.ascii.eqlIgnoreCase(extension[1..], entry[0])) return entry[1];
    return null;
}

pub fn isHtml(name: []const u8) bool {
    const media = mimeType(name) orelse return false;
    return std.mem.eql(u8, media, "text/html");
}

/// A Range header with one range in bytes; anything else (several ranges,
/// another unit, bad syntax) is ignored and the whole file is sent.
fn parseRange(value: []const u8) ?RangeSpec {
    const unit = "bytes=";
    if (value.len < unit.len or !std.ascii.eqlIgnoreCase(value[0..unit.len], unit)) return null;
    const spec = std.mem.trim(u8, value[unit.len..], " \t");
    if (std.mem.indexOfScalar(u8, spec, ',') != null) return null;
    const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return null;
    const first_text = spec[0..dash];
    const last_text = spec[dash + 1 ..];
    if (first_text.len == 0) return .{ .suffix = parseDigits(last_text) orelse return null };
    const first = parseDigits(first_text) orelse return null;
    if (last_text.len == 0) return .{ .from = first };
    const last = parseDigits(last_text) orelse return null;
    if (last < first) return null;
    return .{ .bounded = .{ .first = first, .last = last } };
}

fn parseDigits(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(u64, text, 10) catch null;
}

pub const RangeOutcome = union(enum) {
    full,
    /// Inclusive.
    partial: struct { first: u64, last: u64 },
    unsatisfiable,
};

pub fn resolveRange(spec: RangeSpec, size: u64) RangeOutcome {
    switch (spec) {
        .bounded => |bounded| {
            if (bounded.first >= size) return .unsatisfiable;
            return .{ .partial = .{ .first = bounded.first, .last = @min(bounded.last, size - 1) } };
        },
        .from => |first| {
            if (first >= size) return .unsatisfiable;
            return .{ .partial = .{ .first = first, .last = size - 1 } };
        },
        .suffix => |length| {
            if (length == 0 or size == 0) return .unsatisfiable;
            return .{ .partial = .{ .first = size - @min(length, size), .last = size - 1 } };
        },
    }
}

pub const ResponseHead = struct {
    status: Status,
    content_type: []const u8,
    content_length: u64,
    /// Whether the body is an HTML page, which only this site may frame.
    html: bool = false,
    /// Whether the browser may keep a copy, which it asks about each time.
    /// What a passing address served is never asked for there again.
    stored: bool = true,
    content_range: ?struct { first: u64, last: u64, size: u64 } = null,
    /// The size of the file a range could not be served from.
    unsatisfied_size: ?u64 = null,
    accept_ranges: bool = false,
};

/// The head of every response a site sends. No CORS header is ever sent.
pub fn writeHead(writer: *std.Io.Writer, head: ResponseHead) std.Io.Writer.Error!void {
    try writer.print("HTTP/1.1 {d} {s}\r\n", .{ @intFromEnum(head.status), head.status.reason() });
    try writer.print("Content-Type: {s}\r\nContent-Length: {d}\r\n", .{ head.content_type, head.content_length });
    try writer.writeAll("X-Content-Type-Options: nosniff\r\nCross-Origin-Resource-Policy: same-origin\r\n");
    const success = head.status == .ok or head.status == .partial_content;
    try writer.writeAll(if (success and head.stored) "Cache-Control: no-cache\r\n" else "Cache-Control: no-store\r\n");
    if (head.html) try writer.writeAll("Content-Security-Policy: frame-ancestors 'self'\r\n");
    if (head.accept_ranges) try writer.writeAll("Accept-Ranges: bytes\r\n");
    if (head.status == .method_not_allowed) try writer.writeAll("Allow: GET, HEAD\r\n");
    if (head.content_range) |range| try writer.print("Content-Range: bytes {d}-{d}/{d}\r\n", .{ range.first, range.last, range.size });
    if (head.unsatisfied_size) |size| try writer.print("Content-Range: bytes */{d}\r\n", .{size});
    try writer.writeAll("Connection: close\r\n\r\n");
}

/// The fixed text of an error response: it never repeats the request.
pub fn errorBody(status: Status) []const u8 {
    return switch (status) {
        .ok, .partial_content => unreachable,
        .bad_request => "Bad Request\n",
        .forbidden => "Forbidden\n",
        .not_found => "Not Found\n",
        .method_not_allowed => "Method Not Allowed\n",
        .range_not_satisfiable => "Range Not Satisfiable\n",
        .service_unavailable => "Service Unavailable\n",
    };
}

pub fn errorHead(status: Status) ResponseHead {
    return .{ .status = status, .content_type = "text/plain; charset=utf-8", .content_length = errorBody(status).len };
}

const testing = std.testing;

fn headFor(comptime request_line: []const u8, comptime extra: []const u8) []const u8 {
    return request_line ++ "\r\nHost: 127.0.0.1:20001\r\n" ++ extra ++ "\r\n";
}

fn judged(head: []const u8) Outcome {
    const Storage = struct {
        var path: [max_decoded_bytes]u8 = undefined;
    };
    return judge(head, .{ .port = 20001, .active = true }, &Storage.path);
}

fn expectRefused(status: Status, head: []const u8) !void {
    const outcome = judged(head);
    switch (outcome) {
        .refuse => |actual| try testing.expectEqual(status, actual),
        .beside => return error.TestUnexpectedResult,
        .serve => |request| {
            std.debug.print("served {s} for {s}\n", .{ request.path, head });
            return error.TestUnexpectedResult;
        },
    }
}

fn expectServed(path: []const u8, head: []const u8) !Request {
    switch (judged(head)) {
        .serve => |request| {
            try testing.expectEqualStrings(path, request.path);
            return request;
        },
        .beside => return error.TestUnexpectedResult,
        .refuse => |status| {
            std.debug.print("refused {d} for {s}\n", .{ @intFromEnum(status), head });
            return error.TestUnexpectedResult;
        },
    }
}

test "web site request: Host is exactly this listener, once" {
    _ = try expectServed("index.html", headFor("GET / HTTP/1.1", ""));
    try expectRefused(.bad_request, "GET / HTTP/1.1\r\n\r\n");
    try expectRefused(.bad_request, "GET / HTTP/1.1\r\nHost: 127.0.0.1:20002\r\n\r\n");
    try expectRefused(.bad_request, "GET / HTTP/1.1\r\nHost: localhost:20001\r\n\r\n");
    try expectRefused(.bad_request, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    try expectRefused(.bad_request, "GET / HTTP/1.1\r\nHost: evil.example:20001\r\n\r\n");
    try expectRefused(.bad_request, headFor("GET / HTTP/1.1", "Host: 127.0.0.1:20001\r\n"));
    // A bare line feed is not a line ending.
    try expectRefused(.bad_request, "GET / HTTP/1.1\nHost: 127.0.0.1:20001\n\n");
    try expectRefused(.bad_request, "GET / HTTP/1.1\r\nHost: 127.0.0.1:20001\r\nX: a\rb\r\n\r\n");
}

test "web site request: only GET and HEAD, and never a body" {
    try testing.expectEqual(Method.head, (try expectServed("a.html", headFor("HEAD /a.html HTTP/1.1", ""))).method);
    for ([_][]const u8{
        headFor("POST /a.html HTTP/1.1", ""),
        headFor("PUT /a.html HTTP/1.1", ""),
        headFor("OPTIONS /a.html HTTP/1.1", ""),
        headFor("DELETE /a.html HTTP/1.1", ""),
    }) |head| try expectRefused(.method_not_allowed, head);
    try expectRefused(.method_not_allowed, headFor("BREW /a.html HTTP/1.1", ""));
    try expectRefused(.bad_request, headFor("GET /a.html HTTP/1.1", "Content-Length: 4\r\n"));
    try expectRefused(.bad_request, headFor("GET /a.html HTTP/1.1", "Transfer-Encoding: chunked\r\n"));
    try expectRefused(.bad_request, headFor("GET /a.html HTTP/1.1", "Expect: 100-continue\r\n"));
    try expectRefused(.bad_request, headFor("GET /a.html HTTP/1.1", "Content-Encoding: gzip\r\n"));
    _ = try expectServed("a.html", headFor("GET /a.html HTTP/1.1", "Content-Length: 0\r\n"));
}

test "web site request: another site's page gets nothing but a top-level navigation" {
    for ([_][]const u8{
        "",
        "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: cors\r\nSec-Fetch-Dest: empty\r\n",
        "Sec-Fetch-Site: none\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\n",
        "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\n",
        "Sec-Fetch-Site: same-site\r\nSec-Fetch-Mode: navigate\r\n",
        "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: same-origin\r\nSec-Fetch-Dest: serviceworker\r\n",
    }) |extra| {
        const head = try std.mem.concat(testing.allocator, u8, &.{ "GET /a.html HTTP/1.1\r\nHost: 127.0.0.1:20001\r\n", extra, "\r\n" });
        defer testing.allocator.free(head);
        _ = try expectServed("a.html", head);
    }
    for ([_][]const u8{
        "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: script\r\n",
        "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: cors\r\nSec-Fetch-Dest: empty\r\n",
        "Sec-Fetch-Site: same-site\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: image\r\n",
        // A frame is a navigation, but not a top-level one.
        "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: iframe\r\n",
        "Sec-Fetch-Site: cross-site\r\n",
        "Sec-Fetch-Site: something-new\r\nSec-Fetch-Mode: cors\r\n",
        "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Site: cross-site\r\n",
    }) |extra| {
        const head = try std.mem.concat(testing.allocator, u8, &.{ "GET /a.html HTTP/1.1\r\nHost: 127.0.0.1:20001\r\n", extra, "\r\n" });
        defer testing.allocator.free(head);
        try expectRefused(.forbidden, head);
    }
}

test "web site request: a site not yet handed to the browser answers 503" {
    var storage: [max_decoded_bytes]u8 = undefined;
    try testing.expectEqual(Outcome{ .refuse = .service_unavailable }, judge(headFor("GET /a.html HTTP/1.1", ""), .{ .port = 20001, .active = false }, &storage));
    // The rules that hold for any request still come first.
    try testing.expectEqual(Outcome{ .refuse = .bad_request }, judge("GET /a.html HTTP/1.1\r\n\r\n", .{ .port = 20001, .active = false }, &storage));
}

test "web site request: a site of one file serves that name to the letter and nothing beside it" {
    var storage: [max_decoded_bytes]u8 = undefined;
    const site: Site = .{ .port = 20001, .active = true, .only = "季报 A.html" };
    for ([_][]const u8{
        "GET /%E5%AD%A3%E6%8A%A5%20A.html HTTP/1.1",
        "GET /%e5%ad%a3%e6%8a%a5%20%41.html?v=2 HTTP/1.1",
    }) |line| {
        const head = try std.mem.concat(testing.allocator, u8, &.{ line, "\r\nHost: 127.0.0.1:20001\r\n\r\n" });
        defer testing.allocator.free(head);
        try testing.expectEqualStrings("季报 A.html", judge(head, site, &storage).serve.path);
    }
    for ([_][]const u8{
        "/",
        "/index.html",
        "/style.css",
        "/data.json",
        "/%E5%AD%A3%E6%8A%A5%20B.html",
        "/%E5%AD%A3%E6%8A%A5%20a.html",
        "/%E5%AD%A3%E6%8A%A5%20A.HTML",
        "/%E5%AD%A3%E6%8A%A5%20A.html/",
        "/sub/%E5%AD%A3%E6%8A%A5%20A.html",
        "/../%E5%AD%A3%E6%8A%A5%20A.html",
        "/%2E%2E/%E5%AD%A3%E6%8A%A5%20A.html",
    }) |target| {
        const head = try std.mem.concat(testing.allocator, u8, &.{ "GET ", target, " HTTP/1.1\r\nHost: 127.0.0.1:20001\r\n\r\n" });
        defer testing.allocator.free(head);
        switch (judge(head, site, &storage)) {
            .beside => {},
            .refuse => |status| try testing.expectEqual(.not_found, status),
            .serve => return error.TestUnexpectedResult,
        }
    }
}

test "web site request: a one-file site tells what its page asks for beside it from what the browser does" {
    var storage: [max_decoded_bytes]u8 = undefined;
    const site: Site = .{ .port = 20001, .active = true, .only = "A.html" };
    const image = "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: image\r\n";
    const navigation = "Sec-Fetch-Site: none\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\n";
    const frame = "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: iframe\r\n";
    for ([_][]const u8{
        headFor("GET /img/%E5%9B%BE%201.png HTTP/1.1", image),
        headFor("GET /b.html HTTP/1.1", frame),
        headFor("GET /b.html HTTP/1.1", navigation),
        headFor("GET /b.css HTTP/1.1", ""),
    }) |head| try testing.expectEqual(Outcome.beside, judge(head, site, &storage));
    // The browser's own request, and what no site would serve.
    for ([_][]const u8{
        headFor("GET /favicon.ico HTTP/1.1", image),
        headFor("GET /report.docx HTTP/1.1", image),
        headFor("GET /.well-known/a.json HTTP/1.1", image),
    }) |head| try testing.expectEqual(Outcome{ .refuse = .not_found }, judge(head, site, &storage));
    // The file itself: loaded as a page, or asked for by one.
    try testing.expect(judge(headFor("GET /A.html HTTP/1.1", navigation), site, &storage).serve.loads_page);
    try testing.expect(judge(headFor("GET /A.html HTTP/1.1", ""), site, &storage).serve.loads_page);
    try testing.expect(!judge(headFor("GET /A.html HTTP/1.1", "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: cors\r\nSec-Fetch-Dest: empty\r\n"), site, &storage).serve.loads_page);
}

test "web site request: a page's address names its file, whatever follows the path" {
    var storage: [max_decoded_bytes]u8 = undefined;
    try testing.expectEqualStrings("docs/季报 A.html", fileNamed("/docs/%E5%AD%A3%E6%8A%A5%20A.html?v=2#top", &storage).?);
    try testing.expectEqualStrings("index.html", fileNamed("/#/settings", &storage).?);
    for ([_][]const u8{ "/settings", "/.secret.html", "/%2E%2E/a.html", "", "a.html" }) |target|
        try testing.expectEqual(@as(?[]const u8, null), fileNamed(target, &storage));
}

test "web site request: paths decode once, segment by segment, and stay below the folder" {
    _ = try expectServed("index.html", headFor("GET / HTTP/1.1", ""));
    _ = try expectServed("index.html", headFor("GET /?v=1 HTTP/1.1", ""));
    _ = try expectServed("sub/index.html", headFor("GET /sub/ HTTP/1.1", ""));
    _ = try expectServed("sub/app.js", headFor("GET /sub/app.js?x=/../y HTTP/1.1", ""));
    _ = try expectServed("中文 页面.html", headFor("GET /%E4%B8%AD%E6%96%87%20%E9%A1%B5%E9%9D%A2.html HTTP/1.1", ""));
    // Decoded once: an encoded percent stays a percent in the name.
    _ = try expectServed("a%2F.html", headFor("GET /a%252F.html HTTP/1.1", ""));
    _ = try expectServed("a+b.css", headFor("GET /a+b.css HTTP/1.1", ""));
    for ([_][]const u8{
        headFor("GET /a%2Fb.html HTTP/1.1", ""),
        headFor("GET /a%5Cb.html HTTP/1.1", ""),
        headFor("GET /../a.html HTTP/1.1", ""),
        headFor("GET /%2E%2E/a.html HTTP/1.1", ""),
        headFor("GET /./a.html HTTP/1.1", ""),
        headFor("GET /sub//a.html HTTP/1.1", ""),
        headFor("GET /.git/config.html HTTP/1.1", ""),
        headFor("GET /.env.json HTTP/1.1", ""),
        headFor("GET /CON.html HTTP/1.1", ""),
        headFor("GET /com%C2%B9.html HTTP/1.1", ""),
        headFor("GET /lpt1/a.html HTTP/1.1", ""),
        headFor("GET /a.html. HTTP/1.1", ""),
        headFor("GET /a.html%20 HTTP/1.1", ""),
        headFor("GET /PROGRA~1/a.html HTTP/1.1", ""),
        headFor("GET /a:b.html HTTP/1.1", ""),
        headFor("GET /a%00.html HTTP/1.1", ""),
        headFor("GET /a%FF.html HTTP/1.1", ""),
        // Not a listed type.
        headFor("GET /report.docx HTTP/1.1", ""),
        headFor("GET /data.db HTTP/1.1", ""),
        headFor("GET /README HTTP/1.1", ""),
        headFor("GET /sub HTTP/1.1", ""),
    }) |head| try expectRefused(.not_found, head);
    for ([_][]const u8{
        headFor("GET /a%2.html HTTP/1.1", ""),
        headFor("GET /a%G0.html HTTP/1.1", ""),
        headFor("GET /a% HTTP/1.1", ""),
        headFor("GET * HTTP/1.1", ""),
        headFor("GET http://127.0.0.1:20001/a.html HTTP/1.1", ""),
        headFor("GET /a.html#x HTTP/1.1", ""),
    }) |head| try expectRefused(.bad_request, head);
    // Length and depth are bounded.
    const deep = "/a" ** 32 ++ "/b.html";
    try expectRefused(.not_found, headFor("GET " ++ deep ++ " HTTP/1.1", ""));
    _ = try expectServed(("a/" ** 31) ++ "b.html", headFor("GET " ++ ("/a" ** 31) ++ "/b.html HTTP/1.1", ""));
    const long = "/" ++ "a" ** max_path_bytes ++ ".html";
    try expectRefused(.bad_request, headFor("GET " ++ long ++ " HTTP/1.1", ""));
}

test "web site request: the entry URL encodes what a request for it decodes" {
    var buffer: [512]u8 = undefined;
    var storage: [max_decoded_bytes]u8 = undefined;
    for ([_][]const u8{ "index.html", "巡检 清单#1%.html", "a+b&c=d;e'f(g).htm", "Report Q1.HTML" }) |name| {
        const url = entryUrl(20001, name, &buffer).?;
        const prefix = "http://127.0.0.1:20001";
        try testing.expect(std.mem.startsWith(u8, url, prefix ++ "/"));
        for (url[prefix.len..]) |byte| try testing.expect(byte > 0x20 and byte < 0x7f and byte != '#' and byte != '?');
        const head = try std.fmt.allocPrint(testing.allocator, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:20001\r\n\r\n", .{url[prefix.len..]});
        defer testing.allocator.free(head);
        switch (judge(head, .{ .port = 20001, .active = true }, &storage)) {
            .serve => |request| try testing.expectEqualStrings(name, request.path),
            .beside, .refuse => return error.TestUnexpectedResult,
        }
    }
    for ([_][]const u8{ ".hidden.html", "CON.html", "a.docx", "a.html.", "a/b.html", "" }) |name|
        try testing.expectEqual(@as(?[]const u8, null), entryUrl(20001, name, &buffer));
}

test "web site request: one byte range, or the whole file" {
    const Case = struct { header: []const u8, spec: ?RangeSpec };
    for ([_]Case{
        .{ .header = "Range: bytes=0-99\r\n", .spec = .{ .bounded = .{ .first = 0, .last = 99 } } },
        .{ .header = "Range: bytes=100-\r\n", .spec = .{ .from = 100 } },
        .{ .header = "Range: bytes=-500\r\n", .spec = .{ .suffix = 500 } },
        .{ .header = "Range: BYTES=1-2\r\n", .spec = .{ .bounded = .{ .first = 1, .last = 2 } } },
        .{ .header = "Range: bytes=0-1,4-5\r\n", .spec = null },
        .{ .header = "Range: bytes=5-1\r\n", .spec = null },
        .{ .header = "Range: items=0-1\r\n", .spec = null },
        .{ .header = "Range: bytes=a-b\r\n", .spec = null },
        .{ .header = "Range: bytes=-\r\n", .spec = null },
        .{ .header = "Range: bytes=0-1\r\nIf-Range: \"x\"\r\n", .spec = null },
        .{ .header = "Range: bytes=0-1\r\nRange: bytes=2-3\r\n", .spec = null },
        .{ .header = "Range: bytes=99999999999999999999-\r\n", .spec = null },
    }) |case| {
        const head = try std.mem.concat(testing.allocator, u8, &.{ "GET /v.mp4 HTTP/1.1\r\nHost: 127.0.0.1:20001\r\n", case.header, "\r\n" });
        defer testing.allocator.free(head);
        try testing.expectEqual(case.spec, (try expectServed("v.mp4", head)).range);
    }
    // HEAD never reads a body, so it never takes a range.
    try testing.expectEqual(@as(?RangeSpec, null), (try expectServed("v.mp4", headFor("HEAD /v.mp4 HTTP/1.1", "Range: bytes=0-1\r\n"))).range);

    try testing.expectEqual(RangeOutcome{ .partial = .{ .first = 0, .last = 9 } }, resolveRange(.{ .bounded = .{ .first = 0, .last = 99 } }, 10));
    try testing.expectEqual(RangeOutcome{ .partial = .{ .first = 4, .last = 9 } }, resolveRange(.{ .from = 4 }, 10));
    try testing.expectEqual(RangeOutcome{ .partial = .{ .first = 0, .last = 9 } }, resolveRange(.{ .suffix = 50 }, 10));
    try testing.expectEqual(RangeOutcome{ .partial = .{ .first = 7, .last = 9 } }, resolveRange(.{ .suffix = 3 }, 10));
    try testing.expectEqual(RangeOutcome.unsatisfiable, resolveRange(.{ .from = 10 }, 10));
    try testing.expectEqual(RangeOutcome.unsatisfiable, resolveRange(.{ .bounded = .{ .first = 10, .last = 20 } }, 10));
    try testing.expectEqual(RangeOutcome.unsatisfiable, resolveRange(.{ .suffix = 0 }, 10));
    try testing.expectEqual(RangeOutcome.unsatisfiable, resolveRange(.{ .suffix = 1 }, 0));
}

test "web site request: response heads carry the fixed protections and no CORS" {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeHead(&writer, .{ .status = .ok, .content_type = mimeType("a.html").?, .content_length = 5, .html = isHtml("a.html"), .accept_ranges = true });
    const page = writer.buffered();
    for ([_][]const u8{
        "HTTP/1.1 200 OK\r\n",
        "Content-Type: text/html\r\n",
        "Content-Length: 5\r\n",
        "X-Content-Type-Options: nosniff\r\n",
        "Cross-Origin-Resource-Policy: same-origin\r\n",
        "Cache-Control: no-cache\r\n",
        "Content-Security-Policy: frame-ancestors 'self'\r\n",
        "Accept-Ranges: bytes\r\n",
        "Connection: close\r\n\r\n",
    }) |line| try testing.expect(std.mem.indexOf(u8, page, line) != null);
    try testing.expect(std.ascii.indexOfIgnoreCase(page, "access-control") == null);

    writer = std.Io.Writer.fixed(&buffer);
    try writeHead(&writer, .{ .status = .ok, .content_type = mimeType("a.js").?, .content_length = 1 });
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "Content-Security-Policy") == null);
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "Content-Type: text/javascript\r\n") != null);

    // What a passing address serves is not kept behind it.
    writer = std.Io.Writer.fixed(&buffer);
    try writeHead(&writer, .{ .status = .ok, .content_type = mimeType("a.pdf").?, .content_length = 1, .stored = false });
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "Content-Type: application/pdf\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "Cache-Control: no-store\r\n") != null);

    writer = std.Io.Writer.fixed(&buffer);
    try writeHead(&writer, errorHead(.method_not_allowed));
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "Allow: GET, HEAD\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "Cache-Control: no-store\r\n") != null);

    writer = std.Io.Writer.fixed(&buffer);
    try writeHead(&writer, .{ .status = .range_not_satisfiable, .content_type = "text/plain; charset=utf-8", .content_length = 0, .unsatisfied_size = 10 });
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "Content-Range: bytes */10\r\n") != null);

    writer = std.Io.Writer.fixed(&buffer);
    try writeHead(&writer, .{ .status = .partial_content, .content_type = "video/mp4", .content_length = 2, .content_range = .{ .first = 3, .last = 4, .size = 10 }, .accept_ranges = true });
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "HTTP/1.1 206 Partial Content\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), "Content-Range: bytes 3-4/10\r\n") != null);
}

test "web site request: the listed types and their one media type" {
    try testing.expectEqualStrings("text/javascript", mimeType("a.mjs").?);
    try testing.expectEqualStrings("text/javascript", mimeType("A.JS").?);
    try testing.expectEqualStrings("application/manifest+json", mimeType("app.webmanifest").?);
    for ([_][]const u8{ "a.exe", "a.docx", "a.sqlite", "a.md", "a.ts", "a", ".html", "a.php", "a.svgz" }) |name|
        try testing.expectEqual(@as(?[]const u8, null), mimeType(name));
    try testing.expect(isHtml("a.htm"));
    try testing.expect(!isHtml("a.svg"));
}
