//! Opt-in live-model evaluation of the automatic title (#600).
//!
//! Every sample is the production title request: `generateAutomaticTitle`
//! with its own prompt, 15 s deadline, 4096-token budget and the route
//! Control builds (`Prepared.route()`, reasoning off when the route declares
//! it can be). Its input is `policy.automaticTitleCompletionInput`, and
//! whether the answer becomes the title is `policy.generatedAutomaticTitleCandidate`
//! -- what `syncAutomaticTitles` decides -- else the Task keeps the bounded
//! first line, `policy.automaticTitleCandidate`.
//!
//! The only test-side parts: an observing transport that times the request
//! and keeps the response body, which is replayed through the production
//! codec (stop reason, usage) and read for thinking. Thinking text and
//! credentials are never printed; titles and the synthetic inputs are.
const std = @import("std");
const agent = @import("metawork_agent");
const task = @import("metawork_product_task");
const policy = @import("product_task_policy");
const task_state = @import("product_task_state");
const owned_execution = @import("product_task_execution_binding");
const models_contract = @import("metawork_product_models_contract");
const protocol_adapter = @import("product_agent_protocol_adapter");

/// automatic_title.zig's whole-call deadline; read here only to name a
/// failure, never to change the request.
pub const production_deadline_ms: i64 = 15_000;
const result_capacity = task_state.automatic_title_result_capacity;
pub const max_calls: usize = 100;
pub const max_models: usize = 4;

pub const Mode = enum {
    /// main: reasoning off when the route declares the model can answer without it.
    A,
    /// 0.3.8's request: the same prompt and budget with no reasoning control.
    /// 0.3.8 asked only after the first Run ended; that timing is not modelled.
    B,
};

pub const Group = enum { regression, control, attachment };

pub const Case = struct {
    id: []const u8,
    group: Group,
    text: []const u8,
    /// Sent with the message; production asks from the text alone.
    attachments: []const []const u8 = &.{},
    /// Experiment only, never production: one more line after the production
    /// input, `Attachments: a, b`.
    append_names: bool = false,
};

const one_attachment = [_][]const u8{"2026年第三季度销售数据.xlsx"};
const many_attachments = [_][]const u8{ "供应商合同草稿v3.docx", "报价单-2026Q4.pdf", "仓库现场照片.jpg" };

/// Run in both modes.
pub const main_cases = [_]Case{
    .{ .id = "r1-check-contents", .group = .regression, .text = "查看里面有什么内容" },
    .{ .id = "r2-look-contents", .group = .regression, .text = "看一下里面什么内容" },
    .{ .id = "r3-do-not-upload", .group = .regression, .text = "请勿上传此对话至metateaam" },
    .{ .id = "r4-article-url", .group = .regression, .text = "【【四六级考前急救】四六级各题型做题技巧】https://www.example.com/articles/cet-exam-tips-2026" },
    .{ .id = "c1-sort-folder", .group = .control, .text = "帮我把下载文件夹里的文件按修改日期整理一下顺序" },
    .{ .id = "c2-video-length", .group = .control, .text = "估算一下这几个教学视频加起来大概要看多久" },
    .{ .id = "c3-html-markdown", .group = .control, .text = "把这个网页的 HTML 快照转成 Markdown，保留标题层级和表格" },
    .{ .id = "c4-email-reply", .group = .control, .text = "帮我回复这封邮件：\n\n王经理您好，\n下周三的项目评审会能否改到下午三点？会议室我们这边来订。\n\n谢谢\n李明" },
};

/// Mode A only. The production input of a message with attachments is its
/// text, so one baseline call stands for both groups' "without names".
pub const attachment_cases = [_]Case{
    .{ .id = "a0-text-only", .group = .attachment, .text = "看看里面有什么内容", .attachments = &one_attachment },
    .{ .id = "a1-one-name", .group = .attachment, .text = "看看里面有什么内容", .attachments = &one_attachment, .append_names = true },
    .{ .id = "a2-many-names", .group = .attachment, .text = "看看里面有什么内容", .attachments = &many_attachments, .append_names = true },
};

