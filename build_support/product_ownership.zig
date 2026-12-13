//! Product ownership guards that read source as syntax trees.
//!
//! The rules are §4.3 of docs/plans/product-owner-architecture.md. They do
//! not match how a violation is spelled: they ask what a syntax node is (a
//! function type, a field read, a call) and where it sits (which container,
//! which function, which owner's record it reads). Names appear only in the
//! registries scripts/product-ownership.test.mjs passes in, and those
//! registries are what review reads.
//!
//! scripts/product-ownership.test.mjs runs this program on the repository and
//! on the synthetic violations under build_support/product_ownership/:
//!
//!   zig run build_support/product_ownership.zig -- <command> [options] <file>...
//!
//! Every command prints one JSON document on stdout:
//!
//!   functions --capabilities <file:Container,...>
//!       G3. Every function type in non-test code (a struct field under any
//!       name, a type alias, a local type, a parameter) that does not sit in a
//!       registered capability container. A parameter callback never does.
//!   exports
//!       G1. The public declarations of each file.
//!   control --runtime <file> --task <field> --aggregates <field=file,...>
//!       G1, G5, G8. The fields of the Control Runtime; the Task methods
//!       Control production code calls through its Task field; and every line
//!       where Control production code reads an aggregate's own field or a
//!       record nested inside what a Task query returned.
//!   reach
//!       G4. Paths of the package call graph from a function marked
//!       `guard: exec-table` or `guard: owner-callback` to a declaration
//!       marked `guard: reentry-root`.
//!   dispositions
//!       G7. `else` prongs in functions marked `guard: disposition`.
//!   commands --runtime <file> --task <field> --aggregates <field=file,...>
//!       G8. Functions marked `guard: command` that are not thin: more than
//!       one Task call, a `switch`, or a condition that reads aggregate facts.
//!   history --store <file:Type> --modules <names> --methods <names>
//!           --fields <names> --writers <file,...>
//!       Only the history writer writes or reads back history (§4.2, PR 1).
//!       Calls of the store port's write and readback methods on a value of
//!       the port type, however it is held, and any use of the port's
//!       function fields: in `writers` they are reported as writes, anywhere
//!       else in production code as violations. Outside the writers the port
//!       also may not escape into a value the guard cannot follow.
//!
//! A marker is a `// guard: <kind>` comment in the comment lines directly
//! above the declaration.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;

const Span = struct { first: TokenIndex, last: TokenIndex };

fn within(span: Span, token: TokenIndex) bool {
    return span.first <= token and token <= span.last;
}

const File = struct {
    path: []const u8,
    source: [:0]const u8,
    tree: Ast,
    /// Test blocks and the taken branch of `if (builtin.is_test)`.
    tests: []Span,

    fn load(gpa: Allocator, io: std.Io, path: []const u8) !File {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024));
        defer gpa.free(bytes);
        const source = try gpa.dupeZ(u8, bytes);
        var tree = try Ast.parse(gpa, source, .zig);
        errdefer tree.deinit(gpa);
        if (tree.errors.len != 0) return error.ParseFailed;
        var tests: std.ArrayList(Span) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @enumFromInt(i);
            switch (tree.nodeTag(node)) {
                .test_decl => try tests.append(gpa, nodeSpan(&tree, node)),
                .if_simple, .@"if" => {
                    const full = tree.fullIf(node).?;
                    const condition = tree.getNodeSource(full.ast.cond_expr);
                    if (std.mem.eql(u8, condition, "builtin.is_test") or
                        std.mem.eql(u8, condition, "@import(\"builtin\").is_test"))
                        try tests.append(gpa, nodeSpan(&tree, full.ast.then_expr));
                },
                else => {},
            }
        }
        return .{ .path = path, .source = source, .tree = tree, .tests = try tests.toOwnedSlice(gpa) };
    }

    fn inTest(self: *const File, token: TokenIndex) bool {
        for (self.tests) |span| if (within(span, token)) return true;
        return false;
    }

    fn line(self: *const File, token: TokenIndex) usize {
        return self.tree.tokenLocation(0, token).line + 1;
    }
};

fn nodeSpan(tree: *const Ast, node: Node.Index) Span {
    return .{ .first = tree.firstToken(node), .last = tree.lastToken(node) };
}

fn isFnType(tag: Node.Tag) bool {
    return switch (tag) {
        .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => true,
        else => false,
    };
}

fn isContainer(tag: Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        else => false,
    };
}

/// The name a container is declared under: `const Name = struct {...}`,
/// also behind `if (cond) struct {...} else ...`.
fn containerName(tree: *const Ast, node: Node.Index) []const u8 {
    var token = tree.firstToken(node);
    while (token >= 2) : (token -= 1) {
        switch (tree.tokenTag(token - 1)) {
            .equal => return if (tree.tokenTag(token - 2) == .identifier) tree.tokenSlice(token - 2) else "(anonymous)",
            .keyword_packed, .keyword_extern, .r_paren, .l_paren, .keyword_if, .identifier, .period => continue,
            else => return "(anonymous)",
        }
    }
    return "(anonymous)";
}

const Named = struct { span: Span, name: []const u8, node: Node.Index };

/// Containers and named functions of a file, for "which one holds this token".
const Outline = struct {
    containers: []Named,
    functions: []Named,

    fn of(gpa: Allocator, file: *const File) !Outline {
        const tree = &file.tree;
        var containers: std.ArrayList(Named) = .empty;
        var functions: std.ArrayList(Named) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @enumFromInt(i);
            const tag = tree.nodeTag(node);
            if (isContainer(tag)) {
                try containers.append(gpa, .{ .span = nodeSpan(tree, node), .name = containerName(tree, node), .node = node });
            } else if (tag == .fn_decl) {
                const proto = tree.nodeData(node).node_and_node[0];
                var one: [1]Node.Index = undefined;
                const full = tree.fullFnProto(&one, proto).?;
                const name = if (full.name_token) |t| tree.tokenSlice(t) else "(anonymous)";
                try functions.append(gpa, .{ .span = nodeSpan(tree, node), .name = name, .node = node });
            }
        }
        const ByStart = struct {
            fn lessThan(_: void, a: Named, b: Named) bool {
                return a.span.first < b.span.first;
            }
        };
        std.mem.sort(Named, functions.items, {}, ByStart.lessThan);
        return .{ .containers = try containers.toOwnedSlice(gpa), .functions = try functions.toOwnedSlice(gpa) };
    }

    /// Index of the innermost function holding a token.
    fn functionIndex(self: Outline, token: TokenIndex) ?usize {
        // The last function starting at or before the token, then outward.
        var low: usize = 0;
        var high: usize = self.functions.len;
        while (low < high) {
            const mid = (low + high) / 2;
            if (self.functions[mid].span.first <= token) low = mid + 1 else high = mid;
        }
        var index = low;
        while (index > 0) {
            index -= 1;
            if (within(self.functions[index].span, token)) return index;
        }
        return null;
    }

    /// Every node, grouped by the innermost function holding it, each group in
    /// source order with enclosing nodes before their parts.
    fn nodesByFunction(self: Outline, gpa: Allocator, tree: *const Ast) ![]std.ArrayList(Node.Index) {
        const groups = try gpa.alloc(std.ArrayList(Node.Index), self.functions.len);
        for (groups) |*g| g.* = .empty;
        for (1..tree.nodes.len) |i| {
            const node: Node.Index = @enumFromInt(i);
            const index = self.functionIndex(tree.firstToken(node)) orelse continue;
            if (self.functions[index].node == node) continue;
            try groups[index].append(gpa, node);
        }
        const Order = struct {
            fn lessThan(t: *const Ast, a: Node.Index, b: Node.Index) bool {
                const fa = t.firstToken(a);
                const fb = t.firstToken(b);
                if (fa != fb) return fa < fb;
                return t.lastToken(a) > t.lastToken(b);
            }
        };
        for (groups) |g| std.mem.sort(Node.Index, g.items, tree, Order.lessThan);
        return groups;
    }

    fn innermostContainer(self: Outline, token: TokenIndex) ?Named {
        var best: ?Named = null;
        for (self.containers) |c| if (within(c.span, token)) {
            if (best == null or c.span.first >= best.?.span.first) best = c;
        };
        return best;
    }

    fn function(self: Outline, token: TokenIndex) ?Named {
        return if (self.functionIndex(token)) |index| self.functions[index] else null;
    }
};

