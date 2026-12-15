//! Product-owned update facts and policy. Network, timers and browser effects
//! are supplied by Application; this aggregate has no Account or Agent input.
const std = @import("std");
const http = @import("metawork_http_contract");

pub const manifest_url = "https://metawork.metask-ai.com/manifest.json";
pub const website_url = "https://metawork.metask-ai.com";
pub const Limits = struct {
    pub const manifest_bytes = 64 * 1024;
    pub const url_bytes = 4096;
    pub const version_bytes = 32;
    pub const json_depth = 8;
    pub const initial_delay_ms = 30_000;
    pub const interval_ms = 24 * 60 * 60 * 1000;
    /// A failed check waits this long instead of a whole interval, so one
    /// transient failure cannot strand the user in `failed` for a day.
    pub const retry_interval_ms = 5 * 60 * 1000;
    /// How many consecutive failures may take the short interval. A short
    /// interval repeated without end is itself the retry loop this schedule
    /// exists to avoid, so a host that stays unreachable returns to the
    /// ordinary interval rather than asking every five minutes forever.
    pub const retry_attempts = 3;
    pub const installer_bytes = 2 * 1024 * 1024 * 1024;
    pub const installer_signature_text = 88;
};

pub const installer_public_key: ?[32]u8 = decodeKey(std.mem.trim(u8, @embedFile("update_public_key.txt"), " \r\n"));

fn decodeKey(comptime text: []const u8) ?[32]u8 {
    if (text.len == 0) return null;
    var key: [32]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    if ((decoder.calcSizeForSlice(text) catch @compileError("invalid installer public key")) != key.len)
        @compileError("invalid installer public key");
    decoder.decode(&key, text) catch @compileError("invalid installer public key");
    return key;
}

fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        fn init(value: []const u8) error{InvalidManifest}!@This() {
            if (value.len == 0 or value.len > capacity) return error.InvalidManifest;
            var result: @This() = .{ .len = value.len };
            @memcpy(result.bytes[0..value.len], value);
            return result;
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

pub const Url = Text(Limits.url_bytes);
pub const Version = struct {
    numbers: [3]u32,
    text: Text(Limits.version_bytes),

    pub fn parse(value: []const u8) error{InvalidManifest}!Version {
        var result: Version = .{ .numbers = undefined, .text = try .init(value) };
        var parts = std.mem.splitScalar(u8, value, '.');
        for (&result.numbers) |*number| {
            const part = parts.next() orelse return error.InvalidManifest;
            if (part.len == 0 or (part.len > 1 and part[0] == '0')) return error.InvalidManifest;
            for (part) |byte| if (byte < '0' or byte > '9') return error.InvalidManifest;
            number.* = std.fmt.parseInt(u32, part, 10) catch return error.InvalidManifest;
        }
        if (parts.next() != null) return error.InvalidManifest;
        return result;
    }

    pub fn newerThan(self: Version, other: Version) bool {
        for (self.numbers, other.numbers) |a, b| {
            if (a != b) return a > b;
        }
        return false;
    }
};

pub const Target = struct {
    os: enum { macos, windows },
    arch: enum { arm64, x64 },
};

pub const Installer = struct {
    url: Url,
    size: u64,
    signature: [64]u8,
};

pub const Release = struct {
    version: Version,
    download: ?Url,
    installer: ?Installer = null,
};

pub fn validDownloadUrl(value: []const u8) bool {
    const prefix = "https://downloads.metask-ai.com/";
    if (value.len <= prefix.len or value.len > Limits.url_bytes or
        !std.mem.startsWith(u8, value, prefix) or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| if (byte <= 0x20 or byte == 0x7f or byte == '\\') return false;
    const uri = std.Uri.parse(value) catch return false;
    return uri.user == null and uri.password == null and uri.port == null and uri.fragment == null;
}

// Bound nesting before constructing the JSON tree. The JSON parser remains
// responsible for grammar, string escapes, Unicode and duplicate-key rejection.
fn boundedJson(bytes: []const u8) bool {
    if (bytes.len == 0 or bytes.len > Limits.manifest_bytes) return false;
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes) |byte| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') quoted = false;
        } else switch (byte) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > Limits.json_depth) return false;
            },
            '}', ']' => {
                if (depth == 0) return false;
                depth -= 1;
            },
            else => {},
        }
    }
    return !quoted and depth == 0;
}

pub fn parseManifest(allocator: std.mem.Allocator, bytes: []const u8, target: Target) error{InvalidManifest}!Release {
    if (!boundedJson(bytes)) return error.InvalidManifest;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{
        .duplicate_field_behavior = .@"error",
        .max_value_len = Limits.manifest_bytes,
    }) catch return error.InvalidManifest;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    const root = parsed.value.object;
    const version = root.get("version") orelse return error.InvalidManifest;
    const downloads = root.get("downloads") orelse return error.InvalidManifest;
    if (version != .string or downloads != .object) return error.InvalidManifest;
    var release: Release = .{ .version = try Version.parse(version.string), .download = null };
    if (root.get("installers")) |installers| {
        if (installers != .object) return error.InvalidManifest;
        if (installers.object.get("windows")) |platform| {
            if (platform != .object) return error.InvalidManifest;
            inline for (.{ "arm64", "x64" }) |arch| {
                if (platform.object.get(arch)) |entry| {
                    const installer = try parseInstaller(entry);
                    if (target.os == .windows and std.mem.eql(u8, arch, @tagName(target.arch))) release.installer = installer;
                }
            }
        }
    }
    inline for (.{ "macos", "windows" }) |os| {
        if (downloads.object.get(os)) |platform| {
            if (platform != .object) return error.InvalidManifest;
            inline for (.{ "arm64", "x64" }) |arch| {
                if (platform.object.get(arch)) |url| {
                    if (url != .string or !validDownloadUrl(url.string)) return error.InvalidManifest;
                    if (std.mem.eql(u8, os, @tagName(target.os)) and std.mem.eql(u8, arch, @tagName(target.arch)))
                        release.download = try .init(url.string);
                }
            }
        }
    }
    return release;
}

