//! Long-term transition item 「历史中的旧成果形状」
//! (docs/transition-compatibility.md#历史中的旧成果形状). It has no deletion
//! condition: history of that age stays readable for as long as it exists.
//!
//! Before outputs were one record, history held them in two other shapes: a
//! delivery or user addition with exactly five keys and no kind or place, and
//! a Host generation's marker on its Tool's file reference. Both read as the
//! one record they now are; nothing is ever written in them. Product Task
//! persistence reads through here and nowhere else.
const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_state = @import("product_task_state");
const persistence = @import("persistence.zig");

/// A delivery or user addition recorded before outputs had kinds and places:
/// exactly these five keys. Read strictly, never written.
pub const Delivery = struct {
    id: []const u8,
    locator: []const u8,
    size_bytes: u64,
    sha256: []const u8,
    redacted: bool,
};

/// Reads each image or video a Host tool saved, marked on its Tool's file
/// reference, as an output of the Run: of the marker's kind, at the
/// reference's place, with no bytes to check against. Its identity derives
/// from where it was recorded, so every reading gives the same one. A path the
/// Run already holds is not read twice; a scrubbed Tool record's path may no
/// longer name the file, so it reads hidden. The reference itself stays.
pub fn appendGenerated(
    projection: persistence.RestoreProjection,
    task_id: u64,
    wire: persistence.RunWire,
    outputs: *std.ArrayList(task_state.OutputRecord),
) persistence.RestoreError!void {
    for (wire.tools) |tool| {
        const refs = tool.file_refs orelse continue;
        for (refs, 0..) |reference, index| {
            const kind: task_state.OutputKind = if (reference.isGeneratedVideo()) .video else if (reference.generated_image) .image else continue;
            if (!std.mem.eql(u8, reference.locator_kind, "workspace_path") or reference.locator.len == 0) continue;
            const redacted = tool.redacted or !std.mem.eql(u8, reference.display_path, reference.locator);
            if (!redacted) {
                const held = for (outputs.items) |existing| {
                    if (!existing.redacted and std.mem.eql(u8, existing.locator, reference.locator)) break true;
                } else false;
                if (held) continue;
            }
            if (outputs.items.len >= agent.max_outputs_per_run) return error.TaskStoreCorrupt;
            const shown = if (redacted) "" else reference.locator;
            const locator = try projection.copy(shown, agent.OutputReceipt.max_path_bytes);
            errdefer projection.free(locator);
            try outputs.append(projection.allocator, .{
                .id = generatedId(task_id, wire.id, tool.id, index),
                .locator = locator,
                .kind = kind,
                .anchor = reference.presentation_anchor,
                .digest = null,
                .redacted = redacted or !std.mem.eql(u8, locator, shown),
            });
        }
    }
}

/// The first 16 bytes of a digest of where the reference was recorded,
/// hashed again while they are zero.
fn generatedId(task_id: u64, run_id: u64, tool_id: []const u8, index: usize) [16]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("metawork.generated-output.v1");
    var number: [8]u8 = undefined;
    std.mem.writeInt(u64, &number, task_id, .little);
    hash.update(&number);
    std.mem.writeInt(u64, &number, run_id, .little);
    hash.update(&number);
    std.mem.writeInt(u64, &number, tool_id.len, .little);
    hash.update(&number);
    hash.update(tool_id);
    std.mem.writeInt(u64, &number, index, .little);
    hash.update(&number);
    var digest = hash.finalResult();
    while (std.mem.allEqual(u8, digest[0..16], 0)) std.crypto.hash.sha2.Sha256.hash(&digest, &digest, .{});
    return digest[0..16].*;
}

test "a generated output's identity is the same at every reading and never zero" {
    const first = generatedId(3, 7, "call-1", 0);
    try std.testing.expectEqualSlices(u8, &first, &generatedId(3, 7, "call-1", 0));
    try std.testing.expect(!std.mem.eql(u8, &first, &generatedId(3, 7, "call-1", 1)));
    try std.testing.expect(!std.mem.eql(u8, &first, &generatedId(3, 8, "call-1", 0)));
    try std.testing.expect(!std.mem.allEqual(u8, &first, 0));
}
