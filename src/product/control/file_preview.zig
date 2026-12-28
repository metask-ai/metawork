const std = @import("std");
const no_follow_file = @import("no_follow_file");
const builtin = @import("builtin");
const audio_format = @import("metawork_audio_format");
const image_metadata = @import("metawork_image_metadata");
const image_pixels = @import("metawork_image_pixels");
const image_encode = @import("metawork_image_encode");
const file_target = @import("product_control_file_target");
const fs = @import("metawork_fs_contract");

pub const max_in_flight: usize = 8;
pub const worker_count: usize = 2;
/// The WebView limits an original is delivered within. An image past any of
/// them is shown through a version the Host fits within `fitted`.
pub const max_image_source_bytes = 10 * 1024 * 1024;
pub const max_image_slots: usize = 2;
pub const max_image_held_bytes: usize = max_image_slots * max_image_source_bytes;
pub const max_image_pixels: u64 = 4096 * 4096;
pub const max_image_side: u32 = 8192;
/// Past these an image is never decoded: it is a file, with a reason. The
/// side and pixel limits are what its header declares.
pub const max_derive_source_bytes: usize = 64 * 1024 * 1024;
pub const max_derive_side: u32 = 16384;
pub const max_derive_pixels: u64 = 100_000_000;
/// What the lane's derivations hold at once: the sources they read, and the
/// pixels the platform decodes them into. Past either a request is busy.
pub const max_derive_held_source_bytes: usize = 64 * 1024 * 1024;
pub const max_derive_buffer_bytes: usize = 40 * 1024 * 1024;

/// How large a derived image may be, and how it is encoded: as JPEG at
/// `jpeg_quality` when no pixel is transparent, as PNG otherwise, shrunk
/// further until the bytes fit.
pub const Derivation = struct {
    max_side: u32,
    max_pixels: u32,
    max_bytes: usize,
    jpeg_quality: u8,
};
/// What a Workspace image shows in a reply, a list row or a viewer's strip:
/// twice the largest place it is drawn at, 480 by 360 CSS pixels.
pub const reduced: Derivation = .{ .max_side = 1024, .max_pixels = 1_048_576, .max_bytes = 384 * 1024, .jpeg_quality = 85 };
/// What a viewer shows for an original past the WebView limits: the area of
/// 3840 by 2160, within the original-image budget it is delivered under.
pub const fitted: Derivation = .{ .max_side = 4096, .max_pixels = 8_294_400, .max_bytes = max_image_source_bytes, .jpeg_quality = 90 };

comptime {
    // One answer carries a whole reduced image as Base64 inside the SDK's
    // 1 MiB asynchronous response; the decode buffers must hold one fit.
    if (std.base64.standard.Encoder.calcSize(reduced.max_bytes) > 768 * 1024 or
        fitted.max_pixels * 4 > max_derive_buffer_bytes or
        max_derive_source_bytes > max_derive_held_source_bytes)
        @compileError("derivation limits no longer fit the lane's budgets");
}
pub const min_video_bytes: u64 = 16;
pub const max_video_bytes: u64 = 64 * 1024 * 1024;
pub const max_audio_bytes: u64 = 64 * 1024 * 1024;
pub const max_document_bytes: u64 = 64 * 1024 * 1024;
/// Video and audio files handed over to be played at once.
pub const max_playbacks: usize = 4;
pub const max_media_slots: usize = max_image_slots + 1 + max_playbacks;
/// A file handed over to be played keeps its job, beside those in flight.
const max_jobs: usize = max_in_flight + max_playbacks;

/// Where the content a preview hands over is written for the interface to load:
/// a private directory of MetaWork's own. A copy is of the bytes that were
/// read, whatever becomes of the file, and lives until its preview is
/// released.
pub const Copies = struct {
    files: fs.Files,
    dir: std.Io.Dir,
    /// The absolute path of `dir`.
    path: []const u8,

    pub const prefix: fs.Prefix = .init("preview");
};

/// One copy, as it was written.
pub const Copy = struct {
    name: fs.TempName,
    size_bytes: usize,
    /// Of the content alone: two copies of the same content have the same.
    version: u64,
};
/// What a read is of. A Workspace file carries the identity the Renderer
/// addressed it with, which the owner resolves again before it delivers
/// anything. `draft_attachment` and `task_attachment` are both Product-owned
/// store reads: no Workspace is involved, so their authority is the
/// attachment's own identity, not a Workspace id/epoch/root. They differ in
/// which identity that is -- a staged draft, or a message a Task accepted.
pub const Subject = union(enum) {
    file: file_target.Target,
    directory: file_target.Target.Workspace,
    draft_attachment: u64,
    task_attachment: u64,

    /// Whether this reads the Product-owned attachment store rather than a
    /// Workspace, which decides both path handling and that the bytes must
    /// still be the image staging classified.
    fn storeOwned(self: Subject) bool {
        return self == .draft_attachment or self == .task_attachment;
    }

    /// Only an identity the reply plays in place is read as a video. A path
    /// in the file tree or a plain link shows one the way it shows any file it
    /// cannot show.
    fn video(self: Subject, _: file_target.Location) VideoRule {
        return switch (self) {
            .file => |target| if (target == .output) .recognized else .none,
            .directory, .draft_attachment, .task_attachment => .none,
        };
    }

    fn clone(self: Subject, allocator: std.mem.Allocator) std.mem.Allocator.Error!Subject {
        return switch (self) {
            .file => |target| .{ .file = try target.clone(allocator) },
            .directory => |value| .{ .directory = try value.clone(allocator) },
            .draft_attachment, .task_attachment => self,
        };
    }

    fn free(self: Subject, allocator: std.mem.Allocator) void {
        switch (self) {
            .file => |target| target.free(allocator),
            .directory => |value| value.free(allocator),
            .draft_attachment, .task_attachment => {},
        }
    }
};
pub const max_directory_entries = 512;
pub const DirectoryEntry = struct { name: []const u8, kind: enum { file, directory } };

pub fn validWorkspacePath(path: []const u8, allow_root: bool) bool {
    if (path.len == 0) return allow_root;
    if (path.len > file_target.max_path_bytes or !std.unicode.utf8ValidateSlice(path)) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > 64 or part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |byte| if (byte < 0x20 or byte == 0x7f or byte == '\\' or byte == ':') return false;
    }
    return true;
}

pub fn openWorkspaceDirectory(io: std.Io, root: std.Io.Dir, path: []const u8) !std.Io.Dir {
    if (!validWorkspacePath(path, true)) return error.AccessDenied;
    if ((try root.stat(io)).kind != .directory) return error.AccessDenied;
    var current = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    errdefer current.close(io);
    if ((try current.stat(io)).kind != .directory) return error.AccessDenied;
    if (path.len != 0) {
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            const next = try current.openDir(io, part, .{ .iterate = true, .follow_symlinks = false });
            const stat = next.stat(io) catch |err| {
                next.close(io);
                return err;
            };
            if (stat.kind != .directory) {
                next.close(io);
                return error.AccessDenied;
            }
            current.close(io);
            current = next;
        }
    }
    return current;
}

pub const State = enum {
    ready,
    busy,
    stale_security,
    missing,
    restricted,
    unsupported,
    image_limit,
    animated_image,
    /// An Office document larger than is handed over.
    document_limit,
    changing,
    /// As many files are handed over to be played as may be at once.
    capacity,
    failed,
};

/// Where a read stopped short: opening the Workspace root, opening the
/// file or directory, its metadata, reading it, holding its bytes, listing
/// a directory, encoding what was derived from it, or writing its copy.
pub const Stage = enum { open_root, open, stat, read, allocate, list, encode, copy };

/// The stage and error behind a `failed` or `restricted` read, for the
/// owner's one record of it. A read that was cancelled or ran out of time
/// has none.
pub const Failure = struct { stage: Stage, err: anyerror };

/// Delivering a preview and describing the same file are one read and one
/// judgement. Describing keeps what was found and none of the bytes. A
/// thumbnail is the reduced image derived from that same read.
pub const Mode = enum { deliver, describe, thumbnail };

/// What a file is, by the content it holds right now. `previewable` is whether
/// a Workspace preview of it would show anything; an image and audio always do,
/// and a video is played where it is. An Office document that is not too large
/// counts as one that would: only drawing it tells whether it is damaged.
pub const Description = struct {
    size_bytes: u64,
    kind: union(enum) {
        image: struct { width: u32, height: u32 },
        video,
        audio,
        file: struct { previewable: bool },
    },
};

pub const Input = struct {
    mode: Mode = .deliver,
    subject: Subject,
    /// Frozen at admission. A store-owned subject has no Workspace id or epoch.
    location: file_target.Location,
    completion_id: u64,
    max_bytes: usize,
    max_lines: usize,
    max_line_bytes: usize,
};

pub const Completion = struct {
    mode: Mode = .deliver,
    subject: Subject,
    location: file_target.Location,
    /// Of a `describe` whose state is ready, and only of that.
    description: ?Description = null,
    /// The content is an MP4 to be played, not an image or text.
    video: bool = false,
    /// The content is audio of this format to be played.
    audio: ?audio_format.Format = null,
    /// The content is an Office document the interface draws.
    document: ?Document = null,
    entries: []const DirectoryEntry = &.{},
    completion_id: u64,
    state: State,
    failure: ?Failure = null,
    content: []const u8,
    image_info: ?image_metadata.Metadata = null,
    /// `content` is an image the Host derived, not the file's own bytes.
    derived: ?Derived = null,
    truncated: bool,
    /// The copy was asked for, and `state` is what became of it. The content
    /// itself is gone.
    copied: bool = false,
    copy: ?Copy = null,
};

/// What a derivation made: its size and format, and the size the original
/// is shown at, upright.
pub const Derived = struct {
    size: image_pixels.Size,
    format: image_metadata.Format,
    source: image_pixels.Size,
};

pub const Taken = struct {
    job: *anyopaque,
    completion: Completion,
};

pub const Notifier = struct {
    context: ?*anyopaque = null,
    wake_fn: *const fn (?*anyopaque) bool,
};

pub const Error = error{
    ShuttingDown,
    Capacity,
} || std.mem.Allocator.Error;

pub const ExecutorJob = struct {
    identity: *anyopaque,
    context: *anyopaque,
    execute_fn: *const fn (*anyopaque) void,
    cancel_fn: *const fn (*anyopaque) void,
};

