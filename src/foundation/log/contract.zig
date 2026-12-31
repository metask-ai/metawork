const std = @import("std");
const http = @import("metawork_http_contract");

pub const Level = enum { @"error", warn, info, debug };
pub const Origin = enum { internal, external_service, environment, user, unknown };
pub const Store = enum { history, checkpoints, attachments, file_changes, schedules, skills, models, mcp_configuration, workbench_config, inbox, settings, drafts, memory, web_sites };
pub const Process = enum { ui, execution, renderer, launch };
pub const Session = [16]u8;
pub const max_line = 4096;

// All on-disk event names are registered here.
pub const Event = enum {
    @"log.header",
    @"log.dropped",
    @"renderer.error",
    @"bridge.display_language",
    @"bridge.connected",
    @"bridge.disconnected",
    @"bridge.command_failed",
    @"bridge.wake_schedule_failed",
    @"workspace.open_failed",
    @"workspace.operation_failed",
    @"file.operation_failed",
    @"app.started",
    @"inbox.state_changed",
    @"inbox.request_rejected",
    @"inbox.request_failed",
    @"inbox.cache_failed",
    @"inbox.event_discarded",
    @"knowledge.request_failed",
    @"knowledge.upload_finished",
    @"update.state",
    @"update.installed",
    @"update.install_failed",
    @"app.previous_exit_unclean",
    @"app.fault_capture_unavailable",
    @"app.office_skill_unavailable",
    @"app.identity_migration",
    @"app.shared_sessions_resolved",
    @"component.state_changed",
    @"component.retired",
    @"component.requested",
    @"component.unavailable",
    @"office.request_refused",
    @"feedback.upload_finished",
    @"feedback.archive_finished",
    @"account.state_changed",
    @"account.attempt_finished",
    @"account.credential_rejected",
    @"account.revoke_failed",
    @"account.operation_failed",
    @"models.catalog_refreshed",
    @"models.source_changed",
    @"models.operation_failed",
    @"schedule.occurrence",
    @"schedule.deferred",
    @"schedule.needs_attention",
    @"schedule.completed",
    @"schedule.persistence_blocked",
    @"storage.opened",
    @"storage.quarantined",
    @"task.history_invariant_rejected",
    @"task.history_commit_slow",
    @"attachment.cleanup_incomplete",
    @"attachment.operation_failed",
    @"storage.open_failed",
    @"storage.health_changed",
    @"storage.recovery_failed",
    @"storage.cleanup_failed",
    @"storage.upgrade_failed",
    @"settings.operation_failed",
    @"web_site.serving",
    @"web_site.stopped",
    @"web_site.address_changed",
    @"web_site.start_failed",
    @"skill.builtin_unavailable",
    @"skill.operation_failed",
    @"mcp.server_state_changed",
    @"mcp.operation_failed",
    @"mcp.refresh_paused",
    @"mcp.refresh_stats",
    @"mcp.authorization_finished",
    @"mcp.apply_finished",
    @"mcp.process_failed",
    @"mcp.process_close_timed_out",
    @"mcp.process_close_wait_failed",
    @"mcp.process_observation_unavailable",
    @"mcp.connection_lost",
    @"mcp.connection_restored",
    @"mcp.connection_recovery_stopped",
    @"mcp.connection_observation_unavailable",
    @"mcp.connection_test_finished",
    @"mcp.server_added",
    @"mcp.server_removed",
    @"mcp.server_disabled",
    @"mcp.server_enabled",
    @"run.started",
    @"run.context_compacted",
    @"run.stop_requested",
    @"run.phase_slow",
    @"run.in_progress",
    @"run.output_rename_capacity_timeout",
    @"run.background_commands_stopped",
    @"task.runs_interrupted_on_load",
    @"task.history_restored",
    @"task.rewind_position_rejected",
    @"task.instructions_update_failed",
    @"instructions.operation_failed",
    @"memory.operation_failed",
    @"task.reasoning_effort_update_failed",
    @"task.event_rejection",
    @"control.late_terminal_event",
    @"run.finished",
    @"run.budget_limit",
    @"task.checkpoint_limit",
    @"task.shared_copy_degraded",
    @"run.finished_model_error",
    @"permission.review_finished",
    @"permission.answered",
    @"task.create_rejected",
    @"task.command_rejected",
    @"task.session_close_failed",
    @"task.delete_failed",
    @"task.approval_change_failed",
    @"input.rejected",
    @"input.waiting",
    @"input.insert_requested",
    @"input.interrupt_requested",
    @"input.withdrawn",
    @"input.stopped",
    @"input.deleted",
    @"input.failed",
    @"task.compact_finished",
    @"task.recovery_started",
    @"task.recovery_finished",
    @"task.approval_steps_exhausted",
    @"task.sharing_action_unhandled",
    @"task.shared_copy_unsaved",
    @"task.shared_look_slow",
    @"app.exited",
    @"app.shutdown_received",
    @"app.instance_handoff",
    @"app.launch_result",
    @"app.tray_command",
    @"app.notification",
    @"app.webview_process_gone",
    @"app.web_page_process_gone",
    @"app.webview_recovery_dialog",
    @"app.webview_manual_reload",
    @"app.window_created",
    @"app.window_closed",
    @"app.activation_changed",
    @"app.webview_engine",
    @"execution.catalog_release_failed",
    @"execution.lost",
    @"execution.started",
    @"execution.start_failed",
    @"execution.reaped",
    @"execution.start_held",
    @"execution.start_deferred",
    @"execution.start_resumed",
    @"execution.starts_paused",
    @"execution.restart_requested",
    @"execution.resource_failure_reported",
    @"execution.start_refused",
    @"execution.sessions_abandoned",
    @"execution.exiting",
    @"execution.shortage_ended",
    @"execution.serving",
    @"execution.mcp_replay_failed",
    @"execution.fault_reported",
    @"execution.fault_capture_unavailable",
    @"agent.runtime_create_failed",
    @"agent.runtime_shutdown_failed",
    @"agent.write_rules_not_carried",
    @"agent.observation_dropped",
    @"app.timer_gap",
    @"host_tool.failed",
    @"host_tool.image_saved",
    @"http.request_failed",
    @"http.stats",
    @"http.connections_retired",
    @"http.ca_rescan_failed",

    pub fn producer(self: Event, writer: Process) Process {
        return switch (self) {
            .@"renderer.error" => .renderer,
            else => writer,
        };
    }
};