/// `guard: <kind>` in the comment lines directly above a declaration: plain
/// and doc comments alike, in either order.
fn hasMarker(file: *const File, decl: Node.Index, kind: []const u8) bool {
    const tree = &file.tree;
    var first = tree.firstToken(decl);
    while (tree.tokenTag(first) == .doc_comment) first += 1;
    var cursor = tree.tokenStart(first);
    while (cursor > 0 and file.source[cursor - 1] != '\n') cursor -= 1;
    // Walk back over the lines directly above, while they are comments.
    while (cursor > 0) {
        const line_end = cursor - 1;
        var line_start = line_end;
        while (line_start > 0 and file.source[line_start - 1] != '\n') line_start -= 1;
        const text = std.mem.trim(u8, file.source[line_start..line_end], " \t\r");
        if (!std.mem.startsWith(u8, text, "//")) break;
        if (std.mem.indexOf(u8, text, "guard:")) |at| {
            const rest = std.mem.trim(u8, text[at + "guard:".len ..], " \t");
            if (std.mem.startsWith(u8, rest, kind)) return true;
        }
        cursor = line_start;
    }
    return false;
}

const Violation = struct {
    file: []const u8,
    line: usize,
    detail: []const u8,
};

const Output = struct {
    writer: *std.Io.Writer,
    first: bool = true,

    fn string(self: *Output, value: []const u8) !void {
        const w = self.writer;
        try w.writeByte('"');
        for (value) |c| switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        };
        try w.writeByte('"');
    }

    fn violations(self: *Output, key: []const u8, list: []const Violation) !void {
        const w = self.writer;
        try w.print("\"{s}\":[", .{key});
        for (list, 0..) |v, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"file\":");
            try self.string(v.file);
            try w.print(",\"line\":{d},\"detail\":", .{v.line});
            try self.string(v.detail);
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }

    fn strings(self: *Output, key: []const u8, list: []const []const u8) !void {
        const w = self.writer;
        try w.print("\"{s}\":[", .{key});
        for (list, 0..) |s, i| {
            if (i != 0) try w.writeByte(',');
            try self.string(s);
        }
        try w.writeByte(']');
    }
};

fn inList(list: []const u8, entry: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |item| if (std.mem.eql(u8, std.mem.trim(u8, item, " "), entry)) return true;
    return false;
}

/// A path names a file when it ends with that name at a separator.
fn pathMatches(path: []const u8, suffix: []const u8) bool {
    if (!std.mem.endsWith(u8, path, suffix)) return false;
    if (path.len == suffix.len) return true;
    const before = path[path.len - suffix.len - 1];
    return before == '/' or before == '\\';
}

/// `file:Container` or a bare `Container` names a registered capability.
fn capabilityRegistered(registry: []const u8, path: []const u8, container: []const u8) bool {
    var it = std.mem.splitScalar(u8, registry, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " ");
        if (entry.len == 0) continue;
        if (std.mem.lastIndexOfScalar(u8, entry, ':')) |colon| {
            if (std.mem.eql(u8, entry[colon + 1 ..], container) and pathMatches(path, entry[0..colon])) return true;
        } else if (std.mem.eql(u8, entry, container)) return true;
    }
    return false;
}

// ---------------------------------------------------------------- G3

fn functionTypes(gpa: Allocator, files: []File, registry: []const u8, out: *std.ArrayList(Violation)) !void {
    for (files) |*file| {
        const tree = &file.tree;
        const outline = try Outline.of(gpa, file);
        var one: [1]Node.Index = undefined;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @enumFromInt(i);
            if (!isFnType(tree.nodeTag(node))) continue;
            const proto = tree.fullFnProto(&one, node).?;
            if (proto.name_token != null) continue; // a declaration, not a function type
            const token = tree.firstToken(node);
            if (file.inTest(token)) continue;
            const container = outline.innermostContainer(token);
            const in_function = outline.function(token);
            // Inside a function a function type is a parameter or a local:
            // neither is a registered capability's field.
            if (in_function == null) {
                var registered = false;
                for (outline.containers) |c| if (within(c.span, token) and capabilityRegistered(registry, file.path, c.name)) {
                    registered = true;
                };
                if (registered) continue;
            }
            const detail = if (in_function) |f|
                try std.fmt.allocPrint(gpa, "parameter or local of {s}.{s}", .{ if (container) |c| c.name else "(file)", f.name })
            else
                try std.fmt.allocPrint(gpa, "function type in {s}", .{if (container) |c| c.name else "(file)"});
            try out.append(gpa, .{ .file = file.path, .line = file.line(token), .detail = detail });
        }
    }
}

// ---------------------------------------------------------------- G1 exports

fn publicDeclarations(gpa: Allocator, files: []File, out: *std.ArrayList([]const u8)) !void {
    for (files) |*file| {
        const tree = &file.tree;
        for (tree.rootDecls()) |decl| {
            const first = tree.firstToken(decl);
            if (tree.tokenTag(first) != .keyword_pub) continue;
            const name = switch (tree.nodeTag(decl)) {
                .fn_decl => blk: {
                    var one: [1]Node.Index = undefined;
                    const proto = tree.fullFnProto(&one, tree.nodeData(decl).node_and_node[0]).?;
                    break :blk tree.tokenSlice(proto.name_token.?);
                },
                else => if (tree.fullVarDecl(decl)) |v| tree.tokenSlice(v.ast.mut_token + 1) else continue,
            };
            try out.append(gpa, name);
        }
    }
}

// ---------------------------------------------------------------- Control facts

/// The fields of `pub const <name> = struct {...}` at a file's top level.
fn structFields(gpa: Allocator, file: *const File, name: []const u8) !?[]const Field {
    const tree = &file.tree;
    for (tree.rootDecls()) |decl| {
        const var_decl = tree.fullVarDecl(decl) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(var_decl.ast.mut_token + 1), name)) continue;
        const init = var_decl.ast.init_node.unwrap() orelse continue;
        var buffer: [2]Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, init) orelse continue;
        var fields: std.ArrayList(Field) = .empty;
        for (container.ast.members) |member| {
            const field = tree.fullContainerField(member) orelse continue;
            const type_text = if (field.ast.type_expr.unwrap()) |t| tree.getNodeSource(t) else "";
            try fields.append(gpa, .{
                .name = tree.tokenSlice(field.ast.main_token),
                .type_text = type_text,
                .line = file.line(field.ast.main_token),
            });
        }
        return try fields.toOwnedSlice(gpa);
    }
    return null;
}

