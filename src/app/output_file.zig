//! Worker-only effects on explicitly selected Workspace files. This proves a
//! file, or the bytes, at a locator; it does not register a Product Output or
//! infer delivery from ordinary file references or tool text.
const std = @import("std");
const no_follow_file = @import("no_follow_file");
const builtin = @import("builtin");

pub fn absolutePath(allocator: std.mem.Allocator, root: []const u8, relative: []const u8) ![]u8 {
    if (!std.fs.path.isAbsolute(root)) return error.InvalidWorkspaceRoot;
    try validateTargetPath(relative);
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    if (builtin.os.tag == .windows) for (path) |*byte| {
        if (byte.* == '/') byte.* = '\\';
    };
    return path;
}

test "Windows reveal path normalizes nested Workspace separators" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const path = try absolutePath(std.testing.allocator, "C:\\Workspace", "results/中文/report.docx");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("C:\\Workspace\\results\\中文\\report.docx", path);
}

pub const max_file_bytes = 256 * 1024 * 1024;
/// What a delivery receipt can carry.
pub const max_path_bytes = 512;
/// What a file action may name: the Workspace path limits the Bridge accepts.
pub const max_target_path_bytes = 4096;
const max_target_segments = 64;
/// What one stable read of a file found: its first bytes, which say what it
/// is, and its modification time while it was read.
pub const Inspection = struct {
    pub const header_bytes = 32;
    size_bytes: u64,
    sha256: [32]u8,
    header: [header_bytes]u8 = @splat(0),
    header_len: u8 = 0,
    modified: std.Io.Timestamp,
    /// The number its disk has for the file.
    inode: std.Io.File.INode,

    pub fn headerView(self: *const Inspection) []const u8 {
        return self.header[0..self.header_len];
    }
};

/// Which file was at a path each time one was read, for as long as one Run.
/// What a file holds does not tell it from a copy; its number does, and stays
/// when the file is renamed. The Run's workers and AgentCore's callbacks read
/// at the same time, so every use but the release holds the lock.
pub const Readings = struct {
    mutex: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Reading) = .empty,

    pub const Held = struct { size_bytes: u64, modified_ns: i96, sha256: [32]u8 };
    const Reading = struct {
        path: []const u8,
        held: Held,
        inode: std.Io.File.INode,

        fn matches(self: *const Reading, path: []const u8, held: *const Held) bool {
            return std.meta.eql(self.held, held.*) and std.mem.eql(u8, self.path, path);
        }
    };

    pub fn init(allocator: std.mem.Allocator) Readings {
        return .{ .arena = .init(allocator) };
    }

    /// Takes no lock: its owner is released once the Run's execution is over,
    /// however it ended, and nothing reads through it any more.
    pub fn deinit(self: *Readings) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// One there is no memory for is left out, and its file is then one whose
    /// number is not known.
    pub fn add(self: *Readings, io: std.Io, path: []const u8, read_file: *const Inspection) void {
        // What a disk that numbers no files says of each.
        if (read_file.inode == 0) return;
        const held: Held = .{ .size_bytes = read_file.size_bytes, .modified_ns = read_file.modified.nanoseconds, .sha256 = read_file.sha256 };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items) |*known| if (known.inode == read_file.inode and known.matches(path, &held)) return;
        const allocator = self.arena.allocator();
        self.items.ensureUnusedCapacity(allocator, 1) catch return;
        self.items.appendAssumeCapacity(.{ .path = allocator.dupe(u8, path) catch return, .held = held, .inode = read_file.inode });
    }

    /// The number of the file that held this at a path. Asked by what was read
    /// and not by the path alone: another file may have been read there since.
    /// Two files that held the same leave it open which one is meant.
    pub fn inodeOf(self: *Readings, io: std.Io, path: []const u8, held: *const Held) ?std.Io.File.INode {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var found: ?std.Io.File.INode = null;
        for (self.items.items) |*known| if (known.matches(path, held)) {
            if (found != null) return null;
            found = known.inode;
        };
        return found;
    }
};

/// Entries of one folder that are looked through for a file.
const max_folder_entries = 4096;

pub const Request = struct {
    workspace_root: []const u8,
    relative_path: []const u8,
    main_thread_id: std.Thread.Id,
    test_after_chunk: if (builtin.is_test) ?Hook else void = if (builtin.is_test) null else {},
};

/// Which file a locator named when it was located.
pub const Proof = struct {
    root_inode: std.Io.File.INode,
    file: std.Io.File.Stat,
};

/// What opening a file by its name hands it to. The platform's own
/// capabilities are asked separately: this says only whether the type is one
/// that is looked at rather than run.
pub const OpenKind = enum { browser, office, app };

/// The one list of types a user may open in another application. The system
/// decides what opens a file by its extension alone, and a list of types that
/// run something can never be complete, so this names the types whose opening
/// is reading, playing or editing them.
///
/// Left out on purpose: `xml` (an Office install hands it on by its content, and
/// Word XML can hold macros), macro and legacy Office formats and `rtf` (no
/// content check covers them), `wmv`/`wma`/`asf` (script commands and licence
/// URLs), and every source type (many run, and what opens them differs by
/// machine).
const open_types = [_]struct { kind: OpenKind, extensions: []const []const u8 }{
    .{ .kind = .app, .extensions = &.{ "png", "jpg", "jpeg", "gif", "webp", "bmp", "tif", "tiff", "heic", "heif", "avif", "svg" } },
    .{ .kind = .app, .extensions = &.{ "mp4", "m4v", "mov", "webm", "mkv", "avi", "mpg", "mpeg" } },
    .{ .kind = .app, .extensions = &.{ "mp3", "wav", "m4a", "aac", "flac", "ogg", "oga", "opus" } },
    .{ .kind = .app, .extensions = &.{"pdf"} },
    .{ .kind = .office, .extensions = &.{ "docx", "xlsx", "pptx" } },
    .{ .kind = .app, .extensions = &.{ "txt", "md", "markdown", "log", "csv", "tsv", "json", "jsonl", "yaml", "yml", "toml", "srt", "vtt" } },
    .{ .kind = .app, .extensions = &.{ "zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz" } },
    .{ .kind = .browser, .extensions = &.{ "html", "htm" } },
};

/// By the last extension only, as the system itself decides.
pub fn openKind(path: []const u8) ?OpenKind {
    const extension = std.fs.path.extension(path);
    if (extension.len < 2) return null;
    for (open_types) |types| for (types.extensions) |candidate| {
        if (std.ascii.eqlIgnoreCase(extension[1..], candidate)) return types.kind;
    };
    return null;
}

/// Whether a page of the Task panel shows the file: a web page, or a PDF,
/// which the web component of both systems shows by itself.
pub fn shownInPage(path: []const u8) bool {
    return openKind(path) == .browser or std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".pdf");
}

pub const OfficeKind = enum {
    word,
    excel,
    powerpoint,

    pub fn fromPath(path: []const u8) ?OfficeKind {
        const extension = std.fs.path.extension(path);
        for ([_]struct { []const u8, OfficeKind }{ .{ ".docx", .word }, .{ ".xlsx", .excel }, .{ ".pptx", .powerpoint } }) |kind|
            if (std.ascii.eqlIgnoreCase(extension, kind[0])) return kind[1];
        return null;
    }

    pub fn contentType(self: OfficeKind) []const u8 {
        return switch (self) {
            .word => "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml",
            .excel => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml",
            .powerpoint => "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml",
        };
    }
};

/// Proves which regular file a locator names without reading it, so it has no
/// size to bound.
pub fn locate(io: std.Io, request: Request, cancelled: *const std.atomic.Value(bool)) !Proof {
    return locateAnd(io, request, cancelled, null);
}

/// Locates a file of a listed type. Only Office documents are also read: the
/// application that opens them runs what a mislabelled package holds. The rest
/// are opened by their extension, and content that does not match only fails
/// to open there.
pub fn inspectOpen(io: std.Io, request: Request, cancelled: *const std.atomic.Value(bool)) !Proof {
    const kind = openKind(request.relative_path) orelse return error.RestrictedOutput;
    const office: ?OfficeKind = if (kind == .office) OfficeKind.fromPath(request.relative_path) orelse return error.RestrictedOutput else null;
    return locateAnd(io, request, cancelled, office);
}

fn locateAnd(io: std.Io, request: Request, cancelled: *const std.atomic.Value(bool), office: ?OfficeKind) !Proof {
    if (std.Thread.getCurrentId() == request.main_thread_id) return error.MainThreadFileEffect;
    if (cancelled.load(.acquire)) return error.Cancelled;
    try validateTargetPath(request.relative_path);
    if (!std.fs.path.isAbsolute(request.workspace_root)) return error.InvalidWorkspaceRoot;
    var root = try openRoot(io, request.workspace_root);
    defer root.close(io);
    var file = try openScopedFile(io, root, request.relative_path);
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.NotRegularOutput;
    const proof: Proof = .{ .root_inode = (try root.stat(io)).inode, .file = stat };
    if (office) |kind| {
        if (stat.size > max_file_bytes) return error.OutputTooLarge;
        try inspectOfficeParts(io, file, kind, stat.size, cancelled);
    }
    try revalidateName(io, request, proof);
    return proof;
}

pub fn revalidateName(io: std.Io, request: Request, proof: Proof) !void {
    var root = try openRoot(io, request.workspace_root);
    defer root.close(io);
    if ((try root.stat(io)).inode != proof.root_inode) return error.OutputChanged;
    var file = try openScopedFile(io, root, request.relative_path);
    defer file.close(io);
    if (!stable(proof.file, try file.stat(io))) return error.OutputChanged;
}

/// Whether a file could not be opened because it is not there: the Workspace
/// itself opens, so its disk is present, and the file or a folder on the way
/// to it is not in it.
pub fn isGone(io: std.Io, workspace_root: []const u8, err: anyerror) bool {
    if (err != error.FileNotFound) return false;
    var root = openRoot(io, workspace_root) catch return false;
    root.close(io);
    return true;
}