fn validWord(word: []const u8) bool {
    if (word.len == 0 or !std.ascii.isLower(word[0]) or word[word.len - 1] == '_') return false;
    for (word) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') return false;
    return true;
}

comptime {
    @setEvalBranchQuota(128 * std.meta.fields(Event).len);
    for (std.enums.values(Event)) |event| {
        var parts = std.mem.splitScalar(u8, @tagName(event), '.');
        if (!validWord(parts.next().?) or !validWord(parts.next() orelse "") or parts.next() != null)
            @compileError("invalid registered log event");
    }
}

// Comptime text is carried by its type. A pointer to a runtime array (even
// a const pointer with exactly the same type as a literal) cannot enter here.
pub fn literal(comptime value: []const u8) Literal(value) {
    return .{};
}

fn Literal(comptime value: []const u8) type {
    return struct {
        pub const log_literal = value;
    };
}

// A validated field cannot be initialized with a raw byte slice. Only
// constructors below create this representation from text of known provenance.
const CheckedText = struct {
    const Byte = enum(u8) { _ };
    encoded: []const Byte,

    fn init(text: []const u8) CheckedText {
        return .{ .encoded = @ptrCast(text) };
    }

    fn bytes(self: CheckedText) []const u8 {
        return @ptrCast(self.encoded);
    }
};

pub const Version = struct {
    value: CheckedText,
    pub fn init(value: []const u8) ?Version {
        if (value.len == 0 or value.len > 96 or !std.ascii.isDigit(value[0])) return null;
        for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '+') return null;
        return .{ .value = .init(value) };
    }
};

pub const LanguageTag = struct {
    value: CheckedText,
    pub const max_bytes = 35;

    pub fn init(text: []const u8) LanguageTag {
        return .{ .value = .init(if (wellFormed(text)) text else "invalid") };
    }

    pub fn bytes(self: LanguageTag) []const u8 {
        return self.value.bytes();
    }

    fn alphabetic(s: []const u8) bool {
        for (s) |c| if (!std.ascii.isAlphabetic(c)) return false;
        return true;
    }

    // RFC 5646 section 2.1. Validate syntax without a registry lookup.
    fn wellFormed(text: []const u8) bool {
        if (text.len == 0 or text.len > max_bytes) return false;
        var parts: [(max_bytes + 1) / 2][]const u8 = undefined;
        var count: usize = 0;
        var split = std.mem.splitScalar(u8, text, '-');
        while (split.next()) |part| {
            if (part.len == 0 or part.len > 8) return false;
            for (part) |c| if (!std.ascii.isAlphanumeric(c)) return false;
            parts[count] = part;
            count += 1;
        }
        const primary = parts[0];
        if (std.ascii.eqlIgnoreCase(primary, "x")) return count > 1;
        // Irregular grandfathered tags are the exceptions to the grammar below.
        for ([_][]const u8{ "en-GB-oed", "i-ami", "i-bnn", "i-default", "i-enochian", "i-hak", "i-klingon", "i-lux", "i-mingo", "i-navajo", "i-pwn", "i-tao", "i-tay", "i-tsu", "sgn-BE-FR", "sgn-BE-NL", "sgn-CH-DE" }) |tag|
            if (std.ascii.eqlIgnoreCase(tag, text)) return true;
        if (primary.len < 2 or !alphabetic(primary)) return false;
        var i: usize = 1;
        if (primary.len <= 3) {
            while (i < count and i <= 3 and parts[i].len == 3 and alphabetic(parts[i])) i += 1;
        }
        if (i < count and parts[i].len == 4 and alphabetic(parts[i])) i += 1;
        if (i < count) {
            const region = parts[i];
            if ((region.len == 2 and alphabetic(region)) or (region.len == 3 and
                std.ascii.isDigit(region[0]) and std.ascii.isDigit(region[1]) and std.ascii.isDigit(region[2]))) i += 1;
        }
        const first_variant = i;
        while (i < count and (parts[i].len >= 5 or (parts[i].len == 4 and std.ascii.isDigit(parts[i][0])))) : (i += 1) {
            for (parts[first_variant..i]) |prior| if (std.ascii.eqlIgnoreCase(prior, parts[i])) return false;
        }
        var extensions = std.StaticBitSet(128).initEmpty();
        while (i < count) {
            const singleton = parts[i];
            if (singleton.len != 1) return false;
            const key = std.ascii.toLower(singleton[0]);
            i += 1;
            if (key == 'x') return i < count;
            if (extensions.isSet(key) or i == count or parts[i].len == 1) return false;
            extensions.set(key);
            while (i < count and parts[i].len > 1) i += 1;
        }
        return true;
    }
};