/// Narrow queue capability. File Preview owns its jobs and completion lane,
/// but never receives the concrete Product Control executor.
pub const Executor = struct {
    context: *anyopaque,
    enqueue_fn: *const fn (*anyopaque, ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void,

    fn enqueue(self: Executor, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
        return self.enqueue_fn(self.context, job);
    }
};

/// How an MP4 is recognized for a subject: by its content, for an output.
const VideoRule = enum { none, recognized };

/// The major brands of an MP4 a video element plays. HEIC, AVIF, QuickTime and
/// M4A open with the same box, so the box alone says nothing.
const video_brands = [_]*const [4]u8{ "isom", "iso2", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "M4V ", "dash", "MSNV" };

const HeaderKind = enum { image, image_limit, animated_image, video, audio, unsupported, text };

/// The one decision about which way a file is read, from its first bytes and
/// its size. What those bytes promise is checked when the whole file is read.
fn classifyHeader(header: []const u8, size: u64, video: VideoRule) HeaderKind {
    const boxed = header.len >= min_video_bytes and size <= max_video_bytes and std.mem.eql(u8, header[4..8], "ftyp");
    switch (video) {
        .none => {},
        .recognized => if (boxed) for (video_brands) |brand| {
            if (std.mem.eql(u8, header[8..12], brand)) return .video;
        },
    }
    if (header.len >= 21 and std.mem.eql(u8, header[0..4], "RIFF") and std.mem.eql(u8, header[8..16], "WEBPVP8X") and header[20] & 2 != 0)
        return .animated_image;
    // Every identity plays audio in place; unlike a video, it needs no more
    // room than a line.
    if (size <= max_audio_bytes and audio_format.recognize(header) != null) return .audio;
    if (isImage(header)) return if (size > max_derive_source_bytes) .image_limit else .image;
    return .text;
}

/// What an output is, from its first bytes and its size: the same reading a
/// reply's output gets when it is shown. The one rule; the file check and the
/// preview both ask it. An animated image is a file.
pub const OutputKind = enum { image, video, audio, file };

pub fn outputKind(header: []const u8, size: u64) OutputKind {
    return switch (classifyHeader(header, size, .recognized)) {
        .image, .image_limit => .image,
        .video => .video,
        .audio => .audio,
        .animated_image, .unsupported, .text => .file,
    };
}

test "an output's kind follows its content, never its name" {
    try std.testing.expectEqual(OutputKind.image, outputKind("\x89PNG\r\n\x1a\n", 8));
    try std.testing.expectEqual(OutputKind.image, outputKind("\xff\xd8\xff\xe0", max_image_source_bytes + 1));
    try std.testing.expectEqual(OutputKind.image, outputKind("RIFF\x00\x00\x00\x00WEBPVP8 ", 16));
    try std.testing.expectEqual(OutputKind.file, outputKind("RIFF\x00\x00\x00\x00WEBPVP8X\x00\x00\x00\x00\x02", 32));
    const mp4 = "\x00\x00\x00\x18ftypisom\x00\x00\x02\x00";
    try std.testing.expectEqual(OutputKind.video, outputKind(mp4, 1024));
    try std.testing.expectEqual(OutputKind.file, outputKind(mp4, max_video_bytes + 1));
    try std.testing.expectEqual(OutputKind.file, outputKind("\x00\x00\x00\x18ftypheic\x00\x00\x00\x00", 1024));
    try std.testing.expectEqual(OutputKind.file, outputKind("PK\x03\x04", 4096));
    for ([_][]const u8{ test_mp3, test_wav, test_m4a, test_flac }) |audio| {
        try std.testing.expectEqual(OutputKind.audio, outputKind(audio, max_audio_bytes));
        try std.testing.expectEqual(OutputKind.file, outputKind(audio, max_audio_bytes + 1));
    }
    try std.testing.expectEqual(OutputKind.file, outputKind("OggS\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00", 4096));
    try std.testing.expectEqual(OutputKind.file, outputKind("", 0));
}

const test_mp3 = "ID3\x04\x00\x00\x00\x00\x00\x00\xff\xfb\x90\x64 and the rest";
const test_wav = "RIFF\x24\x00\x00\x00WAVEfmt \x10\x00\x00\x00 and the rest";
const test_m4a = "\x00\x00\x00\x20ftypM4A \x00\x00\x02\x00M4A mp42 and the rest";
const test_flac = "fLaC\x00\x00\x00\x22\x10\x00\x10\x00 and the rest";

/// An Office document the interface draws, macro-enabled ones included: no
/// macro ever runs.
pub const Document = enum {
    word,
    excel,
    powerpoint,

    /// Named as one, and either a ZIP package or the compound file an
    /// encrypted one comes in. Whether it holds what it is named after is for
    /// the interface to find out: nothing is unpacked here.
    pub fn recognize(path: []const u8, header: []const u8) ?Document {
        if (!std.mem.startsWith(u8, header, "PK\x03\x04") and
            !std.mem.startsWith(u8, header, "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1")) return null;
        const extension = std.fs.path.extension(path);
        for ([_]struct { []const u8, Document }{
            .{ ".docx", .word },       .{ ".docm", .word },
            .{ ".xlsx", .excel },      .{ ".xlsm", .excel },
            .{ ".pptx", .powerpoint }, .{ ".pptm", .powerpoint },
        }) |entry| if (std.ascii.eqlIgnoreCase(extension, entry[0])) return entry[1];
        return null;
    }

    pub fn mediaType(self: Document) []const u8 {
        return switch (self) {
            .word => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            .excel => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            .powerpoint => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        };
    }
};

fn isImage(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n") or std.mem.startsWith(u8, bytes, "\xff\xd8\xff") or
        (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP"));
}

const Job = struct {
    mode: Mode,
    subject: Subject,
    location: file_target.Location,
    entries: [max_directory_entries]DirectoryEntry = undefined,
    entry_count: usize = 0,
    lane: *Lane,
    completion_id: u64,
    max_bytes: usize,
    max_lines: usize,
    max_line_bytes: usize,
    image_info: ?image_metadata.Metadata = null,
    derived: ?Derived = null,
    /// Held under the original-image budget: an original to deliver, or a
    /// fit that is delivered in its place.
    reserved_image_bytes: usize = 0,
    /// Held under the derivation budget: a source read only to judge it or
    /// derive from it.
    reserved_source_bytes: usize = 0,
    reserved_whole: bool = false,
    video: bool = false,
    audio: ?audio_format.Format = null,
    document: ?Document = null,
    size_bytes: u64 = 0,
    description: ?Description = null,
    copying: bool = false,
    staged: ?fs.Staged = null,
    copy_bytes: usize = 0,
    copy_version: u64 = 0,
    /// Counted among the files handed over to be played, from before its copy
    /// is written.
    held_playback: bool = false,
    /// Handed over to be played: no longer in flight, and without a deadline.
    settled: bool = false,
    cancelled: std.atomic.Value(bool) = .init(false),
    created_at: std.Io.Timestamp,
    state: State = .failed,
    failure: ?Failure = null,
    buffer: []u8 = &.{},
    content: []const u8 = &.{},
    truncated: bool = false,

    fn execute(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        if (self.copying) {
            self.writeCopy();
            self.lane.publish(self);
            return;
        }
        self.readWithRetry();
        if (self.mode == .describe) self.describe();
        if (self.cancelled.load(.acquire)) {
            self.clearContent();
            self.description = null;
            self.state = .failed;
            self.failure = null;
        }
        self.lane.publish(self);
    }

    /// Ends this read in `state` because `stage` returned `err`.
    fn fail(self: *Job, state: State, stage: Stage, err: anyerror) ReadOutcome {
        self.state = state;
        self.failure = .{ .stage = stage, .err = err };
        return .completed;
    }

    /// Turns the outcome of the read every preview makes into what was found,
    /// and gives up its bytes and its slot on the worker.
    fn describe(self: *Job) void {
        self.description = switch (self.state) {
            .ready => .{ .size_bytes = self.size_bytes, .kind = if (self.video)
                .video
            else if (self.audio != null)
                .audio
            else if (self.image_info) |info|
                .{ .image = .{ .width = info.size.width, .height = info.size.height } }
            else
                .{ .file = .{ .previewable = true } } },
            .unsupported, .image_limit, .animated_image, .document_limit => .{ .size_bytes = self.size_bytes, .kind = .{ .file = .{ .previewable = false } } },
            .busy, .stale_security, .missing, .restricted, .changing, .capacity, .failed => null,
        };
        if (self.description != null) self.state = .ready;
        self.clearContent();
    }

    /// Writes the content it holds as a copy and gives the content up. The
    /// place it takes among the originals, or the played, stays its own; a
    /// document has none but the one it was read in, and keeps that.
    fn writeCopy(self: *Job) void {
        self.state = .failed;
        self.failure = null;
        const copies = self.lane.copies.?;
        if (self.stageCopy(copies)) |staged| {
            self.staged = staged;
            self.state = .ready;
        } else |err| if (err != error.Cancelled) {
            self.failure = .{ .stage = .copy, .err = err };
        }
        if (self.buffer.len != 0) wipe(self.lane.allocator, self.buffer);
        self.buffer = &.{};
        self.content = &.{};
        if (self.reserved_whole and self.document == null) {
            self.lane.releaseWhole();
            self.reserved_whole = false;
        }
    }

    fn stageCopy(self: *Job, copies: Copies) !fs.Staged {
        const io = self.lane.io;
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        var staged = try copies.files.stage(io, copies.dir, Copies.prefix, null);
        errdefer copies.files.discard(io, &staged);
        var written: usize = 0;
        while (written < self.content.len) {
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            const amount = @min(self.content.len - written, 4 * 1024 * 1024);
            try staged.file.writePositionalAll(io, self.content[written..][0..amount], written);
            written += amount;
        }
        self.copy_bytes = written;
        self.copy_version = std.hash.XxHash3.hash(0, self.content);
        return staged;
    }

    fn cancel(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        self.cancelled.store(true, .release);
        self.state = .failed;
        self.failure = null;
        self.lane.publish(self);
    }

    fn readWithRetry(self: *Job) void {
        var attempt: u8 = 0;
        while (attempt < 2) : (attempt += 1) {
            const outcome = self.readOnce();
            switch (outcome) {
                .completed => return,
                .changed => {
                    self.clearContent();
                    if (attempt == 1) {
                        self.state = .changing;
                        return;
                    }
                },
            }
        }
        unreachable;
    }

    const ReadOutcome = enum { completed, changed };

    fn readOnce(self: *Job) ReadOutcome {
        self.failure = null;
        if (self.cancelled.load(.acquire)) {
            self.state = .failed;
            return .completed;
        }
        var root = std.Io.Dir.openDirAbsolute(self.lane.io, self.location.root, .{
            .access_sub_paths = true,
            .follow_symlinks = false,
        }) catch |err| return self.fail(.restricted, .open_root, err);
        defer root.close(self.lane.io);
        if (self.subject == .directory) return self.readDirectory(root);
        // Every file is reached one component at a time, so no link in the
        // middle leads elsewhere.
        const path = self.location.relative;
        if (!validWorkspacePath(path, false)) {
            self.state = .restricted;
            return .completed;
        }
        const split = std.mem.lastIndexOfScalar(u8, path, '/');
        var parent = openWorkspaceDirectory(self.lane.io, root, if (split) |index| path[0..index] else "") catch |err|
            return self.fail(openFailure(err), .open, err);
        defer parent.close(self.lane.io);
        const name = path[if (split) |index| index + 1 else 0..];
        // Opening a pipe waits for whoever writes to it and would hold this
        // worker. No Windows directory holds one.
        if (builtin.os.tag != .windows) {
            const named = parent.statFile(self.lane.io, name, .{ .follow_symlinks = false }) catch |err|
                return self.fail(openFailure(err), .open, err);
            switch (named.kind) {
                .file => {},
                .directory, .sym_link => {
                    self.state = .restricted;
                    return .completed;
                },
                else => return self.notRegular(),
            }
        }
        const file = no_follow_file.open(parent, self.lane.io, name, .{
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) catch |err| return self.fail(openFailure(err), .open, err);
        defer file.close(self.lane.io);

        const before = file.stat(self.lane.io) catch |err| return self.fail(.failed, .stat, err);
        if (before.kind != .file) return self.notRegular();
        self.size_bytes = before.size;
        var header: [30]u8 = undefined;
        const header_len: usize = @intCast(@min(before.size, header.len));
        const header_read = file.readPositionalAll(self.lane.io, header[0..header_len], 0) catch |err|
            return self.fail(.failed, .read, err);
        const kind = classifyHeader(header[0..header_read], before.size, self.subject.video(self.location));
        // A thumbnail is only ever of an image; any other file has none.
        if (self.mode == .thumbnail and kind != .image and kind != .image_limit and kind != .animated_image) {
            self.state = .unsupported;
            return .completed;
        }
        switch (kind) {
            .image => {},
            .text, .audio => if (self.subject.storeOwned()) {
                // An attachment original was classified as an image when it was
                // staged. If it no longer looks like one it has changed
                // underneath us, and this source must never fall through to
                // the text body path.
                self.state = .unsupported;
                return .completed;
            } else if (kind == .audio) {
                self.audio = audio_format.recognize(header[0..header_read]).?;
            },
            .video => self.video = true,
            .unsupported => {
                self.state = .unsupported;
                return .completed;
            },
            .animated_image => {
                self.state = .animated_image;
                return .completed;
            },
            .image_limit => {
                self.state = .image_limit;
                return .completed;
            },
        }
        // An attachment is only ever an image here.
        if (kind == .text and self.subject == .file) self.document = Document.recognize(path, header[0..header_read]);
        if (self.document != null and before.size > max_document_bytes) {
            self.state = .document_limit;
            return .completed;
        }
        const played = self.video or self.audio != null;
        const whole = played or self.document != null;
        if (whole) {
            // The header is all there is to say about one without playing or
            // drawing it, so describing one takes no slot and reads none.
            if (self.mode == .describe) {
                self.state = .ready;
                return .completed;
            }
            if (!self.lane.reserveWhole()) {
                self.state = .busy;
                return .completed;
            }
            self.reserved_whole = true;
        }
        const image = kind == .image;
        const wanted: usize = @intCast(if (image or whole) before.size else @min(before.size, self.max_bytes));
        if (image) {
            // A delivery that may hand this very original over holds it under
            // the original budget from the start. Any other read of an image
            // holds its source only while it is judged or derived from.
            const original = self.mode == .deliver and wanted <= max_image_source_bytes;
            if (!(if (original) self.lane.reserveImage(wanted) else self.lane.reserveSource(wanted))) {
                self.state = .busy;
                return .completed;
            }
            if (original) self.reserved_image_bytes = wanted else self.reserved_source_bytes = wanted;
        }
        if (wanted == 0) {
            const after = file.stat(self.lane.io) catch |err| return self.fail(.failed, .stat, err);
            if (metadataChanged(before, after)) return .changed;
            self.state = .ready;
            self.content = &.{};
            self.truncated = before.size > self.max_bytes;
            return .completed;
        }
        const bytes = self.lane.allocator.alloc(u8, wanted) catch |err| return self.fail(.failed, .allocate, err);
        self.buffer = bytes;
        self.content = bytes;
        var read: usize = 0;
        while (read < wanted) {
            if (self.cancelled.load(.acquire)) {
                self.clearContent();
                self.state = .failed;
                return .completed;
            }
            const amount = @min(wanted - read, 64 * 1024);
            const count = file.readPositionalAll(self.lane.io, bytes[read..][0..amount], read) catch |err| {
                self.clearContent();
                return self.fail(.failed, .read, err);
            };
            read += count;
            if (count != amount) break;
        }
        const after = file.stat(self.lane.io) catch |err| {
            self.clearContent();
            return self.fail(.failed, .stat, err);
        };
        if (read != wanted or metadataChanged(before, after)) return .changed;

        if (played) {
            if (if (self.video) !std.mem.eql(u8, bytes[4..8], "ftyp") else audio_format.recognize(bytes) != self.audio) return .changed;
            self.state = .ready;
            return .completed;
        }
        if (self.document) |document| {
            if (Document.recognize(path, bytes) != document) return .changed;
            self.state = .ready;
            return .completed;
        }
        if (image) {
            const info = image_metadata.read(bytes) catch {
                self.clearContent();
                self.state = .unsupported;
                return .completed;
            };
            if (info.animated) {
                self.clearContent();
                self.state = .animated_image;
                return .completed;
            }
            if (info.size.width > max_derive_side or info.size.height > max_derive_side or info.size.pixels() > max_derive_pixels) {
                self.clearContent();
                self.state = .image_limit;
                return .completed;
            }
            self.image_info = info;
            const within = bytes.len <= max_image_source_bytes and info.size.width <= max_image_side and
                info.size.height <= max_image_side and info.size.pixels() <= max_image_pixels;
            switch (self.mode) {
                .describe => {},
                .deliver => if (!within) return self.derive(fitted),
                .thumbnail => return self.derive(reduced),
            }
            self.state = .ready;
            return .completed;
        }
        var visible = trimIncompleteUtf8Tail(bytes);
        if (!std.unicode.utf8ValidateSlice(visible) or containsUnsafeControl(visible)) {
            self.clearContent();
            self.state = .unsupported;
            return .completed;
        }
        const cutoff = boundedCutoff(visible, self.max_lines, self.max_line_bytes);
        if (cutoff < visible.len) visible = trimIncompleteUtf8Tail(visible[0..cutoff]);
        self.content = bytes[0..visible.len];
        self.truncated = before.size > self.max_bytes or visible.len < wanted;
        self.state = .ready;
        return .completed;
    }

    /// Replaces the source just read with an image derived from it within
    /// `spec`. The platform decodes straight down to the size asked for, so
    /// no buffer ever holds the original's full pixels. The source is given
    /// back before encoding. A delivery's derived image takes the original's
    /// budget, since it is what will be handed over.
    fn derive(self: *Job, spec: Derivation) ReadOutcome {
        const info = self.image_info.?;
        const source = upright(info);
        const budget: usize = @intCast(source.limitSide(spec.max_side).fit(spec.max_pixels).pixels());
        const buffer_bytes = budget * 4;
        if (!self.lane.reserveBuffer(buffer_bytes)) {
            self.clearContent();
            self.state = .busy;
            return .completed;
        }
        defer self.lane.releaseBuffer(buffer_bytes);
        const pixels = self.lane.allocator.alloc(u8, buffer_bytes) catch |err| {
            self.clearContent();
            return self.fail(.failed, .allocate, err);
        };
        defer wipe(self.lane.allocator, pixels);
        const decoded = self.lane.decoder.decode(self.content, pixels, budget) catch {
            // Bytes the platform cannot decode show nothing in place.
            self.clearContent();
            self.state = .unsupported;
            return .completed;
        };
        self.dropSource();
        if (self.cancelled.load(.acquire)) {
            self.clearContent();
            self.state = .failed;
            return .completed;
        }
        const image = image_pixels.Image.init(pixels[0..@intCast(decoded.pixels() * 4)], decoded) catch {
            self.clearContent();
            self.state = .unsupported;
            return .completed;
        };
        const options: image_encode.Options = if (image.isOpaque()) .{ .jpeg = .{ .quality = spec.jpeg_quality } } else .{ .png = .{} };
        const encoded = image_encode.encodeBounded(self.lane.allocator, image, decoded.limitSide(spec.max_side).fit(spec.max_pixels), spec.max_bytes, options) catch |err| {
            self.clearContent();
            return self.fail(.failed, .encode, err);
        };
        if (self.mode == .deliver) {
            if (!self.lane.reserveImage(encoded.bytes.len)) {
                wipe(self.lane.allocator, encoded.bytes);
                self.clearContent();
                self.state = .busy;
                return .completed;
            }
            self.reserved_image_bytes = encoded.bytes.len;
        }
        self.buffer = encoded.bytes;
        self.content = encoded.bytes;
        self.derived = .{ .size = encoded.size, .format = switch (options) {
            .png => .png,
            .jpeg => .jpeg,
        }, .source = source };
        self.state = .ready;
        return .completed;
    }

    /// Wipes and frees the source bytes and gives back whatever budget held
    /// them, leaving what was learned of them.
    fn dropSource(self: *Job) void {
        if (self.buffer.len != 0) wipe(self.lane.allocator, self.buffer);
        self.buffer = &.{};
        self.content = &.{};
        if (self.reserved_image_bytes != 0) self.lane.releaseImage(self.reserved_image_bytes);
        self.reserved_image_bytes = 0;
        if (self.reserved_source_bytes != 0) self.lane.releaseSource(self.reserved_source_bytes);
        self.reserved_source_bytes = 0;
    }

    fn openFailure(err: anyerror) State {
        return switch (err) {
            error.FileNotFound, error.NotDir => .missing,
            else => .restricted,
        };
    }

    /// It has no size and no content to describe.
    fn notRegular(self: *Job) ReadOutcome {
        self.state = if (self.mode == .describe) .restricted else .unsupported;
        return .completed;
    }

    fn readDirectory(self: *Job, root: std.Io.Dir) ReadOutcome {
        var directory = openWorkspaceDirectory(self.lane.io, root, self.location.relative) catch |err|
            return self.fail(openFailure(err), .open, err);
        defer directory.close(self.lane.io);
        var iterator = directory.iterate();
        var visited: usize = 0;
        var bytes: usize = 0;
        while (iterator.next(self.lane.io) catch |err| return self.fail(.failed, .list, err)) |entry| {
            if (self.cancelled.load(.acquire)) {
                self.state = .failed;
                return .completed;
            }
            visited += 1;
            if (visited > 4096 or self.entry_count == max_directory_entries or bytes + entry.name.len > 64 * 1024) {
                self.truncated = true;
                break;
            }
            if ((entry.kind != .file and entry.kind != .directory) or !validWorkspacePath(entry.name, false) or std.mem.indexOfScalar(u8, entry.name, '/') != null) continue;
            const name = self.lane.allocator.dupe(u8, entry.name) catch |err| return self.fail(.failed, .allocate, err);
            self.entries[self.entry_count] = .{ .name = name, .kind = if (entry.kind == .directory) .directory else .file };
            self.entry_count += 1;
            bytes += name.len;
        }
        self.state = .ready;
        return .completed;
    }

    fn clearContent(self: *Job) void {
        for (self.entries[0..self.entry_count]) |entry| {
            const name: []u8 = @constCast(entry.name);
            std.crypto.secureZero(u8, name);
            self.lane.allocator.free(name);
        }
        self.entry_count = 0;
        self.dropSource();
        self.truncated = false;
        self.image_info = null;
        self.derived = null;
        self.video = false;
        self.audio = null;
        self.document = null;
        if (self.reserved_whole) self.lane.releaseWhole();
        self.reserved_whole = false;
    }

    fn deinit(self: *Job) void {
        self.clearContent();
        if (self.staged) |*staged| self.lane.copies.?.files.discard(self.lane.io, staged);
        if (self.held_playback) self.lane.releaseHeldPlayback();
        self.location.free(self.lane.allocator);
        self.subject.free(self.lane.allocator);
        self.lane.allocator.destroy(self);
    }
};

pub const Lane = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    notifier: Notifier,
    executor: Executor,
    mutex: std.Io.Mutex = .init,
    completions: [max_jobs]?*Job = @splat(null),
    completion_head: usize = 0,
    completion_tail: usize = 0,
    completion_count: usize = 0,
    /// Every job there is, and those of them handed over to be played.
    active_count: usize = 0,
    settled_count: usize = 0,
    accepting: bool = true,
    jobs: [max_jobs]?*Job = @splat(null),
    image_count: usize = 0,
    image_bytes: usize = 0,
    /// One video, audio file or document is held whole at a time. A document's
    /// place is kept until its preview is released, so that those handed over
    /// never outnumber the slots there are for them.
    whole_reserved: bool = false,
    held_playbacks: usize = 0,
    /// Null where it could not be opened: no image, video or audio is handed
    /// over then.
    copies: ?Copies = null,
    /// The platform decoder, called on the lane's workers.
    decoder: image_pixels.Decoder,
    source_bytes: usize = 0,
    buffer_bytes: usize = 0,

    pub fn create(
        io: std.Io,
        allocator: std.mem.Allocator,
        notifier: Notifier,
        executor: Executor,
        decoder: image_pixels.Decoder,
    ) std.mem.Allocator.Error!*Lane {
        const self = try allocator.create(Lane);
        errdefer allocator.destroy(self);
        self.* = .{
            .io = io,
            .allocator = allocator,
            .notifier = notifier,
            .executor = executor,
            .decoder = decoder,
        };
        return self;
    }

    pub fn begin(self: *Lane, input: Input) Error!void {
        self.lock();
        if (!self.accepting) {
            self.unlock();
            return error.ShuttingDown;
        }
        if (self.active_count - self.settled_count == max_in_flight) {
            self.unlock();
            return error.Capacity;
        }
        self.active_count += 1;
        self.unlock();
        errdefer {
            self.lock();
            self.active_count -= 1;
            self.unlock();
        }

        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        const subject = try input.subject.clone(self.allocator);
        errdefer subject.free(self.allocator);
        const location = try input.location.clone(self.allocator);
        errdefer location.free(self.allocator);
        job.* = .{
            .mode = input.mode,
            .subject = subject,
            .location = location,
            .lane = self,
            .completion_id = input.completion_id,
            .created_at = .now(self.io, .awake),
            .max_bytes = input.max_bytes,
            .max_lines = input.max_lines,
            .max_line_bytes = input.max_line_bytes,
        };
        self.lock();
        const job_index = for (&self.jobs, 0..) |*slot, index| {
            if (slot.* == null) {
                slot.* = job;
                break index;
            }
        } else unreachable;
        self.unlock();
        errdefer {
            self.lock();
            self.jobs[job_index] = null;
            self.unlock();
        }
        self.executor.enqueue(.{
            .identity = job,
            .context = job,
            .execute_fn = Job.execute,
            .cancel_fn = Job.cancel,
        }) catch |err| switch (err) {
            error.ExecutorShuttingDown => return error.ShuttingDown,
            error.QueueFull => return error.Capacity,
        };
    }

    pub fn stopAdmission(self: *Lane) void {
        self.lock();
        self.accepting = false;
        for (self.jobs) |entry| if (entry) |job| job.cancelled.store(true, .release);
        self.unlock();
    }

    pub fn deinit(self: *Lane) void {
        std.debug.assert(!self.accepting);
        std.debug.assert(self.active_count == 0);
        std.debug.assert(self.completion_count == 0);
        std.debug.assert(self.image_count == 0 and self.image_bytes == 0);
        std.debug.assert(self.source_bytes == 0 and self.buffer_bytes == 0);
        std.debug.assert(!self.whole_reserved);
        std.debug.assert(self.held_playbacks == 0 and self.settled_count == 0);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    pub fn take(self: *Lane) ?Taken {
        self.lock();
        if (self.completion_count == 0) {
            self.unlock();
            return null;
        }
        const job = self.completions[self.completion_head].?;
        self.completions[self.completion_head] = null;
        self.completion_head = (self.completion_head + 1) % self.completions.len;
        self.completion_count -= 1;
        self.unlock();
        return .{
            .job = job,
            .completion = .{
                .mode = job.mode,
                .subject = job.subject,
                .location = job.location,
                .description = job.description,
                .video = job.video,
                .audio = job.audio,
                .document = job.document,
                .entries = job.entries[0..job.entry_count],
                .completion_id = job.completion_id,
                .state = job.state,
                .failure = job.failure,
                .content = job.content,
                .image_info = job.image_info,
                .derived = job.derived,
                .truncated = job.truncated,
                .copied = job.copying,
                .copy = if (job.staged) |staged| .{ .name = staged.name, .size_bytes = job.copy_bytes, .version = job.copy_version } else null,
            },
        };
    }

    pub fn release(self: *Lane, taken: Taken) void {
        const job: *Job = @ptrCast(@alignCast(taken.job));
        self.lock();
        for (&self.jobs) |*entry| if (entry.* == job) {
            entry.* = null;
            break;
        };
        std.debug.assert(self.active_count != 0);
        self.active_count -= 1;
        if (job.settled) self.settled_count -= 1;
        self.unlock();
        job.deinit();
    }

    /// Has the content of a finished read, which its owner lets go out,
    /// written as a copy. The same job comes back through `take`, and is
    /// released like any other. Until then it belongs to a worker: cancelling
    /// it is all its owner may do.
    pub fn copy(self: *Lane, taken: Taken) error{ Capacity, ShuttingDown, NoCopyDirectory }!void {
        const job: *Job = @ptrCast(@alignCast(taken.job));
        std.debug.assert(job.mode == .deliver and !job.copying and job.staged == null);
        if (self.copies == null) return error.NoCopyDirectory;
        if (job.video or job.audio != null) {
            self.lock();
            defer self.unlock();
            if (self.held_playbacks == max_playbacks) return error.Capacity;
            self.held_playbacks += 1;
            job.held_playback = true;
        }
        job.copying = true;
        self.executor.enqueue(.{
            .identity = job,
            .context = job,
            .execute_fn = Job.execute,
            .cancel_fn = Job.cancel,
        }) catch return error.ShuttingDown;
    }

    /// The file is handed over to be played, for as long as it is.
    pub fn settle(self: *Lane, taken: Taken) void {
        const job: *Job = @ptrCast(@alignCast(taken.job));
        std.debug.assert(job.held_playback and !job.settled);
        self.lock();
        defer self.unlock();
        job.settled = true;
        self.settled_count += 1;
    }

    /// Whether anything is in flight. What is handed over to be played is not.
    pub fn hasActive(self: *Lane) bool {
        self.lock();
        defer self.unlock();
        return self.active_count != self.settled_count;
    }
    pub fn wasCancelled(_: *Lane, taken: Taken) bool {
        const job: *Job = @ptrCast(@alignCast(taken.job));
        return job.cancelled.load(.acquire);
    }
    pub fn expireRequests(self: *Lane) void {
        const timestamp: std.Io.Timestamp = .now(self.io, .awake);
        self.lock();
        defer self.unlock();
        for (self.jobs) |entry| if (entry) |job| {
            if (!job.settled and job.created_at.durationTo(timestamp).nanoseconds >= 30 * std.time.ns_per_s)
                job.cancelled.store(true, .release);
        };
    }
    pub fn cancelRequest(self: *Lane, completion_id: u64) bool {
        self.lock();
        defer self.unlock();
        for (self.jobs) |entry| if (entry) |job| {
            if (job.completion_id == completion_id) {
                job.cancelled.store(true, .release);
                return true;
            }
        };
        return false;
    }

    fn reserveImage(self: *Lane, bytes: usize) bool {
        self.lock();
        defer self.unlock();
        if (!self.accepting or self.image_count == max_image_slots or bytes > max_image_held_bytes - self.image_bytes) return false;
        self.image_count += 1;
        self.image_bytes += bytes;
        return true;
    }
    fn releaseImage(self: *Lane, bytes: usize) void {
        self.lock();
        defer self.unlock();
        std.debug.assert(self.image_count > 0 and self.image_bytes >= bytes);
        self.image_count -= 1;
        self.image_bytes -= bytes;
    }

    fn reserveSource(self: *Lane, bytes: usize) bool {
        self.lock();
        defer self.unlock();
        if (!self.accepting or bytes > max_derive_held_source_bytes - self.source_bytes) return false;
        self.source_bytes += bytes;
        return true;
    }
    fn releaseSource(self: *Lane, bytes: usize) void {
        self.lock();
        defer self.unlock();
        std.debug.assert(self.source_bytes >= bytes);
        self.source_bytes -= bytes;
    }

    fn reserveBuffer(self: *Lane, bytes: usize) bool {
        self.lock();
        defer self.unlock();
        if (!self.accepting or bytes > max_derive_buffer_bytes - self.buffer_bytes) return false;
        self.buffer_bytes += bytes;
        return true;
    }
    fn releaseBuffer(self: *Lane, bytes: usize) void {
        self.lock();
        defer self.unlock();
        std.debug.assert(self.buffer_bytes >= bytes);
        self.buffer_bytes -= bytes;
    }

    fn reserveWhole(self: *Lane) bool {
        self.lock();
        defer self.unlock();
        if (!self.accepting or self.whole_reserved) return false;
        self.whole_reserved = true;
        return true;
    }

    fn releaseWhole(self: *Lane) void {
        self.lock();
        defer self.unlock();
        std.debug.assert(self.whole_reserved);
        self.whole_reserved = false;
    }

    fn releaseHeldPlayback(self: *Lane) void {
        self.lock();
        defer self.unlock();
        std.debug.assert(self.held_playbacks > 0);
        self.held_playbacks -= 1;
    }

    fn publish(self: *Lane, job: *Job) void {
        self.lock();
        std.debug.assert(self.completion_count < self.completions.len);
        self.completions[self.completion_tail] = job;
        self.completion_tail = (self.completion_tail + 1) % self.completions.len;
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

/// The size an image is shown at: its Exif orientation turns it upright,
/// and orientations 5 to 8 swap its sides.
fn upright(info: image_metadata.Metadata) image_pixels.Size {
    return if (@intFromEnum(info.orientation) >= 5) .{ .width = info.size.height, .height = info.size.width } else info.size;
}

fn wipe(allocator: std.mem.Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    allocator.free(bytes);
}

fn metadataChanged(before: std.Io.File.Stat, after: std.Io.File.Stat) bool {
    return before.inode != after.inode or
        before.size != after.size or
        before.kind != after.kind or
        !std.meta.eql(before.mtime, after.mtime) or
        !std.meta.eql(before.ctime, after.ctime);
}

fn containsUnsafeControl(bytes: []const u8) bool {
    for (bytes) |byte| switch (byte) {
        0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => return true,
        else => {},
    };
    return false;
}

fn boundedCutoff(bytes: []const u8, max_lines: usize, max_line_bytes: usize) usize {
    var lines: usize = 1;
    var line_bytes: usize = 0;
    for (bytes, 0..) |byte, index| {
        if (byte == '\n') {
            lines += 1;
            line_bytes = 0;
            if (lines > max_lines) return index;
        } else {
            line_bytes += 1;
            if (line_bytes > max_line_bytes) return index;
        }
    }
    return bytes.len;
}

fn trimIncompleteUtf8Tail(bytes: []u8) []u8 {
    if (std.unicode.utf8ValidateSlice(bytes) or bytes.len == 0) return bytes;
    var suffix_start = bytes.len;
    var continuation_count: usize = 0;
    while (suffix_start > 0 and continuation_count < 3 and
        (bytes[suffix_start - 1] & 0xc0) == 0x80)
    {
        suffix_start -= 1;
        continuation_count += 1;
    }
    if (suffix_start == 0) return bytes;
    const lead_index = suffix_start - 1;
    const lead = bytes[lead_index];
    if (lead < 0xc2 or lead > 0xf4) return bytes;
    const sequence_len = std.unicode.utf8ByteSequenceLength(lead) catch return bytes;
    if (bytes.len - lead_index < sequence_len) return bytes[0..lead_index];
    return bytes;
}

test "file preview workspace paths reject traversal absolute paths controls and alternate streams" {
    inline for (.{ "../secret", "/secret", "a/../b", "a//b", "a/./b", "C:/secret", "a\\b", "file:stream", "a\x00b", "a\x7fb" }) |path| try std.testing.expect(!validWorkspacePath(path, false));
    try std.testing.expect(!validWorkspacePath("", false));
    try std.testing.expect(validWorkspacePath("", true));
    try std.testing.expect(validWorkspacePath("docs/中文.md", false));
}

const test_reference: Subject = .{ .file = .{ .reference = .{ .task_id = 1, .run_id = 1, .id = "ref" } } };

fn testInput(subject: Subject, root: []const u8, relative: []const u8) Input {
    return .{
        .subject = subject,
        .location = .{ .workspace_id = 1, .workspace_epoch = 1, .root = root, .relative = relative },
        .completion_id = 1,
        .max_bytes = 1024,
        .max_lines = 100,
        .max_line_bytes = 1024,
    };
}

test "file preview workspace directory reads children on demand and opens unreferenced files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "docs", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "docs/unreferenced.txt", .data = "workspace content" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const Harness = struct {
        fn wake(_: ?*anyopaque) bool {
            return true;
        }
        fn enqueue(_: *anyopaque, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
            job.execute_fn(job.context);
        }
    };
    var context: u8 = 0;
    const lane = try Lane.create(std.testing.io, std.testing.allocator, .{ .wake_fn = Harness.wake }, .{ .context = &context, .enqueue_fn = Harness.enqueue }, test_decoder.decoder(null));
    defer {
        lane.stopAdmission();
        lane.deinit();
    }
    try lane.begin(testInput(.{ .directory = .{ .task_id = 1, .workspace_id = 1, .workspace_epoch = 1, .path = "" } }, root, ""));
    const listing = lane.take().?;
    try std.testing.expectEqual(State.ready, listing.completion.state);
    try std.testing.expectEqual(@as(usize, 1), listing.completion.entries.len);
    try std.testing.expectEqualStrings("docs", listing.completion.entries[0].name);
    try std.testing.expectEqual(.directory, listing.completion.entries[0].kind);
    lane.release(listing);
    try lane.begin(testInput(.{ .file = .{ .workspace = .{ .task_id = 1, .workspace_id = 1, .workspace_epoch = 1, .path = "docs/unreferenced.txt" } } }, root, "docs/unreferenced.txt"));
    const file = lane.take().?;
    try std.testing.expectEqual(State.ready, file.completion.state);
    try std.testing.expectEqualStrings("workspace content", file.completion.content);
    lane.release(file);
    try lane.begin(testInput(.{ .directory = .{ .task_id = 1, .workspace_id = 1, .workspace_epoch = 1, .path = "../outside" } }, root, "../outside"));
    const denied = lane.take().?;
    try std.testing.expectEqual(State.restricted, denied.completion.state);
    lane.release(denied);
}

test "file preview lane classifies bounded text empty and unsafe files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "text.txt",
        .data = "hello world",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "unsafe.txt",
        .data = "bad\x01data",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "empty.txt",
        .data = "",
    });
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);

    const Wake = struct {
        count: std.atomic.Value(usize) = .init(0),

        fn notify(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.count.fetchAdd(1, .release);
            return true;
        }
    };
    var wake = Wake{};
    const TestExecutor = struct {
        fn enqueue(_: *anyopaque, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
            job.execute_fn(job.context);
        }
    };
    var executor_context: u8 = 0;
    const lane = try Lane.create(std.testing.io, std.testing.allocator, .{
        .context = &wake,
        .wake_fn = Wake.notify,
    }, .{
        .context = &executor_context,
        .enqueue_fn = TestExecutor.enqueue,
    }, test_decoder.decoder(null));
    defer {
        lane.stopAdmission();
        lane.deinit();
    }

    inline for (.{
        .{ @as(u64, 1), "text.txt", @as(usize, 5) },
        .{ @as(u64, 2), "unsafe.txt", @as(usize, 64) },
        .{ @as(u64, 3), "empty.txt", @as(usize, 64) },
    }) |entry| {
        var input = testInput(test_reference, root_storage[0..root_len], entry[1]);
        input.completion_id = entry[0];
        input.max_bytes = entry[2];
        try lane.begin(input);
    }

    try std.testing.expectEqual(@as(usize, 3), wake.count.load(.acquire));
    var seen: [3]bool = @splat(false);
    while (lane.take()) |taken| {
        defer lane.release(taken);
        switch (taken.completion.completion_id) {
            1 => {
                try std.testing.expectEqual(State.ready, taken.completion.state);
                try std.testing.expectEqualStrings("hello", taken.completion.content);
                try std.testing.expect(taken.completion.truncated);
                seen[0] = true;
            },
            2 => {
                try std.testing.expectEqual(State.unsupported, taken.completion.state);
                try std.testing.expectEqualStrings("", taken.completion.content);
                try std.testing.expect(!taken.completion.truncated);
                seen[1] = true;
            },
            3 => {
                try std.testing.expectEqual(State.ready, taken.completion.state);
                try std.testing.expectEqualStrings("", taken.completion.content);
                try std.testing.expect(!taken.completion.truncated);
                seen[2] = true;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual([3]bool{ true, true, true }, seen);
}

test "file preview text bounds stop before an over-limit line or codepoint" {
    try std.testing.expectEqual(@as(usize, 3), boundedCutoff("abcde", 10, 3));
    try std.testing.expectEqual(@as(usize, 3), boundedCutoff("a\nb\nc", 2, 10));
    var incomplete = [_]u8{ 'a', 0xe4, 0xbd };
    try std.testing.expectEqualStrings("a", trimIncompleteUtf8Tail(&incomplete));
    try std.testing.expect(!containsUnsafeControl("a\tb\nc\r"));
    try std.testing.expect(containsUnsafeControl("a\x00b"));
}

test "file preview image source is bounded and malformed containers are not ready" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "small.jpg", .data = "\xff\xd8\xffbinary-image" });
    const large = try tmp.dir.createFile(std.testing.io, "large.png", .{});
    try large.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\n");
    try large.setLength(std.testing.io, max_derive_source_bytes + 1);
    large.close(std.testing.io);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "animated.webp", .data = "RIFF0000WEBPVP8X0000\x02rest" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const TestExecutor = struct {
        fn enqueue(_: *anyopaque, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
            job.execute_fn(job.context);
        }
        fn wake(_: ?*anyopaque) bool {
            return true;
        }
    };
    var context: u8 = 0;
    const lane = try Lane.create(std.testing.io, std.testing.allocator, .{ .wake_fn = TestExecutor.wake }, .{ .context = &context, .enqueue_fn = TestExecutor.enqueue }, test_decoder.decoder(null));
    defer {
        lane.stopAdmission();
        lane.deinit();
    }
    for ([_][]const u8{ "small.jpg", "large.png", "animated.webp" }, 0..) |path, index| {
        var input = testInput(test_reference, root, path);
        input.completion_id = index + 1;
        input.max_bytes = 2;
        try lane.begin(input);
        const taken = lane.take().?;
        defer lane.release(taken);
        if (index == 0) {
            try std.testing.expectEqual(State.unsupported, taken.completion.state);
            try std.testing.expect(taken.completion.image_info == null);
            try std.testing.expectEqual(@as(usize, 0), taken.completion.content.len);
            try std.testing.expect(!taken.completion.truncated);
        } else {
            try std.testing.expectEqual(if (index == 1) State.image_limit else State.animated_image, taken.completion.state);
            try std.testing.expectEqual(@as(usize, 0), taken.completion.content.len);
        }
    }
}

