//! This build belongs to your app, written once by `native eject`:
//! the `native` CLI stops generating a build graph and
//! drives this file through `zig build` instead, and it will
//! never rewrite it. `addApp` wires the complete standard app
//! build — executable, `zig build run`, `zig build test`, and
//! the -Dplatform/-Dweb-engine/-Dautomation/-Doptimize flags —
//! from the framework's build/app.zig, so a framework upgrade
//! still upgrades your build. Extend from here with
//! `addAppArtifacts` when you need extra sources or steps.

const std = @import("std");
const native_sdk = @import("native_sdk");
const agentcore_bundle = @import("build_support/agentcore_bundle.zig");
const windows_build_spawn = @import("build_support/windows_build_spawn.zig");

const ArtifactOption = enum {
    development,
    release,
    automation,
};

pub fn build(b: *std.Build) void {
    if (b.graph.host.result.os.tag == .windows)
        b.graph.io = windows_build_spawn.serialize(b.graph.io, b.allocator);

    // The SDK follows Zig's GNU host default on Windows. Supply our canonical
    // ABI only when the caller has not selected a target; explicit GNU fails below.
    if (b.graph.host.result.os.tag == .windows and !b.user_input_options.contains("target")) {
        _ = b.addUserInputOption("target", b.fmt("{s}-windows.win10...win11_dt-msvc", .{
            @tagName(b.graph.host.result.cpu.arch),
        })) catch @panic("cannot configure the Windows MSVC target");
    }
    addRendererWireGenerator(b);
    if (b.option([]const u8, "install-prefix", "Independent output directory for this artifact")) |prefix|
        b.resolveInstallPrefix(prefix, .{});
    if (b.user_input_options.get("trace")) |trace| {
        if (trace.value != .scalar or !std.mem.eql(u8, trace.value.scalar, "off")) @panic("MetaWork requires SDK trace=off");
    } else _ = b.addUserInputOption("trace", "off") catch @panic("cannot configure SDK trace");
    const artifacts = native_sdk.addAppArtifacts(b, b.dependency("native_sdk", .{}), .{ .name = "metawork" });
    // No UBSan instrumentation on the vendored C/C++ compilation units.
    // ucrt's `wmemcmp` is inline and reads 8 bytes at a time from whatever
    // alignment the linker gave a wide literal - deliberate, legal on x86,
    // UB by the standard - so it compiles as part of the SDK's Windows C++
    // unit and takes Zig's C UBSan with it: clicking a system notification
    // reached `parseArguments` (`toast_notifications.h`) and aborted on the
    // alignment check. What this turns off is that instrumentation of C and
    // C++ units alone. Zig's own runtime safety checks are a separate
    // mechanism and stay exactly as the optimization mode sets them, which
    // is the whole point of distributing ReleaseSafe builds - and under
    // ReleaseSafe a C UBSan hit is a silent trap with no panic text at all,
    // so this is a crash nobody would be able to read a report of.
    // `artifacts.tests.root_module` is deliberately left instrumented:
    // tests are never distributed, and they are the one place the
    // instrumentation earns its keep. Narrow or drop this line once
    // zogien/native#27 (https://github.com/zogien/native/issues/27) gives
    // the Windows C++ compiles the precise `-fno-sanitize=alignment`,
    // symmetric with the macOS ObjC `-fno-sanitize=builtin` the SDK
    // already passes in `build/app.zig`.
    artifacts.exe.root_module.sanitize_c = .off;
    const artifact = selectedArtifact(b);
    // An acceptance build trusts this key alone instead of app.zon's: its
    // updates come from a test feed signed with the matching private key.
    // The packaging scripts set it with --update-test-key and name what they
    // build *-updatetest, which no release step publishes.
    const update_test_key = b.option([]const u8, "update-test-key", "Trust only this base64 Ed25519 public key for updates (acceptance builds)");
    const frontend_dist = b.option([]const u8, "frontend-dist", "Built Renderer assets for this artifact");
    const frontend_assets = b.addInstallDirectory(.{
        .source_dir = if (frontend_dist) |path| .{ .cwd_relative = path } else b.path("frontend/dist"),
        .install_dir = .bin,
        .install_subdir = "frontend/dist",
    });
    b.getInstallStep().dependOn(&frontend_assets.step);
    const app_target = (artifacts.exe.root_module.resolved_target orelse @panic("Native SDK app target is unresolved")).result;
    // codesign adds LC_CODE_SIGNATURE to unsigned x86_64 executables.
    // Reserve space so that the new load command cannot overwrite __text.
    if (app_target.os.tag == .macos and app_target.cpu.arch == .x86_64)
        artifacts.exe.headerpad_size = 0x1000;
    // An installer places the built-in Skills in the application's resources
    // (app.zon); a build installs them at the same place relative to its
    // executable, which is where the application looks for them
    // (src/app/office_skill_root.zig).
    const builtin_skills = b.addInstallDirectory(.{
        .source_dir = b.path("src/product/skill/builtin"),
        .install_dir = .prefix,
        .install_subdir = if (app_target.os.tag == .macos) "Resources/skills" else "resources/skills",
    });
    b.getInstallStep().dependOn(&builtin_skills.step);
    const target_id = agentCoreTargetId(app_target);
    const bundle = agentcore_bundle.resolve(b, target_id, app_target.os.tag);
    for (bundle.runtime_files) |file| {
        const install = b.addInstallBinFile(.{ .cwd_relative = file }, std.fs.path.basename(file));
        b.getInstallStep().dependOn(&install.step);
    }
    // The release build is the installed distribution; no other build is.
    const distribution = artifact == .release;
    var code: u8 = 0;
    const output = b.runAllowFail(&.{ "git", "-C", b.pathFromRoot("."), "rev-parse", "--verify", "HEAD" }, &code, .ignore) catch "";
    const commit = std.mem.trim(u8, output, " \r\n");
    if (distribution and commit.len != 40) @panic("the release build requires a full build commit");
    if (update_test_key) |key| {
        if (!distribution) @panic("-Dupdate-test-key needs -Dartifact=release");
        if (!updateKeyShaped(key)) @panic("-Dupdate-test-key must be a base64 Ed25519 public key");
    }
    const modules = wireAgentCore(b, artifacts.exe.root_module, bundle, artifact, update_test_key, distribution, commit);
    const test_modules = if (artifacts.tests.root_module != artifacts.exe.root_module)
        wireAgentCore(b, artifacts.tests.root_module, bundle, artifact, update_test_key, distribution, commit)
    else
        modules;
    const logging = existingImport(test_modules.app, "app_logging");
    const log_step = b.step("test-logging", "Verify bounded runtime logging and typed privacy fields");
    const contract_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-log-contract", .root_module = existingImport(logging, "metawork_log_contract") }));
    const engine_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-log-engine", .root_module = existingImport(logging, "metawork_log_engine") }));
    // The default App and Bridge roots already run these filtered cases.
    log_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-renderer-log", .root_module = test_modules.app, .filters = &.{ "Renderer error reports", "Bridge diagnostics", "startup reports an unclean", "startup classifies Office Skill" } })).step);
    log_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-bridge-log", .root_module = test_modules.bridge, .filters = &.{"Bridge diagnostics"} })).step);
    const invalid = b.createModule(.{
        .root_source_file = b.path("tests/fixtures/log_runtime_string.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    invalid.addImport("metawork_log_contract", existingImport(logging, "metawork_log_contract"));
    const negative = b.addObject(.{ .name = "log-runtime-string", .root_module = invalid });
    negative.expect_errors = .{ .contains = "error: runtime strings are not log fields; use a dedicated constructor" };
    const runtime_event = b.createModule(.{
        .root_source_file = b.path("tests/fixtures/log_runtime_event.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    runtime_event.addImport("metawork_log_contract", existingImport(logging, "metawork_log_contract"));
    const invalid_event = b.addObject(.{ .name = "log-runtime-event", .root_module = runtime_event });
    invalid_event.expect_errors = .{ .contains = "error: unable to resolve comptime value" };
    for ([_]*std.Build.Step{ &contract_tests.step, &engine_tests.step, &negative.step, &invalid_event.step }) |check| {
        log_step.dependOn(check);
        artifacts.tests.step.dependOn(check);
    }
    const component_tests = b.addRunArtifact(b.addTest(.{
        .name = "metawork-office-component",
        .root_module = test_modules.app,
        .filters = &.{"Office component"},
    }));
    const component_test_step = b.step("test-office-component", "Exercise the Office component installation lifecycle");
    component_test_step.dependOn(&component_tests.step);
    artifacts.tests.step.dependOn(&component_tests.step);
    // Product's component state, without I/O.
    const component_state_tests = b.addRunArtifact(b.addTest(.{
        .name = "metawork-product-office-component",
        .root_module = existingImport(test_modules.app, "metawork_product_office_component"),
    }));
    component_test_step.dependOn(&component_state_tests.step);
    artifacts.tests.step.dependOn(&component_state_tests.step);
    // Cross-task memory: the format on its own, and the store against the
    // fs engine Application composes, from a test root (Product links no
    // engine).
    const memory_step = b.step("test-product-memory", "Run the memory format and store tests");
    const memory_format_tests = b.addRunArtifact(b.addTest(.{
        .name = "metawork-product-memory",
        .root_module = existingImport(test_modules.app, "metawork_product_memory"),
    }));
    memory_step.dependOn(&memory_format_tests.step);
    artifacts.tests.step.dependOn(&memory_format_tests.step);
    const memory_store_module = b.createModule(.{
        .root_source_file = b.path("tests/product/memory_store_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    const product_memory_module = existingImport(test_modules.app, "metawork_product_memory");
    memory_store_module.addImport("metawork_product_memory", product_memory_module);
    memory_store_module.addImport("config_file", existingImport(product_memory_module, "config_file"));
    memory_store_module.addImport("metawork_fs_engine", existingImport(test_modules.app, "metawork_fs_engine"));
    // The log contract the store records through, so its test sink fits.
    memory_store_module.addImport("metawork_log_contract", existingImport(product_memory_module, "metawork_log_contract"));
    const memory_store_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-product-memory-store", .root_module = memory_store_module }));
    memory_step.dependOn(&memory_store_tests.step);
    artifacts.tests.step.dependOn(&memory_store_tests.step);
    // The Bridge replies Settings reads, and the data-directory protection.
    memory_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-memory-bridge", .root_module = test_modules.bridge, .filters = &.{"memory replies"} })).step);
    memory_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-memory", .root_module = test_modules.app, .filters = &.{"every registered directory is closed"} })).step);
    // The Foundation fs family's own tests. Application composes its own
    // engine in wireAgentCore, without fault points.
    const metawork_fs_contract = b.createModule(.{
        .root_source_file = b.path("src/foundation/fs/contract.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    const metawork_fs_engine = b.createModule(.{
        .root_source_file = b.path("src/foundation/fs/engine.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        // renameatx_np and fcntl(F_FULLFSYNC) come from libSystem.
        .link_libc = if (test_modules.app.resolved_target.?.result.os.tag == .macos) true else null,
    });
    metawork_fs_engine.addImport("metawork_fs_contract", metawork_fs_contract);
    // Step-boundary fault points, for this test-only engine and the fixture
    // process that links it. An engine Application composes sets false.
    const fs_options = b.addOptions();
    fs_options.addOption(bool, "fault_points", true);
    metawork_fs_engine.addOptions("metawork_fs_options", fs_options);
    const fs_step = b.step("test-foundation-fs", "Run the Foundation fs contract, engine and cross-process tests");
    for ([_]*std.Build.Module{ metawork_fs_contract, metawork_fs_engine }) |module| {
        const fs_tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
        fs_step.dependOn(&fs_tests.step);
        artifacts.tests.step.dependOn(&fs_tests.step);
    }
    const fs_fixture_module = b.createModule(.{
        .root_source_file = b.path("tests/support/fs_fixture.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    fs_fixture_module.addImport("metawork_fs_contract", metawork_fs_contract);
    fs_fixture_module.addImport("metawork_fs_engine", metawork_fs_engine);
    const fs_fixture = b.addExecutable(.{ .name = "metawork-fs-fixture", .root_module = fs_fixture_module });
    const install_fs_fixture = b.addInstallArtifact(fs_fixture, .{});
    const fs_process_module = b.createModule(.{
        .root_source_file = b.path("tests/foundation/fs_process_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    fs_process_module.addImport("metawork_fs_contract", metawork_fs_contract);
    fs_process_module.addImport("metawork_fs_engine", metawork_fs_engine);
    const fs_process_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-fs-process", .root_module = fs_process_module }));
    fs_process_tests.step.dependOn(&install_fs_fixture.step);
    const fs_fixture_name = if (test_modules.app.resolved_target.?.result.os.tag == .windows) "metawork-fs-fixture.exe" else "metawork-fs-fixture";
    fs_process_tests.setEnvironmentVariable("METAWORK_FS_FIXTURE", b.getInstallPath(.bin, fs_fixture_name));
    fs_step.dependOn(&fs_process_tests.step);
    artifacts.tests.step.dependOn(&fs_process_tests.step);

    const feedback_tests = b.addTest(.{ .name = "metawork-feedback", .root_module = test_modules.product_feedback });
    const run_feedback_tests = b.addRunArtifact(feedback_tests);
    const feedback_step = b.step("test-feedback", "Run Product feedback report format and Application upload tests");
    feedback_step.dependOn(&run_feedback_tests.step);
    feedback_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-feedback", .root_module = test_modules.app, .filters = &.{ "feedback", "exit report", "login session", "startup reports an unclean" } })).step);
    artifacts.tests.step.dependOn(&run_feedback_tests.step);
    const settings_step = b.step("test-settings", "Run Application settings and the legacy preferences import tests");
    settings_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-settings", .root_module = test_modules.app, .filters = &.{ "settings", "legacy preferences import" } })).step);
    settings_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-settings-bridge", .root_module = test_modules.bridge, .filters = &.{"Dispatcher validates authority"} })).step);
    const web_sites_step = b.step("test-web-sites", "Run the local web site server, its request rules and its port registry");
    web_sites_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-web-sites", .root_module = test_modules.app, .filters = &.{"web site"} })).step);
    const web_pages_step = b.step("test-web-pages", "Run the Task panel's web pages: their views, policy and Bridge requests");
    web_pages_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-web-pages", .root_module = test_modules.app, .filters = &.{"web pages"} })).step);
    web_pages_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-web-pages-bridge", .root_module = test_modules.bridge, .filters = &.{ "web page", "Dispatcher validates authority", "external link validation", "Output action Bridge" } })).step);
    const drafts_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-product-drafts", .root_module = test_modules.product_drafts }));
    const drafts_step = b.step("test-drafts", "Run the drafts format, the Application drafts store and coordinator, and the drafts Bridge commands");
    drafts_step.dependOn(&drafts_tests.step);
    drafts_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-drafts", .root_module = test_modules.app, .filters = &.{ "drafts", "legacy handoff import" } })).step);
    drafts_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-drafts-bridge", .root_module = test_modules.bridge, .filters = &.{"Dispatcher validates authority"} })).step);
    artifacts.tests.step.dependOn(&drafts_tests.step);
    const inbox_tests = b.addTest(.{ .name = "metawork-inbox", .root_module = test_modules.product_inbox });
    const run_inbox_tests = b.addRunArtifact(inbox_tests);
    b.step("test-inbox", "Run Product MetaTeam inbox policy tests").dependOn(&run_inbox_tests.step);
    artifacts.tests.step.dependOn(&run_inbox_tests.step);
    const knowledge_tests = b.addTest(.{ .name = "metawork-knowledge", .root_module = test_modules.product_knowledge });
    const run_knowledge_tests = b.addRunArtifact(knowledge_tests);
    const knowledge_step = b.step("test-knowledge", "Run Product knowledge space tests and those of the tool that searches one");
    knowledge_step.dependOn(&run_knowledge_tests.step);
    const search_knowledge_unit = b.createModule(.{
        .root_source_file = b.path("src/agent/search_knowledge.zig"),
        .target = test_modules.agent.resolved_target,
        .optimize = test_modules.agent.optimize,
    });
    search_knowledge_unit.addImport("agent_http_transport", test_modules.agent_http_transport);
    knowledge_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-search-knowledge-unit", .root_module = search_knowledge_unit })).step);
    artifacts.tests.step.dependOn(knowledge_step);
    if (test_modules.app.resolved_target.?.result.os.tag == .macos) {
        if (b.sysroot) |sysroot| test_modules.app.addFrameworkPath(.{
            .cwd_relative = b.pathJoin(&.{ sysroot, "System/Library/Frameworks" }),
        });
        test_modules.app.linkFramework("AppKit", .{});
        // Application asks the keychain whether an entry exists without
        // reading it (the app links Security through the Native SDK).
        test_modules.app.linkFramework("Security", .{});
    }
    const lifecycle_fixture = createLifecycleFixture(b, test_modules, bundle.link_libc);
    const office_host_module = b.createModule(.{
        .root_source_file = b.path("src/app/office_component_test_host.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "no_follow_file", "metawork_product_office_component", "metawork_log_contract", "metawork_app_identity", "metawork_http_transport", "metawork_fs_contract", "office_input_lock" }) |name|
        office_host_module.addImport(name, existingImport(test_modules.app, name));
    if (test_modules.app.resolved_target.?.result.os.tag == .macos) {
        if (b.sysroot) |sysroot| office_host_module.addFrameworkPath(.{
            .cwd_relative = b.pathJoin(&.{ sysroot, "System/Library/Frameworks" }),
        });
        office_host_module.addCSourceFile(.{ .file = b.path("src/app/office_component_macos.c") });
    }
    const office_host = b.addExecutable(.{ .name = "office-component-test-host", .root_module = office_host_module });
    b.step("build-office-component-test-host", "Build the isolated component acceptance host").dependOn(&b.addInstallArtifact(office_host, .{}).step);
    const office_pipeline_options = b.addOptions();
    office_pipeline_options.addOptionPath("component_host", office_host.getEmittedBin());
    office_pipeline_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for Office pipeline fixture"));
    office_pipeline_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/office_pipeline.mjs"));
    const office_pipeline_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/office_pipeline_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    office_pipeline_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    office_pipeline_cases.addImport("config_file", existingImport(test_modules.product_workspace_configuration, "config_file"));
    office_pipeline_cases.addOptions("office_pipeline_options", office_pipeline_options);
    const managed_shell_test = b.addRunArtifact(b.addTest(.{ .name = "metawork-office-component-shell", .root_module = office_pipeline_cases, .filters = &.{"Office component production Bash"} }));
    managed_shell_test.addPathDir(std.fs.path.dirname(bundle.runtime_files[0]).?);
    component_test_step.dependOn(&managed_shell_test.step);
    const office_pipeline_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-office-pipeline", .root_module = office_pipeline_cases }));
    office_pipeline_tests.addPathDir(std.fs.path.dirname(bundle.runtime_files[0]).?);
    b.step("test-office-pipeline", "Run canonical Core and Product Office event pipeline qualification").dependOn(&office_pipeline_tests.step);
    // A Task's Office request with real Core, a local provider and the real
    // component installer (the real installation needs METAWORK_OFFICE_INPUT_DIR).
    const office_request_component = b.createModule(.{
        .root_source_file = b.path("src/app/office_component.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "metawork_product_office_component", "metawork_log_contract", "metawork_http_transport", "office_input_lock" }) |name|
        office_request_component.addImport(name, existingImport(test_modules.app, name));
    if (test_modules.app.resolved_target.?.result.os.tag == .macos)
        office_request_component.addCSourceFile(.{ .file = b.path("src/app/office_component_macos.c") });
    const office_request_options = b.addOptions();
    office_request_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for Office request fixture"));
    office_request_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/office_request.mjs"));
    const office_request_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/office_request_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    office_request_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    office_request_cases.addImport("app_office_component", office_request_component);
    office_request_cases.addImport("office_input_lock", existingImport(test_modules.app, "office_input_lock"));
    office_request_cases.addImport("metawork_product_office_component", existingImport(test_modules.app, "metawork_product_office_component"));
    office_request_cases.addOptions("office_request_options", office_request_options);
    const office_request_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-office-request", .root_module = office_request_cases }));
    office_request_tests.addPathDir(std.fs.path.dirname(bundle.runtime_files[0]).?);
    b.step("test-office-request", "Run a Task's Office request through real Core, a local provider and the component installer").dependOn(&office_request_tests.step);
    artifacts.tests.step.dependOn(&office_request_tests.step);
    const skill_resource_tests = b.addRunArtifact(b.addTest(.{
        .name = "metawork-skill-resource-context",
        .root_module = office_pipeline_cases,
        .filters = &.{"Skill resource context"},
    }));
    b.step("test-skill-resource-context", "Verify managed Skill resource reads through both canonical Core inputs").dependOn(&skill_resource_tests.step);
    artifacts.tests.step.dependOn(&office_pipeline_tests.step);
    const instructions_options = b.addOptions();
    instructions_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for the instructions provider fixture"));
    instructions_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/instructions_provider.mjs"));
    const instructions_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/instructions_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    instructions_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    instructions_cases.addOptions("instructions_options", instructions_options);
    const instructions_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-instructions-pipeline", .root_module = instructions_cases }));
    b.step("test-instructions-pipeline", "Run canonical Core and Product user instruction delivery against a local provider").dependOn(&instructions_tests.step);
    artifacts.tests.step.dependOn(&instructions_tests.step);
    const review_handoff_options = b.addOptions();
    review_handoff_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for the review handoff provider fixture"));
    review_handoff_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/review_handoff_provider.mjs"));
    const review_handoff_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/review_handoff_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    review_handoff_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    review_handoff_cases.addOptions("review_handoff_options", review_handoff_options);
    const review_handoff_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-review-handoff", .root_module = review_handoff_cases }));
    b.step("test-review-handoff", "Run canonical Core and Product automatic review handing a denied step to a person against a local provider").dependOn(&review_handoff_tests.step);
    artifacts.tests.step.dependOn(&review_handoff_tests.step);
    const stall_gate_options = b.addOptions();
    stall_gate_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for the stall gate provider fixture"));
    stall_gate_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/stall_gate_provider.mjs"));
    const stall_gate_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/stall_gate_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    stall_gate_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    stall_gate_cases.addOptions("stall_gate_options", stall_gate_options);
    const stall_gate_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-stall-gate", .root_module = stall_gate_cases }));
    b.step("test-stall-gate", "Run canonical Core and Product stall_gate enforcement against a local provider").dependOn(&stall_gate_tests.step);
    artifacts.tests.step.dependOn(&stall_gate_tests.step);
    const model_retry_options = b.addOptions();
    model_retry_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for the model retry provider fixture"));
    model_retry_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/model_retry_provider.mjs"));
    const model_retry_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/model_retry_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    model_retry_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    model_retry_cases.addOptions("model_retry_options", model_retry_options);
    const model_retry_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-model-retry", .root_module = model_retry_cases }));
    b.step("test-model-retry", "Run canonical Core and Product retry of a failed model request against a local provider").dependOn(&model_retry_tests.step);
    artifacts.tests.step.dependOn(&model_retry_tests.step);
    const goal_options = b.addOptions();
    goal_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for the goal provider fixture"));
    goal_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/goal_provider.mjs"));
    const goal_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/goal_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    goal_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    goal_cases.addOptions("goal_options", goal_options);
    const goal_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-goal", .root_module = goal_cases }));
    b.step("test-goal", "Run a goal and what ends it over canonical Core and Product against a local provider").dependOn(&goal_tests.step);
    artifacts.tests.step.dependOn(&goal_tests.step);
    const edit_after_restore_options = b.addOptions();
    edit_after_restore_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for the edit after restore provider fixture"));
    edit_after_restore_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/edit_after_restore_provider.mjs"));
    const edit_after_restore_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/edit_after_restore_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    edit_after_restore_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    edit_after_restore_cases.addOptions("edit_after_restore_options", edit_after_restore_options);
    const edit_after_restore_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-edit-after-restore", .root_module = edit_after_restore_cases }));
    b.step("test-edit-after-restore", "Run canonical Core and Product edit of an earlier message after a compaction and a restore against a local provider").dependOn(&edit_after_restore_tests.step);
    artifacts.tests.step.dependOn(&edit_after_restore_tests.step);
    const saved_checkpoint_options = b.addOptions();
    saved_checkpoint_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for the saved checkpoint provider fixture"));
    saved_checkpoint_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/edit_after_restore_provider.mjs"));
    const saved_checkpoint_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/saved_checkpoint_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    saved_checkpoint_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    saved_checkpoint_cases.addOptions("saved_checkpoint_options", saved_checkpoint_options);
    const saved_checkpoint_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-saved-checkpoint", .root_module = saved_checkpoint_cases }));
    b.step("test-saved-checkpoint", "Run canonical Core's whole export of a saved Session back into its saved conversation against a local provider").dependOn(&saved_checkpoint_tests.step);
    artifacts.tests.step.dependOn(&saved_checkpoint_tests.step);
    // Another product that shares saved sessions. AgentCore's settings belong
    // to a process, so it is one of its own.
    const shared_peer_module = b.createModule(.{
        .root_source_file = b.path("tests/support/shared_session_peer.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    shared_peer_module.addImport("lifecycle_fixture", lifecycle_fixture);
    const shared_peer = b.addExecutable(.{ .name = "metawork-shared-session-peer", .root_module = shared_peer_module });
    const shared_sessions = b.createModule(.{
        .root_source_file = b.path("tests/support/shared_sessions.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    shared_sessions.addImport("lifecycle_fixture", lifecycle_fixture);
    const shared_restore_options = b.addOptions();
    shared_restore_options.addOptionPath("peer_path", shared_peer.getEmittedBin());
    shared_restore_options.addOption([]const u8, "conversation_lost", @embedFile("frontend/src/contracts/__fixtures__/conversation-lost.fixture"));
    shared_restore_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for the shared restore provider fixture"));
    shared_restore_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/edit_after_restore_provider.mjs"));
    shared_restore_options.addOption([]const u8, "connector_path", b.pathFromRoot("tests/fixtures/mcp_server.mjs"));
    shared_restore_options.addOption([]const u8, "png_path", b.pathFromRoot("src/agent/testdata/generated.png"));
    shared_restore_options.addOption([]const u8, "mp3_path", b.pathFromRoot("tests/fixtures/generated-audio.mp3"));
    shared_restore_options.addOption([]const u8, "mp4_path", b.pathFromRoot("tests/fixtures/generated-video.mp4"));
    shared_restore_options.addOption([]const u8, "docx_path", b.pathFromRoot("tests/fixtures/office/read/pages.docx"));
    const shared_restore_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/shared_restore_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    shared_restore_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    shared_restore_cases.addImport("shared_sessions", shared_sessions);
    shared_restore_cases.addOptions("shared_restore_options", shared_restore_options);
    const shared_restore_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-shared-restore", .root_module = shared_restore_cases }));
    // The options alone tie the peer to its tests only after this function, too
    // late for agentcore_bundle.useBundledUbsan to find it.
    shared_restore_tests.step.dependOn(&shared_peer.step);
    b.step("test-shared-restore", "Run canonical Core's answers to opening a conversation two products share against a local provider").dependOn(&shared_restore_tests.step);
    artifacts.tests.step.dependOn(&shared_restore_tests.step);
    const shared_session_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/shared_session_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    shared_session_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    shared_session_cases.addImport("shared_sessions", shared_sessions);
    shared_session_cases.addImport("metawork_log_contract", existingImport(test_modules.agent_contract, "metawork_log_contract"));
    shared_session_cases.addOptions("shared_session_options", shared_restore_options);
    shared_session_cases.addImport("app_execution_client", test_modules.app_execution_client);
    shared_session_cases.addImport("app_execution_host", test_modules.app_execution_host);
    // The first message of a new Task comes from the interface itself, through
    // the Bridge.
    shared_session_cases.addImport("metawork_bridge", test_modules.bridge);
    shared_session_cases.addImport("native_sdk", existingImport(test_modules.bridge, "native_sdk"));
    shared_session_cases.addImport("metawork_http_transport", existingImport(test_modules.app, "metawork_http_transport"));
    shared_session_cases.addImport("metawork_mcp_platform", test_modules.mcp_platform);
    shared_session_cases.addImport("metawork_product_mcp", test_modules.product_mcp);
    shared_session_cases.addImport("image_output", test_modules.image_output);
    shared_session_cases.addImport("media_job_output", test_modules.media_job_output);
    shared_session_cases.addImport("app_output_file", test_modules.output_file);
    shared_session_cases.addImport("product_control_file_preview", test_modules.product_control_file_preview);
    for ([_][]const u8{ "office_reader", "metawork_fs_engine" }) |name|
        shared_session_cases.addImport(name, existingImport(test_modules.app, name));
    const shared_renderer_options = b.addOptions();
    shared_renderer_options.addOption([]const u8, "app_path", b.pathFromRoot("tests/fixtures/renderer_app.mjs"));
    shared_renderer_options.addOption([]const u8, "commands_path", b.pathFromRoot("tests/fixtures/renderer_commands.mjs"));
    shared_renderer_options.addOption([]const u8, "pages_path", b.pathFromRoot("tests/fixtures/renderer_pages.mjs"));
    shared_session_cases.addOptions("shared_renderer_options", shared_renderer_options);
    const shared_session_step = b.step("test-shared-session", "Run canonical Core, Product and a real history over Tasks kept in the shared sessions directory against a local provider");
    switch (sharedSessionShards(b)) {
        .failed => |message| {
            const fail = b.addFail(message);
            shared_session_step.dependOn(&fail.step);
            artifacts.tests.step.dependOn(&fail.step);
        },
        .ok => |shared_session_shards| {
            // What the interface is made of, and a server that is started, are no input
            // of the build otherwise.
            var previous_compile: ?*std.Build.Step = null;
            for ([_]struct { name: []const u8, filters: []const []const u8 }{
                .{ .name = "metawork-shared-session-a", .filters = shared_session_shards.first },
                .{ .name = "metawork-shared-session-b", .filters = shared_session_shards.second },
            }) |shard| {
                const compile = b.addTest(.{
                    .name = shard.name,
                    .root_module = shared_session_cases,
                    .filters = shard.filters,
                });
                if (previous_compile) |prev| compile.step.dependOn(prev);
                previous_compile = &compile.step;
                const shared_session_tests = b.addRunArtifact(compile);
                for ([_][]const u8{ "tests/fixtures/host_bridge.mjs", "tests/fixtures/renderer_app.mjs", "tests/fixtures/renderer_commands.mjs", "tests/fixtures/renderer_pages.mjs", "tests/fixtures/mcp_server.mjs", "frontend/src/contracts/decode-contracts.ts", "frontend/src/features/composer/hooks/submission.ts" }) |path|
                    shared_session_tests.addFileInput(b.path(path));
                shared_session_step.dependOn(&shared_session_tests.step);
                artifacts.tests.step.dependOn(&shared_session_tests.step);
            }
        },
    }
    const storage_cleanup = b.createModule(.{
        .root_source_file = b.path("src/app/storage_cleanup.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    for ([_][]const u8{ "metawork_log_contract", "metawork_product_control", "metawork_product_task", "metawork_product_workspace", "metawork_thread" }) |name|
        storage_cleanup.addImport(name, existingImport(test_modules.app, name));
    const deleted_task_output_options = b.addOptions();
    deleted_task_output_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for the deleted Task provider fixture"));
    deleted_task_output_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/long_output_provider.mjs"));
    const deleted_task_output_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/deleted_task_output_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    deleted_task_output_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    deleted_task_output_cases.addImport("app_storage_cleanup", storage_cleanup);
    deleted_task_output_cases.addOptions("deleted_task_output_options", deleted_task_output_options);
    const deleted_task_output_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-deleted-task-output", .root_module = deleted_task_output_cases }));
    b.step("test-deleted-task-output", "Run canonical Core, Product and the storage cleaner over a deleted Task's long results against a local provider").dependOn(&deleted_task_output_tests.step);
    artifacts.tests.step.dependOn(&deleted_task_output_tests.step);

    // The default Agent contract root already runs the media, MCP and ReadOffice cases.
    const image_unit = b.createModule(.{
        .root_source_file = b.path("src/agent/generate_image.zig"),
        .target = test_modules.agent.resolved_target,
        .optimize = test_modules.agent.optimize,
        .link_libc = bundle.link_libc,
    });
    image_unit.addImport("agent_http_transport", test_modules.agent_http_transport);
    image_unit.addImport("metawork_image_metadata", test_modules.metawork_image_metadata);
    const image_tests = b.addTest(.{ .name = "metawork-generate-image-unit", .root_module = image_unit });
    const image_unit_run = b.addRunArtifact(image_tests);
    b.step("test-generate-image-unit", "Run GenerateImage codec and argument tests").dependOn(&image_unit_run.step);
    for ([_][3][]const u8{
        .{ "src/agent/generate_video.zig", "video", "GenerateVideo" },
        .{ "src/agent/generate_audio.zig", "audio", "GenerateAudio" },
    }) |tool| {
        const media_job_unit = b.createModule(.{
            .root_source_file = b.path(tool[0]),
            .target = test_modules.agent.resolved_target,
            .optimize = test_modules.agent.optimize,
            .link_libc = bundle.link_libc,
        });
        media_job_unit.addImport("agent_present_files", test_modules.agent_present_files);
        media_job_unit.addImport("agent_http_transport", test_modules.agent_http_transport);
        media_job_unit.addImport("metawork_image_metadata", test_modules.metawork_image_metadata);
        media_job_unit.addImport("metawork_audio_format", test_modules.metawork_audio_format);
        media_job_unit.addImport("metawork_log_contract", existingImport(test_modules.agent_contract, "metawork_log_contract"));
        const media_job_unit_run = b.addRunArtifact(b.addTest(.{ .name = b.fmt("metawork-generate-{s}-unit", .{tool[1]}), .root_module = media_job_unit }));
        b.step(b.fmt("test-generate-{s}-unit", .{tool[1]}), b.fmt("Run {s} model-facing contract tests", .{tool[2]})).dependOn(&media_job_unit_run.step);
    }
    const mcp_manage_unit = b.createModule(.{
        .root_source_file = b.path("src/agent/mcp_manage.zig"),
        .target = test_modules.agent.resolved_target,
        .optimize = test_modules.agent.optimize,
    });
    const mcp_manage_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-mcp-manage", .root_module = mcp_manage_unit }));
    b.step("test-mcp-manage", "Run ManageMcp model-facing contract tests").dependOn(&mcp_manage_tests.step);
    const scheduled_tasks_unit = b.createModule(.{
        .root_source_file = b.path("src/agent/scheduled_tasks.zig"),
        .target = test_modules.agent.resolved_target,
        .optimize = test_modules.agent.optimize,
    });
    const scheduled_tasks_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-scheduled-tasks-tool", .root_module = scheduled_tasks_unit }));
    const separate_task_unit = b.createModule(.{
        .root_source_file = b.path("src/agent/separate_task.zig"),
        .target = test_modules.agent.resolved_target,
        .optimize = test_modules.agent.optimize,
    });
    const scheduled_tasks_step = b.step("test-scheduled-tasks-tool", "Run ManageScheduledTasks and SeparateTask model-facing contract tests");
    scheduled_tasks_step.dependOn(&scheduled_tasks_tests.step);
    scheduled_tasks_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-separate-task-tool", .root_module = separate_task_unit })).step);
    const manage_memory_unit = b.createModule(.{
        .root_source_file = b.path("src/agent/manage_memory.zig"),
        .target = test_modules.agent.resolved_target,
        .optimize = test_modules.agent.optimize,
    });
    const manage_memory_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-manage-memory-tool", .root_module = manage_memory_unit }));
    memory_step.dependOn(&manage_memory_tests.step);
    const read_office_unit = b.createModule(.{
        .root_source_file = b.path("src/agent/read_office.zig"),
        .target = test_modules.agent.resolved_target,
        .optimize = test_modules.agent.optimize,
    });
    const read_office_unit_run = b.addRunArtifact(b.addTest(.{ .name = "metawork-read-office-unit", .root_module = read_office_unit }));
    b.step("test-read-office-unit", "Run ReadOffice argument, schema and failure message tests").dependOn(&read_office_unit_run.step);
    const python_runtime_unit = b.createModule(.{
        .root_source_file = b.path("src/agent/load_python_runtime.zig"),
        .target = test_modules.agent.resolved_target,
        .optimize = test_modules.agent.optimize,
    });
    const python_runtime_unit_run = b.addRunArtifact(b.addTest(.{ .name = "metawork-python-runtime-unit", .root_module = python_runtime_unit }));
    b.step("test-python-runtime-unit", "Run LoadPythonRuntime schema and answer tests").dependOn(&python_runtime_unit_run.step);
    const image_codec_unit = b.createModule(.{
        .root_source_file = b.path("src/agent/image_generation.zig"),
        .target = test_modules.agent.resolved_target,
        .optimize = test_modules.agent.optimize,
        .link_libc = bundle.link_libc,
    });
    image_codec_unit.addImport("agent_http_transport", test_modules.agent_http_transport);
    image_codec_unit.addImport("metawork_image_metadata", test_modules.metawork_image_metadata);
    artifacts.tests.step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.metawork_image_metadata })).step);
    artifacts.tests.step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.metawork_audio_format })).step);
    const image_codec_tests = b.addTest(.{ .name = "metawork-image-generation-unit", .root_module = image_codec_unit });
    const image_codec_run = b.addRunArtifact(image_codec_tests);
    b.step("test-image-generation-unit", "Run bounded Images Generation tests").dependOn(&image_codec_run.step);
    test_modules.app.addImport("lifecycle_fixture", lifecycle_fixture);
    test_modules.bridge.addImport("lifecycle_fixture", lifecycle_fixture);
    const sdk_consumption_tests = b.addTest(.{
        .name = "metawork-sdk-consumption",
        .root_module = test_modules.app,
        .filters = &.{"SDK consumption"},
    });
    const sdk_consumption_step = b.step("test-sdk-consumption", "Run Application Native SDK effect bindings");
    sdk_consumption_step.dependOn(&b.addRunArtifact(sdk_consumption_tests).step);
    sdk_consumption_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-credential-failure", .root_module = test_modules.app_credential_failure })).step);
    const dialog_step = b.step("test-native-dialogs", "Run asynchronous dialog ports, continuations and cancellation");
    dialog_step.dependOn(&b.addRunArtifact(sdk_consumption_tests).step);
    dialog_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-dialog-mcp", .root_module = test_modules.app, .filters = &.{ "MCP asynchronous", "MCP Application" } })).step);
    const dialog_bridge_tests = b.addTest(.{ .name = "metawork-dialog-bridge", .root_module = test_modules.bridge, .filters = &.{ "dialog", "Skill import admission", "unified add", "Output action Bridge", "Automatic Workspace root Bridge", "Dispatcher validates authority" } });
    dialog_step.dependOn(&b.addRunArtifact(dialog_bridge_tests).step);
    dialog_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-dialog-output", .root_module = test_modules.product_control_runtime, .filters = &.{ "Save As", "Output file", "Output inspection", "Output checks" } })).step);
    // What the runner of each build trusts: the release build hands updates
    // to the Native SDK; no other build does.
    const distribution_updates = b.createModule(.{
        .root_source_file = b.path("tests/integration/distribution_updates.zig"),
        .target = modules.app.resolved_target,
        .optimize = modules.app.optimize,
    });
    distribution_updates.addImport("runner_manifest", existingImport(existingImport(artifacts.exe.root_module, "runner"), "app_manifest_zon"));
    distribution_updates.addImport("app_identity", existingImport(modules.app, "metawork_app_identity"));
    b.step("test-distribution-updates", "Verify which builds hand updates to the Native SDK updater")
        .dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-distribution-updates", .root_module = distribution_updates })).step);
    const window_chrome_tests = b.addTest(.{
        .name = "metawork-window-chrome",
        .root_module = test_modules.app,
        .filters = &.{ "window", "Window", "titlebar", "resize", "disconnect", "refresh" },
    });
    const window_chrome_step = b.step("test-window-chrome", "Run Application window-chrome and Bridge tests");
    window_chrome_step.dependOn(&b.addRunArtifact(window_chrome_tests).step);
    const window_chrome_bridge_tests = b.addTest(.{
        .name = "metawork-window-chrome-bridge",
        .root_module = test_modules.bridge,
        .filters = &.{ "window chrome", "Dispatcher validates authority", "external link validation" },
    });
    window_chrome_step.dependOn(&b.addRunArtifact(window_chrome_bridge_tests).step);
    addLifecycleTests(
        b,
        test_modules,
        lifecycle_fixture,
        bundle.link_libc,
        &artifacts.tests.step,
    );
    const full_access_options = b.addOptions();
    full_access_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for the full_access provider fixture"));
    full_access_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/full_access_provider.mjs"));
    const full_access_cases = b.createModule(.{
        .root_source_file = b.path("tests/integration/lifecycle/full_access_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
        .link_libc = bundle.link_libc,
    });
    full_access_cases.addImport("lifecycle_fixture", lifecycle_fixture);
    full_access_cases.addImport("metawork_log_contract", existingImport(test_modules.agent_contract, "metawork_log_contract"));
    full_access_cases.addOptions("full_access_options", full_access_options);
    const full_access_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-full-access", .root_module = full_access_cases }));
    b.step("test-full-access", "Run canonical Core and Product full_access permission policy against a local provider").dependOn(&full_access_tests.step);
    artifacts.tests.step.dependOn(&full_access_tests.step);
    addMcpConnectorTests(b, test_modules, bundle.link_libc);
    addMcpStdioTests(b, test_modules, bundle.link_libc);
    addMcpHttpTests(b, test_modules, bundle.link_libc);
    const envelope_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-agent-mcp-envelope", .root_module = test_modules.agent_mcp_envelope }));
    b.step("test-mcp-envelope", "Run bounded MCP routing tests").dependOn(&envelope_tests.step);
    const tool_observation_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-agent-mcp-tool-observation", .root_module = test_modules.agent_mcp_tool_observation }));
    b.step("test-mcp-tool-observation", "Run the tests of what MCP listings declare of their tools").dependOn(&tool_observation_tests.step);
    addMcpRuntimeTests(b, test_modules, bundle.link_libc);
    addMcpCatalogTests(b, test_modules, bundle.link_libc);
    addMcpConfigurationTests(b, test_modules, bundle.link_libc);
    addProductMcpStateTests(b, test_modules, bundle.link_libc);
    addProductMcpPolicyTests(b, test_modules, bundle.link_libc);
    addProductMcpViewTests(b, test_modules, bundle.link_libc);
    addProductMcpRefreshJobTests(b, test_modules, bundle.link_libc);
    addProductMcpRuntimeTests(b, test_modules, bundle.link_libc);
    addMcpPlatformTests(b, test_modules, bundle.link_libc);
    addMcpOauthTests(b, test_modules, bundle.link_libc);
    addMcpAppTests(b, test_modules, bundle.link_libc);
    addProductControlMcpTests(b, test_modules, bundle.link_libc);
    const module_tests = [_]struct {
        name: []const u8,
        root_module: *std.Build.Module,
    }{
        .{ .name = "metawork-oauth-mechanics", .root_module = test_modules.metawork_oauth_mechanics },
        .{ .name = "metawork-product-models-contract", .root_module = test_modules.models_contract },
        .{ .name = "metawork-product-agent-protocol-adapter", .root_module = test_modules.product_agent_protocol_adapter },
        .{ .name = "metawork-account-contract", .root_module = test_modules.account_contract },
        .{ .name = "metawork-account-summary", .root_module = test_modules.account_summary },
        .{ .name = "metawork-account-avatar", .root_module = test_modules.account_avatar },
        .{ .name = "metawork-account-oauth", .root_module = test_modules.account_oauth },
        .{ .name = "metawork-metask-client", .root_module = test_modules.metask_client },
        .{ .name = "metawork-account-credential-store", .root_module = test_modules.account_credential_store },
        .{ .name = "metawork-product-models-providers", .root_module = test_modules.models_providers },
        .{ .name = "metawork-product-models-ports", .root_module = test_modules.models_ports },
        .{ .name = "metawork-product-models-runtime", .root_module = test_modules.models_runtime },
        .{ .name = "metawork-product-models", .root_module = test_modules.models },
        .{ .name = "metawork-account-loopback", .root_module = test_modules.account_loopback },
        .{ .name = "metawork-oauth-loopback-transport", .root_module = test_modules.metawork_oauth_loopback_transport },
        .{ .name = "metawork-select-start", .root_module = existingImport(test_modules.metawork_oauth_loopback_transport, "metawork_select_start") },
        .{ .name = "metawork-thread", .root_module = existingImport(test_modules.app_execution_server, "metawork_thread") },
        .{ .name = "metawork-http-memory", .root_module = existingImport(test_modules.app, "metawork_http_memory") },
        .{ .name = "metawork-http-transport", .root_module = existingImport(test_modules.app, "metawork_http_transport") },
        .{ .name = "metawork-http-sse", .root_module = existingImport(test_modules.agent_mcp_http, "metawork_http_sse") },
        .{ .name = "metawork-account-login-attempt", .root_module = test_modules.account_login_attempt },
        .{ .name = "metawork-product-models-metask", .root_module = test_modules.models_metask },
        .{ .name = "metawork-account-credentials-runtime", .root_module = test_modules.account_credentials_runtime },
        .{ .name = "metawork-account-network-attempt", .root_module = test_modules.account_network_attempt },
        .{ .name = "metawork-account-state", .root_module = test_modules.account_state },
        .{ .name = "metawork-account-runtime", .root_module = test_modules.account_runtime },
        .{ .name = "metawork-account", .root_module = test_modules.account },
        .{ .name = "metawork-app", .root_module = test_modules.app },
        .{ .name = "metawork-app-account-coordinator", .root_module = test_modules.account_coordinator },
        .{ .name = "metawork-app-models-coordinator", .root_module = test_modules.models_coordinator },
        .{ .name = "metawork-automation-enabled", .root_module = test_modules.automation_enabled },
        .{ .name = "metawork-bridge", .root_module = test_modules.bridge },
        .{ .name = "metawork-agent-mcp-connector", .root_module = test_modules.agent_mcp_connector },
        .{ .name = "metawork-agent-mcp-tool-observation", .root_module = test_modules.agent_mcp_tool_observation },
        .{ .name = "metawork-agent-model-binding", .root_module = test_modules.agent_model_binding },
        .{ .name = "metawork-agent-completion", .root_module = test_modules.agent_completion },
        .{ .name = "metawork-product-permission-review", .root_module = test_modules.product_permission_review },
        .{ .name = "metawork-product-permission-decision", .root_module = test_modules.product_permission_decision },
        .{ .name = "metawork-agent-provider-probe", .root_module = test_modules.agent_provider_probe },
        .{ .name = "metawork-agent-mcp-catalog", .root_module = test_modules.agent_mcp_catalog },
        .{ .name = "metawork-agent-mcp-http", .root_module = test_modules.agent_mcp_http },
        .{ .name = "metawork-agent-mcp-envelope", .root_module = test_modules.agent_mcp_envelope },
        .{ .name = "metawork-agent-mcp-runtime", .root_module = test_modules.agent_mcp_runtime },
        .{ .name = "metawork-agent-mcp-stdio", .root_module = test_modules.agent_mcp_stdio },
        .{ .name = "metawork-agent-checkpoint-restore", .root_module = test_modules.agent_checkpoint_restore },
        .{ .name = "metawork-agent-catalog", .root_module = test_modules.agent_catalog },
        .{ .name = "metawork-agent-checkpoint", .root_module = test_modules.agent_checkpoint },
        .{ .name = "metawork-agent-session", .root_module = test_modules.agent_session },
        .{ .name = "metawork-agent-contract", .root_module = test_modules.agent_contract },
        .{ .name = "metawork-agent-link", .root_module = test_modules.agent_link },
        .{ .name = "metawork-app-execution-mode", .root_module = test_modules.app_execution_mode },
        .{ .name = "metawork-app-execution-host", .root_module = test_modules.app_execution_host },
        .{ .name = "metawork-app-execution-supervision", .root_module = test_modules.app_execution_supervision },
        .{ .name = "metawork-commit-headroom", .root_module = existingImport(test_modules.app_execution_supervision, "metawork_commit_headroom") },
        .{ .name = "metawork-loopback-listen", .root_module = existingImport(test_modules.app, "metawork_loopback_listen") },
        .{ .name = "metawork-app-process-spawn", .root_module = test_modules.app_process_spawn },
        .{ .name = "metawork-app-credential-failure", .root_module = test_modules.app_credential_failure },
        .{ .name = "metawork-agent-present-files", .root_module = test_modules.agent_present_files },
        .{ .name = "metawork-product-attachment", .root_module = test_modules.product_attachment },
        .{ .name = "metawork-product-control", .root_module = test_modules.product_control_runtime },
        .{ .name = "metawork-product-control-account-projection", .root_module = test_modules.product_control_account_projection },
        .{ .name = "metawork-product-control-executor", .root_module = test_modules.product_control_executor },
        .{ .name = "metawork-product-control-file-preview", .root_module = test_modules.product_control_file_preview },
        .{ .name = "metawork-product-control-file-target", .root_module = test_modules.product_control_file_target },
        .{ .name = "metawork-product-control-media-source", .root_module = test_modules.product_control_media_source },
        .{ .name = "metawork-product-attachment-staging", .root_module = test_modules.product_attachment_staging },
        .{ .name = "metawork-product-workspace-automatic-root", .root_module = test_modules.product_workspace_automatic_root },
        .{ .name = "metawork-product-config-file", .root_module = existingImport(test_modules.product_workspace_configuration, "config_file") },
        .{ .name = "metawork-product-workspace-configuration", .root_module = test_modules.product_workspace_configuration },
        .{ .name = "metawork-product-workspace", .root_module = test_modules.product_workspace_runtime },
        .{ .name = "metawork-app-image-output", .root_module = test_modules.image_output },
        .{ .name = "metawork-app-output-file", .root_module = test_modules.output_file },
        .{ .name = "metawork-product-schedule-state", .root_module = test_modules.product_schedule_state },
        .{ .name = "metawork-product-schedule-persistence", .root_module = test_modules.product_schedule_persistence },
        .{ .name = "metawork-product-schedule-view", .root_module = test_modules.product_schedule_view },
        .{ .name = "metawork-product-schedule-runtime", .root_module = test_modules.product_schedule_runtime },
        .{ .name = "metawork-product-skill-package", .root_module = test_modules.product_skill_package },
        .{ .name = "metawork-product-skill-management", .root_module = test_modules.product_skill_management },
        .{ .name = "metawork-product-skill-enablement", .root_module = test_modules.product_skill_enablement },
        .{ .name = "metawork-product-skill-sources", .root_module = test_modules.product_skill_sources },
        .{ .name = "metawork-product-skill-state", .root_module = test_modules.product_skill_state },
        .{ .name = "metawork-product-skill-policy", .root_module = test_modules.product_skill_policy },
        .{ .name = "metawork-product-skill-runtime", .root_module = test_modules.product_skill_runtime },
        .{ .name = "metawork-product-skill-view", .root_module = test_modules.product_skill_view },
        .{ .name = "metawork-product-mcp-configuration", .root_module = test_modules.product_mcp_configuration },
        .{ .name = "metawork-product-mcp-state", .root_module = test_modules.product_mcp_state },
        .{ .name = "metawork-product-mcp-policy", .root_module = test_modules.product_mcp_policy },
        .{ .name = "metawork-product-mcp-view", .root_module = test_modules.product_mcp_view },
        .{ .name = "metawork-product-mcp-refresh-job", .root_module = test_modules.product_mcp_refresh_job },
        .{ .name = "metawork-product-mcp-runtime", .root_module = test_modules.product_mcp_runtime },
        .{ .name = "metawork-mcp-platform", .root_module = test_modules.mcp_platform },
        .{ .name = "metawork-mcp-oauth", .root_module = test_modules.mcp_oauth },
        .{ .name = "metawork-product-task-persistence", .root_module = test_modules.product_task_persistence },
        .{ .name = "metawork-product-task-checkpoint-store", .root_module = test_modules.product_task_checkpoint_store },
        .{ .name = "metawork-product-task-file-change-store", .root_module = test_modules.product_task_file_change_store },
        .{ .name = "metawork-product-task-checkpoint-record", .root_module = test_modules.product_task_checkpoint_record },
        .{ .name = "metawork-product-task-shared-session", .root_module = test_modules.product_task_shared_session },
        .{ .name = "metawork-product-task-sharing", .root_module = test_modules.product_task_sharing },
        .{ .name = "metawork-product-task-worker-lease", .root_module = test_modules.product_task_worker_lease },
        .{ .name = "metawork-product-task-agent-session", .root_module = test_modules.product_task_agent_session },
        .{ .name = "metawork-product-task-attachment", .root_module = test_modules.product_task_attachment },
        .{ .name = "metawork-product-skill-catalog", .root_module = test_modules.product_skill_catalog },
        .{ .name = "metawork-product-task-runtime", .root_module = test_modules.product_task_runtime },
        .{ .name = "metawork-product-task-deletion", .root_module = test_modules.product_task_deletion },
        .{ .name = "metawork-product-task-recovery", .root_module = test_modules.product_task_recovery },
        .{ .name = "metawork-product-task-recovery-job", .root_module = test_modules.product_task_recovery_job },
        .{ .name = "metawork-product-task-approval-job", .root_module = test_modules.product_task_approval_job },
        .{ .name = "metawork-product-task-state", .root_module = test_modules.product_task_state },
        .{ .name = "metawork-product-task-policy", .root_module = test_modules.product_task_policy },
        .{ .name = "metawork-product-task-terminal", .root_module = test_modules.product_task_terminal },
        .{ .name = "metawork-product-task-execution", .root_module = test_modules.product_task_execution },
        .{ .name = "metawork-product-task-view", .root_module = test_modules.product_task_view },
        .{ .name = "metawork-product-instructions", .root_module = test_modules.product_instructions },
    };
    const schedule_tests = b.step("test-product-schedule", "Run Schedule state, persistence and timer authority tests");
    const product_control_step = b.step("test-product-control", "Run the complete Product Control test root");
    const skill_runtime_step = b.step("test-product-skill-runtime", "Run Product Skill runtime and view tests");
    const execution_supervision_step = b.step("test-execution-supervision", "Run the execution process start policy and commit headroom tests");
    for (module_tests) |spec| {
        spec.root_module.link_libc = bundle.link_libc;
        const tests = b.addTest(.{ .name = spec.name, .root_module = spec.root_module });
        artifacts.tests.step.dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_schedule_state or spec.root_module == test_modules.product_schedule_persistence or spec.root_module == test_modules.product_schedule_view or spec.root_module == test_modules.product_schedule_runtime)
            schedule_tests.dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.agent_contract)
            b.step("test-agent-contract", "Run the Agent contract declarations and codec tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_instructions)
            b.step("test-product-instructions", "Run the user instruction file reading and editing tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.agent_link)
            b.step("test-agent-link", "Run the execution link frame, registry and channel tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.agent_session)
            b.step("test-agent-session", "Run the Agent Session unit tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_skill_runtime or spec.root_module == test_modules.product_skill_view)
            skill_runtime_step.dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_skill_policy)
            b.step("test-product-skill-policy", "Run Product Skill authority policy tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_permission_decision)
            b.step("test-permission-decision", "Run the Product permission decision tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_task_persistence)
            b.step("test-product-task-persistence", "Run Product Task history codec and restore tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_task_runtime)
            b.step("test-product-task-runtime", "Run Product Task runtime kernel tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_task_agent_session)
            b.step("test-product-task-agent-session", "Run Product Task Session binding and Conversation numbering tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_task_sharing)
            b.step("test-product-task-sharing", "Run the rules of a conversation shared with other products").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_task_policy)
            b.step("test-product-task-policy", "Run Product Task outcome and feedback policy tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_task_terminal)
            b.step("test-product-task-terminal", "Run the Run terminal legality rules").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_task_view)
            b.step("test-product-task-view", "Run Product Task view encoding tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_task_execution)
            b.step("test-product-task-execution", "Run Product Task executor and terminal publication tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_control_account_projection)
            product_control_step.dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.product_control_runtime) {
            product_control_step.dependOn(&b.addRunArtifact(tests).step);
            const audit = b.addTest(.{
                .name = "workspace-boundary-audit",
                .root_module = spec.root_module,
                .filters = &.{"workspace byte boundary audit"},
            });
            b.step("workspace-boundary-audit", "Verify the production workspace snapshot limit").dependOn(&b.addRunArtifact(audit).step);
            const ownership = b.addTest(.{
                .name = "product-ownership",
                .root_module = spec.root_module,
                .filters = &.{"Product ownership"},
            });
            b.step("test-product-ownership", "Run the Product ownership type guards (G1, G6, G7) and characterization tables").dependOn(&b.addRunArtifact(ownership).step);
        }
        if (spec.root_module == test_modules.output_file) {
            const output_file_step = b.step("test-output-file", "Run Workspace output file tests, and what the end of a Run makes of missing ones");
            output_file_step.dependOn(&b.addRunArtifact(tests).step);
            output_file_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-file-delivery", .root_module = test_modules.app, .filters = &.{ "Application file delivery", "media Workspace probe" } })).step);
        }
        if (spec.root_module == test_modules.image_output)
            b.step("test-image-output", "Run Workspace image output tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.metawork_oauth_loopback_transport)
            b.step("test-oauth-loopback-transport", "Run real OAuth callback concurrency and cancellation tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == test_modules.app_execution_supervision or spec.root_module == existingImport(test_modules.app_execution_supervision, "metawork_commit_headroom"))
            execution_supervision_step.dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == existingImport(test_modules.metawork_oauth_loopback_transport, "metawork_select_start"))
            b.step("test-select-start", "Run partial Select registration cleanup tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == existingImport(test_modules.app, "metawork_loopback_listen"))
            b.step("test-loopback-listen", "Run the exclusive loopback listener tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == existingImport(test_modules.app_execution_server, "metawork_thread"))
            b.step("test-thread", "Run the reserved-stack thread start tests").dependOn(&b.addRunArtifact(tests).step);
        if (spec.root_module == existingImport(test_modules.app, "metawork_http_transport"))
            b.step("test-http-transport", "Run shared HTTP execution and resource tests").dependOn(&b.addRunArtifact(tests).step);
    }
    // Both measurements are tests and build over the test modules: the normal
    // graph compiles them in its own Debug, and each measurement runs in the
    // mode its `-Doptimize` names (docs/validation.md). Over the executable's
    // modules a build without the flag made the graph compile them ReleaseFast.
    const projection_performance_module = b.createModule(.{
        .root_source_file = b.path("tests/product/projection_performance_test.zig"),
        .target = test_modules.product_control.resolved_target.?,
        .optimize = test_modules.product_control.optimize.?,
    });
    projection_performance_module.addImport("metawork_product_control", test_modules.product_control);
    projection_performance_module.addImport("metawork_bridge", test_modules.bridge);
    projection_performance_module.link_libc = bundle.link_libc;
    const projection_performance_tests = b.addTest(.{
        .root_module = projection_performance_module,
        .filters = &.{"Product projection legal maximum performance"},
    });
    // Compile the acceptance surface in the normal graph; measure it separately
    // so unrelated parallel suites cannot distort the latency samples.
    artifacts.tests.step.dependOn(&projection_performance_tests.step);
    b.step("test-projection-performance", "Measure legal maximum scoped Product presentation budgets").dependOn(&b.addRunArtifact(projection_performance_tests).step);
    const skill_import_measurement_module = b.createModule(.{
        .root_source_file = b.path("tests/product/skill_import_performance_test.zig"),
        .target = test_modules.product_control.resolved_target.?,
        .optimize = test_modules.product_control.optimize.?,
    });
    skill_import_measurement_module.addImport("metawork_product_control", test_modules.product_control);
    skill_import_measurement_module.addImport("product_skill_management", test_modules.product_skill_management);
    skill_import_measurement_module.addImport("config_file", existingImport(test_modules.product_skill_management, "config_file"));
    skill_import_measurement_module.addImport("product_skill_package", test_modules.product_skill_package);
    skill_import_measurement_module.link_libc = bundle.link_libc;
    const skill_import_measurement_tests = b.addTest(.{ .root_module = skill_import_measurement_module, .filters = &.{"Skill file lifecycle isolated measurements"} });
    artifacts.tests.step.dependOn(&skill_import_measurement_tests.step);
    b.step("test-skill-import-performance", "Measure Skill file lifecycle apart from presentation and Run execution").dependOn(&b.addRunArtifact(skill_import_measurement_tests).step);
    const attachments_step = b.step("test-attachments", "Run attachment resources, staging and Bridge admission tests");
    for ([_][]const u8{ "metawork_image_encode", "metawork_image_pixels" }) |name| {
        const family_tests = b.addRunArtifact(b.addTest(.{ .root_module = existingImport(test_modules.product_attachment, name) }));
        attachments_step.dependOn(&family_tests.step);
        artifacts.tests.step.dependOn(&family_tests.step);
    }
    if (app_target.os.tag == b.graph.host.result.os.tag and (app_target.os.tag == .windows or app_target.os.tag == .macos)) {
        const readback_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/image_jpeg_readback_test.zig"),
            .target = modules.app.resolved_target,
            .optimize = test_modules.app.optimize,
        });
        // The platform decoders link only through the SDK's desktop configuration.
        readback_module.addImport("desktop", artifacts.exe.root_module);
        readback_module.addImport("native_sdk", existingImport(modules.app, "native_sdk"));
        readback_module.addImport("metawork_image_encode", modules.metawork_image_encode);
        readback_module.addImport("metawork_image_pixels", existingImport(modules.metawork_image_encode, "metawork_image_pixels"));
        const readback = b.addRunArtifact(b.addTest(.{ .name = "metawork-image-jpeg-readback", .root_module = readback_module }));
        attachments_step.dependOn(&readback.step);
        artifacts.tests.step.dependOn(&readback.step);
        // The attachment decode adapter with the platform decoder behind it.
        const orientation_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/attachment_orientation_test.zig"),
            .target = modules.app.resolved_target,
            .optimize = test_modules.app.optimize,
        });
        orientation_module.addImport("desktop", artifacts.exe.root_module);
        orientation_module.addImport("native_sdk", existingImport(modules.app, "native_sdk"));
        orientation_module.addImport("metawork_app", modules.app);
        orientation_module.addImport("metawork_image_encode", modules.metawork_image_encode);
        orientation_module.addImport("metawork_image_pixels", existingImport(modules.metawork_image_encode, "metawork_image_pixels"));
        const orientation = b.addRunArtifact(b.addTest(.{ .name = "metawork-attachment-orientation", .root_module = orientation_module }));
        attachments_step.dependOn(&orientation.step);
        artifacts.tests.step.dependOn(&orientation.step);
    }
    for ([_]*std.Build.Module{ test_modules.product_attachment, test_modules.product_attachment_staging }) |module|
        attachments_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    for ([_]*std.Build.Module{ test_modules.bridge, test_modules.product_control_runtime }) |module|
        attachments_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module, .filters = &.{ "attachment", "Attachment", "unified add", "add debt" } })).step);
    attachments_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = test_modules.app,
        .filters = &.{"attachment image decode"},
    })).step);
    attachments_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.product_control_media_source })).step);
    const product_views_step = b.step("test-product-views", "Run scoped Product view and strict Bridge request tests");
    const control_view_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/product/control_view_test.zig"),
            .target = test_modules.product_control.resolved_target.?,
            .optimize = test_modules.product_control.optimize.?,
            .link_libc = bundle.link_libc,
            .imports = &.{.{ .name = "metawork_product_control", .module = test_modules.product_control }},
        }),
    });
    const run_control_view_tests = b.addRunArtifact(control_view_tests);
    product_views_step.dependOn(&run_control_view_tests.step);
    product_control_step.dependOn(&run_control_view_tests.step);
    artifacts.tests.step.dependOn(&run_control_view_tests.step);
    const file_preview_step = b.step("test-file-preview", "Run image container, preview lane and Product resource tests");
    file_preview_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.metawork_image_metadata })).step);
    file_preview_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.metawork_audio_format })).step);
    file_preview_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.bridge, .filters = &.{"file preview"} })).step);
    file_preview_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-file-preview", .root_module = test_modules.app, .filters = &.{"file preview"} })).step);
    file_preview_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.product_control_file_preview })).step);
    file_preview_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.product_control_file_target })).step);
    file_preview_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.product_control_media_source })).step);
    file_preview_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.product_control_runtime, .filters = &.{ "file preview", "File Preview", "both media tiers" } })).step);
    for ([_]*std.Build.Module{ test_modules.bridge, test_modules.product_task_view, test_modules.product_task_runtime, test_modules.product_control_runtime }) |module| {
        product_views_step.dependOn(&b.addRunArtifact(b.addTest(.{
            .root_module = module,
            .filters = &.{ "Product view", "Product Control snapshot serializer matches" },
        })).step);
    }
    const image_preparation_step = b.step("test-image-run-preparation", "Run image authorization, ownership and projection tests");
    for ([_]*std.Build.Module{ test_modules.models_coordinator, test_modules.product_task_runtime, test_modules.product_task_execution }) |module| {
        image_preparation_step.dependOn(&b.addRunArtifact(b.addTest(.{
            .root_module = module,
            .filters = &.{"image Run"},
        })).step);
    }
    b.step("test-models-coordinator", "Run Models coordinator catalog and media preparation tests")
        .dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.models_coordinator })).step);
    const model_metadata_step = b.step("test-model-metadata", "Run Models declarations, resolution and Host/Renderer contract tests");
    for ([_]*std.Build.Module{ test_modules.models_contract, test_modules.models_metask, test_modules.models_providers, test_modules.models_runtime }) |module| {
        model_metadata_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }
    model_metadata_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = test_modules.product_control_runtime,
        .filters = &.{ "complete model metadata", "snapshot serializer", "Automatic Workspace snapshot" },
    })).step);
    model_metadata_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = test_modules.bridge,
        .filters = &.{ "complete model metadata", "Dispatcher validates authority", "a provider create" },
    })).step);
    const task_model_step = b.step("test-task-model-selection", "Run Task model intent, selection and strict Bridge tests");
    task_model_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.product_task_persistence })).step);
    task_model_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = test_modules.product_task_runtime,
        .filters = &.{ "Task model", "pending model rebind" },
    })).step);
    task_model_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = test_modules.product_control_runtime,
        .filters = &.{ "Task model", "default replacement preserves", "same-source default model", "snapshot serializer" },
    })).step);
    task_model_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .root_module = test_modules.bridge,
        .filters = &.{ "Task model", "Dispatcher validates authority", "mutation response encoders" },
    })).step);
    const permission_review_tests = b.addTest(.{
        .name = "metawork-product-permission-review-focused",
        .root_module = test_modules.product_permission_review,
    });
    b.step("test-completion", "Run Completion codecs and typed failure regressions")
        .dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.agent_completion })).step);
    // The identity table's own tests, and its refusal to compile when
    // app.zon names any identity but the release one (here another id):
    // the installer, the signature and installed MetaWork all take it from
    // there.
    const identity_step = b.step("test-identity", "Run the artifact identity table tests and its compile-time refusals");
    const app_identity_module = existingImport(test_modules.app, "metawork_app_identity");
    const identity_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-app-identity", .root_module = app_identity_module }));
    identity_step.dependOn(&identity_tests.step);
    artifacts.tests.step.dependOn(&identity_tests.step);
    const other_manifest_options = b.addOptions();
    other_manifest_options.addOption([]const u8, "kind", "development");
    other_manifest_options.addOption([]const u8, "commit", "0" ** 40);
    const other_manifest = b.addWriteFiles().add("other-app.zon", ".{ .id = \"com.metask.metawork.other\", .version = \"0.0.0\" }\n");
    const other_manifest_identity = b.createModule(.{
        .root_source_file = b.path("src/app/identity.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    other_manifest_identity.addImport("app_manifest_zon", b.createModule(.{ .root_source_file = other_manifest }));
    other_manifest_identity.addOptions("metawork_artifact_options", other_manifest_options);
    const other_manifest_check = b.addObject(.{ .name = "identity-other-manifest", .root_module = other_manifest_identity });
    other_manifest_check.expect_errors = .{ .contains = "app.zon .id must be the release Bundle ID" };
    identity_step.dependOn(&other_manifest_check.step);
    artifacts.tests.step.dependOn(&other_manifest_check.step);
    const identity_migration_step = b.step("test-identity-migration", "Run the release identity migration and the history data root relocation tests");
    identity_migration_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-identity-migration", .root_module = test_modules.app, .filters = &.{ "identity migration", "moved data root", "relocation fails" } })).step);
    identity_migration_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-history-relocation", .root_module = test_modules.product_task_persistence, .filters = &.{"history relocation"} })).step);
    identity_migration_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-models-credential-accounts", .root_module = test_modules.models_providers, .filters = &.{"credential accounts"} })).step);
    identity_migration_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-mcp-credential-locators", .root_module = test_modules.product_mcp_configuration, .filters = &.{"credential locators are read"} })).step);
    b.step("test-app-paths", "Verify Application canonical path allocation, artifact isolation and the data directory registry")
        .dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_modules.app, .filters = &.{ "Application canonical paths test roots", "canonical user home", "product and automation data roots", "registered directory", "protected data directory", "folders in the data directory", "shared sessions", "late sharing", "volume:", "the shared directory follows", "a home AgentCore would use" } })).step);
    b.step("test-permission-review", "Run the independent permission reviewer tests")
        .dependOn(&b.addRunArtifact(permission_review_tests).step);
    // The evaluation entries build into the executable, so its modules carry
    // them in its mode; every test of them builds over the test modules
    // instead, in the tests' mode like the rest of the graph.
    const review_eval = createPermissionReviewModules(b, modules, bundle.link_libc);
    const review_eval_tested = createPermissionReviewModules(b, test_modules, bundle.link_libc);
    const completion_http_tests = b.addRunArtifact(b.addTest(.{ .root_module = review_eval_tested.backend }));
    b.step("test-completion-http-transport", "Run Completion HTTP registration and cancellation tests").dependOn(&completion_http_tests.step);
    artifacts.tests.step.dependOn(&completion_http_tests.step);
    const review_http_options = b.addOptions();
    review_http_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for review HTTP fixture"));
    review_http_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/permission_review_http.mjs"));
    const review_http_cases = b.createModule(.{ .root_source_file = b.path("tests/permission_review_http.zig"), .target = test_modules.agent.resolved_target, .optimize = test_modules.agent.optimize, .link_libc = bundle.link_libc });
    review_http_cases.addImport("metawork_agent", test_modules.agent);
    review_http_cases.addImport("permission_review", test_modules.product_permission_review);
    review_http_cases.addImport("completion_http_backend", review_eval_tested.backend);
    review_http_cases.addImport("metawork_http_transport", existingImport(test_modules.app, "metawork_http_transport"));
    review_http_cases.addImport("permission_review_network_trace", review_eval_tested.network_trace);
    review_http_cases.addImport("permission_review_evaluation", review_eval_tested.evaluation);
    review_http_cases.addOptions("review_http_fixture_options", review_http_options);
    const review_http_run = b.addRunArtifact(b.addTest(.{ .root_module = review_http_cases }));
    b.step("test-permission-review-http", "Verify real HTTP permission review cancellation and response isolation").dependOn(&review_http_run.step);
    artifacts.tests.step.dependOn(&review_http_run.step);
    modules.app.addImport("permission_review_evaluation", review_eval.evaluation);
    modules.app.addImport("permission_review_network_trace", review_eval.network_trace);
    const schema_probe = b.createModule(.{ .root_source_file = b.path("tests/permission_schema_probe.zig"), .target = modules.agent.resolved_target, .optimize = modules.agent.optimize, .link_libc = bundle.link_libc });
    schema_probe.addImport("metawork_agent", modules.agent);
    schema_probe.addImport("permission_review", modules.product_permission_review);
    modules.app.addImport("permission_schema_probe", schema_probe);
    b.step("test-permission-schema-probe", "Verify the Account-only format capability probe")
        .dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = schema_probe })).step);
    const review_eval_test_step = b.step("test-permission-review-evaluation", "Verify the live evaluation's safe observations and failure stop");
    review_eval_test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = review_eval_tested.evaluation })).step);
    const account_review_eval = b.option(bool, "permission-review-account-eval", "Build an opt-in Account-owned live permission evaluation instead of the desktop entry") orelse false;
    if (account_review_eval) {
        if (artifact != .development) @panic("Account evaluation requires the development credential owner; automation credentials remain isolated");
        artifacts.exe.root_module.root_source_file = b.path("tests/permission_review_account_main.zig");
    }
    // Opt-in #600 title evaluation on the existing development login: the
    // production title request and judgement, with a hidden window.
    const title_eval_module = b.createModule(.{
        .root_source_file = b.path("tests/title_eval.zig"),
        .target = modules.agent.resolved_target,
        .optimize = modules.agent.optimize,
        .link_libc = bundle.link_libc,
    });
    title_eval_module.addImport("metawork_agent", modules.agent);
    title_eval_module.addImport("metawork_product_task", modules.product_task);
    title_eval_module.addImport("product_task_policy", modules.product_task_policy);
    title_eval_module.addImport("product_task_state", modules.product_task_state);
    title_eval_module.addImport("product_task_execution_binding", modules.product_task_execution_binding);
    title_eval_module.addImport("metawork_product_models_contract", modules.models_contract);
    title_eval_module.addImport("product_agent_protocol_adapter", modules.product_agent_protocol_adapter);
    modules.app.addImport("title_evaluation", title_eval_module);
    b.step("test-title-eval", "Verify the opt-in title evaluation's production request, judgement and observations")
        .dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = title_eval_module })).step);
    const title_account_eval = b.option(bool, "title-account-eval", "Build the opt-in Account-owned live automatic-title evaluation instead of the desktop entry") orelse false;
    if (title_account_eval) {
        if (artifact != .development) @panic("Title evaluation requires the development credential owner");
        if (account_review_eval) @panic("Build one evaluation entry at a time");
        artifacts.exe.root_module.root_source_file = b.path("tests/title_account_main.zig");
        // Created hidden: the evaluation shows no window at all.
        const manifest = b.addWriteFiles().add("app.zon", withHiddenMainWindow(b, withoutUpdates(b, @embedFile("app.zon"))));
        existingImport(artifacts.exe.root_module, "runner").addImport("app_manifest_zon", b.createModule(.{ .root_source_file = manifest }));
        b.step("title-account-eval", "Install only the title evaluation executable")
            .dependOn(&b.addInstallArtifact(artifacts.exe, .{}).step);
    }
    // Opt-in memory evaluation on the existing development login: real Tasks
    // on catalog models, with memory and work folders made for each run, and
    // a hidden window.
    const memory_eval_module = b.createModule(.{
        .root_source_file = b.path("tests/memory_eval.zig"),
        .target = modules.agent.resolved_target,
        .optimize = modules.agent.optimize,
    });
    modules.app.addImport("memory_evaluation", memory_eval_module);
    modules.app.addImport("memory_evaluation_control", createMemoryEvaluationControl(b, modules.product_control, memory_eval_module));
    // Tested over the test modules, as addMcpInteropTests builds them too,
    // not over the executable's that the evaluation entry builds into.
    const memory_eval_tested = b.createModule(.{
        .root_source_file = b.path("tests/memory_eval.zig"),
        .target = test_modules.agent.resolved_target,
        .optimize = test_modules.agent.optimize,
    });
    const memory_eval_tests = b.addRunArtifact(b.addTest(.{ .root_module = memory_eval_tested }));
    const memory_eval_control_tests = b.addRunArtifact(b.addTest(.{ .root_module = createMemoryEvaluationControl(b, test_modules.product_control, memory_eval_tested) }));
    const memory_eval_step = b.step("test-memory-eval", "Verify the opt-in memory evaluation's plan, limits, judgement and lines");
    memory_eval_step.dependOn(&memory_eval_tests.step);
    memory_eval_step.dependOn(&memory_eval_control_tests.step);
    artifacts.tests.step.dependOn(&memory_eval_tests.step);
    artifacts.tests.step.dependOn(&memory_eval_control_tests.step);
    const memory_account_eval = b.option(bool, "memory-account-eval", "Build the opt-in Account-owned live memory evaluation instead of the desktop entry") orelse false;
    if (memory_account_eval) {
        if (artifact != .development) @panic("Memory evaluation requires the development credential owner");
        if (account_review_eval or title_account_eval) @panic("Build one evaluation entry at a time");
        artifacts.exe.root_module.root_source_file = b.path("tests/memory_account_main.zig");
        // Created hidden: the evaluation shows no window at all.
        const manifest = b.addWriteFiles().add("app.zon", withHiddenMainWindow(b, withoutUpdates(b, @embedFile("app.zon"))));
        existingImport(artifacts.exe.root_module, "runner").addImport("app_manifest_zon", b.createModule(.{ .root_source_file = manifest }));
        b.step("memory-account-eval", "Install only the memory evaluation executable")
            .dependOn(&b.addInstallArtifact(artifacts.exe, .{}).step);
    }
    // The live evaluator keeps the executable's mode; its fail-fast regression
    // is a test, so it builds the same entry over the test modules.
    const review_eval_entry = b.addExecutable(.{ .name = "permission-review-eval", .root_module = createPermissionReviewEvaluationEntry(b, modules, review_eval, bundle.link_libc) });
    const review_eval_failure_check = b.addSystemCommand(&.{ b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for evaluation regression"), b.pathFromRoot("tests/permission_review_eval_failfast.mjs") });
    const failfast_eval = b.addExecutable(.{ .name = "permission-review-eval-test", .root_module = createPermissionReviewEvaluationEntry(b, test_modules, review_eval_tested, bundle.link_libc) });
    review_eval_failure_check.addArtifactArg(failfast_eval);
    review_eval_test_step.dependOn(&review_eval_failure_check.step);
    artifacts.tests.step.dependOn(&review_eval_failure_check.step);
    b.step("check-permission-review-eval", "Compile the opt-in live-model permission evaluation")
        .dependOn(&review_eval_entry.step);
    b.step("eval-permission-review", "Run opt-in live-model permission evaluation (requires explicit test credentials)")
        .dependOn(&b.addRunArtifact(review_eval_entry).step);
    const task_permission_step = b.step("test-task-permission", "Run Task permission state, history and approval tests");
    for ([_]*std.Build.Module{
        test_modules.product_task_attachment,
        test_modules.product_task_approval_job,
        test_modules.product_task_state,
        test_modules.product_task_persistence,
        test_modules.product_task_runtime,
    }) |module| {
        const tests = b.addTest(.{ .root_module = module });
        task_permission_step.dependOn(&b.addRunArtifact(tests).step);
    }
    const account_test_step = b.step(
        "test-account",
        "Run Account owner and Application coordinator tests",
    );
    const account_focused_modules = [_]struct {
        name: []const u8,
        root_module: *std.Build.Module,
    }{
        .{ .name = "metawork-account-contract-focused", .root_module = test_modules.account_contract },
        .{ .name = "metawork-account-summary-focused", .root_module = test_modules.account_summary },
        .{ .name = "metawork-account-avatar-focused", .root_module = test_modules.account_avatar },
        .{ .name = "metawork-account-oauth-focused", .root_module = test_modules.account_oauth },
        .{ .name = "metawork-metask-client-focused", .root_module = test_modules.metask_client },
        .{ .name = "metawork-account-credential-store-focused", .root_module = test_modules.account_credential_store },
        .{ .name = "metawork-account-loopback-focused", .root_module = test_modules.account_loopback },
        .{ .name = "metawork-account-login-attempt-focused", .root_module = test_modules.account_login_attempt },
        .{ .name = "metawork-account-credentials-runtime-focused", .root_module = test_modules.account_credentials_runtime },
        .{ .name = "metawork-account-network-attempt-focused", .root_module = test_modules.account_network_attempt },
        .{ .name = "metawork-account-state-focused", .root_module = test_modules.account_state },
        .{ .name = "metawork-account-runtime-focused", .root_module = test_modules.account_runtime },
        .{ .name = "metawork-account-focused", .root_module = test_modules.account },
        .{ .name = "metawork-metask-http-transport-focused", .root_module = test_modules.metask_http_transport },
    };
    for (account_focused_modules) |spec| {
        const tests = b.addTest(.{
            .name = spec.name,
            .root_module = spec.root_module,
        });
        account_test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    const account_coordinator_tests = b.addTest(.{
        .name = "metawork-account-coordinator-focused",
        .root_module = test_modules.account_coordinator,
    });
    account_test_step.dependOn(&b.addRunArtifact(account_coordinator_tests).step);
    const account_bridge_tests = b.addTest(.{
        .name = "metawork-account-bridge-focused",
        .root_module = test_modules.bridge,
        .filters = &.{
            "Account command response encoding",
            "Dispatcher validates authority",
        },
    });
    account_test_step.dependOn(&b.addRunArtifact(account_bridge_tests).step);
    // The composition root releases Account only after Product Control,
    // which reads it, has closed.
    account_test_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "metawork-app-account-lifetime",
        .root_module = test_modules.app,
        .filters = &.{"quitting closes Product Control before releasing the Account"},
    })).step);
    const app_history_tests = b.addTest(.{ .name = "metawork-app-history", .root_module = test_modules.app, .filters = &.{"SQLite history"} });
    const app_inbox_tests = b.addTest(.{ .name = "metawork-app-inbox", .root_module = test_modules.app, .filters = &.{"inbox"} });
    const inbox_host_step = b.step("test-inbox-host", "Run MetaTeam inbox coordinator, HTTP and Bridge tests");
    inbox_host_step.dependOn(&b.addRunArtifact(app_inbox_tests).step);
    inbox_host_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-inbox-bridge", .root_module = test_modules.bridge, .filters = &.{"Dispatcher validates authority"} })).step);
    const knowledge_host_step = b.step("test-knowledge-host", "Run knowledge space coordinator, settings, HTTP and Bridge tests");
    knowledge_host_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-knowledge", .root_module = test_modules.app, .filters = &.{"knowledge"} })).step);
    knowledge_host_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-knowledge-bridge", .root_module = test_modules.bridge, .filters = &.{"knowledge"} })).step);
    b.step("test-app-history", "Verify Application SQLite history lifecycle").dependOn(&b.addRunArtifact(app_history_tests).step);
    b.step("test-storage-cleanup", "Verify what the start and a Task's deletion remove from the data directory, and what they keep")
        .dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-app-storage-cleanup", .root_module = test_modules.app, .filters = &.{"storage cleanup"} })).step);
    const storage_tests = b.addTest(.{
        .name = "metawork-storage",
        .root_module = test_modules.metawork_storage_sqlite,
    });
    const storage_crash_fixture_module = b.createModule(.{
        .root_source_file = b.path("tests/support/storage_crash_fixture.zig"),
        .target = test_modules.metawork_storage_sqlite.resolved_target,
        .optimize = test_modules.metawork_storage_sqlite.optimize,
    });
    storage_crash_fixture_module.addImport("metawork_storage_sqlite", test_modules.metawork_storage_sqlite);
    storage_crash_fixture_module.addImport("metawork_storage_sql", test_modules.metawork_storage_sql);
    storage_crash_fixture_module.link_libc = bundle.link_libc;
    const storage_crash_fixture = b.addExecutable(.{
        .name = "metawork-storage-crash-fixture",
        .root_module = storage_crash_fixture_module,
    });
    const install_storage_crash_fixture = b.addInstallArtifact(
        storage_crash_fixture,
        .{},
    );
    const storage_tests_run = b.addRunArtifact(storage_tests);
    storage_tests_run.step.dependOn(&install_storage_crash_fixture.step);
    const storage_crash_fixture_name = if (test_modules.metawork_storage_sqlite.resolved_target.?.result.os.tag == .windows) "metawork-storage-crash-fixture.exe" else "metawork-storage-crash-fixture";
    storage_tests_run.setEnvironmentVariable(
        "METAWORK_STORAGE_CRASH_FIXTURE",
        b.getInstallPath(.bin, storage_crash_fixture_name),
    );
    artifacts.tests.step.dependOn(&storage_tests_run.step);
    b.step(
        "test-storage",
        "Run the backend-independent Storage contract and SQLite backend tests",
    ).dependOn(&storage_tests_run.step);
    // Fault capture installs process-wide handlers, so a test binary that
    // installed them would take the test runner's own faults, and a test that
    // crashes cannot report a result. The capability is verified the only way
    // it can be: a child that faults on purpose, with the parent reading the
    // record through the real decoder. A missing fixture must fail the run,
    // never skip it.
    const fault_capture_fixture_module = b.createModule(.{
        .root_source_file = b.path("tests/support/fault_capture_fixture.zig"),
        .target = test_modules.app_fault.resolved_target,
        .optimize = test_modules.app_fault.optimize,
        .link_libc = bundle.link_libc,
    });
    fault_capture_fixture_module.addImport("native_sdk", existingImport(test_modules.app, "native_sdk"));
    fault_capture_fixture_module.addImport("metawork_app", test_modules.app);
    fault_capture_fixture_module.addImport("app_fault", test_modules.app_fault);
    const fault_capture_fixture = b.addExecutable(.{
        .name = "metawork-fault-capture-fixture",
        .root_module = fault_capture_fixture_module,
    });
    const install_fault_capture_fixture = b.addInstallArtifact(fault_capture_fixture, .{});
    const fault_capture_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/fault_capture_test.zig"),
        .target = test_modules.app_fault.resolved_target,
        .optimize = test_modules.app_fault.optimize,
        .link_libc = bundle.link_libc,
    });
    fault_capture_module.addImport("app_fault", test_modules.app_fault);
    fault_capture_module.addImport("fault_capture_fixture", fault_capture_fixture_module);
    const fault_capture_tests_run = b.addRunArtifact(b.addTest(.{
        .name = "metawork-fault-capture",
        .root_module = fault_capture_module,
    }));
    fault_capture_tests_run.step.dependOn(&install_fault_capture_fixture.step);
    fault_capture_tests_run.setEnvironmentVariable("METAWORK_FAULT_CAPTURE_FIXTURE", b.getInstallPath(
        .bin,
        if (test_modules.app_fault.resolved_target.?.result.os.tag == .windows)
            "metawork-fault-capture-fixture.exe"
        else
            "metawork-fault-capture-fixture",
    ));
    const fault_unit_tests_run = b.addRunArtifact(b.addTest(.{
        .name = "metawork-fault",
        .root_module = test_modules.app_fault,
    }));
    artifacts.tests.step.dependOn(&fault_unit_tests_run.step);
    artifacts.tests.step.dependOn(&fault_capture_tests_run.step);
    const fault_capture_step = b.step(
        "test-fault-capture",
        "Run the fault record, breadcrumb ring and child-process capture tests",
    );
    fault_capture_step.dependOn(&fault_unit_tests_run.step);
    fault_capture_step.dependOn(&fault_capture_tests_run.step);
    // The process seam needs a second process, so it is verified the only way
    // it can be: a fixture that runs the real execution-half entry over real
    // inherited pipes, with the parent doing the real handshake. A missing
    // fixture must fail the run, never skip it.
    const execution_link_fixture_module = b.createModule(.{
        .root_source_file = b.path("tests/support/execution_link_fixture.zig"),
        .target = test_modules.app_execution_mode.resolved_target,
        .optimize = test_modules.app_execution_mode.optimize,
        .link_libc = bundle.link_libc,
    });
    execution_link_fixture_module.addImport("app_execution_host", test_modules.app_execution_host);
    execution_link_fixture_module.addImport("app_execution_mode", test_modules.app_execution_mode);
    execution_link_fixture_module.addImport("app_execution_server", test_modules.app_execution_server);
    execution_link_fixture_module.addImport("metawork_agent_link", test_modules.agent_link);
    execution_link_fixture_module.addImport("app_logging", logging);
    execution_link_fixture_module.addImport("metawork_http_transport", existingImport(test_modules.app, "metawork_http_transport"));
    execution_link_fixture_module.addImport("app_fault", test_modules.app_fault);
    // The fake Core the fixture serves a Runtime over, the same instance the
    // in-process tests use.
    execution_link_fixture_module.addImport("lifecycle_fixture", lifecycle_fixture);
    // A process held in a shortage without one: refused allocations and
    // thread starts, on either side of the link.
    const starvation = b.createModule(.{
        .root_source_file = b.path("tests/support/starvation.zig"),
        .target = test_modules.app_execution_mode.resolved_target,
        .optimize = test_modules.app_execution_mode.optimize,
    });
    execution_link_fixture_module.addImport("starvation", starvation);
    execution_link_fixture_module.addImport("hang_report", createHangReport(b, execution_link_fixture_module));
    const execution_link_fixture = b.addExecutable(.{
        .name = "metawork-execution-link-fixture",
        .root_module = execution_link_fixture_module,
    });
    artifacts.tests.step.dependOn(addImageGenerationTests(b, test_modules, bundle.link_libc, execution_link_fixture.getEmittedBin()));
    artifacts.tests.step.dependOn(addMcpInteropTests(b, test_modules, bundle.link_libc, execution_link_fixture.getEmittedBin()));
    const install_execution_link_fixture = b.addInstallArtifact(execution_link_fixture, .{});
    shared_restore_options.addOptionPath("execution_path", execution_link_fixture.getEmittedBin());
    const execution_link_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/execution_link_test.zig"),
        .target = test_modules.app_execution_host.resolved_target,
        .optimize = test_modules.app_execution_host.optimize,
        .link_libc = bundle.link_libc,
    });
    execution_link_module.addImport("app_execution_host", test_modules.app_execution_host);
    execution_link_module.addImport("app_process_spawn", test_modules.app_process_spawn);
    execution_link_module.addImport("app_execution_mode", test_modules.app_execution_mode);
    execution_link_module.addImport("app_execution_client", test_modules.app_execution_client);
    execution_link_module.addImport("metawork_commit_headroom", existingImport(test_modules.app_execution_client, "metawork_commit_headroom"));
    execution_link_module.addImport("metawork_agent_link", test_modules.agent_link);
    execution_link_module.addImport("lifecycle_fixture", lifecycle_fixture);
    execution_link_module.addImport("metawork_product_office_component", existingImport(test_modules.app, "metawork_product_office_component"));
    const knowledge_search = b.createModule(.{
        .root_source_file = b.path("src/app/knowledge_search.zig"),
        .target = test_modules.app_execution_host.resolved_target,
        .optimize = test_modules.app_execution_host.optimize,
    });
    for ([_][]const u8{ "metawork_agent", "metawork_product_control_ports", "metawork_product_knowledge" }) |name| {
        knowledge_search.addImport(name, existingImport(test_modules.app, name));
        execution_link_module.addImport(name, existingImport(test_modules.app, name));
    }
    execution_link_module.addImport("app_knowledge_search", knowledge_search);
    execution_link_module.addImport("starvation", starvation);
    execution_link_module.addImport("app_logging", logging);
    execution_link_module.addImport("metawork_log_contract", existingImport(logging, "metawork_log_contract"));
    execution_link_module.addImport("app_fault", test_modules.app_fault);
    const execution_link_tests_run = b.addRunArtifact(b.addTest(.{
        .name = "metawork-execution-link",
        .root_module = execution_link_module,
    }));
    execution_link_tests_run.step.dependOn(&install_execution_link_fixture.step);
    execution_link_tests_run.setEnvironmentVariable("METAWORK_EXECUTION_LINK_FIXTURE", b.getInstallPath(
        .bin,
        if (test_modules.app_execution_mode.resolved_target.?.result.os.tag == .windows)
            "metawork-execution-link-fixture.exe"
        else
            "metawork-execution-link-fixture",
    ));
    execution_link_tests_run.setEnvironmentVariable("METAWORK_LOG_SCAN", b.pathFromRoot("tests/fixtures/scan_runtime_logs.mjs"));
    execution_link_tests_run.setEnvironmentVariable("METAWORK_EXEC_LINK_VERSION", "fixture-0");
    execution_link_tests_run.setEnvironmentVariable("METAWORK_EXEC_LINK_DIGEST", "1");
    artifacts.tests.step.dependOn(&execution_link_tests_run.step);
    // A process of its own: this test counts the process's open handles,
    // which threads left by other execution-link tests would disturb.
    const execution_host_start_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/execution_host_start_test.zig"),
        .target = test_modules.app_execution_host.resolved_target,
        .optimize = test_modules.app_execution_host.optimize,
        .link_libc = bundle.link_libc,
    });
    execution_host_start_module.addImport("app_execution_host", test_modules.app_execution_host);
    execution_host_start_module.addImport("metawork_agent_link", test_modules.agent_link);
    const execution_host_start_tests_run = b.addRunArtifact(b.addTest(.{
        .name = "metawork-execution-host-start",
        .root_module = execution_host_start_module,
    }));
    execution_host_start_tests_run.step.dependOn(&install_execution_link_fixture.step);
    execution_host_start_tests_run.setEnvironmentVariable("METAWORK_EXECUTION_LINK_FIXTURE", b.getInstallPath(
        .bin,
        if (test_modules.app_execution_mode.resolved_target.?.result.os.tag == .windows)
            "metawork-execution-link-fixture.exe"
        else
            "metawork-execution-link-fixture",
    ));
    execution_host_start_tests_run.setEnvironmentVariable("METAWORK_EXEC_LINK_VERSION", "fixture-0");
    execution_host_start_tests_run.setEnvironmentVariable("METAWORK_EXEC_LINK_DIGEST", "1");
    artifacts.tests.step.dependOn(&execution_host_start_tests_run.step);
    test_modules.app_execution_server.link_libc = bundle.link_libc;
    const execution_server_tests_run = b.addRunArtifact(b.addTest(.{
        .name = "metawork-app-execution-server",
        .root_module = test_modules.app_execution_server,
    }));
    artifacts.tests.step.dependOn(&execution_server_tests_run.step);
    test_modules.app_execution_client.link_libc = bundle.link_libc;
    const execution_client_tests_run = b.addRunArtifact(b.addTest(.{
        .name = "metawork-app-execution-client",
        .root_module = test_modules.app_execution_client,
    }));
    artifacts.tests.step.dependOn(&execution_client_tests_run.step);
    const execution_link_step = b.step(
        "test-execution-link",
        "Run the execution process fork, identity exchange and stop tests",
    );
    execution_link_step.dependOn(&execution_link_tests_run.step);
    execution_link_step.dependOn(&execution_host_start_tests_run.step);
    execution_link_step.dependOn(&execution_server_tests_run.step);
    execution_link_step.dependOn(&execution_client_tests_run.step);
    // Isolated, opt-in Stage A probes. Not part of the app or the default test graph.
    const sqlite_a_module = b.createModule(.{
        .root_source_file = b.path("tests/probes/sqlite_history_a_memory.zig"),
        .target = test_modules.metawork_storage_sqlite.resolved_target,
        .optimize = test_modules.metawork_storage_sqlite.optimize,
        .link_libc = true,
    });
    sqlite_a_module.addImport("product_task_persistence", test_modules.product_task_persistence);
    sqlite_a_module.addImport("product_task_runtime", test_modules.product_task_runtime);
    sqlite_a_module.addImport("product_task_state", test_modules.product_task_state);
    sqlite_a_module.addImport("metawork_storage_sqlite", test_modules.metawork_storage_sqlite);
    sqlite_a_module.addImport("metawork_storage_sql", test_modules.metawork_storage_sql);
    const sqlite_a_memory = b.addTest(.{ .name = "sqlite-history-a-memory", .root_module = sqlite_a_module, .filters = &.{"stage A"} });
    const sqlite_a_sql_module = b.createModule(.{
        .root_source_file = b.path("tests/probes/sqlite_history_a_backend.zig"),
        .target = test_modules.metawork_storage_sqlite.resolved_target,
        .optimize = test_modules.metawork_storage_sqlite.optimize,
        .link_libc = true,
    });
    sqlite_a_sql_module.addImport("metawork_storage_sqlite", test_modules.metawork_storage_sqlite);
    sqlite_a_sql_module.addImport("metawork_storage_sql", test_modules.metawork_storage_sql);
    const sqlite_a_backend = b.addTest(.{ .name = "sqlite-history-a-backend", .root_module = sqlite_a_sql_module, .filters = &.{"stage A"} });
    const sqlite_a_step = b.step("build-sqlite-history-a-probes", "Build isolated SQLite stage A memory and existing-backend measurements");
    sqlite_a_step.dependOn(&b.addInstallArtifact(sqlite_a_memory, .{}).step);
    sqlite_a_step.dependOn(&b.addInstallArtifact(sqlite_a_backend, .{}).step);
    const sqlite_a_primitives_module = b.createModule(.{
        .root_source_file = b.path("tests/probes/sqlite_history_a_primitives.zig"),
        .target = test_modules.metawork_storage_sqlite.resolved_target,
        .optimize = test_modules.metawork_storage_sqlite.optimize,
        .link_libc = true,
    });
    sqlite_a_primitives_module.addImport("metawork_storage_sqlite", test_modules.metawork_storage_sqlite);
    sqlite_a_primitives_module.addIncludePath(b.dependency("sqlite", .{}).path("."));
    sqlite_a_primitives_module.addCSourceFile(.{ .file = b.path("tests/probes/sqlite_history_a_primitives.c"), .flags = &.{"-std=c11"} });
    const sqlite_a_primitives = b.addTest(.{ .name = "sqlite-history-a-primitives", .root_module = sqlite_a_primitives_module, .filters = &.{"stage A"} });
    sqlite_a_step.dependOn(&b.addInstallArtifact(sqlite_a_primitives, .{}).step);
    for ([_]bool{ false, true }) |engine| {
        const sqlite_a_size_options = b.addOptions();
        sqlite_a_size_options.addOption(bool, "engine", engine);
        const sqlite_a_size_module = b.createModule(.{
            .root_source_file = b.path("tests/probes/sqlite_history_a_size.zig"),
            .target = test_modules.metawork_storage_sqlite.resolved_target,
            .optimize = test_modules.metawork_storage_sqlite.optimize,
            .link_libc = true,
        });
        sqlite_a_size_module.addOptions("stage_a_size_options", sqlite_a_size_options);
        if (engine) sqlite_a_size_module.addImport("metawork_storage_sqlite", test_modules.metawork_storage_sqlite);
        const sqlite_a_size = b.addExecutable(.{ .name = if (engine) "sqlite-history-a-size-engine" else "sqlite-history-a-size-base", .root_module = sqlite_a_size_module });
        sqlite_a_step.dependOn(&b.addInstallArtifact(sqlite_a_size, .{}).step);
    }
    const history_schema_fixture_module = b.createModule(.{
        .root_source_file = b.path("tests/support/history_schema.zig"),
        .target = test_modules.metawork_storage_sqlite.resolved_target,
        .optimize = test_modules.metawork_storage_sqlite.optimize,
    });
    history_schema_fixture_module.addImport("metawork_storage_sql", test_modules.metawork_storage_sql);
    history_schema_fixture_module.addImport("product_task_persistence", test_modules.product_task_persistence);
    history_schema_fixture_module.addImport("product_control_history_schema", test_modules.product_control_history_schema);
    // An edit after an upgrade starts from a store an older build wrote.
    edit_after_restore_cases.addImport("history_schema_fixture", history_schema_fixture_module);
    edit_after_restore_cases.addImport("metawork_storage_sqlite", test_modules.metawork_storage_sqlite);
    const history_schema_tests_module = b.createModule(.{
        .root_source_file = b.path("tests/product/history_schema_test.zig"),
        .target = test_modules.metawork_storage_sqlite.resolved_target,
        .optimize = test_modules.metawork_storage_sqlite.optimize,
    });
    history_schema_tests_module.addImport("product_control_history_schema", test_modules.product_control_history_schema);
    history_schema_tests_module.addImport("metawork_storage_sql", test_modules.metawork_storage_sql);
    history_schema_tests_module.addImport("metawork_storage_sqlite", test_modules.metawork_storage_sqlite);
    history_schema_tests_module.addImport("history_schema_fixture", history_schema_fixture_module);
    const history_schema_tests = b.addTest(.{
        .name = "metawork-product-history-schema",
        .root_module = history_schema_tests_module,
    });
    const history_schema_tests_run = b.addRunArtifact(history_schema_tests);
    artifacts.tests.step.dependOn(&history_schema_tests_run.step);
    b.step("test-product-history-schema", "Run Product history schema and real Storage persistence tests").dependOn(&history_schema_tests_run.step);
    const app_settings_module = b.createModule(.{
        .root_source_file = b.path("src/app/settings.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    for ([_][]const u8{ "metawork_fs_contract", "metawork_log_contract", "config_file" }) |name|
        app_settings_module.addImport(name, existingImport(test_modules.app, name));
    const stored_formats_module = b.createModule(.{
        .root_source_file = b.path("tests/product/stored_formats_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    stored_formats_module.addImport("app_settings", app_settings_module);
    const web_site_registry_module = b.createModule(.{
        .root_source_file = b.path("src/app/web_site_registry.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    for ([_][]const u8{ "metawork_fs_contract", "metawork_log_contract", "config_file" }) |name|
        web_site_registry_module.addImport(name, existingImport(test_modules.app, name));
    stored_formats_module.addImport("app_web_site_registry", web_site_registry_module);
    stored_formats_module.addImport("metawork_product_memory", existingImport(test_modules.app, "metawork_product_memory"));
    stored_formats_module.addImport("product_models_providers", test_modules.models_providers);
    stored_formats_module.addImport("product_models_runtime", test_modules.models_runtime);
    stored_formats_module.addImport("product_mcp_configuration", test_modules.product_mcp_configuration);
    stored_formats_module.addImport("product_schedule_persistence", test_modules.product_schedule_persistence);
    stored_formats_module.addImport("product_skill_enablement", test_modules.product_skill_enablement);
    stored_formats_module.addImport("product_skill_management", test_modules.product_skill_management);
    stored_formats_module.addImport("product_workspace_configuration", test_modules.product_workspace_configuration);
    stored_formats_module.addImport("metawork_product_drafts", test_modules.product_drafts);
    const stored_formats_run = b.addRunArtifact(b.addTest(.{ .name = "metawork-stored-formats", .root_module = stored_formats_module }));
    artifacts.tests.step.dependOn(&stored_formats_run.step);
    b.step("test-stored-formats", "Read, save and reopen a sample of every configuration and draft format a release wrote").dependOn(&stored_formats_run.step);
    const config_recovery_module = b.createModule(.{
        .root_source_file = b.path("tests/product/config_recovery_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    for ([_][]const u8{ "config_file", "metawork_fs_contract", "metawork_fs_engine" }) |name|
        config_recovery_module.addImport(name, existingImport(test_modules.app, name));
    config_recovery_module.addImport("product_mcp_configuration", test_modules.product_mcp_configuration);
    config_recovery_module.addImport("product_models_registry", test_modules.models_providers);
    config_recovery_module.addImport("product_schedule_persistence", test_modules.product_schedule_persistence);
    config_recovery_module.addImport("product_skill_enablement", test_modules.product_skill_enablement);
    config_recovery_module.addImport("product_skill_management", test_modules.product_skill_management);
    config_recovery_module.addImport("product_workspace_configuration", test_modules.product_workspace_configuration);
    const config_recovery_run = b.addRunArtifact(b.addTest(.{ .name = "metawork-config-recovery", .root_module = config_recovery_module }));
    artifacts.tests.step.dependOn(&config_recovery_run.step);
    const config_recovery_step = b.step("test-config-recovery", "Damage every configuration file, and open a data directory an earlier release left, without losing one");
    config_recovery_step.dependOn(&config_recovery_run.step);
    const config_files_module = b.createModule(.{
        .root_source_file = b.path("src/app/config_files.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    for ([_][]const u8{ "config_file", "metawork_fs_contract", "metawork_log_contract" }) |name|
        config_files_module.addImport(name, existingImport(test_modules.app, name));
    const config_upgrade_module = b.createModule(.{
        .root_source_file = b.path("tests/product/config_upgrade_test.zig"),
        .target = test_modules.app.resolved_target,
        .optimize = test_modules.app.optimize,
    });
    for (config_recovery_module.import_table.keys(), config_recovery_module.import_table.values()) |name, module| config_upgrade_module.addImport(name, module);
    config_upgrade_module.addImport("app_config_files", config_files_module);
    config_upgrade_module.addImport("metawork_product_memory", existingImport(test_modules.app, "metawork_product_memory"));
    const config_upgrade_run = b.addRunArtifact(b.addTest(.{ .name = "metawork-config-upgrade", .root_module = config_upgrade_module }));
    artifacts.tests.step.dependOn(&config_upgrade_run.step);
    config_recovery_step.dependOn(&config_upgrade_run.step);
    const single_instance_step = b.step(
        "test-single-instance",
        "Run Application single-instance, data-root lease and real second-launch tests",
    );
    single_instance_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "metawork-app-single-instance",
        .root_module = test_modules.app,
        .filters = &.{ "single-instance", "instance lease", "main-loop wake" },
    })).step);
    const app_instance = existingImport(test_modules.app, "metawork_app_instance");
    const app_instance_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-app-instance", .root_module = app_instance }));
    single_instance_step.dependOn(&app_instance_tests.step);
    artifacts.tests.step.dependOn(&app_instance_tests.step);
    // A later launch is a real second process: the SDK's ownership is
    // process-wide, and a process claims only once. The test process is the
    // primary; each launch is the fixture. A missing fixture fails the run.
    const instance_launch_fixture_module = b.createModule(.{
        .root_source_file = b.path("tests/support/instance_launch_fixture.zig"),
        .target = app_instance.resolved_target,
        .optimize = app_instance.optimize,
    });
    instance_launch_fixture_module.addImport("metawork_app_instance", app_instance);
    const instance_launch_fixture = b.addExecutable(.{
        .name = "metawork-instance-launch-fixture",
        .root_module = instance_launch_fixture_module,
    });
    const install_instance_launch_fixture = b.addInstallArtifact(instance_launch_fixture, .{});
    const instance_launch_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/instance_launch_test.zig"),
        .target = app_instance.resolved_target,
        .optimize = app_instance.optimize,
    });
    instance_launch_module.addImport("metawork_app_instance", app_instance);
    instance_launch_module.addImport("instance_launch_fixture", instance_launch_fixture_module);
    const instance_launch_tests = b.addRunArtifact(b.addTest(.{
        .name = "metawork-instance-launch",
        .root_module = instance_launch_module,
    }));
    instance_launch_tests.step.dependOn(&install_instance_launch_fixture.step);
    instance_launch_tests.setEnvironmentVariable("METAWORK_INSTANCE_LAUNCH_FIXTURE", b.getInstallPath(
        .bin,
        if (app_instance.resolved_target.?.result.os.tag == .windows)
            "metawork-instance-launch-fixture.exe"
        else
            "metawork-instance-launch-fixture",
    ));
    single_instance_step.dependOn(&instance_launch_tests.step);
    artifacts.tests.step.dependOn(&instance_launch_tests.step);
    if (app_target.os.tag == .windows)
        agentcore_bundle.useBundledUbsan(b, &.{ modules.agent_session, test_modules.agent_session });
}

fn addRendererWireGenerator(b: *std.Build) void {
    const encoding = b.createModule(.{ .root_source_file = b.path("src/product/control/view_encoding.zig"), .target = b.graph.host });
    const snapshot = b.createModule(.{ .root_source_file = b.path("src/bridge/snapshot_contract.zig"), .target = b.graph.host });
    snapshot.addImport("product_view_encoding", encoding);
    const task_view = b.createModule(.{ .root_source_file = b.path("src/product/task/view_contract.zig"), .target = b.graph.host });
    task_view.addImport("product_view_encoding", encoding);

    const module = b.createModule(.{ .root_source_file = b.path("build_support/renderer_wire_generator.zig"), .target = b.graph.host });
    module.addImport("snapshot_contract", snapshot);
    module.addImport("task_view_contract", task_view);
    const metawork_http_contract = b.createModule(.{ .root_source_file = b.path("src/foundation/http/contract.zig"), .target = b.graph.host });
    const metawork_log_contract = b.createModule(.{ .root_source_file = b.path("src/foundation/log/contract.zig"), .target = b.graph.host });
    metawork_log_contract.addImport("metawork_http_contract", metawork_http_contract);
    module.addImport("metawork_log_contract", metawork_log_contract);
    const renderer_errors = b.createModule(.{ .root_source_file = b.path("src/bridge/renderer_errors.zig"), .target = b.graph.host });
    renderer_errors.addImport("metawork_log_contract", metawork_log_contract);
    module.addImport("renderer_errors", renderer_errors);
    const inbox = b.createModule(.{ .root_source_file = b.path("src/product/inbox.zig"), .target = b.graph.host });
    inbox.addImport("metawork_log_contract", metawork_log_contract);
    inbox.addImport("metawork_http_contract", metawork_http_contract);
    inbox.addImport("metawork_http_sse", b.createModule(.{ .root_source_file = b.path("src/foundation/http/sse.zig"), .target = b.graph.host }));
    module.addImport("product_inbox", inbox);
    const generator = b.addExecutable(.{ .name = "metawork-renderer-wire-generator", .root_module = module });
    b.step("generate-renderer-wire", "Generate Renderer structures from actual Host wire types").dependOn(&b.addRunArtifact(generator).step);
}

fn agentCoreTargetId(target: std.Target) []const u8 {
    return switch (target.os.tag) {
        .macos => switch (target.cpu.arch) {
            .aarch64 => "aarch64-macos",
            .x86_64 => "x86_64-macos",
            else => @panic("unsupported macOS AgentCore architecture"),
        },
        .windows => blk: {
            if (target.abi != .msvc) @panic("Windows MetaWork requires the MSVC ABI");
            break :blk switch (target.cpu.arch) {
                .aarch64 => "aarch64-windows-msvc",
                .x86_64 => "x86_64-windows-msvc",
                else => @panic("unsupported Windows AgentCore architecture"),
            };
        },
        else => @panic("unsupported AgentCore operating system"),
    };
}

fn addLifecycleTests(
    b: *std.Build,
    modules: WiredModules,
    fixture: *std.Build.Module,
    link_libc: bool,
    default_step: *std.Build.Step,
) void {
    const test_filter = b.option([]const u8, "tfilter", "Lifecycle test name filter");
    const step = b.step("test-lifecycle", "Run invariant-grouped lifecycle tests");
    const agent_step = b.step(
        "test-agent-lifecycle",
        "Run the Agent Runtime and MCP lifecycle root",
    );
    const roots = [_][]const u8{
        "tests/agent/lifecycle_test.zig",
        "tests/agent/multimodal_test.zig",
        "tests/agent/event_pump_test.zig",
        "tests/product/control_lifecycle_test.zig",
        "tests/integration/lifecycle/lifecycle_test.zig",
        "tests/integration/lifecycle/metask_credential_test.zig",
    };
    // Every way Product writes a review audit, shared with the Renderer's
    // contract test so both ends accept what Product writes.
    const review_audit_fixture = b.addOptions();
    review_audit_fixture.addOption([]const u8, "permission_review_audits", @embedFile("frontend/src/contracts/__fixtures__/permission-review-audits.fixture"));
    for (roots) |root| {
        const cases = b.createModule(.{
            .root_source_file = b.path(root),
            .target = modules.app.resolved_target,
            .optimize = modules.app.optimize,
            .link_libc = link_libc,
        });
        cases.addImport("lifecycle_fixture", fixture);
        // Control's memory cases open the store over the engine Application
        // composes.
        cases.addImport("metawork_fs_engine", existingImport(modules.app, "metawork_fs_engine"));
        cases.addImport("metawork_log_contract", existingImport(modules.agent_contract, "metawork_log_contract"));
        cases.addOptions("review_audit_fixture", review_audit_fixture);
        const artifact = b.addTest(.{
            .root_module = cases,
            .filters = if (test_filter) |filter| &.{filter} else &.{},
        });
        const run = b.addRunArtifact(artifact);
        step.dependOn(&run.step);
        default_step.dependOn(&run.step);
        if (std.mem.eql(u8, root, "tests/agent/lifecycle_test.zig") or
            std.mem.eql(u8, root, "tests/agent/multimodal_test.zig"))
            agent_step.dependOn(&run.step);
    }

    const source_tests = b.addTest(.{
        .root_module = modules.product_control_runtime,
        .filters = if (test_filter) |filter|
            &.{filter}
        else
            &.{"terminal publication"},
    });
    step.dependOn(&b.addRunArtifact(source_tests).step);
}

const WiredModules = struct {
    product_feedback: *std.Build.Module,
    product_drafts: *std.Build.Module,
    product_inbox: *std.Build.Module,
    product_knowledge: *std.Build.Module,
    metawork_storage_sqlite: *std.Build.Module,
    metawork_storage_sql: *std.Build.Module,
    product_control_history_schema: *std.Build.Module,
    metawork_oauth_mechanics: *std.Build.Module,
    metawork_oauth_loopback: *std.Build.Module,
    models_contract: *std.Build.Module,
    product_agent_protocol_adapter: *std.Build.Module,
    account: *std.Build.Module,
    account_runtime: *std.Build.Module,
    models_metask: *std.Build.Module,
    account_credentials_runtime: *std.Build.Module,
    models_providers: *std.Build.Module,
    models_ports: *std.Build.Module,
    models_runtime: *std.Build.Module,
    models: *std.Build.Module,
    account_contract: *std.Build.Module,
    account_summary: *std.Build.Module,
    account_avatar: *std.Build.Module,
    account_credential_store: *std.Build.Module,
    account_loopback: *std.Build.Module,
    metawork_oauth_loopback_transport: *std.Build.Module,
    account_login_attempt: *std.Build.Module,
    account_network_attempt: *std.Build.Module,
    account_oauth: *std.Build.Module,
    account_ports: *std.Build.Module,
    account_state: *std.Build.Module,
    metask_transport: *std.Build.Module,
    metask_client: *std.Build.Module,
    app: *std.Build.Module,
    app_fault: *std.Build.Module,
    mcp_platform: *std.Build.Module,
    mcp_oauth: *std.Build.Module,
    agent: *std.Build.Module,
    agent_model_binding: *std.Build.Module,
    agent_completion: *std.Build.Module,
    agent_http_transport: *std.Build.Module,
    metawork_image_metadata: *std.Build.Module,
    metawork_audio_format: *std.Build.Module,
    metawork_image_encode: *std.Build.Module,
    product_permission_review: *std.Build.Module,
    product_permission_decision: *std.Build.Module,
    agent_session: *std.Build.Module,
    agent_contract: *std.Build.Module,
    agent_link: *std.Build.Module,
    app_execution_host: *std.Build.Module,
    app_process_spawn: *std.Build.Module,
    app_credential_failure: *std.Build.Module,
    app_execution_mode: *std.Build.Module,
    app_execution_server: *std.Build.Module,
    app_execution_client: *std.Build.Module,
    app_execution_supervision: *std.Build.Module,
    agent_present_files: *std.Build.Module,
    agent_catalog: *std.Build.Module,
    agent_checkpoint: *std.Build.Module,
    agent_provider_probe: *std.Build.Module,
    agent_mcp_connector: *std.Build.Module,
    agent_mcp_tool_observation: *std.Build.Module,
    agent_mcp_catalog: *std.Build.Module,
    agent_mcp_http_protocol: *std.Build.Module,
    agent_mcp_envelope: *std.Build.Module,
    agent_mcp_http: *std.Build.Module,
    agent_mcp_runtime: *std.Build.Module,
    agent_mcp_stdio: *std.Build.Module,
    agent_checkpoint_restore: *std.Build.Module,
    automation_enabled: *std.Build.Module,
    bridge: *std.Build.Module,
    event_pump: *std.Build.Module,
    sdk: *std.Build.Module,
    product_control: *std.Build.Module,
    product_control_account_projection: *std.Build.Module,
    product_attachment: *std.Build.Module,
    product_control_execution_state: *std.Build.Module,
    product_control_runtime: *std.Build.Module,
    product_control_executor: *std.Build.Module,
    product_control_file_preview: *std.Build.Module,
    product_control_file_target: *std.Build.Module,
    product_control_media_source: *std.Build.Module,
    product_attachment_staging: *std.Build.Module,
    product_control_file_change_io: *std.Build.Module,
    product_workspace_automatic_root: *std.Build.Module,
    product_workspace_configuration: *std.Build.Module,
    product_workspace: *std.Build.Module,
    product_workspace_runtime: *std.Build.Module,
    image_output: *std.Build.Module,
    media_job_output: *std.Build.Module,
    output_file: *std.Build.Module,
    account_coordinator: *std.Build.Module,
    metask_http_transport: *std.Build.Module,
    models_coordinator: *std.Build.Module,
    product_workspace_view: *std.Build.Module,
    product_schedule: *std.Build.Module,
    product_schedule_state: *std.Build.Module,
    product_schedule_persistence: *std.Build.Module,
    product_schedule_view: *std.Build.Module,
    product_schedule_runtime: *std.Build.Module,
    product_skill_package: *std.Build.Module,
    product_skill_management: *std.Build.Module,
    product_skill_enablement: *std.Build.Module,
    product_skill_sources: *std.Build.Module,
    product_skill_state: *std.Build.Module,
    product_skill_policy: *std.Build.Module,
    product_skill_runtime: *std.Build.Module,
    product_skill_view: *std.Build.Module,
    product_mcp: *std.Build.Module,
    product_mcp_configuration: *std.Build.Module,
    product_mcp_state: *std.Build.Module,
    product_mcp_policy: *std.Build.Module,
    product_mcp_view: *std.Build.Module,
    product_mcp_ports: *std.Build.Module,
    product_mcp_refresh_job: *std.Build.Module,
    product_mcp_runtime: *std.Build.Module,
    product_skill: *std.Build.Module,
    product_skill_catalog: *std.Build.Module,
    product_task: *std.Build.Module,
    product_task_persistence: *std.Build.Module,
    product_task_checkpoint_store: *std.Build.Module,
    product_task_file_change_store: *std.Build.Module,
    product_task_checkpoint_record: *std.Build.Module,
    product_task_shared_session: *std.Build.Module,
    product_task_sharing: *std.Build.Module,
    product_task_worker_lease: *std.Build.Module,
    product_task_execution_binding: *std.Build.Module,
    product_task_agent_session: *std.Build.Module,
    product_task_attachment: *std.Build.Module,
    product_task_runtime: *std.Build.Module,
    product_task_deletion: *std.Build.Module,
    product_task_recovery: *std.Build.Module,
    product_task_recovery_job: *std.Build.Module,
    product_task_approval_job: *std.Build.Module,
    product_task_state: *std.Build.Module,
    product_task_policy: *std.Build.Module,
    product_task_terminal: *std.Build.Module,
    product_task_execution: *std.Build.Module,
    product_task_view: *std.Build.Module,
    product_instructions: *std.Build.Module,
};

/// Tells where a test hangs before the test timeout kills it.
fn createHangReport(b: *std.Build, user: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("tests/support/hang_report.zig"),
        .target = user.resolved_target,
        .optimize = user.optimize,
    });
}

fn createLifecycleFixture(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) *std.Build.Module {
    const fixture = b.createModule(.{
        .root_source_file = b.path("tests/support/lifecycle_fixture.zig"),
        .target = modules.app.resolved_target,
        .optimize = modules.app.optimize,
        .link_libc = link_libc,
    });
    const workspace = b.addWriteFiles();
    _ = workspace.add("workspace/.fixture", "");
    const options = b.addOptions();
    options.addOption([]const u8, "repository_root", b.pathFromRoot("."));
    options.addOptionPath("workspace_root", workspace.getDirectory().path(b, "workspace"));
    fixture.addOptions("lifecycle_fixture_options", options);
    fixture.addImport("metawork_agent", modules.agent);
    fixture.addImport("metawork_product_control", modules.product_control);
    fixture.addImport("metawork_product_skill", modules.product_skill);
    fixture.addImport("metawork_product_task", modules.product_task);
    fixture.addImport("metawork_product_workspace", modules.product_workspace);
    fixture.addImport("metawork_account_contract", modules.account_contract);
    fixture.addImport("metawork_account", modules.account);
    fixture.addImport("account_coordinator", modules.account_coordinator);
    fixture.addImport("models_coordinator", modules.models_coordinator);
    fixture.addImport("metask_transport", modules.metask_transport);
    fixture.addImport("metawork_product_models_contract", modules.models_contract);
    fixture.addImport("product_models_ports", modules.models_ports);
    fixture.addImport("config_file", existingImport(modules.models_ports, "config_file"));
    fixture.addImport("event_pump", modules.event_pump);
    fixture.addImport("metask_agentcore", modules.sdk);
    fixture.addImport("product_control_executor", modules.product_control_executor);
    return fixture;
}

fn addMcpConnectorTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-mcp-connector",
        "Run Agent-private MCP connector adapter tests",
    );
    modules.agent_mcp_connector.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-agent-mcp-connector",
        .root_module = modules.agent_mcp_connector,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addMcpStdioTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-mcp-stdio",
        "Run Agent-private MCP stdio backend tests",
    );
    modules.agent_mcp_stdio.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-agent-mcp-stdio",
        .root_module = modules.agent_mcp_stdio,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addMcpHttpTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-mcp-http",
        "Run Agent-private MCP authorized HTTP backend tests",
    );
    modules.agent_mcp_http.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-agent-mcp-http",
        .root_module = modules.agent_mcp_http,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addMcpRuntimeTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step("test-mcp-runtime", "Run Agent-private MCP Runtime owner tests");
    modules.agent_mcp_runtime.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-agent-mcp-runtime",
        .root_module = modules.agent_mcp_runtime,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addMcpCatalogTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step("test-mcp-catalog", "Run Agent-private MCP catalog tests");
    modules.agent_mcp_catalog.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-agent-mcp-catalog",
        .root_module = modules.agent_mcp_catalog,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addMcpConfigurationTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-mcp-configuration",
        "Run Product MCP registry and preparation tests",
    );
    modules.product_mcp_configuration.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-product-mcp-configuration",
        .root_module = modules.product_mcp_configuration,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addProductMcpStateTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-product-mcp-state",
        "Run Product MCP state and freshness tests",
    );
    modules.product_mcp_state.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-product-mcp-state",
        .root_module = modules.product_mcp_state,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addProductMcpPolicyTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-product-mcp-policy",
        "Run Product MCP policy and state-transition tests",
    );
    modules.product_mcp_policy.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-product-mcp-policy",
        .root_module = modules.product_mcp_policy,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addProductMcpViewTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-product-mcp-view",
        "Run Product MCP snapshot derivation tests",
    );
    modules.product_mcp_view.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-product-mcp-view",
        .root_module = modules.product_mcp_view,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addProductMcpRefreshJobTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-product-mcp-refresh-job",
        "Run Product MCP refresh worker ownership tests",
    );
    modules.product_mcp_refresh_job.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-product-mcp-refresh-job",
        .root_module = modules.product_mcp_refresh_job,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addProductMcpRuntimeTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-product-mcp-runtime",
        "Run Product MCP aggregate lifecycle tests",
    );
    modules.product_mcp_runtime.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-product-mcp-runtime",
        .root_module = modules.product_mcp_runtime,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addProductControlMcpTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-product-control-mcp",
        "Run Product Control MCP binding and safe projection tests",
    );
    modules.product_control_runtime.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-product-control-mcp",
        .root_module = modules.product_control_runtime,
        .filters = &.{ "MCP", "Product Control snapshot serializer" },
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addMcpPlatformTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-mcp-platform",
        "Run App-owned MCP credential and transport composition tests",
    );
    modules.mcp_platform.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-mcp-platform",
        .root_module = modules.mcp_platform,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addMcpOauthTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-mcp-oauth",
        "Run App-owned MCP OAuth protocol and boundary tests",
    );
    modules.mcp_oauth.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-mcp-oauth",
        .root_module = modules.mcp_oauth,
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addMcpAppTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
) void {
    const step = b.step(
        "test-mcp-app",
        "Compile App MCP startup composition and run its focused tests",
    );
    modules.app.link_libc = link_libc;
    const tests = b.addTest(.{
        .name = "metawork-mcp-app",
        .root_module = modules.app,
        .filters = &.{"MCP"},
    });
    step.dependOn(&b.addRunArtifact(tests).step);
}