fn lowerHex(value: []const u8) bool {
    for (value) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// A send attempt's diagnostic identity. Generate it independently of the
/// caller's idempotency key, which is only for the service.
pub const InboxRequestId = struct {
    uuid: [16]u8,

    pub fn generate(io: std.Io) InboxRequestId {
        var id: InboxRequestId = undefined;
        io.random(&id.uuid);
        id.uuid[6] = (id.uuid[6] & 0x0f) | 0x40;
        id.uuid[8] = (id.uuid[8] & 0x3f) | 0x80;
        return id;
    }

    fn text(self: InboxRequestId) [36]u8 {
        const hex = std.fmt.bytesToHex(self.uuid, .lower);
        return (hex[0..8] ++ "-" ++ hex[8..12] ++ "-" ++ hex[12..16] ++ "-" ++ hex[16..20] ++ "-" ++ hex[20..32]).*;
    }
};

pub const OpaqueId = struct {
    value: CheckedText,

    pub fn mcpServer(id: []const u8) ?OpaqueId {
        const prefix = "mcp-";
        if (id.len != prefix.len + 20 or !std.mem.startsWith(u8, id, prefix) or
            !lowerHex(id[prefix.len..])) return null;
        return .{ .value = .init(id) };
    }
};

pub const BuildCommit = struct {
    value: CheckedText,

    pub fn init(value: []const u8) ?BuildCommit {
        if (value.len < 7 or value.len > 40 or !lowerHex(value)) return null;
        return .{ .value = .init(value) };
    }
};

// The logical bundle filename omits its content hash. A wire value can only
// identify a shipped chunk or a known development entry point.
pub const RendererLocation = struct {
    file: enum { main, index, @"index.dom", @"react-dom", @"syntax-highlight", @"server.browser", @"office-preview", @"rolldown-runtime", @"bootstrap.ts", @"main.tsx", @"App.tsx" },
    line: u32,
    column: u32,
};

/// Only the Host-projected model error, never an HTTP body. Keep the
/// explanatory prefix before interpolated arguments, links or credentials.
pub const ModelErrorMessage = struct {
    value: CheckedText,
    redacted: bool,
    truncated: bool,

    pub fn init(message: []const u8) ?ModelErrorMessage {
        if (!std.unicode.utf8ValidateSlice(message)) return null;
        const text = std.mem.trim(u8, message, " \t\r\n");
        const end = std.mem.indexOfAny(u8, text, ":\r\n=\"'({[") orelse text.len;
        var prefix = std.mem.trimEnd(u8, text[0..end], " ");
        if (std.mem.indexOf(u8, prefix, ". ")) |stop| prefix = prefix[0 .. stop + 1];
        if (std.mem.indexOf(u8, prefix, "：")) |stop| prefix = prefix[0..stop];
        if (prefix.len == 0) return null;
        var words = std.mem.tokenizeAny(u8, prefix, " ,");
        var digits: usize = 0;
        while (words.next()) |word| {
            const part = std.mem.trimEnd(u8, word, ".");
            if (part.len == 0 or std.mem.indexOfAny(u8, part, "/\\@._-+*?&%#<>") != null) return null;
            for ([_][]const u8{ "bearer", "authorization", "password", "secret", "apikey", "cookie", "credential", "eyJ", "AKIA", "localhost", "http", "prompt", "username", "密码", "密钥", "令牌" }) |marker| {
                if (std.ascii.startsWithIgnoreCase(part, marker)) return null;
            }
            if (std.ascii.eqlIgnoreCase(part, "token") or std.ascii.eqlIgnoreCase(part, "key")) break;
            for (part) |c| {
                if (std.ascii.isDigit(c)) digits += 1;
                if (digits > 6) return null;
            }
            if (part.len >= 24 and std.ascii.isAscii(part[0]) and std.ascii.isAscii(part[part.len - 1])) return null;
        }
        prefix = prefix[0..words.index];
        const bounded = RendererText.init(prefix) orelse return null;
        return .{ .value = bounded.value, .redacted = prefix.len != text.len, .truncated = bounded.truncated };
    }
};

pub const RendererText = struct {
    value: CheckedText,
    truncated: bool,

    pub fn init(message: []const u8) ?RendererText {
        const view = std.unicode.Utf8View.init(message) catch return null;
        var it = view.iterator();
        var end: usize = 0;
        while (it.nextCodepoint()) |codepoint| {
            if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f)) return null;
            if (it.i <= 512) end = it.i;
        }
        return .{ .value = .init(message[0..end]), .truncated = end < message.len };
    }
};

pub const Model = struct {
    id: CheckedText,
    protocol: CheckedText,
    pub fn init(id: []const u8, protocol: anytype) ?Model {
        if (!validId(id, true)) return null;
        return .{ .id = .init(id), .protocol = .init(@tagName(protocol)) };
    }
};

