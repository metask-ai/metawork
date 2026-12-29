//! Application's local web sites (#309). An HTML file opens in the default
//! browser or in the Task panel from `http://127.0.0.1:<port>/`, served from
//! its folder, so `fetch`, ES modules and Service Workers work as they do on
//! any web server. One folder is one site, one port and one origin; the port
//! is remembered and never handed to another site (web_site_registry.zig).
//!
//! An HTML file directly in the root of a directory the user chose is a site
//! of its own that serves that file alone: the rest of the root is not the
//! page's to read. A directory MetaWork made for one Task is served whole,
//! root included, as any folder is.
//!
//! A PDF the Task panel shows is a site of its one file wherever it is, and
//! only for as long as a page shows it. It has no storage to keep, so its port
//! is a passing one and nothing remembers it.
//!
//! What a request may ask for is web_site_request.zig's. This file owns the
//! listeners and connections: their threads (one std.Io.Threaded of their
//! own, bounded), their deadlines, and when they stop: a Workspace revoked,
//! a site evicted for a newer one, the last page of a PDF closed, or
//! Application exiting. It logs only that lifecycle, never a request, a path
//! or a URL.
//!
//! Threads: `prepare` runs on Product's file worker, everything else that
//! changes the set of sites on the main loop. `lock` guards that set and is
//! never held across blocking work; `registry_lock` lets one worker at a
//! time load, choose a port, bind and commit.
const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");
const app_identity = @import("metawork_app_identity");
const output_file = @import("app_output_file");
const select_start = @import("metawork_select_start");
const loopback_listen = @import("metawork_loopback_listen");
const rules = @import("web_site_request.zig");
const registry = @import("web_site_registry.zig");
const config_file = @import("config_file");
const RootKind = @import("metawork_product_control_ports").RootKind;

pub const PortRange = registry.PortRange;

/// Each identity hands out its own ports, so builds that run side by side
/// never give one port to two folders. All stay below the systems' dynamic
/// ports (49152 and up).
///
/// A site keeps its port for good, so one range is ten thousand folders and
/// files ever opened as sites on this computer.
pub fn portsFor(kind: app_identity.ArtifactKind) PortRange {
    return switch (kind) {
        .release => .{ .first = 20000, .last = 29999 },
        .development => .{ .first = 30000, .last = 39999 },
        .automation => .{ .first = 40000, .last = 48999 },
    };
}

/// The systems' dynamic ports, which no identity hands out: whatever a site
/// takes from here for a while, no page ever stored anything behind it.
const passing_ports: PortRange = .{ .first = 49152, .last = 65535 };

/// Sites with a listener. Past it, opening another stops the one whose last
/// request is oldest; its port stays its own.
pub const max_live_sites = 16;
/// Connections answered at once, over every site and by one.
pub const max_connections = 8;
pub const max_site_connections = 4;
/// Every listener's accept, every connection and the two arms of the one
/// Select a connection waits in: 16 + 8 × (1 + 2).
pub const concurrent_limit = max_live_sites + max_connections * 3;
pub const stack_bytes = 512 * 1024;
const chunk_bytes = 64 * 1024;
/// Ports the system refuses before an open gives up finding one.
const max_refused_ports = 64;
pub const max_url_bytes = "http://".len + rules.loopback_host.len + ":65535/".len + 3 * 255;

pub const Options = struct {
    /// The registry's file, or why it cannot be used in this launch.
    registry: anyerror!config_file.File,
    ports: PortRange,
    log_sink: ?log.Sink = null,
    /// From a connection's turn to its whole request head.
    head_timeout_ms: u32 = 10_000,
    /// For each piece of a response to go out.
    write_timeout_ms: u32 = 10_000,
    /// Wakes the main loop once a page is `incomplete`.
    notifier: ?Notifier = null,

    pub const Notifier = struct { context: *anyopaque, wake_fn: *const fn (*anyopaque) void };
};

pub const StopReason = enum { workspace_revoked, evicted, closed, shutdown };

/// One open prepared on a worker: the site it reached and the URL its
/// entry page opens at. The main loop activates it, and releases it once
/// it is handed over, or, for a page of the Task panel, once that closes.
pub const Prepared = struct {
    site: u64,
    url_bytes: [max_url_bytes]u8,
    url_len: usize,

    pub fn url(self: *const Prepared) []const u8 {
        return self.url_bytes[0..self.url_len];
    }

    /// Whether `address` is on this site.
    pub fn owns(self: *const Prepared, address: []const u8) bool {
        return std.mem.startsWith(u8, address, self.url()[0 .. self.entry() + 1]);
    }

    /// The file an address of this site names, below the site's folder.
    /// Null when it names none, as a route a script made up does.
    pub fn fileAt(self: *const Prepared, address: []const u8, storage: *[rules.max_decoded_bytes]u8) ?[]const u8 {
        return if (self.owns(address)) rules.fileNamed(address[self.entry()..], storage) else null;
    }

    fn entry(self: *const Prepared) usize {
        return std.mem.lastIndexOfScalar(u8, self.url(), '/').?;
    }
};

pub const max_file_name_bytes = rules.max_decoded_bytes;

/// What a site serves.
const Extent = struct {
    identity: registry.Identity,
    /// The length of the folder's path, which `identity.path` starts with.
    folder_len: usize,

    fn folder(self: Extent) []const u8 {
        return self.identity.path[0..self.folder_len];
    }

    /// The one file, or null for the whole folder.
    fn only(self: Extent) ?[]const u8 {
        return if (self.identity.file) std.fs.path.basename(self.identity.path) else null;
    }
};

const Site = struct {
    id: u64,
    owner: *Sites,
    /// Its path is the site's own.
    extent: Extent,
    /// Its port is its own for good, and it serves on after what opened it.
    /// One that does not last stops once nothing holds it.
    lasting: bool,
    port: u16,
    listener: net.Server,
    accept: ?std.Io.Future(void) = null,
    connections: std.Io.Group = .init,
    /// Places for the connections answered at once. One more waits.
    places: std.Io.Semaphore = .{ .permits = max_site_connections },
    stopping: std.atomic.Value(bool) = .init(false),
    /// Handed over at least once. Until then every request gets 503.
    active: std.atomic.Value(bool) = .init(false),
    last_request_ms: std.atomic.Value(u64) = .init(0),
    refused: std.atomic.Value(u32) = .init(0),
    /// The page of a one-file site asked for a file beside its own since it
    /// last loaded. Whether that file is there is never looked at, so what
    /// follows from this tells the page nothing.
    incomplete: std.atomic.Value(bool) = .init(false),
    /// Opens prepared and not yet released, those a page shows included.
    /// Under the owner's `lock`.
    pending: u32 = 0,

    /// Waits for a place; false when the site stops. A stop that comes as a
    /// place is freed can end the wait as if it had not come, so the place
    /// is given back.
    fn enter(self: *Site, places: *std.Io.Semaphore) bool {
        const io = self.owner.io();
        places.wait(io) catch return false;
        if (!self.stopping.load(.acquire)) return true;
        places.post(io);
        return false;
    }

    fn leave(self: *Site) void {
        const io = self.owner.io();
        self.owner.places.post(io);
        self.places.post(io);
    }
};