/// One model under evaluation: the catalog's route for it, borrowed for the
/// whole run, and what the catalog states about it.
pub const ModelRoute = struct {
    config: models_contract.ConfigInput,
    /// The catalog's raw `capabilities.can_disable_reasoning`.
    catalog_can_disable_reasoning: ?bool,

    /// What Control passes: the route's own declaration.
    pub fn routeCanDisableReasoning(self: ModelRoute) bool {
        return self.config.target.declared().can_disable_reasoning;
    }

    /// B asks the same as A when the route cannot turn reasoning off.
    pub fn modeBDiffers(self: ModelRoute) bool {
        return self.routeCanDisableReasoning();
    }
};

pub fn plannedCalls(route: ModelRoute) struct { a: usize, b: usize } {
    return .{
        .a = main_cases.len + attachment_cases.len,
        .b = if (route.modeBDiffers()) main_cases.len else 0,
    };
}

/// The production input for a case, and the title the Task keeps when the
/// generated one is not taken.
pub const Input = struct {
    text: []u8,
    fallback: ?[]const u8,

    pub fn deinit(self: *Input, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        self.* = undefined;
    }
};

pub fn productionInput(allocator: std.mem.Allocator, case: Case) !Input {
    var records: [8]task_state.AttachmentRecord = undefined;
    std.debug.assert(case.attachments.len <= records.len);
    for (case.attachments, 0..) |name, index| records[index] = .{
        .kind = .file,
        .format = null,
        .display_name = @constCast(name),
        .size_bytes = 48 * 1024,
    };
    // Read-only below: both policy functions only borrow the record.
    const record: task_state.RunInputRecord = if (case.attachments.len == 0)
        .{ .text = .{ .value = @constCast(case.text) } }
    else
        .{ .multimodal = .{ .text = @constCast(case.text), .attachments = records[0..case.attachments.len] } };
    const asked = policy.automaticTitleCompletionInput(&record) orelse return error.NoTitleInput;
    const fallback = if (policy.automaticTitleCandidate(&record)) |line| policy.boundAutomaticTitle(line) else null;
    if (!case.append_names) return .{ .text = try allocator.dupe(u8, asked), .fallback = fallback };
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    try text.writer.print("{s}\nAttachments: ", .{asked});
    for (case.attachments, 0..) |name, index| {
        if (index != 0) try text.writer.writeAll(", ");
        try text.writer.writeAll(name);
    }
    return .{ .text = try text.toOwnedSlice(), .fallback = fallback };
}

/// Times the production transport and keeps the response body for the
/// replay and the thinking check. It changes nothing on the way.
pub const Observer = struct {
    inner: agent.CompletionTransport,
    allocator: std.mem.Allocator,
    io: std.Io,
    calls: usize = 0,
    status: ?u16 = null,
    transport_error: ?agent.CompletionTransportError = null,
    body: ?[]u8 = null,
    transport_ms: ?i64 = null,

    pub fn transport(self: *Observer) agent.CompletionTransport {
        return .{ .context = self, .perform_fn = perform, .signal_cancellation_fn = cancel };
    }

    pub fn deinit(self: *Observer) void {
        if (self.body) |bytes| self.allocator.free(bytes);
        self.* = undefined;
    }

    fn cancel(context: ?*anyopaque, cancellation: *agent.CompletionCancellation) void {
        const self: *Observer = @ptrCast(@alignCast(context.?));
        if (self.inner.signal_cancellation_fn) |signal| signal(self.inner.context, cancellation);
    }

    fn perform(context: ?*anyopaque, request: agent.CompletionHttpRequest, cancellation: *const agent.CompletionCancellation, output: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
        const self: *Observer = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        const started = std.Io.Clock.Timestamp.now(self.io, .awake);
        const response = self.inner.perform_fn(self.inner.context, request, cancellation, output) catch |err| {
            self.transport_ms = millisecondsSince(self.io, started);
            self.transport_error = err;
            return err;
        };
        self.transport_ms = millisecondsSince(self.io, started);
        self.status = response.status;
        if (self.body) |bytes| self.allocator.free(bytes);
        self.body = self.allocator.dupe(u8, response.body) catch null;
        return response;
    }
};

fn millisecondsSince(io: std.Io, started: std.Io.Clock.Timestamp) i64 {
    return started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
}