fn parseInstaller(entry: std.json.Value) error{InvalidManifest}!Installer {
    if (entry != .object or entry.object.count() != 3) return error.InvalidManifest;
    const url = entry.object.get("url") orelse return error.InvalidManifest;
    const size = entry.object.get("size") orelse return error.InvalidManifest;
    const signature = entry.object.get("signature") orelse return error.InvalidManifest;
    if (url != .string or !validDownloadUrl(url.string)) return error.InvalidManifest;
    if (size != .integer or size.integer <= 0 or size.integer > Limits.installer_bytes) return error.InvalidManifest;
    if (signature != .string or signature.string.len != Limits.installer_signature_text) return error.InvalidManifest;
    var installer: Installer = .{ .url = try .init(url.string), .size = @intCast(size.integer), .signature = undefined };
    std.base64.standard.Decoder.decode(&installer.signature, signature.string) catch return error.InvalidManifest;
    return installer;
}

pub const CheckState = enum { unchecked, checking, succeeded, failed, unavailable };
pub const CheckError = enum { none, network, timeout, invalid_manifest, unavailable };

/// How long the failed attempt took. Buckets, not a measurement: enough to
/// separate a refused connection from a silent one, with nothing to track.
pub const Elapsed = enum {
    under_1s,
    under_5s,
    under_15s,
    over_15s,

    pub fn fromMilliseconds(value: u32) Elapsed {
        if (value < 1000) return .under_1s;
        if (value < 5000) return .under_5s;
        if (value < 15000) return .under_15s;
        return .over_15s;
    }
};

/// Evidence for the latest failed check: where the request stopped and why.
/// `CheckError` stays the product classification of what the user can do;
/// this is the separate fact of what actually happened, and it exists only
/// when the request itself failed. Not persisted, cleared with the attempt.
pub const CheckDiagnostic = struct {
    phase: http.Phase,
    cause: http.Cause,
    elapsed: Elapsed,
};

comptime {
    // Only closed vocabularies, so a diagnostic cannot carry a URL, host,
    // address, header, body or credential even by mistake.
    for (@typeInfo(CheckDiagnostic).@"struct".fields) |field| switch (@typeInfo(field.type)) {
        .@"enum" => {},
        else => @compileError("an update diagnostic must stay typed facts, never text"),
    };
}

pub const DownloadState = enum { idle, checking, opened, failed };
pub const DownloadError = enum { none, stale_version, missing_download, invalid_link, network, timeout, browser_unavailable, unavailable };
pub const HeadResult = enum { accessible, unsupported, invalid_link, network, timeout };
pub const InstallState = enum { idle, downloading, ready, launching, failed };
pub const InstallError = enum { none, stale_version, network, timeout, verification_failed, storage, launch_failed, unavailable };
pub const InstallResult = enum { ready, cancelled, network, timeout, verification_failed, storage, unavailable };
pub const CommandOutcome = enum { accepted, rejected, unavailable };

pub fn headResult(status: u16) HeadResult {
    return switch (status) {
        200...299 => .accessible,
        405, 501 => .unsupported,
        404, 410 => .invalid_link,
        else => .network,
    };
}

/// Borrowed, URL-free projection; serialize synchronously from the main thread.
pub const View = struct {
    checkState: CheckState,
    checkError: CheckError,
    checkDiagnostic: ?CheckDiagnostic,
    latestVersion: ?[]const u8,
    updateAvailable: bool,
    downloadAvailable: bool,
    downloadState: DownloadState,
    downloadError: DownloadError,
    installAvailable: bool,
    installState: InstallState,
    installError: InstallError,
};
pub const DownloadPreparation = struct { id: u64, version: Version, url: Url };
pub const InstallPreparation = struct { id: u64, version: Version, artifact: Installer, key: [32]u8 };
/// `diagnostic` exists only when the request itself failed; a rejected status
/// or an unusable manifest body is a completed request with no such evidence.
pub const CheckFailure = struct { kind: CheckError, diagnostic: ?CheckDiagnostic = null };
pub const CheckCompletion = union(enum) { release: Release, failed: CheckFailure };
pub const CheckPreparation = struct { id: u64, target: Target };

/// Application receives only update lifecycle capabilities, never the Control
/// owner or a mutable aggregate pointer. All callbacks execute on its thread.
pub const EngineInstall = struct {
    version: ?Version = null,
    state: InstallState = .idle,
    failure: InstallError = .none,
};

pub const Management = struct {
    engine_install_fn: *const fn (*anyopaque, EngineInstall) void,
    context: *anyopaque,
    start_fn: *const fn (*anyopaque, u64, bool) void,
    next_check_fn: *const fn (*anyopaque) ?u64,
    begin_check_fn: *const fn (*anyopaque) ?CheckPreparation,
    complete_check_fn: *const fn (*anyopaque, u64, u64, CheckCompletion) void,
    begin_download_fn: *const fn (*anyopaque, []const u8) ?DownloadPreparation,
    complete_download_fn: *const fn (*anyopaque, u64, HeadResult) ?Url,
    browser_result_fn: *const fn (*anyopaque, bool) void,
    cancel_download_fn: *const fn (*anyopaque) void,
    begin_install_fn: *const fn (*anyopaque, []const u8) ?InstallPreparation,
    complete_install_fn: *const fn (*anyopaque, u64, InstallResult) void,
    begin_launch_fn: *const fn (*anyopaque, []const u8) ?Version,
    launch_result_fn: *const fn (*anyopaque, bool) void,
    stop_fn: *const fn (*anyopaque) void,
};

