const std = @import("std");

const ManifestFile = struct {
    path: []const u8,
    sha256: []const u8,
};

const Manifest = struct {
    schema_version: u32,
    vendor: []const u8,
    name: []const u8,
    version: []const u8,
    source: struct {
        commit: []const u8,
        dirty: bool,
    },
    toolchain: struct { zig_version: []const u8 },
    target: struct {
        id: []const u8,
        architecture: []const u8,
        os: []const u8,
        abi: []const u8,
        zig_target: []const u8,
        rust_target: []const u8,
    },
    build: struct {
        optimize: []const u8,
        strip: bool,
    },
    link: struct {
        requires_c_runtime: bool,
        system_libraries: []const []const u8,
        system_frameworks: []const []const u8,
    },
    contract: struct {
        binary_abi_status: []const u8,
        binary_abi_version: u32,
        binary_abi_revision: u32,
        binary_abi_table_size: u32,
    },
    shared_library: struct {
        path: []const u8,
        entry_point: []const u8,
        install_name: ?[]const u8,
        needed: []const []const u8,
    },
    runtime_assets: []const struct {
        name: []const u8,
        version: []const u8,
        revision: []const u8,
        path: []const u8,
        upstream: []const u8,
        license: []const u8,
        role: []const u8,
    },
    files: []const ManifestFile,
};

pub const Bundle = struct {
    version: []const u8,
    manifest_sha256: [64]u8,
    /// Accepted binary ABI revision of this exact bundle. Verified above and
    /// carried out so the Agent can publish it as part of process identity.
    abi_revision: u16,
    deployment_target: ?std.SemanticVersion,
    link_libc: bool,
    runtime_files: [2][]const u8,
    /// Directory holding the bundle's source-free Zig bindings. The source
    /// files below it are pure declarations and codecs: no ABI entry point and
    /// nothing that requires the static library.
    bindings_source_root: []const u8,
    /// The checksum-pinned static archive. Only the module that reaches the
    /// ABI entry point may carry it; see `wireAgentCore`.
    static_library: []const u8,
    system_libraries: []const []const u8,
    system_frameworks: []const []const u8,
};

