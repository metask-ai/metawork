//! Attachment staging operations and bounded I/O jobs. Workers
//! receive frozen files, one owned chunk, or opened source handles.
const std = @import("std");
const attachment = @import("metawork_product_attachment");
const log = attachment.log;
pub const max_in_flight: usize = 4;
pub const worker_count: usize = 2;
pub const Rejection = enum { unsupported_type, file_too_large, too_many_files, staging_capacity, read_failed, file_changed, invalid_transfer, stale_transfer, input_busy, cleanup_failed, shutting_down };

/// Where an add stopped: Product's admission, the file dialog, opening and
/// probing the sources, copying, creating or writing the staged files,
/// validating them, loading, decoding, rendering or installing an image,
/// reserving the batch, publishing a file kept in place, acknowledging a
/// chunk, or finishing the batch.
pub const Stage = enum { admission, dialog, probe, copy, create, write, validate, inspect, decode, render, install, reserve, publish, acknowledge, finish };

/// What an add knew when it was refused: the stage, the error it returned
/// (the system's cause where the store named one), and the traits of the
/// source path it was reading, if any.
pub const Failure = struct { stage: Stage, err: anyerror, path: ?log.PathFeatures = null };

fn phaseStage(phase: Phase) Stage {
    return switch (phase) {
        .probed => .probe,
        .copied => .copy,
        .initialized => .create,
        .written => .write,
        .validated => .validate,
        .inspected => .inspect,
        .rendered => .render,
    };
}

/// Whether a refused add is a failure the log keeps. The other reasons
/// answer the request: a file of a type or size not taken, too many files, a
/// file that changed while it was read, a transfer that was superseded or a
/// lane already in use, and a Product that is shutting down. A cleanup that
/// did not finish is recorded where the file could not be removed.
pub fn failureLevel(rejection: Rejection, err: anyerror) ?log.Level {
    return switch (rejection) {
        .unsupported_type, .file_too_large, .too_many_files, .file_changed, .stale_transfer, .input_busy, .shutting_down, .cleanup_failed => null,
        // The batch is over its share or the lane is full; running out of
        // memory is the failure.
        .staging_capacity => if (err == error.OutOfMemory) .@"error" else null,
        .invalid_transfer, .read_failed => .@"error",
    };
}

