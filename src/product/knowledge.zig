//! Knowledge spaces: what the signed-in account keeps in the company's
//! knowledge service, as MetaWork shows it. The service has the spaces and
//! their files; this aggregate decides what may be asked of it and keeps, for
//! one account at a time, only the list the user is looking at, which is also
//! what a Run may search.
//!
//! Nothing is asked before the user has started using knowledge spaces with
//! the account: the first request makes an account there.

const std = @import("std");
const log = @import("metawork_log_contract");
pub const service = @import("knowledge/service.zig");
pub const search = @import("knowledge/search.zig");

const Allocator = std.mem.Allocator;

pub const Request = union(enum) {
    spaces: struct { fresh: bool },
    /// The figures of the spaces last listed.
    measures,
    files: service.Id,
    /// What can be read of one file.
    file: service.FileRef,
    /// For a Run, of a space it was given.
    search: search.Query,

    /// The same request with nothing borrowed.
    pub fn clone(self: Request, arena: Allocator) Allocator.Error!Request {
        return switch (self) {
            .file => |ref| .{ .file = .{ .space = ref.space, .path = try arena.dupe(u8, ref.path) } },
            .search => |query| .{ .search = try query.clone(arena) },
            .spaces, .measures, .files => self,
        };
    }
};

/// Who asks: what Account and the settings say at that moment.
pub const Caller = union(enum) {
    signed_out,
    /// Signed in, but this account has not started.
    not_started,
    account: []const u8,
};

/// Why an answer holds nothing.
pub const Refusal = enum {
    signed_out,
    not_started,
    /// The service could not be reached, or did not answer usefully.
    unavailable,
    /// A newer request or another account took its place.
    superseded,
};

pub const Admission = union(enum) {
    refused: Refusal,
    work: service.Work,
};

/// An answer stays below what one Bridge result holds, with its envelope.
pub const max_answer_bytes = 960 * 1024;

pub fn writeRefusal(writer: *std.Io.Writer, request_id: u64, refusal: Refusal) std.Io.Writer.Error!void {
    try writer.print("{{\"requestId\":\"{d}\",\"state\":\"{t}\"}}", .{ request_id, refusal });
}

/// Application receives only this, never the aggregate. Main thread only.
pub const Management = struct {
    context: *anyopaque,
    admit_fn: *const fn (*anyopaque, Caller, Request) Admission,
    answer_fn: *const fn (*anyopaque, *std.Io.Writer, u64, []const u8, service.Result, []const service.Fault) Allocator.Error!void,
    follow_fn: *const fn (*anyopaque, ?[]const u8) void,
    wants_list_fn: *const fn (*anyopaque, []const u8, i64) bool,

    /// Whether `request` may be sent now, and as what.
    pub fn admit(self: Management, caller: Caller, request: Request) Admission {
        return self.admit_fn(self.context, caller, request);
    }

    /// Takes in what a worker found for `account` and writes the answer. The
    /// writer grows; running out of memory is the only failure.
    pub fn answer(self: Management, writer: *std.Io.Writer, request_id: u64, account: []const u8, result: service.Result, faults: []const service.Fault) Allocator.Error!void {
        return self.answer_fn(self.context, writer, request_id, account, result, faults);
    }

    /// The account signed in now. What another one had is forgotten.
    pub fn follow(self: Management, account: ?[]const u8) void {
        self.follow_fn(self.context, account);
    }

    /// Whether the list of `account` is to be read now for the next Runs. True
    /// counts as having asked. Milliseconds of any one clock.
    pub fn wantsList(self: Management, account: []const u8, now_ms: i64) bool {
        return self.wants_list_fn(self.context, account, now_ms);
    }
};

/// The one known-credential match of the Host, which Control lends.
pub const CredentialCheck = struct {
    context: *anyopaque,
    contains_fn: *const fn (*anyopaque, []const u8) bool,

    pub fn contains(self: CredentialCheck, text: []const u8) bool {
        return self.contains_fn(self.context, text);
    }
};