/// `expected_target_id` is the bundle the consumer is building against. The
/// locked manifest has to name exactly that target: nothing else in this file
/// ties the bundle on disk to the compilation it is about to be linked into,
/// and the bundle's own package -- which used to assert this as a side effect
/// of being a dependency -- is no longer part of the build graph.
pub fn verify(b: *std.Build, root: []const u8, expected_target_id: []const u8) Bundle {
    if (!std.fs.path.isAbsolute(root)) @panic("AgentCore bundle root must be absolute");
    if (expected_target_id.len == 0) @panic("AgentCore bundle target id is required");
    const manifest_path = b.pathJoin(&.{ root, "manifest.json" });
    const manifest_bytes = readFile(b, manifest_path, 1024 * 1024, "cannot read AgentCore bundle manifest");
    const manifest = parseManifest(b, manifest_bytes);
    const lock_path = if (std.mem.eql(u8, manifest.target.id, "aarch64-windows-msvc"))
        "build_support/agentcore-bundle.windows-aarch64.lock.json"
    else if (std.mem.eql(u8, manifest.target.id, "x86_64-windows-msvc"))
        "build_support/agentcore-bundle.windows-x86_64.lock.json"
    else if (std.mem.eql(u8, manifest.target.id, "aarch64-macos"))
        "build_support/agentcore-bundle.macos-aarch64.lock.json"
    else if (std.mem.eql(u8, manifest.target.id, "x86_64-macos"))
        "build_support/agentcore-bundle.macos-x86_64.lock.json"
    else
        @panic("unsupported AgentCore bundle target");
    const lock_bytes = readFile(b, lock_path, 1024 * 1024, "cannot read AgentCore bundle lock");
    if (!std.mem.eql(u8, lock_bytes, manifest_bytes))
        @panic("AgentCore manifest bytes do not match the repository lock");
    const lock = parseManifest(b, lock_bytes);
    if (!std.mem.eql(u8, lock.target.id, expected_target_id)) std.debug.panic(
        "AgentCore bundle target mismatch: building {s}, locked bundle is {s}",
        .{ expected_target_id, lock.target.id },
    );

    if (lock.schema_version != 1 or
        !std.mem.eql(u8, lock.vendor, "metask") or
        !std.mem.eql(u8, lock.name, "agentcore") or
        lock.source.commit.len != 40 or
        lock.source.dirty or
        !std.mem.eql(u8, lock.toolchain.zig_version, @import("builtin").zig_version_string) or
        lock.contract.binary_abi_version != 1 or
        !std.mem.eql(u8, lock.contract.binary_abi_status, "experimental"))
        @panic("unsupported locked AgentCore bundle contract");
    if (lock.contract.binary_abi_revision != 29 or
        lock.contract.binary_abi_table_size != 80)
        @panic("AgentCore requires a clean revision 29 bundle and matching repository lock");
    if (!std.mem.eql(u8, lock.build.optimize, "ReleaseSafe") or !lock.build.strip)
        @panic("unsupported locked AgentCore build identity");
    const target = validateTarget(lock);
    if (lock.files.len == 0 or lock.files.len > 256)
        @panic("AgentCore manifest file count is out of bounds");

    for (lock.files) |file| {
        verifyPayloadPath(file.path);
        verifySha256(b, b.pathJoin(&.{ root, file.path }), file.sha256);
    }

    const windows = std.mem.eql(u8, lock.target.os, "windows");
    const static_library = if (windows) "lib/metask_agentcore.lib" else "lib/libmetask_agentcore.a";
    const shared_library = if (windows) "lib/metask_agentcore.dll" else "lib/libmetask_agentcore.dylib";
    if (!std.mem.eql(u8, lock.shared_library.path, shared_library) or
        !std.mem.eql(u8, lock.shared_library.entry_point, "metask_agentcore_get_api"))
        @panic("unsupported AgentCore shared library identity");
    if (windows) {
        if (lock.shared_library.install_name != null) @panic("Windows AgentCore shared library must not have an install name");
    } else if (lock.shared_library.install_name == null or
        !std.mem.eql(u8, lock.shared_library.install_name.?, "@rpath/libmetask_agentcore.dylib"))
        @panic("unsupported AgentCore shared library install name");
    for (lock.shared_library.needed, 0..) |needed, index| {
        if (needed.len == 0) @panic("empty AgentCore loader dependency");
        for (lock.shared_library.needed[0..index]) |previous|
            if (std.mem.eql(u8, previous, needed)) @panic("duplicate AgentCore loader dependency");
    }
    for ([_][]const u8{ static_library, shared_library }) |library| {
        var count: usize = 0;
        for (lock.files) |file| if (std.mem.eql(u8, file.path, library)) {
            count += 1;
        };
        if (count != 1) @panic("AgentCore library must be checksum-pinned exactly once");
    }

    if (lock.runtime_assets.len != 1)
        @panic("AgentCore runtime_assets must declare exactly one ripgrep asset");
    const asset = lock.runtime_assets[0];
    const executable = if (std.mem.eql(u8, lock.target.os, "windows")) "bin/rg.exe" else "bin/rg";
    if (!std.mem.eql(u8, asset.name, "ripgrep") or asset.version.len == 0 or asset.revision.len == 0 or
        !std.mem.eql(u8, asset.path, executable) or
        !std.mem.eql(u8, asset.upstream, "https://github.com/BurntSushi/ripgrep") or
        !std.mem.eql(u8, asset.license, "MIT OR Unlicense") or
        !std.mem.eql(u8, asset.role, "bundled workspace search executable"))
        @panic("unsupported AgentCore runtime asset contract");
    const runtime_files = [2][]const u8{ executable, "bin/ripgrep-LICENSE-MIT" };
    for (runtime_files) |runtime_file| {
        var count: usize = 0;
        for (lock.files) |file| {
            if (std.mem.eql(u8, file.path, runtime_file)) count += 1;
        }
        if (count != 1) @panic("AgentCore runtime asset must be checksum-pinned exactly once");
    }

    var manifest_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(lock_bytes, &manifest_digest, .{});
    return .{
        .version = lock.version,
        .manifest_sha256 = std.fmt.bytesToHex(manifest_digest, .lower),
        .abi_revision = @intCast(lock.contract.binary_abi_revision),
        .deployment_target = target.deployment_target,
        .link_libc = lock.link.requires_c_runtime,
        .runtime_files = .{ b.pathJoin(&.{ root, runtime_files[0] }), b.pathJoin(&.{ root, runtime_files[1] }) },
        .bindings_source_root = b.pathJoin(&.{ root, "bindings/zig/src" }),
        .static_library = b.pathJoin(&.{ root, static_library }),
        .system_libraries = lock.link.system_libraries,
        .system_frameworks = lock.link.system_frameworks,
    };
}

