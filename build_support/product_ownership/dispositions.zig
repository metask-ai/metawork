//! G7 synthetic violation: a disposition table that hides new outcomes in an
//! `else` prong.

const Outcome = enum { committed, failed, outcome_unknown, writer_busy };
const Disposition = enum { done, wait, fail };

// guard: disposition
fn disposeLoosely(outcome: Outcome) Disposition {
    return switch (outcome) {
        .committed => .done,
        .writer_busy => .wait,
        else => .fail, // G7 violation
    };
}

// guard: disposition
fn dispose(outcome: Outcome) Disposition {
    return switch (outcome) {
        .committed => .done,
        .writer_busy, .outcome_unknown => .wait,
        .failed => .fail,
    };
}

/// A doc comment above the marker hides nothing.
// guard: disposition
fn disposeBelowDoc(outcome: Outcome) Disposition {
    return switch (outcome) {
        .committed => .done,
        else => .fail, // G7 violation
    };
}

// guard: disposition
/// Nor does one below it.
fn disposeAboveDoc(outcome: Outcome) Disposition {
    return switch (outcome) {
        .committed => .done,
        else => .wait, // G7 violation
    };
}

/// Not a disposition: an `else` here is someone else's business.
fn label(outcome: Outcome) []const u8 {
    return switch (outcome) {
        .committed => "committed",
        else => "other",
    };
}

test {
    _ = disposeLoosely;
    _ = dispose;
    _ = disposeBelowDoc;
    _ = disposeAboveDoc;
    _ = label;
}