const Field = struct { name: []const u8, type_text: []const u8, line: usize };

const Aggregate = struct {
    field: []const u8,
    fields: []const Field,

    fn has(self: Aggregate, name: []const u8) bool {
        for (self.fields) |f| if (std.mem.eql(u8, f.name, name)) return true;
        return false;
    }
};

const ControlScope = struct {
    /// Control's own field holding the Task aggregate.
    task_field: []const u8,
    aggregates: []const Aggregate,
    runtime_path: []const u8,

    fn aggregate(self: *const ControlScope, field: []const u8) ?*const Aggregate {
        for (self.aggregates) |*a| if (std.mem.eql(u8, a.field, field)) return a;
        return null;
    }
};

/// Names a file uses for Control's Runtime type and for the Task module.
const FileNames = struct {
    control_types: std.ArrayList([]const u8) = .empty,
    /// Names of `@import("runtime.zig")`, the Control module itself.
    control_modules: std.ArrayList([]const u8) = .empty,
    task_modules: std.ArrayList([]const u8) = .empty,

    fn of(gpa: Allocator, file: *const File, scope: *const ControlScope) !FileNames {
        const tree = &file.tree;
        var names: FileNames = .{};
        if (pathMatches(file.path, scope.runtime_path) or std.mem.endsWith(u8, scope.runtime_path, file.path))
            try names.control_types.append(gpa, "Runtime");
        // Aliases resolve in declaration order, the way the file writes them.
        for (tree.rootDecls()) |decl| {
            const var_decl = tree.fullVarDecl(decl) orelse continue;
            const name = tree.tokenSlice(var_decl.ast.mut_token + 1);
            const init = var_decl.ast.init_node.unwrap() orelse continue;
            const text = tree.getNodeSource(init);
            if (std.mem.eql(u8, text, "@import(\"runtime.zig\")")) try names.control_modules.append(gpa, name);
            if (std.mem.eql(u8, text, "@import(\"runtime.zig\").Runtime")) try names.control_types.append(gpa, name);
            for (names.control_modules.items) |module| {
                if (std.mem.startsWith(u8, text, module) and std.mem.eql(u8, text[module.len..], ".Runtime"))
                    try names.control_types.append(gpa, name);
            }
            if (std.mem.eql(u8, text, "@import(\"metawork_product_task\")")) try names.task_modules.append(gpa, name);
            for (names.task_modules.items) |module| if (std.mem.eql(u8, text, module)) {
                try names.task_modules.append(gpa, name);
                break;
            };
        }
        return names;
    }

    fn isControlType(self: *const FileNames, type_text: []const u8) bool {
        var text = type_text;
        while (true) {
            text = std.mem.trim(u8, text, " ");
            if (std.mem.startsWith(u8, text, "*")) {
                text = text[1..];
            } else if (std.mem.startsWith(u8, text, "?")) {
                text = text[1..];
            } else if (std.mem.startsWith(u8, text, "const ")) {
                text = text["const ".len..];
            } else break;
        }
        for (self.control_types.items) |name| if (std.mem.eql(u8, text, name)) return true;
        for (self.control_modules.items) |module| {
            if (std.mem.startsWith(u8, text, module) and std.mem.eql(u8, text[module.len..], ".Runtime")) return true;
        }
        return false;
    }

    fn isTaskType(self: *const FileNames, type_text: []const u8) bool {
        var text = std.mem.trimStart(u8, type_text, "*?[] ");
        if (std.mem.startsWith(u8, text, "const ")) text = text["const ".len..];
        for (self.task_modules.items) |module| {
            if (std.mem.startsWith(u8, text, module) and text.len > module.len and text[module.len] == '.') {
                // The Task Runtime itself is the aggregate, not a returned value.
                return !std.mem.eql(u8, text[module.len..], ".Runtime");
            }
        }
        return false;
    }
};

/// What a local name stands for inside one function.
const Binding = union(enum) {
    control,
    aggregate: []const u8,
    /// A value a Task query returned, `depth` field reads below the query.
    task_value: usize,
};

const Bindings = std.StringHashMapUnmanaged(Binding);

/// Strips `&`, `.*`, `try`, `.?`, `orelse`/`catch` right sides and parentheses.
fn valueRoot(tree: *const Ast, node: Node.Index) Node.Index {
    var current = node;
    while (true) {
        switch (tree.nodeTag(current)) {
            .address_of, .@"try", .deref => current = tree.nodeData(current).node,
            .@"orelse", .@"catch" => current = tree.nodeData(current).node_and_node[0],
            .unwrap_optional => current = tree.nodeData(current).node_and_token[0],
            .grouped_expression => current = tree.nodeData(current).node_and_token[0],
            else => return current,
        }
    }
}

/// What a file's own functions return, when that is Control or a Task value.
const Returns = std.StringHashMapUnmanaged(Binding);

fn returnsOf(gpa: Allocator, file: *const File, names: *const FileNames, outline: Outline) !Returns {
    const tree = &file.tree;
    var returns: Returns = .empty;
    for (outline.functions) |f| {
        var one: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&one, tree.nodeData(f.node).node_and_node[0]).?;
        const return_type = proto.ast.return_type.unwrap() orelse continue;
        const text = std.mem.trimStart(u8, tree.getNodeSource(return_type), "!");
        if (names.isControlType(text)) try returns.put(gpa, f.name, .control);
    }
    return returns;
}

const Context = struct {
    tree: *const Ast,
    scope: *const ControlScope,
    returns: *const Returns,
};

/// The binding a value expression carries, if any.
fn bindingOf(context: Context, bindings: *const Bindings, node: Node.Index) ?Binding {
    const tree = context.tree;
    const scope = context.scope;
    const root = valueRoot(tree, node);
    switch (tree.nodeTag(root)) {
        .identifier => return bindings.get(tree.tokenSlice(tree.nodeMainToken(root))),
        .field_access => {
            const lhs, const name_token = tree.nodeData(root).node_and_token;
            const name = tree.tokenSlice(name_token);
            const base = bindingOf(context, bindings, lhs) orelse return null;
            return switch (base) {
                .control => if (scope.aggregate(name) != null) .{ .aggregate = name } else null,
                .aggregate => null,
                .task_value => |depth| .{ .task_value = depth + 1 },
            };
        },
        .call, .call_comma, .call_one, .call_one_comma => {
            var one: [1]Node.Index = undefined;
            const call = tree.fullCall(&one, root).?;
            switch (tree.nodeTag(call.ast.fn_expr)) {
                .identifier => return context.returns.get(tree.tokenSlice(tree.nodeMainToken(call.ast.fn_expr))),
                .field_access => {},
                else => return null,
            }
            const lhs, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
            // A method of this file that returns Control, such as a
            // component's way back to its owner.
            const base = bindingOf(context, bindings, lhs) orelse return context.returns.get(tree.tokenSlice(method));
            return switch (base) {
                .aggregate => |field| if (std.mem.eql(u8, field, scope.task_field)) .{ .task_value = 0 } else null,
                else => null,
            };
        },
        // `if (x) |v| v else ...` is `x` unwrapped.
        .if_simple, .@"if" => {
            const full = tree.fullIf(root).?;
            var payload = full.payload_token orelse return null;
            if (tree.tokenTag(payload) == .asterisk) payload += 1;
            const then = valueRoot(tree, full.ast.then_expr);
            if (tree.nodeTag(then) != .identifier) return null;
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(then)), tree.tokenSlice(payload))) return null;
            return bindingOf(context, bindings, full.ast.cond_expr);
        },
        else => return null,
    }
}