pub const RequestId = struct {
    // Response headers can expire before an owner settles on another thread.
    encoded: [256]CheckedText.Byte,
    len: u16,

    pub fn bytes(self: *const RequestId) []const u8 {
        return @ptrCast(self.encoded[0..self.len]);
    }

    pub fn init(value: []const u8) ?RequestId {
        if (!validId(value, false)) return null;
        var id: RequestId = .{ .encoded = undefined, .len = @intCast(value.len) };
        @memcpy(id.encoded[0..value.len], @as([]const CheckedText.Byte, @ptrCast(value)));
        return id;
    }
};

/// Provider codes and types are untrusted strings, even when the provider
/// calls them identifiers. Accept symbolic names and short numeric codes.
pub const ModelErrorTag = struct {
    value: CheckedText,

    pub fn init(text: ?[]const u8) ?ModelErrorTag {
        const value = text orelse return null;
        if (value.len == 0 or value.len > 128) return null;
        if (std.ascii.isDigit(value[0])) {
            if (value.len > 6) return null;
            for (value) |c| if (!std.ascii.isDigit(c)) return null;
        } else {
            if (!std.ascii.isAlphabetic(value[0])) return null;
            var digits: usize = 0;
            for (value, 0..) |c, i| {
                if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
                digits = if (std.ascii.isDigit(c)) digits + 1 else 0;
                if (digits > 6) return null;
                if (i == 0 or value[i - 1] == '_') {
                    for ([_][]const u8{ "sk_", "ghp_", "github_pat_", "xoxb_", "AKIA", "eyJ" }) |prefix| {
                        if (std.ascii.startsWithIgnoreCase(value[i..], prefix)) return null;
                    }
                }
            }
        }
        return .{ .value = .init(value) };
    }
};

/// What a Run spent its time on. Together, how long it took.
pub const RunPhaseTimes = struct {
    model_ms: u64,
    tools_ms: u64,
    review_ms: u64,
    user_ms: u64,
    retry_ms: u64,
    compact_ms: u64,
    other_ms: u64,
};

/// The name of a kind of observation AgentCore sends, never anything it says.
pub const ObservationKind = struct {
    value: CheckedText,

    pub fn init(tag: []const u8) ?ObservationKind {
        return if (tag.len <= 64 and validWord(tag)) .{ .value = .init(tag) } else null;
    }
};

fn validId(value: []const u8, model: bool) bool {
    if (value.len == 0 or value.len > 256) return false;
    for (value, 0..) |c, i| {
        // Model names and tags can follow separators, including within a namespace.
        if (i == 0 or (model and !std.ascii.isAlphanumeric(value[i - 1]))) {
            const part = value[i..];
            for ([_][]const u8{ "sk-", "ghp_", "github_pat_", "xoxb-" }) |prefix| {
                const matches = if (model) std.ascii.startsWithIgnoreCase(part, prefix) else std.mem.startsWith(u8, part, prefix);
                if (matches) return false;
            }
        }
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') continue;
        if (!model or (c != '.' and c != ':' and c != '/')) return false;
    }
    if (!model) return true;
    if (value[0] == '/') return false;
    // A model tag follows the qualified name. A slash after the colon
    // would also admit scheme:/path or host:port/path as model IDs.
    if (std.mem.indexOfScalar(u8, value, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, value[colon + 1 ..], '/') != null) return false;
    }
    const authority = value[0 .. std.mem.indexOfScalar(u8, value, '/') orelse value.len];
    if (std.Io.net.IpAddress.parseIp6(authority, 0)) |_| return false else |_| {}

    // Check the possible host before a path or port as well as a bare host.
    const host = authority[0 .. std.mem.indexOfScalar(u8, authority, ':') orelse authority.len];
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return false;
    if (std.mem.lastIndexOfScalar(u8, host, '.')) |dot| {
        if (std.Io.net.IpAddress.parseIp4(host, 0)) |_| return false else |_| {}
        const suffix = host[dot + 1 ..];
        if (suffix.len == 0) return false;
        for (suffix) |c| {
            if (!std.ascii.isAlphabetic(c)) break;
        } else return false;
    }
    return true;
}

pub const PathFeatures = struct {
    bytes: usize,
    non_ascii: bool,
    spaces: bool,
    location: Location,
    over_limit: bool,

    pub const Location = enum { workspace, external, onedrive, network, system };
    pub fn init(path: []const u8, location: Location, over_limit: bool) PathFeatures {
        return .{ .bytes = path.len, .non_ascii = for (path) |c| {
            if (!std.ascii.isAscii(c)) break true;
        } else false, .spaces = std.mem.indexOfScalar(u8, path, ' ') != null, .location = location, .over_limit = over_limit };
    }
};

pub const HttpSummary = struct {
    consumer: CheckedText,
    phase: http.Phase,
    status: ?u16,
    cause: ?http.Cause,
    retried: bool,
    reused: bool,
    pub fn init(consumer: anytype, phase: http.Phase, status: ?u16, cause: ?http.Cause, retried: bool, reused: bool) HttpSummary {
        return .{ .consumer = .init(@tagName(consumer)), .phase = phase, .status = status, .cause = cause, .retried = retried, .reused = reused };
    }
};

pub const HttpLatency = struct {
    le_50ms: u64,
    le_100ms: u64,
    le_250ms: u64,
    le_500ms: u64,
    le_1000ms: u64,
    le_2000ms: u64,
    le_5000ms: u64,
    over_5000ms: u64,
};

