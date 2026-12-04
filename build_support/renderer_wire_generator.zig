//! Emits only the existing public wire structures selected below.
const std = @import("std");
const snapshot = @import("snapshot_contract");
const task_view = @import("task_view_contract");
const update = @import("product_update");
const inbox = @import("product_inbox");
const renderer_errors = @import("renderer_errors");
const location_type = @FieldType(@import("metawork_log_contract").RendererLocation, "file");
const generated_header = "// Generated from Host wire types. Do not edit.\n";

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 1) {
        try emitWire(&output.interface, false);
    } else if (args.len == 2 and std.mem.eql(u8, args[1], "--modules")) {
        var wire: std.Io.Writer.Allocating = .init(arena);
        var locations: std.Io.Writer.Allocating = .init(arena);
        try emitWire(&wire.writer, true);
        try locations.writer.writeAll(generated_header);
        try emitEnumValues(location_type, "rendererLocationFiles", &locations.writer);
        try std.json.Stringify.value(.{ .wire = wire.written(), .locations = locations.written() }, .{}, &output.interface);
    } else return error.InvalidArguments;
    try output.interface.flush();
}

fn emitWire(writer: *std.Io.Writer, shared_locations: bool) !void {
    try writer.writeAll(generated_header);
    try writer.writeAll("import { object, stringValue, booleanValue, arrayValue, positiveWireId, positiveU64WireId, u64WireInteger, positiveNumber, enumValue } from './wire-codec.ts';\n");
    try writer.print("export const maxSnapshotBytes = {d};\nexport const maxSnapshotChunkBytes = {d};\n", .{ snapshot.max_snapshot_bytes, snapshot.chunk_bytes });
    try writer.print("export const maxSnapshotPreparationSteps = {d};\n", .{snapshot.max_preparation_steps});
    if (shared_locations)
        try writer.writeAll("export { rendererLocationFiles } from '../../generated-renderer-locations.ts';\n")
    else
        try emitEnumValues(location_type, "rendererLocationFiles", writer);
    try emitEnumValues(renderer_errors.Kind, "rendererErrorKinds", writer);
    try emitRendererErrorNames(false, "rendererStandardErrorNames", writer);
    try emitRendererErrorNames(true, "rendererOwnedErrorNames", writer);
    try emitEnumValues(task_view.ApprovalFailureReason, "approvalFailureReasons", writer);
    try emit(snapshot.SnapshotPreparing, "SnapshotPreparing", writer);
    try emit(snapshot.SnapshotDescriptor, "SnapshotDescriptor", writer);
    try emit(task_view.ApprovalResult, "TaskApprovalResultWire", writer);
    try emit(update.View, "UpdateViewWire", writer);
    try emit(inbox.View, "InboxViewWire", writer);
    try emit(inbox.ConversationPage, "InboxConversationPageWire", writer);
    try emit(inbox.TaskDetail, "InboxTaskDetailWire", writer);
    try emit(inbox.FileOpen, "InboxFileOpenWire", writer);
    try emit(inbox.SendResult, "InboxSendResultWire", writer);
    try emit(inbox.PeopleList, "InboxPeopleWire", writer);
    try writer.flush();
}

fn emitEnumValues(comptime T: type, comptime name: []const u8, writer: *std.Io.Writer) !void {
    try writer.print("export const {s} = [", .{name});
    inline for (@typeInfo(T).@"enum".fields) |field|
        try writer.print("'{s}',", .{field.name});
    try writer.writeAll("] as const;\n");
}

fn emitRendererErrorNames(comptime owned: bool, comptime name: []const u8, writer: *std.Io.Writer) !void {
    try writer.print("export const {s} = [", .{name});
    inline for (std.enums.values(renderer_errors.Name)) |value| {
        if ((value.source() != .standard) == owned) try writer.print("'{s}',", .{@tagName(value)});
    }
    try writer.writeAll("] as const;\n");
}

