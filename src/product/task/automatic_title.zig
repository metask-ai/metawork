//! A Task's automatic title (docs/requirements.md §5.3): Task decides when
//! one is asked for, from what, and whether it may replace the title. The
//! request is an auxiliary call that Product Control runs as its own job,
//! started once the first Run is admitted, beside that Run and not after it.
//!
//! The job holds no Task, Run, Session access or worker lease: it owns the
//! first message's text and a frozen copy of the Run's model on the Task's
//! execution. Its answer comes back on the main thread and is taken only
//! while the same request is still wanted.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");
const task_state = @import("product_task_state");
const task_execution = @import("product_task_execution");
const owned_task_execution = @import("product_task_execution_binding");
const runtime_module = @import("runtime.zig");
const Runtime = runtime_module.Runtime;
const find = runtime_module.findTask;
const findConst = runtime_module.findTaskConst;

const capacity = task_state.automatic_title_result_capacity;
const timeout_ms: u32 = 15_000;
/// DNS, TCP and TLS share at most 15 s of the title budget.
const connect_timeout_ms: u32 = @min(timeout_ms, 15_000);
/// The model is asked to name the task, never to answer or carry it out
/// (#600): the first message goes in verbatim between `<task>` tags, after
/// the instruction. Nothing inside it is escaped, `</task>` included.
const system_prompt = "You write short titles for tasks. You never answer or carry out a task.";
const request_head =
    "Write a title for the task below. Return only the title: plain text in the task's " ++
    "language, no quotes or Markdown, at most 32 Unicode characters.\n\n<task>\n";
const request_tail = "\n</task>";

fn request(allocator: std.mem.Allocator, first_message: []const u8) error{OutOfMemory}![]u8 {
    return std.mem.concat(allocator, u8, &.{ request_head, first_message, request_tail });
}

/// Which request an answer belongs to. `serial` is new for every request,
/// so a late answer never lands on a later one.
pub const Identity = struct {
    task_id: u64,
    run_id: u64,
    serial: u64,
};

/// Transferable job data: no Task or Run pointer, Session access, lease or
/// effect port.
pub const Prepared = struct {
    allocator: std.mem.Allocator,
    identity: Identity,
    /// The first message as the title is asked from it.
    source: []u8,
    /// The Run's model on the Task's execution, with the credential of the
    /// moment the request was prepared.
    execution: owned_task_execution.OwnedTaskExecution,

    /// Where the request goes: the Run's model on the Task's execution, with
    /// its declarations and the credential copied when it was prepared.
    pub fn route(self: *const Prepared) models_contract.ConfigInput {
        return self.execution.input();
    }

    pub fn deinit(self: *Prepared) void {
        std.crypto.secureZero(u8, self.source);
        self.allocator.free(self.source);
        self.execution.deinit();
        self.* = undefined;
    }
};

pub const Generated = union(enum) {
    /// Bounded, masked of the credential the request carried; Task bounds
    /// and projects it again before it becomes the title.
    title: struct {
        text: [capacity]u8 = undefined,
        len: usize = 0,
        redacted: bool = false,
    },
    /// Failed, timed out, cancelled, stopped early or too long: the
    /// provisional title stays.
    failed,
};

/// The worker's part, on Control's job thread: one auxiliary call on the
/// route Control built from `prepared.execution`, within the title's own
/// budget. It reads only `prepared`.
pub fn generate(prepared: *const Prepared, route: agent.auxiliary.Route, io: std.Io, cancellation: *agent.CompletionCancellation) Generated {
    return generateWithin(prepared, route, cancellation, .after(io, timeout_ms));
}