pub const HttpProbeCounts = struct {
    idle: u64,
    fin: u64,
    rst: u64,
    extra_data: u64,
    unknown: u64,
};

/// Immutable encoded fields, copied into the queue before caller storage expires.
/// Reserve room for the bounded envelope (including the largest sequence number).
pub const Fields = struct {
    bytes: [max_line - 256]u8 = undefined,
    len: usize,

    pub fn json(self: *const Fields) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn init(values: anytype) Fields {
        var result: Fields = .{ .len = 0 };
        if (result.render(values, max_line, false)) return result;
        // Cap all strings at the largest length that fits. Only the longest
        // values shrink, even if two fields tie or contain JSON escapes.
        var low: usize = 0;
        var high: usize = max_line;
        while (low < high) {
            const middle = (low + high + 1) / 2;
            if (result.render(values, middle, true)) low = middle else high = middle - 1;
        }
        if (!result.render(values, low, true)) unreachable;
        return result;
    }

    fn render(self: *Fields, values: anytype, cap: usize, marked: bool) bool {
        var w = std.Io.Writer.fixed(&self.bytes);
        var stream: std.json.Stringify = .{ .writer = &w };
        stream.beginObject() catch return false;
        const members = @typeInfo(@TypeOf(values)).@"struct".fields;
        if (members.len > 20) @compileError("too many log fields");
        var truncated = marked;
        inline for (members) |field| {
            if (comptime field.name.len > 48 or std.mem.eql(u8, field.name, "truncated")) @compileError("invalid log field name");
            stream.objectField(field.name) catch return false;
            writeValue(&stream, @field(values, field.name), cap, &truncated) catch return false;
        }
        if (truncated) {
            stream.objectField("truncated") catch return false;
            stream.write(true) catch return false;
        }
        stream.endObject() catch return false;
        self.len = w.end;
        return true;
    }

    fn writeValue(stream: *std.json.Stringify, value: anytype, cap: usize, truncated: *bool) std.Io.Writer.Error!void {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .int, .comptime_int, .bool => try stream.write(value),
            .@"enum", .enum_literal => try writeText(stream, @tagName(value), cap),
            .error_set => try writeText(stream, @errorName(value), cap),
            .optional => if (value) |present| try writeValue(stream, present, cap, truncated) else try stream.write(null),
            .@"struct" => {
                if (T == RendererText or T == ModelErrorMessage) {
                    truncated.* = truncated.* or value.truncated;
                    return writeText(stream, value.value.bytes(), cap);
                }
                if (T == InboxRequestId) return writeText(stream, &value.text(), cap);
                if (T == RequestId) return writeText(stream, value.bytes(), cap);
                if (T == Version or T == LanguageTag or T == OpaqueId or T == BuildCommit or T == ModelErrorTag or T == ObservationKind) return writeText(stream, value.value.bytes(), cap);
                if (T == CheckedText) return writeText(stream, value.bytes(), cap);
                if (T == RendererLocation or T == PathFeatures or T == HttpSummary or T == HttpLatency or T == HttpProbeCounts or T == Model or T == RunPhaseTimes) {
                    try stream.beginObject();
                    inline for (@typeInfo(T).@"struct".fields) |field| {
                        try stream.objectField(field.name);
                        try writeValue(stream, @field(value, field.name), cap, truncated);
                    }
                    return stream.endObject();
                }
                if (@hasDecl(T, "log_literal")) {
                    if (T == Literal(T.log_literal)) return writeText(stream, T.log_literal, cap);
                }
                @compileError("unsupported log field type");
            },
            else => @compileError("runtime strings are not log fields; use a dedicated constructor"),
        }
    }

    fn writeText(stream: *std.json.Stringify, value: []const u8, cap: usize) !void {
        var n = @min(value.len, cap);
        while (n > 0 and n < value.len and value[n] & 0xc0 == 0x80) n -= 1;
        if (n < value.len and cap == max_line) return error.WriteFailed;
        try stream.write(value[0..n]);
    }
};

pub fn httpFailureOrigin(cause: http.Cause, phase: http.Phase) ?Origin {
    return switch (cause) {
        .dns_failed, .connect_failed, .tls_failed => .environment,
        .deadline_exceeded => switch (phase) {
            .resolve, .connect, .tls => .environment,
            .admission, .send, .head, .body, .complete => .unknown,
        },
        .invalid_response => .external_service,
        .response_too_large, .write_failed, .read_failed => .unknown,
        .invalid_request, .out_of_memory, .resource_limit => .internal,
        .cancelled => null,
    };
}

