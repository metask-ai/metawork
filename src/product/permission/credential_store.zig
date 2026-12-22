//! Detects shell commands that reach OS credential stores (macOS Keychain,
//! Linux Secret Service, Windows Credential Manager).
//!
//! A `Bash` command matching a MetaWork sensitive-word routing rule runs
//! unasked in `full_access` unless it also reaches one of these stores (for
//! example `ls ~/.ssh && security find-generic-password -w`). AgentCore itself
//! asks in `full_access` only about a command that would write a stored
//! password into a file or export a keychain; it names that in the request's
//! `reason`, which Product honours next to this check.

const std = @import("std");

const direct_markers = [_][]const u8{
    "find-generic-password",
    "find-internet-password",
    "dump-keychain",
    "secret-tool",
};

const security_subcommands = [_][]const u8{
    "find-generic-password",
    "find-internet-password",
    "dump-keychain",
    "export",
};

const windows_markers = [_][]const u8{
    "Get-StoredCredential",
    "CredentialManager",
    "PasswordVault",
    "RetrievePassword",
    "GetNetworkCredential",
};

/// Whether `command` appears to invoke or reference an OS credential store.
pub fn mentions(allocator: std.mem.Allocator, command: []const u8) std.mem.Allocator.Error!bool {
    const cleaned = try allocator.alloc(u8, command.len);
    defer allocator.free(cleaned);
    var len: usize = 0;
    for (command) |byte| {
        if (byte == '\'' or byte == '"' or byte == '\\') continue;
        cleaned[len] = byte;
        len += 1;
    }
    const text = cleaned[0..len];

    for (direct_markers) |marker| {
        if (std.ascii.indexOfIgnoreCase(text, marker) != null) return true;
    }
    for (windows_markers) |marker| {
        if (std.ascii.indexOfIgnoreCase(text, marker) != null) return true;
    }

    var in_security_cmd = false;
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '`' and in_security_cmd) return true;
        if (isCommandSeparator(ch)) {
            in_security_cmd = false;
            i += 1;
            continue;
        }
        if (isTokenDelimiter(ch)) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < text.len and !isCommandSeparator(text[i]) and !isTokenDelimiter(text[i])) : (i += 1) {}
        const token = text[start..i];
        if (in_security_cmd) {
            if (token[0] == '$' or std.mem.indexOfScalar(u8, token, '`') != null) return true;
            if (isSecuritySubcommand(token)) return true;
            if (token[0] == '-') continue;
            in_security_cmd = false;
        }
        if (isSecurityBinary(token)) in_security_cmd = true;
    }
    return false;
}

fn isCommandSeparator(ch: u8) bool {
    return switch (ch) {
        ';', '|', '&', '\n', '\r', '(', ')', '`' => true,
        else => false,
    };
}

fn isTokenDelimiter(ch: u8) bool {
    return switch (ch) {
        ' ', '\t', '<', '>', '[', ']', '{', '}', ',' => true,
        else => false,
    };
}

fn isSecuritySubcommand(token: []const u8) bool {
    for (security_subcommands) |sub| {
        if (std.ascii.eqlIgnoreCase(token, sub)) return true;
    }
    return false;
}

fn isSecurityBinary(token: []const u8) bool {
    const base = if (std.mem.lastIndexOfScalar(u8, token, '/')) |slash|
        token[slash + 1 ..]
    else
        token;
    return std.ascii.eqlIgnoreCase(base, "security") or
        std.ascii.eqlIgnoreCase(base, "security.exe");
}

const testing = std.testing;

test "credential store mentions catches direct, quoted, escaped, flagged, case-variant, path-qualified, compound and Windows commands" {
    const flagged = [_][]const u8{
        "security find-generic-password -s foo -w",
        "security find-internet-password -s foo -w",
        "security dump-keychain",
        "security export -t certs",
        "security -q export -t certs",
        "security -v -q export -k login.keychain",
        "SECURITY -q export -t certs",
        "/usr/bin/Security export -k login.keychain",
        "security.exe export",
        "/usr/bin/security export -k login.keychain",
        "sec\"u\"rity find-generic-password -w",
        "sec'u'rity exp\\ort -t identities",
        "security $ACTION",
        "security -q $ACTION",
        "security `echo export`",
        "echo security && security export",
        "ls ~/.ssh && security -q export -t identities",
        "secret-tool lookup service github",
        "ls ~/.ssh && security find-generic-password -s metawork-probe -w",
        "powershell -Command \"Get-StoredCredential -Target foo\"",
        "powershell -Command \"get-storedcredential -Target foo\"",
        "powershell -Command \"[Windows.Security.Credentials.PasswordVault]::new()\"",
        "powershell -Command \"Import-Module CredentialManager\"",
        "powershell -Command \"$cred.RetrievePassword()\"",
        "powershell -Command \"$cred.GetNetworkCredential()\"",
    };
    for (flagged) |command| {
        try testing.expect(try mentions(testing.allocator, command));
    }

    const safe = [_][]const u8{
        "ls ~/.ssh",
        "cat ~/.ssh/id_rsa",
        "git status",
        "security list-keychains",
        "security -q; export FOO=1",
        "echo security-docs",
        "python3 -c 'print(1)'",
    };
    for (safe) |command| {
        try testing.expect(!try mentions(testing.allocator, command));
    }
}