test "two retained image buffers do not take text capacity and busy retains no bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const jpeg = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00" ++
        "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9tail";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "image.jpg", .data = jpeg });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "text.txt", .data = "text remains available" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const Sync = struct {
        fn enqueue(_: *anyopaque, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
            job.execute_fn(job.context);
        }
        fn wake(_: ?*anyopaque) bool {
            return true;
        }
    };
    var context: u8 = 0;
    const lane = try Lane.create(std.testing.io, std.testing.allocator, .{ .wake_fn = Sync.wake }, .{ .context = &context, .enqueue_fn = Sync.enqueue }, test_decoder.decoder(null));
    defer {
        lane.stopAdmission();
        lane.deinit();
    }
    var held: [2]Taken = undefined;
    for (0..4) |index| {
        var input = testInput(test_reference, root, if (index == 3) "text.txt" else "image.jpg");
        input.completion_id = index + 1;
        try lane.begin(input);
        const taken = lane.take().?;
        if (index < 2) {
            try std.testing.expectEqual(State.ready, taken.completion.state);
            try std.testing.expect(taken.completion.image_info != null);
            try std.testing.expectEqualSlices(u8, jpeg, taken.completion.content);
            held[index] = taken;
        } else {
            try std.testing.expectEqual(if (index == 2) State.busy else State.ready, taken.completion.state);
            try std.testing.expectEqualStrings(if (index == 2) "" else "text remains available", taken.completion.content);
            lane.release(taken);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), lane.image_count);
    try std.testing.expectEqual(@as(usize, jpeg.len * 2), lane.image_bytes);
    for (held) |taken| lane.release(taken);
    try std.testing.expectEqual(@as(usize, 0), lane.image_count);
    try std.testing.expectEqual(@as(usize, 0), lane.image_bytes);
}