/// Records a refused add once, when its reason is a failure.
pub fn recordRejection(runtime: *const attachment.Runtime, completion_id: ?u64, batch_id: ?u64, rejection: Rejection, failure: Failure) void {
    const level = failureLevel(rejection, failure.err) orelse return;
    runtime.recordFailure(level, .{
        .operation = .add,
        .stage = failure.stage,
        .reason = rejection,
        .@"error" = failure.err,
        .origin = attachment.failureOrigin(failure.err),
        .completion_id = completion_id,
        .batch_id = batch_id,
        .path = failure.path,
    });
}
pub fn reject(err: anyerror) Rejection {
    return switch (err) {
        error.UnsupportedType, error.EmptyFile, error.InvalidDisplayName => .unsupported_type,
        error.FileTooLarge => .file_too_large,
        error.TooManyFiles, error.EmptyBatch => .too_many_files,
        error.StagingCapacity, error.OutOfMemory, error.IdentityExhausted, error.Capacity => .staging_capacity,
        error.FileChanged => .file_changed,
        error.InvalidTransfer => .invalid_transfer,
        error.StaleTransfer => .stale_transfer,
        error.InputBusy => .input_busy,
        error.CleanupFailed, error.DeleteFailed => .cleanup_failed,
        error.ShuttingDown, error.ExecutorShuttingDown => .shutting_down,
        else => .read_failed,
    };
}
/// A Product-authorized file. Its opener operates beneath the supplied root.
pub const ReferenceSource = struct {
    root: []const u8,
    relative: []const u8,
    display_name: []const u8,
    expected_size: ?u64 = null,
    /// A file that is not an image stays where it is: only its path is handed
    /// on, so nothing is copied and the staging byte limits do not apply. An
    /// image is still copied, because its pixels are the visual input.
    in_place: bool = false,
    open_fn: *const fn (std.Io, []const u8, []const u8) anyerror!attachment.store.Source,
};
pub const Input = struct {
    reference: ?ReferenceSource = null,
    completion_id: u64,
    path_count: usize,
    paths: []const u8,
    limits: attachment.Limits,
    file_store: *attachment.FileStore,
};
pub const Phase = enum { probed, copied, initialized, written, validated, inspected, rendered };
pub const Completion = struct { completion_id: u64, phase: Phase, rejection: ?Rejection, failure: ?Failure = null, cancelled: bool, files: []const attachment.ReceiveFile, kept_in_place: bool = false };
pub const Taken = struct { job: *anyopaque, completion: Completion };
pub const Notifier = struct { context: ?*anyopaque = null, wake_fn: *const fn (?*anyopaque) bool };
pub const ExecutorJob = struct { identity: *anyopaque, context: *anyopaque, execute_fn: *const fn (*anyopaque) void, cancel_fn: *const fn (*anyopaque) void };
pub const Executor = struct {
    context: *anyopaque,
    enqueue_fn: *const fn (*anyopaque, ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void,
    fn enqueue(self: Executor, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
        return self.enqueue_fn(self.context, job);
    }
};
pub const Error = attachment.Error || error{ ShuttingDown, Capacity, InvalidInput, TooManyFiles };
const Job = struct {
    lane: *Lane,
    completion_id: u64,
    file_store: *attachment.FileStore,
    phase: Phase = .probed,
    cancelled: std.atomic.Value(bool) = .init(false),
    rejection: ?Rejection = null,
    failure: ?Failure = null,
    /// The system's error behind a store failure in this phase, filled in
    /// by the store call that failed.
    cause: ?anyerror = null,
    /// The source being opened or copied, by its place in `paths`.
    source_index: usize = 0,
    paths: []u8 = &.{},
    reference_root: []u8 = &.{},
    reference_name: []u8 = &.{},
    expected_size: ?u64 = null,
    open_reference: ?@FieldType(ReferenceSource, "open_fn") = null,
    in_place: bool = false,
    /// The probe found an in-place reference is not an image: no copy follows.
    kept_in_place: bool = false,
    metadata: []attachment.ReceiveFile = &.{},
    sources: []attachment.store.Source = &.{},
    source_count: usize = 0,
    targets: []attachment.store.File = &.{},
    image_index: usize = 0,
    image: ?attachment.image.Work = null,
    /// The platform decoder the `.rendered` phase decodes `image` with.
    decoder: attachment.ImagePreparation = .{},
    /// A failure in the `.rendered` phase came from decoding, not rendering.
    decoding: bool = false,
    /// A copy of the batch's open destination handle, for `.written` only.
    /// The batch owns closing it; a job never does.
    writer: ?attachment.store.Writer = null,
    chunk: []u8 = &.{},
    offset: usize = 0,
    limits: attachment.Limits = undefined,
    fn execute(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        self.cause = null;
        self.perform() catch |err| {
            if (err != error.Cancelled) {
                self.rejection = reject(err);
                self.failure = .{ .stage = if (self.decoding) .decode else phaseStage(self.phase), .err = self.cause orelse err, .path = self.sourcePath() };
            }
        };
        // The completion boundary proves no worker uses these handles/buffers.
        if (self.phase != .probed or self.rejection != null or self.cancelled.load(.acquire)) self.closeSources();
        self.lane.publish(self);
    }
    fn cancel(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        self.cancelled.store(true, .release);
        self.closeSources();
        self.lane.publish(self);
    }
    fn check(self: *Job) error{Cancelled}!void {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
    }
    /// Traits of the source the probe or copy was reading, never its text.
    fn sourcePath(self: *const Job) ?log.PathFeatures {
        if (self.phase != .probed and self.phase != .copied) return null;
        var split = std.mem.splitScalar(u8, self.paths, '\n');
        var index: usize = 0;
        while (split.next()) |path| : (index += 1) {
            if (index == self.source_index)
                return .init(path, if (self.open_reference != null) .workspace else .external, path.len >= std.Io.Dir.max_path_bytes);
        }
        return null;
    }
    fn perform(self: *Job) !void {
        try self.check();
        switch (self.phase) {
            .probed => {
                var split = std.mem.splitScalar(u8, self.paths, '\n');
                for (self.metadata, 0..) |*meta, index| {
                    try self.check();
                    self.source_index = index;
                    const path = split.next() orelse return error.InvalidInput;
                    if (path.len == 0) return error.ReadFailed;
                    const source = if (self.open_reference) |open|
                        try open(self.file_store.io, self.reference_root, path)
                    else if (std.fs.path.isAbsolute(path))
                        try self.file_store.openSource(path, &self.cause)
                    else
                        return error.ReadFailed;
                    self.sources[index] = source;
                    self.source_count += 1;
                    if (self.expected_size) |size| if (source.before.size != size) return error.FileChanged;
                    meta.* = .{
                        .display_name = if (self.open_reference != null) self.reference_name else std.fs.path.basename(path),
                        .size_bytes = std.math.cast(usize, source.before.size) orelse return error.FileTooLarge,
                    };
                }
                if (split.next() != null) return error.InvalidInput;
                if (self.in_place) {
                    var prefix: [12]u8 = undefined;
                    const count = self.sources[0].handle.readPositionalAll(self.file_store.io, &prefix, 0) catch |err| {
                        self.cause = err;
                        return error.ReadFailed;
                    };
                    if (attachment.detectFormat(prefix[0..count]) == null) {
                        self.kept_in_place = true;
                        self.closeSources();
                    }
                }
            },
            .copied => {
                for (self.targets, self.sources, 0..) |file, source, index| {
                    try self.check();
                    self.source_index = index;
                    try self.file_store.create(file, &self.cause);
                    try self.file_store.copySource(source, file, &self.cancelled, &self.cause);
                }
            },
            .initialized => for (self.targets) |file| {
                try self.check();
                try self.file_store.create(file, &self.cause);
            },
            .written => {
                const writer = self.writer orelse return error.InvalidInput;
                try writer.append(self.file_store.io, self.offset, self.chunk, &self.cause);
            },
            .validated, .inspected => {
                if (self.phase == .validated) for (self.targets) |file| {
                    try self.check();
                    try self.file_store.finish(file, &self.cause);
                };
                while (self.image_index < self.targets.len) : (self.image_index += 1) {
                    try self.check();
                    self.image = try attachment.image.Work.load(self.lane.allocator, self.file_store, self.targets[self.image_index]);
                    if (self.image != null) break;
                }
            },
            .rendered => {
                const work = &self.image.?;
                self.decoding = true;
                try work.decode(self.lane.allocator, self.decoder);
                self.decoding = false;
                try self.check();
                try work.render(self.lane.allocator);
            },
        }
        try self.check();
    }
    fn closeSources(self: *Job) void {
        for (self.sources[0..self.source_count]) |source| source.close(self.file_store.io);
        self.source_count = 0;
    }
    fn deinit(self: *Job) void {
        self.closeSources();
        if (self.image) |*work| work.deinit(self.lane.allocator);
        for ([_][]u8{ self.paths, self.chunk, self.reference_root, self.reference_name }) |bytes| {
            std.crypto.secureZero(u8, bytes);
            self.lane.allocator.free(bytes);
        }
        self.lane.allocator.free(self.metadata);
        self.lane.allocator.free(self.sources);
        self.lane.allocator.free(self.targets);
        self.lane.allocator.destroy(self);
    }
};
pub const Result = union(enum) {
    accepted,
    cancelled,
    ready: []const attachment.Descriptor,
    rejected: Rejection,
};
pub const Sink = struct {
    context: *anyopaque,
    complete_fn: *const fn (*anyopaque, u64, Result) void,
};

pub const Lane = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    notifier: Notifier,
    executor: Executor,
    mutex: std.Io.Mutex = .init,
    jobs: [max_in_flight]?*Job = @splat(null),
    completions: [max_in_flight]?*Job = @splat(null),
    head: usize = 0,
    tail: usize = 0,
    completion_count: usize = 0,
    active_count: usize = 0,
    accepting: bool = true,
    // Main-thread state; workers own only the bounded Job below.
    operation: ?struct { completion_id: u64, product_id: u64, cancel_requested: bool = false, file_index: usize = 0, offset: usize = 0, count: usize = 0 } = null,
    pub fn create(io: std.Io, allocator: std.mem.Allocator, notifier: Notifier, executor: Executor) !*Lane {
        const self = try allocator.create(Lane);
        self.* = .{ .io = io, .allocator = allocator, .notifier = notifier, .executor = executor };
        return self;
    }
    pub fn isActive(self: *const Lane) bool {
        return self.operation != null;
    }

    pub fn prepareAdd(self: *Lane, runtime: *attachment.Runtime) Error!u64 {
        if (self.isActive()) return error.InputBusy;
        return runtime.beginPreparing();
    }

    pub fn beginPreparedPaths(self: *Lane, runtime: *attachment.Runtime, completion_id: u64, id: u64, path_count: usize, paths: []const u8) Error!void {
        errdefer _ = runtime.cancelPreparing(id);
        if (self.operation != null) return error.InputBusy;
        if (runtime.preparing != id) return error.StaleTransfer;
        try self.begin(.{ .completion_id = completion_id, .path_count = path_count, .paths = paths, .limits = runtime.limits, .file_store = runtime.file_store orelse return error.StagingCapacity });
        self.operation = .{ .completion_id = completion_id, .product_id = id };
    }
    pub fn beginReference(self: *Lane, runtime: *attachment.Runtime, completion_id: u64, id: u64, reference: ReferenceSource) Error!void {
        errdefer _ = runtime.cancelPreparing(id);
        if (self.operation != null) return error.InputBusy;
        if (runtime.preparing != id) return error.StaleTransfer;
        try self.begin(.{ .completion_id = completion_id, .path_count = 1, .paths = reference.relative, .reference = reference, .limits = runtime.limits, .file_store = runtime.file_store orelse return error.StagingCapacity });
        self.operation = .{ .completion_id = completion_id, .product_id = id };
    }

    pub fn beginPreparedBytes(self: *Lane, runtime: *attachment.Runtime, completion_id: u64, id: u64, files: []const attachment.ReceiveFile) Error!void {
        if (self.operation != null) return error.InputBusy;
        if (runtime.preparing != id) return error.StaleTransfer;
        errdefer _ = runtime.cancelPreparing(id);
        try runtime.reservePrepared(id, files);
        errdefer _ = runtime.cancelReceive(id);
        var storage: [attachment.max_files_per_message]attachment.store.File = undefined;
        const targets = try runtime.writeFiles(id, &storage);
        try self.beginFiles(completion_id, runtime.file_store.?, .initialized, targets, 0, &.{}, null);
        self.operation = .{ .completion_id = completion_id, .product_id = id };
    }
    pub fn appendBytes(self: *Lane, runtime: *attachment.Runtime, completion_id: u64, id: u64, index: usize, offset: usize, bytes: []const u8) Error!void {
        if (self.operation != null) return error.InputBusy;
        const writer = try runtime.writeHandle(id, index, offset, bytes.len);
        try self.beginFiles(completion_id, runtime.file_store.?, .written, &.{writer.file}, offset, bytes, writer);
        self.operation = .{ .completion_id = completion_id, .product_id = id, .file_index = index, .offset = offset, .count = bytes.len };
    }
    pub fn finishBytes(self: *Lane, runtime: *attachment.Runtime, completion_id: u64, id: u64) Error!void {
        if (self.operation != null) return error.InputBusy;
        try runtime.validateComplete(id);
        var storage: [attachment.max_files_per_message]attachment.store.File = undefined;
        const targets = try runtime.writeFiles(id, &storage);
        try self.beginFiles(completion_id, runtime.file_store.?, .validated, targets, 0, &.{}, null);
        self.operation = .{ .completion_id = completion_id, .product_id = id };
    }

    pub fn cancelStaging(self: *Lane, completion_id: u64) bool {
        const op = if (self.operation) |*value| value else return false;
        if (op.completion_id != completion_id) return false;
        op.cancel_requested = true;
        self.cancel(completion_id);
        return true;
    }
    pub fn drainCompletions(self: *Lane, runtime: *attachment.Runtime, sink: Sink) void {
        while (self.take()) |taken| {
            var transferred = false;
            defer if (!transferred) self.release(taken);
            const raw = taken.completion;
            const op = self.operation orelse continue;
            if (op.completion_id != raw.completion_id) continue;
            if (op.cancel_requested or raw.cancelled or raw.rejection != null) {
                self.operation = null;
                _ = runtime.cancelPreparing(op.product_id);
                _ = runtime.cancelReceiveChecked(op.product_id) catch {
                    self.completeAttachmentJob(taken, &transferred, sink, op.completion_id, .{ .rejected = .cleanup_failed });
                    continue;
                };
                if (op.cancel_requested or raw.cancelled)
                    self.completeAttachmentJob(taken, &transferred, sink, op.completion_id, .cancelled)
                else
                    self.refuse(runtime, taken, &transferred, sink, op.completion_id, op.product_id, raw.rejection.?, raw.failure);
                continue;
            }
            if (raw.phase == .probed and raw.kept_in_place) {
                self.operation = null;
                var descriptors: [1]attachment.Descriptor = undefined;
                const ready = runtime.publishInPlace(op.product_id, raw.files[0], &descriptors) catch |err| {
                    self.refuse(runtime, taken, &transferred, sink, op.completion_id, op.product_id, reject(err), .{ .stage = .publish, .err = err });
                    continue;
                };
                self.completeAttachmentJob(taken, &transferred, sink, op.completion_id, .{ .ready = ready });
                continue;
            }
            if (raw.phase == .probed) {
                runtime.reservePrepared(op.product_id, raw.files) catch |err| {
                    self.operation = null;
                    self.refuse(runtime, taken, &transferred, sink, op.completion_id, op.product_id, reject(err), .{ .stage = .reserve, .err = err });
                    continue;
                };
                var file_storage: [attachment.max_files_per_message]attachment.store.File = undefined;
                const files = runtime.writeFiles(op.product_id, &file_storage) catch unreachable;
                self.continueCopy(taken, files) catch |err| {
                    self.operation = null;
                    const failure: Failure = .{ .stage = .copy, .err = err };
                    _ = runtime.cancelReceiveChecked(op.product_id) catch {
                        self.completeAttachmentJob(taken, &transferred, sink, op.completion_id, .{ .rejected = .cleanup_failed });
                        continue;
                    };
                    self.refuse(runtime, taken, &transferred, sink, op.completion_id, op.product_id, reject(err), failure);
                    continue;
                };
                transferred = true;
                continue;
            }
            self.operation = null;
            if (raw.phase == .initialized) {
                self.completeAttachmentJob(taken, &transferred, sink, op.completion_id, .accepted);
                continue;
            }
            if (raw.phase == .written) {
                runtime.acknowledgeWrite(op.product_id, op.file_index, op.offset, op.count) catch |err| {
                    self.refuse(runtime, taken, &transferred, sink, op.completion_id, op.product_id, reject(err), .{ .stage = .acknowledge, .err = err });
                    continue;
                };
                self.completeAttachmentJob(taken, &transferred, sink, op.completion_id, .accepted);
                continue;
            }
            if (raw.phase == .copied) {
                runtime.acknowledgeCopied(op.product_id) catch unreachable;
                self.operation = op;
                self.continueValidation(taken) catch |err| {
                    self.operation = null;
                    const failure: Failure = .{ .stage = .validate, .err = err };
                    _ = runtime.cancelReceiveChecked(op.product_id) catch {
                        self.completeAttachmentJob(taken, &transferred, sink, op.completion_id, .{ .rejected = .cleanup_failed });
                        continue;
                    };
                    self.refuse(runtime, taken, &transferred, sink, op.completion_id, op.product_id, reject(err), failure);
                    continue;
                };
                transferred = true;
                continue;
            }
            const job: *Job = @ptrCast(@alignCast(taken.job));
            if (job.image != null) {
                const image_stage: Stage = if (job.phase == .rendered) .install else .decode;
                self.advanceImage(runtime, op.product_id, job) catch |err| {
                    const failure: Failure = .{ .stage = image_stage, .err = err };
                    _ = runtime.cancelReceiveChecked(op.product_id) catch {
                        self.completeAttachmentJob(taken, &transferred, sink, op.completion_id, .{ .rejected = .cleanup_failed });
                        continue;
                    };
                    self.refuse(runtime, taken, &transferred, sink, op.completion_id, op.product_id, reject(err), failure);
                    continue;
                };
                self.operation = op;
                transferred = true;
                // A fast worker may already have published the next completion.
                // Its wake owns the next image, even with a synchronous executor.
                return;
            }
            var descriptors: [attachment.max_files_per_message]attachment.Descriptor = undefined;
            const ready = runtime.finishValidated(op.product_id, &descriptors) catch |err| {
                const failure: Failure = .{ .stage = .finish, .err = err };
                _ = runtime.cancelReceiveChecked(op.product_id) catch {
                    self.completeAttachmentJob(taken, &transferred, sink, op.completion_id, .{ .rejected = .cleanup_failed });
                    continue;
                };
                self.refuse(runtime, taken, &transferred, sink, op.completion_id, op.product_id, reject(err), failure);
                continue;
            };
            self.completeAttachmentJob(taken, &transferred, sink, op.completion_id, .{ .ready = ready });
        }
    }

    fn advanceImage(self: *Lane, runtime: *attachment.Runtime, id: u64, job: *Job) Error!void {
        const work = &job.image.?;
        if (job.phase == .rendered) {
            try runtime.installReceivedImage(id, job.image_index, work);
            work.deinit(self.allocator);
            job.image = null;
            job.image_index += 1;
            job.phase = .inspected;
        } else {
            // The worker decodes as well as renders: the platform decoder
            // takes any thread, and the loop stays free of it.
            job.decoder = runtime.images;
            job.phase = .rendered;
        }
        try self.enqueue(job);
    }

    /// Legacy synchronous receive commands render on the attachment worker.
    pub fn renderPort(self: *Lane) attachment.RenderPort {
        return .{ .context = self, .render_fn = renderSync };
    }

    fn renderSync(context: *anyopaque, work: *attachment.image.Work, decoder: attachment.ImagePreparation) attachment.Error!void {
        const lane: *Lane = @ptrCast(@alignCast(context));
        const Render = struct {
            lane: *Lane,
            work: *attachment.image.Work,
            decoder: attachment.ImagePreparation,
            done: std.Io.Event = .unset,
            result: attachment.Error!void = error.StagingCapacity,

            fn execute(raw: *anyopaque) void {
                const job: *@This() = @ptrCast(@alignCast(raw));
                job.result = job.work.prepare(job.lane.allocator, job.decoder) catch error.UnsupportedType;
                job.done.set(job.lane.io);
            }
            fn cancelQueued(raw: *anyopaque) void {
                const job: *@This() = @ptrCast(@alignCast(raw));
                job.done.set(job.lane.io);
            }
        };
        var job: Render = .{ .lane = lane, .work = work, .decoder = decoder };
        lane.executor.enqueue(.{ .identity = &job, .context = &job, .execute_fn = Render.execute, .cancel_fn = Render.cancelQueued }) catch return error.StagingCapacity;
        job.done.waitUncancelable(lane.io);
        return job.result;
    }

    /// Completes a refused add and records it once, when it is a failure.
    fn refuse(self: *Lane, runtime: *const attachment.Runtime, taken: Taken, released: *bool, sink: Sink, completion_id: u64, batch_id: u64, rejection: Rejection, failure: ?Failure) void {
        if (failure) |value| recordRejection(runtime, completion_id, batch_id, rejection, value);
        self.completeAttachmentJob(taken, released, sink, completion_id, .{ .rejected = rejection });
    }

    fn completeAttachmentJob(self: *Lane, taken: Taken, released: *bool, sink: Sink, completion_id: u64, result: Result) void {
        self.release(taken);
        released.* = true;
        sink.complete_fn(sink.context, completion_id, result);
    }

    /// The executor has joined: no worker can use the cancelled transfer.
    pub fn finishShutdown(self: *Lane, runtime: *attachment.Runtime) void {
        while (self.take()) |taken| self.release(taken);
        if (self.operation) |op| {
            _ = runtime.cancelPreparing(op.product_id);
            _ = runtime.cancelReceiveChecked(op.product_id) catch {
                runtime.reportCleanupIncomplete(.staging);
            };
            self.operation = null;
        }
    }

    fn allocate(self: *Lane, id: u64, store: *attachment.FileStore) Error!*Job {
        self.lock();
        defer self.unlock();
        if (!self.accepting) return error.ShuttingDown;
        if (self.active_count == max_in_flight) return error.Capacity;
        const job = try self.allocator.create(Job);
        job.* = .{ .lane = self, .completion_id = id, .file_store = store };
        for (&self.jobs) |*slot| if (slot.* == null) {
            slot.* = job;
            break;
        };
        self.active_count += 1;
        return job;
    }
    fn enqueue(self: *Lane, job: *Job) Error!void {
        self.executor.enqueue(.{ .identity = job, .context = job, .execute_fn = Job.execute, .cancel_fn = Job.cancel }) catch |err| return switch (err) {
            error.ExecutorShuttingDown => error.ShuttingDown,
            error.QueueFull => error.Capacity,
        };
    }
    fn begin(self: *Lane, input: Input) Error!void {
        if (input.path_count > input.limits.max_files) return error.TooManyFiles;
        if (input.path_count == 0 or input.paths.len == 0) return error.InvalidInput;
        const job = try self.allocate(input.completion_id, input.file_store);
        errdefer self.release(.{ .job = job, .completion = undefined });
        if (input.reference) |ref| {
            job.reference_root = try self.allocator.dupe(u8, ref.root);
            job.reference_name = try self.allocator.dupe(u8, ref.display_name);
            job.open_reference = ref.open_fn;
            job.expected_size = ref.expected_size;
            job.in_place = ref.in_place and input.path_count == 1;
        }
        job.paths = try self.allocator.dupe(u8, input.paths);
        job.metadata = try self.allocator.alloc(attachment.ReceiveFile, input.path_count);
        job.sources = try self.allocator.alloc(attachment.store.Source, input.path_count);
        job.limits = input.limits;
        try self.enqueue(job);
    }
    /// Transfer the probed job and opened source handles into a copy job. The
    /// caller must not release Taken after this succeeds.
    fn continueCopy(self: *Lane, taken: Taken, files: []const attachment.store.File) Error!void {
        const job: *Job = @ptrCast(@alignCast(taken.job));
        if (job.phase != .probed or files.len != job.source_count) return error.InvalidInput;
        job.targets = try self.allocator.dupe(attachment.store.File, files);
        job.phase = .copied;
        try self.enqueue(job);
    }
    fn continueValidation(self: *Lane, taken: Taken) Error!void {
        const job: *Job = @ptrCast(@alignCast(taken.job));
        if (job.phase != .copied) return error.InvalidInput;
        job.phase = .validated;
        try self.enqueue(job);
    }
    fn beginFiles(self: *Lane, id: u64, store: *attachment.FileStore, phase: Phase, files: []const attachment.store.File, offset: usize, bytes: []const u8, writer: ?attachment.store.Writer) Error!void {
        if (phase == .probed or phase == .copied or files.len == 0 or bytes.len > 128 * 1024 or (phase == .written and (files.len != 1 or bytes.len == 0 or writer == null))) return error.InvalidInput;
        const job = try self.allocate(id, store);
        errdefer self.release(.{ .job = job, .completion = undefined });
        job.phase = phase;
        job.targets = try self.allocator.dupe(attachment.store.File, files);
        job.offset = offset;
        job.writer = writer;
        job.chunk = try self.allocator.dupe(u8, bytes);
        try self.enqueue(job);
    }
    fn cancel(self: *Lane, id: u64) void {
        self.lock();
        defer self.unlock();
        for (self.jobs) |slot| if (slot) |job| {
            if (job.completion_id == id) job.cancelled.store(true, .release);
        };
    }
    pub fn stopAdmission(self: *Lane) void {
        self.lock();
        defer self.unlock();
        self.accepting = false;
        for (self.jobs) |slot| if (slot) |job| {
            job.cancelled.store(true, .release);
        };
    }
    fn take(self: *Lane) ?Taken {
        self.lock();
        defer self.unlock();
        if (self.completion_count == 0) return null;
        const job = self.completions[self.head].?;
        self.completions[self.head] = null;
        self.head = (self.head + 1) % max_in_flight;
        self.completion_count -= 1;
        return .{ .job = job, .completion = .{ .completion_id = job.completion_id, .phase = job.phase, .rejection = job.rejection, .failure = job.failure, .cancelled = job.cancelled.load(.acquire), .files = job.metadata, .kept_in_place = job.kept_in_place } };
    }
    fn release(self: *Lane, taken: Taken) void {
        const job: *Job = @ptrCast(@alignCast(taken.job));
        self.lock();
        for (&self.jobs) |*slot| if (slot.* == job) {
            slot.* = null;
            break;
        };
        self.active_count -= 1;
        self.unlock();
        job.deinit();
    }
    pub fn deinit(self: *Lane) void {
        std.debug.assert(!self.accepting and self.active_count == 0 and self.completion_count == 0);
        self.allocator.destroy(self);
    }
    fn publish(self: *Lane, job: *Job) void {
        self.lock();
        self.completions[self.tail] = job;
        self.tail = (self.tail + 1) % max_in_flight;
        self.completion_count += 1;
        self.unlock();
        _ = self.notifier.wake_fn(self.notifier.context);
    }
    fn lock(self: *Lane) void {
        self.mutex.lockUncancelable(self.io);
    }
    fn unlock(self: *Lane) void {
        self.mutex.unlock(self.io);
    }
};

