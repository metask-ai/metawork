const std = @import("std");
const no_follow_file = @import("no_follow_file");
const builtin = @import("builtin");
const ArchivePayload = @import("archive_payload.zig");

pub const Limits = struct {
    max_files: usize = 512,
    max_total_bytes: u64 = 64 * 1024 * 1024,
    max_file_bytes: u64 = 16 * 1024 * 1024,
    max_path_bytes: usize = 512,
    max_component_bytes: usize = 128,
    max_archive_bytes: u64 = 32 * 1024 * 1024,
};

const default_max_files = 512;
const default_max_path_bytes = 512;
const default_max_component_bytes = 128;

pub const Error = std.mem.Allocator.Error || error{
    SourceUnavailable,
    DestinationUnavailable,
    InvalidPath,
    DuplicatePath,
    UnsupportedEntry,
    UnsupportedCompression,
    FileLimitExceeded,
    FileTooLarge,
    TotalSizeExceeded,
    ArchiveTooLarge,
    ArchiveCorrupt,
    SkillDefinitionMissing,
    MultipleSkillDefinitions,
    InvalidArchiveRoot,
    ReadFailed,
    WriteFailed,
    DefinitionTooLarge,
    InvalidDefinition,
};

pub const max_preview_definition_bytes: usize = 256 * 1024;

/// Installed text is shared with other Skill consumers. Only AgentCore expands
/// this token; other readers must keep using their own definition location.
pub const resource_context =
    \\Skill resource directory: ${CLAUDE_SKILL_DIR}
    \\If this value is an expanded absolute path, resolve this Skill's relative
    \\resource paths against it. If it is still a template token, do not use it as
    \\a path or shell environment variable. Instead use the directory containing
    \\this SKILL.md, as identified by the invoking tool's Skill-location context.
    \\If neither location is available, report that resources cannot be located;
    \\do not guess a filesystem root.
    \\Use the existing tools and permission policy to access resources.
    \\Use the invoking tool's activation or reload mechanism to obtain current
    \\resource paths when continuing work.
    \\
    \\
;

/// Deterministic installed definition. Source bytes and metadata are preserved;
/// only our exact leading body block is recognized on export/reimport.
pub fn managedDefinition(allocator: std.mem.Allocator, definition: []const u8) Error![]u8 {
    if (definition.len > max_preview_definition_bytes) return error.DefinitionTooLarge;
    if (!std.unicode.utf8ValidateSlice(definition)) return error.InvalidDefinition;
    const metadata = parseDefinitionMetadata(definition) orelse return error.InvalidDefinition;
    const body = definition[metadata.body_offset..];
    if (std.mem.startsWith(u8, body, resource_context)) return allocator.dupe(u8, definition);
    const separator: usize = if (metadata.body_offset > 0 and definition[metadata.body_offset - 1] != '\n') 1 else 0;
    const added = resource_context.len + separator;
    if (added > max_preview_definition_bytes - definition.len) return error.DefinitionTooLarge;
    const result = try allocator.alloc(u8, definition.len + added);
    @memcpy(result[0..metadata.body_offset], definition[0..metadata.body_offset]);
    if (separator != 0) result[metadata.body_offset] = '\n';
    const start = metadata.body_offset + separator;
    @memcpy(result[start..][0..resource_context.len], resource_context);
    @memcpy(result[start + resource_context.len ..], body);
    return result;
}

pub const Preview = struct {
    allocator: std.mem.Allocator,
    definition: []u8,
    invocation_name: []const u8,
    display_name: []const u8,
    description: []const u8,
    file_count: usize,
    total_bytes: u64,
    content_hash: [std.crypto.hash.sha2.Sha256.digest_length]u8,
    body_offset: usize,
    /// Host-only identity of the selected root; never projected to Renderer.
    source_root: ?[]u8 = null,

    pub fn authorBody(self: *const Preview) []const u8 {
        const body = self.definition[self.body_offset..];
        return if (std.mem.startsWith(u8, body, resource_context)) body[resource_context.len..] else body;
    }

    pub fn deinit(self: *Preview) void {
        self.allocator.free(self.definition);
        if (self.source_root) |root| self.allocator.free(root);
        self.* = undefined;
    }
};

