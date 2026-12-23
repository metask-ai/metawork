//! The local web sites a user has opened, and every port this identity has
//! handed out: `<data>/web-sites/web-sites.json` (schema 1), written
//! through the Foundation fs port. A port once used is never handed to
//! another site, so a page's browser storage never passes to another folder
//! (docs/product-architecture.md, 工作区文件打开).
//!
//! Strict as settings are: an unknown field, another schema, an oversized
//! file or a port outside this identity's range is not understood. Such a
//! file is set aside and the registry starts empty; the ports it named can
//! then be handed out again, the one case in which a folder can meet an
//! origin another folder used. A store that cannot be read is never
//! written over.
const std = @import("std");
const fs = @import("metawork_fs_contract");
const data_directories = @import("data_directories.zig");

pub const directory_name = data_directories.Directory.@"web-sites".name();
pub const file_name = "web-sites.json";
pub const schema: u32 = 1;
/// Sites remembered; the one opened longest ago goes first, its port stays used.
pub const max_records = 256;
/// A site folder's canonical path.
pub const max_path_bytes = 4096;
/// Every record at its longest, escaped, with the bitmap.
pub const max_file_bytes = 4 * 1024 * 1024;

const prefix = fs.Prefix.init("web-sites");
const quarantine_stem = ".web-sites.";
const quarantine_suffix = ".quarantine";

/// The ports one identity hands out, inclusive.
pub const PortRange = struct {
    first: u16,
    last: u16,

    pub fn count(self: PortRange) u16 {
        return self.last - self.first + 1;
    }

    pub fn contains(self: PortRange, port: u16) bool {
        return port >= self.first and port <= self.last;
    }

    fn bitmapBytes(self: PortRange) usize {
        return (@as(usize, self.count()) + 7) / 8;
    }
};