const ControlReport = struct {
    task_calls: std.StringArrayHashMapUnmanaged(usize) = .empty,
    reads: std.ArrayList(Violation) = .empty,
};

/// Test support that is not written as test code: a non-public function, or
/// a non-public top-level container, that no production token mentions. It
/// is found to a fixed point, so helpers of helpers count too.
const TestOnly = struct {
    spans: std.ArrayList(Span) = .empty,

    fn has(self: *const TestOnly, token: TokenIndex) bool {
        for (self.spans.items) |span| if (within(span, token)) return true;
        return false;
    }

    fn of(gpa: Allocator, file: *const File, outline: Outline) !TestOnly {
        const tree = &file.tree;
        const Candidate = struct { name: []const u8, span: Span, done: bool = false };
        var candidates: std.ArrayList(Candidate) = .empty;
        for (outline.functions) |f| {
            if (tree.tokenTag(f.span.first) == .keyword_pub or file.inTest(f.span.first)) continue;
            try candidates.append(gpa, .{ .name = f.name, .span = f.span });
        }
        for (tree.rootDecls()) |decl| {
            const var_decl = tree.fullVarDecl(decl) orelse continue;
            if (var_decl.visib_token != null) continue;
            const init = var_decl.ast.init_node.unwrap() orelse continue;
            if (!isContainer(tree.nodeTag(init))) continue;
            try candidates.append(gpa, .{ .name = tree.tokenSlice(var_decl.ast.mut_token + 1), .span = nodeSpan(tree, decl) });
        }
        var names: std.StringHashMapUnmanaged(std.ArrayList(TokenIndex)) = .empty;
        for (candidates.items) |c| try names.put(gpa, c.name, .empty);
        for (0..tree.tokens.len) |t| {
            const token: TokenIndex = @intCast(t);
            if (tree.tokenTag(token) != .identifier) continue;
            const list = names.getPtr(tree.tokenSlice(token)) orelse continue;
            if (file.inTest(token)) continue;
            try list.append(gpa, token);
        }
        var result: TestOnly = .{};
        var changed = true;
        while (changed) {
            changed = false;
            for (candidates.items) |*c| {
                if (c.done) continue;
                const mentioned = for (names.get(c.name).?.items) |token| {
                    if (within(c.span, token) or result.has(token)) continue;
                    break true;
                } else false;
                if (!mentioned) {
                    c.done = true;
                    try result.spans.append(gpa, c.span);
                    changed = true;
                }
            }
        }
        return result;
    }
};

fn productionFunction(file: *const File, test_only: *const TestOnly, f: Named) bool {
    return !file.inTest(f.span.first) and !test_only.has(f.span.first);
}

/// Binds parameters, then walks the body in source order, binding locals and
/// captures before the reads that use them.
fn bindFunction(
    gpa: Allocator,
    file: *const File,
    names: *const FileNames,
    context: Context,
    f: Named,
    bindings: *Bindings,
    node_order: []const Node.Index,
) !void {
    const tree = &file.tree;
    var one: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&one, tree.nodeData(f.node).node_and_node[0]).?;
    var params = proto.iterate(tree);
    while (params.next()) |param| {
        const name_token = param.name_token orelse continue;
        const type_expr = param.type_expr orelse continue;
        const text = tree.getNodeSource(type_expr);
        if (names.isControlType(text)) {
            try bindings.put(gpa, tree.tokenSlice(name_token), .control);
        } else if (names.isTaskType(text)) {
            try bindings.put(gpa, tree.tokenSlice(name_token), .{ .task_value = 0 });
        }
    }
    for (node_order) |node| {
        const tag = tree.nodeTag(node);
        switch (tag) {
            .simple_var_decl, .local_var_decl, .aligned_var_decl => {
                const var_decl = tree.fullVarDecl(node).?;
                const name = tree.tokenSlice(var_decl.ast.mut_token + 1);
                if (var_decl.ast.type_node.unwrap()) |type_node| {
                    const text = tree.getNodeSource(type_node);
                    if (names.isControlType(text)) {
                        try bindings.put(gpa, name, .control);
                        continue;
                    }
                    if (names.isTaskType(text)) {
                        try bindings.put(gpa, name, .{ .task_value = 0 });
                        continue;
                    }
                }
                const init = var_decl.ast.init_node.unwrap() orelse continue;
                if (bindingOf(context, bindings, init)) |binding| try bindings.put(gpa, name, binding);
            },
            .if_simple, .@"if", .while_simple, .while_cont, .@"while" => {
                const condition, const payload = if (tag == .if_simple or tag == .@"if") blk: {
                    const full = tree.fullIf(node).?;
                    break :blk .{ full.ast.cond_expr, full.payload_token };
                } else blk: {
                    const full = tree.fullWhile(node).?;
                    break :blk .{ full.ast.cond_expr, full.payload_token };
                };
                var token = payload orelse continue;
                if (tree.tokenTag(token) == .asterisk) token += 1;
                if (bindingOf(context, bindings, condition)) |binding|
                    try bindings.put(gpa, tree.tokenSlice(token), binding);
            },
            else => {},
        }
    }
}

fn controlReads(gpa: Allocator, files: []File, scope: *const ControlScope, report: *ControlReport) !void {
    for (files) |*file| {
        const tree = &file.tree;
        const names = try FileNames.of(gpa, file, scope);
        const outline = try Outline.of(gpa, file);
        const test_only = try TestOnly.of(gpa, file, outline);
        const returns = try returnsOf(gpa, file, &names, outline);
        const context: Context = .{ .tree = tree, .scope = scope, .returns = &returns };
        var read_lines: std.AutoHashMapUnmanaged(usize, void) = .empty;
        const groups = try outline.nodesByFunction(gpa, tree);
        for (outline.functions, groups) |f, group| {
            if (!productionFunction(file, &test_only, f)) continue;
            // A nested function's body belongs to itself, not its container.
            const nodes = group.items;
            var bindings: Bindings = .empty;
            defer bindings.deinit(gpa);
            try bindFunction(gpa, file, &names, context, f, &bindings, nodes);
            for (nodes) |node| {
                if (file.inTest(tree.firstToken(node))) continue;
                switch (tree.nodeTag(node)) {
                    .call, .call_comma, .call_one, .call_one_comma => {
                        var one: [1]Node.Index = undefined;
                        const call = tree.fullCall(&one, node).?;
                        if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
                        const lhs, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
                        const base = bindingOf(context, &bindings, lhs) orelse continue;
                        if (base == .aggregate and std.mem.eql(u8, base.aggregate, scope.task_field)) {
                            const entry = try report.task_calls.getOrPut(gpa, tree.tokenSlice(method));
                            if (!entry.found_existing) entry.value_ptr.* = 0;
                            entry.value_ptr.* += 1;
                        }
                    },
                    .field_access => {
                        const lhs, const name_token = tree.nodeData(node).node_and_token;
                        const name = tree.tokenSlice(name_token);
                        const base = bindingOf(context, &bindings, lhs) orelse continue;
                        const detail: ?[]const u8 = switch (base) {
                            .aggregate => |field| if (scope.aggregate(field).?.has(name))
                                try std.fmt.allocPrint(gpa, "reads {s}.{s}", .{ field, name })
                            else
                                null,
                            .task_value => |depth| if (depth + 1 >= 2)
                                try std.fmt.allocPrint(gpa, "reads .{s} nested {d} deep in a Task query result", .{ name, depth + 1 })
                            else
                                null,
                            .control => null,
                        };
                        const text = detail orelse continue;
                        const line = file.line(name_token);
                        if ((try read_lines.getOrPut(gpa, line)).found_existing) continue;
                        try report.reads.append(gpa, .{ .file = file.path, .line = line, .detail = text });
                    },
                    else => {},
                }
            }
        }
    }
}