pub const Runtime = struct {
    current: Version,
    target: Target,
    available: bool = false,
    automatic: bool = false,
    next_check_ms: ?u64 = null,
    sequence: u64 = 0,
    check_id: ?u64 = null,
    download: ?DownloadPreparation = null,
    release: ?Release = null,
    check_state: CheckState = .unavailable,
    check_error: CheckError = .none,
    check_diagnostic: ?CheckDiagnostic = null,
    /// Consecutive failed checks. Bounds how long the short retry interval
    /// applies; reset by a success and by a fresh start.
    check_failures: u8 = 0,
    download_state: DownloadState = .idle,
    download_error: DownloadError = .none,
    engine_install: bool = false,
    installer_key: ?[32]u8 = installer_public_key,
    install: ?InstallPreparation = null,
    prepared: ?Version = null,
    install_state: InstallState = .idle,
    install_error: InstallError = .none,

    pub fn init(current: []const u8, target: Target) error{InvalidManifest}!Runtime {
        return .{ .current = try Version.parse(current), .target = target };
    }

    pub fn start(self: *Runtime, now_ms: u64, automatic: bool) void {
        self.available = true;
        self.automatic = automatic;
        self.next_check_ms = if (automatic) now_ms +| Limits.initial_delay_ms else null;
        self.check_state = .unchecked;
        self.check_error = .none;
        self.check_diagnostic = null;
        self.check_failures = 0;
    }

    /// When the next automatic check is due; null when none is scheduled.
    pub fn nextCheckMs(self: *const Runtime) ?u64 {
        return self.next_check_ms;
    }

    /// The platform a check asks for a build of.
    pub fn checkTarget(self: *const Runtime) Target {
        return self.target;
    }

    pub fn due(self: *const Runtime, now_ms: u64) bool {
        return self.available and self.check_id == null and if (self.next_check_ms) |at| now_ms >= at else false;
    }

    pub fn beginCheck(self: *Runtime) ?u64 {
        if (!self.available or self.check_id != null or self.sequence == std.math.maxInt(u64)) return null;
        self.sequence += 1;
        self.check_id = self.sequence;
        self.check_state = .checking;
        self.check_error = .none;
        self.check_diagnostic = null;
        return self.sequence;
    }

    /// The next automatic check is scheduled here, from the result, rather
    /// than when the attempt started: a failure takes the short interval so
    /// one bad moment does not cost a day, a success the ordinary one. Both
    /// are fixed delays measured from this completion, so no result can bring
    /// the next attempt closer than the interval it earned.
    pub fn completeCheck(self: *Runtime, now_ms: u64, id: u64, completion: CheckCompletion) bool {
        if (!self.available or self.check_id != id) return false;
        self.check_id = null;
        const wait: u64 = switch (completion) {
            .release => |release| wait: {
                self.release = release;
                self.check_state = .succeeded;
                self.check_error = .none;
                self.check_diagnostic = null;
                self.download_error = .none;
                self.check_failures = 0;
                if (self.download == null) self.download_state = .idle;
                if (self.prepared) |prepared| if (!std.mem.eql(u8, prepared.text.slice(), release.version.text.slice())) {
                    self.prepared = null;
                    if (self.install_state != .launching) self.install_state = .idle;
                };
                break :wait Limits.interval_ms;
            },
            .failed => |failure| wait: {
                std.debug.assert(failure.kind != .none);
                self.check_state = .failed;
                self.check_error = failure.kind;
                self.check_diagnostic = failure.diagnostic;
                self.check_failures +|= 1;
                break :wait if (self.check_failures <= Limits.retry_attempts)
                    Limits.retry_interval_ms
                else
                    Limits.interval_ms;
            },
        };
        if (self.automatic) self.next_check_ms = now_ms +| wait;
        return true;
    }

    pub fn engineInstall(self: *Runtime, status: EngineInstall) void {
        if (self.target.os != .macos or !self.available) return;
        self.engine_install = status.version != null;
        self.prepared = if (status.state == .ready) status.version else null;
        self.install_state = status.state;
        self.install_error = status.failure;
    }

    pub fn view(self: *const Runtime) View {
        const newer = if (self.release) |release| release.version.newerThan(self.current) else false;
        return .{
            .checkState = self.check_state,
            .checkError = self.check_error,
            .checkDiagnostic = self.check_diagnostic,
            .latestVersion = if (self.release) |*release| release.version.text.slice() else null,
            .updateAvailable = self.available and newer,
            .downloadAvailable = self.available and newer and self.release.?.download != null,
            .downloadState = self.download_state,
            .downloadError = self.download_error,
            .installAvailable = self.available and newer and (self.engine_install or self.installer() != null),
            .installState = self.install_state,
            .installError = self.install_error,
        };
    }

    fn installer(self: *const Runtime) ?Installer {
        if (self.target.os != .windows or self.installer_key == null) return null;
        return (self.release orelse return null).installer;
    }

    fn latest(self: *const Runtime, expected_version: []const u8) ?Release {
        const release = self.release orelse return null;
        if (!release.version.newerThan(self.current) or !std.mem.eql(u8, expected_version, release.version.text.slice())) return null;
        return release;
    }

    pub fn beginInstall(self: *Runtime, expected_version: []const u8) ?InstallPreparation {
        if (!self.available or self.install != null or self.install_state == .launching) return null;
        const release = self.latest(expected_version) orelse return null;
        const installer_value = self.installer() orelse return null;
        if (self.prepared != null or self.sequence == std.math.maxInt(u64)) return null;
        self.sequence += 1;
        const preparation: InstallPreparation = .{ .id = self.sequence, .version = release.version, .artifact = installer_value, .key = self.installer_key.? };
        self.install = preparation;
        self.install_state = .downloading;
        self.install_error = .none;
        return preparation;
    }

    pub fn completeInstall(self: *Runtime, id: u64, result: InstallResult) void {
        const pending = self.install orelse return;
        if (!self.available or pending.id != id) return;
        self.install = null;
        if (result == .cancelled) {
            self.install_state = .idle;
            self.install_error = .none;
            return;
        }
        const current = self.latest(pending.version.text.slice());
        self.install_error = if (current == null) .stale_version else switch (result) {
            .ready, .cancelled => .none,
            .network => .network,
            .timeout => .timeout,
            .verification_failed => .verification_failed,
            .storage => .storage,
            .unavailable => .unavailable,
        };
        if (self.install_error != .none) {
            self.install_state = .failed;
            return;
        }
        self.prepared = pending.version;
        self.install_state = .ready;
    }

    pub fn beginLaunch(self: *Runtime, expected_version: []const u8) ?Version {
        if (!self.available or self.install_state != .ready) return null;
        const prepared = self.prepared orelse return null;
        const release = self.latest(expected_version) orelse return null;
        if (!std.mem.eql(u8, prepared.text.slice(), release.version.text.slice())) return null;
        self.install_state = .launching;
        return prepared;
    }

    pub fn launchResult(self: *Runtime, started: bool) void {
        if (!self.available or self.install_state != .launching or started) return;
        self.prepared = null;
        self.install_state = .failed;
        self.install_error = .launch_failed;
    }

    pub fn beginDownload(self: *Runtime, expected_version: []const u8) ?DownloadPreparation {
        if (!self.available or self.download != null) return null;
        self.download_state = .failed;
        self.download_error = .stale_version;
        const release = self.release orelse return null;
        if (!release.version.newerThan(self.current) or !std.mem.eql(u8, expected_version, release.version.text.slice())) return null;
        self.download_error = .missing_download;
        const url = release.download orelse return null;
        self.download_error = .invalid_link;
        if (!validDownloadUrl(url.slice())) return null;
        self.download_error = .unavailable;
        if (self.sequence == std.math.maxInt(u64)) return null;
        self.sequence += 1;
        const preparation: DownloadPreparation = .{ .id = self.sequence, .version = release.version, .url = url };
        self.download = preparation;
        self.download_state = .checking;
        self.download_error = .none;
        return preparation;
    }

    /// Consumes a preflight exactly once. A returned URL authorizes only the
    /// current main-thread browser handoff, never a queued or replayed effect.
    pub fn completeDownload(self: *Runtime, id: u64, result: HeadResult) ?Url {
        const pending = self.download orelse return null;
        if (!self.available or pending.id != id) return null;
        self.download = null;
        self.download_state = .failed;
        self.download_error = .stale_version;
        const release = self.release orelse return null;
        const url = release.download orelse return null;
        if (!release.version.newerThan(self.current) or
            !std.mem.eql(u8, pending.version.text.slice(), release.version.text.slice()) or
            !std.mem.eql(u8, pending.url.slice(), url.slice())) return null;
        self.download_error = switch (result) {
            .accessible, .unsupported => .none,
            .invalid_link => .invalid_link,
            .network => .network,
            .timeout => .timeout,
        };
        if (self.download_error != .none) return null;
        // Preflight success is not a browser outcome. Keep the operation
        // pending until the synchronous handler actually accepts or fails.
        self.download_state = .checking;
        return url;
    }

    pub fn browserResult(self: *Runtime, opened: bool) void {
        if (!self.available) return;
        self.download_state = if (opened) .opened else .failed;
        self.download_error = if (opened) .none else .browser_unavailable;
    }

    pub fn cancelDownload(self: *Runtime) void {
        self.download = null;
        self.download_state = .idle;
        self.download_error = .none;
    }

    pub fn stop(self: *Runtime) void {
        self.available = false;
        self.engine_install = false;
        self.next_check_ms = null;
        self.check_id = null;
        self.check_state = .unavailable;
        self.check_error = .none;
        self.check_diagnostic = null;
        self.cancelDownload();
        self.install = null;
        self.prepared = null;
        self.install_state = .idle;
        self.install_error = .none;
    }
};