fn addImageGenerationTests(b: *std.Build, modules: WiredModules, link_libc: bool, execution_fixture: std.Build.LazyPath) *std.Build.Step {
    const fixture_options = b.addOptions();
    fixture_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for image fixture"));
    fixture_options.addOption([]const u8, "fixture_path", b.pathFromRoot("tests/fixtures/image_generation.mjs"));
    fixture_options.addOption([]const u8, "office_fixture_dir", b.pathFromRoot("tests/fixtures/office/read"));
    fixture_options.addOption([]const u8, "png_path", b.pathFromRoot("src/agent/testdata/generated.png"));
    fixture_options.addOption([]const u8, "not_sent", @embedFile("frontend/src/contracts/__fixtures__/image-not-sent.fixture"));
    fixture_options.addOptionPath("execution_fixture", execution_fixture);
    fixture_options.addOption([]const u8, "mp4_path", b.pathFromRoot("tests/fixtures/generated-video.mp4"));
    fixture_options.addOption([]const u8, "mp3_path", b.pathFromRoot("tests/fixtures/generated-audio.mp3"));
    fixture_options.addOption([]const u8, "xlsx_path", b.pathFromRoot("tests/fixtures/office/checked-summary.xlsx"));
    fixture_options.addOption([]const u8, "xlsx_report_path", b.pathFromRoot("tests/fixtures/office/checked-summary-report.json"));
    const backend = b.createModule(.{ .root_source_file = b.path("src/app/completion_http_transport.zig"), .target = modules.agent.resolved_target, .optimize = modules.agent.optimize });
    backend.addImport("metawork_agent", modules.agent);
    backend.addImport("metawork_http_transport", existingImport(modules.app, "metawork_http_transport"));
    const cases = b.createModule(.{ .root_source_file = b.path("tests/agent/image_generation_test.zig"), .target = modules.agent.resolved_target, .optimize = modules.agent.optimize, .link_libc = link_libc });
    cases.addImport("metawork_agent", modules.agent);
    cases.addImport("metawork_agent_contract", modules.agent_contract);
    cases.addImport("metawork_log_contract", existingImport(modules.agent_contract, "metawork_log_contract"));
    cases.addImport("image_http_backend", backend);
    cases.addImport("office_reader", existingImport(modules.app, "office_reader"));
    cases.addImport("app_execution_client", modules.app_execution_client);
    cases.addImport("metawork_http_transport", existingImport(modules.app, "metawork_http_transport"));
    cases.addImport("image_output", modules.image_output);
    cases.addImport("media_job_output", modules.media_job_output);
    cases.addImport("metawork_product_control_ports", existingImport(modules.app, "metawork_product_control_ports"));
    cases.addImport("app_output_file", modules.output_file);
    cases.addImport("product_control_file_preview", modules.product_control_file_preview);
    cases.addImport("account_coordinator", modules.account_coordinator);
    cases.addImport("models_coordinator", modules.models_coordinator);
    cases.addImport("metawork_account", modules.account);
    cases.addImport("product_models_metask", modules.models_metask);
    cases.addImport("metask_transport", modules.metask_transport);
    cases.addImport("lifecycle_fixture", createLifecycleFixture(b, modules, link_libc));
    cases.addOptions("image_fixture_options", fixture_options);
    const tests = b.addTest(.{ .name = "metawork-generate-image", .root_module = cases });
    const run = b.addRunArtifact(tests);
    b.step("test-generate-image", "Run canonical Core image tool and real HTTP lifecycle tests").dependOn(&run.step);
    const read_step = b.step("test-read-office", "Verify native Office extraction and paginated attachment reads");
    const reader_tests = b.addRunArtifact(b.addTest(.{
        .name = "metawork-office-reader",
        .root_module = existingImport(modules.app, "office_reader"),
    }));
    reader_tests.setEnvironmentVariable("METAWORK_READ_OFFICE_FIXTURES", b.pathFromRoot("tests/fixtures/office/read"));
    read_step.dependOn(&reader_tests.step);
    run.step.dependOn(&reader_tests.step);
    read_step.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "metawork-read-office",
        .root_module = cases,
        .filters = &.{"ReadOffice"},
    })).step);
    const vision_tests = b.step("test-view-image", "Exercise the vision tool with the canonical Core and loopback providers");
    vision_tests.dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "metawork-view-image",
        .root_module = cases,
        .filters = &.{"ViewImage"},
    })).step);
    b.step("test-generate-video", "Run the canonical Core video tool fixture tests").dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "metawork-generate-video",
        .root_module = cases,
        .filters = &.{"GenerateVideo"},
    })).step);
    b.step("test-generate-audio", "Run the canonical Core audio tool fixture tests").dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "metawork-generate-audio",
        .root_module = cases,
        .filters = &.{"GenerateAudio"},
    })).step);
    b.step("test-generate-image-product", "Run canonical Product image lifecycle tests against local fixtures").dependOn(&b.addRunArtifact(b.addTest(.{
        .name = "metawork-generate-image-product",
        .root_module = cases,
        .filters = &.{"canonical Product"},
    })).step);
    return &run.step;
}

