//! Small, bounded complement to hover. An analyzer cannot return one constant
//! for a loop variable. Follow literal members and enum captures instead,
//! without running the project's build script or any user code.
const std = @import("std");
const Doc = @import("document.zig");
const Line = @import("zig_notes.zig").Line;
const Ast = std.zig.Ast;
const Node = Ast.Node.Index;
const A = std.mem.Allocator;
const Str = []const u8;
const Reflection = @This();

const max_variants = 16;
pub const Sample = struct {
    start: u32,
    end: u32,
    example_line: ?usize = null,
    values: std.ArrayList(Str) = .empty,
    cases: std.ArrayList(Str) = .empty,
    more: bool = false,
    summary: Str = "",
    details: Str = "",

    fn add(self: *Sample, a: A, value: Str, captures: Str) !void {
        // Equal results can have distinct inputs. Keep those rows in the
        // detail card even when the short inline list is deduplicated.
        if (captures.len != 0) {
            if (self.cases.items.len < max_variants) {
                try self.cases.append(a, try std.fmt.allocPrint(a, "{s}   →   {s}", .{ captures, value }));
            } else self.more = true;
        }
        for (self.values.items) |seen| if (eq(seen, value)) return;
        if (self.values.items.len == max_variants) {
            self.more = true;
            return;
        }
        try self.values.append(a, try a.dupe(u8, value));
    }

    fn finish(self: *Sample, a: A) !void {
        const all = try std.mem.join(a, " | ", self.values.items);
        self.summary = try std.mem.concat(a, u8, &.{ if (self.example_line != null) "≈ " else "", all, if (self.more) " | …" else "" });
        self.details = if (self.cases.items.len != 0) try std.mem.join(a, "\n", self.cases.items) else all;
        if (self.more) self.details = try std.mem.concat(a, u8, &.{ self.details, "\n…" });
    }
};

arena: std.heap.ArenaAllocator.State = .{},
rows: std.AutoHashMapUnmanaged(usize, Sample) = .empty,

pub fn deinit(self: *Reflection, a: A) void {
    self.arena.promote(a).deinit();
    self.* = .{};
}

pub fn clear(self: *Reflection, a: A) void {
    self.rows = .empty;
    var storage = self.arena.promote(a);
    if (!storage.reset(.{ .retain_with_limit = 64 * 1024 })) _ = storage.reset(.free_all);
    self.arena = storage.state;
}

pub fn get(self: *const Reflection, row: usize) ?*const Sample {
    return self.rows.getPtr(row);
}

pub fn edited(self: *Reflection, a: A, rows: @import("edit.zig").Rows) void {
    if (self.rows.count() == 0) return;
    // Samples can refer to call sites elsewhere in the file. Drop them
    // when rows move, otherwise retain only untouched expression ranges.
    if (rows.before != rows.after) return self.clear(a);
    var it = self.rows.iterator();
    while (it.next()) |item| {
        const sample = item.value_ptr;
        if (sample.end <= rows.prefix_bytes) continue;
        if (item.key_ptr.* < rows.oldEnd() or sample.start < rows.old_bytes - rows.suffix_bytes) {
            _ = self.rows.remove(item.key_ptr.*);
            continue;
        }
        sample.start = @intCast(rows.shiftByte(sample.start));
        sample.end = @intCast(rows.shiftByte(sample.end));
    }
}

fn eq(lhs: Str, rhs: Str) bool {
    return std.mem.eql(u8, lhs, rhs);
}

