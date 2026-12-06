//! Real Host acceptance. Driven by run-agentcore-provider-test.mjs --host.
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("metawork_agent");

const Checkpoint = struct {
    bytes: []u8,
    len: usize = 0,
    offset: usize = 0,

    fn write(ctx: ?*anyopaque, bytes: []const u8) agent.CheckpointSinkWriteResult {
        const self: *Checkpoint = @ptrCast(@alignCast(ctx.?));
        if (bytes.len > self.bytes.len - self.len) return .io_failed;
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
        return .ok;
    }

    fn read(ctx: ?*anyopaque, destination: []u8) agent.CheckpointSourceReadResult {
        const self: *Checkpoint = @ptrCast(@alignCast(ctx.?));
        const count = @min(self.len - self.offset, destination.len);
        if (count == 0) return .eof;
        @memcpy(destination[0..count], self.bytes[self.offset..][0..count]);
        self.offset += count;
        return .{ .bytes = count };
    }
};

/// Which user instruction sections the next manifests must carry. Every Run
/// outside `userInstructions` carries none.
var expected_instructions: agent.InstructionsApplied = .{};
/// Set when the next Run follows an instruction change, whose prompt-cache
/// boundary Core announces with a manifest.
var manifest_required = false;
/// The highest order of any kernel section seen in a manifest: the
/// instruction sections must render after all of them, whatever the number.
var max_kernel_order: ?i64 = null;

fn execute(session: *agent.Session, input: agent.RunInput) !agent.TerminalResult {
    const id = try session.prepareRun(input);
    var run = try session.beginRun(id);
    defer run.deinit();
    return run.execute();
}