pub const Sites = struct {
    allocator: std.mem.Allocator,
    threaded: std.Io.Threaded,
    io_value: std.Io,
    options: Options,
    registry_lock: std.Io.Mutex = .init,
    registry: ?registry.Registry = null,
    lock: std.Io.Mutex = .init,
    live: [max_live_sites + 1]?*Site = @splat(null),
    next_id: u64 = 1,
    closed: bool = false,
    /// Places for the connections answered at once, over every site.
    places: std.Io.Semaphore = .{ .permits = max_connections },
    /// Tests only: answers a bind before the system does.
    test_bind: if (builtin.is_test) ?*const fn (u16) ?anyerror else void = if (builtin.is_test) null else {},

    /// In place: the Threaded and every task it runs point back here.
    pub fn init(self: *Sites, allocator: std.mem.Allocator, options: Options) void {
        self.* = .{
            .allocator = allocator,
            .threaded = .init(allocator, .{
                .stack_size = stack_bytes,
                .concurrent_limit = .limited(concurrent_limit),
                .async_limit = .nothing,
            }),
            .io_value = undefined,
            .options = options,
        };
        self.io_value = self.threaded.io();
    }

    pub fn deinit(self: *Sites) void {
        self.shutdown();
        if (self.registry) |*value| value.deinit();
        self.threaded.deinit();
        self.* = undefined;
    }

    fn io(self: *Sites) std.Io {
        return self.io_value;
    }

    /// Worker. Makes what `relative` (below the Workspace `root`) opens from
    /// a serving site, binding its listener if it has none, and returns the
    /// URL its entry page opens at. The site answers 503 until `activate`.
    pub fn prepare(self: *Sites, root: []const u8, kind: RootKind, relative: []const u8, cancelled: *const std.atomic.Value(bool)) !Prepared {
        const slash = std.mem.lastIndexOfScalar(u8, relative, '/');
        const name = relative[if (slash) |index| index + 1 else 0..];
        // What the browser would only get a 404 for is refused here.
        if (!rules.entryAllowed(name)) return error.FileOpenFailed;
        var path_buffer: [registry.max_path_bytes]u8 = undefined;
        const folder = if (slash) |index| relative[0..index] else null;
        const extent = self.locate(root, folder, name, folder == null and kind == .chosen, &path_buffer) catch |err| return self.startFailed(.folder, err);
        const io_value = self.io();
        self.registry_lock.lockUncancelable(io_value);
        defer self.registry_lock.unlock(io_value);
        if (cancelled.load(.acquire)) return error.Cancelled;
        const current = try self.loadedRegistry();
        const now_ms = clockMs(io_value, .real);
        if (self.reuse(extent.identity)) |live| {
            // The time only orders which record goes first; the next commit
            // carries it.
            if (current.find(extent.identity)) |index| current.records.items[index].last_opened_ms = now_ms;
            return prepared(live.id, live.port, name);
        }
        var candidate = current.clone() catch |err| return self.startFailed(.registry, err);
        var adopted = false;
        defer if (!adopted) candidate.deinit();
        const remembered: ?u16 = if (current.find(extent.identity)) |index| current.records.items[index].port else null;
        var bound: Bound = undefined;
        var changed_from: ?u16 = null;
        if (remembered) |port| {
            if (self.bind(port)) |listener| {
                bound = .{ .listener = listener, .port = port };
            } else |err| switch (err) {
                // Someone else holds the old address now, or the system has
                // reserved it since. Either way its origin cannot be kept,
                // and its storage stays behind in the browser; the site
                // moves on rather than failing every open from now on.
                error.AddressInUse, error.AccessDenied => {
                    changed_from = port;
                    bound = try self.allocate(&candidate);
                },
                else => return self.startFailed(.bind, err),
            }
        } else bound = try self.allocate(&candidate);
        var listener_owned = true;
        defer if (listener_owned) loopback_listen.close(&bound.listener, io_value);
        candidate.put(extent.identity, bound.port, now_ms, LiveView{ .sites = self }) catch |err| return self.startFailed(.registry, err);
        var diagnostic: fs.Diagnostic = undefined;
        registry.commit(self.allocator, self.registryFile(), &candidate, &diagnostic) catch |err| return self.startFailed(.commit, err);
        current.deinit();
        self.registry = candidate;
        adopted = true;
        if (changed_from) |port| self.record(.warn, .@"web_site.address_changed", .{ .from_port = port, .port = bound.port });
        listener_owned = false;
        return self.start(extent, bound, true, name);
    }

    /// Worker. Makes the one file `relative` a site that lasts as long as the
    /// opens and pages that hold it. The site answers 503 until `activate`.
    pub fn prepareAlone(self: *Sites, root: []const u8, relative: []const u8, cancelled: *const std.atomic.Value(bool)) !Prepared {
        const slash = std.mem.lastIndexOfScalar(u8, relative, '/');
        const name = relative[if (slash) |index| index + 1 else 0..];
        if (!rules.entryAllowed(name)) return error.FileOpenFailed;
        var path_buffer: [registry.max_path_bytes]u8 = undefined;
        const extent = self.locate(root, if (slash) |index| relative[0..index] else null, name, true, &path_buffer) catch |err| return self.startFailed(.folder, err);
        const io_value = self.io();
        self.registry_lock.lockUncancelable(io_value);
        defer self.registry_lock.unlock(io_value);
        if (cancelled.load(.acquire)) return error.Cancelled;
        // Opened again while a page shows it, it is read again at its address.
        if (self.reuse(extent.identity)) |live| return prepared(live.id, live.port, name);
        return self.start(extent, try self.borrow(), false, name);
    }

    /// Starts a site at `bound`, which it takes over, held by the open that
    /// asked for it.
    fn start(self: *Sites, extent: Extent, bound: Bound, lasting: bool, name: []const u8) !Prepared {
        const io_value = self.io();
        var listener = bound.listener;
        var listener_owned = true;
        defer if (listener_owned) loopback_listen.close(&listener, io_value);
        try self.makeRoom();
        const site = self.allocator.create(Site) catch |err| return self.startFailed(.start, err);
        const site_path = self.allocator.dupe(u8, extent.identity.path) catch |err| {
            self.allocator.destroy(site);
            return self.startFailed(.start, err);
        };
        site.* = .{
            .id = 0,
            .owner = self,
            .extent = .{ .identity = .{ .path = site_path, .file = extent.identity.file }, .folder_len = extent.folder_len },
            .lasting = lasting,
            .port = bound.port,
            .listener = listener,
            .pending = 1,
        };
        listener_owned = false;
        // From here the site's own stop releases all of it.
        site.accept = io_value.concurrent(acceptLoop, .{site}) catch |err| {
            self.stopSite(site, null);
            return self.startFailed(.start, err);
        };
        if (!self.insert(site)) {
            self.stopSite(site, null);
            return error.FileOpenFailed;
        }
        return prepared(site.id, site.port, name);
    }

    /// Main loop. The site starts serving: its requests are answered from
    /// now on. The URL is the one `prepare` built.
    pub fn activate(self: *Sites, open: *const Prepared) ![]const u8 {
        const io_value = self.io();
        self.lock.lockUncancelable(io_value);
        defer self.lock.unlock(io_value);
        const site = self.find(open.site) orelse return error.FileOpenFailed;
        if (!site.active.swap(true, .acq_rel)) {
            site.last_request_ms.store(clockMs(io_value, .awake), .monotonic);
            self.record(.info, .@"web_site.serving", .{ .port = site.port });
        }
        return open.url();
    }

    /// Main loop. Ends one prepared open, performed or not. With the last one
    /// a site stops that no open ever activated, or that does not last.
    pub fn release(self: *Sites, open: *const Prepared) void {
        const io_value = self.io();
        self.lock.lockUncancelable(io_value);
        const site = self.find(open.site) orelse {
            self.lock.unlock(io_value);
            return;
        };
        site.pending -= 1;
        if (site.pending != 0 or (site.lasting and site.active.load(.acquire))) {
            self.lock.unlock(io_value);
            return;
        }
        self.take(site);
        self.lock.unlock(io_value);
        self.stopSite(site, .closed);
    }

    /// Whether the site an open reached still serves.
    pub fn serving(self: *Sites, open: *const Prepared) bool {
        const io_value = self.io();
        self.lock.lockUncancelable(io_value);
        defer self.lock.unlock(io_value);
        return self.find(open.site) != null;
    }

    /// Whether the page an open reached has asked, since it last loaded, for
    /// a file it may not read. A site of a whole folder keeps none from it.
    pub fn incomplete(self: *Sites, open: *const Prepared) bool {
        const io_value = self.io();
        self.lock.lockUncancelable(io_value);
        defer self.lock.unlock(io_value);
        const site = self.find(open.site) orelse return false;
        return site.incomplete.load(.acquire);
    }

    fn notify(self: *Sites) void {
        if (self.options.notifier) |notifier| notifier.wake_fn(notifier.context);
    }

    /// Main loop, as the Workspace at `root` goes: every site of it, the
    /// root's own included, stops before this returns.
    pub fn revokeWorkspace(self: *Sites, root: []const u8) void {
        var stopping: [max_live_sites + 1]?*Site = @splat(null);
        const io_value = self.io();
        self.lock.lockUncancelable(io_value);
        for (&self.live, &stopping) |*slot, *taken| if (slot.*) |site| if (within(root, site.extent.identity.path)) {
            taken.* = site;
            slot.* = null;
        };
        self.lock.unlock(io_value);
        for (stopping) |site| if (site) |value| self.stopSite(value, .workspace_revoked);
    }

    /// Main loop, as Application exits: nothing serves after this returns,
    /// and every task of this owner has ended.
    pub fn shutdown(self: *Sites) void {
        var stopping: [max_live_sites + 1]?*Site = @splat(null);
        const io_value = self.io();
        self.lock.lockUncancelable(io_value);
        self.closed = true;
        for (&self.live, &stopping) |*slot, *taken| {
            taken.* = slot.*;
            slot.* = null;
        }
        self.lock.unlock(io_value);
        for (stopping) |site| if (site) |value| self.stopSite(value, .shutdown);
    }

    const Bound = struct { listener: net.Server, port: u16 };

    /// A port of this identity no site ever had, bound. A port someone else
    /// holds is marked used and passed over. One the system refuses is
    /// passed over unmarked: Windows refuses the ranges it reserves (Hyper-V,
    /// WSL and Docker take them, in blocks, and they change between boots),
    /// so the next try starts at another random place, a bounded number of
    /// times. Any other failure ends this open and marks nothing.
    fn allocate(self: *Sites, candidate: *registry.Registry) !Bound {
        var next = self.randomPort(candidate.ports);
        var refused: usize = 0;
        while (candidate.nextFree(next)) |port| {
            if (self.bind(port)) |listener| {
                candidate.markUsed(port);
                return .{ .listener = listener, .port = port };
            } else |err| switch (err) {
                error.AddressInUse => {
                    candidate.markUsed(port);
                    next = if (port == candidate.ports.last) candidate.ports.first else port + 1;
                },
                error.AccessDenied => {
                    refused += 1;
                    if (refused == max_refused_ports) return self.startFailed(.ports, err);
                    next = self.randomPort(candidate.ports);
                },
                else => return self.startFailed(.bind, err),
            }
        }
        return self.startFailed(.ports, error.PortsExhausted);
    }

    /// A port for a site that does not last, bound. One that is held or
    /// refused is passed over, a bounded number of times.
    fn borrow(self: *Sites) !Bound {
        var refusal: anyerror = undefined;
        for (0..max_refused_ports) |_| {
            const port = self.randomPort(passing_ports);
            if (self.bind(port)) |listener| {
                return .{ .listener = listener, .port = port };
            } else |err| switch (err) {
                error.AddressInUse, error.AccessDenied => refusal = err,
                else => return self.startFailed(.bind, err),
            }
        }
        return self.startFailed(.ports, refusal);
    }

    fn randomPort(self: *Sites, ports: PortRange) u16 {
        var random: [2]u8 = undefined;
        self.io().random(&random);
        return ports.first + @as(u16, @intCast(std.mem.readInt(u16, &random, .little) % ports.count()));
    }

    /// What the entry `name` opens from: its folder, or the entry `alone`.
    /// Opened the way every file below a Workspace is: no link on the way,
    /// and the entry a regular file. No folder is the root itself.
    fn locate(self: *Sites, root: []const u8, folder: ?[]const u8, name: []const u8, alone: bool, buffer: []u8) !Extent {
        const io_value = self.io();
        var root_dir = try output_file.openRoot(io_value, root);
        defer root_dir.close(io_value);
        var folder_dir = if (folder) |below| try output_file.openScopedDirectory(io_value, root_dir, below) else root_dir;
        defer if (folder != null) folder_dir.close(io_value);
        const entry = try output_file.openScopedRegular(io_value, folder_dir, name);
        entry.close(io_value);
        const folder_len = try folder_dir.realPath(io_value, buffer);
        var writer = std.Io.Writer.fixed(buffer);
        writer.end = folder_len;
        if (alone) {
            if (!std.fs.path.isSep(buffer[folder_len - 1])) writer.writeByte(std.fs.path.sep) catch return error.InvalidOutputPath;
            writer.writeAll(name) catch return error.InvalidOutputPath;
        }
        if (!registry.validPath(writer.buffered())) return error.InvalidOutputPath;
        return .{ .identity = .{ .path = writer.buffered(), .file = alone }, .folder_len = folder_len };
    }

    /// Only the loopback address, and only this site: a port another socket
    /// holds answers AddressInUse, and none binds the site's while it listens.
    fn bind(self: *Sites, port: u16) !net.Server {
        if (builtin.is_test) if (self.test_bind) |hook| if (hook(port)) |err| return err;
        return loopback_listen.listen(port, 16);
    }

    /// Read and written on the sites' own threads.
    fn registryFile(self: *Sites) anyerror!config_file.File {
        var file = try self.options.registry;
        file.io = self.io();
        return file;
    }

    fn loadedRegistry(self: *Sites) !*registry.Registry {
        if (self.registry) |*value| return value;
        self.registry = registry.load(self.allocator, self.registryFile(), self.options.ports) catch |err|
            return self.startFailed(.registry, err);
        return &self.registry.?;
    }

    const Live = struct { id: u64, port: u16 };

    /// The live site that is `identity`, held for one more open.
    fn reuse(self: *Sites, identity: registry.Identity) ?Live {
        const io_value = self.io();
        self.lock.lockUncancelable(io_value);
        defer self.lock.unlock(io_value);
        for (self.live) |slot| if (slot) |site| if (site.extent.identity.eql(identity)) {
            site.pending += 1;
            return .{ .id = site.id, .port = site.port };
        };
        return null;
    }

    /// Keeps the listeners within `max_live_sites`: the site whose last
    /// request is oldest stops, unless every one is held by an open or a page.
    fn makeRoom(self: *Sites) !void {
        const io_value = self.io();
        while (true) {
            self.lock.lockUncancelable(io_value);
            var count: usize = 0;
            var oldest: ?*Site = null;
            for (self.live) |slot| if (slot) |site| {
                count += 1;
                if (site.pending != 0 or !site.active.load(.acquire)) continue;
                if (oldest == null or site.last_request_ms.load(.monotonic) < oldest.?.last_request_ms.load(.monotonic)) oldest = site;
            };
            if (count < max_live_sites) {
                self.lock.unlock(io_value);
                return;
            }
            const victim = oldest orelse {
                self.lock.unlock(io_value);
                return self.startFailed(.capacity, error.SitesBusy);
            };
            self.take(victim);
            self.lock.unlock(io_value);
            self.stopSite(victim, .evicted);
        }
    }

    fn insert(self: *Sites, site: *Site) bool {
        const io_value = self.io();
        self.lock.lockUncancelable(io_value);
        defer self.lock.unlock(io_value);
        if (self.closed) return false;
        site.id = self.next_id;
        self.next_id += 1;
        for (&self.live) |*slot| if (slot.* == null) {
            slot.* = site;
            return true;
        };
        return false;
    }

    /// Under `lock`.
    fn find(self: *Sites, id: u64) ?*Site {
        for (self.live) |slot| if (slot) |site| if (site.id == id) return site;
        return null;
    }

    /// Under `lock`.
    fn take(self: *Sites, site: *Site) void {
        for (&self.live) |*slot| if (slot.* == site) {
            slot.* = null;
            return;
        };
        unreachable;
    }

    /// The site is out of `live`. Ends its accept and every connection,
    /// waits for them, and closes the listener.
    fn stopSite(self: *Sites, site: *Site, reason: ?StopReason) void {
        const io_value = self.io();
        site.stopping.store(true, .release);
        if (site.accept) |*accept| accept.cancel(io_value);
        site.connections.cancel(io_value);
        loopback_listen.close(&site.listener, io_value);
        // A site never handed over served nothing.
        if (reason) |why| if (site.active.load(.acquire))
            self.record(.info, .@"web_site.stopped", .{ .port = site.port, .reason = why, .refused = site.refused.load(.monotonic) });
        self.allocator.free(site.extent.identity.path);
        self.allocator.destroy(site);
    }

    const Stage = enum { folder, registry, bind, ports, commit, capacity, start };

    /// Records why an open could not start its site, and answers what the
    /// open reports to the user: it did not open.
    fn startFailed(self: *Sites, stage: Stage, err: anyerror) error{ Cancelled, FileOpenFailed } {
        if (err == error.Cancelled or err == error.Canceled) return error.Cancelled;
        self.record(.@"error", .@"web_site.start_failed", .{
            .stage = stage,
            .@"error" = err,
            .origin = switch (stage) {
                .ports, .capacity, .start => log.Origin.internal,
                .folder, .registry, .bind, .commit => log.storageFailureOrigin(err),
            },
        });
        return error.FileOpenFailed;
    }

    fn record(self: *Sites, level: log.Level, comptime event: log.Event, values: anytype) void {
        if (self.options.log_sink) |sink| sink.record(level, event, values);
    }
};