/// The regular files right in the folder a request names, empty for the root,
/// that have one of these sizes. A folder that cannot be looked through to the
/// end is an error. The names are the caller's arena's.
pub fn filesOfSize(io: std.Io, arena: std.mem.Allocator, request: Request, sizes: []const u64, cancelled: *const std.atomic.Value(bool)) ![]const []const u8 {
    if (std.Thread.getCurrentId() == request.main_thread_id) return error.MainThreadFileEffect;
    if (cancelled.load(.acquire)) return error.Cancelled;
    if (request.relative_path.len != 0) try validateTargetPath(request.relative_path);
    var root = try openRoot(io, request.workspace_root);
    defer root.close(io);
    const walk = if (request.relative_path.len != 0) try walkDirectories(io, root, request.relative_path) else Walk{ .dir = root, .owned = false };
    defer walk.close(io);
    // The handle that leads to a folder on macOS cannot list it.
    var folder = try walk.dir.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer folder.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = folder.iterate();
    var seen: usize = 0;
    while (true) {
        if (cancelled.load(.acquire)) return error.Cancelled;
        const entry = (try entries.next(io)) orelse break;
        if (cancelled.load(.acquire)) return error.Cancelled;
        seen += 1;
        if (seen > max_folder_entries) return error.OutputFolderTooLarge;
        if (entry.kind != .file and entry.kind != .unknown) continue;
        const stat = folder.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (cancelled.load(.acquire)) return error.Cancelled;
        if (stat.kind == .file and std.mem.indexOfScalar(u64, sizes, stat.size) != null)
            try names.append(arena, try arena.dupe(u8, entry.name));
    }
    return names.items;
}

fn inspectOfficeParts(io: std.Io, file: std.Io.File, kind: OfficeKind, size: u64, cancelled: *const std.atomic.Value(bool)) !void {
    const allocator = std.heap.c_allocator;
    var io_buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &io_buffer);
    const signature = reader.interface.take(4) catch return error.RestrictedOutput;
    if (!std.mem.eql(u8, signature, &std.zip.local_file_header_sig)) return error.RestrictedOutput;
    try reader.seekTo(0);
    const directory = std.zip.Iterator.init(&reader) catch return error.RestrictedOutput;
    if (directory.cd_record_count == 0 or directory.cd_record_count > 4096 or directory.cd_zip_offset > size)
        return error.RestrictedOutput;

    const relationships = try readOfficeMetadata(allocator, &reader, directory, "_rels/.rels", cancelled);
    defer allocator.free(relationships);
    const main_part = try officeMainPart(relationships);
    const manifest = try readOfficeMetadata(allocator, &reader, directory, "[Content_Types].xml", cancelled);
    defer allocator.free(manifest);
    if (!std.mem.eql(u8, try officeContentType(manifest, main_part), kind.contentType())) return error.RestrictedOutput;
    const main = try findOfficeEntry(&reader, directory, main_part, cancelled);
    _ = try officeEntryData(&reader, main, main_part, directory.cd_zip_offset);
}

fn findOfficeEntry(reader: *std.Io.File.Reader, directory: std.zip.Iterator, name: []const u8, cancelled: *const std.atomic.Value(bool)) !std.zip.Iterator.Entry {
    var iterator = directory;
    var found: ?std.zip.Iterator.Entry = null;
    var storage: [max_path_bytes]u8 = undefined;
    while (iterator.next() catch return error.RestrictedOutput) |entry| {
        if (cancelled.load(.acquire)) return error.Cancelled;
        if (entry.filename_len != name.len) continue;
        try reader.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
        const candidate = storage[0..name.len];
        try reader.interface.readSliceAll(candidate);
        if (!std.ascii.eqlIgnoreCase(candidate, name)) continue;
        if (found != null) return error.RestrictedOutput;
        found = entry;
    }
    return found orelse error.RestrictedOutput;
}

fn readOfficeMetadata(allocator: std.mem.Allocator, reader: *std.Io.File.Reader, directory: std.zip.Iterator, name: []const u8, cancelled: *const std.atomic.Value(bool)) ![]u8 {
    const entry = try findOfficeEntry(reader, directory, name, cancelled);
    const max_metadata_bytes = 16 * 1024 * 1024;
    if (entry.flags.encrypted or entry.uncompressed_size > max_metadata_bytes or entry.compressed_size > max_metadata_bytes)
        return error.RestrictedOutput;
    try reader.seekTo(try officeEntryData(reader, entry, name, directory.cd_zip_offset));
    const bytes = readOfficeXml(allocator, &reader.interface, entry) catch return error.RestrictedOutput;
    errdefer allocator.free(bytes);
    if (bytes.len != entry.uncompressed_size or std.hash.Crc32.hash(bytes) != entry.crc32 or !std.unicode.utf8ValidateSlice(bytes))
        return error.RestrictedOutput;
    return bytes;
}

pub fn readOfficeXml(allocator: std.mem.Allocator, reader: *std.Io.Reader, entry: std.zip.Iterator.Entry) ![]u8 {
    const compressed = try allocator.alloc(u8, @intCast(entry.compressed_size));
    errdefer allocator.free(compressed);
    try reader.readSliceAll(compressed);
    if (entry.compression_method == .store) return compressed;
    if (entry.compression_method != .deflate) return error.RestrictedOutput;
    var source: std.Io.Reader = .fixed(compressed);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decoder: std.compress.flate.Decompress = .init(&source, .raw, &window);
    const decoded = try decoder.reader.allocRemaining(allocator, .limited64(entry.uncompressed_size + 1));
    allocator.free(compressed);
    return decoded;
}

test "Office inspection reads bounded deflate XML parts" {
    const compressed = "\xb3\x09\xa9\x2c\x48\x2d\xd6\xb7\x03\x00";
    var input: std.Io.Reader = .fixed(compressed);
    var entry = std.mem.zeroes(std.zip.Iterator.Entry);
    entry.compression_method = .deflate;
    entry.compressed_size = compressed.len;
    entry.uncompressed_size = "<Types/>".len;
    const decoded = try readOfficeXml(std.testing.allocator, &input, entry);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("<Types/>", decoded);
}

pub fn officeEntryData(reader: *std.Io.File.Reader, entry: std.zip.Iterator.Entry, name: []const u8, limit: u64) !u64 {
    if (entry.file_offset > limit or limit - entry.file_offset < @sizeOf(std.zip.LocalFileHeader)) return error.RestrictedOutput;
    try reader.seekTo(entry.file_offset);
    const header = try reader.interface.takeStruct(std.zip.LocalFileHeader, .little);
    if (!std.mem.eql(u8, &header.signature, &std.zip.local_file_header_sig) or header.filename_len != name.len or
        @as(u16, @bitCast(header.flags)) != @as(u16, @bitCast(entry.flags)) or header.compression_method != entry.compression_method)
        return error.RestrictedOutput;
    var local_name: [max_path_bytes]u8 = undefined;
    try reader.interface.readSliceAll(local_name[0..name.len]);
    if (!std.ascii.eqlIgnoreCase(local_name[0..name.len], name)) return error.RestrictedOutput;
    const offset = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + header.filename_len + header.extra_len;
    if (offset > limit or entry.compressed_size > limit - offset) return error.RestrictedOutput;
    return offset;
}

// OPC package metadata consists of a container with empty child elements.
const OfficeMetadata = struct {
    remaining: []const u8,
    root: []const u8,

    const whitespace = " \t\r\n";
    const Tag = struct {
        name: []const u8,
        attributes: []const u8,
        empty: bool,

        fn attribute(tag: Tag, wanted: []const u8) !?[]const u8 {
            var input = tag.attributes;
            var found: ?[]const u8 = null;
            while (input.len != 0) {
                const end = std.mem.indexOfAny(u8, input, whitespace ++ "=") orelse return error.RestrictedOutput;
                const name = input[0..end];
                input = std.mem.trimStart(u8, input[end..], whitespace);
                if (name.len == 0 or input.len == 0 or input[0] != '=') return error.RestrictedOutput;
                input = std.mem.trimStart(u8, input[1..], whitespace);
                if (input.len < 2 or (input[0] != '"' and input[0] != '\'')) return error.RestrictedOutput;
                const close = std.mem.indexOfScalar(u8, input[1..], input[0]) orelse return error.RestrictedOutput;
                if (std.mem.eql(u8, name, wanted)) {
                    if (found != null) return error.RestrictedOutput;
                    found = input[1..][0..close];
                }
                input = input[close + 2 ..];
                if (input.len != 0 and std.mem.indexOfScalar(u8, whitespace, input[0]) == null) return error.RestrictedOutput;
                input = std.mem.trimStart(u8, input, whitespace);
            }
            return found;
        }

        fn localName(tag: Tag) []const u8 {
            const colon = std.mem.lastIndexOfScalar(u8, tag.name, ':') orelse return tag.name;
            return tag.name[colon + 1 ..];
        }
    };

    fn init(bytes: []const u8, name: []const u8, namespace: []const u8) !OfficeMetadata {
        var metadata: OfficeMetadata = .{
            .remaining = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes,
            .root = "",
        };
        const root = try metadata.readTag();
        if (root.empty or !std.mem.eql(u8, root.localName(), name)) return error.RestrictedOutput;
        var storage: [max_path_bytes]u8 = undefined;
        const xmlns = if (std.mem.indexOfScalar(u8, root.name, ':')) |colon|
            std.fmt.bufPrint(&storage, "xmlns:{s}", .{root.name[0..colon]}) catch return error.RestrictedOutput
        else
            "xmlns";
        if (!std.mem.eql(u8, (try root.attribute(xmlns)) orelse "", namespace)) return error.RestrictedOutput;
        metadata.root = root.name;
        return metadata;
    }

    fn skipMisc(metadata: *OfficeMetadata) !void {
        while (true) {
            metadata.remaining = std.mem.trimStart(u8, metadata.remaining, whitespace);
            const terminator: []const u8 = if (std.mem.startsWith(u8, metadata.remaining, "<!--"))
                "-->"
            else if (std.mem.startsWith(u8, metadata.remaining, "<?"))
                "?>"
            else
                return;
            const end = std.mem.indexOf(u8, metadata.remaining, terminator) orelse return error.RestrictedOutput;
            metadata.remaining = metadata.remaining[end + terminator.len ..];
        }
    }

    fn readTag(metadata: *OfficeMetadata) !Tag {
        try metadata.skipMisc();
        if (metadata.remaining.len == 0 or metadata.remaining[0] != '<') return error.RestrictedOutput;
        const end = std.mem.indexOfScalar(u8, metadata.remaining, '>') orelse return error.RestrictedOutput;
        const body = std.mem.trimEnd(u8, metadata.remaining[1..end], whitespace);
        metadata.remaining = metadata.remaining[end + 1 ..];
        if (body.len == 0 or std.mem.indexOfAny(u8, body, "<!") != null) return error.RestrictedOutput;
        const empty = body[body.len - 1] == '/' and body[0] != '/';
        const inner = if (empty) body[0 .. body.len - 1] else body;
        const name_end = std.mem.indexOfAny(u8, inner, whitespace) orelse inner.len;
        if (name_end == 0) return error.RestrictedOutput;
        return .{ .name = inner[0..name_end], .attributes = std.mem.trim(u8, inner[name_end..], whitespace), .empty = empty };
    }

    fn next(metadata: *OfficeMetadata) !?Tag {
        const entry = try metadata.readTag();
        if (entry.name[0] == '/') {
            if (!std.mem.eql(u8, entry.name[1..], metadata.root) or entry.attributes.len != 0) return error.RestrictedOutput;
            try metadata.skipMisc();
            if (metadata.remaining.len != 0) return error.RestrictedOutput;
            return null;
        }
        if (!entry.empty) {
            const closing = try metadata.readTag();
            if (closing.name[0] != '/' or closing.attributes.len != 0 or !std.mem.eql(u8, closing.name[1..], entry.name))
                return error.RestrictedOutput;
        }
        return entry;
    }

    fn matches(metadata: OfficeMetadata, entry: Tag, name: []const u8) bool {
        const colon = std.mem.lastIndexOfScalar(u8, metadata.root, ':') orelse return std.mem.eql(u8, entry.name, name);
        const prefix = metadata.root[0 .. colon + 1];
        return std.mem.startsWith(u8, entry.name, prefix) and std.mem.eql(u8, entry.name[prefix.len..], name);
    }
};