pub fn storageFailureOrigin(err: anyerror) Origin {
    return switch (err) {
        // The device, filesystem, permissions, path, locks or OS limits can
        // prevent an otherwise valid operation on the user's store.
        error.IoFailed,
        error.StorageFull,
        error.NoSpaceLeft,
        error.DiskQuota,
        error.Busy,
        error.WriterAlreadyActive,
        error.DirectoryUnavailable,
        error.PathUnavailable,
        error.OpenFailed,
        error.AccessDenied,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        error.DeviceBusy,
        error.FileNotFound,
        error.NotDir,
        error.FileBusy,
        error.LockViolation,
        error.AntivirusInterference,
        error.InputOutput,
        error.NoDevice,
        error.NetworkNotFound,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        error.HardwareFailure,
        error.NameTooLong,
        error.SymLinkLoop,
        error.PipeBusy,
        error.FileLocksUnsupported,
        error.FileTooBig,
        error.LinkQuotaExceeded,
        error.CrossDevice,
        error.BrokenPipe,
        error.ConnectionResetByPeer,
        error.EntropyUnavailable,
        error.IsDir,
        error.PathAlreadyExists,
        error.BadPathName,
        error.DirNotEmpty,
        error.FileSystem,
        // The same facts as the fs family names them.
        error.NoSpace,
        error.NotFound,
        error.WrongKind,
        error.InUse,
        error.Unsupported,
        // A system credential store that is locked, or refuses the program.
        error.CredentialStoreLocked,
        error.CredentialStoreAccessDenied,
        => .environment,
        // The user must open this version of the store with a compatible app.
        error.VersionUnknown => .user,
        // App-owned migrations, allocation, or a handle unsuitable for the
        // requested operation. The caller must handle cancellation upstream.
        error.InvalidMigrations,
        error.MigrationFailed,
        error.InvalidTarget,
        error.OutOfMemory,
        error.WouldBlock,
        error.NotOpenForReading,
        error.NotOpenForWriting,
        error.Streaming,
        error.Unseekable,
        error.SocketUnconnected,
        error.Canceled,
        => .internal,
        // A streaming reader signals normal completion with EndOfStream.
        // The owner must consume that signal (or diagnose a short record)
        // before reporting a storage failure.
        error.EndOfStream => .internal,
        // Ambiguous data or I/O outcomes give no evidence of who caused them.
        error.Corrupt,
        error.MigrationMismatch,
        error.MigrationOutcomeUnknown,
        error.ProfileMismatch,
        error.ReadFailed,
        error.WriteFailed,
        error.Unexpected,
        => .unknown,
        else => .unknown,
    };
}

pub fn storageOpenFailed(sink: ?Sink, store: Store, err: anyerror) void {
    if (sink) |observer| observer.record(.@"error", .@"storage.open_failed", .{
        .store = store,
        .@"error" = err,
        .origin = storageFailureOrigin(err),
    });
}

/// The store opened, and what an earlier version wrote stays as it was until
/// the next start.
pub fn storageUpgradeFailed(sink: ?Sink, store: Store, err: anyerror) void {
    if (sink) |observer| observer.record(.warn, .@"storage.upgrade_failed", .{
        .store = store,
        .@"error" = err,
        .origin = storageFailureOrigin(err),
    });
}

pub const IdentityMigrationStep = enum { data_root, record, paths, settings, account, models, mcp };
pub const IdentityMigrationOutcome = enum {
    moved,
    moved_by_another,
    beside_legacy,
    done,
    /// Failed; the next launch tries again.
    retry,
    /// Values only the user can release stay where they are.
    user_action,
    set_aside,
    /// The directories could not be examined; startup resolved the data
    /// root as it always does.
    skipped,
};

/// One step of the release identity migration. Counts only, never names.
pub fn identityMigration(sink: ?Sink, step: IdentityMigrationStep, outcome: IdentityMigrationOutcome, moved: usize, conflicts: usize, err: ?anyerror) void {
    const level: Level = switch (outcome) {
        .retry, .set_aside, .skipped => .warn,
        else => .info,
    };
    if (sink) |observer| observer.record(level, .@"app.identity_migration", .{
        .step = step,
        .outcome = outcome,
        .moved = moved,
        .conflicts = conflicts,
        .@"error" = err,
        .origin = if (err) |failure| storageFailureOrigin(failure) else Origin.internal,
    });
}

pub fn storageOpened(sink: ?Sink, store: Store, version: ?u32, applied: u32) void {
    if (sink) |observer| observer.record(.info, .@"storage.opened", .{
        .store = store,
        .schema_version = version,
        .migrations_applied = applied,
    });
}

pub fn storageHealthChanged(sink: ?Sink, store: Store, previous: anytype, current: @TypeOf(previous), origin: Origin) void {
    if (previous == current) return;
    const level: Level = if (current == .ready) .info else if (std.mem.eql(u8, @tagName(current), "degraded")) .warn else .@"error";
    if (sink) |observer| observer.record(level, .@"storage.health_changed", .{ .store = store, .from = previous, .to = current, .origin = origin });
}

pub const Sink = struct {
    context: *anyopaque,
    emit_log_fn: *const fn (*anyopaque, Level, Event, *const Fields) void,
    include_debug: bool = false,

    pub fn record(self: Sink, level: Level, comptime event: Event, values: anytype) void {
        if (level == .debug and !self.include_debug) return;
        self.emit_log_fn(self.context, level, event, &Fields.init(values));
    }
};