const fixture =
    \\{"version":"0.2.10","downloads":{"macos":{"arm64":"https://downloads.metask-ai.com/metawork/v0.2.10/arm.dmg?release=0.2.10","x64":"https://downloads.metask-ai.com/metawork/intel.dmg"},"windows":{"arm64":"https://downloads.metask-ai.com/metawork/arm.exe","x64":"https://downloads.metask-ai.com/metawork/x64.exe"}}}
;

test "updates compare canonical numeric versions without downgrade or prerelease" {
    try std.testing.expect((try Version.parse("0.2.10")).newerThan(try Version.parse("0.2.9")));
    try std.testing.expect(!(try Version.parse("0.2.7")).newerThan(try Version.parse("0.2.7")));
    try std.testing.expect(!(try Version.parse("0.1.99")).newerThan(try Version.parse("0.2.7")));
    for ([_][]const u8{ "", "0.2", "0.2.7.1", "00.2.7", "0.02.7", "0.2.7-beta", "0.2.7+build", "+0.2.7", "0.2.4294967296", "0.2. 7" }) |version|
        try std.testing.expectError(error.InvalidManifest, Version.parse(version));
}

test "updates manifest selects all four exact targets and preserves query bytes" {
    inline for (.{ .macos, .windows }) |os| inline for (.{ .arm64, .x64 }) |arch| {
        const target: Target = .{ .os = os, .arch = arch };
        const release = try parseManifest(std.testing.allocator, fixture, target);
        try std.testing.expectEqualStrings("0.2.10", release.version.text.slice());
        const expected = if (os == .macos) (if (arch == .arm64) "https://downloads.metask-ai.com/metawork/v0.2.10/arm.dmg?release=0.2.10" else "https://downloads.metask-ai.com/metawork/intel.dmg") else (if (arch == .arm64) "https://downloads.metask-ai.com/metawork/arm.exe" else "https://downloads.metask-ai.com/metawork/x64.exe");
        try std.testing.expectEqualStrings(expected, release.download.?.slice());
    };
}

