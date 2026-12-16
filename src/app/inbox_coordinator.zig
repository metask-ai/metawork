//! MetaTeam inbox lifecycle coordinator. Finds the installed MetaTeam
//! connection, keeps its device key in Application memory only, owns the
//! local mirror, runs the timer and the request workers, and hands typed
//! results to Product on the main thread. Jobs hold owned requests, a narrow
//! transport and the mirror's SQL capability, never Product state, the
//! credential store or a Native Runtime.
//!
//! Lanes, each with its own rule:
//! - stream: the long connection, `GET /open/v1/events`, on the HTTP
//!   engine's standing lane. Its worker only frames and reads events into a
//!   small mailbox and wakes the main thread; it never touches the mirror.
//!   It is no request in flight for the busy timer;
//! - forward: the first and every forward sync, one at a time, on the HTTP
//!   engine's standing lane;
//! - sync: `/me`, a rebuild, the long connection's read events, `/unread`
//!   and one page of the list going back, one at a time, in Product's order;
//! - page: local reads only, one conversation page and one list read, each
//!   replacing only its own kind;
//! - conversation: one member's remote pages, one in flight and one queued;
//!   a request for the same member queues, another member cancels both;
//! - task, file, send and people as before.
const std = @import("std");
const log = @import("metawork_log_contract");
const native_sdk = @import("native_sdk");
const cache = @import("message_cache.zig");
const inbox = @import("metawork_product_inbox");
const control_ports = @import("metawork_product_control_ports");
const mcp_configuration = @import("metawork_product_mcp").contract;
const mcp_platform = @import("metawork_mcp_platform");
const mcp_startup = @import("mcp_startup.zig");
const http = @import("inbox_http_transport.zig");
const sqlite = @import("metawork_storage_sqlite");
const Isolation = @import("metawork_http_transport").Isolation;

pub const timer_id: u64 = 0x4d57494e;
/// Wake-loss recovery while a request runs; no Renderer polling is needed
/// to finish one.
const busy_timer_ms = 100;
/// A connection whose credential could not be read is looked for again.
const find_retry_ms: u64 = 60_000;
/// Writes refused for space try again this much later.
const full_retry_ms: u64 = 60_000;
/// While the long connection runs, the timer reads its mailbox at least this
/// often: a wake that was lost is made up by the next byte, a ping at most
/// 25 s away, and the end of the connection by this.
const stream_look_ms: u64 = 60_000;
/// A mirror that cannot be trusted is opened again; the third time in one
/// run this one runs in memory.
const reopen_limit = 3;
/// Every inbox deadline counts sleep. Production reads the boot clock; a
/// test drives its own.
pub const Clock = union(enum) {
    boot,
    injected: struct { context: *anyopaque, now_ms_fn: *const fn (*anyopaque) u64 },
};

pub const Host = struct {
    context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    start_timer_fn: *const fn (?*anyopaque, u64, u64, bool) anyerror!void,
    cancel_timer_fn: *const fn (?*anyopaque, u64) anyerror!void,
    /// Opens a web address in the system browser.
    open_fn: *const fn (?*anyopaque, []const u8) anyerror!void,
    on_main_thread_fn: *const fn (?*anyopaque) bool,
};

/// What looking for MetaTeam among the installed connections found. A found
/// connection owns its copies; the key is cleared when released.
pub const Found = struct {
    server_id: []u8,
    fingerprint: [64]u8,
    base: []u8,
    key: []u8,

    fn release(self: *Found, allocator: std.mem.Allocator) void {
        allocator.free(self.server_id);
        allocator.free(self.base);
        std.crypto.secureZero(u8, self.key);
        allocator.free(self.key);
        self.* = undefined;
    }
};

pub const FindResult = union(enum) {
    none,
    /// A credential could not be read; nothing can be said about MetaTeam.
    unavailable,
    found: Found,
};

/// Where installed connections come from. Main thread only: the credential
/// store answers nowhere else.
pub const Source = struct {
    context: *anyopaque,
    generation_fn: *const fn (*anyopaque) ?u64,
    find_fn: *const fn (*anyopaque, std.mem.Allocator, u64) FindResult,
};

/// The installed MCP connections, judged by the MCP runtime's own rule for
/// what it would connect, and the endpoint each resolves to.
pub const McpSource = struct {
    port: control_ports.McpManagementPort,
    credential_store: *mcp_platform.CredentialStore,

    pub fn source(self: *McpSource) Source {
        return .{ .context = self, .generation_fn = generation, .find_fn = find };
    }

    fn generation(context: *anyopaque) ?u64 {
        const self: *McpSource = @ptrCast(@alignCast(context));
        const inspection = self.port.inspectMcpDesiredConfiguration() orelse return null;
        if (inspection.health != .ready) return null;
        return inspection.desired_generation;
    }

    fn find(context: *anyopaque, allocator: std.mem.Allocator, expected: u64) FindResult {
        const self: *McpSource = @ptrCast(@alignCast(context));
        const storage = allocator.alloc(u8, mcp_configuration.max_store_bytes) catch return .unavailable;
        defer allocator.free(storage);
        const bytes = self.port.writeMcpDesiredConfiguration(expected, storage) catch return .none;
        var preparation = mcp_configuration.prepare(allocator, bytes, true, false, self.credential_store.resolver(), mcp_startup.configuration_limits) catch return .unavailable;
        defer preparation.deinit();
        switch (preparation.state) {
            .unavailable => |reason| return if (reason == .credential_store_unavailable) .unavailable else .none,
            else => {},
        }
        const registry = preparation.registry orelse return .none;
        return selectDeviceEndpoint(allocator, registry.value.servers, preparation.server_states, preparation.credentials);
    }
};

/// The newest eligible plain HTTP connection whose endpoint has MetaTeam's
/// published shape. Servers are appended on creation, so the last match is
/// the most recently created.
pub fn selectDeviceEndpoint(
    allocator: std.mem.Allocator,
    servers: []const mcp_configuration.ServerWire,
    states: []const mcp_configuration.ServerPreparationState,
    credentials: []const mcp_configuration.ResolvedCredential,
) FindResult {
    var index = servers.len;
    while (index > 0) {
        index -= 1;
        const server = servers[index];
        if (states[index] != .eligible) continue;
        if (!std.mem.eql(u8, server.transport.kind, "streamable_http") or
            server.auth.oauth != null or server.transport.headers.len != 0) continue;
        const url = mcp_configuration.resolveEndpoint(allocator, server.transport, credentials, mcp_startup.configuration_limits.max_url_bytes) catch continue;
        defer {
            std.crypto.secureZero(u8, url);
            allocator.free(url);
        }
        var key_buffer: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &key_buffer);
        const match = inbox.matchDeviceEndpoint(url, &key_buffer) orelse continue;
        var digest = std.crypto.hash.sha2.Sha256.init(.{});
        digest.update(&mcp_configuration.connectionFingerprint(server));
        digest.update(match.key);
        return foundCopy(allocator, server.id, std.fmt.bytesToHex(digest.finalResult(), .lower), match.base, match.key) catch .unavailable;
    }
    return .none;
}

fn foundCopy(allocator: std.mem.Allocator, server_id: []const u8, fingerprint: [64]u8, base: []const u8, key: []const u8) !FindResult {
    const id = try allocator.dupe(u8, server_id);
    errdefer allocator.free(id);
    const owned_base = try allocator.dupe(u8, base);
    errdefer allocator.free(owned_base);
    const owned_key = try allocator.dupe(u8, key);
    return .{ .found = .{ .server_id = id, .fingerprint = fingerprint, .base = owned_base, .key = owned_key } };
}

/// The live binding: its Product revision and the only copy of the key that
/// outlives a request.
const Bound = struct {
    revision: u64,
    server_id: []u8,
    fingerprint: [64]u8,
    base: []u8,
    key: []u8,
    isolation: Isolation,

    fn release(self: *Bound, allocator: std.mem.Allocator) void {
        allocator.free(self.server_id);
        allocator.free(self.base);
        std.crypto.secureZero(u8, self.key);
        allocator.free(self.key);
        self.* = undefined;
    }
};

/// Where the local mirror lives.
pub const MirrorPlace = union(enum) {
    /// `message.sqlite` in this directory.
    directory: []const u8,
    /// Memory only, as when the file cannot be used.
    memory,
};

const Mirror = struct {
    database: ?*sqlite.Database = null,
    storage: inbox.Storage = .failed,
    reopened: u8 = 0,
    /// A job found the instance unusable: it is reopened once no job uses it.
    broken: ?cache.Error = null,
};

const BridgeId = struct {
    bytes: [max_bridge_id_bytes]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const BridgeId) []const u8 {
        return self.bytes[0..self.len];
    }
};
pub const max_bridge_id_bytes = 128;

pub const ConversationRequest = inbox.ConversationRequest;
pub const TaskRequest = inbox.TaskRequest;
pub const FileOpenRequest = inbox.FileOpenRequest;

const Reply = struct {
    responder: native_sdk.bridge.AsyncResponder,
    bridge_id: BridgeId,
    binding: u64,
    request_id: u64,
};

/// One Renderer read of a conversation, answered from the mirror.
const PageWork = struct {
    reply: Reply,
    peer: inbox.Id,
    kind: inbox.PageKind,
    anchor: ?inbox.Id = null,
    since: u64 = 0,
    /// A `before` page that found nothing more locally asks MetaTeam once,
    /// then answers with what the mirror has.
    remote_done: bool = false,
};

const RemoteKind = union(enum) {
    /// The newest page, when a conversation opens.
    refresh,
    /// One page before the oldest message kept, then the Renderer's page.
    before: PageWork,
};

const RemoteWork = struct {
    peer: inbox.Id,
    kind: RemoteKind,
};

const TaskWork = struct {
    reply: Reply,
    task: inbox.Id,
};

const RequestKey = struct {
    bytes: [64]u8 = undefined,
    len: usize = 0,

    fn init(value: []const u8) ?RequestKey {
        if (!inbox.validRequestKey(value)) return null;
        var key: RequestKey = .{ .len = value.len };
        @memcpy(key.bytes[0..value.len], value);
        return key;
    }

    fn slice(self: *const RequestKey) []const u8 {
        return self.bytes[0..self.len];
    }
};

const SendWork = struct {
    reply: Reply,
    /// The JSON body, owned by the work.
    body: []u8,
    request_key: RequestKey,
    log_id: log.InboxRequestId,
};

const PeopleWork = struct {
    reply: Reply,
};

const Work = union(enum) {
    stream: inbox.StreamStart,
    sync: inbox.SyncStart,
    forward: inbox.ForwardStart,
    list: inbox.ListStart,
    page: PageWork,
    remote: RemoteWork,
    task: TaskWork,
    /// Reads the file's detail for a fresh download address to open.
    file: TaskWork,
    send: SendWork,
    people: PeopleWork,
};

/// Checks every decoded string of a message for the device key, across the
/// pieces a string arrives in. Product sees only the answer.
const KeyScreen = struct {
    key: []const u8,
    tail: [4096]u8 = undefined,
    tail_len: usize = 0,

    fn screen(self: *KeyScreen) inbox.Screen {
        return .{ .context = self, .reset_fn = reset, .feed_fn = feed };
    }
    fn reset(context: *anyopaque) void {
        const self: *KeyScreen = @ptrCast(@alignCast(context));
        self.tail_len = 0;
    }
    fn feed(context: *anyopaque, bytes: []const u8) bool {
        const self: *KeyScreen = @ptrCast(@alignCast(context));
        const key = self.key;
        if (key.len == 0) return false;
        if (std.mem.indexOf(u8, bytes, key) != null) return true;
        // The key across the end of the last piece and the start of this one.
        var joined: [8192]u8 = undefined;
        const head = @min(bytes.len, key.len - 1);
        @memcpy(joined[0..self.tail_len], self.tail[0..self.tail_len]);
        @memcpy(joined[self.tail_len..][0..head], bytes[0..head]);
        if (std.mem.indexOf(u8, joined[0 .. self.tail_len + head], key) != null) return true;
        // Keep the last key.len - 1 bytes of the string so far.
        const keep = key.len - 1;
        if (bytes.len >= keep) {
            @memcpy(self.tail[0..keep], bytes[bytes.len - keep ..]);
            self.tail_len = keep;
        } else {
            const total = self.tail_len + bytes.len;
            const from = total -| keep;
            std.mem.copyForwards(u8, joined[0 .. total - from], joined[from..total]);
            @memcpy(self.tail[0 .. total - from], joined[0 .. total - from]);
            self.tail_len = total - from;
        }
        return false;
    }
};

/// Decode escaped JSON strings as well as scanning the ordinary spelling.
fn responseContainsKey(a: std.mem.Allocator, body: []const u8, key: []const u8) bool {
    if (std.mem.indexOf(u8, body, key) != null) return true;
    if (std.mem.indexOfScalar(u8, body, '\\') == null) return false;
    var scanner = std.json.Scanner.initCompleteInput(a, body);
    defer scanner.deinit();
    while (true) switch (scanner.nextAllocMax(a, .alloc_if_needed, body.len) catch return true) {
        .allocated_string => |value| {
            defer a.free(value);
            if (std.mem.indexOf(u8, value, key) != null) return true;
        },
        .allocated_number => |value| a.free(value),
        .end_of_document => return false,
        else => {},
    };
}

/// What an answered status means for the work that asked.
fn statusFailure(status: u16, retry_after_s: ?u32) ?inbox.Failure {
    return switch (status) {
        200...299 => null,
        401, 403 => .refused,
        404, 410 => .not_found,
        429, 500...599 => .{ .transport = .{ .retry_after_s = retry_after_s, .http_status = status } },
        else => .{ .content = null },
    };
}

/// What the long connection said since the main thread last looked, for it
/// to hand to Product in order: the hello, the reads, a message, `org`.
const Mail = struct {
    /// The latest hello: one per connection.
    hello: ?inbox.Event = null,
    reads: std.ArrayList(inbox.Event) = .empty,
    /// Reads past `inbox.Limits.read_queue` were dropped.
    overflow: bool = false,
    message: bool = false,
    org: bool = false,

    fn deinit(self: *Mail, allocator: std.mem.Allocator) void {
        if (self.hello) |*event| event.deinit();
        for (self.reads.items) |*event| event.deinit();
        self.reads.deinit(allocator);
        self.* = .{};
    }
};

/// Why a streamed read stopped before its end, as its consumer saw it.
const Stop = enum {
    /// One message larger than its wire bound.
    entry_too_large,
    /// A page asked for with `limit` did not fit: ask with half.
    page_too_large,
    /// Not JSON, or not the shape around the list.
    invalid,
    /// A batch was dropped at commit: stale, or the user's messages under
    /// another sender id.
    dropped,
    /// The mirror failed.
    storage,
    out_of_memory,
};

