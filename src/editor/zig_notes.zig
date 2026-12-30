//! Reading aids for Zig. Record only what the syntax guarantees. A normal
//! function body has no single evaluation phase across all call sites.
const std = @import("std");
const Doc = @import("document.zig");
const Ast = std.zig.Ast;
const Node = Ast.Node.Index;
const Str = []const u8;
const Notes = @This();
const Reflection = @import("zig_reflection.zig");
const A = std.mem.Allocator;
const preview_words = @import("syntax.zig").words("@TypeOf @typeInfo @typeName @sizeOf @bitSizeOf @alignOf @offsetOf @bitOffsetOf @hasField @hasDecl @FieldType @Vector @Int comptime @tagName @field");
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub const Phase = enum { unknown, compile, caller, storage, external, unroll };
pub const Kind = enum { unknown, value, type_value, type_function };
pub const Line = struct {
    phase: Phase = .unknown,
    kind: Kind = .unknown,
    start: u32 = 0,
    end: u32 = 0,
    expr_start: u32 = 0,
    expr_end: u32 = 0,
    in_block: bool = false,
    generic: bool = false,
    fn empty(self: Line) bool {
        return self.phase == .unknown and self.kind == .unknown;
    }
};
lines: std.ArrayList(Line) = .empty,
reflection: Reflection = .{},

pub fn deinit(self: *Notes, a: A) void {
    self.reflection.deinit(a);
    self.lines.deinit(a);
}

pub fn clear(self: *Notes, a: A) void {
    self.lines.clearRetainingCapacity();
    self.reflection.clear(a);
}

pub fn edited(self: *Notes, a: A, rows: @import("edit.zig").Rows, doc: *const Doc) !void {
    if (self.lines.items.len == 0) return;
    if (self.lines.items.len != rows.before or doc.text().len > @import("syntax.zig").max_zig_analysis_bytes) return self.clear(a);
    const head = self.lines.items[rows.first];
    try rows.moveTail(a, &self.lines);
    @memset(self.lines.items[rows.first..rows.newEnd()], .{});
    // An edit in an initializer need not hide its declaration or phase.
    if (head.end > 0 and head.end < rows.prefix_bytes) {
        self.lines.items[rows.first] = head;
    }
    for (self.lines.items[0..@min(rows.first + 1, rows.newEnd())]) |*note| {
        if (note.expr_end > rows.prefix_bytes) {
            note.expr_start = 0;
            note.expr_end = 0;
        }
    }
    if (rows.old_bytes != rows.new_bytes) {
        for (self.lines.items[rows.newEnd()..]) |*note| {
            if (note.end == 0) continue;
            note.start = @intCast(rows.shiftByte(note.start));
            note.end = @intCast(rows.shiftByte(note.end));
            if (note.expr_end != 0) {
                note.expr_start = @intCast(rows.shiftByte(note.expr_start));
                note.expr_end = @intCast(rows.shiftByte(note.expr_end));
            }
        }
    }
    self.reflection.edited(a, rows);
}

fn tokenIs(tree: *const Ast, node: Node, name: Str) bool {
    return tree.nodeTag(node) == .identifier and eq(tree.tokenSlice(tree.nodeMainToken(node)), name);
}

fn isTypeFunction(tree: *const Ast, proto: Ast.full.FnProto) bool {
    const ret = proto.ast.return_type.unwrap() orelse return false;
    return tokenIs(tree, ret, "type");
}