test "updates reject malformed manifests including unknown duplicate keys and nesting" {
    const target: Target = .{ .os = .macos, .arch = .arm64 };
    for ([_][]const u8{
        "{}",                                                                    "[]",                                                     "{\"version\":7,\"downloads\":{}}",                                "{\"version\":\"0.2.8\"}",
        "{\"version\":\"0.2.8\",\"downloads\":[]}",                              "{\"version\":\"0.2.8\",\"downloads\":{\"macos\":null}}", "{\"version\":\"0.2.8\",\"downloads\":{\"macos\":{\"arm64\":7}}}", "{\"version\":\"0.2.8\",\"downloads\":{},\"extra\":1,\"extra\":2}",
        "{\"version\":\"0.2.8\",\"downloads\":{},\"extra\":[[[[[[[[[]]]]]]]]]}",
    }) |bytes| try std.testing.expectError(error.InvalidManifest, parseManifest(std.testing.allocator, bytes, target));
    const too_large = try std.testing.allocator.alloc(u8, Limits.manifest_bytes + 1);
    defer std.testing.allocator.free(too_large);
    @memset(too_large, ' ');
    try std.testing.expectError(error.InvalidManifest, parseManifest(std.testing.allocator, too_large, target));
    const release = try parseManifest(std.testing.allocator, "{\"version\":\"0.2.8\",\"downloads\":{},\"notes\":\"escaped \\\" { [\"}", target);
    try std.testing.expect(release.download == null);
}

test "updates official URL boundary rejects protocol host authority and injection" {
    try std.testing.expect(validDownloadUrl("https://downloads.metask-ai.com/a.exe?release=0.2.8"));
    for ([_][]const u8{
        "http://downloads.metask-ai.com/a",           "https://downloads.metask-ai.com.evil/a",
        "https://downloads.metask-ai.com@evil/a",     "https://user@downloads.metask-ai.com/a",
        "https://downloads.metask-ai.com:443/a",      "https://downloads.metask-ai.com/",
        "https://downloads.metask-ai.com/a#fragment", "https://downloads.metask-ai.com/a\nb",
        "https://downloads.metask-ai.com/a b",        "https://downloads.metask-ai.com/a\\b",
    }) |url| try std.testing.expect(!validDownloadUrl(url));
}

fn startedRuntime(automatic: bool) !Runtime {
    var runtime = try Runtime.init("0.2.7", .{ .os = .macos, .arch = .arm64 });
    runtime.start(1000, automatic);
    return runtime;
}

fn installFixture(runtime: *Runtime) !void {
    const id = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(40_000, id, .{ .release = try parseManifest(std.testing.allocator, fixture, runtime.target) }));
}

test "updates coalesce checks and schedule from results without persistence or retry loops" {
    var runtime = try startedRuntime(true);
    try std.testing.expect(!runtime.due(30_999));
    try std.testing.expect(runtime.due(31_000));
    const id = runtime.beginCheck().?;
    try std.testing.expect(runtime.beginCheck() == null);
    try std.testing.expect(!runtime.due(32_000)); // an attempt in flight is never due
    try std.testing.expect(runtime.completeCheck(32_000, id, .{ .failed = .{ .kind = .network } }));
    try std.testing.expectEqual(CheckState.failed, runtime.view().checkState);
    try std.testing.expect(!runtime.view().updateAvailable);
    // The failure earns its interval from the completion, never an immediate
    // re-attempt, so the schedule cannot become a retry loop.
    try std.testing.expect(!runtime.due(32_000 + Limits.retry_interval_ms - 1));
    try std.testing.expect(runtime.due(32_000 + Limits.retry_interval_ms));
    try std.testing.expect(runtime.beginCheck() != null); // explicit retry
    var manual = try startedRuntime(false);
    try std.testing.expect(!manual.due(std.math.maxInt(u64)));
    try std.testing.expect(manual.beginCheck() != null);
    const restarted = try startedRuntime(true);
    try std.testing.expect(restarted.due(31_000));
}

test "updates retry a failed check sooner for a bounded run of attempts only" {
    var runtime = try startedRuntime(true);
    var at: u64 = 31_000;
    // Every attempt in the run earns the same short interval: it never grows
    // into an unbounded backoff and never collapses into an instant retry.
    for (0..Limits.retry_attempts) |_| {
        const id = runtime.beginCheck().?;
        try std.testing.expect(runtime.completeCheck(at, id, .{ .failed = .{ .kind = .network } }));
        try std.testing.expect(!runtime.due(at));
        try std.testing.expect(!runtime.due(at + Limits.retry_interval_ms - 1));
        try std.testing.expect(runtime.due(at + Limits.retry_interval_ms));
        at += Limits.retry_interval_ms;
    }
    // The run is bounded, so a host that stays unreachable returns to the
    // ordinary interval instead of asking every few minutes forever.
    const exhausted = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(at, exhausted, .{ .failed = .{ .kind = .network } }));
    try std.testing.expect(!runtime.due(at + Limits.retry_interval_ms));
    try std.testing.expect(runtime.due(at + Limits.interval_ms));

    // A manual retry is never starved by the schedule, and one success both
    // restores the ordinary interval and refills the short-retry run.
    const recovered = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(at, recovered, .{ .release = .{ .version = try Version.parse("0.2.9"), .download = null } }));
    try std.testing.expect(!runtime.due(at + Limits.retry_interval_ms));
    try std.testing.expect(runtime.due(at + Limits.interval_ms));
    const again = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(at, again, .{ .failed = .{ .kind = .timeout } }));
    try std.testing.expect(runtime.due(at + Limits.retry_interval_ms));

    // Without automatic checks a result schedules nothing at all.
    var unattended = try startedRuntime(false);
    const once = unattended.beginCheck().?;
    try std.testing.expect(unattended.completeCheck(1000, once, .{ .failed = .{ .kind = .network } }));
    try std.testing.expect(unattended.next_check_ms == null);
    try std.testing.expect(!unattended.due(std.math.maxInt(u64)));
}

