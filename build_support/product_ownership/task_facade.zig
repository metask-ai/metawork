//! G1 synthetic violation: the Task facade starts exporting an internal
//! module. scripts/product-ownership.test.mjs registers only `Runtime` and
//! `SendInputResult` and expects `internal` reported.

const runtime = struct {
    pub const Runtime = struct {};
    pub const SendInputResult = enum { accepted };
};

pub const Runtime = runtime.Runtime;
pub const SendInputResult = runtime.SendInputResult;
pub const internal = runtime;