pub const Runtime = struct {
    allocator: Allocator,
    log_sink: ?log.Sink,
    credentials: ?CredentialCheck = null,
    listed: ?Listed = null,
    /// Whose list was last asked for in the background, and when.
    asked: ?struct { account: u64, at_ms: i64 } = null,
    /// A Run began since then.
    used: bool = false,

    /// The last list of one account, for what names a space differently.
    const Listed = struct {
        arena: std.heap.ArenaAllocator,
        account: []const u8,
        spaces: []const Entry,
    };
    const Entry = struct { id: service.Id, name: []const u8, shared: bool, subject: []const u8, owner: []const u8, searchable: bool };
    /// A Run that begins finds a list no older than this, or the last one
    /// there is.
    const list_age_ms = 5 * std.time.ms_per_min;

    pub fn init(allocator: Allocator, log_sink: ?log.Sink) Runtime {
        return .{ .allocator = allocator, .log_sink = log_sink };
    }

    pub fn deinit(self: *Runtime) void {
        self.forget();
        self.* = undefined;
    }

    /// `credentials` decides what of a file's text the interface may show.
    pub fn management(self: *Runtime, credentials: CredentialCheck) Management {
        self.credentials = credentials;
        return .{ .context = self, .admit_fn = admit, .answer_fn = answer, .follow_fn = follow, .wants_list_fn = wantsList };
    }

    fn owner(context: *anyopaque) *Runtime {
        return @ptrCast(@alignCast(context));
    }

    fn forget(self: *Runtime) void {
        if (self.listed) |*listed| listed.arena.deinit();
        self.listed = null;
    }

    fn follow(context: *anyopaque, account: ?[]const u8) void {
        const self = owner(context);
        if (account == null) self.asked = null;
        const listed = self.listed orelse return;
        if (account) |current| if (std.mem.eql(u8, listed.account, current)) return;
        self.forget();
    }

    fn wantsList(context: *anyopaque, account: []const u8, now_ms: i64) bool {
        const self = owner(context);
        const whose = std.hash.Wyhash.hash(0, account);
        if (self.asked) |asked| if (asked.account == whose and !(self.used and now_ms - asked.at_ms >= list_age_ms)) return false;
        self.asked = .{ .account = whose, .at_ms = now_ms };
        self.used = false;
        return true;
    }

    pub const ForRun = struct { account: []const u8, spaces: []const search.Space };

    /// Whose spaces a Run that begins now may search, and which, in `arena`;
    /// null for none. It reads what is there and waits for nothing.
    pub fn forRun(self: *Runtime, arena: Allocator) Allocator.Error!?ForRun {
        self.used = true;
        const listed = if (self.listed) |*listed| listed else return null;
        var spaces: std.ArrayList(search.Space) = .empty;
        for (listed.spaces) |space| if (space.searchable) try spaces.append(arena, .{
            .id = space.id,
            .name = try arena.dupe(u8, space.name),
            .subject = try arena.dupe(u8, space.subject),
            .shared_by = if (space.shared) try arena.dupe(u8, space.owner) else "",
        });
        if (spaces.items.len == 0) return null;
        return .{ .account = try arena.dupe(u8, listed.account), .spaces = spaces.items };
    }

    fn admit(context: *anyopaque, caller: Caller, request: Request) Admission {
        const self = owner(context);
        const account = switch (caller) {
            .signed_out => return .{ .refused = .signed_out },
            .not_started => return .{ .refused = .not_started },
            .account => |account| account,
        };
        switch (request) {
            .spaces => |read| return .{ .work = .{ .spaces = .{ .fresh = read.fresh } } },
            .files => |id| return .{ .work = .{ .files = id } },
            .file => |ref| return .{ .work = .{ .file = ref } },
            .search => |query| return .{ .work = .{ .search = query } },
            .measures => {
                follow(context, account);
                const listed = self.listed orelse return .{ .refused = .superseded };
                var wanted: service.Wanted = .{ .own = false, .shared = false };
                for (listed.spaces) |space| if (space.shared) {
                    wanted.shared = true;
                } else {
                    wanted.own = true;
                };
                return .{ .work = .{ .measures = wanted } };
            },
        }
    }

    fn answer(context: *anyopaque, writer: *std.Io.Writer, request_id: u64, account: []const u8, result: service.Result, faults: []const service.Fault) Allocator.Error!void {
        const self = owner(context);
        for (faults) |value| self.record(value, result == .failed);
        // The writer only fails for want of memory.
        switch (result) {
            .failed => writeRefusal(writer, request_id, .unavailable) catch return error.OutOfMemory,
            .spaces => |spaces| {
                const shown = try self.adopt(account, spaces);
                writeSpaces(writer, request_id, shown) catch return error.OutOfMemory;
            },
            .measures => |measures| self.writeMeasures(writer, request_id, account, measures) catch return error.OutOfMemory,
            .files => |files| {
                for (files) |*file| if (self.credentials.?.contains(file.summary)) {
                    file.summary = "";
                };
                writeFiles(writer, request_id, files) catch return error.OutOfMemory;
            },
            .file => |content| {
                const hidden = content == .text and self.credentials.?.contains(content.text.body);
                writeContent(writer, request_id, if (hidden) .none else content) catch return error.OutOfMemory;
            },
            .found => |found| {
                var scratch: std.heap.ArenaAllocator = .init(self.allocator);
                defer scratch.deinit();
                search.write(writer, scratch.allocator(), found, self.credentials.?) catch return error.OutOfMemory;
            },
        }
    }

    /// The spaces to show, which it remembers. The service keeps a space of
    /// its own making in every account; while it is empty nobody misses it.
    fn adopt(self: *Runtime, account: []const u8, spaces: []service.Space) Allocator.Error![]const service.Space {
        var count: usize = 0;
        for (spaces) |space| {
            if (space.automatic and space.files == 0) continue;
            spaces[count] = space;
            count += 1;
        }
        const shown = spaces[0..count];
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        errdefer arena.deinit();
        const entries = try arena.allocator().alloc(Entry, shown.len);
        for (shown, entries) |space, *entry| entry.* = .{
            .id = space.id,
            .name = try arena.allocator().dupe(u8, space.name),
            .shared = space.shared,
            .subject = try arena.allocator().dupe(u8, if (space.subject.len != 0) space.subject else space.description),
            .owner = try arena.allocator().dupe(u8, space.owner),
            .searchable = space.searchable,
        };
        const of = try arena.allocator().dupe(u8, account);
        self.forget();
        self.listed = .{ .arena = arena, .account = of, .spaces = entries };
        return shown;
    }

    /// The one listed space a figure is about. A name that fits two spaces
    /// says nothing about either.
    fn measured(listed: *const Listed, measure: service.Measure) ?service.Id {
        var found: ?service.Id = null;
        for (listed.spaces) |space| {
            const same = switch (measure.of) {
                .shared => |id| space.shared and std.mem.eql(u8, &space.id, &id),
                .own => |name| !space.shared and std.mem.eql(u8, trimmed(space.name), trimmed(name)),
            };
            if (!same) continue;
            if (found != null) return null;
            found = space.id;
        }
        return found;
    }

    fn writeMeasures(self: *Runtime, writer: *std.Io.Writer, request_id: u64, account: []const u8, measures: []const service.Measure) std.Io.Writer.Error!void {
        follow(self, account);
        const listed = if (self.listed) |*listed| listed else return writeRefusal(writer, request_id, .superseded);
        var json = try begin(writer, request_id, "measures");
        for (measures) |measure| try json.write(.{
            .id = measured(listed, measure) orelse continue,
            .pages = measure.pages,
            .bytes = measure.bytes,
        });
        try json.endArray();
        try json.endObject();
    }

    fn record(self: *const Runtime, fault: service.Fault, failed: bool) void {
        // Stopped with the request it belonged to.
        if (fault.err == error.Cancelled) return;
        const sink = self.log_sink orelse return;
        sink.record(if (failed) .@"error" else .warn, .@"knowledge.request_failed", .{
            .step = fault.step,
            .@"error" = fault.err,
            .http_status = fault.http_status,
            .http_request = fault.http_request,
            .origin = @as(log.Origin, if (fault.step == .start) .internal else switch (fault.err) {
                error.OutOfMemory => .internal,
                error.Network, error.Timeout => .unknown,
                else => .external_service,
            }),
        });
    }
};