const LiveView = struct {
    sites: *Sites,

    pub fn holds(self: LiveView, identity: registry.Identity) bool {
        const io_value = self.sites.io();
        self.sites.lock.lockUncancelable(io_value);
        defer self.sites.lock.unlock(io_value);
        for (self.sites.live) |slot| if (slot) |site| if (site.extent.identity.eql(identity)) return true;
        return false;
    }
};

fn prepared(site: u64, port: u16, name: []const u8) Prepared {
    var open: Prepared = .{ .site = site, .url_bytes = undefined, .url_len = 0 };
    // The name passed the same rules above.
    open.url_len = (rules.entryUrl(port, name, &open.url_bytes) orelse unreachable).len;
    return open;
}

/// Whether `path` is the directory `root` or inside it. Both are canonical;
/// on Windows, where the system ignores case, so does this.
fn within(root: []const u8, path: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, root, if (builtin.os.tag == .windows) "\\/" else "/");
    if (path.len < trimmed.len) return false;
    const head = path[0..trimmed.len];
    if (!if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(head, trimmed) else std.mem.eql(u8, head, trimmed)) return false;
    return path.len == trimmed.len or std.fs.path.isSep(path[trimmed.len]);
}

fn clockMs(io: std.Io, clock: std.Io.Clock) u64 {
    const nanoseconds = clock.now(io).nanoseconds;
    if (nanoseconds <= 0) return 0;
    return @intCast(@divFloor(nanoseconds, std.time.ns_per_ms));
}

/// Takes a connection only when the site has a place for it, and answers it
/// once all sites together have one. The others wait: a browser asks for
/// what a page needs over more connections than a site answers at once, and
/// does not ask again for what a closed one did not bring.
fn acceptLoop(site: *Site) void {
    const io = site.owner.io();
    while (site.enter(&site.places)) {
        const stream = site.listener.accept(io) catch |err| {
            site.places.post(io);
            if (err == error.Canceled) return;
            // One connection failed; the listener stays. A pause keeps a
            // failure that persists from spinning.
            io.sleep(.fromMilliseconds(100), .awake) catch return;
            continue;
        };
        if (!site.enter(&site.owner.places)) {
            site.places.post(io);
            stream.close(io);
            return;
        }
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(site.owner.options.head_timeout_ms), .clock = .awake });
        site.connections.concurrent(io, serveConnection, .{ site, stream, deadline }) catch {
            stream.close(io);
            site.leave();
        };
    }
}

const Buffers = struct {
    head: [rules.max_head_bytes]u8,
    out: [4096]u8,
    chunk: [chunk_bytes]u8,
    path: [rules.max_decoded_bytes]u8,
};

const Connection = struct {
    io: std.Io,
    site: *Site,
    reader: net.Stream.Reader,
    writer: net.Stream.Writer,

    /// Each piece of a response goes out within the write deadline, or the
    /// write is cancelled and the connection closes.
    fn send(self: *Connection, bytes: []const u8) !void {
        const deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{ .raw = .fromMilliseconds(self.site.owner.options.write_timeout_ms), .clock = .awake });
        const Outcome = union(enum) { written: bool, deadline: void };
        var storage: [2]Outcome = undefined;
        var selection = std.Io.Select(Outcome).init(self.io, &storage);
        try select_start.start(&selection, .{
            .{ .written, writeAll, .{ &self.writer.interface, bytes } },
            .{ .deadline, waitDeadline, .{ self.io, deadline } },
        });
        const outcome = selection.await() catch |err| {
            selection.cancelDiscard();
            return err;
        };
        selection.cancelDiscard();
        switch (outcome) {
            .written => |written| if (!written) return error.WriteFailed,
            .deadline => return error.Timeout,
        }
    }

    fn sendHead(self: *Connection, head: rules.ResponseHead, body: []const u8) !void {
        var buffer: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try rules.writeHead(&writer, head);
        try writer.writeAll(body);
        try self.send(writer.buffered());
    }

    fn refuse(self: *Connection, status: rules.Status) !void {
        try self.sendHead(rules.errorHead(status), rules.errorBody(status));
    }
};

fn writeAll(writer: *std.Io.Writer, bytes: []const u8) bool {
    writer.writeAll(bytes) catch return false;
    writer.flush() catch return false;
    return true;
}

fn receiveHead(reader: *std.http.Reader) ?[]const u8 {
    return reader.receiveHead() catch null;
}

fn waitDeadline(io: std.Io, deadline: std.Io.Clock.Timestamp) void {
    deadline.wait(io) catch {};
}

/// One request, one response, then the connection closes: it is closed only
/// here, by the task that serves it.
fn serveConnection(site: *Site, stream: net.Stream, deadline: std.Io.Clock.Timestamp) void {
    const io = site.owner.io();
    defer site.leave();
    defer stream.close(io);
    const buffers = site.owner.allocator.create(Buffers) catch return;
    defer site.owner.allocator.destroy(buffers);
    var connection: Connection = .{
        .io = io,
        .site = site,
        .reader = stream.reader(io, &buffers.head),
        .writer = stream.writer(io, &buffers.out),
    };
    var http_reader: std.http.Reader = .{
        .in = &connection.reader.interface,
        .interface = undefined,
        .state = .ready,
        .max_head_len = buffers.head.len,
    };
    const head = head: {
        const Outcome = union(enum) { received: ?[]const u8, deadline: void };
        var storage: [2]Outcome = undefined;
        var selection = std.Io.Select(Outcome).init(io, &storage);
        select_start.start(&selection, .{
            .{ .received, receiveHead, .{&http_reader} },
            .{ .deadline, waitDeadline, .{ io, deadline } },
        }) catch return;
        const outcome = selection.await() catch {
            selection.cancelDiscard();
            return;
        };
        selection.cancelDiscard();
        switch (outcome) {
            // A head too large or broken off gets no answer.
            .received => |received| break :head received orelse return,
            .deadline => return,
        }
    };
    site.last_request_ms.store(clockMs(io, .awake), .monotonic);
    switch (rules.judge(head, .{
        .port = site.port,
        .active = site.active.load(.acquire),
        .only = site.extent.only(),
    }, &buffers.path)) {
        .refuse => |status| {
            if (status.refusal()) _ = site.refused.fetchAdd(1, .monotonic);
            connection.refuse(status) catch {};
        },
        .beside => {
            if (!site.incomplete.swap(true, .acq_rel)) site.owner.notify();
            connection.refuse(.not_found) catch {};
        },
        .serve => |request| {
            if (request.loads_page) site.incomplete.store(false, .release);
            serveFile(&connection, request, &buffers.chunk) catch {};
        },
    }
}