pub const FileEntry = struct {
    path: []u8,
    size: u64,

    fn deinit(self: *FileEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub const Manifest = struct {
    allocator: std.mem.Allocator,
    files: []FileEntry,
    total_bytes: u64,
    content_hash: [std.crypto.hash.sha2.Sha256.digest_length]u8,

    pub fn deinit(self: *Manifest) void {
        for (self.files) |*entry| entry.deinit(self.allocator);
        self.allocator.free(self.files);
        self.* = undefined;
    }
};

const SkillRoot = struct {
    wrapper: ?[default_max_component_bytes]u8 = null,
    wrapper_len: usize = 0,

    pub fn wrapperName(self: *const SkillRoot) ?[]const u8 {
        if (self.wrapper) |*bytes| return bytes[0..self.wrapper_len];
        return null;
    }
};

/// Scans a selected directory without following links and returns a stable,
/// content-addressed list of regular files. The selected directory itself is
/// the Skill root, so SKILL.md must be a direct child.
pub fn inspectDirectory(
    io: std.Io,
    allocator: std.mem.Allocator,
    source: std.Io.Dir,
    limits: Limits,
) Error!Manifest {
    var manifest = try inspectResourceTree(io, allocator, source, limits);
    errdefer manifest.deinit();
    const root = try directoryRoot(&manifest);
    if (root.wrapperName() != null) return error.InvalidArchiveRoot;
    return manifest;
}

/// Opens the exact root of a selected directory after inspecting the whole
/// selection. The returned directory is owned by the caller, even for `.`.
pub fn openDirectorySource(io: std.Io, allocator: std.mem.Allocator, selected: std.Io.Dir, limits: Limits) Error!std.Io.Dir {
    var manifest = try inspectResourceTree(io, allocator, selected, limits);
    defer manifest.deinit();
    const root = try directoryRoot(&manifest);
    if (root.wrapperName()) |wrapper| {
        var iterator = selected.iterate();
        while (iterator.next(io) catch return error.SourceUnavailable) |entry| {
            if (!ignoredPath(entry.name, entry.kind == .directory) and !std.mem.eql(u8, entry.name, wrapper))
                return error.InvalidArchiveRoot;
        }
    }
    return selected.openDir(io, root.wrapperName() orelse ".", .{ .follow_symlinks = false, .iterate = true }) catch error.SourceUnavailable;
}

fn directoryRoot(manifest: *const Manifest) Error!SkillRoot {
    var definition: ?[]const u8 = null;
    for (manifest.files) |entry| {
        if (!std.mem.eql(u8, std.fs.path.basename(entry.path), "SKILL.md")) continue;
        if (definition != null) return error.MultipleSkillDefinitions;
        definition = entry.path;
    }
    const root = try definitionRoot(definition orelse return error.SkillDefinitionMissing);
    if (root.wrapperName()) |wrapper| {
        for (manifest.files) |entry| if (!pathInsideWrapper(entry.path, wrapper)) return error.InvalidArchiveRoot;
    }
    return root;
}

fn definitionRoot(definition: []const u8) Error!SkillRoot {
    var root: SkillRoot = .{};
    if (std.mem.eql(u8, definition, "SKILL.md")) return root;
    const slash = std.mem.findScalar(u8, definition, '/') orelse return error.InvalidArchiveRoot;
    if (slash == 0 or slash > default_max_component_bytes or !std.mem.eql(u8, definition[slash + 1 ..], "SKILL.md"))
        return error.InvalidArchiveRoot;
    var storage: [default_max_component_bytes]u8 = undefined;
    @memcpy(storage[0..slash], definition[0..slash]);
    root.wrapper = storage;
    root.wrapper_len = slash;
    return root;
}

pub fn inspectResourceTree(io: std.Io, allocator: std.mem.Allocator, source: std.Io.Dir, limits: Limits) Error!Manifest {
    var files: std.ArrayList(FileEntry) = .empty;
    errdefer {
        for (files.items) |*entry| entry.deinit(allocator);
        files.deinit(allocator);
    }
    var total: u64 = 0;
    var walker = source.walk(allocator) catch return error.SourceUnavailable;
    defer walker.deinit();
    while (walker.next(io) catch return error.SourceUnavailable) |entry| {
        const normalized = try normalizeNativePath(allocator, entry.path);
        defer allocator.free(normalized);
        try validateRelativePath(normalized, limits);
        switch (entry.kind) {
            .directory, .file => {},
            else => return error.UnsupportedEntry,
        }
        if (ignoredPath(normalized, entry.kind == .directory)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        switch (entry.kind) {
            .directory => continue,
            .file => {},
            else => return error.UnsupportedEntry,
        }
        if (files.items.len == limits.max_files) return error.FileLimitExceeded;
        const file = try openRegularFile(io, entry.dir, entry.basename);
        defer file.close(io);
        const stat = file.stat(io) catch return error.SourceUnavailable;
        if (stat.kind != .file) return error.UnsupportedEntry;
        if (stat.size > limits.max_file_bytes) return error.FileTooLarge;
        total = std.math.add(u64, total, stat.size) catch
            return error.TotalSizeExceeded;
        if (total > limits.max_total_bytes) return error.TotalSizeExceeded;
        try files.append(allocator, .{
            .path = try allocator.dupe(u8, normalized),
            .size = stat.size,
        });
    }
    std.mem.sort(FileEntry, files.items, {}, lessThanFileEntry);
    const hash = try hashFiles(io, source, files.items);
    return .{
        .allocator = allocator,
        .files = try files.toOwnedSlice(allocator),
        .total_bytes = total,
        .content_hash = hash,
    };
}

/// Copies an already-inspected directory into an empty candidate directory.
/// Only the regular bytes named by the manifest are copied.
pub fn stageDirectory(
    io: std.Io,
    source: std.Io.Dir,
    destination: std.Io.Dir,
    manifest: *const Manifest,
) Error!void {
    for (manifest.files) |entry| {
        const dirname = std.fs.path.dirname(entry.path);
        if (dirname) |path| destination.createDirPath(io, path) catch
            return error.DestinationUnavailable;
        source.copyFile(
            entry.path,
            destination,
            entry.path,
            io,
            .{
                .permissions = privateFilePermissions(),
                .replace = false,
            },
        ) catch return error.WriteFailed;
    }
}

pub fn previewDirectory(
    io: std.Io,
    allocator: std.mem.Allocator,
    source: std.Io.Dir,
    limits: Limits,
) Error!Preview {
    var manifest = try inspectDirectory(io, allocator, source, limits);
    defer manifest.deinit();
    const definition_entry = for (manifest.files) |entry| {
        if (std.mem.eql(u8, entry.path, "SKILL.md")) break entry;
    } else return error.SkillDefinitionMissing;
    if (definition_entry.size > max_preview_definition_bytes)
        return error.DefinitionTooLarge;
    const definition = try allocator.alloc(u8, @intCast(definition_entry.size));
    errdefer allocator.free(definition);
    const file = try openRegularFile(io, source, "SKILL.md");
    defer file.close(io);
    const read = file.readPositionalAll(io, definition, 0) catch
        return error.ReadFailed;
    if (read != definition.len or !std.unicode.utf8ValidateSlice(definition))
        return error.InvalidDefinition;
    const metadata = parseDefinitionMetadata(definition) orelse
        return error.InvalidDefinition;
    return .{
        .allocator = allocator,
        .definition = definition,
        .invocation_name = metadata.name,
        .display_name = metadata.name,
        .description = metadata.description,
        .file_count = manifest.files.len,
        .total_bytes = manifest.total_bytes,
        .content_hash = manifest.content_hash,
        .body_offset = metadata.body_offset,
    };
}

pub const ArchiveInspection = struct {
    allocator: std.mem.Allocator,
    /// Borrowed for extraction. Keep the selected file open until then.
    archive: std.Io.File,
    root: SkillRoot = .{},
    file_count: usize = 0,
    total_bytes: u64 = 0,
    /// The decoded relative path is the only name used at extraction. A null
    /// payload denotes an explicit directory entry.
    entries: std.StringArrayHashMapUnmanaged(?ArchivePayload) = .empty,

    pub fn wrapperName(self: *const ArchiveInspection) ?[]const u8 {
        return self.root.wrapperName();
    }

    pub fn deinit(self: *ArchiveInspection) void {
        for (self.entries.keys()) |path| self.allocator.free(path);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn extract(self: *const ArchiveInspection, io: std.Io, scratch: std.Io.Dir) Error!void {
        var buffer: [4096]u8 = undefined;
        var reader = self.archive.reader(io, &buffer);
        for (self.entries.keys(), self.entries.values()) |path, payload| {
            const data = payload orelse {
                scratch.createDirPath(io, path) catch return error.ArchiveCorrupt;
                continue;
            };
            if (std.fs.path.dirname(path)) |parent|
                scratch.createDirPath(io, parent) catch return error.ArchiveCorrupt;
            const file = scratch.createFile(io, path, .{ .exclusive = true }) catch return error.ArchiveCorrupt;
            defer file.close(io);
            var output_buffer: [4096]u8 = undefined;
            var writer = file.writer(io, &output_buffer);
            data.writeTo(&reader, &writer.interface) catch return error.ArchiveCorrupt;
            writer.end() catch return error.ArchiveCorrupt;
        }
    }
};

const utf8_flag: u16 = 1 << 11;
const system_oem_code_page = 1; // Win32 CP_OEMCP
const max_raw_name = default_max_path_bytes + 1;
const NameBuffer = [3 * max_raw_name]u8;

extern "kernel32" fn MultiByteToWideChar(u32, u32, [*]const u8, i32, [*]u16, i32) callconv(.winapi) i32;

const NameEncoding = enum { utf8, oem };

fn readNamedHeader(
    reader: *std.Io.File.Reader,
    entry: std.zip.Iterator.Entry,
    name_buffer: []u8,
) Error!std.zip.CentralDirectoryFileHeader {
    if (entry.filename_len == 0 or entry.filename_len > name_buffer.len) return error.InvalidPath;
    reader.seekTo(entry.header_zip_offset) catch return error.ArchiveCorrupt;
    const header = reader.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little) catch return error.ArchiveCorrupt;
    reader.interface.readSliceAll(name_buffer[0..entry.filename_len]) catch return error.ArchiveCorrupt;
    return header;
}

// Inspect a copy of the central-directory iterator before interpreting any
// paths: even the last name can disambiguate an earlier, UTF-8-valid GBK name.
fn unflaggedNameEncoding(directory: std.zip.Iterator, name_buffer: []u8) Error!NameEncoding {
    var scan = directory;
    while (scan.next() catch return error.ArchiveCorrupt) |entry| {
        if (@as(u16, @bitCast(entry.flags)) & utf8_flag != 0) continue;
        const header = try readNamedHeader(scan.input, entry, name_buffer);
        const raw = name_buffer[0..entry.filename_len];
        if (isAsciiName(raw)) continue;
        switch (header.version_made_by >> 8) {
            0, 11, 14 => return .oem, // FAT, NTFS, VFAT
            else => if (!std.unicode.utf8ValidateSlice(raw)) return .oem,
        }
    }
    return .utf8;
}

fn decodeArchiveName(storage: *NameBuffer, raw_len: usize, encoding: NameEncoding, code_page: u32) Error![]u8 {
    const raw = storage[0..raw_len];
    const name = name: {
        if (encoding == .utf8) {
            if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidPath;
            break :name raw;
        }
        if (builtin.os.tag != .windows) return error.InvalidPath;
        var wide: [max_raw_name]u16 = undefined;
        const mb_err_invalid_chars = 0x8;
        const count = MultiByteToWideChar(code_page, mb_err_invalid_chars, raw.ptr, @intCast(raw.len), &wide, wide.len);
        if (count == 0) return error.InvalidPath;
        const len = std.unicode.utf16LeToUtf8(storage, wide[0..@intCast(count)]) catch return error.InvalidPath;
        break :name storage[0..len];
    };
    // A legacy multibyte character can contain 0x5c as its trailing byte.
    std.mem.replaceScalar(u8, name, '\\', '/');
    return name;
}

/// Preflights a ZIP-compatible `.skill`/`.zip` before any extraction. This
/// closes the gaps in std.zip: special Unix entries, duplicate normalized
/// names, wrapper layout, and bounded expanded sizes are checked here.
pub fn inspectArchive(
    io: std.Io,
    allocator: std.mem.Allocator,
    archive: std.Io.File,
    limits: Limits,
) Error!ArchiveInspection {
    return inspectArchiveWithCodePage(io, allocator, archive, limits, system_oem_code_page);
}

fn inspectArchiveWithCodePage(
    io: std.Io,
    allocator: std.mem.Allocator,
    archive: std.Io.File,
    limits: Limits,
    code_page: u32,
) Error!ArchiveInspection {
    const length = archive.length(io) catch return error.ReadFailed;
    if (length == 0) return error.ArchiveCorrupt;
    if (length > limits.max_archive_bytes) return error.ArchiveTooLarge;
    var buffer: [4096]u8 = undefined;
    var reader = archive.reader(io, &buffer);
    var iterator = std.zip.Iterator.init(&reader) catch return error.ArchiveCorrupt;
    var inspection: ArchiveInspection = .{ .allocator = allocator, .archive = archive };
    errdefer inspection.deinit();
    var definition_path: ?[]const u8 = null;
    if (limits.max_path_bytes > default_max_path_bytes or
        limits.max_component_bytes > default_max_component_bytes)
        return error.InvalidPath;
    var filename_storage: NameBuffer = undefined;
    const raw_buffer = filename_storage[0 .. limits.max_path_bytes + 1];
    const unflagged_encoding = try unflaggedNameEncoding(iterator, raw_buffer);
    while (iterator.next() catch return error.ArchiveCorrupt) |entry| {
        const header = try readNamedHeader(&reader, entry, raw_buffer);
        const encoding = if (@as(u16, @bitCast(entry.flags)) & utf8_flag != 0) .utf8 else unflagged_encoding;
        const filename = try decodeArchiveName(&filename_storage, entry.filename_len, encoding, code_page);
        const is_directory = filename[filename.len - 1] == '/';
        const normalized = if (is_directory) filename[0 .. filename.len - 1] else filename;
        try validateRelativePath(normalized, limits);
        try validateArchiveKind(header, entry.uncompressed_size, is_directory);
        switch (entry.compression_method) {
            .store, .deflate => {},
            else => return error.UnsupportedCompression,
        }
        const payload = ArchivePayload.inspect(&reader, entry) catch return error.ArchiveCorrupt;
        const owned_name = try allocator.dupe(u8, normalized);
        const result = inspection.entries.getOrPut(allocator, owned_name) catch |err| {
            allocator.free(owned_name);
            return err;
        };
        if (result.found_existing) {
            allocator.free(owned_name);
            return error.DuplicatePath;
        }
        result.value_ptr.* = if (is_directory) null else payload;
        if (is_directory) {
            if (entry.uncompressed_size != 0) return error.ArchiveCorrupt;
            continue;
        }
        if (inspection.file_count == limits.max_files) return error.FileLimitExceeded;
        if (entry.uncompressed_size > limits.max_file_bytes) return error.FileTooLarge;
        inspection.total_bytes = std.math.add(u64, inspection.total_bytes, entry.uncompressed_size) catch
            return error.TotalSizeExceeded;
        if (inspection.total_bytes > limits.max_total_bytes) return error.TotalSizeExceeded;
        inspection.file_count += 1;
        if (!ignoredPath(normalized, false) and std.mem.eql(u8, std.fs.path.basename(normalized), "SKILL.md")) {
            if (definition_path != null) return error.MultipleSkillDefinitions;
            definition_path = result.key_ptr.*;
        }
    }
    inspection.root = try definitionRoot(definition_path orelse return error.SkillDefinitionMissing);
    if (inspection.wrapperName()) |wrapper| {
        for (inspection.entries.keys(), inspection.entries.values()) |path, payload| {
            if (!ignoredPath(path, payload == null) and !pathInsideWrapper(path, wrapper)) return error.InvalidArchiveRoot;
        }
    }
    return inspection;
}

/// Writes a deterministic, store-only canonical `.skill` ZIP. File names are
/// sorted, timestamps are zeroed, and no provenance or platform metadata is
/// included.
pub fn exportArchive(
    io: std.Io,
    source: std.Io.Dir,
    destination: std.Io.File,
    manifest: *const Manifest,
) Error!void {
    const root = try directoryRoot(manifest);
    if (root.wrapperName() != null) return error.InvalidArchiveRoot;
    var archive_size: u64 = @sizeOf(std.zip.EndRecord);
    for (manifest.files) |entry| {
        const overhead = @sizeOf(std.zip.LocalFileHeader) + @sizeOf(std.zip.CentralDirectoryFileHeader) + 2 * entry.path.len;
        archive_size = std.math.add(u64, archive_size, entry.size) catch return error.ArchiveTooLarge;
        archive_size = std.math.add(u64, archive_size, overhead) catch return error.ArchiveTooLarge;
    }
    if (archive_size > (Limits{}).max_archive_bytes) return error.ArchiveTooLarge;
    if (manifest.files.len > std.math.maxInt(u16)) return error.FileLimitExceeded;
    var output_buffer: [8192]u8 = undefined;
    var writer = destination.writer(io, &output_buffer);
    if (manifest.files.len > default_max_files) return error.FileLimitExceeded;
    var central: [default_max_files]CentralRecord = undefined;
    var offset: u64 = 0;
    for (manifest.files, 0..) |entry, index| {
        if (entry.size > std.math.maxInt(u32) or offset > std.math.maxInt(u32))
            return error.FileTooLarge;
        const file = try openRegularFile(io, source, entry.path);
        defer file.close(io);
        const bytes = readFileBounded(io, file, entry.size) catch |err| return err;
        defer std.heap.page_allocator.free(bytes);
        const crc = std.hash.Crc32.hash(bytes);
        central[index] = .{
            .path = entry.path,
            .size = @intCast(entry.size),
            .crc32 = crc,
            .local_offset = @intCast(offset),
        };
        try writeLocalHeader(&writer.interface, entry.path, @intCast(entry.size), crc);
        writer.interface.writeAll(bytes) catch return error.WriteFailed;
        offset += @sizeOf(std.zip.LocalFileHeader) + entry.path.len + entry.size;
    }
    const central_offset = offset;
    for (central[0..manifest.files.len]) |record| {
        try writeCentralHeader(&writer.interface, record);
        offset += @sizeOf(std.zip.CentralDirectoryFileHeader) + record.path.len;
    }
    const central_size = offset - central_offset;
    if (central_offset > std.math.maxInt(u32) or central_size > std.math.maxInt(u32))
        return error.ArchiveTooLarge;
    try writeEndRecord(
        &writer.interface,
        @intCast(manifest.files.len),
        @intCast(central_size),
        @intCast(central_offset),
    );
    writer.interface.flush() catch return error.WriteFailed;
}

pub fn validateRelativePath(path: []const u8, limits: Limits) Error!void {
    if (path.len == 0 or path.len > limits.max_path_bytes or
        !std.unicode.utf8ValidateSlice(path) or path[0] == '/' or
        std.mem.indexOfScalar(u8, path, 0) != null or
        std.mem.findScalar(u8, path, '\\') != null or
        std.fs.path.isAbsolute(path))
        return error.InvalidPath;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0 or component.len > limits.max_component_bytes or
            std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..") or
            component[component.len - 1] == '.' or component[component.len - 1] == ' ' or
            windowsReservedName(component))
            return error.InvalidPath;
        if (component.len >= 2 and std.ascii.isAlphabetic(component[0]) and component[1] == ':')
            return error.InvalidPath;
    }
}

const CentralRecord = struct {
    path: []const u8,
    size: u32,
    crc32: u32,
    local_offset: u32,
};

fn isAsciiName(path: []const u8) bool {
    for (path) |byte| if (!std.ascii.isAscii(byte)) return false;
    return true;
}

fn filenameFlags(path: []const u8) u16 {
    return if (isAsciiName(path)) 0 else utf8_flag;
}

fn writeLocalHeader(writer: *std.Io.Writer, path: []const u8, size: u32, crc: u32) Error!void {
    writer.writeAll(&std.zip.local_file_header_sig) catch return error.WriteFailed;
    writer.writeInt(u16, 20, .little) catch return error.WriteFailed;
    writer.writeInt(u16, filenameFlags(path), .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u32, crc, .little) catch return error.WriteFailed;
    writer.writeInt(u32, size, .little) catch return error.WriteFailed;
    writer.writeInt(u32, size, .little) catch return error.WriteFailed;
    writer.writeInt(u16, @intCast(path.len), .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeAll(path) catch return error.WriteFailed;
}

fn writeCentralHeader(writer: *std.Io.Writer, record: CentralRecord) Error!void {
    writer.writeAll(&std.zip.central_file_header_sig) catch return error.WriteFailed;
    writer.writeInt(u16, (3 << 8) | 20, .little) catch return error.WriteFailed;
    writer.writeInt(u16, 20, .little) catch return error.WriteFailed;
    writer.writeInt(u16, filenameFlags(record.path), .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u32, record.crc32, .little) catch return error.WriteFailed;
    writer.writeInt(u32, record.size, .little) catch return error.WriteFailed;
    writer.writeInt(u32, record.size, .little) catch return error.WriteFailed;
    writer.writeInt(u16, @intCast(record.path.len), .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u32, 0o100644 << 16, .little) catch return error.WriteFailed;
    writer.writeInt(u32, record.local_offset, .little) catch return error.WriteFailed;
    writer.writeAll(record.path) catch return error.WriteFailed;
}

fn writeEndRecord(writer: *std.Io.Writer, count: u16, central_size: u32, central_offset: u32) Error!void {
    writer.writeAll(&std.zip.end_record_sig) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
    writer.writeInt(u16, count, .little) catch return error.WriteFailed;
    writer.writeInt(u16, count, .little) catch return error.WriteFailed;
    writer.writeInt(u32, central_size, .little) catch return error.WriteFailed;
    writer.writeInt(u32, central_offset, .little) catch return error.WriteFailed;
    writer.writeInt(u16, 0, .little) catch return error.WriteFailed;
}

fn validateArchiveKind(header: std.zip.CentralDirectoryFileHeader, size: u64, is_directory: bool) Error!void {
    const host = header.version_made_by >> 8;
    if (host == 3 or host == 19) {
        const file_type = (header.external_file_attributes >> 16) & 0xf000;
        if (file_type != 0 and file_type != 0x8000 and file_type != 0x4000)
            return error.UnsupportedEntry;
        if (file_type == 0x4000 and !is_directory) return error.UnsupportedEntry;
        if (file_type == 0x8000 and is_directory) return error.UnsupportedEntry;
    } else if ((header.external_file_attributes & 0x10 != 0) != is_directory) {
        // Compress-Archive marks empty directories with a trailing separator alone.
        if (is_directory and size == 0 and header.external_file_attributes == 0) return;
        return error.UnsupportedEntry;
    }
}

fn normalizeNativePath(allocator: std.mem.Allocator, path: []const u8) Error![]u8 {
    const result = try allocator.dupe(u8, path);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, result, '\\', '/');
    return result;
}

fn ignoredPath(path: []const u8, is_directory: bool) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".git") or std.mem.eql(u8, part, "__MACOSX") or std.mem.startsWith(u8, part, "._"))
            return true;
    }
    const base = std.fs.path.basename(path);
    return !is_directory and (std.mem.eql(u8, base, ".DS_Store") or
        std.ascii.eqlIgnoreCase(base, "Thumbs.db"));
}