// ---------------------------------------------------------------- G4

fn calleeName(tree: *const Ast, call_node: Node.Index) ?[]const u8 {
    var one: [1]Node.Index = undefined;
    const call = tree.fullCall(&one, call_node) orelse return null;
    const callee = call.ast.fn_expr;
    switch (tree.nodeTag(callee)) {
        .identifier => return tree.tokenSlice(tree.nodeMainToken(callee)),
        .field_access => {
            const lhs, const name = tree.nodeData(callee).node_and_token;
            // Same package: a method on `self`, or a function of a type or
            // namespace named in the package. Calls on another owner's field
            // (`self.task.step()`) leave the package.
            if (tree.nodeTag(lhs) == .identifier) return tree.tokenSlice(name);
            return null;
        },
        else => return null,
    }
}

const Decl = struct { file: *const File, named: Named, nodes: []const Node.Index, root: bool, target: bool };

fn reachability(gpa: Allocator, files: []File, out: *std.ArrayList(Violation)) !void {
    var decls: std.ArrayList(Decl) = .empty;
    for (files) |*file| {
        const outline = try Outline.of(gpa, file);
        const groups = try outline.nodesByFunction(gpa, &file.tree);
        for (outline.functions, groups) |f, group| {
            if (file.inTest(f.span.first)) continue;
            try decls.append(gpa, .{
                .file = file,
                .named = f,
                .nodes = group.items,
                .root = hasMarker(file, f.node, "exec-table") or hasMarker(file, f.node, "owner-callback"),
                .target = hasMarker(file, f.node, "reentry-root"),
            });
        }
    }
    // Edges by name: a call reaches every package function of that name.
    var edges: std.ArrayList(std.ArrayList(usize)) = .empty;
    for (decls.items) |decl| {
        var targets: std.ArrayList(usize) = .empty;
        const tree = &decl.file.tree;
        for (decl.nodes) |node| {
            switch (tree.nodeTag(node)) {
                .call, .call_comma, .call_one, .call_one_comma => {},
                else => continue,
            }
            const name = calleeName(tree, node) orelse continue;
            for (decls.items, 0..) |other, j| if (std.mem.eql(u8, other.named.name, name)) try targets.append(gpa, j);
        }
        try edges.append(gpa, targets);
    }
    for (decls.items, 0..) |decl, start| {
        if (!decl.root) continue;
        const parent = try gpa.alloc(?usize, decls.items.len);
        @memset(parent, null);
        const seen = try gpa.alloc(bool, decls.items.len);
        @memset(seen, false);
        var queue: std.ArrayList(usize) = .empty;
        try queue.append(gpa, start);
        seen[start] = true;
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const current = queue.items[head];
            if (current != start and decls.items[current].target) {
                var path: std.ArrayList(u8) = .empty;
                var chain: std.ArrayList(usize) = .empty;
                var at: ?usize = current;
                while (at) |index| : (at = parent[index]) try chain.append(gpa, index);
                var k = chain.items.len;
                while (k > 0) {
                    k -= 1;
                    try path.appendSlice(gpa, decls.items[chain.items[k]].named.name);
                    if (k != 0) try path.appendSlice(gpa, " -> ");
                }
                try out.append(gpa, .{ .file = decl.file.path, .line = decl.file.line(decl.named.span.first), .detail = try path.toOwnedSlice(gpa) });
                continue;
            }
            for (edges.items[current].items) |next| if (!seen[next]) {
                seen[next] = true;
                parent[next] = current;
                try queue.append(gpa, next);
            };
        }
    }
}

// ---------------------------------------------------------------- G7

fn dispositionElses(gpa: Allocator, files: []File, out: *std.ArrayList(Violation)) !void {
    for (files) |*file| {
        const tree = &file.tree;
        const outline = try Outline.of(gpa, file);
        for (outline.functions) |f| {
            if (!hasMarker(file, f.node, "disposition")) continue;
            for (0..tree.nodes.len) |i| {
                const node: Node.Index = @enumFromInt(i);
                switch (tree.nodeTag(node)) {
                    .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {},
                    else => continue,
                }
                if (!within(f.span, tree.firstToken(node))) continue;
                const case = tree.fullSwitchCase(node).?;
                if (case.ast.values.len != 0) continue;
                try out.append(gpa, .{
                    .file = file.path,
                    .line = file.line(tree.firstToken(node)),
                    .detail = try std.fmt.allocPrint(gpa, "else prong in disposition {s}", .{f.name}),
                });
            }
        }
    }
}

// ---------------------------------------------------------------- G8

/// Fields a thin command entry may read in its conditions.
const command_fields = [_][]const u8{ "shutting_down", "revision", "limits" };

fn commandShapes(gpa: Allocator, files: []File, scope: *const ControlScope, out: *std.ArrayList(Violation)) !void {
    for (files) |*file| {
        const tree = &file.tree;
        const names = try FileNames.of(gpa, file, scope);
        const outline = try Outline.of(gpa, file);
        const returns = try returnsOf(gpa, file, &names, outline);
        const context: Context = .{ .tree = tree, .scope = scope, .returns = &returns };
        const groups = try outline.nodesByFunction(gpa, tree);
        for (outline.functions, groups) |f, group| {
            if (!hasMarker(file, f.node, "command")) continue;
            const nodes = group.items;
            var bindings: Bindings = .empty;
            defer bindings.deinit(gpa);
            try bindFunction(gpa, file, &names, context, f, &bindings, nodes);
            var task_calls: usize = 0;
            for (nodes) |node| {
                switch (tree.nodeTag(node)) {
                    .call, .call_comma, .call_one, .call_one_comma => {
                        var one: [1]Node.Index = undefined;
                        const call = tree.fullCall(&one, node).?;
                        if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
                        const lhs, _ = tree.nodeData(call.ast.fn_expr).node_and_token;
                        const base = bindingOf(context, &bindings, lhs) orelse continue;
                        if (base == .aggregate and std.mem.eql(u8, base.aggregate, scope.task_field)) task_calls += 1;
                    },
                    .@"switch", .switch_comma => try out.append(gpa, .{
                        .file = file.path,
                        .line = file.line(tree.firstToken(node)),
                        .detail = try std.fmt.allocPrint(gpa, "switch in command {s}", .{f.name}),
                    }),
                    .if_simple, .@"if" => {
                        const condition = tree.fullIf(node).?.ast.cond_expr;
                        const span = nodeSpan(tree, condition);
                        for (nodes) |inner| {
                            if (tree.nodeTag(inner) != .field_access) continue;
                            if (!within(span, tree.firstToken(inner))) continue;
                            const lhs, const name_token = tree.nodeData(inner).node_and_token;
                            const base = bindingOf(context, &bindings, lhs) orelse continue;
                            const name = tree.tokenSlice(name_token);
                            const allowed = base == .control and for (command_fields) |field| {
                                if (std.mem.eql(u8, field, name)) break true;
                            } else false;
                            if (allowed or base == .task_value) continue;
                            try out.append(gpa, .{
                                .file = file.path,
                                .line = file.line(name_token),
                                .detail = try std.fmt.allocPrint(gpa, "command {s} decides on .{s}", .{ f.name, name }),
                            });
                        }
                    },
                    else => {},
                }
            }
            if (task_calls > 1) try out.append(gpa, .{
                .file = file.path,
                .line = file.line(f.span.first),
                .detail = try std.fmt.allocPrint(gpa, "command {s} makes {d} Task calls", .{ f.name, task_calls }),
            });
        }
    }
}

