const std = @import("std");
const native_sdk = @import("native_sdk");
const ports_api = @import("account_ports");
const store = @import("account_credential_store");
const app_identity = @import("metawork_app_identity");
const credential_failure = @import("app_credential_failure");

/// The credential service Account's refresh token lives under. The name is
/// Application's: it follows the artifact identity.
const credential_service = app_identity.accountCredentialService();

pub const InitError = error{
    WrongThread,
};

const Operation = enum { read, write, delete };

/// Account's name for a store operation that did not happen, by operation
/// and by why.
fn storeError(comptime operation: Operation, err: anyerror) store.StoreError {
    return switch (credential_failure.classify(err)) {
        .locked => switch (operation) {
            .read => error.ReadLocked,
            .write => error.WriteLocked,
            .delete => error.DeleteLocked,
        },
        .access_denied => switch (operation) {
            .read => error.ReadDenied,
            .write => error.WriteDenied,
            .delete => error.DeleteDenied,
        },
        .failed => switch (operation) {
            .read => error.ReadFailed,
            .write => error.WriteFailed,
            .delete => error.DeleteFailed,
        },
    };
}

/// Application-owned binding for the platform effects required by Account.
/// Account owns the policy and transaction boundaries exposed by `ports.zig`;
/// this adapter only executes Native SDK and filesystem mechanics.
pub const Adapter = struct {
    runtime: *native_sdk.Runtime,
    io: std.Io,
    main_thread_id: std.Thread.Id,

    pub fn init(
        runtime: *native_sdk.Runtime,
        io: std.Io,
        main_thread_id: std.Thread.Id,
    ) InitError!Adapter {
        if (std.Thread.getCurrentId() != main_thread_id)
            return error.WrongThread;
        return .{
            .runtime = runtime,
            .io = io,
            .main_thread_id = main_thread_id,
        };
    }

    pub fn deinit(self: *Adapter) void {
        self.assertMainThread() catch @panic(
            "Account platform binding released off main thread",
        );
        self.* = undefined;
    }

    pub fn ports(self: *Adapter) ports_api.Platform {
        return .{
            .credentials = .{
                .context = self,
                .set_refresh_token_fn = setRefreshToken,
                .get_refresh_token_fn = getRefreshToken,
                .delete_refresh_token_fn = deleteRefreshToken,
                .set_refresh_marker_fn = setRefreshMarker,
                .get_refresh_marker_fn = getRefreshMarker,
                .delete_refresh_marker_fn = deleteRefreshMarker,
            },
            .authorization_url = .{
                .context = self,
                .open_fn = openAuthorizationUrl,
            },
            .metask_page = .{
                .context = self,
                .open_fn = openMetaskPage,
            },
            .timer = .{
                .context = self,
                .start_fn = startTimer,
                .cancel_fn = cancelTimer,
            },
            .wall_clock = .{
                .context = self,
                .now_unix_seconds_fn = nowUnixSeconds,
            },
            .boot_clock = .{
                .context = self,
                .now_seconds_fn = nowBootSeconds,
            },
        };
    }

    fn assertMainThread(self: *const Adapter) InitError!void {
        if (std.Thread.getCurrentId() != self.main_thread_id)
            return error.WrongThread;
    }

    fn openAuthorizationUrl(context: *anyopaque, url: []const u8) !void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        try self.assertMainThread();
        try self.runtime.options.platform.services.openExternalUrl(url);
    }

    fn openMetaskPage(context: *anyopaque, url: []const u8) !void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        try self.assertMainThread();
        try self.runtime.options.platform.services.openExternalUrl(url);
    }

    fn startTimer(
        context: *anyopaque,
        timer_id: u64,
        interval_ns: u64,
        repeats: bool,
    ) !void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        try self.assertMainThread();
        try self.runtime.startTimer(timer_id, interval_ns, repeats);
    }

    fn cancelTimer(context: *anyopaque, timer_id: u64) !void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        try self.assertMainThread();
        try self.runtime.cancelTimer(timer_id);
    }

    fn nowUnixSeconds(context: *anyopaque) ?i64 {
        const self: *Adapter = @ptrCast(@alignCast(context));
        self.assertMainThread() catch return null;
        const nanoseconds = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        if (nanoseconds < 0) return null;
        const seconds = @divFloor(nanoseconds, std.time.ns_per_s);
        if (seconds > std.math.maxInt(i64)) return null;
        return @intCast(seconds);
    }

    fn nowBootSeconds(context: *anyopaque) i64 {
        const self: *Adapter = @ptrCast(@alignCast(context));
        return @intCast(@divFloor(std.Io.Timestamp.now(self.io, .boot).nanoseconds, std.time.ns_per_s));
    }

    fn setRefreshToken(
        context: *anyopaque,
        secret_value: []const u8,
    ) store.StoreError!void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        self.assertMainThread() catch return error.WriteFailed;
        if (secret_value.len == 0 or
            secret_value.len > native_sdk.platform.max_credential_secret_bytes)
            return error.WriteFailed;
        self.runtime.setCredential(.{
            .service = credential_service,
            .account = store.refresh_token_account,
            .secret = secret_value,
        }) catch |err| return storeError(.write, err);
    }

    fn getRefreshToken(
        context: *anyopaque,
        output: []u8,
    ) store.StoreError!?[]const u8 {
        const self: *Adapter = @ptrCast(@alignCast(context));
        self.assertMainThread() catch return error.ReadFailed;
        return self.runtime.getCredential(.{
            .service = credential_service,
            .account = store.refresh_token_account,
        }, output) catch |err| return storeError(.read, err);
    }

    fn deleteRefreshToken(context: *anyopaque) store.StoreError!void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        self.assertMainThread() catch return error.DeleteFailed;
        _ = self.runtime.deleteCredential(.{
            .service = credential_service,
            .account = store.refresh_token_account,
        }) catch |err| return storeError(.delete, err);
    }
    fn setRefreshMarker(context: *anyopaque, value: []const u8) store.StoreError!void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        self.assertMainThread() catch return error.WriteFailed;
        if (value.len != store.marker_bytes) return error.WriteFailed;
        self.runtime.setCredential(.{
            .service = credential_service,
            .account = store.refresh_in_flight_account,
            .secret = value,
        }) catch |err| return storeError(.write, err);
    }

    fn getRefreshMarker(context: *anyopaque, output: []u8) store.StoreError!?[]const u8 {
        const self: *Adapter = @ptrCast(@alignCast(context));
        self.assertMainThread() catch return error.ReadFailed;
        return self.runtime.getCredential(.{
            .service = credential_service,
            .account = store.refresh_in_flight_account,
        }, output) catch |err| return storeError(.read, err);
    }

    fn deleteRefreshMarker(context: *anyopaque) store.StoreError!void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        self.assertMainThread() catch return error.DeleteFailed;
        _ = self.runtime.deleteCredential(.{
            .service = credential_service,
            .account = store.refresh_in_flight_account,
        }) catch |err| return storeError(.delete, err);
    }
};