fn addMcpInteropTests(
    b: *std.Build,
    modules: WiredModules,
    link_libc: bool,
    execution_fixture: std.Build.LazyPath,
) *std.Build.Step {
    const node_path = b.findProgram(&.{"node"}, &.{}) catch
        @panic("Node.js is required for deterministic MCP interoperability tests");
    const fixture_options = b.addOptions();
    fixture_options.addOption([]const u8, "node_path", node_path);
    // The execution half the application forks, over the canonical Core.
    fixture_options.addOptionPath("execution_fixture", execution_fixture);
    fixture_options.addOption(bool, "npx_release_probe", b.option(bool, "mcp-npx-release-probe", "Also download and activate the pinned public MCP reference server in an isolated npx cache") orelse false);
    fixture_options.addOption(
        ?[]const u8,
        "windows_system_root",
        b.graph.environ_map.get("SystemRoot"),
    );
    fixture_options.addOption(
        []const u8,
        "fixture_path",
        b.pathFromRoot("tests/fixtures/mcp_server.mjs"),
    );
    const cases = b.createModule(.{
        .root_source_file = b.path("tests/agent/mcp_interop_test.zig"),
        .target = modules.app.resolved_target,
        .optimize = modules.app.optimize,
        .link_libc = link_libc,
    });
    // This independent test root links Application frameworks through the coordinator.
    if (cases.resolved_target.?.result.os.tag == .macos) {
        if (b.sysroot) |sysroot| cases.addFrameworkPath(.{
            .cwd_relative = b.pathJoin(&.{ sysroot, "System/Library/Frameworks" }),
        });
    }
    cases.addImport("metawork_http_transport", existingImport(modules.app, "metawork_http_transport"));
    cases.addImport("lifecycle_fixture", existingImport(modules.app, "lifecycle_fixture"));
    cases.addImport("metawork_agent", modules.agent);
    cases.addImport("metawork_account_contract", modules.account_contract);
    cases.addImport("metawork_product_models_contract", modules.models_contract);
    cases.addImport("metawork_mcp_platform", modules.mcp_platform);
    cases.addImport("metawork_product_control", modules.product_control);
    cases.addImport("metawork_product_mcp", modules.product_mcp);
    cases.addImport("metawork_product_task", modules.product_task);
    cases.addImport("metawork_product_skill", modules.product_skill);
    cases.addImport("product_models_ports", modules.models_ports);
    cases.addImport("app_execution_client", modules.app_execution_client);
    const hang_report = createHangReport(b, cases);
    cases.addImport("hang_report", hang_report);
    const hang_report_tests = b.addRunArtifact(b.addTest(.{ .name = "metawork-hang-report", .root_module = hang_report }));
    // The memory evaluation's hold on Product Control, driven over the
    // fixture model as the evaluation entry drives it over a real one.
    const memory_evaluation = b.createModule(.{ .root_source_file = b.path("tests/memory_eval.zig"), .target = modules.app.resolved_target, .optimize = modules.app.optimize });
    cases.addImport("memory_evaluation", memory_evaluation);
    cases.addImport("memory_evaluation_control", createMemoryEvaluationControl(b, modules.product_control, memory_evaluation));
    // Exercise the production coordinator against the canonical Runtime and
    // real fixture transports, sharing the Application's dependency identities.
    const mcp_coordinator = b.createModule(.{ .root_source_file = b.path("src/app/mcp_management_coordinator.zig"), .target = modules.app.resolved_target, .optimize = modules.app.optimize });
    for (modules.app.import_table.keys(), modules.app.import_table.values()) |name, dependency| mcp_coordinator.addImport(name, dependency);
    mcp_coordinator.addImport("lifecycle_fixture", existingImport(cases, "lifecycle_fixture"));
    cases.addImport("mcp_management_coordinator", mcp_coordinator);
    cases.addImport("native_sdk", existingImport(modules.app, "native_sdk"));
    // The memory cases open the store over the engine Application composes.
    cases.addImport("metawork_fs_engine", existingImport(modules.app, "metawork_fs_engine"));
    cases.addImport("metawork_product_knowledge", modules.product_knowledge);
    const knowledge_coordinator = b.createModule(.{ .root_source_file = b.path("src/app/knowledge_coordinator.zig"), .target = modules.app.resolved_target, .optimize = modules.app.optimize });
    for (modules.app.import_table.keys(), modules.app.import_table.values()) |name, dependency| knowledge_coordinator.addImport(name, dependency);
    cases.addImport("knowledge_coordinator", knowledge_coordinator);
    const auto_install_step = b.step("test-mcp-auto-install", "Run real Coordinator link installation and new Task calls");
    auto_install_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "metawork-mcp-auto-install", .root_module = cases, .filters = &.{"automatic installation"} })).step);
    auto_install_step.dependOn(&hang_report_tests.step);
    cases.addOptions("mcp_interop_options", fixture_options);
    const interop_filter = b.option([]const u8, "interop-filter", "MCP interop test name filter");
    const tests = b.addTest(.{
        .name = "metawork-mcp-interop",
        .root_module = cases,
        .filters = if (interop_filter) |filter| &.{filter} else &.{},
    });
    const run = b.addRunArtifact(tests);
    run.step.dependOn(&hang_report_tests.step);
    b.step(
        "test-mcp-interop",
        "Run deterministic real-server MCP interoperability tests",
    ).dependOn(&run.step);
    const npx_tests = b.addTest(.{ .name = "metawork-mcp-npx", .root_module = cases, .filters = &.{"canonical MCP uses bare npx"} });
    b.step("test-mcp-npx", "Verify real npx/shim MCP activation with an offline package and optional pinned release probe").dependOn(&b.addRunArtifact(npx_tests).step);
    return &run.step;
}