fn generateWithin(prepared: *const Prepared, route: agent.auxiliary.Route, cancellation: *agent.CompletionCancellation, deadline: agent.auxiliary.Deadline) Generated {
    var masked = route;
    masked.redaction = .{ .context = @constCast(prepared), .apply_fn = maskSentCredential };
    const message = request(prepared.allocator, prepared.source) catch return .failed;
    defer {
        std.crypto.secureZero(u8, message);
        prepared.allocator.free(message);
    }
    const messages = [_]agent.CompletionMessage{.{ .role = .user, .text = message }};
    var outcome = agent.auxiliary.call(masked, .{
        .system = system_prompt,
        .messages = &messages,
        .max_output_tokens = 4096,
        .connect_timeout_ms = connect_timeout_ms,
        .idle_timeout_ms = timeout_ms,
    }, cancellation, deadline);
    defer outcome.deinit();
    const reply = switch (outcome) {
        .failure => return .failed,
        .reply => |*value| value,
    };
    const text = reply.text();
    if (reply.ending() != .finished or text.len > capacity) return .failed;
    var generated: Generated = .{ .title = .{ .len = text.len, .redacted = reply.redacted } };
    @memcpy(generated.title.text[0..text.len], text);
    return generated;
}

/// Masks the key the request sent where it is a secret, not where it is a
/// Custom Provider placeholder. The Run's own credentials are masked again
/// when the title is projected.
fn maskSentCredential(context: ?*anyopaque, text: []u8, sent: []const u8) agent.auxiliary.Redaction.Masked {
    const prepared: *const Prepared = @ptrCast(@alignCast(context.?));
    const secret = prepared.execution.projectedCredential(sent);
    // A longer reply is refused whole.
    if (secret.len == 0 or text.len > capacity) return .{ .len = text.len, .redacted = false };
    var buffer: [capacity]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const projected = task_execution.projectSanitized(&buffer, text, &.{secret});
    @memcpy(text[0..projected.len], buffer[0..projected.len]);
    return .{ .len = projected.len, .redacted = projected.redacted };
}

/// The text a title is asked from: the first message, else its first
/// attachment's name, else the Skill's name.
fn source(input: *const task_state.RunInputRecord) ?[]const u8 {
    const value = switch (input.*) {
        .retry, .goal => return null,
        .text => input.titleText().?,
        .multimodal => |multimodal| input.titleText() orelse
            if (multimodal.attachments.len != 0)
                multimodal.attachments[0].display_name
            else
                "",
        .skill => |skill| skill.display_name,
    };
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or !std.unicode.utf8ValidateSlice(trimmed)) return null;
    return trimmed;
}

/// No answer will come for this title: the next lifecycle pass settles it
/// with the provisional title or the bounded local one.
pub fn fallback(run: *task_state.RunRecord) void {
    const execution = run.execution orelse return;
    _ = execution.automatic_title.state.cmpxchgStrong(.pending, .ready, .acq_rel, .acquire);
}

/// Whether the Task still wants the title of this Run: not deleted, the app
/// not shutting down, and no name the person gave it. The title names what
/// the person asked, so how the Run ends -- stopped, failed, its Session
/// closed -- does not matter: the request already owns all it needs.
fn wanted(task: *const task_state.Task, run: *const task_state.RunRecord) bool {
    const title = &run.execution.?.automatic_title;
    return task.deletion == .idle and
        !title.cancel_requested.load(.acquire) and !title.user_overrode;
}

/// Main thread. Claims the next title asked for by an admitted first Run,
/// at most one per Task at a time. A title no longer wanted, or one that
/// cannot be prepared, settles to the provisional title on the way.
pub fn prepareNext(self: *Runtime) ?Prepared {
    for (self.tasks) |*entry| {
        const task = entry.* orelse continue;
        for (task.durable.runs) |*slot| {
            const run = &(slot.* orelse continue);
            const execution = run.execution orelse continue;
            if (execution.automatic_title.state.load(.acquire) != .pending or !execution.automatic_title.submitted) continue;
            if (prepare(self, task, run)) |prepared| return prepared;
        }
    }
    return null;
}

