//! The helper's macOS calls: reading one generic password the way the
//! Native SDK stores credentials (class, service and account; the file
//! keychain), and telling who started the helper. Nothing here writes,
//! deletes or lists keychain entries (an architecture guard keeps it so).
const std = @import("std");
const builtin = @import("builtin");
const serve = @import("serve.zig");

comptime {
    if (builtin.os.tag != .macos) @compileError("the keychain helper exists only in the macOS bundle");
}

const CFTypeRef = *const anyopaque;
const CFStringRef = *const anyopaque;
const CFDataRef = *const anyopaque;
const CFDictionaryRef = *const anyopaque;
const SecCodeRef = *const anyopaque;
const SecRequirementRef = *const anyopaque;
const CFIndex = isize;
const CFTypeID = usize;
const OSStatus = i32;
const Boolean = u8;

/// CFDictionaryKeyCallBacks and CFDictionaryValueCallBacks: a version and
/// five or four function pointers. Only their addresses are passed.
const KeyCallBacks = extern struct { fields: [6]usize };
const ValueCallBacks = extern struct { fields: [5]usize };

extern const kCFTypeDictionaryKeyCallBacks: KeyCallBacks;
extern const kCFTypeDictionaryValueCallBacks: ValueCallBacks;
extern const kCFBooleanTrue: CFTypeRef;
extern fn CFRelease(cf: CFTypeRef) void;
extern fn CFGetTypeID(cf: CFTypeRef) CFTypeID;
extern fn CFDataGetTypeID() CFTypeID;
extern fn CFStringGetTypeID() CFTypeID;
extern fn CFStringCreateWithBytes(allocator: ?*const anyopaque, bytes: [*]const u8, count: CFIndex, encoding: u32, external: Boolean) ?CFStringRef;
extern fn CFStringGetCString(string: CFStringRef, buffer: [*]u8, size: CFIndex, encoding: u32) Boolean;
extern fn CFDataCreate(allocator: ?*const anyopaque, bytes: [*]const u8, length: CFIndex) ?CFDataRef;
extern fn CFDataGetLength(data: CFDataRef) CFIndex;
extern fn CFDataGetBytePtr(data: CFDataRef) [*]const u8;
extern fn CFDictionaryCreate(allocator: ?*const anyopaque, keys: [*]const ?*const anyopaque, values: [*]const ?*const anyopaque, count: CFIndex, key_callbacks: *const KeyCallBacks, value_callbacks: *const ValueCallBacks) ?CFDictionaryRef;
extern fn CFDictionaryGetValue(dictionary: CFDictionaryRef, key: ?*const anyopaque) ?*const anyopaque;

extern const kSecClass: CFStringRef;
extern const kSecClassGenericPassword: CFStringRef;
extern const kSecAttrService: CFStringRef;
extern const kSecAttrAccount: CFStringRef;
extern const kSecReturnData: CFStringRef;
extern const kSecMatchLimit: CFStringRef;
extern const kSecMatchLimitOne: CFStringRef;
extern const kSecCodeInfoIdentifier: CFStringRef;
extern const kSecCodeInfoTeamIdentifier: CFStringRef;
extern const kSecGuestAttributeAudit: CFStringRef;
extern fn SecItemCopyMatching(query: CFDictionaryRef, result: *?CFTypeRef) OSStatus;
extern fn SecKeychainSetUserInteractionAllowed(state: Boolean) OSStatus;
extern fn SecCodeCopySelf(flags: u32, self: *?SecCodeRef) OSStatus;
extern fn SecCodeCopySigningInformation(code: SecCodeRef, flags: u32, information: *?CFDictionaryRef) OSStatus;
extern fn SecRequirementCreateWithString(text: CFStringRef, flags: u32, requirement: *?SecRequirementRef) OSStatus;
extern fn SecCodeCopyGuestWithAttributes(host: ?SecCodeRef, attributes: CFDictionaryRef, flags: u32, guest: *?SecCodeRef) OSStatus;
extern fn SecCodeCheckValidity(code: SecCodeRef, flags: u32, requirement: SecRequirementRef) OSStatus;

extern "c" fn task_name_for_pid(target: std.c.mach_port_name_t, pid: std.c.pid_t, name: *std.c.mach_port_name_t) std.c.kern_return_t;

const utf8: u32 = 0x08000100;
const signing_information: u32 = 1 << 1;
const task_audit_token: std.c.task_flavor_t = 15;
const audit_token_count: std.c.mach_msg_type_number_t = 8;
const success: OSStatus = 0;
const item_not_found: OSStatus = -25300;
/// What reading an entry whose access list leaves the helper out returns
/// while user interaction is off (measured on macOS 27).
const auth_failed: OSStatus = -25293;
/// What a locked keychain returns while user interaction is off.
const interaction_not_allowed: OSStatus = -25308;

/// The helper never asks the user anything: what it may not read without
/// asking is refused instead.
pub fn disallowInteraction() !void {
    if (SecKeychainSetUserInteractionAllowed(0) != success) return error.KeychainUnavailable;
}

