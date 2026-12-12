//! macOS: whether an old keychain entry exists, found without reading its
//! value. The identity migration reads no old entry at startup, because
//! reading an entry another program created asks the user; it only needs to
//! know which old entries exist (credentials.Presence), to leave exactly
//! those for the user to import. A query for an entry's attributes, not its
//! data, needs no access to the data. The query names the generic password
//! the way the Native SDK stores credentials: class, service and account.
const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("credentials.zig");

pub const Presence = struct {
    pub fn presence(self: *Presence) credentials.Presence {
        return .{ .context = self, .present_fn = present };
    }

    fn present(_: *anyopaque, key: credentials.Key) credentials.StoreError!bool {
        // Only the macOS migration asks; elsewhere there is no keychain.
        if (builtin.os.tag != .macos) return error.StoreFailed;
        return keychain.exists(key) catch error.StoreFailed;
    }
};

const keychain = struct {
    const CFTypeRef = *const anyopaque;
    const CFStringRef = *const anyopaque;
    const CFDictionaryRef = *const anyopaque;
    const CFIndex = isize;
    const OSStatus = i32;

    /// CFDictionaryKeyCallBacks and CFDictionaryValueCallBacks: a version
    /// and five or four function pointers. Only their addresses are passed.
    const KeyCallBacks = extern struct { fields: [6]usize };
    const ValueCallBacks = extern struct { fields: [5]usize };

    extern const kCFTypeDictionaryKeyCallBacks: KeyCallBacks;
    extern const kCFTypeDictionaryValueCallBacks: ValueCallBacks;
    extern const kCFBooleanTrue: CFTypeRef;
    extern fn CFRelease(cf: CFTypeRef) void;
    extern fn CFStringCreateWithBytes(allocator: ?*const anyopaque, bytes: [*]const u8, count: CFIndex, encoding: u32, external: u8) ?CFStringRef;
    extern fn CFDictionaryCreate(allocator: ?*const anyopaque, keys: [*]const ?*const anyopaque, values: [*]const ?*const anyopaque, count: CFIndex, key_callbacks: *const KeyCallBacks, value_callbacks: *const ValueCallBacks) ?CFDictionaryRef;
    extern const kSecClass: CFStringRef;
    extern const kSecClassGenericPassword: CFStringRef;
    extern const kSecAttrService: CFStringRef;
    extern const kSecAttrAccount: CFStringRef;
    extern const kSecReturnAttributes: CFStringRef;
    extern const kSecMatchLimit: CFStringRef;
    extern const kSecMatchLimitOne: CFStringRef;
    extern fn SecItemCopyMatching(query: CFDictionaryRef, result: *?CFTypeRef) OSStatus;

    const utf8: u32 = 0x08000100;
    const success: OSStatus = 0;
    const item_not_found: OSStatus = -25300;
    /// What an entry answers when it exists but would need the user even
    /// for its attributes: it exists all the same.
    const auth_failed: OSStatus = -25293;
    const interaction_not_allowed: OSStatus = -25308;

    fn exists(key: credentials.Key) !bool {
        const service = string(key.service) orelse return error.KeychainFailed;
        defer CFRelease(service);
        const account = string(key.account) orelse return error.KeychainFailed;
        defer CFRelease(account);
        const keys = [_]?*const anyopaque{ kSecClass, kSecAttrService, kSecAttrAccount, kSecReturnAttributes, kSecMatchLimit };
        const values = [_]?*const anyopaque{ kSecClassGenericPassword, service, account, kCFBooleanTrue, kSecMatchLimitOne };
        const query = CFDictionaryCreate(null, &keys, &values, keys.len, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse return error.KeychainFailed;
        defer CFRelease(query);
        var result: ?CFTypeRef = null;
        const status = SecItemCopyMatching(query, &result);
        if (result) |attributes| CFRelease(attributes);
        return switch (status) {
            success, auth_failed, interaction_not_allowed => true,
            item_not_found => false,
            else => error.KeychainFailed,
        };
    }

    fn string(text: []const u8) ?CFStringRef {
        return CFStringCreateWithBytes(null, text.ptr, @intCast(text.len), utf8, 0);
    }
};