/// Reasoning the response carried: present or not, how much visible text
/// (counted, never kept) and the reasoning tokens a provider reports.
pub const Thinking = struct {
    present: bool = false,
    chars: usize = 0,
    tokens: ?u64 = null,
    /// A `<think>` block inside the answer text itself.
    inline_tag: bool = false,
};

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn stringLength(value: ?std.json.Value) usize {
    const found = value orelse return 0;
    return switch (found) {
        .string => |text| std.unicode.utf8CountCodepoints(text) catch text.len,
        else => 0,
    };
}

fn integer(value: ?std.json.Value) ?u64 {
    const found = value orelse return null;
    return switch (found) {
        .integer => |number| if (number >= 0) @intCast(number) else null,
        else => null,
    };
}

fn addTokens(thinking: *Thinking, tokens: ?u64) void {
    const value = tokens orelse return;
    thinking.tokens = (thinking.tokens orelse 0) + value;
}

/// Reads every protocol's reasoning shapes: Anthropic thinking blocks,
/// OpenAI Chat `reasoning_content`/`reasoning`, Responses reasoning items
/// and Gemini thought parts, plus each one's reasoning-token count.
pub fn inspectThinking(allocator: std.mem.Allocator, body: []const u8) ?Thinking {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return null;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return null;
    var result: Thinking = .{};
    if (field(root, "content")) |content| if (content == .array) for (content.array.items) |block| {
        const kind = field(block, "type") orelse continue;
        if (kind != .string) continue;
        if (std.mem.eql(u8, kind.string, "thinking")) {
            result.present = true;
            result.chars += stringLength(field(block, "thinking"));
        } else if (std.mem.eql(u8, kind.string, "redacted_thinking")) {
            result.present = true;
        } else if (std.mem.eql(u8, kind.string, "text")) {
            if (field(block, "text")) |text| if (text == .string and std.mem.indexOf(u8, text.string, "<think>") != null) {
                result.inline_tag = true;
            };
        }
    };
    if (field(root, "choices")) |choices| if (choices == .array and choices.array.items.len != 0) {
        const message = field(choices.array.items[0], "message") orelse std.json.Value{ .null = {} };
        for ([_][]const u8{ "reasoning_content", "reasoning" }) |name| {
            const length = stringLength(field(message, name));
            if (length != 0) {
                result.present = true;
                result.chars += length;
            }
        }
        if (field(message, "content")) |text| if (text == .string and std.mem.indexOf(u8, text.string, "<think>") != null) {
            result.inline_tag = true;
        };
    };
    if (field(root, "output")) |output| if (output == .array) for (output.array.items) |item| {
        const kind = field(item, "type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "reasoning")) continue;
        result.present = true;
        if (field(item, "summary")) |summary| if (summary == .array) for (summary.array.items) |part| {
            result.chars += stringLength(field(part, "text"));
        };
    };
    if (field(root, "candidates")) |candidates| if (candidates == .array and candidates.array.items.len != 0) {
        const parts = field(field(candidates.array.items[0], "content") orelse std.json.Value{ .null = {} }, "parts");
        if (parts) |items| if (items == .array) for (items.array.items) |part| {
            const thought = field(part, "thought") orelse continue;
            if (thought != .bool or !thought.bool) continue;
            result.present = true;
            result.chars += stringLength(field(part, "text"));
        };
    };
    const usage = field(root, "usage");
    if (usage) |value| {
        addTokens(&result, integer(field(field(value, "completion_tokens_details") orelse std.json.Value{ .null = {} }, "reasoning_tokens")));
        addTokens(&result, integer(field(field(value, "output_tokens_details") orelse std.json.Value{ .null = {} }, "reasoning_tokens")));
    }
    addTokens(&result, integer(field(field(root, "usageMetadata") orelse std.json.Value{ .null = {} }, "thoughtsTokenCount")));
    if ((result.tokens orelse 0) != 0 or result.chars != 0) result.present = true;
    return result;
}

/// Why the generated title was not taken: the Task keeps its provisional,
/// first-line title in every case.
pub const Failure = enum {
    /// DNS, connect, TLS, write or read failed before an answer.
    connect_failure,
    /// The 15 s deadline passed, with or without a late answer.
    timeout,
    /// HTTP status outside 2xx.
    rejected,
    /// The production codec refused the response.
    malformed,
    /// The answer ended without `end_turn`: output limit, refusal, filter.
    incomplete,
    /// More than the title's 512-byte result capacity.
    too_long,
    /// A finished answer with a line break.
    multiline,
    /// A control character or invalid UTF-8.
    illegal_characters,
    /// Blank after trimming.
    empty,
    /// None of the above fits what was observed.
    unexplained,
};

/// The production codec's reading of the body the request received.
pub const Replay = struct {
    stop_reason: ?agent.CompletionStopReason = null,
    output_tokens: ?u64 = null,
    input_tokens: ?u64 = null,
    text_bytes: ?usize = null,
    decode_failed: bool = false,
};

pub const Verdict = union(enum) {
    /// What becomes the title, before credential projection.
    adopted: []const u8,
    fallback: Failure,
};

/// A title the job returned, as `syncAutomaticTitles` judges it.
pub fn judgeGenerated(text: []const u8) Verdict {
    if (policy.generatedAutomaticTitleCandidate(text)) |title| return .{ .adopted = title };
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return .{ .fallback = .empty };
    if (std.mem.indexOfAny(u8, trimmed, "\r\n") != null) return .{ .fallback = .multiline };
    return .{ .fallback = .illegal_characters };
}

/// Why `generate` returned `.failed`, from what the transport saw. The
/// production decision is `generate`'s own; this only names it.
pub fn explainFailed(observer: *const Observer, replay: Replay, elapsed_ms: i64) Failure {
    if (observer.transport_error) |err| return if (err == error.Cancelled or elapsed_ms >= production_deadline_ms - 50)
        .timeout
    else
        .connect_failure;
    const status = observer.status orelse return if (elapsed_ms >= production_deadline_ms - 50) .timeout else .unexplained;
    if (status < 200 or status > 299) return .rejected;
    if (replay.decode_failed) return .malformed;
    if (replay.stop_reason) |stop| if (stop != .end_turn) return .incomplete;
    if ((replay.text_bytes orelse 0) > result_capacity) return .too_long;
    if (elapsed_ms >= production_deadline_ms - 50) return .timeout;
    return .unexplained;
}

const ReplayTransport = struct {
    status: u16,
    body: []const u8,

    fn transport(self: *ReplayTransport) agent.CompletionTransport {
        return .{ .context = self, .perform_fn = perform };
    }

    fn perform(context: ?*anyopaque, _: agent.CompletionHttpRequest, _: *const agent.CompletionCancellation, output: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
        const self: *ReplayTransport = @ptrCast(@alignCast(context.?));
        if (self.body.len > output.len) return error.ResponseTooLarge;
        @memcpy(output[0..self.body.len], self.body);
        return .{ .status = self.status, .body = output[0..self.body.len] };
    }
};

fn binding(config: models_contract.ConfigInput) agent.ModelBinding {
    return .{
        .target = .{
            .provider_id = config.target.provider_id,
            .protocol = protocol_adapter.toAgent(config.target.protocol),
            .base_url = config.target.base_url,
            .model = config.target.model,
        },
        .credential = config.api_key,
    };
}

/// Decodes the received body again with the production codec, offline, to
/// read its stop reason, usage and size. Keeps none of its text.
fn replayReceived(allocator: std.mem.Allocator, config: models_contract.ConfigInput, observer: *const Observer, preview: *Preview) Replay {
    const body = observer.body orelse return .{};
    const status = observer.status orelse return .{};
    if (status < 200 or status > 299) return .{};
    var source: ReplayTransport = .{ .status = status, .body = body };
    const owner = agent.Completion.init(allocator, source.transport(), binding(config)) catch return .{ .decode_failed = true };
    defer owner.deinit();
    var cancellation = owner.newCancellation();
    const messages = [_]agent.CompletionMessage{.{ .role = .user, .text = "replay" }};
    var outcome = owner.complete(.{ .messages = &messages, .max_output_tokens = 4096, .connect_timeout_ms = 1000, .idle_timeout_ms = 1000 }, &cancellation);
    switch (outcome) {
        .failure => return .{ .decode_failed = true },
        .result => |*result| {
            defer result.deinit();
            preview.capture(result.text, config.api_key);
            return .{
                .stop_reason = result.stop_reason,
                .output_tokens = result.usage.output_tokens,
                .input_tokens = result.usage.input_tokens,
                .text_bytes = result.text.len,
            };
        },
    }
}

/// A bounded copy of an answer that was not taken, for the report. Withheld
/// whole when it contains the credential the request carried.
pub const Preview = struct {
    bytes: [240]u8 = undefined,
    len: usize = 0,
    set: bool = false,
    withheld: bool = false,
    codepoints: usize = 0,
    lines: usize = 0,

    pub fn capture(self: *Preview, text: []const u8, credential: []const u8) void {
        self.set = true;
        self.codepoints = std.unicode.utf8CountCodepoints(text) catch text.len;
        self.lines = std.mem.count(u8, std.mem.trim(u8, text, " \t\r\n"), "\n") + 1;
        if (credential.len != 0 and std.mem.indexOf(u8, text, credential) != null) {
            self.withheld = true;
            self.len = 0;
            return;
        }
        var end = @min(text.len, self.bytes.len);
        // Never cut a UTF-8 sequence.
        while (end < text.len and end > 0 and (text[end] & 0xc0) == 0x80) end -= 1;
        @memcpy(self.bytes[0..end], text[0..end]);
        self.len = end;
    }

    pub fn shown(self: *const Preview) ?[]const u8 {
        if (!self.set or self.withheld) return null;
        return self.bytes[0..self.len];
    }
};

pub const Sample = struct {
    kind: []const u8 = "title_sample",
    index: usize,
    model: []const u8,
    protocol: []const u8,
    mode: Mode,
    reasoning_disabled: bool,
    case: []const u8,
    group: Group,
    input: []const u8,
    outcome: enum { adopted, fallback },
    title: ?[]const u8 = null,
    fallback_title: ?[]const u8 = null,
    failure: ?Failure = null,
    /// The adopted title is the first line the Task would keep anyway.
    echoes_source: ?bool = null,
    /// The adopted title was cut to 32 characters.
    truncated: ?bool = null,
    elapsed_ms: i64,
    transport_ms: ?i64 = null,
    http_status: ?u16 = null,
    transport_error: ?[]const u8 = null,
    stop_reason: ?agent.CompletionStopReason = null,
    output_tokens: ?u64 = null,
    input_tokens: ?u64 = null,
    thinking: ?bool = null,
    thinking_chars: ?usize = null,
    reasoning_tokens: ?u64 = null,
    inline_think_tag: ?bool = null,
    reply_codepoints: ?usize = null,
    reply_lines: ?usize = null,
    reply_preview: ?[]const u8 = null,
    reply_withheld: ?bool = null,
};

pub const Run = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    network: agent.CompletionTransport,
    stop: *const std.atomic.Value(bool),
    emit_context: *anyopaque,
    emit_fn: *const fn (*anyopaque, *const Sample) anyerror!void,
    serial: u64 = 0,

    /// One sample: the production title request and the production judgement.
    pub fn sample(self: *Run, route: ModelRoute, mode: Mode, case: Case) !SampleOutcome {
        var input = try productionInput(self.allocator, case);
        defer input.deinit(self.allocator);
        var execution = try owned_execution.OwnedTaskExecution.clone(self.allocator, route.config);
        var prepared: task.PreparedAutomaticTitle = .{
            .allocator = self.allocator,
            .identity = .{ .task_id = 1, .run_id = 1, .serial = self.serial + 1 },
            .source = self.allocator.dupe(u8, input.text) catch |err| {
                execution.deinit();
                return err;
            },
            .execution = execution,
        };
        defer prepared.deinit();
        self.serial += 1;
        // As Control's startAutomaticTitle: the route the prepared request
        // froze, and its own declaration.
        const config = prepared.route();
        const reasoning_disabled = switch (mode) {
            .A => config.target.declared().can_disable_reasoning,
            .B => false,
        };
        var observer: Observer = .{ .inner = self.network, .allocator = self.allocator, .io = self.io };
        defer observer.deinit();
        const owner = try agent.Completion.init(self.allocator, observer.transport(), binding(config));
        defer owner.deinit();
        var cancellation = owner.newCancellation();
        const started = std.Io.Clock.Timestamp.now(self.io, .awake);
        var generated = task.generateAutomaticTitle(&prepared, .{
            .completion = owner,
            .can_disable_reasoning = reasoning_disabled,
        }, self.io, &cancellation);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&generated));
        const elapsed_ms = millisecondsSince(self.io, started);

        var preview: Preview = .{};
        const replayed = replayReceived(self.allocator, config, &observer, &preview);
        const thinking = if (observer.body) |body| inspectThinking(self.allocator, body) else null;
        const verdict: Verdict = switch (generated) {
            .title => |*value| judgeGenerated(value.text[0..value.len]),
            .failed => .{ .fallback = explainFailed(&observer, replayed, elapsed_ms) },
        };
        var result: Sample = .{
            .index = self.serial,
            .model = config.target.model,
            .protocol = @tagName(config.target.protocol),
            .mode = mode,
            .reasoning_disabled = reasoning_disabled,
            .case = case.id,
            .group = case.group,
            .input = input.text,
            .outcome = if (verdict == .adopted) .adopted else .fallback,
            .fallback_title = input.fallback,
            .elapsed_ms = elapsed_ms,
            .transport_ms = observer.transport_ms,
            .http_status = observer.status,
            .transport_error = if (observer.transport_error) |err| @errorName(err) else null,
            .stop_reason = replayed.stop_reason,
            .output_tokens = replayed.output_tokens,
            .input_tokens = replayed.input_tokens,
            .thinking = if (thinking) |value| value.present else null,
            .thinking_chars = if (thinking) |value| value.chars else null,
            .reasoning_tokens = if (thinking) |value| value.tokens else null,
            .inline_think_tag = if (thinking) |value| value.inline_tag else null,
            .reply_codepoints = if (preview.set) preview.codepoints else null,
            .reply_lines = if (preview.set) preview.lines else null,
        };
        switch (verdict) {
            .adopted => |title| {
                result.title = title;
                const trimmed = std.mem.trim(u8, generated.title.text[0..generated.title.len], " \t\r\n");
                result.truncated = title.len < trimmed.len;
                result.echoes_source = if (input.fallback) |line| std.mem.eql(u8, line, title) else false;
            },
            .fallback => |failure| {
                result.failure = failure;
                result.reply_preview = preview.shown();
                result.reply_withheld = if (preview.set) preview.withheld else null;
            },
        }
        try self.emit_fn(self.emit_context, &result);
        return .{ .failure = if (verdict == .fallback) verdict.fallback else null, .status = observer.status };
    }
};