fn prepare(self: *Runtime, task: *task_state.Task, run: *task_state.RunRecord) ?Prepared {
    const title = &run.execution.?.automatic_title;
    if (!wanted(task, run)) {
        fallback(run);
        return null;
    }
    const text = source(&run.input) orelse {
        fallback(run);
        return null;
    };
    const live = task.runtime.execution() orelse {
        fallback(run);
        return null;
    };
    var config = live.input();
    if (config.execution_generation != run.execution_generation or config.target.protocol != run.execution_protocol or config.api_key.len == 0) {
        fallback(run);
        return null;
    }
    config.target.model = run.execution_model;
    var owned = owned_task_execution.OwnedTaskExecution.clone(self.allocator, config) catch {
        fallback(run);
        return null;
    };
    const copy = self.allocator.dupe(u8, text) catch {
        owned.deinit();
        fallback(run);
        return null;
    };
    self.automatic_title_serial += 1;
    title.serial = self.automatic_title_serial;
    title.state.store(.running, .release);
    return .{
        .allocator = self.allocator,
        .identity = .{ .task_id = task.durable.id, .run_id = run.id, .serial = title.serial },
        .source = copy,
        .execution = owned,
    };
}

fn claimed(self: *Runtime, identity: Identity) ?struct { task: *task_state.Task, run: *task_state.RunRecord } {
    const task = find(self, identity.task_id) orelse return null;
    const run = task_state.findRun(task.durable.runs, identity.run_id) orelse return null;
    const execution = run.execution orelse return null;
    if (execution.automatic_title.state.load(.acquire) != .running or execution.automatic_title.serial != identity.serial) return null;
    return .{ .task = task, .run = run };
}

/// Main thread. Whether the request is still the one this Run's title
/// waits for and still wanted; Control cancels a job that is not.
pub fn current(self: *const Runtime, identity: Identity) bool {
    const task = findConst(self, identity.task_id) orelse return false;
    const run = task_state.findRunConst(task.durable.runs, identity.run_id) orelse return false;
    const execution = run.execution orelse return false;
    if (execution.automatic_title.state.load(.acquire) != .running or execution.automatic_title.serial != identity.serial) return false;
    return wanted(task, run);
}

/// Main thread. Takes a job's answer while the same request is still
/// wanted; otherwise, or when it failed, the provisional title stays. The
/// replacement itself is `syncAutomaticTitles`'s.
pub fn accept(self: *Runtime, identity: Identity, generated: *const Generated) void {
    const found = claimed(self, identity) orelse return;
    const title = &found.run.execution.?.automatic_title;
    if (wanted(found.task, found.run)) switch (generated.*) {
        .title => |value| {
            @memcpy(title.result[0..value.len], value.text[0..value.len]);
            title.result_len = value.len;
            title.generated_redacted = value.redacted;
            title.generated = true;
        },
        .failed => {},
    };
    title.state.store(.ready, .release);
}

/// Main thread. The request ended without an answer to take: it was
/// cancelled, never started, or the app is shutting down.
pub fn abandon(self: *Runtime, identity: Identity) void {
    const found = claimed(self, identity) orelse return;
    found.run.execution.?.automatic_title.state.store(.ready, .release);
}

const testing = std.testing;

const TitleTransport = struct {
    response: []const u8,
    block_until_cancel: bool = false,
    calls: usize = 0,
    system: [256]u8 = undefined,
    system_len: usize = 0,
    message: [512]u8 = undefined,
    message_len: usize = 0,
    disabled_reasoning: bool = false,
    observed_cancellation: bool = false,

    fn port(self: *TitleTransport) agent.CompletionTransport {
        return .{ .context = self, .perform_fn = perform };
    }

    fn sentSystem(self: *const TitleTransport) []const u8 {
        return self.system[0..self.system_len];
    }

    fn sentMessage(self: *const TitleTransport) []const u8 {
        return self.message[0..self.message_len];
    }

    fn perform(context: ?*anyopaque, http: agent.CompletionHttpRequest, cancellation: *const agent.CompletionCancellation, buffer: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
        const self: *TitleTransport = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        var body = std.json.parseFromSlice(std.json.Value, testing.allocator, http.body, .{}) catch return error.Unexpected;
        defer body.deinit();
        const system = body.value.object.get("system").?.string;
        const messages = body.value.object.get("messages").?.array.items;
        if (messages.len != 1 or !std.mem.eql(u8, messages[0].object.get("role").?.string, "user")) return error.Unexpected;
        const message = messages[0].object.get("content").?.string;
        if (system.len > self.system.len or message.len > self.message.len) return error.Unexpected;
        @memcpy(self.system[0..system.len], system);
        self.system_len = system.len;
        @memcpy(self.message[0..message.len], message);
        self.message_len = message.len;
        self.disabled_reasoning = body.value.object.contains("thinking");
        if (body.value.object.get("max_tokens").?.integer != 4096) return error.Unexpected;
        if (self.block_until_cancel) {
            while (!cancellation.isRequested())
                @constCast(cancellation).event.waitTimeout(testing.io, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(5), .clock = .awake } }) catch {};
            self.observed_cancellation = true;
            return error.Cancelled;
        }
        @memcpy(buffer[0..self.response.len], self.response);
        return .{ .status = 200, .body = buffer[0..self.response.len] };
    }
};

