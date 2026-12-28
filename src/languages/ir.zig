//! Structural navigation for LLVM IR, MIR and MLIR. This is deliberately a
//! text index: even a partially lowered module can be explored without a build.
const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;

const Dialect = enum {
    llvm,
    mir,
    mlir,

    fn of(path: []const u8) Dialect {
        const ext = std.fs.path.extension(path);
        if (std.ascii.eqlIgnoreCase(ext, ".mlir")) return .mlir;
        if (std.ascii.eqlIgnoreCase(ext, ".mir")) return .mir;
        return .llvm;
    }

    fn words(self: Dialect) []const u8 {
        return switch (self) {
            .llvm => "define declare target datalayout triple source_filename attributes global constant private internal external linkonce_odr dso_local unnamed_addr align noundef " ++
                "alloca load store getelementptr inbounds atomicrmw cmpxchg fence add sub mul sdiv udiv srem urem shl lshr ashr fadd fsub fmul fdiv and or xor icmp fcmp " ++
                "phi select freeze call tail invoke callbr landingpad br ret switch indirectbr unreachable resume trunc zext sext bitcast ptrtoint inttoptr addrspacecast " ++
                "extractelement insertelement shufflevector extractvalue insertvalue void ptr i1 i8 i16 i32 i64 i128 half float double poison zeroinitializer null",
            .mlir => "module func.func func.call func.return return arith.constant arith.addi arith.addf arith.subi arith.subf arith.muli arith.mulf arith.divsi arith.divf arith.cmpi arith.cmpf arith.index_cast " ++
                "cf.br cf.cond_br scf.for scf.if scf.while scf.yield scf.parallel affine.for affine.load affine.store tensor.empty tensor.extract tensor.insert tensor.cast " ++
                "memref.alloc memref.load memref.store memref.dealloc linalg.generic linalg.fill linalg.matmul vector.transfer_read vector.transfer_write gpu.func llvm.func llvm.call llvm.return " ++
                "tensor vector memref index i1 i8 i16 i32 i64 f16 f32 f64",
            .mir => "name body tracksRegLiveness liveins successors registers alignment stack fixedStack frameInfo machineFunctionInfo constants jumpTable " ++
                "COPY PHI IMPLICIT_DEF INLINEASM REG_SEQUENCE SUBREG_TO_REG INSERT_SUBREG EXTRACT_SUBREG DBG_VALUE RET " ++
                "G_CONSTANT G_FCONSTANT G_ADD G_SUB G_MUL G_LOAD G_STORE G_BR G_BRCOND G_ICMP G_SELECT G_FRAME_INDEX G_PTR_ADD " ++
                "killed dead undef renamable implicit implicit-def early-clobber frame-setup frame-destroy",
        };
    }
};

fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "._-$", c) != null;
}

pub fn complete(a: Allocator, path: []const u8, text: []const u8, offset: usize, index: *const m.Index, out: *m.Completions) !void {
    if (offset > text.len) return;
    var span = m.Span{ .start = offset, .end = offset };
    while (span.start != 0 and word(text[span.start - 1])) span.start -= 1;
    if (span.start != 0 and std.mem.findScalar(u8, "%@#!^", text[span.start - 1]) != null) span.start -= 1;
    while (span.end < text.len and word(text[span.end])) span.end += 1;
    const line_start = if (std.mem.findScalarLast(u8, text[0..span.start], '\n')) |p| p + 1 else 0;
    const left = std.mem.trimStart(u8, text[line_start..span.start], " \t");
    if (std.mem.findScalar(u8, left, ';') != null or std.mem.find(u8, left, "//") != null or
        (Dialect.of(path) == .mir and std.mem.startsWith(u8, left, "#"))) return;
    const prefix = text[span.start..offset];
    var scope: usize = 0;
    for (index.symbols.items) |sym| {
        if (sym.span.start > span.start) break;
        if (sym.kind == 12) scope = sym.span.start + 1;
    }
    var buf: [32]u8 = undefined;
    const scope_prefix = try std.fmt.bufPrint(&buf, "{d}|", .{scope});
    for (index.symbols.items) |sym| {
        if (sym.key.len > sym.name.len and !std.mem.startsWith(u8, sym.key, scope_prefix)) continue;
        if (std.ascii.startsWithIgnoreCase(sym.name, prefix)) try out.add(a, .{ .label = sym.name, .span = span, .detail = sym.detail, .kind = if (sym.kind == 12) 3 else 6 });
    }
    var tokens = std.mem.tokenizeScalar(u8, Dialect.of(path).words(), ' ');
    while (tokens.next()) |name| {
        if (std.ascii.startsWithIgnoreCase(name, prefix)) try out.add(a, .{ .label = name, .kind = 14, .span = span });
    }
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn shortened(line: []const u8) []const u8 {
    var end = @min(144, line.len);
    while (end < line.len and line[end] & 0xc0 == 0x80) end -= 1;
    return line[0..end];
}

fn skipQuoted(text: []const u8, start: usize) ?usize {
    var cursor = start + 1;
    while (cursor < text.len) : (cursor += 1) {
        if (text[cursor] == '"') return cursor + 1;
        if (text[cursor] == '\\') cursor += 1;
    }
    return null;
}

fn blockNumber(name: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, name, "%bb.")) return name;
    var end: usize = 4;
    while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
    return name[0..end];
}

