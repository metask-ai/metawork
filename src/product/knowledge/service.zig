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
pub const changes = @import("changes.zig");
const search = @import("search.zig");

const Allocator = std.mem.Allocator;

/// The service's one public address. The token goes nowhere else.
pub const origin = "https://mind.metask-ai.com";

pub const Limits = struct {
    pub const token_bytes = 16 * 1024;
    pub const address_bytes = 512;
    pub const path_bytes = 3 * 1024;
    /// The start of a file's text that is shown.
    pub const text_bytes = 256 * 1024;
    /// A picture, as the service reduces it, within one Bridge answer.
    pub const image_bytes = 640 * 1024;
    pub const session_answer_bytes = 32 * 1024;
    /// What a change is answered with.
    pub const answer_bytes = 256 * 1024;
    /// The service's own words shown to the user.
    pub const message_bytes = 512;
    pub const spaces_answer_bytes = 4 * 1024 * 1024;
    pub const files_answer_bytes = 8 * 1024 * 1024;
};

/// What the service names a space by.
pub const Id = [id_prefix.len + 32]u8;
pub const id_prefix = "resource_package:";

pub fn parseId(text: []const u8) ?Id {
    if (text.len != @sizeOf(Id) or !std.mem.startsWith(u8, text, id_prefix)) return null;
    for (text[id_prefix.len..]) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return text[0..@sizeOf(Id)].*;
}

/// A count or a size the interface holds exactly; a larger one is no answer.
pub const Count = u53;

pub const State = enum { empty, pending, organizing, ready, unavailable };

pub const Space = struct {
    id: Id,
    name: []const u8,
    description: []const u8,
    owner: []const u8,
    /// Someone else's: MetaWork only reads it.
    shared: bool,
    /// Null when the service did not say.
    files: ?Count,
    state: State,
    /// Made by the service, not by the user.
    automatic: bool,
    /// What it is about, as the service sums it up.
    subject: []const u8,
    /// It holds something that may be searched now.
    searchable: bool,
};

pub const FileState = enum { ready, pending, working, @"error" };

pub const File = struct {
    /// The path within the space, `/` between folders.
    name: []const u8,
    size: ?Count,
    state: FileState,
    summary: []const u8,
};

/// What one space's organized text comes to.
pub const Measure = struct {
    /// A shared space by its id. Only the name tells the user's own spaces
    /// apart in this answer; the service keeps those unique for one account.
    of: union(enum) { shared: Id, own: []const u8 },
    pages: Count,
    bytes: Count,
};

/// What can be read of one file here.
pub const Content = union(enum) {
    /// Nothing the service has made of it can be shown.
    none,
    text: struct {
        body: []const u8,
        /// The file's own Markdown or what the service converted it to; other
        /// text is shown as it is.
        markdown: bool,
        truncated: bool,
    },
    image: struct { media_type: []const u8, bytes: []const u8 },
};

pub const FileRef = struct { space: Id, path: []const u8 };

/// Which figures are worth asking for.
pub const Wanted = struct { own: bool, shared: bool };

pub const Work = union(enum) {
    /// `fresh` passes over what the service remembers of its last answer.
    spaces: struct { fresh: bool },
    measures: Wanted,
    files: Id,
    file: FileRef,
    search: search.Query,
    create: changes.Draft,
    edit: struct { space: changes.Own, draft: changes.Draft },
    leave: Id,
    remove: struct { space: Id, proof: ?[]const u8 },
    remove_material: struct { space: changes.Own, path: []const u8, folder: bool },

    /// The same work with nothing borrowed of the list or the confirmation,
    /// which may be gone before it is done.
    pub fn clone(self: Work, arena: Allocator) Allocator.Error!Work {
        var owned = self;
        switch (owned) {
            .search => |*query| query.* = try query.clone(arena),
            .edit => |*edit| edit.space.name = try arena.dupe(u8, edit.space.name),
            .remove_material => |*material| material.space.name = try arena.dupe(u8, material.space.name),
            .remove => |*remove| if (remove.proof) |proof| {
                remove.proof = try arena.dupe(u8, proof);
            },
            else => {},
        }
        return owned;
    }
};