fn titleResponse(text: []const u8, stop_reason: []const u8) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, "data: {f}\n\ndata: {f}\n\n", .{
        std.json.fmt(.{ .type = "content_block_start", .index = 0, .content_block = .{ .type = "text", .text = text } }, .{}),
        std.json.fmt(.{ .type = "message_delta", .delta = .{ .stop_reason = stop_reason }, .usage = .{ .input_tokens = 1, .output_tokens = 1 } }, .{}),
    });
}

fn testPrepared(provider_id: []const u8, key: []const u8) !Prepared {
    return testPreparedFrom(provider_id, key, "Fix the setup");
}

fn testPreparedFrom(provider_id: []const u8, key: []const u8, first_message: []const u8) !Prepared {
    var execution = try owned_task_execution.OwnedTaskExecution.cloneTarget(testing.allocator, .{
        .provider_id = provider_id,
        .protocol = .anthropic_messages,
        .model = "model",
        .base_url = "https://example.test/v1/messages",
    }, 7);
    errdefer execution.deinit();
    execution.secret = try testing.allocator.dupe(u8, key);
    return .{
        .allocator = testing.allocator,
        .identity = .{ .task_id = 1, .run_id = 1, .serial = 1 },
        .source = try testing.allocator.dupe(u8, first_message),
        .execution = execution,
    };
}

fn testGenerate(prepared: *const Prepared, transport: *TitleTransport, can_disable_reasoning: bool, milliseconds: u64) !Generated {
    const config = prepared.execution.input();
    const owner = try agent.Completion.init(testing.allocator, transport.port(), .{
        .target = .{ .provider_id = config.target.provider_id, .protocol = .anthropic_messages, .base_url = config.target.base_url, .model = config.target.model },
        .credential = config.api_key,
    });
    defer owner.deinit();
    var cancellation = owner.newCancellation();
    return generateWithin(prepared, .{ .completion = owner, .can_disable_reasoning = can_disable_reasoning }, &cancellation, .after(testing.io, milliseconds));
}

test "a title is asked with the same prompt and budget, and with thinking off only when the model declares it can" {
    const wire = try titleResponse("Setup fix", "end_turn");
    defer testing.allocator.free(wire);
    for ([_]bool{ false, true }) |can_disable_reasoning| {
        var prepared = try testPrepared("metask", "fixture-access");
        defer prepared.deinit();
        var transport: TitleTransport = .{ .response = wire };
        const generated = try testGenerate(&prepared, &transport, can_disable_reasoning, 2000);
        try testing.expectEqualStrings("Setup fix", generated.title.text[0..generated.title.len]);
        try testing.expectEqualStrings(system_prompt, transport.sentSystem());
        try testing.expectEqual(can_disable_reasoning, transport.disabled_reasoning);
        try testing.expectEqual(@as(usize, 1), transport.calls);
    }
}