// ---------------------------------------------------------------- writer

/// The history store port, how files name its module, and what on it writes.
const Store = struct {
    /// The file that declares the port; it is the port's own code.
    path: []const u8,
    type_name: []const u8,
    /// `module` for `@import("module")`, or `module.decl` for a declaration
    /// of an imported module (`metawork_product_task.history`).
    modules: []const u8,
    methods: []const u8,
    fields: []const u8,
};

/// Names one file uses for the store's module and for the port type.
const StoreNames = struct {
    type_name: []const u8,
    modules: std.ArrayList([]const u8) = .empty,
    types: std.ArrayList([]const u8) = .empty,

    fn of(gpa: Allocator, file: *const File, store: *const Store) !StoreNames {
        const tree = &file.tree;
        var names: StoreNames = .{ .type_name = store.type_name };
        // `module.decl` entries: the names bound to `@import("module")`.
        var parents: std.ArrayList(struct { name: []const u8, decl: []const u8 }) = .empty;
        if (pathMatches(file.path, store.path)) try names.types.append(gpa, store.type_name);
        for (tree.rootDecls()) |decl| {
            const var_decl = tree.fullVarDecl(decl) orelse continue;
            const name = tree.tokenSlice(var_decl.ast.mut_token + 1);
            const init = var_decl.ast.init_node.unwrap() orelse continue;
            const text = tree.getNodeSource(init);
            var it = std.mem.splitScalar(u8, store.modules, ',');
            while (it.next()) |raw| {
                const entry = std.mem.trim(u8, raw, " ");
                if (entry.len == 0) continue;
                const dot = if (std.mem.endsWith(u8, entry, ".zig")) null else std.mem.indexOfScalar(u8, entry, '.');
                const module = if (dot) |d| entry[0..d] else entry;
                if (text.len == module.len + "@import(\"\")".len and std.mem.startsWith(u8, text, "@import(\"") and
                    std.mem.eql(u8, text["@import(\"".len..][0..module.len], module) and std.mem.endsWith(u8, text, "\")"))
                {
                    if (dot) |d| try parents.append(gpa, .{ .name = name, .decl = entry[d + 1 ..] }) else try names.modules.append(gpa, name);
                }
            }
            for (parents.items) |parent| {
                if (std.mem.startsWith(u8, text, parent.name) and text.len > parent.name.len and text[parent.name.len] == '.' and
                    std.mem.eql(u8, text[parent.name.len + 1 ..], parent.decl)) try names.modules.append(gpa, name);
            }
            for (names.modules.items) |module| if (std.mem.eql(u8, text, module)) {
                try names.modules.append(gpa, name);
                break;
            };
            if (names.isType(text)) try names.types.append(gpa, name);
        }
        return names;
    }

    /// The port type, behind pointers and optionals, under any of its names.
    fn isType(self: *const StoreNames, type_text: []const u8) bool {
        var text = type_text;
        while (true) {
            text = std.mem.trim(u8, text, " ");
            if (std.mem.startsWith(u8, text, "*") or std.mem.startsWith(u8, text, "?")) {
                text = text[1..];
            } else if (std.mem.startsWith(u8, text, "const ")) {
                text = text["const ".len..];
            } else break;
        }
        for (self.types.items) |name| if (std.mem.eql(u8, text, name)) return true;
        const dot = std.mem.lastIndexOfScalar(u8, text, '.') orelse return false;
        if (!std.mem.eql(u8, text[dot + 1 ..], self.type_name)) return false;
        for (self.modules.items) |module| if (std.mem.eql(u8, text[0..dot], module)) return true;
        return false;
    }
};

/// `@field(value, "name")`: its value and the name it reads.
fn fieldBuiltin(tree: *const Ast, node: Node.Index) ?struct { value: Node.Index, name: []const u8 } {
    switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
        else => return null,
    }
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@field")) return null;
    var buffer: [2]Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, node) orelse return null;
    if (params.len != 2 or tree.nodeTag(params[1]) != .string_literal) return null;
    const literal = tree.tokenSlice(tree.nodeMainToken(params[1]));
    if (literal.len < 2) return null;
    return .{ .value = params[0], .name = literal[1 .. literal.len - 1] };
}

fn isBuiltin(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
        else => return false,
    }
    return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), name);
}

fn containsName(list: []const []const u8, name: []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, entry, name)) return true;
    return false;
}

fn inCommaList(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |raw| if (std.mem.eql(u8, std.mem.trim(u8, raw, " "), name)) return true;
    return false;
}

/// A function's parameter types, `null` for `anytype`, with the names its
/// file uses for the store.
const Signature = struct { names: *const StoreNames, params: []const ?[]const u8 };

/// What holds the port in one production function.
const PortScope = struct {
    tree: *const Ast,
    names: *const StoreNames,
    /// Parameters and locals that hold it, in source order.
    locals: *std.ArrayList([]const u8),
    /// Fields of the port type, in any file.
    fields: []const []const u8,
    /// Functions, in any file, that return the port type.
    returns: []const []const u8,

    fn holds(self: PortScope, value: Node.Index) bool {
        const tree = self.tree;
        const root = valueRoot(tree, value);
        switch (tree.nodeTag(root)) {
            .identifier => return containsName(self.locals.items, tree.tokenSlice(tree.nodeMainToken(root))),
            .field_access => return containsName(self.fields, tree.tokenSlice(tree.nodeData(root).node_and_token[1])),
            .call, .call_comma, .call_one, .call_one_comma => {
                var one: [1]Node.Index = undefined;
                const callee = tree.fullCall(&one, root).?.ast.fn_expr;
                const name = switch (tree.nodeTag(callee)) {
                    .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
                    .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
                    else => return false,
                };
                return containsName(self.returns, name);
            },
            else => {
                const field = fieldBuiltin(tree, root) orelse return false;
                return containsName(self.fields, field.name);
            },
        }
    }

    /// The port type itself, as a receiver: `Type.commit(port, ...)`.
    fn isType(self: PortScope, node: Node.Index) bool {
        return self.names.isType(self.tree.getNodeSource(node));
    }
};