fn windowsReservedName(component: []const u8) bool {
    const end = std.mem.findScalar(u8, component, '.') orelse component.len;
    const stem = component[0..end];
    if (std.ascii.eqlIgnoreCase(stem, "CON") or
        std.ascii.eqlIgnoreCase(stem, "PRN") or
        std.ascii.eqlIgnoreCase(stem, "AUX") or
        std.ascii.eqlIgnoreCase(stem, "NUL")) return true;
    if (stem.len == 4 and stem[3] >= '1' and stem[3] <= '9') {
        return std.ascii.eqlIgnoreCase(stem[0..3], "COM") or
            std.ascii.eqlIgnoreCase(stem[0..3], "LPT");
    }
    return false;
}

fn pathInsideWrapper(path: []const u8, wrapper: []const u8) bool {
    return std.mem.eql(u8, path, wrapper) or
        (path.len > wrapper.len and path[wrapper.len] == '/' and
            std.mem.eql(u8, path[0..wrapper.len], wrapper));
}

fn lessThanFileEntry(_: void, left: FileEntry, right: FileEntry) bool {
    return std.mem.lessThan(u8, left.path, right.path);
}

fn openRegularFile(io: std.Io, dir: std.Io.Dir, path: []const u8) Error!std.Io.File {
    const file = no_follow_file.open(dir, io, path, .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch return error.SourceUnavailable;
    return file;
}

fn hashFiles(io: std.Io, source: std.Io.Dir, files: []const FileEntry) Error![32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [8192]u8 = undefined;
    for (files) |entry| {
        var length_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &length_bytes, entry.path.len, .little);
        hasher.update(&length_bytes);
        hasher.update(entry.path);
        const file = try openRegularFile(io, source, entry.path);
        defer file.close(io);
        var offset: u64 = 0;
        while (offset < entry.size) {
            const wanted: usize = @intCast(@min(entry.size - offset, buffer.len));
            const read = file.readPositionalAll(io, buffer[0..wanted], offset) catch
                return error.ReadFailed;
            if (read != wanted) return error.ReadFailed;
            hasher.update(buffer[0..wanted]);
            offset += wanted;
        }
        const stat = file.stat(io) catch return error.ReadFailed;
        if (stat.size != entry.size) return error.ReadFailed;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn readFileBounded(io: std.Io, file: std.Io.File, expected: u64) Error![]u8 {
    const bytes = std.heap.page_allocator.alloc(u8, @intCast(expected)) catch
        return error.OutOfMemory;
    errdefer std.heap.page_allocator.free(bytes);
    const read = file.readPositionalAll(io, bytes, 0) catch return error.ReadFailed;
    if (read != expected) return error.ReadFailed;
    const stat = file.stat(io) catch return error.ReadFailed;
    if (stat.size != expected) return error.ReadFailed;
    return bytes;
}

fn privateFilePermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows)
        .default_file
    else
        .fromMode(0o600);
}