test "reflection distinguishes loop alternatives from a generic call example" {
    const t = std.testing;
    const code =
        \\const std = @import("std");
        \\const Mode = enum { small, large };
        \\const primary: Mode = .small;
        \\const modes = std.enums.values(Mode);
        \\fn Table(comptime rows: anytype) type {
        \\    const first = @tagName(primary);
        \\    const Keys = @TypeOf(@field(rows, first));
        \\    const Key = std.meta.FieldEnum(Keys);
        \\    const ids = std.enums.values(Key);
        \\    for (modes) |mode| {
        \\        const tag = @tagName(mode);
        \\        if (!@hasField(@TypeOf(rows),tag)) @compileError("bad");
        \\        const fields = @field(rows, tag);
        \\        for (ids) |id| {
        \\            const name = @tagName(id);
        \\            if (!@hasField(@TypeOf(fields),name)) @compileError("bad");
        \\            const val: []const u8 = @field(fields, name);
        \\        }
        \\    }
        \\    return struct {};
        \\}
        \\const table = Table(.{.small = .{ .one = "一", .two = "二" }, .large = .{ .two = "TWO", .one = "ONE" }});
        \\fn runtime(m:Mode) void {
        \\    const n = @tagName(m);
        \\}
    ;
    var doc = try Doc.init(t.allocator, "table.zig", code);
    defer doc.deinit();
    doc.zig_preview.enabled = true;
    try doc.reflow(70);
    const r = &doc.index.zig_notes.reflection;
    try t.expect(doc.index.zig_notes.at(&doc, 3).?.kind == .value);
    try t.expect(doc.index.zig_notes.at(&doc, 7).?.kind == .type_value);
    try t.expect(doc.index.zig_notes.at(&doc, 8).?.kind == .value);
    try t.expectEqualStrings("\"small\"", r.get(5).?.summary);
    try t.expectEqualStrings("\"small\" | \"large\"", r.get(10).?.summary);
    try t.expectEqualStrings("≈ true", r.get(11).?.summary);
    try t.expectEqualStrings("rows.small | rows.large", r.get(12).?.summary);
    try t.expectEqualStrings("≈ \"one\" | \"two\"", r.get(14).?.summary);
    try t.expectEqualStrings("≈ true", r.get(15).?.summary);
    try t.expectEqualStrings("≈ \"一\" | \"二\" | \"ONE\" | \"TWO\"", r.get(16).?.summary);
    try t.expect(std.mem.find(u8, r.get(16).?.details, "mode = .large, id = .one   →   \"ONE\"") != null);
    try t.expectEqual(22, r.get(16).?.example_line.?);
    try t.expect(r.get(23) == null);
    try t.expectEqual(0, doc.index.zig_notes.lines.items[23].expr_end);
}

test "reflection fieldNames works on its own in declarations and loops" {
    const t = std.testing;
    const code =
        \\const std = @import("std");
        \\const Options = struct { size: usize, enabled: bool };
        \\const keys = std.meta.fieldNames(Options);
        \\const item = .{ .label = "标题", .value = 2 };
        \\comptime {
        \\    for (std.meta.fieldNames(@TypeOf(item))) |key| {
        \\        _ = key;
        \\    }
        \\}
    ;
    var doc = try Doc.init(t.allocator, "names.zig", code);
    defer doc.deinit();
    doc.zig_preview.enabled = true;
    try doc.reflow(80);
    try t.expectEqualStrings(".{\"size\", \"enabled\"}", doc.zig_preview.get(&doc, 2).?.value);
    try t.expectEqualStrings(".{\"label\", \"value\"}", doc.zig_preview.get(&doc, 5).?.value);
}

pub fn build(self: *Reflection, a: A, scratch: A, doc: *const Doc, tree: *const Ast, lines: []Line) !void {
    const text = doc.text();
    for ([_]Str{ "@tagName", "@field", "@hasField", "std.meta.fieldNames", "std.enums.values", "std.meta.FieldEnum" }) |needle| {
        if (std.mem.find(u8, text, needle) != null) break;
    } else return;
    var temp = std.heap.ArenaAllocator.init(scratch);
    defer temp.deinit();
    var storage = self.arena.promote(a);
    defer self.arena = storage.state;
    var ctx = Context{ .tree = tree, .doc = doc, .lines = lines, .tmp = temp.allocator(), .out = storage.allocator(), .samples = self };
    try ctx.collect();
    var it = self.rows.valueIterator();
    while (it.next()) |s| try s.finish(storage.allocator());
}