const Job = struct {
    log_sink: ?log.Sink = null,
    last_response: ?http.Response = null,
    allocator: std.mem.Allocator,
    transport: http.Transport,
    base: []u8,
    key: []u8,
    isolation: Isolation,
    /// The binding's connection, for the member it had.
    connection: [32]u8,
    store: ?cache.Store,
    page_mutex: *std.Io.Mutex,
    /// The coordinator's identity fence, read before each commit. The long
    /// connection moves it on `org`, so no commit of the old identity lands
    /// after that.
    current_epoch: *std.atomic.Value(u64),
    /// The fence this job started under.
    epoch: u64,
    work: Work,
    cancellation: http.Cancellation,
    wake_context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// Main thread only: a newer Renderer request replaced this one.
    superseded: bool = false,
    /// Main thread only: its Renderer request was already answered.
    replied: bool = false,
    arena: std.heap.ArenaAllocator,

    failure: ?inbox.Failure = null,
    /// The status of an answered request that was not a success.
    status: ?u16 = null,
    store_error: ?cache.Error = null,
    me: ?inbox.Member = null,
    unread: ?inbox.Unread = null,
    rebuilt: ?u64 = null,
    backfill: ?struct { raw: usize, limit: u32 } = null,
    commit: inbox.CommitFacts = .{},
    complete: bool = false,
    batches: std.atomic.Value(u32) = .init(0),
    batch_revision: std.atomic.Value(u64) = .init(0),
    list: ?inbox.ListResult = null,
    page: ?cache.Page = null,
    detail: ?inbox.Detail = null,
    send_status: ?u16 = null,
    sent: ?inbox.Message = null,
    people: ?[]inbox.Member = null,
    read: ?inbox.ReadOutcome = null,
    /// The identity the job started under, when there was one.
    identity: ?inbox.JobIdentity = null,
    /// Message ids confirmed as from someone else when the job started:
    /// every commit, whatever its source, keeps them as invalid rows.
    confirmed: []const inbox.Id = &.{},
    /// The read events were written to the mirror.
    applied: bool = false,

    /// The long connection's events, under `mail_mutex`.
    mail: Mail = .{},
    mail_mutex: std.Io.Mutex = .init,
    /// A wake of the main thread failed: the next byte tries again.
    wake_pending: std.atomic.Value(bool) = .init(false),
    stream_end: inbox.StreamEnd = .{ .ended = null },

    fn run(self: *Job) void {
        defer {
            self.finished.store(true, .release);
            self.wake_fn(self.wake_context) catch {};
        }
        self.execute() catch |err| {
            // A failed allocation or mirror produces a bounded failure.
            if (err == error.OutOfMemory) self.failure = .{ .content = null } else self.failure = .storage;
        };
    }

    fn io(self: *const Job) std.Io {
        return self.cancellation.io;
    }

    fn execute(self: *Job) !void {
        switch (self.work) {
            .stream => try self.runStream(),
            .sync => |start| switch (start.work) {
                .me_check => try self.runMe(),
                .rebuild => try self.runRebuild(start.identity.?),
                .apply_reads => |facts| try self.runApplyReads(start.identity.?, facts),
                .read => |read| try self.runRead(start.identity.?, read),
                .unread_refresh => try self.runUnread(start.identity.?),
                .list_backfill => |page| try self.runBackfill(start.identity.?, page.limit, page.by_time),
            },
            .forward => |start| try self.runForward(start),
            .list => |start| try self.runList(start),
            .page => |work| try self.runPage(work),
            .remote => |work| try self.runRemote(work),
            .send => |work| try self.runSend(work),
            .people => try self.runPeople(),
            .task, .file => |work| {
                const buffer = try self.allocator.alloc(u8, inbox.Limits.detail_bytes);
                defer self.allocator.free(buffer);
                const body = (try self.fetchSmall(.{ .task = work.task.slice() }, buffer)) orelse return;
                self.detail = inbox.parseDetail(self.allocator, body) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidResponse => return self.unusable(.task, body.len),
                };
            },
        }
    }

    /// A small answer read whole: the body on success; null with the
    /// failure recorded otherwise.
    fn fetchSmall(self: *Job, request: inbox.Request, buffer: []u8) !?[]const u8 {
        var diagnostic: ?inbox.Diagnostic = null;
        const response = self.transport.perform_fn(self.transport.context, self.target(), request, .{ .buffer = buffer }, &self.cancellation, &diagnostic) catch |err| {
            self.failure = switch (err) {
                error.ResponseTooLarge => .{ .content = diagnostic },
                else => .{ .transport = .{ .diagnostic = diagnostic } },
            };
            return null;
        };
        self.last_response = response;
        if (statusFailure(response.status, response.retry_after_s)) |failure| {
            self.failure = failure;
            self.status = response.status;
            self.rejected(std.meta.activeTag(request), response, .http_status, null);
            return null;
        }
        const body = buffer[0..response.body_len];
        if (request != .task and request != .read and responseContainsKey(self.allocator, body, self.key)) {
            self.unusable(std.meta.activeTag(request), body.len);
            return null;
        }
        return body;
    }

    fn rejected(self: *Job, request: std.meta.Tag(inbox.Request), response: ?http.Response, reason: enum { http_status, invalid_response, transport }, body_bytes: ?usize) void {
        const sink = self.log_sink orelse return;
        const status: ?u16 = if (response) |r| r.status else null;
        sink.record(.info, .@"inbox.request_rejected", .{
            .request = request,
            .reason = reason,
            .http_status = status,
            .http_request = if (response) |r| r.http_request else null,
            .retry_after_s = if (response) |r| r.retry_after_s else null,
            .body_bytes = body_bytes,
            .client_request_key = if (self.work == .send) self.work.send.log_id else null,
            .origin = @as(log.Origin, if (reason == .transport) .environment else .external_service),
        });
    }

    fn target(self: *const Job) http.Target {
        return .{ .base = self.base, .key = self.key, .isolation = self.isolation };
    }

    /// An answered request whose body this client cannot use.
    fn unusable(self: *Job, kind: std.meta.Tag(inbox.Request), body_len: usize) void {
        self.failure = .{ .content = null };
        self.rejected(kind, self.last_response, .invalid_response, body_len);
    }

    /// A mirror failure the work cannot go on from.
    fn storageFailed(self: *Job, err: cache.Error) void {
        self.store_error = err;
        self.failure = .storage;
    }

    /// A write the work does not depend on: its failure is the mirror's to
    /// report, and the work's own result stands.
    fn noteWrite(self: *Job, result: cache.Error!void) void {
        result catch |err| {
            self.store_error = err;
        };
    }

    fn runMe(self: *Job) !void {
        var buffer: [16 * 1024]u8 = undefined;
        const body = (try self.fetchSmall(.me, &buffer)) orelse return;
        self.me = inbox.parseMe(self.allocator, body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidResponse => return self.unusable(.me, body.len),
        };
        if (self.store) |store| self.noteWrite(store.rememberOwner(&self.connection, self.me.?.id));
    }

    /// `POST /read` through the latest of what the user saw, unless there is
    /// nothing to mark: no unread up to it here or on MetaTeam, or the same
    /// mark as last time with MetaTeam's count unchanged since.
    fn runRead(self: *Job, identity: inbox.JobIdentity, start: inbox.ReadStart) !void {
        const store = self.store orelse return self.storageFailed(error.Unavailable);
        const peer = start.peer.slice();
        var chosen: ?struct { id: inbox.Id, order: cache.Order } = null;
        for (start.candidates[0..start.count]) |candidate| {
            const order = (store.locate(&identity.scope, peer, candidate.slice()) catch |err| return self.storageFailed(err)) orelse continue;
            if (chosen == null or order.at_ms > chosen.?.order.at_ms or (order.at_ms == chosen.?.order.at_ms and order.seq > chosen.?.order.seq))
                chosen = .{ .id = candidate, .order = order };
        }
        // Not kept here, as after a rebuild: MetaTeam decides alone.
        const up_to = if (chosen) |value| value.id else start.candidates[start.count - 1];
        if (chosen) |value| {
            const state = store.state(&identity.scope, identity.floor) catch |err| return self.storageFailed(err);
            if (state.head) |head| if (value.order.at_ms > head.at_ms) {
                self.read = .waiting;
                return;
            };
            const unread_here = store.unreadThrough(&identity.scope, peer, value.order) catch |err| return self.storageFailed(err);
            if (start.server_unread == 0 and !unread_here) {
                self.read = .skipped;
                return;
            }
        }
        if (start.last) |last| if (last.up_to.eql(up_to.slice()) and last.server_unread == start.server_unread) {
            self.read = .skipped;
            return;
        };
        var body_buffer: [512]u8 = undefined;
        var body = std.Io.Writer.fixed(&body_buffer);
        inbox.writeReadBody(&body, peer, up_to.slice()) catch return self.unusable(.read, 0);
        var buffer: [4096]u8 = undefined;
        _ = (try self.fetchSmall(.{ .read = .{ .body = body.buffered() } }, &buffer)) orelse return;
        if (chosen) |value| {
            self.page_mutex.lockUncancelable(self.io());
            defer self.page_mutex.unlock(self.io());
            if (self.current_epoch.load(.acquire) == self.epoch)
                self.noteWrite(store.markRead(&identity.scope, peer, value.order));
        }
        self.read = .{ .marked = up_to };
    }

    /// The long connection, read until it ends or is cancelled. Every event
    /// goes to the mailbox and wakes the main thread; `org` also moves the
    /// fence at once and ends the read, since MetaTeam ends it anyway.
    fn runStream(self: *Job) !void {
        var events = try inbox.EventStream.init(self.allocator);
        defer events.deinit(self.allocator);
        var feed: EventFeed = .{ .job = self, .events = &events };
        var buffer: [1024]u8 = undefined;
        feed.writer = .{ .vtable = &.{ .drain = EventFeed.drain }, .buffer = &buffer };
        var diagnostic: ?inbox.Diagnostic = null;
        // An end, a break, an answer that is no event stream, no hello or
        // no byte in time, `org` or a cancel: it ended, and Product decides
        // when it opens again. Typed facts only, and none for an end this
        // side chose.
        const response = self.transport.perform_fn(self.transport.context, self.target(), .events, .{ .stream = .{ .sink = &feed.writer } }, &self.cancellation, &diagnostic) catch |err| {
            // The engine records transport failures, except an idle watch
            // implemented by cancellation. That timeout belongs to the inbox.
            if (!feed.org and err == error.Timeout and self.cancellation.idle.load(.acquire))
                self.rejected(.events, null, .transport, null);
            return;
        };
        if (statusFailure(response.status, response.retry_after_s)) |failure| {
            self.rejected(.events, response, .http_status, null);
            self.stream_end = switch (failure) {
                .refused => .refused,
                .transport => |value| .{ .ended = value.retry_after_s },
                else => .{ .ended = null },
            };
        }
    }

    /// Wakes the main thread; a wake that failed is tried again with the
    /// next byte.
    fn wake(self: *Job) void {
        self.wake_fn(self.wake_context) catch {
            self.wake_pending.store(true, .release);
            return;
        };
        self.wake_pending.store(false, .release);
    }

    /// The main thread stops the long connection: after this it cannot move
    /// the fence, so an `org` from a connection no longer wanted fences off
    /// nobody.
    fn cancelStream(self: *Job, main_io: std.Io) void {
        self.mail_mutex.lockUncancelable(main_io);
        defer self.mail_mutex.unlock(main_io);
        self.cancellation.cancel();
    }

    /// One event into the mailbox, in its order.
    fn post(self: *Job, event: inbox.Event) void {
        var owned = event;
        self.mail_mutex.lockUncancelable(self.io());
        defer self.mail_mutex.unlock(self.io());
        switch (owned.value) {
            .hello => {
                if (self.mail.hello) |*old| old.deinit();
                self.mail.hello = owned;
                return;
            },
            .read => if (self.mail.reads.items.len < inbox.Limits.read_queue) {
                self.mail.reads.append(self.allocator, owned) catch {
                    self.mail.overflow = true;
                    owned.deinit();
                };
                return;
            } else {
                self.mail.overflow = true;
            },
            .message => self.mail.message = true,
            .org => if (!self.cancellation.cancelled()) {
                self.mail.org = true;
                // Commits of the identity this ends land no more.
                _ = self.current_epoch.fetchAdd(1, .acq_rel);
            },
        }
        owned.deinit();
    }

    /// What the user read anywhere is read here; what a member read is
    /// their receipt.
    fn runApplyReads(self: *Job, identity: inbox.JobIdentity, facts: []const inbox.ReadFact) !void {
        const store = self.store orelse return self.storageFailed(error.Unavailable);
        self.page_mutex.lockUncancelable(self.io());
        defer self.page_mutex.unlock(self.io());
        if (self.current_epoch.load(.acquire) != self.epoch) return;
        const a = self.arena.allocator();
        for (facts) |fact| switch (fact.who) {
            .me => store.readByUser(a, &identity.scope, fact.ids) catch |err| return self.storageFailed(err),
            .peer => store.readByMember(a, &identity.scope, fact.peer.slice(), fact.at_ms, fact.ids) catch |err| return self.storageFailed(err),
        };
        self.applied = true;
    }

    fn runRebuild(self: *Job, identity: inbox.JobIdentity) !void {
        const store = self.store orelse return self.storageFailed(error.Unavailable);
        self.page_mutex.lockUncancelable(self.io());
        defer self.page_mutex.unlock(self.io());
        if (self.current_epoch.load(.acquire) != self.epoch) return;
        store.rebuild(&identity.scope) catch |err| return self.storageFailed(err);
        const state = store.state(&identity.scope, identity.floor) catch |err| return self.storageFailed(err);
        self.rebuilt = state.revision;
    }

    /// The count, then what it says no longer unread here, watermarked by
    /// the revision when the count was asked for.
    fn runUnread(self: *Job, identity: inbox.JobIdentity) !void {
        const store = self.store orelse return self.storageFailed(error.Unavailable);
        const r0 = (store.state(&identity.scope, identity.floor) catch |err| return self.storageFailed(err)).revision;
        const buffer = try self.allocator.alloc(u8, inbox.Limits.unread_bytes);
        defer self.allocator.free(buffer);
        const body = (try self.fetchSmall(.unread, buffer)) orelse return;
        self.unread = inbox.parseUnread(self.allocator, body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidResponse => return self.unusable(.unread, body.len),
        };
        const a = self.arena.allocator();
        var counted: std.ArrayList([]const u8) = .empty;
        for (self.unread.?.by_peer) |*entry| {
            if (entry.unread == 0) continue;
            try counted.append(a, if (entry.peer.id.eql(identity.owner.slice())) inbox.self_peer_id else try a.dupe(u8, entry.peer.id.slice()));
        }
        self.page_mutex.lockUncancelable(self.io());
        defer self.page_mutex.unlock(self.io());
        if (self.current_epoch.load(.acquire) != self.epoch) return;
        self.noteWrite(store.clearUnread(a, &identity.scope, counted.items, r0));
    }

    fn runBackfill(self: *Job, identity: inbox.JobIdentity, limit: u32, by_time: bool) !void {
        const store = self.store orelse return self.storageFailed(error.Unavailable);
        const state = store.state(&identity.scope, identity.floor) catch |err| return self.storageFailed(err);
        const tail = state.tail orelse {
            self.backfill = .{ .raw = 0, .limit = limit };
            return;
        };
        const query: inbox.MessagesQuery = if (by_time) .{ .before_ms = tail.at_ms + 1 } else .{ .before_id = tail.id.slice() };
        const page = (try self.limitedPage(identity, query, limit, tail.at_ms)) orelse return;
        defer self.allocatorFree(page);
        try self.commitPage(identity, .backward, page.batch.entries, state.revision, page.raw < page.limit);
        self.backfill = .{ .raw = page.raw, .limit = page.limit };
    }

    fn allocatorFree(_: *Job, page: LimitedPage) void {
        var batch = page.batch;
        batch.deinit();
    }

    const LimitedPage = struct { batch: inbox.Batch, raw: usize, limit: u32, r0: u64 };

    /// One page asked for with `limit`, kept whole; asked again with half
    /// the limit while it does not fit.
    fn limitedPage(self: *Job, identity: inbox.JobIdentity, base_query: inbox.MessagesQuery, initial_limit: u32, anchor_ms: ?u64) !?LimitedPage {
        const store = self.store.?;
        var limit = initial_limit;
        while (true) {
            const r0 = (store.state(&identity.scope, identity.floor) catch |err| {
                self.storageFailed(err);
                return null;
            }).revision;
            var query = base_query;
            query.limit = limit;
            var screen: KeyScreen = .{ .key = self.key };
            var stream: inbox.MessageStream = .init(self.allocator, .{
                .me = identity.owner,
                .screen = screen.screen(),
                .anchor_ms = anchor_ms,
                .page = .{ .retained = inbox.Limits.page_retained_bytes, .wire = if (limit == 1) inbox.Limits.entry_wire_bytes else inbox.Limits.page_wire_bytes },
            });
            defer stream.deinit();
            var feed: Feed = .{ .job = self, .stream = &stream };
            const outcome = self.streamed(.{ .messages = query }, &feed, false);
            if (feed.stop) |stop| if (stop == .page_too_large and limit > 1) {
                limit /= 2;
                continue;
            };
            if (!outcome) return null;
            stream.finish() catch |err| {
                self.failure = .{ .content = null };
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return null;
            };
            return .{ .batch = stream.take(), .raw = stream.raw, .limit = limit, .r0 = r0 };
        }
    }

    /// Performs a streamed request into `feed`. True when it was answered
    /// with success and read to its end; otherwise the failure is recorded.
    fn streamed(self: *Job, request: inbox.Request, feed: *Feed, forward: bool) bool {
        var diagnostic: ?inbox.Diagnostic = null;
        var buffer: [16 * 1024]u8 = undefined;
        feed.writer = .{ .vtable = &.{ .drain = Feed.drain }, .buffer = &buffer };
        const response = self.transport.perform_fn(self.transport.context, self.target(), request, .{ .stream = .{ .sink = &feed.writer, .forward = forward } }, &self.cancellation, &diagnostic) catch |err| {
            if (feed.stop) |stop| {
                self.failure = switch (stop) {
                    .entry_too_large => .{ .content = .{ .phase = .body, .cause = .response_too_large, .elapsed = if (diagnostic) |d| d.elapsed else .fromMilliseconds(0) } },
                    .invalid => .{ .content = null },
                    .storage => self.failure,
                    .page_too_large, .dropped, .out_of_memory => null,
                };
                if (stop == .out_of_memory) self.failure = .{ .content = null };
            } else {
                self.failure = switch (err) {
                    error.ResponseTooLarge => .{ .content = diagnostic },
                    else => .{ .transport = .{ .diagnostic = diagnostic } },
                };
            }
            return false;
        };
        if (statusFailure(response.status, response.retry_after_s)) |failure| {
            self.failure = failure;
            self.status = response.status;
            self.rejected(.messages, response, .http_status, null);
            return false;
        }
        return feed.stop == null;
    }

    /// One commit, under the inbox lock, unless the identity moved on.
    fn commitPage(self: *Job, identity: inbox.JobIdentity, source: cache.Source, entries: []const inbox.Entry, r0: u64, history_complete: bool) !void {
        const store = self.store.?;
        self.cancellation.hold();
        defer self.cancellation.release();
        self.page_mutex.lockUncancelable(self.io());
        defer self.page_mutex.unlock(self.io());
        if (self.current_epoch.load(.acquire) != self.epoch) {
            self.commit.stale = true;
            return;
        }
        const result = store.commit(self.arena.allocator(), &identity.scope, .{
            .r0 = r0,
            .floor = identity.floor,
            .me = identity.owner,
            .confirmed = self.confirmed,
            .source = source,
            .entries = entries,
            .history_complete = history_complete,
        }) catch |err| return self.storageFailed(err);
        switch (result) {
            .committed => |done| {
                self.commit.revision = @max(self.commit.revision, done.revision);
                if (done.stored != 0) self.commit.stored = true;
                if (done.ahead) self.commit.ahead = true;
                if (done.received) self.commit.received = true;
                if (done.stored != 0 or history_complete) {
                    self.batch_revision.store(done.revision, .release);
                    _ = self.batches.fetchAdd(1, .acq_rel);
                    self.wake_fn(self.wake_context) catch {};
                }
            },
            .stale => self.commit.stale = true,
            .mismatch => |ids| self.commit.mismatch = try self.arena.allocator().dupe(inbox.Id, ids),
        }
    }

    fn dropped(self: *const Job) bool {
        return self.commit.stale or self.commit.mismatch.len != 0;
    }

    /// The first sync, or the forward sync from `head`: read to the end,
    /// committed in batches as it arrives.
    fn runForward(self: *Job, start: inbox.ForwardStart) !void {
        const store = self.store orelse return self.storageFailed(error.Unavailable);
        const identity = start.identity;
        // The member this sync works for is the one the connection is
        // remembered by, however it was confirmed: by `/me` or by a hello,
        // after which `/me` may never run.
        self.rememberOwner(store, identity.owner);
        const state = store.state(&identity.scope, identity.floor) catch |err| return self.storageFailed(err);
        const first = state.head == null;
        const query: inbox.MessagesQuery = if (state.head) |*head| .{ .after_id = head.id.slice() } else .{ .limit = inbox.Limits.first_sync_page };
        var screen: KeyScreen = .{ .key = self.key };
        var stream: inbox.MessageStream = .init(self.allocator, .{
            .me = identity.owner,
            .screen = screen.screen(),
            .anchor_ms = if (state.head) |head| head.at_ms else null,
        });
        defer stream.deinit();
        var feed: Feed = .{ .job = self, .stream = &stream, .forward = .{ .identity = identity, .r0 = state.revision } };
        const answered = self.streamed(.{ .messages = query }, &feed, true);
        // What completed before a break is committed; a dropped batch is not.
        if (!self.dropped() and self.store_error == null) {
            const finished = answered and if (stream.finish()) |_| true else |err| finished: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                self.failure = .{ .content = null };
                break :finished false;
            };
            var batch = stream.take();
            defer batch.deinit();
            try self.commitPage(identity, .forward, batch.entries, state.revision, finished and first and stream.raw < inbox.Limits.first_sync_page);
            self.complete = finished;
        }
    }

    /// Records the member for the connection, unless the identity moved on.
    /// A failure is the mirror's to report; the work goes on.
    fn rememberOwner(self: *Job, store: cache.Store, owner: inbox.Id) void {
        self.page_mutex.lockUncancelable(self.io());
        defer self.page_mutex.unlock(self.io());
        if (self.current_epoch.load(.acquire) != self.epoch) return;
        self.noteWrite(store.rememberOwner(&self.connection, owner));
    }

    fn runList(self: *Job, start: inbox.ListStart) !void {
        const store = self.store orelse {
            self.list = .failed;
            return;
        };
        const scope = start.scope orelse {
            self.list = .{ .owner = store.knownOwner(&self.connection) catch null };
            return;
        };
        const a = self.arena.allocator();
        const list = store.list(a, &scope, start.k) catch |err| {
            self.store_error = err;
            self.list = .failed;
            return;
        };
        const rows = try a.alloc(inbox.ListRow, list.summaries.len);
        for (list.summaries, rows) |summary, *row| row.* = .{
            .peer = summary.peer,
            .latest_id = summary.latest_id,
            .latest_at_ms = summary.latest_at_ms,
            .direction = summary.direction,
            .unusable = summary.unusable,
            .preview = summary.preview,
            .revision = summary.revision,
        };
        self.list = .{ .list = .{
            .rows = rows,
            .total = list.total,
            .head_known = list.state.head != null,
            .history_complete = list.state.history_complete,
            .revision = list.state.revision,
            .reset_revision = list.state.reset_revision,
            .viewing_revision = if (start.viewing) |*peer| store.conversationRevision(&scope, peer.slice()) catch null else null,
        } };
    }

    fn runPage(self: *Job, work: PageWork) !void {
        const store = self.store orelse return self.storageFailed(error.Unavailable);
        const identity = self.identity orelse return;
        const peer = work.peer.slice();
        const request: cache.PageRequest = switch (work.kind) {
            .latest => .latest,
            .changes => .{ .changes = work.since },
            .before => before: {
                const order = (store.locate(&identity.scope, peer, work.anchor.?.slice()) catch |err| return self.storageFailed(err)) orelse {
                    // The anchor is gone: the Renderer starts again from the newest.
                    self.page = .{ .messages = &.{}, .revision = 0, .complete = false };
                    return;
                };
                break :before .{ .before = order };
            },
        };
        self.page = store.page(self.arena.allocator(), &identity.scope, peer, request) catch |err| return self.storageFailed(err);
    }

    fn runRemote(self: *Job, work: RemoteWork) !void {
        const store = self.store orelse return self.storageFailed(error.Unavailable);
        const identity = self.identity orelse return;
        const peer = work.peer.slice();
        var query: inbox.MessagesQuery = .{ .peer = peer };
        var anchor: ?u64 = null;
        var before = false;
        var oldest: ?cache.Cursor = null;
        switch (work.kind) {
            .refresh => {},
            .before => {
                before = true;
                oldest = store.oldest(&identity.scope, peer) catch |err| return self.storageFailed(err);
                if (oldest) |*cursor| {
                    query.before_id = cursor.id.slice();
                    anchor = cursor.at_ms;
                }
            },
        }
        const page = (try self.limitedPage(identity, query, inbox.Limits.conversation_page, anchor)) orelse {
            if (if (self.failure) |failure| failure == .not_found else false) {
                // Gone from the organization: what is kept is all there is.
                self.page_mutex.lockUncancelable(self.io());
                defer self.page_mutex.unlock(self.io());
                self.noteWrite(store.completeHistory(&identity.scope, peer));
            }
            return;
        };
        defer self.allocatorFree(page);
        try self.commitPage(identity, .{ .peer = peer }, page.batch.entries, page.r0, before and page.raw < page.limit);
    }

    fn runSend(self: *Job, work: SendWork) !void {
        var screen: KeyScreen = .{ .key = self.key };
        var stream: inbox.MessageStream = .init(self.allocator, .{ .shape = .single, .screen = screen.screen(), .me = if (self.identity) |identity| identity.owner else null });
        defer stream.deinit();
        var feed: Feed = .{ .job = self, .stream = &stream };
        var buffer: [16 * 1024]u8 = undefined;
        feed.writer = .{ .vtable = &.{ .drain = Feed.drain }, .buffer = &buffer };
        var diagnostic: ?inbox.Diagnostic = null;
        const response = self.transport.perform_fn(self.transport.context, self.target(), .{ .send = .{ .body = work.body, .request_key = work.request_key.slice() } }, .{ .stream = .{ .sink = &feed.writer } }, &self.cancellation, &diagnostic) catch {
            // No answer: whether it arrived is unknown, and only the user's
            // retry sends it again, under the same key.
            self.failure = .{ .transport = .{ .diagnostic = diagnostic } };
            return;
        };
        self.send_status = response.status;
        if (inbox.sendState(response.status) != .sent) {
            self.rejected(.send, response, .http_status, null);
            return;
        }
        // The answer only shows the message early; an unreadable one is
        // still a sent message.
        if (feed.stop != null) return;
        stream.finish() catch return;
        var batch = stream.take();
        defer batch.deinit();
        if (batch.entries.len == 1 and batch.entries[0] == .message) {
            self.sent = try copyMessage(self.arena.allocator(), batch.entries[0].message);
        }
    }

    fn runPeople(self: *Job) !void {
        const buffer = try self.allocator.alloc(u8, inbox.Limits.people_bytes);
        defer self.allocator.free(buffer);
        const body = (try self.fetchSmall(.people, buffer)) orelse return;
        const me: ?[]const u8 = if (self.identity) |*identity| identity.owner.slice() else null;
        self.people = inbox.parsePeople(self.allocator, body, me) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidResponse => return self.unusable(.people, body.len),
        };
    }

    fn join(self: *Job) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    fn destroy(self: *Job) void {
        std.debug.assert(self.thread == null);
        if (self.unread) |*value| value.deinit(self.allocator);
        if (self.detail) |*value| value.deinit();
        if (self.people) |members| self.allocator.free(members);
        if (self.work == .send) self.allocator.free(self.work.send.body);
        self.mail.deinit(self.allocator);
        self.arena.deinit();
        std.crypto.secureZero(u8, self.key);
        self.allocator.free(self.key);
        self.allocator.free(self.base);
        self.allocator.destroy(self);
    }
};

fn copyFacts(a: std.mem.Allocator, facts: []const inbox.ReadFact) ![]const inbox.ReadFact {
    const copies = try a.alloc(inbox.ReadFact, facts.len);
    for (facts, copies) |fact, *copy| {
        const ids = try a.alloc([]const u8, fact.ids.len);
        for (fact.ids, ids) |id, *owned| owned.* = try a.dupe(u8, id);
        copy.* = .{ .who = fact.who, .peer = fact.peer, .at_ms = fact.at_ms, .ids = ids };
    }
    return copies;
}

fn copyMessage(a: std.mem.Allocator, message: inbox.Message) !inbox.Message {
    var copy = message;
    copy.text = try a.dupe(u8, message.text);
    copy.recipients = try a.dupe(inbox.Recipient, message.recipients);
    copy.task_ids = try a.dupe(inbox.Id, message.task_ids);
    copy.conversations = try a.dupe(inbox.Peer, message.conversations);
    return copy;
}