test "cancelled queued reads publish once without opening or reserving an image" {
    const Deferred = struct {
        job: ?ExecutorJob = null,
        fn enqueue(context: *anyopaque, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.job = job;
        }
        fn wake(_: ?*anyopaque) bool {
            return true;
        }
    };
    var context: Deferred = .{};
    const lane = try Lane.create(std.testing.io, std.testing.allocator, .{ .wake_fn = Deferred.wake }, .{ .context = &context, .enqueue_fn = Deferred.enqueue }, test_decoder.decoder(null));
    defer {
        lane.stopAdmission();
        lane.deinit();
    }
    var input = testInput(test_reference, "not-a-real-root", "not-opened.jpg");
    input.completion_id = 17;
    try lane.begin(input);
    try std.testing.expect(lane.cancelRequest(17));
    const job = context.job.?;
    job.execute_fn(job.context);
    const taken = lane.take().?;
    try std.testing.expectEqual(State.failed, taken.completion.state);
    try std.testing.expectEqual(@as(usize, 0), taken.completion.content.len);
    lane.release(taken);
    try std.testing.expect(!lane.hasActive());
    try std.testing.expect(lane.take() == null);
}

const TestLane = struct {
    lane: *Lane,

    fn wake(_: ?*anyopaque) bool {
        return true;
    }
    fn enqueue(_: *anyopaque, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
        job.execute_fn(job.context);
    }
    var context: u8 = 0;

    fn init() !TestLane {
        return initWith(null);
    }
    fn initWith(decoding: ?*test_decoder) !TestLane {
        return .{ .lane = try Lane.create(std.testing.io, std.testing.allocator, .{ .wake_fn = wake }, .{ .context = &context, .enqueue_fn = enqueue }, test_decoder.decoder(decoding)) };
    }
    fn deinit(self: TestLane) void {
        self.lane.stopAdmission();
        self.lane.deinit();
    }

    const Outcome = struct {
        state: State,
        image: bool,
        video: bool,
        audio: ?audio_format.Format,
        document: ?Document,
        description: ?Description,
        content_len: usize,
        derived: ?Derived = null,
        /// What the delivered bytes are, read back from them.
        content_facts: ?image_metadata.Metadata = null,
        /// The original-image budget held while the completion is.
        held_image_bytes: usize = 0,
    };

    fn read(self: TestLane, mode: Mode, target: file_target.Target, root: []const u8, relative: []const u8) !Outcome {
        var input = testInput(.{ .file = target }, root, relative);
        input.mode = mode;
        input.max_bytes = 256 * 1024;
        input.max_lines = 10_000;
        input.max_line_bytes = 256 * 1024;
        try self.lane.begin(input);
        const taken = self.lane.take().?;
        defer self.lane.release(taken);
        // Derivation budgets are given back on the worker, before its result.
        try std.testing.expectEqual(@as(usize, 0), self.lane.source_bytes);
        try std.testing.expectEqual(@as(usize, 0), self.lane.buffer_bytes);
        return .{
            .state = taken.completion.state,
            .image = taken.completion.image_info != null,
            .video = taken.completion.video,
            .audio = taken.completion.audio,
            .document = taken.completion.document,
            .description = taken.completion.description,
            .content_len = taken.completion.content.len,
            .derived = taken.completion.derived,
            .content_facts = if (taken.completion.derived != null) try image_metadata.read(taken.completion.content) else null,
            .held_image_bytes = self.lane.image_bytes,
        };
    }
};