pub const Record = struct {
    path: []u8,
    port: u16,
    last_opened_ms: u64,
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    ports: PortRange,
    records: std.ArrayList(Record) = .empty,
    /// One bit per port of `ports`, set once the port was handed out or found taken.
    used: []u8,

    pub fn initEmpty(allocator: std.mem.Allocator, ports: PortRange) !Registry {
        const used = try allocator.alloc(u8, ports.bitmapBytes());
        @memset(used, 0);
        return .{ .allocator = allocator, .ports = ports, .used = used };
    }

    pub fn deinit(self: *Registry) void {
        for (self.records.items) |record| self.allocator.free(record.path);
        self.records.deinit(self.allocator);
        self.allocator.free(self.used);
        self.* = undefined;
    }

    pub fn clone(self: *const Registry) !Registry {
        var copy = try initEmpty(self.allocator, self.ports);
        errdefer copy.deinit();
        @memcpy(copy.used, self.used);
        try copy.records.ensureTotalCapacity(self.allocator, self.records.items.len + 1);
        for (self.records.items) |record| {
            const path = try self.allocator.dupe(u8, record.path);
            copy.records.appendAssumeCapacity(.{ .path = path, .port = record.port, .last_opened_ms = record.last_opened_ms });
        }
        return copy;
    }

    pub fn find(self: *const Registry, path: []const u8) ?usize {
        for (self.records.items, 0..) |record, index| if (std.mem.eql(u8, record.path, path)) return index;
        return null;
    }

    pub fn isUsed(self: *const Registry, port: u16) bool {
        std.debug.assert(self.ports.contains(port));
        const bit = port - self.ports.first;
        return self.used[bit / 8] & (@as(u8, 1) << @intCast(bit % 8)) != 0;
    }

    pub fn markUsed(self: *Registry, port: u16) void {
        std.debug.assert(self.ports.contains(port));
        const bit = port - self.ports.first;
        self.used[bit / 8] |= @as(u8, 1) << @intCast(bit % 8);
    }

    /// The first port not yet used, scanning from `start` round the range.
    pub fn nextFree(self: *const Registry, start: u16) ?u16 {
        const count = self.ports.count();
        var offset: u16 = 0;
        while (offset < count) : (offset += 1) {
            const port: u16 = self.ports.first + @as(u16, @intCast((@as(u32, start - self.ports.first) + offset) % count));
            if (!self.isUsed(port)) return port;
        }
        return null;
    }

    /// Records `path` at `port`, now. A new site past the limit takes the
    /// place of the one opened longest ago that `live` does not hold.
    pub fn put(self: *Registry, path: []const u8, port: u16, now_ms: u64, live: anytype) !void {
        std.debug.assert(path.len <= max_path_bytes);
        self.markUsed(port);
        if (self.find(path)) |index| {
            self.records.items[index].port = port;
            self.records.items[index].last_opened_ms = now_ms;
            return;
        }
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        if (self.records.items.len >= max_records) {
            var oldest: ?usize = null;
            for (self.records.items, 0..) |record, index| {
                if (live.holds(record.path)) continue;
                if (oldest == null or record.last_opened_ms < self.records.items[oldest.?].last_opened_ms) oldest = index;
            }
            const index = oldest orelse return error.RegistryFull;
            self.allocator.free(self.records.items[index].path);
            _ = self.records.swapRemove(index);
        }
        try self.records.append(self.allocator, .{ .path = owned, .port = port, .last_opened_ms = now_ms });
    }

    pub fn encode(self: *const Registry, allocator: std.mem.Allocator) ![]u8 {
        const sites = try allocator.alloc(WireSite, self.records.items.len);
        defer allocator.free(sites);
        for (self.records.items, sites) |record, *site| site.* = .{ .path = record.path, .port = record.port, .last_opened_ms = record.last_opened_ms };
        const encoder = std.base64.standard.Encoder;
        const used = try allocator.alloc(u8, encoder.calcSize(self.used.len));
        defer allocator.free(used);
        _ = encoder.encode(used, self.used);
        return std.json.Stringify.valueAlloc(allocator, Wire{ .schema = schema, .sites = sites, .used = used }, .{});
    }

    /// Strict: anything not understood is an error, and nothing in it is trusted.
    pub fn decode(allocator: std.mem.Allocator, ports: PortRange, bytes: []const u8) !Registry {
        if (bytes.len > max_file_bytes) return error.RegistryTooLarge;
        const parsed = try std.json.parseFromSlice(Wire, allocator, bytes, .{ .ignore_unknown_fields = false });
        defer parsed.deinit();
        const wire = parsed.value;
        if (wire.schema != schema) return error.UnsupportedSchema;
        if (wire.sites.len > max_records) return error.TooManySites;
        var registry = try initEmpty(allocator, ports);
        errdefer registry.deinit();
        const decoder = std.base64.standard.Decoder;
        if ((decoder.calcSizeForSlice(wire.used) catch return error.InvalidBitmap) != registry.used.len) return error.InvalidBitmap;
        decoder.decode(registry.used, wire.used) catch return error.InvalidBitmap;
        // Bits past the last port of the range are never set.
        const spare = registry.used.len * 8 - ports.count();
        if (spare != 0 and registry.used[registry.used.len - 1] >> @intCast(8 - spare) != 0) return error.InvalidBitmap;
        try registry.records.ensureTotalCapacity(allocator, wire.sites.len + 1);
        for (wire.sites, 0..) |site, index| {
            if (!validPath(site.path)) return error.InvalidSitePath;
            if (!ports.contains(site.port) or !registry.isUsed(site.port)) return error.InvalidSitePort;
            for (wire.sites[0..index]) |earlier| {
                if (earlier.port == site.port) return error.DuplicateSitePort;
                if (std.mem.eql(u8, earlier.path, site.path)) return error.DuplicateSitePath;
            }
            registry.records.appendAssumeCapacity(.{ .path = try allocator.dupe(u8, site.path), .port = site.port, .last_opened_ms = site.last_opened_ms });
        }
        return registry;
    }
};