fn trimmed(name: []const u8) []const u8 {
    return std.mem.trim(u8, name, " \t\r\n");
}

/// `{"requestId":…,"state":"ready",<field>:` of an answer.
fn open(writer: *std.Io.Writer, request_id: u64, field: []const u8) std.Io.Writer.Error!std.json.Stringify {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("requestId");
    try json.print("\"{d}\"", .{request_id});
    try json.objectField("state");
    try json.write("ready");
    try json.objectField(field);
    return json;
}

fn begin(writer: *std.Io.Writer, request_id: u64, field: []const u8) std.Io.Writer.Error!std.json.Stringify {
    var json = try open(writer, request_id, field);
    try json.beginArray();
    return json;
}

fn writeSpaces(writer: *std.Io.Writer, request_id: u64, spaces: []const service.Space) std.Io.Writer.Error!void {
    var json = try begin(writer, request_id, "spaces");
    for (spaces) |space| try json.write(.{
        .id = space.id,
        .name = space.name,
        .description = space.description,
        .owner = space.owner,
        .shared = space.shared,
        .files = space.files,
        .state = space.state,
    });
    try json.endArray();
    try json.endObject();
}

/// As many files as one answer holds, and how many more there are.
fn writeFiles(writer: *std.Io.Writer, request_id: u64, files: []const service.File) std.Io.Writer.Error!void {
    var json = try begin(writer, request_id, "files");
    var written: usize = 0;
    var bytes: usize = 0;
    for (files) |file| {
        var size: std.Io.Writer.Discarding = .init(&.{});
        try std.json.Stringify.value(file, .{}, &size.writer);
        bytes += @intCast(size.fullCount() + 1);
        if (bytes > max_answer_bytes) break;
        try json.write(file);
        written += 1;
    }
    try json.endArray();
    try json.objectField("omitted");
    try json.write(files.len - written);
    try json.endObject();
}