pub const SampleOutcome = struct { failure: ?Failure, status: ?u16 };

pub const Plan = struct {
    kind: []const u8 = "title_plan",
    revision: []const u8,
    models: usize,
    mode_a_calls: usize,
    mode_b_calls: usize,
    total_calls: usize,
    limit: usize = max_calls,
    note: []const u8 = "Each case runs once per model and mode, in order, never concurrently. B is skipped where the route cannot turn reasoning off: its request would equal A's. B models 0.3.8's request only, not its timing (after the first Run ended).",
};

pub fn plan(routes: []const ModelRoute, revision: []const u8) Plan {
    var a: usize = 0;
    var b: usize = 0;
    for (routes) |route| {
        const counts = plannedCalls(route);
        a += counts.a;
        b += counts.b;
    }
    return .{ .revision = revision, .models = routes.len, .mode_a_calls = a, .mode_b_calls = b, .total_calls = a + b };
}

/// Every model, A then B, then the attachment experiment, one call at a
/// time. An authorization refusal stops the run; any other failure is a
/// sample and the run goes on.
pub fn runAll(self: *Run, routes: []const ModelRoute) !void {
    for (routes) |route| {
        for ([_]Mode{ .A, .B }) |mode| {
            if (mode == .B and !route.modeBDiffers()) continue;
            for (main_cases) |case| try step(self, route, mode, case);
        }
        for (attachment_cases) |case| try step(self, route, .A, case);
    }
}