pub const Keychain = struct {
    pub fn keychain(self: *Keychain) serve.Keychain {
        return .{ .context = self, .read_fn = read };
    }

    /// One generic password by service and account, its data only.
    fn read(_: *anyopaque, service: []const u8, account: []const u8, buffer: []u8) serve.Read {
        const service_ref = string(service) orelse return .failed;
        defer CFRelease(service_ref);
        const account_ref = string(account) orelse return .failed;
        defer CFRelease(account_ref);
        const keys = [_]?*const anyopaque{ kSecClass, kSecAttrService, kSecAttrAccount, kSecReturnData, kSecMatchLimit };
        const values = [_]?*const anyopaque{ kSecClassGenericPassword, service_ref, account_ref, kCFBooleanTrue, kSecMatchLimitOne };
        const query = CFDictionaryCreate(null, &keys, &values, keys.len, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse return .failed;
        defer CFRelease(query);
        var result: ?CFTypeRef = null;
        const status = SecItemCopyMatching(query, &result);
        defer if (result) |value| CFRelease(value);
        switch (status) {
            success => {},
            item_not_found => return .absent,
            auth_failed, interaction_not_allowed => return .refused,
            else => return .failed,
        }
        const data = result orelse return .failed;
        if (CFGetTypeID(data) != CFDataGetTypeID()) return .failed;
        const length: usize = std.math.cast(usize, CFDataGetLength(data)) orelse return .failed;
        // The Native SDK never stores an empty value; a value longer than it
        // stores is not one of its credentials.
        if (length == 0) return .absent;
        if (length > buffer.len) return .refused;
        @memcpy(buffer[0..length], CFDataGetBytePtr(data)[0..length]);
        return .{ .found = buffer[0..length] };
    }
};

/// Whether the process that started the helper is the program it was
/// packaged into: signed with the helper's identifier minus `.dev`, by the
/// helper's own team. Anything that cannot be established is a no.
pub fn callerIsOwner() bool {
    var identifier_buffer: [256]u8 = undefined;
    var team_buffer: [64]u8 = undefined;
    var requirement_buffer: [512]u8 = undefined;
    const own = ownSigning(&identifier_buffer, &team_buffer) orelse return false;
    const owner = serve.ownerIdentifier(own.identifier) orelse return false;
    const text = serve.ownerRequirement(&requirement_buffer, owner, own.team) orelse return false;
    const text_ref = string(text) orelse return false;
    defer CFRelease(text_ref);
    var requirement: ?SecRequirementRef = null;
    if (SecRequirementCreateWithString(text_ref, 0, &requirement) != success) return false;
    defer CFRelease(requirement.?);

    const parent = std.c.getppid();
    if (parent <= 1) return false;
    var token = parentAuditToken(parent) orelse return false;
    // The token was read while `parent` was still this process's parent, so
    // it names the parent and not a later process that reused the pid: a
    // parent that exits reparents the helper.
    if (std.c.getppid() != parent) return false;
    const token_data = CFDataCreate(null, std.mem.asBytes(&token), @sizeOf(@TypeOf(token))) orelse return false;
    defer CFRelease(token_data);
    const keys = [_]?*const anyopaque{kSecGuestAttributeAudit};
    const values = [_]?*const anyopaque{token_data};
    const attributes = CFDictionaryCreate(null, &keys, &values, keys.len, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse return false;
    defer CFRelease(attributes);
    var guest: ?SecCodeRef = null;
    if (SecCodeCopyGuestWithAttributes(null, attributes, 0, &guest) != success) return false;
    defer CFRelease(guest.?);
    // The audit token carries the process's id version, so the check is of
    // that very process, not of whatever holds its pid now.
    return SecCodeCheckValidity(guest.?, 0, requirement.?) == success;
}

fn parentAuditToken(parent: std.c.pid_t) ?[audit_token_count]u32 {
    const self = std.c.mach_task_self();
    var name: std.c.mach_port_name_t = 0;
    if (task_name_for_pid(self, parent, &name) != 0) return null;
    defer _ = std.c.mach_port_deallocate(self, name);
    var token: [audit_token_count]u32 = undefined;
    var count = audit_token_count;
    if (std.c.task_info(name, task_audit_token, @ptrCast(&token), &count) != 0 or count != audit_token_count) return null;
    // An audit token's sixth word is the process id.
    if (token[5] != @as(u32, @bitCast(parent))) return null;
    return token;
}

const Signing = struct { identifier: []const u8, team: []const u8 };

/// The helper's own signing identifier and team; null when unsigned or
/// signed without a team.
fn ownSigning(identifier_buffer: []u8, team_buffer: []u8) ?Signing {
    var self: ?SecCodeRef = null;
    if (SecCodeCopySelf(0, &self) != success) return null;
    defer CFRelease(self.?);
    var information: ?CFDictionaryRef = null;
    if (SecCodeCopySigningInformation(self.?, signing_information, &information) != success) return null;
    defer CFRelease(information.?);
    return .{
        .identifier = copyString(CFDictionaryGetValue(information.?, kSecCodeInfoIdentifier), identifier_buffer) orelse return null,
        .team = copyString(CFDictionaryGetValue(information.?, kSecCodeInfoTeamIdentifier), team_buffer) orelse return null,
    };
}

fn copyString(value: ?*const anyopaque, buffer: []u8) ?[]const u8 {
    const text = value orelse return null;
    if (CFGetTypeID(text) != CFStringGetTypeID()) return null;
    if (CFStringGetCString(text, buffer.ptr, @intCast(buffer.len), utf8) == 0) return null;
    return std.mem.sliceTo(buffer, 0);
}

fn string(text: []const u8) ?CFStringRef {
    return CFStringCreateWithBytes(null, text.ptr, @intCast(text.len), utf8, 0);
}