/// Whether a function of that name takes the port, by its type, at that
/// argument: the parameter there, or one further on for a method's `self`.
fn takesPort(signatures: *const std.StringHashMapUnmanaged(std.ArrayList(Signature)), callee: []const u8, index: usize) bool {
    const list = signatures.get(callee) orelse return false;
    for (list.items) |signature| for ([_]usize{ index, index + 1 }) |at| {
        if (at >= signature.params.len) continue;
        const text = signature.params[at] orelse continue;
        if (signature.names.isType(text)) return true;
    };
    return false;
}

/// Calls that write history or read it back through the store port: one of
/// its methods on a value of the port type (a field of that type under any
/// name, a parameter, a local or alias of either, a capture, `@field`, a
/// function that returns it), the method through the type or `@field` on
/// it, or any use of the port's function fields. Calls in `writers` are
/// reported as `writes`; any other one in production code is a violation.
/// Outside the writers the port may also not escape the types the guard
/// follows: passed where a parameter is not of the port type (`anytype`, a
/// generic, a function the guard cannot see), copied into an anonymous
/// struct or a tuple, stored in a field of another type, returned as
/// another type, or named through `@TypeOf`. The store's own file is
/// skipped.
fn historyWrites(gpa: Allocator, files: []File, store: *const Store, writers: []const u8, violations: *std.ArrayList(Violation), writes: *std.ArrayList(Violation)) !void {
    const names = try gpa.alloc(StoreNames, files.len);
    for (files, names) |*file, *n| n.* = try StoreNames.of(gpa, file, store);
    // Fields of the port type and functions returning it, in any file, and
    // every function's parameter types.
    var fields: std.ArrayList([]const u8) = .empty;
    var returns: std.ArrayList([]const u8) = .empty;
    var signatures: std.StringHashMapUnmanaged(std.ArrayList(Signature)) = .empty;
    for (files, names) |*file, *n| {
        const tree = &file.tree;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @enumFromInt(i);
            if (tree.fullContainerField(node)) |field| {
                const type_expr = field.ast.type_expr.unwrap() orelse continue;
                if (n.isType(tree.getNodeSource(type_expr))) try fields.append(gpa, tree.tokenSlice(field.ast.main_token));
                continue;
            }
            if (tree.nodeTag(node) != .fn_decl) continue;
            var one: [1]Node.Index = undefined;
            const proto = tree.fullFnProto(&one, tree.nodeData(node).node_and_node[0]).?;
            const name = tree.tokenSlice(proto.name_token orelse continue);
            if (proto.ast.return_type.unwrap()) |return_type| {
                if (n.isType(std.mem.trimStart(u8, tree.getNodeSource(return_type), "!"))) try returns.append(gpa, name);
            }
            var params: std.ArrayList(?[]const u8) = .empty;
            var it = proto.iterate(tree);
            while (it.next()) |param| {
                try params.append(gpa, if (param.type_expr) |type_expr| tree.getNodeSource(type_expr) else null);
            }
            const entry = try signatures.getOrPut(gpa, name);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(gpa, .{ .names = n, .params = params.items });
        }
    }
    for (files, names) |*file, *n| {
        if (pathMatches(file.path, store.path)) continue;
        const tree = &file.tree;
        const outline = try Outline.of(gpa, file);
        const test_only = try TestOnly.of(gpa, file, outline);
        const groups = try outline.nodesByFunction(gpa, tree);
        var writer_file = false;
        var it = std.mem.splitScalar(u8, writers, ',');
        while (it.next()) |raw| {
            const entry = std.mem.trim(u8, raw, " ");
            if (entry.len != 0 and pathMatches(file.path, entry)) writer_file = true;
        }
        const report = struct {
            fn add(list: *std.ArrayList(Violation), allocator: Allocator, f: *const File, token: TokenIndex, detail: []const u8) !void {
                try list.append(allocator, .{ .file = f.path, .line = f.line(token), .detail = detail });
            }
        };
        const hits = if (writer_file) writes else violations;
        for (outline.functions, groups) |f, group| {
            if (!productionFunction(file, &test_only, f)) continue;
            var locals: std.ArrayList([]const u8) = .empty;
            const scope: PortScope = .{ .tree = tree, .names = n, .locals = &locals, .fields = fields.items, .returns = returns.items };
            var one: [1]Node.Index = undefined;
            const proto = tree.fullFnProto(&one, tree.nodeData(f.node).node_and_node[0]).?;
            var params = proto.iterate(tree);
            while (params.next()) |param| {
                const name_token = param.name_token orelse continue;
                const type_expr = param.type_expr orelse continue;
                if (n.isType(tree.getNodeSource(type_expr))) try locals.append(gpa, tree.tokenSlice(name_token));
            }
            const returns_port = if (proto.ast.return_type.unwrap()) |return_type|
                n.isType(std.mem.trimStart(u8, tree.getNodeSource(return_type), "!"))
            else
                false;
            for (group.items) |node| {
                const tag = tree.nodeTag(node);
                const first = tree.firstToken(node);
                switch (tag) {
                    .simple_var_decl, .local_var_decl, .aligned_var_decl => {
                        const var_decl = tree.fullVarDecl(node).?;
                        const name = tree.tokenSlice(var_decl.ast.mut_token + 1);
                        if (var_decl.ast.type_node.unwrap()) |type_node| {
                            if (n.isType(tree.getNodeSource(type_node))) try locals.append(gpa, name);
                            continue;
                        }
                        const init = var_decl.ast.init_node.unwrap() orelse continue;
                        if (scope.holds(init)) try locals.append(gpa, name);
                    },
                    .if_simple, .@"if", .while_simple, .while_cont, .@"while" => {
                        const condition, const payload = if (tag == .if_simple or tag == .@"if") blk: {
                            const full = tree.fullIf(node).?;
                            break :blk .{ full.ast.cond_expr, full.payload_token };
                        } else blk: {
                            const full = tree.fullWhile(node).?;
                            break :blk .{ full.ast.cond_expr, full.payload_token };
                        };
                        var token = payload orelse continue;
                        if (tree.tokenTag(token) == .asterisk) token += 1;
                        if (scope.holds(condition)) try locals.append(gpa, tree.tokenSlice(token));
                    },
                    .field_access => {
                        const receiver, const name_token = tree.nodeData(node).node_and_token;
                        const name = tree.tokenSlice(name_token);
                        if (scope.holds(receiver) and inCommaList(store.fields, name)) {
                            try report.add(hits, gpa, file, first, name);
                        } else if (scope.isType(receiver) and inCommaList(store.methods, name)) {
                            // The method through the type, called or not.
                            try report.add(hits, gpa, file, name_token, name);
                        }
                    },
                    .call, .call_comma, .call_one, .call_one_comma => {
                        const call = tree.fullCall(&one, node).?;
                        const callee = call.ast.fn_expr;
                        if (tree.nodeTag(callee) == .field_access) {
                            const receiver, const method_token = tree.nodeData(callee).node_and_token;
                            const method = tree.tokenSlice(method_token);
                            if (inCommaList(store.methods, method) and scope.holds(receiver))
                                try report.add(hits, gpa, file, method_token, method);
                        } else if (fieldBuiltin(tree, callee)) |field| {
                            if ((inCommaList(store.methods, field.name) and scope.isType(field.value)) or
                                (inCommaList(store.fields, field.name) and scope.holds(field.value)))
                                try report.add(hits, gpa, file, first, field.name);
                        }
                        if (writer_file) continue;
                        const callee_name = switch (tree.nodeTag(callee)) {
                            .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
                            .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
                            else => "(expression)",
                        };
                        for (call.ast.params, 0..) |argument, index| {
                            if (!scope.holds(argument) or takesPort(&signatures, callee_name, index)) continue;
                            try report.add(violations, gpa, file, tree.firstToken(argument), try std.fmt.allocPrint(gpa, "passes the port to {s}, whose parameter is not of its type", .{callee_name}));
                        }
                    },
                    else => {
                        if (writer_file) continue;
                        var buffer: [2]Node.Index = undefined;
                        if (tree.fullStructInit(&buffer, node)) |init| {
                            for (init.ast.fields) |value| {
                                const name = tree.tokenSlice(tree.firstToken(value) - 2);
                                if (scope.holds(value) and !containsName(fields.items, name))
                                    try report.add(violations, gpa, file, tree.firstToken(value), try std.fmt.allocPrint(gpa, "copies the port into .{s}", .{name}));
                            }
                        } else if (tree.fullArrayInit(&buffer, node)) |init| {
                            for (init.ast.elements) |value| if (scope.holds(value))
                                try report.add(violations, gpa, file, tree.firstToken(value), "copies the port into a tuple");
                        } else if (tag == .assign) {
                            const target, const value = tree.nodeData(node).node_and_node;
                            if (!scope.holds(value)) continue;
                            if (tree.nodeTag(target) == .identifier) {
                                try locals.append(gpa, tree.tokenSlice(tree.nodeMainToken(target)));
                            } else if (!scope.holds(target)) {
                                try report.add(violations, gpa, file, first, "stores the port in a field of another type");
                            }
                        } else if (tag == .@"return") {
                            const value = tree.nodeData(node).opt_node.unwrap() orelse continue;
                            if (scope.holds(value) and !returns_port)
                                try report.add(violations, gpa, file, first, "returns the port as another type");
                        } else if (isBuiltin(tree, node, "@TypeOf")) {
                            var params_buffer: [2]Node.Index = undefined;
                            const arguments = tree.builtinCallParams(&params_buffer, node) orelse continue;
                            for (arguments) |argument| if (scope.holds(argument))
                                try report.add(violations, gpa, file, first, "names the port's type through @TypeOf");
                        }
                    },
                }
            }
        }
    }
}