fn writeContent(writer: *std.Io.Writer, request_id: u64, content: service.Content) std.Io.Writer.Error!void {
    var json = try open(writer, request_id, "content");
    switch (content) {
        .none => try json.write(null),
        .text => |text| try json.write(.{ .kind = "text", .text = text.body, .markdown = text.markdown, .truncated = text.truncated }),
        .image => |image| {
            try json.beginObject();
            try json.objectField("kind");
            try json.write("image");
            try json.objectField("mediaType");
            try json.write(image.media_type);
            try json.objectField("dataBase64");
            try json.beginWriteRaw();
            try writer.writeByte('"');
            try std.base64.standard.Encoder.encodeWriter(writer, image.bytes);
            try writer.writeByte('"');
            json.endWriteRaw();
            try json.endObject();
        },
    }
    try json.endObject();
}

pub const testing = struct {
    /// A check that knows one key.
    pub const credentials: CredentialCheck = .{ .context = undefined, .contains_fn = contains };
    pub const key = "sk-known-key";

    fn contains(_: *anyopaque, text: []const u8) bool {
        return std.mem.indexOf(u8, text, key) != null;
    }
};

const Harness = struct {
    runtime: Runtime = .init(std.testing.allocator, null),
    records: log.testing.Records = .{},
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    cancellation: std.Io.Event = .unset,

    fn deinit(self: *Harness) void {
        self.runtime.deinit();
        self.arena.deinit();
    }

    /// One request, from what is admitted to the answer's bytes.
    fn ask(self: *Harness, script: *service.testing.Service, request_id: u64, request: Request) ![]const u8 {
        self.runtime.log_sink = self.records.sink();
        var output: std.Io.Writer.Allocating = .init(self.arena.allocator());
        const port = self.runtime.management(testing.credentials);
        switch (port.admit(.{ .account = "7" }, request)) {
            .refused => |refusal| try writeRefusal(&output.writer, request_id, refusal),
            .work => |work| {
                var worker = service.testing.worker(script, self.arena.allocator(), &self.cancellation);
                const result = worker.perform(work);
                try port.answer(&output.writer, request_id, "7", result, worker.faults[0..worker.fault_count]);
            },
        }
        return output.written();
    }
};

