//! Stands in for the execution half of a split process.
//!
//! The real execution half is the application executable started with its mode
//! flag, and that executable carries the Renderer bundle. A test must not need
//! the bundle to check that the process starts, agrees on identity and stops,
//! so this fixture runs the same `execution_mode.run` the application forks
//! into, over the same inherited pipes.
//!
//! `METAWORK_EXEC_LINK_VERSION` overrides the version this half states, which
//! is how the test produces the skew that actually happens in the field: a
//! peer built from different sources.
//!
//! Flags:
//!
//!   * `--ignore-eof` -- a child that does not leave when its link ends, the
//!     wedged child a stop's grace period exists for.
//!   * `--with-runtime` -- serve the link with `execution_server` and an
//!     Agent Runtime over the lifecycle fixture's fake Core, which is what the
//!     application does with the real one.
//!   * `--hold-runs` -- in the first process only (floor zero), the first
//!     Session's Run reports that it is executing tools and then waits until
//!     it is aborted.
//!   * `--hold-every-run` -- every Session's Run does that, in every process.
//!   * `--starve-on=<path>:<ms>` -- once a file appears at `path`, for `ms`
//!     every allocation the link makes and every request thread it starts is
//!     refused, as a machine out of commit refuses them; nothing runs short
//!     for real. The fake Core's own allocations are not the link's. Once
//!     the window is open, the process makes a file at `path` + `.open`: the
//!     test knows from it that the window is open.
//!   * `--starve-refusals=<n>` -- with `--starve-on`, the window closes once
//!     it has refused `n` requests instead of after `ms`: however late the
//!     first request comes, it finds the process short.
//!   * `--complete-after-approval` -- return naturally after one Host answer.
//!   * `--lose-mode-reply` -- exit after accepting a live update, before its RPC replies.
//!   * `--repeated-approval` -- request two permissions with a provenance event between them.
//!   * `--text-events` -- the first Session's Run streams a text event.
//!   * `--slow-events` -- the execution half waits before sending each event,
//!     so a terminal that did not wait for its events would overtake them.
//!   * `--checkpoint-bytes=<n>` -- the fake Core exports `n` patterned bytes.
//!   * `--large-messages` -- request and response limits of 4 MiB.
//!   * `--hang-shutdown` -- the Runtime's shutdown never returns, so only the
//!     exit deadline can end the process.
//!   * `--expect-core-destroy` -- require successful shutdown and one fake
//!     Core Runtime destroy before reporting a clean exit.
//!   * `--fail-catalog-release` -- the fake Core fails its first catalog release.
//!   * `--session-id-floor=<n>` -- as the application passes it.
//!   * `--exercise-effects` -- when a Run prepared with file delivery, image
//!     or video effects is cancelled, use each the way the tools do first,
//!     and report what came back in a last request on the video transport,
//!     so the UI half can check both sides. During execution, also report
//!     errors video GETs receive from the media RPC, with their HTTP diagnostics.
//!   * `--no-runtime` -- the Agent Runtime cannot be created, so the process
//!     ends right after agreeing on identity, every time it is started.
//!   * `--data-root=<path>` -- as the application passes it: fault capture
//!     is installed with the execution role, and executing Runs leave
//!     breadcrumbs, the way the application's execution half does it.
//!   * `--sessions-root=<path>`, `--sessions-closed=<pattern>` -- as the
//!     application passes them: this process refuses to run, as the
//!     application's execution half does, when they do not belong together.
//!   * `--crash-in-run` -- a Run traps while it executes, on the worker
//!     thread executing it.
//!   * `--spawn-grandchild=<path>` -- once the link is served, start this
//!     fixture again with `--linger`, its standard handles inherited the way
//!     a tool process's are, and write its process id to `path`.
//!   * `--linger` -- do nothing for a minute and exit: the grandchild.
//!   * `--hang-before-hello=<ms>` -- wait this long before agreeing on
//!     identity, as a process stuck in its startup does.
//!   * `--stop-reading` -- agree on identity, then never read the link
//!     again and never leave: a wedged child whose pipe fills up.
//!   * `--report-hang` -- if the process still runs after the times
//!     `HangReport` names, say where its threads are, on stderr.
//!   * `--trace-turns` -- for one investigation: note what this process is
//!     asked, and say it on stderr with the stacks of its threads once a file
//!     `tell-<n>` is in the data root.
//!   * `--exercise-mcp` -- before applying an MCP configuration, drive each
//!     member's transport the way AgentCore drives a connector: open, an
//!     exchange whose answer is echoed back, one carrying a secret, one its
//!     caller withdraws, a notification, a lost connection as the connector
//!     reports a FATAL exchange, close. What this half saw is reported in
//!     further exchanges, so the UI half can check both sides.

const std = @import("std");

const logging = @import("app_logging");
pub const std_options: std.Options = .{ .log_level = .info };

const execution_mode = @import("app_execution_mode");
const execution_server = @import("app_execution_server");
const fault = @import("app_fault");
const agent_link = @import("metawork_agent_link");
const lifecycle_fixture = @import("lifecycle_fixture");
const starvation = @import("starvation");
const HangReport = @import("hang_report").HangReport;
const turn_trace = @import("turn_trace");

const agent = lifecycle_fixture.lifecycle;