pub const Result = union(enum) {
    spaces: []Space,
    measures: []Measure,
    files: []File,
    file: Content,
    found: search.Found,
    change: changes.Change,
    /// Nothing was deleted: this is what would be.
    removal: changes.Removal,
    failed: Error,
};

/// `Unreadable` is the user's own file, which could not be read to its end.
pub const TransportError = error{ Network, Timeout, Cancelled, InvalidResponse, Unreadable };
pub const Error = TransportError || Allocator.Error || error{ Unauthorized, Refused, NotFound, RateLimited, Unavailable };

/// What a request is let in by.
pub const Credential = union(enum) {
    /// The token or the session, without the scheme's name.
    bearer: []const u8,
    /// A ticket that reads one space.
    ticket: []const u8,
    /// The address itself.
    address,
};

pub const Body = union(enum) {
    none,
    json: []const u8,
    /// `size` bytes of `source` between the two ends, read as they are sent.
    file: struct { content_type: []const u8, head: []const u8, source: *std.Io.Reader, size: u64, tail: []const u8 },
};

pub const Request = struct {
    method: enum { get, post, patch, delete } = .get,
    url: []const u8,
    credential: Credential,
    body: Body = .none,
    /// Whose request it is, so that accounts never share a connection.
    account: []const u8,
    /// Names the service's own page as where it comes from: the address in
    /// the answer is then one a page may use.
    as_page: bool = false,
    /// Ends the read where the output is full instead of failing.
    prefix: bool = false,
};

pub const Response = struct {
    status: u16,
    body: []const u8,
    /// False for a prefix.
    whole: bool = true,
};

/// What is known of a request however it ended.
pub const Trace = struct {
    http_request: ?u64 = null,
    /// Some of it may have reached the service.
    sent: bool = false,
};

/// One HTTPS request, which follows no redirect. The body is in `output`; of
/// a refusal, as much as fits.
pub const Transport = struct {
    context: *anyopaque,
    perform_fn: *const fn (*anyopaque, Request, Control, output: []u8, *Trace) TransportError!Response,
};

pub const Control = struct {
    cancellation: *const std.Io.Event,
    /// When the whole piece of work ends; null for one that may take as long
    /// as it keeps moving.
    deadline: ?std.Io.Clock.Timestamp,
};

/// The request a failure came from; `start` when there was none, because the
/// work itself could not begin, and `answer` when what was read is more than
/// one answer holds.
pub const Step = enum { start, answer, spaces, files, session, own_measures, shared_measures, ticket, file_view, file_content, search, table_rows, own_space, create, edit, leave, delete, remove_material, add_link, upload_address, upload };