const whole_service: []const service.testing.Answer = &.{
    .{ .path = "/me/session", .body = service.testing.session_body },
    .{ .path = "/api/scopes", .body = service.testing.scopes_body },
    .{ .path = "/kb-access/knowledge-bases", .body = service.testing.shared_body },
    .{ .path = "/me/knowledge-bases", .body = service.testing.spaces_body },
    .{ .path = service.testing.own_id, .body = service.testing.files_body },
    .{ .path = "/read-session", .body = service.testing.ticket_body },
    .{ .path = "file-view?path=a/one.pdf", .body =
    \\{"success":true,"data":{"path":"a/one.pdf","kind":"pdf","exists":true,"md_path":"made.md"}}
    },
    .{ .path = "scope-file?path=made.md", .body = "# One\n\"quoted\"" },
    .{ .path = "file-view?path=p.png", .body =
    \\{"success":true,"data":{"path":"p.png","kind":"image","exists":true}}
    },
    .{ .path = "scope-file?w=1200&path=p.png", .body = "GIF89a" },
};

test "knowledge: the answers the Renderer decodes, from the service's own" {
    var harness: Harness = .{};
    defer harness.deinit();
    var script: service.testing.Service = .{ .answers = whole_service };
    // scripts/knowledge-host.test.mjs shows the page from this file.
    var lines = std.mem.tokenizeAny(u8, @embedFile("knowledge/answers.fixture"), "\r\n");
    try std.testing.expectEqualStrings(lines.next().?, try harness.ask(&script, 1, .{ .spaces = .{ .fresh = false } }));
    try std.testing.expectEqualStrings(lines.next().?, try harness.ask(&script, 2, .measures));
    try std.testing.expectEqualStrings(lines.next().?, try harness.ask(&script, 3, .{ .files = service.parseId(service.testing.own_id).? }));
    const space = service.parseId(service.testing.own_id).?;
    script.count = 0;
    try std.testing.expectEqualStrings(lines.next().?, try harness.ask(&script, 4, .{ .file = .{ .space = space, .path = "a/one.pdf" } }));
    script.count = 0;
    try std.testing.expectEqualStrings(lines.next().?, try harness.ask(&script, 5, .{ .file = .{ .space = space, .path = "p.png" } }));
    var refusal: std.Io.Writer.Allocating = .init(harness.arena.allocator());
    try writeRefusal(&refusal.writer, 6, .signed_out);
    try std.testing.expectEqualStrings(lines.next().?, refusal.written());
    try std.testing.expectEqual(null, lines.next());
    try std.testing.expectEqual(0, harness.records.count);
}

test "knowledge: nothing is asked before the account is there and has started, and its list ends with it" {
    var harness: Harness = .{};
    defer harness.deinit();
    const port = harness.runtime.management(testing.credentials);
    try std.testing.expectEqual(Refusal.signed_out, port.admit(.signed_out, .{ .spaces = .{ .fresh = true } }).refused);
    try std.testing.expectEqual(Refusal.not_started, port.admit(.not_started, .{ .spaces = .{ .fresh = true } }).refused);
    var script: service.testing.Service = .{ .answers = whole_service };
    _ = try harness.ask(&script, 1, .{ .spaces = .{ .fresh = false } });
    port.follow("7");
    try std.testing.expect(port.admit(.{ .account = "7" }, .measures) == .work);
    port.follow("8");
    try std.testing.expectEqual(Refusal.superseded, port.admit(.{ .account = "8" }, .measures).refused);
}

test "knowledge: the list for Runs is read once for an account, then only when a Run used one five minutes old" {
    var harness: Harness = .{};
    defer harness.deinit();
    const port = harness.runtime.management(testing.credentials);
    const arena = harness.arena.allocator();
    try std.testing.expect(port.wantsList("7", 0) and !port.wantsList("7", 10 * Runtime.list_age_ms));
    try std.testing.expectEqual(null, try harness.runtime.forRun(arena));
    try std.testing.expect(!port.wantsList("7", Runtime.list_age_ms - 1) and port.wantsList("7", Runtime.list_age_ms));
    try std.testing.expect(!port.wantsList("7", 9 * Runtime.list_age_ms));
    // Another account at once, and the same one after signing out.
    try std.testing.expect(port.wantsList("8", 0));
    port.follow(null);
    try std.testing.expect(port.wantsList("8", 0));
    // Only what may be searched now: neither a closed space nor an empty one.
    var script: service.testing.Service = .{ .answers = whole_service };
    _ = try harness.ask(&script, 1, .{ .spaces = .{ .fresh = false } });
    const run = (try harness.runtime.forRun(arena)).?;
    try std.testing.expectEqual(1, run.spaces.len);
    try std.testing.expectEqualStrings("Papers", run.spaces[0].subject);
}

