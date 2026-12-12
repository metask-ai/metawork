//! Building the identity migration's macOS keychain helper (Transition T4,
//! main.zig): the one entry build.zig reaches in this directory, so removing
//! the helper removes one line there.
//!
//! The helper is its own program. It shares only the protocol
//! (../helper_protocol.zig) with the migration that calls it, and with it
//! the retired names (../legacy.zig) and the owners' account names, built
//! here for the helper's target.
const std = @import("std");

pub const executable_name = "dev";

/// The helper for a macOS `target`. Packaging puts it in the bundle as
/// `Contents/MacOS/dev`.
pub fn addExecutable(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = executable_name, .root_module = rootModule(b, target, optimize, true) });
}

/// The macOS calls compiled, not linked: every platform can check them,
/// with or without the macOS frameworks.
pub fn addCompileCheck(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    return b.addObject(.{ .name = "keychain-helper-check", .root_module = rootModule(b, target, optimize, false) });
}

/// The helper's own tests, which need no macOS.
pub fn addTest(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path("src/app/identity_migration/keychain_helper/serve.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("identity_migration_helper_protocol", protocolModule(b, target, optimize));
    return b.addTest(.{ .name = "metawork-keychain-helper", .root_module = module });
}

fn rootModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, link: bool) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/app/identity_migration/keychain_helper/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("identity_migration_helper_protocol", protocolModule(b, target, optimize));
    if (!link) return module;
    if (b.sysroot) |sysroot| module.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "System/Library/Frameworks" }) });
    module.linkFramework("Security", .{});
    module.linkFramework("CoreFoundation", .{});
    return module;
}

fn protocolModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/app/identity_migration/helper_protocol.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("account_credential_store", b.createModule(.{
        .root_source_file = b.path("src/product/account/credential_store.zig"),
        .target = target,
        .optimize = optimize,
    }));
    module.addImport("product_models_ports", b.createModule(.{
        .root_source_file = b.path("src/product/models/ports.zig"),
        .target = target,
        .optimize = optimize,
    }));
    return module;
}