fn localKey(a: Allocator, scope: usize, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{d}|{s}", .{ scope, name });
}

const Parser = struct {
    const Bracket = struct { close: u8, at: usize };
    a: Allocator,
    text: []const u8,
    dialect: Dialect,
    index: *m.Index,
    scope: usize = 0,
    signature: ?usize = null,
    brackets: [512]Bracket = undefined,
    depth: usize = 0,
    aliases: std.StringHashMapUnmanaged(void) = .empty,
    definitions: std.StringHashMapUnmanaged(void) = .empty,

    fn problem(self: *Parser, span: m.Span, message: []const u8) !void {
        if (self.index.diagnostics.items.len < 128) try self.index.diagnostics.append(self.a, .{ .span = span, .message = message });
    }

    fn bracket(self: *Parser, c: u8, at: usize) !void {
        const close: u8 = switch (c) {
            '(' => ')',
            '[' => ']',
            '{' => '}',
            ')', ']', '}' => {
                if (self.depth == 0) return self.problem(.{ .start = at, .end = at + 1 }, "Unexpected closing delimiter");
                self.depth -= 1;
                if (self.signature == self.depth) self.signature = null;
                if (self.depth < self.brackets.len and self.brackets[self.depth].close != c) {
                    try self.problem(.{ .start = at, .end = at + 1 }, "Mismatched closing delimiter");
                }
                return;
            },
            else => return,
        };
        if (self.depth < self.brackets.len) self.brackets[self.depth] = .{ .close = close, .at = at };
        self.depth += 1;
    }

    fn define(self: *Parser, raw: []const u8, name: []const u8, kind: u8, code: []const u8, scoped: bool) !void {
        const span = m.Span.of(self.text, raw);
        if (kind == 12) self.scope = span.start + 1;
        const canonical = if (self.dialect == .mir) blockNumber(name) else name;
        const key = if (scoped) try localKey(self.a, self.scope, canonical) else canonical;
        // A non-SSA MIR file can legitimately define the same register
        // several times. Nested MLIR regions can shadow a value as well.
        if (scoped and self.dialect == .llvm and (try self.definitions.getOrPut(self.a, key)).found_existing)
            try self.problem(span, "Duplicate local SSA definition or block label");
        try self.index.symbols.append(self.a, .{ .name = name, .key = key, .span = span, .kind = kind, .detail = shortened(code) });
    }

    fn use(self: *Parser, token: []const u8) !void {
        const name = if (self.dialect == .mir) blockNumber(token) else token;
        const scoped = (name[0] == '%' or name[0] == '^') and !self.aliases.contains(name);
        const key = if (scoped) try localKey(self.a, self.scope, name) else name;
        try self.index.links.append(self.a, .{ .span = .of(self.text, token), .key = key });
    }

    fn line(self: *Parser, raw: []const u8) !void {
        const code = std.mem.trim(u8, raw, " \r\t");
        if (code.len == 0 or code[0] == ';' or std.mem.startsWith(u8, code, "//")) return;
        const mir = self.dialect == .mir;
        const mlir = self.dialect == .mlir;
        if (mir and code[0] == '#') return;
        if (mir and std.mem.startsWith(u8, code, "name:")) {
            const part = std.mem.sliceTo(code[5..], '#');
            const name = std.mem.trim(u8, part, " \t'\"");
            if (name.len == 0) return self.problem(.of(self.text, code), "Expected a machine function name");
            try self.define(name, name, 12, code, false);
            return;
        }
        if (mir and std.mem.startsWith(u8, code, "bb.")) {
            var end: usize = 3;
            while (end < code.len and word(code[end])) end += 1;
            const label = code[0..end];
            if (std.mem.findScalar(u8, code[end..], ':') == null)
                try self.problem(.of(self.text, label), "Expected ':' after machine block label");
            try self.define(label, try std.fmt.allocPrint(self.a, "%{s}", .{label}), 20, code, true);
            return;
        }
        const base = m.Span.of(self.text, code).start;
        var cursor: usize = 0;
        var function = false;
        var block_arguments = false;
        const equal_pos = std.mem.findScalar(u8, code, '=') orelse 0;
        var symbol_lhs = false;
        while (cursor < code.len) {
            if (self.index.symbols.items.len + self.index.links.items.len >= 100_000) return;
            const i = cursor;
            const ch = code[i];
            if (ch == ';' or (mir and ch == '#') or std.mem.startsWith(u8, code[i..], "//")) break;
            const prefixed = std.mem.findScalar(u8, "%@^!#", ch) != null;
            if (prefixed) cursor += 1;
            if (cursor < code.len and code[cursor] == '"') {
                cursor = skipQuoted(code, cursor) orelse {
                    try self.problem(.of(self.text, code[i..]), "Unterminated IR string");
                    return;
                };
            } else if (cursor < code.len and word(code[cursor])) {
                while (cursor < code.len and word(code[cursor])) cursor += 1;
            } else {
                if (!prefixed) {
                    if (ch == '=') {
                        if (symbol_lhs and std.mem.trim(u8, code[i + 1 ..], " \t").len == 0) try self.problem(.of(self.text, code[i..]), "Expected an operation after '='");
                    }
                    try self.bracket(ch, base + i);
                    cursor += 1;
                }
                continue;
            }
            const token = code[i..cursor];
            const tail = std.mem.trimStart(u8, code[cursor..], " \t");
            const next = if (tail.len == 0) @as(u8, 0) else tail[0];
            if (!prefixed) {
                if (i == 0 and next == ':' and !mlir and !mir) {
                    try self.define(token, try std.fmt.allocPrint(self.a, "%{s}", .{token}), 20, code, true);
                } else if (eq(token, "declare") or eq(token, "define") or (mlir and (eq(token, "func") or std.mem.endsWith(u8, token, ".func")))) {
                    function = true;
                }
                continue;
            }
            if (ch == '@' and function) {
                function = false;
                try self.define(token, token, 12, code, false);
                if (next == '(') self.signature = self.depth;
                continue;
            }
            if (ch == '@' and mlir and (std.mem.startsWith(u8, code, "module ") or std.mem.startsWith(u8, code, "memref.global "))) {
                try self.define(token, token, 2, code, false);
                continue;
            }
            if (ch == '^' and mlir and i == 0 and (next == ':' or next == '(')) {
                try self.define(token, token, 20, code, true);
                block_arguments = true;
                continue;
            }
            if (ch == '%' and next == '=' and std.mem.startsWith(u8, std.mem.trimStart(u8, tail[1..], " \t"), "type")) {
                try self.aliases.put(self.a, token, {});
                try self.define(token, token, 23, code, false);
                continue;
            }
            if (ch == '%' and self.signature != null and self.depth == self.signature.? + 1 and
                (if (mlir) next == ':' else next == ',' or next == ')' or next == 0))
            {
                try self.define(token, token, 13, code, true);
                continue;
            }
            if (ch == '%' and block_arguments and next == ':') {
                try self.define(token, token, 13, code, true);
                continue;
            }
            // MIR uses %0:gr32 = ..., MLIR uses %pair:2 = ... and
            // %left, %right = ... . A colon on an operand is a type.
            const typed = (mir or mlir) and next == ':' and i < equal_pos;
            const multiple = (mlir or mir) and next == ',' and i < equal_pos;
            if (next == '=' or (ch == '%' and (typed or multiple))) {
                symbol_lhs = true;
                try self.define(token, token, if (ch == '@') 14 else 13, code, ch == '%');
                continue;
            }
            if (ch == '#' and i > 0 and word(code[i - 1])) continue;
            try self.use(token);
        }
    }
};