pub const ignore_eof_flag = "--ignore-eof";
pub const with_runtime_flag = "--with-runtime";
pub const canonical_core_flag = "--canonical-core";
pub const hold_runs_flag = "--hold-runs";
pub const hold_every_run_flag = "--hold-every-run";
pub const starve_on_flag = "--starve-on=";
pub const starve_refusals_flag = "--starve-refusals=";
pub const text_events_flag = "--text-events";
pub const slow_events_flag = "--slow-events";
pub const checkpoint_bytes_flag = "--checkpoint-bytes=";
pub const large_messages_flag = "--large-messages";
pub const hang_shutdown_flag = "--hang-shutdown";
pub const session_floor_flag = "--session-id-floor=";
pub const exercise_mcp_flag = "--exercise-mcp";
pub const no_runtime_flag = "--no-runtime";
pub const exercise_effects_flag = "--exercise-effects";
pub const data_root_flag = "--data-root=";
pub const crash_in_run_flag = "--crash-in-run";
pub const spawn_grandchild_flag = "--spawn-grandchild=";
pub const linger_flag = "--linger";
pub const hang_before_hello_flag = "--hang-before-hello=";
pub const stop_reading_flag = "--stop-reading";
pub const report_hang_flag = "--report-hang";
pub const trace_turns_flag = "--trace-turns";
/// Once a Session has opened, every allocation the execution half's server
/// makes fails, as on a machine that has run out of commit: the next one,
/// registering that Session, ends the process for want of memory.
pub const refuse_memory_after_open_flag = "--refuse-memory-after-open";

/// The fault record identity this fixture installs with. The version is the
/// link's own, so a test can tell this process's record from any other.
pub const fault_artifact_kind: fault.ArtifactKind = .development;
pub const fault_core_abi_revision: u16 = 28;

const Flags = struct {
    ignore_eof: bool = false,
    with_runtime: bool = false,
    log_http_failure: bool = false,
    canonical_core: bool = false,
    callback_state: enum { open, exhausted, closed } = .open,
    hold_runs: bool = false,
    hold_every_run: bool = false,
    starve_trigger: ?[]u8 = null,
    starve_ms: u64 = 0,
    starve_refusals: u64 = 0,
    repeated_approval: bool = false,
    complete_after_approval: bool = false,
    lose_mode_reply: bool = false,
    text_events: bool = false,
    slow_events: bool = false,
    checkpoint_bytes: ?usize = null,
    large_messages: bool = false,
    hang_shutdown: bool = false,
    expect_core_destroy: bool = false,
    fail_catalog_release: bool = false,
    exercise_mcp: bool = false,
    no_runtime: bool = false,
    exercise_effects: bool = false,
    crash_in_run: bool = false,
    data_root: ?[]u8 = null,
    grandchild_pid_path: ?[]u8 = null,
    linger: bool = false,
    hang_before_hello_ms: u64 = 0,
    stop_reading: bool = false,
    report_hang: bool = false,
    trace_turns: bool = false,
    refuse_memory_after_open: bool = false,
    session_id_floor: u64 = 0,
};

fn readFlags(init: std.process.Init) Flags {
    var flags: Flags = .{};
    var iterator = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return flags;
    defer iterator.deinit();
    _ = iterator.next();
    while (iterator.next()) |argument| {
        if (std.mem.eql(u8, argument, ignore_eof_flag)) flags.ignore_eof = true;
        if (std.mem.eql(u8, argument, "--log-http-failure")) flags.log_http_failure = true;
        if (std.mem.eql(u8, argument, with_runtime_flag)) flags.with_runtime = true;
        if (std.mem.eql(u8, argument, canonical_core_flag)) flags.canonical_core = true;
        if (std.mem.eql(u8, argument, "--exhaust-callback-ids")) flags.callback_state = .exhausted;
        if (std.mem.eql(u8, argument, "--close-callbacks")) flags.callback_state = .closed;
        if (std.mem.eql(u8, argument, hold_runs_flag)) flags.hold_runs = true;
        if (std.mem.eql(u8, argument, hold_every_run_flag)) flags.hold_every_run = true;
        if (std.mem.startsWith(u8, argument, starve_on_flag)) {
            const value = argument[starve_on_flag.len..];
            if (std.mem.lastIndexOfScalar(u8, value, ':')) |colon| {
                flags.starve_ms = std.fmt.parseInt(u64, value[colon + 1 ..], 10) catch 0;
                flags.starve_trigger = init.gpa.dupe(u8, value[0..colon]) catch null;
            }
        }
        if (std.mem.startsWith(u8, argument, starve_refusals_flag))
            flags.starve_refusals = std.fmt.parseInt(u64, argument[starve_refusals_flag.len..], 10) catch 0;
        if (std.mem.eql(u8, argument, "--complete-after-approval")) flags.complete_after_approval = true;
        if (std.mem.eql(u8, argument, "--lose-mode-reply")) flags.lose_mode_reply = true;
        if (std.mem.eql(u8, argument, "--repeated-approval")) flags.repeated_approval = true;
        if (std.mem.eql(u8, argument, text_events_flag)) flags.text_events = true;
        if (std.mem.eql(u8, argument, slow_events_flag)) flags.slow_events = true;
        if (std.mem.eql(u8, argument, large_messages_flag)) flags.large_messages = true;
        if (std.mem.eql(u8, argument, hang_shutdown_flag)) flags.hang_shutdown = true;
        if (std.mem.eql(u8, argument, "--expect-core-destroy")) flags.expect_core_destroy = true;
        if (std.mem.eql(u8, argument, "--fail-catalog-release")) flags.fail_catalog_release = true;
        if (std.mem.eql(u8, argument, exercise_mcp_flag)) flags.exercise_mcp = true;
        if (std.mem.eql(u8, argument, no_runtime_flag)) flags.no_runtime = true;
        if (std.mem.eql(u8, argument, exercise_effects_flag)) flags.exercise_effects = true;
        if (std.mem.eql(u8, argument, crash_in_run_flag)) flags.crash_in_run = true;
        if (std.mem.eql(u8, argument, linger_flag)) flags.linger = true;
        if (std.mem.eql(u8, argument, stop_reading_flag)) flags.stop_reading = true;
        if (std.mem.eql(u8, argument, report_hang_flag)) flags.report_hang = true;
        if (std.mem.eql(u8, argument, trace_turns_flag)) flags.trace_turns = true;
        if (std.mem.eql(u8, argument, refuse_memory_after_open_flag)) flags.refuse_memory_after_open = true;
        if (std.mem.startsWith(u8, argument, spawn_grandchild_flag))
            flags.grandchild_pid_path = init.gpa.dupe(u8, argument[spawn_grandchild_flag.len..]) catch null;
        if (std.mem.startsWith(u8, argument, hang_before_hello_flag))
            flags.hang_before_hello_ms = std.fmt.parseInt(u64, argument[hang_before_hello_flag.len..], 10) catch 0;
        if (std.mem.startsWith(u8, argument, data_root_flag))
            flags.data_root = init.gpa.dupe(u8, argument[data_root_flag.len..]) catch null;
        if (std.mem.startsWith(u8, argument, checkpoint_bytes_flag))
            flags.checkpoint_bytes = std.fmt.parseInt(usize, argument[checkpoint_bytes_flag.len..], 10) catch null;
        if (std.mem.startsWith(u8, argument, session_floor_flag))
            flags.session_id_floor = std.fmt.parseInt(u64, argument[session_floor_flag.len..], 10) catch 0;
    }
    return flags;
}