/// Feeds a streamed answer into its message stream and, for a forward
/// sync, commits a batch whenever one is full.
const Feed = struct {
    job: *Job,
    stream: *inbox.MessageStream,
    forward: ?struct { identity: inbox.JobIdentity, r0: u64 } = null,
    stop: ?Stop = null,
    writer: std.Io.Writer = undefined,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Feed = @alignCast(@fieldParentPtr("writer", w));
        try self.give(w.buffer[0..w.end]);
        w.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.give(bytes);
            consumed += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.give(last);
        return consumed + last.len * splat;
    }

    fn give(self: *Feed, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.stop != null) return error.WriteFailed;
        if (bytes.len == 0) return;
        self.stream.feed(bytes) catch |err| {
            self.stop = switch (err) {
                error.EntryTooLarge => .entry_too_large,
                error.PageTooLarge => .page_too_large,
                error.InvalidResponse => .invalid,
                error.OutOfMemory => .out_of_memory,
            };
            return error.WriteFailed;
        };
        const forward = self.forward orelse return;
        if (self.stream.pending() < inbox.Limits.batch_entries and self.stream.retained() < inbox.Limits.batch_retained_bytes) return;
        var batch = self.stream.take();
        defer batch.deinit();
        self.job.commitPage(forward.identity, .forward, batch.entries, forward.r0, false) catch {
            self.stop = .out_of_memory;
            return error.WriteFailed;
        };
        if (self.job.store_error != null) {
            self.stop = .storage;
            return error.WriteFailed;
        }
        // A dropped batch ends the read at once: head stays at the last commit.
        if (self.job.dropped()) {
            self.stop = .dropped;
            return error.WriteFailed;
        }
    }
};

/// Frames the long connection as it arrives and posts every event.
const EventFeed = struct {
    job: *Job,
    events: *inbox.EventStream,
    /// The read ended on `org`.
    org: bool = false,
    writer: std.Io.Writer = undefined,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *EventFeed = @alignCast(@fieldParentPtr("writer", w));
        try self.give(w.buffer[0..w.end]);
        w.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.give(bytes);
            consumed += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.give(last);
        return consumed + last.len * splat;
    }

    fn give(self: *EventFeed, bytes: []const u8) std.Io.Writer.Error!void {
        const job = self.job;
        if (bytes.len == 0) return;
        if (job.wake_pending.load(.acquire)) job.wake();
        for (bytes) |byte| {
            const framed = self.events.feed(byte) orelse continue;
            const kind = framed.kind;
            // The hello came: the connection's own bound is met.
            if (kind == .hello) job.cancellation.reached();
            // An event holding the device key is dropped whole; only its
            // kind still counts.
            var data = framed.data;
            if (data) |text| if (responseContainsKey(job.allocator, text, job.key)) {
                data = null;
                if (job.log_sink) |sink| sink.record(.warn, .@"inbox.event_discarded", .{ .kind = kind, .reason = .credential, .origin = .external_service });
            };
            const event = inbox.readEvent(job.allocator, .{ .kind = kind, .data = data }) catch return error.WriteFailed;
            job.post(event);
            job.wake();
            // MetaTeam ends the connection after `org`; so does this end.
            if (kind == .org) {
                self.org = true;
                return error.WriteFailed;
            }
        }
    }
};