test "updates keep last confirmed release on failure and replace it on valid checks" {
    var runtime = try startedRuntime(false);
    try installFixture(&runtime);
    const id = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(50_000, id, .{ .failed = .{ .kind = .timeout } }));
    try std.testing.expect(runtime.view().updateAvailable);
    try std.testing.expectEqual(CheckError.timeout, runtime.view().checkError);
    try std.testing.expectEqualStrings("0.2.10", runtime.view().latestVersion.?);
    const retry = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(60_000, retry, .{ .release = .{ .version = try Version.parse("0.2.7"), .download = null } }));
    try std.testing.expect(!runtime.view().updateAvailable);
    try std.testing.expect(runtime.beginDownload("0.2.10") == null);
}

test "updates reject stale download intent and consume browser authorization once" {
    var runtime = try startedRuntime(false);
    try installFixture(&runtime);
    try std.testing.expect(runtime.beginDownload("0.2.9") == null);
    const pending = runtime.beginDownload("0.2.10").?;
    try std.testing.expect(runtime.beginDownload("0.2.10") == null);
    try std.testing.expect(runtime.completeDownload(pending.id + 1, .accessible) == null);
    try std.testing.expect(runtime.completeDownload(pending.id, .accessible) != null);
    try std.testing.expectEqual(DownloadState.checking, runtime.view().downloadState);
    try std.testing.expectEqual(DownloadError.none, runtime.view().downloadError);
    try std.testing.expect(runtime.completeDownload(pending.id, .accessible) == null);
    runtime.browserResult(true);
    try std.testing.expectEqual(DownloadState.opened, runtime.view().downloadState);
    try std.testing.expect(runtime.view().updateAvailable); // handoff is not installation
    const changed = runtime.beginDownload("0.2.10").?;
    const check = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(60_000, check, .{ .release = .{ .version = try Version.parse("0.2.11"), .download = null } }));
    try std.testing.expect(runtime.completeDownload(changed.id, .accessible) == null);
    try std.testing.expectEqual(DownloadError.stale_version, runtime.view().downloadError);
}

test "updates classify HEAD failures without mistaking unsupported HEAD for a dead link" {
    try std.testing.expectEqual(HeadResult.invalid_link, headResult(404));
    try std.testing.expectEqual(HeadResult.invalid_link, headResult(410));
    try std.testing.expectEqual(HeadResult.network, headResult(503));
    try std.testing.expectEqual(HeadResult.network, headResult(302));
    for ([_]u16{ 200, 204, 405, 501 }) |status| {
        var runtime = try startedRuntime(false);
        try installFixture(&runtime);
        const pending = runtime.beginDownload("0.2.10").?;
        try std.testing.expect(runtime.completeDownload(pending.id, headResult(status)) != null);
        runtime.browserResult(false);
        try std.testing.expectEqual(DownloadError.browser_unavailable, runtime.view().downloadError);
    }
    for ([_]HeadResult{ .invalid_link, .network, .timeout }) |failure| {
        var runtime = try startedRuntime(false);
        try installFixture(&runtime);
        const pending = runtime.beginDownload("0.2.10").?;
        try std.testing.expect(runtime.completeDownload(pending.id, failure) == null);
        try std.testing.expectEqual(DownloadState.failed, runtime.view().downloadState);
    }
}

test "updates disconnect and shutdown revoke pending browser effects and stale completions" {
    var runtime = try startedRuntime(true);
    try installFixture(&runtime);
    const pending = runtime.beginDownload("0.2.10").?;
    runtime.cancelDownload();
    try std.testing.expect(runtime.completeDownload(pending.id, .accessible) == null);
    const check = runtime.beginCheck().?;
    runtime.stop();
    runtime.browserResult(true);
    try std.testing.expectEqual(DownloadState.idle, runtime.view().downloadState);
    try std.testing.expect(!runtime.completeCheck(80_000, check, .{ .failed = .{ .kind = .network } }));
    try std.testing.expect(runtime.beginCheck() == null);
    try std.testing.expect(runtime.beginDownload("0.2.10") == null);
    try std.testing.expect(!runtime.due(std.math.maxInt(u64)));
}

test "updates keep the failing phase and cause of the latest attempt only" {
    try std.testing.expectEqual(Elapsed.under_1s, Elapsed.fromMilliseconds(999));
    try std.testing.expectEqual(Elapsed.under_5s, Elapsed.fromMilliseconds(1000));
    try std.testing.expectEqual(Elapsed.under_15s, Elapsed.fromMilliseconds(14_999));
    try std.testing.expectEqual(Elapsed.over_15s, Elapsed.fromMilliseconds(15_000));

    var runtime = try startedRuntime(false);
    try installFixture(&runtime);
    const failed = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(50_000, failed, .{ .failed = .{
        .kind = .network,
        .diagnostic = .{ .phase = .connect, .cause = .tls_failed, .elapsed = .under_5s },
    } }));
    try std.testing.expectEqual(CheckError.network, runtime.view().checkError);
    try std.testing.expectEqual(http.Phase.connect, runtime.view().checkDiagnostic.?.phase);
    try std.testing.expectEqual(http.Cause.tls_failed, runtime.view().checkDiagnostic.?.cause);
    try std.testing.expectEqual(Elapsed.under_5s, runtime.view().checkDiagnostic.?.elapsed);

    // A new attempt owns the evidence; the last confirmed release survives it.
    const retry = runtime.beginCheck().?;
    try std.testing.expect(runtime.view().checkDiagnostic == null);
    try std.testing.expect(runtime.view().updateAvailable);
    try std.testing.expect(runtime.completeCheck(60_000, retry, .{ .release = try parseManifest(std.testing.allocator, fixture, runtime.target) }));
    try std.testing.expect(runtime.view().checkDiagnostic == null);

    // A completed request that returned an unusable manifest has no evidence.
    const invalid = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(70_000, invalid, .{ .failed = .{ .kind = .invalid_manifest } }));
    try std.testing.expectEqual(CheckError.invalid_manifest, runtime.view().checkError);
    try std.testing.expect(runtime.view().checkDiagnostic == null);

    runtime.stop();
    try std.testing.expect(runtime.view().checkDiagnostic == null);
}