pub fn parse(a: Allocator, path: []const u8, text: []const u8, index: *m.Index) !void {
    var parser = Parser{ .a = a, .dialect = .of(path), .text = text, .index = index };
    defer parser.aliases.deinit(a);
    defer parser.definitions.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        try parser.line(line);
        if (index.symbols.items.len + index.links.items.len >= 100_000) return;
    }
    for (parser.brackets[0..@min(parser.depth, parser.brackets.len, 64)]) |entry|
        try parser.problem(.{ .start = entry.at, .end = entry.at + 1 }, "Unclosed IR delimiter");
}

test "LLVM definitions respect function scope, quoted names, debug strings and forward branches" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\; @not_indexed
        \\@str = constant [6 x i8] c"@skip"
        \\define i32 @"first test"(i32 %a) {
        \\  %val = add i32 %a, 1
        \\  br label %exit
        \\exit:
        \\  ret i32 %val
        \\}
        \\define i32 @second(i32 %a) {
        \\  %val = call i32 @"first test"(i32 %a)
        \\  ret i32 %val
        \\}
    ;
    var index: m.Index = .{};
    try parse(a, "test.ll", text, &index);
    try t.expectEqual(0, index.diagnostics.items.len);
    try t.expect(index.find("@skip") == null and index.find("@not_indexed") == null);
    const block = index.linkAt(std.mem.find(u8, text, "%exit").?).?;
    try t.expectEqualStrings("exit", index.find(block.key).?.span.slice(text));
    const last = index.linkAt(std.mem.findLast(u8, text, "%val").?).?;
    try t.expectEqual(std.mem.find(u8, text, "%val = call").?, index.find(last.key).?.span.start);
    try t.expect(index.find("@\"first test\"") != null);
    var out: m.Completions = .{};
    try complete(a, "test.ll", text, last.span.start + 2, &index, &out);
    try t.expectEqual(1, out.items.items.len);
    try t.expectEqualStrings("%val", out.items.items[0].label);
}