// Values borrow tokens only during this pass. A concrete argument in the
// same file is an example, never a claim about every generic instantiation.
const Value = struct {
    data: union(enum) {
        unknown,
        tag: Str,
        string: Str,
        scalar: Str,
        record: Node,
        record_type: Node,
        enumeration: Node,
        tags: Node,
        names: Node,
    } = .unknown,
    example_line: ?usize = null,
};

const Binding = struct { name: Str, value: Value };
const Member = struct { name: Str, init: ?Node = null };

const Context = struct {
    tree: *const Ast,
    doc: *const Doc,
    lines: []Line,
    tmp: A,
    out: A,
    samples: *Reflection,
    bindings: std.ArrayList(Binding) = .empty,
    calls: std.StringHashMapUnmanaged(Node) = .empty,
    budget: usize = 16000,
    limited: bool = false,
    captures: Str = "",

    fn collect(self: *Context) !void {
        const t = self.tree;
        for (1..t.nodes.len) |index| {
            const node: Node = @fromBackingInt(@intCast(index));
            var buf: [1]Node = undefined;
            const call = t.fullCall(&buf, node) orelse continue;
            if (t.nodeTag(call.ast.fn_expr) != .identifier) continue;
            var fields: [2]Node = undefined;
            for (call.ast.params) |arg| {
                if (t.fullStructInit(&fields, arg) == null) continue;
                const name = t.tokenSlice(t.nodeMainToken(call.ast.fn_expr));
                const entry = try self.calls.getOrPut(self.tmp, name);
                if (!entry.found_existing) entry.value_ptr.* = node;
                break;
            }
        }
        for (t.rootDecls()) |node| {
            if (t.fullVarDecl(node) != null) try self.walk(node, true, 0);
        }
        const globals = self.bindings.items.len;
        for (t.rootDecls()) |node| {
            if (self.budget == 0) break;
            if (t.nodeTag(node) == .@"comptime") {
                try self.walk(node, true, 0);
                continue;
            }
            if (t.nodeTag(node) != .fn_decl) continue;
            defer self.bindings.shrinkRetainingCapacity(globals);
            var buf: [1]Node = undefined;
            const proto = t.fullFnProto(&buf, node).?;
            const name = proto.name_token orelse continue;
            var call_buf: [1]Node = undefined;
            const call = if (self.calls.get(t.tokenSlice(name))) |n| t.fullCall(&call_buf, n) else null;
            var params = proto.iterate(t);
            var i: usize = 0;
            while (params.next()) |param| : (i += 1) {
                const tok = param.name_token orelse continue;
                var value: Value = .{};
                if (call) |c| if (i < c.ast.params.len and param.comptime_noalias != null and t.tokenTag(param.comptime_noalias.?) == .keyword_comptime) {
                    const arg = c.ast.params[i];
                    var fields: [2]Node = undefined;
                    if (t.fullStructInit(&fields, arg)) |literal| if (literal.ast.type_expr.unwrap() == null) {
                        value = .{ .data = .{ .record = arg }, .example_line = self.doc.rowAt(t.tokenStart(t.firstToken(c.ast.fn_expr))) + 1 };
                    };
                };
                try self.bind(t.tokenSlice(tok), value);
            }
            const body = t.nodeData(node).node_and_node[1];
            const forced = if (proto.ast.return_type.unwrap()) |ret| eq(t.getNodeSource(ret), "type") else false;
            try self.walk(body, forced, 0);
        }
        if (self.budget == 0) {
            var it = self.samples.rows.valueIterator();
            while (it.next()) |sample| sample.more = true;
        }
    }

    fn bind(self: *Context, name: Str, value: Value) !void {
        try self.bindings.append(self.tmp, .{ .name = name, .value = value });
    }

    fn lookup(self: *Context, name: Str) Value {
        var i = self.bindings.items.len;
        while (i != 0) {
            i -= 1;
            if (self.budget == 0) return .{};
            self.budget -= 1;
            const b = self.bindings.items[i];
            if (eq(b.name, name)) return b.value;
        }
        return .{};
    }

    // Declaration order matters for std.enums.values and std.meta.fieldNames.
    fn member(self: *Context, node: Node, index: usize) ?Member {
        const t = self.tree;
        var buf: [2]Node = undefined;
        if (t.fullStructInit(&buf, node)) |s| {
            if (index >= s.ast.fields.len) return null;
            const field = s.ast.fields[index];
            const tok = t.firstToken(field);
            if (tok < 2 or t.tokenTag(tok - 2) != .identifier) return null;
            return .{ .name = t.tokenSlice(tok - 2), .init = field };
        }
        const container = t.fullContainerDecl(&buf, node) orelse return null;
        var pos: usize = 0;
        for (container.ast.members) |decl| {
            if (self.budget == 0) return null;
            self.budget -= 1;
            const field = t.fullContainerField(decl) orelse continue;
            if (pos == index) return .{ .name = t.tokenSlice(field.ast.main_token) };
            pos += 1;
        }
        return null;
    }

    fn eval(self: *Context, node: Node, depth: usize) Value {
        if (depth >= 20 or self.budget == 0) return .{};
        self.budget -= 1;
        const t = self.tree;
        const tok = t.nodeMainToken(node);
        const word = t.tokenSlice(tok);
        switch (t.nodeTag(node)) {
            .identifier => return self.lookup(word),
            .enum_literal => return .{ .data = .{ .tag = word } },
            .string_literal => return .{ .data = .{ .string = word[1 .. word.len - 1] } },
            .number_literal, .char_literal => return .{ .data = .{ .scalar = word } },
            .grouped_expression => return self.eval(t.nodeData(node).node_and_token[0], depth + 1),
            .@"comptime" => return self.eval(t.nodeData(node).node, depth + 1),
            else => {},
        }
        var buf: [2]Node = undefined;
        if (t.fullStructInit(&buf, node)) |s| {
            if (s.ast.type_expr.unwrap() == null) return .{ .data = .{ .record = node } };
        }
        if (t.fullContainerDecl(&buf, node)) |s| {
            if (t.tokenTag(s.ast.main_token) == .keyword_enum) return .{ .data = .{ .enumeration = node } };
            if (t.tokenTag(s.ast.main_token) == .keyword_struct) {
                // A tuple's field names are numeric, not the type tokens.
                for (s.ast.members) |decl| {
                    if (self.budget == 0) return .{};
                    self.budget -= 1;
                    const field = t.fullContainerField(decl) orelse continue;
                    if (field.ast.tuple_like) return .{};
                    break;
                }
                return .{ .data = .{ .record_type = node } };
            }
        }
        var tmp: [1]Node = undefined;
        if (t.fullCall(&tmp, node)) |call| {
            if (call.ast.params.len != 1) return .{};
            const func = t.getNodeSource(call.ast.fn_expr);
            const v = self.eval(call.ast.params[0], depth + 1);
            const data: @FieldType(Value, "data") = if (eq(func, "std.enums.values") and v.data == .enumeration)
                .{ .tags = v.data.enumeration }
            else if (eq(func, "std.meta.FieldEnum") and v.data == .record_type)
                .{ .enumeration = v.data.record_type }
            else if (eq(func, "std.meta.fieldNames") and v.data == .record_type)
                .{ .names = v.data.record_type }
            else if (eq(func, "std.meta.fieldNames") and v.data == .enumeration)
                .{ .names = v.data.enumeration }
            else
                return .{};
            return .{ .data = data, .example_line = v.example_line };
        }
        const args = t.builtinCallParams(&buf, node) orelse return .{};
        if (args.len == 1) {
            const v = self.eval(args[0], depth + 1);
            if (eq(word, "@tagName") and v.data == .tag) return .{ .data = .{ .string = v.data.tag }, .example_line = v.example_line };
            if (eq(word, "@TypeOf") and v.data == .record) return .{ .data = .{ .record_type = v.data.record }, .example_line = v.example_line };
        }
        if (args.len == 2 and (eq(word, "@field") or eq(word, "@hasField"))) {
            const object = self.eval(args[0], depth + 1);
            const key = self.eval(args[1], depth + 1);
            if (key.data != .string) return .{};
            const example = object.example_line orelse key.example_line;
            const has = eq(word, "@hasField");
            const target = switch (object.data) {
                .record => |r| if (!has) r else return .{},
                .record_type, .enumeration => |r| if (has) r else return .{},
                else => return .{},
            };
            for (0..128) |i| {
                if (self.budget == 0) return .{};
                self.budget -= 1;
                const field = self.member(target, i) orelse {
                    if (has and self.budget != 0) return .{ .data = .{ .scalar = "false" }, .example_line = example };
                    return .{};
                };
                if (!eq(field.name, key.data.string)) continue;
                if (has) return .{ .data = .{ .scalar = "true" }, .example_line = example };
                const init = field.init orelse return .{};
                var v = self.eval(init, depth + 1);
                v.example_line = example orelse v.example_line;
                return v;
            }
        }
        return .{};
    }

    fn fieldList(self: *Context, buf: []u8, src: Node) ?Str {
        var out = std.Io.Writer.fixed(buf);
        out.writeAll(".{") catch return null;
        for (0..max_variants) |i| {
            const field = self.member(src, i) orelse break;
            out.print("{s}\"{s}\"", .{ if (i == 0) "" else ", ", field.name }) catch return null;
        }
        if (self.member(src, max_variants) != null) out.writeAll(", …") catch return null;
        out.writeByte('}') catch return null;
        return out.buffered();
    }

    fn capture(self: *Context, node: Node, value: Value, declaration: ?Ast.TokenIndex) !void {
        const t = self.tree;
        const tok = t.nodeMainToken(node);
        const word = t.tokenSlice(tok);
        const meta_call = t.tokenTag(tok) == .l_paren and (value.data == .names or value.data == .tags or value.data == .enumeration);
        if (!meta_call and (t.tokenTag(tok) != .builtin or (!eq(word, "@tagName") and !eq(word, "@field") and !eq(word, "@hasField")))) return;
        const start = t.tokenStart(t.firstToken(node));
        const row = self.doc.rowAt(start);
        const note = &self.lines[row];
        if (declaration) |name| {
            if (note.end == 0 or note.start != t.tokenStart(name)) return;
            // An enum type or a slice of its values has a known kind even
            // when we don't expand the entire list into an inline preview.
            if (meta_call) {
                note.kind = if (value.data == .enumeration) .type_value else .value;
                note.phase = .compile;
            }
        } else if (note.end != 0) return;
        const last = t.lastToken(node);
        const end = t.tokenStart(last) + @as(u32, @intCast(t.tokenSlice(last).len));
        if (end > self.doc.endOf(row) or (note.expr_end != 0 and (note.expr_start != start or note.expr_end != end))) return;
        var example = value.example_line;
        var tmp: [256]u8 = undefined;
        const label = switch (value.data) {
            .names => |src| self.fieldList(&tmp, src) orelse return,
            .string => |s| std.fmt.bufPrint(&tmp, "\"{s}\"", .{s}) catch return,
            .scalar => |s| s,
            .tag => |s| std.fmt.bufPrint(&tmp, ".{s}", .{s}) catch return,
            .record, .unknown => blk: {
                // The lookup can often be expressed as direct field access
                // even if the generic argument's contents aren't known yet.
                if (!eq(word, "@field")) return;
                var buf: [2]Node = undefined;
                const args = t.builtinCallParams(&buf, node) orelse return;
                if (args.len != 2 or t.nodeTag(args[0]) != .identifier) return;
                const key = self.eval(args[1], 0);
                if (key.data != .string or !std.zig.isValidId(key.data.string)) return;
                example = key.example_line;
                break :blk std.fmt.bufPrint(&tmp, "{s}.{s}", .{ t.getNodeSource(args[0]), key.data.string }) catch return;
            },
            else => return,
        };
        if (label.len == 0 or label.len > 240) return;
        const item = try self.samples.rows.getOrPut(self.out, row);
        if (!item.found_existing) item.value_ptr.* = .{ .start = start, .end = end };
        const sample = item.value_ptr;
        if (sample.start != start or sample.end != end) return;
        if (example) |line| sample.example_line = line;
        sample.more = sample.more or self.limited;
        try sample.add(self.out, label, self.captures);
        if (declaration != null) {
            note.expr_start = start;
            note.expr_end = end;
            note.phase = .compile;
            note.kind = .value;
        }
    }

    fn walk(self: *Context, node: Node, forced: bool, depth: usize) A.Error!void {
        if (depth >= 32 or self.budget == 0) return;
        self.budget -= 1;
        const t = self.tree;
        if (t.fullVarDecl(node)) |v| {
            const name = t.tokenSlice(v.ast.mut_token + 1);
            var value: Value = .{};
            if (t.tokenTag(v.ast.mut_token) == .keyword_const) {
                if (v.ast.init_node.unwrap()) |init| {
                    value = self.eval(init, 0);
                    if (forced or v.comptime_token != null or value.data != .unknown) try self.capture(init, value, v.ast.mut_token + 1);
                }
            }
            try self.bind(name, value);
            return;
        }
        const saved = self.bindings.items.len;
        defer self.bindings.shrinkRetainingCapacity(saved);
        if (t.nodeTag(node) == .@"comptime") return self.walk(t.nodeData(node).node, true, depth + 1);
        var buf: [2]Node = undefined;
        if (t.blockStatements(&buf, node)) |stmts| {
            for (stmts) |stmt| {
                if (self.budget == 0) break;
                try self.walk(stmt, forced, depth + 1);
            }
        } else if (t.fullFor(node)) |loop| {
            if ((!forced and loop.inline_token == null) or loop.ast.inputs.len != 1 or t.tokenTag(loop.payload_token) != .identifier) return;
            const values = self.eval(loop.ast.inputs[0], 0);
            if (values.data == .names) try self.capture(loop.ast.inputs[0], values, null);
            const src = switch (values.data) {
                .tags, .names => |n| n,
                else => return,
            };
            const was_limited = self.limited;
            defer self.limited = was_limited;
            self.limited = was_limited or self.member(src, max_variants) != null;
            const name = t.tokenSlice(loop.payload_token);
            const outer = self.captures;
            defer self.captures = outer;
            var context_buf: [256]u8 = undefined;
            for (0..max_variants) |i| {
                if (self.budget == 0) break;
                const field = self.member(src, i) orelse break;
                const data: @FieldType(Value, "data") = if (values.data == .tags) .{ .tag = field.name } else .{ .string = field.name };
                self.captures = std.fmt.bufPrint(&context_buf, "{s}{s}{s} = {s}{s}{s}", .{ outer, if (outer.len == 0) "" else ", ", name, if (values.data == .tags) "." else "\"", field.name, if (values.data == .tags) "" else "\"" }) catch outer;
                try self.bind(name, .{ .data = data, .example_line = values.example_line });
                try self.walk(loop.ast.then_expr, forced, depth + 1);
                self.bindings.shrinkRetainingCapacity(saved);
            }
        } else if (t.fullIf(node)) |branch| {
            var cond = branch.ast.cond_expr;
            if (t.nodeTag(cond) == .bool_not) cond = t.nodeData(cond).node;
            if (t.tokenTag(t.nodeMainToken(cond)) == .builtin) try self.capture(cond, self.eval(cond, 0), null);
        }
    }
};