test "knowledge: figures that cannot be read leave the list alone, and the log says which half failed" {
    var harness: Harness = .{};
    defer harness.deinit();
    var script: service.testing.Service = .{ .answers = &.{
        .{ .path = "/me/session", .body = service.testing.session_body },
        .{ .path = "/api/scopes", .status = 502 },
        .{ .path = "/kb-access/knowledge-bases", .body = service.testing.shared_body },
        .{ .path = "/me/knowledge-bases", .body = service.testing.spaces_body },
    } };
    _ = try harness.ask(&script, 1, .{ .spaces = .{ .fresh = false } });
    const partial = try harness.ask(&script, 2, .measures);
    try std.testing.expect(std.mem.indexOf(u8, partial, service.testing.shared_id) != null);
    try std.testing.expect(std.mem.indexOf(u8, partial, service.testing.own_id) == null);
    try harness.records.expect(0, .@"knowledge.request_failed", .warn, .{ .step = "own_measures", .@"error" = "Unavailable", .http_status = 502, .http_request = 3, .origin = "external_service" });
    script.answers = &.{.{ .path = "/me/knowledge-bases", .err = error.Timeout }};
    try std.testing.expectEqualStrings("{\"requestId\":\"3\",\"state\":\"unavailable\"}", try harness.ask(&script, 3, .{ .spaces = .{ .fresh = false } }));
    try harness.records.expect(1, .@"knowledge.request_failed", .@"error", .{ .step = "spaces", .@"error" = "Timeout", .http_request = 5, .origin = "unknown" });
    // The list it already had still names the spaces.
    try std.testing.expect(harness.runtime.management(testing.credentials).admit(.{ .account = "7" }, .measures) == .work);
}

test "knowledge: text with a key the Host knows is not shown" {
    var harness: Harness = .{};
    defer harness.deinit();
    var script: service.testing.Service = .{ .answers = &.{
        .{ .path = service.testing.own_id, .body = "{\"success\":true,\"data\":{\"files\":[{\"name\":\"a.md\",\"state\":\"done\",\"summary\":\"use " ++ testing.key ++ "\"}]}}" },
        .{ .path = "/me/session", .body = service.testing.session_body },
        .{ .path = "/read-session", .body = service.testing.ticket_body },
        .{ .path = "file-view?path=a.md", .body = "{\"success\":true,\"data\":{\"path\":\"a.md\",\"kind\":\"markdown\",\"exists\":true}}" },
        .{ .path = "scope-file?path=a.md", .body = "key: " ++ testing.key },
    } };
    const space = service.parseId(service.testing.own_id).?;
    const listed = try harness.ask(&script, 1, .{ .files = space });
    try std.testing.expect(std.mem.indexOf(u8, listed, "\"a.md\"") != null and std.mem.indexOf(u8, listed, testing.key) == null);
    try std.testing.expectEqualStrings("{\"requestId\":\"2\",\"state\":\"ready\",\"content\":null}", try harness.ask(&script, 2, .{ .file = .{ .space = space, .path = "a.md" } }));
}

test "knowledge: a space with more files than one answer holds says how many are left out" {
    const files = try std.testing.allocator.alloc(service.File, 9000);
    defer std.testing.allocator.free(files);
    @memset(files, .{ .name = "folder/a document with a long enough name.pdf", .size = 1024, .state = .ready, .summary = "One line about what the document says." });
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeFiles(&output.writer, 1, files);
    try std.testing.expect(output.written().len <= max_answer_bytes + 128);
    const parsed = try std.json.parseFromSlice(struct { files: []const std.json.Value, omitted: usize }, std.testing.allocator, output.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(files.len, parsed.value.files.len + parsed.value.omitted);
    try std.testing.expect(parsed.value.omitted > 0);
}

test {
    std.testing.refAllDecls(service);
    std.testing.refAllDecls(search);
}