const DefinitionMetadata = struct {
    name: []const u8,
    description: []const u8,
    body_offset: usize,
};

fn parseDefinitionMetadata(definition: []const u8) ?DefinitionMetadata {
    var lines = std.mem.splitScalar(u8, definition, '\n');
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, lines.next() orelse return null, "\r"), "---"))
        return null;
    var name: ?[]const u8 = null;
    var description: ?[]const u8 = null;
    var closed = false;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.eql(u8, line, "---")) {
            closed = true;
            break;
        }
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t') continue;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        const value = trimYamlScalar(std.mem.trim(u8, line[colon + 1 ..], " \t"));
        if (std.mem.eql(u8, key, "name")) {
            if (name != null or !validInvocationName(value)) return null;
            name = value;
        } else if (std.mem.eql(u8, key, "description")) {
            if (description != null or value.len > 4096) return null;
            description = value;
        }
    }
    if (!closed) return null;
    return .{
        .name = name orelse return null,
        .description = description orelse "",
        .body_offset = lines.index orelse definition.len,
    };
}

fn trimYamlScalar(value: []const u8) []const u8 {
    if (value.len >= 2 and
        ((value[0] == '"' and value[value.len - 1] == '"') or
            (value[0] == '\'' and value[value.len - 1] == '\'')))
        return value[1 .. value.len - 1];
    return value;
}