/// One request that failed, for the log.
pub const Fault = struct {
    step: Step,
    err: anyerror,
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
    /// The last answer to a change has in it what let that in.
    repeats_secret: bool = false,
    faults: [max_faults]Fault = undefined,
    fault_count: usize = 0,

    /// Either half of the figures may fail; no other work goes on after one.
    pub const max_faults = 2;

    pub fn perform(self: *Worker, work: Work) Result {
        return switch (work) {
            .spaces => |read| .{ .spaces = self.spaces(read.fresh) catch |err| return .{ .failed = err } },
            .measures => |wanted| .{ .measures = self.measures(wanted) catch |err| return .{ .failed = err } },
            .files => |id| .{ .files = self.files(id) catch |err| return .{ .failed = err } },
            .file => |ref| .{ .file = self.readFile(ref) catch |err| return .{ .failed = err } },
            .search => |query| .{ .found = search.perform(self, query) catch |err| return .{ .failed = err } },
            .create => |draft| .{ .change = changes.create(self, draft) catch |err| return .{ .failed = err } },
            .edit => |edit| .{ .change = changes.edit(self, edit.space, edit.draft) catch |err| return .{ .failed = err } },
            .leave => |id| .{ .change = changes.leave(self, id) catch |err| return .{ .failed = err } },
            .remove => |remove| switch (changes.remove(self, remove.space, remove.proof) catch |err| return .{ .failed = err }) {
                .change => |made| .{ .change = made },
                .unconfirmed => |removal| .{ .removal = removal },
            },
            .remove_material => |material| .{ .change = changes.removeMaterial(self, material.space, material.path, material.folder) catch |err| return .{ .failed = err } },
        };
    }

    /// Whether the service refused the Metask token, not the session.
    pub fn tokenRefused(self: *const Worker) bool {
        for (self.faults[0..self.fault_count]) |value| switch (value.step) {
            .spaces, .files, .session, .search, .table_rows, .create, .leave, .delete, .upload_address => if (value.err == error.Unauthorized) return true,
            else => {},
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
            file_count: ?Count = null,
            goal: ?[]const u8 = null,
            enabled: ?bool = null,
        } }, .spaces, .{
            .url = if (fresh) origin ++ "/api/v2/me/knowledge-bases?fresh=1" else origin ++ "/api/v2/me/knowledge-bases",
        });
        const result = try self.arena.alloc(Space, answer.knowledge_bases.len);
        for (answer.knowledge_bases, result) |entry, *space| space.* = .{
            .id = parseId(entry.kb) orelse return self.fault(.spaces, error.InvalidResponse),
            .name = entry.name,
            .description = entry.description orelse "",
            .owner = entry.owner orelse "",
            // Anything but the user's own is read only.
            .shared = !eql(entry.source, "own"),
            .files = entry.file_count,
            .state = if (!eql(entry.status orelse "", "ok"))
                .unavailable
            else if (eql(entry.state orelse "", "generating"))
                .organizing
            else
                std.meta.stringToEnum(State, entry.state orelse "") orelse .pending,
            .automatic = eql(entry.kind orelse "", "worklog"),
            .subject = entry.goal orelse "",
            .searchable = (entry.enabled orelse true) and eql(entry.status orelse "", "ok") and entry.file_count != 0,
        };
        return result;
    }

    fn files(self: *Worker, id: Id) Error![]File {
        const answer = try self.ask(struct { files: []const struct {
            path: ?[]const u8 = null,
            name: []const u8,
            size: ?Count = null,
            state: ?[]const u8 = null,
            summary: ?[]const u8 = null,
        } }, .files, .{
            .url = try self.print(origin ++ "/api/v2/me/knowledge-bases/{s}", .{&id}),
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

    /// The user's own spaces and shared ones alike are read with a ticket for
    /// that one space.
    fn readFile(self: *Worker, ref: FileRef) Error!Content {
        var session = try self.openSession();
        defer session.close();
        var ticket = try self.openTicket(&session, ref.space);
        defer ticket.close();
        const read = try self.print("{s}/api/kb-read/{s}/", .{ ticket.web orelse return self.fault(.ticket, error.InvalidResponse), &ref.space });
        const view = try self.ask(struct {
            path: []const u8,
            kind: []const u8,
            exists: bool = false,
            md_path: ?[]const u8 = null,
        }, .file_view, .{ .url = try self.print("{s}file-view?path={f}", .{ read, Escaped{ .text = ref.path } }), .credential = .{ .ticket = ticket.token } });
        if (view.exists and eql(view.kind, "image")) {
            const picture = try self.fetch(.file_content, .{
                .url = try self.print("{s}scope-file?w=1200&path={f}", .{ read, Escaped{ .text = view.path } }),
                .credential = .{ .ticket = ticket.token },
                .prefix = true,
            }, try self.arena.alloc(u8, Limits.image_bytes));
            if (!picture.whole) return .none;
            return .{ .image = .{ .media_type = imageType(picture.body) orelse return .none, .bytes = picture.body } };
        }
        const own_text = view.exists and (eql(view.kind, "markdown") or eql(view.kind, "text"));
        const source = if (own_text) view.path else view.md_path orelse return .none;
        const text = try self.fetch(.file_content, .{
            .url = try self.print("{s}scope-file?path={f}", .{ read, Escaped{ .text = source } }),
            .credential = .{ .ticket = ticket.token },
            .prefix = true,
        }, try self.arena.alloc(u8, Limits.text_bytes));
        const body = wholeCharacters(text) orelse return .none;
        return .{ .text = .{ .body = body, .markdown = !own_text or eql(view.kind, "markdown"), .truncated = !text.whole } };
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

    fn ownMeasures(self: *Worker, session: *const Access, result: *std.ArrayList(Measure)) Error!void {
        const base = session.web orelse return self.fault(.own_measures, error.InvalidResponse);
        const answer = try self.ask(struct { scopes: []const struct {
            name: ?[]const u8 = null,
            owner_user_uuid: ?[]const u8 = null,
            doc_count: ?Count = null,
            content_bytes: ?Count = null,
        } }, .own_measures, .{ .url = try self.print("{s}/api/scopes", .{base}), .credential = .{ .bearer = session.token } });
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

    fn sharedMeasures(self: *Worker, session: *const Access, result: *std.ArrayList(Measure)) Error!void {
        const answer = try self.ask(struct { knowledge_bases: []const struct {
            kb: ?[]const u8 = null,
            doc_count: ?Count = null,
            content_bytes: ?Count = null,
        } }, .shared_measures, .{ .url = origin ++ "/api/kb-access/knowledge-bases", .credential = .{ .bearer = session.token } });
        for (answer.knowledge_bases) |entry| try result.append(self.arena, .{
            .of = .{ .shared = parseId(entry.kb orelse continue) orelse continue },
            .pages = entry.doc_count orelse continue,
            .bytes = entry.content_bytes orelse continue,
        });
    }

    /// What the token is exchanged for: the session, or a ticket.
    pub const Access = struct {
        allocator: Allocator,
        token: []u8,
        user: []const u8 = "",
        /// Where it is for; null when the service named no HTTPS address.
        web: ?[]const u8,

        pub fn close(self: *Access) void {
            std.crypto.secureZero(u8, self.token);
            self.allocator.free(self.token);
            self.* = undefined;
        }
    };

    pub fn openSession(self: *Worker) Error!Access {
        return self.exchange(struct {
            token: []const u8,
            user_uuid: []const u8,
            node_proxy_url: ?[]const u8 = null,
        }, "node_proxy_url", .session, .{ .method = .post, .url = origin ++ "/api/v2/me/session" });
    }

    fn openTicket(self: *Worker, session: *const Access, space: Id) Error!Access {
        return self.exchange(struct {
            token: []const u8,
            node_base_url: ?[]const u8 = null,
        }, "node_base_url", .ticket, .{
            .method = .post,
            .url = try self.print(origin ++ "/api/kb-access/knowledge-bases/{s}/read-session", .{&space}),
            .credential = .{ .bearer = session.token },
            .as_page = true,
        });
    }

    fn exchange(self: *Worker, comptime Data: type, comptime address: []const u8, step: Step, request: Ask) Error!Access {
        // Decoded in one place, which is zeroed however this ends: an answer
        // that is refused was decoded too.
        const storage = try self.allocator.alloc(u8, 2 * Limits.session_answer_bytes);
        defer self.allocator.free(storage);
        defer std.crypto.secureZero(u8, storage);
        var secret: std.heap.FixedBufferAllocator = .init(storage);
        const answer = try self.askInto(secret.allocator(), Data, step, request);
        if (answer.token.len == 0 or answer.token.len > Limits.token_bytes) return self.fault(step, error.InvalidResponse);
        const user = if (@hasField(Data, "user_uuid")) try self.arena.dupe(u8, answer.user_uuid) else "";
        const web = if (webAddress(@field(answer, address) orelse "")) |text| try self.arena.dupe(u8, text) else null;
        return .{ .allocator = self.allocator, .token = try self.allocator.dupe(u8, answer.token), .user = user, .web = web };
    }

    const Ask = struct {
        method: @FieldType(Request, "method") = .get,
        url: []const u8,
        /// Without one, the Metask token.
        credential: ?Credential = null,
        body: Body = .none,
        as_page: bool = false,
        prefix: bool = false,
        max_bytes: usize = Limits.spaces_answer_bytes,
    };

    pub fn print(self: *Worker, comptime format: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(self.arena, format, args);
    }

    pub fn ask(self: *Worker, comptime Data: type, step: Step, request: Ask) Error!Data {
        return self.askInto(self.arena, Data, step, request);
    }

    pub fn askInto(self: *Worker, into: Allocator, comptime Data: type, step: Step, request: Ask) Error!Data {
        const secret = step == .session or step == .ticket or step == .upload_address;
        const output = try self.allocator.alloc(u8, if (secret) Limits.session_answer_bytes else request.max_bytes);
        defer self.allocator.free(output);
        defer if (secret) std.crypto.secureZero(u8, output);
        const response = try self.fetch(step, request, output);
        return decodeInto(into, Data, response.body) catch |err| self.fault(step, err);
    }

    fn decodeInto(into: Allocator, comptime Data: type, body: []const u8) error{ OutOfMemory, InvalidResponse }!Data {
        const envelope = std.json.parseFromSliceLeaky(struct { success: bool, data: Data }, into, body, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidResponse;
        return if (envelope.success) envelope.data else error.InvalidResponse;
    }

    pub fn json(self: *Worker, value: anytype) Allocator.Error![]const u8 {
        return std.json.Stringify.valueAlloc(self.arena, value, .{});
    }

    pub fn decode(self: *Worker, comptime Data: type, body: []const u8) error{ OutOfMemory, InvalidResponse }!Data {
        return decodeInto(self.arena, Data, body);
    }

    /// What the service said to the user, as far as it is shown.
    pub fn words(self: *Worker, message: ?[]const u8) []const u8 {
        const text = message orelse return "";
        if (self.repeats_secret) return "";
        return if (text.len <= Limits.message_bytes) text else wholeCharacters(.{ .status = 0, .body = text[0..Limits.message_bytes], .whole = false }) orelse "";
    }

    pub const Answered = union(enum) { ok: []const u8, ended: changes.Change };

    /// Sends one change, once. An error says that nothing was changed.
    pub fn change(self: *Worker, step: Step, asked: Ask) Error!Answered {
        const output = try self.arena.alloc(u8, Limits.answer_bytes);
        var request = asked;
        // More of an answer than fits is no reason to doubt the change.
        request.prefix = true;
        var trace: Trace = .{};
        const response = self.send(request, output, &trace) catch |err| {
            const ended = self.note(.{ .step = step, .err = err, .http_request = trace.http_request }, err);
            return if (trace.sent and err != error.Unreadable) .{ .ended = .uncertain } else ended;
        };
        self.repeats_secret = std.mem.indexOf(u8, response.body, self.secretOf(request)) != null;
        switch (response.status) {
            200 => return .{ .ok = response.body },
            400, 404, 409, 413 => {},
            // It may have been made before whoever answers gave up on it.
            500...599 => {
                self.keep(.{ .step = step, .err = error.Unavailable, .http_status = response.status, .http_request = trace.http_request });
                return .{ .ended = .uncertain };
            },
            else => {
                const err: Error = switch (response.status) {
                    401 => error.Unauthorized,
                    429 => error.RateLimited,
                    else => error.Refused,
                };
                self.keep(.{ .step = step, .err = err, .http_status = response.status, .http_request = trace.http_request });
                if (response.status == 401) return err;
            },
        }
        return .{ .ended = .{ .refused = self.words(self.reason(response.body)) } };
    }

    /// The words of a refusal: `detail` is the text, or has it as `message`.
    fn reason(self: *Worker, body: []const u8) ?[]const u8 {
        const answer = std.json.parseFromSliceLeaky(struct { detail: std.json.Value }, self.arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
        return switch (answer.detail) {
            .string => |text| text,
            .object => |fields| if (fields.get("message")) |message| (if (message == .string) message.string else null) else null,
            else => null,
        };
    }

    fn send(self: *Worker, request: Ask, output: []u8, trace: *Trace) TransportError!Response {
        return self.transport.perform_fn(self.transport.context, .{
            .method = request.method,
            .url = request.url,
            .credential = request.credential orelse .{ .bearer = self.token },
            .body = request.body,
            .account = self.account,
            .as_page = request.as_page,
            .prefix = request.prefix,
        }, self.control, output, trace);
    }

    /// One request, down to its status.
    fn fetch(self: *Worker, step: Step, request: Ask, output: []u8) Error!Response {
        var trace: Trace = .{};
        const response = self.send(request, output, &trace) catch |err|
            return self.note(.{ .step = step, .err = err, .http_request = trace.http_request }, err);
        const refusal: ?Error = switch (response.status) {
            200 => null,
            401 => error.Unauthorized,
            403 => error.Refused,
            404 => error.NotFound,
            429 => error.RateLimited,
            else => error.Unavailable,
        };
        if (refusal) |err| return self.note(.{ .step = step, .err = err, .http_status = response.status, .http_request = trace.http_request }, err);
        // No answer may hand on what let the request in.
        if (std.mem.indexOf(u8, response.body, self.secretOf(request)) != null)
            return self.note(.{ .step = step, .err = error.InvalidResponse, .http_status = response.status, .http_request = trace.http_request }, error.InvalidResponse);
        return response;
    }

    fn secretOf(self: *const Worker, request: Ask) []const u8 {
        return switch (request.credential orelse Credential{ .bearer = self.token }) {
            .bearer, .ticket => |value| value,
            .address => request.url,
        };
    }

    pub fn fault(self: *Worker, step: Step, err: Error) Error {
        return self.note(.{ .step = step, .err = err }, err);
    }

    fn note(self: *Worker, value: Fault, err: Error) Error {
        self.keep(value);
        return err;
    }

    fn keep(self: *Worker, value: Fault) void {
        self.faults[self.fault_count] = value;
        self.fault_count += 1;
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

/// `text` in a query, percent-encoded.
pub const Escaped = struct {
    text: []const u8,

    pub fn format(self: Escaped, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.Uri.Component.percentEncode(writer, self.text, struct {
            fn plain(byte: u8) bool {
                return std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "-._~/", byte) != null;
            }
        }.plain);
    }
};

/// A picture the interface can draw, by its first bytes.
fn imageType(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, bytes, "GIF8")) return "image/gif";
    if (bytes.len >= 12 and eql(bytes[0..4], "RIFF") and eql(bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

/// The text without the character a prefix ended in; null for anything but
/// UTF-8.
fn wholeCharacters(response: Response) ?[]const u8 {
    var text = response.body;
    for (0..4) |_| {
        if (std.unicode.utf8ValidateSlice(text)) return text;
        if (response.whole or text.len == 0) break;
        text = text[0 .. text.len - 1];
    }
    return null;
}

pub fn trimmed(name: []const u8) []const u8 {
    return std.mem.trim(u8, name, " \t\r\n");
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The service as a test scripts it: one answer per address, and who asked.
pub const testing = struct {
    pub const Answer = struct { path: []const u8, status: u16 = 200, body: []const u8 = "", err: ?TransportError = null, sent: bool = false, when: []const u8 = "" };

    pub const Service = struct {
        answers: []const Answer,
        asked: [8]struct { url: [256]u8, len: usize, by: std.meta.Tag(Credential), session: bool, method: @FieldType(Request, "method") } = undefined,
        count: usize = 0,
        /// The last body sent, as far as it fits.
        sent: [512]u8 = undefined,
        sent_len: usize = 0,

        pub const token = "metask-token";
        pub const session = "web-session";
        pub const ticket = "read-ticket";

        pub fn transport(self: *Service) Transport {
            return .{ .context = self, .perform_fn = perform };
        }

        pub fn url(self: *const Service, index: usize) []const u8 {
            return self.asked[index].url[0..self.asked[index].len];
        }

        pub fn lastBody(self: *const Service) []const u8 {
            return self.sent[0..self.sent_len];
        }

        fn keep(self: *Service, body: Body) TransportError!void {
            var writer: std.Io.Writer = .fixed(&self.sent);
            switch (body) {
                .none => return,
                .json => |text| writer.writeAll(text) catch {},
                .file => |file| {
                    writer.writeAll(file.head) catch {};
                    var left = file.size;
                    while (left != 0) : (left -= 1) {
                        const byte = file.source.takeByte() catch return error.Unreadable;
                        writer.writeByte(byte) catch {};
                    }
                    writer.writeAll(file.tail) catch {};
                },
            }
            self.sent_len = writer.end;
        }

        fn perform(context: *anyopaque, request: Request, _: Control, output: []u8, trace: *Trace) TransportError!Response {
            const self: *Service = @ptrCast(@alignCast(context));
            const slot = &self.asked[self.count];
            self.count += 1;
            trace.http_request = self.count;
            slot.method = request.method;
            slot.len = request.url.len;
            @memcpy(slot.url[0..request.url.len], request.url);
            slot.by = request.credential;
            slot.session = request.credential == .bearer and std.mem.eql(u8, request.credential.bearer, session);
            switch (request.credential) {
                .bearer => |value| std.debug.assert(slot.session or std.mem.eql(u8, value, token)),
                .ticket => |value| std.debug.assert(std.mem.eql(u8, value, ticket)),
                .address => {},
            }
            self.sent_len = 0;
            const kept = self.keep(request.body);
            for (self.answers) |answer| if (std.mem.endsWith(u8, request.url, answer.path) and std.mem.indexOf(u8, self.lastBody(), answer.when) != null) {
                trace.sent = answer.err == null or answer.sent;
                if (trace.sent) try kept;
                if (answer.err) |err| return err;
                const len = @min(output.len, answer.body.len);
                if (len < answer.body.len and !request.prefix) return error.InvalidResponse;
                @memcpy(output[0..len], answer.body[0..len]);
                return .{ .status = answer.status, .body = output[0..len], .whole = len == answer.body.len };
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
    pub const ticket_body =
        \\{"success":true,"data":{"token":"read-ticket","node_base_url":"https://web.example/other","expires_in":60}}
    ;

    /// What finds `own_id` by its name.
    pub const package_body = "{\"success\":true,\"data\":{\"uuid\":\"" ++ own_id ++ "\"}}";
    pub const named_scopes_body =
        \\{"success":true,"data":{"scopes":[{"scope_id":"entity:1","name":"Research "}]}}
    ;
    pub const upload_secret = "signed-upload-address";
    pub const address_body = "{\"success\":true,\"data\":{\"upload_url\":\"https://web.example/files?sig=" ++ upload_secret ++ "\"}}";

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

test "knowledge service: a file is read with a ticket, as its own text, its converted text or a picture" {
    const read = "https://web.example/other/api/kb-read/" ++ testing.shared_id ++ "/";
    const path = "a/报告 1.pdf";
    const escaped = "a/%E6%8A%A5%E5%91%8A%201.pdf";
    const cases = [_]struct { view: []const u8, source: []const u8, body: []const u8, expected: Content }{
        .{
            .view = "{\"path\":\"a/报告 1.pdf\",\"kind\":\"pdf\",\"exists\":true,\"md_path\":\"made/x.md\"}",
            .source = "scope-file?path=made/x.md",
            .body = "# Title",
            .expected = .{ .text = .{ .body = "# Title", .markdown = true, .truncated = false } },
        },
        .{
            .view = "{\"path\":\"run.py\",\"kind\":\"text\",\"exists\":true,\"md_path\":\"made/x.md\"}",
            .source = "scope-file?path=run.py",
            // The last character is cut in two.
            .body = "a" ** (Limits.text_bytes - 1) ++ "报",
            .expected = .{ .text = .{ .body = "a" ** (Limits.text_bytes - 1), .markdown = false, .truncated = true } },
        },
        .{
            .view = "{\"path\":\"p.png\",\"kind\":\"image\",\"exists\":true}",
            .source = "scope-file?w=1200&path=p.png",
            .body = "RIFF\x04\x00\x00\x00WEBP",
            .expected = .{ .image = .{ .media_type = "image/webp", .bytes = "RIFF\x04\x00\x00\x00WEBP" } },
        },
        // Not converted yet, and a text of another encoding.
        .{ .view = "{\"path\":\"a.docx\",\"kind\":\"office\",\"exists\":true,\"md_path\":null}", .source = "", .body = "", .expected = .none },
        .{ .view = "{\"path\":\"a.txt\",\"kind\":\"text\",\"exists\":true}", .source = "scope-file?path=a.txt", .body = "\xc4\xe3\xba\xc3\xc4\xe3", .expected = .none },
    };
    for (cases) |case| {
        const view = try std.fmt.allocPrint(std.testing.allocator, "{{\"success\":true,\"data\":{s}}}", .{case.view});
        defer std.testing.allocator.free(view);
        var run: TestRun = .{ .service = .{ .answers = &.{
            .{ .path = "/me/session", .body = testing.session_body },
            .{ .path = "/read-session", .body = testing.ticket_body },
            .{ .path = "file-view?path=" ++ escaped, .body = view },
            .{ .path = case.source, .body = case.body },
        } } };
        defer run.arena.deinit();
        const content = run.perform(.{ .file = .{ .space = parseId(testing.shared_id).?, .path = path } }).file;
        try std.testing.expectEqualDeep(case.expected, content);
        try std.testing.expectEqualStrings(read ++ "file-view?path=" ++ escaped, run.service.url(2));
        try std.testing.expect(run.service.asked[1].session and run.service.asked[2].by == .ticket);
    }
}

/// Sees a credential in memory that is given back, as an arena gives it back.
/// What `Allocator.free` takes is filled over before it gets here in Debug, so
/// a missing `secureZero` right before one goes unseen.
const WatchedAllocator = struct {
    inner: Allocator,
    left: bool = false,

    fn allocator(self: *WatchedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn look(self: *WatchedAllocator, memory: []const u8) void {
        inline for (.{ testing.Service.session, testing.Service.ticket }) |secret|
            if (std.mem.indexOf(u8, memory, secret) != null) {
                self.left = true;
            };
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *WatchedAllocator = @ptrCast(@alignCast(context));
        return self.inner.rawAlloc(len, alignment, address);
    }
    // Every growth is a new place, so that every old one is looked at.
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *WatchedAllocator = @ptrCast(@alignCast(context));
        self.look(memory);
        self.inner.rawFree(memory, alignment, address);
    }
};

test "knowledge service: neither the session nor a ticket is left in memory, an answer that was refused included" {
    const refused = "{\"success\":false,\"data\":{\"token\":\"web-session\",\"user_uuid\":\"u1\"}}";
    const incomplete = "{\"success\":true,\"data\":{\"token\":\"read-ticket\",\"node_base_url\":7}}";
    for ([_]struct { []const u8, []const u8 }{
        .{ testing.session_body, testing.ticket_body },
        .{ refused, testing.ticket_body },
        .{ testing.session_body, incomplete },
    }) |bodies| {
        var watched: WatchedAllocator = .{ .inner = std.testing.allocator };
        var run: TestRun = .{ .arena = .init(watched.allocator()), .service = .{ .answers = &.{
            .{ .path = "/me/session", .body = bodies[0] },
            .{ .path = "/read-session", .body = bodies[1] },
        } } };
        run.worker = testing.worker(&run.service, run.arena.allocator(), &run.cancellation);
        run.worker.allocator = watched.allocator();
        try std.testing.expect(run.worker.perform(.{ .file = .{ .space = parseId(testing.own_id).?, .path = "a" } }) == .failed);
        run.arena.deinit();
        try std.testing.expect(!watched.left);
    }
}

test "knowledge service: an answer that repeats the credential it was asked with is refused" {
    var run: TestRun = .{ .service = .{ .answers = &.{.{ .path = "/me/knowledge-bases", .body =
        \\{"success":true,"data":{"knowledge_bases":[{"kb":"
    ++ testing.own_id ++
        \\","name":"metask-token","source":"own"}]}}
    }} } };
    defer run.arena.deinit();
    try std.testing.expectEqual(error.InvalidResponse, run.perform(.{ .spaces = .{ .fresh = false } }).failed);
}
