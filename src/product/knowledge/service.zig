//! The knowledge service as MetaWork asks it: which addresses, what an answer
//! must hold, and what a refusal means.
//!
//! The service's public interface takes the account's Metask token, and an
//! answer that lacks what a space needs is refused whole. A few figures only
//! the service's own web page shows are asked with a session that the token is
//! exchanged for. That session is a credential like the token: it lives for
//! one piece of work, in this file only, and is zeroed when the work ends.
//! Whatever of those figures cannot be read is left out, never guessed.
//!
//! One piece of work runs on a worker thread that Application owns. Nothing
//! here holds Product state.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// The service's one public address. The token goes nowhere else.
pub const origin = "https://mind.metask-ai.com";

pub const Limits = struct {
    pub const token_bytes = 16 * 1024;
    pub const address_bytes = 512;
    pub const session_answer_bytes = 32 * 1024;
    pub const spaces_answer_bytes = 4 * 1024 * 1024;
    pub const files_answer_bytes = 8 * 1024 * 1024;
};

/// What the service names a space by.
pub const Id = [id_prefix.len + 32]u8;
const id_prefix = "resource_package:";

pub fn parseId(text: []const u8) ?Id {
    if (text.len != @sizeOf(Id) or !std.mem.startsWith(u8, text, id_prefix)) return null;
    for (text[id_prefix.len..]) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return text[0..@sizeOf(Id)].*;
}

pub const State = enum { empty, pending, organizing, ready, unavailable };

pub const Space = struct {
    id: Id,
    name: []const u8,
    description: []const u8,
    owner: []const u8,
    /// Someone else's: MetaWork only reads it.
    shared: bool,
    files: u64,
    state: State,
    /// Made by the service, not by the user.
    automatic: bool,
};

pub const FileState = enum { ready, pending, working, @"error" };

pub const File = struct {
    /// The path within the space, `/` between folders.
    name: []const u8,
    size: ?u64,
    state: FileState,
    summary: []const u8,
};

/// What one space's organized text comes to.
pub const Measure = struct {
    /// A shared space by its id. Only the name tells the user's own spaces
    /// apart in this answer; the service keeps those unique for one account.
    of: union(enum) { shared: Id, own: []const u8 },
    pages: u64,
    bytes: u64,
};

/// Which figures are worth asking for.
pub const Wanted = struct { own: bool, shared: bool };

pub const Work = union(enum) {
    /// `fresh` passes over what the service remembers of its last answer.
    spaces: struct { fresh: bool },
    measures: Wanted,
    files: Id,

    /// The request it begins with.
    pub fn first(self: Work) Step {
        return switch (self) {
            .spaces => .spaces,
            .measures => .session,
            .files => .files,
        };
    }
};

pub const Result = union(enum) {
    spaces: []Space,
    measures: []Measure,
    files: []File,
    failed: Error,
};

pub const TransportError = error{ Network, Timeout, Cancelled, InvalidResponse };
pub const Error = TransportError || Allocator.Error || error{ Unauthorized, Refused, NotFound, RateLimited, Unavailable };

pub const Request = struct {
    method: enum { get, post } = .get,
    url: []const u8,
    /// The token or the session, without the scheme's name.
    bearer: []const u8,
    /// Whose request it is, so that accounts never share a connection.
    account: []const u8,
};

pub const Response = struct { status: u16, body: []const u8 };

/// One HTTPS request, which follows no redirect. The body is in `output`.
pub const Transport = struct {
    context: *anyopaque,
    perform_fn: *const fn (*anyopaque, Request, Control, output: []u8, http_request: *?u64) TransportError!Response,
};

pub const Control = struct {
    cancellation: *const std.Io.Event,
    /// When the whole piece of work ends.
    deadline: std.Io.Clock.Timestamp,
};

/// The request a failure came from.
pub const Step = enum { spaces, files, session, own_measures, shared_measures };

/// One request that failed, for the log.
pub const Fault = struct {
    step: Step,
    err: Error,
    http_status: ?u16 = null,
    http_request: ?u64 = null,
};