const Names = std.StringHashMapUnmanaged(Kind);
fn classify(tree: *const Ast, init: Node, functions: *const Names) Line {
    var n = init;
    var result: Line = .{};
    while (true) {
        const token = tree.nodeMainToken(n);
        const ct_type = Line{ .phase = .compile, .kind = .type_value };
        const ct_value = Line{ .phase = .compile, .kind = .value };
        var buf: [2]Node = undefined;
        if (tree.fullContainerDecl(&buf, n) != null) return ct_type;
        switch (tree.nodeTag(n)) {
            .@"comptime" => {
                result.phase = .compile;
                n = tree.nodeData(n).node;
                continue;
            },
            .grouped_expression => {
                n = tree.nodeData(n).node_and_token[0];
                continue;
            },
            .array_type, .array_type_sentinel, .ptr_type, .ptr_type_aligned, .ptr_type_sentinel, .ptr_type_bit_range, .optional_type, .error_union, .error_set_decl, .fn_proto, .fn_proto_simple, .fn_proto_multi, .fn_proto_one => return ct_type,
            .number_literal, .string_literal, .char_literal, .multiline_string_literal, .enum_literal, .error_value => return ct_value,
            .identifier => {
                const word = tree.tokenSlice(token);
                if (eq(word, "true") or eq(word, "false") or eq(word, "null") or eq(word, "undefined")) return ct_value;
                if (std.zig.primitives.isPrimitive(word) or functions.get(word) == .type_value) return ct_type;
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = tree.tokenSlice(token);
                if (eq(name, "@import") and token + 2 < tree.tokens.len and std.mem.endsWith(u8, tree.tokenSlice(token + 2), ".zon\"")) return ct_value;
                for ([_]Str{ "@import", "@This", "@TypeOf", "@Vector", "@Int", "@Pointer", "@SpirvType", "@cImport", "@FieldType", "@EnumLiteral", "@Struct", "@Union", "@Enum", "@Tuple", "@Fn" }) |builtin| if (eq(name, builtin)) return ct_type;
                for ([_]Str{ "@sizeOf", "@alignOf", "@bitSizeOf", "@typeInfo", "@typeName", "@offsetOf", "@bitOffsetOf", "@hasDecl", "@hasField", "@embedFile", "@src" }) |builtin| if (eq(name, builtin)) return ct_value;
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                var call_buf: [1]Node = undefined;
                const callee = tree.fullCall(&call_buf, n).?.ast.fn_expr;
                if (tree.nodeTag(callee) == .identifier and functions.get(tree.tokenSlice(tree.nodeMainToken(callee))) == .type_function) return ct_type;
            },
            .struct_init, .struct_init_comma, .struct_init_one, .struct_init_one_comma, .struct_init_dot, .struct_init_dot_comma, .struct_init_dot_two, .struct_init_dot_two_comma, .array_init, .array_init_comma, .array_init_one, .array_init_one_comma, .array_init_dot, .array_init_dot_comma, .array_init_dot_two, .array_init_dot_two_comma => result.kind = .value,
            else => {},
        }
        return result;
    }
}

fn variable(tree: *const Ast, v: Ast.full.VarDecl, global: bool, functions: *const Names) Line {
    const constant = tree.tokenTag(v.ast.mut_token) == .keyword_const;
    const external = if (v.extern_export_token) |token| tree.tokenTag(token) == .keyword_extern else false;
    var note = if (v.ast.init_node.unwrap()) |n| classify(tree, n, functions) else Line{};
    if (v.ast.type_node.unwrap()) |ty| {
        if (tokenIs(tree, ty, "type")) return .{ .phase = .compile, .kind = .type_value };
        if (tokenIs(tree, ty, "comptime_int") or tokenIs(tree, ty, "comptime_float")) return .{ .phase = .compile, .kind = .value };
        if (tree.nodeTag(ty) == .identifier and std.zig.primitives.isPrimitive(tree.tokenSlice(tree.nodeMainToken(ty)))) note.kind = .value;
    }
    if (external or (global and !constant)) return .{ .phase = .storage, .kind = .value };
    if (!constant) note = .{ .phase = .caller, .kind = .value };
    if (global or v.comptime_token != null) note.phase = .compile;
    if (note.phase == .unknown) note.phase = .caller;
    return note;
}

