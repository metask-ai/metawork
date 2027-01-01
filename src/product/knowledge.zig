//! Knowledge spaces: what the signed-in account keeps in the company's
//! knowledge service, as MetaWork shows and changes it. The service has the
//! spaces and their files; this aggregate decides what may be asked of it and
//! keeps, for one account at a time, only the list the user is looking at,
//! which is also what a Run may search, and the deletion they were asked to
//! confirm.
//!
//! Nothing is asked before the user has started using knowledge spaces with
//! the account: the first request makes an account there.

const std = @import("std");
const log = @import("metawork_log_contract");
pub const service = @import("knowledge/service.zig");
pub const search = @import("knowledge/search.zig");
pub const upload = @import("knowledge/upload.zig");
pub const changes = service.changes;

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
    create: changes.Draft,
    edit: struct { space: service.Id, draft: changes.Draft },
    /// Deletes one of the user's own spaces, or takes a shared one off their
    /// list. An own space goes only with the number of the confirmation they
    /// were shown; without it, the answer is what they are to confirm.
    remove: struct { space: service.Id, confirmation: ?u64 },
    remove_material: struct { space: service.Id, path: []const u8, folder: bool },

    /// Whether a newer request of its kind takes its place.
    pub fn reads(self: Request) bool {
        return switch (self) {
            .spaces, .measures, .files, .file => true,
            // Each is a Run's own.
            .search, .create, .edit, .remove, .remove_material => false,
        };
    }

    /// The same request with nothing borrowed.
    pub fn clone(self: Request, arena: Allocator) Allocator.Error!Request {
        return switch (self) {
            .file => |ref| .{ .file = .{ .space = ref.space, .path = try arena.dupe(u8, ref.path) } },
            .search => |query| .{ .search = try query.clone(arena) },
            .create => |draft| .{ .create = try cloneDraft(draft, arena) },
            .edit => |edit| .{ .edit = .{ .space = edit.space, .draft = try cloneDraft(edit.draft, arena) } },
            .remove_material => |material| .{ .remove_material = .{ .space = material.space, .path = try arena.dupe(u8, material.path), .folder = material.folder } },
            .spaces, .measures, .files, .remove => self,
        };
    }

    fn cloneDraft(draft: changes.Draft, arena: Allocator) Allocator.Error!changes.Draft {
        return .{ .name = try arena.dupe(u8, draft.name), .description = try arena.dupe(u8, draft.description) };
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
    /// A newer request or another account took its place, or what it was
    /// about is no longer what the user was shown.
    superseded,
    /// More materials than one batch takes.
    too_many,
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
    own_fn: *const fn (*anyopaque, account: []const u8, service.Id) ?changes.Own,
    write_upload_fn: *const fn (*anyopaque, *std.Io.Writer, u64, ?upload.View) std.Io.Writer.Error!void,
    record_upload_fn: *const fn (*anyopaque, []const upload.Item) void,

    /// Whether `request` may be sent now, and as what.
    pub fn admit(self: Management, caller: Caller, request: Request) Admission {
        return self.admit_fn(self.context, caller, request);
    }

    /// Takes in what a worker found for `account` and writes the answer. The
    /// writer grows; running out of memory is the only failure.
    pub fn answer(self: Management, writer: *std.Io.Writer, request_id: u64, account: []const u8, result: service.Result, faults: []const service.Fault) Allocator.Error!void {
        return self.answer_fn(self.context, writer, request_id, account, result, faults);
    }

    /// The space of `account` that materials may go into: one it was shown, and
    /// its own. The name lasts until the next list.
    pub fn own(self: Management, account: []const u8, space: service.Id) ?changes.Own {
        return self.own_fn(self.context, account, space);
    }

    pub fn writeUpload(writer: *std.Io.Writer, request_id: u64, self: Management, view: ?upload.View) std.Io.Writer.Error!void {
        return self.write_upload_fn(self.context, writer, request_id, view);
    }

    /// A batch has ended.
    pub fn recordUpload(self: Management, items: []const upload.Item) void {
        self.record_upload_fn(self.context, items);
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
    confirmation: ?Confirmation = null,
    /// Of the last confirmation; none is given twice.
    last_number: u64 = 0,

    /// What the user was shown would be deleted, and the service's word for
    /// having been told to. Another space's, or an older one's, is nobody's.
    const Confirmation = struct { number: u64, space: service.Id, proof: []u8, used: bool = false };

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
        return .{ .context = self, .admit_fn = admit, .answer_fn = answer, .follow_fn = follow, .wants_list_fn = wantsList, .own_fn = own, .write_upload_fn = writeUpload, .record_upload_fn = recordUpload };
    }

    fn owner(context: *anyopaque) *Runtime {
        return @ptrCast(@alignCast(context));
    }

    fn forget(self: *Runtime) void {
        if (self.listed) |*listed| listed.arena.deinit();
        self.listed = null;
        self.dropConfirmation();
    }

    fn dropConfirmation(self: *Runtime) void {
        if (self.confirmation) |confirmation| self.allocator.free(confirmation.proof);
        self.confirmation = null;
    }

    /// The listed space of `account`, for a change to it.
    fn entry(self: *Runtime, account: []const u8, id: service.Id) ?Entry {
        follow(self, account);
        const listed = self.listed orelse return null;
        for (listed.spaces) |space| if (std.mem.eql(u8, &space.id, &id)) return space;
        return null;
    }

    fn own(context: *anyopaque, account: []const u8, id: service.Id) ?changes.Own {
        const space = owner(context).entry(account, id) orelse return null;
        return if (space.shared) null else .{ .id = space.id, .name = space.name };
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

    pub const ForRun = struct { account: []const u8, spaces: []search.Space };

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
        // Someone else's space, and one that is no longer listed, is not the
        // user's to change.
        const stale: Admission = .{ .refused = .superseded };
        switch (request) {
            .create => |draft| return .{ .work = .{ .create = draft } },
            .edit => |edit| return .{ .work = .{ .edit = .{ .space = own(self, account, edit.space) orelse return stale, .draft = edit.draft } } },
            .remove_material => |material| return .{ .work = .{ .remove_material = .{
                .space = own(self, account, material.space) orelse return stale,
                .path = material.path,
                .folder = material.folder,
            } } },
            .remove => |remove| {
                const space = self.entry(account, remove.space) orelse return stale;
                if (space.shared) return .{ .work = .{ .leave = space.id } };
                const wanted = remove.confirmation orelse return .{ .work = .{ .remove = .{ .space = space.id, .proof = null } } };
                const confirmed = if (self.confirmation) |*value| value else return stale;
                if (confirmed.used or confirmed.number != wanted or !std.mem.eql(u8, &confirmed.space, &space.id)) return stale;
                confirmed.used = true;
                return .{ .work = .{ .remove = .{ .space = space.id, .proof = confirmed.proof } } };
            },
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
            .change => |change| writeChange(writer, request_id, change, self.credentials.?) catch return error.OutOfMemory,
            .removal => |removal| {
                const proof = try self.allocator.dupe(u8, removal.proof);
                self.dropConfirmation();
                self.last_number += 1;
                self.confirmation = .{ .number = self.last_number, .space = removal.space, .proof = proof };
                writeRemoval(writer, request_id, self.confirmation.?.number, removal) catch return error.OutOfMemory;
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
        for (shown, entries) |space, *listed| listed.* = .{
            .id = space.id,
            .name = try arena.allocator().dupe(u8, space.name),
            .shared = space.shared,
            .subject = try arena.allocator().dupe(u8, if (space.subject.len != 0) space.subject else space.description),
            .owner = try arena.allocator().dupe(u8, space.owner),
            .searchable = space.searchable,
        };
        const of = try arena.allocator().dupe(u8, account);
        follow(self, account);
        if (self.listed) |*listed| listed.arena.deinit();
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

    fn writeUpload(context: *anyopaque, writer: *std.Io.Writer, request_id: u64, latest: ?upload.View) std.Io.Writer.Error!void {
        var json = try open(writer, request_id, "upload");
        if (latest) |view| {
            try json.beginObject();
            try json.objectField("id");
            try json.print("\"{d}\"", .{view.id});
            try json.objectField("spaceId");
            try json.write(view.space);
            try json.objectField("running");
            try json.write(view.running);
            try json.objectField("items");
            try json.beginArray();
            for (view.items) |item| try json.write(.{
                .name = item.name,
                .status = item.result.status,
                .reason = item.result.reason,
                .message = shownWords(item.result.message, owner(context).credentials.?),
            });
            try json.endArray();
            try json.endObject();
        } else try json.write(null);
        try json.endObject();
    }

    fn recordUpload(context: *anyopaque, items: []const upload.Item) void {
        const self = owner(context);
        var counts: std.enums.EnumFieldStruct(upload.Status, usize, 0) = .{};
        for (items) |item| {
            if (item.fault) |fault| self.record(fault, false);
            switch (item.result.status) {
                inline else => |status| @field(counts, @tagName(status)) += 1,
            }
        }
        const sink = self.log_sink orelse return;
        sink.record(if (counts.failed == 0) .info else .warn, .@"knowledge.upload_finished", .{
            .added = counts.added,
            .skipped = counts.skipped,
            .failed = counts.failed,
            .stopped = counts.stopped,
        });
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

const trimmed = service.trimmed;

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

/// What the service said, unless it repeats a key the Host knows.
fn shownWords(words: []const u8, credentials: CredentialCheck) ?[]const u8 {
    return if (words.len == 0 or credentials.contains(words)) null else words;
}

fn writeChange(writer: *std.Io.Writer, request_id: u64, change: changes.Change, credentials: CredentialCheck) std.Io.Writer.Error!void {
    var json = try open(writer, request_id, "change");
    try json.write(.{ .outcome = std.meta.activeTag(change), .message = if (change == .refused) shownWords(change.refused, credentials) else null });
    try json.endObject();
}

fn writeRemoval(writer: *std.Io.Writer, request_id: u64, number: u64, removal: changes.Removal) std.Io.Writer.Error!void {
    var json = try open(writer, request_id, "removal");
    try json.beginObject();
    try json.objectField("confirmation");
    try json.print("\"{d}\"", .{number});
    try json.objectField("files");
    try json.write(removal.files);
    try json.objectField("subscribers");
    try json.write(removal.subscribers);
    try json.endObject();
    try json.endObject();
}

/// Files the user picked, numbered from `first` on.
pub fn writePicked(writer: *std.Io.Writer, request_id: u64, first: u64, files: anytype) std.Io.Writer.Error!void {
    var json = try begin(writer, request_id, "picked");
    for (files, first..) |file, number| {
        try json.beginObject();
        try json.objectField("id");
        try json.print("\"{d}\"", .{number});
        try json.objectField("name");
        try json.write(file.name);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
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
        .searchable = space.searchable,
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
    /// It knows this one too, which JSON spells otherwise.
    pub const quoted_json = "pass\\\"word";

    fn contains(_: *anyopaque, text: []const u8) bool {
        return std.mem.indexOf(u8, text, key) != null or std.mem.indexOf(u8, text, "pass\"word") != null;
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
    .{ .path = "/me/subscriptions/" ++ service.testing.shared_id, .status = 409, .body = "{\"detail\":\"Name taken\"}" },
    .{ .path = "/me/knowledge-bases/" ++ service.testing.own_id, .body = "{\"success\":true,\"data\":{\"confirmed\":false,\"file_count\":3,\"subscribers\":2,\"confirm_token\":\"9.ab\"}}" },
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
    script.count = 0;
    try std.testing.expectEqualStrings(lines.next().?, try harness.ask(&script, 7, .{ .remove = .{ .space = service.parseId(service.testing.shared_id).?, .confirmation = null } }));
    // Reading the files and asking what a deletion takes have one address.
    script.answers = whole_service[whole_service.len - 1 ..];
    try std.testing.expectEqualStrings(lines.next().?, try harness.ask(&script, 8, .{ .remove = .{ .space = space, .confirmation = null } }));
    const items = [_]upload.Item{
        .{ .name = "docs/a.pdf", .result = .{ .status = .added } },
        .{ .name = "b.pdf", .result = .{ .status = .failed, .reason = .uncertain } },
        .{ .name = "https://example.com/", .result = .{ .status = .failed, .message = "No such page" } },
    };
    var picked: std.Io.Writer.Allocating = .init(harness.arena.allocator());
    try writePicked(&picked.writer, 9, 4, items[0..1]);
    try std.testing.expectEqualStrings(lines.next().?, picked.written());
    var batch: std.Io.Writer.Allocating = .init(harness.arena.allocator());
    try Management.writeUpload(&batch.writer, 10, harness.runtime.management(testing.credentials), .{ .id = 2, .space = space, .running = false, .items = &items });
    try std.testing.expectEqualStrings(lines.next().?, batch.written());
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

/// The user's list, which every change is about.
fn listFirst(harness: *Harness, script: *service.testing.Service) !void {
    _ = try harness.ask(script, 1, .{ .spaces = .{ .fresh = false } });
    script.count = 0;
}
const list_answer: service.testing.Answer = .{ .path = "/me/knowledge-bases", .body = service.testing.spaces_body };

test "knowledge: a space is deleted only with the confirmation the user was shown, and once" {
    var harness: Harness = .{};
    defer harness.deinit();
    var script: service.testing.Service = .{ .answers = &.{
        list_answer,
        .{ .path = service.testing.own_id, .body = "{\"success\":true,\"data\":{\"confirmed\":false,\"file_count\":3,\"subscribers\":2,\"confirm_token\":\"9.ab\"}}" },
        .{ .path = "?confirm_token=9.ab", .body = "{\"success\":true,\"data\":{\"confirmed\":true,\"deleted\":true}}" },
    } };
    try listFirst(&harness, &script);
    const own = service.parseId(service.testing.own_id).?;
    const port = harness.runtime.management(testing.credentials);
    // Nothing was shown yet, so nothing can be confirmed.
    try std.testing.expectEqual(Refusal.superseded, port.admit(.{ .account = "7" }, .{ .remove = .{ .space = own, .confirmation = 1 } }).refused);
    try std.testing.expectEqualStrings("{\"requestId\":\"2\",\"state\":\"ready\",\"removal\":{\"confirmation\":\"1\",\"files\":3,\"subscribers\":2}}", try harness.ask(&script, 2, .{ .remove = .{ .space = own, .confirmation = null } }));
    try std.testing.expectEqual(Refusal.superseded, port.admit(.{ .account = "7" }, .{ .remove = .{ .space = own, .confirmation = 2 } }).refused);
    try std.testing.expectEqual(1, script.count);
    try std.testing.expectEqualStrings("{\"requestId\":\"3\",\"state\":\"ready\",\"change\":{\"outcome\":\"done\",\"message\":null}}", try harness.ask(&script, 3, .{ .remove = .{ .space = own, .confirmation = 1 } }));
    try std.testing.expectEqual(Refusal.superseded, port.admit(.{ .account = "7" }, .{ .remove = .{ .space = own, .confirmation = 1 } }).refused);
    // Once it is on its way it is used, whatever comes of it.
    _ = try harness.ask(&script, 4, .{ .remove = .{ .space = own, .confirmation = null } });
    try std.testing.expect(port.admit(.{ .account = "7" }, .{ .remove = .{ .space = own, .confirmation = 2 } }) == .work);
    try std.testing.expectEqual(Refusal.superseded, port.admit(.{ .account = "7" }, .{ .remove = .{ .space = own, .confirmation = 2 } }).refused);
    // Another account confirms nothing of this one's.
    _ = try harness.ask(&script, 4, .{ .remove = .{ .space = own, .confirmation = null } });
    port.follow("8");
    try std.testing.expectEqual(Refusal.superseded, port.admit(.{ .account = "8" }, .{ .remove = .{ .space = own, .confirmation = 3 } }).refused);
}

test "knowledge: a change nobody answered for is said to be open, and is not sent again" {
    const create: Request = .{ .create = .{ .name = "New", .description = "" } };
    const outcome = "{\"requestId\":\"2\",\"state\":\"ready\",\"change\":{\"outcome\":";
    for ([_]struct { service.testing.Answer, []const u8 }{
        .{ .{ .path = "/me/knowledge-bases", .err = error.Timeout, .sent = true }, outcome ++ "\"uncertain\",\"message\":null}}" },
        .{ .{ .path = "/me/knowledge-bases", .status = 502 }, outcome ++ "\"uncertain\",\"message\":null}}" },
        // Nothing left this computer.
        .{ .{ .path = "/me/knowledge-bases", .err = error.Network }, "{\"requestId\":\"2\",\"state\":\"unavailable\"}" },
        .{ .{ .path = "/me/knowledge-bases", .status = 409, .body = "{\"detail\":\"Name taken\"}" }, outcome ++ "\"refused\",\"message\":\"Name taken\"}}" },
        // Not when they repeat what let the request in.
        .{ .{ .path = "/me/knowledge-bases", .status = 409, .body = "{\"detail\":\"Not with " ++ service.testing.Service.token ++ "\"}" }, outcome ++ "\"refused\",\"message\":null}}" },
        .{ .{ .path = "/me/knowledge-bases", .status = 413, .body = "{\"detail\":{\"code\":\"x\",\"message\":\"No space\"}}" }, outcome ++ "\"refused\",\"message\":\"No space\"}}" },
    }) |case| {
        var harness: Harness = .{};
        defer harness.deinit();
        var script: service.testing.Service = .{ .answers = &.{case[0]} };
        try std.testing.expectEqualStrings(case[1], try harness.ask(&script, 2, create));
        try std.testing.expectEqual(1, script.count);
    }
}

test "knowledge: a space is changed only where its id proves it is the one meant" {
    const own = service.parseId(service.testing.own_id).?;
    const edit: Request = .{ .edit = .{ .space = own, .draft = .{ .name = "Renamed", .description = "Why" } } };
    for ([_][]const u8{ service.testing.package_body, "{\"success\":true,\"data\":{\"uuid\":\"" ++ service.testing.shared_id ++ "\"}}" }, 0..) |package, other| {
        var harness: Harness = .{};
        defer harness.deinit();
        var script: service.testing.Service = .{ .answers = &.{
            list_answer,
            .{ .path = "/me/session", .body = service.testing.session_body },
            .{ .path = "/api/scopes", .body = service.testing.named_scopes_body },
            .{ .path = "/api/scopes/entity%3A1/resource-package", .body = package },
            .{ .path = "/api/scopes/entity%3A1", .body = "{}" },
        } };
        try listFirst(&harness, &script);
        const answered = try harness.ask(&script, 2, edit);
        if (other == 0) {
            try std.testing.expect(std.mem.indexOf(u8, answered, "\"done\"") != null);
            try std.testing.expect(script.asked[3].method == .patch and script.asked[3].session);
            try std.testing.expectEqualStrings("{\"name\":\"Renamed\",\"desc\":\"Why\"}", script.lastBody());
        } else {
            try std.testing.expect(std.mem.indexOf(u8, answered, "\"refused\"") != null);
            try std.testing.expectEqual(3, script.count);
        }
        // Someone else's is not the user's to change.
        const port = harness.runtime.management(testing.credentials);
        const shared = service.parseId(service.testing.shared_id).?;
        try std.testing.expectEqual(Refusal.superseded, port.admit(.{ .account = "7" }, .{ .edit = .{ .space = shared, .draft = .{ .name = "x", .description = "" } } }).refused);
    }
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
