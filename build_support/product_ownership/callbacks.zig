//! G3 synthetic violations: one transactional callback written the ways a
//! name pattern misses. scripts/product-ownership.test.mjs registers
//! `RunNotifier` as the only capability and expects every other function type
//! reported.

const Runtime = struct {
    hooks: Hooks,

    /// 1. Passed as a parameter, never stored in a field.
    pub fn advanceQueue(self: *Runtime, admit: *const fn (*anyopaque, u64) bool) void { // G3 violation
        _ = self;
        _ = admit;
    }

    /// 2. A local type inside a function body.
    pub fn localType(self: *Runtime) void {
        const Local = struct { commit: *const fn (*anyopaque) void }; // G3 violation
        _ = Local;
        _ = self;
    }
};

/// 3. A field whose name does not end in `_fn`.
const Hooks = struct {
    context: *anyopaque,
    admit: *const fn (*anyopaque, u64) bool, // G3 violation
    restart: Restart,
};

/// 4. Hidden behind a type alias.
const Restart = *const fn (*anyopaque, u64) void; // G3 violation

/// Allowed: a registered capability.
pub const RunNotifier = struct {
    context: ?*anyopaque = null,
    notify_fn: *const fn (?*anyopaque) bool,
};

/// 5. A container one of whose fields is registered: the others still
/// count.
pub const Release = struct {
    context: *anyopaque,
    release_bytes_fn: *const fn (*anyopaque, usize) void,
    retire_fn: *const fn (*anyopaque, []const u8) void, // G3 violation
};

/// Allowed: test support written behind `builtin.is_test`.
const Observer = if (@import("builtin").is_test) struct { observe_fn: *const fn () void } else struct {};

test "a callback inside a test harness is not production code" {
    const Harness = struct { run_fn: *const fn () void };
    _ = Harness;
    _ = Observer;
}