fn validInvocationName(value: []const u8) bool {
    if (value.len == 0 or value.len > 128 or value[0] == '-' or value[value.len - 1] == '-')
        return false;
    for (value) |byte| if (!std.ascii.isLower(byte) and
        !std.ascii.isDigit(byte) and byte != '-') return false;
    return true;
}

test "relative Skill paths reject traversal aliases and Windows hazards" {
    const bad = [_][]const u8{
        "",            "/SKILL.md",   "../SKILL.md", "a/../SKILL.md", "a//SKILL.md",
        "a\\SKILL.md", "C:/SKILL.md", "CON",         "aux.txt",       "name. ",
        "name.",
    };
    for (bad) |path| try std.testing.expectError(
        error.InvalidPath,
        validateRelativePath(path, .{}),
    );
    try validateRelativePath("references/guide.md", .{});
}

test "directory inspection is stable and excludes platform metadata" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "SKILL.md", .data = "# Demo" });
    try tmp.dir.createDir(std.testing.io, "references", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "references/guide.md", .data = "Guide" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".DS_Store", .data = "ignored" });
    var manifest = try inspectDirectory(std.testing.io, std.testing.allocator, tmp.dir, .{});
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 2), manifest.files.len);
    try std.testing.expectEqualStrings("SKILL.md", manifest.files[0].path);
    try std.testing.expectEqualStrings("references/guide.md", manifest.files[1].path);
    try std.testing.expectEqual(@as(u64, 11), manifest.total_bytes);
}

test "canonical archive marks UTF-8 names in both headers and round trips the resource tree" {
    var source = std.testing.tmpDir(.{ .iterate = true });
    defer source.cleanup();
    try source.dir.writeFile(std.testing.io, .{ .sub_path = "SKILL.md", .data = "# Demo" });
    try source.dir.writeFile(std.testing.io, .{ .sub_path = "中文.txt", .data = "notes" });
    var manifest = try inspectDirectory(std.testing.io, std.testing.allocator, source.dir, .{});
    defer manifest.deinit();
    var output = std.testing.tmpDir(.{});
    defer output.cleanup();
    const archive = try output.dir.createFile(std.testing.io, "demo.skill", .{ .read = true });
    defer archive.close(std.testing.io);
    try exportArchive(std.testing.io, source.dir, archive, &manifest);
    var buffer: [4096]u8 = undefined;
    var reader = archive.reader(std.testing.io, &buffer);
    var entries = try std.zip.Iterator.init(&reader);
    for (manifest.files) |file| {
        const entry = (try entries.next()).?;
        const expected: u16 = if (std.mem.eql(u8, file.path, "中文.txt")) 1 << 11 else 0;
        try std.testing.expectEqual(expected, @as(u16, @bitCast(entry.flags)));
        try reader.seekTo(entry.file_offset);
        const local = try reader.interface.takeStruct(std.zip.LocalFileHeader, .little);
        try std.testing.expectEqual(expected, @as(u16, @bitCast(local.flags)));
    }
    var inspection = try inspectArchive(std.testing.io, std.testing.allocator, archive, .{});
    defer inspection.deinit();
    try std.testing.expectEqual(@as(usize, 2), inspection.file_count);
    try std.testing.expectEqual(@as(u64, 11), inspection.total_bytes);
    try std.testing.expectEqual(@as(?[]const u8, null), inspection.wrapperName());
    var extracted = std.testing.tmpDir(.{ .iterate = true });
    defer extracted.cleanup();
    try inspection.extract(std.testing.io, extracted.dir);
    var reimported = try inspectDirectory(std.testing.io, std.testing.allocator, extracted.dir, .{});
    defer reimported.deinit();
    try std.testing.expectEqual(manifest.content_hash, reimported.content_hash);
}