fn step(self: *Run, route: ModelRoute, mode: Mode, case: Case) !void {
    if (self.stop.load(.acquire)) return error.Cancelled;
    const outcome = try self.sample(route, mode, case);
    if (outcome.status) |status| if (status == 401 or status == 403) return error.AuthorizationRejected;
}

const testing = std.testing;

test "the production input drops attachment names, and the experiment appends them on one more line" {
    var plain = try productionInput(testing.allocator, attachment_cases[0]);
    defer plain.deinit(testing.allocator);
    try testing.expectEqualStrings("看看里面有什么内容", plain.text);
    try testing.expectEqualStrings("看看里面有什么内容", plain.fallback.?);
    var many = try productionInput(testing.allocator, attachment_cases[2]);
    defer many.deinit(testing.allocator);
    try testing.expectEqualStrings("看看里面有什么内容\nAttachments: 供应商合同草稿v3.docx, 报价单-2026Q4.pdf, 仓库现场照片.jpg", many.text);
    var email = try productionInput(testing.allocator, main_cases[7]);
    defer email.deinit(testing.allocator);
    try testing.expectEqualStrings("帮我回复这封邮件：", email.fallback.?);
}

test "a returned title is judged as the Task judges it" {
    try testing.expectEqualStrings("整理下载文件夹", judgeGenerated("  整理下载文件夹\n").adopted);
    try testing.expectEqual(Failure.multiline, judgeGenerated("标题\n解释").fallback);
    try testing.expectEqual(Failure.empty, judgeGenerated(" \n ").fallback);
    try testing.expectEqual(Failure.illegal_characters, judgeGenerated("标题\t说明").fallback);
    const long = "一二三四五六七八九十" ** 4;
    try testing.expectEqual(@as(usize, 32), try std.unicode.utf8CountCodepoints(judgeGenerated(long).adopted));
}

