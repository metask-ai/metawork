//! What the user changes in the knowledge service. Each change is one request
//! that is sent once, whatever becomes of it: an answer that never came leaves
//! it open whether the change was made, and only reading the service again
//! can tell.
//!
//! The service's own interface makes, deletes and leaves spaces. Names and
//! single files are changed the way its web page does, with a session, after
//! the space named here was found to be the one meant.

const std = @import("std");
const service = @import("service.zig");

const Worker = service.Worker;
const Error = service.Error;
const Id = service.Id;

pub const Draft = struct { name: []const u8, description: []const u8 };

/// One of the user's own spaces, by the id and the name it was listed with.
pub const Own = struct { id: Id, name: []const u8 };

/// What deleting a space takes with it, and the service's word for having
/// been told to.
pub const Removal = struct {
    space: Id,
    files: service.Count,
    /// Others who added the space and lose it.
    subscribers: service.Count,
    proof: []const u8,
};

pub const Change = union(enum) {
    done,
    /// Begun; a large space goes in the background.
    deleting,
    /// The service said no, in these words; empty when it gave none.
    refused: []const u8,
    /// Sent, and no answer came.
    uncertain,
};

pub fn create(worker: *Worker, draft: Draft) Error!Change {
    return ended(try worker.change(.create, .{
        .method = .post,
        .url = service.origin ++ "/api/v2/me/knowledge-bases",
        .body = .{ .json = try worker.json(draft) },
    }));
}

pub fn edit(worker: *Worker, space: Own, draft: Draft) Error!Change {
    var session = try worker.openSession();
    defer session.close();
    const url = try ownAddress(worker, &session, space) orelse return .{ .refused = "" };
    return ended(try worker.change(.edit, .{
        .method = .patch,
        .url = url,
        .credential = .{ .bearer = session.token },
        .body = .{ .json = try worker.json(.{ .name = draft.name, .desc = draft.description }) },
    }));
}

pub fn leave(worker: *Worker, space: Id) Error!Change {
    return ended(try worker.change(.leave, .{ .method = .delete, .url = try worker.print(service.origin ++ "/api/v2/me/subscriptions/{s}", .{&space}) }));
}

pub const Removed = union(enum) { change: Change, unconfirmed: Removal };

/// Without its proof the service only says what would go. It says the same,
/// with a new one, when the one given no longer holds.
pub fn remove(worker: *Worker, space: Id, proof: ?[]const u8) Error!Removed {
    const address = try worker.print(service.origin ++ "/api/v2/me/knowledge-bases/{s}", .{&space});
    const answered = try worker.change(.delete, .{
        .method = .delete,
        .url = if (proof) |value| try worker.print("{s}?confirm_token={f}", .{ address, service.Escaped{ .text = value } }) else address,
    });
    const body = switch (answered) {
        .ok => |body| body,
        .ended => |change| return .{ .change = change },
    };
    const answer = worker.decode(struct {
        confirmed: bool,
        deleted: bool = false,
        deleting: bool = false,
        file_count: ?service.Count = null,
        subscribers: ?service.Count = null,
        confirm_token: ?[]const u8 = null,
        message: ?[]const u8 = null,
    }, body) catch |err| {
        // Only what was sent with a proof can have been done.
        if (proof != null) return .{ .change = .uncertain };
        return worker.fault(.delete, err);
    };
    if (!answer.confirmed) return .{
        .unconfirmed = .{
            .space = space,
            // What nobody can tell the user, they cannot confirm.
            .files = answer.file_count orelse return worker.fault(.delete, error.InvalidResponse),
            .subscribers = answer.subscribers orelse return worker.fault(.delete, error.InvalidResponse),
            .proof = answer.confirm_token orelse return worker.fault(.delete, error.InvalidResponse),
        },
    };
    return .{ .change = if (answer.deleted) .done else if (answer.deleting) .deleting else .{ .refused = worker.words(answer.message) } };
}

/// Takes one file, or a folder with all it holds, out of a space.
pub fn removeMaterial(worker: *Worker, space: Own, path: []const u8, folder: bool) Error!Change {
    // The service trims a path, and would find another folder, or the whole
    // space, by what is left.
    if (service.trimmed(path).len != path.len) return .{ .refused = "" };
    var session = try worker.openSession();
    defer session.close();
    const own = try ownAddress(worker, &session, space) orelse return .{ .refused = "" };
    return ended(try worker.change(.remove_material, .{
        .method = .post,
        .url = try worker.print("{s}/files/{s}", .{ own, if (folder) "delete-dir" else "delete" }),
        .credential = .{ .bearer = session.token },
        .body = .{ .json = try worker.json(.{ .path = path }) },
    }));
}

/// A change whose answer says no more than that it was made.
fn ended(answered: Worker.Answered) Change {
    return switch (answered) {
        .ok => .done,
        .ended => |change| change,
    };
}

/// Where the web page changes `space`; null when it is no longer there under
/// the name it was listed with. The name finds it, and the id proves it.
pub fn ownAddress(worker: *Worker, session: *const Worker.Access, space: Own) Error!?[]const u8 {
    const base = session.web orelse return worker.fault(.own_space, error.InvalidResponse);
    const listed = try worker.ask(struct { scopes: []const struct {
        scope_id: []const u8,
        name: ?[]const u8 = null,
    } }, .own_space, .{ .url = try worker.print("{s}/api/scopes", .{base}), .credential = .{ .bearer = session.token } });
    for (listed.scopes) |entry| {
        if (!std.mem.eql(u8, service.trimmed(entry.name orelse continue), service.trimmed(space.name))) continue;
        const address = try worker.print("{s}/api/scopes/{f}", .{ base, service.Escaped{ .text = entry.scope_id } });
        const found = try worker.ask(struct { uuid: []const u8 }, .own_space, .{
            .url = try worker.print("{s}/resource-package", .{address}),
            .credential = .{ .bearer = session.token },
        });
        if (std.mem.eql(u8, found.uuid, &space.id)) return address;
    }
    return null;
}
