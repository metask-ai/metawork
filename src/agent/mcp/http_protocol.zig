//! Dependency-free MCP Streamable HTTP request-header facts shared with
//! configuration validation. Runtime transport behavior remains in
//! `http.zig`.

const std = @import("std");

pub const HeaderName = struct {
    pub const accept = "Accept";
    pub const content_type = "Content-Type";
    pub const protocol_version = "MCP-Protocol-Version";
    pub const method = "Mcp-Method";
    pub const name = "Mcp-Name";
    pub const session_id = "Mcp-Session-Id";
};

pub const reserved_request_header_names = [_][]const u8{
    HeaderName.accept,
    HeaderName.content_type,
    HeaderName.protocol_version,
    HeaderName.session_id,
    HeaderName.method,
    HeaderName.name,
};

pub fn isReservedRequestHeader(name: []const u8) bool {
    inline for (reserved_request_header_names) |reserved|
        if (std.ascii.eqlIgnoreCase(name, reserved)) return true;
    return std.ascii.startsWithIgnoreCase(name, "Mcp-Param-");
}