pub const Coordinator = struct {
    log_sink: ?log.Sink = null,
    allocator: std.mem.Allocator,
    io: std.Io,
    management: inbox.Management,
    mirror_place: ?MirrorPlace,
    mirror: Mirror = .{},
    page_mutex: std.Io.Mutex = .init,
    transport: http.Transport,
    retire_fn: *const fn (*anyopaque, Isolation) void,
    retire_context: *anyopaque,
    source: Source,
    host: Host,
    clock: Clock = .boot,
    stopped: bool = true,
    observed: bool = false,
    observed_generation: ?u64 = null,
    find_retry_at: ?u64 = null,
    bound: ?Bound = null,
    /// Shared with jobs: the identity fence. A commit made under an older
    /// value is dropped. The main thread moves it when Product's identity
    /// epoch changes; the long connection's worker moves it on `org`.
    epoch: std.atomic.Value(u64) = .init(0),
    /// The fence value jobs start under. Behind `epoch` only after the long
    /// connection moved it, until the main thread follows.
    fence: u64 = 0,
    /// Product's identity epoch when the fence last followed it.
    product_epoch: u64 = 0,

    /// The long connection. Not a request in flight for the busy timer;
    /// never cancelled by an identity change, only when no longer wanted.
    stream: ?*Job = null,
    forward: ?*Job = null,
    forward_batches: u32 = 0,
    sync: ?*Job = null,
    list: ?*Job = null,
    page: ?*Job = null,
    page_next: ?PageWork = null,
    remote: ?*Job = null,
    remote_next: ?RemoteWork = null,
    /// A conversation opened before the mirror had anything: its newest page
    /// and its refresh wait for the first batch.
    held: ?PageWork = null,
    held_refresh: ?inbox.Id = null,
    task: ?*Job = null,
    task_next: ?TaskWork = null,
    file: ?*Job = null,
    file_next: ?TaskWork = null,
    /// One message at a time. Never replaced, and never cancelled by a
    /// changed connection: a send in flight may already have arrived.
    send: ?*Job = null,
    people: ?*Job = null,
    people_next: ?PeopleWork = null,

    /// Every request slot, for what applies to all of them alike.
    const slots = .{ "forward", "sync", "list", "page", "remote", "task", "file", "people", "send" };
    /// The jobs that use the mirror.
    const mirror_slots = .{ "forward", "sync", "list", "page", "remote" };
    /// The requests whose result a changed connection makes worthless.
    const read_slots = .{ "forward", "sync", "list", "page", "remote", "task", "file", "people" };

    fn now(self: *const Coordinator) u64 {
        return switch (self.clock) {
            .boot => http.Cancellation.now(self.io),
            .injected => |clock| clock.now_ms_fn(clock.context),
        };
    }

    fn wallMilliseconds(self: *const Coordinator) u64 {
        const nanoseconds = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        return if (nanoseconds <= 0) 0 else @intCast(@divTrunc(nanoseconds, std.time.ns_per_ms));
    }

    fn assertMain(self: *const Coordinator) void {
        std.debug.assert(self.host.on_main_thread_fn(self.host.context));
    }

    fn call(self: *Coordinator, value: inbox.Call) void {
        self.management.call(value);
    }

    pub fn start(self: *Coordinator, active: bool) void {
        self.assertMain();
        self.stopped = false;
        self.openMirror();
        self.call(.{ .start = active });
        self.call(.{ .set_storage = self.mirror.storage });
        self.reconcile();
    }

    fn openMirror(self: *Coordinator) void {
        const opened: ?cache.Opened = switch (self.mirror_place orelse .memory) {
            .directory => |directory| if (self.mirror.reopened >= reopen_limit) cache.openMemory(self.io, self.allocator, self.log_sink) else cache.open(self.io, self.allocator, directory, self.log_sink),
            .memory => cache.openMemory(self.io, self.allocator, self.log_sink),
        };
        if (opened) |value| {
            self.mirror.database = value.database;
            self.mirror.storage = switch (value.storage) {
                .persistent => .persistent,
                .temporary => .temporary,
            };
        } else {
            self.mirror.database = null;
            self.mirror.storage = .failed;
        }
    }

    /// A job found the mirror untrustworthy: once nothing uses it, it is
    /// closed and opened again, damaged files set aside.
    fn reopenMirror(self: *Coordinator) void {
        const broken = self.mirror.broken orelse return;
        inline for (mirror_slots) |name| if (@field(self, name) != null) return;
        self.mirror.broken = null;
        if (self.mirror.database) |database| database.destroy() catch {};
        self.mirror.database = null;
        self.mirror.reopened +|= 1;
        if (broken == error.Corrupt) if (self.mirror_place) |place| switch (place) {
            .directory => |directory| {
                const path = std.fs.path.join(self.allocator, &.{ directory, inbox.cache_database_name }) catch null;
                if (path) |value| {
                    defer self.allocator.free(value);
                    cache.quarantine(self.io, self.allocator, value) catch {
                        self.mirror.reopened = reopen_limit;
                    };
                }
            },
            .memory => {},
        };
        self.openMirror();
        self.recordCacheFailure(broken, switch (self.mirror.storage) {
            .persistent => .reopened,
            .temporary => .memory,
            .failed => .failed,
            .full => unreachable,
        });
        self.call(.{ .set_storage = self.mirror.storage });
    }

    fn recordCacheFailure(self: *Coordinator, err: cache.Error, action: enum { retry, pause_writes, reopened, memory, failed }) void {
        if (self.log_sink) |sink| sink.record(if (action == .failed) .@"error" else .warn, .@"inbox.cache_failed", .{
            .@"error" = err,
            .action = action,
            .origin = switch (err) {
                error.Full, error.Busy => log.Origin.environment,
                error.Corrupt, error.Unavailable => .unknown,
                error.OutOfMemory, error.Rejected => .internal,
            },
        });
    }

    fn storageFailed(self: *Coordinator, err: cache.Error) void {
        switch (err) {
            error.Full => {
                self.call(.{ .storage_full = self.now() +| full_retry_ms });
                self.recordCacheFailure(err, .pause_writes);
            },
            error.Corrupt, error.Unavailable => {
                if (self.mirror.broken == null) self.mirror.broken = err;
                inline for (mirror_slots) |name| if (@field(self, name)) |job| job.cancellation.cancel();
            },
            // The same instance, after the work's next delay.
            error.Busy, error.OutOfMemory, error.Rejected => self.recordCacheFailure(err, .retry),
        }
    }

    fn store(self: *const Coordinator) ?cache.Store {
        if (self.mirror.broken != null) return null;
        const database = self.mirror.database orelse return null;
        return .{ .db = database.capability() };
    }

    pub fn setActive(self: *Coordinator, active: bool) void {
        self.assertMain();
        if (self.stopped) return;
        self.call(.{ .set_active = .{ .now_ms = self.now(), .active = active } });
        self.reconcile();
    }

    /// Looks for MetaTeam again when the installed connections changed, a
    /// failed credential read is due for another try, or the user asked.
    fn observe(self: *Coordinator, force: bool) void {
        const generation = self.source.generation_fn(self.source.context);
        const changed = !self.observed or generation != self.observed_generation;
        const retry_due = if (self.find_retry_at) |at| self.now() >= at else false;
        if (!force and !changed and !retry_due) return;
        self.observed = true;
        self.observed_generation = generation;
        self.find_retry_at = null;
        const result = if (generation) |value| self.source.find_fn(self.source.context, self.allocator, value) else .none;
        switch (result) {
            .none => {
                self.dropBinding();
                self.call(.{ .bind = .{ .now_ms = self.now(), .key = null } });
            },
            .unavailable => {
                self.dropBinding();
                self.call(.binding_failed);
                self.find_retry_at = self.now() +| find_retry_ms;
            },
            .found => |found_value| {
                var found = found_value;
                self.call(.{ .bind = .{ .now_ms = self.now(), .key = .{ .server_id = found.server_id, .fingerprint = found.fingerprint, .service = inbox.serviceIdentity(found.base) } } });
                var revision: ?u64 = null;
                self.call(.{ .current_binding = &revision });
                const current = revision orelse {
                    found.release(self.allocator);
                    self.dropBinding();
                    return;
                };
                if (self.bound) |*bound| if (bound.revision != current) self.dropBinding();
                if (self.bound) |*bound| bound.release(self.allocator);
                self.bound = .{
                    .revision = current,
                    .server_id = found.server_id,
                    .fingerprint = found.fingerprint,
                    .base = found.base,
                    .key = found.key,
                    .isolation = isolationOf(found.server_id, found.fingerprint),
                };
            },
        }
    }

    fn isolationOf(server_id: []const u8, fingerprint: [64]u8) Isolation {
        var identity: [256 + 65]u8 = undefined;
        const length = @min(server_id.len, 256);
        @memcpy(identity[0..length], server_id[0..length]);
        identity[length] = 0;
        @memcpy(identity[length + 1 ..][0..64], &fingerprint);
        return .of(.inbox, identity[0 .. length + 65]);
    }

    /// Forgets the binding and the key; requests in flight finish into a
    /// Product that no longer accepts them.
    fn dropBinding(self: *Coordinator) void {
        var current = self.bound orelse return;
        self.bound = null;
        self.retire_fn(self.retire_context, current.isolation);
        current.release(self.allocator);
        if (self.stream) |job| job.cancelStream(self.io);
        inline for (read_slots) |name| if (@field(self, name)) |job| job.cancellation.cancel();
        self.answerReads(.stale_binding);
    }

    /// Answers every Renderer read that has not started or is held, and
    /// those running with a reply, with one state.
    fn answerReads(self: *Coordinator, state: inbox.ConversationState) void {
        if (self.page_next) |work| respondPageState(work.reply, work.peer.slice(), state);
        self.page_next = null;
        if (self.held) |work| respondPageState(work.reply, work.peer.slice(), state);
        self.held = null;
        self.held_refresh = null;
        if (self.remote_next) |work| if (work.kind == .before) respondPageState(work.kind.before.reply, work.peer.slice(), state);
        self.remote_next = null;
        if (self.page) |job| if (!job.replied) {
            respondPageState(job.work.page.reply, job.work.page.peer.slice(), state);
            job.replied = true;
            job.cancellation.cancel();
        };
        if (self.remote) |job| if (!job.replied and job.work.remote.kind == .before) {
            respondPageState(job.work.remote.kind.before.reply, job.work.remote.peer.slice(), state);
            job.replied = true;
            job.cancellation.cancel();
        };
        const task_state: inbox.TaskState = switch (state) {
            .superseded => .superseded,
            .stale_binding => .stale_binding,
            else => .unavailable,
        };
        if (state == .stale_binding or state == .superseded) {
            if (self.task_next) |work| respondTaskState(work.reply, task_state);
            if (self.file_next) |work| respondFileState(work.reply, if (state == .superseded) .superseded else .stale_binding);
            if (self.people_next) |work| respondPeopleState(work.reply, if (state == .superseded) .superseded else .stale_binding);
            self.task_next = null;
            self.file_next = null;
            self.people_next = null;
        }
    }

    fn startJob(self: *Coordinator, work: Work) !*Job {
        const bound = self.bound orelse return error.Unbound;
        const base = try self.allocator.dupe(u8, bound.base);
        errdefer self.allocator.free(base);
        const key = try self.allocator.dupe(u8, bound.key);
        errdefer {
            std.crypto.secureZero(u8, key);
            self.allocator.free(key);
        }
        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        errdefer arena.deinit();
        // Product lends the read events until its next call: they are
        // copied before any.
        var owned = work;
        if (owned == .sync) if (owned.sync.work == .apply_reads) {
            owned.sync.work.apply_reads = try copyFacts(arena.allocator(), work.sync.work.apply_reads);
        };
        var identity: ?inbox.JobIdentity = null;
        self.call(.{ .identity = &identity });
        // Likewise the confirmed ids, lent until the next call.
        var confirmed: []const inbox.Id = &.{};
        self.call(.{ .confirmed = &confirmed });
        const kept = try arena.allocator().dupe(inbox.Id, confirmed);
        job.* = .{
            .log_sink = self.log_sink,
            .allocator = self.allocator,
            .transport = self.transport,
            .base = base,
            .key = key,
            .isolation = bound.isolation,
            .connection = bound.isolation.digest,
            .store = self.store(),
            .page_mutex = &self.page_mutex,
            .current_epoch = &self.epoch,
            .epoch = self.fence,
            .work = owned,
            .cancellation = .{ .io = self.io },
            .wake_context = self.host.context,
            .wake_fn = self.host.wake_fn,
            .arena = arena,
            .identity = identity,
            .confirmed = kept,
        };
        job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
        return job;
    }

    /// The user's retry: every delay goes, and the connection is looked for
    /// again when its credential could not be read.
    pub fn retry(self: *Coordinator, binding: u64) inbox.CommandOutcome {
        self.assertMain();
        if (self.stopped) return .unavailable;
        if (self.bound == null) {
            if (self.find_retry_at != null) self.observe(true);
            self.reconcile();
            return .rejected;
        }
        var outcome: inbox.CommandOutcome = .unavailable;
        self.call(.{ .retry = .{ .now_ms = self.now(), .binding = binding, .out = &outcome } });
        self.reconcile();
        return outcome;
    }

    /// The Bridge connection ended: every pending read is answered now, and
    /// a result that arrives later is dropped instead of sent.
    pub fn cancelReads(self: *Coordinator) void {
        self.assertMain();
        self.answerReads(.superseded);
        if (self.people) |job| if (!job.replied) {
            respondPeopleState(job.work.people.reply, .superseded);
            job.replied = true;
            job.cancellation.cancel();
        };
        if (self.task) |job| if (!job.replied) {
            respondTaskState(job.work.task.reply, .superseded);
            job.replied = true;
            job.cancellation.cancel();
        };
        if (self.file) |job| if (!job.replied) {
            respondFileState(job.work.file.reply, .superseded);
            job.replied = true;
            job.cancellation.cancel();
        };
        // A send runs to its end; only its answer is no longer sent.
        if (self.send) |job| if (!job.replied) {
            respondSendState(job.work.send.reply, .superseded);
            job.replied = true;
        };
    }

    /// Sends one message to a conversation Product can name. Returns false
    /// when the request cannot be answered at all; the caller then fails it
    /// as a Bridge error.
    pub fn sendMessage(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: inbox.SendRequest) bool {
        self.assertMain();
        const target = reply(responder, bridge_id, request.binding, request.request_id) orelse return false;
        _ = inbox.Id.init(request.peer) catch return false;
        if (!inbox.sendableText(request.text)) return false;
        const request_key = RequestKey.init(request.request_key) orelse return false;
        if (self.stopped or self.bound == null) {
            respondSendState(target, .unavailable);
            return true;
        }
        var accepted = false;
        self.call(.{ .accepts = .{ .binding = request.binding, .out = &accepted } });
        if (!accepted) {
            respondSendState(target, .stale_binding);
            return true;
        }
        var to: ?inbox.Id = null;
        self.call(.{ .send_target = .{ .binding = request.binding, .peer = request.peer, .out = &to } });
        const address = to orelse {
            respondSendState(target, .unknown_peer);
            return true;
        };
        if (self.send != null) {
            respondSendState(target, .busy);
            return true;
        }
        var body: std.Io.Writer.Allocating = .init(self.allocator);
        inbox.writeSendBody(&body.writer, address.slice(), request.text) catch |err| {
            body.deinit();
            self.recordLocalFailure(.send, .encode, err);
            respondSendState(target, .failed);
            return true;
        };
        const owned = body.toOwnedSlice() catch |err| {
            body.deinit();
            self.recordLocalFailure(.send, .encode, err);
            respondSendState(target, .failed);
            return true;
        };
        self.send = self.startJob(.{ .send = .{
            .reply = target,
            .body = owned,
            .request_key = request_key,
            .log_id = .generate(self.io),
        } }) catch |err| {
            self.allocator.free(owned);
            self.recordLocalFailure(.send, .start, err);
            respondSendState(target, .failed);
            return true;
        };
        self.reconcileTimer();
        return true;
    }

    /// The user saw this conversation through `up_to`: Product decides
    /// whether and when it is marked on MetaTeam.
    pub fn markRead(self: *Coordinator, binding: u64, peer: []const u8, up_to: []const u8) inbox.CommandOutcome {
        self.assertMain();
        if (self.stopped or self.bound == null) return .unavailable;
        var outcome: inbox.CommandOutcome = .unavailable;
        self.call(.{ .mark_read = .{ .binding = binding, .peer = peer, .up_to = up_to, .out = &outcome } });
        self.reconcile();
        return outcome;
    }

    pub fn loadEarlier(self: *Coordinator, binding: u64) inbox.CommandOutcome {
        self.assertMain();
        if (self.stopped) return .unavailable;
        var outcome: inbox.CommandOutcome = .unavailable;
        self.call(.{ .load_earlier = .{ .binding = binding, .out = &outcome } });
        self.reconcile();
        return outcome;
    }

    fn reply(responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, binding: u64, request_id: u64) ?Reply {
        if (bridge_id.len > max_bridge_id_bytes) return null;
        var value: Reply = .{ .responder = responder, .bridge_id = .{ .len = bridge_id.len }, .binding = binding, .request_id = request_id };
        @memcpy(value.bridge_id.bytes[0..bridge_id.len], bridge_id);
        return value;
    }

    /// One page of a conversation from the mirror. Opening one also reads
    /// its newest page from MetaTeam, so edits and read marks come in.
    /// Returns false when the request cannot be answered at all.
    pub fn readConversation(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: ConversationRequest) bool {
        self.assertMain();
        const target = reply(responder, bridge_id, request.binding, request.request_id) orelse return false;
        const peer = inbox.Id.init(request.peer) catch return false;
        const anchor: ?inbox.Id = if (request.anchor) |value| inbox.Id.init(value) catch return false else null;
        if ((request.kind == .before) != (anchor != null)) return false;
        if ((request.kind == .changes) != (request.since != null)) return false;
        if (self.stopped or self.bound == null) {
            respondPageState(target, request.peer, .unavailable);
            return true;
        }
        var admission: inbox.Admission = .unavailable;
        self.call(.{ .admit_conversation = .{ .binding = request.binding, .peer = request.peer, .out = &admission } });
        const state: ?inbox.ConversationState = switch (admission) {
            .run, .hold => null,
            .stale_binding => .stale_binding,
            .unknown_peer => .unknown_peer,
            .unavailable => .unavailable,
            .forbidden => .forbidden,
            .failed => .failed,
        };
        if (state) |value| {
            respondPageState(target, request.peer, value);
            return true;
        }
        const work: PageWork = .{ .reply = target, .peer = peer, .kind = request.kind, .anchor = anchor, .since = request.since orelse 0 };
        if (request.kind == .latest) self.call(.{ .view_conversation = .{ .binding = request.binding, .peer = request.peer } });
        if (admission == .hold) {
            if (request.kind != .latest) {
                respondPageState(target, request.peer, .failed);
                return true;
            }
            if (self.held) |previous| respondPageState(previous.reply, previous.peer.slice(), .superseded);
            self.held = work;
            self.held_refresh = peer;
            self.reconcile();
            return true;
        }
        if (request.kind == .latest) self.queueRemote(.{ .peer = peer, .kind = .refresh });
        self.queuePage(work);
        self.reconcile();
        return true;
    }

    /// A newer conversation read replaces one still waiting or running.
    fn queuePage(self: *Coordinator, work: PageWork) void {
        if (self.page_next) |previous| respondPageState(previous.reply, previous.peer.slice(), .superseded);
        self.page_next = work;
        if (self.page) |job| if (!job.replied) {
            respondPageState(job.work.page.reply, job.work.page.peer.slice(), .superseded);
            job.replied = true;
            job.superseded = true;
        };
    }

    /// The same member's request queues behind the one in flight; another
    /// member's cancels both.
    fn queueRemote(self: *Coordinator, work: RemoteWork) void {
        if (self.remote) |job| if (!job.work.remote.peer.eql(work.peer.slice())) {
            if (!job.replied and job.work.remote.kind == .before) {
                respondPageState(job.work.remote.kind.before.reply, job.work.remote.peer.slice(), .superseded);
                job.replied = true;
            }
            job.superseded = true;
            job.cancellation.cancel();
        };
        if (self.remote_next) |previous| if (previous.kind == .before) respondPageState(previous.kind.before.reply, previous.peer.slice(), .superseded);
        self.remote_next = work;
    }

    pub fn readTask(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: TaskRequest) bool {
        self.assertMain();
        const target = reply(responder, bridge_id, request.binding, request.request_id) orelse return false;
        const task = inbox.Id.init(request.task) catch return false;
        if (!inbox.validTaskId(task.slice())) return false;
        if (self.stopped or self.bound == null) {
            respondTaskState(target, .unavailable);
            return true;
        }
        var accepted = false;
        self.call(.{ .accepts = .{ .binding = request.binding, .out = &accepted } });
        if (!accepted) {
            respondTaskState(target, .stale_binding);
            return true;
        }
        _ = self.management.record_detail_fn(self.management.context, request.binding, task, null);
        if (self.task_next) |previous| respondTaskState(previous.reply, .superseded);
        self.task_next = .{ .reply = target, .task = task };
        if (self.task) |job| if (!job.replied) {
            respondTaskState(job.work.task.reply, .superseded);
            job.replied = true;
            job.superseded = true;
            job.cancellation.cancel();
        };
        self.reconcile();
        return true;
    }

    /// Reads the file's detail again for a fresh download address and opens
    /// it in the system browser. The address never reaches the Renderer.
    pub fn openFile(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: FileOpenRequest) bool {
        self.assertMain();
        const target = reply(responder, bridge_id, request.binding, request.request_id) orelse return false;
        const file = inbox.Id.init(request.file) catch return false;
        if (!inbox.validTaskId(file.slice())) return false;
        if (self.stopped or self.bound == null) {
            respondFileState(target, .unavailable);
            return true;
        }
        var accepted = false;
        self.call(.{ .accepts = .{ .binding = request.binding, .out = &accepted } });
        if (!accepted) {
            respondFileState(target, .stale_binding);
            return true;
        }
        if (self.file_next) |previous| respondFileState(previous.reply, .superseded);
        self.file_next = .{ .reply = target, .task = file };
        if (self.file) |job| if (!job.replied) {
            respondFileState(job.work.file.reply, .superseded);
            job.replied = true;
            job.superseded = true;
            job.cancellation.cancel();
        };
        self.reconcile();
        return true;
    }

    /// Read the directory for the open inbox. A newer request replaces a pending read.
    pub fn listPeople(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: inbox.PeopleRequest) bool {
        self.assertMain();
        const target = reply(responder, bridge_id, request.binding, request.request_id) orelse return false;
        if (self.stopped or self.bound == null) {
            respondPeopleState(target, .unavailable);
            return true;
        }
        var accepted = false;
        self.call(.{ .accepts = .{ .binding = request.binding, .out = &accepted } });
        if (!accepted) {
            respondPeopleState(target, .stale_binding);
            return true;
        }
        if (self.people_next) |previous| respondPeopleState(previous.reply, .superseded);
        self.people_next = .{ .reply = target };
        if (self.people) |job| if (!job.replied) {
            respondPeopleState(job.work.people.reply, .superseded);
            job.replied = true;
            job.superseded = true;
            job.cancellation.cancel();
        };
        self.reconcile();
        return true;
    }

    pub fn drain(self: *Coordinator) void {
        self.assertMain();
        if (self.stopped) return;
        self.settle();
        self.reconcile();
    }

    fn ofCurrentIdentity(self: *const Coordinator, job: *const Job) bool {
        return job.epoch == self.epoch.load(.acquire);
    }

    fn settle(self: *Coordinator) void {
        const now_ms = self.now();
        const wall_ms = self.wallMilliseconds();
        self.settleSend();
        if (self.forward) |job| {
            // A batch committed while the read goes on: the first one opens
            // what waited for the mirror to have anything.
            const batches = job.batches.load(.acquire);
            if (batches != self.forward_batches and self.ofCurrentIdentity(job)) {
                self.forward_batches = batches;
                self.call(.{ .forward_committed = .{ .id = job.work.forward.id, .revision = job.batch_revision.load(.acquire) } });
            }
            if (job.finished.load(.acquire)) {
                job.join();
                self.forward = null;
                self.forward_batches = 0;
                if (job.store_error) |err| self.storageFailed(err);
                if (self.ofCurrentIdentity(job)) self.call(.{ .complete_forward = .{ .now_ms = now_ms, .wall_ms = wall_ms, .id = job.work.forward.id, .result = .{
                    .commit = job.commit,
                    .complete = job.complete,
                    .failure = if (job.commit.mismatch.len != 0) null else job.failure,
                } } });
                job.destroy();
            }
        }
        if (self.sync) |job| if (job.finished.load(.acquire)) {
            job.join();
            self.sync = null;
            if (job.store_error) |err| self.storageFailed(err);
            if (self.ofCurrentIdentity(job)) {
                const sync = job.work.sync;
                const result: inbox.SyncResult = if (job.failure) |failure| .{ .failed = failure } else switch (sync.work) {
                    .me_check => if (job.me) |me| .{ .me = me } else .{ .failed = .{ .content = null } },
                    .read => if (job.read) |outcome| .{ .read = outcome } else .{ .failed = .{ .content = null } },
                    .rebuild => .{ .rebuilt = job.rebuilt orelse 0 },
                    .apply_reads => if (job.applied) .applied else .{ .failed = .{ .content = null } },
                    .unread_refresh => if (job.unread) |*unread| .{ .unread = unread } else .{ .failed = .{ .content = null } },
                    .list_backfill => if (job.backfill) |page| .{ .backfill = .{ .raw = page.raw, .limit = page.limit, .commit = job.commit } } else .{ .failed = .{ .content = null } },
                };
                self.call(.{ .complete_sync = .{ .now_ms = now_ms, .wall_ms = wall_ms, .id = sync.id, .result = result } });
            }
            job.destroy();
        };
        if (self.list) |job| if (job.finished.load(.acquire)) {
            job.join();
            self.list = null;
            if (job.store_error) |err| self.storageFailed(err);
            self.call(.{ .complete_list = .{ .id = job.work.list.id, .result = job.list orelse .failed } });
            job.destroy();
        };
        if (self.page) |job| if (job.finished.load(.acquire)) {
            job.join();
            self.page = null;
            if (job.store_error) |err| self.storageFailed(err);
            self.settlePage(job);
            job.destroy();
        };
        if (self.remote) |job| if (job.finished.load(.acquire)) {
            job.join();
            self.remote = null;
            if (job.store_error) |err| self.storageFailed(err);
            self.settleRemote(job);
            job.destroy();
        };
        if (self.task) |job| if (job.finished.load(.acquire)) {
            job.join();
            self.task = null;
            const work = job.work.task;
            var accepted = false;
            self.call(.{ .accepts = .{ .binding = work.reply.binding, .out = &accepted } });
            if (job.replied) {
                // Already answered; nothing is sent twice.
            } else if (job.superseded) {
                respondTaskState(work.reply, .superseded);
            } else if (!accepted) {
                respondTaskState(work.reply, .stale_binding);
            } else if (job.detail) |*detail| {
                self.respondTask(work, detail);
            } else {
                respondTaskState(work.reply, requestState(inbox.TaskState, job.status));
            }
            job.destroy();
        };
        if (self.file) |job| if (job.finished.load(.acquire)) {
            job.join();
            self.file = null;
            const work = job.work.file;
            var accepted = false;
            self.call(.{ .accepts = .{ .binding = work.reply.binding, .out = &accepted } });
            if (job.replied) {
                // Already answered; nothing is sent twice.
            } else if (job.superseded) {
                respondFileState(work.reply, .superseded);
            } else if (!accepted) {
                respondFileState(work.reply, .stale_binding);
            } else if (job.detail) |*detail| {
                respondFileState(work.reply, self.openDownload(detail, job.key));
            } else {
                respondFileState(work.reply, requestState(inbox.FileOpenState, job.status));
            }
            job.destroy();
        };
        if (self.people) |job| if (job.finished.load(.acquire)) {
            job.join();
            self.people = null;
            const work = job.work.people;
            var accepted = false;
            self.call(.{ .accepts = .{ .binding = work.reply.binding, .out = &accepted } });
            if (job.replied) {
                // Already answered; nothing is sent twice.
            } else if (job.superseded) {
                respondPeopleState(work.reply, .superseded);
            } else if (!accepted) {
                respondPeopleState(work.reply, .stale_binding);
            } else if (job.people) |members| {
                self.call(.{ .record_people = .{ .binding = work.reply.binding, .members = members } });
                respondPeople(self.allocator, work.reply, members);
            } else {
                respondPeopleState(work.reply, requestState(inbox.PeopleState, job.status));
            }
            job.destroy();
        };
    }

    fn settlePage(self: *Coordinator, job: *Job) void {
        const work = job.work.page;
        if (job.replied) return;
        if (job.superseded) return respondPageState(work.reply, work.peer.slice(), .superseded);
        if (!self.ofCurrentIdentity(job)) return respondPageState(work.reply, work.peer.slice(), .unavailable);
        const page = job.page orelse return respondPageState(work.reply, work.peer.slice(), .failed);
        // Nothing more kept locally, and MetaTeam may have more: ask it once.
        if (work.kind == .before and !work.remote_done and page.complete and page.messages.len == 0 and page.history_open) {
            self.queueRemote(.{ .peer = work.peer, .kind = .{ .before = work } });
            return;
        }
        self.respondConversation(work, &page);
    }

    fn settleRemote(self: *Coordinator, job: *Job) void {
        const work = job.work.remote;
        if (self.ofCurrentIdentity(job)) if (job.identity) |identity| self.call(.{ .observed = .{ .epoch = identity.epoch, .commit = job.commit } });
        if (work.kind != .before or job.replied) return;
        const page_work = work.kind.before;
        if (job.superseded) return respondPageState(page_work.reply, work.peer.slice(), .superseded);
        if (!self.ofCurrentIdentity(job)) return respondPageState(page_work.reply, work.peer.slice(), .unavailable);
        if (job.failure) |failure| switch (failure) {
            .not_found => return respondPageState(page_work.reply, work.peer.slice(), .not_found),
            .refused => return respondPageState(page_work.reply, work.peer.slice(), .forbidden),
            else => return respondPageState(page_work.reply, work.peer.slice(), .failed),
        };
        // Now the mirror has what MetaTeam had: answer from it.
        var next = page_work;
        next.remote_done = true;
        self.queuePage(next);
    }

    /// What MetaTeam answered is a fact about the message, so it is
    /// answered even when the connection changed meanwhile.
    fn settleSend(self: *Coordinator) void {
        const job = self.send orelse return;
        if (!job.finished.load(.acquire)) return;
        job.join();
        self.send = null;
        defer job.destroy();
        const work = &job.work.send;
        const state = inbox.sendState(job.send_status);
        // Taken, or perhaps taken: only the forward sync brings it.
        if (state == .sent or state == .failed) self.call(.{ .sent = work.reply.binding });
        if (job.replied) return;
        respondSend(self.allocator, work.reply, state, if (job.sent) |*message| message else null);
    }

    /// What the inbox was doing when it failed on this device, before any
    /// request reached the service.
    const LocalRequest = enum { send, page, remote, task, file, people, open_file, forward, list, sync, stream };

    /// Records once a request that failed here, before it reached the
    /// service; the service's refusals are inbox.request_rejected. A
    /// coordinator that is not bound has nothing to start, and is not a
    /// failure. A request the person is waiting on is an error; the
    /// background's own work is a warning.
    fn recordLocalFailure(self: *const Coordinator, request: LocalRequest, stage: enum { encode, start, open }, err: anyerror) void {
        if (err == error.Unbound) return;
        const sink = self.log_sink orelse return;
        const level: log.Level = switch (request) {
            .send, .page, .remote, .task, .file, .people, .open_file => .@"error",
            .forward, .list, .sync, .stream => .warn,
        };
        sink.record(level, .@"inbox.request_failed", .{
            .request = request,
            .stage = stage,
            .@"error" = err,
            .origin = switch (err) {
                error.OutOfMemory, error.WrongThread => log.Origin.internal,
                // A thread the system would not start, or a page it would
                // not open.
                else => if (stage == .encode) log.Origin.internal else log.Origin.environment,
            },
        });
    }

    fn openDownload(self: *Coordinator, detail: *const inbox.Detail, key: []const u8) inbox.FileOpenState {
        const url = switch (detail.kind) {
            .file => |file| file.download_url orelse return .not_downloadable,
            else => return .not_downloadable,
        };
        if (url.len > native_sdk.platform.max_external_url_bytes or !inbox.validDownloadUrl(url, key)) return .not_downloadable;
        self.host.open_fn(self.host.context, url) catch |err| {
            self.recordLocalFailure(.open_file, .open, err);
            return .failed;
        };
        return .opened;
    }

    fn reconcile(self: *Coordinator) void {
        if (self.stopped) return;
        self.observe(false);
        // What the long connection said comes first: an `org` among it
        // changes the identity every other job starts under.
        self.settleStream();
        self.followIdentity();
        self.reopenMirror();
        if (self.bound != null) {
            const now_ms = self.now();
            self.call(.{ .tick = now_ms });
            self.reconcileStream(now_ms);
            self.releaseHeld();
            if (self.store() != null) {
                if (self.forward == null) {
                    var forward: ?inbox.ForwardStart = null;
                    self.call(.{ .begin_forward = .{ .now_ms = now_ms, .out = &forward } });
                    if (forward) |value| self.forward = self.startJob(.{ .forward = value }) catch |err| failed: {
                        self.recordLocalFailure(.forward, .start, err);
                        self.call(.{ .complete_forward = .{ .now_ms = now_ms, .wall_ms = 0, .id = value.id, .result = .{ .failure = .{ .transport = .{} } } } });
                        break :failed null;
                    };
                }
                if (self.list == null) {
                    var list: ?inbox.ListStart = null;
                    self.call(.{ .begin_list = &list });
                    if (list) |value| self.list = self.startJob(.{ .list = value }) catch |err| failed: {
                        self.recordLocalFailure(.list, .start, err);
                        self.call(.{ .complete_list = .{ .id = value.id, .result = .failed } });
                        break :failed null;
                    };
                }
                if (self.page == null) if (self.page_next) |work| {
                    self.page_next = null;
                    self.page = self.startJob(.{ .page = work }) catch |err| failed: {
                        self.recordLocalFailure(.page, .start, err);
                        respondPageState(work.reply, work.peer.slice(), .failed);
                        break :failed null;
                    };
                };
                if (self.remote == null) if (self.remote_next) |work| {
                    self.remote_next = null;
                    self.remote = self.startJob(.{ .remote = work }) catch |err| failed: {
                        self.recordLocalFailure(.remote, .start, err);
                        if (work.kind == .before) respondPageState(work.kind.before.reply, work.peer.slice(), .failed);
                        break :failed null;
                    };
                };
            }
            if (self.sync == null and self.mirror.broken == null) {
                var sync: ?inbox.SyncStart = null;
                self.call(.{ .begin_sync = .{ .now_ms = now_ms, .out = &sync } });
                if (sync) |value| self.sync = self.startJob(.{ .sync = value }) catch |err| failed: {
                    self.recordLocalFailure(.sync, .start, err);
                    self.call(.{ .complete_sync = .{ .now_ms = now_ms, .wall_ms = 0, .id = value.id, .result = .{ .failed = .{ .transport = .{} } } } });
                    break :failed null;
                };
            }
            if (self.task == null) if (self.task_next) |work| {
                self.task_next = null;
                self.task = self.startJob(.{ .task = work }) catch |err| failed: {
                    self.recordLocalFailure(.task, .start, err);
                    respondTaskState(work.reply, .failed);
                    break :failed null;
                };
            };
            if (self.file == null) if (self.file_next) |work| {
                self.file_next = null;
                self.file = self.startJob(.{ .file = work }) catch |err| failed: {
                    self.recordLocalFailure(.file, .start, err);
                    respondFileState(work.reply, .failed);
                    break :failed null;
                };
            };
            if (self.people == null) if (self.people_next) |work| {
                self.people_next = null;
                self.people = self.startJob(.{ .people = work }) catch |err| failed: {
                    self.recordLocalFailure(.people, .start, err);
                    respondPeopleState(work.reply, .failed);
                    break :failed null;
                };
            };
        }
        self.reconcileTimer();
    }

    /// An identity change drops everything of the old one: the fence moves
    /// on, running mirror jobs are cancelled and their Renderer reads
    /// answered. On `org` the long connection moves the shared epoch first,
    /// so commits of the identity it ended stop at once; the fence follows
    /// only once Product has that `org`. A fence that followed past an `org`
    /// still in the mailbox would let jobs started under the identity it
    /// ended commit again. So the check and the move happen under the
    /// mailbox's lock, where the worker posts `org` and moves the epoch.
    fn followIdentity(self: *Coordinator) void {
        while (true) {
            var epoch: u64 = self.product_epoch;
            self.call(.{ .epoch = &epoch });
            const stream = self.stream;
            if (stream) |job| {
                job.mail_mutex.lockUncancelable(self.io);
                if (job.mail.org) {
                    job.mail_mutex.unlock(self.io);
                    self.takeMail(job);
                    continue;
                }
            }
            const moved = epoch != self.product_epoch or self.epoch.load(.acquire) != self.fence;
            if (moved) {
                self.product_epoch = epoch;
                self.fence = self.epoch.fetchAdd(1, .acq_rel) + 1;
            }
            if (stream) |job| job.mail_mutex.unlock(self.io);
            if (!moved) return;
            break;
        }
        inline for (mirror_slots) |name| if (@field(self, name)) |job| job.cancellation.cancel();
        self.answerReads(.unavailable);
    }

    /// Hands what the long connection said, then its end once its worker is
    /// done.
    fn settleStream(self: *Coordinator) void {
        const job = self.stream orelse return;
        // Everything posted before the end is taken with it.
        const finished = job.finished.load(.acquire);
        self.takeMail(job);
        if (!finished) return;
        job.join();
        self.stream = null;
        self.call(.{ .complete_stream = .{ .now_ms = self.now(), .id = job.work.stream.id, .end = job.stream_end } });
        job.destroy();
    }

    /// Hands what the long connection said to Product, in order.
    fn takeMail(self: *Coordinator, job: *Job) void {
        var mail: Mail = blk: {
            job.mail_mutex.lockUncancelable(self.io);
            defer job.mail_mutex.unlock(self.io);
            const taken = job.mail;
            job.mail = .{};
            break :blk taken;
        };
        defer mail.deinit(self.allocator);
        const id = job.work.stream.id;
        if (mail.hello) |*event| self.call(.{ .stream_hello = .{
            .now_ms = self.now(),
            .wall_ms = self.wallMilliseconds(),
            .id = id,
            .hello = if (event.value.hello) |*hello| hello else null,
        } });
        for (mail.reads.items) |*event| self.call(.{ .stream_read = .{ .id = id, .read = if (event.value.read) |*read| read else null } });
        if (mail.overflow) self.call(.{ .stream_read = .{ .id = id, .read = null } });
        if (mail.message) self.call(.{ .stream_message = id });
        if (mail.org) self.call(.{ .stream_org = id });
    }

    /// Opens the long connection when Product wants it, the previous one
    /// joined first; ends one it no longer wants.
    fn reconcileStream(self: *Coordinator, now_ms: u64) void {
        if (self.stream) |job| {
            var wanted = false;
            self.call(.{ .stream_wanted = .{ .id = job.work.stream.id, .out = &wanted } });
            if (!wanted and !job.cancellation.cancelled()) job.cancelStream(self.io);
            return;
        }
        var opening: ?inbox.StreamStart = null;
        self.call(.{ .begin_stream = .{ .now_ms = now_ms, .out = &opening } });
        const value = opening orelse return;
        self.stream = self.startJob(.{ .stream = value }) catch |err| failed: {
            self.recordLocalFailure(.stream, .start, err);
            self.call(.{ .complete_stream = .{ .now_ms = now_ms, .id = value.id, .end = .{ .ended = null } } });
            break :failed null;
        };
    }

    /// A conversation opened before the mirror had anything runs once the
    /// first batch is in, and is answered if that cannot happen.
    fn releaseHeld(self: *Coordinator) void {
        const work = self.held orelse return;
        var admission: inbox.Admission = .unavailable;
        self.call(.{ .admit_conversation = .{ .binding = work.reply.binding, .peer = work.peer.slice(), .out = &admission } });
        const state: inbox.ConversationState = switch (admission) {
            .hold => return,
            .run => {
                self.held = null;
                if (self.held_refresh) |peer| self.queueRemote(.{ .peer = peer, .kind = .refresh });
                self.held_refresh = null;
                self.queuePage(work);
                return;
            },
            .stale_binding => .stale_binding,
            .unknown_peer => .unknown_peer,
            .unavailable => .unavailable,
            .forbidden => .forbidden,
            .failed => .failed,
        };
        self.held = null;
        self.held_refresh = null;
        respondPageState(work.reply, work.peer.slice(), state);
    }

    /// A request in flight keeps the busy timer going. The long connection
    /// counts only once it was told to end.
    fn running(self: *const Coordinator) bool {
        inline for (slots) |name| if (@field(self, name) != null) return true;
        if (self.stream) |job| if (job.cancellation.cancelled()) return true;
        return false;
    }

    fn reconcileTimer(self: *Coordinator) void {
        if (self.stopped) return;
        const busy = self.running() or self.mirror.broken != null;
        const now_ms = self.now();
        var next: ?u64 = null;
        self.call(.{ .deadline = .{ .now_ms = now_ms, .out = &next } });
        if (self.find_retry_at) |at| next = if (next) |value| @min(value, at) else at;
        if (self.stream != null) {
            const at = now_ms +| stream_look_ms;
            next = if (next) |value| @min(value, at) else at;
        }
        const ms: u64 = if (busy) busy_timer_ms else if (next) |at| @max(1, at -| now_ms) else {
            self.host.cancel_timer_fn(self.host.context, timer_id) catch {};
            return;
        };
        self.host.start_timer_fn(self.host.context, timer_id, ms *| std.time.ns_per_ms, false) catch self.shutdown();
    }

    pub fn onTimer(self: *Coordinator) void {
        self.assertMain();
        if (self.stopped) return;
        self.drain();
    }

    pub fn shutdown(self: *Coordinator) void {
        self.assertMain();
        if (self.stopped) return;
        self.stopped = true;
        self.host.cancel_timer_fn(self.host.context, timer_id) catch {};
        if (self.stream) |job| job.cancelStream(self.io);
        inline for (slots) |name| if (@field(self, name)) |job| job.cancellation.cancel();
        // A connection the server never ends ends with the cancel.
        if (self.stream) |job| {
            job.join();
            job.destroy();
            self.stream = null;
        }
        inline for (slots) |name| if (@field(self, name)) |job| {
            job.join();
            if (!job.replied) switch (job.work) {
                .page => |work| respondPageState(work.reply, work.peer.slice(), .unavailable),
                .remote => |work| if (work.kind == .before) respondPageState(work.kind.before.reply, work.peer.slice(), .unavailable),
                .task => |work| respondTaskState(work.reply, .unavailable),
                .file => |work| respondFileState(work.reply, .unavailable),
                .people => |work| respondPeopleState(work.reply, .unavailable),
                // What MetaTeam answered before the cancel stands; without
                // an answer, whether it arrived is unknown.
                .send => |work| respondSend(self.allocator, work.reply, inbox.sendState(job.send_status), if (job.sent) |*message| message else null),
                else => {},
            };
            job.destroy();
            @field(self, name) = null;
        };
        self.answerReads(.unavailable);
        if (self.task_next) |work| respondTaskState(work.reply, .unavailable);
        if (self.file_next) |work| respondFileState(work.reply, .unavailable);
        if (self.people_next) |work| respondPeopleState(work.reply, .unavailable);
        self.task_next = null;
        self.file_next = null;
        self.people_next = null;
        if (self.bound) |*bound| {
            self.retire_fn(self.retire_context, bound.isolation);
            bound.release(self.allocator);
        }
        self.bound = null;
        if (self.mirror.database) |database| database.destroy() catch {};
        self.mirror.database = null;
        self.call(.stop);
    }

    fn respondConversation(self: *Coordinator, work: PageWork, page: *const cache.Page) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const output = arena.allocator().alloc(u8, native_sdk.bridge.max_result_bytes - 256) catch
            return respondPageState(work.reply, work.peer.slice(), .failed);
        const views = arena.allocator().alloc(inbox.MessageView, page.messages.len) catch
            return respondPageState(work.reply, work.peer.slice(), .failed);
        for (page.messages, views) |*stored, *view| view.* = storedView(arena.allocator(), stored) catch
            return respondPageState(work.reply, work.peer.slice(), .failed);
        const json = fitConversationPage(output, work, page, views) orelse
            return respondPageState(work.reply, work.peer.slice(), .failed);
        work.reply.responder.success(work.reply.bridge_id.slice(), json) catch {};
    }

    /// The whole detail when it fits one Bridge result; otherwise the long
    /// parts are cut, see `shrinkDetail`.
    fn respondTask(self: *Coordinator, work: TaskWork, detail: *const inbox.Detail) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const output = arena.allocator().alloc(u8, native_sdk.bridge.max_result_bytes - 256) catch
            return respondTaskState(work.reply, .failed);
        var result = detailView(arena.allocator(), work, detail) catch
            return respondTaskState(work.reply, .failed);
        if (result.task) |*task| {
            task.canLink = self.management.record_detail_fn(self.management.context, work.reply.binding, work.task, detail.verifiedTaskId());
        }
        while (true) {
            var writer = std.Io.Writer.fixed(output);
            if (std.json.Stringify.value(result, .{}, &writer)) |_| {
                work.reply.responder.success(work.reply.bridge_id.slice(), writer.buffered()) catch {};
                return;
            } else |_| {}
            if (!shrinkDetail(&result)) return respondTaskState(work.reply, .failed);
        }
    }
};