test "MIR block suffixes, virtual register classes and MLIR multi-result values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index: m.Index = .{};
    const text = "---\nname: add\nbody: |\n  bb.0.entry:\n    %0:gr32 = COPY $eax\n    JMP_1 %bb.1\n  bb.1.exit:\n    $eax = COPY %0\n...";
    try parse(a, "x.mir", text, &index);
    try t.expectEqual(0, index.diagnostics.items.len);
    try t.expectEqualStrings("%bb.1.exit", index.find(index.linkAt(std.mem.find(u8, text, "%bb.1").?).?.key).?.name);
    try t.expectEqualStrings("%0", index.find(index.linkAt(std.mem.findLast(u8, text, "%0").?).?.key).?.name);
    const module = "func.func @main(%in: i32) {\n  %out:2 = test.multi %in : i32 // ignore %fake\n  return %out#1 : i32\n}\n";
    index = .{};
    try parse(a, "x.mlir", module, &index);
    try t.expectEqual(0, index.diagnostics.items.len);
    try t.expectEqualStrings("%out", index.find(index.linkAt(std.mem.findLast(u8, module, "%out").?).?.key).?.name);
    try t.expectEqualStrings("%in", index.find(index.linkAt(std.mem.findLast(u8, module, "%in").?).?.key).?.name);
    try t.expectEqual(2, index.links.items.len);
    var out: m.Completions = .{};
    try complete(a, "x.mlir", "arith.ad", 8, &index, &out);
    try t.expectEqualStrings("arith.addi", out.items.items[0].label);
}

test "IR malformed input gets bounded diagnostics" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "define @broken() {\n %x =\n", "(\"]", "]", "%v = add i32 0, 1\n%v = add i32 0, 1\n" }) |sample| {
        var index: m.Index = .{};
        try parse(arena.allocator(), "x.ll", sample, &index);
        try t.expect(index.diagnostics.items.len != 0 and index.diagnostics.items.len <= 128);
    }
}