fn success(runtime: *agent.Runtime, session: *agent.Session, input: agent.RunInput) !u64 {
    const id = try session.prepareRun(input);
    var run = try session.beginRun(id);
    defer run.deinit();
    var result = run.execute();
    defer result.deinit();
    if (result.failure != null or result.abi_status != .ok or result.stop_reason != .end_turn or result.model_error != null) {
        std.debug.print("Host Run failed: status={any}, stop={any}, failure={any}\n", .{ result.abi_status, result.stop_reason, result.failure });
        return error.HostRunFailed;
    }
    var events: usize = 0;
    var manifests: usize = 0;
    while (runtime.takeEvent()) |event| {
        var owned = event;
        defer owned.deinit();
        var parsed = try agent.decodeCoreEvent(runtime.allocator, owned.json);
        defer parsed.deinit();
        switch (parsed.value) {
            .known => |known| switch (known) {
                .prompt_manifest => |manifest| {
                    try validateManifest(manifest, input == .skill);
                    manifests += 1;
                },
                else => {},
            },
            .unknown => {},
        }
        events += 1;
    }
    if (events == 0) return error.MissingHostEvents;
    if ((id == 1 or input == .skill or manifest_required) and manifests == 0) return error.MissingPromptManifest;
    manifest_required = false;
    return id;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var args = try init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.skip();
    const provider = args.next() orelse return error.MissingProvider;
    const endpoint = args.next() orelse return error.MissingEndpoint;
    const key = args.next() orelse return error.MissingFixtureKey;
    const model = args.next() orelse return error.MissingModel;
    const fixture_root = args.next() orelse return error.MissingFixtureDirectory;
    if (args.next() != null) return error.UnexpectedArgument;
    const protocol: agent.Protocol = if (std.mem.eql(u8, provider, "responses")) .openai_responses else if (std.mem.eql(u8, provider, "anthropic")) .anthropic_messages else if (std.mem.eql(u8, provider, "openai")) .openai_chat_completions else if (std.mem.eql(u8, provider, "gemini")) .gemini_native else return error.UnknownProvider;
    var dir = try std.Io.Dir.openDirAbsolute(init.io, fixture_root, .{});
    defer dir.close(init.io);
    const png = try dir.readFileAlloc(init.io, "image.png", allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(png);
    const gif = try dir.readFileAlloc(init.io, "image.gif", allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(gif);
    const large_png = try dir.readFileAlloc(init.io, "large.png", allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(large_png);
    const runtime = try agent.Runtime.init(init.io, allocator, .{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const options = agent.SessionOpenOptions{
        .task_id = 1,
        .binding_epoch = 1,
        .model_binding = .{
            .target = .{
                .provider_id = "local-multimodal-acceptance",
                .protocol = protocol,
                .model = model,
                .base_url = endpoint,
            },
            .credential = key,
        },
        .permission_mode = .default,
        // Match MetaWork's fixed builtin set, which includes shell tools.
        // The deterministic provider fixture never requests a tool call.
        .shell_policy = .unrestricted,
        .workspace = .{ .canonical_root = fixture_root, .trust = .explicitly_trusted },
        .canonical_user_home = fixture_root,
    };
    const session = try runtime.createSession(options);
    _ = try success(runtime, session, .{ .text = "Reply with one short sentence." });
    _ = try success(runtime, session, .{ .multimodal = .{ .parts = &.{
        .{ .text = "First image." },
        .{ .image = .{ .format = .png, .bytes = png } },
        .{ .text = "Second image." },
        .{ .image = .{ .format = .gif, .bytes = gif } },
    } } });
    _ = try success(runtime, session, .{ .text = "Continue with the images." });
    const last_run = try success(runtime, session, .{ .multimodal = .{ .parts = &.{.{ .image = .{ .format = .png, .bytes = large_png } }} } });

    var checkpoint = Checkpoint{ .bytes = try allocator.alloc(u8, 16 * 1024 * 1024) };
    defer allocator.free(checkpoint.bytes);
    var limits = agent.CheckpointLimits{
        .hard_bytes = checkpoint.bytes.len,
        .max_section_bytes = checkpoint.bytes.len,
        .max_string_bytes = 1024 * 1024,
        .max_messages = 4096,
        .max_blocks_per_message = 256,
        .chunk_bytes = 256 * 1024,
    };
    const sink = agent.CheckpointSink{ .context = &checkpoint, .write_fn = Checkpoint.write };
    var limited = try session.exportCheckpoint(limits, sink, last_run, 0, model);
    defer limited.deinit();
    if (limited != .failure or limited.failure.reason != .resource_limit or checkpoint.len != 0)
        return error.ExpectedCheckpointResourceLimit;
    if (session.snapshot().state != .idle) return error.CheckpointFailurePoisonedSession;
    limits.max_string_bytes = 2 * 1024 * 1024;
    var exported = try session.exportCheckpoint(limits, sink, last_run, 0, model);
    defer exported.deinit();
    if (exported != .success) return error.CheckpointExportFailed;
    const description = exported.success.description;
    try session.close(.session_close);
    try runtime.releaseClosedSession(session);
    var restore_options = options;
    restore_options.operation_id_floor = .{
        .last_run_id = description.last_run_id,
        .last_compact_id = description.last_compact_id,
    };
    const restored = try runtime.restoreSessionRoute(.{
        .session = restore_options,
        .checkpoint_limits = limits,
        .source = .{ .context = &checkpoint, .read_fn = Checkpoint.read },
        .expectation = .{
            .logical_session_id = description.session_id,
            .checkpoint_generation = exported.success.checkpoint.generation,
            .last_run_id = description.last_run_id,
            .last_compact_id = description.last_compact_id,
            .model = model,
        },
    });
    if (restored.report.health != .complete) return error.IncompleteRestore;
    _ = try success(runtime, restored.session, .{ .text = "Continue after restore." });
    if (protocol != .gemini_native) {
        try restored.session.setModel("unknown-provider-test-model");
        var rejected = try execute(restored.session, .{ .multimodal = .{ .parts = &.{.{ .image = .{ .format = .png, .bytes = png } }} } });
        defer rejected.deinit();
        if (rejected.abi_status != .image_input_capability_unknown or rejected.failure != .abi_status or
            rejected.stop_reason != null or rejected.durable_budget != null or
            restored.session.snapshot().state != .idle)
            return error.InvalidImageRejection;
        try restored.session.setModel(model);
    } else {
        if (restored.session.prepareRun(.{ .multimodal = .{ .parts = &.{.{ .text = "" }} } })) |_| {
            return error.AcceptedInvalidInput;
        } else |err| if (err != error.InvalidRunInput) return err;
    }
    _ = try success(runtime, restored.session, .{ .text = "Continue after rejection." });
    try restored.session.close(.session_close);
    try runtime.releaseClosedSession(restored.session);
    checkpoint.len = 0;
    checkpoint.offset = 0;
    try legacyIdentity(runtime, options, limits, &checkpoint);
    checkpoint.len = 0;
    checkpoint.offset = 0;
    try isolatedIdentity(runtime, options, limits, &checkpoint);
    {
        const failed_session = try runtime.createSession(options);
        defer {
            failed_session.close(.session_close) catch unreachable;
            runtime.releaseClosedSession(failed_session) catch unreachable;
        }
        var provider_error = try execute(failed_session, .{ .text = "Reject this fixture request." });
        defer provider_error.deinit();
        if (provider_error.abi_status != .ok or provider_error.stop_reason != .api_error or
            provider_error.failure != null or provider_error.first_callback_rejection != null or
            failed_session.snapshot().state != .idle)
            return error.ProviderFailureChanged;
        const detail = &(provider_error.model_error orelse return error.MissingModelError);
        const observation = detail.view();
        if (observation.run_id != 1 or observation.category != .authentication or
            observation.http_status != 401 or observation.retry != .not_retryable or
            observation.attempts != 1 or observation.truncated or
            observation.code == null or !std.mem.eql(u8, observation.code.?, "authentication_error") or
            observation.type == null or !std.mem.eql(u8, observation.type.?, "authentication_error") or
            observation.request_id != null or observation.retry_after_ms != null or
            !std.mem.eql(u8, observation.message, "fixture provider rejected credential"))
            return error.InvalidModelError;
        while (runtime.takeEvent()) |event| {
            var owned = event;
            defer owned.deinit();
            if (owned.event.value == .known and owned.event.value.known == .model_error)
                return error.RetainedModelErrorDetails;
        }
        _ = try success(runtime, failed_session, .{ .text = "Explicit request after provider rejection." });
        std.debug.print("Host provider failure and later explicit Run passed: {s}\n", .{provider});
    }
    if (protocol == .openai_chat_completions) try longModelError(runtime, options);
    try selectedSkill(runtime, options);
    checkpoint.len = 0;
    checkpoint.offset = 0;
    try userInstructions(runtime, options, limits, &checkpoint);
    std.debug.print("Host user instructions passed: {s}; highest kernel section order {?d}\n", .{ provider, max_kernel_order });
    std.debug.print("Host identity, legacy restore and isolated Skill inheritance passed: {s}\n", .{provider});
    std.debug.print("Host multimodal history and checkpoint acceptance passed: {s}\n", .{provider});
}

/// #201: the Skill a user selects with attachments reaches the Provider as
/// the Run's one Host block, ahead of the user's own words. The runner checks
/// the request bodies; a follow-up Run carries no block of its own.
fn selectedSkill(runtime: *agent.Runtime, options: agent.SessionOpenOptions) !void {
    const session = try runtime.createSession(options);
    defer {
        session.close(.session_close) catch unreachable;
        runtime.releaseClosedSession(session) catch unreachable;
    }
    _ = try success(runtime, session, .{ .multimodal = .{
        .parts = &.{
            .{ .text = "Selected Skill request." },
            .{ .text_attachment = .{ .display_name = "sales.xlsx", .bytes = "Selected Skill attachment reference." } },
        },
        .selected_skill = .{ .skill_id = "0123456789abcdef" ** 4, .invocation_name = "xlsx" },
    } });
    _ = try success(runtime, session, .{ .text = "Selected Skill follow-up." });
}

/// #34: the user's instruction documents reach the Provider as the last two
/// system sections, an isolated Skill's child carries them too, a
/// replacement takes effect at the next Run, and restore leaves only the base
/// profile until the caller supplies current instructions. The runner checks
/// the request bodies by the user text each Run sends.
fn userInstructions(runtime: *agent.Runtime, options: agent.SessionOpenOptions, limits: agent.CheckpointLimits, checkpoint: *Checkpoint) !void {
    var catalog = try runtime.querySkillCatalog(.{
        .canonical_user_home = options.canonical_user_home,
        .target = .{ .workspace = .{ .canonical_root = options.workspace.canonical_root, .epoch = "instructions-proof" } },
    });
    defer catalog.deinitProjection();
    defer runtime.releaseSkillCatalog(catalog.lease) catch unreachable;
    if (catalog.projection.skills.len != 2) return error.MissingSkill;
    const skill = for (catalog.projection.skills) |entry| {
        if (std.mem.eql(u8, entry.invocation_name, "identity-proof")) break entry;
    } else return error.MissingIsolatedSkill;
    var bound = options;
    bound.workspace_epoch = "instructions-proof";
    bound.skill_catalog = catalog.lease;
    bound.skill_policy = .{ .granted_skill_ids = &.{ catalog.projection.skills[0].skill_id, catalog.projection.skills[1].skill_id } };
    const global_path = "/probe/home/.metawork/AGENTS.md";
    const project_path = "/probe/workspace/AGENTS.md";
    const project: agent.InstructionDocument = .{
        .path = project_path,
        .text = "METAWORK_PROJECT_INSTRUCTION Mention {{model}} only when asked.",
        .truncated = false,
    };
    const session = try runtime.createSession(bound);
    const both = agent.InstructionsApplied{ .global = true, .project = true };
    if (!std.meta.eql(both, try session.setInstructions(.{
        .global = .{ .path = global_path, .text = "METAWORK_GLOBAL_INSTRUCTION_A Keep replies short.", .truncated = true },
        .project = project,
    }))) return error.InstructionsRefused;
    expected_instructions = both;
    manifest_required = true;
    _ = try success(runtime, session, .{ .text = "User instructions probe: first." });
    // An isolated Skill runs in a child Session, which inherits the profile.
    _ = try success(runtime, session, .{ .skill = .{
        .skill_id = skill.skill_id,
        .catalog_revision = catalog.projection.revision,
        .argument_values = &.{},
    } });
    if (!std.meta.eql(agent.InstructionsApplied{ .global = true }, try session.setInstructions(.{
        .global = .{ .path = global_path, .text = "METAWORK_GLOBAL_INSTRUCTION_B Keep replies short.", .truncated = false },
    }))) return error.InstructionsRefused;
    expected_instructions = .{ .global = true };
    manifest_required = true;
    const last_run = try success(runtime, session, .{ .text = "User instructions probe: replaced." });
    var exported = try session.exportCheckpoint(limits, .{ .context = checkpoint, .write_fn = Checkpoint.write }, last_run, 0, bound.model_binding.target.model);
    defer exported.deinit();
    if (exported != .success) return error.InstructionsExportFailed;
    const description = exported.success.description;
    try session.close(.session_close);
    try runtime.releaseClosedSession(session);
    bound.operation_id_floor = .{ .last_run_id = description.last_run_id, .last_compact_id = description.last_compact_id };
    const restored = try runtime.restoreSessionRoute(.{
        .session = bound,
        .checkpoint_limits = limits,
        .source = .{ .context = checkpoint, .read_fn = Checkpoint.read },
        .expectation = .{
            .logical_session_id = description.session_id,
            .checkpoint_generation = exported.success.checkpoint.generation,
            .last_run_id = description.last_run_id,
            .last_compact_id = description.last_compact_id,
            .model = bound.model_binding.target.model,
        },
    });
    if (restored.report.health != .complete) return error.InstructionsRestoreDegraded;
    // The checkpoint froze instruction B; restore installs the base profile.
    expected_instructions = .{};
    _ = try success(runtime, restored.session, .{ .text = "User instructions probe: restored base." });
    if (!std.meta.eql(both, try restored.session.setInstructions(.{
        .global = .{ .path = global_path, .text = "METAWORK_GLOBAL_INSTRUCTION_C Keep replies short.", .truncated = false },
        .project = project,
    }))) return error.InstructionsRefused;
    expected_instructions = both;
    manifest_required = true;
    _ = try success(runtime, restored.session, .{ .text = "User instructions probe: restored current." });
    expected_instructions = .{};
    try restored.session.close(.session_close);
    try runtime.releaseClosedSession(restored.session);
}

fn longModelError(runtime: *agent.Runtime, options: agent.SessionOpenOptions) !void {
    const session = try runtime.createSession(options);
    defer {
        session.close(.session_close) catch unreachable;
        runtime.releaseClosedSession(session) catch unreachable;
    }
    var result = try execute(session, .{ .text = "Reject long model error fields." });
    defer result.deinit();
    if (result.abi_status != .ok or result.stop_reason != .api_error or result.failure != null or
        result.session_disposition_at_completion != .reusable or result.first_callback_rejection != null)
        return error.LongModelErrorFailure;
    const detail = &(result.model_error orelse return error.MissingModelError);
    const value = detail.view();
    if (value.run_id != 1 or value.category != .authentication or value.http_status != 401 or
        value.retry != .not_retryable or value.attempts != 1 or !value.truncated or
        value.retry_after_ms != null)
        return error.InvalidLongModelError;
    try boundedErrorField(value.message, "message-field-", 'm', agent.ModelError.limits.message_bytes);
    try boundedErrorField(value.code orelse return error.MissingModelErrorCode, "code-field-", 'c', agent.ModelError.limits.code_bytes);
    try boundedErrorField(value.type orelse return error.MissingModelErrorType, "type-field-", 't', agent.ModelError.limits.type_bytes);
    try boundedErrorField(value.request_id orelse return error.MissingModelErrorRequestId, "request-field-", 'r', agent.ModelError.limits.request_id_bytes);
    while (runtime.takeEvent()) |event| {
        var owned = event;
        defer owned.deinit();
        if (owned.event.value == .known and owned.event.value.known == .model_error)
            return error.RetainedModelErrorDetails;
    }
    _ = try success(runtime, session, .{ .text = "Explicit request after long model error." });
    std.debug.print("Host model error four-field capacity acceptance passed: Chat Completions\n", .{});
}

fn boundedErrorField(value: []const u8, prefix: []const u8, fill: u8, capacity: usize) !void {
    if (value.len != capacity or !std.mem.startsWith(u8, value, prefix) or
        !std.mem.allEqual(u8, value[prefix.len..], fill))
        return error.InvalidModelErrorField;
}

fn validateManifest(manifest: anytype, child: bool) !void {
    var identity_seen = false;
    var env_seen = false;
    var safety_seen = false;
    var system_seen = false;
    // Sections arrive in render order, so the indices pin placement, not just
    // the declared order value.
    var using_tools_index: ?usize = null;
    var output_efficiency_index: ?usize = null;
    var progress_index: ?usize = null;
    var final_reply_index: ?usize = null;
    var downloads_index: ?usize = null;
    var outputs_index: ?usize = null;
    var last_kernel_index: ?usize = null;
    var global_index: ?usize = null;
    var project_index: ?usize = null;
    for (manifest.sections, 0..) |section, index| {
        if (section.origin == .kernel) {
            last_kernel_index = index;
            max_kernel_order = if (max_kernel_order) |seen| @max(seen, section.order) else section.order;
        }
        if (std.mem.eql(u8, section.id, "host:user-instructions-global")) {
            if (section.origin != .host or section.order != 10000) return error.InvalidPromptManifest;
            global_index = index;
        }
        if (std.mem.eql(u8, section.id, "host:user-instructions-project")) {
            if (section.origin != .host or section.order != 10100) return error.InvalidPromptManifest;
            project_index = index;
        }
        if (std.mem.eql(u8, section.id, if (child) "metacodes:subagent" else "metacodes:identity")) identity_seen = section.origin == .host;
        if (std.mem.eql(u8, section.id, "metacodes:skills") and
            (section.origin != .kernel or section.class != .generated or section.order != 9200)) return error.InvalidPromptManifest;
        if (std.mem.eql(u8, section.id, "metacodes:env")) env_seen = section.class == .generated;
        if (std.mem.eql(u8, section.id, "metacodes:safety-policy")) safety_seen = section.class == .locked and section.origin == .kernel;
        if (std.mem.eql(u8, section.id, "metacodes:system")) system_seen = section.class == .locked and section.origin == .kernel;
        if (std.mem.eql(u8, section.id, "metacodes:output-efficiency")) output_efficiency_index = index;
        if (std.mem.eql(u8, section.id, "metacodes:progress")) {
            if (child or section.origin != .host or section.order != 2200) return error.InvalidPromptManifest;
            progress_index = index;
        }
        if (std.mem.eql(u8, section.id, "host:final-reply") and section.origin == .host) final_reply_index = index;
        if (std.mem.eql(u8, section.id, "metacodes:using-tools")) using_tools_index = index;
        if (std.mem.eql(u8, section.id, "host:windows-downloads")) {
            // A host addition, never a kernel section we would have to track
            // upstream.
            if (section.origin != .host or section.order != 1100) return error.InvalidPromptManifest;
            downloads_index = index;
        }
        if (std.mem.eql(u8, section.id, "host:outputs")) {
            if (section.origin != .host or section.order != 1200) return error.InvalidPromptManifest;
            outputs_index = index;
        }
    }
    if (!child) {
        const efficiency = output_efficiency_index orelse return error.InvalidPromptManifest;
        const final_reply = final_reply_index orelse return error.InvalidPromptManifest;
        const progress = progress_index orelse return error.InvalidPromptManifest;
        if (final_reply != efficiency + 1 or progress <= final_reply) return error.InvalidPromptManifest;
    }
    if (!identity_seen or !env_seen or (!child and (!safety_seen or !system_seen))) return error.InvalidPromptManifest;
    // Present exactly on the platform whose shell the constraints describe.
    if ((builtin.target.os.tag == .windows) != (downloads_index != null)) return error.InvalidPromptManifest;
    if (downloads_index) |downloads| {
        // A narrowing of the general tool rules renders after them. The main
        // assistant's manifest always has that kernel section, so require it
        // there rather than letting the comparison pass vacuously.
        if (!child and using_tools_index == null) return error.InvalidPromptManifest;
        if (using_tools_index) |using_tools|
            if (downloads < using_tools) return error.InvalidPromptManifest;
    }
    // The result guidance holds on every platform, child Sessions included,
    // and refines the tool rules: it renders after them and after the
    // Windows download constraints.
    const outputs = outputs_index orelse return error.InvalidPromptManifest;
    if (!child and using_tools_index == null) return error.InvalidPromptManifest;
    if (using_tools_index) |using_tools|
        if (outputs < using_tools) return error.InvalidPromptManifest;
    if (downloads_index) |downloads|
        if (outputs < downloads) return error.InvalidPromptManifest;
    // The user's instructions are present exactly as installed, child Sessions
    // included, and render after every kernel section, project last.
    if ((global_index != null) != expected_instructions.global or
        (project_index != null) != expected_instructions.project)
        return error.InvalidPromptManifest;
    for ([_]?usize{ global_index, project_index }) |entry| {
        const placed = entry orelse continue;
        if (last_kernel_index) |kernel| if (placed < kernel) return error.InvalidPromptManifest;
        if (placed < outputs) return error.InvalidPromptManifest;
    }
    if (global_index) |global| if (project_index) |project_placed|
        if (project_placed < global) return error.InvalidPromptManifest;
}

// Simulate a historical unprofiled Session using the existing internal Runtime
// handle in this fixture only. Production never clears identity or edits bytes.
fn legacyIdentity(runtime: *agent.Runtime, options: agent.SessionOpenOptions, limits: agent.CheckpointLimits, checkpoint: *Checkpoint) !void {
    const session = try runtime.createSession(options);
    const status = try agent.Status.fromCode(runtime.api.sessionControl().setPromptProfile()(session.raw, null, null));
    if (status != .ok) return error.LegacyProfileFixtureFailed;
    var exported = try session.exportCheckpoint(limits, .{ .context = checkpoint, .write_fn = Checkpoint.write }, 0, 0, options.model_binding.target.model);
    defer exported.deinit();
    if (exported != .success) return error.LegacyExportFailed;
    const description = exported.success.description;
    try session.close(.session_close);
    try runtime.releaseClosedSession(session);
    const restored = try runtime.restoreSessionRoute(.{
        .session = options,
        .checkpoint_limits = limits,
        .source = .{ .context = checkpoint, .read_fn = Checkpoint.read },
        .expectation = .{
            .logical_session_id = description.session_id,
            .checkpoint_generation = exported.success.checkpoint.generation,
            .last_run_id = 0,
            .last_compact_id = 0,
            .model = options.model_binding.target.model,
        },
    });
    const last_run = try success(runtime, restored.session, .{ .text = "Legacy identity restore." });
    checkpoint.len = 0;
    checkpoint.offset = 0;
    var upgraded = try restored.session.exportCheckpoint(limits, .{ .context = checkpoint, .write_fn = Checkpoint.write }, last_run, 0, options.model_binding.target.model);
    defer upgraded.deinit();
    if (upgraded != .success) return error.UpgradedExportFailed;
    const upgraded_description = upgraded.success.description;
    try restored.session.close(.session_close);
    try runtime.releaseClosedSession(restored.session);
    var continued = options;
    continued.operation_id_floor = .{ .last_run_id = last_run };
    const roundtrip = try runtime.restoreSessionRoute(.{
        .session = continued,
        .checkpoint_limits = limits,
        .source = .{ .context = checkpoint, .read_fn = Checkpoint.read },
        .expectation = .{
            .logical_session_id = upgraded_description.session_id,
            .checkpoint_generation = upgraded.success.checkpoint.generation,
            .last_run_id = last_run,
            .last_compact_id = 0,
            .model = options.model_binding.target.model,
        },
    });
    _ = try success(runtime, roundtrip.session, .{ .text = "Legacy identity persisted." });
    try roundtrip.session.close(.session_close);
    try runtime.releaseClosedSession(roundtrip.session);
}

fn isolatedIdentity(runtime: *agent.Runtime, options: agent.SessionOpenOptions, limits: agent.CheckpointLimits, checkpoint: *Checkpoint) !void {
    var catalog = try runtime.querySkillCatalog(.{
        .canonical_user_home = options.canonical_user_home,
        .target = .{ .workspace = .{ .canonical_root = options.workspace.canonical_root, .epoch = "identity-proof" } },
    });
    defer catalog.deinitProjection();
    defer runtime.releaseSkillCatalog(catalog.lease) catch unreachable;
    if (catalog.projection.skills.len != 2) return error.MissingSkill;
    const skill = for (catalog.projection.skills) |entry| {
        if (std.mem.eql(u8, entry.invocation_name, "identity-proof")) break entry;
    } else return error.MissingIsolatedSkill;
    var bound = options;
    bound.workspace_epoch = "identity-proof";
    bound.skill_catalog = catalog.lease;
    bound.skill_policy = .{ .granted_skill_ids = &.{skill.skill_id} };
    const session = try runtime.createSession(bound);
    const input = agent.RunInput{ .skill = .{
        .skill_id = skill.skill_id,
        .catalog_revision = catalog.projection.revision,
        .argument_values = &.{},
    } };
    const last_run = try success(runtime, session, input);
    var exported = try session.exportCheckpoint(limits, .{ .context = checkpoint, .write_fn = Checkpoint.write }, last_run, 0, bound.model_binding.target.model);
    defer exported.deinit();
    if (exported != .success) return error.SkillExportFailed;
    const description = exported.success.description;
    try session.close(.session_close);
    try runtime.releaseClosedSession(session);
    bound.operation_id_floor = .{ .last_run_id = description.last_run_id, .last_compact_id = description.last_compact_id };
    const restored = try runtime.restoreSessionRoute(.{
        .session = bound,
        .checkpoint_limits = limits,
        .source = .{ .context = checkpoint, .read_fn = Checkpoint.read },
        .expectation = .{
            .logical_session_id = description.session_id,
            .checkpoint_generation = exported.success.checkpoint.generation,
            .last_run_id = description.last_run_id,
            .last_compact_id = description.last_compact_id,
            .model = bound.model_binding.target.model,
        },
    });
    if (restored.report.health != .complete) return error.SkillRestoreDegraded;
    _ = try success(runtime, restored.session, input);
    try restored.session.close(.session_close);
    try runtime.releaseClosedSession(restored.session);
}
