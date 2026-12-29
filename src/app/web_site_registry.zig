//! The local web sites a user has opened, and every port this identity has
//! handed out: `web-sites.json` (schema 1). A port once used is never handed to
//! another site, so a page's browser storage never passes to another folder
//! (docs/product-architecture.md §4.3, 打开文件和网页).
//!
//! Strict as settings are: an unknown field, another schema, an oversized
//! file or a port outside this identity's range is not understood. Such a
//! file is set aside and the registry starts empty; the ports it named can
//! then be handed out again, the one case in which a folder can meet an
//! origin another folder used. A store that cannot be read is never
//! written over.
const std = @import("std");
const config_file = @import("config_file");
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");

pub const schema: u32 = 1;
/// Sites remembered; the one opened longest ago goes first, its port stays
/// used. A site forgotten takes another port when it opens again, and what its
/// pages stored is out of their reach, so this is far more than anyone returns to.
pub const max_records = 4096;
/// The canonical path of a site's folder or file.
pub const max_path_bytes = 4096;
/// Every record at its longest, escaped, with the bitmap.
pub const max_file_bytes = 40 * 1024 * 1024;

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

/// What a site is: the folder it gives out, or the one file. A path can name
/// a folder now and a file later; those are two sites.
pub const Identity = struct {
    /// Canonical.
    path: []const u8,
    file: bool = false,

    pub fn eql(self: Identity, other: Identity) bool {
        return self.file == other.file and std.mem.eql(u8, self.path, other.path);
    }

    const Context = struct {
        pub fn hash(_: Context, identity: Identity) u64 {
            return std.hash.Wyhash.hash(@intFromBool(identity.file), identity.path);
        }

        pub fn eql(_: Context, left: Identity, right: Identity) bool {
            return left.eql(right);
        }
    };
};

pub const Record = struct {
    /// Its path is the registry's own.
    site: Identity,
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
        for (self.records.items) |record| self.allocator.free(record.site.path);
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
            const path = try self.allocator.dupe(u8, record.site.path);
            copy.records.appendAssumeCapacity(.{ .site = .{ .path = path, .file = record.site.file }, .port = record.port, .last_opened_ms = record.last_opened_ms });
        }
        return copy;
    }

    pub fn find(self: *const Registry, site: Identity) ?usize {
        for (self.records.items, 0..) |record, index| if (record.site.eql(site)) return index;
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

    /// Records `site` at `port`, now. A new site past the limit takes the
    /// place of the one opened longest ago that `live` does not hold.
    pub fn put(self: *Registry, site: Identity, port: u16, now_ms: u64, live: anytype) !void {
        std.debug.assert(site.path.len <= max_path_bytes);
        self.markUsed(port);
        if (self.find(site)) |index| {
            self.records.items[index].port = port;
            self.records.items[index].last_opened_ms = now_ms;
            return;
        }
        const owned = try self.allocator.dupe(u8, site.path);
        errdefer self.allocator.free(owned);
        if (self.records.items.len >= max_records) {
            var oldest: ?usize = null;
            for (self.records.items, 0..) |record, index| {
                if (live.holds(record.site)) continue;
                if (oldest == null or record.last_opened_ms < self.records.items[oldest.?].last_opened_ms) oldest = index;
            }
            const index = oldest orelse return error.RegistryFull;
            self.allocator.free(self.records.items[index].site.path);
            _ = self.records.swapRemove(index);
        }
        try self.records.append(self.allocator, .{ .site = .{ .path = owned, .file = site.file }, .port = port, .last_opened_ms = now_ms });
    }

    pub fn encode(self: *const Registry, allocator: std.mem.Allocator) ![]u8 {
        const sites = try allocator.alloc(WireSite, self.records.items.len);
        defer allocator.free(sites);
        for (self.records.items, sites) |record, *site| site.* = .{ .path = record.site.path, .file = record.site.file, .port = record.port, .last_opened_ms = record.last_opened_ms };
        const encoder = std.base64.standard.Encoder;
        const used = try allocator.alloc(u8, encoder.calcSize(self.used.len));
        defer allocator.free(used);
        _ = encoder.encode(used, self.used);
        return std.json.Stringify.valueAlloc(allocator, Wire{ .schema = schema, .sites = sites, .used = used }, .{});
    }

    /// Strict: anything not understood is an error, and nothing in it is trusted.
    pub fn decode(allocator: std.mem.Allocator, ports: PortRange, bytes: []const u8) !Registry {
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
        var seen: std.HashMapUnmanaged(Identity, void, Identity.Context, std.hash_map.default_max_load_percentage) = .empty;
        defer seen.deinit(allocator);
        try seen.ensureTotalCapacity(allocator, @intCast(wire.sites.len));
        var taken = try initEmpty(allocator, ports);
        defer taken.deinit();
        for (wire.sites) |site| {
            if (!validPath(site.path)) return error.InvalidSitePath;
            if (!ports.contains(site.port) or !registry.isUsed(site.port)) return error.InvalidSitePort;
            if (taken.isUsed(site.port)) return error.DuplicateSitePort;
            taken.markUsed(site.port);
            if (seen.getOrPutAssumeCapacity(.{ .path = site.path, .file = site.file }).found_existing) return error.DuplicateSitePath;
            registry.records.appendAssumeCapacity(.{ .site = .{ .path = try allocator.dupe(u8, site.path), .file = site.file }, .port = site.port, .last_opened_ms = site.last_opened_ms });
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
    /// Absent in what 0.3.11 and earlier wrote: every site was a folder.
    file: bool = false,
    port: u16,
    last_opened_ms: u64,
};

pub fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_path_bytes or !std.unicode.utf8ValidateSlice(path) or !std.fs.path.isAbsolute(path)) return false;
    for (path) |byte| if (std.ascii.isControl(byte)) return false;
    return true;
}