// ---------------------------------------------------------------- main

fn parseScope(gpa: Allocator, io: std.Io, runtime: []const u8, task: []const u8, registry: []const u8) !ControlScope {
    var aggregates: std.ArrayList(Aggregate) = .empty;
    var it = std.mem.splitScalar(u8, registry, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " ");
        if (entry.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, entry, '=') orelse return error.BadAggregate;
        var file = try File.load(gpa, io, entry[equals + 1 ..]);
        const fields = (try structFields(gpa, &file, "Runtime")) orelse return error.NoRuntime;
        try aggregates.append(gpa, .{ .field = entry[0..equals], .fields = fields });
    }
    return .{ .task_field = task, .aggregates = try aggregates.toOwnedSlice(gpa), .runtime_path = runtime };
}

pub fn main(init: std.process.Init) !void {
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const gpa = arena_state.allocator();
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(gpa);
    _ = args.skip();
    const command = args.next() orelse return error.Usage;
    var options: std.StringHashMapUnmanaged([]const u8) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--")) {
            try options.put(gpa, arg[2..], args.next() orelse return error.Usage);
        } else try paths.append(gpa, arg);
    }
    var files: std.ArrayList(File) = .empty;
    for (paths.items) |path| try files.append(gpa, try File.load(gpa, io, path));

    var buffer: [1 << 16]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    var out: Output = .{ .writer = &stdout.interface };
    const w = out.writer;
    try w.writeByte('{');
    if (std.mem.eql(u8, command, "functions")) {
        var list: std.ArrayList(Violation) = .empty;
        try functionTypes(gpa, files.items, options.get("capabilities") orelse "", &list);
        try out.violations("violations", list.items);
    } else if (std.mem.eql(u8, command, "exports")) {
        var list: std.ArrayList([]const u8) = .empty;
        try publicDeclarations(gpa, files.items, &list);
        try out.strings("exports", list.items);
    } else if (std.mem.eql(u8, command, "control") or std.mem.eql(u8, command, "commands")) {
        const runtime = options.get("runtime") orelse return error.Usage;
        const scope = try parseScope(gpa, io, runtime, options.get("task") orelse return error.Usage, options.get("aggregates") orelse "");
        if (std.mem.eql(u8, command, "control")) {
            var runtime_file = try File.load(gpa, io, runtime);
            const fields = (try structFields(gpa, &runtime_file, "Runtime")) orelse return error.NoRuntime;
            var report: ControlReport = .{};
            try controlReads(gpa, files.items, &scope, &report);
            try w.writeAll("\"fields\":[");
            for (fields, 0..) |field, i| {
                if (i != 0) try w.writeByte(',');
                try w.writeAll("{\"name\":");
                try out.string(field.name);
                try w.writeAll(",\"type\":");
                try out.string(field.type_text);
                try w.print(",\"line\":{d}}}", .{field.line});
            }
            try w.writeAll("],\"taskCalls\":{");
            for (report.task_calls.keys(), report.task_calls.values(), 0..) |name, count, i| {
                if (i != 0) try w.writeByte(',');
                try out.string(name);
                try w.print(":{d}", .{count});
            }
            try w.writeAll("},");
            try out.violations("reads", report.reads.items);
        } else {
            var list: std.ArrayList(Violation) = .empty;
            try commandShapes(gpa, files.items, &scope, &list);
            try out.violations("violations", list.items);
        }
    } else if (std.mem.eql(u8, command, "reach")) {
        var list: std.ArrayList(Violation) = .empty;
        try reachability(gpa, files.items, &list);
        try out.violations("violations", list.items);
    } else if (std.mem.eql(u8, command, "dispositions")) {
        var list: std.ArrayList(Violation) = .empty;
        try dispositionElses(gpa, files.items, &list);
        try out.violations("violations", list.items);
    } else if (std.mem.eql(u8, command, "history")) {
        const port = options.get("store") orelse return error.Usage;
        const colon = std.mem.lastIndexOfScalar(u8, port, ':') orelse return error.Usage;
        const store: Store = .{
            .path = port[0..colon],
            .type_name = port[colon + 1 ..],
            .modules = options.get("modules") orelse return error.Usage,
            .methods = options.get("methods") orelse return error.Usage,
            .fields = options.get("fields") orelse "",
        };
        var list: std.ArrayList(Violation) = .empty;
        var writes: std.ArrayList(Violation) = .empty;
        try historyWrites(gpa, files.items, &store, options.get("writers") orelse "", &list, &writes);
        try out.violations("violations", list.items);
        try w.writeByte(',');
        try out.violations("writes", writes.items);
    } else return error.Usage;
    try w.writeAll("}\n");
    try w.flush();
}