fn serveFile(connection: *Connection, request: rules.Request, chunk: *[chunk_bytes]u8) !void {
    const io = connection.io;
    var root = output_file.openRoot(io, connection.site.extent.folder()) catch return connection.refuse(.not_found);
    defer root.close(io);
    const file = output_file.openScopedRegular(io, root, request.path) catch return connection.refuse(.not_found);
    defer file.close(io);
    const size = (file.stat(io) catch return connection.refuse(.not_found)).size;
    const name = request.path[if (std.mem.lastIndexOfScalar(u8, request.path, '/')) |index| index + 1 else 0..];
    var head: rules.ResponseHead = .{
        .status = .ok,
        .content_type = rules.mimeType(name).?,
        .content_length = size,
        .html = rules.isHtml(name),
        .stored = connection.site.lasting,
        .accept_ranges = true,
    };
    var offset: u64 = 0;
    if (request.range) |spec| switch (rules.resolveRange(spec, size)) {
        .full => {},
        .partial => |range| {
            offset = range.first;
            head.status = .partial_content;
            head.content_length = range.last - range.first + 1;
            head.content_range = .{ .first = range.first, .last = range.last, .size = size };
        },
        .unsatisfiable => return connection.sendHead(.{
            .status = .range_not_satisfiable,
            .content_type = "text/plain; charset=utf-8",
            .content_length = 0,
            .unsatisfied_size = size,
        }, ""),
    };
    try connection.sendHead(head, "");
    if (request.method == .head) return;
    var remaining = head.content_length;
    while (remaining > 0) {
        const amount: usize = @intCast(@min(remaining, chunk_bytes));
        const count = try file.readPositionalAll(io, chunk[0..amount], offset);
        // The file shrank since its size was sent: the response ends short.
        if (count != amount) return error.FileChanged;
        try connection.send(chunk[0..count]);
        offset += count;
        remaining -= count;
    }
}

const testing = std.testing;
const fs_engine = @import("metawork_fs_engine");

test "web site: each identity hands out its own ports, below the dynamic ones" {
    const kinds = [_]app_identity.ArtifactKind{ .release, .development, .automation };
    for (kinds, 0..) |kind, index| {
        const ports = portsFor(kind);
        try testing.expect(ports.first <= ports.last and ports.last < 49152);
        for (kinds[index + 1 ..]) |other| {
            const others = portsFor(other);
            try testing.expect(ports.last < others.first or others.last < ports.first);
        }
    }
    try testing.expectEqual(@as(u16, 10000), portsFor(.release).count());
    try testing.expectEqual(@as(u16, 10000), portsFor(.development).count());
}

/// What the owner logged, from any thread.
const Events = struct {
    mutex: std.Io.Mutex = .init,
    entries: [24]Entry = undefined,
    count: usize = 0,

    const Entry = struct { event: log.Event, json: [256]u8, len: usize };

    fn sink(self: *Events) log.Sink {
        return log.testing.sink(self, emit);
    }

    fn emit(context: *anyopaque, _: log.Level, event: log.Event, fields: *const log.Fields) void {
        const self: *Events = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        if (self.count == self.entries.len) return;
        const json = fields.json();
        const entry = &self.entries[self.count];
        entry.* = .{ .event = event, .json = undefined, .len = @min(json.len, entry.json.len) };
        @memcpy(entry.json[0..entry.len], json[0..entry.len]);
        self.count += 1;
    }

    /// The fields of every record of `event`, joined.
    fn of(self: *Events, event: log.Event, out: []u8) []const u8 {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        var writer = std.Io.Writer.fixed(out);
        for (self.entries[0..self.count]) |*entry| if (entry.event == event) writer.writeAll(entry.json[0..entry.len]) catch {};
        return writer.buffered();
    }

    fn countOf(self: *Events, event: log.Event) usize {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        var count: usize = 0;
        for (self.entries[0..self.count]) |entry| count += @intFromBool(entry.event == event);
        return count;
    }
};

const FixtureOptions = struct {
    ports: PortRange = portsFor(.automation),
    head_timeout_ms: u32 = 5_000,
    write_timeout_ms: u32 = 5_000,
};

const Fixture = struct {
    tmp: testing.TmpDir,
    engine: fs_engine.Engine,
    directory: [:0]u8,
    workspace: [:0]u8,
    events: Events = .{},
    options: FixtureOptions,
    sites: Sites,
    cancelled: std.atomic.Value(bool) = .init(false),
    wakes: std.atomic.Value(usize) = .init(0),

    fn wake(context: *anyopaque) void {
        const self: *Fixture = @ptrCast(@alignCast(context));
        _ = self.wakes.fetchAdd(1, .monotonic);
    }

    fn create(options: FixtureOptions) !*Fixture {
        const self = try testing.allocator.create(Fixture);
        self.* = .{ .tmp = testing.tmpDir(.{}), .engine = undefined, .directory = undefined, .workspace = undefined, .options = options, .sites = undefined };
        self.engine.init(testing.io);
        try self.tmp.dir.createDirPath(testing.io, "data");
        try self.tmp.dir.createDirPath(testing.io, "workspace/site");
        self.directory = try self.tmp.dir.realPathFileAlloc(testing.io, "data", testing.allocator);
        self.workspace = try self.tmp.dir.realPathFileAlloc(testing.io, "workspace", testing.allocator);
        self.start();
        return self;
    }

    fn start(self: *Fixture) void {
        var file = config_file.testing.file(.web_sites, self.directory);
        file.files = self.engine.files(0);
        self.sites.init(testing.allocator, .{
            .registry = file,
            .ports = self.options.ports,
            .log_sink = self.events.sink(),
            .head_timeout_ms = self.options.head_timeout_ms,
            .write_timeout_ms = self.options.write_timeout_ms,
            .notifier = .{ .context = self, .wake_fn = wake },
        });
    }

    /// As Application exits and starts again: the same data, a new owner.
    fn restart(self: *Fixture) void {
        self.sites.deinit();
        self.start();
    }

    fn destroy(self: *Fixture) void {
        self.sites.deinit();
        testing.allocator.free(self.directory);
        testing.allocator.free(self.workspace);
        self.engine.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn write(self: *Fixture, comptime path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "workspace/" ++ path, .data = data });
    }

    /// A folder `s<index>` with an index page.
    fn folder(self: *Fixture, index: usize) !void {
        var name: [48]u8 = undefined;
        try self.tmp.dir.createDirPath(testing.io, try std.fmt.bufPrint(&name, "workspace/s{d}", .{index}));
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "workspace/s{d}/index.html", .{index}), .data = "x" });
    }

    fn open(self: *Fixture, relative: []const u8) !Prepared {
        return self.sites.prepare(self.workspace, .chosen, relative, &self.cancelled);
    }

    /// Opens the folder `s<index>` and hands it over, as a performed open does.
    fn serve(self: *Fixture, index: usize) !u16 {
        var relative: [32]u8 = undefined;
        const opened = try self.open(try std.fmt.bufPrint(&relative, "s{d}/index.html", .{index}));
        defer self.sites.release(&opened);
        _ = try self.sites.activate(&opened);
        return portOf(&opened);
    }

    fn connections(self: *Fixture) usize {
        return max_connections - free(&self.sites.places);
    }

    /// Waits, against a deadline, for the owner to answer `count` connections.
    fn awaitConnections(self: *Fixture, count: u32) !void {
        const started = std.Io.Timestamp.now(testing.io, .awake);
        while (self.connections() != count) {
            if (started.untilNow(testing.io, .awake).toMilliseconds() > 10_000) return error.ConnectionsNeverSettled;
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        }
    }
};

fn free(places: *std.Io.Semaphore) usize {
    places.mutex.lockUncancelable(testing.io);
    defer places.mutex.unlock(testing.io);
    return places.permits;
}

fn portOf(open: *const Prepared) u16 {
    const rest = open.url()["http://127.0.0.1:".len..];
    return std.fmt.parseInt(u16, rest[0..std.mem.indexOfScalar(u8, rest, '/').?], 10) catch unreachable;
}

const Response = struct {
    bytes: []u8,

    fn deinit(self: Response) void {
        testing.allocator.free(self.bytes);
    }

    fn status(self: Response) u16 {
        if (self.bytes.len < 12) return 0;
        return std.fmt.parseInt(u16, self.bytes["HTTP/1.1 ".len..][0..3], 10) catch 0;
    }

    fn header(self: Response, comptime name: []const u8) ?[]const u8 {
        const head = self.bytes[0 .. std.mem.indexOf(u8, self.bytes, "\r\n\r\n") orelse return null];
        const start = (std.mem.indexOf(u8, head, "\r\n" ++ name ++ ": ") orelse return null) + name.len + 4;
        const end = std.mem.indexOfPos(u8, head, start, "\r\n") orelse head.len;
        return head[start..end];
    }

    fn body(self: Response) []const u8 {
        return self.bytes[(std.mem.indexOf(u8, self.bytes, "\r\n\r\n") orelse return "") + 4 ..];
    }
};

fn connect(port: u16) !net.Stream {
    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    return address.connect(testing.io, .{ .mode = .stream, .protocol = .tcp });
}

/// Nothing listens on `port`. Zig 0.16 reports a refused connect on
/// Windows as `Unexpected` (STATUS_CONNECTION_REFUSED).
fn expectNotListening(port: u16) !void {
    if (builtin.os.tag == .macos) return expectNotListeningMacos(port);
    const stream = connect(port) catch |err| switch (err) {
        error.ConnectionRefused => return,
        error.Unexpected => if (builtin.os.tag == .windows) return else return err,
        else => return err,
    };
    stream.close(testing.io);
    return error.StillListening;
}

/// As `expectNotListening`, reading the errno that std reports as `Unexpected`.
/// The system may give the asking socket the very port it asks for, which nobody
/// else can have then: macOS refuses to connect a socket to itself with EINVAL.
fn expectNotListeningMacos(port: u16) !void {
    const c = std.c;
    const socket = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (socket < 0) return error.SocketFailed;
    defer _ = c.close(socket);
    const loopback = std.mem.nativeToBig(u32, 0x7f000001);
    var own: c.sockaddr.in = .{ .port = 0, .addr = loopback };
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    if (c.bind(socket, @ptrCast(&own), len) != 0) return error.BindFailed;
    if (c.getsockname(socket, @ptrCast(&own), &len) != 0) return error.BindFailed;
    const asked: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = loopback };
    const failure = c.errno(c.connect(socket, @ptrCast(&asked), @sizeOf(c.sockaddr.in)));
    switch (failure) {
        .SUCCESS => return error.StillListening,
        .CONNREFUSED => return,
        .INVAL => if (own.port == asked.port) return,
        else => {},
    }
    std.debug.print("connect to {d} from {d}: {t}\n", .{ port, std.mem.bigToNative(u16, own.port), failure });
    return error.ConnectFailed;
}