pub fn officeMainPart(bytes: []const u8) ![]const u8 {
    var metadata = try OfficeMetadata.init(bytes, "Relationships", "http://schemas.openxmlformats.org/package/2006/relationships");
    var part: ?[]const u8 = null;
    while (try metadata.next()) |entry| {
        if (!metadata.matches(entry, "Relationship")) continue;
        const kind = (try entry.attribute("Type")) orelse return error.RestrictedOutput;
        if (!std.mem.eql(u8, kind, "http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument") and
            !std.mem.eql(u8, kind, "http://purl.oclc.org/ooxml/officeDocument/relationships/officeDocument")) continue;
        const mode = (try entry.attribute("TargetMode")) orelse "Internal";
        const target = (try entry.attribute("Target")) orelse return error.RestrictedOutput;
        if (part != null or !std.mem.eql(u8, mode, "Internal")) return error.RestrictedOutput;
        const name = if (std.mem.startsWith(u8, target, "/")) target[1..] else target;
        validatePath(name) catch return error.RestrictedOutput;
        if (std.mem.indexOfAny(u8, name, "#&") != null) return error.RestrictedOutput;
        part = name;
    }
    return part orelse error.RestrictedOutput;
}

pub fn officeContentType(bytes: []const u8, part: []const u8) ![]const u8 {
    var metadata = try OfficeMetadata.init(bytes, "Types", "http://schemas.openxmlformats.org/package/2006/content-types");
    var matching_override: ?[]const u8 = null;
    var matching_default: ?[]const u8 = null;
    while (try metadata.next()) |entry| {
        if (metadata.matches(entry, "Override")) {
            const name = (try entry.attribute("PartName")) orelse return error.RestrictedOutput;
            if (name.len == 0 or name[0] != '/' or !std.ascii.eqlIgnoreCase(name[1..], part)) continue;
            if (matching_override != null) return error.RestrictedOutput;
            matching_override = (try entry.attribute("ContentType")) orelse return error.RestrictedOutput;
        } else if (metadata.matches(entry, "Default")) {
            const extension = (try entry.attribute("Extension")) orelse return error.RestrictedOutput;
            const actual = std.fs.path.extension(part);
            if (actual.len == 0 or !std.ascii.eqlIgnoreCase(extension, actual[1..])) continue;
            if (matching_default != null) return error.RestrictedOutput;
            matching_default = (try entry.attribute("ContentType")) orelse return error.RestrictedOutput;
        }
    }
    return matching_override orelse matching_default orelse error.RestrictedOutput;
}

test "Office package metadata may start with a byte order mark" {
    const relationships = "\xef\xbb\xbf<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" ++
        "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>";
    try std.testing.expectEqualStrings("xl/workbook.xml", try officeMainPart(relationships));
    const manifest = "\xef\xbb\xbf<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">" ++
        "<Default Extension=\"xml\" ContentType=\"application/xml\"/></Types>";
    try std.testing.expectEqualStrings("application/xml", try officeContentType(manifest, "xl/workbook.xml"));
}

/// What a delivery receipt may name, the same wherever it was written: a
/// Workspace on one platform may be read on the other.
pub fn validatePath(path: []const u8) error{InvalidOutputPath}!void {
    try validateSegments(path, max_path_bytes, 32);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len > 255) return error.InvalidOutputPath;
        try validateWindowsName(part);
    }
}

/// What a file action may name on this platform: every path the Bridge and
/// File Preview accept, except one the platform itself cannot hold.
pub fn validateTargetPath(path: []const u8) error{InvalidOutputPath}!void {
    try validateTargetPathFor(if (builtin.os.tag == .windows) .windows else .posix, path);
}

const PathPlatform = enum { windows, posix };

fn validateTargetPathFor(platform: PathPlatform, path: []const u8) error{InvalidOutputPath}!void {
    try validateSegments(path, max_target_path_bytes, max_target_segments);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| switch (platform) {
        .posix => if (part.len > 255) return error.InvalidOutputPath,
        .windows => {
            const units = std.unicode.calcUtf16LeLen(part) catch return error.InvalidOutputPath;
            if (units > 255) return error.InvalidOutputPath;
            try validateWindowsName(part);
        },
    };
}

/// A relative path that stays below its root, on either platform.
fn validateSegments(path: []const u8, max_bytes: usize, max_segments: usize) error{InvalidOutputPath}!void {
    if (path.len == 0 or path.len > max_bytes or !std.unicode.utf8ValidateSlice(path))
        return error.InvalidOutputPath;
    for (path) |byte| if (std.ascii.isControl(byte) or byte == '\\' or byte == ':')
        return error.InvalidOutputPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > max_segments or part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return error.InvalidOutputPath;
    }
}

/// Characters, endings and device names Win32 gives another meaning.
fn validateWindowsName(name: []const u8) error{InvalidOutputPath}!void {
    if (std.mem.indexOfAny(u8, name, "<>\"|?*") != null or name[name.len - 1] == '.' or name[name.len - 1] == ' ')
        return error.InvalidOutputPath;
    const base = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL" }) |device|
        if (std.ascii.eqlIgnoreCase(base, device)) return error.InvalidOutputPath;
    if (base.len == 4 and (std.ascii.eqlIgnoreCase(base[0..3], "COM") or
        std.ascii.eqlIgnoreCase(base[0..3], "LPT")) and base[3] >= '1' and base[3] <= '9')
        return error.InvalidOutputPath;
}

/// Borrowed request bytes and cancellation owner must live through this call.
/// The admitting Product owner separately validates Task/Run/Workspace authority.
pub fn inspect(io: std.Io, request: Request, cancelled: *const std.atomic.Value(bool)) !Inspection {
    try validatePath(request.relative_path);
    return read(io, request, cancelled, null);
}

/// Copies the file as it is now, from one stable read. Destination is a
/// caller-owned empty temporary file, never the published Save As name. The
/// caller discards it on every failure and publishes it only after authority is
/// revalidated. What was delivered earlier does not decide what is saved.
pub fn copyCurrent(io: std.Io, request: Request, cancelled: *const std.atomic.Value(bool), destination: std.Io.File) !void {
    _ = try read(io, request, cancelled, destination);
}