test "Zig notes distinguish a type from a comptime value and an ordinary call" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "read.zig",
        \\const std = @import("std");
        \\const C = struct { x: i32 };
        \\const bits = @sizeOf(C);
        \\var global: u32 = 1;
        \\fn Box(comptime T: type) type { return struct { v:T }; }
        \\const IntBox = Box(i32);
        \\fn show(n: u32) void {
        \\    const x: u32 = n;
        \\    const T = @TypeOf(x);
        \\    comptime {
        \\        var k: u8 = 1;
        \\        k += 1;
        \\    }
        \\    inline for (0..2) |_| {}
        \\    const z = comptime @sizeOf(T);
        \\}
        \\const Alias = C;
        \\fn Make(comptime size: usize) type {
        \\    const count = size + 1;
        \\    return struct {
        \\        fn inner(n: u32) void {
        \\            const a: u32 = n;
        \\        }
        \\    };
        \\}
    );
    defer doc.deinit();
    try doc.index.update(&doc);
    const notes = &doc.index.zig_notes;
    for ([_]usize{ 0, 1, 5, 8 }) |row| try t.expectEqual(Kind.type_value, notes.at(&doc, row).?.kind);
    try t.expectEqual(Phase.storage, notes.at(&doc, 3).?.phase);
    try t.expectEqual(Kind.type_function, notes.at(&doc, 4).?.kind);
    try t.expectEqual(Phase.caller, notes.at(&doc, 7).?.phase);
    try t.expectEqual(Kind.value, notes.at(&doc, 7).?.kind);
    for ([_]usize{ 2, 10, 14 }) |row| try t.expectEqual(Phase.compile, notes.at(&doc, row).?.phase);
    try t.expect(notes.at(&doc, 11).?.in_block);
    try t.expectEqual(Phase.unroll, notes.at(&doc, 13).?.phase);
    try t.expectEqual(Kind.type_value, notes.at(&doc, 16).?.kind);
    try t.expectEqual(Phase.compile, notes.at(&doc, 18).?.phase);
    try t.expectEqual(Phase.caller, notes.at(&doc, 21).?.phase);
}

// Methods nested in the result of a type factory have their own context.
const Region = struct {
    start: u32,
    end: u32,
    forced: bool,
    fn earlier(_: void, x: Region, y: Region) bool {
        return x.start < y.start;
    }
};