test "SDK consumption Account URLs keep their Host intent with navigation denied" {
    const Spy = struct {
        var calls: usize = 0;
        var last: []const u8 = "";
        var fail = false;
        fn open(_: ?*anyopaque, url: []const u8) anyerror!void {
            calls += 1;
            last = url;
            if (fail) return error.InjectedHandlerFailure;
        }
    };
    Spy.calls = 0;
    Spy.fail = false;
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.platform.services.open_external_url_fn = Spy.open;
    var binding = try Adapter.init(&harness.runtime, std.testing.io, std.Thread.getCurrentId());
    defer binding.deinit();
    const port = binding.ports();
    const oauth = @import("account_oauth");
    const material = oauth.AttemptMaterial.fromSeeds(@splat(0x11), @splat(0x22));
    var buffer: [oauth.Limits.authorization_url_bytes]u8 = undefined;
    const url = try oauth.buildAuthorizeUrl(&buffer, 49152, &material);
    try std.testing.expectError(error.NavigationDenied, harness.runtime.openExternalUrl(url));
    try std.testing.expectError(error.InvalidAuthorizationUrl, port.authorization_url.open("https://unrelated.example.invalid/"));
    try std.testing.expectEqual(@as(usize, 0), Spy.calls);
    try port.authorization_url.open(url);
    try std.testing.expectEqualStrings(url, Spy.last);
    try port.metask_page.open(.recharge);
    try std.testing.expectEqualStrings(@import("metawork_account_contract").recharge_page_url, Spy.last);
    try port.metask_page.open(.account);
    try std.testing.expectEqualStrings("https://www.metask-ai.com/app/account", Spy.last);
    try port.metask_page.open(.membership);
    try std.testing.expectEqualStrings("https://www.metask-ai.com/app/subscription", Spy.last);
    try std.testing.expectEqual(@as(usize, 4), Spy.calls);
    Spy.fail = true;
    try std.testing.expectError(error.InjectedHandlerFailure, port.metask_page.open(.recharge));
    try std.testing.expectEqual(@as(usize, 5), Spy.calls);
    binding.main_thread_id +%= 1;
    try std.testing.expectError(error.WrongThread, port.authorization_url.open(url));
    try std.testing.expectError(error.WrongThread, port.metask_page.open(.account));
    try std.testing.expectEqual(@as(usize, 5), Spy.calls);
    binding.main_thread_id -%= 1;
}

