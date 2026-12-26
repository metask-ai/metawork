//! Origin and command allowlists for each packaged Renderer mode.

const native_sdk = @import("native_sdk");
const commands = @import("commands.zig");

pub const Mode = enum { release, development };

const release_origins = [_][]const u8{"zero://app"};
const development_page_origin = "http://127.0.0.1:5173";
const development_origins = [_][]const u8{ "zero://app", development_page_origin };
pub const product_command_count = commands.product.len;

/// The SDK updater requests the Renderer's update service sends. The SDK
/// answers them itself; `discard`, `notes` and `channel` stay closed (one
/// channel, no release notes view).
pub const builtin_commands = [_][]const u8{
    "native-sdk.updates.status",
    "native-sdk.updates.check",
    "native-sdk.updates.download",
    "native-sdk.updates.cancel",
    "native-sdk.updates.restart",
};
pub const builtin_command_count: usize = builtin_commands.len;

fn commandPolicies(
    comptime names: []const []const u8,
    allowed_origins: []const []const u8,
) [names.len]native_sdk.bridge.CommandPolicy {
    var result: [names.len]native_sdk.bridge.CommandPolicy = undefined;
    for (names, 0..) |name, index| result[index] = .{ .name = name, .origins = allowed_origins };
    return result;
}

const release_commands = commandPolicies(&commands.product, &release_origins);
const development_commands = commandPolicies(&commands.product, &development_origins);
const release_builtin_commands = commandPolicies(&builtin_commands, &release_origins);
const development_builtin_commands = commandPolicies(&builtin_commands, &development_origins);

pub fn product(mode: Mode) native_sdk.BridgePolicy {
    return .{
        .enabled = true,
        .commands = switch (mode) {
            .release => &release_commands,
            .development => &development_commands,
        },
    };
}

pub fn builtin(mode: Mode) native_sdk.BridgePolicy {
    return .{
        .enabled = true,
        .commands = switch (mode) {
            .release => &release_builtin_commands,
            .development => &development_builtin_commands,
        },
    };
}

/// The origin the interface has beside the packaged one, when a development
/// server serves it.
pub fn developmentPageOrigin(mode: Mode) ?[]const u8 {
    return switch (mode) {
        .release => null,
        .development => development_page_origin,
    };
}

pub fn origins(mode: Mode) []const []const u8 {
    return switch (mode) {
        .release => &release_origins,
        .development => &development_origins,
    };
}
