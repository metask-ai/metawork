//! The client numbers Application assigns to each owner of a Files port
//! from its one fs engine (docs/filesystem.md). Foundation names no owner;
//! the engine's statistics are kept per number, so a number is never reused
//! for another owner.

const fs_engine = @import("metawork_fs_engine");

pub const Client = enum(fs_engine.Client) {
    settings = 0,
    drafts = 1,
    identity_migration = 2,
    // 3 published the archived Office Skills; retired with them, not reused.
    // 4 set MCP's damaged files aside; that is config_recovery's now.
    memory = 5,
    web_sites = 6,
    outputs = 7,
    config_recovery = 8,
};

comptime {
    for (@typeInfo(Client).@"enum".fields) |field|
        if (field.value >= fs_engine.max_clients) @compileError("fs client numbers must stay below the engine's max_clients");
}