test "a source that cannot be read is recorded once with the system's error, and a cancelled add is not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &root);
    var store = try attachment.FileStore.init(std.testing.io, std.testing.allocator, root[0..len]);
    defer store.deinit();
    const missing = try std.fs.path.join(std.testing.allocator, &.{ root[0..len], "missing.txt" });
    defer std.testing.allocator.free(missing);
    const Queue = struct {
        pending: ?ExecutorJob = null,
        fn enqueue(context: *anyopaque, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.pending = job;
        }
        fn run(self: *@This()) void {
            const job = self.pending.?;
            self.pending = null;
            job.execute_fn(job.context);
        }
        fn wake(_: ?*anyopaque) bool {
            return true;
        }
    };
    const Results = struct {
        rejected: ?Rejection = null,
        cancelled: usize = 0,
        fn complete(context: *anyopaque, _: u64, result: Result) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (result) {
                .rejected => |reason| self.rejected = reason,
                .cancelled => self.cancelled += 1,
                .accepted, .ready => {},
            }
        }
    };
    var queue = Queue{};
    var results = Results{};
    const sink: Sink = .{ .context = &results, .complete_fn = Results.complete };
    const lane = try Lane.create(std.testing.io, std.testing.allocator, .{ .wake_fn = Queue.wake }, .{ .context = &queue, .enqueue_fn = Queue.enqueue });
    defer {
        lane.stopAdmission();
        lane.deinit();
    }
    var runtime = try attachment.Runtime.init(std.testing.allocator, .{ .max_files = 2, .max_display_name_bytes = 64, .max_file_bytes = 64, .max_staged_bytes = 128 }, &store, .{}, null);
    defer runtime.deinit();
    var records: log.testing.Records = .{ .only = .@"attachment.operation_failed" };
    runtime.log_sink = records.sink();

    const first = try runtime.beginPreparing();
    try lane.beginPreparedPaths(&runtime, 7, first, 1, missing);
    queue.run();
    lane.drainCompletions(&runtime, sink);
    try std.testing.expectEqual(@as(?Rejection, .read_failed), results.rejected);
    // The user cancels the next add before its worker opens anything.
    const second = try runtime.beginPreparing();
    try lane.beginPreparedPaths(&runtime, 8, second, 1, missing);
    try std.testing.expect(lane.cancelStaging(8));
    queue.run();
    lane.drainCompletions(&runtime, sink);
    try std.testing.expectEqual(@as(usize, 1), results.cancelled);

    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"attachment.operation_failed", .@"error", .{
        .operation = "add",
        .stage = "probe",
        .reason = "read_failed",
        .@"error" = "FileNotFound",
        .origin = "environment",
        .completion_id = 7,
        .batch_id = first,
        .path = .{
            .bytes = missing.len,
            .non_ascii = for (missing) |byte| {
                if (!std.ascii.isAscii(byte)) break true;
            } else false,
            .spaces = std.mem.indexOfScalar(u8, missing, ' ') != null,
            .location = "external",
            .over_limit = false,
        },
    });
}