/// One selected Save As transaction. Construction and release only own bytes;
/// stage/publish/discard perform all filesystem effects on a worker. The caller
/// must authorize publication after stage copied one stable read.
pub const Save = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    main_thread_id: std.Thread.Id,
    storage: []u8,
    root: []const u8,
    relative: []const u8,
    destination: []const u8,
    pending: ?Pending = null,

    const Pending = struct {
        parent: std.Io.Dir,
        parent_identity: std.Io.File.Stat,
        previous: ?std.Io.File.Stat,
        atomic_file: std.Io.File.Atomic,
        copied_identity: ?std.Io.File.Stat = null,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, request: Request, destination: []const u8) !Save {
        try validateTargetPath(request.relative_path);
        if (request.workspace_root.len == 0 or request.workspace_root.len > std.Io.Dir.max_path_bytes or
            !std.fs.path.isAbsolute(request.workspace_root) or !std.unicode.utf8ValidateSlice(request.workspace_root))
            return error.InvalidWorkspaceRoot;
        if (!std.fs.path.isAbsolute(destination) or destination.len > 4096 or
            !std.unicode.utf8ValidateSlice(destination)) return error.InvalidOutputDestination;
        for (destination) |byte| if (std.ascii.isControl(byte)) return error.InvalidOutputDestination;
        try validateTargetPath(std.fs.path.basename(destination));
        const storage = try allocator.alloc(u8, request.workspace_root.len + request.relative_path.len + destination.len);
        const root = storage[0..request.workspace_root.len];
        const relative = storage[root.len..][0..request.relative_path.len];
        const target = storage[root.len + relative.len ..];
        @memcpy(root, request.workspace_root);
        @memcpy(relative, request.relative_path);
        @memcpy(target, destination);
        return .{ .allocator = allocator, .io = io, .main_thread_id = request.main_thread_id, .storage = storage, .root = root, .relative = relative, .destination = target };
    }

    pub fn deinit(self: *Save) void {
        std.debug.assert(self.pending == null);
        self.allocator.free(self.storage);
        self.* = undefined;
    }

    pub fn stage(self: *Save, cancelled: *const std.atomic.Value(bool)) !void {
        try self.requireWorker();
        self.stageInner(cancelled) catch |err| {
            self.discard() catch return error.OutputCleanupFailed;
            return err;
        };
    }

    fn stageInner(self: *Save, cancelled: *const std.atomic.Value(bool)) !void {
        try self.requireWorker();
        if (self.pending != null) return error.InvalidOutputDestination;
        if (cancelled.load(.acquire)) return error.Cancelled;
        const parent_path = std.fs.path.dirname(self.destination) orelse return error.InvalidOutputDestination;
        var parent = try openRoot(self.io, parent_path);
        var parent_owned = true;
        errdefer if (parent_owned) parent.close(self.io);
        const parent_identity = try parent.stat(self.io);
        const basename = std.fs.path.basename(self.destination);
        const previous = try destinationStat(self.io, parent, basename);
        // Reject selecting the source itself, including another name for the
        // same inode on the same volume. A different volume can reuse an inode.
        if (previous) |existing| {
            var source_root = try openRoot(self.io, self.root);
            defer source_root.close(self.io);
            var source = try openScopedFile(self.io, source_root, self.relative);
            defer source.close(self.io);
            const source_stat = try source.stat(self.io);
            const same_volume = if (builtin.os.tag == .windows)
                std.ascii.eqlIgnoreCase(std.fs.path.diskDesignator(self.root), std.fs.path.diskDesignator(self.destination))
            else
                true;
            if (same_volume and existing.inode == source_stat.inode) return error.SameOutputDestination;
        }
        const atomic_file = try parent.createFileAtomic(self.io, basename, .{ .replace = true, .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) });
        self.pending = .{ .parent = parent, .parent_identity = parent_identity, .previous = previous, .atomic_file = atomic_file };
        parent_owned = false;
        // std Atomic creates a write-only Windows handle. Byte-copy validation
        // also needs read attributes, so retain a read/write handle to that
        // same exclusive temporary name before copying.
        if (builtin.os.tag == .windows) {
            const temporary_name = std.fmt.hex(self.pending.?.atomic_file.file_basename_hex);
            const readable = try no_follow_file.open(parent, self.io, &temporary_name, .{ .mode = .read_write, .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true });
            self.pending.?.atomic_file.file.close(self.io);
            self.pending.?.atomic_file.file = readable;
        }
        try copyCurrent(self.io, .{ .workspace_root = self.root, .relative_path = self.relative, .main_thread_id = self.main_thread_id }, cancelled, self.pending.?.atomic_file.file);
        self.pending.?.copied_identity = try self.pending.?.atomic_file.file.stat(self.io);
    }

    /// Only called after the Product owner's publication decision. Cancellation
    /// is no longer accepted once that decision has committed this operation.
    pub fn publish(self: *Save) !void {
        try self.requireWorker();
        self.publishInner() catch |err| {
            self.discard() catch return error.OutputCleanupFailed;
            return err;
        };
        try self.discard();
    }

    fn publishInner(self: *Save) !void {
        try self.requireWorker();
        const pending = if (self.pending) |*value| value else return error.InvalidOutputDestination;
        var named_parent = try openRoot(self.io, std.fs.path.dirname(self.destination).?);
        defer named_parent.close(self.io);
        if ((try named_parent.stat(self.io)).inode != pending.parent_identity.inode) return error.OutputDestinationChanged;
        const current = try destinationStat(self.io, pending.parent, std.fs.path.basename(self.destination));
        if (pending.previous) |old| {
            if (current == null or !stable(old, current.?)) return error.OutputDestinationChanged;
        } else if (current != null) return error.OutputDestinationChanged;
        const temporary_name = std.fmt.hex(pending.atomic_file.file_basename_hex);
        var named_temporary = try pending.parent.openFile(self.io, &temporary_name, .{ .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true });
        const named_identity = named_temporary.stat(self.io) catch |err| {
            named_temporary.close(self.io);
            return err;
        };
        named_temporary.close(self.io);
        const copied_identity = try pending.atomic_file.file.stat(self.io);
        if (!stable(named_identity, copied_identity) or pending.copied_identity == null or
            !stable(pending.copied_identity.?, copied_identity)) return error.OutputCopyChanged;
        try pending.atomic_file.replace(self.io);
    }

    /// std Atomic.deinit intentionally ignores deletion errors. Observe cleanup
    /// explicitly here so an external destination cannot leave a hidden failure.
    /// Every handle closes even if deletion is refused; callers must report it.
    pub fn discard(self: *Save) !void {
        try self.requireWorker();
        var pending = self.pending orelse return;
        self.pending = null;
        var cleanup_failed = false;
        if (pending.atomic_file.file_open) {
            pending.atomic_file.file.close(self.io);
            pending.atomic_file.file_open = false;
        }
        if (pending.atomic_file.file_exists) {
            const temporary_name = std.fmt.hex(pending.atomic_file.file_basename_hex);
            pending.parent.deleteFile(self.io, &temporary_name) catch {
                cleanup_failed = true;
            };
            pending.atomic_file.file_exists = false;
        }
        pending.atomic_file.deinit(self.io);
        pending.parent.close(self.io);
        if (cleanup_failed) return error.OutputCleanupFailed;
    }

    fn requireWorker(self: *const Save) !void {
        if (std.Thread.getCurrentId() == self.main_thread_id) return error.MainThreadFileEffect;
    }
};

fn destinationStat(io: std.Io, parent: std.Io.Dir, basename: []const u8) !?std.Io.File.Stat {
    var file = parent.openFile(io, basename, .{ .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.InvalidOutputDestination;
    return stat;
}

fn read(io: std.Io, request: Request, cancelled: *const std.atomic.Value(bool), copy: ?std.Io.File) !Inspection {
    if (std.Thread.getCurrentId() == request.main_thread_id) return error.MainThreadFileEffect;
    try validateTargetPath(request.relative_path);
    if (request.workspace_root.len == 0 or request.workspace_root.len > std.Io.Dir.max_path_bytes or
        !std.fs.path.isAbsolute(request.workspace_root) or !std.unicode.utf8ValidateSlice(request.workspace_root))
        return error.InvalidWorkspaceRoot;
    for (request.workspace_root) |byte| if (std.ascii.isControl(byte)) return error.InvalidWorkspaceRoot;
    if (cancelled.load(.acquire)) return error.Cancelled;
    var root = try openRoot(io, request.workspace_root);
    defer root.close(io);
    const root_before = try root.stat(io);
    var file = try openScopedFile(io, root, request.relative_path);
    defer file.close(io);
    const before = try file.stat(io);
    if (before.kind != .file) return error.NotRegularOutput;
    if (before.size > max_file_bytes) return error.OutputTooLarge;
    const destination_before: ?std.Io.File.Stat = if (copy) |destination| destination: {
        const stat = try destination.stat(io);
        if (stat.kind != .file or stat.size != 0 or stat.inode == before.inode) return error.InvalidOutputDestination;
        break :destination stat;
    } else null;
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    var header: [Inspection.header_bytes]u8 = @splat(0);
    var header_len: u8 = 0;
    while (offset < before.size) {
        if (cancelled.load(.acquire)) return error.Cancelled;
        const amount: usize = @intCast(@min(before.size - offset, buffer.len));
        const count = try file.readPositionalAll(io, buffer[0..amount], offset);
        if (count != amount) return error.OutputChanged;
        if (offset == 0) {
            header_len = @intCast(@min(count, header.len));
            @memcpy(header[0..header_len], buffer[0..header_len]);
        }
        hash.update(buffer[0..count]);
        if (copy) |destination| try destination.writePositionalAll(io, buffer[0..count], offset);
        offset += count;
        if (builtin.is_test) if (request.test_after_chunk) |hook| try hook.call_fn(hook.context);
    }
    if (cancelled.load(.acquire)) return error.Cancelled;
    const after = try file.stat(io);
    if (!stable(before, after)) return error.OutputChanged;
    // An open handle may still refer to a moved/replaced name. Re-open the
    // authorized root and locator before publishing an inspection receipt.
    var named_root = try openRoot(io, request.workspace_root);
    defer named_root.close(io);
    if ((try named_root.stat(io)).inode != root_before.inode) return error.OutputChanged;
    var named_file = try openScopedFile(io, named_root, request.relative_path);
    defer named_file.close(io);
    if (!stable(after, try named_file.stat(io))) return error.OutputChanged;
    if (cancelled.load(.acquire)) return error.Cancelled;
    const result: Inspection = .{ .size_bytes = offset, .sha256 = hash.finalResult(), .header = header, .header_len = header_len, .modified = before.mtime, .inode = before.inode };
    if (copy) |destination| {
        try destination.sync(io);
        const actual = try destination.stat(io);
        if (actual.kind != .file or actual.inode != destination_before.?.inode or actual.size != result.size_bytes)
            return error.OutputCopyChanged;
        if (cancelled.load(.acquire)) return error.Cancelled;
    }
    return result;
}

fn stable(before: std.Io.File.Stat, after: std.Io.File.Stat) bool {
    return before.kind == after.kind and before.inode == after.inode and before.size == after.size and
        std.meta.eql(before.mtime, after.mtime) and std.meta.eql(before.ctime, after.ctime);
}

/// Open a regular image source beneath an already authorized absolute root.
pub fn openImageSource(io: std.Io, path: []const u8, relative: []const u8) !std.Io.File {
    try validateTargetPath(relative);
    var dir = try openRoot(io, path);
    defer dir.close(io);
    var file = try openScopedFile(io, dir, relative);
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularOutput;
    return file;
}

/// The directory a walk below a root reached: the root itself, borrowed, or
/// a directory the walk opened and the caller closes.
const Walk = struct {
    dir: std.Io.Dir,
    owned: bool,

    fn close(self: Walk, io: std.Io) void {
        if (self.owned) self.dir.close(io);
    }
};

/// Opens each `/`-separated directory of `path` below `root` in turn, never
/// through a link.
fn walkDirectories(io: std.Io, root: std.Io.Dir, path: []const u8) !Walk {
    var walk: Walk = .{ .dir = root, .owned = false };
    errdefer walk.close(io);
    var names = std.mem.splitScalar(u8, path, '/');
    while (names.next()) |name| {
        var child = try openWithoutLinks(io, walk.dir, name);
        errdefer child.close(io);
        // Windows' no-follow flag on a multi-component file open protects
        // only the last component. Inspect every intermediate directory.
        try rejectReparse(child.handle);
        if ((try child.stat(io)).kind != .directory) return error.RestrictedOutput;
        walk.close(io);
        walk = .{ .dir = child, .owned = true };
    }
    return walk;
}

/// The directory `path` names below `root`, opened the way a file below it
/// is: component by component, never through a link.
pub fn openScopedDirectory(io: std.Io, root: std.Io.Dir, path: []const u8) !std.Io.Dir {
    if (path.len == 0) return error.InvalidOutputPath;
    const walk = try walkDirectories(io, root, path);
    std.debug.assert(walk.owned);
    return walk.dir;
}

/// A regular file below `root`, opened as `openScopedFile` opens one, except
/// that on POSIX the open itself does not wait: a FIFO or a device put at
/// the name after any check opens at once, its handle says what it is, and
/// it is closed unread. What is checked is the handle that is read.
pub fn openScopedRegular(io: std.Io, root: std.Io.Dir, path: []const u8) !std.Io.File {
    const last = std.mem.lastIndexOfScalar(u8, path, '/');
    const walk = if (last) |index| try walkDirectories(io, root, path[0..index]) else Walk{ .dir = root, .owned = false };
    defer walk.close(io);
    const name = path[if (last) |index| index + 1 else 0..];
    if (builtin.os.tag == .windows) {
        const file = try no_follow_file.open(walk.dir, io, name, .{
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
        });
        errdefer file.close(io);
        try rejectReparse(file.handle);
        if ((try file.stat(io)).kind != .file) return error.NotRegularOutput;
        return file;
    }
    const posix = std.posix;
    var flags: posix.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true };
    if (@hasField(posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(posix.O, "NOCTTY")) flags.NOCTTY = true;
    if (@hasField(posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    const fd = posix.openat(walk.dir.handle, name, flags, 0) catch |err| return switch (err) {
        // The name is a link.
        error.SymLinkLoop => error.RestrictedOutput,
        // A FIFO without a writer or a device can refuse the open outright.
        error.IsDir, error.WouldBlock, error.NoDevice, error.DeviceBusy => error.NotRegularOutput,
        else => |other| other,
    };
    // Only stat and close see the handle before its flag is cleared below,
    // and neither depends on it.
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularOutput;
    // A regular file reads as one whatever the flag says; clear it so the
    // handle is the ordinary blocking one every reader expects.
    const current: usize = while (true) {
        const rc = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
        switch (posix.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            else => return error.Unexpected,
        }
    };
    const cleared = current & ~@as(usize, 1 << @bitOffsetOf(posix.O, "NONBLOCK"));
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, cleared))) {
        .SUCCESS => break,
        .INTR => continue,
        else => return error.Unexpected,
    };
    return file;
}

fn openScopedFile(io: std.Io, root: std.Io.Dir, path: []const u8) !std.Io.File {
    const last = std.mem.lastIndexOfScalar(u8, path, '/');
    const walk = if (last) |index| try walkDirectories(io, root, path[0..index]) else Walk{ .dir = root, .owned = false };
    defer walk.close(io);
    const current = walk.dir;
    const name = path[if (last) |index| index + 1 else 0..];
    // Opening a pipe waits for whoever writes to it and would hold the worker.
    // No Windows directory holds one.
    if (builtin.os.tag != .windows and (try current.statFile(io, name, .{ .follow_symlinks = false })).kind != .file)
        return error.NotRegularOutput;
    const file = try no_follow_file.open(current, io, name, .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    });
    errdefer file.close(io);
    try rejectReparse(file.handle);
    return file;
}