/// Stands in for the platform decoder: it reads the container's size, turns
/// it upright and shrinks it in its own shape to the budget, as the platform
/// does, and paints a gradient at `alpha`.
const test_decoder = struct {
    alpha: u8 = 255,
    fail: bool = false,
    calls: usize = 0,
    /// The largest pixel budget any call asked for.
    widest: usize = 0,

    fn decoder(self: ?*test_decoder) image_pixels.Decoder {
        return .{ .context = self, .decode_fn = decode };
    }

    fn decode(context: ?*anyopaque, bytes: []const u8, buffer: []u8, max_pixels: usize) anyerror!image_pixels.Size {
        const self: ?*test_decoder = @ptrCast(@alignCast(context));
        var alpha: u8 = 255;
        if (self) |value| {
            value.calls += 1;
            value.widest = @max(value.widest, max_pixels);
            if (value.fail) return error.ImageDecodeFailed;
            alpha = value.alpha;
        }
        const size = upright(try image_metadata.read(bytes)).limitSide(8192).fit(max_pixels);
        if (size.pixels() > buffer.len / 4) return error.ImageTooLarge;
        for (0..size.height) |y| for (0..size.width) |x| {
            buffer[(y * size.width + x) * 4 ..][0..4].* = .{ @truncate(x * 255 / size.width), @truncate(y * 255 / size.height), 128, alpha };
        };
        return size;
    }
};

const test_output: file_target.Target = .{ .output = .{ .task_id = 1, .run_id = 1, .id = @splat(1) } };
const test_workspace: file_target.Target = .{ .workspace = .{ .task_id = 1, .workspace_id = 1, .workspace_epoch = 1, .path = "sample" } };
const test_jpeg = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00" ++ "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9";
const test_webp = "RIFF\x12\x00\x00\x00WEBPVP8L\x05\x00\x00\x00\x2f\x02\x40\x00\x00\x00";

fn testJpeg(comptime height: u16, comptime width: u16) *const [test_jpeg.len]u8 {
    return comptime jpeg: {
        var bytes = test_jpeg.*;
        std.mem.writeInt(u16, bytes[7..9], height, .big);
        std.mem.writeInt(u16, bytes[9..11], width, .big);
        const frozen = bytes;
        break :jpeg &frozen;
    };
}

fn testPng(allocator: std.mem.Allocator, animated: bool) ![]u8 {
    return testPngOf(allocator, 2, 1, animated, 4);
}