test "updates publish the failed check diagnostic without any endpoint or address" {
    var runtime = try startedRuntime(false);
    const id = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(40_000, id, .{ .failed = .{
        .kind = .network,
        .diagnostic = .{ .phase = .connect, .cause = .tls_failed, .elapsed = .under_5s },
    } }));
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, runtime.view(), .{});
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(std.mem.trim(u8, @embedFile("update_failed.fixture"), "\r\n"), json);
    for ([_][]const u8{ "://", "metask-ai", "downloads", "Authorization", "127.0.0.1", "manifest" }) |forbidden|
        try std.testing.expect(std.mem.indexOf(u8, json, forbidden) == null);
}

test "updates actual Host encoding matches the independent URL-free Renderer fixture" {
    var runtime = try startedRuntime(false);
    try installFixture(&runtime);
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, runtime.view(), .{});
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(std.mem.trim(u8, @embedFile("update.fixture"), "\r\n"), json);
}

const test_seed = [_]u8{7} ** 32;

fn signedManifest(buffer: []u8, installer_bytes: []const u8, size: u64) ![]const u8 {
    const pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(test_seed);
    const signature = try pair.sign(installer_bytes, null);
    var text: [Limits.installer_signature_text]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&text, &signature.toBytes());
    return std.fmt.bufPrint(buffer, "{{\"version\":\"0.2.10\",\"downloads\":{{}},\"installers\":{{\"windows\":{{\"x64\":{{\"url\":\"https://downloads.metask-ai.com/metawork/x64.exe\",\"size\":{d},\"signature\":\"{s}\"}}}}}}}}", .{ size, text });
}

fn windowsRuntime() !Runtime {
    var runtime = try Runtime.init("0.2.7", .{ .os = .windows, .arch = .x64 });
    runtime.installer_key = (try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(test_seed)).public_key.toBytes();
    runtime.start(1000, false);
    var buffer: [1024]u8 = undefined;
    const id = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(2000, id, .{ .release = try parseManifest(std.testing.allocator, try signedManifest(&buffer, "installer", 9), runtime.target) }));
    return runtime;
}

test "updates read signed installers for the running Windows target only and ignore them elsewhere" {
    var buffer: [1024]u8 = undefined;
    const manifest = try signedManifest(&buffer, "installer", 9);
    const windows = try parseManifest(std.testing.allocator, manifest, .{ .os = .windows, .arch = .x64 });
    try std.testing.expectEqual(@as(u64, 9), windows.installer.?.size);
    try std.testing.expectEqualStrings("https://downloads.metask-ai.com/metawork/x64.exe", windows.installer.?.url.slice());
    try std.testing.expect((try parseManifest(std.testing.allocator, manifest, .{ .os = .windows, .arch = .arm64 })).installer == null);
    try std.testing.expect((try parseManifest(std.testing.allocator, manifest, .{ .os = .macos, .arch = .x64 })).installer == null);
    const signature = "A" ** (Limits.installer_signature_text - 2) ++ "==";
    for ([_][]const u8{
        "{\"version\":\"0.2.10\",\"downloads\":{},\"installers\":[]}",
        "{\"version\":\"0.2.10\",\"downloads\":{},\"installers\":{\"windows\":7}}",
        "{\"version\":\"0.2.10\",\"downloads\":{},\"installers\":{\"windows\":{\"x64\":{\"url\":\"https://evil.test/a.exe\",\"size\":9,\"signature\":\"" ++ signature ++ "\"}}}}",
        "{\"version\":\"0.2.10\",\"downloads\":{},\"installers\":{\"windows\":{\"x64\":{\"url\":\"https://downloads.metask-ai.com/a.exe\",\"size\":0,\"signature\":\"" ++ signature ++ "\"}}}}",
        "{\"version\":\"0.2.10\",\"downloads\":{},\"installers\":{\"windows\":{\"x64\":{\"url\":\"https://downloads.metask-ai.com/a.exe\",\"size\":9,\"signature\":\"short\"}}}}",
        "{\"version\":\"0.2.10\",\"downloads\":{},\"installers\":{\"windows\":{\"x64\":{\"url\":\"https://downloads.metask-ai.com/a.exe\",\"size\":9}}}}",
        "{\"version\":\"0.2.10\",\"downloads\":{},\"installers\":{\"windows\":{\"x64\":{\"url\":\"https://downloads.metask-ai.com/a.exe\",\"size\":9,\"signature\":\"" ++ signature ++ "\",\"sha\":1}}}}",
    }) |bytes| try std.testing.expectError(error.InvalidManifest, parseManifest(std.testing.allocator, bytes, .{ .os = .windows, .arch = .x64 }));
}