/// The directory an absolute `path` names, for the file effects that work
/// below one: a Workspace, or the folder a copy is saved in. No link is
/// followed on the way, and `.` and `..` are refused. Entries below it can be
/// opened, created and renamed; on macOS the handle cannot list them.
///
/// macOS opens it in one step, never its parents. Those can be folders the
/// user did not choose, such as Downloads, and opening one makes the system
/// ask the user and hold the call until they answer.
pub fn openRoot(io: std.Io, path: []const u8) !std.Io.Dir {
    var parts = std.fs.path.componentIterator(path);
    const volume = parts.root() orelse return error.InvalidWorkspaceRoot;
    if (builtin.os.tag == .macos) {
        // The system would follow these; it refuses only links.
        while (parts.next()) |part| if (isStep(part.name)) return error.InvalidWorkspaceRoot;
        return openWithoutLinks(io, .cwd(), path);
    }
    var current = try std.Io.Dir.openDirAbsolute(io, volume, .{ .access_sub_paths = true, .follow_symlinks = false });
    errdefer current.close(io);
    try rejectReparse(current.handle);
    if ((try current.stat(io)).kind != .directory) return error.InvalidWorkspaceRoot;
    while (parts.next()) |part| {
        if (isStep(part.name)) return error.InvalidWorkspaceRoot;
        var child = try current.openDir(io, part.name, .{ .access_sub_paths = true, .follow_symlinks = false });
        errdefer child.close(io);
        try rejectReparse(child.handle);
        if ((try child.stat(io)).kind != .directory) return error.InvalidWorkspaceRoot;
        current.close(io);
        current = child;
    }
    return current;
}

fn isStep(name: []const u8) bool {
    return std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
}

/// Opens the directory `path` names from `parent`. On macOS `path` may have
/// several components and none of them may be a link; elsewhere it is one
/// name, and a caller on Windows still asks `rejectReparse` about the result.
fn openWithoutLinks(io: std.Io, parent: std.Io.Dir, path: []const u8) !std.Io.Dir {
    if (builtin.os.tag != .macos)
        return parent.openDir(io, path, .{ .access_sub_paths = true, .follow_symlinks = false });
    // What std's own open does first: a cancelled task stops here, and a NUL
    // is no part of a path.
    try io.checkCancel();
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.BadPathName;
    const handle = std.posix.openat(parent.handle, path, @bitCast(darwin.pass_through), 0) catch |err| return switch (err) {
        // A link is not a directory, which is what macOS answers for one when
        // only the last name is looked at: one reason, however it is opened.
        error.SymLinkLoop => error.NotDir,
        else => |other| other,
    };
    return .{ .handle = handle };
}

/// The open(2) flags of <sys/fcntl.h> that Zig 0.16 does not name. macOS 13,
/// the oldest one supported, has both.
const darwin = struct {
    /// With `O_DIRECTORY` this is `O_SEARCH`: the right to pass through the
    /// directory, not to list it, which is all that opening an entry takes.
    const O_EXEC: u32 = 0x4000_0000;
    /// Refuses a link in any component, where `O_NOFOLLOW` looks at the last
    /// one only. The system refuses the two together with `EINVAL`, so
    /// `O_NOFOLLOW` must not be added back. Zig calls this bit `ALERT`.
    const O_NOFOLLOW_ANY: u32 = 0x2000_0000;

    const pass_through: u32 = O_EXEC | O_NOFOLLOW_ANY |
        @as(u32, @bitCast(std.posix.O{ .DIRECTORY = true, .CLOEXEC = true }));
};

fn rejectReparse(handle: std.Io.File.Handle) !void {
    if (builtin.os.tag != .windows) return;
    const w = std.os.windows;
    var information: w.FILE.ATTRIBUTE_TAG_INFO = undefined;
    var status: w.IO_STATUS_BLOCK = undefined;
    if (w.ntdll.NtQueryInformationFile(handle, &status, &information, @sizeOf(@TypeOf(information)), .AttributeTag) != .SUCCESS or @as(w.FILE.ATTRIBUTE, @bitCast(information.FileAttributes)).REPARSE_POINT) return error.RestrictedOutput;
}

const Hook = struct { context: *anyopaque, call_fn: *const fn (*anyopaque) anyerror!void };

const TestWork = struct {
    request: Request,
    cancelled: std.atomic.Value(bool) = .init(false),
    result: anyerror!Inspection = error.NotStarted,
    copy: ?std.Io.File = null,

    fn run(self: *TestWork) void {
        self.result = read(std.testing.io, self.request, &self.cancelled, self.copy);
    }
    fn execute(self: *TestWork) !Inspection {
        const thread = try std.Thread.spawn(.{}, run, .{self});
        thread.join();
        return self.result;
    }
};

test "output paths reject escape, alternate streams, devices and ambiguous aliases" {
    for ([_][]const u8{ "", "/file", "../file", "a/../file", "a//file", "a/./file", "C:/file", "a\\file", "file:stream", "NUL.txt", "com1", "a/aux", "file.", "file ", "a/\x00b", "a/*", "\xff" }) |value|
        try std.testing.expectError(error.InvalidOutputPath, validatePath(value));
    try validatePath("成果/最终报告.docx");
    try validatePath("some folder/results.csv");
}

test "a file action may name what a receipt cannot, and refuses only what its platform does" {
    const part = "a" ** 200;
    const receipt = part ++ "/" ++ part ++ "/" ++ ("b" ** 110);
    comptime std.debug.assert(receipt.len == max_path_bytes);
    try validatePath(receipt);
    try std.testing.expectError(error.InvalidOutputPath, validatePath(receipt ++ "b"));
    try validatePath("d/" ** 31 ++ "a");
    try std.testing.expectError(error.InvalidOutputPath, validatePath("d/" ** 32 ++ "a"));
    const longest = (part ++ "/") ** 20 ++ ("c" ** 76);
    comptime std.debug.assert(longest.len == max_target_path_bytes);
    for ([_]PathPlatform{ .windows, .posix }) |platform| {
        for ([_][]const u8{ receipt ++ "b", longest, "d/" ** 63 ++ "a", "some folder/结果.csv", "a.b.c" }) |value|
            try validateTargetPathFor(platform, value);
        for ([_][]const u8{ "", longest ++ "c", "d/" ** 64 ++ "a", "/file", "../file", "a/../file", "a//file", "a/./file", "C:/file", "a\\file", "file:stream", "a/\x00b", "a\x7fb", "\xff" }) |value|
            try std.testing.expectError(error.InvalidOutputPath, validateTargetPathFor(platform, value));
    }
    // A name is as long as its file system counts it.
    try validateTargetPathFor(.windows, "中" ** 255);
    try std.testing.expectError(error.InvalidOutputPath, validateTargetPathFor(.windows, "中" ** 256));
    try validateTargetPathFor(.windows, "𠀀" ** 127);
    try std.testing.expectError(error.InvalidOutputPath, validateTargetPathFor(.windows, "𠀀" ** 128));
    try validateTargetPathFor(.posix, "中" ** 85);
    try std.testing.expectError(error.InvalidOutputPath, validateTargetPathFor(.posix, "中" ** 86));
    for ([_][]const u8{ "a?b", "a/*", "<a>", "a|b", "\"a\"", "NUL.txt", "com1", "a/aux", "file.", "file " }) |value| {
        try validateTargetPathFor(.posix, value);
        try std.testing.expectError(error.InvalidOutputPath, validateTargetPathFor(.windows, value));
        try std.testing.expectError(error.InvalidOutputPath, validatePath(value));
    }
}