pub const message_limits: agent_link.MessageLimits = .{
    .event = 1 << 20,
    .request = 1 << 20,
    .response = 1 << 20,
    .ui_request = 1 << 16,
    .ui_response = 1 << 16,
};

pub const large_message_limits: agent_link.MessageLimits = .{
    .event = 1 << 20,
    .request = 4 << 20,
    .response = 4 << 20,
    .ui_request = 1 << 16,
    .ui_response = 1 << 16,
};

/// `--trace-turns`.
const Traced = struct {
    const wire = lifecycle_fixture.wire;
    var api: wire.ApiV1 = undefined;
    var session_api: wire.SessionApiV1 = undefined;
    var control_api: wire.SessionControlApiV1 = undefined;
    var run_input: wire.SessionRunInputFnV1 = undefined;
    var run_input_constrained: wire.SessionRunInputConstrainedFnV1 = undefined;
    var create_session: wire.SessionCreateFnV1 = undefined;
    var restore_session: wire.SessionRestoreFnV1 = undefined;
    var on_event: wire.OnEventFnV1 = undefined;
    var runtime: ?*agent.Runtime = null;
    var woken: agent.EventReadyNotifier = undefined;

    /// AgentCore's own table, but for the call a Run is made with and the
    /// callback its events come through.
    fn engine() ?*const wire.ApiV1 {
        const real = (lifecycle_fixture.sdk.Api.discover() catch return null).raw;
        api = real.*;
        session_api = real.session.?.*;
        run_input = session_api.run_input.?;
        session_api.run_input = runInput;
        if (session_api.run_input_constrained) |constrained| {
            run_input_constrained = constrained;
            session_api.run_input_constrained = runInputConstrained;
        }
        create_session = session_api.create.?;
        session_api.create = create;
        api.session = &session_api;
        control_api = real.session_control.?.*;
        restore_session = control_api.restore.?;
        control_api.restore = restore;
        api.session_control = &control_api;
        return &api;
    }

    fn create(owner: ?*wire.RuntimeHandle, config: ?*const wire.SessionCreateConfigV1, callbacks: ?*const wire.SessionCallbacksV1, session: ?*?*wire.SessionHandle, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        var noted = noteEvents(callbacks.?);
        return create_session(owner, config, &noted, session, diagnostic);
    }

    fn restore(owner: ?*wire.RuntimeHandle, config: ?*const wire.SessionRestoreConfigV1, callbacks: ?*const wire.SessionCallbacksV1, session: ?*?*wire.SessionHandle, report: ?*wire.OwnedBytesV1, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        var noted = noteEvents(callbacks.?);
        return restore_session(owner, config, &noted, session, report, diagnostic);
    }

    /// Every Session has the same one.
    fn noteEvents(callbacks: *const wire.SessionCallbacksV1) wire.SessionCallbacksV1 {
        on_event = callbacks.on_event.?;
        var noted = callbacks.*;
        noted.on_event = event;
        return noted;
    }

    fn event(context: ?*anyopaque, run: ?*const wire.RunContextV1, json: wire.BytesViewV1) callconv(.c) u32 {
        const bytes = if (json.ptr) |start| start[0..@intCast(json.len)] else "";
        turn_trace.note("AgentCore tells {d} bytes, {d} wait: {s}", .{ bytes.len, waiting(), bytes[0..@min(bytes.len, 34)] });
        const slot = turn_trace.enter("the event callback");
        const status = on_event(context, run, json);
        turn_trace.leave("the event callback", slot);
        return status;
    }

    fn waiting() usize {
        return if (runtime) |value| value.events.stats().count else 0;
    }

    fn runInput(session: ?*wire.SessionHandle, run_id: u64, input: ?*const wire.RunInputV1, given: ?*const wire.RunOptionsV1, result: ?*wire.RunResultV1, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const slot = enterCore(run_id);
        const status = run_input(session, run_id, input, given, result, diagnostic);
        leaveCore(slot, run_id, status);
        return status;
    }

    fn runInputConstrained(session: ?*wire.SessionHandle, run_id: u64, input: ?*const wire.RunInputV1, given: ?*const wire.RunOptionsV1, constraints: ?*const wire.RunConstraintsV1, result: ?*wire.RunResultV1, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const slot = enterCore(run_id);
        const status = run_input_constrained(session, run_id, input, given, constraints, result, diagnostic);
        leaveCore(slot, run_id, status);
        return status;
    }

    fn enterCore(run_id: u64) ?*turn_trace.Open {
        turn_trace.note("AgentCore is given Run {d}", .{run_id});
        return turn_trace.enter("AgentCore");
    }

    fn leaveCore(slot: ?*turn_trace.Open, run_id: u64, status: u32) void {
        turn_trace.leave("AgentCore", slot);
        turn_trace.note("AgentCore is done with Run {d}: {d}", .{ run_id, status });
    }

    fn notifier(real: agent.EventReadyNotifier) agent.EventReadyNotifier {
        woken = real;
        return .{ .context = null, .notify_fn = notify };
    }

    fn notify(_: ?*anyopaque) agent.EventReadyNotification {
        turn_trace.wokenOnce();
        return woken.notify();
    }

    fn tellWhenAsked(io: std.Io, data_root: []const u8) void {
        for (1..100) |number| {
            var storage: [std.fs.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrint(&storage, "{s}/tell-{d}", .{ data_root, number }) catch return;
            while (true) {
                if (std.Io.Dir.cwd().access(io, path, .{})) |_| break else |_| {}
                std.Io.sleep(io, .fromMilliseconds(200), .awake) catch return;
            }
            std.debug.print("turn trace: exec has {d} events waiting to be forwarded\n", .{waiting()});
            turn_trace.tell("exec");
            var stacks: HangReport = .{ .io = io, .name = "the execution process", .engine = @intFromPtr(&lifecycle_fixture.sdk.metask_agentcore_get_api) };
            stacks.started = .now(io, .awake);
            stacks.atOnce();
            if (number != 1) continue;
            std.Io.sleep(io, .fromSeconds(4), .awake) catch return;
            stacks.atOnce();
        }
    }
};

/// The fake Core's Runtime, made the way the application makes the real one.
const FakeRuntime = struct {
    flags: Flags,
    io: std.Io,
    runtime: ?*agent.Runtime = null,
    shutdown_error: ?agent.Error = null,
    refusal: ?agent_link.rpc.StartRefusal = null,
    shared: ?@import("app_execution_host").SharedSessions = null,

    fn factory(self: *FakeRuntime) execution_server.Factory {
        return .{ .context = self, .create_fn = create, .refusal_fn = whyRefused };
    }

    fn whyRefused(context: ?*anyopaque) ?agent_link.rpc.StartRefusal {
        const self: *FakeRuntime = @ptrCast(@alignCast(context.?));
        return self.refusal;
    }

    fn create(context: ?*anyopaque, notifier: agent.EventReadyNotifier) ?execution_server.Runtime {
        const self: *FakeRuntime = @ptrCast(@alignCast(context.?));
        if (self.flags.no_runtime or self.refusal != null) return null;
        const callbacks = execution_server.callbackTableForTesting(notifier);
        switch (self.flags.callback_state) {
            .open => {},
            .exhausted => callbacks.next = std.math.maxInt(u64),
            .closed => callbacks.close(),
        }
        if (self.flags.grandchild_pid_path) |path| spawnGrandchild(self.io, path) catch |err|
            std.log.warn("fixture grandchild not started: {s}", .{@errorName(err)});
        if (self.flags.hold_runs and self.flags.session_id_floor == 0)
            lifecycle_fixture.fake_core.setNextPlan(.controlled_executing_tools);
        if (self.flags.lose_mode_reply) lifecycle_fixture.fake_core.after_live_permission_update = struct {
            fn exitBeforeReply() void {
                std.process.exit(0);
            }
        }.exitBeforeReply;
        if (self.flags.complete_after_approval) {
            lifecycle_fixture.fake_core.setNextPlan(.ui_then_complete);
            lifecycle_fixture.fake_core.input_enabled = true;
        }
        if (self.flags.repeated_approval) {
            lifecycle_fixture.fake_core.setNextPlan(.ui_wait_repeated);
            lifecycle_fixture.fake_core.input_enabled = true;
        }
        if (self.flags.text_events) {
            // Two events per Run: the `run_state` the input gate reports
            // when the Run starts, then the text.
            lifecycle_fixture.fake_core.setNextPlan(.event_callback);
            lifecycle_fixture.fake_core.input_enabled = true;
        }
        // Generation zero names no checkpoint to Product; the in-process tests
        // set one the same way.
        lifecycle_fixture.fake_core.setCheckpointGeneration(1);
        if (self.flags.checkpoint_bytes) |count| {
            const bytes = std.heap.c_allocator.alloc(u8, count) catch return null;
            for (bytes, 0..) |*byte, index| byte.* = @truncate(index % 251);
            lifecycle_fixture.fake_core.checkpoint_payload = bytes;
        }
        var limits: agent.Limits = .{
            .log_sink = logging.sink(),
            .max_sessions = 8,
            .event_ready_notifier = if (self.flags.trace_turns) Traced.notifier(notifier) else notifier,
            .session_id_floor = self.flags.session_id_floor,
        };
        if (self.flags.canonical_core) if (self.shared) |shared| {
            limits.state_dir = std.fs.path.join(std.heap.c_allocator, &.{ self.flags.data_root orelse return null, "agentcore" }) catch return null;
            limits.shared_sessions = .{ .directory = shared.place(), .writer_product = "metawork", .write_patterns = shared.closed };
        };
        const runtime = if (self.flags.canonical_core)
            (if (self.flags.trace_turns) agent.Runtime.initWithApi(self.io, std.heap.c_allocator, Traced.engine() orelse return null, limits) else agent.Runtime.init(self.io, std.heap.c_allocator, limits)) catch return null
        else
            lifecycle_fixture.createTestRuntime(limits) catch return null;
        self.runtime = runtime;
        if (self.flags.trace_turns) Traced.runtime = runtime;
        if (self.flags.fail_catalog_release) lifecycle_fixture.fake_core.catalog_release_failures = 1;
        var runtime_port = runtime.runtimePort();
        if (self.flags.exercise_mcp or self.flags.exercise_effects or self.flags.crash_in_run or self.flags.hold_every_run or self.flags.refuse_memory_after_open) {
            exercising_vtable = runtime_port.vtable.*;
            if (self.flags.exercise_mcp) exercising_vtable.apply_mcp_configuration = applyExercised;
            if (self.flags.exercise_effects or self.flags.crash_in_run or self.flags.hold_every_run) exercising_vtable.create_session_route = createExercised;
            if (self.flags.refuse_memory_after_open) exercising_vtable.create_session_route = createThenRefuse;
            exercise_effects = self.flags.exercise_effects;
            crash_in_run = self.flags.crash_in_run;
            hold_every_run = self.flags.hold_every_run;
            runtime_port.vtable = &exercising_vtable;
        }
        if (self.flags.trace_turns) runtime_port = turn_trace.around(runtime_port);
        return .{ .port = runtime_port, .context = self, .shutdown_fn = shutdown };
    }

    var exercising_vtable: agent.RuntimePort.VTable = undefined;
    var exercising_session_vtable: agent.SessionPort.VTable = undefined;
    var original_prepare: @FieldType(agent.SessionPort.VTable, "prepare_run_with_tools") = undefined;
    var original_cancel: @FieldType(agent.SessionPort.VTable, "cancel_prepared_run") = undefined;
    var original_begin: @FieldType(agent.SessionPort.VTable, "begin_run_outcome") = undefined;
    var exercise_effects: bool = false;
    var crash_in_run: bool = false;
    var hold_every_run: bool = false;
    const RunVTable = @typeInfo(@FieldType(RunPort, "vtable")).pointer.child;
    const RunTerminal = @typeInfo(@typeInfo(@FieldType(RunVTable, "execute")).pointer.child).@"fn".return_type.?;
    const crashing_run_vtable: RunVTable = .{ .execute = executeCrashing };

    const BeginFn = @FieldType(agent.SessionPort.VTable, "begin_run_outcome");
    const BeginOutcome = @typeInfo(@typeInfo(BeginFn).pointer.child).@"fn".return_type.?;
    const RunPort = @FieldType(BeginOutcome, "run");
    /// The effects of the Run last prepared, used when it is cancelled: by
    /// then both halves know the Run, as they do whenever a tool runs.
    var stashed_image: ?agent.ImageGenerationRunInput = null;
    var stashed_delivery: ?agent.FileDeliveryInput = null;
    var stashed_vision: ?agent.view_image.Input = null;
    var stashed_office: ?agent.read_office.Input = null;
    var stashed_video: ?agent.MediaJobInput = null;

    const CreateFn = @FieldType(agent.RuntimePort.VTable, "create_session_route");
    const CreateResult = @typeInfo(@typeInfo(CreateFn).pointer.child).@"fn".return_type.?;

    fn createThenRefuse(context: ?*anyopaque, options: agent.SessionOpenOptions) CreateResult {
        const runtime: *agent.Runtime = @ptrCast(@alignCast(context.?));
        const route = try runtime.runtimePort().createSessionRoute(options);
        refusing.refusing.store(true, .release);
        return route;
    }

    fn createExercised(context: ?*anyopaque, options: agent.SessionOpenOptions) CreateResult {
        const runtime: *agent.Runtime = @ptrCast(@alignCast(context.?));
        if (hold_every_run) lifecycle_fixture.fake_core.setNextPlan(.controlled_executing_tools);
        var route = try runtime.runtimePort().createSessionRoute(options);
        exercising_session_vtable = route.session.vtable.*;
        if (exercise_effects) {
            original_prepare = exercising_session_vtable.prepare_run_with_tools;
            original_cancel = exercising_session_vtable.cancel_prepared_run;
            exercising_session_vtable.prepare_run_with_tools = prepareExercised;
            exercising_session_vtable.cancel_prepared_run = cancelExercised;
        }
        if (crash_in_run) {
            original_begin = exercising_session_vtable.begin_run_outcome;
            exercising_session_vtable.begin_run_outcome = beginCrashing;
        }
        route.session.vtable = &exercising_session_vtable;
        return route;
    }

    fn beginCrashing(context: ?*anyopaque, run_id: u64) BeginOutcome {
        var outcome = original_begin(context, run_id);
        switch (outcome) {
            .run => |*run| run.vtable = &crashing_run_vtable,
            else => {},
        }
        return outcome;
    }

    fn executeCrashing(context: ?*anyopaque, run_id: u64, generation: u64) RunTerminal {
        _ = context;
        _ = run_id;
        _ = generation;
        @trap();
    }

    fn prepareExercised(
        context: ?*anyopaque,
        input: agent.RunInput,
        image: ?agent.ImageGenerationRunInput,
        delivery: ?agent.FileDeliveryInput,
        mcp: ?agent.McpManageInput,
        video: ?agent.MediaJobInput,
        audio: ?agent.MediaJobInput,
        vision: ?agent.view_image.Input,
        office: ?agent.read_office.Input,
        scheduled: ?agent.ScheduledTasksInput,
        memory: ?agent.ManageMemoryInput,
    ) (agent.Error || std.mem.Allocator.Error)!u64 {
        stashed_image = image;
        stashed_delivery = delivery;
        stashed_video = video;
        stashed_vision = vision;
        stashed_office = office;
        var observed_video = video;
        if (observed_video) |*value| value.transport.perform_fn = observeVideoResponse;
        return original_prepare(context, input, image, delivery, mcp, observed_video, audio, vision, office, scheduled, memory);
    }

    fn observeVideoResponse(context: ?*anyopaque, request: agent.CompletionHttpRequest, cancellation: *const agent.CompletionCancellation, buffer: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
        const transport = stashed_video.?.transport;
        return transport.perform_fn(context, request, cancellation, buffer) catch |err| {
            if (request.method == .get) {
                var storage: [128]u8 = undefined;
                const diagnostic = if (request.evidence) |facts| facts.diagnostic else null;
                const detail = if (diagnostic) |d|
                    std.fmt.bufPrint(&storage, "{s}/{s}/{s}", .{ @errorName(err), @tagName(d.phase), @tagName(d.cause) }) catch unreachable
                else
                    @errorName(err);
                reportOver(transport, detail);
            }
            return err;
        };
    }

    fn cancelExercised(context: ?*anyopaque, run_id: u64) agent.Error!void {
        var summary_storage: [1024]u8 = undefined;
        var summary = std.Io.Writer.fixed(&summary_storage);
        if (stashed_office) |office| if (office.python_runtime_fn) |load| {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            if (load(office.context, arena.allocator(), run_id)) |answer|
                summary.print("office={s}:{s}:{s};", .{ @tagName(answer.status), answer.python orelse "", answer.version orelse "" }) catch {};
        };
        if (stashed_vision) |vision| {
            var cancel: agent.CompletionCancellation = .{};
            const result = vision.read_fn(vision.context, std.heap.page_allocator, "shot.png", &cancel);
            if (result == .image) {
                defer std.heap.page_allocator.free(result.image.bytes);
                summary.print("vision={s}:{}:{s}:{x};", .{ vision.target.model, vision.can_disable_reasoning, @tagName(result.image.format), result.image.bytes }) catch {};
            }
        }
        exerciseEffects(&summary, stashed_image, stashed_delivery, stashed_video) catch {};
        if (stashed_video) |value| reportOver(value.transport, summary.buffered());
        return original_cancel(context, run_id);
    }

    fn exerciseEffects(
        summary: *std.Io.Writer,
        image: ?agent.ImageGenerationRunInput,
        delivery: ?agent.FileDeliveryInput,
        video: ?agent.MediaJobInput,
    ) !void {
        var never: std.atomic.Value(bool) = .init(false);
        if (delivery) |value| switch (value.inspect_fn(value.context, "out/report.txt", &never)) {
            .verified => |verified| try summary.print("inspect=verified:{d};", .{verified.size_bytes}),
            .failed => |failure| try summary.print("inspect={s};", .{@tagName(failure)}),
        };
        if (image) |value| {
            var credential: [64]u8 = undefined;
            const count = value.binding.credential_reader.?.read_fn(value.binding.credential_reader.?.context, &credential) orelse 0;
            try summary.print("image_credential={s};", .{credential[0..count]});
            var cancellation: agent.ImageGenerationCancellation = .{};
            var body: [64]u8 = undefined;
            const response = value.transport.perform(.{
                .url = "http://127.0.0.1:1/v1/images/generations",
                .headers = &.{.{ .name = "Authorization", .value = "Bearer image", .sensitive = true }},
                .body = "{\"prompt\":\"x\"}",
                .connect_timeout_ms = 1000,
                .idle_timeout_ms = 1000,
                .source = "fixture-source",
            }, &cancellation, &body) catch |err| {
                try summary.print("image_http={s};", .{@errorName(err)});
                return;
            };
            try summary.print("image_http={d}:{s};", .{ response.status, response.body });
            switch (value.binding.output.commit_fn(value.binding.output.context, "PNGBYTES", .png, &cancellation)) {
                .saved => |receipt| try summary.print("image_saved={s};", .{receipt.path[0..receipt.path_len]}),
                .failed => |failure| try summary.print("image_failed={s};", .{@tagName(failure.code)}),
            }
        }
        if (video) |value| {
            var credential: [64]u8 = undefined;
            const count = value.credential.read_fn(value.credential.context, &credential) orelse 0;
            try summary.print("video_credential={s};", .{credential[0..count]});
            const Receiver = struct {
                got: [64]u8 = undefined,
                len: usize = 0,
                fn receive(receiver_context: *anyopaque, content_type: ?[]const u8, length: ?u64, reader: *std.Io.Reader) void {
                    const self: *@This() = @ptrCast(@alignCast(receiver_context));
                    _ = content_type;
                    _ = length;
                    self.len = reader.readSliceShort(&self.got) catch 0;
                }
            };
            var receiver: Receiver = .{};
            var cancellation: agent.ImageGenerationCancellation = .{};
            var body: [16]u8 = undefined;
            _ = value.transport.perform(.{
                .url = "http://127.0.0.1:1/v1/videos/1/content",
                .headers = &.{},
                .body = "",
                .method = .get,
                .stream = .{ .context = &receiver, .receive_fn = Receiver.receive },
                .connect_timeout_ms = 1000,
                .idle_timeout_ms = 1000,
                .source = "fixture-source",
            }, &cancellation, &body) catch |err| {
                try summary.print("video_stream={s};", .{@errorName(err)});
                return;
            };
            try summary.print("video_stream={s};", .{receiver.got[0..receiver.len]});
            var reader = std.Io.Reader.fixed(receiver.got[0..receiver.len]);
            switch (value.output.commit_fn(value.output.context, &reader, receiver.len, &cancellation)) {
                .saved => |receipt| try summary.print("video_saved={s}:{d};", .{ receipt.path[0..receipt.path_len], receipt.size_bytes }),
                .failed => |failure| try summary.print("video_failed={s};", .{@tagName(failure)}),
            }
        }
    }

    /// Hands what this half saw to the UI half as one more request.
    fn reportOver(transport: agent.CompletionTransport, text: []const u8) void {
        var cancellation: agent.ImageGenerationCancellation = .{};
        var body: [16]u8 = undefined;
        _ = transport.perform(.{
            .url = "http://127.0.0.1:1/report",
            .headers = &.{},
            .body = text,
            .connect_timeout_ms = 1000,
            .idle_timeout_ms = 1000,
            .source = "fixture-report",
        }, &cancellation, &body) catch {};
    }

    fn applyExercised(context: ?*anyopaque, input: *agent.McpRuntimeInput) (agent.Error || std.mem.Allocator.Error)!agent.McpConfigurationApplyOutcome {
        const runtime: *agent.Runtime = @ptrCast(@alignCast(context.?));
        for (input.members()) |member| exercise(member.transport());
        return runtime.applyMcpConfiguration(input);
    }

    fn exercise(transport: agent.McpTransport) void {
        const allocator = std.heap.c_allocator;
        const connection = switch (transport.open_fn(transport.context, .actual, .modern_2026_07_28, 1_000)) {
            .connection => |value| value,
            .failure => return,
        };
        defer transport.close_fn(connection);
        var echo_storage: [256]u8 = undefined;
        const echo = switch (transport.request_fn(connection, allocator, "first", 1_000, .{})) {
            .response => |response| echo: {
                defer if (response.body.len != 0) allocator.free(response.body);
                break :echo std.fmt.bufPrint(&echo_storage, "echo:{d}:{s}", .{ response.http_status, response.body }) catch "echo:overflow";
            },
            .failure => |failure| std.fmt.bufPrint(&echo_storage, "echo:failed:{s}", .{@tagName(failure)}) catch "echo:overflow",
        };
        report(transport, connection, echo);
        // The UI half scans for the secrets it configured; this half never
        // had them.
        reportOutcome(transport, connection, "secret", transport.request_fn(connection, allocator, "leak hunter2", 1_000, .{}));
        // Withdrawn by its caller from the start; the transport there sees it
        // and gives up.
        const withdrawn: agent.McpCancellation = .{ .is_cancelled_fn = always };
        reportOutcome(transport, connection, "withdrawn", (transport.tool_request_fn orelse transport.request_fn)(connection, allocator, "withdrawn", 60_000, withdrawn));
        _ = transport.notify_fn(connection, "notified", 1_000, .{});
        // As the connector reports a FATAL exchange, with the connection open.
        if (transport.connection_lost) |lost| lost.notify();
    }

    fn always(_: ?*const anyopaque) bool {
        return true;
    }

    fn reportOutcome(transport: agent.McpTransport, connection: *anyopaque, label: []const u8, outcome: agent.McpExchangeOutcome) void {
        var storage: [128]u8 = undefined;
        const text = switch (outcome) {
            .response => |response| text: {
                if (response.body.len != 0) std.heap.c_allocator.free(response.body);
                break :text std.fmt.bufPrint(&storage, "{s}:answered", .{label}) catch return;
            },
            .failure => |failure| std.fmt.bufPrint(&storage, "{s}:{s}", .{ label, @tagName(failure) }) catch return,
        };
        report(transport, connection, text);
    }

    fn report(transport: agent.McpTransport, connection: *anyopaque, text: []const u8) void {
        switch (transport.request_fn(connection, std.heap.c_allocator, text, 1_000, .{})) {
            .response => |response| if (response.body.len != 0) std.heap.c_allocator.free(response.body),
            .failure => {},
        }
    }

    fn shutdown(context: ?*anyopaque) void {
        const self: *FakeRuntime = @ptrCast(@alignCast(context.?));
        if (self.flags.hang_shutdown) {
            var never: std.Io.Event = .unset;
            never.waitUncancelable(lifecycle_fixture.fixtureIo());
        }
        self.runtime.?.shutdown() catch |err| {
            self.shutdown_error = err;
        };
    }
};

/// Serves the link by never reading it again: whatever the UI half writes
/// stays in the pipe until it is full.
const StopReading = struct {
    fn serve(_: ?*anyopaque, link: execution_mode.Link) execution_mode.Exit {
        while (true) std.Io.sleep(link.io, .fromSeconds(60), .awake) catch {};
    }
};

/// Opens the window once the test's file appears, and says so with a file
/// of its own.
fn watchStarveTrigger(window: *starvation.Starvation, io: std.Io, trigger: []const u8, duration_ms: u64, refusals: u64) void {
    while (true) {
        if (std.Io.Dir.accessAbsolute(io, trigger, .{})) break else |_| {}
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    if (refusals != 0)
        window.openForRefusals(refusals)
    else
        window.openFor(io, duration_ms) catch return;
    var path_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrint(&path_storage, "{s}.open", .{trigger})) |opened| {
        if (std.Io.Dir.createFileAbsolute(io, opened, .{})) |file| file.close(io) else |_| {}
    } else |_| {}
    window.finish();
}

extern "kernel32" fn GetProcessId(process: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.DWORD;

/// A process started the way a tool process is, standard handles inherited,
/// which outlives this one.
fn spawnGrandchild(io: std.Io, pid_path: []const u8) !void {
    var path_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try std.process.executablePath(io, &path_storage);
    const child = try std.process.spawn(io, .{
        .argv = &.{ path_storage[0..length], linger_flag },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
        .create_no_window = true,
    });
    const pid: u32 = switch (@import("builtin").os.tag) {
        .windows => GetProcessId(child.id.?),
        else => @intCast(child.id.?),
    };
    var text: [16]u8 = undefined;
    const file = try std.Io.Dir.createFileAbsolute(io, pid_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, try std.fmt.bufPrint(&text, "{d}", .{pid}));
}

/// The server's allocator under `--refuse-memory-after-open`: the C heap until
/// told to refuse, nothing at all afterwards.
const Refusing = struct {
    refusing: std.atomic.Value(bool) = .init(false),

    fn allocator(self: *Refusing) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Refusing = @ptrCast(@alignCast(context));
        if (self.refusing.load(.acquire)) return null;
        return std.heap.c_allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Refusing = @ptrCast(@alignCast(context));
        if (self.refusing.load(.acquire) and new_len > memory.len) return false;
        return std.heap.c_allocator.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Refusing = @ptrCast(@alignCast(context));
        if (self.refusing.load(.acquire) and new_len > memory.len) return null;
        return std.heap.c_allocator.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        std.heap.c_allocator.rawFree(memory, alignment, ret_addr);
    }
};
var refusing: Refusing = .{};

pub fn main(init: std.process.Init) !void {
    const flags = readFlags(init);
    logging.installExecution(init, @import("app_execution_host").processNumber(flags.session_id_floor));
    if (flags.log_http_failure) try exerciseFailedHttp(init.io);
    if (flags.linger) {
        std.Io.sleep(init.io, .fromSeconds(60), .awake) catch {};
        std.process.exit(0);
    }
    // Never stopped: whatever main does from here on ends the process.
    var hang_report: HangReport = .{ .io = init.io, .name = "the execution process" };
    if (flags.report_hang) try hang_report.start();
    if (flags.trace_turns) if (flags.data_root) |data_root| {
        const teller = try std.Thread.spawn(.{}, Traced.tellWhenAsked, .{ init.io, data_root });
        teller.detach();
    };
    if (flags.hang_before_hello_ms != 0)
        std.Io.sleep(init.io, .fromMilliseconds(@intCast(flags.hang_before_hello_ms)), .awake) catch {};
    const version = init.environ_map.get("METAWORK_EXEC_LINK_VERSION") orelse "fixture-0";
    const digest_text = init.environ_map.get("METAWORK_EXEC_LINK_DIGEST") orelse "11";
    var digest: [32]u8 = @splat(0);
    @memset(&digest, digest_text[0]);

    if (flags.data_root) |data_root| fault.install(init.io, .{
        .role = .execution,
        .directory = try std.fs.path.join(init.arena.allocator(), &.{ data_root, "faults" }),
        .identity = .{
            .version = version,
            .artifact_kind = fault_artifact_kind,
            .core_manifest_sha256 = digest,
            .core_abi_revision = fault_core_abi_revision,
        },
    }) catch |failure| std.log.warn("fixture fault capture unavailable: {s}", .{@errorName(failure)});

    lifecycle_fixture.use(std.heap.c_allocator, init.io);
    var fake: FakeRuntime = .{ .flags = flags, .io = init.io };
    if (@import("app_execution_host").sharedSessions(init.minimal.args, init.arena.allocator())) |shared| {
        fake.shared = shared;
    } else |err| switch (err) {
        error.InvalidSharedSessions => fake.refusal = .shared_sessions_arguments,
        error.OutOfMemory => return err,
    }
    // The link's allocations go through the window; the fake Core's do not.
    var window: starvation.Starvation = .{ .child = std.heap.c_allocator };
    if (flags.starve_trigger) |trigger| {
        starvation.process = &window;
        const watcher = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, watchStarveTrigger, .{ &window, init.io, trigger, flags.starve_ms, flags.starve_refusals });
        watcher.detach();
    }
    const server_options: execution_server.Options = .{
        .factory = fake.factory(),
        .log_sink = logging.sink(),
        .event_delay_ms = if (flags.slow_events) 200 else 0,
        .run_breadcrumbs = if (fault.isInstalled()) .{ .begin_fn = fault.beginRun, .finish_fn = fault.finishRun } else null,
        .refuse_call_thread = if (flags.starve_trigger != null) starvation.refuseThread else null,
    };

    const allocator = if (flags.starve_trigger != null)
        window.allocator()
    else if (flags.refuse_memory_after_open)
        refusing.allocator()
    else
        std.heap.c_allocator;
    const exit = execution_mode.run(init.io, allocator, .{
        .identity = .{
            .version = version,
            .core_manifest_sha256 = digest,
            .core_abi_revision = 28,
        },
        .message_limits = if (flags.large_messages) large_message_limits else message_limits,
        .queue_limits = .{},
        .server = if (flags.stop_reading)
            .{ .context = null, .serve_fn = StopReading.serve }
        else if (flags.with_runtime)
            execution_server.server(&server_options)
        else
            null,
    });
    if (flags.ignore_eof) while (true) {
        std.Io.sleep(init.io, .fromSeconds(1), .awake) catch {};
    };
    // The failed release case reads the warning from disk after exit.
    logging.finish(exit, logging.deadline(init.io, if (flags.fail_catalog_release) 5000 else 50));
    if (flags.expect_core_destroy) {
        const destroys = lifecycle_fixture.fake_core.runtime_destroyed;
        if (fake.shutdown_error) |err| {
            std.debug.print("Runtime.shutdown: {s}, Core destroys: {d}\n", .{ @errorName(err), destroys });
            return err;
        }
        if (destroys != 1) return error.ExpectedOneCoreDestroy;
    }
    if (flags.with_runtime) execution_server.hardExit(@intFromEnum(exit));
    std.process.exit(@intFromEnum(exit));
}

comptime {
    // The fixture must not drift from the entry it stands in for.
    std.debug.assert(@TypeOf(execution_mode.run) == fn (
        std.Io,
        std.mem.Allocator,
        execution_mode.Options,
    ) execution_mode.Exit);
    std.debug.assert(agent_link.revision > 0);
}

fn exerciseFailedHttp(io: std.Io) !void {
    const http = @import("metawork_http_transport");
    const Fetch = struct {
        fn run(op: *http.Operation) http.Error!void {
            const uri = std.Uri.parse("http://127.0.0.1:0/private-log-sentinel") catch unreachable;
            var req = try op.open(.GET, uri, .{});
            defer req.deinit();
            try req.send(null);
            _ = try req.receiveHead();
        }
    };
    var http_engine: http.Engine = undefined;
    http_engine.init(std.heap.c_allocator, io);
    http_engine.log_sink = logging.sink();
    defer http_engine.deinit();
    const result = http_engine.run(.{ .consumer = .completion, .isolation = .public, .budget = .{ .deadline = logging.deadline(io, 1000) } }, Fetch.run, .{});
    if (result.diagnostic == null) return error.ExpectedHttpFailure;
}