pub fn build(self: *Notes, persistent: A, a: A, doc: *const Doc, tree: *const Ast) !void {
    try self.lines.resize(persistent, doc.lineCount());
    @memset(self.lines.items, .{});
    const globals = try a.alloc(bool, tree.nodes.len);
    defer a.free(globals);
    @memset(globals, false);
    var functions: Names = .empty;
    defer functions.deinit(a);
    var regions: std.ArrayList(Region) = .empty;
    defer regions.deinit(a);
    for (0..tree.nodes.len) |i| {
        const n: Node = @fromBackingInt(@intCast(i));
        var buf: [2]Node = undefined;
        if (tree.fullContainerDecl(&buf, n)) |container| for (container.ast.members) |member| {
            globals[@backingInt(member)] = true;
        };
        if (tree.nodeTag(n) == .fn_decl) {
            var tmp: [1]Node = undefined;
            const proto = tree.fullFnProto(&tmp, n).?;
            const name = proto.name_token orelse continue;
            const note = &self.lines.items[doc.rowAt(tree.tokenStart(name))];
            const factory = isTypeFunction(tree, proto);
            note.phase = if (factory) .compile else .caller;
            if (factory) {
                note.kind = .type_function;
                note.start = tree.tokenStart(name);
                note.end = note.start + @as(u32, @intCast(tree.tokenSlice(name).len));
            }
            if (proto.extern_export_inline_token) |tok| if (tree.tokenTag(tok) == .keyword_export) {
                note.phase = .external;
            };
            if (tree.errors.len != 0) continue;
            const body = tree.nodeData(n).node_and_node[1];
            try regions.append(a, .{ .start = tree.tokenStart(tree.firstToken(body)), .end = tree.tokenStart(tree.lastToken(body)), .forced = factory });
            var params = proto.iterate(tree);
            while (params.next()) |param| {
                const tok = param.name_token orelse continue;
                const ty = if (param.type_expr) |expr| tokenIs(tree, expr, "type") else false;
                const ct = if (param.comptime_noalias) |t| tree.tokenTag(t) == .keyword_comptime else false;
                if (!ct and !ty) continue;
                note.generic = true;
                const p = &self.lines.items[doc.rowAt(tree.tokenStart(tok))];
                if (p != note) p.* = .{ .phase = .compile, .kind = if (ty) .type_value else .value, .start = tree.tokenStart(tok), .end = tree.tokenStart(tok) + @as(u32, @intCast(tree.tokenSlice(tok).len)) };
            }
        }
        if (tree.nodeTag(n) == .@"comptime" and tree.errors.len == 0) {
            const token = tree.nodeMainToken(n);
            const row = doc.rowAt(tree.tokenStart(token));
            if (tree.tokenTag(token + 1) == .l_brace) {
                self.lines.items[row].phase = .compile;
                try regions.append(a, .{ .start = tree.tokenStart(token), .end = tree.tokenStart(tree.lastToken(n)), .forced = true });
            }
        }
    }
    for (tree.rootDecls()) |n| {
        if (tree.nodeTag(n) != .fn_decl) continue;
        var buf: [1]Node = undefined;
        const proto = tree.fullFnProto(&buf, n).?;
        if (isTypeFunction(tree, proto)) if (proto.name_token) |name| try functions.put(a, tree.tokenSlice(name), .type_function);
    }
    std.mem.sort(Region, regions.items, {}, Region.earlier);
    for (regions.items) |r| {
        const first = doc.rowAt(r.start);
        const last = doc.rowAt(r.end);
        for (self.lines.items[first .. last + 1]) |*line| line.in_block = r.forced;
    }
    for (tree.rootDecls()) |n| {
        const v = tree.fullVarDecl(n) orelse continue;
        if (tree.tokenTag(v.ast.mut_token) != .keyword_const) continue;
        if (variable(tree, v, true, &functions).kind == .type_value) try functions.put(a, tree.tokenSlice(v.ast.mut_token + 1), .type_value);
    }
    for (tree.nodes.items(.tag)[1..], 1..) |tag, i| {
        const n: Node = @fromBackingInt(@intCast(i));
        switch (tag) {
            .@"for", .for_simple, .@"while", .while_simple, .while_cont => {
                const inline_tok = if (tree.fullFor(n)) |loop| loop.inline_token else tree.fullWhile(n).?.inline_token;
                if (inline_tok) |tok| self.lines.items[doc.rowAt(tree.tokenStart(tok))].phase = .unroll;
                continue;
            },
            .global_var_decl, .local_var_decl, .aligned_var_decl, .simple_var_decl => {},
            else => continue,
        }
        const v = tree.fullVarDecl(n).?;
        const name = v.ast.mut_token + 1;
        if (name >= tree.tokens.len or tree.tokenTag(name) != .identifier or eq(tree.tokenSlice(name), "_")) continue;
        const start = tree.tokenStart(name);
        const row = doc.rowAt(start);
        const line = &self.lines.items[row];
        if (line.generic or line.kind == .type_function or line.start != 0) continue;
        var note = variable(tree, v, globals[i], &functions);
        note.in_block = line.in_block;
        if (line.in_block and !globals[i]) note.phase = .compile;
        note.start = start;
        note.end = start + @as(u32, @intCast(tree.tokenSlice(name).len));
        if (tree.errors.len == 0 and tree.tokenTag(v.ast.mut_token) == .keyword_const) {
            if (v.ast.init_node.unwrap()) |init_node| {
                const first = tree.firstToken(init_node);
                const word = tree.tokenSlice(first);
                if (preview_words.has(word) and (note.phase == .compile or (!eq(word, "@tagName") and !eq(word, "@field")))) {
                    // Both builtins also operate on runtime data. A hover of
                    // such a variable supplies its type, not an initializer.
                    if (eq(word, "@tagName")) note.kind = .value;
                    const last = tree.lastToken(init_node);
                    note.expr_start = tree.tokenStart(first);
                    note.expr_end = tree.tokenStart(last) + @as(u32, @intCast(tree.tokenSlice(last).len));
                }
            }
        }
        line.* = note;
    }
    if (tree.errors.len == 0) try self.reflection.build(persistent, a, doc, tree, self.lines.items);
}

pub fn at(self: *const Notes, doc: *const Doc, row: usize) ?Line {
    if (row >= self.lines.items.len) return null;
    var note = self.lines.items[row];
    if (note.empty() and !note.in_block) return null;
    if (note.kind == .unknown and note.end > note.start) {
        const start = doc.startOf(row);
        const spans = doc.semantic.line(doc.revision, doc.text().len, start);
        var sem = spans;
        var end: usize = note.end - start;
        if (sem.overlay(note.start - start, &end, .normal) == .type_name) {
            note.kind = .type_value;
            note.phase = .compile;
        } else for (doc.inlay_hints.line(doc.revision, row)) |*item| {
            if (item.kind != .type_hint or item.byte != note.end - start) continue;
            const ty = std.mem.trim(u8, item.text(), ": \t");
            if (ty.len == 0 or eq(ty, "unknown") or eq(ty, "anytype")) continue;
            note.kind = if (eq(ty, "type")) .type_value else .value;
            if (note.kind == .type_value or eq(ty, "comptime_int") or eq(ty, "comptime_float")) note.phase = .compile;
            break;
        }
    }
    return note;
}