pub const LoadError = error{ OutOfMemory, Unavailable };

/// Reads the registry. A missing file is an empty registry; one that cannot
/// be read leaves the store unavailable and the file as it is; a damaged one
/// is set aside.
pub fn load(allocator: std.mem.Allocator, available: anyerror!config_file.File, ports: PortRange) LoadError!Registry {
    const file = available catch return error.Unavailable;
    const bytes = file.load(allocator, max_file_bytes) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Unavailable;
    defer if (bytes) |value| allocator.free(value);
    if (bytes) |value| {
        if (Registry.decode(allocator, ports, value)) |registry| return registry else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            file.setAside(err) catch return error.Unavailable;
        }
    }
    return Registry.initEmpty(allocator, ports);
}

/// Writes `registry`. The caller adopts it only after this returns.
pub fn commit(allocator: std.mem.Allocator, available: anyerror!config_file.File, registry: *const Registry, diagnostic: *fs.Diagnostic) !void {
    const file = try available;
    const bytes = try registry.encode(allocator);
    defer allocator.free(bytes);
    if (bytes.len > max_file_bytes) return error.RegistryTooLarge;
    try file.save(allocator, bytes, diagnostic).check();
}

const testing = std.testing;
const fs_engine = @import("metawork_fs_engine");
const file_name = config_file.Config.web_sites.fileName();

const no_live = struct {
    fn holds(_: @This(), _: Identity) bool {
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
        try registry.put(.{ .path = path }, @intCast(20000 + index), 1000 + index, no_live);
    }
    const Live = struct {
        fn holds(_: @This(), site: Identity) bool {
            return std.mem.endsWith(u8, site.path, "site-0");
        }
    };
    try registry.put(.{ .path = testPath("new") }, 25000, 5000, Live{});
    try testing.expectEqual(@as(usize, max_records), registry.records.items.len);
    try testing.expect(registry.find(.{ .path = testPath("site-0") }) != null);
    try testing.expect(registry.find(.{ .path = testPath("site-1") }) == null);
    try testing.expect(registry.isUsed(20001));
    // Reopening a remembered site keeps its record and takes its new time.
    try registry.put(.{ .path = testPath("site-2") }, 20002, 9000, no_live);
    try testing.expectEqual(@as(u64, 9000), registry.records.items[registry.find(.{ .path = testPath("site-2") }).?].last_opened_ms);
}