test "thinking is read from each protocol's shape without keeping it" {
    const cases = [_]struct { body: []const u8, present: bool, chars: usize, tokens: ?u64 }{
        .{ .body = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"abc\"},{\"type\":\"text\",\"text\":\"t\"}],\"usage\":{\"output_tokens\":9}}", .present = true, .chars = 3, .tokens = null },
        .{ .body = "{\"choices\":[{\"message\":{\"content\":\"t\",\"reasoning_content\":\"想一想\"}}],\"usage\":{\"completion_tokens_details\":{\"reasoning_tokens\":12}}}", .present = true, .chars = 3, .tokens = 12 },
        .{ .body = "{\"output\":[{\"type\":\"reasoning\",\"summary\":[]},{\"type\":\"message\"}],\"usage\":{\"output_tokens_details\":{\"reasoning_tokens\":0}}}", .present = true, .chars = 0, .tokens = 0 },
        .{ .body = "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hm\",\"thought\":true},{\"text\":\"t\"}]}}],\"usageMetadata\":{\"thoughtsTokenCount\":5}}", .present = true, .chars = 2, .tokens = 5 },
        .{ .body = "{\"choices\":[{\"message\":{\"content\":\"t\"}}],\"usage\":{\"completion_tokens_details\":{\"reasoning_tokens\":0}}}", .present = false, .chars = 0, .tokens = 0 },
    };
    for (cases) |case| {
        const found = inspectThinking(testing.allocator, case.body).?;
        try testing.expectEqual(case.present, found.present);
        try testing.expectEqual(case.chars, found.chars);
        try testing.expectEqual(case.tokens, found.tokens);
    }
    try testing.expect(inspectThinking(testing.allocator, "{\"choices\":[{\"message\":{\"content\":\"<think>x</think>\\nt\"}}]}").?.inline_tag);
    try testing.expect(inspectThinking(testing.allocator, "not json") == null);
}