test "SDK consumption Account timer propagates errors and rejects wrong thread" {
    const Spy = struct {
        var calls: usize = 0;
        fn start(_: ?*anyopaque, id: u64, ns: u64, repeats: bool) anyerror!void {
            calls += 1;
            try std.testing.expectEqual(@as(u64, 42), id);
            try std.testing.expectEqual(@as(u64, 123), ns);
            try std.testing.expect(!repeats);
            return error.InjectedTimerFailure;
        }
        fn cancel(_: ?*anyopaque, id: u64) anyerror!void {
            calls += 1;
            try std.testing.expectEqual(@as(u64, 42), id);
            return error.InjectedTimerFailure;
        }
    };
    Spy.calls = 0;
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.platform.services.start_timer_fn = Spy.start;
    harness.runtime.options.platform.services.cancel_timer_fn = Spy.cancel;
    var binding = try Adapter.init(&harness.runtime, std.testing.io, std.Thread.getCurrentId());
    defer binding.deinit();
    const timer = binding.ports().timer;
    try std.testing.expect(binding.ports().boot_clock.nowSeconds() > 0);
    try std.testing.expectError(error.InjectedTimerFailure, timer.start(42, 123, false));
    try std.testing.expectError(error.InjectedTimerFailure, timer.cancel(42));
    binding.main_thread_id +%= 1;
    try std.testing.expectError(error.WrongThread, timer.start(42, 123, false));
    try std.testing.expectEqual(@as(usize, 2), Spy.calls);
    binding.main_thread_id -%= 1;
}

test "SDK consumption Account credential Runtime mapping preserves refresh recovery" {
    const Failure = struct {
        fn write(_: ?*anyopaque, _: native_sdk.platform.Credential) anyerror!void {
            return error.CredentialStoreLocked;
        }
        fn read(_: ?*anyopaque, _: native_sdk.platform.CredentialKey, _: []u8) anyerror![]const u8 {
            return error.PermissionDenied;
        }
        fn delete(_: ?*anyopaque, _: native_sdk.platform.CredentialKey) anyerror!void {
            return error.PermissionDenied;
        }
    };
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    var binding = try Adapter.init(&harness.runtime, std.testing.io, std.Thread.getCurrentId());
    defer binding.deinit();
    const backend = binding.ports().credentials;
    var output: [native_sdk.platform.max_credential_secret_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &output);
    try std.testing.expect((try backend.getRefreshToken(&output)) == null);
    try store.commitSignedOut(backend); // Both Runtime delete(false) results are idempotent success.
    try backend.setRefreshToken("old-test-token");
    try std.testing.expectEqualStrings(credential_service, harness.null_platform.credential_service[0..harness.null_platform.credential_service_len]);
    try std.testing.expectEqualStrings(store.refresh_token_account, harness.null_platform.credential_account[0..harness.null_platform.credential_account_len]);
    var marker = store.refreshMarker("old-test-token");
    defer std.crypto.secureZero(u8, &marker);
    try backend.set_refresh_marker_fn(backend.context, &marker);
    try std.testing.expectEqualStrings(store.refresh_in_flight_account, harness.null_platform.credential_account[0..harness.null_platform.credential_account_len]);
    var restored = try store.restore(std.testing.allocator, backend);
    defer restored.deinit();
    try std.testing.expect(restored == .blocked);
    const set_fn = harness.runtime.options.platform.services.set_credential_fn;
    harness.runtime.options.platform.services.set_credential_fn = Failure.write;
    try std.testing.expectError(error.WriteLocked, backend.setRefreshToken("new-test-token"));
    harness.runtime.options.platform.services.set_credential_fn = set_fn;
    try std.testing.expectEqualStrings("old-test-token", (try backend.getRefreshToken(&output)).?);
    try std.testing.expectError(error.WriteFailed, backend.setRefreshToken("bad\x00token"));
    try backend.setRefreshToken("new-test-token");
    var rotated = try store.restore(std.testing.allocator, backend);
    defer rotated.deinit();
    try std.testing.expect(rotated == .account);
    try std.testing.expectEqualStrings("new-test-token", rotated.account.refresh_token.view());
    const get_fn = harness.runtime.options.platform.services.get_credential_fn;
    harness.runtime.options.platform.services.get_credential_fn = Failure.read;
    try std.testing.expectError(error.ReadDenied, backend.getRefreshToken(&output));
    harness.runtime.options.platform.services.get_credential_fn = get_fn;
    try std.testing.expectError(error.ReadFailed, backend.getRefreshToken(output[0..1]));
    const delete_fn = harness.runtime.options.platform.services.delete_credential_fn;
    harness.runtime.options.platform.services.delete_credential_fn = Failure.delete;
    try std.testing.expectError(error.DeleteDenied, store.commitSignedOut(backend));
    harness.runtime.options.platform.services.delete_credential_fn = delete_fn;
    try std.testing.expectEqualStrings("new-test-token", (try backend.getRefreshToken(&output)).?);
    binding.main_thread_id +%= 1;
    try std.testing.expectError(error.ReadFailed, backend.getRefreshToken(&output));
    try std.testing.expectError(error.WriteFailed, backend.setRefreshToken("wrong-thread"));
    try std.testing.expectError(error.DeleteFailed, backend.deleteRefreshToken());
    binding.main_thread_id -%= 1;
    try store.commitSignedOut(backend);
    var signed_out = try store.restore(std.testing.allocator, backend);
    defer signed_out.deinit();
    try std.testing.expect(signed_out == .signed_out);
}