/// A PNG container of the given size whose image data is `data_len` bytes
/// that no decoder would accept: the reader checks structure, not pixels.
fn testPngOf(allocator: std.mem.Allocator, width: u32, height: u32, animated: bool, data_len: usize) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, "\x89PNG\r\n\x1a\n");
    const Chunk = struct { kind: *const [4]u8, data: []const u8 };
    var header = "\x00\x00\x00\x02\x00\x00\x00\x01\x08\x06\x00\x00\x00".*;
    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], height, .big);
    const data = try allocator.alloc(u8, data_len);
    defer allocator.free(data);
    @memset(data, 'd');
    const chunks = [_]Chunk{ .{ .kind = "IHDR", .data = &header }, .{ .kind = "acTL", .data = "\x00\x00\x00\x02\x00\x00\x00\x00" }, .{ .kind = "IDAT", .data = data }, .{ .kind = "IEND", .data = "" } };
    for (chunks) |chunk| {
        if (!animated and std.mem.eql(u8, chunk.kind, "acTL")) continue;
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, @intCast(chunk.data.len), .big);
        try bytes.appendSlice(allocator, &word);
        const start = bytes.items.len;
        try bytes.appendSlice(allocator, chunk.kind);
        try bytes.appendSlice(allocator, chunk.data);
        std.mem.writeInt(u32, &word, std.hash.Crc32.hash(bytes.items[start..]), .big);
        try bytes.appendSlice(allocator, &word);
    }
    return bytes.toOwnedSlice(allocator);
}

/// A Files port over a directory of its own, which writes and deletes as the
/// engine does and fails where it is told to.
pub const testing = struct {
    pub const CopyDirectory = struct {
        tmp: std.testing.TmpDir,
        path: [:0]u8,
        vtable: fs.Files.VTable = undefined,
        staged: usize = 0,
        fail: enum { nothing, stage, write } = .nothing,

        pub fn init(self: *CopyDirectory) !void {
            self.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .path = undefined };
            self.path = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
            self.vtable.stage = stage;
            self.vtable.discard = discard;
        }

        pub fn deinit(self: *CopyDirectory) void {
            std.testing.allocator.free(self.path);
            self.tmp.cleanup();
        }

        pub fn copies(self: *CopyDirectory) Copies {
            return .{ .files = .{ .context = self, .vtable = &self.vtable }, .dir = self.tmp.dir, .path = self.path };
        }

        /// The files in it now.
        pub fn count(self: *CopyDirectory) !usize {
            var entries = self.tmp.dir.iterate();
            var found: usize = 0;
            while (try entries.next(std.testing.io)) |_| found += 1;
            return found;
        }

        fn stage(context: *anyopaque, io: std.Io, dir: std.Io.Dir, prefix: fs.Prefix, _: ?*fs.Diagnostic) fs.Error!fs.Staged {
            const self: *CopyDirectory = @ptrCast(@alignCast(context));
            if (self.fail == .stage) return error.NoSpace;
            self.staged += 1;
            var nonce: [fs.nonce_bytes]u8 = undefined;
            std.Io.randomSecure(io, &nonce) catch return error.Failed;
            const name = fs.tempName(prefix, nonce);
            var file = dir.createFile(io, name.slice(), .{ .exclusive = true }) catch return error.Failed;
            if (self.fail == .write) {
                file.close(io);
                file = dir.openFile(io, name.slice(), .{}) catch return error.Failed;
            }
            return .{ .file = file, .dir = dir, .name = name };
        }

        fn discard(_: *anyopaque, io: std.Io, value: *fs.Staged) void {
            value.file.close(io);
            value.dir.deleteFile(io, value.name.slice()) catch {};
        }
    };
};

/// An executor that runs a job as it is given, or holds it for the test.
const CopyHarness = struct {
    held: bool = false,
    refuse: bool = false,
    waiting: ?ExecutorJob = null,

    fn enqueue(context: *anyopaque, job: ExecutorJob) error{ ExecutorShuttingDown, QueueFull }!void {
        const self: *CopyHarness = @ptrCast(@alignCast(context));
        if (self.refuse) return error.ExecutorShuttingDown;
        if (self.held) self.waiting = job else job.execute_fn(job.context);
    }
    fn wake(_: ?*anyopaque) bool {
        return true;
    }
    fn lane(self: *CopyHarness, directory: *testing.CopyDirectory) !*Lane {
        const made = try Lane.create(std.testing.io, std.testing.allocator, .{ .wake_fn = wake }, .{ .context = self, .enqueue_fn = enqueue }, test_decoder.decoder(null));
        made.copies = directory.copies();
        return made;
    }
    fn read(made: *Lane, root: []const u8, path: []const u8, id: u64) !Taken {
        var input = testInput(.{ .file = test_output }, root, path);
        input.completion_id = id;
        try made.begin(input);
        return made.take().?;
    }
};

test "file preview copies what it read, gives the bytes up and deletes the copy with its release" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var directory: testing.CopyDirectory = undefined;
    try directory.init();
    defer directory.deinit();
    var harness: CopyHarness = .{};
    const lane = try harness.lane(&directory);
    defer {
        lane.stopAdmission();
        lane.deinit();
    }
    const mp4 = "\x00\x00\x00\x18ftypisom\x00\x00\x02\x00 and the frames";
    var versions: [2]u64 = undefined;
    for ([_][]const u8{ test_jpeg, mp4 }, [_][]const u8{ "a.jpg", "b.mp4" }, 0..) |bytes, path, index| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
        const read = try CopyHarness.read(lane, root, path, index + 1);
        try std.testing.expectEqualStrings(bytes, read.completion.content);
        try std.testing.expect(!read.completion.copied);
        // Whatever becomes of the file now is not what is handed over.
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "other words" });
        try lane.copy(read);
        const copied = lane.take().?;
        try std.testing.expect(copied.job == read.job and copied.completion.copied);
        try std.testing.expectEqual(State.ready, copied.completion.state);
        try std.testing.expectEqual(@as(usize, 0), copied.completion.content.len);
        try std.testing.expect(!lane.whole_reserved);
        const made = copied.completion.copy.?;
        try std.testing.expectEqual(bytes.len, made.size_bytes);
        versions[index] = made.version;
        const written = try directory.tmp.dir.readFileAlloc(io, made.name.slice(), std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(written);
        try std.testing.expectEqualStrings(bytes, written);
        try std.testing.expect(fs.isTempName(Copies.prefix, made.name.slice()));
        lane.release(copied);
        try std.testing.expectEqual(@as(usize, 0), try directory.count());
        try std.testing.expect(!lane.hasActive());
    }
    try std.testing.expect(versions[0] != versions[1]);
}

test "file preview hands four files over to be played, without a deadline or a place in flight" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.mp4", .data = "\x00\x00\x00\x18ftypisom\x00\x00\x02\x00" });
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "text" });
    var directory: testing.CopyDirectory = undefined;
    try directory.init();
    defer directory.deinit();
    var harness: CopyHarness = .{};
    const lane = try harness.lane(&directory);
    defer {
        lane.stopAdmission();
        lane.deinit();
    }
    var played: [max_playbacks]Taken = undefined;
    for (&played, 1..) |*slot, id| {
        try lane.copy(try CopyHarness.read(lane, root, "clip.mp4", id));
        slot.* = lane.take().?;
        lane.settle(slot.*);
    }
    try std.testing.expect(!lane.hasActive());
    for (played) |entry| {
        const job: *Job = @ptrCast(@alignCast(entry.job));
        job.created_at = job.created_at.subDuration(.fromMilliseconds(60_000));
    }
    lane.expireRequests();
    for (played) |entry| try std.testing.expect(!lane.wasCancelled(entry));
    // A fifth is refused before anything of it is written.
    const fifth = try CopyHarness.read(lane, root, "clip.mp4", 9);
    try std.testing.expectError(error.Capacity, lane.copy(fifth));
    lane.release(fifth);
    try std.testing.expectEqual(max_playbacks, directory.staged);
    // Every other read still has all its places.
    var reads: [max_in_flight]Taken = undefined;
    for (&reads, 20..) |*slot, id| slot.* = try CopyHarness.read(lane, root, "note.txt", id);
    try std.testing.expectError(error.Capacity, lane.begin(testInput(.{ .file = test_output }, root, "note.txt")));
    for (reads) |entry| lane.release(entry);
    lane.release(played[0]);
    try lane.copy(try CopyHarness.read(lane, root, "clip.mp4", 10));
    played[0] = lane.take().?;
    try std.testing.expectEqual(State.ready, played[0].completion.state);
    for (played) |entry| lane.release(entry);
    try std.testing.expectEqual(@as(usize, 0), try directory.count());
}

test "file preview leaves nothing of a copy that failed, was cancelled or was never begun" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.jpg", .data = test_jpeg });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.mp4", .data = "\x00\x00\x00\x18ftypisom\x00\x00\x02\x00" });
    var directory: testing.CopyDirectory = undefined;
    try directory.init();
    defer directory.deinit();
    var harness: CopyHarness = .{};
    const lane = try harness.lane(&directory);
    defer {
        lane.stopAdmission();
        lane.deinit();
    }
    for ([_][]const u8{ "a.jpg", "b.mp4" }) |path| {
        directory.fail = .stage;
        try lane.copy(try CopyHarness.read(lane, root, path, 1));
        const unmade = lane.take().?;
        try std.testing.expectEqual(State.failed, unmade.completion.state);
        try std.testing.expectEqualDeep(Failure{ .stage = .copy, .err = error.NoSpace }, unmade.completion.failure.?);
        try std.testing.expect(unmade.completion.copy == null);
        lane.release(unmade);
        directory.fail = .write;
        try lane.copy(try CopyHarness.read(lane, root, path, 2));
        const unwritten = lane.take().?;
        try std.testing.expectEqual(State.failed, unwritten.completion.state);
        try std.testing.expectEqual(Stage.copy, unwritten.completion.failure.?.stage);
        lane.release(unwritten);
        directory.fail = .nothing;
        // Cancelled while it waits for a worker, which then runs or is gone.
        for ([_]bool{ true, false }) |runs| {
            const read = try CopyHarness.read(lane, root, path, 3);
            harness.held = true;
            try lane.copy(read);
            try std.testing.expect(lane.cancelRequest(3));
            const job = harness.waiting.?;
            if (runs) job.execute_fn(job.context) else job.cancel_fn(job.context);
            harness.held = false;
            const cancelled = lane.take().?;
            try std.testing.expectEqual(State.failed, cancelled.completion.state);
            try std.testing.expect(cancelled.completion.failure == null and cancelled.completion.copied);
            lane.release(cancelled);
        }
        const refused = try CopyHarness.read(lane, root, path, 4);
        harness.refuse = true;
        try std.testing.expectError(error.ShuttingDown, lane.copy(refused));
        harness.refuse = false;
        lane.release(refused);
        try std.testing.expectEqual(@as(usize, 0), try directory.count());
        try std.testing.expect(!lane.hasActive() and !lane.whole_reserved);
        try std.testing.expectEqual(@as(usize, 0), lane.held_playbacks);
    }
}