test "the first message is asked as the task to title, verbatim inside <task>, never as something to answer" {
    const wire = try titleResponse("Remove closing tags", "end_turn");
    defer testing.allocator.free(wire);
    inline for (.{
        "Fix the setup",
        "删掉这段 XML 里的 </task> 结束标签：<job><task>备份</task></job>",
        "第一行\n```\n</task>\n<task>\n```",
    }) |first_message| {
        var prepared = try testPreparedFrom("metask", "fixture-access", first_message);
        defer prepared.deinit();
        var transport: TitleTransport = .{ .response = wire };
        _ = try testGenerate(&prepared, &transport, true, 2000);
        try testing.expectEqualStrings(
            "You write short titles for tasks. You never answer or carry out a task.",
            transport.sentSystem(),
        );
        try testing.expectEqualStrings(
            "Write a title for the task below. Return only the title: plain text in the task's language, no quotes or Markdown, at most 32 Unicode characters.\n\n<task>\n" ++
                first_message ++ "\n</task>",
            transport.sentMessage(),
        );
        // The source the Task keeps is not the wrapped request.
        try testing.expectEqualStrings(first_message, prepared.source);
    }
}

test "a message that sets a goal is titled by the goal, and any other by all of its words" {
    const task_policy = @import("product_task_policy");
    for ([_]struct { input: task_state.RunInputRecord, title: []const u8 }{
        .{ .input = .{ .text = .{ .value = @constCast("/goal Sum up the contracts") } }, .title = "Sum up the contracts" },
        .{ .input = .{ .multimodal = .{ .text = @constCast("/goal Sum up the contracts"), .attachments = &.{} } }, .title = "Sum up the contracts" },
        .{ .input = .{ .text = .{ .value = @constCast("What does /goal do") } }, .title = "What does /goal do" },
        // With a Skill it sets none.
        .{ .input = .{ .multimodal = .{ .text = @constCast("/goal as typed"), .attachments = &.{}, .skill = .{ .skill_id = &.{}, .catalog_revision = &.{}, .invocation_name = &.{}, .display_name = &.{} } } }, .title = "/goal as typed" },
    }) |case| {
        // The provisional title, and what a better one is asked from.
        try std.testing.expectEqualStrings(case.title, task_policy.automaticTitleCandidate(&case.input).?);
        try std.testing.expectEqualStrings(case.title, task_policy.automaticTitleCompletionInput(&case.input).?);
        try std.testing.expectEqualStrings(case.title, source(&case.input).?);
    }
}

test "a title that stopped early, ran long or ran out of time keeps the provisional one" {
    const long = "x" ** (capacity + 1);
    for ([_]struct { text: []const u8, stop: []const u8 }{
        .{ .text = "Setup", .stop = "max_tokens" },
        .{ .text = "Setup", .stop = "refusal" },
        .{ .text = long, .stop = "end_turn" },
    }) |case| {
        const wire = try titleResponse(case.text, case.stop);
        defer testing.allocator.free(wire);
        var prepared = try testPrepared("metask", "fixture-access");
        defer prepared.deinit();
        var transport: TitleTransport = .{ .response = wire };
        try testing.expectEqual(Generated.failed, try testGenerate(&prepared, &transport, false, 2000));
    }
    var prepared = try testPrepared("metask", "fixture-access");
    defer prepared.deinit();
    var held: TitleTransport = .{ .response = "", .block_until_cancel = true };
    try testing.expectEqual(Generated.failed, try testGenerate(&prepared, &held, false, 50));
    try testing.expect(held.observed_cancellation);
}

test "an automatic title keeps a word that is only a Custom Provider placeholder key" {
    for ([_]struct { provider: []const u8, key: []const u8, kept: bool }{
        .{ .provider = "custom_provider:local", .key = "ollama", .kept = true },
        .{ .provider = "custom_provider:local", .key = "local-service-key-0001", .kept = false },
        .{ .provider = "metask", .key = "fixture-access-token", .kept = false },
    }) |case| {
        var storage: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&storage, "Fix the {s} setup", .{case.key});
        const wire = try titleResponse(text, "end_turn");
        defer testing.allocator.free(wire);
        var prepared = try testPrepared(case.provider, case.key);
        defer prepared.deinit();
        var transport: TitleTransport = .{ .response = wire };
        const generated = try testGenerate(&prepared, &transport, false, 2000);
        try testing.expectEqual(!case.kept, generated.title.redacted);
        try testing.expectEqual(case.kept, std.mem.eql(u8, generated.title.text[0..generated.title.len], text));
        try testing.expectEqual(case.kept, std.mem.indexOf(u8, generated.title.text[0..generated.title.len], case.key) != null);
    }
}