fn optionalU64(value: ?u64) ?inbox.U64 {
    return if (value) |present| .{ .value = present } else null;
}

fn noteView(note: inbox.Note) inbox.NoteView {
    return .{ .text = note.text, .atMs = optionalU64(note.at_ms), .by = note.by };
}

/// The Renderer view of one detail. The id MetaTeam returned wins over the
/// one asked for: a renamed task answers under its current id.
fn detailView(allocator: std.mem.Allocator, work: TaskWork, detail: *const inbox.Detail) !inbox.TaskDetail {
    var result: inbox.TaskDetail = .{
        .binding = .{ .value = work.reply.binding },
        .requestId = .{ .value = work.reply.request_id },
        .state = .ready,
        .task = null,
        .file = null,
        .project = null,
    };
    switch (detail.kind) {
        .task => |*task| {
            const notes = try allocator.alloc(inbox.NoteView, task.notes.len);
            for (task.notes, notes) |note, *view| view.* = noteView(note);
            const children = try allocator.alloc(inbox.ChildView, task.children.len);
            for (task.children, children) |*child, *view| view.* = .{ .id = child.id.slice(), .name = child.name, .progress = child.progress };
            result.task = .{
                .id = if (task.id) |*id| id.slice() else work.task.slice(),
                .name = task.name,
                .progress = task.progress,
                .state = task.state,
                .path = task.path,
                .description = task.description,
                .assignees = task.assignees,
                .createdBy = task.created_by,
                .updatedAtMs = optionalU64(task.updated_at_ms),
                .lastNote = if (task.last_note) |note| noteView(note) else null,
                .notes = notes,
                .children = children,
            };
        },
        .file => |*file| result.file = .{
            .id = if (file.id) |*id| id.slice() else work.task.slice(),
            .name = file.name,
            .tag = file.tag,
            .sizeBytes = optionalU64(file.size),
            .mime = file.mime,
            .description = file.description,
            .by = file.by,
            .updatedAtMs = optionalU64(file.updated_at_ms),
            .path = file.path,
            .content = file.content,
            .contentTruncated = false,
            .downloadable = file.download_url != null,
        },
        .project => |*project| {
            const files = try allocator.alloc(inbox.ProjectFileView, project.files.len);
            for (project.files, files) |*file, *view| view.* = .{
                .id = file.id.slice(),
                .name = file.name,
                .tag = file.tag,
                .sizeBytes = optionalU64(file.size),
                .mime = file.mime,
                .by = file.by,
                .updatedAtMs = optionalU64(file.updated_at_ms),
            };
            const tags = try allocator.alloc(inbox.TagCountView, project.file_tags.len);
            for (project.file_tags, tags) |tag, *view| view.* = .{ .tag = tag.tag, .count = .{ .value = tag.count } };
            result.project = .{
                .id = if (project.id) |*id| id.slice() else work.task.slice(),
                .name = project.name,
                .description = project.description,
                .path = project.path,
                .updatedAtMs = optionalU64(project.updated_at_ms),
                .files = files,
                .filesTruncated = false,
                .fileTags = tags,
            };
        },
    }
    return result;
}

fn halved(text: []const u8) ?[]const u8 {
    return if (text.len == 0) null else inbox.utf8Prefix(text, text.len / 2);
}

/// One step towards fitting a Bridge result, longest parts first: a file's
/// content, then descriptions; a task's oldest notes, then its children;
/// a project's last files. False when nothing is left to cut.
fn shrinkDetail(result: *inbox.TaskDetail) bool {
    if (result.file) |*file| {
        if (file.content) |content| {
            file.content = halved(content);
            file.contentTruncated = true;
            return true;
        }
        if (file.description) |description| {
            file.description = halved(description);
            return true;
        }
        return false;
    }
    if (result.task) |*task| {
        if (task.description) |description| if (description.len > 4096) {
            task.description = halved(description);
            return true;
        };
        if (task.notes.len != 0) {
            task.notes = task.notes[(task.notes.len + 1) / 2 ..];
            return true;
        }
        if (task.children.len != 0) {
            task.children = task.children[0 .. task.children.len / 2];
            return true;
        }
        if (task.description) |description| {
            task.description = halved(description);
            return true;
        }
        return false;
    }
    if (result.project) |*project| {
        if (project.files.len != 0) {
            project.files = project.files[0 .. project.files.len / 2];
            project.filesTruncated = true;
            return true;
        }
        if (project.description) |description| {
            project.description = halved(description);
            return true;
        }
    }
    return false;
}

fn requestState(comptime State: type, status: ?u16) State {
    return switch (inbox.requestFailure(status)) {
        .forbidden => .forbidden,
        .not_found => .not_found,
        .failed => .failed,
    };
}

fn recipientViews(allocator: std.mem.Allocator, recipients: []const inbox.Recipient) ![]inbox.RecipientView {
    const views = try allocator.alloc(inbox.RecipientView, recipients.len);
    for (recipients, views) |*entry, *recipient| recipient.* = .{
        .peerId = entry.peer.id.slice(),
        .name = entry.peer.name.slice(),
        .read = entry.read,
        .readAtMs = if (entry.read_at_ms) |at| .{ .value = at } else null,
    };
    return views;
}

fn messageView(allocator: std.mem.Allocator, message: *const inbox.Message, unread: bool) !inbox.MessageView {
    const tasks = try allocator.alloc([]const u8, message.task_ids.len);
    for (message.task_ids, tasks) |*id, *task| task.* = id.slice();
    return .{
        .id = message.id.slice(),
        .kind = .message,
        .unavailableReason = null,
        .direction = message.direction,
        .fromPeerId = message.from.id.slice(),
        .fromName = message.from.name.slice(),
        .fromAgent = if (message.from_agent) |*agent| agent.slice() else null,
        .unread = unread,
        .recipients = try recipientViews(allocator, message.recipients),
        .text = message.text,
        .truncated = message.truncated,
        .sentAtMs = .{ .value = message.sent_at_ms },
        .taskIds = tasks,
    };
}

fn storedView(allocator: std.mem.Allocator, stored: *const cache.Stored) !inbox.MessageView {
    return switch (stored.content) {
        .message => |*message| messageView(allocator, message, stored.unread),
        .unusable => |reason| .{
            .id = stored.id.slice(),
            .kind = .unavailable,
            .unavailableReason = reason,
            .direction = null,
            .fromPeerId = null,
            .fromName = null,
            .fromAgent = null,
            .unread = stored.unread,
            .recipients = &.{},
            .text = "",
            .truncated = false,
            .sentAtMs = .{ .value = stored.order.at_ms },
            .taskIds = &.{},
        },
    };
}

/// One page in one Bridge result. A newest or earlier page leaves its
/// oldest messages for the next `before` page, and only a single message
/// larger than the whole result is cut, and marked so. A `changes` page is
/// sent whole or not at all: the Renderer then reads the newest page again.
fn fitConversationPage(output: []u8, work: PageWork, page: *const cache.Page, views: []inbox.MessageView) ?[]const u8 {
    var start: usize = 0;
    while (true) {
        const dropped = start != 0;
        var writer = std.Io.Writer.fixed(output);
        if (std.json.Stringify.value(inbox.ConversationPage{
            .binding = .{ .value = work.reply.binding },
            .requestId = .{ .value = work.reply.request_id },
            .state = .ready,
            .peerId = work.peer.slice(),
            .revision = .{ .value = page.revision },
            .messages = views[start..],
            .hasEarlier = work.kind != .changes and (page.earlier or page.history_open or dropped),
            .complete = page.complete,
        }, .{}, &writer)) |_| return writer.buffered() else |_| {}
        if (work.kind == .changes) {
            var fallback = std.Io.Writer.fixed(output);
            std.json.Stringify.value(inbox.ConversationPage{
                .binding = .{ .value = work.reply.binding },
                .requestId = .{ .value = work.reply.request_id },
                .state = .ready,
                .peerId = work.peer.slice(),
                .revision = .{ .value = page.revision },
                .messages = &.{},
                .hasEarlier = false,
                .complete = false,
            }, .{}, &fallback) catch return null;
            return fallback.buffered();
        }
        const remaining = views.len - start;
        if (remaining > 1) {
            start += @max(1, remaining / 2);
            continue;
        }
        if (remaining == 0) return null;
        const view = &views[start];
        if (view.text.len == 0) return null;
        view.text = inbox.utf8Prefix(view.text, view.text.len / 2);
        view.truncated = true;
    }
}

fn respondPageState(target: Reply, peer: []const u8, state: inbox.ConversationState) void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(inbox.ConversationPage{
        .binding = .{ .value = target.binding },
        .requestId = .{ .value = target.request_id },
        .state = state,
        .peerId = peer,
        .revision = .{ .value = 0 },
        .messages = &.{},
        .hasEarlier = false,
        .complete = false,
    }, .{}, &writer) catch {
        target.responder.fail(target.bridge_id.slice(), .internal_error, "Inbox response encoding failed") catch {};
        return;
    };
    target.responder.success(target.bridge_id.slice(), writer.buffered()) catch {};
}

fn respondTaskState(target: Reply, state: inbox.TaskState) void {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(inbox.TaskDetail{
        .binding = .{ .value = target.binding },
        .requestId = .{ .value = target.request_id },
        .state = state,
        .task = null,
        .file = null,
        .project = null,
    }, .{}, &writer) catch {
        target.responder.fail(target.bridge_id.slice(), .internal_error, "Inbox response encoding failed") catch {};
        return;
    };
    target.responder.success(target.bridge_id.slice(), writer.buffered()) catch {};
}

fn respondSendState(target: Reply, state: inbox.SendState) void {
    var buffer: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    respondSend(fixed.allocator(), target, state, null);
}

fn respondPeopleState(target: Reply, state: inbox.PeopleState) void {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(inbox.PeopleList{
        .binding = .{ .value = target.binding },
        .requestId = .{ .value = target.request_id },
        .state = state,
        .people = &.{},
    }, .{}, &writer) catch {
        target.responder.fail(target.bridge_id.slice(), .internal_error, "Inbox response encoding failed") catch {};
        return;
    };
    target.responder.success(target.bridge_id.slice(), writer.buffered()) catch {};
}

/// Every member when they fit one Bridge result; an organization too large
/// for one keeps its first members.
fn respondPeople(allocator: std.mem.Allocator, target: Reply, members: []const inbox.Member) void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const views = arena.allocator().alloc(inbox.MemberView, members.len) catch return respondPeopleState(target, .failed);
    for (members, views) |*member, *view| view.* = .{ .peerId = member.id.slice(), .username = if (member.username) |*name| name.slice() else null, .name = member.name.slice() };
    const output = arena.allocator().alloc(u8, native_sdk.bridge.max_result_bytes - 256) catch return respondPeopleState(target, .failed);
    var count = views.len;
    while (true) {
        var writer = std.Io.Writer.fixed(output);
        if (std.json.Stringify.value(inbox.PeopleList{
            .binding = .{ .value = target.binding },
            .requestId = .{ .value = target.request_id },
            .state = .ready,
            .people = views[0..count],
        }, .{}, &writer)) |_| {
            target.responder.success(target.bridge_id.slice(), writer.buffered()) catch {};
            return;
        } else |_| {}
        if (count == 0) return respondPeopleState(target, .failed);
        count /= 2;
    }
}

fn respondSend(allocator: std.mem.Allocator, target: Reply, state: inbox.SendState, message: ?*const inbox.Message) void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const view: ?inbox.MessageView = if (message) |value| messageView(arena.allocator(), value, false) catch null else null;
    var writer: std.Io.Writer.Allocating = .init(arena.allocator());
    std.json.Stringify.value(inbox.SendResult{
        .binding = .{ .value = target.binding },
        .requestId = .{ .value = target.request_id },
        .state = state,
        .message = view,
    }, .{}, &writer.writer) catch {
        target.responder.fail(target.bridge_id.slice(), .internal_error, "Inbox response encoding failed") catch {};
        return;
    };
    // A message too large for one result is still sent: shown by the sync.
    if (writer.written().len > native_sdk.bridge.max_result_bytes - 256) {
        var small: [1024]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&small);
        return respondSend(fixed.allocator(), target, state, null);
    }
    target.responder.success(target.bridge_id.slice(), writer.written()) catch {};
}

fn respondFileState(target: Reply, state: inbox.FileOpenState) void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(inbox.FileOpen{
        .binding = .{ .value = target.binding },
        .requestId = .{ .value = target.request_id },
        .state = state,
    }, .{}, &writer) catch {
        target.responder.fail(target.bridge_id.slice(), .internal_error, "Inbox response encoding failed") catch {};
        return;
    };
    target.responder.success(target.bridge_id.slice(), writer.buffered()) catch {};
}

// ---------------------------------------------------------------------------
// Tests: a real Product inbox Runtime behind its Management capability, a
// scripted transport, a scripted connection source and a mirror in memory.
// No network.

const testing = std.testing;
const sentinel_key = "mtk-SENTINEL-7f3a";

const TestManagement = struct {
    runtime: inbox.Runtime,
    /// Runs once, at the next `.epoch` call, where the main thread follows
    /// the identity: what a worker may do just then.
    on_epoch: ?struct { context: *anyopaque, run_fn: *const fn (*anyopaque) void } = null,

    fn management(self: *TestManagement) inbox.Management {
        return .{ .context = self, .call_fn = callFn, .record_detail_fn = recordDetail };
    }
    fn callFn(context: *anyopaque, value: inbox.Call) void {
        const self: *TestManagement = @ptrCast(@alignCast(context));
        if (value == .epoch) if (self.on_epoch) |hook| {
            self.on_epoch = null;
            hook.run_fn(hook.context);
        };
        _ = self.runtime.dispatch(value) catch unreachable;
    }
    fn recordDetail(context: *anyopaque, binding: u64, requested: inbox.Id, canonical: ?inbox.Id) bool {
        const self: *TestManagement = @ptrCast(@alignCast(context));
        return self.runtime.recordDetail(binding, requested, canonical);
    }
};

const TestHost = struct {
    main_thread: std.Thread.Id,
    now_ms: u64 = 1000,
    timer_ms: ?u64 = null,
    opens: usize = 0,
    /// Wakes that reached the main thread, and every attempt.
    wakes: std.atomic.Value(u32) = .init(0),
    wake_attempts: std.atomic.Value(u32) = .init(0),
    /// The next this many wakes fail.
    failing_wakes: std.atomic.Value(u32) = .init(0),

    fn host(self: *TestHost) Host {
        return .{ .context = self, .wake_fn = wake, .start_timer_fn = startTimer, .cancel_timer_fn = cancelTimer, .open_fn = open, .on_main_thread_fn = onMain };
    }
    fn clock(self: *TestHost) Clock {
        return .{ .injected = .{ .context = self, .now_ms_fn = now } };
    }
    fn of(context: ?*anyopaque) *TestHost {
        return @ptrCast(@alignCast(context.?));
    }
    fn now(context: *anyopaque) u64 {
        return of(context).now_ms;
    }
    fn open(context: ?*anyopaque, _: []const u8) anyerror!void {
        of(context).opens += 1;
    }
    fn wake(context: ?*anyopaque) anyerror!void {
        const self = of(context);
        _ = self.wake_attempts.fetchAdd(1, .acq_rel);
        var failing = self.failing_wakes.load(.acquire);
        while (failing != 0) failing = self.failing_wakes.cmpxchgWeak(failing, failing - 1, .acq_rel, .acquire) orelse return error.WakeFailed;
        _ = self.wakes.fetchAdd(1, .acq_rel);
        testing.io.futexWake(u32, &self.wakes.raw, std.math.maxInt(u32));
    }
    /// Waits, at most five seconds, for `count` wakes after `seen` to reach
    /// the main thread: the only way these tests learn a worker has news.
    fn awaitWakes(self: *TestHost, seen: u32, count: u32) !void {
        var rounds: usize = 0;
        while (true) : (rounds += 1) {
            const delivered = self.wakes.load(.acquire);
            if (delivered -% seen >= count) return;
            if (rounds == 500) return error.NoWake;
            testing.io.futexWaitTimeout(u32, &self.wakes.raw, delivered, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
        }
    }
    fn awaitAttempt(self: *TestHost, seen: u32) !void {
        var rounds: usize = 0;
        while (self.wake_attempts.load(.acquire) == seen) : (rounds += 1) {
            if (rounds == 500) return error.NoWake;
            std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
        }
    }
    fn startTimer(context: ?*anyopaque, _: u64, ns: u64, _: bool) anyerror!void {
        of(context).timer_ms = ns / std.time.ns_per_ms;
    }
    fn cancelTimer(context: ?*anyopaque, _: u64) anyerror!void {
        of(context).timer_ms = null;
    }
    fn onMain(context: ?*anyopaque) bool {
        return std.Thread.getCurrentId() == of(context).main_thread;
    }
};

const TestSource = struct {
    generation: ?u64 = 1,
    result: enum { none, unavailable, found } = .found,
    fingerprint: [64]u8 = @splat('a'),
    base: []const u8 = "http://192.0.2.10:8080/team",
    finds: usize = 0,

    fn source(self: *TestSource) Source {
        return .{ .context = self, .generation_fn = generationOf, .find_fn = find };
    }
    fn generationOf(context: *anyopaque) ?u64 {
        return @as(*TestSource, @ptrCast(@alignCast(context))).generation;
    }
    fn find(context: *anyopaque, allocator: std.mem.Allocator, _: u64) FindResult {
        const self: *TestSource = @ptrCast(@alignCast(context));
        self.finds += 1;
        return switch (self.result) {
            .none => .none,
            .unavailable => .unavailable,
            .found => foundCopy(allocator, "server-1", self.fingerprint, self.base, sentinel_key) catch unreachable,
        };
    }
};

/// One message, then elements without ids: a full first page, so history
/// goes on before it.
const incomplete_first = "{\"data\":{\"messages\":[{\"id\":\"7\",\"at\":1795428968292,\"direction\":\"in\",\"from\":{\"id\":\"ann\",\"name\":\"Ann\"},\"text\":\"hello\",\"readAt\":null}" ++ (",{}" ** 499) ++ "]}}";
const empty_list = "{\"data\":{\"messages\":[]}}";

const stream_piece_bytes = 1024;

/// The long connection a test scripts. Until it is opened, a connection
/// answers nothing and waits to be cancelled, as one whose head never comes.
const TestEvents = struct {
    mutex: std.Io.Mutex = .init,
    open: bool = false,
    /// How each connection answers.
    status: u16 = 200,
    /// Bytes for the connection, delivered as they are pushed.
    pending: std.ArrayList(u8) = .empty,
    /// End the connection once what is pending is delivered.
    close: bool = false,
    connections: std.atomic.Value(u32) = .init(0),
    /// The bound for the hello, as the HTTP adapter sets it; the job's own
    /// when null.
    hello_ms: ?u64 = null,

    fn push(self: *TestEvents, bytes: []const u8) void {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.pending.appendSlice(testing.allocator, bytes) catch unreachable;
    }
    fn end(self: *TestEvents) void {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.close = true;
    }
    fn deinit(self: *TestEvents) void {
        self.pending.deinit(testing.allocator);
    }

    fn serve(self: *TestEvents, sink: *std.Io.Writer, cancellation: *http.Cancellation) http.Error!http.Response {
        _ = self.connections.fetchAdd(1, .acq_rel);
        // The hello must come within its bound, as the adapter has it.
        cancellation.until_ms.store(http.Cancellation.now(testing.io) +| (self.hello_ms orelse cancellation.event_ms), .release);
        while (!cancellation.cancelled()) {
            const until = cancellation.until_ms.load(.acquire);
            if (until != 0 and http.Cancellation.now(testing.io) >= until) return error.Timeout;
            self.mutex.lockUncancelable(testing.io);
            const open = self.open;
            const status = self.status;
            const bytes = self.pending.toOwnedSlice(testing.allocator) catch unreachable;
            const close = self.close;
            if (close and open) self.close = false;
            self.mutex.unlock(testing.io);
            defer testing.allocator.free(bytes);
            if (open) {
                if (status != 200) return .{ .status = status };
                if (bytes.len != 0) {
                    sink.writeAll(bytes) catch return error.ResponseTooLarge;
                    sink.flush() catch return error.ResponseTooLarge;
                }
                if (close) return .{ .status = 200 };
            }
            cancellation.state.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake } }) catch {};
        }
        return error.Cancelled;
    }
};