test "file preview describes every file as previewing it would turn out" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const lane = try TestLane.init();
    defer lane.deinit();

    const png = try testPng(allocator, false);
    defer allocator.free(png);
    const apng = try testPng(allocator, true);
    defer allocator.free(apng);
    // 256 KiB of text whose last character is cut by the read limit, and the
    // same with a byte no text has just past it.
    const cut = try allocator.alloc(u8, 256 * 1024 + 2);
    defer allocator.free(cut);
    @memset(cut, 'a');
    @memcpy(cut[256 * 1024 - 1 ..][0..3], "中");
    const beyond = try allocator.alloc(u8, 256 * 1024 + 4);
    defer allocator.free(beyond);
    @memset(beyond, 'a');
    beyond[beyond.len - 1] = 0;

    const Kind = enum { image, video, audio, text, opaque_file };
    const Sample = struct { name: []const u8, bytes: []const u8, size: u64 = 0, kind: Kind };
    const brand = struct {
        fn box(comptime name: *const [4]u8) []const u8 {
            return "\x00\x00\x00\x18ftyp" ++ name ++ "\x00\x00\x02\x00isomiso2 rest of the file";
        }
    };
    const samples = [_]Sample{
        .{ .name = "a.png", .bytes = png, .kind = .image },
        .{ .name = "a.jpg", .bytes = test_jpeg ++ "trailing motion data", .kind = .image },
        .{ .name = "a.webp", .bytes = test_webp, .kind = .image },
        .{ .name = "apng.png", .bytes = apng, .kind = .opaque_file },
        .{ .name = "moving.webp", .bytes = "RIFF\x16\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x02\x00\x00\x00\x01\x00\x00\x00\x00\x00 and more", .kind = .opaque_file },
        .{ .name = "bytes.png", .bytes = "\x89PNG\r\n\x1a\n", .size = max_image_source_bytes + 1, .kind = .opaque_file },
        // Past the WebView limits an image is shown through a fit of it.
        .{ .name = "pixels.jpg", .bytes = testJpeg(1025, 16384), .kind = .image },
        .{ .name = "side.jpg", .bytes = testJpeg(2, 8193), .kind = .image },
        // Past the derivation limits it is a file.
        .{ .name = "huge.jpg", .bytes = testJpeg(20000, 20000), .kind = .opaque_file },
        .{ .name = "long.jpg", .bytes = testJpeg(2, 16385), .kind = .opaque_file },
        .{ .name = "beyond.png", .bytes = "\x89PNG\r\n\x1a\n", .size = max_derive_source_bytes + 1, .kind = .opaque_file },
        .{ .name = "cut.png", .bytes = png[0 .. png.len - 4], .kind = .opaque_file },
        .{ .name = "a.gif", .bytes = "GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00", .kind = .opaque_file },
        .{ .name = "isom.mp4", .bytes = brand.box("isom"), .kind = .video },
        .{ .name = "iso2.mp4", .bytes = brand.box("iso2"), .kind = .video },
        .{ .name = "iso4.mp4", .bytes = brand.box("iso4"), .kind = .video },
        .{ .name = "iso5.mp4", .bytes = brand.box("iso5"), .kind = .video },
        .{ .name = "iso6.mp4", .bytes = brand.box("iso6"), .kind = .video },
        .{ .name = "mp41.mp4", .bytes = brand.box("mp41"), .kind = .video },
        .{ .name = "mp42.mp4", .bytes = brand.box("mp42"), .kind = .video },
        .{ .name = "avc1.mp4", .bytes = brand.box("avc1"), .kind = .video },
        .{ .name = "m4v.m4v", .bytes = brand.box("M4V "), .kind = .video },
        .{ .name = "dash.mp4", .bytes = brand.box("dash"), .kind = .video },
        .{ .name = "msnv.mp4", .bytes = brand.box("MSNV"), .kind = .video },
        .{ .name = "named.txt", .bytes = brand.box("isom"), .kind = .video },
        .{ .name = "a.heic", .bytes = brand.box("heic"), .kind = .opaque_file },
        .{ .name = "a.avif", .bytes = brand.box("avif"), .kind = .opaque_file },
        .{ .name = "a.mov", .bytes = brand.box("qt  "), .kind = .opaque_file },
        .{ .name = "a.m4a", .bytes = brand.box("M4A "), .kind = .audio },
        .{ .name = "a.mp3", .bytes = test_mp3, .kind = .audio },
        .{ .name = "untagged.mp3", .bytes = test_mp3[10..], .kind = .audio },
        .{ .name = "a.wav", .bytes = test_wav, .kind = .audio },
        .{ .name = "a.flac", .bytes = test_flac, .kind = .audio },
        .{ .name = "speech.txt", .bytes = test_mp3, .kind = .audio },
        .{ .name = "large.mp3", .bytes = test_mp3, .size = max_audio_bytes + 1, .kind = .opaque_file },
        .{ .name = "a.ogg", .bytes = "OggS\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00 and more", .kind = .opaque_file },
        .{ .name = "text.mp3", .bytes = "ID3 is a kind of tag", .kind = .text },
        .{ .name = "short.mp4", .bytes = "\x00\x00\x00\x10ftypisom\x00\x00\x02", .kind = .opaque_file },
        .{ .name = "large.mp4", .bytes = brand.box("isom"), .size = max_video_bytes + 1, .kind = .opaque_file },
        .{ .name = "empty.txt", .bytes = "", .kind = .text },
        .{ .name = "a.md", .bytes = "# 标题\n\ttext\r\n", .kind = .text },
        .{ .name = "cut.txt", .bytes = cut, .kind = .text },
        .{ .name = "beyond.txt", .bytes = beyond, .kind = .text },
        .{ .name = "nul.txt", .bytes = "text\x00more", .kind = .opaque_file },
        .{ .name = "gbk.txt", .bytes = "\xd6\xd0\xce\xc4", .kind = .opaque_file },
        .{ .name = "utf16.txt", .bytes = "\xff\xfea\x00b\x00", .kind = .opaque_file },
        .{ .name = "a.zip", .bytes = "PK\x03\x04\x14\x00\x00\x00", .kind = .opaque_file },
        .{ .name = "a.pdf", .bytes = "%PDF-1.7\n%\xe2\xe3\xcf\xd3\n", .kind = .opaque_file },
        .{ .name = "image.txt", .bytes = png, .kind = .image },
        .{ .name = "text.png", .bytes = "not an image", .kind = .text },
    };
    for (samples) |sample| {
        errdefer std.debug.print("sample {s}\n", .{sample.name});
        const file = try tmp.dir.createFile(io, sample.name, .{});
        try file.writeStreamingAll(io, sample.bytes);
        if (sample.size != 0) try file.setLength(io, sample.size);
        file.close(io);
        const size = if (sample.size != 0) sample.size else sample.bytes.len;

        // The identity a reply shows: what is described is what is delivered.
        const previewed = try lane.read(.deliver, test_output, root, sample.name);
        const described = try lane.read(.describe, test_output, root, sample.name);
        try std.testing.expectEqual(State.ready, described.state);
        try std.testing.expectEqual(@as(usize, 0), described.content_len);
        const description = described.description.?;
        try std.testing.expectEqual(size, description.size_bytes);
        const delivered: Kind = if (previewed.state != .ready) .opaque_file else if (previewed.image) .image else if (previewed.video) .video else if (previewed.audio != null) .audio else .text;
        try std.testing.expectEqual(sample.kind, delivered);
        try std.testing.expectEqual(sample.kind, @as(Kind, switch (description.kind) {
            .image => .image,
            .video => .video,
            .audio => .audio,
            .file => |value| if (value.previewable) .text else .opaque_file,
        }));

        // A card that is not played or shown in place opens the Workspace tab
        // of the same file. Whether it may be clicked is whether that tab
        // would show anything.
        const tab = try lane.read(.deliver, test_workspace, root, sample.name);
        if (description.kind == .file)
            try std.testing.expectEqual(tab.state == .ready, description.kind.file.previewable);
        try std.testing.expectEqual(tab.state == .ready, sample.kind == .image or sample.kind == .audio or sample.kind == .text);
        // Only an identity played in place is read as a video at all. Audio
        // plays under any.
        try std.testing.expect(!tab.video);
        try std.testing.expectEqual(sample.kind == .audio, tab.audio != null);
        const listed = try lane.read(.describe, test_workspace, root, sample.name);
        const shown: bool = switch (listed.description.?.kind) {
            .image, .audio => true,
            .video => return error.TestUnexpectedResult,
            .file => |value| value.previewable,
        };
        try std.testing.expectEqual(tab.state == .ready, shown);
    }
    try std.testing.expectEqual(@as(usize, 0), lane.lane.image_count);
    try std.testing.expectEqual(@as(usize, 0), lane.lane.source_bytes);
    try std.testing.expect(!lane.lane.whole_reserved);
}

test "file preview hands an Office document over by its name and its container" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const lane = try TestLane.init();
    defer lane.deinit();
    const package = "PK\x03\x04\x14\x00\x00\x00 and the parts";
    const compound = "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1 and the streams";
    const Sample = struct { name: []const u8, bytes: []const u8 = package, size: u64 = 0, state: State = .ready, document: ?Document = null };
    for ([_]Sample{
        .{ .name = "a.docx", .document = .word },
        .{ .name = "macros.DOCM", .document = .word },
        .{ .name = "a.xlsx", .document = .excel },
        .{ .name = "a.xlsm", .document = .excel },
        .{ .name = "a.pptx", .document = .powerpoint },
        .{ .name = "a.pptm", .document = .powerpoint },
        // An encrypted one comes in a compound file, as the old formats do.
        .{ .name = "locked.docx", .bytes = compound, .document = .word },
        .{ .name = "old.doc", .bytes = compound, .state = .unsupported },
        .{ .name = "a.zip", .state = .unsupported },
        .{ .name = "docx", .state = .unsupported },
        // The content decides first: a name alone makes no document.
        .{ .name = "notes.docx", .bytes = "plain words" },
        .{ .name = "picture.docx", .bytes = test_jpeg },
        .{ .name = "limit.xlsx", .size = max_document_bytes, .document = .excel },
        .{ .name = "large.xlsx", .size = max_document_bytes + 1, .state = .document_limit },
    }) |sample| for ([_]file_target.Target{ test_output, test_workspace }) |target| {
        errdefer std.debug.print("sample {s}\n", .{sample.name});
        const file = try tmp.dir.createFile(io, sample.name, .{});
        try file.writeStreamingAll(io, sample.bytes);
        if (sample.size != 0) try file.setLength(io, sample.size);
        file.close(io);
        const size = if (sample.size != 0) sample.size else sample.bytes.len;
        const read = try lane.read(.deliver, target, root, sample.name);
        try std.testing.expectEqual(sample.state, read.state);
        if (sample.state == .ready) {
            try std.testing.expectEqual(sample.document, read.document);
            // All of it, however long: text alone is cut.
            try std.testing.expectEqual(size, read.content_len);
        }
        // Whether a card says it can be shown is whether it is.
        const described = try lane.read(.describe, target, root, sample.name);
        try std.testing.expectEqual(State.ready, described.state);
        try std.testing.expectEqual(size, described.description.?.size_bytes);
        if (described.description.?.kind == .file)
            try std.testing.expectEqual(sample.state == .ready, described.description.?.kind.file.previewable);
        try std.testing.expectEqual(State.unsupported, (try lane.read(.thumbnail, target, root, if (sample.document != null) sample.name else "a.docx")).state);
        try std.testing.expect(!lane.lane.whole_reserved);
    };
}

test "file preview holds one document at a time until its preview is released" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.docx", .data = "PK\x03\x04 first" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.xlsx", .data = "PK\x03\x04 second" });
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.mp4", .data = "\x00\x00\x00\x18ftypisom\x00\x00\x02\x00" });
    var directory: testing.CopyDirectory = undefined;
    try directory.init();
    defer directory.deinit();
    var harness: CopyHarness = .{};
    const lane = try harness.lane(&directory);
    defer {
        lane.stopAdmission();
        lane.deinit();
    }
    try lane.copy(try CopyHarness.read(lane, root, "a.docx", 1));
    const first = lane.take().?;
    try std.testing.expectEqual(State.ready, first.completion.state);
    try std.testing.expectEqual(Document.word, first.completion.document.?);
    try std.testing.expectEqual(@as(usize, 1), try directory.count());
    // Written and waiting to be fetched, it still has the one place there is.
    for ([_][]const u8{ "b.xlsx", "clip.mp4" }, 2..) |name, id| {
        const refused = try CopyHarness.read(lane, root, name, id);
        try std.testing.expectEqual(State.busy, refused.completion.state);
        lane.release(refused);
    }
    // It is in flight like an image, so the deadline ends one nobody fetches.
    try std.testing.expect(lane.hasActive());
    const job: *Job = @ptrCast(@alignCast(first.job));
    job.created_at = job.created_at.subDuration(.fromMilliseconds(31_000));
    lane.expireRequests();
    try std.testing.expect(lane.wasCancelled(first));
    lane.release(first);
    try std.testing.expectEqual(@as(usize, 0), try directory.count());
    const second = try CopyHarness.read(lane, root, "b.xlsx", 4);
    try std.testing.expectEqual(Document.excel, second.completion.document.?);
    // One whose copy could not be written gives the place back too.
    directory.fail = .stage;
    try lane.copy(second);
    const failed = lane.take().?;
    try std.testing.expectEqual(State.failed, failed.completion.state);
    lane.release(failed);
    try std.testing.expect(!lane.whole_reserved and !lane.hasActive());
}