const Wire = struct {
    schema: u32,
    sites: []const WireSite,
    used: []const u8,
};

const WireSite = struct {
    path: []const u8,
    port: u16,
    last_opened_ms: u64,
};

pub fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_path_bytes or !std.unicode.utf8ValidateSlice(path) or !std.fs.path.isAbsolute(path)) return false;
    for (path) |byte| if (std.ascii.isControl(byte)) return false;
    return true;
}

pub const LoadError = error{ OutOfMemory, Unavailable };

pub const Loaded = struct {
    registry: Registry,
    /// Why an undecodable file was set aside, when one was.
    quarantined: ?anyerror = null,
};

/// Reads the registry in its own `directory`. A missing file is an empty
/// registry; one that cannot be read leaves the store unavailable and the
/// file as it is; one that cannot be understood is set aside.
pub fn load(allocator: std.mem.Allocator, io: std.Io, files: fs.Files, directory: []const u8, ports: PortRange) LoadError!Loaded {
    var dir = openDirectory(io, files, directory) catch return error.Unavailable;
    defer dir.close(io);
    _ = files.sweep(io, dir, prefix);
    const file = files.openFile(io, dir, file_name, .{}, null) catch |err| switch (err) {
        error.NotFound => return .{ .registry = try Registry.initEmpty(allocator, ports) },
        else => return error.Unavailable,
    };
    const bytes = blk: {
        defer file.close(io);
        const stat = file.stat(io) catch return error.Unavailable;
        // Larger than anything this schema writes: not understood.
        if (stat.size > max_file_bytes) break :blk null;
        const buffer = try allocator.alloc(u8, @intCast(stat.size));
        errdefer allocator.free(buffer);
        const count = file.readPositionalAll(io, buffer, 0) catch return error.Unavailable;
        if (count != buffer.len) return error.Unavailable;
        break :blk buffer;
    };
    defer if (bytes) |value| allocator.free(value);
    const reason: anyerror = if (bytes) |value| reason: {
        const registry = Registry.decode(allocator, ports, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :reason err,
        };
        return .{ .registry = registry };
    } else error.RegistryTooLarge;
    var random: [16]u8 = undefined;
    io.random(&random);
    var name_storage: [quarantine_stem.len + 32 + quarantine_suffix.len]u8 = undefined;
    const name = std.fmt.bufPrint(&name_storage, quarantine_stem ++ "{s}" ++ quarantine_suffix, .{std.fmt.bytesToHex(random, .lower)}) catch unreachable;
    files.move(io, dir, file_name, dir, name, .exclusive, null) catch return error.Unavailable;
    return .{ .registry = try Registry.initEmpty(allocator, ports), .quarantined = reason };
}

/// Writes `registry` durably. The caller adopts it only after this returns.
pub fn commit(allocator: std.mem.Allocator, io: std.Io, files: fs.Files, directory: []const u8, registry: *const Registry, diagnostic: *fs.Diagnostic) !void {
    const bytes = try registry.encode(allocator);
    defer allocator.free(bytes);
    if (bytes.len > max_file_bytes) return error.RegistryTooLarge;
    var dir = try openDirectory(io, files, directory);
    defer dir.close(io);
    try files.replace(io, dir, file_name, prefix, bytes, diagnostic);
}

/// Opened for each use and closed after it: a directory handle held open
/// on Windows would stand in the way of whoever moves the data directory.
fn openDirectory(io: std.Io, files: fs.Files, directory: []const u8) !std.Io.Dir {
    return data_directories.open(io, files, directory, .{ .iterate = true });
}

const testing = std.testing;
const fs_engine = @import("metawork_fs_engine");

const no_live = struct {
    fn holds(_: @This(), _: []const u8) bool {
        return false;
    }
}{};

const test_ports: PortRange = .{ .first = 40000, .last = 40009 };

fn testPath(comptime name: []const u8) []const u8 {
    return if (@import("builtin").os.tag == .windows) "C:\\sites\\" ++ name else "/sites/" ++ name;
}