/// app.zon without its `.updates` block, found by the same opening and
/// closing lines scripts/update-config.mjs reads it by.
fn withoutUpdates(b: *std.Build, manifest: []const u8) []const u8 {
    const open = "\n    .updates = .{";
    const start = std.mem.indexOf(u8, manifest, open) orelse return manifest;
    if (std.mem.indexOfPos(u8, manifest, start + open.len, open) != null)
        @panic("app.zon declares .updates more than once");
    const close = std.mem.indexOfPos(u8, manifest, start + open.len, "\n    },") orelse
        @panic("app.zon .updates has no closing line");
    const line_end = std.mem.indexOfScalarPos(u8, manifest, close + 1, '\n') orelse manifest.len - 1;
    return b.fmt("{s}{s}", .{ manifest[0 .. start + 1], manifest[line_end + 1 ..] });
}

/// The memory evaluation's hold on Product Control, shared by the
/// evaluation entry and the cross-process test that drives it over a
/// fixture model.
fn createMemoryEvaluationControl(b: *std.Build, product_control: *std.Build.Module, evaluation: *std.Build.Module) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/app/memory_eval_control.zig"),
        .target = product_control.resolved_target,
        .optimize = product_control.optimize,
    });
    module.addImport("metawork_product_control", product_control);
    module.addImport("memory_evaluation", evaluation);
    return module;
}

