//! Product Models effect ports. Credential bytes remain Host-owned and
//! are borrowed only for bounded synchronous resolution.

const std = @import("std");
const config_file = @import("config_file");

pub const credential_slot_prefix = "custom-provider-";
pub const credential_slot_bytes = credential_slot_prefix.len + 32;

/// Type-erased, single-owner provider completion. Application may transport
/// this value across Product Control without exposing provider-private state.
/// The Models runtime is the only consumer.
pub const OwnedCatalogCompletion = struct {
    context: *anyopaque,
    deinit_fn: *const fn (*anyopaque) void,

    pub fn deinit(self: *OwnedCatalogCompletion) void {
        self.deinit_fn(self.context);
        self.* = undefined;
    }
};

/// The files Application hands Models, each an error where the file cannot
/// be used in this launch.
pub const Files = struct {
    custom_models: anyerror!config_file.File,
    reasoning_efforts: anyerror!config_file.File,
};

pub const testing = if (@import("builtin").is_test) struct {
    /// The Models files of a test in the directory at `directory`, borrowed.
    pub fn files(directory: []const u8) Files {
        return .{
            .custom_models = config_file.testing.file(.custom_models, directory),
            .reasoning_efforts = config_file.testing.file(.reasoning_efforts, directory),
        };
    }
} else struct {};

pub const CredentialVault = struct {
    context: *anyopaque,
    generate_slot_fn: *const fn (*anyopaque, *[credential_slot_bytes]u8) anyerror!void,
    store_fn: *const fn (*anyopaque, []const u8, []const u8) anyerror!void,
    get_fn: *const fn (*anyopaque, []const u8, []u8) anyerror!?[]const u8,
    delete_fn: *const fn (*anyopaque, []const u8) anyerror!void,

    pub fn generateSlot(self: CredentialVault, output: *[credential_slot_bytes]u8) ![]const u8 {
        try self.generate_slot_fn(self.context, output);
        const slot = output[0..];
        if (!validCredentialSlot(slot)) return error.InvalidData;
        return slot;
    }

    pub fn store(self: CredentialVault, slot: []const u8, secret: []const u8) !void {
        if (!validCredentialSlot(slot) or secret.len == 0) return error.WriteFailed;
        try self.store_fn(self.context, slot, secret);
    }

    pub fn get(self: CredentialVault, slot: []const u8, output: []u8) !?[]const u8 {
        if (!validCredentialSlot(slot)) return error.InvalidData;
        return self.get_fn(self.context, slot, output);
    }

    pub fn delete(self: CredentialVault, slot: []const u8) !void {
        if (!validCredentialSlot(slot)) return error.InvalidData;
        try self.delete_fn(self.context, slot);
    }
};

/// The Metask credential in force now: account, access token and its Account
/// generation, taken together. Both slices point into the caller's storage.
pub const MetaskCredential = struct {
    account: []const u8,
    token: []const u8,
    generation: u64,
};

/// Where Models reads the Metask credential of the moment, beside the
/// credential vault. Main thread only. The value is written into the
/// caller's storage, which the caller zeroes; null when none may be used now.
/// Models keeps no copy of it.
pub const MetaskCredentials = struct {
    context: *anyopaque,
    read_fn: *const fn (*anyopaque, []u8, []u8) std.mem.Allocator.Error!?MetaskCredential,

    pub fn read(self: MetaskCredentials, account_storage: []u8, token_storage: []u8) std.mem.Allocator.Error!?MetaskCredential {
        return self.read_fn(self.context, account_storage, token_storage);
    }
};

pub fn validCredentialSlot(slot: []const u8) bool {
    if (slot.len != credential_slot_bytes or
        !std.mem.startsWith(u8, slot, credential_slot_prefix)) return false;
    for (slot[credential_slot_prefix.len..]) |byte|
        if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) return false;
    return true;
}

test "credential vault rejects malformed slots before invoking effect" {
    const Fake = struct {
        calls: usize = 0,
        fn store(context: *anyopaque, _: []const u8, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
        }
    };
    var fake: Fake = .{};
    const vault: CredentialVault = .{
        .context = &fake,
        .generate_slot_fn = undefined,
        .store_fn = Fake.store,
        .get_fn = undefined,
        .delete_fn = undefined,
    };
    try std.testing.expectError(error.WriteFailed, vault.store("bad", "secret"));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}
