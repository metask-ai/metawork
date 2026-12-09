//! Pure outbound field rules and HTTP outcome facts (docs/architecture.md §3.8).
//! Any owner may import this contract. Application composes the HTTP engine.

const std = @import("std");

/// RFC 9110 §5.1 field-name (token).
pub fn validHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
        else => return false,
    };
    return true;
}

/// RFC 9110 §5.5 field-value, excluding surrounding optional whitespace.
pub fn validHeaderValue(value: []const u8) bool {
    if (std.mem.trim(u8, value, " \t").len != value.len) return false;
    for (value) |byte| if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return false;
    return true;
}

pub fn isEngineManagedHeader(name: []const u8) bool {
    for ([_][]const u8{ "Host", "Content-Length", "Transfer-Encoding", "Connection", "Keep-Alive", "TE", "Trailer", "Upgrade", "Proxy-Connection", "Accept-Encoding", "User-Agent" }) |managed| {
        if (std.ascii.eqlIgnoreCase(name, managed)) return true;
    }
    return false;
}

/// Where a call stopped.
pub const Phase = enum { admission, resolve, connect, tls, send, head, body, complete };

/// Why a call stopped. The data projection of the engine's error set, so a
/// domain owner can store and publish the reason without naming the engine.
pub const Cause = enum {
    invalid_request,
    dns_failed,
    connect_failed,
    tls_failed,
    write_failed,
    read_failed,
    invalid_response,
    response_too_large,
    out_of_memory,
    resource_limit,
    cancelled,
    deadline_exceeded,
};

/// Whether any byte of the request may have reached the server.
pub const Send = enum { not_sent, may_have_been_sent };

/// A failed call's typed facts: never a URL, host, address, header, body or
/// credential. The phase separates name resolution, connection, sending and
/// reading; the elapsed time separates a refused connection from a silent one.
pub const Diagnostic = struct {
    phase: Phase,
    cause: Cause,
    /// The whole call, from admission to the failure.
    elapsed_ms: u32,
};

comptime {
    // Structurally incapable of carrying text, so no caller can leak an
    // endpoint or a credential through a diagnostic.
    for (@typeInfo(Diagnostic).@"struct".fields) |field| switch (@typeInfo(field.type)) {
        .@"enum", .int => {},
        else => @compileError("Diagnostic fields must be typed facts, never text"),
    };
}