const FakeProvider = struct {
    status: u16 = 200,
    body: []const u8 = "",
    fail: ?agent.CompletionTransportError = null,
    calls: usize = 0,
    thinking_disabled: bool = false,

    fn transport(self: *FakeProvider) agent.CompletionTransport {
        return .{ .context = self, .perform_fn = perform };
    }

    fn perform(context: ?*anyopaque, request: agent.CompletionHttpRequest, _: *const agent.CompletionCancellation, output: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
        const self: *FakeProvider = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        self.thinking_disabled = std.mem.indexOf(u8, request.body, "\"thinking\":{\"type\":\"disabled\"}") != null;
        if (self.fail) |err| return err;
        @memcpy(output[0..self.body.len], self.body);
        return .{ .status = self.status, .body = output[0..self.body.len] };
    }
};

const Collected = struct {
    samples: [8]struct { failure: ?Failure, title: [64]u8, title_len: usize, thinking: ?bool, output_tokens: ?u64, reasoning_disabled: bool } = undefined,
    count: usize = 0,

    fn emit(context: *anyopaque, value: *const Sample) anyerror!void {
        const self: *Collected = @ptrCast(@alignCast(context));
        const entry = &self.samples[self.count];
        entry.failure = value.failure;
        entry.title_len = if (value.title) |title| title.len else 0;
        if (value.title) |title| @memcpy(entry.title[0..title.len], title);
        entry.thinking = value.thinking;
        entry.output_tokens = value.output_tokens;
        entry.reasoning_disabled = value.reasoning_disabled;
        self.count += 1;
    }
};

