//! Why the system credential store (the macOS keychain, the Windows
//! Credential Manager) did not do what was asked, read from the error a
//! Native SDK `Runtime` credential call returned. It is the only place those
//! errors are read: Account, Models, MCP and the identity migration each
//! carry the class into their own errors and records.
//!
//! A value that is not there is no failure: `getCredential` answers null
//! and `deleteCredential` false, and each binding keeps its own meaning for
//! that.
const std = @import("std");

pub const Class = enum {
    /// The store is locked and may not ask the person to unlock it now:
    /// a locked macOS keychain, or one that may not show its prompt.
    locked,
    /// The store, or the person in its prompt, refused this program.
    access_denied,
    /// Anything else.
    failed,
};

/// The Runtime answers in its own names, not those of the platform layer
/// beneath it: a locked store (`CredentialStoreLocked`) arrives as
/// `UnsupportedService`, as does a platform with no credential store at
/// all, and a refusal (`AccessDenied`) as `PermissionDenied`. Everything
/// else, `CredentialStoreFailed` included, is `failed`.
pub fn classify(err: anyerror) Class {
    return switch (err) {
        error.UnsupportedService => .locked,
        error.PermissionDenied => .access_denied,
        else => .failed,
    };
}

test "credential failures keep what the Runtime says and nothing else" {
    try std.testing.expectEqual(Class.locked, classify(error.UnsupportedService));
    try std.testing.expectEqual(Class.access_denied, classify(error.PermissionDenied));
    for ([_]anyerror{
        error.CredentialStoreFailed,
        error.CredentialFieldTooLarge,
        error.InvalidCredentialOptions,
        error.CredentialNotFound,
        // Platform names never leave the Runtime under these names.
        error.CredentialStoreLocked,
        error.AccessDenied,
        error.WrongThread,
    }) |err| try std.testing.expectEqual(Class.failed, classify(err));
}