test "a file action never opens a pipe" {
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
    // Nothing writes to it: opening it would never return.
    var locating: TestLocate = .{ .request = .{ .workspace_root = root, .relative_path = "pipe.txt", .main_thread_id = std.Thread.getCurrentId() } };
    try std.testing.expectError(error.NotRegularOutput, locating.execute());
}

test "a file action reaches the names and depths the Workspace shows" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // 85 of these fill a POSIX name; a Windows one holds three times as many.
    const long_name = "中" ** (if (builtin.os.tag == .windows) 100 else 80) ++ ".md";
    const deep = "d/" ** 40;
    try tmp.dir.createDirPath(io, deep ++ "end");
    try tmp.dir.writeFile(io, .{ .sub_path = long_name, .data = "text" });
    try tmp.dir.writeFile(io, .{ .sub_path = deep ++ "end/a.md", .data = "text" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    for ([_][]const u8{ long_name, deep ++ "end/a.md" }) |name| {
        var locating: TestLocate = .{ .request = .{ .workspace_root = root, .relative_path = name, .main_thread_id = std.Thread.getCurrentId() } };
        _ = try locating.execute();
        const destination = try std.fs.path.join(std.testing.allocator, &.{ root, "copy " ++ long_name });
        defer std.testing.allocator.free(destination);
        var save = try Save.init(std.testing.allocator, io, locating.request, destination);
        save.deinit();
    }
}

const TestLocate = struct {
    request: Request,
    cancelled: std.atomic.Value(bool) = .init(false),
    open: bool = false,
    result: anyerror!Proof = error.NotStarted,

    fn run(self: *TestLocate) void {
        self.result = if (self.open) inspectOpen(std.testing.io, self.request, &self.cancelled) else locate(std.testing.io, self.request, &self.cancelled);
    }
    fn execute(self: *TestLocate) !Proof {
        const thread = try std.Thread.spawn(.{}, run, .{self});
        thread.join();
        return self.result;
    }
};

test "the open list names every type once and decides by the last extension alone" {
    const listed = [_]struct { OpenKind, []const u8 }{
        .{ .app, "png jpg jpeg gif webp bmp tif tiff heic heif avif svg" },
        .{ .app, "mp4 m4v mov webm mkv avi mpg mpeg" },
        .{ .app, "mp3 wav m4a aac flac ogg oga opus" },
        .{ .app, "pdf" },
        .{ .office, "docx xlsx pptx" },
        .{ .app, "txt md markdown log csv tsv json jsonl yaml yml toml srt vtt" },
        .{ .app, "zip 7z rar tar gz tgz bz2 xz" },
        .{ .browser, "html htm" },
    };
    var count: usize = 0;
    for (listed) |group| {
        var names = std.mem.splitScalar(u8, group[1], ' ');
        while (names.next()) |name| {
            count += 1;
            var buffer: [64]u8 = undefined;
            const lower = try std.fmt.bufPrint(&buffer, "docs.exe/结果.exe.{s}", .{name});
            try std.testing.expectEqual(@as(?OpenKind, group[0]), openKind(lower));
            const dot = lower.len - name.len;
            for (lower[dot..]) |*byte| byte.* = std.ascii.toUpper(byte.*);
            try std.testing.expectEqual(@as(?OpenKind, group[0]), openKind(lower));
            lower[dot] = name[0];
            try std.testing.expectEqual(@as(?OpenKind, group[0]), openKind(lower));
        }
    }
    try std.testing.expectEqual(@as(usize, 55), count);
    var total: usize = 0;
    for (open_types) |types| total += types.extensions.len;
    try std.testing.expectEqual(count, total);
    for (open_types, 0..) |types, at| for (types.extensions, 0..) |extension, index| {
        for (open_types[at..], at..) |other, other_at| for (other.extensions, 0..) |candidate, other_index| {
            if (other_at == at and other_index == index) continue;
            try std.testing.expect(!std.mem.eql(u8, extension, candidate));
        };
    };

    var refused = std.mem.splitScalar(u8, "exe bat cmd com scr pif cpl msc msi msix appx reg lnk url scf inf hta wsf wsh vbs vbe js jse mjs ps1 psm1 sh bash py pyw rb pl php jar class dll sys application gadget library-ms settingcontent-ms " ++
        "command tool terminal workflow scpt applescript app pkg dmg webloc inetloc fileloc action osax " ++
        "xml xhtml mht mhtml svgz chm doc dot docm dotx dotm xls xlt xlsm xlsb xltx xltm xll ppt pps pptm ppsx potx ppam odt ods odp rtf " ++
        "wmv wma asf m3u m3u8 pls ts tsx jsx java c h cpp cs go rs zig swift kt sql css scss ini cfg conf tex epub ico psd ics vcf eml msg iso img vhd torrent png~ docx# html5 htmx", ' ');
    while (refused.next()) |name| {
        var buffer: [64]u8 = undefined;
        try std.testing.expectEqual(@as(?OpenKind, null), openKind(try std.fmt.bufPrint(&buffer, "结果.png.{s}", .{name})));
    }
    for ([_][]const u8{ "README", ".png", ".html", "docs.png/README", "docs/.docx", "a.", "a.png.", "", "png" }) |path|
        try std.testing.expectEqual(@as(?OpenKind, null), openKind(path));
    // Every Office type is checked against the package its name says.
    for (open_types) |types| for (types.extensions) |extension| {
        const name = try std.mem.concat(std.testing.allocator, u8, &.{ "a.", extension });
        defer std.testing.allocator.free(name);
        try std.testing.expectEqual(types.kind == .office, OfficeKind.fromPath(name) != null);
    };
}

test "a page shows web pages and PDF files, by the last extension alone" {
    for ([_][]const u8{ "a.html", "成果/季报.HTM", "a.pdf", "成果/合同.v2.PDF" }) |path| try std.testing.expect(shownInPage(path));
    for ([_][]const u8{ "a.pdf.exe", "a.docx", "a.svg", "a.md", ".pdf", "pdf", "a.pdf/README", "" }) |path| try std.testing.expect(!shownInPage(path));
}

test "opening reads only Office documents and refuses what the list does not name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    // A document name is a claim the package has to support; every other name
    // is only a name, however large the file is.
    for ([_][]const u8{ "a.docx", "a.xlsx", "a.pptx", "a.pdf", "a.csv", "a.html", "a.PNG", "a.exe", "a" }) |name|
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "plain text" });
    const large = try tmp.dir.createFile(io, "large.mp4", .{});
    try large.setLength(io, max_file_bytes + 1);
    large.close(io);
    var work: TestLocate = .{ .open = true, .request = .{ .workspace_root = root, .relative_path = "", .main_thread_id = std.Thread.getCurrentId() } };
    for ([_][]const u8{ "a.pdf", "a.csv", "a.html", "a.PNG", "large.mp4" }) |name| {
        work.request.relative_path = name;
        _ = try work.execute();
    }
    for ([_][]const u8{ "a.docx", "a.xlsx", "a.pptx", "a.exe", "a" }) |name| {
        work.request.relative_path = name;
        try std.testing.expectError(error.RestrictedOutput, work.execute());
    }
}

test "locating proves which file a name is without reading it or bounding its size" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "docs", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/a.md", .data = "one" });
    const large = try tmp.dir.createFile(io, "large.mp4", .{});
    try large.setLength(io, max_file_bytes + 1);
    large.close(io);
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var work: TestLocate = .{ .request = .{ .workspace_root = root, .relative_path = "docs/a.md", .main_thread_id = std.Thread.getCurrentId() } };
    try std.testing.expectError(error.MainThreadFileEffect, locate(io, work.request, &work.cancelled));
    const proof = try work.execute();
    try std.testing.expectEqual(@as(u64, 3), proof.file.size);
    try revalidateName(io, work.request, proof);
    work.request.relative_path = "large.mp4";
    try std.testing.expectEqual(@as(u64, max_file_bytes + 1), (try work.execute()).file.size);
    work.request.relative_path = "docs";
    if (work.execute()) |_| return error.DirectoryLocated else |_| {}
    work.request.relative_path = "docs/missing.md";
    try std.testing.expectError(error.FileNotFound, work.execute());
    work.request.relative_path = "../docs/a.md";
    try std.testing.expectError(error.InvalidOutputPath, work.execute());
    work.request.relative_path = "docs/a.md";
    work.cancelled.store(true, .release);
    try std.testing.expectError(error.Cancelled, work.execute());
    // The name is the same and the file is not.
    try tmp.dir.writeFile(io, .{ .sub_path = "replacement.md", .data = "two" });
    try tmp.dir.rename("replacement.md", tmp.dir, "docs/a.md", io);
    try std.testing.expectError(error.OutputChanged, revalidateName(io, work.request, proof));
}

test "output copy takes the current bytes and preserves existing destination files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source.txt", .data = "abc" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var work: TestWork = .{ .request = .{ .workspace_root = root, .relative_path = "source.txt", .main_thread_id = std.Thread.getCurrentId() } };
    const destination = try tmp.dir.createFile(std.testing.io, "new.tmp", .{ .read = true, .exclusive = true });
    defer destination.close(std.testing.io);
    try std.testing.expectError(error.MainThreadFileEffect, copyCurrent(std.testing.io, work.request, &work.cancelled, destination));
    work.copy = destination;
    _ = try work.execute();
    var bytes: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try destination.readPositionalAll(std.testing.io, &bytes, 0));
    try std.testing.expectEqualStrings("abc", &bytes);
    const existing = try tmp.dir.createFile(std.testing.io, "existing.txt", .{ .read = true, .exclusive = true });
    defer existing.close(std.testing.io);
    try existing.writeStreamingAll(std.testing.io, "keep");
    work.copy = existing;
    try std.testing.expectError(error.InvalidOutputDestination, work.execute());
    var kept: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try existing.readPositionalAll(std.testing.io, &kept, 0));
    try std.testing.expectEqualStrings("keep", &kept);
    // Caller must supply a fresh private file, never truncate an existing name.
    work.copy = destination;
    try std.testing.expectError(error.InvalidOutputDestination, work.execute());
    const other = try tmp.dir.createFile(std.testing.io, "other.tmp", .{ .read = true, .exclusive = true });
    defer other.close(std.testing.io);
    work.copy = other;
    // The file as it is now is what is saved, whatever it was before.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source.txt", .data = "abd" });
    _ = try work.execute();
    try std.testing.expectEqual(@as(usize, 3), try other.readPositionalAll(std.testing.io, &bytes, 0));
    try std.testing.expectEqualStrings("abd", &bytes);
}