test "selected directories unwrap one exact root and reject ambiguous definitions" {
    var selected = std.testing.tmpDir(.{ .iterate = true });
    defer selected.cleanup();
    try selected.dir.createDir(std.testing.io, "demo", .default_dir);
    try selected.dir.writeFile(std.testing.io, .{ .sub_path = "demo/SKILL.md", .data = "---\nname: demo\n---\n" });
    try selected.dir.createDir(std.testing.io, "__MACOSX", .default_dir);
    try selected.dir.writeFile(std.testing.io, .{ .sub_path = "__MACOSX/SKILL.md", .data = "ignored" });
    try selected.dir.writeFile(std.testing.io, .{ .sub_path = "._demo", .data = "ignored" });
    const root = try openDirectorySource(std.testing.io, std.testing.allocator, selected.dir, .{});
    defer root.close(std.testing.io);
    var preview = try previewDirectory(std.testing.io, std.testing.allocator, root, .{});
    defer preview.deinit();
    try std.testing.expectEqualStrings("demo", preview.invocation_name);
    try std.testing.expectEqual(@as(usize, 1), preview.file_count);
    try root.createDir(std.testing.io, "examples", .default_dir);
    try root.writeFile(std.testing.io, .{ .sub_path = "examples/SKILL.md", .data = "second" });
    try std.testing.expectError(error.MultipleSkillDefinitions, inspectDirectory(std.testing.io, std.testing.allocator, root, .{}));
    try std.testing.expectError(error.MultipleSkillDefinitions, openDirectorySource(std.testing.io, std.testing.allocator, selected.dir, .{}));
}

test "selected directory roots reject deeper wrappers and unrelated entries" {
    var selected = std.testing.tmpDir(.{ .iterate = true });
    defer selected.cleanup();
    try selected.dir.createDirPath(std.testing.io, "outer/inner");
    try selected.dir.writeFile(std.testing.io, .{ .sub_path = "outer/inner/SKILL.md", .data = "demo" });
    try std.testing.expectError(error.InvalidArchiveRoot, openDirectorySource(std.testing.io, std.testing.allocator, selected.dir, .{}));
    try selected.dir.rename("outer/inner/SKILL.md", selected.dir, "outer/SKILL.md", std.testing.io);
    try selected.dir.createDir(std.testing.io, "unrelated", .default_dir);
    try std.testing.expectError(error.InvalidArchiveRoot, openDirectorySource(std.testing.io, std.testing.allocator, selected.dir, .{}));
}

const ArchiveFixtureEntry = struct {
    path: []const u8,
    data: []const u8,
    deflated: ?[]const u8 = null,
    flags: u16 = 0,
    creator: u8 = 0, // DOS/FAT
    attributes: u32 = 0,
};

// Keep the raw name bytes, flags and creator independent, as in ZIP headers.
fn writeArchiveFixture(file: std.Io.File, entries: []const ArchiveFixtureEntry) !void {
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(std.testing.io, &buffer);
    var records: [8]std.zip.CentralDirectoryFileHeader = undefined;
    var offset: u32 = 0;
    for (entries, records[0..entries.len]) |entry, *record| {
        const bytes = entry.deflated orelse entry.data;
        const local = std.mem.zeroInit(std.zip.LocalFileHeader, .{
            .signature = std.zip.local_file_header_sig,
            .version_needed_to_extract = 20,
            .flags = @as(@FieldType(std.zip.LocalFileHeader, "flags"), @bitCast(entry.flags)),
            .compression_method = if (entry.deflated != null) std.zip.CompressionMethod.deflate else std.zip.CompressionMethod.store,
            .crc32 = std.hash.Crc32.hash(entry.data),
            .compressed_size = @as(u32, @intCast(bytes.len)),
            .uncompressed_size = @as(u32, @intCast(entry.data.len)),
            .filename_len = @as(u16, @intCast(entry.path.len)),
        });
        record.* = std.mem.zeroInit(std.zip.CentralDirectoryFileHeader, .{
            .signature = std.zip.central_file_header_sig,
            .version_made_by = (@as(u16, entry.creator) << 8) | 20,
            .version_needed_to_extract = local.version_needed_to_extract,
            .flags = local.flags,
            .compression_method = local.compression_method,
            .crc32 = local.crc32,
            .compressed_size = local.compressed_size,
            .uncompressed_size = local.uncompressed_size,
            .filename_len = local.filename_len,
            .external_file_attributes = entry.attributes,
            .local_file_header_offset = offset,
        });
        try writer.interface.writeStruct(local, .little);
        try writer.interface.writeAll(entry.path);
        try writer.interface.writeAll(bytes);
        offset += @intCast(@sizeOf(std.zip.LocalFileHeader) + entry.path.len + bytes.len);
    }
    const central_offset = offset;
    for (entries, records[0..entries.len]) |entry, record| {
        try writer.interface.writeStruct(record, .little);
        try writer.interface.writeAll(entry.path);
        offset += @intCast(@sizeOf(std.zip.CentralDirectoryFileHeader) + entry.path.len);
    }
    try writeEndRecord(&writer.interface, @intCast(entries.len), offset - central_offset, central_offset);
    try writer.interface.flush();
}

test "PowerShell DOS archive with only ASCII backslash paths and implicit directories imports and previews" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const archive = try tmp.dir.createFile(std.testing.io, "handoff.skill", .{ .read = true });
    defer archive.close(std.testing.io);
    try writeArchiveFixture(archive, &.{
        .{
            .path = "handoff\\SKILL.md",
            .data = "---\nname: handoff\n---\n",
            .deflated = "\xd3\xd5\xd5\xe5\xca\x4b\xcc\x4d\xb5\x52\xc8\x48\xcc\x4b\xc9\x4f\x4b\xe3\xd2\x05\x8a\x00\x00",
        },
        .{ .path = "handoff\\references\\guide.txt", .data = "guide" },
    });
    var inspection = try inspectArchive(std.testing.io, std.testing.allocator, archive, .{});
    defer inspection.deinit();
    try std.testing.expectEqualStrings("handoff", inspection.wrapperName().?);
    var extracted = std.testing.tmpDir(.{});
    defer extracted.cleanup();
    try inspection.extract(std.testing.io, extracted.dir);
    const root = try extracted.dir.openDir(std.testing.io, inspection.wrapperName().?, .{ .iterate = true });
    defer root.close(std.testing.io);
    var preview = try previewDirectory(std.testing.io, std.testing.allocator, root, .{});
    defer preview.deinit();
    try std.testing.expectEqualStrings("handoff", preview.invocation_name);
    try std.testing.expectEqual(2, preview.file_count);
    var bytes: [5]u8 = undefined;
    try std.testing.expectEqualStrings("guide", try root.readFile(std.testing.io, "references/guide.txt", &bytes));
}

const gbk_pictures = "\xcd\xbc\xc6\xac"; // 图片, also valid UTF-8 for ͼƬ
const gbk_description = "\xcb\xb5\xc3\xf7"; // 说明, invalid UTF-8

fn expectExtractedFile(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try dir.readFile(std.testing.io, path, &buffer));
}

test "Explorer archive with an ambiguous unflagged pictures directory uses the Windows OEM code page" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]u8{ 0, 11, 14 }) |creator| {
        const archive = try tmp.dir.createFile(std.testing.io, "pictures.zip", .{ .read = true });
        defer archive.close(std.testing.io);
        try writeArchiveFixture(archive, &.{
            .{ .creator = creator, .path = "demo/SKILL.md", .data = "definition" },
            .{ .creator = creator, .path = "demo/" ++ gbk_pictures ++ "/a.txt", .data = "picture" },
        });
        if (builtin.os.tag != .windows) {
            try std.testing.expectError(error.InvalidPath, inspectArchive(std.testing.io, std.testing.allocator, archive, .{}));
            continue;
        }
        var inspection = try inspectArchiveWithCodePage(std.testing.io, std.testing.allocator, archive, .{}, 936);
        defer inspection.deinit();
        var extracted = std.testing.tmpDir(.{});
        defer extracted.cleanup();
        try inspection.extract(std.testing.io, extracted.dir);
        try expectExtractedFile(extracted.dir, "demo/图片/a.txt", "picture");
    }
}