fn send(stream: net.Stream, bytes: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var writer = stream.writer(testing.io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

/// Everything the server sends until it closes.
fn receiveAll(stream: net.Stream) ![]u8 {
    var buffer: [4096]u8 = undefined;
    var reader = stream.reader(testing.io, &buffer);
    return reader.interface.allocRemaining(testing.allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.ReadFailed => if (reader.err) |cause| cause else err,
        else => err,
    };
}

/// How many bytes arrive until the server closes or resets.
fn drain(stream: net.Stream) !usize {
    var buffer: [64 * 1024]u8 = undefined;
    var reader = stream.reader(testing.io, &buffer);
    return reader.interface.discardRemaining() catch |err| switch (err) {
        error.ReadFailed => if (reader.err) |cause| switch (cause) {
            error.ConnectionResetByPeer => 0,
            else => cause,
        } else err,
    };
}

fn exchange(port: u16, request: []const u8) !Response {
    const stream = try connect(port);
    defer stream.close(testing.io);
    try send(stream, request);
    return .{ .bytes = try receiveAll(stream) };
}

fn get(port: u16, comptime target: []const u8, comptime extra: []const u8) !Response {
    var buffer: [1024]u8 = undefined;
    return exchange(port, try std.fmt.bufPrint(&buffer, "GET " ++ target ++ " HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n" ++ extra ++ "\r\n", .{port}));
}

test "web site: a folder is served on 127.0.0.1 under the request rules, and nothing before it is handed to the browser" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/index.html", "<p>inspection</p>");
    try fixture.write("site/app.js", "export const a = 1;");
    try fixture.write("site/.secret.json", "{}");
    try fixture.write("site/report.docx", "docx");
    try fixture.write("site/clip.mp4", "0123456789");
    try fixture.write("site/.hidden.html", "<p>hidden</p>");
    try fixture.tmp.dir.createDirPath(testing.io, "workspace/site/sub");
    try fixture.write("site/sub/page.html", "<p>sub</p>");
    try fixture.write("outside.html", "<p>outside</p>");

    // An entry a request could not reach is not opened.
    try testing.expectError(error.FileOpenFailed, fixture.open("site/.hidden.html"));

    const open = try fixture.open("site/index.html");
    const port = portOf(&open);
    try testing.expect(fixture.options.ports.contains(port));
    var expected: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "http://127.0.0.1:{d}/index.html", .{port}), open.url());
    {
        const response = try get(port, "/index.html", "");
        defer response.deinit();
        try testing.expectEqual(@as(u16, 503), response.status());
    }
    try testing.expectEqualStrings(open.url(), try fixture.sites.activate(&open));
    defer fixture.sites.release(&open);

    // A standard client gets the page and its protections.
    {
        var client: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
        defer client.deinit();
        var request = try client.request(.GET, try std.Uri.parse(open.url()), .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "Sec-Fetch-Site", .value = "none" }},
        });
        defer request.deinit();
        try request.sendBodiless();
        var response = try request.receiveHead(&.{});
        try testing.expectEqual(std.http.Status.ok, response.head.status);
        try testing.expectEqualStrings("text/html", response.head.content_type.?);
        var seen: usize = 0;
        var headers = response.head.iterateHeaders();
        while (headers.next()) |item| {
            try testing.expect(!std.ascii.startsWithIgnoreCase(item.name, "access-control-"));
            for ([_][2][]const u8{
                .{ "content-security-policy", "frame-ancestors 'self'" },
                .{ "x-content-type-options", "nosniff" },
                .{ "cross-origin-resource-policy", "same-origin" },
                .{ "cache-control", "no-cache" },
            }) |wanted| if (std.ascii.eqlIgnoreCase(item.name, wanted[0])) {
                try testing.expectEqualStrings(wanted[1], item.value);
                seen += 1;
            };
        }
        try testing.expectEqual(@as(usize, 4), seen);
        var transfer: [64]u8 = undefined;
        const page = try response.reader(&transfer).allocRemaining(testing.allocator, .limited(1024));
        defer testing.allocator.free(page);
        try testing.expectEqualStrings("<p>inspection</p>", page);
    }

    const Case = struct { target: []const u8, status: u16, body: ?[]const u8 = null };
    inline for ([_]Case{
        .{ .target = "/", .status = 200, .body = "<p>inspection</p>" },
        .{ .target = "/app.js", .status = 200, .body = "export const a = 1;" },
        .{ .target = "/sub/page.html", .status = 200, .body = "<p>sub</p>" },
        .{ .target = "/sub/", .status = 404 },
        .{ .target = "/.secret.json", .status = 404 },
        .{ .target = "/report.docx", .status = 404 },
        .{ .target = "/../outside.html", .status = 404 },
        .{ .target = "/%2E%2E/outside.html", .status = 404 },
        .{ .target = "/missing.html", .status = 404 },
    }) |case| {
        const response = try get(port, case.target, "");
        defer response.deinit();
        try testing.expectEqual(case.status, response.status());
        if (case.body) |text| try testing.expectEqualStrings(text, response.body());
        try testing.expectEqualStrings(if (case.status == 200) "no-cache" else "no-store", response.header("Cache-Control").?);
    }
    {
        const response = try get(port, "/app.js", "");
        defer response.deinit();
        try testing.expectEqualStrings("text/javascript", response.header("Content-Type").?);
        try testing.expect(response.header("Content-Security-Policy") == null);
    }

    // What the rules refuse; the site counts them for its stop record.
    {
        var buffer: [256]u8 = undefined;
        const response = try exchange(port, try std.fmt.bufPrint(&buffer, "GET / HTTP/1.1\r\nHost: localhost:{d}\r\n\r\n", .{port}));
        defer response.deinit();
        try testing.expectEqual(@as(u16, 400), response.status());
    }
    {
        const response = try get(port, "/index.html", "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: script\r\n");
        defer response.deinit();
        try testing.expectEqual(@as(u16, 403), response.status());
    }
    {
        var buffer: [256]u8 = undefined;
        const response = try exchange(port, try std.fmt.bufPrint(&buffer, "DELETE /index.html HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port}));
        defer response.deinit();
        try testing.expectEqual(@as(u16, 405), response.status());
        try testing.expectEqualStrings("GET, HEAD", response.header("Allow").?);
    }
    // Another site's top-level navigation is served.
    {
        const response = try get(port, "/index.html", "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\n");
        defer response.deinit();
        try testing.expectEqual(@as(u16, 200), response.status());
    }

    // Media seeks by one range; HEAD reads no body.
    {
        const response = try get(port, "/clip.mp4", "Range: bytes=2-4\r\n");
        defer response.deinit();
        try testing.expectEqual(@as(u16, 206), response.status());
        try testing.expectEqualStrings("234", response.body());
        try testing.expectEqualStrings("bytes 2-4/10", response.header("Content-Range").?);
        try testing.expectEqualStrings("bytes", response.header("Accept-Ranges").?);
    }
    {
        const response = try get(port, "/clip.mp4", "Range: bytes=20-\r\n");
        defer response.deinit();
        try testing.expectEqual(@as(u16, 416), response.status());
        try testing.expectEqualStrings("bytes */10", response.header("Content-Range").?);
        try testing.expectEqualStrings("", response.body());
    }
    {
        var buffer: [256]u8 = undefined;
        const response = try exchange(port, try std.fmt.bufPrint(&buffer, "HEAD /clip.mp4 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port}));
        defer response.deinit();
        try testing.expectEqual(@as(u16, 200), response.status());
        try testing.expectEqualStrings("10", response.header("Content-Length").?);
        try testing.expectEqualStrings("", response.body());
    }

    if (builtin.os.tag != .windows) {
        // A link out of the folder, and a FIFO nothing writes to, are not
        // served, and the FIFO does not hold the connection.
        try fixture.tmp.dir.symLink(testing.io, "../outside.html", "workspace/site/link.html", .{});
        const pipe = try std.fs.path.joinZ(testing.allocator, &.{ fixture.workspace, "site", "pipe.json" });
        defer testing.allocator.free(pipe);
        const create = struct {
            extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
        };
        try testing.expectEqual(@as(c_int, 0), create.mkfifo(pipe, 0o600));
        inline for (.{ "/link.html", "/pipe.json" }) |target| {
            const response = try get(port, target, "");
            defer response.deinit();
            try testing.expectEqual(@as(u16, 404), response.status());
        }
    }

    fixture.sites.shutdown();
    var fields: [512]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), fixture.events.countOf(.@"web_site.serving"));
    const stopped = fixture.events.of(.@"web_site.stopped", &fields);
    try testing.expect(std.mem.indexOf(u8, stopped, "\"reason\":\"shutdown\"") != null);
    try testing.expect(std.mem.indexOf(u8, stopped, "\"refused\":3") != null);
    // Nothing listens once it has stopped.
    try expectNotListening(port);
}

test "web site: a file in the root of a chosen directory is served alone, each from an origin of its own" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    inline for (.{ "A.html", "B.html", "style.css", "data.json", "site/index.html", "site/data.json" }) |name| try fixture.write(name, name);
    const a = try fixture.open("A.html");
    defer fixture.sites.release(&a);
    const b = try fixture.open("B.html");
    defer fixture.sites.release(&b);
    const folder = try fixture.open("site/index.html");
    defer fixture.sites.release(&folder);
    // The whole root, for the same directory made by MetaWork.
    const root = try fixture.sites.prepare(fixture.workspace, .own, "A.html", &fixture.cancelled);
    defer fixture.sites.release(&root);
    const opens = [_]*const Prepared{ &a, &b, &folder, &root };
    for (opens, 0..) |open, index| {
        _ = try fixture.sites.activate(open);
        for (opens[index + 1 ..]) |other| try testing.expect(open.site != other.site and portOf(open) != portOf(other));
    }

    const Case = struct { open: *const Prepared, target: []const u8, served: bool };
    inline for ([_]struct { []const u8, [4]bool }{
        // A, B, the folder, the whole root
        .{ "/A.html", .{ true, false, false, true } },
        .{ "/B.html", .{ false, true, false, true } },
        .{ "/%41.html", .{ true, false, false, true } },
        .{ "/style.css", .{ false, false, false, true } },
        .{ "/data.json", .{ false, false, true, true } },
        .{ "/index.html", .{ false, false, true, false } },
        .{ "/", .{ false, false, true, false } },
        .{ "/site/index.html", .{ false, false, false, true } },
        .{ "/site/data.json", .{ false, false, false, true } },
        .{ "/../B.html", .{ false, false, false, false } },
    }) |row| for (opens, row[1]) |open, served| {
        const case: Case = .{ .open = open, .target = row[0], .served = served };
        const response = try get(portOf(case.open), row[0], "");
        defer response.deinit();
        const status: u16 = if (case.served) 200 else 404;
        testing.expectEqual(status, response.status()) catch |err| {
            std.debug.print("{s} from port {d}\n", .{ case.target, portOf(case.open) });
            return err;
        };
    };

    // The same file opened again is the same site, and after a restart too.
    const again = try fixture.open("A.html");
    try testing.expectEqual(a.site, again.site);
    fixture.sites.release(&again);
    const ports = [_]u16{ portOf(&a), portOf(&b), portOf(&folder) };
    fixture.restart();
    inline for (.{ "A.html", "B.html", "site/index.html" }, 0..) |name, index| {
        const reopened = try fixture.open(name);
        try testing.expectEqual(ports[index], portOf(&reopened));
        fixture.sites.release(&reopened);
    }
}

