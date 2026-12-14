//! Portable filesystem facts: entry names, temporary names, typed failure
//! facts and the Files port. Any owner may import this contract; Application
//! composes the engine that implements the port. Semantics: docs/filesystem.md.

const std = @import("std");

/// The largest name the family accepts, in UTF-8 bytes and in UTF-16 units.
pub const max_name_bytes = 255;
pub const max_prefix_bytes = 32;
pub const nonce_bytes = 8;
pub const max_temp_name_bytes = 1 + max_prefix_bytes + 1 + 2 * nonce_bytes + temp_suffix.len;
pub const max_lock_name_bytes = 1 + max_prefix_bytes + lock_suffix.len;

const temp_suffix = ".tmp";
const lock_suffix = ".lock";

/// Why `validateName` rejected a name.
pub const NameDefect = enum {
    empty,
    too_long,
    invalid_utf8,
    dot_or_dot_dot,
    separator,
    control_character,
    reserved_character,
    trailing_dot_or_space,
    reserved_device,
    short_name_alias,
};

/// One directory entry name, valid as such on both Windows and macOS. A name
/// that passes cannot address anything outside the directory handle it is
/// used with: it has no separator, is not `.` or `..`, has no colon (drive
/// relative names and alternate data streams) and cannot be rewritten by
/// Win32 name normalisation.
pub fn validateName(name: []const u8) ?NameDefect {
    if (name.len == 0) return .empty;
    if (name.len > max_name_bytes) return .too_long;
    if (!std.unicode.utf8ValidateSlice(name)) return .invalid_utf8;
    const units = std.unicode.calcUtf16LeLen(name) catch return .invalid_utf8;
    if (units > max_name_bytes) return .too_long;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return .dot_or_dot_dot;
    for (name) |byte| switch (byte) {
        '/', '\\' => return .separator,
        0...0x1f, 0x7f => return .control_character,
        '<', '>', ':', '"', '|', '?', '*' => return .reserved_character,
        else => {},
    };
    switch (name[name.len - 1]) {
        '.', ' ' => return .trailing_dot_or_space,
        else => {},
    }
    // Windows treats `NUL.txt` and `NUL.tar.gz` as NUL: compare the part
    // before the first dot, without trailing spaces.
    const stem = std.mem.trimEnd(u8, name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len], " ");
    if (reservedDevice(stem)) return .reserved_device;
    // On a volume that generates 8.3 names, `ABCDEF~1` can be another
    // entry's short name.
    for (stem, 0..) |byte, index| {
        if (byte == '~' and index + 1 < stem.len and std.ascii.isDigit(stem[index + 1]))
            return .short_name_alias;
    }
    return null;
}

fn reservedDevice(stem: []const u8) bool {
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL" }) |device| {
        if (std.ascii.eqlIgnoreCase(stem, device)) return true;
    }
    for ([_][]const u8{ "COM", "LPT" }) |device| {
        if (stem.len < device.len or !std.ascii.eqlIgnoreCase(stem[0..device.len], device)) continue;
        const suffix = stem[device.len..];
        // Microsoft reserves 1-9 and the superscript digits; 0 is kept out
        // as well, conservatively.
        if (suffix.len == 1 and std.ascii.isDigit(suffix[0])) return true;
        for ([_][]const u8{ "\u{b9}", "\u{b2}", "\u{b3}" }) |superscript| {
            if (std.mem.eql(u8, suffix, superscript)) return true;
        }
    }
    return false;
}

