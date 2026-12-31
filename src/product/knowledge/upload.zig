//! Adding materials to a space: what the user is told of each, and how one is
//! sent. Application sends a batch from beginning to end on one thread
//! (src/app/knowledge_materials.zig). Nothing is ever sent twice.

const std = @import("std");
const service = @import("service.zig");
const changes = @import("changes.zig");

const Worker = service.Worker;
const Error = service.Error;

/// How many materials one batch takes.
pub const max_materials = 1000;

pub const Status = enum { waiting, sending, added, skipped, failed, stopped };

/// Why one failed that the service said nothing about.
pub const Reason = enum {
    /// The file on this computer could not be read to its end.
    unreadable,
    /// Nothing was sent.
    unreached,
    /// Sent, and no answer came: it may be there.
    uncertain,
};

pub const Result = struct {
    status: Status,
    reason: ?Reason = null,
    /// The service's own words; empty when it gave none.
    message: []const u8 = "",

    fn failed(reason: Reason) Result {
        return .{ .status = .failed, .reason = reason };
    }
};

/// A file by its place in the space, or a web link.
pub const Item = struct {
    name: []const u8,
    result: Result = .{ .status = .waiting },
    /// For the log.
    fault: ?service.Fault = null,
};

pub const View = struct { id: u64, space: service.Id, running: bool, items: []const Item };

/// Sends one file as `name`, read as it goes. Where to is asked for each: who
/// has that address may write there, so it is held, and zeroed, like a
/// credential.
pub fn sendFile(worker: *Worker, space: changes.Own, name: []const u8, file: *std.Io.Reader, size: u64) Error!Result {
    const storage = try worker.allocator.alloc(u8, 2 * service.Limits.session_answer_bytes);
    defer worker.allocator.free(storage);
    defer std.crypto.secureZero(u8, storage);
    var secret: std.heap.FixedBufferAllocator = .init(storage);
    const address = try worker.askInto(secret.allocator(), struct { upload_url: []const u8 }, .upload_address, .{
        .method = .post,
        .url = try worker.print(service.origin ++ "/api/v2/kb/{s}/upload-url", .{&space.id}),
    });
    const boundary = "metawork-f3a5c1e07b2d4e8f9a10b2c3d4e5f607";
    return switch (try worker.change(.upload, .{
        .method = .post,
        .url = address.upload_url,
        .credential = .address,
        .body = .{
            .file = .{
                .content_type = "multipart/form-data; boundary=" ++ boundary,
                // The path is a field of its own, which holds any name.
                .head = try worker.print("--" ++ boundary ++ "\r\nContent-Disposition: form-data; name=\"relpaths\"\r\n\r\n{s}\r\n--" ++ boundary ++
                    "\r\nContent-Disposition: form-data; name=\"files\"; filename=\"file\"\r\nContent-Type: application/octet-stream\r\n\r\n", .{name}),
                .source = file,
                .size = size,
                .tail = "\r\n--" ++ boundary ++ "--\r\n",
            },
        },
    })) {
        .ok => |body| resultOf(worker, (worker.decode(struct { files: []const Answer }, body) catch return .failed(.uncertain)).files),
        .ended => |change| ended(change),
    };
}

/// Has the service fetch one web page into a space.
pub fn addLink(worker: *Worker, space: changes.Own, url: []const u8) Error!Result {
    var session = try worker.openSession();
    defer session.close();
    const own = try changes.ownAddress(worker, &session, space) orelse return .{ .status = .failed };
    return switch (try worker.change(.add_link, .{
        .method = .post,
        .url = try worker.print("{s}/fetch-urls", .{own}),
        .credential = .{ .bearer = session.token },
        .body = .{ .json = try worker.json(.{ .urls = [_][]const u8{url} }) },
    })) {
        .ok => |body| resultOf(worker, (worker.decode(struct { results: []const Answer }, body) catch return .failed(.uncertain)).results),
        .ended => |change| ended(change),
    };
}

/// What became of a call that ended without an answer.
pub fn failure(err: Error) Result {
    return .failed(if (err == error.Unreadable) .unreadable else .unreached);
}

const Answer = struct { status: []const u8, message: ?[]const u8 = null };

fn resultOf(worker: *Worker, answers: []const Answer) Result {
    if (answers.len != 1) return .failed(.uncertain);
    const status = std.StaticStringMap(Status).initComptime(.{
        .{ "added", .added },
        .{ "ok", .added },
        .{ "skipped", .skipped },
        .{ "skipped_same", .skipped },
    }).get(answers[0].status) orelse .failed;
    return .{ .status = status, .message = if (status == .failed) worker.words(answers[0].message) else "" };
}

fn ended(change: changes.Change) Result {
    return if (change == .refused) .{ .status = .failed, .message = change.refused } else .failed(.uncertain);
}
