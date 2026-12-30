const std = @import("std");

pub const Bundle = struct {
    version: []const u8,
    manifest_sha256: [64]u8,
    /// The Agent publishes the installed ABI revision as part of process identity.
    abi_revision: u16,
    deployment_target: ?std.SemanticVersion,
    link_libc: bool,
    runtime_files: [2][]const u8,
    /// Directory holding the bundle's source-free Zig bindings. The source
    /// files below it are pure declarations and codecs: no ABI entry point and
    /// nothing that requires the static library.
    bindings_source_root: []const u8,
    /// The installed static archive. Only the module that reaches the
    /// ABI entry point may carry it; see `wireAgentCore`.
    static_library: []const u8,
    system_libraries: []const []const u8,
    system_frameworks: []const []const u8,
};

/// The same resolver serves npm scripts and direct Zig invocations.
pub fn resolve(b: *std.Build, target_id: []const u8, os: std.Target.Os.Tag) Bundle {
    const output = b.run(&.{ "node", b.pathFromRoot("scripts/agentcore-package.mjs"), target_id });
    const root = std.mem.trimEnd(u8, output, "\r\n");
    const manifest_path = b.pathJoin(&.{ root, "manifest.json" });
    const bytes = std.Io.Dir.cwd().readFileAlloc(b.graph.io, manifest_path, b.allocator, .limited(1024 * 1024)) catch
        @panic("cannot read installed AgentCore manifest");
    const Manifest = struct {
        version: []const u8,
        contract: struct { binary_abi_revision: u16 },
        link: struct {
            requires_c_runtime: bool,
            system_libraries: []const []const u8,
            system_frameworks: []const []const u8,
        },
    };
    const manifest = (std.json.parseFromSlice(Manifest, b.allocator, bytes, .{ .ignore_unknown_fields = true }) catch
        @panic("invalid installed AgentCore manifest")).value;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return .{
        .version = manifest.version,
        .manifest_sha256 = std.fmt.bytesToHex(digest, .lower),
        .abi_revision = manifest.contract.binary_abi_revision,
        .deployment_target = if (os == .macos) .{ .major = 13, .minor = 0, .patch = 0 } else null,
        .link_libc = manifest.link.requires_c_runtime,
        .runtime_files = .{
            b.pathJoin(&.{ root, if (os == .windows) "bin/rg.exe" else "bin/rg" }),
            b.pathJoin(&.{ root, "bin/ripgrep-LICENSE-MIT" }),
        },
        .bindings_source_root = b.pathJoin(&.{ root, "bindings/zig/src" }),
        .static_library = b.pathJoin(&.{ root, if (os == .windows) "lib/metask_agentcore.lib" else "lib/libmetask_agentcore.a" }),
        .system_libraries = manifest.link.system_libraries,
        .system_frameworks = manifest.link.system_frameworks,
    };
}

/// Whether a static archive defines Zig's UBSan handlers, by its symbol table:
/// the first member, a big-endian count, as many offsets, and the names. A
/// mere reference to a handler is not in it.
fn definesUbsan(archive: []const u8) error{InvalidArchive}!bool {
    const header = 60;
    const start = "!<arch>\n".len;
    if (archive.len < start + header or !std.mem.startsWith(u8, archive, "!<arch>\n/ ")) return error.InvalidArchive;
    const size = std.fmt.parseInt(usize, std.mem.trimEnd(u8, archive[start + 48 ..][0..10], " "), 10) catch return error.InvalidArchive;
    if (size < 4 or size > archive.len - start - header) return error.InvalidArchive;
    const table = archive[start + header ..][0..size];
    const count = std.mem.readInt(u32, table[0..4], .big);
    if (count == 0 or count > (size - 4) / 4) return error.InvalidArchive;
    return std.mem.indexOf(u8, table[4 + @as(usize, count) * 4 ..], "__ubsan_handle_") != null;
}

/// A Windows Core archive may define Zig's UBSan handlers in the object that
/// exports the ABI entry point. Linking another copy in the same executable
/// gives lld-link two COFF weak aliases with different defaults. Select such
/// an archive's runtime for its consumers while keeping C/C++ instrumentation;
/// beside an archive without one they keep Zig's own.
/// Called after the app and all named test steps have finished wiring imports.
pub fn useBundledUbsan(b: *std.Build, bundle: Bundle, session_modules: []const *std.Build.Module) void {
    const archive = std.Io.Dir.cwd().readFileAlloc(b.graph.io, bundle.static_library, b.allocator, .limited(256 * 1024 * 1024)) catch
        @panic("cannot read the installed AgentCore static library");
    if (!(definesUbsan(archive) catch @panic("the installed AgentCore static library has no symbol table"))) return;
    var steps: std.AutoArrayHashMapUnmanaged(*std.Build.Step, void) = .empty;
    for (b.top_level_steps.values()) |top|
        steps.put(b.allocator, &top.step, {}) catch @panic("OOM");

    var index: usize = 0;
    while (index < steps.count()) : (index += 1) {
        const step = steps.keys()[index];
        for (step.dependencies.items) |dep|
            steps.put(b.allocator, dep, {}) catch @panic("OOM");
        const compile = step.cast(std.Build.Step.Compile) orelse continue;
        if (compile.kind != .exe and compile.kind != .@"test") continue;
        for (compile.root_module.getGraph().modules) |module| {
            if (std.mem.indexOfScalar(*std.Build.Module, session_modules, module) != null) {
                compile.bundle_ubsan_rt = false;
                break;
            }
        }
    }
}