const TestTransport = struct {
    events: TestEvents = .{},
    mutex: std.Io.Mutex = .init,
    urls: [64][320]u8 = undefined,
    url_lens: [64]usize = @splat(0),
    /// Which requests went as a forward sync, on the standing lane.
    forwards: [64]bool = @splat(false),
    count: usize = 0,
    keys_ok: bool = true,
    me: []const u8 = "{\"data\":{\"id\":\"u-me\",\"username\":\"me_u\",\"name\":\"Me\"}}",
    status: u16 = 200,
    me_offline: bool = false,
    unread: []const u8 = "{\"data\":{\"unread\":2,\"byPeer\":[{\"peer\":{\"id\":\"ann\",\"username\":\"ann_u\",\"name\":\"Ann\"},\"unread\":2}]}}",
    /// The first sync, a forward sync, a member page and the list going back.
    first: []const u8 = "{\"data\":{\"messages\":[{\"id\":\"7\",\"at\":1795428968292,\"direction\":\"in\",\"from\":{\"id\":\"ann\",\"name\":\"Ann\"},\"text\":\"hello\",\"taskIds\":[13066],\"readAt\":null}]}}",
    forward: []const u8 = empty_list,
    member: []const u8 = empty_list,
    backward: []const u8 = empty_list,
    member_status: u16 = 200,
    read_status: u16 = 200,
    backfill_status: u16 = 200,
    /// Holds every request until cleared, to keep a job in flight.
    block: std.atomic.Value(bool) = .init(false),
    /// Holds only member pages.
    hold_member: std.atomic.Value(bool) = .init(false),
    /// Holds only the first sync.
    hold_first: std.atomic.Value(bool) = .init(false),
    send_status: ?u16 = 200,
    sends: usize = 0,
    last_send_key: ?RequestKey = null,
    send_body: [256]u8 = undefined,
    send_body_len: usize = 0,
    /// The body of the last `POST /read`.
    read_body: [256]u8 = undefined,
    read_body_len: usize = 0,
    people: []const u8 = "{\"data\":{\"people\":[{\"id\":\"u-me\",\"name\":\"Me\"},{\"id\":\"ann\",\"username\":\"ann_u\",\"name\":\"Ann\"},{\"id\":\"bob\",\"name\":\"Bob\"}]}}",
    task: []const u8 = "{\"data\":{\"id\":13066,\"name\":\"Inbox\",\"progress\":\"doing\"}}",

    fn transport(self: *TestTransport) http.Transport {
        return .{ .context = self, .perform_fn = perform };
    }
    fn perform(context: *anyopaque, target: http.Target, request: inbox.Request, body: http.Body, cancellation: *http.Cancellation, _: *?inbox.Diagnostic) http.Error!http.Response {
        const self: *TestTransport = @ptrCast(@alignCast(context));
        if (request == .events) {
            if (!std.mem.eql(u8, target.key, sentinel_key)) self.keys_ok = false;
            return self.events.serve(body.stream.sink, cancellation);
        }
        if (request == .me and self.me_offline) return error.Network;
        const member = request == .messages and request.messages.peer != null;
        const first = request == .messages and !member and request.messages.limit == inbox.Limits.first_sync_page;
        while (self.block.load(.acquire) or (member and self.hold_member.load(.acquire)) or (first and self.hold_first.load(.acquire))) {
            if (cancellation.cancelled()) return error.Cancelled;
            std.Thread.yield() catch {};
        }
        self.mutex.lockUncancelable(testing.io);
        if (!std.mem.eql(u8, target.key, sentinel_key)) self.keys_ok = false;
        if (self.count < self.urls.len) {
            var writer = std.Io.Writer.fixed(&self.urls[self.count]);
            inbox.writeUrl(&writer, target.base, request) catch {};
            self.url_lens[self.count] = writer.buffered().len;
            self.forwards[self.count] = body == .stream and body.stream.forward;
            self.count += 1;
        }
        const answer: []const u8 = switch (request) {
            .me => self.me,
            .unread => self.unread,
            .people => self.people,
            .task => self.task,
            .events => unreachable,
            .read => |post| read: {
                self.read_body_len = @min(post.body.len, self.read_body.len);
                @memcpy(self.read_body[0..self.read_body_len], post.body[0..self.read_body_len]);
                break :read "{\"data\":{\"marked\":1,\"unread\":0}}";
            },
            .send => |post| send: {
                self.sends += 1;
                self.last_send_key = RequestKey.init(post.request_key orelse "");
                self.send_body_len = @min(post.body.len, self.send_body.len);
                @memcpy(self.send_body[0..self.send_body_len], post.body[0..self.send_body_len]);
                break :send "{\"data\":{\"message\":{\"id\":\"s1\",\"at\":1795428969000,\"direction\":\"out\",\"from\":{\"id\":\"u-me\",\"name\":\"Me\"},\"text\":\"hi\",\"recipients\":[{\"id\":\"ann\",\"readAt\":null}]}}}";
            },
            .messages => |query| if (query.peer != null)
                self.member
            else if (query.after_id != null)
                self.forward
            else if (query.before_id != null or query.before_ms != null)
                self.backward
            else
                self.first,
        };
        var status = self.status;
        if (request == .messages and (request.messages.before_id != null or request.messages.before_ms != null)) status = self.backfill_status;
        if (request == .read) status = self.read_status;
        if (request == .send) status = self.send_status orelse {
            self.mutex.unlock(testing.io);
            return error.Network;
        };
        if (request == .messages and request.messages.peer != null) status = self.member_status;
        self.mutex.unlock(testing.io);
        if (status != 200) return .{ .status = status };
        switch (body) {
            .buffer => |output| {
                if (answer.len > output.len) return error.ResponseTooLarge;
                @memcpy(output[0..answer.len], answer);
                return .{ .status = 200, .body_len = answer.len };
            },
            .stream => |stream| {
                // In pieces, as a network delivers it.
                var rest = answer;
                while (rest.len != 0) {
                    const piece = rest[0..@min(rest.len, stream_piece_bytes)];
                    stream.sink.writeAll(piece) catch return error.ResponseTooLarge;
                    stream.sink.flush() catch return error.ResponseTooLarge;
                    rest = rest[piece.len..];
                }
                return .{ .status = 200 };
            },
        }
    }
    fn readBody(self: *TestTransport) []const u8 {
        return self.read_body[0..self.read_body_len];
    }
    fn url(self: *TestTransport, index: usize) []const u8 {
        return self.urls[index][0..self.url_lens[index]];
    }
    /// Every request ending in `suffix` went as a forward sync, or none did.
    fn forwardOnly(self: *TestTransport, suffix: []const u8, forward: bool) bool {
        var found = false;
        for (0..self.count) |index| if (std.mem.endsWith(u8, self.url(index), suffix)) {
            if (self.forwards[index] != forward) return false;
            found = true;
        };
        return found;
    }
    fn asked(self: *TestTransport, suffix: []const u8) bool {
        for (0..self.count) |index| if (std.mem.endsWith(u8, self.url(index), suffix)) return true;
        return false;
    }
    fn times(self: *TestTransport, suffix: []const u8) usize {
        var found: usize = 0;
        for (0..self.count) |index| if (std.mem.endsWith(u8, self.url(index), suffix)) {
            found += 1;
        };
        return found;
    }
};

const Capture = struct {
    responses: std.ArrayList([]u8) = .empty,

    fn responder(self: *Capture) native_sdk.bridge.AsyncResponder {
        return .{ .context = self, .source = .{}, .respond_fn = respond };
    }
    fn respond(context: *anyopaque, _: native_sdk.bridge.Source, response: []const u8) anyerror!void {
        const self: *Capture = @ptrCast(@alignCast(context));
        try self.responses.append(testing.allocator, try testing.allocator.dupe(u8, response));
    }
    fn deinit(self: *Capture) void {
        for (self.responses.items) |item| testing.allocator.free(item);
        self.responses.deinit(testing.allocator);
    }
    fn last(self: *const Capture) []const u8 {
        return self.responses.items[self.responses.items.len - 1];
    }
    fn with(self: *const Capture, needle: []const u8) ?[]const u8 {
        var index = self.responses.items.len;
        while (index > 0) {
            index -= 1;
            if (std.mem.indexOf(u8, self.responses.items[index], needle) != null) return self.responses.items[index];
        }
        return null;
    }
};

fn noRetire(_: *anyopaque, _: Isolation) void {}

const Fixture = struct {
    management: TestManagement = .{ .runtime = .init(testing.allocator) },
    host: TestHost,
    source: TestSource = .{},
    transport: TestTransport = .{},
    capture: Capture = .{},
    coordinator: Coordinator = undefined,

    fn init(self: *Fixture) void {
        self.coordinator = .{
            .allocator = testing.allocator,
            .io = testing.io,
            .management = self.management.management(),
            .mirror_place = .memory,
            .transport = self.transport.transport(),
            .retire_fn = noRetire,
            .retire_context = self,
            .source = self.source.source(),
            .host = self.host.host(),
            .clock = self.host.clock(),
        };
    }
    fn deinit(self: *Fixture) void {
        self.coordinator.shutdown();
        self.management.runtime.deinit();
        self.capture.deinit();
        self.transport.events.deinit();
    }
    /// Lets every running request finish, then delivers the results. The
    /// long connection runs on, unless it was told to end.
    fn settle(self: *Fixture) void {
        var rounds: usize = 0;
        while (rounds < 24) : (rounds += 1) {
            inline for (Coordinator.slots) |name| if (@field(self.coordinator, name)) |job| job.join();
            if (self.coordinator.stream) |job| if (job.cancellation.cancelled()) job.join();
            self.coordinator.drain();
            if (!self.coordinator.running()) return;
        }
    }
    /// Pushes `count` events down the long connection, waits for its worker
    /// to wake the main thread once for each, and drains once, as the Host
    /// would. Nothing else may be running, so only the worker can wake it.
    fn events(self: *Fixture, bytes: []const u8, count: u32) !void {
        std.debug.assert(!self.coordinator.running());
        const seen = self.host.wakes.load(.acquire);
        self.transport.events.push(bytes);
        try self.host.awaitWakes(seen, count);
        self.coordinator.drain();
    }
    fn event(self: *Fixture, bytes: []const u8) !void {
        try self.events(bytes, 1);
    }
    fn live(self: *Fixture) bool {
        return self.management.runtime.stream.phase == .live;
    }
    fn view(self: *Fixture) inbox.View {
        return self.management.runtime.view();
    }
    fn binding(self: *Fixture) u64 {
        return self.view().binding.value;
    }
    fn read(self: *Fixture, request_id: u64, peer: []const u8, kind: inbox.PageKind, anchor: ?[]const u8, since: ?u64) bool {
        return self.coordinator.readConversation(self.capture.responder(), "r", .{ .binding = self.binding(), .request_id = request_id, .peer = peer, .kind = kind, .anchor = anchor, .since = since });
    }
    fn store(self: *Fixture) cache.Store {
        return self.coordinator.store().?;
    }
    fn scope(self: *Fixture) inbox.Scope {
        return self.management.runtime.account_scope.?;
    }
};

fn requestIs(response: []const u8, id: u64, state: []const u8) bool {
    var buffer: [64]u8 = undefined;
    const request = std.fmt.bufPrint(&buffer, "\"requestId\":\"{d}\"", .{id}) catch return false;
    var state_buffer: [64]u8 = undefined;
    const wanted = std.fmt.bufPrint(&state_buffer, "\"state\":\"{s}\"", .{state}) catch return false;
    return std.mem.indexOf(u8, response, request) != null and std.mem.indexOf(u8, response, wanted) != null;
}

test "inbox coordinator checks the member, syncs into the mirror and lists it; the key stays out of every URL and view" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    fixture.coordinator.start(true);
    fixture.settle();
    try testing.expectEqual(inbox.State.ready, fixture.view().state);
    try testing.expectEqual(inbox.Storage.temporary, fixture.view().storage);
    try testing.expectEqualStrings("http://192.0.2.10:8080/team/open/v1/me", fixture.transport.url(0));
    try testing.expect(fixture.transport.asked("/open/v1/messages?limit=500"));
    try testing.expect(fixture.transport.asked("/open/v1/unread"));
    try testing.expectEqual(@as(u64, 2), fixture.view().unreadTotal.?.value);
    const row = fixture.view().conversations[0];
    try testing.expectEqualStrings("ann", row.peerId);
    try testing.expectEqualStrings("hello", row.latest.?.preview);
    try testing.expectEqual(@as(u64, 2), row.unread.value);
    try testing.expect(fixture.transport.keys_ok);
    var buffer: [16 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(fixture.view(), .{}, &writer);
    const json = writer.buffered();
    try testing.expect(std.mem.indexOf(u8, json, sentinel_key) == null);
    try testing.expect(std.mem.indexOf(u8, json, "192.0.2.10") == null);
    for (0..fixture.transport.count) |index| try testing.expect(std.mem.indexOf(u8, fixture.transport.url(index), sentinel_key) == null);
    // The next poll checks the member first, then goes on from head.
    try testing.expectEqual(@as(?u64, inbox.Limits.poll_interval_ms), fixture.host.timer_ms);
    fixture.host.now_ms += inbox.Limits.poll_interval_ms;
    fixture.coordinator.onTimer();
    fixture.settle();
    try testing.expect(fixture.transport.asked("/open/v1/messages?afterId=7"));
    try testing.expectEqual(@as(usize, 2), fixture.transport.times("/open/v1/me"));
    // The first sync, limit and all, is a forward sync like the next one.
    try testing.expect(fixture.transport.forwardOnly("?limit=500", true));
    try testing.expect(fixture.transport.forwardOnly("?afterId=7", true));
}

test "inbox coordinator reads a forward sync to its end and commits it in batches" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, "{\"data\":{\"messages\":[");
    for (0..450) |index| {
        if (index != 0) try body.append(testing.allocator, ',');
        try body.print(testing.allocator, "{{\"id\":\"m{d}\",\"at\":{d},\"direction\":\"in\",\"from\":{{\"id\":\"ann\",\"name\":\"Ann\"}},\"text\":\"n{d}\",\"readAt\":1}}", .{ index, 1000 + index, index });
    }
    try body.appendSlice(testing.allocator, "]}}");
    try testing.expect(body.items.len > 16 * stream_piece_bytes);
    fixture.transport.forward = body.items;
    fixture.coordinator.start(true);
    fixture.settle();
    fixture.host.now_ms += inbox.Limits.poll_interval_ms;
    fixture.coordinator.onTimer();
    fixture.settle();
    try testing.expect(fixture.transport.asked("/open/v1/messages?afterId=7"));
    const scope = fixture.scope();
    try testing.expectEqualStrings("m449", (try fixture.store().state(&scope, 0)).head.?.id.slice());
    // A batch is cut once 200 wait, then the rest: three commits, each
    // stamping its messages with its own revision.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var commits: usize = 0;
    var seen: usize = 0;
    var last: ?u64 = null;
    var page = try fixture.store().page(arena.allocator(), &scope, "ann", .latest);
    while (page.messages.len != 0) {
        var index = page.messages.len;
        while (index > 0) {
            index -= 1;
            const message = page.messages[index];
            if (message.id.slice()[0] != 'm') continue;
            seen += 1;
            if (last == null or last.? != message.revision) commits += 1;
            last = message.revision;
        }
        if (!page.earlier) break;
        page = try fixture.store().page(arena.allocator(), &scope, "ann", .{ .before = page.messages[0].order });
    }
    try testing.expectEqual(@as(usize, 450), seen);
    try testing.expectEqual(@as(usize, 3), commits);
    for (0..fixture.transport.count) |index| {
        const url = fixture.transport.url(index);
        if (std.mem.indexOf(u8, url, "afterId") != null) try testing.expect(std.mem.indexOf(u8, url, "limit") == null);
    }
}

test "inbox coordinator keeps a member page's messages under another sender once /me confirms them" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    fixture.coordinator.start(true);
    fixture.settle();
    fixture.transport.member =
        \\{"data":{"messages":[{"id":"x1","at":1795428960000,"direction":"out","from":{"id":"u-elsewhere","name":"Me"},"text":"older","recipients":[{"id":"ann","readAt":null}]}]}}
    ;
    // Under another sender: nothing is written, and /me is asked.
    try testing.expect(fixture.read(1, "ann", .latest, null, null));
    fixture.settle();
    const scope = fixture.scope();
    try testing.expect((try fixture.store().locate(&scope, "ann", "x1")) == null);
    try testing.expectEqual(@as(usize, 2), fixture.transport.times("/open/v1/me"));
    // The same member: the page is kept, the message as an unusable row.
    try testing.expect(fixture.read(2, "ann", .latest, null, null));
    fixture.settle();
    try testing.expect((try fixture.store().locate(&scope, "ann", "x1")) != null);
}

test "inbox coordinator records a request that failed before it reached the service" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    var records: log.testing.Records = .{ .only = .@"inbox.request_failed" };
    fixture.coordinator.log_sink = records.sink();
    // Nothing to start while unbound is not a failure.
    fixture.coordinator.recordLocalFailure(.send, .start, error.Unbound);
    try testing.expectEqual(@as(usize, 0), records.count);
    fixture.coordinator.recordLocalFailure(.open_file, .open, error.OpenFailed);
    fixture.coordinator.recordLocalFailure(.sync, .start, error.SystemResources);
    fixture.coordinator.recordLocalFailure(.send, .encode, error.OutOfMemory);
    try testing.expectEqual(@as(usize, 3), records.count);
    try records.expect(0, .@"inbox.request_failed", .@"error", .{ .request = "open_file", .stage = "open", .@"error" = "OpenFailed", .origin = "environment" });
    try records.expect(1, .@"inbox.request_failed", .warn, .{ .request = "sync", .stage = "start", .@"error" = "SystemResources", .origin = "environment" });
    try records.expect(2, .@"inbox.request_failed", .@"error", .{ .request = "send", .stage = "encode", .@"error" = "OutOfMemory", .origin = "internal" });
}

test "inbox coordinator holds a conversation opened before the first batch and answers it from the mirror" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    fixture.transport.first =
        \\{"data":{"messages":[{"id":"s9","at":5,"direction":"self","from":{"id":"u-me","name":"Me"},"text":"to myself","recipients":[{"id":"u-me"}]}]}}
    ;
    // The member is known; the first sync has not answered yet.
    fixture.transport.hold_first.store(true, .release);
    fixture.coordinator.start(true);
    var rounds: usize = 0;
    while (fixture.management.runtime.account_scope == null and rounds < 50) : (rounds += 1) {
        if (fixture.coordinator.sync) |job| job.join();
        fixture.coordinator.drain();
    }
    try testing.expect(fixture.coordinator.forward != null);
    try testing.expect(fixture.read(1, inbox.self_peer_id, .latest, null, null));
    try testing.expect(fixture.coordinator.held != null);
    try testing.expectEqual(@as(usize, 0), fixture.capture.responses.items.len);
    try testing.expect(!fixture.transport.asked("messages?peer=me&limit=50"));
    fixture.transport.hold_first.store(false, .release);
    fixture.settle();
    const answer = fixture.capture.with("\"requestId\":\"1\"").?;
    try testing.expect(requestIs(answer, 1, "ready"));
    try testing.expect(std.mem.indexOf(u8, answer, "\"text\":\"to myself\"") != null);
    // The open refresh ran after the first batch, not before.
    try testing.expect(fixture.transport.asked("messages?peer=me&limit=50"));
}