test "output inspection rejects the main thread and computes complete worker-only file digests" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "abc.txt", .data = "abc" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.txt", .data = "" });
    try tmp.dir.createDir(std.testing.io, "成果", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "成果/最终报告.docx", .data = "abc" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var work: TestWork = .{ .request = .{ .workspace_root = root, .relative_path = "abc.txt", .main_thread_id = std.Thread.getCurrentId() } };
    try std.testing.expectError(error.MainThreadFileEffect, inspect(std.testing.io, work.request, &work.cancelled));
    const result = try work.execute();
    try std.testing.expectEqual(@as(u64, 3), result.size_bytes);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &std.fmt.bytesToHex(result.sha256, .lower));
    // The first bytes say what the file is.
    try std.testing.expectEqualStrings("abc", result.headerView());
    work.request.relative_path = "empty.txt";
    const empty = try work.execute();
    try std.testing.expectEqual(@as(u64, 0), empty.size_bytes);
    try std.testing.expectEqual(@as(usize, 0), empty.headerView().len);
    try std.testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &std.fmt.bytesToHex(empty.sha256, .lower));
    work.request.relative_path = "成果/最终报告.docx";
    const nested = try work.execute();
    try std.testing.expectEqualSlices(u8, &result.sha256, &nested.sha256);
    var long_bytes = [_]u8{'a'} ** (64 * 1024 + 1);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "long.bin", .data = &long_bytes });
    work.request.relative_path = "long.bin";
    const first = try work.execute();
    long_bytes[long_bytes.len - 1] = 'b';
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "long.bin", .data = &long_bytes });
    const second = try work.execute();
    try std.testing.expectEqual(@as(u64, long_bytes.len), first.size_bytes);
    try std.testing.expect(!std.mem.eql(u8, &first.sha256, &second.sha256));
    try std.testing.expectEqualSlices(u8, long_bytes[0..Inspection.header_bytes], first.headerView());
    work.request.relative_path = "missing.txt";
    try std.testing.expectError(error.FileNotFound, work.execute());
    work.cancelled.store(true, .release);
    try std.testing.expectError(error.Cancelled, work.execute());
}

test "output inspection bounds actual reads and detects changes or cancellation between chunks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const large = try tmp.dir.createFile(std.testing.io, "large.bin", .{});
    try large.setLength(std.testing.io, max_file_bytes + 1);
    large.close(std.testing.io);
    var work: TestWork = .{ .request = .{ .workspace_root = root, .relative_path = "large.bin", .main_thread_id = std.Thread.getCurrentId() } };
    try std.testing.expectError(error.OutputTooLarge, work.execute());
    const bytes = [_]u8{'a'} ** (64 * 1024 + 1);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "changing.bin", .data = &bytes });
    const Fault = struct {
        dir: std.Io.Dir,
        cancelled: *std.atomic.Value(bool),
        mode: enum { truncate, replace, cancel } = .truncate,
        fired: bool = false,
        fn run(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.fired) return;
            self.fired = true;
            switch (self.mode) {
                .cancel => self.cancelled.store(true, .release),
                .truncate => {
                    const file = try self.dir.openFile(std.testing.io, "changing.bin", .{ .mode = .read_write });
                    defer file.close(std.testing.io);
                    try file.setLength(std.testing.io, 0);
                },
                .replace => {
                    try self.dir.rename("changing.bin", self.dir, "old.bin", std.testing.io);
                    try self.dir.writeFile(std.testing.io, .{ .sub_path = "changing.bin", .data = &bytes });
                },
            }
        }
    };
    var fault: Fault = .{ .dir = tmp.dir, .cancelled = &work.cancelled };
    work.request.relative_path = "changing.bin";
    work.request.test_after_chunk = .{ .context = &fault, .call_fn = Fault.run };
    try std.testing.expectError(error.OutputChanged, work.execute());
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "changing.bin", .data = &bytes });
    fault.fired = false;
    fault.mode = .replace;
    try std.testing.expectError(error.OutputChanged, work.execute());
    fault.fired = false;
    fault.mode = .cancel;
    try std.testing.expectError(error.Cancelled, work.execute());
}

test "output inspection refuses a Windows junction at a relative ancestor or Workspace root" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    try tmp.dir.createDir(std.testing.io, "outside", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside/private.txt", .data = "outside authority" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const result = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "mklink", "/J", "workspace\\linked", "outside" },
        .cwd = .{ .path = root },
        .create_no_window = true,
    });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expect(result.term == .exited and result.term.exited == 0);
    const workspace = try std.fs.path.join(std.testing.allocator, &.{ root, "workspace" });
    defer std.testing.allocator.free(workspace);
    var work: TestWork = .{ .request = .{ .workspace_root = workspace, .relative_path = "linked/private.txt", .main_thread_id = std.Thread.getCurrentId() } };
    if (work.execute()) |_| return error.TestUnexpectedResult else |_| {}
    const linked = try std.fs.path.join(std.testing.allocator, &.{ workspace, "linked" });
    defer std.testing.allocator.free(linked);
    if (openImageSource(std.testing.io, workspace, "linked/private.txt")) |file| {
        file.close(std.testing.io);
        return error.UnexpectedImageAccess;
    } else |_| {}
    if (openImageSource(std.testing.io, linked, "private.txt")) |file| {
        file.close(std.testing.io);
        return error.UnexpectedImageAccess;
    } else |_| {}
    work.request.workspace_root = linked;
    work.request.relative_path = "private.txt";
    if (work.execute()) |_| return error.TestUnexpectedResult else |_| {}
    const outside = try tmp.dir.readFileAlloc(std.testing.io, "outside/private.txt", std.testing.allocator, .limited(100));
    defer std.testing.allocator.free(outside);
    try std.testing.expectEqualStrings("outside authority", outside);
}

const TestSave = struct {
    save: *Save,
    operation: enum { stage, publish, discard },
    cancelled: std.atomic.Value(bool) = .init(false),
    result: anyerror!void = error.NotStarted,
    fn run(self: *TestSave) void {
        self.result = switch (self.operation) {
            .stage => self.save.stage(&self.cancelled),
            .publish => self.save.publish(),
            .discard => self.save.discard(),
        };
    }
    fn execute(self: *TestSave) !void {
        const thread = try std.Thread.spawn(.{}, run, .{self});
        thread.join();
        return self.result;
    }
};

fn expectSaveContents(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    const actual = try dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

fn expectSaveFiles(dir: std.Io.Dir, expected: usize) !void {
    var readable = try dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer readable.close(std.testing.io);
    var iterator = readable.iterate();
    var count: usize = 0;
    while (try iterator.next(std.testing.io)) |_| count += 1;
    try std.testing.expectEqual(expected, count);
}

test "Save As stages the current bytes without changing the selected target then atomically publishes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source.txt", .data = "abc" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "最终结果.txt", .data = "keep me" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const selected = try std.fs.path.join(std.testing.allocator, &.{ root, "最终结果.txt" });
    defer std.testing.allocator.free(selected);
    var source: TestWork = .{ .request = .{ .workspace_root = root, .relative_path = "source.txt", .main_thread_id = std.Thread.getCurrentId() } };
    _ = try source.execute();
    var save = try Save.init(std.testing.allocator, std.testing.io, source.request, selected);
    defer save.deinit();
    var stage: TestSave = .{ .save = &save, .operation = .stage };
    // The file was inspected, and then edited again before it is saved.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source.txt", .data = "edited later" });
    try stage.execute();
    try expectSaveContents(tmp.dir, "最终结果.txt", "keep me");
    try expectSaveFiles(tmp.dir, 3);
    var publish: TestSave = .{ .save = &save, .operation = .publish };
    try publish.execute();
    try expectSaveContents(tmp.dir, "最终结果.txt", "edited later");
    try expectSaveContents(tmp.dir, "source.txt", "edited later");
    try expectSaveFiles(tmp.dir, 2);
}

test "Save As cancellation, discard and a missing source preserve existing bytes and remove staging" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source.txt", .data = "abc" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target.txt", .data = "original target" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const selected = try std.fs.path.join(std.testing.allocator, &.{ root, "target.txt" });
    defer std.testing.allocator.free(selected);
    var source: TestWork = .{ .request = .{ .workspace_root = root, .relative_path = "source.txt", .main_thread_id = std.Thread.getCurrentId() } };
    _ = try source.execute();
    var save = try Save.init(std.testing.allocator, std.testing.io, source.request, selected);
    defer save.deinit();
    var stage: TestSave = .{ .save = &save, .operation = .stage };
    stage.cancelled.store(true, .release);
    try std.testing.expectError(error.Cancelled, stage.execute());
    try expectSaveFiles(tmp.dir, 2);
    stage.cancelled.store(false, .release);
    try stage.execute();
    var discard: TestSave = .{ .save = &save, .operation = .discard };
    try discard.execute();
    try expectSaveContents(tmp.dir, "target.txt", "original target");
    try expectSaveFiles(tmp.dir, 2);
    try tmp.dir.deleteFile(std.testing.io, "source.txt");
    try std.testing.expectError(error.FileNotFound, stage.execute());
    try expectSaveContents(tmp.dir, "target.txt", "original target");
    try expectSaveFiles(tmp.dir, 1);
}