test "web site: a file's page is incomplete once it asked for a file beside it, there or not" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    inline for (.{ "A.html", "style.css", "favicon.ico", "report.docx", "site/index.html" }) |name| try fixture.write(name, name);
    const page = "Sec-Fetch-Site: none\r\nSec-Fetch-Mode: navigate\r\nSec-Fetch-Dest: document\r\n";
    const uses = "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: style\r\n";
    const reads = "Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: cors\r\nSec-Fetch-Dest: empty\r\n";
    const Ask = struct {
        fn ask(open: *const Prepared, comptime target: []const u8, comptime headers: []const u8) ![]u8 {
            return (try get(portOf(open), target, headers)).bytes;
        }
    };
    const a = try fixture.open("A.html");
    defer fixture.sites.release(&a);
    _ = try fixture.sites.activate(&a);
    testing.allocator.free(try Ask.ask(&a, "/A.html", page));
    // The browser's own request, and types no page is served.
    inline for (.{ "/favicon.ico", "/report.docx" }) |target| testing.allocator.free(try Ask.ask(&a, target, uses));
    try testing.expect(!fixture.sites.incomplete(&a));
    try testing.expectEqual(0, fixture.wakes.load(.monotonic));

    // One that is there and one that is not: the same answer, byte for byte,
    // and the same said of the page.
    var answers: [2][]u8 = undefined;
    inline for (.{ "/style.css", "/missing.css" }, &answers, 1..) |target, *answer, wakes| {
        testing.allocator.free(try Ask.ask(&a, "/A.html", page));
        try testing.expect(!fixture.sites.incomplete(&a));
        answer.* = try Ask.ask(&a, target, uses);
        try testing.expect(fixture.sites.incomplete(&a));
        // More of the same is no news.
        testing.allocator.free(try Ask.ask(&a, target, uses));
        try testing.expectEqual(wakes, fixture.wakes.load(.monotonic));
    }
    defer for (answers) |answer| testing.allocator.free(answer);
    try testing.expectEqualStrings(answers[0], answers[1]);

    // A page that reads itself does not start over.
    testing.allocator.free(try Ask.ask(&a, "/A.html", reads));
    try testing.expect(fixture.sites.incomplete(&a));
    // A link to a file beside it leads to a page that is not shown here.
    testing.allocator.free(try Ask.ask(&a, "/A.html", page));
    testing.allocator.free(try Ask.ask(&a, "/site/index.html", page));
    try testing.expect(fixture.sites.incomplete(&a));

    // A site of a whole folder keeps nothing from its page, whatever is missing.
    const folder = try fixture.open("site/index.html");
    defer fixture.sites.release(&folder);
    const own = try fixture.sites.prepare(fixture.workspace, .own, "A.html", &fixture.cancelled);
    defer fixture.sites.release(&own);
    for ([_]*const Prepared{ &folder, &own }) |open| {
        _ = try fixture.sites.activate(open);
        testing.allocator.free(try Ask.ask(open, "/missing.css", uses));
        try testing.expect(!fixture.sites.incomplete(open));
    }
    // No log says any of it.
    var fields: [2048]u8 = undefined;
    inline for (.{ .@"web_site.serving", .@"web_site.stopped", .@"web_site.start_failed" }) |event| {
        const text = fixture.events.of(event, &fields);
        inline for (.{ "css", "incomplete" }) |word| try testing.expect(std.mem.indexOf(u8, text, word) == null);
    }
    fixture.sites.shutdown();
    try testing.expect(!fixture.sites.incomplete(&a));
}

test "web site: a PDF is served alone from a passing port, and only while something holds it" {
    // Nothing remembers it, so a registry that cannot be used is no matter.
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    fixture.sites.options.registry = error.AccessDenied;
    inline for (.{ "a.pdf", "b.pdf", "page.html", "site/a.pdf", "site/index.html" }) |name| try fixture.write(name, name);
    const first = try fixture.sites.prepareAlone(fixture.workspace, "a.pdf", &fixture.cancelled);
    const nested = try fixture.sites.prepareAlone(fixture.workspace, "site/a.pdf", &fixture.cancelled);
    try testing.expect(first.site != nested.site and portOf(&first) != portOf(&nested));
    for ([_]*const Prepared{ &first, &nested }) |open| {
        for ([_]app_identity.ArtifactKind{ .release, .development, .automation }) |kind| try testing.expect(!portsFor(kind).contains(portOf(open)));
        {
            const early = try get(portOf(open), "/a.pdf", "");
            defer early.deinit();
            try testing.expectEqual(503, early.status());
        }
        _ = try fixture.sites.activate(open);
        // It has nothing but the file, whatever lies beside it.
        inline for (.{ .{ "/a.pdf", 200 }, .{ "/b.pdf", 404 }, .{ "/index.html", 404 }, .{ "/", 404 }, .{ "/site/a.pdf", 404 } }) |row| {
            const response = try get(portOf(open), row[0], "");
            defer response.deinit();
            try testing.expectEqual(row[1], response.status());
        }
    }
    {
        const whole = try get(portOf(&nested), "/a.pdf", "");
        defer whole.deinit();
        try testing.expectEqualStrings("site/a.pdf", whole.body());
        try testing.expectEqualStrings("application/pdf", whole.header("Content-Type").?);
        try testing.expectEqualStrings("no-store", whole.header("Cache-Control").?);
        const part = try get(portOf(&nested), "/a.pdf", "Range: bytes=5-9\r\n");
        defer part.deinit();
        try testing.expectEqual(206, part.status());
        try testing.expectEqualStrings("a.pdf", part.body());
        // What another site's page asks for stays refused.
        const other = try get(portOf(&nested), "/a.pdf", "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: no-cors\r\nSec-Fetch-Dest: embed\r\n");
        defer other.deinit();
        try testing.expectEqual(403, other.status());
    }

    // Opened again it is read again at the same address, and stops with the
    // last of its holders, whichever that is.
    const again = try fixture.sites.prepareAlone(fixture.workspace, "a.pdf", &fixture.cancelled);
    try testing.expectEqual(first.site, again.site);
    fixture.sites.release(&first);
    try fixture.write("a.pdf", "changed");
    {
        const response = try get(portOf(&again), "/a.pdf", "");
        defer response.deinit();
        try testing.expectEqualStrings("changed", response.body());
    }
    fixture.sites.release(&again);
    try testing.expect(!fixture.sites.serving(&again));
    try expectNotListening(portOf(&again));
    try testing.expect(fixture.sites.serving(&nested));
    var fields: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, fixture.events.of(.@"web_site.stopped", &fields), "\"reason\":\"closed\"") != null);

    // One nobody ever showed stops without a word.
    const unused = try fixture.sites.prepareAlone(fixture.workspace, "b.pdf", &fixture.cancelled);
    fixture.sites.release(&unused);
    try expectNotListening(portOf(&unused));
    try testing.expectEqual(1, fixture.events.countOf(.@"web_site.stopped"));

    // A Workspace that may no longer be read takes it along.
    fixture.sites.revokeWorkspace(fixture.workspace);
    try expectNotListening(portOf(&nested));
    fixture.sites.release(&nested);
    // No port was remembered for any of it.
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, "data/" ++ comptime config_file.Config.web_sites.fileName(), .{}));
}

test "web site: a passing port that is held or refused is passed over, a bounded number of times" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("a.pdf", "a");
    const Bind = struct {
        var tries: usize = 0;
        var free_after: usize = 0;
        fn answer(port: u16) ?anyerror {
            std.debug.assert(passing_ports.contains(port));
            defer tries += 1;
            if (tries >= free_after) return null;
            return if (tries % 2 == 0) error.AddressInUse else error.AccessDenied;
        }
        fn broken(_: u16) ?anyerror {
            tries += 1;
            return error.SystemResources;
        }
    };
    Bind.tries = 0;
    Bind.free_after = 3;
    fixture.sites.test_bind = Bind.answer;
    const open = try fixture.sites.prepareAlone(fixture.workspace, "a.pdf", &fixture.cancelled);
    // The system can hold one of its own as well.
    try testing.expect(Bind.tries >= 4);
    fixture.sites.release(&open);

    Bind.tries = 0;
    Bind.free_after = std.math.maxInt(usize);
    try testing.expectError(error.FileOpenFailed, fixture.sites.prepareAlone(fixture.workspace, "a.pdf", &fixture.cancelled));
    try testing.expectEqual(max_refused_ports, Bind.tries);
    Bind.tries = 0;
    fixture.sites.test_bind = Bind.broken;
    try testing.expectError(error.FileOpenFailed, fixture.sites.prepareAlone(fixture.workspace, "a.pdf", &fixture.cancelled));
    try testing.expectEqual(1, Bind.tries);
    for (fixture.sites.live) |slot| try testing.expect(slot == null);
    var fields: [1024]u8 = undefined;
    const failed = fixture.events.of(.@"web_site.start_failed", &fields);
    try testing.expect(std.mem.indexOf(u8, failed, "\"stage\":\"ports\"") != null and std.mem.indexOf(u8, failed, "\"stage\":\"bind\"") != null);
}

test "web site: a folder replaced by a file of its name is another site" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.tmp.dir.createDirPath(testing.io, "workspace/page.html");
    try fixture.write("page.html/index.html", "folder");
    const folder = try fixture.open("page.html/index.html");
    fixture.sites.release(&folder);
    try fixture.tmp.dir.deleteTree(testing.io, "workspace/page.html");
    try fixture.write("page.html", "file");
    const file = try fixture.open("page.html");
    defer fixture.sites.release(&file);
    try testing.expect(portOf(&folder) != portOf(&file));
}