test "web site registry: what it writes it reads back, and nothing else" {
    var registry = try Registry.initEmpty(testing.allocator, test_ports);
    defer registry.deinit();
    try registry.put(.{ .path = testPath("中文 站点") }, 40003, 77, no_live);
    try registry.put(.{ .path = testPath("中文 站点"), .file = true }, 40004, 78, no_live);
    registry.markUsed(40005);
    const bytes = try registry.encode(testing.allocator);
    defer testing.allocator.free(bytes);
    var decoded = try Registry.decode(testing.allocator, test_ports, bytes);
    defer decoded.deinit();
    try testing.expectEqualSlices(u8, registry.used, decoded.used);
    try testing.expectEqualStrings(testPath("中文 站点"), decoded.records.items[0].site.path);
    try testing.expectEqual(@as(u16, 40003), decoded.records.items[0].port);
    // One path as a folder and as a file is two sites.
    try testing.expectEqual(@as(u16, 40004), decoded.records.items[decoded.find(.{ .path = testPath("中文 站点"), .file = true }).?].port);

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
        "{\"schema\":1,\"sites\":[{\"path\":\"" ++ path ++ "\",\"port\":40000,\"last_opened_ms\":1},{\"path\":\"" ++ path ++ "\",\"file\":true,\"port\":40000,\"last_opened_ms\":1}],\"used\":\"AQA=\"}",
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
    directory: config_file.testing.Directory,

    fn init(self: *Fixture) !void {
        self.tmp = testing.tmpDir(.{ .iterate = true });
        self.engine.init(testing.io);
        self.directory = try .of(self.tmp.dir);
    }

    fn deinit(self: *Fixture) void {
        self.engine.deinit();
        self.tmp.cleanup();
    }

    fn file(self: *Fixture) config_file.File {
        var result = self.directory.file(.web_sites);
        result.files = self.engine.files(0);
        return result;
    }

    fn quarantineCount(self: *Fixture) !usize {
        var it = self.tmp.dir.iterate();
        var count: usize = 0;
        while (try it.next(testing.io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, ".unseen.quarantine")) count += 1;
        }
        return count;
    }
};

test "web site registry: a committed registry survives a reload" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var loaded = try load(testing.allocator, fixture.file(), test_ports);
    defer loaded.deinit();
    try loaded.put(.{ .path = testPath("a") }, 40002, 5, no_live);
    var diagnostic: fs.Diagnostic = undefined;
    try commit(testing.allocator, fixture.file(), &loaded, &diagnostic);
    var again = try load(testing.allocator, fixture.file(), test_ports);
    defer again.deinit();
    try testing.expectEqual(@as(u16, 40002), again.records.items[again.find(.{ .path = testPath("a") }).?].port);
}

test "web site registry: a write nobody could confirm is committed only when the file holds it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var registry = try Registry.initEmpty(testing.allocator, test_ports);
    defer registry.deinit();
    try registry.put(.{ .path = testPath("a") }, 40002, 5, no_live);
    var diagnostic: fs.Diagnostic = undefined;
    {
        // Replaced, and then not confirmed.
        fs_engine.testing.arm(.{ .step = .sync_parent, .action = .{ .fail = error.InUse } });
        defer fs_engine.testing.disarm();
        try commit(testing.allocator, fixture.file(), &registry, &diagnostic);
    }
    try registry.put(.{ .path = testPath("b") }, 40003, 6, no_live);
    try testing.expectError(error.OutcomeUnknown, commit(testing.allocator, config_file.testing.unwritten(fixture.file()), &registry, &diagnostic));
    var again = try load(testing.allocator, fixture.file(), test_ports);
    defer again.deinit();
    try testing.expectEqual(@as(usize, 1), again.records.items.len);
    try testing.expectEqual(@as(u16, 40002), again.records.items[again.find(.{ .path = testPath("a") }).?].port);
}

test "web site registry: a damaged file is set aside and the registry starts empty" {
    for ([_][]const u8{ "{\"schema\":1}", "" }) |damaged| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = damaged });
        var loaded = try load(testing.allocator, fixture.file(), test_ports);
        defer loaded.deinit();
        try testing.expectEqual(@as(usize, 0), loaded.records.items.len);
        try testing.expectEqual(@as(usize, 1), try fixture.quarantineCount());
        try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, file_name, .{}));
    }
}

test "web site registry: a file that cannot be read is unavailable, not damaged" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    try dir.writeFile(testing.io, .{ .sub_path = file_name, .data = "{\"schema\":1}" });
    var unreadable = try config_file.testing.Unreadable.hold(dir, file_name);
    defer unreadable.release();
    try testing.expectError(error.Unavailable, load(testing.allocator, fixture.file(), test_ports));
    try testing.expectEqual(@as(usize, 0), try fixture.quarantineCount());
    _ = try dir.statFile(testing.io, file_name, .{});
}

test "web site registry: a store that cannot be read is unavailable and left as it is" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // A directory where the file belongs.
    try fixture.tmp.dir.createDirPath(testing.io, file_name ++ "/keep");
    try testing.expectError(error.Unavailable, load(testing.allocator, fixture.file(), test_ports));
    var registry = try Registry.initEmpty(testing.allocator, test_ports);
    defer registry.deinit();
    var diagnostic: fs.Diagnostic = undefined;
    if (commit(testing.allocator, fixture.file(), &registry, &diagnostic)) |_| return error.TestUnexpectedResult else |_| {}
    try testing.expectEqual(.directory, (try fixture.tmp.dir.statFile(testing.io, file_name ++ "/keep", .{})).kind);
}