/// Test observers receive the same encoded fields as the process writer.
pub const testing = if (@import("builtin").is_test) struct {
    pub const Records = struct {
        const Entry = struct { event: Event, level: Level, fields: Fields };
        entries: [8]Entry = undefined,
        only: ?Event = null,
        count: usize = 0,

        pub fn sink(self: *@This()) Sink {
            return testing.sink(self, collect);
        }

        fn collect(context: *anyopaque, level: Level, event: Event, fields: *const Fields) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.only) |filter| if (event != filter) return;
            if (self.count < self.entries.len)
                self.entries[self.count] = .{ .event = event, .level = level, .fields = fields.* };
            self.count += 1;
        }

        pub fn expect(self: *const @This(), index: usize, event: Event, level: Level, expected: anytype) !void {
            try std.testing.expect(index < self.count and index < self.entries.len);
            const entry = &self.entries[index];
            try std.testing.expectEqual(event, entry.event);
            try std.testing.expectEqual(level, entry.level);
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, entry.fields.json(), .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value.object.count() <= 20);
            for ([_][]const u8{ "private-log-sentinel", "https://", "http://", "Bearer ", "sk-", "SECRET-KEY", "/Users/", "/home/", "/tmp/", "@example.", "Project rule." }) |forbidden| {
                try std.testing.expect(std.mem.indexOf(u8, entry.fields.json(), forbidden) == null);
            }
            // Only scalar counts/flags and null can go unasserted. A new string
            // (or a nested payload) must match an explicitly expected fixture value.
            var it = parsed.value.object.iterator();
            while (it.next()) |field| switch (field.value_ptr.*) {
                .integer, .bool, .null => {},
                else => try std.testing.expect(std.meta.stringToEnum(std.meta.FieldEnum(@TypeOf(expected)), field.key_ptr.*) != null),
            };
            inline for (std.meta.fields(@TypeOf(expected))) |field| {
                const actual = parsed.value.object.get(field.name) orelse return error.MissingLogField;
                const wanted = try std.json.Stringify.valueAlloc(std.testing.allocator, @field(expected, field.name), .{});
                defer std.testing.allocator.free(wanted);
                const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, actual, .{});
                defer std.testing.allocator.free(encoded);
                try std.testing.expectEqualStrings(wanted, encoded);
            }
        }
    };

    pub fn sink(context: *anyopaque, collect: @FieldType(Sink, "emit_log_fn")) Sink {
        return .{ .context = context, .emit_log_fn = collect };
    }
} else struct {};

test "storage origins account for public file operation errors" {
    const Io = std.Io;
    // openFile and createFile share OpenError. Include both the underlying
    // file errors and the Reader/Writer interfaces that can erase their cause.
    const Errors = Io.File.OpenError || Io.File.ReadStreamingError || Io.File.Writer.Error ||
        Io.File.Reader.SizeError || Io.File.ReadPositionalError || Io.File.WritePositionalError ||
        Io.Reader.ShortError || Io.Writer.Error || Io.File.SyncError ||
        Io.Dir.RenameError || Io.Dir.DeleteFileError || Io.RandomSecureError;
    inline for (@typeInfo(Errors).error_set.?) |field| {
        const err: Errors = @field(Errors, field.name);
        const expected: Origin = switch (err) {
            error.ReadFailed, error.WriteFailed, error.Unexpected => .unknown,
            error.WouldBlock, error.NotOpenForReading, error.NotOpenForWriting, error.Streaming, error.Unseekable, error.SocketUnconnected, error.Canceled, error.EndOfStream => .internal,
            else => .environment,
        };
        try std.testing.expectEqual(expected, storageFailureOrigin(err));
    }
}