/// The Windows Core archive defines Zig's UBSan handlers in the object that
/// exports the ABI entry point. Linking another copy in the same executable
/// gives lld-link two COFF weak aliases with different defaults. Select the
/// archive's runtime for its consumers while keeping C/C++ instrumentation.
/// Called after the app and all named test steps have finished wiring imports.
pub fn useBundledUbsan(b: *std.Build, session_modules: []const *std.Build.Module) void {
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

fn validateTarget(manifest: Manifest) struct {
    deployment_target: ?std.SemanticVersion,
} {
    if (!manifest.link.requires_c_runtime or manifest.link.system_frameworks.len != 0)
        @panic("unsupported AgentCore system link inputs");
    if (std.mem.eql(u8, manifest.target.id, "aarch64-windows-msvc") and
        std.mem.eql(u8, manifest.target.os, "windows") and
        std.mem.eql(u8, manifest.target.architecture, "aarch64") and
        std.mem.eql(u8, manifest.target.abi, "msvc") and
        std.mem.eql(u8, manifest.target.rust_target, "aarch64-pc-windows-msvc") and
        std.mem.eql(u8, manifest.target.zig_target, "aarch64-windows.win10...win11_dt-msvc") and
        stringListsEqual(manifest.link.system_libraries, &.{ "advapi32", "crypt32" }))
    {
        return .{ .deployment_target = null };
    }
    if (std.mem.eql(u8, manifest.target.id, "x86_64-windows-msvc") and
        std.mem.eql(u8, manifest.target.os, "windows") and
        std.mem.eql(u8, manifest.target.architecture, "x86_64") and
        std.mem.eql(u8, manifest.target.abi, "msvc") and
        std.mem.eql(u8, manifest.target.rust_target, "x86_64-pc-windows-msvc") and
        std.mem.eql(u8, manifest.target.zig_target, "x86_64-windows.win10...win11_dt-msvc") and
        stringListsEqual(manifest.link.system_libraries, &.{ "advapi32", "crypt32" }))
    {
        return .{ .deployment_target = null };
    }
    if (std.mem.eql(u8, manifest.target.id, "aarch64-macos") and
        std.mem.eql(u8, manifest.target.os, "macos") and
        std.mem.eql(u8, manifest.target.architecture, "aarch64") and
        std.mem.eql(u8, manifest.target.abi, "none") and
        std.mem.eql(u8, manifest.target.rust_target, "aarch64-apple-darwin") and
        std.mem.eql(u8, manifest.target.zig_target, "aarch64-macos.13.0...15.6-none") and
        stringListsEqual(manifest.link.system_libraries, &.{}))
    {
        return .{
            .deployment_target = std.SemanticVersion.parse("13.0.0") catch unreachable,
        };
    }
    if (std.mem.eql(u8, manifest.target.id, "x86_64-macos") and
        std.mem.eql(u8, manifest.target.os, "macos") and
        std.mem.eql(u8, manifest.target.architecture, "x86_64") and
        std.mem.eql(u8, manifest.target.abi, "none") and
        std.mem.eql(u8, manifest.target.rust_target, "x86_64-apple-darwin") and
        std.mem.eql(u8, manifest.target.zig_target, "x86_64-macos.13.0...15.6-none") and
        stringListsEqual(manifest.link.system_libraries, &.{}))
    {
        return .{
            .deployment_target = std.SemanticVersion.parse("13.0.0") catch unreachable,
        };
    }
    @panic("unsupported locked AgentCore target identity");
}

fn readFile(
    b: *std.Build,
    path: []const u8,
    limit: usize,
    comptime message: []const u8,
) []const u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        b.graph.io,
        path,
        b.allocator,
        .limited(limit),
    ) catch @panic(message);
}

fn parseManifest(b: *std.Build, bytes: []const u8) Manifest {
    return (std.json.parseFromSlice(
        Manifest,
        b.allocator,
        bytes,
        .{
            .ignore_unknown_fields = false,
            .duplicate_field_behavior = .@"error",
        },
    ) catch @panic("invalid AgentCore manifest JSON")).value;
}

fn verifyPayloadPath(path: []const u8) void {
    if (path.len == 0 or path.len > 1024 or
        std.fs.path.isAbsolute(path) or
        std.mem.indexOfScalar(u8, path, '\\') != null or
        std.mem.indexOfScalar(u8, path, 0) != null or
        std.mem.eql(u8, path, "manifest.json"))
        @panic("unsafe AgentCore manifest payload path");
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0 or
            std.mem.eql(u8, component, ".") or
            std.mem.eql(u8, component, ".."))
            @panic("unsafe AgentCore manifest payload path");
        for (component) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and
                byte != '.' and byte != '_' and byte != '-')
                @panic("unsupported AgentCore manifest payload path character");
        }
    }
}

fn stringListsEqual(left: []const []const u8, right: []const []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| if (!std.mem.eql(u8, a, b)) return false;
    return true;
}

fn verifySha256(b: *std.Build, path: []const u8, expected: []const u8) void {
    if (expected.len != 64) @panic("invalid AgentCore manifest SHA-256");
    const bytes = readFile(b, path, 128 * 1024 * 1024, "cannot read AgentCore bundle file");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &actual, expected))
        @panic("AgentCore bundle SHA-256 mismatch");
}