test "inbox coordinator pages come from the mirror; opening refreshes the member; going back asks MetaTeam when the mirror has no more" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    fixture.transport.first = incomplete_first;
    fixture.coordinator.start(true);
    fixture.settle();
    fixture.transport.member =
        \\{"data":{"messages":[{"id":"5","at":1795428960000,"direction":"out","from":{"id":"u-me","name":"Me"},"text":"older","recipients":[{"id":"ann","readAt":1795428961000}]}]}}
    ;
    try testing.expect(fixture.read(1, "ann", .latest, null, null));
    fixture.settle();
    const latest = fixture.capture.with("\"requestId\":\"1\"").?;
    try testing.expect(requestIs(latest, 1, "ready"));
    try testing.expect(std.mem.indexOf(u8, latest, "\"text\":\"hello\"") != null);
    try testing.expect(std.mem.indexOf(u8, latest, "\"unread\":true") != null);
    try testing.expect(fixture.transport.forwardOnly("messages?peer=ann&limit=50", false));
    // The refresh brought an older message into the mirror; going back
    // finds it locally.
    try testing.expect(fixture.read(2, "ann", .before, "7", null));
    fixture.settle();
    const earlier = fixture.capture.with("\"requestId\":\"2\"").?;
    try testing.expect(std.mem.indexOf(u8, earlier, "\"text\":\"older\"") != null);
    // Nothing more locally: one page from MetaTeam, then the answer.
    try testing.expect(fixture.read(3, "ann", .before, "5", null));
    fixture.settle();
    try testing.expect(fixture.transport.asked("messages?peer=ann&beforeId=5&limit=50"));
    try testing.expect(requestIs(fixture.capture.with("\"requestId\":\"3\"").?, 3, "ready"));
    // Changes since the revision held come back complete.
    try testing.expect(fixture.read(4, "ann", .changes, null, 0));
    fixture.settle();
    const changes = fixture.capture.with("\"requestId\":\"4\"").?;
    try testing.expect(requestIs(changes, 4, "ready"));
    try testing.expect(std.mem.indexOf(u8, changes, "\"complete\":true") != null);
    // Unknown members, stale bindings and malformed requests are answered or refused.
    try testing.expect(fixture.read(5, "nobody", .latest, null, null));
    try testing.expect(requestIs(fixture.capture.last(), 5, "unknown_peer"));
    try testing.expect(!fixture.read(6, "ann", .before, null, null));
    try testing.expect(!fixture.read(7, "ann", .changes, null, null));
}

test "inbox coordinator: a refused key stops everything until the user retries; a removed connection unbinds" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    var states: log.testing.Records = .{};
    var rejects: log.testing.Records = .{ .only = .@"inbox.request_rejected" };
    fixture.management.runtime.log_sink = states.sink();
    fixture.coordinator.log_sink = rejects.sink();
    fixture.transport.status = 401;
    fixture.coordinator.start(true);
    fixture.settle();
    try testing.expectEqual(inbox.State.reauthorize, fixture.view().state);
    try states.expect(1, .@"inbox.state_changed", .@"error", .{ .from = "checking", .to = "reauthorize", .storage = "temporary", .origin = "external_service" });
    try rejects.expect(0, .@"inbox.request_rejected", .info, .{ .request = "me", .reason = "http_status", .http_status = 401, .origin = "external_service" });
    try testing.expect(fixture.host.timer_ms == null);
    const asked = fixture.transport.count;
    fixture.host.now_ms += 10 * inbox.Limits.poll_interval_ms;
    fixture.coordinator.onTimer();
    fixture.settle();
    try testing.expectEqual(asked, fixture.transport.count);
    fixture.transport.status = 200;
    try testing.expectEqual(inbox.CommandOutcome.accepted, fixture.coordinator.retry(fixture.binding()));
    fixture.settle();
    try testing.expectEqual(inbox.State.ready, fixture.view().state);

    fixture.source.result = .none;
    fixture.source.generation = 2;
    fixture.coordinator.drain();
    try testing.expectEqual(inbox.State.unavailable, fixture.view().state);
    try testing.expect(fixture.coordinator.bound == null);
    // A credential that cannot be read is reported and looked for again.
    fixture.source.result = .unavailable;
    fixture.source.generation = 3;
    fixture.coordinator.drain();
    try testing.expectEqual(inbox.State.@"unreachable", fixture.view().state);
    const finds = fixture.source.finds;
    _ = fixture.coordinator.retry(fixture.binding());
    try testing.expectEqual(finds + 1, fixture.source.finds);
}

test "inbox coordinator records read and list backfill 404 replies at info" {
    for ([_]bool{ false, true }) |backfill| {
        var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
        fixture.transport.first = incomplete_first;
        fixture.init();
        defer fixture.deinit();
        fixture.coordinator.start(true);
        fixture.settle();
        var records: log.testing.Records = .{ .only = .@"inbox.request_rejected" };
        fixture.coordinator.log_sink = records.sink();
        if (backfill) {
            fixture.transport.backfill_status = 404;
            try testing.expectEqual(inbox.CommandOutcome.accepted, fixture.coordinator.loadEarlier(fixture.binding()));
        } else {
            fixture.transport.read_status = 404;
            try testing.expectEqual(inbox.CommandOutcome.accepted, fixture.coordinator.markRead(fixture.binding(), "ann", "7"));
        }
        fixture.settle();
        try testing.expect(records.count > 0);
        for (0..records.count) |index| try records.expect(index, .@"inbox.request_rejected", .info, .{ .request = @as([]const u8, if (backfill) "messages" else "read"), .reason = "http_status", .http_status = 404, .origin = "external_service" });
    }
}

test "inbox send 403 keeps the caller key on the wire and out of every log field" {
    const caller_key = "11111111-2222-4333-8444-555555555555";
    var records: log.testing.Records = .{};
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    fixture.coordinator.start(true);
    fixture.settle();
    fixture.coordinator.log_sink = records.sink();
    fixture.management.runtime.log_sink = records.sink();
    fixture.transport.send_status = 403;

    var first_id: [36]u8 = undefined;
    for (0..2) |i| {
        try testing.expect(fixture.coordinator.sendMessage(fixture.capture.responder(), "s", .{ .binding = fixture.binding(), .request_id = i + 1, .peer = "ann", .text = "hi", .request_key = caller_key }));
        fixture.settle();
        try testing.expectEqualStrings(caller_key, fixture.transport.last_send_key.?.slice());
        try testing.expect(std.mem.indexOf(u8, fixture.capture.last(), "\"state\":\"forbidden\"") != null);
        try testing.expectEqual(i + 1, records.count);
        const fields = records.entries[i].fields.json();
        try testing.expect(std.mem.indexOf(u8, fields, caller_key) == null);
        const parsed = try std.json.parseFromSlice(struct { client_request_key: []const u8 }, testing.allocator, fields, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const id = parsed.value.client_request_key;
        try testing.expectEqual(36, id.len);
        try records.expect(i, .@"inbox.request_rejected", .info, .{ .request = "send", .reason = "http_status", .http_status = 403, .origin = "external_service", .client_request_key = id });
        if (i == 0) @memcpy(&first_id, id) else try testing.expect(!std.mem.eql(u8, &first_id, id));
    }
}

test "inbox coordinator sends to the member id, shows the message at once, keeps it out of the mirror and syncs forward" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    fixture.coordinator.start(true);
    fixture.settle();
    const forwards = fixture.transport.times("afterId=7");
    try testing.expect(fixture.coordinator.sendMessage(fixture.capture.responder(), "s", .{ .binding = fixture.binding(), .request_id = 1, .peer = "ann", .text = "hi", .request_key = "0b6f7c2e-7d1a-4c55-9f0e-2a4b6c8d0e1f" }));
    fixture.settle();
    try testing.expectEqualStrings("{\"to\":[\"ann\"],\"text\":\"hi\"}", fixture.transport.send_body[0..fixture.transport.send_body_len]);
    const answer = fixture.capture.last();
    try testing.expect(std.mem.indexOf(u8, answer, "\"state\":\"sent\"") != null);
    try testing.expect(std.mem.indexOf(u8, answer, "\"id\":\"s1\"") != null);
    try testing.expect(fixture.transport.times("afterId=7") > forwards);
    const scope = fixture.scope();
    try testing.expect((try fixture.store().locate(&scope, "ann", "s1")) == null);
    // A send without an answer may have arrived: it also syncs forward.
    fixture.transport.send_status = null;
    const again = fixture.transport.times("afterId=7");
    try testing.expect(fixture.coordinator.sendMessage(fixture.capture.responder(), "s", .{ .binding = fixture.binding(), .request_id = 2, .peer = "ann", .text = "hi", .request_key = "0b6f7c2e-7d1a-4c55-9f0e-2a4b6c8d0e1f" }));
    fixture.settle();
    try testing.expect(std.mem.indexOf(u8, fixture.capture.last(), "\"state\":\"failed\"") != null);
    try testing.expect(fixture.transport.times("afterId=7") > again);
    // A conversation nobody can name gets nothing sent.
    try testing.expect(fixture.coordinator.sendMessage(fixture.capture.responder(), "s", .{ .binding = fixture.binding(), .request_id = 3, .peer = "nobody", .text = "hi", .request_key = "0b6f7c2e-7d1a-4c55-9f0e-2a4b6c8d0e1f" }));
    try testing.expect(std.mem.indexOf(u8, fixture.capture.last(), "\"state\":\"unknown_peer\"") != null);
    try testing.expectEqual(@as(usize, 2), fixture.transport.sends);
}

test "inbox coordinator marks read only what the user saw: the latest of it kept here, once, and an id it does not keep as given" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.transport.first = "{\"data\":{\"messages\":[{\"id\":\"7\",\"at\":1795428968292,\"direction\":\"in\",\"from\":{\"id\":\"ann\",\"name\":\"Ann\"},\"text\":\"hello\",\"readAt\":null},{\"id\":\"8\",\"at\":1795428968400,\"direction\":\"in\",\"from\":{\"id\":\"ann\",\"name\":\"Ann\"},\"text\":\"again\",\"readAt\":null}]}}";
    fixture.init();
    defer fixture.deinit();
    fixture.coordinator.start(true);
    fixture.settle();
    // Syncing and opening a conversation mark nothing.
    try testing.expect(fixture.read(1, "ann", .latest, null, null));
    fixture.settle();
    try testing.expect(fixture.capture.with("\"id\":\"8\"") != null);
    try testing.expectEqual(@as(usize, 0), fixture.transport.times("/open/v1/read"));
    // Seen through 8, then 7 while the first mark is in flight: 8 is the
    // latest of them in the conversation, and it is sent once.
    fixture.transport.block.store(true, .release);
    try testing.expectEqual(inbox.CommandOutcome.accepted, fixture.coordinator.markRead(fixture.binding(), "ann", "8"));
    try testing.expectEqual(inbox.CommandOutcome.accepted, fixture.coordinator.markRead(fixture.binding(), "ann", "7"));
    fixture.transport.block.store(false, .release);
    fixture.settle();
    try testing.expectEqual(@as(usize, 1), fixture.transport.times("/open/v1/read"));
    try testing.expectEqualStrings("{\"peer\":\"ann\",\"upTo\":\"8\"}", fixture.transport.readBody());
    // The mirror keeps it read, and MetaTeam's count is asked again.
    const scope = fixture.scope();
    const order = (try fixture.store().locate(&scope, "ann", "8")).?;
    try testing.expect(!try fixture.store().unreadThrough(&scope, "ann", order));
    try testing.expect(fixture.transport.times("/open/v1/unread") >= 2);
    // The same mark with MetaTeam's count unchanged is not sent again.
    try testing.expectEqual(inbox.CommandOutcome.accepted, fixture.coordinator.markRead(fixture.binding(), "ann", "8"));
    fixture.settle();
    try testing.expectEqual(@as(usize, 1), fixture.transport.times("/open/v1/read"));
    // An id the mirror does not keep, as after a rebuild: MetaTeam decides.
    try testing.expectEqual(inbox.CommandOutcome.accepted, fixture.coordinator.markRead(fixture.binding(), "ann", "x9"));
    fixture.settle();
    try testing.expectEqual(@as(usize, 2), fixture.transport.times("/open/v1/read"));
    try testing.expectEqualStrings("{\"peer\":\"ann\",\"upTo\":\"x9\"}", fixture.transport.readBody());
    // In the background nothing is accepted.
    fixture.coordinator.setActive(false);
    try testing.expectEqual(inbox.CommandOutcome.rejected, fixture.coordinator.markRead(fixture.binding(), "ann", "8"));
}

test "inbox coordinator sends no mark when nothing up to it is unread here or on MetaTeam" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.transport.first = "{\"data\":{\"messages\":[{\"id\":\"7\",\"at\":1795428968292,\"direction\":\"in\",\"from\":{\"id\":\"ann\",\"name\":\"Ann\"},\"text\":\"hello\",\"readAt\":1795428968300}]}}";
    fixture.transport.unread = "{\"data\":{\"unread\":0,\"byPeer\":[]}}";
    fixture.init();
    defer fixture.deinit();
    fixture.coordinator.start(true);
    fixture.settle();
    try testing.expectEqual(inbox.CommandOutcome.accepted, fixture.coordinator.markRead(fixture.binding(), "ann", "7"));
    fixture.settle();
    try testing.expectEqual(@as(usize, 0), fixture.transport.times("/open/v1/read"));
    // MetaTeam still counting it unread is reason enough.
    fixture.transport.unread = "{\"data\":{\"unread\":1,\"byPeer\":[{\"peer\":{\"id\":\"ann\",\"name\":\"Ann\"},\"unread\":1}]}}";
    fixture.host.now_ms += inbox.Limits.poll_interval_ms;
    fixture.coordinator.onTimer();
    fixture.settle();
    try testing.expectEqual(inbox.CommandOutcome.accepted, fixture.coordinator.markRead(fixture.binding(), "ann", "7"));
    fixture.settle();
    try testing.expectEqual(@as(usize, 1), fixture.transport.times("/open/v1/read"));
}

test "inbox coordinator lists members by id; one from the directory can be opened" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    fixture.coordinator.start(true);
    fixture.settle();
    try testing.expect(fixture.read(1, "bob", .latest, null, null));
    try testing.expect(requestIs(fixture.capture.last(), 1, "unknown_peer"));
    try testing.expect(fixture.coordinator.listPeople(fixture.capture.responder(), "p", .{ .binding = fixture.binding(), .request_id = 2 }));
    fixture.settle();
    const people = fixture.capture.last();
    try testing.expect(std.mem.indexOf(u8, people, "\"peerId\":\"bob\"") != null);
    try testing.expect(std.mem.indexOf(u8, people, "\"peerId\":\"u-me\"") == null);
    try testing.expect(fixture.read(3, "bob", .latest, null, null));
    fixture.settle();
    try testing.expect(requestIs(fixture.capture.with("\"requestId\":\"3\"").?, 3, "ready"));
    // The open conversation is in the list even with nothing kept.
    var listed = false;
    for (fixture.view().conversations) |row| if (std.mem.eql(u8, row.peerId, "bob")) {
        listed = true;
    };
    try testing.expect(listed);
}

test "inbox coordinator: another member answers what waited for the old one" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    fixture.transport.first = incomplete_first;
    fixture.coordinator.start(true);
    fixture.settle();
    const scope = fixture.scope();
    // Going back finds nothing locally and waits on MetaTeam.
    fixture.transport.hold_member.store(true, .release);
    try testing.expect(fixture.read(1, "ann", .before, "7", null));
    var rounds: usize = 0;
    while (fixture.coordinator.remote == null and rounds < 50) : (rounds += 1) {
        if (fixture.coordinator.page) |job| job.join();
        fixture.coordinator.drain();
    }
    try testing.expect(fixture.coordinator.remote != null);
    // The organization changed: /me names someone else.
    fixture.transport.me = "{\"data\":{\"id\":\"u-other\",\"name\":\"Me elsewhere\"}}";
    fixture.host.now_ms += inbox.Limits.poll_interval_ms;
    fixture.coordinator.onTimer();
    rounds = 0;
    while (rounds < 50) : (rounds += 1) {
        if (fixture.coordinator.sync) |job| job.join();
        fixture.coordinator.drain();
        if (fixture.capture.with("\"requestId\":\"1\"") != null) break;
    }
    try testing.expect(requestIs(fixture.capture.with("\"requestId\":\"1\"").?, 1, "unavailable"));
    fixture.transport.hold_member.store(false, .release);
    fixture.settle();
    try testing.expect(!std.mem.eql(u8, &scope, &fixture.scope()));
    try testing.expectEqual(@as(usize, 1), fixture.capture.responses.items.len);
}

test "inbox coordinator: closing answers every read once" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    fixture.init();
    defer fixture.deinit();
    fixture.coordinator.start(true);
    fixture.settle();
    fixture.transport.block.store(true, .release);
    try testing.expect(fixture.coordinator.readTask(fixture.capture.responder(), "t", .{ .binding = fixture.binding(), .request_id = 2, .task = "13066" }));
    try testing.expect(fixture.coordinator.listPeople(fixture.capture.responder(), "p", .{ .binding = fixture.binding(), .request_id = 3 }));
    fixture.coordinator.drain();
    fixture.coordinator.shutdown();
    fixture.transport.block.store(false, .release);
    try testing.expectEqual(@as(usize, 2), fixture.capture.responses.items.len);
    for (fixture.capture.responses.items) |response| try testing.expect(std.mem.indexOf(u8, response, "\"state\":\"unavailable\"") != null);
}

const hello_event = "event: hello\ndata: {\"me\":{\"id\":\"u-me\",\"username\":\"me_u\",\"name\":\"Me\"},\"unread\":{\"unread\":1,\"byPeer\":[{\"peer\":{\"id\":\"ann\",\"name\":\"Ann\"},\"unread\":1}]},\"serverTime\":1}\n\n";
const message_event = "event: message\ndata: {\"message\":{\"id\":\"9\",\"direction\":\"in\"}}\n\n";
const org_event = "event: org\ndata: {\"org\":{\"id\":\"o2\",\"name\":\"Other\"}}\n\n";
const later_message = "{\"data\":{\"messages\":[{\"id\":\"9\",\"at\":1795428969000,\"direction\":\"in\",\"from\":{\"id\":\"ann\",\"name\":\"Ann\"},\"text\":\"later\",\"readAt\":null}]}}";

/// Started, polled once and settled, with the long connection open.
fn liveFixture(fixture: *Fixture) !void {
    fixture.init();
    fixture.transport.events.open = true;
    fixture.coordinator.start(true);
    fixture.settle();
    try testing.expect(!fixture.live());
    try fixture.event(hello_event);
    try testing.expect(fixture.live());
    fixture.settle();
}

test "inbox coordinator hands the long connection to Product on its worker's wake: a hello makes it live, a message syncs, a read marks the mirror" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    defer fixture.deinit();
    try liveFixture(&fixture);
    // The hello counted one; the count it asked for, newer, counts two.
    try testing.expectEqual(@as(u64, 2), fixture.view().unreadTotal.?.value);
    try testing.expectEqual(inbox.State.ready, fixture.view().state);
    try testing.expect(fixture.transport.keys_ok);
    try testing.expectEqual(@as(u32, 1), fixture.transport.events.connections.load(.acquire));
    // Live and idle: no poll and no busy timer, only a look at the mailbox
    // within a minute.
    try testing.expectEqual(@as(?u64, stream_look_ms), fixture.host.timer_ms);
    const polls = fixture.transport.times("/open/v1/me");
    fixture.host.now_ms += 10 * inbox.Limits.poll_interval_ms;
    fixture.coordinator.onTimer();
    fixture.settle();
    try testing.expectEqual(polls, fixture.transport.times("/open/v1/me"));
    // A message: the forward sync brings it.
    fixture.transport.forward = later_message;
    const forwards = fixture.transport.times("afterId=7");
    try fixture.event(message_event);
    fixture.settle();
    try testing.expect(fixture.transport.times("afterId=7") > forwards);
    const scope = fixture.scope();
    try testing.expect((try fixture.store().locate(&scope, "ann", "9")) != null);
    // Read elsewhere: read here too, and the count is asked again.
    const order = (try fixture.store().locate(&scope, "ann", "7")).?;
    try testing.expect(try fixture.store().unreadThrough(&scope, "ann", order));
    const counts = fixture.transport.times("/open/v1/unread");
    try fixture.event("event: read\ndata: {\"who\":\"me\",\"peer\":{\"id\":\"ann\",\"name\":\"Ann\"},\"ids\":[\"7\"],\"at\":5}\n\n");
    fixture.settle();
    try testing.expect(!try fixture.store().unreadThrough(&scope, "ann", order));
    try testing.expect(fixture.transport.times("/open/v1/unread") > counts);
    try testing.expectEqual(@as(usize, 0), fixture.transport.times("/open/v1/read"));
}

test "inbox coordinator: a wake the worker could not deliver is made up by the next byte" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    defer fixture.deinit();
    fixture.init();
    fixture.transport.events.open = true;
    fixture.coordinator.start(true);
    fixture.settle();
    fixture.host.failing_wakes.store(1, .release);
    const attempts = fixture.host.wake_attempts.load(.acquire);
    const wakes = fixture.host.wakes.load(.acquire);
    fixture.transport.events.push(hello_event);
    try fixture.host.awaitAttempt(attempts);
    try testing.expectEqual(wakes, fixture.host.wakes.load(.acquire));
    // A ping is enough.
    try fixture.event(": ping\n\n");
    try testing.expect(fixture.live());
}

