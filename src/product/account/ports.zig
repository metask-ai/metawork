//! Product Account effect ports.
const std = @import("std");
const oauth = @import("account_oauth");
const credential_store = @import("account_credential_store");
const contract = @import("metawork_account_contract");

pub const AuthorizationUrl = struct {
    context: *anyopaque,
    open_fn: *const fn (*anyopaque, []const u8) anyerror!void,

    pub fn open(self: AuthorizationUrl, url: []const u8) !void {
        if (url.len == 0 or
            url.len > oauth.Limits.authorization_url_bytes or
            !std.mem.startsWith(u8, url, oauth.authorize_url ++ "?"))
            return error.InvalidAuthorizationUrl;
        try self.open_fn(self.context, url);
    }
};

/// Opens one of Account's fixed Metask pages in the system browser. It
/// takes the page, never an address.
pub const MetaskPage = struct {
    context: *anyopaque,
    open_fn: *const fn (*anyopaque, []const u8) anyerror!void,

    pub fn open(self: MetaskPage, page: contract.MetaskPage) !void {
        try self.open_fn(self.context, page.url());
    }
};

pub const Timer = struct {
    context: *anyopaque,
    start_fn: *const fn (*anyopaque, u64, u64, bool) anyerror!void,
    cancel_fn: *const fn (*anyopaque, u64) anyerror!void,

    pub fn start(
        self: Timer,
        timer_id: u64,
        interval_ns: u64,
        repeats: bool,
    ) !void {
        try self.start_fn(self.context, timer_id, interval_ns, repeats);
    }

    pub fn cancel(self: Timer, timer_id: u64) !void {
        try self.cancel_fn(self.context, timer_id);
    }
};

pub const WallClock = struct {
    context: *anyopaque,
    now_unix_seconds_fn: *const fn (*anyopaque) ?i64,

    pub fn nowUnixSeconds(self: WallClock) ?i64 {
        return self.now_unix_seconds_fn(self.context);
    }
};

/// Time since boot, asleep or not. Unlike the wall clock it always reads, and
/// nothing sets it back.
pub const BootClock = struct {
    context: *anyopaque,
    now_seconds_fn: *const fn (*anyopaque) i64,

    pub fn nowSeconds(self: BootClock) i64 {
        return self.now_seconds_fn(self.context);
    }
};

pub const Platform = struct {
    credentials: credential_store.Backend,
    authorization_url: AuthorizationUrl,
    metask_page: MetaskPage,
    timer: Timer,
    wall_clock: WallClock,
    boot_clock: BootClock,
};