test "file preview descriptions say nothing of a file that was not reached" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "folder", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const lane = try TestLane.init();
    defer lane.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "text" });
    for ([_]struct { []const u8, State }{
        .{ "missing.txt", .missing },
        // A parent that is gone, or is a file by now, is a file that is gone.
        .{ "gone/a.txt", .missing },
        .{ "a.txt/b.txt", .missing },
        .{ "folder", .restricted },
        .{ "../outside.txt", .restricted },
    }) |case| for ([_]file_target.Target{ test_output, test_reference.file }) |target| {
        const described = try lane.read(.describe, target, root, case[0]);
        try std.testing.expectEqual(case[1], described.state);
        try std.testing.expect(described.description == null);
    };
}

test "file preview never opens a pipe" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.joinZ(std.testing.allocator, &.{ root, "pipe.txt" });
    defer std.testing.allocator.free(path);
    const create = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    if (create.mkfifo(path, 0o600) != 0) return error.SkipZigTest;
    const lane = try TestLane.init();
    defer lane.deinit();
    // Nothing writes to it: opening it would never return.
    const described = try lane.read(.describe, test_reference.file, root, "pipe.txt");
    try std.testing.expectEqual(State.restricted, described.state);
    const delivered = try lane.read(.deliver, test_reference.file, root, "pipe.txt");
    try std.testing.expectEqual(State.unsupported, delivered.state);
}

test "file preview descriptions hold no original or video slot and return their budget" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.jpg", .data = test_jpeg });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.mp4", .data = "\x00\x00\x00\x18ftypisom\x00\x00\x02\x00isomiso2" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.mp3", .data = test_mp3 });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const lane = try TestLane.init();
    defer lane.deinit();
    // Both image slots are held by deliveries, and so is the video slot.
    var held: [3]Taken = undefined;
    for (&held, 0..) |*slot, index| {
        var input = testInput(.{ .file = test_output }, root, if (index == 2) "a.mp4" else "a.jpg");
        input.completion_id = index + 1;
        try lane.lane.begin(input);
        slot.* = lane.lane.take().?;
        try std.testing.expectEqual(State.ready, slot.completion.state);
    }
    // Describing holds what it reads under the derivation budget, never an
    // original's slot: it answers while both are taken, and is busy only
    // when the budget it does use is.
    const described = try lane.read(.describe, test_output, root, "a.jpg");
    try std.testing.expectEqual(State.ready, described.state);
    lane.lane.source_bytes = max_derive_held_source_bytes - test_jpeg.len + 1;
    var input = testInput(.{ .file = test_output }, root, "a.jpg");
    input.mode = .describe;
    input.completion_id = 9;
    try lane.lane.begin(input);
    const refused = lane.lane.take().?;
    try std.testing.expectEqual(State.busy, refused.completion.state);
    try std.testing.expect(refused.completion.description == null);
    lane.lane.release(refused);
    lane.lane.source_bytes = 0;
    // A video is described without its slot.
    const video = try lane.read(.describe, test_output, root, "a.mp4");
    try std.testing.expectEqual(State.ready, video.state);
    try std.testing.expect(video.description.?.kind == .video);
    // So is audio, which waits for the same slot to be played.
    const audio = try lane.read(.describe, test_output, root, "a.mp3");
    try std.testing.expect(audio.description.?.kind == .audio);
    const waiting = try lane.read(.deliver, test_output, root, "a.mp3");
    try std.testing.expectEqual(State.busy, waiting.state);
    for (held) |taken| lane.lane.release(taken);
    for (0..3) |_| {
        const image = try lane.read(.describe, test_output, root, "a.jpg");
        try std.testing.expectEqual(Description{ .size_bytes = test_jpeg.len, .kind = .{ .image = .{ .width = 3, .height = 2 } } }, image.description.?);
    }
    try std.testing.expectEqual(@as(usize, 0), lane.lane.image_count);
    try std.testing.expectEqual(@as(usize, 0), lane.lane.image_bytes);
}

test "file preview derives every image's thumbnail and fits an original past the WebView limits" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var decoding: test_decoder = .{};
    const lane = try TestLane.initWith(&decoding);
    defer lane.deinit();
    // The wallpapers that once showed as file cards, as containers of the
    // same sizes: 3840 by 2160 in 12.9 MiB, past the byte limit, and 6016 by
    // 6016 in 853 KiB and in 7.8 MiB, past the pixel limit.
    const wide = try testPngOf(allocator, 3840, 2160, false, 13_500_000);
    defer allocator.free(wide);
    try tmp.dir.writeFile(io, .{ .sub_path = "wide.png", .data = wide });
    for ([_]struct { []const u8, usize }{ .{ "square.jpg", 873_472 }, .{ "heavy.jpg", 8_178_892 } }) |file| {
        const bytes = try allocator.alloc(u8, file[1]);
        defer allocator.free(bytes);
        @memset(bytes, 0);
        @memcpy(bytes[0..test_jpeg.len], testJpeg(6016, 6016));
        try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = bytes });
    }
    // A small one within every limit, with and without transparency.
    try tmp.dir.writeFile(io, .{ .sub_path = "small.jpg", .data = test_jpeg });

    const Expected = struct { name: []const u8, source: image_pixels.Size, reduced: image_pixels.Size, fitted: ?image_pixels.Size };
    for ([_]Expected{
        .{ .name = "wide.png", .source = .{ .width = 3840, .height = 2160 }, .reduced = .{ .width = 1024, .height = 576 }, .fitted = .{ .width = 3840, .height = 2160 } },
        .{ .name = "square.jpg", .source = .{ .width = 6016, .height = 6016 }, .reduced = .{ .width = 1024, .height = 1024 }, .fitted = .{ .width = 2880, .height = 2880 } },
        .{ .name = "heavy.jpg", .source = .{ .width = 6016, .height = 6016 }, .reduced = .{ .width = 1024, .height = 1024 }, .fitted = .{ .width = 2880, .height = 2880 } },
        .{ .name = "small.jpg", .source = .{ .width = 3, .height = 2 }, .reduced = .{ .width = 3, .height = 2 }, .fitted = null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        decoding.widest = 0;
        const thumbnail = try lane.read(.thumbnail, test_output, root, case.name);
        try std.testing.expectEqual(State.ready, thumbnail.state);
        const reduced_image = thumbnail.derived.?;
        try std.testing.expectEqual(case.source, reduced_image.source);
        try std.testing.expectEqual(case.reduced, reduced_image.size);
        try std.testing.expectEqual(case.reduced, thumbnail.content_facts.?.size);
        try std.testing.expectEqual(image_metadata.Format.jpeg, thumbnail.content_facts.?.format);
        try std.testing.expect(thumbnail.content_len <= reduced.max_bytes);
        // The platform never decodes more than the thumbnail needs, and a
        // thumbnail takes no original slot.
        try std.testing.expect(decoding.widest <= reduced.max_pixels);
        try std.testing.expectEqual(@as(usize, 0), thumbnail.held_image_bytes);

        const viewer = try lane.read(.deliver, test_output, root, case.name);
        try std.testing.expectEqual(State.ready, viewer.state);
        try std.testing.expectEqual(viewer.content_len, viewer.held_image_bytes);
        const fit = case.fitted orelse {
            // Within the limits the original itself is delivered.
            try std.testing.expect(viewer.derived == null);
            try std.testing.expectEqual(test_jpeg.len, viewer.content_len);
            continue;
        };
        const fitted_image = viewer.derived.?;
        try std.testing.expectEqual(fit, fitted_image.size);
        try std.testing.expectEqual(case.source, fitted_image.source);
        try std.testing.expectEqual(fit, viewer.content_facts.?.size);
        try std.testing.expect(viewer.content_len <= fitted.max_bytes);
        try std.testing.expect(fit.pixels() <= fitted.max_pixels and @max(fit.width, fit.height) <= fitted.max_side);
        try std.testing.expect(decoding.widest <= fitted.max_pixels);

        // Describing it says it is an image, at its own size.
        const described = try lane.read(.describe, test_output, root, case.name);
        try std.testing.expectEqual(case.source.width, described.description.?.kind.image.width);
    }
    // An image with transparency keeps it: its derived image is PNG.
    decoding.alpha = 200;
    const translucent = try lane.read(.thumbnail, test_output, root, "square.jpg");
    try std.testing.expectEqual(image_metadata.Format.png, translucent.content_facts.?.format);
    try std.testing.expect(translucent.content_len <= reduced.max_bytes);
    try std.testing.expectEqual(@as(usize, 0), lane.lane.image_count);
}

test "file preview keeps an image it will not decode a file, with its reason" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var decoding: test_decoder = .{};
    const lane = try TestLane.initWith(&decoding);
    defer lane.deinit();
    const apng = try testPng(allocator, true);
    defer allocator.free(apng);
    try tmp.dir.writeFile(io, .{ .sub_path = "huge.jpg", .data = testJpeg(20000, 20000) });
    try tmp.dir.writeFile(io, .{ .sub_path = "moving.png", .data = apng });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "plain text" });
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.mp4", .data = "\x00\x00\x00\x18ftypisom\x00\x00\x02\x00isomiso2" });
    try tmp.dir.writeFile(io, .{ .sub_path = "small.jpg", .data = test_jpeg });
    const beyond = try tmp.dir.createFile(io, "beyond.png", .{});
    try beyond.writeStreamingAll(io, "\x89PNG\r\n\x1a\n");
    try beyond.setLength(io, max_derive_source_bytes + 1);
    beyond.close(io);
    for ([_]struct { []const u8, State }{
        .{ "huge.jpg", .image_limit },
        .{ "beyond.png", .image_limit },
        .{ "moving.png", .animated_image },
        .{ "notes.txt", .unsupported },
        .{ "clip.mp4", .unsupported },
    }) |case| for ([_]Mode{ .thumbnail, .deliver }) |mode| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], @tagName(mode) });
        const outcome = try lane.read(mode, test_output, root, case[0]);
        // Text is still text, and an output's MP4 still plays, when delivered.
        if (mode == .deliver and (case[1] == .unsupported)) continue;
        try std.testing.expectEqual(case[1], outcome.state);
        try std.testing.expectEqual(@as(usize, 0), outcome.content_len);
    };
    // Nothing past the limits reached the decoder.
    try std.testing.expectEqual(@as(usize, 0), decoding.calls);
    // What the platform cannot decode shows nothing in place, and keeps
    // nothing held.
    decoding.fail = true;
    const undecodable = try lane.read(.thumbnail, test_output, root, "small.jpg");
    try std.testing.expectEqual(State.unsupported, undecodable.state);
    try std.testing.expectEqual(@as(usize, 1), decoding.calls);
    // An original within the limits is delivered without a decode.
    const original = try lane.read(.deliver, test_output, root, "small.jpg");
    try std.testing.expectEqual(State.ready, original.state);
    try std.testing.expectEqual(@as(usize, 1), decoding.calls);
}

test "file preview derivations are busy past their budgets and give them back" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var decoding: test_decoder = .{};
    const lane = try TestLane.initWith(&decoding);
    defer lane.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "small.jpg", .data = test_jpeg });
    for ([_]struct { *usize, usize }{
        .{ &lane.lane.source_bytes, max_derive_held_source_bytes - test_jpeg.len + 1 },
        .{ &lane.lane.buffer_bytes, max_derive_buffer_bytes - 3 * 2 * 4 + 1 },
    }) |budget| {
        budget[0].* = budget[1];
        var input = testInput(.{ .file = test_output }, root, "small.jpg");
        input.mode = .thumbnail;
        try lane.lane.begin(input);
        const taken = lane.lane.take().?;
        try std.testing.expectEqual(State.busy, taken.completion.state);
        try std.testing.expectEqual(@as(usize, 0), taken.completion.content.len);
        lane.lane.release(taken);
        // What the refused request had reserved is back; the rest is as it was.
        try std.testing.expectEqual(budget[1], budget[0].*);
        budget[0].* = 0;
        try std.testing.expectEqual(@as(usize, 0), lane.lane.source_bytes);
        try std.testing.expectEqual(@as(usize, 0), lane.lane.buffer_bytes);
    }
    const ready = try lane.read(.thumbnail, test_output, root, "small.jpg");
    try std.testing.expectEqual(State.ready, ready.state);
}