test "updates Windows offers in-app installation with the shipped key and keeps browser download" {
    try std.testing.expect(installer_public_key != null);
    var runtime = try Runtime.init("0.2.7", .{ .os = .windows, .arch = .x64 });
    try std.testing.expectEqual(installer_public_key, runtime.installer_key);
    runtime.start(0, true);
    var buffer: [1024]u8 = undefined;
    const signed = try signedManifest(&buffer, "installer", 9);
    const manifest = try std.mem.replaceOwned(u8, std.testing.allocator, signed, "\"downloads\":{}", "\"downloads\":{\"windows\":{\"x64\":\"https://downloads.metask-ai.com/metawork/x64.exe\"}}");
    defer std.testing.allocator.free(manifest);
    const release = try parseManifest(std.testing.allocator, manifest, runtime.target);
    try std.testing.expect(runtime.completeCheck(1, runtime.beginCheck().?, .{ .release = release }));
    try std.testing.expect(runtime.view().installAvailable);
    try std.testing.expect(runtime.view().downloadAvailable);
    const request = runtime.beginDownload("0.2.10").?;
    try std.testing.expectEqualStrings("https://downloads.metask-ai.com/metawork/x64.exe", runtime.completeDownload(request.id, .accessible).?.slice());
}

test "updates offer in-app installation only on Windows with a provisioned key" {
    var runtime = try windowsRuntime();
    try std.testing.expect(runtime.view().installAvailable);
    runtime.installer_key = null;
    try std.testing.expect(!runtime.view().installAvailable);
    try std.testing.expect(runtime.beginInstall("0.2.10") == null);
    var macos = try startedRuntime(false);
    macos.installer_key = [_]u8{1} ** 32;
    try installFixture(&macos);
    try std.testing.expect(!macos.view().installAvailable);
    try std.testing.expect(macos.beginInstall("0.2.10") == null);
}

test "updates return a cancelled installer download to idle without an error" {
    var runtime = try windowsRuntime();
    const pending = runtime.beginInstall("0.2.10").?;
    runtime.completeInstall(pending.id, .cancelled);
    try std.testing.expectEqual(InstallState.idle, runtime.view().installState);
    try std.testing.expectEqual(InstallError.none, runtime.view().installError);
    try std.testing.expect(runtime.view().installAvailable);
    try std.testing.expect(runtime.beginLaunch("0.2.10") == null);
    try std.testing.expect(runtime.beginInstall("0.2.10") != null);
}

test "updates prepare one installer for the confirmed version and launch it once" {
    var runtime = try windowsRuntime();
    try std.testing.expect(runtime.beginInstall("0.2.9") == null);
    const pending = runtime.beginInstall("0.2.10").?;
    try std.testing.expect(runtime.beginInstall("0.2.10") == null);
    try std.testing.expectEqual(InstallState.downloading, runtime.view().installState);
    try std.testing.expect(runtime.beginLaunch("0.2.10") == null);
    runtime.completeInstall(pending.id + 1, .ready);
    try std.testing.expectEqual(InstallState.downloading, runtime.view().installState);
    runtime.completeInstall(pending.id, .ready);
    try std.testing.expectEqual(InstallState.ready, runtime.view().installState);
    try std.testing.expect(runtime.beginInstall("0.2.10") == null);
    try std.testing.expect(runtime.beginLaunch("0.2.9") == null);
    try std.testing.expectEqualStrings("0.2.10", runtime.beginLaunch("0.2.10").?.text.slice());
    try std.testing.expect(runtime.beginLaunch("0.2.10") == null);
    runtime.launchResult(false);
    try std.testing.expectEqual(InstallError.launch_failed, runtime.view().installError);
    try std.testing.expect(runtime.beginInstall("0.2.10") != null);
}

test "updates map installer failures and discard a prepared installer a newer release replaces" {
    for ([_]InstallResult{ .network, .timeout, .verification_failed, .storage }, [_]InstallError{ .network, .timeout, .verification_failed, .storage }) |result, expected| {
        var runtime = try windowsRuntime();
        const pending = runtime.beginInstall("0.2.10").?;
        runtime.completeInstall(pending.id, result);
        try std.testing.expectEqual(InstallState.failed, runtime.view().installState);
        try std.testing.expectEqual(expected, runtime.view().installError);
    }
    var runtime = try windowsRuntime();
    const pending = runtime.beginInstall("0.2.10").?;
    runtime.completeInstall(pending.id, .ready);
    const check = runtime.beginCheck().?;
    try std.testing.expect(runtime.completeCheck(3000, check, .{ .release = .{ .version = try Version.parse("0.2.11"), .download = null } }));
    try std.testing.expectEqual(InstallState.idle, runtime.view().installState);
    try std.testing.expect(runtime.beginLaunch("0.2.11") == null);
    var stale = try windowsRuntime();
    const old = stale.beginInstall("0.2.10").?;
    const newer = stale.beginCheck().?;
    try std.testing.expect(stale.completeCheck(3000, newer, .{ .release = .{ .version = try Version.parse("0.2.11"), .download = null } }));
    stale.completeInstall(old.id, .ready);
    try std.testing.expectEqual(InstallError.stale_version, stale.view().installError);
    stale.stop();
    try std.testing.expectEqual(InstallState.idle, stale.view().installState);
    try std.testing.expect(stale.beginInstall("0.2.11") == null);
}

test "updates verify an installer signed by the release signing script" {
    const manifest =
        \\{"version":"0.2.10","downloads":{},"installers":{"windows":{"x64":{"url":"https://downloads.metask-ai.com/metawork/x64.exe","size":9,"signature":"Y3FVZ+LHNPKsXhigzTSsUoY6riDTj/7QegE0xH818xiukjONZ3Bj4IBJ5pT9+m9KQs+pz7ODnO6wQkWDbBxADg=="}}}}
    ;
    const installer = (try parseManifest(std.testing.allocator, manifest, .{ .os = .windows, .arch = .x64 })).installer.?;
    var key: [32]u8 = undefined;
    try std.base64.standard.Decoder.decode(&key, "7UkoxijRwsbq6QM4kFmVYSlZJzpcY/k2NsFGFKyHN9E=");
    const Ed25519 = std.crypto.sign.Ed25519;
    try Ed25519.Signature.fromBytes(installer.signature).verify("installer", try Ed25519.PublicKey.fromBytes(key));
}
