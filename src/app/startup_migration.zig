//! One-time startup migrations: the fixed points of startup where they run,
//! and what each may use there. Application's composition lists them in
//! `startup_migrations` (src/app.zig) and calls every migration's step at
//! each point, in list order. A step that has nothing left to do returns at
//! once; one that fails leaves its work for the next launch.
const std = @import("std");
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");
const native_sdk = @import("native_sdk");
const product_control = @import("metawork_product_control");
const instance = @import("metawork_app_instance");
const fs_clients = @import("fs_clients.zig");
const ConfigFiles = @import("config_files.zig").ConfigFiles;

pub const Migration = struct {
    /// Its own Files client, never shared with another owner.
    fs_client: fs_clients.Client,
    /// Before anything creates the data root or takes its lease. May stop
    /// the launch; logging is not installed yet.
    before_data_root: ?*const fn (BeforeDataRoot) Decision = null,
    /// Holding the data root's lease, before any store opens. May ask Task
    /// history to follow a move of the whole data root while it loads.
    after_lease: ?*const fn (AfterLease) ?product_control.HistoryRelocation = null,
    /// After the stores opened, with what became of that request.
    after_history: ?*const fn (AfterHistory) void = null,
    /// On the main thread once the platform credential store answers,
    /// before any owner reads a credential.
    before_credentials: ?*const fn (BeforeCredentials) void = null,
};

pub const Decision = union(enum) {
    proceed,
    stop: Stop,
};

pub const Stop = struct {
    failure: instance.EarlyFailure,
    detail: ?anyerror = null,
};

pub const BeforeDataRoot = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    env_map: *std.process.Environ.Map,
    files: fs.Files,
};

pub const AfterLease = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    files: fs.Files,
    /// The canonical data root.
    data_dir: []const u8,
    /// Where every configuration file is in this launch.
    configs: *const ConfigFiles,
    sink: ?log.Sink,
};

pub const Relocation = enum { relocated, failed };

pub const AfterHistory = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    files: fs.Files,
    data_dir: []const u8,
    sink: ?log.Sink,
    relocation: Relocation,
};

pub const BeforeCredentials = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    files: fs.Files,
    data_dir: []const u8,
    /// Where every configuration file is in this launch: the files each
    /// owner is handed.
    configs: *const ConfigFiles,
    runtime: *native_sdk.Runtime,
    sink: ?log.Sink,
};
