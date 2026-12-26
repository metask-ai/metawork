//! The client numbers Application assigns to each owner of a Files port
//! from its one fs engine (docs/filesystem.md). Foundation names no owner;
//! the engine's statistics are kept per number, so a number is never reused
//! for another owner.

const fs_engine = @import("metawork_fs_engine");

pub const Client = enum(fs_engine.Client) {
    // 0 wrote settings.json and 6 web-sites.json: config_files writes every
    // configuration file now. Neither is reused.
    drafts = 1,
    identity_migration = 2,
    // 3 published the archived Office Skills; retired with them, not reused.
    // 4 set MCP's damaged files aside; that is config_files's now.
    memory = 5,
    // 7 kept 0.3.11's copies of delivered files; retired with them.
    config_files = 8,
    /// Makes the directory the message cache is in.
    message_cache = 9,
    previews = 10,
};

comptime {
    for (@typeInfo(Client).@"enum".fields) |field|
        if (field.value >= fs_engine.max_clients) @compileError("fs client numbers must stay below the engine's max_clients");
}