test "failure origin is a closed set of JSON enum names" {
    const names = [_][]const u8{ "internal", "external_service", "environment", "user", "unknown" };
    try std.testing.expectEqual(names.len, std.enums.values(Origin).len);
    for (names) |name| {
        const origin = std.meta.stringToEnum(Origin, name).?;
        const fields = Fields.init(.{ .origin = origin });
        const parsed = try std.json.parseFromSlice(struct { origin: []const u8 }, std.testing.allocator, fields.json(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(name, parsed.value.origin);
    }
    try std.testing.expect(std.meta.stringToEnum(Origin, "other") == null);
}

test "generated inbox log IDs serialize as lowercase UUIDv4" {
    const id = InboxRequestId.generate(std.testing.io);
    const text = id.text();
    for (text, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => try std.testing.expectEqual('-', c),
        14 => try std.testing.expectEqual('4', c),
        19 => try std.testing.expect(std.mem.indexOfScalar(u8, "89ab", c) != null),
        else => try std.testing.expect(lowerHex(&.{c})),
    };
    try std.testing.expectEqualStrings("{\"id\":\"" ++ text ++ "\"}", Fields.init(.{ .id = id }).json());
}

test "MCP server IDs require the owner prefix and twenty lowercase hex digits" {
    const id = "mcp-0123456789abcdefabcd";
    try std.testing.expectEqualStrings("{\"server\":\"" ++ id ++ "\"}", Fields.init(.{ .server = OpaqueId.mcpServer(id) }).json());
    for ([_][]const u8{ id[0 .. id.len - 1], id ++ "0", "mcp_0123456789abcdefabcd", "mcp-0123456789ABCDEFabcd", "mcp-0123456789abcdefabcg", "" }) |bad| {
        try std.testing.expect(OpaqueId.mcpServer(bad) == null);
    }
}

test "build commits encode abbreviated and full lowercase hex hashes" {
    inline for (.{ "012abcd", "0123456789abcdef" ** 2 ++ "abcdef01" }) |hash| {
        try std.testing.expectEqualStrings("{\"commit\":\"" ++ hash ++ "\"}", Fields.init(.{ .commit = BuildCommit.init(hash) }).json());
    }
    for ([_][]const u8{ "", "a" ** 6, "a" ** 41, "012abcD", "123456g" }) |bad| {
        try std.testing.expect(BuildCommit.init(bad) == null);
    }
}

test "model identifiers accept provider syntax while request IDs keep their original alphabet" {
    for ([_][]const u8{ "openai/gpt-4.1", "qwen2.5:7b", "anthropic.claude-3-5-sonnet-20241022-v2:0", "meta-llama/llama-3.3-70b-instruct:free", "vendor/multitask-base" }) |id| {
        const fields = Fields.init(.{ .model = Model.init(id, .responses) });
        const parsed = try std.json.parseFromSlice(struct { model: struct { id: []const u8, protocol: []const u8 } }, std.testing.allocator, fields.json(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(id, parsed.value.model.id);
        try std.testing.expectEqualStrings("responses", parsed.value.model.protocol);
        try std.testing.expect(RequestId.init(id) == null);
    }
    try std.testing.expect(Model.init("a" ** 256, .responses) != null);
    for ([_][]const u8{
        "",                   "a" ** 257,          "https://host/path", "/model",          "//host/model",             "host.test:80/model",
        "C:/Users/private",   "2001:db8::1/model", "127.0.0.1/model",   "::1",             "me@host/model",            "m?query",
        "m#frag",             "a b",               "a\tb",              "a\x00b",          "sk-test",                  "ghp_private",
        "github_pat_private", "xoxb-test",         "vendor/sk-test",    "a/b/ghp_private", "model:github_pat_private", "prefix.XOXB-test",
        "model-sk-test",
    }) |bad| try std.testing.expect(Model.init(bad, .responses) == null);
}

test "model identifiers reject local service endpoints" {
    try std.testing.expect(Model.init("localhost:11434/v1", .responses) == null);
    try std.testing.expect(Model.init("build-host:8080/models", .responses) == null);
    try std.testing.expect(Model.init("LOCALHOST:11434", .responses) == null);
}

test "model identifiers reject file URLs with a single slash" {
    try std.testing.expect(Model.init("file:/logs/sample.log", .responses) == null);
}

test "model error messages omit sensitive details before applying the UTF-8 limit" {
    const denied = ModelErrorMessage.init("Access denied, please make sure your account is in good standing. For details, see: https://example.com/private").?;
    try std.testing.expectEqualStrings("Access denied, please make sure your account is in good standing.", denied.value.bytes());
    try std.testing.expect(denied.redacted and !denied.truncated);
    const key = ModelErrorMessage.init("Invalid API key abcd").?;
    try std.testing.expectEqualStrings("Invalid API key", key.value.bytes());
    try std.testing.expect(key.redacted);
    const prefix = "错" ** 170;
    const long = ModelErrorMessage.init(prefix ++ "误").?;
    try std.testing.expectEqualStrings(prefix, long.value.bytes());
    try std.testing.expect(long.truncated);
    for ([_][]const u8{ "", "***", "private-log-sentinel", "Bearer abc", "Invalid sk-abc", "user@example.com", "Error in /home/private", "138 0000 0000", "host.invalid", "127.0.0.1", "invalid\x00data", "\xff", prefix ++ " sk-secret" }) |bad| {
        try std.testing.expect(ModelErrorMessage.init(bad) == null);
    }
}

test "model error tags keep provider identifiers but not free text, locations or credentials" {
    try std.testing.expectEqualStrings(
        \\{"code":"Arrearage","type":"invalid_request_error","numeric":"429"}
    , Fields.init(.{ .code = ModelErrorTag.init("Arrearage"), .type = ModelErrorTag.init("invalid_request_error"), .numeric = ModelErrorTag.init("429") }).json());
    try std.testing.expectEqualStrings("{\"kind\":\"future_observation\"}", Fields.init(.{ .kind = ObservationKind.init("future_observation") }).json());
    for ([_][]const u8{ "", "Upper", "a b", "/home/me", "a.b", "trailing_", "a" ** 65 }) |bad| try std.testing.expect(ObservationKind.init(bad) == null);
    try std.testing.expect(ModelErrorTag.init(null) == null);
    for ([_][]const u8{ "", "a" ** 129, "Access denied", "a\nb", "private-log-sentinel", "a@example.com", "https://example.com", "C:\\file", "sk-abc", "err_GhP_secret", "github_pat_abc", "sk_live_abc", "13800000000", "account_13800000000", "***" }) |bad| {
        try std.testing.expect(ModelErrorTag.init(bad) == null);
    }
}

test "renderer text validates the whole message and marks truncation at a UTF-8 boundary" {
    const exact = "a" ** 509 ++ "错";
    try std.testing.expectEqualStrings("{\"message\":\"" ++ exact ++ "\"}", Fields.init(.{ .message = RendererText.init(exact) }).json());
    const prefix = "a" ** 511;
    try std.testing.expectEqualStrings("{\"message\":\"" ++ prefix ++ "\",\"truncated\":true}", Fields.init(.{ .message = RendererText.init(prefix ++ "错") }).json());
    try std.testing.expectEqualStrings("{\"message\":\"" ++ exact ++ "\",\"truncated\":true}", Fields.init(.{ .message = RendererText.init(exact ++ "a") }).json());
    for ([_][]const u8{ "\xff", "a\xc0\x80", "\t", "\n", "\x00", "\x7f", "\u{0085}", exact ++ "\xff", exact ++ "\n" }) |bad| {
        try std.testing.expect(RendererText.init(bad) == null);
    }
}