test "path probe reserves before copy and cancellation joins the writer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source.zip", .data = "PK\x03\x04\x00\xffbinary" });
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &root);
    var store = try attachment.FileStore.init(std.testing.io, std.testing.allocator, root[0..len]);
    defer store.deinit();
    const path = try std.fs.path.join(std.testing.allocator, &.{ root[0..len], "source.zip" });
    defer std.testing.allocator.free(path);
    const Queue = struct {
        pending: ?ExecutorJob = null,
        fn enqueue(context: *anyopaque, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(self.pending == null);
            self.pending = job;
        }
        fn run(self: *@This()) void {
            const job = self.pending.?;
            self.pending = null;
            job.execute_fn(job.context);
        }
        fn wake(_: ?*anyopaque) bool {
            return true;
        }
    };
    var queue = Queue{};
    const lane = try Lane.create(std.testing.io, std.testing.allocator, .{ .wake_fn = Queue.wake }, .{ .context = &queue, .enqueue_fn = Queue.enqueue });
    defer {
        lane.stopAdmission();
        lane.deinit();
    }
    const limits: attachment.Limits = .{ .max_files = 2, .max_display_name_bytes = 64, .max_file_bytes = 64, .max_staged_bytes = 128 };
    try std.testing.expectError(error.TooManyFiles, lane.begin(.{ .completion_id = 1, .path_count = limits.max_files + 1, .paths = path, .limits = limits, .file_store = &store }));
    try std.testing.expectError(error.InvalidInput, lane.begin(.{ .completion_id = 1, .path_count = 0, .paths = path, .limits = limits, .file_store = &store }));
    try std.testing.expectError(error.InvalidInput, lane.begin(.{ .completion_id = 1, .path_count = 1, .paths = &.{}, .limits = limits, .file_store = &store }));
    try std.testing.expectEqual(@as(usize, 0), lane.active_count);
    try std.testing.expect(queue.pending == null);
    var runtime = try attachment.Runtime.init(std.testing.allocator, limits, &store, .{}, null);
    defer runtime.deinit();
    const id = try runtime.beginPreparing();
    try lane.begin(.{ .completion_id = 1, .path_count = 1, .paths = path, .limits = limits, .file_store = &store });
    queue.run();
    const probe = lane.take().?;
    try std.testing.expectEqual(Phase.probed, probe.completion.phase);
    try std.testing.expectEqual(@as(?Rejection, null), probe.completion.rejection);
    try std.testing.expectError(error.FileNotFound, store.root.openDir(std.testing.io, "0", .{}));
    try runtime.reservePrepared(id, probe.completion.files);
    var targets: [2]attachment.store.File = undefined;
    const files = try runtime.writeFiles(id, &targets);
    try lane.continueCopy(probe, files);
    lane.cancel(1);
    queue.run();
    const copied = lane.take().?;
    try std.testing.expect(copied.completion.cancelled);
    lane.release(copied);
    try std.testing.expect(try runtime.cancelReceiveChecked(id));
    try std.testing.expectEqual(@as(usize, 0), runtime.used_bytes);
    try std.testing.expectEqual(@as(usize, 0), lane.active_count);
    const next_id = try runtime.beginPreparing();
    try lane.begin(.{ .completion_id = 2, .path_count = 1, .paths = path, .limits = limits, .file_store = &store });
    queue.run();
    const next_probe = lane.take().?;
    try runtime.reservePrepared(next_id, next_probe.completion.files);
    const next_files = try runtime.writeFiles(next_id, &targets);
    try lane.continueCopy(next_probe, next_files);
    queue.run();
    const next_copy = lane.take().?;
    try std.testing.expectEqual(@as(?Rejection, null), next_copy.completion.rejection);
    try runtime.acknowledgeCopied(next_id);
    try lane.continueValidation(next_copy);
    queue.run();
    const validated = lane.take().?;
    try std.testing.expectEqual(@as(?Rejection, null), validated.completion.rejection);
    lane.release(validated);
    var output: [2]attachment.Descriptor = undefined;
    const ready = try runtime.finishValidated(next_id, &output);
    const original = try store.readAlloc(std.testing.allocator, runtime.slots[0].?.file);
    defer std.testing.allocator.free(original);
    try std.testing.expectEqualStrings("PK\x03\x04\x00\xffbinary", original);
    try std.testing.expect(runtime.release(ready[0].id));
}