pub fn validPrefix(text: []const u8) bool {
    if (text.len == 0 or text.len > max_prefix_bytes) return false;
    for (text) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

/// The owner-chosen part of the family's temporary names. It has no dot, so
/// a temporary name splits one way only.
pub const Prefix = struct {
    bytes: [max_prefix_bytes]u8,
    len: u8,

    pub fn init(comptime text: []const u8) Prefix {
        comptime if (!validPrefix(text)) @compileError("fs prefix must be 1-32 bytes of [a-z0-9-]");
        return parse(text).?;
    }

    pub fn parse(text: []const u8) ?Prefix {
        if (!validPrefix(text)) return null;
        var prefix: Prefix = .{ .bytes = undefined, .len = @intCast(text.len) };
        @memcpy(prefix.bytes[0..text.len], text);
        return prefix;
    }

    pub fn slice(self: *const Prefix) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const TempName = struct {
    bytes: [max_temp_name_bytes]u8,
    len: u8,

    pub fn slice(self: *const TempName) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// `.<prefix>.<16 lowercase hex>.tmp`
pub fn tempName(prefix: Prefix, nonce: [nonce_bytes]u8) TempName {
    var name: TempName = .{ .bytes = undefined, .len = 0 };
    const hex = std.fmt.bytesToHex(nonce, .lower);
    const written = std.fmt.bufPrint(&name.bytes, ".{s}.{s}" ++ temp_suffix, .{ prefix.slice(), &hex }) catch unreachable;
    name.len = @intCast(written.len);
    return name;
}

/// Whether `name` is exactly a temporary name of this prefix.
pub fn isTempName(prefix: Prefix, name: []const u8) bool {
    const stem = prefix.slice();
    if (name.len != 1 + stem.len + 1 + 2 * nonce_bytes + temp_suffix.len) return false;
    if (name[0] != '.' or !std.mem.eql(u8, name[1 .. 1 + stem.len], stem) or name[1 + stem.len] != '.') return false;
    if (!std.mem.endsWith(u8, name, temp_suffix)) return false;
    for (name[2 + stem.len .. name.len - temp_suffix.len]) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

pub const LockName = struct {
    bytes: [max_lock_name_bytes]u8,
    len: u8,

    pub fn slice(self: *const LockName) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// `.<prefix>.lock`: the permanent, empty file a directory lock holds. It
/// never matches the temporary name of any prefix.
pub fn lockName(prefix: Prefix) LockName {
    var name: LockName = .{ .bytes = undefined, .len = 0 };
    const written = std.fmt.bufPrint(&name.bytes, ".{s}" ++ lock_suffix, .{prefix.slice()}) catch unreachable;
    name.len = @intCast(written.len);
    return name;
}

pub const Error = error{
    InvalidName,
    AlreadyExists,
    NotFound,
    WrongKind,
    NotEmpty,
    InUse,
    Busy,
    HeldByThisProcess,
    Unsupported,
    AccessDenied,
    NoSpace,
    CrossDevice,
    Cancelled,
    Closed,
    Failed,
    OutcomeUnknown,
};

/// The data projection of `Error`, so an owner can store or publish why a
/// call failed without naming the engine.
pub const Cause = enum {
    invalid_name,
    already_exists,
    not_found,
    wrong_kind,
    not_empty,
    in_use,
    busy,
    held_by_this_process,
    unsupported,
    access_denied,
    no_space,
    cross_device,
    cancelled,
    closed,
    failed,
    outcome_unknown,
};

pub fn causeOf(err: Error) Cause {
    return switch (err) {
        error.InvalidName => .invalid_name,
        error.AlreadyExists => .already_exists,
        error.NotFound => .not_found,
        error.WrongKind => .wrong_kind,
        error.NotEmpty => .not_empty,
        error.InUse => .in_use,
        error.Busy => .busy,
        error.HeldByThisProcess => .held_by_this_process,
        error.Unsupported => .unsupported,
        error.AccessDenied => .access_denied,
        error.NoSpace => .no_space,
        error.CrossDevice => .cross_device,
        error.Cancelled => .cancelled,
        error.Closed => .closed,
        error.Failed => .failed,
        error.OutcomeUnknown => .outcome_unknown,
    };
}

pub const Op = enum { replace, create, stage, commit, discard, move, ensure_dir, remove, flush, sweep, open_file, open_dir, lock, unlock };

/// Where a call stopped.
pub const Step = enum { admit, validate, create_temp, write, flush, preflight, rename, create_dir, delete, sync_parent, cleanup, open, lock };

/// Whether the namespace may differ from before the call. Every failure
/// except `OutcomeUnknown` leaves it unchanged, apart from a temporary file
/// that cleanup could not remove.
pub const Change = enum { unchanged, unknown };

/// A failed call's typed facts: never a path, a name or file content.
pub const Diagnostic = struct {
    op: Op,
    step: Step,
    cause: Cause,
    change: Change,
};

comptime {
    for (@typeInfo(Diagnostic).@"struct".fields) |field| switch (@typeInfo(field.type)) {
        .@"enum" => {},
        else => @compileError("Diagnostic fields must be typed facts, never text"),
    };
    // Error and Cause are one bijection.
    const errors = @typeInfo(Error).error_set.?;
    if (errors.len != @typeInfo(Cause).@"enum".fields.len) @compileError("Error and Cause must match");
}

pub const Mode = enum { replace, exclusive };

pub const OpenFileOptions = struct {
    mode: std.Io.Dir.OpenFileOptions.Mode = .read_only,
};

pub const OpenDirOptions = struct {
    iterate: bool = false,
};

pub const Sweep = struct {
    removed: u32 = 0,
    failed: u32 = 0,
    unreadable: bool = false,
};

/// A temporary file the caller writes and then commits or discards. The
/// handles belong to the caller between `stage` and `commit`/`discard`; this
/// contract only describes them.
pub const Staged = struct {
    file: std.Io.File,
    dir: std.Io.Dir,
    name: TempName,
};

/// A held directory lock. The engine owns the lock file's handle; the token
/// names it until `unlock`, and a stale token unlocks nothing.
pub const Lock = struct {
    slot: u16,
    generation: u32,
};

/// The filesystem port. The engine implements it and Application injects it.
pub const Files = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        replace: *const fn (*anyopaque, std.Io, std.Io.Dir, []const u8, Prefix, []const u8, ?*Diagnostic) Error!void,
        create: *const fn (*anyopaque, std.Io, std.Io.Dir, []const u8, Prefix, []const u8, ?*Diagnostic) Error!void,
        stage: *const fn (*anyopaque, std.Io, std.Io.Dir, Prefix, ?*Diagnostic) Error!Staged,
        commit: *const fn (*anyopaque, std.Io, *Staged, []const u8, Mode, ?*Diagnostic) Error!void,
        discard: *const fn (*anyopaque, std.Io, *Staged) void,
        move: *const fn (*anyopaque, std.Io, std.Io.Dir, []const u8, std.Io.Dir, []const u8, Mode, ?*Diagnostic) Error!void,
        ensure_dir: *const fn (*anyopaque, std.Io, std.Io.Dir, []const u8, ?*Diagnostic) Error!std.Io.Dir,
        remove: *const fn (*anyopaque, std.Io, std.Io.Dir, []const u8, ?*Diagnostic) Error!void,
        flush: *const fn (*anyopaque, std.Io, std.Io.File, ?*Diagnostic) Error!void,
        sweep: *const fn (*anyopaque, std.Io, std.Io.Dir, Prefix) Sweep,
        open_file: *const fn (*anyopaque, std.Io, std.Io.Dir, []const u8, OpenFileOptions, ?*Diagnostic) Error!std.Io.File,
        open_dir: *const fn (*anyopaque, std.Io, std.Io.Dir, []const u8, OpenDirOptions, ?*Diagnostic) Error!std.Io.Dir,
        lock: *const fn (*anyopaque, std.Io, std.Io.Dir, Prefix, ?*Diagnostic) Error!Lock,
        unlock: *const fn (*anyopaque, std.Io, Lock) void,
    };

    /// Durably and atomically replaces `name` with `bytes`.
    pub fn replace(self: Files, io: std.Io, dir: std.Io.Dir, name: []const u8, prefix: Prefix, bytes: []const u8, diagnostic: ?*Diagnostic) Error!void {
        return self.vtable.replace(self.context, io, dir, name, prefix, bytes, diagnostic);
    }

    /// Durably publishes `name` with `bytes`; fails if anything is there.
    pub fn create(self: Files, io: std.Io, dir: std.Io.Dir, name: []const u8, prefix: Prefix, bytes: []const u8, diagnostic: ?*Diagnostic) Error!void {
        return self.vtable.create(self.context, io, dir, name, prefix, bytes, diagnostic);
    }

    pub fn stage(self: Files, io: std.Io, dir: std.Io.Dir, prefix: Prefix, diagnostic: ?*Diagnostic) Error!Staged {
        return self.vtable.stage(self.context, io, dir, prefix, diagnostic);
    }

    /// Always consumes the staged file, whether or not it succeeds.
    pub fn commit(self: Files, io: std.Io, staged: *Staged, name: []const u8, mode: Mode, diagnostic: ?*Diagnostic) Error!void {
        return self.vtable.commit(self.context, io, staged, name, mode, diagnostic);
    }

    pub fn discard(self: Files, io: std.Io, staged: *Staged) void {
        self.vtable.discard(self.context, io, staged);
    }

    /// Renames one entry without following links or copying.
    pub fn move(self: Files, io: std.Io, from_dir: std.Io.Dir, from: []const u8, to_dir: std.Io.Dir, to: []const u8, mode: Mode, diagnostic: ?*Diagnostic) Error!void {
        return self.vtable.move(self.context, io, from_dir, from, to_dir, to, mode, diagnostic);
    }

    pub fn ensureDir(self: Files, io: std.Io, parent: std.Io.Dir, name: []const u8, diagnostic: ?*Diagnostic) Error!std.Io.Dir {
        return self.vtable.ensure_dir(self.context, io, parent, name, diagnostic);
    }

    pub fn remove(self: Files, io: std.Io, dir: std.Io.Dir, name: []const u8, diagnostic: ?*Diagnostic) Error!void {
        return self.vtable.remove(self.context, io, dir, name, diagnostic);
    }

    pub fn flush(self: Files, io: std.Io, file: std.Io.File, diagnostic: ?*Diagnostic) Error!void {
        return self.vtable.flush(self.context, io, file, diagnostic);
    }

    pub fn sweep(self: Files, io: std.Io, dir: std.Io.Dir, prefix: Prefix) Sweep {
        return self.vtable.sweep(self.context, io, dir, prefix);
    }

    pub fn openFile(self: Files, io: std.Io, dir: std.Io.Dir, name: []const u8, options: OpenFileOptions, diagnostic: ?*Diagnostic) Error!std.Io.File {
        return self.vtable.open_file(self.context, io, dir, name, options, diagnostic);
    }

    pub fn openDir(self: Files, io: std.Io, dir: std.Io.Dir, name: []const u8, options: OpenDirOptions, diagnostic: ?*Diagnostic) Error!std.Io.Dir {
        return self.vtable.open_dir(self.context, io, dir, name, options, diagnostic);
    }

    /// Takes the directory's lock for `prefix` once, without waiting:
    /// `Busy` while another process holds it, `HeldByThisProcess` while
    /// this engine does. The lock file is created when missing and never
    /// deleted.
    pub fn lock(self: Files, io: std.Io, dir: std.Io.Dir, prefix: Prefix, diagnostic: ?*Diagnostic) Error!Lock {
        return self.vtable.lock(self.context, io, dir, prefix, diagnostic);
    }

    /// Unlocks explicitly, then closes the lock file. Never refused.
    pub fn unlock(self: Files, io: std.Io, held: Lock) void {
        self.vtable.unlock(self.context, io, held);
    }
};

test "names accepted on both platforms" {
    for ([_][]const u8{
        "a",
        "models.json",
        ".checkpoint.0123456789abcdef.tmp",
        ".registry.lock",
        "CONSOLE",
        "COM10",
        "LPT",
        ".con",
        "a~b",
        "x~",
        "中文名.txt",
        "a" ** 255,
        "é" ** 127,
    }) |name| try std.testing.expectEqual(@as(?NameDefect, null), validateName(name));
}

test "names rejected at each boundary" {
    const cases = [_]struct { []const u8, NameDefect }{
        .{ "", .empty },
        .{ "a" ** 256, .too_long },
        .{ "é" ** 128, .too_long },
        .{ "\xff", .invalid_utf8 },
        .{ "\xc3", .invalid_utf8 },
        .{ ".", .dot_or_dot_dot },
        .{ "..", .dot_or_dot_dot },
        .{ "a/b", .separator },
        .{ "a\\b", .separator },
        .{ "a\x00b", .control_character },
        .{ "a\x1fb", .control_character },
        .{ "a\x7fb", .control_character },
        .{ "a:b", .reserved_character },
        .{ "C:x", .reserved_character },
        .{ "a<b", .reserved_character },
        .{ "a>b", .reserved_character },
        .{ "a\"b", .reserved_character },
        .{ "a|b", .reserved_character },
        .{ "a?b", .reserved_character },
        .{ "a*b", .reserved_character },
        .{ "a.", .trailing_dot_or_space },
        .{ "a ", .trailing_dot_or_space },
        .{ "CON", .reserved_device },
        .{ "con.txt", .reserved_device },
        .{ "NUL.tar.gz", .reserved_device },
        .{ "Aux", .reserved_device },
        .{ "prn.log", .reserved_device },
        .{ "COM1", .reserved_device },
        .{ "com0", .reserved_device },
        .{ "LPT9.log", .reserved_device },
        .{ "COM\u{b9}", .reserved_device },
        .{ "lpt\u{b3}.txt", .reserved_device },
        .{ "NUL .txt", .reserved_device },
        .{ "ABCDEF~1.TMP", .short_name_alias },
        .{ "x~9", .short_name_alias },
    };
    for (cases) |case| try std.testing.expectEqual(@as(?NameDefect, case[1]), validateName(case[0]));
}

test "prefixes are short lowercase tokens without dots" {
    try std.testing.expect(Prefix.parse("checkpoint") != null);
    try std.testing.expect(Prefix.parse("file-change-2") != null);
    try std.testing.expect(Prefix.parse("a" ** 32) != null);
    for ([_][]const u8{ "", "a" ** 33, "a.b", "Models", "a_b", "a b" }) |text|
        try std.testing.expectEqual(@as(?Prefix, null), Prefix.parse(text));
    try std.testing.expectEqualStrings("models", Prefix.init("models").slice());
}

test "temporary names round-trip only in their exact form" {
    const prefix = Prefix.init("p");
    const name = tempName(prefix, .{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef });
    try std.testing.expectEqualStrings(".p.0123456789abcdef.tmp", name.slice());
    try std.testing.expect(isTempName(prefix, name.slice()));
    try std.testing.expectEqual(@as(?NameDefect, null), validateName(name.slice()));
    const longest = tempName(Prefix.init("a" ** 32), @splat(0xff));
    try std.testing.expectEqual(@as(usize, max_temp_name_bytes), longest.slice().len);
    for ([_][]const u8{
        ".p.0123456789ABCDEF.tmp",
        ".p.0123456789abcde.tmp",
        ".p.0123456789abcdef0.tmp",
        ".q.0123456789abcdef.tmp",
        ".pp.0123456789abcdef.tmp",
        "p.0123456789abcdef.tmp",
        ".p.0123456789abcdef.tmp.bak",
        ".p.recovery.0123456789abcdef.tmp",
        ".p.0123456789abcdef.TMP",
        ".p.lock",
        ".p_0123456789abcdef.tmp",
    }) |other| try std.testing.expect(!isTempName(prefix, other));
}

test "lock names are valid entry names and never temporary names" {
    const prefix = Prefix.init("registry");
    const name = lockName(prefix);
    try std.testing.expectEqualStrings(".registry.lock", name.slice());
    try std.testing.expectEqual(@as(?NameDefect, null), validateName(name.slice()));
    try std.testing.expect(!isTempName(prefix, name.slice()));
    const longest = lockName(Prefix.init("a" ** 32));
    try std.testing.expectEqual(@as(usize, max_lock_name_bytes), longest.slice().len);
}

test "every error has exactly one cause" {
    var seen: [@typeInfo(Cause).@"enum".fields.len]bool = @splat(false);
    inline for (@typeInfo(Error).error_set.?) |field| {
        const cause = causeOf(@field(Error, field.name));
        try std.testing.expect(!seen[@intFromEnum(cause)]);
        seen[@intFromEnum(cause)] = true;
    }
    for (seen) |hit| try std.testing.expect(hit);
}