/// The permission review evaluation's own modules over one set of wired
/// modules, in that set's target and mode.
const PermissionReviewModules = struct {
    backend: *std.Build.Module,
    network_trace: *std.Build.Module,
    evaluation: *std.Build.Module,
};

fn createPermissionReviewModules(b: *std.Build, modules: WiredModules, link_libc: bool) PermissionReviewModules {
    const http_transport = existingImport(modules.app, "metawork_http_transport");
    const backend = b.createModule(.{ .root_source_file = b.path("src/app/completion_http_transport.zig"), .target = modules.agent.resolved_target, .optimize = modules.agent.optimize });
    backend.addImport("metawork_agent", modules.agent);
    backend.addImport("metawork_http_transport", http_transport);
    const network_trace = b.createModule(.{ .root_source_file = b.path("tests/permission_review_network_trace.zig"), .target = modules.agent.resolved_target, .optimize = modules.agent.optimize });
    network_trace.addImport("metawork_agent", modules.agent);
    network_trace.addImport("metawork_http_transport", http_transport);
    const evaluation = b.createModule(.{
        .root_source_file = b.path("tests/permission_review_eval.zig"),
        .target = modules.agent.resolved_target,
        .optimize = modules.agent.optimize,
        .link_libc = link_libc,
    });
    evaluation.addImport("metawork_agent", modules.agent);
    evaluation.addImport("permission_review", modules.product_permission_review);
    evaluation.addImport("permission_review_network_trace", network_trace);
    return .{ .backend = backend, .network_trace = network_trace, .evaluation = evaluation };
}

/// The standalone live permission evaluator's entry over one set of modules.
fn createPermissionReviewEvaluationEntry(b: *std.Build, modules: WiredModules, review: PermissionReviewModules, link_libc: bool) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("tests/permission_review_eval_main.zig"),
        .target = modules.agent.resolved_target,
        .optimize = modules.agent.optimize,
        .link_libc = link_libc,
        .imports = &.{
            .{ .name = "metawork_agent", .module = modules.agent },
            .{ .name = "completion_http_backend", .module = review.backend },
            .{ .name = "metawork_http_transport", .module = existingImport(modules.app, "metawork_http_transport") },
            .{ .name = "permission_review_evaluation", .module = review.evaluation },
            .{ .name = "permission_review_network_trace", .module = review.network_trace },
        },
    });
}

/// app.zon with the main window created hidden, for an evaluation entry
/// that must never show one.
fn withHiddenMainWindow(b: *std.Build, manifest: []const u8) []const u8 {
    const anchor = "\n            .close_policy = \"hide\",";
    const at = std.mem.indexOf(u8, manifest, anchor) orelse @panic("app.zon main window lacks its close_policy line");
    if (std.mem.indexOfPos(u8, manifest, at + 1, anchor) != null) @panic("app.zon repeats the main window close_policy line");
    const end = at + anchor.len;
    return b.fmt("{s}\n            .initially_hidden = true,{s}", .{ manifest[0..end], manifest[end..] });
}

/// 32 bytes in standard base64: the shape of an Ed25519 public key.
fn updateKeyShaped(key: []const u8) bool {
    if (key.len != 44 or key[43] != '=') return false;
    var decoded: [32]u8 = undefined;
    std.base64.standard.Decoder.decode(&decoded, key) catch return false;
    return true;
}

/// app.zon with `test_key` as the only key `.updates` trusts. The two lines
/// replaced are the ones scripts/update-config.mjs replaces for the packager.
fn withUpdateTestKey(b: *std.Build, manifest: []const u8, test_key: []const u8) []const u8 {
    var result = manifest;
    for ([_]struct { start: []const u8, line: []const u8 }{
        .{ .start = "\n        .public_key = \"", .line = b.fmt("\n        .public_key = \"{s}\",", .{test_key}) },
        .{ .start = "\n        .public_keys = .{", .line = "\n        .public_keys = .{}," },
    }) |field| {
        const start = std.mem.indexOf(u8, result, field.start) orelse @panic("app.zon .updates lacks a key line");
        if (std.mem.indexOfPos(u8, result, start + 1, field.start) != null) @panic("app.zon .updates repeats a key line");
        const end = std.mem.indexOfScalarPos(u8, result, start + 1, '\n') orelse @panic("app.zon ends inside .updates");
        result = b.fmt("{s}{s}{s}", .{ result[0..start], field.line, result[end..] });
    }
    return result;
}