test "Save As refuses a target modified after selection or newly occupied before publication" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source.txt", .data = "abc" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const selected = try std.fs.path.join(std.testing.allocator, &.{ root, "target.txt" });
    defer std.testing.allocator.free(selected);
    var source: TestWork = .{ .request = .{ .workspace_root = root, .relative_path = "source.txt", .main_thread_id = std.Thread.getCurrentId() } };
    _ = try source.execute();
    var save = try Save.init(std.testing.allocator, std.testing.io, source.request, selected);
    defer save.deinit();
    var stage: TestSave = .{ .save = &save, .operation = .stage };
    var publish: TestSave = .{ .save = &save, .operation = .publish };
    try stage.execute();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target.txt", .data = "new occupant" });
    try std.testing.expectError(error.OutputDestinationChanged, publish.execute());
    try expectSaveContents(tmp.dir, "target.txt", "new occupant");
    try expectSaveFiles(tmp.dir, 2);
    try stage.execute();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target.txt", .data = "modified during copy approval" });
    try std.testing.expectError(error.OutputDestinationChanged, publish.execute());
    try expectSaveContents(tmp.dir, "target.txt", "modified during copy approval");
    try expectSaveFiles(tmp.dir, 2);
}

test "Save As refuses source overwrite and main thread effects and releases allocation failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "source.txt", .data = "abc" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const selected = try std.fs.path.join(std.testing.allocator, &.{ root, "source.txt" });
    defer std.testing.allocator.free(selected);
    var source: TestWork = .{ .request = .{ .workspace_root = root, .relative_path = "source.txt", .main_thread_id = std.Thread.getCurrentId() } };
    _ = try source.execute();
    var save = try Save.init(std.testing.allocator, std.testing.io, source.request, selected);
    defer save.deinit();
    var stage: TestSave = .{ .save = &save, .operation = .stage };
    try std.testing.expectError(error.MainThreadFileEffect, save.stage(&stage.cancelled));
    try std.testing.expectError(error.SameOutputDestination, stage.execute());
    try expectSaveContents(tmp.dir, "source.txt", "abc");
    try expectSaveFiles(tmp.dir, 1);
    const Harness = struct {
        fn init(allocator: std.mem.Allocator, request: Request, path: []const u8) !void {
            var candidate = try Save.init(allocator, std.testing.io, request, path);
            defer candidate.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.init, .{ source.request, selected });
}

/// Folders as they are for a user who chose only `chosen/workspace` and
/// `chosen/saved`: `chosen` can be passed through and not listed. macOS
/// answers its own privacy question at the same call, with a prompt no test
/// can show, so what must not be opened is made unreadable instead.
const TestChosen = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    workspace: []u8,

    fn init() !TestChosen {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "chosen/workspace/sub");
        try tmp.dir.createDirPath(io, "chosen/saved");
        try tmp.dir.writeFile(io, .{ .sub_path = "chosen/workspace/sub/report.txt", .data = "abc" });
        try tmp.dir.writeFile(io, .{ .sub_path = "chosen/saved/existing.txt", .data = "keep me" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
        errdefer std.testing.allocator.free(root);
        const workspace = try std.fs.path.join(std.testing.allocator, &.{ root, "chosen/workspace" });
        errdefer std.testing.allocator.free(workspace);
        return .{ .tmp = tmp, .root = root, .workspace = workspace };
    }

    fn permit(self: *TestChosen, path: []const u8, mode: std.posix.mode_t) !void {
        try self.tmp.dir.setFilePermissions(std.testing.io, path, .fromMode(mode), .{});
    }

    fn deinit(self: *TestChosen) void {
        for ([_][]const u8{ "chosen", "chosen/saved", "chosen/workspace" }) |path| self.permit(path, 0o700) catch {};
        std.testing.allocator.free(self.workspace);
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn request(self: *const TestChosen) Request {
        return .{ .workspace_root = self.workspace, .relative_path = "sub/report.txt", .main_thread_id = std.Thread.getCurrentId() };
    }

    fn saveAs(self: *TestChosen, name: []const u8) !void {
        const destination = try std.fs.path.join(std.testing.allocator, &.{ self.root, "chosen/saved", name });
        defer std.testing.allocator.free(destination);
        var save = try Save.init(std.testing.allocator, std.testing.io, self.request(), destination);
        defer save.deinit();
        var step: TestSave = .{ .save = &save, .operation = .stage };
        try step.execute();
        step.operation = .publish;
        try step.execute();
    }
};

test "a Workspace is read and a copy saved without opening the folders above" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var chosen: TestChosen = try .init();
    defer chosen.deinit();
    try chosen.permit("chosen", 0o111);
    // The condition the rest stands on: the folder above cannot be opened.
    try std.testing.expectError(error.AccessDenied, chosen.tmp.dir.openDir(io, "chosen", .{}));

    var delivered: TestWork = .{ .request = chosen.request() };
    try std.testing.expectEqual(@as(u64, 3), (try delivered.execute()).size_bytes);
    var located: TestLocate = .{ .request = chosen.request() };
    try std.testing.expectEqual(@as(u64, 3), (try located.execute()).file.size);
    const image = try openImageSource(io, chosen.workspace, "sub/report.txt");
    image.close(io);

    try chosen.saveAs("new.txt");
    try expectSaveContents(chosen.tmp.dir, "chosen/saved/new.txt", "abc");
    try chosen.saveAs("existing.txt");
    try expectSaveContents(chosen.tmp.dir, "chosen/saved/existing.txt", "abc");
}

test "Save As passes through its folder and writes there without listing it" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var chosen: TestChosen = try .init();
    defer chosen.deinit();
    try chosen.permit("chosen/saved", 0o311);
    try std.testing.expectError(error.AccessDenied, chosen.tmp.dir.openDir(std.testing.io, "chosen/saved", .{}));
    try chosen.saveAs("new.txt");
    try chosen.saveAs("existing.txt");
    try chosen.permit("chosen/saved", 0o700);
    try expectSaveContents(chosen.tmp.dir, "chosen/saved/new.txt", "abc");
    try expectSaveContents(chosen.tmp.dir, "chosen/saved/existing.txt", "abc");
    // Nothing staged is left beside them.
    var saved = try chosen.tmp.dir.openDir(std.testing.io, "chosen/saved", .{});
    defer saved.close(std.testing.io);
    try expectSaveFiles(saved, 2);
}

test "a link anywhere in the path of a folder reads as no directory, and a step as no path" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var chosen: TestChosen = try .init();
    defer chosen.deinit();
    try chosen.tmp.dir.symLink(io, "chosen", "linked", .{ .is_directory = true });
    try chosen.tmp.dir.symLink(io, "workspace", "chosen/linked", .{ .is_directory = true });
    try chosen.tmp.dir.symLink(io, "sub", "chosen/workspace/linked", .{ .is_directory = true });
    for ([_]struct { []const u8, anyerror }{
        .{ "linked/workspace", error.NotDir },
        .{ "chosen/linked", error.NotDir },
        .{ "chosen/linked/", error.NotDir },
        .{ "chosen/linked/sub", error.NotDir },
        .{ "chosen/../chosen/workspace", error.InvalidWorkspaceRoot },
        .{ "chosen/./workspace", error.InvalidWorkspaceRoot },
        .{ "chosen/workspace/..", error.InvalidWorkspaceRoot },
        .{ "chosen/workspace/sub/report.txt", error.NotDir },
        .{ "chosen/workspace/sub/report.txt/below", error.NotDir },
        .{ "chosen/missing", error.FileNotFound },
    }) |case| {
        const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ chosen.root, case[0] });
        defer std.testing.allocator.free(path);
        errdefer std.debug.print("path: {s}\n", .{case[0]});
        if (openRoot(io, path)) |dir| {
            dir.close(io);
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(case[1], @as(anyerror, err));
    }
    try std.testing.expectError(error.InvalidWorkspaceRoot, openRoot(io, "chosen/workspace"));
    // Below the root the same link is refused the same way.
    var below: TestWork = .{ .request = chosen.request() };
    below.request.relative_path = "linked/report.txt";
    try std.testing.expectError(error.NotDir, below.execute());
}

test "a reading is known by its path and all it held, and by nothing where two files held it or the disk has no numbers" {
    const io = std.testing.io;
    var readings: Readings = .init(std.testing.allocator);
    defer readings.deinit();
    const Case = struct {
        fn read(byte: u8, modified_ns: i96, inode: std.Io.File.INode) Inspection {
            return .{ .size_bytes = 4, .sha256 = @splat(byte), .modified = .{ .nanoseconds = modified_ns }, .inode = inode };
        }
        fn held(byte: u8, modified_ns: i96) Readings.Held {
            return .{ .size_bytes = 4, .sha256 = @splat(byte), .modified_ns = modified_ns };
        }
    };
    // One path, and another file at it each time. The first stays known, as
    // does one that was read and never shown.
    for (&[_]Inspection{ Case.read(1, 10, 7), Case.read(1, 10, 7), Case.read(2, 10, 8), Case.read(1, 11, 9) }) |*read_file|
        readings.add(io, "report.docx", read_file);
    try std.testing.expectEqual(@as(usize, 3), readings.items.items.len);
    try std.testing.expectEqual(7, readings.inodeOf(io, "report.docx", &Case.held(1, 10)).?);
    try std.testing.expectEqual(8, readings.inodeOf(io, "report.docx", &Case.held(2, 10)).?);
    try std.testing.expectEqual(9, readings.inodeOf(io, "report.docx", &Case.held(1, 11)).?);
    try std.testing.expectEqual(null, readings.inodeOf(io, "report.docx", &Case.held(2, 11)));
    try std.testing.expectEqual(null, readings.inodeOf(io, "other.docx", &Case.held(1, 10)));
    // Two files that cannot be told apart by what is known of them.
    readings.add(io, "report.docx", &Case.read(2, 10, 12));
    try std.testing.expectEqual(null, readings.inodeOf(io, "report.docx", &Case.held(2, 10)));
    readings.add(io, "stick.docx", &Case.read(1, 10, 0));
    try std.testing.expectEqual(null, readings.inodeOf(io, "stick.docx", &Case.held(1, 10)));
}

test "a reading there is no memory for is left out" {
    const io = std.testing.io;
    for (0..3) |fail_index| {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = fail_index });
        var readings: Readings = .init(failing.allocator());
        defer readings.deinit();
        const read_file: Inspection = .{ .size_bytes = 4, .sha256 = @splat(1), .modified = .{ .nanoseconds = 10 }, .inode = 7 };
        // Longer than an arena takes up with what it has.
        const path = "a/" ** 2048 ++ "report.docx";
        readings.add(io, path, &read_file);
        const known = readings.inodeOf(io, path, &.{ .size_bytes = 4, .modified_ns = 10, .sha256 = @splat(1) });
        try std.testing.expectEqual(failing.has_induced_failure, known == null);
    }
}
