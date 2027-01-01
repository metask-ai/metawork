//! What a Run may search (docs/product-architecture.md, 知识空间): the
//! `host:knowledge` section it starts with, and the search behind it. Both are
//! fixed when the Run is prepared, from the list the knowledge aggregate has in
//! memory, so starting a Run waits for nothing.
//!
//! The Agent contract owns the text the model reads, the knowledge aggregate
//! the spaces, and Application carries the search out.

const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const control_ports = @import("metawork_product_control_ports");
const tool = @import("metawork_agent_contract").search_knowledge;
const CompletionCancellation = @import("metawork_agent_contract").CompletionCancellation;
const search = @import("metawork_product_knowledge").search;
const OwnedKnowledge = @import("metawork_product_task").OwnedKnowledge;

/// One Run's, until the Run ends.
const Spaces = struct {
    arena: std.heap.ArenaAllocator,
    port: control_ports.KnowledgeSearch,
    /// Signed in when the Run began. Its spaces are searched for no other.
    account: []const u8,
    spaces: []const search.Space,
    /// What the Run holds of this.
    owned: OwnedKnowledge,

    // guard: owner-callback
    fn find(context: *anyopaque, allocator: std.mem.Allocator, args: tool.Arguments, cancellation: *CompletionCancellation) tool.Outcome {
        const self: *Spaces = @ptrCast(@alignCast(context));
        const space = search.named(self.spaces, args.kb) orelse return .{ .failed = .unknown_space };
        return self.port.search_fn(self.port.context, allocator, self.account, .{
            .space = space.id,
            .name = space.name,
            .text = args.query,
            .item = args.item,
        }, cancellation);
    }

    fn release(context: *anyopaque) void {
        const self: *Spaces = @ptrCast(@alignCast(context));
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// Null without a space to search: the Run then has neither the section nor
/// the tool.
pub fn prepare(self: *Runtime) std.mem.Allocator.Error!?*OwnedKnowledge {
    const port = self.knowledge_search orelse return null;
    const run = try self.allocator.create(Spaces);
    run.* = .{ .arena = .init(self.allocator), .port = port, .account = undefined, .spaces = undefined, .owned = undefined };
    errdefer Spaces.release(run);
    const arena = run.arena.allocator();
    const section = try write(self, run, arena) orelse {
        Spaces.release(run);
        return null;
    };
    run.owned = .{ .section = section, .input = .{ .context = run, .search_fn = Spaces.find }, .release_fn = Spaces.release };
    return &run.owned;
}

fn write(self: *Runtime, run: *Spaces, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
    const found = try self.knowledge.forRun(arena) orelse return null;
    run.account = found.account;
    var section: std.Io.Writer.Allocating = .init(arena);
    section.writer.writeAll(tool.section) catch return error.OutOfMemory;
    run.spaces = search.writeList(&section.writer, arena, found.spaces, self.credentialCheck()) catch return error.OutOfMemory;
    return if (run.spaces.len != 0) section.written() else null;
}