/// One piece of work, by one worker. What `perform` answers lives in `arena`.
pub const Worker = struct {
    /// For what an answer is read into; its bytes are zeroed.
    allocator: Allocator,
    arena: Allocator,
    transport: Transport,
    control: Control,
    account: []const u8,
    token: []const u8,
    faults: [max_faults]Fault = undefined,
    fault_count: usize = 0,

    /// Either half of the figures may fail; no other work goes on after one.
    pub const max_faults = 2;

    pub fn perform(self: *Worker, work: Work) Result {
        return switch (work) {
            .spaces => |read| .{ .spaces = self.spaces(read.fresh) catch |err| return .{ .failed = err } },
            .measures => |wanted| .{ .measures = self.measures(wanted) catch |err| return .{ .failed = err } },
            .files => |id| .{ .files = self.files(id) catch |err| return .{ .failed = err } },
        };
    }

    /// Whether the service refused the Metask token, not the session.
    pub fn tokenRefused(self: *const Worker) bool {
        for (self.faults[0..self.fault_count]) |value| switch (value.step) {
            .spaces, .files, .session => if (value.err == error.Unauthorized) return true,
            .own_measures, .shared_measures => {},
        };
        return false;
    }

    fn spaces(self: *Worker, fresh: bool) Error![]Space {
        const answer = try self.ask(struct { knowledge_bases: []const struct {
            kb: []const u8,
            name: []const u8,
            description: ?[]const u8 = null,
            source: []const u8,
            owner: ?[]const u8 = null,
            status: ?[]const u8 = null,
            state: ?[]const u8 = null,
            kind: ?[]const u8 = null,
            file_count: ?u64 = null,
        } }, .spaces, .{
            .url = origin ++ "/api/v2/me/knowledge-bases",
            .query = if (fresh) "?fresh=1" else "",
        });
        const result = try self.arena.alloc(Space, answer.knowledge_bases.len);
        for (answer.knowledge_bases, result) |entry, *space| space.* = .{
            .id = parseId(entry.kb) orelse return self.fault(.spaces, error.InvalidResponse),
            .name = entry.name,
            .description = entry.description orelse "",
            .owner = entry.owner orelse "",
            // Anything but the user's own is read only.
            .shared = !eql(entry.source, "own"),
            .files = entry.file_count orelse 0,
            .state = if (!eql(entry.status orelse "", "ok"))
                .unavailable
            else if (eql(entry.state orelse "", "generating"))
                .organizing
            else
                std.meta.stringToEnum(State, entry.state orelse "") orelse .pending,
            .automatic = eql(entry.kind orelse "", "worklog"),
        };
        return result;
    }

    fn files(self: *Worker, id: Id) Error![]File {
        const answer = try self.ask(struct { files: []const struct {
            path: ?[]const u8 = null,
            name: []const u8,
            size: ?u64 = null,
            state: ?[]const u8 = null,
            summary: ?[]const u8 = null,
        } }, .files, .{
            .url = origin ++ "/api/v2/me/knowledge-bases/",
            .query = &id,
            .max_bytes = Limits.files_answer_bytes,
        });
        const result = try self.arena.alloc(File, answer.files.len);
        for (answer.files, result) |entry, *file| file.* = .{
            .name = entry.path orelse entry.name,
            .size = entry.size,
            .state = std.StaticStringMap(FileState).initComptime(.{
                .{ "done", .ready },
                .{ "work", .working },
                // Failed, or of a kind the service does not organize.
                .{ "err", .@"error" },
                .{ "no", .@"error" },
            }).get(entry.state orelse "") orelse .pending,
            .summary = entry.summary orelse "",
        };
        return result;
    }

    /// Fails only when neither figure could be read.
    fn measures(self: *Worker, wanted: Wanted) Error![]Measure {
        var session = try self.openSession();
        defer session.close();
        var result: std.ArrayList(Measure) = .empty;
        var failed: ?Error = null;
        if (wanted.own) self.ownMeasures(&session, &result) catch |err| {
            failed = err;
        };
        if (wanted.shared) self.sharedMeasures(&session, &result) catch |err| {
            failed = err;
        };
        if (result.items.len == 0) if (failed) |err| return err;
        return result.items;
    }

    fn ownMeasures(self: *Worker, session: *const Session, result: *std.ArrayList(Measure)) Error!void {
        const base = session.web orelse return self.fault(.own_measures, error.InvalidResponse);
        const answer = try self.ask(struct { scopes: []const struct {
            name: ?[]const u8 = null,
            owner_user_uuid: ?[]const u8 = null,
            doc_count: ?u64 = null,
            content_bytes: ?u64 = null,
        } }, .own_measures, .{ .url = base, .query = "/api/scopes", .bearer = session.token });
        for (answer.scopes) |entry| {
            // Only what is the user's own; the answer may hold more.
            if (entry.owner_user_uuid) |owner| if (!eql(owner, session.user)) continue;
            try result.append(self.arena, .{
                .of = .{ .own = entry.name orelse continue },
                .pages = entry.doc_count orelse continue,
                .bytes = entry.content_bytes orelse continue,
            });
        }
    }

    fn sharedMeasures(self: *Worker, session: *const Session, result: *std.ArrayList(Measure)) Error!void {
        const answer = try self.ask(struct { knowledge_bases: []const struct {
            kb: ?[]const u8 = null,
            doc_count: ?u64 = null,
            content_bytes: ?u64 = null,
        } }, .shared_measures, .{ .url = origin ++ "/api/kb-access/knowledge-bases", .bearer = session.token });
        for (answer.knowledge_bases) |entry| try result.append(self.arena, .{
            .of = .{ .shared = parseId(entry.kb orelse continue) orelse continue },
            .pages = entry.doc_count orelse continue,
            .bytes = entry.content_bytes orelse continue,
        });
    }

    const Session = struct {
        allocator: Allocator,
        token: []u8,
        user: []const u8,
        /// Where the user's own spaces are; null when the service named no
        /// HTTPS address for it.
        web: ?[]const u8,

        fn close(self: *Session) void {
            std.crypto.secureZero(u8, self.token);
            self.allocator.free(self.token);
            self.* = undefined;
        }
    };

    fn openSession(self: *Worker) Error!Session {
        // Read outside the arena, which nobody zeroes.
        var secret: std.heap.ArenaAllocator = .init(self.allocator);
        defer secret.deinit();
        const answer = try self.askInto(secret.allocator(), struct {
            token: []const u8,
            user_uuid: []const u8,
            node_proxy_url: ?[]const u8 = null,
        }, .session, .{ .method = .post, .url = origin ++ "/api/v2/me/session" });
        defer std.crypto.secureZero(u8, @constCast(answer.token));
        if (answer.token.len == 0 or answer.token.len > Limits.token_bytes) return self.fault(.session, error.InvalidResponse);
        const user = try self.arena.dupe(u8, answer.user_uuid);
        const web = if (webAddress(answer.node_proxy_url orelse "")) |address| try self.arena.dupe(u8, address) else null;
        return .{ .allocator = self.allocator, .token = try self.allocator.dupe(u8, answer.token), .user = user, .web = web };
    }

    const Ask = struct {
        method: @FieldType(Request, "method") = .get,
        url: []const u8,
        /// What follows `url` in the address.
        query: []const u8 = "",
        /// The session; without one, the Metask token.
        bearer: ?[]const u8 = null,
        max_bytes: usize = Limits.spaces_answer_bytes,
    };

    fn ask(self: *Worker, comptime Data: type, step: Step, request: Ask) Error!Data {
        return self.askInto(self.arena, Data, step, request);
    }

    fn askInto(self: *Worker, into: Allocator, comptime Data: type, step: Step, request: Ask) Error!Data {
        var address: [2 * Limits.address_bytes]u8 = undefined;
        const url = std.fmt.bufPrint(&address, "{s}{s}", .{ request.url, request.query }) catch unreachable;
        const output = try self.allocator.alloc(u8, if (step == .session) Limits.session_answer_bytes else request.max_bytes);
        defer self.allocator.free(output);
        defer if (step == .session) std.crypto.secureZero(u8, output);
        var http_request: ?u64 = null;
        const response = self.transport.perform_fn(self.transport.context, .{
            .method = request.method,
            .url = url,
            .bearer = request.bearer orelse self.token,
            .account = self.account,
        }, self.control, output, &http_request) catch |err|
            return self.note(.{ .step = step, .err = err, .http_request = http_request });
        const refusal: ?Error = switch (response.status) {
            200 => null,
            401 => error.Unauthorized,
            403 => error.Refused,
            404 => error.NotFound,
            429 => error.RateLimited,
            else => error.Unavailable,
        };
        if (refusal) |err| return self.note(.{ .step = step, .err = err, .http_status = response.status, .http_request = http_request });
        const envelope = std.json.parseFromSliceLeaky(struct { success: bool, data: Data }, into, response.body, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| return self.note(.{
            .step = step,
            .err = if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidResponse,
            .http_status = response.status,
            .http_request = http_request,
        });
        if (!envelope.success) return self.note(.{ .step = step, .err = error.InvalidResponse, .http_status = response.status, .http_request = http_request });
        return envelope.data;
    }

    fn fault(self: *Worker, step: Step, err: Error) Error {
        return self.note(.{ .step = step, .err = err });
    }

    fn note(self: *Worker, value: Fault) Error {
        self.faults[self.fault_count] = value;
        self.fault_count += 1;
        return value.err;
    }
};

/// An HTTPS address the session may be sent to, without a final slash.
fn webAddress(text: []const u8) ?[]const u8 {
    const address = std.mem.trimEnd(u8, text, "/");
    if (address.len == 0 or address.len > Limits.address_bytes) return null;
    const uri = std.Uri.parse(address) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return null;
    if (uri.host == null or uri.host.?.isEmpty()) return null;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return null;
    return address;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The service as a test scripts it: one answer per address, and who asked.
pub const testing = struct {
    pub const Answer = struct { path: []const u8, status: u16 = 200, body: []const u8 = "", err: ?TransportError = null };

    pub const Service = struct {
        answers: []const Answer,
        asked: [8]struct { url: [256]u8, len: usize, session: bool } = undefined,
        count: usize = 0,

        pub const token = "metask-token";
        pub const session = "web-session";

        pub fn transport(self: *Service) Transport {
            return .{ .context = self, .perform_fn = perform };
        }

        pub fn url(self: *const Service, index: usize) []const u8 {
            return self.asked[index].url[0..self.asked[index].len];
        }

        fn perform(context: *anyopaque, request: Request, _: Control, output: []u8, http_request: *?u64) TransportError!Response {
            const self: *Service = @ptrCast(@alignCast(context));
            const slot = &self.asked[self.count];
            self.count += 1;
            http_request.* = self.count;
            slot.len = request.url.len;
            @memcpy(slot.url[0..request.url.len], request.url);
            slot.session = std.mem.eql(u8, request.bearer, session);
            if (!slot.session) std.debug.assert(std.mem.eql(u8, request.bearer, token));
            for (self.answers) |answer| if (std.mem.endsWith(u8, request.url, answer.path)) {
                if (answer.err) |err| return err;
                @memcpy(output[0..answer.body.len], answer.body);
                return .{ .status = answer.status, .body = output[0..answer.body.len] };
            };
            return error.Network;
        }
    };

    pub const own_id = id_prefix ++ "0123456789abcdef0123456789abcdef";
    pub const shared_id = id_prefix ++ "ffffffffffffffffffffffffffffffff";

    pub const spaces_body =
        \\{"success":true,"data":{"knowledge_bases":[
        \\{"kb":"
    ++ own_id ++
        \\","name":"Research","description":"Papers","source":"own","owner":"Ann","status":"ok","state":"generating","file_count":3,"later":1},
        \\{"kb":"
    ++ shared_id ++
        \\","name":"Handbook","description":null,"source":"shared","owner":"Bo","status":"closed","state":"ready","file_count":null},
        \\{"kb":"resource_package:00000000000000000000000000000001","name":"Saved","source":"own","status":"ok","state":"empty","file_count":0,"kind":"worklog"}]}}
    ;
    pub const session_body =
        \\{"success":true,"data":{"token":"web-session","expires_in":60,"node_proxy_url":"https://web.example/base/","user_uuid":"u1"}}
    ;
    pub const scopes_body =
        \\{"success":true,"data":{"scopes":[{"name":" Research ","owner_user_uuid":"u1","doc_count":2,"content_bytes":2048},
        \\{"name":"Someone else's","owner_user_uuid":"u2","doc_count":9,"content_bytes":9},{"name":"No figures","owner_user_uuid":"u1"}]}}
    ;
    pub const shared_body =
        \\{"success":true,"data":{"knowledge_bases":[{"kb":"
    ++ own_id ++
        \\"},{"kb":"
    ++ shared_id ++
        \\","doc_count":4,"content_bytes":512}]}}
    ;
    pub const files_body =
        \\{"success":true,"data":{"files":[{"path":"a/one.pdf","name":"one.pdf","size":2048,"state":"done","summary":"First"},
        \\{"path":null,"name":"two.md","size":null,"state":"pre"},{"path":"three.bin","name":"three.bin","size":1,"state":"no"}]}}
    ;

    pub fn worker(service: *Service, arena: Allocator, cancellation: *const std.Io.Event) Worker {
        return .{
            .allocator = std.testing.allocator,
            .arena = arena,
            .transport = service.transport(),
            .control = .{ .cancellation = cancellation, .deadline = .fromNow(std.testing.io, .{ .raw = .fromSeconds(60), .clock = .boot }) },
            .account = "7",
            .token = Service.token,
        };
    }
};

const TestRun = struct {
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    cancellation: std.Io.Event = .unset,
    service: testing.Service,
    worker: Worker = undefined,

    fn perform(self: *TestRun, work: Work) Result {
        self.worker = testing.worker(&self.service, self.arena.allocator(), &self.cancellation);
        return self.worker.perform(work);
    }
};

test "knowledge service: a list says whose each space is, and one that cannot be named is refused whole" {
    var run: TestRun = .{ .service = .{ .answers = &.{.{ .path = "?fresh=1", .body = testing.spaces_body }} } };
    defer run.arena.deinit();
    const spaces = run.perform(.{ .spaces = .{ .fresh = true } }).spaces;
    try std.testing.expectEqualStrings(origin ++ "/api/v2/me/knowledge-bases?fresh=1", run.service.url(0));
    try std.testing.expectEqual(3, spaces.len);
    try std.testing.expect(!spaces[0].shared and spaces[1].shared and spaces[2].automatic);
    try std.testing.expectEqual(State.organizing, spaces[0].state);
    // What its owner no longer shares is not shown as ready.
    try std.testing.expectEqual(State.unavailable, spaces[1].state);

    var broken: TestRun = .{ .service = .{ .answers = &.{.{ .path = "/me/knowledge-bases", .body =
        \\{"success":true,"data":{"knowledge_bases":[{"kb":"../session","name":"x","source":"own"}]}}
    }} } };
    defer broken.arena.deinit();
    try std.testing.expectEqual(error.InvalidResponse, broken.perform(.{ .spaces = .{ .fresh = false } }).failed);
}

test "knowledge service: the figures use the session, only over HTTPS, and one half may be missing" {
    const wanted: Work = .{ .measures = .{ .own = true, .shared = true } };
    var both: TestRun = .{ .service = .{ .answers = &.{
        .{ .path = "/me/session", .body = testing.session_body },
        .{ .path = "/api/scopes", .body = testing.scopes_body },
        .{ .path = "/kb-access/knowledge-bases", .body = testing.shared_body },
    } } };
    defer both.arena.deinit();
    const measures = both.perform(wanted).measures;
    try std.testing.expectEqual(2, measures.len);
    try std.testing.expectEqual(2048, measures[0].bytes);
    try std.testing.expectEqual(4, measures[1].pages);
    try std.testing.expectEqualStrings("https://web.example/base/api/scopes", both.service.url(1));
    try std.testing.expect(!both.service.asked[0].session and both.service.asked[1].session and both.service.asked[2].session);

    // An address without HTTPS is not asked, and costs only its own half.
    var plain: TestRun = .{ .service = .{ .answers = &.{
        .{ .path = "/me/session", .body =
        \\{"success":true,"data":{"token":"web-session","user_uuid":"u1","node_proxy_url":"http://web.example"}}
        },
        .{ .path = "/kb-access/knowledge-bases", .body = testing.shared_body },
    } } };
    defer plain.arena.deinit();
    try std.testing.expectEqual(1, plain.perform(wanted).measures.len);
    try std.testing.expectEqual(2, plain.service.count);
    try std.testing.expectEqual(Step.own_measures, plain.worker.faults[0].step);

    var refused: TestRun = .{ .service = .{ .answers = &.{.{ .path = "/me/session", .status = 401 }} } };
    defer refused.arena.deinit();
    try std.testing.expectEqual(error.Unauthorized, refused.perform(wanted).failed);
    try std.testing.expectEqual(401, refused.worker.faults[0].http_status.?);
    try std.testing.expect(refused.worker.tokenRefused() and !plain.worker.tokenRefused());
}