fn fixtureRoute(can_disable_reasoning: bool) ModelRoute {
    const S = struct {
        const enabled = [_]models_contract.ModelDeclaration{.{ .model = "fixture-model", .facts = .{ .can_disable_reasoning = true, .max_output_tokens = 8192 } }};
        const disabled = [_]models_contract.ModelDeclaration{.{ .model = "fixture-model", .facts = .{ .can_disable_reasoning = false, .max_output_tokens = 8192 } }};
    };
    return .{
        .config = .{
            .target = .{
                .model_declarations = if (can_disable_reasoning) &S.enabled else &S.disabled,
                .provider_id = "metask",
                .protocol = .anthropic_messages,
                .model = "fixture-model",
                .base_url = "https://example.test/v1/messages",
            },
            .api_key = "fixture-access",
            .execution_generation = 1,
        },
        .catalog_can_disable_reasoning = can_disable_reasoning,
    };
}

test "a sample asks through the production request and names why a title was not taken" {
    const stop: std.atomic.Value(bool) = .init(false);
    const cases = [_]struct { body: []const u8, fail: ?agent.CompletionTransportError = null, failure: ?Failure, title: []const u8 = "" }{
        .{ .body = "{\"type\":\"message\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"x\"},{\"type\":\"text\",\"text\":\"查看文件内容\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":30,\"output_tokens\":7}}", .failure = null, .title = "查看文件内容" },
        .{ .body = "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"标题\\n说明\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":30,\"output_tokens\":7}}", .failure = .multiline },
        .{ .body = "{\"type\":\"message\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"x\"}],\"stop_reason\":\"max_tokens\",\"usage\":{\"input_tokens\":30,\"output_tokens\":4096}}", .failure = .incomplete },
        .{ .body = "", .fail = error.ConnectFailed, .failure = .connect_failure },
    };
    for ([_]bool{ true, false }) |declared| for (cases) |case| {
        var provider: FakeProvider = .{ .body = case.body, .fail = case.fail };
        var collected: Collected = .{};
        var run: Run = .{ .allocator = testing.allocator, .io = testing.io, .network = provider.transport(), .stop = &stop, .emit_context = &collected, .emit_fn = Collected.emit };
        _ = try run.sample(fixtureRoute(declared), .A, main_cases[0]);
        try testing.expectEqual(declared, provider.thinking_disabled);
        _ = try run.sample(fixtureRoute(declared), .B, main_cases[0]);
        try testing.expect(!provider.thinking_disabled);
        try testing.expectEqual(@as(usize, 2), provider.calls);
        try testing.expectEqual(declared, collected.samples[0].reasoning_disabled);
        try testing.expect(!collected.samples[1].reasoning_disabled);
        for (collected.samples[0..2]) |entry| {
            try testing.expectEqual(case.failure, entry.failure);
            try testing.expectEqualStrings(case.title, entry.title[0..entry.title_len]);
        }
    };
}

test "the plan skips B where it would repeat A and stays within the call limit" {
    const routes = [_]ModelRoute{ fixtureRoute(true), fixtureRoute(false), fixtureRoute(true), fixtureRoute(true) };
    const counted = plan(&routes, "rev");
    try testing.expectEqual(@as(usize, 4 * (main_cases.len + attachment_cases.len)), counted.mode_a_calls);
    try testing.expectEqual(@as(usize, 3 * main_cases.len), counted.mode_b_calls);
    try testing.expect(counted.total_calls <= max_calls);
}