test "SDK consumption Account credential failures say why, by operation" {
    // What the macOS and Windows platform layers return beneath the Runtime.
    const Inject = struct {
        var failure: anyerror = error.CredentialStoreFailed;
        fn write(_: ?*anyopaque, _: native_sdk.platform.Credential) anyerror!void {
            return failure;
        }
        fn read(_: ?*anyopaque, _: native_sdk.platform.CredentialKey, _: []u8) anyerror![]const u8 {
            return failure;
        }
        fn delete(_: ?*anyopaque, _: native_sdk.platform.CredentialKey) anyerror!void {
            return failure;
        }
    };
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    var binding = try Adapter.init(&harness.runtime, std.testing.io, std.Thread.getCurrentId());
    defer binding.deinit();
    const backend = binding.ports().credentials;
    const services = &harness.runtime.options.platform.services;
    services.set_credential_fn = Inject.write;
    services.get_credential_fn = Inject.read;
    services.delete_credential_fn = Inject.delete;
    var output: [native_sdk.platform.max_credential_secret_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &output);
    var marker = store.refreshMarker("test-token");
    defer std.crypto.secureZero(u8, &marker);
    const Case = struct {
        platform: anyerror,
        write: store.StoreError,
        read: store.StoreError,
        delete: store.StoreError,
    };
    for ([_]Case{
        .{ .platform = error.CredentialStoreLocked, .write = error.WriteLocked, .read = error.ReadLocked, .delete = error.DeleteLocked },
        .{ .platform = error.AccessDenied, .write = error.WriteDenied, .read = error.ReadDenied, .delete = error.DeleteDenied },
        .{ .platform = error.PermissionDenied, .write = error.WriteDenied, .read = error.ReadDenied, .delete = error.DeleteDenied },
        .{ .platform = error.CredentialStoreFailed, .write = error.WriteFailed, .read = error.ReadFailed, .delete = error.DeleteFailed },
    }) |case| {
        Inject.failure = case.platform;
        try std.testing.expectError(case.write, backend.setRefreshToken("test-token"));
        try std.testing.expectError(case.write, backend.set_refresh_marker_fn(backend.context, &marker));
        try std.testing.expectError(case.read, backend.getRefreshToken(&output));
        try std.testing.expectError(case.read, backend.get_refresh_marker_fn(backend.context, &output));
        try std.testing.expectError(case.delete, backend.deleteRefreshToken());
        try std.testing.expectError(case.delete, backend.clearRefreshMarker());
    }
    // What is not there is no failure: nothing to read, nothing to delete.
    Inject.failure = error.CredentialNotFound;
    try std.testing.expect((try backend.getRefreshToken(&output)) == null);
    try std.testing.expect((try backend.get_refresh_marker_fn(backend.context, &output)) == null);
    try backend.deleteRefreshToken();
    try backend.clearRefreshMarker();
}
