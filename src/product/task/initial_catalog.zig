//! An Automatic Task's first Skill catalog
//! (docs/plans/product-owner-architecture.md §1.4.6): once its Session is
//! up, Task asks Skill to query the Workspace, waits while Skill loads the
//! catalog, and installs it when it is ready. Control's initial-catalog
//! pass steps it with what the Workspace and Skill say now
//! (`TaskFacts.initial_catalog`) and does the Skill work it asks for.

const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const find = runtime.findTask;
const protocol = @import("protocol.zig");

pub fn step(self: *Runtime, task_id: u64, facts: *const protocol.TaskFacts) protocol.Step {
    const initial = facts.initial_catalog orelse return .idle;
    const task = find(self, task_id) orelse return .idle;
    if (self.initialCatalogNeeded(task_id)) {
        // Without a user home or an available Workspace there is nothing to
        // read the catalog from.
        if (!initial.home or !initial.workspace_available) {
            task.initial_catalog_preparation = .unavailable;
            return .{ .progressed = .{} };
        }
        task.initial_catalog_preparation = .loading;
        return need(self, task_id, task.durable.binding_epoch, .{ .begin = initial.scope });
    }
    if (task.initial_catalog_preparation != .loading or task.runtime.pinnedCatalogConst() != null) return .idle;
    return switch (initial.catalog) {
        .loading => .idle,
        .ready => need(self, task_id, task.durable.binding_epoch, .{ .install = initial.scope }),
        .unavailable => blk: {
            task.initial_catalog_preparation = .unavailable;
            break :blk .{ .progressed = .{} };
        },
    };
}

fn need(self: *Runtime, task_id: u64, binding_epoch: u64, work: protocol.InitialCatalogStep) protocol.Step {
    self.initial_catalog_serial += 1;
    return .{ .need = .{
        .ticket = .{ .task_id = task_id, .unit = .initial_catalog, .binding_epoch = binding_epoch, .serial = self.initial_catalog_serial },
        .work = .{ .prepare_initial_catalog = work },
    } };
}

pub fn settle(self: *Runtime, ticket: protocol.Ticket, outcome: protocol.Outcome) protocol.Settled {
    const result = outcome.initial_catalog;
    const task = find(self, ticket.task_id) orelse return .{};
    switch (result) {
        // Skill queries the Workspace; the next step reads what it has.
        .begun => return .{},
        .refused => {
            task.initial_catalog_preparation = .unavailable;
            return .{};
        },
        .install => |offer| {
            const installed = self.installCatalog(ticket.task_id, ticket.binding_epoch, offer) catch {
                task.initial_catalog_preparation = .unavailable;
                return .{};
            };
            const bytes = installed orelse return .{};
            self.settled_effects[0] = .{ .catalog_installed = bytes };
            return .{ .effects = self.settled_effects[0..1] };
        },
    }
}