fn wireAgentCore(
    b: *std.Build,
    root_module: *std.Build.Module,
    bundle: agentcore_bundle.Bundle,
    artifact: ArtifactOption,
    update_test_key: ?[]const u8,
    distribution: bool,
    commit: []const u8,
) WiredModules {
    var query = (root_module.resolved_target orelse @panic("Native SDK app target is unresolved")).query;
    if (bundle.deployment_target) |deployment_target|
        query.os_version_min = .{ .semver = deployment_target };
    const target = b.resolveTargetQuery(query);
    root_module.resolved_target = target;

    const runner = existingImport(root_module, "runner");
    // The SDK runner configures its updater from the manifest before
    // App.start. Only the release build keeps `.updates`; development,
    // automation and test builds must never reach the release feed, so their
    // runner reads app.zon without it.
    if (!distribution) {
        const manifest = b.addWriteFiles().add("app.zon", withoutUpdates(b, @embedFile("app.zon")));
        runner.addImport("app_manifest_zon", b.createModule(.{ .root_source_file = manifest }));
    } else if (update_test_key) |key| {
        const manifest = b.addWriteFiles().add("app.zon", withUpdateTestKey(b, @embedFile("app.zon"), key));
        runner.addImport("app_manifest_zon", b.createModule(.{ .root_source_file = manifest }));
    }
    const artifact_options = b.addOptions();
    artifact_options.addOption([]const u8, "kind", @tagName(artifact));
    artifact_options.addOption([]const u8, "commit", commit);
    artifact_options.addOption([]const u8, "update_test_key", update_test_key orelse "");
    const app_identity = b.createModule(.{
        .root_source_file = b.path("src/app/identity.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const app_instance = b.createModule(.{
        .root_source_file = b.path("src/app/instance.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    app_instance.addImport("native_sdk", existingImport(root_module, "native_sdk"));
    if (target.result.os.tag == .macos) {
        // instance_alert.zig shows its notice through CoreFoundation. The
        // module carries the SDK's framework path itself, so an artifact
        // that imports it without the app module, such as the instance tests
        // and their fixture, still finds the framework.
        if (b.sysroot) |sysroot| app_instance.addSystemFrameworkPath(.{
            .cwd_relative = b.pathJoin(&.{ sysroot, "System/Library/Frameworks" }),
        });
        app_instance.linkFramework("CoreFoundation", .{});
    }
    const metawork_storage_sql = b.createModule(.{
        .root_source_file = b.path("src/foundation/storage/sql.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const product_control_history_schema = b.createModule(.{
        .root_source_file = b.path("src/product/control/persistence/schema.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_control_history_schema.addImport("metawork_storage_sql", metawork_storage_sql);
    const metawork_storage_sqlite = b.createModule(.{
        .root_source_file = b.path("src/foundation/storage/sqlite.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    metawork_storage_sqlite.addImport("metawork_storage_sql", metawork_storage_sql);
    const sqlite = b.dependency("sqlite", .{});
    metawork_storage_sqlite.addIncludePath(sqlite.path("."));
    metawork_storage_sqlite.addCSourceFile(.{
        .file = sqlite.path("sqlite3.c"),
        // Keep the owner and its tests in their selected mode. Only optimize
        // the pinned third-party amalgamation and omit its C instrumentation.
        .flags = &.{
            "-O2",
            "-fno-sanitize=all",
            "-DSQLITE_THREADSAFE=2",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_DQS=0",
            "-DSQLITE_TRUSTED_SCHEMA=0",
            "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=2",
            "-DSQLITE_DEFAULT_MEMSTATUS=0",
        },
    });
    metawork_storage_sqlite.link_libc = true;
    app_identity.addImport(
        "app_manifest_zon",
        existingImport(runner, "app_manifest_zon"),
    );
    app_identity.addOptions("metawork_artifact_options", artifact_options);
    // The bundle's own package attaches the static archive to its
    // `metask_agentcore` module, which would put the archive on the link line
    // of every compilation that merely needs the declarations or the JSON
    // codec. Compose the same module here instead, from the same
    // checksum-pinned sources, and attach the archive to the one module that
    // reaches the ABI entry point. Declarations and codecs stay archive-free,
    // and there is still exactly one instance of each so a decoded event keeps
    // one type across the whole graph.
    const sdk_types = b.createModule(.{
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ bundle.bindings_source_root, "types.zig" }) },
        .target = target,
        .optimize = root_module.optimize,
    });
    const sdk_protocol = b.createModule(.{
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ bundle.bindings_source_root, "protocol.zig" }) },
        .target = target,
        .optimize = root_module.optimize,
    });
    const sdk = b.createModule(.{
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ bundle.bindings_source_root, "root.zig" }) },
        .target = target,
        .optimize = root_module.optimize,
    });
    sdk.addImport("metask_agentcore_types", sdk_types);
    sdk.addImport("metask_agentcore_protocol", sdk_protocol);
    sdk.link_libc = bundle.link_libc;
    const agent_protocol = b.createModule(.{
        .root_source_file = b.path("src/agent/protocol.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const agent_model_binding = b.createModule(.{
        .root_source_file = b.path("src/agent/model_binding.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_model_binding.addImport("agent_protocol", agent_protocol);
    const agent_http_transport = b.createModule(.{
        .root_source_file = b.path("src/agent/completion/transport.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const agent_completion = b.createModule(.{
        .root_source_file = b.path("src/agent/completion.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const metawork_image_pixels = b.createModule(.{
        .root_source_file = b.path("src/foundation/image/pixels.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const metawork_image_metadata = b.createModule(.{
        .root_source_file = b.path("src/foundation/image/metadata.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    metawork_image_metadata.addImport("metawork_image_pixels", metawork_image_pixels);
    const metawork_audio_format = b.createModule(.{
        .root_source_file = b.path("src/foundation/audio/format.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_completion.addImport("agent_protocol", agent_protocol);
    agent_completion.addImport("agent_model_binding", agent_model_binding);
    agent_completion.addImport("agent_http_transport", agent_http_transport);
    const product_permission_review = b.createModule(.{
        .root_source_file = b.path("src/product/permission/review.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_permission_review.addImport("agent_completion", agent_completion);
    const agent_output_receipt = b.createModule(.{
        .root_source_file = b.path("src/agent/output_receipt.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const agent_present_files = b.createModule(.{
        .root_source_file = b.path("src/agent/present_files.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_present_files.addImport("agent_output_receipt", agent_output_receipt);
    const event_sink = b.createModule(.{
        .root_source_file = b.path("src/agent/event_sink.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    event_sink.addImport("metask_agentcore", sdk);
    event_sink.addImport("agent_output_receipt", agent_output_receipt);
    const event_pump = b.createModule(.{
        .root_source_file = b.path("src/agent/event_pump.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    event_pump.addImport("metask_agentcore", sdk);
    event_pump.addImport("event_sink", event_sink);
    const agent_catalog = b.createModule(.{
        .root_source_file = b.path("src/agent/catalog.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_catalog.addImport("metask_agentcore", sdk);
    const agent_mcp_tool_observation = b.createModule(.{
        .root_source_file = b.path("src/agent/mcp/tool_observation.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const agent_mcp_connector = b.createModule(.{
        .root_source_file = b.path("src/agent/mcp/connector.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_mcp_connector.addImport("metask_agentcore", sdk);
    agent_mcp_connector.addImport("agent_mcp_tool_observation", agent_mcp_tool_observation);
    const agent_mcp_http_protocol = b.createModule(.{
        .root_source_file = b.path("src/agent/mcp/http_protocol.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const agent_mcp_envelope = b.createModule(.{
        .root_source_file = b.path("src/agent/mcp/envelope.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const agent_mcp_http = b.createModule(.{
        .root_source_file = b.path("src/agent/mcp/http.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_mcp_http.addImport("agent_mcp_connector", agent_mcp_connector);
    agent_mcp_http.addImport("agent_mcp_envelope", agent_mcp_envelope);
    agent_mcp_http.addImport("agent_mcp_http_protocol", agent_mcp_http_protocol);
    const agent_mcp_runtime = b.createModule(.{
        .root_source_file = b.path("src/agent/mcp/runtime.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_mcp_runtime.addImport("metask_agentcore", sdk);
    agent_mcp_runtime.addImport("agent_mcp_connector", agent_mcp_connector);
    const agent_mcp_catalog = b.createModule(.{
        .root_source_file = b.path("src/agent/mcp/catalog.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_mcp_catalog.addImport("metask_agentcore", sdk);
    agent_mcp_catalog.addImport("agent_mcp_runtime", agent_mcp_runtime);
    const agent_mcp_stdio = b.createModule(.{
        .root_source_file = b.path("src/agent/mcp/stdio.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_mcp_stdio.addImport("agent_mcp_connector", agent_mcp_connector);
    agent_mcp_stdio.addImport("agent_mcp_envelope", agent_mcp_envelope);
    const agent_checkpoint = b.createModule(.{
        .root_source_file = b.path("src/agent/checkpoint.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_checkpoint.addImport("metask_agentcore", sdk);
    const agent_checkpoint_restore = b.createModule(.{
        .root_source_file = b.path("src/agent/checkpoint_restore.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_checkpoint_restore.addImport("metask_agentcore", sdk);
    agent_checkpoint_restore.addImport("agent_checkpoint", agent_checkpoint);
    agent_checkpoint_restore.addImport("agent_model_binding", agent_model_binding);
    // Declarations, limits and codecs that the Product names, kept in a module
    // of their own so they carry no path to the ABI entry point and no
    // archive. `src/agent/contract.zig` states the rule it enforces.
    const agent_contract = b.createModule(.{
        .root_source_file = b.path("src/agent/contract.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_contract.addImport("metask_agentcore", sdk);
    agent_contract.addImport("agent_protocol", agent_protocol);
    agent_contract.addImport("agent_present_files", agent_present_files);
    agent_contract.addImport("agent_output_receipt", agent_output_receipt);
    agent_contract.addImport("agent_http_transport", agent_http_transport);
    agent_contract.addImport("metawork_image_metadata", metawork_image_metadata);
    agent_contract.addImport("metawork_audio_format", metawork_audio_format);
    agent_contract.addImport("agent_model_binding", agent_model_binding);
    agent_contract.addImport("agent_catalog", agent_catalog);
    agent_contract.addImport("agent_mcp_catalog", agent_mcp_catalog);
    agent_contract.addImport("agent_checkpoint", agent_checkpoint);
    const product_permission_decision = b.createModule(.{
        .root_source_file = b.path("src/product/permission/decision.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_permission_decision.addImport("metawork_agent_contract", agent_contract);
    agent_contract.addImport("agent_checkpoint_restore", agent_checkpoint_restore);
    agent_contract.addImport("agent_mcp_runtime", agent_mcp_runtime);
    agent_contract.addImport("event_pump", event_pump);
    agent_contract.addImport("agent_completion", agent_completion);
    agent_contract.addImport("agent_mcp_connector", agent_mcp_connector);
    agent_contract.addImport("agent_mcp_stdio", agent_mcp_stdio);
    agent_contract.addImport("agent_mcp_http", agent_mcp_http);
    // The execution link. It frames bytes and numbers the port's methods and
    // errors; it imports the contract module only, so a binary that links it
    // still links no AgentCore archive.
    const agent_link = b.createModule(.{
        .root_source_file = b.path("src/agent/link.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_link.addImport("agent_contract", agent_contract);
    agent_link.addImport("agent_checkpoint", agent_checkpoint);
    agent_link.addImport("agent_checkpoint_restore", agent_checkpoint_restore);
    // The two halves of the process seam. They live in their own modules so a
    // test fixture can stand in for the execution half without the Renderer
    // bundle the application executable carries.
    const app_execution_mode = b.createModule(.{
        .root_source_file = b.path("src/app/execution_mode.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    app_execution_mode.addImport("metawork_agent_link", agent_link);
    // The window's one spawn boundary. One instance, imported by every module
    // that starts a process: two instances would be two locks.
    const app_process_spawn = b.createModule(.{
        .root_source_file = b.path("src/app/process_spawn.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    // Reads why a Native SDK credential call failed. One instance, imported
    // by every Application binding that calls the credential store.
    const app_credential_failure = b.createModule(.{
        .root_source_file = b.path("src/app/credential_failure.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    // The machine's commit headroom, read by both halves of the execution
    // link: the execution half when it fails for want of memory, the UI half
    // when it loses that half and when it decides whether to start another.
    const metawork_commit_headroom = b.createModule(.{
        .root_source_file = b.path("src/foundation/commit_headroom.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const app_execution_supervision = b.createModule(.{
        .root_source_file = b.path("src/app/execution_supervision.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    app_execution_supervision.addImport("metawork_commit_headroom", metawork_commit_headroom);
    const app_execution_host = b.createModule(.{
        .root_source_file = b.path("src/app/execution_host.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    app_execution_host.addImport("metawork_agent_link", agent_link);
    app_execution_host.addImport("app_process_spawn", app_process_spawn);
    if (target.result.os.tag == .macos) {
        if (b.sysroot) |sysroot| app_execution_host.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "usr/include" }) });
        app_execution_host.addCSourceFile(.{ .file = b.path("src/app/execution_host_macos.c") });
    }
    // The execution half's server. Only a build that carries the development
    // switch imports it into the application; every other build's
    // `--execution-host` keeps answering the handshake and dropping frames.
    const app_execution_server = b.createModule(.{
        .root_source_file = b.path("src/app/execution_server.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    app_execution_server.addImport("metawork_agent_link", agent_link);
    app_execution_server.addImport("app_execution_mode", app_execution_mode);
    app_execution_server.addImport("agent_contract", agent_contract);
    app_execution_server.addImport("agent_checkpoint", agent_checkpoint);
    app_execution_server.addImport("agent_checkpoint_restore", agent_checkpoint_restore);
    app_execution_server.addImport("metawork_commit_headroom", metawork_commit_headroom);
    const session = b.createModule(.{
        .root_source_file = b.path("src/agent/session.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    session.addImport("agent_contract", agent_contract);
    const core_identity = b.addOptions();
    core_identity.addOption([]const u8, "manifest_sha256", &bundle.manifest_sha256);
    core_identity.addOption([]const u8, "version", bundle.version);
    core_identity.addOption(u16, "abi_revision", bundle.abi_revision);
    session.addOptions("agentcore_identity", core_identity);
    session.addImport("metask_agentcore", sdk);
    // The ABI entry point is reached from this module only, so the archive and
    // its link requirements belong here rather than on the shared bindings.
    session.addObjectFile(.{ .cwd_relative = bundle.static_library });
    session.link_libc = bundle.link_libc;
    for (bundle.system_libraries) |library|
        session.linkSystemLibrary(library, .{ .use_pkg_config = .no });
    for (bundle.system_frameworks) |framework|
        session.linkFramework(framework, .{});
    session.addImport("agent_present_files", agent_present_files);
    session.addImport("agent_output_receipt", agent_output_receipt);
    session.addImport("app_manifest_zon", existingImport(runner, "app_manifest_zon"));
    session.addImport("agent_protocol", agent_protocol);
    session.addImport("agent_model_binding", agent_model_binding);
    session.addImport("agent_http_transport", agent_http_transport);
    session.addImport("metawork_image_metadata", metawork_image_metadata);
    session.addImport("event_pump", event_pump);
    session.addImport("agent_catalog", agent_catalog);
    session.addImport("agent_mcp_runtime", agent_mcp_runtime);
    session.addImport("agent_mcp_catalog", agent_mcp_catalog);
    session.addImport("agent_checkpoint", agent_checkpoint);
    session.addImport("agent_checkpoint_restore", agent_checkpoint_restore);
    const agent = b.createModule(.{
        .root_source_file = b.path("src/agent.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent.addImport("agent_session", session);
    agent.addImport("agent_protocol", agent_protocol);
    agent.addImport("agent_model_binding", agent_model_binding);
    agent.addImport("agent_completion", agent_completion);
    agent.addImport("agent_mcp_connector", agent_mcp_connector);
    agent.addImport("agent_mcp_stdio", agent_mcp_stdio);
    agent.addImport("agent_mcp_http", agent_mcp_http);
    const agent_provider_probe = b.createModule(.{
        .root_source_file = b.path("src/agent/provider_probe.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    // Declared here because the contract module is composed before both of
    // these exist; nothing else about its wiring depends on the order.
    agent_contract.addImport("agent_provider_probe", agent_provider_probe);
    agent_contract.addImport("agentcore_identity", existingImport(session, "agentcore_identity"));
    agent_provider_probe.addImport("agent_completion", agent_completion);
    agent_provider_probe.addImport("agent_model_binding", agent_model_binding);
    agent.addImport("agent_provider_probe", agent_provider_probe);
    // The UI half's side of the execution link: the RuntimePort Product
    // drives, with AgentCore in its own process.
    const app_execution_client = b.createModule(.{
        .root_source_file = b.path("src/app/execution_client.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    app_execution_client.addImport("metawork_agent", agent);
    app_execution_client.addImport("agent_contract", agent_contract);
    app_execution_client.addImport("event_pump", event_pump);
    app_execution_client.addImport("agent_checkpoint", agent_checkpoint);
    app_execution_client.addImport("agent_checkpoint_restore", agent_checkpoint_restore);
    app_execution_client.addImport("metawork_agent_link", agent_link);
    app_execution_client.addImport("app_execution_host", app_execution_host);
    app_execution_client.addImport("app_execution_supervision", app_execution_supervision);
    app_execution_client.addImport("metawork_commit_headroom", metawork_commit_headroom);
    const office_component = b.createModule(.{
        .root_source_file = b.path("src/product/office_component.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const product_feedback = b.createModule(.{
        .root_source_file = b.path("src/product/feedback.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const product_inbox = b.createModule(.{
        .root_source_file = b.path("src/product/inbox.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const product_knowledge = b.createModule(.{
        .root_source_file = b.path("src/product/knowledge.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const models_contract = b.createModule(.{
        .root_source_file = b.path("src/product/models/contract.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const product_agent_protocol_adapter = b.createModule(.{
        .root_source_file = b.path("src/product/agent_protocol_adapter.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_agent_protocol_adapter.addImport("metawork_agent_contract", agent_contract);
    product_agent_protocol_adapter.addImport(
        "metawork_product_models_contract",
        models_contract,
    );
    const account_contract = b.createModule(.{
        .root_source_file = b.path("src/product/account/contract.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const account_state = b.createModule(.{
        .root_source_file = b.path("src/product/account/state.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_state.addImport("metawork_account_contract", account_contract);
    const metawork_oauth_mechanics = b.createModule(.{
        .root_source_file = b.path("src/foundation/oauth/mechanics.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const metawork_oauth_loopback = b.createModule(.{
        .root_source_file = b.path("src/foundation/oauth/loopback.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const account_oauth = b.createModule(.{
        .root_source_file = b.path("src/product/account/oauth.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_oauth.addImport("metawork_account_contract", account_contract);
    account_oauth.addImport("metawork_oauth_mechanics", metawork_oauth_mechanics);
    const account_loopback = b.createModule(.{
        .root_source_file = b.path("src/product/account/loopback.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_loopback.addImport("account_oauth", account_oauth);
    account_loopback.addImport("metawork_oauth_loopback", metawork_oauth_loopback);
    const metawork_oauth_loopback_transport = b.createModule(.{
        .root_source_file = b.path("src/foundation/oauth/loopback_transport.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const metawork_select_start = b.createModule(.{
        .root_source_file = b.path("src/foundation/select_start.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    // Threads whose stacks are reserved and committed as they grow: the
    // execution link's request and callback threads, and the window's
    // Session close threads.
    const metawork_thread = b.createModule(.{
        .root_source_file = b.path("src/foundation/thread.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    app_execution_server.addImport("metawork_thread", metawork_thread);
    app_execution_client.addImport("metawork_thread", metawork_thread);
    // A module of its own, not a relative import, because the fault-capture
    // child fixture has to link the same code the Application installs.
    const app_fault = b.createModule(.{
        .root_source_file = b.path("src/app/fault.zig"),
        .target = target,
        .optimize = root_module.optimize,
        .link_libc = bundle.link_libc,
    });
    const metawork_http_memory = b.createModule(.{
        .root_source_file = b.path("src/foundation/http/memory.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const metawork_http_contract = b.createModule(.{
        .root_source_file = b.path("src/foundation/http/contract.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    agent_http_transport.addImport("metawork_http_contract", metawork_http_contract);
    const metawork_log_contract = b.createModule(.{
        .root_source_file = b.path("src/foundation/log/contract.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    metawork_log_contract.addImport("metawork_http_contract", metawork_http_contract);
    agent_contract.addImport("metawork_log_contract", metawork_log_contract);
    // A shortage on the link is summed up in one record when it ends.
    agent_link.addImport("metawork_log_contract", metawork_log_contract);
    session.addImport("metawork_log_contract", metawork_log_contract);
    app_execution_client.addImport("metawork_log_contract", metawork_log_contract);
    app_execution_server.addImport("metawork_log_contract", metawork_log_contract);
    const metawork_log_engine = b.createModule(.{
        .root_source_file = b.path("src/foundation/log/engine.zig"),
        .target = target,
        .optimize = root_module.optimize,
        .link_libc = true,
    });
    metawork_log_engine.addImport("metawork_log_contract", metawork_log_contract);
    const app_logging = b.createModule(.{
        .root_source_file = b.path("src/app/logging.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    app_logging.addImport("metawork_log_engine", metawork_log_engine);
    app_logging.addImport("metawork_log_contract", metawork_log_contract);
    app_logging.addImport("metawork_app_identity", app_identity);
    app_logging.addImport("agentcore_identity", existingImport(session, "agentcore_identity"));
    app_execution_client.addImport("app_logging", app_logging);
    app_execution_server.addImport("app_logging", app_logging);
    const metawork_http_transport = b.createModule(.{
        .root_source_file = b.path("src/foundation/http/transport.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    metawork_http_transport.addImport("metawork_http_memory", metawork_http_memory);
    metawork_http_transport.addImport("metawork_http_contract", metawork_http_contract);
    metawork_http_transport.addImport("metawork_log_contract", metawork_log_contract);
    const metawork_http_sse = b.createModule(.{
        .root_source_file = b.path("src/foundation/http/sse.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    // MCP and Completion frame their event-stream responses with the shared
    // SSE codec.
    agent_mcp_http.addImport("metawork_http_sse", metawork_http_sse);
    agent_completion.addImport("metawork_http_sse", metawork_http_sse);
    account_oauth.addImport("metawork_http_contract", metawork_http_contract);
    product_inbox.addImport("metawork_log_contract", metawork_log_contract);
    product_inbox.addImport("metawork_http_contract", metawork_http_contract);
    // The inbox frames MetaTeam's long connection with the shared SSE codec.
    product_inbox.addImport("metawork_http_sse", metawork_http_sse);
    product_knowledge.addImport("metawork_log_contract", metawork_log_contract);
    metawork_oauth_loopback_transport.addImport("metawork_select_start", metawork_select_start);
    metawork_oauth_loopback_transport.addImport("metawork_oauth_loopback", metawork_oauth_loopback);
    const metask_transport = b.createModule(.{
        .root_source_file = b.path("src/product/metask_transport.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const account_summary = b.createModule(.{
        .root_source_file = b.path("src/product/account/summary.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_summary.addImport("metawork_account_contract", account_contract);
    const account_avatar = b.createModule(.{
        .root_source_file = b.path("src/product/account/avatar.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_avatar.addImport("metawork_account_contract", account_contract);
    account_avatar.addImport("metawork_image_metadata", metawork_image_metadata);
    const metask_client = b.createModule(.{
        .root_source_file = b.path("src/product/account/metask_client.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    models_contract.addImport("metask_transport", metask_transport);
    metask_transport.addImport("metawork_log_contract", metawork_log_contract);
    metask_client.addImport("metask_transport", metask_transport);
    metask_client.addImport("metawork_account_contract", account_contract);
    metask_client.addImport("account_state", account_state);
    metask_client.addImport("account_oauth", account_oauth);
    metask_client.addImport("metawork_oauth_mechanics", metawork_oauth_mechanics);
    metask_client.addImport("account_summary", account_summary);
    const account_login_attempt = b.createModule(.{
        .root_source_file = b.path("src/product/account/login_attempt.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_login_attempt.addImport("metawork_account_contract", account_contract);
    account_login_attempt.addImport("account_state", account_state);
    account_login_attempt.addImport("account_oauth", account_oauth);
    account_login_attempt.addImport("account_loopback", account_loopback);
    account_login_attempt.addImport("metask_client", metask_client);
    const models_ports = b.createModule(.{
        .root_source_file = b.path("src/product/models/ports.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const models_metask = b.createModule(.{
        .root_source_file = b.path("src/product/models/metask.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    models_metask.addImport("metawork_product_models_contract", models_contract);
    models_metask.addImport("product_models_ports", models_ports);
    models_metask.addImport("metask_transport", metask_transport);
    const models_builtin_providers = b.createModule(.{
        .root_source_file = b.path("src/product/models/builtin_providers.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    models_builtin_providers.addImport(
        "metawork_product_models_contract",
        models_contract,
    );
    const account_credentials_runtime = b.createModule(.{
        .root_source_file = b.path("src/product/account/credentials.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_credentials_runtime.addImport("account_oauth", account_oauth);
    const no_follow_file = b.createModule(.{
        .root_source_file = b.path("src/product/no_follow_file.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const app_fs_contract = b.createModule(.{
        .root_source_file = b.path("src/foundation/fs/contract.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    // What happens to a user configuration file that cannot be used, for every
    // owner of one.
    const config_file = b.createModule(.{
        .root_source_file = b.path("src/product/config_file.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    config_file.addImport("metawork_fs_contract", app_fs_contract);
    config_file.addImport("metawork_log_contract", metawork_log_contract);
    config_file.addImport("no_follow_file", no_follow_file);
    models_ports.addImport("config_file", config_file);
    const models_providers = b.createModule(.{
        .root_source_file = b.path("src/product/models/providers.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    models_providers.addImport("config_file", config_file);
    models_providers.addImport("product_models_ports", models_ports);
    models_providers.addImport(
        "metawork_product_models_contract",
        models_contract,
    );
    const models_runtime = b.createModule(.{
        .root_source_file = b.path("src/product/models/runtime.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    models_runtime.addImport("metawork_log_contract", metawork_log_contract);
    models_runtime.addImport("config_file", config_file);
    models_runtime.addImport("metawork_http_contract", metawork_http_contract);
    models_runtime.addImport("metawork_product_models_contract", models_contract);
    models_runtime.addImport("product_models_ports", models_ports);
    models_runtime.addImport("product_models_providers", models_providers);
    models_runtime.addImport("product_models_metask", models_metask);
    const models_contract_fixture = b.addOptions();
    models_contract_fixture.addOption([]const u8, "task_model_menu", @embedFile("frontend/src/contracts/__fixtures__/task-model-menu.fixture"));
    models_runtime.addOptions("product_models_contract_fixture", models_contract_fixture);
    models_runtime.addImport(
        "product_models_builtin_providers",
        models_builtin_providers,
    );
    const models = b.createModule(.{
        .root_source_file = b.path("src/product/models.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    models.addImport("product_models_runtime", models_runtime);
    const account_network_attempt = b.createModule(.{
        .root_source_file = b.path("src/product/account/network_attempt.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_network_attempt.addImport("metawork_account_contract", account_contract);
    account_network_attempt.addImport("account_state", account_state);
    account_network_attempt.addImport("account_oauth", account_oauth);
    account_network_attempt.addImport("metask_client", metask_client);
    account_network_attempt.addImport("account_credentials_runtime", account_credentials_runtime);
    account_network_attempt.addImport("account_login_attempt", account_login_attempt);
    const account_credential_store = b.createModule(.{
        .root_source_file = b.path("src/product/account/credential_store.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_credential_store.addImport("metawork_account_contract", account_contract);
    account_credential_store.addImport("account_oauth", account_oauth);
    const account_ports = b.createModule(.{
        .root_source_file = b.path("src/product/account/ports.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_ports.addImport("account_oauth", account_oauth);
    account_ports.addImport("account_credential_store", account_credential_store);
    account_ports.addImport("metawork_account_contract", account_contract);
    const account_runtime = b.createModule(.{
        .root_source_file = b.path("src/product/account/runtime.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_runtime.addImport("metawork_log_contract", metawork_log_contract);
    account_runtime.addImport("metawork_account_contract", account_contract);
    account_runtime.addImport("account_state", account_state);
    account_runtime.addImport("account_oauth", account_oauth);
    account_runtime.addImport("metask_client", metask_client);
    account_runtime.addImport("account_credential_store", account_credential_store);
    account_runtime.addImport("account_ports", account_ports);
    account_runtime.addImport("account_loopback", account_loopback);
    account_runtime.addImport("account_login_attempt", account_login_attempt);
    account_runtime.addImport("account_credentials_runtime", account_credentials_runtime);
    account_runtime.addImport("account_network_attempt", account_network_attempt);
    account_runtime.addImport("account_summary", account_summary);
    account_runtime.addImport("account_avatar", account_avatar);
    const account = b.createModule(.{
        .root_source_file = b.path("src/product/account.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account.addImport("account_state", account_state);
    account.addImport("account_oauth", account_oauth);
    account.addImport("metask_client", metask_client);
    account.addImport("account_credential_store", account_credential_store);
    account.addImport("account_ports", account_ports);
    account.addImport("account_loopback", account_loopback);
    account.addImport("account_login_attempt", account_login_attempt);
    account.addImport("account_credentials_runtime", account_credentials_runtime);
    account.addImport("account_network_attempt", account_network_attempt);
    account.addImport("account_runtime", account_runtime);
    account.addImport("account_summary", account_summary);
    account.addImport("account_avatar", account_avatar);
    const executor = b.createModule(.{
        .root_source_file = b.path("src/product/control/executor.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const product_attachment = b.createModule(.{
        .root_source_file = b.path("src/product/attachment.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_attachment.addImport("metawork_log_contract", metawork_log_contract);
    product_attachment.addImport("no_follow_file", no_follow_file);
    const metawork_image_encode = b.createModule(.{ .root_source_file = b.path("src/foundation/image/encode.zig"), .target = target, .optimize = root_module.optimize });
    metawork_image_encode.addImport("metawork_image_pixels", metawork_image_pixels);
    metawork_image_encode.addImport("metawork_image_metadata", metawork_image_metadata);
    product_attachment.addImport("metawork_image_encode", metawork_image_encode);
    product_attachment.addImport("metawork_image_pixels", metawork_image_pixels);
    product_attachment.addImport("metawork_image_metadata", metawork_image_metadata);
    const attachment_staging = b.createModule(.{
        .root_source_file = b.path("src/product/attachment/staging.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    attachment_staging.addImport("metawork_product_attachment", product_attachment);
    attachment_staging.addImport("metawork_image_metadata", metawork_image_metadata);
    attachment_staging.addImport("metawork_image_pixels", metawork_image_pixels);

    const file_preview = b.createModule(.{
        .root_source_file = b.path("src/product/control/file_preview.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    file_preview.addImport("no_follow_file", no_follow_file);
    file_preview.addImport("metawork_image_metadata", metawork_image_metadata);
    file_preview.addImport("metawork_audio_format", metawork_audio_format);
    file_preview.addImport("metawork_image_pixels", metawork_image_pixels);
    file_preview.addImport("metawork_image_encode", metawork_image_encode);
    const file_target = b.createModule(.{
        .root_source_file = b.path("src/product/control/file_target.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    file_preview.addImport("product_control_file_target", file_target);
    file_preview.addImport("metawork_fs_contract", app_fs_contract);
    const media_source = b.createModule(.{
        .root_source_file = b.path("src/product/control/media_source.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    media_source.addImport("metawork_product_attachment", product_attachment);
    const product_workspace_automatic_root = b.createModule(.{
        .root_source_file = b.path("src/product/workspace/automatic_root.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const product_workspace_configuration = b.createModule(.{
        .root_source_file = b.path("src/product/workspace/configuration.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_workspace_configuration.addImport("metawork_log_contract", metawork_log_contract);
    product_workspace_configuration.addImport("config_file", config_file);
    product_workspace_configuration.addImport(
        "product_workspace_automatic_root",
        product_workspace_automatic_root,
    );
    const timezone_generator = b.addExecutable(.{
        .name = "schedule-timezones",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build_support/schedule_timezones.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const timezone_run = b.addRunArtifact(timezone_generator);
    timezone_generator.root_module.addImport("tempora", b.dependency("tempora", .{ .target = b.graph.host, .optimize = std.builtin.OptimizeMode.ReleaseSafe }).module("tempora"));
    timezone_run.addDirectoryArg(b.dependency("tzdata", .{}).path("."));
    const timezone_data = b.createModule(.{
        .root_source_file = timezone_run.captureStdOut(.{ .basename = "timezones.zig" }),
        .target = target,
        .optimize = root_module.optimize,
    });
    const schedule_calendar = b.createModule(.{
        .root_source_file = b.path("src/product/schedule/calendar.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    schedule_calendar.addImport("schedule_timezones", timezone_data);
    schedule_calendar.addImport("tempora", b.dependency("tempora", .{ .target = target, .optimize = root_module.optimize }).module("tempora"));
    const product_schedule_state = b.createModule(.{
        .root_source_file = b.path("src/product/schedule/state.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_schedule_state.addImport("metawork_product_models_contract", models_contract);
    product_schedule_state.addImport("metawork_log_contract", metawork_log_contract);
    product_schedule_state.addImport("product_schedule_calendar", schedule_calendar);
    const product_schedule_persistence = b.createModule(.{
        .root_source_file = b.path("src/product/schedule/persistence.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_schedule_persistence.addImport("config_file", config_file);
    product_schedule_persistence.addImport(
        "product_schedule_state",
        product_schedule_state,
    );
    const product_schedule_view = b.createModule(.{
        .root_source_file = b.path("src/product/schedule/view.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_schedule_view.addImport("product_schedule_state", product_schedule_state);
    const product_schedule_runtime = b.createModule(.{
        .root_source_file = b.path("src/product/schedule/runtime.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_schedule_runtime.addImport("metawork_log_contract", metawork_log_contract);
    product_schedule_runtime.addImport("product_schedule_state", product_schedule_state);
    product_schedule_runtime.addImport("product_schedule_persistence", product_schedule_persistence);
    product_schedule_runtime.addImport("product_schedule_view", product_schedule_view);
    product_schedule_runtime.addImport("metawork_product_models_contract", models_contract);
    const product_schedule = b.createModule(.{
        .root_source_file = b.path("src/product/schedule.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_schedule.addImport("product_schedule_runtime", product_schedule_runtime);
    const skill_package = b.createModule(.{
        .root_source_file = b.path("src/product/skill/package.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    skill_package.addImport("no_follow_file", no_follow_file);
    const skill_management = b.createModule(.{
        .root_source_file = b.path("src/product/skill/management.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    skill_management.addImport("no_follow_file", no_follow_file);
    skill_management.addImport("config_file", config_file);
    skill_management.addImport("product_skill_package", skill_package);
    const skill_enablement = b.createModule(.{
        .root_source_file = b.path("src/product/skill/enablement.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    skill_enablement.addImport("config_file", config_file);
    const task_persistence = b.createModule(.{
        .root_source_file = b.path("src/product/task/persistence.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_persistence.addImport("metawork_log_contract", metawork_log_contract);
    task_persistence.addImport("no_follow_file", no_follow_file);
    const checkpoint_store = b.createModule(.{
        .root_source_file = b.path("src/product/task/checkpoint_store.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    checkpoint_store.addImport("no_follow_file", no_follow_file);
    const file_change_store = b.createModule(.{
        .root_source_file = b.path("src/product/task/file_change_store.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    file_change_store.addImport("no_follow_file", no_follow_file);
    const file_change_io = b.createModule(.{
        .root_source_file = b.path("src/product/control/file_change_io.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    file_change_io.addImport("product_task_file_change_store", file_change_store);
    const checkpoint_record = b.createModule(.{
        .root_source_file = b.path("src/product/task/checkpoint_record.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    checkpoint_record.addImport("product_task_checkpoint_store", checkpoint_store);
    const shared_session = b.createModule(.{
        .root_source_file = b.path("src/product/task/shared_session.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    shared_session.addImport("product_task_checkpoint_record", checkpoint_record);
    const task_sharing = b.createModule(.{
        .root_source_file = b.path("src/product/task/sharing.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_sharing.addImport("product_task_shared_session", shared_session);
    const catalog_snapshot = b.createModule(.{
        .root_source_file = b.path("src/product/skill/catalog.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    catalog_snapshot.addImport("metawork_agent_contract", agent_contract);
    const product_skill_sources = b.createModule(.{
        .root_source_file = b.path("src/product/skill/sources.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_skill_sources.addImport("metawork_agent_contract", agent_contract);
    const product_skill_state = b.createModule(.{
        .root_source_file = b.path("src/product/skill/state.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_skill_state.addImport("metawork_log_contract", metawork_log_contract);
    product_skill_state.addImport("config_file", config_file);
    product_skill_state.addImport("metawork_agent_contract", agent_contract);
    product_skill_state.addImport("product_skill_catalog", catalog_snapshot);
    product_skill_state.addImport("product_skill_enablement", skill_enablement);
    product_skill_state.addImport("product_skill_management", skill_management);
    product_skill_state.addImport("product_skill_sources", product_skill_sources);
    const product_skill_policy = b.createModule(.{
        .root_source_file = b.path("src/product/skill/policy.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_skill_policy.addImport("metawork_agent_contract", agent_contract);
    product_skill_policy.addImport("product_skill_catalog", catalog_snapshot);
    product_skill_policy.addImport("product_skill_enablement", skill_enablement);
    product_skill_policy.addImport("product_skill_management", skill_management);
    product_skill_policy.addImport("product_skill_state", product_skill_state);
    product_skill_policy.addImport("product_skill_sources", product_skill_sources);
    const product_skill_management_runtime = b.createModule(.{
        .root_source_file = b.path("src/product/skill/management_runtime.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_skill_management_runtime.addImport("no_follow_file", no_follow_file);
    product_skill_management_runtime.addImport("product_skill_catalog", catalog_snapshot);
    product_skill_management_runtime.addImport("product_skill_management", skill_management);
    product_skill_management_runtime.addImport("product_skill_package", skill_package);
    product_skill_management_runtime.addImport("product_skill_policy", product_skill_policy);
    product_skill_management_runtime.addImport("product_skill_state", product_skill_state);
    const product_skill_ports = b.createModule(.{
        .root_source_file = b.path("src/product/skill/ports.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_skill_ports.addImport("metawork_agent_contract", agent_contract);
    product_skill_ports.addImport("product_skill_sources", product_skill_sources);
    const product_skill_runtime = b.createModule(.{
        .root_source_file = b.path("src/product/skill/runtime.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_skill_runtime.addImport("metawork_agent_contract", agent_contract);
    product_skill_runtime.addImport("product_skill_catalog", catalog_snapshot);
    product_skill_runtime.addImport("product_skill_enablement", skill_enablement);
    product_skill_runtime.addImport("product_skill_management", skill_management);
    product_skill_runtime.addImport("config_file", config_file);
    product_skill_runtime.addImport(
        "product_skill_management_runtime",
        product_skill_management_runtime,
    );
    product_skill_runtime.addImport("product_skill_package", skill_package);
    product_skill_runtime.addImport("product_skill_policy", product_skill_policy);
    product_skill_runtime.addImport("product_skill_ports", product_skill_ports);
    product_skill_runtime.addImport("product_skill_state", product_skill_state);
    product_skill_runtime.addImport("product_skill_sources", product_skill_sources);
    const product_skill_view = b.createModule(.{
        .root_source_file = b.path("src/product/skill/view.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_skill_view.addImport("product_skill_catalog", catalog_snapshot);
    product_skill_view.addImport("product_skill_management", skill_management);
    product_skill_view.addImport("product_skill_policy", product_skill_policy);
    product_skill_view.addImport("product_skill_state", product_skill_state);
    product_skill_view.addImport("product_skill_sources", product_skill_sources);
    product_skill_runtime.addImport("product_skill_view", product_skill_view);
    const product_skill = b.createModule(.{
        .root_source_file = b.path("src/product/skill.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_skill.addImport("product_skill_catalog", catalog_snapshot);
    product_skill.addImport("product_skill_enablement", skill_enablement);
    product_skill.addImport("product_skill_management", skill_management);
    product_skill.addImport("product_skill_ports", product_skill_ports);
    product_skill.addImport("product_skill_runtime", product_skill_runtime);
    product_skill.addImport("product_skill_sources", product_skill_sources);
    const owned_task_execution = b.createModule(.{
        .root_source_file = b.path("src/product/task/execution_binding.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    owned_task_execution.addImport("metawork_product_models_contract", models_contract);
    const task_worker_lease = b.createModule(.{
        .root_source_file = b.path("src/product/task/worker_lease.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const task_agent_session = b.createModule(.{
        .root_source_file = b.path("src/product/task/agent_session.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_agent_session.addImport("metawork_agent_contract", agent_contract);
    const product_instructions = b.createModule(.{
        .root_source_file = b.path("src/product/instructions.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_instructions.addImport("metawork_agent_contract", agent_contract);
    const task_attachment = b.createModule(.{
        .root_source_file = b.path("src/product/task/attachment.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_attachment.addImport("metawork_agent_contract", agent_contract);
    task_attachment.addImport("metawork_product_instructions", product_instructions);
    task_attachment.addImport("product_task_agent_session", task_agent_session);
    task_attachment.addImport("metawork_product_skill", product_skill);
    task_attachment.addImport("product_task_execution_binding", owned_task_execution);
    task_attachment.addImport("product_task_worker_lease", task_worker_lease);
    const task_deletion = b.createModule(.{
        .root_source_file = b.path("src/product/task/deletion.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const task_recovery = b.createModule(.{
        .root_source_file = b.path("src/product/task/recovery.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const task_recovery_job = b.createModule(.{
        .root_source_file = b.path("src/product/task/recovery_job.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_recovery_job.addImport("metawork_agent_contract", agent_contract);
    task_recovery_job.addImport("metawork_product_models_contract", models_contract);
    task_recovery_job.addImport("product_task_agent_session", task_agent_session);
    task_recovery_job.addImport("product_task_checkpoint_record", checkpoint_record);
    task_recovery_job.addImport("product_task_checkpoint_store", checkpoint_store);
    task_recovery_job.addImport("product_task_execution_binding", owned_task_execution);
    task_recovery_job.addImport("product_task_worker_lease", task_worker_lease);
    task_recovery_job.addImport("product_task_sharing", task_sharing);
    const task_sharing_job = b.createModule(.{
        .root_source_file = b.path("src/product/task/sharing_job.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_sharing_job.addImport("metawork_agent_contract", agent_contract);
    task_sharing_job.addImport("product_task_agent_session", task_agent_session);
    task_sharing_job.addImport("product_task_worker_lease", task_worker_lease);
    task_sharing_job.addImport("product_task_sharing", task_sharing);
    task_recovery_job.addImport(
        "product_agent_protocol_adapter",
        product_agent_protocol_adapter,
    );
    task_attachment.addImport("product_task_recovery_job", task_recovery_job);
    const view_encoding = b.createModule(.{ .root_source_file = b.path("src/product/control/view_encoding.zig"), .target = target, .optimize = root_module.optimize });
    const task_view_contract = b.createModule(.{ .root_source_file = b.path("src/product/task/view_contract.zig"), .target = target, .optimize = root_module.optimize });
    task_view_contract.addImport("product_view_encoding", view_encoding);
    const task_state = b.createModule(.{
        .root_source_file = b.path("src/product/task/state.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_state.addImport("product_task_view_contract", task_view_contract);
    const task_quote = b.createModule(.{ .root_source_file = b.path("src/product/task/quote.zig"), .target = target, .optimize = root_module.optimize });
    task_state.addImport("product_task_quote", task_quote);
    media_source.addImport("product_task_view_contract", task_view_contract);
    task_state.addImport("metawork_agent_contract", agent_contract);
    task_state.addImport("metawork_product_instructions", product_instructions);
    task_state.addImport("metawork_product_models_contract", models_contract);
    task_state.addImport("product_task_checkpoint_record", checkpoint_record);
    task_state.addImport("product_task_shared_session", shared_session);
    task_state.addImport("product_task_sharing", task_sharing);
    task_state.addImport("product_task_sharing_job", task_sharing_job);
    task_attachment.addImport("product_task_sharing", task_sharing);
    task_state.addImport("product_task_attachment", task_attachment);
    task_state.addImport("product_task_deletion", task_deletion);
    task_state.addImport("product_task_recovery", task_recovery);
    task_state.addImport("product_task_worker_lease", task_worker_lease);
    task_state.addImport("product_task_execution_binding", owned_task_execution);
    task_state.addImport("product_permission_decision", product_permission_decision);
    // One rule set for a Run's terminal facts: Task's acceptance and history
    // validation both answer from it.
    const task_terminal = b.createModule(.{
        .root_source_file = b.path("src/product/task/terminal.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_terminal.addImport("metawork_agent_contract", agent_contract);
    task_terminal.addImport("product_task_state", task_state);
    task_persistence.addImport("product_task_terminal", task_terminal);
    task_persistence.addImport("metawork_agent_contract", agent_contract);
    task_persistence.addImport("product_task_checkpoint_record", checkpoint_record);
    task_persistence.addImport("product_task_shared_session", shared_session);
    task_persistence.addImport("product_task_checkpoint_store", checkpoint_store);
    task_persistence.addImport("product_task_state", task_state);
    product_control_history_schema.addImport("product_task_persistence", task_persistence);
    const task_policy = b.createModule(.{
        .root_source_file = b.path("src/product/task/policy.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_policy.addImport("metawork_agent_contract", agent_contract);
    task_policy.addImport("product_task_state", task_state);
    task_policy.addImport("product_task_attachment", task_attachment);
    task_policy.addImport("product_task_recovery", task_recovery);
    task_policy.addImport("product_task_sharing", task_sharing);
    task_policy.addImport("product_task_checkpoint_record", checkpoint_record);
    const task_approval_job = b.createModule(.{
        .root_source_file = b.path("src/product/task/approval_job.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_approval_job.addImport("metawork_agent_contract", agent_contract);
    task_approval_job.addImport("product_task_agent_session", task_agent_session);
    task_approval_job.addImport("product_task_checkpoint_record", checkpoint_record);
    task_approval_job.addImport("product_task_checkpoint_store", checkpoint_store);
    task_approval_job.addImport("product_task_persistence", task_persistence);
    task_approval_job.addImport("product_task_state", task_state);
    task_approval_job.addImport("product_task_worker_lease", task_worker_lease);
    const task_runtime = b.createModule(.{
        .root_source_file = b.path("src/product/task/runtime.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const credential_match = b.createModule(.{
        .root_source_file = b.path("src/product/credential_match.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_runtime.addImport("product_credential_match", credential_match);
    task_runtime.addImport("metawork_log_contract", metawork_log_contract);
    task_runtime.addImport("metawork_product_instructions", product_instructions);
    task_runtime.addImport("product_task_state", task_state);
    task_runtime.addImport("product_task_approval_job", task_approval_job);
    task_runtime.addImport("product_permission_review", product_permission_review);
    task_runtime.addImport("product_permission_decision", product_permission_decision);
    task_runtime.addImport("product_task_persistence", task_persistence);
    task_runtime.addImport("metawork_agent_contract", agent_contract);
    task_runtime.addImport("metawork_product_models_contract", models_contract);
    task_runtime.addImport("product_task_policy", task_policy);
    task_runtime.addImport("metawork_product_skill", product_skill);
    task_runtime.addImport("product_task_recovery_job", task_recovery_job);
    task_runtime.addImport("product_task_checkpoint_store", checkpoint_store);
    task_runtime.addImport("product_task_checkpoint_record", checkpoint_record);
    task_runtime.addImport("product_task_file_change_store", file_change_store);
    task_runtime.addImport("product_task_attachment", task_attachment);
    task_runtime.addImport("product_task_deletion", task_deletion);
    task_runtime.addImport("product_task_recovery", task_recovery);
    task_runtime.addImport("product_task_sharing", task_sharing);
    task_runtime.addImport("product_task_agent_session", task_agent_session);
    task_runtime.addImport("product_task_execution_binding", owned_task_execution);
    task_runtime.addImport("product_task_worker_lease", task_worker_lease);
    task_runtime.addImport(
        "product_agent_protocol_adapter",
        product_agent_protocol_adapter,
    );
    const task_execution = b.createModule(.{
        .root_source_file = b.path("src/product/task/execution.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_execution.addImport("metawork_log_contract", metawork_log_contract);
    task_execution.addImport("product_credential_match", credential_match);
    task_execution.addImport("metawork_agent_contract", agent_contract);
    task_execution.addImport("product_task_checkpoint_record", checkpoint_record);
    task_execution.addImport("product_task_checkpoint_store", checkpoint_store);
    task_execution.addImport("product_task_agent_session", task_agent_session);
    task_execution.addImport("product_task_state", task_state);
    task_execution.addImport("product_task_policy", task_policy);
    task_execution.addImport("product_task_terminal", task_terminal);
    task_execution.addImport("product_task_worker_lease", task_worker_lease);
    task_runtime.addImport("product_task_execution", task_execution);
    const task_view = b.createModule(.{
        .root_source_file = b.path("src/product/task/view.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    task_view.addImport("product_task_view_contract", task_view_contract);
    const task_view_fixture = b.addOptions();
    task_view_fixture.addOption([]const u8, "interrupted_compact", @embedFile("frontend/src/contracts/__fixtures__/compact-interrupted.fixture"));
    task_view_fixture.addOption([]const u8, "shared_task", @embedFile("frontend/src/contracts/__fixtures__/shared-task.fixture"));
    task_view_fixture.addOption([]const u8, "shared_segments", @embedFile("frontend/src/contracts/__fixtures__/shared-segments.fixture"));
    task_view_fixture.addOption([]const u8, "multimodal_skill_input", @embedFile("frontend/src/contracts/__fixtures__/multimodal-skill-input.fixture"));
    task_view_fixture.addOption([]const u8, "quoted_input", @embedFile("frontend/src/contracts/__fixtures__/quoted-input.fixture"));
    task_view_fixture.addOption([]const u8, "permission_sensitive_read", @embedFile("frontend/src/contracts/__fixtures__/permission-sensitive-read.fixture"));
    task_view_fixture.addOption([]const u8, "permission_policy_records", @embedFile("frontend/src/contracts/__fixtures__/permission-policy-records.fixture"));
    task_view_fixture.addOption([]const u8, "process_tools", @embedFile("frontend/src/contracts/__fixtures__/process-tools.fixture"));
    task_view_fixture.addOption([]const u8, "archived_task_summary", @embedFile("frontend/src/contracts/__fixtures__/archived-task-summary.fixture"));
    const task_view_fixture_module = task_view_fixture.createModule();
    task_view.addImport("task_view_fixture", task_view_fixture_module);
    task_runtime.addImport("task_view_fixture", task_view_fixture_module);
    task_view.addImport("metawork_agent_contract", agent_contract);
    task_view.addImport("metawork_product_instructions", product_instructions);
    task_view.addImport("metawork_product_skill", product_skill);
    task_view.addImport("product_task_state", task_state);
    task_view.addImport("product_permission_decision", product_permission_decision);
    task_view.addImport("product_task_policy", task_policy);
    task_view.addImport("product_task_terminal", task_terminal);
    task_view.addImport("product_task_recovery", task_recovery);
    task_view.addImport("product_task_sharing", task_sharing);
    task_runtime.addImport("product_task_view", task_view);
    const product_task = b.createModule(.{
        .root_source_file = b.path("src/product/task.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_task.addImport("product_task_persistence", task_persistence);
    product_task.addImport("product_task_checkpoint_store", checkpoint_store);
    product_task.addImport("product_task_sharing", task_sharing);
    product_task.addImport("product_task_file_change_store", file_change_store);
    product_task.addImport("product_task_execution_binding", owned_task_execution);
    product_task.addImport("product_task_agent_session", task_agent_session);
    product_task.addImport("product_task_attachment", task_attachment);
    product_task.addImport("product_task_runtime", task_runtime);
    product_task.addImport("product_task_deletion", task_deletion);
    product_task.addImport("product_task_state", task_state);
    product_task.addImport("product_task_policy", task_policy);
    product_task.addImport("product_task_execution", task_execution);
    product_task.addImport("product_task_worker_lease", task_worker_lease);
    product_task.addImport("product_task_view", task_view);
    const mcp_configuration = b.createModule(.{
        .root_source_file = b.path("src/product/mcp/configuration.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    mcp_configuration.addImport("metawork_log_contract", metawork_log_contract);
    mcp_configuration.addImport("config_file", config_file);
    mcp_configuration.addImport("metawork_http_contract", metawork_http_contract);
    mcp_configuration.addImport("agent_mcp_http_protocol", agent_mcp_http_protocol);
    const product_mcp = b.createModule(.{
        .root_source_file = b.path("src/product/mcp.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_mcp.addImport("product_mcp_configuration", mcp_configuration);
    const product_mcp_state = b.createModule(.{
        .root_source_file = b.path("src/product/mcp/state.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_mcp_state.addImport("metawork_agent_contract", agent_contract);
    product_mcp_state.addImport("product_mcp_configuration", mcp_configuration);
    const product_mcp_policy = b.createModule(.{
        .root_source_file = b.path("src/product/mcp/policy.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_mcp_policy.addImport("metawork_agent_contract", agent_contract);
    product_mcp_policy.addImport("product_mcp_configuration", mcp_configuration);
    product_mcp_policy.addImport("product_mcp_state", product_mcp_state);
    const product_mcp_view = b.createModule(.{
        .root_source_file = b.path("src/product/mcp/view.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_mcp_view.addImport("product_mcp_configuration", mcp_configuration);
    product_mcp_view.addImport("product_mcp_state", product_mcp_state);
    product_mcp_view.addImport("product_mcp_policy", product_mcp_policy);
    const product_mcp_ports = b.createModule(.{
        .root_source_file = b.path("src/product/mcp/ports.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_mcp_ports.addImport("metawork_agent_contract", agent_contract);
    product_mcp_ports.addImport("metawork_log_contract", metawork_log_contract);
    const product_mcp_refresh_job = b.createModule(.{
        .root_source_file = b.path("src/product/mcp/refresh_job.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_mcp_refresh_job.addImport("metawork_agent_contract", agent_contract);
    product_mcp_refresh_job.addImport("product_mcp_ports", product_mcp_ports);
    const product_mcp_runtime = b.createModule(.{
        .root_source_file = b.path("src/product/mcp/runtime.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_mcp_runtime.addImport("metawork_agent_contract", agent_contract);
    product_mcp_runtime.addImport("metawork_log_contract", metawork_log_contract);
    product_mcp_runtime.addImport("product_mcp_configuration", mcp_configuration);
    product_mcp_runtime.addImport("product_mcp_state", product_mcp_state);
    product_mcp_runtime.addImport("product_mcp_policy", product_mcp_policy);
    product_mcp_runtime.addImport("product_mcp_view", product_mcp_view);
    product_mcp_runtime.addImport("product_mcp_ports", product_mcp_ports);
    product_mcp_runtime.addImport("product_mcp_refresh_job", product_mcp_refresh_job);
    // Every reason code Product writes for an MCP server's row, shared with
    // the Renderer's contract and wording tests so both ends hold the same
    // codes. Only the module's tests read it.
    const mcp_diagnostic_fixture = b.addOptions();
    mcp_diagnostic_fixture.addOption([]const u8, "mcp_diagnostics", @embedFile("frontend/src/contracts/__fixtures__/mcp-diagnostics.fixture"));
    product_mcp_runtime.addOptions("mcp_diagnostic_fixture", mcp_diagnostic_fixture);
    product_mcp.addImport("product_mcp_ports", product_mcp_ports);
    product_mcp.addImport("product_mcp_runtime", product_mcp_runtime);
    const product_control_account_projection = b.createModule(.{
        .root_source_file = b.path("src/product/control/account_projection.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_control_account_projection.addImport(
        "metawork_account_contract",
        account_contract,
    );
    product_control_account_projection.addImport(
        "metawork_product_models_contract",
        models_contract,
    );
    const product_control_execution_state = b.createModule(.{
        .root_source_file = b.path("src/product/control/execution_state.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_control_execution_state.addImport(
        "metawork_product_models_contract",
        models_contract,
    );

    const product_control_ports = b.createModule(.{
        .root_source_file = b.path("src/product/control/ports.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_control_ports.addImport("metawork_agent_contract", agent_contract);
    product_control_ports.addImport("metawork_account_contract", account_contract);
    product_control_ports.addImport("metawork_product_models_contract", models_contract);
    product_control_ports.addImport("product_models_ports", models_ports);
    product_control_ports.addImport("metawork_product_mcp", product_mcp);
    product_control_ports.addImport("metawork_product_knowledge", product_knowledge);
    product_control_ports.addImport("metawork_product_schedule", product_schedule);
    product_control_ports.addImport("metawork_product_task", product_task);
    const product_workspace_runtime = b.createModule(.{
        .root_source_file = b.path("src/product/workspace/runtime.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_workspace_runtime.addImport(
        "product_workspace_automatic_root",
        product_workspace_automatic_root,
    );
    product_workspace_runtime.addImport("product_workspace_configuration", product_workspace_configuration);
    const product_workspace_view = b.createModule(.{
        .root_source_file = b.path("src/product/workspace/view.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_workspace_view.addImport("product_workspace_runtime", product_workspace_runtime);
    const product_workspace = b.createModule(.{
        .root_source_file = b.path("src/product/workspace.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_workspace.addImport("product_workspace_runtime", product_workspace_runtime);
    product_workspace.addImport("product_workspace_view", product_workspace_view);
    product_workspace.addImport(
        "product_workspace_configuration",
        product_workspace_configuration,
    );
    const image_output = b.createModule(.{
        .root_source_file = b.path("src/app/image_output.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    const output_file = b.createModule(.{
        .root_source_file = b.path("src/app/output_file.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    output_file.addImport("no_follow_file", no_follow_file);
    const office_reader = b.createModule(.{
        .root_source_file = b.path("src/app/office/reader.zig"),
        .target = target,
        .optimize = root_module.optimize,
        .link_libc = true,
    });
    office_reader.addImport("app_output_file", output_file);
    office_reader.addImport("metawork_agent_contract", agent_contract);
    // GB18030 text is decoded by the system's converter (delimited.zig).
    // The module carries the SDK's framework path itself, as the system
    // alert module does, so its own test artifact links without the app.
    if (target.result.os.tag == .macos) {
        if (b.sysroot) |sysroot| office_reader.addSystemFrameworkPath(.{
            .cwd_relative = b.pathJoin(&.{ sysroot, "System/Library/Frameworks" }),
        });
        office_reader.linkFramework("CoreFoundation", .{});
    }
    const expat = b.dependency("expat", .{});
    office_reader.addIncludePath(b.path("build_support/expat"));
    office_reader.addCSourceFiles(.{
        .root = expat.path("lib"),
        .files = &.{ "xmlparse.c", "xmlrole.c", "xmltok.c", "xcs.c", if (target.result.os.tag == .windows) "random_rand_s.c" else "random_arc4random_buf.c" },
        .flags = &.{ "-std=c99", "-DXML_STATIC" },
    });
    const media_job_output = b.createModule(.{
        .root_source_file = b.path("src/app/media_job_output.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    media_job_output.addImport("metawork_agent", agent);
    media_job_output.addImport("metawork_product_workspace", product_workspace);
    media_job_output.addImport("app_output_file", output_file);
    product_control_ports.addImport("metawork_product_workspace", product_workspace);
    image_output.addImport("metawork_agent", agent);
    image_output.addImport("metawork_select_start", metawork_select_start);
    image_output.addImport("metawork_product_workspace", product_workspace);
    image_output.addImport("app_output_file", output_file);
    const product_control_runtime = b.createModule(.{
        .root_source_file = b.path("src/product/control/runtime.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_control_runtime.addImport("metawork_image_pixels", metawork_image_pixels);
    product_control_runtime.addImport("no_follow_file", no_follow_file);
    product_control_runtime.addImport("config_file", config_file);
    product_control_runtime.addImport("product_credential_match", credential_match);
    product_control_runtime.addImport("metawork_agent_contract", agent_contract);
    product_control_runtime.addImport("metawork_log_contract", metawork_log_contract);
    product_control_runtime.addImport("metawork_product_office_component", office_component);
    product_control_runtime.addImport("metawork_product_inbox", product_inbox);
    product_control_runtime.addImport("metawork_product_knowledge", product_knowledge);
    product_control_runtime.addImport("metawork_account_contract", account_contract);
    product_control_runtime.addImport("metawork_product_models_contract", models_contract);
    product_control_runtime.addImport("metawork_product_models", models);
    product_control_runtime.addImport("product_models_ports", models_ports);
    product_control_runtime.addImport(
        "product_control_account_projection",
        product_control_account_projection,
    );
    product_control_runtime.addImport(
        "product_control_execution_state",
        product_control_execution_state,
    );
    product_control_runtime.addImport("product_control_executor", executor);
    product_control_runtime.addImport("metawork_product_attachment", product_attachment);
    product_control_runtime.addImport("product_attachment_staging", attachment_staging);
    product_control_runtime.addImport("product_control_file_preview", file_preview);
    product_control_runtime.addImport("product_control_file_target", file_target);
    product_control_runtime.addImport("product_control_media_source", media_source);
    product_control_runtime.addImport("product_permission_review", product_permission_review);
    product_control_runtime.addImport("product_agent_protocol_adapter", product_agent_protocol_adapter);
    product_control_runtime.addImport("product_control_file_change_io", file_change_io);
    product_control_runtime.addImport("metawork_product_schedule", product_schedule);
    product_control_runtime.addImport("metawork_product_workspace", product_workspace);
    product_control_runtime.addImport("metawork_product_task", product_task);
    product_control_runtime.addImport("metawork_product_instructions", product_instructions);
    product_control_runtime.addImport("metawork_product_skill", product_skill);
    product_control_runtime.addImport("metawork_product_mcp", product_mcp);
    product_control_runtime.addImport("metawork_product_control_ports", product_control_ports);
    product_control_runtime.addImport(
        "build_options",
        existingImport(
            existingImport(root_module, "runner"),
            "build_options",
        ),
    );
    const product_control_contract_fixture = b.addOptions();
    product_control_contract_fixture.addOption([]const u8, "skill_import_preview", @embedFile("frontend/src/contracts/__fixtures__/skill-import-preview.fixture"));
    product_control_contract_fixture.addOption([]const u8, "skill_detail", @embedFile("frontend/src/contracts/__fixtures__/skill-detail.fixture"));
    product_control_contract_fixture.addOption([]const u8, "task_open", @embedFile("frontend/src/contracts/__fixtures__/task-open.fixture"));
    product_control_contract_fixture.addOption([]const u8, "scheduled_occurrences", @embedFile("frontend/src/contracts/__fixtures__/scheduled-occurrences.fixture"));
    product_control_contract_fixture.addOption([]const u8, "output_save", @embedFile("frontend/src/contracts/__fixtures__/output-save.fixture"));
    product_control_contract_fixture.addOption([]const u8, "file_changes", @embedFile("frontend/src/contracts/__fixtures__/file-changes.fixture"));
    product_control_contract_fixture.addOption([]const u8, "output_action", @embedFile("frontend/src/contracts/__fixtures__/output-action.fixture"));
    product_control_contract_fixture.addOption([]const u8, "run_file_links", @embedFile("frontend/src/contracts/__fixtures__/run-file-links.fixture"));
    product_control_contract_fixture.addOption([]const u8, "run_output", @embedFile("frontend/src/contracts/__fixtures__/run-output.fixture"));
    product_control_contract_fixture.addOption([]const u8, "renamed_outputs", @embedFile("frontend/src/contracts/__fixtures__/renamed-outputs.fixture"));
    product_control_contract_fixture.addOption([]const u8, "history_unconfirmed", @embedFile("frontend/src/contracts/__fixtures__/history-unconfirmed.fixture"));
    product_control_contract_fixture.addOption([]const u8, "refused_meanwhile", @embedFile("frontend/src/contracts/__fixtures__/refused-meanwhile.fixture"));
    product_control_contract_fixture.addOption([]const u8, "task_goal", @embedFile("frontend/src/contracts/__fixtures__/task-goal.fixture"));
    product_control_contract_fixture.addOption([]const u8, "messages_returned", @embedFile("frontend/src/contracts/__fixtures__/messages-returned.fixture"));
    product_control_contract_fixture.addOption([]const u8, "shared_folder", @embedFile("frontend/src/contracts/__fixtures__/shared-folder.fixture"));
    product_control_contract_fixture.addOption([]const u8, "product_view", @embedFile("frontend/src/contracts/__fixtures__/product-view.fixture"));
    product_control_contract_fixture.addOption([]const u8, "conversation_context", @embedFile("frontend/src/contracts/__fixtures__/conversation-context.fixture"));
    product_control_contract_fixture.addOption([]const u8, "session_pressure", @embedFile("frontend/src/contracts/__fixtures__/session-pressure.fixture"));
    product_control_contract_fixture.addOption([]const u8, "search_page", @embedFile("frontend/src/contracts/__fixtures__/search-page.fixture"));
    product_control_contract_fixture.addOption([]const u8, "attachments_unavailable", @embedFile("frontend/src/contracts/__fixtures__/attachments-unavailable.fixture"));
    product_control_contract_fixture.addOption([]const u8, "model_metadata", @embedFile("frontend/src/contracts/__fixtures__/model-metadata.fixture"));
    product_control_contract_fixture.addOption(
        []const u8,
        "snapshot",
        @embedFile("frontend/src/contracts/__fixtures__/app-snapshot.fixture"),
    );
    product_control_contract_fixture.addOption(
        []const u8,
        "models_unavailable",
        @embedFile("frontend/src/contracts/__fixtures__/models-unavailable.fixture"),
    );
    product_control_contract_fixture.addOption(
        []const u8,
        "permission_file_target",
        @embedFile("frontend/src/contracts/__fixtures__/permission-file-target.fixture"),
    );
    product_control_contract_fixture.addOption(
        []const u8,
        "skill_recovery_required",
        @embedFile("frontend/src/contracts/__fixtures__/skill-recovery-required.fixture"),
    );
    product_control_contract_fixture.addOption(
        []const u8,
        "skill_catalog_ready",
        @embedFile("frontend/src/contracts/__fixtures__/skill-catalog-ready.fixture"),
    );
    const shared_contract_fixture_module = product_control_contract_fixture.createModule();
    product_control_runtime.addImport("product_control_contract_fixture", shared_contract_fixture_module);
    const product_control = b.createModule(.{
        .root_source_file = b.path("src/product/control.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_control.addImport("product_control_runtime", product_control_runtime);
    product_control.addImport("metawork_product_attachment", product_attachment);
    product_control.addImport("metawork_product_workspace", product_workspace);
    product_control.addImport("metawork_product_skill", product_skill);
    product_control.addImport("metawork_product_models", models);
    product_control.addImport("metawork_product_models_contract", models_contract);
    product_control.addImport("product_schedule_persistence", product_schedule_persistence);

    const bridge = b.createModule(.{
        .root_source_file = b.path("src/bridge.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    bridge.addImport("product_view_encoding", view_encoding);
    bridge.addImport("contract_fixture", shared_contract_fixture_module);
    bridge.addImport("native_sdk", existingImport(root_module, "native_sdk"));
    bridge.addImport("metawork_log_contract", metawork_log_contract);
    bridge.addImport("metawork_account_contract", account_contract);
    bridge.addImport("metawork_product_models_contract", models_contract);
    bridge.addImport("metawork_product_control", product_control);
    bridge.addImport("metawork_product_inbox", product_inbox);
    bridge.addImport("metawork_product_knowledge", product_knowledge);
    bridge.addImport("metawork_product_feedback", product_feedback);
    bridge.addImport("metawork_product_mcp", product_mcp);
    bridge.addImport("metawork_product_skill", product_skill);

    const automation_disabled = b.createModule(.{
        .root_source_file = b.path("src/automation/disabled.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    automation_disabled.addImport("native_sdk", existingImport(root_module, "native_sdk"));
    automation_disabled.addImport("metawork_bridge", bridge);
    automation_disabled.addImport("metawork_product_models_contract", models_contract);
    const automation_enabled = b.createModule(.{
        .root_source_file = b.path("src/automation/enabled.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    automation_enabled.addImport("native_sdk", existingImport(root_module, "native_sdk"));
    automation_enabled.addImport("metawork_bridge", bridge);
    automation_enabled.addImport("metawork_product_models_contract", models_contract);
    const automation = b.createModule(.{
        .root_source_file = b.path("src/automation.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    automation.addImport("build_options", existingImport(runner, "build_options"));
    automation.addImport("automation_enabled", automation_enabled);
    automation.addImport("automation_disabled", automation_disabled);

    const mcp_platform = b.createModule(.{
        .root_source_file = b.path("src/app/mcp_platform.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    mcp_platform.addImport("native_sdk", existingImport(root_module, "native_sdk"));
    mcp_platform.addImport("metawork_agent", agent);
    mcp_platform.addImport("metawork_select_start", metawork_select_start);
    mcp_platform.addImport("metawork_http_transport", metawork_http_transport);
    mcp_platform.addImport("app_process_spawn", app_process_spawn);
    mcp_platform.addImport("app_credential_failure", app_credential_failure);
    mcp_platform.addImport("metawork_log_contract", metawork_log_contract);
    const mcp_platform_test_options = b.addOptions();
    mcp_platform_test_options.addOption([]const u8, "node_path", b.findProgram(&.{"node"}, &.{}) catch @panic("Node.js required for MCP process fixtures"));
    mcp_platform.addOptions("mcp_platform_test_options", mcp_platform_test_options);
    mcp_platform.addImport("metawork_product_mcp", product_mcp);
    mcp_platform.addImport("metawork_app_identity", app_identity);
    const mcp_oauth = b.createModule(.{
        .root_source_file = b.path("src/app/mcp_oauth.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    mcp_oauth.addImport("metawork_http_contract", metawork_http_contract);
    mcp_oauth.addImport("metawork_oauth_mechanics", metawork_oauth_mechanics);
    mcp_oauth.addImport("metawork_http_transport", metawork_http_transport);
    mcp_oauth.addImport("metawork_oauth_loopback", metawork_oauth_loopback);
    mcp_oauth.addImport("metawork_oauth_loopback_transport", metawork_oauth_loopback_transport);
    mcp_platform.addImport("metawork_mcp_oauth", mcp_oauth);

    const account_coordinator = b.createModule(.{
        .root_source_file = b.path("src/app/account_coordinator.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    account_coordinator.addImport("metawork_log_contract", metawork_log_contract);
    account_coordinator.addImport("metawork_account", account);
    account_coordinator.addImport("metawork_account_contract", account_contract);
    account_coordinator.addImport("metawork_product_control_ports", product_control_ports);
    // Compiled into the app; a module of its own so test-account runs its tests.
    const metask_http_transport = b.createModule(.{
        .root_source_file = b.path("src/app/metask_http_transport.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    metask_http_transport.addImport("metawork_http_transport", metawork_http_transport);
    metask_http_transport.addImport("account_oauth", account_oauth);
    metask_http_transport.addImport("metask_client", metask_client);
    metask_http_transport.addImport("metask_transport", metask_transport);
    metask_http_transport.addImport("product_models_metask", models_metask);
    const models_coordinator = b.createModule(.{
        .root_source_file = b.path("src/app/models_coordinator.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    models_coordinator.addImport("metawork_agent", agent);
    models_coordinator.addImport("metawork_account_contract", account_contract);
    models_coordinator.addImport("metawork_product_models_contract", models_contract);
    models_coordinator.addImport("product_models_ports", models_ports);
    models_coordinator.addImport("product_models_metask", models_metask);
    models_coordinator.addImport("metask_transport", metask_transport);
    models_coordinator.addImport("metawork_product_control_ports", product_control_ports);
    models_coordinator.addImport("product_agent_protocol_adapter", product_agent_protocol_adapter);
    models_coordinator.addImport("metawork_product_task", product_task);
    models_coordinator.addImport("metawork_product_workspace", product_workspace);
    models_coordinator.addImport("image_output", image_output);
    models_coordinator.addImport("media_job_output", media_job_output);
    const app = b.createModule(.{
        .root_source_file = b.path("src/app.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    app.addImport("no_follow_file", no_follow_file);
    // What a file is, by Product Control's one rule, for the file check.
    app.addImport("product_control_file_preview", file_preview);
    // The system time zone reader (src/app/system_time_zone.zig).
    app.addImport("tempora", b.dependency("tempora", .{ .target = target, .optimize = root_module.optimize }).module("tempora"));
    // The fs engine Application composes and injects (docs/filesystem.md).
    // It never has step-boundary fault points; only the family's own tests
    // and fixture link an engine that does.
    const app_fs_engine = b.createModule(.{
        .root_source_file = b.path("src/foundation/fs/engine.zig"),
        .target = target,
        .optimize = root_module.optimize,
        // renameatx_np and fcntl(F_FULLFSYNC) come from libSystem.
        .link_libc = if (target.result.os.tag == .macos) true else null,
    });
    app_fs_engine.addImport("metawork_fs_contract", app_fs_contract);
    const app_fs_options = b.addOptions();
    app_fs_options.addOption(bool, "fault_points", false);
    app_fs_engine.addOptions("metawork_fs_options", app_fs_options);
    app.addImport("metawork_fs_contract", app_fs_contract);
    app.addImport("config_file", config_file);
    app.addImport("metawork_fs_engine", app_fs_engine);
    // Product Control's drafts store (docs/product-architecture.md). It
    // reaches the disk only through the Files port Application injects.
    const product_drafts = b.createModule(.{
        .root_source_file = b.path("src/product/drafts.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_drafts.addImport("product_task_quote", task_quote);
    product_drafts.addImport("metawork_fs_contract", app_fs_contract);
    product_drafts.addImport("metawork_log_contract", metawork_log_contract);
    app.addImport("metawork_product_drafts", product_drafts);
    bridge.addImport("metawork_product_drafts", product_drafts);
    bridge.addImport("config_file", config_file);
    // Product Control's memory store (docs/product-architecture.md, 记忆).
    // Like the drafts store, it reaches the disk only through the Files
    // port Application injects.
    const product_memory = b.createModule(.{
        .root_source_file = b.path("src/product/memory.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    product_memory.addImport("metawork_fs_contract", app_fs_contract);
    product_memory.addImport("config_file", config_file);
    product_memory.addImport("metawork_log_contract", metawork_log_contract);
    product_control_runtime.addImport("metawork_product_memory", product_memory);
    app.addImport("metawork_product_memory", product_memory);
    product_control.addImport("product_control_history_schema", product_control_history_schema);
    app.addImport("metawork_storage_sqlite", metawork_storage_sqlite);
    app.addImport("metawork_storage_sql", metawork_storage_sql);
    app.addImport("runner", runner);
    app.addImport("build_options", existingImport(runner, "build_options"));
    app.addImport("app_logging", app_logging);
    app.addImport("metawork_log_contract", metawork_log_contract);
    app.addImport("native_sdk", existingImport(root_module, "native_sdk"));
    // `window.zig` titles notifications with the manifest display name
    // instead of repeating it as a literal.
    app.addImport("app_manifest_zon", existingImport(runner, "app_manifest_zon"));
    app.addImport("metawork_agent", agent);
    app.addImport("metawork_agent_link", agent_link);
    app.addImport("app_execution_host", app_execution_host);
    app.addImport("app_execution_mode", app_execution_mode);
    // Both halves of the execution link: the same executable is the window
    // and, started with `--execution-host`, the process that runs AgentCore.
    app.addImport("app_execution_client", app_execution_client);
    app.addImport("app_execution_server", app_execution_server);
    app.addImport("metawork_thread", metawork_thread);
    app.addImport("event_pump", event_pump);
    app.addImport("metawork_product_office_component", office_component);
    if (target.result.os.tag == .macos)
        app.addCSourceFile(.{ .file = b.path("src/app/office_component_macos.c") });
    app.addAnonymousImport("office_input_lock", .{ .root_source_file = b.path("build_support/office-python.lock.json") });
    app.addImport("metawork_product_inbox", product_inbox);
    app.addImport("metawork_product_knowledge", product_knowledge);
    app.addImport("metawork_product_feedback", product_feedback);
    app.addImport("app_output_file", output_file);
    app.addImport("office_reader", office_reader);
    app.addImport("metawork_product_workspace", product_workspace);
    app.addImport("metawork_product_control", product_control);
    app.addImport(
        "product_schedule_persistence",
        product_schedule_persistence,
    );
    app.addImport("metawork_product_mcp", product_mcp);
    app.addImport("metawork_product_control_ports", product_control_ports);
    app.addImport("account_coordinator", account_coordinator);
    app.addImport("models_coordinator", models_coordinator);
    app.addImport("metawork_product_skill", product_skill);
    app.addImport("metawork_product_task", product_task);
    app.addImport("metawork_bridge", bridge);
    app.addImport("metawork_automation", automation);
    app.addImport("metawork_account_contract", account_contract);
    app.addImport("metawork_product_models_contract", models_contract);
    app.addImport("product_models_ports", models_ports);
    app.addImport("product_models_providers", models_providers);
    app.addImport("product_models_metask", models_metask);
    app.addImport("metask_transport", metask_transport);
    app.addImport(
        "product_agent_protocol_adapter",
        product_agent_protocol_adapter,
    );
    app.addImport("metawork_account", account);
    app.addImport("account_oauth", account_oauth);
    app.addImport("account_loopback", account_loopback);
    app.addImport("metawork_oauth_loopback_transport", metawork_oauth_loopback_transport);
    app.addImport("metawork_select_start", metawork_select_start);
    app.addImport("metawork_commit_headroom", metawork_commit_headroom);
    // The listeners of HTML outputs' local web sites: exclusive, on the
    // loopback address only.
    const metawork_loopback_listen = b.createModule(.{
        .root_source_file = b.path("src/foundation/loopback_listen.zig"),
        .target = target,
        .optimize = root_module.optimize,
    });
    app.addImport("metawork_loopback_listen", metawork_loopback_listen);
    app.addImport("app_fault", app_fault);
    app.addImport("metawork_http_memory", metawork_http_memory);
    app.addImport("metawork_http_transport", metawork_http_transport);
    app.addImport("account_ports", account_ports);
    app.addImport("account_credential_store", account_credential_store);
    app.addImport("app_credential_failure", app_credential_failure);
    app.addImport("metask_client", metask_client);
    app.addImport("metawork_app_identity", app_identity);
    app.addImport("metawork_app_instance", app_instance);

    app.addImport("metawork_image_pixels", metawork_image_pixels);
    app.addImport("metawork_image_metadata", metawork_image_metadata);
    app.addImport("metawork_mcp_platform", mcp_platform);
    app.addImport("metawork_mcp_oauth", mcp_oauth);

    root_module.addImport("metawork_app", app);
    root_module.link_libc = bundle.link_libc;
    return .{
        .product_inbox = product_inbox,
        .product_knowledge = product_knowledge,
        .product_feedback = product_feedback,
        .product_drafts = product_drafts,
        .metawork_storage_sqlite = metawork_storage_sqlite,
        .metawork_storage_sql = metawork_storage_sql,
        .product_control_history_schema = product_control_history_schema,
        .metawork_oauth_mechanics = metawork_oauth_mechanics,
        .metawork_oauth_loopback = metawork_oauth_loopback,
        .models_contract = models_contract,
        .product_agent_protocol_adapter = product_agent_protocol_adapter,
        .account = account,
        .account_runtime = account_runtime,
        .models_metask = models_metask,
        .account_credentials_runtime = account_credentials_runtime,
        .models_providers = models_providers,
        .models_ports = models_ports,
        .models_runtime = models_runtime,
        .models = models,
        .account_contract = account_contract,
        .account_summary = account_summary,
        .account_avatar = account_avatar,
        .account_credential_store = account_credential_store,
        .account_loopback = account_loopback,
        .metawork_oauth_loopback_transport = metawork_oauth_loopback_transport,
        .account_login_attempt = account_login_attempt,
        .account_network_attempt = account_network_attempt,
        .account_oauth = account_oauth,
        .account_ports = account_ports,
        .account_state = account_state,
        .metask_transport = metask_transport,
        .metask_client = metask_client,
        .app = app,
        .app_fault = app_fault,
        .mcp_platform = mcp_platform,
        .mcp_oauth = mcp_oauth,
        .agent = agent,
        .agent_model_binding = agent_model_binding,
        .agent_completion = agent_completion,
        .agent_http_transport = agent_http_transport,
        .metawork_image_metadata = metawork_image_metadata,
        .metawork_audio_format = metawork_audio_format,
        .metawork_image_encode = metawork_image_encode,
        .product_permission_review = product_permission_review,
        .product_permission_decision = product_permission_decision,
        .agent_session = session,
        .agent_contract = agent_contract,
        .agent_link = agent_link,
        .app_execution_host = app_execution_host,
        .app_process_spawn = app_process_spawn,
        .app_credential_failure = app_credential_failure,
        .app_execution_mode = app_execution_mode,
        .app_execution_server = app_execution_server,
        .app_execution_client = app_execution_client,
        .app_execution_supervision = app_execution_supervision,
        .agent_present_files = agent_present_files,
        .agent_catalog = agent_catalog,
        .agent_checkpoint = agent_checkpoint,
        .agent_provider_probe = agent_provider_probe,
        .agent_mcp_connector = agent_mcp_connector,
        .agent_mcp_tool_observation = agent_mcp_tool_observation,
        .agent_mcp_catalog = agent_mcp_catalog,
        .agent_mcp_http_protocol = agent_mcp_http_protocol,
        .agent_mcp_envelope = agent_mcp_envelope,
        .agent_mcp_http = agent_mcp_http,
        .agent_mcp_runtime = agent_mcp_runtime,
        .agent_mcp_stdio = agent_mcp_stdio,
        .agent_checkpoint_restore = agent_checkpoint_restore,
        .automation_enabled = automation_enabled,
        .bridge = bridge,
        .event_pump = event_pump,
        .sdk = sdk,
        .product_control = product_control,
        .product_control_account_projection = product_control_account_projection,
        .product_attachment = product_attachment,
        .product_control_execution_state = product_control_execution_state,
        .product_control_runtime = product_control_runtime,
        .product_control_executor = executor,
        .product_control_file_preview = file_preview,
        .product_control_file_target = file_target,
        .product_control_media_source = media_source,
        .product_attachment_staging = attachment_staging,
        .product_control_file_change_io = file_change_io,
        .product_workspace_automatic_root = product_workspace_automatic_root,
        .product_workspace_configuration = product_workspace_configuration,
        .product_workspace = product_workspace,
        .product_workspace_runtime = product_workspace_runtime,
        .image_output = image_output,
        .media_job_output = media_job_output,
        .output_file = output_file,
        .account_coordinator = account_coordinator,
        .metask_http_transport = metask_http_transport,
        .models_coordinator = models_coordinator,
        .product_workspace_view = product_workspace_view,
        .product_schedule = product_schedule,
        .product_schedule_state = product_schedule_state,
        .product_schedule_persistence = product_schedule_persistence,
        .product_schedule_view = product_schedule_view,
        .product_schedule_runtime = product_schedule_runtime,
        .product_skill_package = skill_package,
        .product_skill_management = skill_management,
        .product_skill_enablement = skill_enablement,
        .product_skill_sources = product_skill_sources,
        .product_skill_state = product_skill_state,
        .product_skill_policy = product_skill_policy,
        .product_skill_runtime = product_skill_runtime,
        .product_skill_view = product_skill_view,
        .product_mcp = product_mcp,
        .product_mcp_configuration = mcp_configuration,
        .product_mcp_state = product_mcp_state,
        .product_mcp_policy = product_mcp_policy,
        .product_mcp_view = product_mcp_view,
        .product_mcp_ports = product_mcp_ports,
        .product_mcp_refresh_job = product_mcp_refresh_job,
        .product_mcp_runtime = product_mcp_runtime,
        .product_skill = product_skill,
        .product_skill_catalog = catalog_snapshot,
        .product_task = product_task,
        .product_task_persistence = task_persistence,
        .product_task_checkpoint_store = checkpoint_store,
        .product_task_file_change_store = file_change_store,
        .product_task_checkpoint_record = checkpoint_record,
        .product_task_shared_session = shared_session,
        .product_task_sharing = task_sharing,
        .product_task_worker_lease = task_worker_lease,
        .product_task_execution_binding = owned_task_execution,
        .product_task_agent_session = task_agent_session,
        .product_task_attachment = task_attachment,
        .product_task_runtime = task_runtime,
        .product_task_deletion = task_deletion,
        .product_task_recovery = task_recovery,
        .product_task_recovery_job = task_recovery_job,
        .product_task_approval_job = task_approval_job,
        .product_task_state = task_state,
        .product_task_policy = task_policy,
        .product_task_terminal = task_terminal,
        .product_task_execution = task_execution,
        .product_task_view = task_view,
        .product_instructions = product_instructions,
    };
}

fn parsedBooleanOption(b: *std.Build, name: []const u8) bool {
    const option = b.user_input_options.get(name) orelse return false;
    return switch (option.value) {
        .flag => true,
        .scalar => |value| std.mem.eql(u8, value, "true"),
        else => false,
    };
}

fn selectedArtifact(b: *std.Build) ArtifactOption {
    // Native SDK already declares and validates -Dautomation before the app
    // extends its graph. Read the parsed input instead of declaring the same
    // public build option a second time.
    const native_automation = parsedBooleanOption(b, "automation");
    const artifact: ArtifactOption = b.option(
        ArtifactOption,
        "artifact",
        "MetaWork artifact identity: development, release, automation",
    ) orelse if (native_automation) .automation else .development;
    if ((artifact == .automation) != native_automation)
        @panic("-Dartifact=automation and -Dautomation=true must be selected together");
    return artifact;
}

fn existingImport(module: *std.Build.Module, name: []const u8) *std.Build.Module {
    return module.import_table.get(name) orelse
        std.debug.panic("Native SDK root module does not expose required import '{s}'", .{name});
}

// Keep tests that write near-limit shared copies here so their peak memory
// does not overlap between binaries. Add future large-copy tests here too;
// other new tests run automatically in the second binary.
const shared_session_shard_a: []const []const u8 = &.{
    "a conversation that gets too large to be shared goes on in MetaWork alone, and what was shared stays as it is",
    "a shared copy too large for anybody to open is said to be so, and the Task goes on from what MetaWork saved",
    "a turn that makes the shared copy larger than anybody can open is not the last one",
    "of two that begin at the same moment one goes on, and the other is told",
    "a title that found the conversation busy for a moment is written with no turn after it",
    "what others did while MetaWork was to write its title is seen at once, and nothing is sent past them",
    "whoever asks for the conversation has it before its last message is read, and what comes back late is taken only while it is true",
    "a title that takes all the time quitting has is the last thing asked, and is written after the next start",
    "a message sent again before MetaWork has looked who has the conversation comes back whole, and goes once it has",
    "before both sides agree on a title the one that stays goes by who gave each",
    "the first message of a new shared Task is sent and answered from the interface, in a folder of MetaWork's own",
    "a message does not wait for a title that never gets written, and can be sent again once it is",
    "a title that could not be written keeps no message back, and is written later",
    "quitting while a conversation is being opened loses nothing, at whatever point",
    "without the shared directory that was used a new Task works, unshared, until it is back",
    "the conversation of an application that died is free, and nothing it saved is lost",
    "a conversation too long for a checkpoint is handed over with every turn, and archived",
    "a first message that failed before its session was made can be sent again on a new machine",
    "who asks for a conversation that is confirmed and not recorded yet is told so at once",
    "an edited message no checkpoint has leaves the history shown once, and later ones can be edited",
    "a shared Task goes on from its checkpoints when AgentCore runs in a process of its own",
    "a Task that was compacted keeps checkpoints of what it says after somebody else went on",
    "a turn that ended is shown so before its checkpoint is made, and MetaWork keeps the conversation until then",
    "a call that does not come back keeps nobody from quitting, and its answer is not taken",
    "what is asked for while the Session is still being closed takes place after that, in a shared conversation",
    "what MetaCodes writes while it has a conversation is shown as it comes, and only read",
    "the first message of a new shared Task takes files along from the interface, in a folder the person chose",
    "the first message of a new shared Task takes files along from the interface, in a folder of MetaWork's own",
    "nothing of MetaWork's is taken for replaced where another application only goes on",
    "the first message of a new shared Task is sent and answered from the interface, in a folder the person chose",
    "a message sent again word for word stays on screen when the conversation comes back, also without a checkpoint",
    "whoever asks for a conversation while MetaWork waits for its answer about it is told so, and has it next",
    "an edit takes out nothing others were answered without asking, behind a turn whose end was not read before a crash",
    "a request nobody answers is taken back after its time, and nobody lets go for it later",
    "progress that is noted late counts from when it was made, whatever was noted before it",
    "only a whole read that succeeded, and once, and a write that is there bring a turn further",
    "a scan of the Skills gives its place back when it is refused, called off or made",
    "messages one after the other have the last one read once or twice, and every turn is MetaWork's own",
    "a turn nothing was read of yet is MetaWork's own after quitting, a crash, a new title, and a night's sleep",
    "an edit begins no reading, waits a moment for one under way, and is not held up by one that does not end",
    "a shared copy that is about to be left is not read",
    "a shared Task whose checkpoint is gone goes on from the shared copy, and only one without a copy is said to be lost",
    "a message that reads as the stopped one did is told from it, where a crash kept both from being counted",
    "a Task whose Workspace is gone is deleted once an empty folder of that name is there",
    "a shared directory nothing can be written to leaves a new Task in MetaWork alone, and working",
    "a Task whose turn the shared copy could not take stays shared until that is there",
    "a turn neither a checkpoint nor the shared copy has keeps the conversation here, and says so at once",
    "a Task's conversation is kept where the application says, whatever METASK_HOME names for the execution process",
};

const SharedSessionShards = union(enum) {
    ok: struct {
        first: []const []const u8,
        second: []const []const u8,
    },
    failed: []const u8,
};

fn sharedSessionShards(b: *std.Build) SharedSessionShards {
    return collectSharedSessionShards(b) catch |err| switch (err) {
        error.OutOfMemory => .{ .failed = "out of memory while splitting shared_session_test.zig" },
    };
}

fn appendProblem(b: *std.Build, problems: *std.ArrayList([]const u8), message: []const u8) error{OutOfMemory}!void {
    try problems.append(b.allocator, message);
}

fn collectSharedSessionShards(b: *std.Build) error{OutOfMemory}!SharedSessionShards {
    const path = "tests/integration/lifecycle/shared_session_test.zig";
    const source = b.build_root.handle.readFileAlloc(b.graph.io, path, b.allocator, .limited(16 * 1024 * 1024)) catch |err|
        return .{ .failed = b.fmt("could not read {s}: {t}", .{ path, err }) };

    var problems: std.ArrayList([]const u8) = .empty;
    var all: std.ArrayList([]const u8) = .empty;
    const terminated = try b.allocator.dupeZ(u8, source);
    var tree = try std.zig.Ast.parse(b.allocator, terminated, .zig);
    defer tree.deinit(b.allocator);
    if (tree.errors.len != 0)
        return .{ .failed = b.fmt("could not parse {s}: {d} syntax errors", .{ path, tree.errors.len }) };
    for (0..tree.nodes.len) |node_number| {
        const node: std.zig.Ast.Node.Index = @enumFromInt(@as(u32, @intCast(node_number)));
        switch (tree.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) continue;
                var buffer: [2]std.zig.Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, node).?;
                if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) {
                    try appendProblem(b, &problems, b.fmt("@import in {s} must have one string literal argument", .{path}));
                    continue;
                }
                const imported = std.zig.string_literal.parseAlloc(b.allocator, tree.tokenSlice(tree.nodeMainToken(params[0]))) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidLiteral => {
                        try appendProblem(b, &problems, b.fmt("invalid @import argument in {s}", .{path}));
                        continue;
                    },
                };
                if (std.mem.endsWith(u8, imported, ".zig"))
                    try appendProblem(b, &problems, b.fmt("file @import(\"{s}\") in {s} needs its tests included in the shared session split", .{ imported, path }));
                continue;
            },
            else => {},
        }
        if (tree.nodeTag(node) != .test_decl) continue;
        const token = tree.nodeData(node).opt_token_and_node[0].unwrap() orelse {
            try appendProblem(b, &problems, b.fmt("unnamed test declaration in {s}", .{path}));
            continue;
        };
        if (tree.tokenTag(token) != .string_literal) {
            try appendProblem(b, &problems, b.fmt("test name is not a string literal in {s}: {s}", .{ path, tree.tokenSlice(token) }));
            continue;
        }
        const name = std.zig.string_literal.parseAlloc(b.allocator, tree.tokenSlice(token)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => {
                try appendProblem(b, &problems, b.fmt("invalid test name in {s}: {s}", .{ path, tree.tokenSlice(token) }));
                continue;
            },
        };
        var duplicate = false;
        for (all.items) |existing| {
            if (std.mem.eql(u8, existing, name)) {
                try appendProblem(b, &problems, b.fmt("duplicate test name in {s}: \"{s}\"", .{ path, name }));
                duplicate = true;
                break;
            }
        }
        if (!duplicate) try all.append(b.allocator, name);
    }

    for (shared_session_shard_a, 0..) |name, i| {
        for (shared_session_shard_a[i + 1 ..]) |other| {
            if (std.mem.eql(u8, name, other))
                try appendProblem(b, &problems, b.fmt("duplicate name in shared_session_shard_a: \"{s}\"", .{name}));
        }
        const found = for (all.items) |candidate| {
            if (std.mem.eql(u8, candidate, name)) break true;
        } else false;
        if (!found)
            try appendProblem(b, &problems, b.fmt("shared_session_shard_a names a test missing from {s}: \"{s}\"", .{ path, name }));
    }

    var first: std.ArrayList([]const u8) = .empty;
    var second: std.ArrayList([]const u8) = .empty;
    for (all.items) |name| {
        const filter = uniqueTestFilter(b, name, all.items) orelse {
            try appendProblem(b, &problems, b.fmt("could not build an apostrophe-free filter for \"{s}\" in {s}", .{ name, path }));
            continue;
        };
        var hits: usize = 0;
        const expected = b.fmt(".test.{s}", .{name});
        for (all.items) |candidate| {
            if (std.mem.indexOf(u8, b.fmt(".test.{s}", .{candidate}), filter) != null) hits += 1;
        }
        if (hits != 1 or std.mem.indexOf(u8, expected, filter) == null) {
            try appendProblem(b, &problems, b.fmt("filter \"{s}\" for \"{s}\" matched {d} tests in {s}", .{ filter, name, hits, path }));
            continue;
        }
        const in_first = for (shared_session_shard_a) |selected| {
            if (std.mem.eql(u8, selected, name)) break true;
        } else false;
        if (in_first)
            try first.append(b.allocator, filter)
        else
            try second.append(b.allocator, filter);
    }

    if (first.items.len != shared_session_shard_a.len or first.items.len + second.items.len != all.items.len)
        try appendProblem(b, &problems, b.fmt("shared session shard counts ({d} + {d}) do not equal source total ({d}); A names {d} in {s}", .{ first.items.len, second.items.len, all.items.len, shared_session_shard_a.len, path }));

    if (problems.items.len != 0)
        return .{ .failed = try std.mem.join(b.allocator, "\n", problems.items) };

    return .{ .ok = .{ .first = first.items, .second = second.items } };
}

fn uniqueTestFilter(b: *std.Build, name: []const u8, all: []const []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '\'') == null)
        return b.fmt(".test.{s}", .{name});
    var best: ?[]const u8 = null;
    var parts = std.mem.splitScalar(u8, name, '\'');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        if (best != null and part.len <= best.?.len) continue;
        var matches: usize = 0;
        for (all) |candidate| {
            if (std.mem.indexOf(u8, b.fmt(".test.{s}", .{candidate}), part) != null) matches += 1;
        }
        if (matches == 1) best = part;
    }
    return best;
}