test "web site registry: a port is used once, and scanning wraps round the range" {
    var registry = try Registry.initEmpty(testing.allocator, test_ports);
    defer registry.deinit();
    try testing.expectEqual(@as(usize, 2), registry.used.len);
    try testing.expectEqual(@as(?u16, 40007), registry.nextFree(40007));
    for ([_]u16{ 40007, 40008, 40009 }) |port| registry.markUsed(port);
    try testing.expectEqual(@as(?u16, 40000), registry.nextFree(40007));
    for (test_ports.first..test_ports.last + 1) |port| registry.markUsed(@intCast(port));
    try testing.expectEqual(@as(?u16, null), registry.nextFree(40003));
}

test "web site registry: the site opened longest ago goes first, never a live one, and its port stays used" {
    var registry = try Registry.initEmpty(testing.allocator, .{ .first = 20000, .last = 29999 });
    defer registry.deinit();
    var name: [64]u8 = undefined;
    for (0..max_records) |index| {
        const path = try std.fmt.bufPrint(&name, "{s}{d}", .{ testPath("site-"), index });
        try registry.put(path, @intCast(20000 + index), 1000 + index, no_live);
    }
    const Live = struct {
        fn holds(_: @This(), path: []const u8) bool {
            return std.mem.endsWith(u8, path, "site-0");
        }
    };
    try registry.put(testPath("new"), 21000, 5000, Live{});
    try testing.expectEqual(@as(usize, max_records), registry.records.items.len);
    try testing.expect(registry.find(testPath("site-0")) != null);
    try testing.expect(registry.find(testPath("site-1")) == null);
    try testing.expect(registry.isUsed(20001));
    // Reopening a remembered site keeps its record and takes its new time.
    try registry.put(testPath("site-2"), 20002, 9000, no_live);
    try testing.expectEqual(@as(u64, 9000), registry.records.items[registry.find(testPath("site-2")).?].last_opened_ms);
}