fn tsType(comptime T: type, writer: *std.Io.Writer) !void {
    switch (@typeInfo(T)) {
        .@"struct" => {
            if (!@hasDecl(T, "wire_scalar")) {
                if (@hasDecl(T, "jsonStringify")) @compileError("Custom JSON encoding requires an explicit wire declaration");
                try writer.writeAll("{\n");
                inline for (@typeInfo(T).@"struct".fields) |field| {
                    try writer.print("{s}: ", .{field.name});
                    try tsType(field.type, writer);
                    try writer.writeAll(";\n");
                }
                try writer.writeAll("}");
            } else if (comptime std.mem.eql(u8, T.wire_scalar, "positiveWireId") or std.mem.eql(u8, T.wire_scalar, "positiveU64WireId") or std.mem.eql(u8, T.wire_scalar, "u64WireInteger")) {
                try writer.writeAll("string");
            } else if (comptime std.mem.eql(u8, T.wire_scalar, "positiveNumber")) {
                try writer.writeAll("number");
            } else @compileError("Unsupported wire scalar");
        },
        .bool => try writer.writeAll("boolean"),
        .pointer => |info| {
            if (info.size != .slice or !info.is_const) @compileError("Unsupported wire pointer");
            if (info.child == u8) return writer.writeAll("string");
            // A list of any supported wire type.
            try writer.writeAll("readonly (");
            try tsType(info.child, writer);
            try writer.writeAll(")[]");
        },
        .@"enum" => |info| {
            inline for (info.fields, 0..) |field, i| {
                if (i > 0) try writer.writeAll(" | ");
                try writer.print("'{s}'", .{field.name});
            }
        },
        .optional => |info| {
            try tsType(info.child, writer);
            try writer.writeAll(" | null");
        },
        else => @compileError("Unsupported wire type"),
    }
}

fn decode(comptime T: type, comptime value: []const u8, comptime path: []const u8, writer: *std.Io.Writer) anyerror!void {
    switch (@typeInfo(T)) {
        .bool => try writer.print("booleanValue({s}, {s})", .{ value, path }),
        .pointer => |info| {
            if (info.size != .slice or !info.is_const) @compileError("Unsupported wire pointer");
            if (info.child == u8) return writer.print("stringValue({s}, {s})", .{ value, path });
            try writer.print("arrayValue({s}, {s}, (entry: unknown, entryPath: string) => ", .{ value, path });
            try decode(info.child, "entry", "entryPath", writer);
            try writer.writeAll(")");
        },
        .@"struct" => {
            if (@hasDecl(T, "wire_scalar")) {
                try writer.print("{s}({s}, {s})", .{ T.wire_scalar, value, path });
            } else {
                try writer.writeAll("((value: unknown, path: string) => {\n");
                try decodeFields(T, writer);
                try writer.print("}})({s}, {s})", .{ value, path });
            }
        },
        .@"enum" => |info| {
            try writer.print("enumValue({s}, {s}, [", .{ value, path });
            inline for (info.fields) |field| try writer.print("'{s}',", .{field.name});
            try writer.writeAll("] as const)");
        },
        .optional => |info| {
            try writer.print("{s} === null ? null : ", .{value});
            try decode(info.child, value, path, writer);
        },
        else => @compileError("Unsupported wire decoder"),
    }
}

fn emit(comptime T: type, comptime name: []const u8, writer: *std.Io.Writer) !void {
    try writer.print("export type {s} = ", .{name});
    try tsType(T, writer);
    try writer.print(";\nexport function decode{s}(value: unknown, path: string): {s} {{\n", .{ name, name });
    try decodeFields(T, writer);
    try writer.writeAll("}\n");
}

fn decodeFields(comptime T: type, writer: *std.Io.Writer) anyerror!void {
    const fields = @typeInfo(T).@"struct".fields;
    try writer.writeAll("const item = object(value, path, [");
    inline for (fields) |field| try writer.print("'{s}',", .{field.name});
    try writer.writeAll("]);\nreturn {\n");
    inline for (fields) |field| {
        try writer.print("{s}: ", .{field.name});
        try decode(field.type, "item." ++ field.name, "path + '." ++ field.name ++ "'", writer);
        try writer.writeAll(",\n");
    }
    try writer.writeAll("};\n");
}