test "Unix tar archive with ambiguous and invalid UTF-8 GBK names keeps one pictures wrapper" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const archive = try tmp.dir.createFile(std.testing.io, "pictures.zip", .{ .read = true });
    defer archive.close(std.testing.io);
    try writeArchiveFixture(archive, &.{
        .{ .creator = 3, .path = gbk_pictures ++ "/SKILL.md", .data = "definition" },
        .{ .creator = 3, .path = gbk_pictures ++ "/a.png", .data = "picture" },
        .{ .creator = 3, .path = gbk_pictures ++ "/" ++ gbk_description ++ ".png", .data = "description" },
    });
    if (builtin.os.tag != .windows) {
        try std.testing.expectError(error.InvalidPath, inspectArchive(std.testing.io, std.testing.allocator, archive, .{}));
        return;
    }
    var inspection = try inspectArchiveWithCodePage(std.testing.io, std.testing.allocator, archive, .{}, 936);
    defer inspection.deinit();
    try std.testing.expectEqualStrings("图片", inspection.wrapperName().?);
    var extracted = std.testing.tmpDir(.{ .iterate = true });
    defer extracted.cleanup();
    try inspection.extract(std.testing.io, extracted.dir);
    var it = extracted.dir.iterate();
    try std.testing.expectEqualStrings("图片", (try it.next(std.testing.io)).?.name);
    try std.testing.expect(try it.next(std.testing.io) == null);
    try expectExtractedFile(extracted.dir, "图片/a.png", "picture");
    try expectExtractedFile(extracted.dir, "图片/说明.png", "description");
}

test "old Unix export preserves unflagged UTF-8 Chinese filenames" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const archive = try tmp.dir.createFile(std.testing.io, "old.skill", .{ .read = true });
    defer archive.close(std.testing.io);
    try writeArchiveFixture(archive, &.{
        .{ .creator = 3, .path = "SKILL.md", .data = "definition" },
        .{ .creator = 3, .path = "图片/说明.txt", .data = "notes" },
    });
    var inspection = try inspectArchiveWithCodePage(std.testing.io, std.testing.allocator, archive, .{}, 936);
    defer inspection.deinit();
    var extracted = std.testing.tmpDir(.{});
    defer extracted.cleanup();
    try inspection.extract(std.testing.io, extracted.dir);
    try expectExtractedFile(extracted.dir, "图片/说明.txt", "notes");
}

test "PowerShell archive materializes an empty directory with zero DOS attributes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const archive = try tmp.dir.createFile(std.testing.io, "empty.zip", .{ .read = true });
    defer archive.close(std.testing.io);
    try writeArchiveFixture(archive, &.{
        .{ .path = "handoff\\SKILL.md", .data = "definition" },
        .{ .path = "handoff\\empty\\", .data = "" },
    });
    var inspection = try inspectArchive(std.testing.io, std.testing.allocator, archive, .{});
    defer inspection.deinit();
    var extracted = std.testing.tmpDir(.{});
    defer extracted.cleanup();
    try inspection.extract(std.testing.io, extracted.dir);
    try expectExtractedFile(extracted.dir, "handoff/SKILL.md", "definition");
    const empty = try extracted.dir.openDir(std.testing.io, "handoff/empty", .{ .iterate = true });
    defer empty.close(std.testing.io);
    var it = empty.iterate();
    try std.testing.expect(try it.next(std.testing.io) == null);
}

test "ASCII and flagged DOS names do not select the encoding and flagged names always use UTF-8" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "说明", gbk_description }) |unflagged| {
        const archive = try tmp.dir.createFile(std.testing.io, "mixed.zip", .{ .read = true });
        defer archive.close(std.testing.io);
        try writeArchiveFixture(archive, &.{
            .{ .path = "SKILL.md", .data = "definition" },
            .{ .flags = 1 << 11, .path = "索引.txt", .data = "index" },
            .{ .creator = 3, .path = unflagged, .data = "notes" },
        });
        if (builtin.os.tag != .windows and std.mem.eql(u8, unflagged, gbk_description)) {
            try std.testing.expectError(error.InvalidPath, inspectArchive(std.testing.io, std.testing.allocator, archive, .{}));
            continue;
        }
        var inspection = try inspectArchiveWithCodePage(std.testing.io, std.testing.allocator, archive, .{}, 936);
        defer inspection.deinit();
        var extracted = std.testing.tmpDir(.{});
        defer extracted.cleanup();
        try inspection.extract(std.testing.io, extracted.dir);
        try expectExtractedFile(extracted.dir, "索引.txt", "index");
        try expectExtractedFile(extracted.dir, "说明", "notes");
    }
}

test "directory attribute mismatches still reject inconsistent entries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]ArchiveFixtureEntry{
        .{ .path = "empty", .data = "", .attributes = 0x10 },
        .{ .path = "empty/", .data = "", .attributes = 0x20 },
        .{ .path = "empty/", .data = "x" },
        .{ .creator = 3, .path = "empty/", .data = "", .attributes = 0o100644 << 16 },
    }) |entry| {
        const archive = try tmp.dir.createFile(std.testing.io, "mismatch.zip", .{ .read = true });
        defer archive.close(std.testing.io);
        try writeArchiveFixture(archive, &.{ .{ .path = "SKILL.md", .data = "definition" }, entry });
        try std.testing.expectError(error.UnsupportedEntry, inspectArchive(std.testing.io, std.testing.allocator, archive, .{}));
    }
}

test "unflagged GBK archive decodes trailing 0x5c before separators on Windows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const archive = try tmp.dir.createFile(std.testing.io, "gbk.zip", .{ .read = true });
    defer archive.close(std.testing.io);
    const wrapper = "\xdf\x5c\xd0\xd0"; // 運行 in CP936
    try writeArchiveFixture(archive, &.{
        .{ .path = wrapper ++ "\\SKILL.md", .data = "definition" },
        .{ .path = wrapper ++ "\\references\\", .data = "", .attributes = 0x10 },
        .{ .path = wrapper ++ "\\references\\" ++ wrapper ++ ".txt", .data = "guide" },
    });
    if (builtin.os.tag != .windows) {
        try std.testing.expectError(error.InvalidPath, inspectArchive(std.testing.io, std.testing.allocator, archive, .{}));
        return;
    }
    var inspection = try inspectArchiveWithCodePage(std.testing.io, std.testing.allocator, archive, .{}, 936);
    defer inspection.deinit();
    try std.testing.expectEqualStrings("運行", inspection.wrapperName().?);
    var extracted = std.testing.tmpDir(.{});
    defer extracted.cleanup();
    try inspection.extract(std.testing.io, extracted.dir);
    var bytes: [5]u8 = undefined;
    try std.testing.expectEqualStrings("guide", try extracted.dir.readFile(std.testing.io, "運行/references/運行.txt", &bytes));
}