test "web site registry: what it writes it reads back, and nothing else" {
    var registry = try Registry.initEmpty(testing.allocator, test_ports);
    defer registry.deinit();
    try registry.put(testPath("中文 站点"), 40003, 77, no_live);
    registry.markUsed(40005);
    const bytes = try registry.encode(testing.allocator);
    defer testing.allocator.free(bytes);
    var decoded = try Registry.decode(testing.allocator, test_ports, bytes);
    defer decoded.deinit();
    try testing.expectEqualSlices(u8, registry.used, decoded.used);
    try testing.expectEqualStrings(testPath("中文 站点"), decoded.records.items[0].path);
    try testing.expectEqual(@as(u16, 40003), decoded.records.items[0].port);

    const path = if (@import("builtin").os.tag == .windows) "C:\\\\sites\\\\a" else "/sites/a";
    for ([_][]const u8{
        "{\"schema\":2,\"sites\":[],\"used\":\"AAA=\"}",
        "{\"schema\":1,\"sites\":[],\"used\":\"AAA=\",\"more\":1}",
        "{\"schema\":1,\"sites\":[]}",
        "{\"schema\":1,\"sites\":[],\"used\":\"AAAA\"}",
        "{\"schema\":1,\"sites\":[],\"used\":\"AAQ=\"}",
        "{\"schema\":1,\"sites\":[{\"path\":\"" ++ path ++ "\",\"port\":40001,\"last_opened_ms\":1}],\"used\":\"AAA=\"}",
        "{\"schema\":1,\"sites\":[{\"path\":\"" ++ path ++ "\",\"port\":39999,\"last_opened_ms\":1}],\"used\":\"AAA=\"}",
        "{\"schema\":1,\"sites\":[{\"path\":\"relative\",\"port\":40000,\"last_opened_ms\":1}],\"used\":\"AQA=\"}",
        "{\"schema\":1,\"sites\":[{\"path\":\"" ++ path ++ "\",\"port\":40000,\"last_opened_ms\":1},{\"path\":\"" ++ path ++ "\",\"port\":40001,\"last_opened_ms\":1}],\"used\":\"AwA=\"}",
        "{\"schema\":1,\"sites\":[{\"path\":\"" ++ path ++ "\",\"port\":40000,\"last_opened_ms\":1,\"x\":0}],\"used\":\"AQA=\"}",
        "not json",
    }) |text| {
        if (Registry.decode(testing.allocator, test_ports, text)) |value| {
            var unexpected = value;
            unexpected.deinit();
            std.debug.print("decoded {s}\n", .{text});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    var valid = try Registry.decode(testing.allocator, test_ports, "{\"schema\":1,\"sites\":[{\"path\":\"" ++ path ++ "\",\"port\":40000,\"last_opened_ms\":1}],\"used\":\"AQA=\"}");
    valid.deinit();
}

const Fixture = struct {
    tmp: testing.TmpDir,
    engine: fs_engine.Engine,
    directory: []u8,

    fn init(self: *Fixture) !void {
        self.tmp = testing.tmpDir(.{});
        self.engine.init(testing.io);
        const root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        self.directory = try data_directories.path(testing.allocator, root, .@"web-sites");
    }

    fn deinit(self: *Fixture) void {
        testing.allocator.free(self.directory);
        self.engine.deinit();
        self.tmp.cleanup();
    }

    fn files(self: *Fixture) fs.Files {
        return self.engine.files(0);
    }

    fn quarantineCount(self: *Fixture) !usize {
        var dir = try self.tmp.dir.openDir(testing.io, directory_name, .{ .iterate = true });
        defer dir.close(testing.io);
        var it = dir.iterate();
        var count: usize = 0;
        while (try it.next(testing.io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, quarantine_stem) and std.mem.endsWith(u8, entry.name, quarantine_suffix)) count += 1;
        }
        return count;
    }
};

test "web site registry: a committed registry survives a reload" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var loaded = try load(testing.allocator, testing.io, fixture.files(), fixture.directory, test_ports);
    try testing.expectEqual(@as(?anyerror, null), loaded.quarantined);
    defer loaded.registry.deinit();
    try loaded.registry.put(testPath("a"), 40002, 5, no_live);
    var diagnostic: fs.Diagnostic = undefined;
    try commit(testing.allocator, testing.io, fixture.files(), fixture.directory, &loaded.registry, &diagnostic);
    var again = try load(testing.allocator, testing.io, fixture.files(), fixture.directory, test_ports);
    defer again.registry.deinit();
    try testing.expectEqual(@as(u16, 40002), again.registry.records.items[again.registry.find(testPath("a")).?].port);
}

test "web site registry: an undecodable file is set aside and the registry starts empty" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, directory_name);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = directory_name ++ "/" ++ file_name, .data = "{\"schema\":1}" });
    var loaded = try load(testing.allocator, testing.io, fixture.files(), fixture.directory, test_ports);
    defer loaded.registry.deinit();
    try testing.expect(loaded.quarantined != null);
    try testing.expectEqual(@as(usize, 0), loaded.registry.records.items.len);
    try testing.expectEqual(@as(usize, 1), try fixture.quarantineCount());
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, directory_name ++ "/" ++ file_name, .{}));
}

test "web site registry: a store that cannot be read is unavailable and left as it is" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // A file where the directory belongs.
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = directory_name, .data = "keep" });
    try testing.expectError(error.Unavailable, load(testing.allocator, testing.io, fixture.files(), fixture.directory, test_ports));
    var registry = try Registry.initEmpty(testing.allocator, test_ports);
    defer registry.deinit();
    var diagnostic: fs.Diagnostic = undefined;
    if (commit(testing.allocator, testing.io, fixture.files(), fixture.directory, &registry, &diagnostic)) |_| return error.TestUnexpectedResult else |_| {}
    const kept = try fixture.tmp.dir.readFileAlloc(testing.io, directory_name, testing.allocator, .limited(16));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("keep", kept);
}