test "one worker decode per image and turn; lane preserves original bytes and bounds transcoded pixels" {
    const Harness = struct {
        main: std.Thread.Id,
        turn: usize = 0,
        decode_turns: std.ArrayList(usize) = .empty,
        rendered: usize = 0,
        ready: usize = 0,
        passthrough_id: u64 = 0,
        rejection: ?Rejection = null,
        fn enqueue(context: *anyopaque, item: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            // Finish the worker before returning to the loop: exercise the
            // worst case for a drain that would take a second ready decode.
            const thread = std.Thread.spawn(.{}, execute, .{ self, item }) catch return error.QueueFull;
            thread.join();
        }
        fn execute(self: *@This(), item: ExecutorJob) void {
            std.debug.assert(std.Thread.getCurrentId() != self.main);
            const job: *Job = @ptrCast(@alignCast(item.context));
            item.execute_fn(item.context);
            if (job.phase == .rendered) {
                const work = job.image.?;
                // The worker decoded: a transcoded original is gone already.
                std.debug.assert(work.passthrough or work.original.len == 0);
                std.debug.assert(work.buffer.len == 0 and work.thumbnail.bytes.len != 0);
                std.debug.assert(work.model.len > 0 and work.model.len <= attachment.max_image_preview_bytes);
                if (!work.passthrough) {
                    const facts = @import("metawork_image_metadata").read(work.model) catch unreachable;
                    std.debug.assert(facts.format == .png and facts.size.pixels() < work.decoded.pixels());
                }
                self.rendered += 1;
            }
        }
        fn decode(context: ?*anyopaque, bytes: []const u8, buffer: []u8, budget: usize) anyerror!@import("metawork_image_pixels").Size {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expect(self.main != std.Thread.getCurrentId());
            try self.decode_turns.append(std.testing.allocator, self.turn);
            if (std.mem.eql(u8, bytes, attachment.testing.webp)) {
                try std.testing.expectEqual(@as(usize, 6), budget);
                return attachment.testing.decode(null, bytes, buffer, budget);
            }
            try std.testing.expectEqual(attachment.max_image_preview_pixels, budget);
            const size: @import("metawork_image_pixels").Size = .{ .width = 1000, .height = 500 };
            var random = std.Random.DefaultPrng.init(42);
            random.random().bytes(buffer[0 .. size.width * size.height * 4]);
            return size;
        }
        fn wake(_: ?*anyopaque) bool {
            return true;
        }
        fn complete(context: *anyopaque, _: u64, result: Result) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (result) {
                .ready => |files| {
                    self.ready = files.len;
                    self.passthrough_id = files[1].id;
                },
                .rejected => |reason| self.rejection = reason,
                else => {},
            }
        }
    };
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    var store = try attachment.FileStore.init(std.testing.io, allocator, root);
    defer store.deinit();
    var h: Harness = .{ .main = std.Thread.getCurrentId() };
    defer h.decode_turns.deinit(allocator);
    var rt = try attachment.Runtime.init(allocator, .{ .max_files = 3, .max_display_name_bytes = 32, .max_file_bytes = 1000, .max_staged_bytes = 3000 }, &store, .{ .context = &h, .decode_fn = Harness.decode }, null);
    defer rt.deinit();
    const lane = try Lane.create(std.testing.io, allocator, .{ .wake_fn = Harness.wake }, .{ .context = &h, .enqueue_fn = Harness.enqueue });
    defer {
        lane.stopAdmission();
        lane.finishShutdown(&rt);
        lane.deinit();
    }
    var jpeg = attachment.testing.jpeg.*;
    std.mem.writeInt(u16, jpeg[7..9], 3000, .big);
    std.mem.writeInt(u16, jpeg[9..11], 4000, .big);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "large.jpg", .data = &jpeg });
    const path = try std.fs.path.join(allocator, &.{ root, "large.jpg" });
    defer allocator.free(path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "small.webp", .data = attachment.testing.webp });
    const small = try std.fs.path.join(allocator, &.{ root, "small.webp" });
    defer allocator.free(small);
    const paths = try std.mem.join(allocator, "\n", &.{ path, small, path });
    defer allocator.free(paths);
    const id = try lane.prepareAdd(&rt);
    try lane.beginPreparedPaths(&rt, 1, id, 3, paths);
    while (lane.isActive() and h.turn < 20) {
        h.turn += 1;
        lane.drainCompletions(&rt, .{ .context = &h, .complete_fn = Harness.complete });
    }
    try std.testing.expectEqual(@as(usize, 3), h.ready);
    try std.testing.expectEqual(@as(usize, 3), h.rendered);
    try std.testing.expectEqual(@as(usize, 3), h.decode_turns.items.len);
    try std.testing.expect(h.decode_turns.items[0] < h.decode_turns.items[1]);
    try std.testing.expect(h.decode_turns.items[1] < h.decode_turns.items[2]);
    var parts: [1]attachment.BorrowedPart = undefined;
    var indices: [1]usize = undefined;
    var borrowed = try rt.borrow(&.{h.passthrough_id}, &parts, &indices, 1);
    try std.testing.expectEqual(attachment.Format.webp, parts[0].image.format);
    try std.testing.expectEqualSlices(u8, attachment.testing.webp, parts[0].image.bytes);
    borrowed.consume();

    // Invalidate a batch after its render job finishes but before its result
    // is installed. There is no candidate left for the lane to clean up.
    const stale = try lane.prepareAdd(&rt);
    try lane.beginPreparedPaths(&rt, 2, stale, 1, small);
    const sink: Sink = .{ .context = &h, .complete_fn = Harness.complete };
    lane.drainCompletions(&rt, sink);
    try std.testing.expect(try rt.cancelReceiveChecked(stale));
    lane.drainCompletions(&rt, sink);
    try std.testing.expectEqual(Rejection.stale_transfer, h.rejection.?);
}