test "web site: a page's address tells its file, and only on its own site" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/季报 A.html", "x");
    const open = try fixture.open("site/季报 A.html");
    defer fixture.sites.release(&open);
    var storage: [max_file_name_bytes]u8 = undefined;
    var address: [256]u8 = undefined;
    const port = portOf(&open);
    try testing.expectEqualStrings("季报 A.html", open.fileAt(open.url(), &storage).?);
    for ([_][2][]const u8{
        .{ "sub/b.html?q=1#top", "sub/b.html" },
        .{ "", "index.html" },
    }) |case| try testing.expectEqualStrings(case[1], open.fileAt(try std.fmt.bufPrint(&address, "http://127.0.0.1:{d}/{s}", .{ port, case[0] }), &storage).?);
    const route = try std.fmt.bufPrint(&address, "http://127.0.0.1:{d}/settings/profile", .{port});
    try testing.expect(open.owns(route) and open.fileAt(route, &storage) == null);
    for ([_][]const u8{ "https://example.com/a.html", "http://127.0.0.1.example.com/a.html", "http://127.0.0.1:1/a.html", "" }) |other|
        try testing.expect(!open.owns(other) and open.fileAt(other, &storage) == null);
    try testing.expect(!open.owns(try std.fmt.bufPrint(&address, "http://127.0.0.1:{d}0/a.html", .{port})));
}

test "web site: a folder is served without opening the folders above its Workspace" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/index.html", "<p>chosen</p>");
    try fixture.tmp.dir.setPermissions(testing.io, .fromMode(0o111));
    defer fixture.tmp.dir.setPermissions(testing.io, .fromMode(0o700)) catch {};
    const open = try fixture.open("site/index.html");
    defer fixture.sites.release(&open);
    _ = try fixture.sites.activate(&open);
    const response = try get(portOf(&open), "/index.html", "");
    defer response.deinit();
    try testing.expectEqual(@as(u16, 200), response.status());
}

test "web site: one folder is one site and one port however often and however concurrently it opens" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/a.html", "a");
    try fixture.write("site/b.html", "b");
    try fixture.tmp.dir.createDirPath(testing.io, "workspace/other");
    try fixture.write("other/index.html", "other");

    const Opener = struct {
        fixture: *Fixture,
        result: anyerror!Prepared = error.NotStarted,
        fn run(self: *@This()) void {
            self.result = self.fixture.open("site/a.html");
        }
    };
    var openers: [2]Opener = .{ .{ .fixture = fixture }, .{ .fixture = fixture } };
    var threads: [2]std.Thread = undefined;
    for (&threads, &openers) |*thread, *opener| thread.* = try std.Thread.spawn(.{}, Opener.run, .{opener});
    for (threads) |thread| thread.join();
    const first = try openers[0].result;
    const second = try openers[1].result;
    try testing.expectEqual(first.site, second.site);
    try testing.expectEqual(portOf(&first), portOf(&second));
    // Another page of the folder is the same site.
    const page = try fixture.open("site/b.html");
    try testing.expectEqual(first.site, page.site);
    try testing.expect(std.mem.endsWith(u8, page.url(), "/b.html"));
    // Another folder is another origin.
    const other = try fixture.open("other/index.html");
    try testing.expect(portOf(&other) != portOf(&first));

    // A site no open handed to the browser stops once the last one lets go.
    fixture.sites.release(&first);
    fixture.sites.release(&second);
    {
        const response = try get(portOf(&page), "/a.html", "");
        defer response.deinit();
        try testing.expectEqual(@as(u16, 503), response.status());
    }
    fixture.sites.release(&page);
    try expectNotListening(portOf(&page));
    // One that was handed over stays after its open ends.
    _ = try fixture.sites.activate(&other);
    fixture.sites.release(&other);
    {
        const response = try get(portOf(&other), "/", "");
        defer response.deinit();
        try testing.expectEqual(@as(u16, 200), response.status());
    }
    // Activating an open whose site has stopped since fails the open.
    const again = try fixture.open("site/a.html");
    fixture.sites.revokeWorkspace(fixture.workspace);
    try testing.expectError(error.FileOpenFailed, fixture.sites.activate(&again));
    fixture.sites.release(&again);
}

const BindFaults = struct {
    var mutex: std.Io.Mutex = .init;
    var in_use: usize = 0;
    var refuse: bool = false;
    var taken: [8]u16 = undefined;
    var taken_count: usize = 0;
    /// The system reserves this many of the next ports tried, or every one.
    var reserved: usize = 0;
    var reserved_all: bool = false;
    /// The system reserves this one port.
    var reserved_port: ?u16 = null;
    var denied: [8]u16 = undefined;
    var denied_count: usize = 0;

    fn reset(in_use_count: usize, refuse_next: bool) void {
        in_use = in_use_count;
        refuse = refuse_next;
        taken_count = 0;
        reserved = 0;
        reserved_all = false;
        reserved_port = null;
        denied_count = 0;
    }

    fn answer(port: u16) ?anyerror {
        mutex.lockUncancelable(testing.io);
        defer mutex.unlock(testing.io);
        if (refuse) return error.SystemResources;
        if (reserved_all or reserved > 0 or reserved_port == port) {
            if (reserved > 0) reserved -= 1;
            if (denied_count < denied.len) denied[denied_count] = port;
            denied_count += 1;
            return error.AccessDenied;
        }
        if (in_use == 0) return null;
        in_use -= 1;
        taken[taken_count] = port;
        taken_count += 1;
        return error.AddressInUse;
    }
};

test "web site: a port the system reserves is passed over unmarked, a bounded number of times" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/index.html", "x");
    fixture.sites.test_bind = BindFaults.answer;

    BindFaults.reset(0, false);
    BindFaults.reserved = 1;
    const open = try fixture.open("site/index.html");
    defer fixture.sites.release(&open);
    try testing.expectEqual(@as(usize, 1), BindFaults.denied_count);
    const refused_port = BindFaults.denied[0];
    try testing.expect(refused_port != portOf(&open));
    // Reserved now is not reserved for good: it may be handed out later.
    try testing.expect(!fixture.sites.registry.?.isUsed(refused_port));
    try testing.expect(fixture.sites.registry.?.isUsed(portOf(&open)));

    // A system that refuses every port fails the open, after a bounded number of tries.
    try fixture.tmp.dir.createDirPath(testing.io, "workspace/other");
    try fixture.write("other/index.html", "y");
    BindFaults.reset(0, false);
    BindFaults.reserved_all = true;
    try testing.expectError(error.FileOpenFailed, fixture.open("other/index.html"));
    try testing.expectEqual(max_refused_ports, BindFaults.denied_count);
    var fields: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, fixture.events.of(.@"web_site.start_failed", &fields), "\"error\":\"AccessDenied\"") != null);
}

test "web site: a remembered port the system has reserved since moves the site, and stays used" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/index.html", "x");
    const first = try fixture.open("site/index.html");
    const port = portOf(&first);
    fixture.sites.release(&first);
    fixture.restart();
    fixture.sites.test_bind = BindFaults.answer;
    BindFaults.reset(0, false);
    BindFaults.reserved_port = port;
    const moved = try fixture.open("site/index.html");
    fixture.sites.release(&moved);
    try testing.expect(portOf(&moved) != port);
    try testing.expect(fixture.sites.registry.?.isUsed(port));
    var fields: [512]u8 = undefined;
    var expected: [64]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, fixture.events.of(.@"web_site.address_changed", &fields), try std.fmt.bufPrint(&expected, "\"from_port\":{d}", .{port})) != null);
    // The next restart opens it at its new port.
    fixture.restart();
    const again = try fixture.open("site/index.html");
    defer fixture.sites.release(&again);
    try testing.expectEqual(portOf(&moved), portOf(&again));
}

test "web site: a port someone holds is passed over and never handed out; any other bind failure ends the open and marks nothing" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/index.html", "x");
    fixture.sites.test_bind = BindFaults.answer;

    BindFaults.reset(3, false);
    const open = try fixture.open("site/index.html");
    defer fixture.sites.release(&open);
    try testing.expectEqual(@as(usize, 3), BindFaults.taken_count);
    for (BindFaults.taken[0..3]) |port| {
        try testing.expect(port != portOf(&open));
        try testing.expect(fixture.sites.registry.?.isUsed(port));
    }
    try testing.expect(fixture.sites.registry.?.isUsed(portOf(&open)));

    // Resources running out is not the port's fault: nothing is marked and
    // nothing is written.
    try fixture.tmp.dir.createDirPath(testing.io, "workspace/other");
    try fixture.write("other/index.html", "y");
    const used = try testing.allocator.dupe(u8, fixture.sites.registry.?.used);
    defer testing.allocator.free(used);
    const path = "data/" ++ comptime config_file.Config.web_sites.fileName();
    const written = try fixture.tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .limited(registry.max_file_bytes));
    defer testing.allocator.free(written);
    BindFaults.reset(0, true);
    try testing.expectError(error.FileOpenFailed, fixture.open("other/index.html"));
    try testing.expectEqualSlices(u8, used, fixture.sites.registry.?.used);
    const after = try fixture.tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .limited(registry.max_file_bytes));
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(written, after);
    var fields: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, fixture.events.of(.@"web_site.start_failed", &fields), "\"stage\":\"bind\"") != null);
}

test "web site: when every port of the range is taken, a new folder does not open" {
    const fixture = try Fixture.create(.{ .ports = .{ .first = 48990, .last = 48991 } });
    defer fixture.destroy();
    try fixture.write("site/index.html", "x");
    fixture.sites.test_bind = BindFaults.answer;
    BindFaults.reset(2, false);
    try testing.expectError(error.FileOpenFailed, fixture.open("site/index.html"));
    var fields: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, fixture.events.of(.@"web_site.start_failed", &fields), "\"stage\":\"ports\"") != null);
}

test "web site: a folder keeps its port across restarts, and moves only when someone holds it" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/index.html", "x");
    const open = try fixture.open("site/index.html");
    const port = portOf(&open);
    _ = try fixture.sites.activate(&open);
    // A connection the server closes first, as it does after every response:
    // on macOS its port waits in TIME_WAIT.
    {
        const response = try get(port, "/", "");
        defer response.deinit();
        try testing.expectEqual(@as(u16, 200), response.status());
    }
    fixture.sites.release(&open);
    fixture.restart();
    const reopened = try fixture.open("site/index.html");
    try testing.expectEqual(port, portOf(&reopened));
    fixture.sites.release(&reopened);
    try testing.expectEqual(@as(usize, 0), fixture.events.countOf(.@"web_site.address_changed"));

    fixture.restart();
    // Someone else holds it while MetaWork is away.
    const address: net.IpAddress = .{ .ip4 = .loopback(port) };
    var squatter = try address.listen(testing.io, .{ .reuse_address = builtin.os.tag != .windows });
    defer squatter.deinit(testing.io);
    const moved = try fixture.open("site/index.html");
    defer fixture.sites.release(&moved);
    try testing.expect(portOf(&moved) != port);
    var fields: [512]u8 = undefined;
    var expected: [64]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, fixture.events.of(.@"web_site.address_changed", &fields), try std.fmt.bufPrint(&expected, "\"from_port\":{d}", .{port})) != null);
    // The old port stays used: it is never handed to another folder.
    try testing.expect(fixture.sites.registry.?.isUsed(port));
}

