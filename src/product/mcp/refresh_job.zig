//! Product MCP catalog-refresh worker payload and callback lifecycle.
//! The worker owns its immutable inputs and outcome; it never retains a
//! Workbench, Product MCP Runtime, or mutable aggregate pointer.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const ports = @import("product_mcp_ports");

pub const State = enum(u8) {
    queued,
    running,
    completed,
    cancelled,
};

pub const Failure = union(enum) {
    activation: agent.McpActivationUnavailableReason,
    catalog_error: ports.CatalogError,
};

pub const Outcome = union(enum) {
    empty,
    retained,
    activated: struct {
        activation: *agent.McpActivation,
        selection: ?*agent.McpSelection,
    },
    unavailable: Failure,
};

pub const Job = struct {
    allocator: std.mem.Allocator,
    catalog: ports.Catalog,
    notifier: ports.Notifier,
    request_generation: u64,
    arena: std.heap.ArenaAllocator,
    allowlists: []const agent.McpServerAllowlist,
    build_admission: bool,
    state: std.atomic.Value(State) = .init(.queued),
    outcome: Outcome = .empty,

    pub fn executorJob(self: *Job) ports.Job {
        return .{
            .identity = self,
            .context = self,
            .execute_fn = execute,
            .cancel_fn = cancel,
        };
    }

    pub fn deinit(self: *Job) void {
        switch (self.outcome) {
            .activated => |activated| {
                if (activated.selection) |selection| selection.deinit();
                activated.activation.deinit();
            },
            .empty, .retained, .unavailable => {},
        }
        self.arena.deinit();
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
    }

    pub fn execute(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        const claimed = self.state.cmpxchgStrong(
            .queued,
            .running,
            .acq_rel,
            .acquire,
        );
        std.debug.assert(claimed == null);
        self.outcome = if (self.catalog.activate()) |outcome|
            switch (outcome) {
                .empty => .empty,
                .activated => |activation| activated: {
                    if (activation.takeSelection()) |startup_selection|
                        startup_selection.deinit();
                    const selection = if (self.build_admission)
                        self.catalog.createAdmissionSelection(
                            activation,
                            self.allowlists,
                        ) catch |err| {
                            activation.deinit();
                            break :activated .{ .unavailable = .{ .catalog_error = err } };
                        }
                    else
                        null;
                    break :activated .{ .activated = .{
                        .activation = activation,
                        .selection = selection,
                    } };
                },
                .unavailable => |reason| if (reason == .refresh_rejected) .retained else .{ .unavailable = .{ .activation = reason } },
            }
        else |err|
            .{ .unavailable = .{ .catalog_error = err } };
        // Publication permits the consumer to reclaim the entire job.
        const notifier = self.notifier;
        self.state.store(.completed, .release);
        _ = notifier.notify();
    }

    pub fn cancel(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        const notifier = self.notifier;
        const prior = self.state.cmpxchgStrong(
            .queued,
            .cancelled,
            .acq_rel,
            .acquire,
        );
        std.debug.assert(prior == null);
        _ = notifier.notify();
    }
};

const TestHarness = struct {
    notifications: usize = 0,
    outcome: ports.CatalogError!agent.McpActivationOutcome = .empty,

    fn activate(context: *anyopaque) ports.CatalogError!agent.McpActivationOutcome {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        return self.outcome;
    }

    fn createAdmissionSelection(
        _: *anyopaque,
        _: *const agent.McpActivation,
        _: []const agent.McpServerAllowlist,
    ) ports.CatalogError!?*agent.McpSelection {
        return null;
    }

    fn prepareRestoreSelection(_: *anyopaque, _: *const agent.McpRestoreSelection, _: *const agent.McpActivation, _: []const agent.McpActivationTool) ports.CatalogError!*agent.McpSelection {
        return error.InvalidMcpSelection;
    }

    fn notify(context: ?*anyopaque) bool {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        self.notifications += 1;
        return true;
    }

    fn job(self: *TestHarness) !*Job {
        const allocator = std.testing.allocator;
        const value = try allocator.create(Job);
        value.* = .{
            .allocator = allocator,
            .catalog = .{
                .context = self,
                .activate_fn = activate,
                .create_admission_selection_fn = createAdmissionSelection,
                .prepare_restore_selection_fn = prepareRestoreSelection,
            },
            .notifier = .{ .context = self, .notify_fn = notify },
            .request_generation = 1,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .allowlists = &.{},
            .build_admission = false,
        };
        return value;
    }
};

test "Product MCP refresh job completes an empty catalog without aggregate access" {
    var harness = TestHarness{};
    const job = try harness.job();
    defer job.deinit();

    job.executorJob().execute_fn(job);

    try std.testing.expectEqual(State.completed, job.state.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), harness.notifications);
    try std.testing.expect(job.outcome == .empty);
}

test "Product MCP refresh job cancellation transfers queued ownership once" {
    var harness = TestHarness{};
    const job = try harness.job();
    defer job.deinit();

    job.executorJob().cancel_fn(job);

    try std.testing.expectEqual(State.cancelled, job.state.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), harness.notifications);
}

test "terminal refresh notification may reclaim the published job even when wake fails" {
    const Consumer = struct {
        job: ?*Job,
        expected: State,
        wake_succeeds: bool,
        notifications: usize = 0,

        fn notify(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            const job = self.job.?;
            std.debug.assert(job.state.load(.acquire) == self.expected);
            self.job = null;
            self.notifications += 1;
            job.deinit();
            return self.wake_succeeds;
        }
    };
    for ([_]State{ .completed, .cancelled }) |terminal| {
        for ([_]bool{ true, false }) |wake| {
            var harness = TestHarness{};
            var consumer: Consumer = .{ .job = try harness.job(), .expected = terminal, .wake_succeeds = wake };
            const job = consumer.job.?;
            job.notifier = .{ .context = &consumer, .notify_fn = Consumer.notify };
            const executor_job = job.executorJob();
            if (terminal == .completed) executor_job.execute_fn(job) else executor_job.cancel_fn(job);
            try std.testing.expect(consumer.job == null);
            try std.testing.expectEqual(@as(usize, 1), consumer.notifications);
        }
    }
}

test "Product MCP refresh job distinguishes pre-publication rejection from unknown failure" {
    for ([_]agent.McpActivationUnavailableReason{ .refresh_rejected, .refresh_failed, .invalid_catalog }) |reason| {
        var harness = TestHarness{ .outcome = .{ .unavailable = reason } };
        const job = try harness.job();
        defer job.deinit();
        job.executorJob().execute_fn(job);
        try std.testing.expectEqual(State.completed, job.state.load(.acquire));
        if (reason == .refresh_rejected)
            try std.testing.expect(job.outcome == .retained)
        else
            try std.testing.expectEqual(reason, job.outcome.unavailable.activation);
    }
}

test "refresh worker preserves the catalog port error" {
    var harness = TestHarness{ .outcome = error.OutOfMemory };
    const job = try harness.job();
    defer job.deinit();
    job.executorJob().execute_fn(job);
    try std.testing.expectEqual(error.OutOfMemory, job.outcome.unavailable.catalog_error);
}