test "archive rejects invalid flagged UTF-8 and unsafe or duplicate normalized paths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { path: []const u8, flags: u16 = 0, err: Error = error.InvalidPath }{
        .{ .path = "\xdf\x5c.txt", .flags = 1 << 11 },
        .{ .path = "truncated-\x81" },
        .{ .path = "..\\x" },
        .{ .path = "C:\\x" },
        .{ .path = "\\\\server\\x" },
        .{ .path = "docs\\NUL.txt" },
        .{ .path = "docs\\x", .err = error.DuplicatePath },
    };
    for (cases) |case| {
        const archive = try tmp.dir.createFile(std.testing.io, "invalid.zip", .{ .read = true });
        defer archive.close(std.testing.io);
        try writeArchiveFixture(archive, &.{
            .{ .path = "SKILL.md", .data = "definition" },
            .{ .path = "docs/x", .data = "first" },
            .{ .path = case.path, .data = "second", .flags = case.flags },
        });
        try std.testing.expectError(case.err, inspectArchiveWithCodePage(std.testing.io, std.testing.allocator, archive, .{}, 936));
    }
}

test "archive metadata does not change the root or bypass raw budgets and path checks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const archive = try tmp.dir.createFile(std.testing.io, "metadata.zip", .{ .read = true });
    defer archive.close(std.testing.io);
    try writeArchiveFixture(archive, &.{
        .{ .path = "demo/SKILL.md", .data = "demo" },
        .{ .path = "__MACOSX/SKILL.md", .data = "metadata" },
        .{ .path = "._demo", .data = "metadata" },
    });
    var root = try inspectArchive(std.testing.io, std.testing.allocator, archive, .{});
    defer root.deinit();
    try std.testing.expectEqualStrings("demo", root.wrapperName().?);
    try std.testing.expectEqual(@as(usize, 3), root.file_count);
    try std.testing.expectError(error.FileLimitExceeded, inspectArchive(std.testing.io, std.testing.allocator, archive, .{ .max_files = 2 }));
    const unsafe = try tmp.dir.createFile(std.testing.io, "unsafe.zip", .{ .read = true });
    defer unsafe.close(std.testing.io);
    try writeArchiveFixture(unsafe, &.{
        .{ .path = "SKILL.md", .data = "demo" },
        .{ .path = "__MACOSX/../escape", .data = "metadata" },
    });
    try std.testing.expectError(error.InvalidPath, inspectArchive(std.testing.io, std.testing.allocator, unsafe, .{}));
}

test "archive and directory imports reject a nested second definition" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const archive = try tmp.dir.createFile(std.testing.io, "multiple.zip", .{ .read = true });
    defer archive.close(std.testing.io);
    try writeArchiveFixture(archive, &.{
        .{ .path = "demo/SKILL.md", .data = "demo" },
        .{ .path = "demo/examples/SKILL.md", .data = "second" },
    });
    try std.testing.expectError(error.MultipleSkillDefinitions, inspectArchive(std.testing.io, std.testing.allocator, archive, .{}));
}

test "store-only export rejects importer size overflow before writing bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const archive = try tmp.dir.createFile(std.testing.io, "too-large.skill", .{ .read = true });
    defer archive.close(std.testing.io);
    var files = [_]FileEntry{
        .{ .path = @constCast("SKILL.md"), .size = 4 },
        .{ .path = @constCast("first.bin"), .size = (Limits{}).max_file_bytes },
        .{ .path = @constCast("second.bin"), .size = (Limits{}).max_file_bytes },
    };
    const manifest: Manifest = .{ .allocator = std.testing.allocator, .files = &files, .total_bytes = 32 * 1024 * 1024 + 4, .content_hash = @splat(0) };
    try std.testing.expectError(error.ArchiveTooLarge, exportArchive(std.testing.io, tmp.dir, archive, &manifest));
    try std.testing.expectEqual(@as(u64, 0), try archive.length(std.testing.io));
}

test "directory preview preserves the definition and exposes the author body" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const front = "---\r\nname: release-check\r\ndescription: Check a release before publishing.\r\n---\r\n";
    const body = "# Release\r\n\r\nSkill resource directory: use the release folder.\r\n";
    for ([_][]const u8{ front ++ body, front ++ resource_context ++ body }) |definition| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "SKILL.md", .data = definition });
        var preview = try previewDirectory(std.testing.io, std.testing.allocator, tmp.dir, .{});
        defer preview.deinit();
        try std.testing.expectEqualStrings("release-check", preview.invocation_name);
        try std.testing.expectEqualStrings("Check a release before publishing.", preview.description);
        try std.testing.expectEqual(@as(usize, 1), preview.file_count);
        try std.testing.expectEqualStrings(definition, preview.definition);
        try std.testing.expectEqualStrings(body, preview.authorBody());
    }
}

test "managed definitions preserve author bytes and are idempotent across line endings" {
    for ([_][]const u8{ "---\nname: demo\ndescription: Demo\n---\n", "---\r\nname: demo\r\ndescription: Demo\r\n---\r\n" }) |front| {
        const body = "Read references/中文 guide.txt.\r\n${CLAUDE_SKILL_DIR}/existing\n";
        const original = try std.mem.concat(std.testing.allocator, u8, &.{ front, body });
        defer std.testing.allocator.free(original);
        const managed = try managedDefinition(std.testing.allocator, original);
        defer std.testing.allocator.free(managed);
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ front, resource_context, body });
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, managed);
        const repeated = try managedDefinition(std.testing.allocator, managed);
        defer std.testing.allocator.free(repeated);
        try std.testing.expectEqualStrings(managed, repeated);
    }
    const no_newline = "---\nname: demo\n---";
    const managed = try managedDefinition(std.testing.allocator, no_newline);
    defer std.testing.allocator.free(managed);
    try std.testing.expectEqualStrings(no_newline ++ "\n" ++ resource_context, managed);
    const repeated = try managedDefinition(std.testing.allocator, managed);
    defer std.testing.allocator.free(repeated);
    try std.testing.expectEqualStrings(managed, repeated);
}

test "managed definitions reject invalid input and added bytes beyond the existing limit" {
    try std.testing.expectError(error.InvalidDefinition, managedDefinition(std.testing.allocator, "no front matter"));
    try std.testing.expectError(error.InvalidDefinition, managedDefinition(std.testing.allocator, "---\nname: demo\n---\n\xff"));
    const front = "---\nname: demo\n---\n";
    const original = try std.testing.allocator.alloc(u8, max_preview_definition_bytes - resource_context.len);
    defer std.testing.allocator.free(original);
    @memset(original, 'a');
    @memcpy(original[0..front.len], front);
    const managed = try managedDefinition(std.testing.allocator, original);
    defer std.testing.allocator.free(managed);
    try std.testing.expectEqual(max_preview_definition_bytes, managed.len);
    const repeated = try managedDefinition(std.testing.allocator, managed);
    defer std.testing.allocator.free(repeated);
    try std.testing.expectEqualStrings(managed, repeated);
    // A single additional source byte must fail; no truncation or larger budget.
    const oversized = try std.mem.concat(std.testing.allocator, u8, &.{ original, "a" });
    defer std.testing.allocator.free(oversized);
    try std.testing.expectError(error.DefinitionTooLarge, managedDefinition(std.testing.allocator, oversized));
}