test "web site: a registry that cannot be written fails the open and leaves nothing listening" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/index.html", "x");
    {
        fs_engine.testing.arm(.{ .step = .write, .action = .{ .fail = error.NoSpace } });
        defer fs_engine.testing.disarm();
        try testing.expectError(error.FileOpenFailed, fixture.open("site/index.html"));
    }
    try testing.expectEqual(@as(usize, 0), fixture.sites.registry.?.records.items.len);
    for (fixture.sites.live) |slot| try testing.expect(slot == null);
    var fields: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, fixture.events.of(.@"web_site.start_failed", &fields), "\"stage\":\"commit\"") != null);
    // The next open writes and serves.
    const open = try fixture.open("site/index.html");
    fixture.sites.release(&open);
}

test "web site: an open stopped before it binds binds nothing" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/index.html", "x");
    fixture.cancelled.store(true, .release);
    try testing.expectError(error.Cancelled, fixture.open("site/index.html"));
    for (fixture.sites.live) |slot| try testing.expect(slot == null);
}

test "web site: revoking a Workspace stops the sites inside it and no other" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.write("site/index.html", "x");
    try fixture.write("page.html", "x");
    const inside_open = try fixture.open("site/index.html");
    _ = try fixture.sites.activate(&inside_open);
    fixture.sites.release(&inside_open);
    // One file of the root, and the root itself, which a page still shows.
    const file_open = try fixture.open("page.html");
    const root_open = try fixture.sites.prepare(fixture.workspace, .own, "page.html", &fixture.cancelled);
    for ([_]*const Prepared{ &file_open, &root_open }) |open| _ = try fixture.sites.activate(open);
    // A Workspace whose root only starts with the same name is another.
    try fixture.tmp.dir.createDirPath(testing.io, "workspace-2/site");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "workspace-2/site/index.html", .data = "y" });
    const sibling_root = try fixture.tmp.dir.realPathFileAlloc(testing.io, "workspace-2", testing.allocator);
    defer testing.allocator.free(sibling_root);
    const sibling_open = try fixture.sites.prepare(sibling_root, .chosen, "site/index.html", &fixture.cancelled);
    _ = try fixture.sites.activate(&sibling_open);
    fixture.sites.release(&sibling_open);

    fixture.sites.revokeWorkspace(fixture.workspace);
    for ([_]*const Prepared{ &inside_open, &file_open, &root_open }) |open| {
        try expectNotListening(portOf(open));
        try testing.expect(!fixture.sites.serving(open));
        try testing.expectError(error.FileOpenFailed, fixture.sites.activate(open));
    }
    fixture.sites.release(&file_open);
    fixture.sites.release(&root_open);
    try testing.expect(fixture.sites.serving(&sibling_open));
    {
        const response = try get(portOf(&sibling_open), "/", "");
        defer response.deinit();
        try testing.expectEqual(@as(u16, 200), response.status());
    }
    var fields: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, fixture.events.of(.@"web_site.stopped", &fields), "\"reason\":\"workspace_revoked\"") != null);
    // Opened again, it serves again, from the same port.
    const reopened = try fixture.open("site/index.html");
    try testing.expectEqual(portOf(&inside_open), portOf(&reopened));
    fixture.sites.release(&reopened);
}

test "web site: past the live limit the site whose last request is oldest stops and keeps its port" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    var ports: [max_live_sites + 1]u16 = undefined;
    for (&ports, 0..) |*port, index| {
        try fixture.folder(index);
        port.* = try fixture.serve(index);
        if (index == 1) {
            // s1's last request is the oldest.
            fixture.sites.lock.lockUncancelable(fixture.sites.io());
            for (fixture.sites.live) |slot| if (slot) |site| if (site.port == port.*) site.last_request_ms.store(0, .monotonic);
            fixture.sites.lock.unlock(fixture.sites.io());
        }
    }
    try expectNotListening(ports[1]);
    {
        const response = try get(ports[0], "/", "");
        defer response.deinit();
        try testing.expectEqual(@as(u16, 200), response.status());
    }
    var fields: [1024]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, fixture.events.of(.@"web_site.stopped", &fields), "\"reason\":\"evicted\"") != null);
    try testing.expectEqual(ports[1], try fixture.serve(1));
}

test "web site: a site a page shows is not the one that makes room" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.folder(0);
    const shown = try fixture.open("s0/index.html");
    _ = try fixture.sites.activate(&shown);
    for (1..max_live_sites + 2) |index| {
        try fixture.folder(index);
        _ = try fixture.serve(index);
        // Its last request stays the oldest.
        fixture.sites.lock.lockUncancelable(fixture.sites.io());
        fixture.sites.find(shown.site).?.last_request_ms.store(0, .monotonic);
        fixture.sites.lock.unlock(fixture.sites.io());
    }
    try testing.expect(fixture.sites.serving(&shown));
    fixture.sites.release(&shown);
    try fixture.folder(max_live_sites + 2);
    _ = try fixture.serve(max_live_sites + 2);
    try testing.expect(!fixture.sites.serving(&shown));
}

test "web site: a request head that stalls is closed at its deadline" {
    const fixture = try Fixture.create(.{ .head_timeout_ms = 300 });
    defer fixture.destroy();
    try fixture.folder(0);
    const port = try fixture.serve(0);
    // Before the site can have accepted it, which is when the deadline starts.
    const started = std.Io.Timestamp.now(testing.io, .awake);
    const stream = try connect(port);
    defer stream.close(testing.io);
    try send(stream, "GET / HTTP/1.1\r\nHost: 127.0.0.1");
    try testing.expectEqual(@as(usize, 0), try drain(stream));
    const elapsed = started.untilNow(testing.io, .awake).toMilliseconds();
    try testing.expect(elapsed >= 150 and elapsed < 5_000);
}

/// Hangs up for clients a stop still waits for after a minute, so the stop
/// returns and the case fails instead of hanging; cancelled when the stop
/// returns by itself. Whether it had to hang up.
fn hangUpLate(sites: *Sites, clients: []const net.Stream) bool {
    const started = std.Io.Timestamp.now(testing.io, .awake);
    testing.io.sleep(.fromSeconds(60), .awake) catch return false;
    std.debug.print("web site: still stopping after {d} ms, {d} connections open\n", .{
        started.untilNow(testing.io, .awake).toMilliseconds(),
        max_connections - free(&sites.places),
    });
    for (clients) |stream| stream.shutdown(testing.io, .send) catch {};
    return true;
}

test "web site: a site answers four connections at once, all sites eight, and the rest wait their turn" {
    const fixture = try Fixture.create(.{ .head_timeout_ms = 10 * std.time.ms_per_min });
    defer fixture.destroy();
    var ports: [3]u16 = undefined;
    for (&ports, 0..) |*port, index| {
        try fixture.folder(index);
        port.* = try fixture.serve(index);
    }
    // Idle connections, each held by its server task until a head arrives.
    var held: [8]net.Stream = undefined;
    for (&held, 0..) |*stream, index| {
        stream.* = try connect(ports[index / 4]);
        try fixture.awaitConnections(@intCast(index + 1));
    }
    var open: [8]bool = @splat(true);
    defer for (held, open) |stream, still| if (still) stream.close(testing.io);
    // A fifth to a full site, and one to a site with room while all together
    // have none, are answered once one of the eight has gone.
    for ([_]usize{ 0, 2 }, [_]usize{ 0, 4 }) |site_index, leaving| {
        const stream = try connect(ports[site_index]);
        defer stream.close(testing.io);
        var request: [64]u8 = undefined;
        try send(stream, try std.fmt.bufPrint(&request, "GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ports[site_index]}));
        try testing.expectEqual(@as(usize, 8), fixture.connections());
        held[leaving].close(testing.io);
        open[leaving] = false;
        const response: Response = .{ .bytes = try receiveAll(stream) };
        defer response.deinit();
        try testing.expectEqual(@as(u16, 200), response.status());
        held[leaving] = try connect(ports[leaving / 4]);
        open[leaving] = true;
        try fixture.awaitConnections(8);
    }
    const waiting = try connect(ports[2]);
    defer waiting.close(testing.io);
    // Stopping ends all eight, and the one that waits, by itself: their
    // clients stay connected and silent, and no head is due for ten minutes.
    var backstop = try testing.io.concurrent(hangUpLate, .{ &fixture.sites, &held });
    fixture.sites.shutdown();
    if (backstop.cancel(testing.io)) return error.StopWaitedForItsClients;
    try testing.expectEqual(@as(usize, 0), fixture.connections());
}

test "web site: everything a page asks for at once arrives" {
    const fixture = try Fixture.create(.{});
    defer fixture.destroy();
    try fixture.folder(0);
    const port = try fixture.serve(0);
    const Client = struct {
        port: u16,
        status: u16 = 0,
        fn run(self: *@This()) void {
            const response = get(self.port, "/", "") catch return;
            defer response.deinit();
            self.status = response.status();
        }
    };
    var clients: [12]Client = @splat(.{ .port = port });
    var threads: [clients.len]std.Thread = undefined;
    for (&threads, &clients) |*thread, *client| thread.* = try std.Thread.spawn(.{}, Client.run, .{client});
    for (threads) |thread| thread.join();
    for (clients) |client| try testing.expectEqual(@as(u16, 200), client.status);
}

test "web site: a response the client stops reading is cancelled at the write deadline" {
    const fixture = try Fixture.create(.{ .write_timeout_ms = 300 });
    defer fixture.destroy();
    // More than the loopback socket buffers hold.
    const big = try testing.allocator.alloc(u8, 16 * 1024 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 'v');
    try fixture.folder(0);
    try fixture.write("s0/big.mp4", big);
    const port = try fixture.serve(0);
    const stream = try connect(port);
    defer stream.close(testing.io);
    var request: [128]u8 = undefined;
    try send(stream, try std.fmt.bufPrint(&request, "GET /big.mp4 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port}));
    // Never read: the server's writes stall until the deadline ends them.
    try fixture.awaitConnections(1);
    try fixture.awaitConnections(0);
    // What did arrive is the start of the file, cut short.
    try testing.expect(try drain(stream) < big.len);
}