test "inbox coordinator: read events past the mailbox, an event too large and one holding the key sync instead" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    defer fixture.deinit();
    try liveFixture(&fixture);
    // Forty read events before the main thread looks: the mailbox keeps
    // its queue, and the rest asks for a forward sync and the count.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    for (0..40) |_| try bytes.appendSlice(testing.allocator, "event: read\ndata: {\"who\":\"peer\",\"peer\":{\"id\":\"ann\",\"name\":\"Ann\"},\"ids\":[\"7\"]}\n\n");
    var forwards = fixture.transport.times("afterId=7");
    try fixture.events(bytes.items, 40);
    fixture.settle();
    try testing.expect(fixture.transport.times("afterId=7") > forwards);
    // A message holding the key is still a hint.
    forwards = fixture.transport.times("afterId=7");
    try fixture.event("event: message\ndata: {\"message\":{\"text\":\"" ++ sentinel_key ++ "\"}}\n\n");
    fixture.settle();
    try testing.expect(fixture.transport.times("afterId=7") > forwards);
    // A hello too large to read, or holding the key: still live, and /me
    // says who the user is.
    var large: std.ArrayList(u8) = .empty;
    defer large.deinit(testing.allocator);
    try large.appendSlice(testing.allocator, "event: hello\ndata: \"");
    try large.appendNTimes(testing.allocator, 'x', inbox.Limits.event_bytes);
    try large.appendSlice(testing.allocator, "\"\n\n");
    for ([_][]const u8{ large.items, "event: hello\ndata: {\"me\":{\"id\":\"u-me\",\"name\":\"" ++ sentinel_key ++ "\"},\"unread\":{\"unread\":0}}\n\n" }) |hello| {
        const asked = fixture.transport.times("/open/v1/me");
        try fixture.event(hello);
        try testing.expect(fixture.live());
        fixture.settle();
        try testing.expect(fixture.transport.times("/open/v1/me") > asked);
    }
    var buffer: [16 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(fixture.view(), .{}, &writer);
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), sentinel_key) == null);
}

test "inbox coordinator: org fences off the identity's work at once; what was in flight lands nowhere" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    defer fixture.deinit();
    try liveFixture(&fixture);
    const scope = fixture.scope();
    // A forward sync in flight when the organization changes.
    fixture.transport.forward = later_message;
    fixture.transport.block.store(true, .release);
    try fixture.event(message_event);
    const forward = fixture.coordinator.forward.?;
    // The worker moves the fence before the main thread hears of it.
    const fence = fixture.coordinator.epoch.load(.acquire);
    const seen = fixture.host.wakes.load(.acquire);
    fixture.transport.events.push(org_event);
    try fixture.host.awaitWakes(seen, 1);
    try testing.expect(fixture.coordinator.epoch.load(.acquire) != fence);
    fixture.transport.block.store(false, .release);
    forward.join();
    try testing.expect((try fixture.store().locate(&scope, "ann", "9")) == null);
    fixture.coordinator.drain();
    try testing.expect(fixture.view().accountScope == null);
    try testing.expectEqual(inbox.State.checking, fixture.view().state);
    // The connection ended with it; it opens again after its delay.
    fixture.settle();
    try testing.expect(fixture.coordinator.stream == null or !fixture.live());
}

test "inbox coordinator: an org that lands while the main thread follows the identity reaches Product before the fence follows it" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    defer fixture.deinit();
    try liveFixture(&fixture);
    // The worker posts `org` after the mailbox was taken in this pass,
    // just as the main thread asks Product's identity epoch.
    fixture.management.on_epoch = .{ .context = &fixture, .run_fn = struct {
        fn run(context: *anyopaque) void {
            const self: *Fixture = @ptrCast(@alignCast(context));
            const job = self.coordinator.stream.?;
            job.post(inbox.readEvent(testing.allocator, .{ .kind = .org, .data = null }) catch unreachable);
        }
    }.run };
    // A message asks for a forward sync in the same pass.
    try fixture.event(message_event);
    try testing.expect(fixture.management.on_epoch == null);
    // Product cleared the identity before anything started under the new
    // fence, so nothing runs for the identity the org ended.
    try testing.expect(fixture.view().accountScope == null);
    try testing.expectEqual(fixture.coordinator.fence, fixture.coordinator.epoch.load(.acquire));
    try testing.expect(fixture.coordinator.forward == null);
}

test "inbox coordinator: an ended connection opens again after its delay while the poll stands in; a refused one waits for the user" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    defer fixture.deinit();
    try liveFixture(&fixture);
    const polls = fixture.transport.times("/open/v1/me");
    const seen = fixture.host.wakes.load(.acquire);
    fixture.transport.events.end();
    try fixture.host.awaitWakes(seen, 1);
    fixture.settle();
    try testing.expect(!fixture.live());
    try testing.expect(fixture.coordinator.stream == null);
    try testing.expectEqual(@as(?u64, inbox.Limits.stream_retry_ms[0]), fixture.host.timer_ms);
    // Past its delay it opens again, and the poll stands in on its own
    // schedule meanwhile. This time MetaTeam refuses the key.
    fixture.transport.events.status = 401;
    fixture.host.now_ms += inbox.Limits.poll_interval_ms;
    fixture.coordinator.onTimer();
    const reopened = fixture.coordinator.stream.?;
    reopened.join();
    fixture.settle();
    try testing.expect(fixture.transport.times("/open/v1/me") > polls);
    try testing.expectEqual(@as(u32, 2), fixture.transport.events.connections.load(.acquire));
    try testing.expectEqual(inbox.State.reauthorize, fixture.view().state);
    try testing.expect(fixture.host.timer_ms == null);
    fixture.host.now_ms += 10 * 60_000;
    fixture.coordinator.onTimer();
    fixture.settle();
    try testing.expectEqual(@as(u32, 2), fixture.transport.events.connections.load(.acquire));
    // The user's retry opens it at once.
    fixture.transport.events.status = 200;
    try testing.expectEqual(inbox.CommandOutcome.accepted, fixture.coordinator.retry(fixture.binding()));
    try testing.expect(fixture.coordinator.stream != null);
}

test "inbox coordinator: a hello after delays of 300 s syncs at once" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    defer fixture.deinit();
    fixture.init();
    fixture.transport.events.open = true;
    var states: log.testing.Records = .{};
    fixture.management.runtime.log_sink = states.sink();
    fixture.transport.me_offline = true;
    fixture.coordinator.start(true);
    fixture.settle();
    for (0..inbox.Limits.retry_ms.len) |_| {
        fixture.host.now_ms = fixture.management.runtime.items.get(.me_check).retry_at.?;
        fixture.coordinator.onTimer();
        fixture.settle();
    }
    try testing.expectEqual(@as(?u64, fixture.host.now_ms + inbox.Limits.retry_ms[inbox.Limits.retry_ms.len - 1]), fixture.management.runtime.items.get(.me_check).retry_at);
    try testing.expectEqual(inbox.State.@"unreachable", fixture.view().state);
    try states.expect(1, .@"inbox.state_changed", .warn, .{ .from = "checking", .to = "unreachable", .storage = "temporary", .origin = "environment" });
    try testing.expectEqual(2, states.count);
    fixture.transport.me_offline = false;
    try testing.expect(!fixture.transport.asked("/open/v1/messages?limit=500"));
    try fixture.event(hello_event);
    fixture.settle();
    try testing.expect(fixture.transport.asked("/open/v1/messages?limit=500"));
    try testing.expectEqual(inbox.State.ready, fixture.view().state);
    try states.expect(states.count - 1, .@"inbox.state_changed", .info, .{ .from = "checking", .to = "ready", .storage = "temporary", .origin = null });
}

test "inbox coordinator: back in front while live, a sync 15 s old runs again" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    defer fixture.deinit();
    try liveFixture(&fixture);
    const forwards = fixture.transport.times("afterId=7");
    fixture.coordinator.setActive(false);
    fixture.host.now_ms += inbox.Limits.resume_after_ms;
    fixture.coordinator.setActive(true);
    fixture.settle();
    try testing.expect(fixture.transport.times("afterId=7") > forwards);
    try testing.expect(fixture.live());
}

test "inbox coordinator: a connection without a hello ends at its bound; the hello lifts the bound, and the connection stays past it" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    defer fixture.deinit();
    fixture.init();
    fixture.transport.events.open = true;
    fixture.transport.events.hello_ms = 300;
    // In the background, so no poll runs beside it.
    fixture.coordinator.start(false);
    if (fixture.coordinator.stream) |job| job.join();
    fixture.settle();
    try testing.expect(fixture.coordinator.stream == null);
    try testing.expect(!fixture.live());
    try testing.expectEqual(@as(u32, 1), fixture.transport.events.connections.load(.acquire));
    fixture.host.now_ms += inbox.Limits.stream_retry_ms[0];
    fixture.coordinator.onTimer();
    try fixture.event(hello_event);
    try testing.expect(fixture.live());
    const job = fixture.coordinator.stream.?;
    try testing.expectEqual(@as(u64, 0), job.cancellation.until_ms.load(.acquire));
    std.Io.sleep(testing.io, .fromMilliseconds(600), .awake) catch {};
    try testing.expect(!job.finished.load(.acquire));
    fixture.settle();
    try testing.expect(fixture.live());
    try testing.expectEqual(@as(u32, 2), fixture.transport.events.connections.load(.acquire));
}

test "inbox coordinator: the member a hello confirms is the one the connection is remembered by, though /me never runs" {
    var fixture: Fixture = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    defer fixture.deinit();
    fixture.init();
    fixture.transport.events.open = true;
    // In the background nothing polls: only the hello says who the user is.
    fixture.coordinator.start(false);
    fixture.settle();
    try fixture.event(hello_event);
    fixture.settle();
    const connection = fixture.coordinator.bound.?.isolation.digest;
    try testing.expectEqualStrings("u-me", ((try fixture.store().knownOwner(&connection)) orelse return error.TestExpectedOwner).slice());
    // The user moves to another organization meanwhile: org, then the
    // hello of the connection opened after it.
    const seen = fixture.host.wakes.load(.acquire);
    fixture.transport.events.push(org_event);
    try fixture.host.awaitWakes(seen, 1);
    if (fixture.coordinator.stream) |job| job.join();
    fixture.settle();
    try testing.expect(fixture.view().accountScope == null);
    fixture.host.now_ms += inbox.Limits.stream_retry_ms[0];
    fixture.coordinator.onTimer();
    try fixture.event("event: hello\ndata: {\"me\":{\"id\":\"u-other\",\"name\":\"Me elsewhere\"},\"unread\":{\"unread\":0}}\n\n");
    fixture.settle();
    try testing.expectEqualStrings("u-other", ((try fixture.store().knownOwner(&connection)) orelse return error.TestExpectedOwner).slice());
    try testing.expectEqual(@as(usize, 0), fixture.transport.times("/open/v1/me"));
}

// ---------------------------------------------------------------------------
// End to end: the real HTTP engine and adapter against a loopback MetaTeam
// whose long connection stays open while other requests come and go.

/// A loopback MetaTeam, one thread per connection. Every answer closes its
/// connection; the long connection sends its hello, then what is pushed.
const FakeMetaTeam = struct {
    listener: std.Io.net.Server = undefined,
    acceptor: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    handlers: std.ArrayList(std.Thread) = .empty,
    pending: std.ArrayList(u8) = .empty,
    /// What `afterId` answers; owned by the test.
    forward: []const u8 = empty_list,
    connections: std.atomic.Value(u32) = .init(0),
    forwards: std.atomic.Value(u32) = .init(0),
    /// Ends the open long connection.
    drop: std.atomic.Value(bool) = .init(false),
    events_status: std.atomic.Value(u16) = .init(200),
    keys_ok: std.atomic.Value(bool) = .init(true),

    const first =
        \\{"data":{"messages":[{"id":"m1","at":1795428968292,"direction":"in","from":{"id":"ann","name":"Ann"},"text":"hello","readAt":null}]}}
    ;

    fn start(self: *FakeMetaTeam) !void {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.listener = try address.listen(testing.io, .{ .kernel_backlog = 16 });
        self.acceptor = try std.Thread.spawn(.{}, accept, .{self});
    }
    fn stop(self: *FakeMetaTeam) void {
        self.stopping.store(true, .release);
        // Wake the acceptor with one last connection.
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.listener.socket.address.getPort()) };
        if (address.connect(testing.io, .{ .mode = .stream, .protocol = .tcp })) |stream| stream.close(testing.io) else |_| {}
        if (self.acceptor) |thread| thread.join();
        for (self.handlers.items) |thread| thread.join();
        self.handlers.deinit(testing.allocator);
        self.pending.deinit(testing.allocator);
        self.listener.deinit(testing.io);
    }
    fn base(self: *FakeMetaTeam, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}/team", .{self.listener.socket.address.getPort()}) catch unreachable;
    }
    fn push(self: *FakeMetaTeam, bytes: []const u8) void {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.pending.appendSlice(testing.allocator, bytes) catch unreachable;
    }
    fn setForward(self: *FakeMetaTeam, bytes: []const u8) void {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.forward = bytes;
    }

    fn accept(self: *FakeMetaTeam) void {
        while (!self.stopping.load(.acquire)) {
            const connection = self.listener.accept(testing.io) catch return;
            if (self.stopping.load(.acquire)) {
                connection.close(testing.io);
                return;
            }
            const thread = std.Thread.spawn(.{}, handle, .{ self, connection }) catch {
                connection.close(testing.io);
                continue;
            };
            self.mutex.lockUncancelable(testing.io);
            defer self.mutex.unlock(testing.io);
            self.handlers.append(testing.allocator, thread) catch unreachable;
        }
    }
    fn handle(self: *FakeMetaTeam, connection: std.Io.net.Stream) void {
        defer connection.close(testing.io);
        self.serve(connection) catch {};
    }
    fn serve(self: *FakeMetaTeam, connection: std.Io.net.Stream) !void {
        var reads: [4096]u8 = undefined;
        var writes: [4096]u8 = undefined;
        var reader = connection.reader(testing.io, &reads);
        var writer = connection.writer(testing.io, &writes);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        var headers = request.iterateHeaders();
        while (headers.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "Authorization") and !std.mem.eql(u8, header.value, "Bearer " ++ sentinel_key)) {
            self.keys_ok.store(false, .release);
        };
        const target = request.head.target;
        if (std.mem.eql(u8, target, "/team/open/v1/events")) return self.events(&request, &writer.interface);
        if (std.mem.eql(u8, target, "/team/open/v1/me")) return request.respond("{\"data\":{\"id\":\"u-me\",\"name\":\"Me\"}}", .{ .keep_alive = false });
        if (std.mem.eql(u8, target, "/team/open/v1/unread")) return request.respond("{\"data\":{\"unread\":1,\"byPeer\":[{\"peer\":{\"id\":\"ann\",\"name\":\"Ann\"},\"unread\":1}]}}", .{ .keep_alive = false });
        if (std.mem.eql(u8, target, "/team/open/v1/messages?limit=500")) return request.respond(first, .{ .keep_alive = false });
        if (std.mem.startsWith(u8, target, "/team/open/v1/messages?afterId=")) {
            _ = self.forwards.fetchAdd(1, .acq_rel);
            self.mutex.lockUncancelable(testing.io);
            const answer = self.forward;
            self.mutex.unlock(testing.io);
            return request.respond(answer, .{ .keep_alive = false });
        }
        if (std.mem.startsWith(u8, target, "/team/open/v1/messages?peer=")) return request.respond(empty_list, .{ .keep_alive = false });
        return request.respond("{\"error\":{\"code\":\"404\"}}", .{ .status = .not_found, .keep_alive = false });
    }
    /// The long connection: its hello, then what is pushed, until it is
    /// dropped or the test ends. It never ends on its own.
    fn events(self: *FakeMetaTeam, request: *std.http.Server.Request, writer: *std.Io.Writer) !void {
        _ = self.connections.fetchAdd(1, .acq_rel);
        const status = self.events_status.load(.acquire);
        if (status != 200) return request.respond("{\"error\":{\"code\":\"401\"}}", .{ .status = @enumFromInt(status), .keep_alive = false });
        try writer.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n");
        try writer.writeAll(hello_event);
        try writer.flush();
        while (!self.stopping.load(.acquire)) {
            if (self.drop.swap(false, .acq_rel)) return;
            self.mutex.lockUncancelable(testing.io);
            const bytes = self.pending.toOwnedSlice(testing.allocator) catch unreachable;
            self.mutex.unlock(testing.io);
            defer testing.allocator.free(bytes);
            if (bytes.len != 0) {
                try writer.writeAll(bytes);
                try writer.flush();
            }
            std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
        }
    }
};

/// A coordinator over the real engine and adapter, its clock the one that
/// counts sleep, driven as the Host drives it: a drain on every wake, and
/// one at least every 20 ms in place of its timer.
const EndToEnd = struct {
    fake: FakeMetaTeam = .{},
    threaded: std.Io.Threaded = undefined,
    engine: @import("metawork_http_transport").Engine = undefined,
    adapter: http.Adapter = undefined,
    management: TestManagement = .{ .runtime = .init(testing.allocator) },
    host: TestHost,
    source: TestSource = .{},
    coordinator: Coordinator = undefined,
    base_buffer: [64]u8 = undefined,

    fn init(self: *EndToEnd) !void {
        try self.fake.start();
        self.threaded = .init(testing.allocator, .{ .async_limit = .nothing });
        self.engine.init(testing.allocator, self.threaded.io());
        self.adapter = .{ .http = &self.engine };
        self.source.base = self.fake.base(&self.base_buffer);
        self.coordinator = .{
            .allocator = testing.allocator,
            .io = self.threaded.io(),
            .management = self.management.management(),
            .mirror_place = .memory,
            .transport = self.adapter.transport(),
            .retire_fn = http.Adapter.retire,
            .retire_context = &self.adapter,
            .source = self.source.source(),
            .host = self.host.host(),
        };
        self.coordinator.start(true);
    }
    fn deinit(self: *EndToEnd) void {
        self.coordinator.shutdown();
        self.engine.deinit();
        self.threaded.deinit();
        self.fake.stop();
        self.management.runtime.deinit();
    }
    /// Drives the coordinator until `done` holds, at most `ms`.
    fn until(self: *EndToEnd, comptime done: fn (*EndToEnd) bool, ms: u64) !void {
        const deadline = http.Cancellation.now(testing.io) + ms;
        while (!done(self)) {
            if (http.Cancellation.now(testing.io) >= deadline) return error.Timeout;
            const seen = self.host.wakes.load(.acquire);
            testing.io.futexWaitTimeout(u32, &self.host.wakes.raw, seen, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }) catch {};
            self.coordinator.drain();
        }
    }
    fn live(self: *EndToEnd) bool {
        return self.management.runtime.stream.phase == .live;
    }
    fn synced(self: *EndToEnd) bool {
        return self.live() and self.management.runtime.view().state == .ready;
    }
    fn kept(self: *EndToEnd, id: []const u8) bool {
        const scope = self.management.runtime.account_scope orelse return false;
        const store = self.coordinator.store() orelse return false;
        return (store.locate(&scope, "ann", id) catch return false) != null;
    }
};

test "inbox end to end: a hello syncs from head, a pushed message syncs it in and moves its conversation; an event with the key is dropped whole; closing does not wait for MetaTeam to end the stream" {
    var e2e: EndToEnd = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    try e2e.init();
    defer e2e.deinit();
    try e2e.until(struct {
        fn done(self: *EndToEnd) bool {
            return self.synced() and self.kept("m1");
        }
    }.done, 10_000);
    const scope = e2e.management.runtime.account_scope.?;
    const before = (try e2e.coordinator.store().?.conversationRevision(&scope, "ann")).?;
    e2e.fake.setForward("{\"data\":{\"messages\":[{\"id\":\"m2\",\"at\":1795428969000,\"direction\":\"in\",\"from\":{\"id\":\"ann\",\"name\":\"Ann\"},\"text\":\"pushed\",\"readAt\":null}]}}");
    e2e.fake.push("event: message\ndata: {\"message\":{\"id\":\"m2\"}}\n\n");
    try e2e.until(struct {
        fn done(self: *EndToEnd) bool {
            return self.kept("m2");
        }
    }.done, 10_000);
    try testing.expect((try e2e.coordinator.store().?.conversationRevision(&scope, "ann")).? > before);
    // The list a Renderer watches shows it too.
    const Moved = struct {
        var from: u64 = 0;
        fn done(self: *EndToEnd) bool {
            for (self.management.runtime.view().conversations) |row| if (std.mem.eql(u8, row.peerId, "ann")) return row.revision.value > from;
            return false;
        }
    };
    Moved.from = before;
    try e2e.until(Moved.done, 10_000);
    // A read naming the key is dropped whole, and only says to sync.
    const forwards = e2e.fake.forwards.load(.acquire);
    e2e.fake.push("event: read\ndata: {\"who\":\"me\",\"peer\":{\"id\":\"ann\",\"name\":\"" ++ sentinel_key ++ "\"},\"ids\":[\"m2\"]}\n\n");
    const Forwards = struct {
        var seen: u32 = 0;
        fn done(self: *EndToEnd) bool {
            return self.fake.forwards.load(.acquire) > seen;
        }
    };
    Forwards.seen = forwards;
    try e2e.until(Forwards.done, 10_000);
    var buffer: [16 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.json.Stringify.value(e2e.management.runtime.view(), .{}, &writer);
    try testing.expect(std.mem.indexOf(u8, writer.buffered(), sentinel_key) == null);
    try testing.expect(e2e.fake.keys_ok.load(.acquire));
    // MetaTeam never ends the stream; closing ends it.
    const started = http.Cancellation.now(testing.io);
    e2e.coordinator.shutdown();
    try testing.expect(http.Cancellation.now(testing.io) - started < 3_000);
}

test "inbox end to end: a long connection MetaTeam ends opens again after its delay; a refused one stays closed" {
    var e2e: EndToEnd = .{ .host = .{ .main_thread = std.Thread.getCurrentId() } };
    try e2e.init();
    defer e2e.deinit();
    try e2e.until(EndToEnd.live, 10_000);
    e2e.fake.drop.store(true, .release);
    try e2e.until(struct {
        fn done(self: *EndToEnd) bool {
            return self.fake.connections.load(.acquire) == 2 and self.live();
        }
    }.done, 10_000);
    e2e.fake.events_status.store(401, .release);
    e2e.fake.drop.store(true, .release);
    try e2e.until(struct {
        fn done(self: *EndToEnd) bool {
            return self.management.runtime.view().state == .reauthorize;
        }
    }.done, 15_000);
    const connections = e2e.fake.connections.load(.acquire);
    try testing.expectEqual(@as(u32, 3), connections);
    // Longer than every delay it had: nothing opens again.
    const Quiet = struct {
        var until_ms: u64 = 0;
        fn done(_: *EndToEnd) bool {
            return http.Cancellation.now(testing.io) >= until_ms;
        }
    };
    Quiet.until_ms = http.Cancellation.now(testing.io) + 2_500;
    try e2e.until(Quiet.done, 5_000);
    try testing.expectEqual(connections, e2e.fake.connections.load(.acquire));
}
