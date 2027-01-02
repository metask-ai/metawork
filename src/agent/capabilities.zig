//! MetaWork's productized Agent capability definition.
//!
//! AgentCore owns the general-purpose capability superset. This module owns
//! MetaWork's narrower Agent capability surface. Built-in tool selection and
//! widening remain private to Agent and cannot vary per Session.

const std = @import("std");
const sdk = @import("metask_agentcore");
const generate_image = @import("generate_image.zig");
const generate_video = @import("generate_video.zig");
const generate_audio = @import("generate_audio.zig");
const present_files = @import("agent_present_files");
const mcp_manage = @import("mcp_manage.zig");
const scheduled_tasks = @import("scheduled_tasks.zig");
const separate_task = @import("separate_task.zig");
const manage_memory = @import("manage_memory.zig");
const search_knowledge = @import("search_knowledge.zig");

/// Trusted effects for the fixed Host tool, independent of model arguments.
/// A same-named MCP or built-in tool does not inherit this description.
pub fn hostToolPermissionContext(namespace: sdk.protocol.PermissionToolNamespace, name: []const u8) ?[]const u8 {
    if (namespace != .host) return null;
    const office = @import("read_office.zig");
    if (std.mem.eql(u8, name, office.name)) return office.description;
    const vision = @import("view_image.zig");
    if (std.mem.eql(u8, name, vision.name)) return vision.description;
    if (std.mem.eql(u8, name, generate_image.name)) return generate_image.description;
    if (std.mem.eql(u8, name, generate_video.name)) return generate_video.description;
    if (std.mem.eql(u8, name, generate_audio.name)) return generate_audio.description;
    if (std.mem.eql(u8, name, present_files.name)) return present_files.description;
    if (std.mem.eql(u8, name, mcp_manage.name)) return mcp_manage.description;
    if (std.mem.eql(u8, name, scheduled_tasks.name)) return scheduled_tasks.description;
    if (std.mem.eql(u8, name, separate_task.name)) return separate_task.description;
    if (std.mem.eql(u8, name, manage_memory.name)) return manage_memory.description;
    if (std.mem.eql(u8, name, search_knowledge.name)) return search_knowledge.description;
    return null;
}

/// The tools Core adds to a Session's own when it can: naming one a
/// Session lacks adds nothing, since run constraints only narrow.
pub const core_added_tools = [_][]const u8{ "ReadArtifact", "Skill", "ToolSearch", "CallTool" };

/// The Host tools a Run may lack: without memory, ManageMemory; without a
/// space to search, SearchKnowledge.
pub const LeftOut = struct { memory: bool, knowledge: bool };

/// The run constraints of a Run that lacks some of these, as Core reads them:
/// `{"allowed_tools":[...]}`, a complete list naming every tool the Session
/// can offer but those. That is the built-ins, `host_tools` (the
/// Host tools every Session selects), the tools Core adds itself and
/// `mcp_tools`, the MCP tools the Session's describe reports.
pub fn writeWithout(writer: *std.Io.Writer, left_out: LeftOut, host_tools: []const []const u8, mcp_tools: []const sdk.protocol.SessionMcpTool) std.Io.Writer.Error!void {
    try writer.writeAll("{\"allowed_tools\":[");
    var first = true;
    for (builtins) |tool| try writeAllowed(writer, left_out, wireName(tool), &first);
    for (host_tools) |name| try writeAllowed(writer, left_out, name, &first);
    for (core_added_tools) |name| try writeAllowed(writer, left_out, name, &first);
    for (mcp_tools) |tool| try writeAllowed(writer, left_out, tool.model_name, &first);
    try writer.writeAll("]}");
}

fn writeAllowed(writer: *std.Io.Writer, left_out: LeftOut, name: []const u8, first: *bool) std.Io.Writer.Error!void {
    if (left_out.memory and std.mem.eql(u8, name, manage_memory.name)) return;
    if (left_out.knowledge and std.mem.eql(u8, name, search_knowledge.name)) return;
    if (!first.*) try writer.writeByte(',');
    first.* = false;
    try std.json.Stringify.value(name, .{}, writer);
}

pub const Builtin = enum {
    read,
    write,
    edit,
    glob,
    grep,
    bash,
    bash_output,
    kill_shell,
    web_search,
    web_fetch,
};

pub const builtins = [_]Builtin{
    .read,
    .write,
    .edit,
    .glob,
    .grep,
    .bash,
    .bash_output,
    .kill_shell,
    .web_search,
    .web_fetch,
};

pub fn wireName(value: Builtin) []const u8 {
    return switch (value) {
        .read => "Read",
        .write => "Write",
        .edit => "Edit",
        .glob => "Glob",
        .grep => "Grep",
        .bash => "Bash",
        .bash_output => "BashOutput",
        .kill_shell => "KillShell",
        .web_search => "WebSearch",
        .web_fetch => "WebFetch",
    };
}

pub fn allowsUiRequest(request: sdk.UiRequest) bool {
    return switch (request) {
        .permission => true,
        .ask_question => false,
    };
}
