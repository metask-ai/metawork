const std = @import("std");
const builtin = @import("builtin");
const log = @import("metawork_log_contract");
const Engine = @import("metawork_log_engine").Engine;
const identity = @import("metawork_product_identity");
const core = @import("agentcore_identity");

// Process lifetime, including a writer still in a kernel call at shutdown.
var threaded: std.Io.Threaded = undefined;
var engine: Engine = undefined;
var installed = std.atomic.Value(bool).init(false);

pub const LanguageTag = log.LanguageTag;
/// Whether a file in the log directory is a rotated archive.
pub const isLogArchive = @import("metawork_log_engine").isArchive;

pub const Launch = struct {
    directory: []const u8,
    session: log.Session,
    process_number: ?u64 = null,
};

pub const directory_flag = "--log-dir=";
pub const session_flag = "--log-session=";

pub fn newSession(io: std.Io) log.Session {
    var session: log.Session = undefined;
    io.random(&session);
    return session;
}

extern fn metawork_observe_menu_quit() ?*anyopaque;
extern fn metawork_end_menu_observation(?*anyopaque) void;
extern fn metawork_native_menu_quit() bool;
extern fn metawork_preferred_language([*]u8, usize) usize;
extern fn metawork_webkit_version([*]u8, usize) usize;

pub fn observeMenuQuit() ?*anyopaque {
    return if (builtin.os.tag == .macos) metawork_observe_menu_quit() else null;
}

pub fn endMenuObservation(token: ?*anyopaque) void {
    if (builtin.os.tag == .macos) metawork_end_menu_observation(token);
}

pub fn nativeMenuQuit() bool {
    return builtin.os.tag == .macos and metawork_native_menu_quit();
}

fn webviewVersion(buffer: []u8) ?log.Version {
    const bytes = switch (builtin.os.tag) {
        .macos => buffer[0..metawork_webkit_version(buffer.ptr, buffer.len)],
        .windows => @import("windows_logging").version(buffer) orelse return null,
        else => return null,
    };
    return log.Version.init(bytes);
}

pub fn systemLanguage(buffer: *[log.LanguageTag.max_bytes + 1]u8) log.LanguageTag {
    const bytes = switch (builtin.os.tag) {
        .macos => buffer[0..metawork_preferred_language(buffer, buffer.len)],
        .windows => @import("windows_logging").userInterfaceLanguage(buffer) orelse "",
        else => "",
    };
    return log.LanguageTag.init(bytes);
}

fn startupHeader(process: log.Process, process_number: ?u64) log.Fields {
    var language_buffer: [log.LanguageTag.max_bytes + 1]u8 = undefined;
    var version_buffer: [96]u8 = undefined;
    var webview_buffer: [96]u8 = undefined;
    const core_version = log.literal(core.version);
    return log.Fields.init(.{
        .product_version = log.literal(identity.version),
        .build_type = identity.build_kind,
        .build_commit = log.BuildCommit.init(identity.commit),
        .optimize = builtin.mode,
        .os = builtin.os.tag,
        .os_version = osVersion(&version_buffer),
        .arch = builtin.cpu.arch,
        .ui_language = systemLanguage(&language_buffer),
        .webview_version = if (process == .ui) webviewVersion(&webview_buffer) else null,
        .agentcore_version = if (process == .execution) @as(?@TypeOf(core_version), core_version) else null,
        .process_number = process_number,
        .abi_revision = if (process == .execution) @as(?u16, core.abi_revision) else null,
    });
}

/// What the window process's startup header records, as a JSON object: the
/// system summary a feedback report's logs carry.
pub const SystemSummary = struct {
    fields: log.Fields,

    pub fn read() SystemSummary {
        return .{ .fields = startupHeader(.ui, null) };
    }

    pub fn json(self: *const SystemSummary) []const u8 {
        return self.fields.json();
    }
};

pub fn install(process: log.Process, launch: Launch) void {
    threaded = .init(std.heap.page_allocator, .{});
    start(threaded.io(), process, launch);
}

pub const testing = if (builtin.is_test) struct {
    pub const installWithIo = start;
    pub const currentFilename = @import("metawork_log_engine").currentFilename;
} else struct {};

fn start(io: std.Io, process: log.Process, launch: Launch) void {
    engine.init(io, launch.directory, process, launch.session, startupHeader(process, launch.process_number)) catch return;
    engine.start() catch return;
    installed.store(true, .release);
    if (process != .launch) record(.@"app.started", .{});
}

fn osVersion(buffer: []u8) ?log.Version {
    return log.Version.init(osVersionText(buffer) orelse return null);
}

/// The system version the startup header records, also named by feedback.
pub fn osVersionText(buffer: []u8) ?[]const u8 {
    switch (builtin.os.tag) {
        .macos => {
            var size = buffer.len;
            if (std.c.sysctlbyname("kern.osproductversion", buffer.ptr, &size, null, 0) != 0) return null;
            return std.mem.trimEnd(u8, buffer[0..size], "\x00");
        },
        .windows => {
            var info: std.os.windows.RTL_OSVERSIONINFOW = undefined;
            info.dwOSVersionInfoSize = @sizeOf(@TypeOf(info));
            if (std.os.windows.ntdll.RtlGetVersion(&info) != .SUCCESS) return null;
            return std.fmt.bufPrint(buffer, "{d}.{d}.{d}", .{ info.dwMajorVersion, info.dwMinorVersion, info.dwBuildNumber }) catch return null;
        },
        else => return null,
    }
}

pub const agentcore_version = core.version;
pub const agentcore_abi_revision = core.abi_revision;

pub fn installExecution(init: std.process.Init, process_number: u64) void {
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return;
    defer args.deinit();
    var path: [4096]u8 = undefined;
    var directory: ?[]const u8 = null;
    var session: ?log.Session = null;
    while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, directory_flag)) {
            const value = arg[directory_flag.len..];
            if (value.len > path.len or !std.fs.path.isAbsolute(value)) return;
            @memcpy(path[0..value.len], value);
            directory = path[0..value.len];
        }
        if (std.mem.startsWith(u8, arg, session_flag)) {
            var id: log.Session = undefined;
            if (arg.len != session_flag.len + id.len * 2) return;
            _ = std.fmt.hexToBytes(&id, arg[session_flag.len..]) catch return;
            session = id;
        }
    }
    install(.execution, .{ .directory = directory orelse return, .session = session orelse return, .process_number = process_number });
}

pub fn sink() ?log.Sink {
    return if (installed.load(.acquire)) engine.sink() else null;
}

pub fn record(comptime event: log.Event, values: anytype) void {
    if (installed.load(.acquire)) engine.sink().record(.info, event, values);
}

pub fn warn(comptime event: log.Event, values: anytype) void {
    if (installed.load(.acquire)) engine.sink().record(.warn, event, values);
}

pub fn deadline(io: std.Io, ms: u64) std.Io.Clock.Timestamp {
    return .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(@intCast(ms)) });
}

pub fn finish(reason: anytype, until: std.Io.Clock.Timestamp) void {
    if (!installed.load(.acquire)) return;
    record(.@"app.exited", .{ .reason = reason });
    close(until);
}

/// Whether everything recorded before the call is on disk; false when the
/// deadline came first, null when this process keeps no log.
pub fn flush(until: std.Io.Clock.Timestamp) ?bool {
    return if (installed.load(.acquire)) engine.flush(until) else null;
}

pub fn close(until: std.Io.Clock.Timestamp) void {
    if (!installed.swap(false, .acq_rel)) return;
    _ = engine.finish(until);
}
