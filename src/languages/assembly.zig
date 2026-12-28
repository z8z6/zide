//! File-local assembly assistance. Parsing is syntax-only and never consults
//! build commands, invokes an assembler or expands macros from the workspace.
const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Span = m.Span;
const eq = std.ascii.eqlIgnoreCase;
const pairs = [_]struct { []const u8, []const u8 }{
    .{ "mov", "MOV · Copy the source value to the destination." },
    .{ "movsx", "MOVSX · Copy a signed value into a wider register." },
    .{ "movsxd", "MOVSXD · Sign-extend a 32-bit value to 64 bits." },
    .{ "movzx", "MOVZX · Copy a value and zero the upper bits." },
    .{ "lea", "LEA · Calculate an address without reading memory." },
    .{ "xchg", "XCHG · Exchange the two operands." },
    .{ "push", "PUSH · Place a value on the stack." },
    .{ "pop", "POP · Remove the top value from the stack." },
    .{ "add", "ADD · Add two values." },
    .{ "adc", "ADC · Add with carry." },
    .{ "sub", "SUB · Subtract two values." },
    .{ "sbb", "SBB · Subtract with borrow." },
    .{ "inc", "INC · Increment by one." },
    .{ "dec", "DEC · Decrement by one." },
    .{ "mul", "MUL · Multiply values." },
    .{ "imul", "IMUL · Signed multiplication." },
    .{ "div", "DIV · Divide values." },
    .{ "idiv", "IDIV · Signed division." },
    .{ "neg", "NEG · Negate a value." },
    .{ "and", "AND · Bitwise conjunction." },
    .{ "or", "OR · Bitwise disjunction." },
    .{ "xor", "XOR · Bitwise exclusive OR." },
    .{ "not", "NOT · Invert all bits." },
    .{ "shl", "SHL · Shift bits left." },
    .{ "shr", "SHR · Logical right shift." },
    .{ "sal", "SAL · Arithmetic left shift." },
    .{ "sar", "SAR · Arithmetic right shift." },
    .{ "rol", "ROL · Rotate bits left." },
    .{ "ror", "ROR · Rotate bits right." },
    .{ "test", "TEST · Set flags from the bitwise AND of the operands." },
    .{ "cmp", "CMP · Compare values and update flags." },
    .{ "jmp", "JMP · Unconditional jump." },
    .{ "je", "JE · Jump if equal." },
    .{ "jne", "JNE · Jump if not equal." },
    .{ "jz", "JZ · Jump if zero." },
    .{ "jnz", "JNZ · Jump if not zero." },
    .{ "jg", "JG · Jump if greater (signed)." },
    .{ "jge", "JGE · Jump if greater or equal (signed)." },
    .{ "jl", "JL · Jump if less (signed)." },
    .{ "jle", "JLE · Jump if less or equal (signed)." },
    .{ "ja", "JA · Jump if above (unsigned)." },
    .{ "jae", "JAE · Jump if above or equal (unsigned)." },
    .{ "jb", "JB · Jump if below (unsigned)." },
    .{ "jbe", "JBE · Jump if below or equal (unsigned)." },
    .{ "jc", "JC · Jump if carry is set." },
    .{ "jnc", "JNC · Jump if carry is clear." },
    .{ "loop", "LOOP · Decrement the counter and branch if nonzero." },
    .{ "call", "CALL · Invoke a subroutine." },
    .{ "ret", "RET · Return from a subroutine." },
    .{ "leave", "LEAVE · Tear down the current stack frame." },
    .{ "nop", "NOP · No operation." },
    .{ "ldr", "LDR · Load a value into a register." },
    .{ "str", "STR · Store a register value." },
    .{ "ldp", "LDP · Load a pair of registers." },
    .{ "stp", "STP · Store a pair of registers." },
    .{ "adr", "ADR · Form a PC-relative address." },
    .{ "adrp", "ADRP · Form a PC-relative page address." },
    .{ "b", "B · Branch to a target." },
    .{ "bl", "BL · Branch and save the return address." },
    .{ "bx", "BX · Branch to a register address." },
    .{ "cbz", "CBZ · Branch if the register is zero." },
    .{ "cbnz", "CBNZ · Branch if the register is nonzero." },
    .{ "beq", "BEQ · Branch if equal." },
    .{ "bne", "BNE · Branch if not equal." },
    .{ "addi", "ADDI · Add an immediate value." },
    .{ "li", "LI · Load an immediate value." },
    .{ "la", "LA · Load an address." },
    .{ "j", "J · Jump to a target." },
    .{ "jal", "JAL · Jump and save the return address." },
    .{ ".text", "Select the code section." },
    .{ ".data", "Select the initialized data section." },
    .{ ".bss", "Select the zero-initialized data section." },
    .{ ".section", "Select a named section." },
    .{ ".globl", "Mark a symbol as externally visible." },
    .{ ".global", "Mark a symbol as externally visible." },
    .{ ".type", "Set the symbol type." },
    .{ ".size", "Set the symbol size." },
    .{ ".align", "Align the next item." },
    .{ ".byte", "Emit byte values." },
    .{ ".word", "Emit word values." },
    .{ ".long", "Emit 32-bit values." },
    .{ ".quad", "Emit 64-bit values." },
    .{ ".ascii", "Emit string bytes." },
    .{ ".asciz", "Emit string bytes followed by a zero." },
    .{ "global", "Export a symbol." },
    .{ "extern", "Declare a symbol defined elsewhere." },
    .{ "section", "Select a named section." },
    .{ "bits", "Select the target instruction size." },
    .{ "db", "Declare bytes." },
    .{ "dw", "Declare 16-bit words." },
    .{ "dd", "Declare 32-bit words." },
    .{ "dq", "Declare 64-bit words." },
};

const WordMap = std.StaticStringMapWithEql([]const u8, std.static_string_map.eqlAsciiIgnoreCase);
const opcodes = WordMap.initComptime(pairs);
fn instruction(word: []const u8) ?[]const u8 {
    if (opcodes.get(word)) |detail| return detail;
    // AT&T syntax uses a byte/word/long/quad operand-size suffix.
    if (word.len >= 3 and std.mem.findScalar(u8, "bwlqBWLQ", word[word.len - 1]) != null)
        return opcodes.get(word[0 .. word.len - 1]);
    return null;
}

const families = [_]struct { []const u8, []const u8 }{
    .{ "rax rbx rcx rdx rsi rdi rbp rsp rip r8 r9 r10 r11 r12 r13 r14 r15", "64-bit register" },
    .{ "eax ebx ecx edx esi edi ebp esp eip r8d r9d r10d r11d r12d r13d r14d r15d", "32-bit register" },
    .{ "ax bx cx dx si di bp sp ip r8w r9w r10w r11w r12w r13w r14w r15w", "Word register" },
    .{ "al ah bl bh cl ch dl dh sil dil bpl spl r8b r9b r10b r11b r12b r13b r14b r15b", "Byte register" },
    .{ "xmm0 xmm1 xmm2 xmm3 xmm4 xmm5 xmm6 xmm7 xmm8 xmm9 xmm10 xmm11 xmm12 xmm13 xmm14 xmm15", "128-bit vector register" },
    .{ "x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 x15 x16 x17 x18 x19 x20 x21 x22 x23 x24 x25 x26 x27 x28 x29 x30 x31", "Integer register" },
    .{ "w0 w1 w2 w3 w4 w5 w6 w7 w8 w9 w10 w11 w12 w13 w14 w15 w16 w17 w18 w19 w20 w21 w22 w23 w24 w25 w26 w27 w28 w29 w30", "32-bit register" },
    .{ "lr fp pc xzr wzr r0 r1 r2 r3 r4 r5 r6 r7", "Register" },
};

// Use the same register catalog for ordered completions and constant, small
// lookups on the parser's hot path. Do not split it again for every operand.
const registers = blk: {
    @setEvalBranchQuota(100000);
    var count = 0;
    for (families) |family| count += 1 + std.mem.countScalar(u8, family[0], ' ');
    var entries: [count]struct { []const u8, []const u8 } = undefined;
    var n = 0;
    for (families) |family| {
        var words = std.mem.tokenizeScalar(u8, family[0], ' ');
        while (words.next()) |item| {
            entries[n] = .{ item, family[1] };
            n += 1;
        }
    }
    break :blk WordMap.initComptime(entries);
};

fn wordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '@' or c == '?' or c >= 0x80;
}

fn digits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn member(s: []const u8, words: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |word| if (eq(word, s)) return true;
    return false;
}

/// Tokens retain slices into the original UTF-8 document. An unterminated
/// string suppresses name detection until the next line, a block comment
/// until */. A hash followed by a digit is an ARM immediate.
const Lexer = struct {
    line: []const u8,
    pos: usize = 0,
    block: bool = false,
    ignored: bool = false,

    fn next(self: *Lexer) ?[]const u8 {
        const line = self.line;
        while (self.pos < line.len) {
            const start = self.pos;
            if (self.block) {
                const end = std.mem.findPos(u8, line, start, "*/") orelse return null;
                self.block = false;
                self.pos = end + 2;
                continue;
            }
            const c = line[start];
            self.pos += 1;
            if (std.ascii.isWhitespace(c)) continue;
            const more = if (self.pos < line.len) line[self.pos] else 0;
            if (c == '/' and more == '*') {
                self.pos += 1;
                self.block = true;
                continue;
            }
            if (c == ';' or (c == '/' and more == '/') or (c == '#' and !std.ascii.isDigit(more) and more != '-')) {
                self.ignored = true;
                self.pos = line.len;
                return null;
            }
            if (c == '"' or c == '\'') {
                self.ignored = true;
                while (self.pos < line.len) {
                    const q = line[self.pos];
                    self.pos += 1;
                    if (q == c) {
                        self.ignored = false;
                        break;
                    }
                    if (q == '\\' and self.pos < line.len) self.pos += 1;
                }
                continue;
            }
            if (wordByte(c)) {
                while (self.pos < line.len and wordByte(line[self.pos])) self.pos += 1;
            }
            return line[start..self.pos];
        }
        return null;
    }
};

const Parser = struct {
    a: Allocator,
    text: []const u8,
    index: *m.Index,
    gas: bool,
    scope: []const u8 = "",
    anonymous: usize = 0,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    numbered: std.StringHashMapUnmanaged(usize) = .empty,

    fn key(self: *Parser, name: []const u8, declaration: bool) ![]const u8 {
        if (!self.gas and (if (declaration) eq(name, "@@") else (eq(name, "@F") or eq(name, "@B")))) {
            if (declaration) self.anonymous += 1;
            const target = self.anonymous + @as(usize, @intFromBool(eq(name, "@F")));
            return std.fmt.allocPrint(self.a, "@@#{d}", .{target});
        }
        // GAS permits any number of definitions of a numeric label. 3f
        // points to the next 3: and 3b to the most recent one.
        if (self.gas and std.ascii.isDigit(name[0])) {
            const last = name[name.len - 1];
            if (!declaration and last != 'b' and last != 'f') return "";
            const number = if (declaration) name else name[0 .. name.len - 1];
            if (!digits(number)) return "";
            const count = try self.numbered.getOrPut(self.a, number);
            if (!count.found_existing) count.value_ptr.* = 0;
            if (declaration) count.value_ptr.* += 1;
            const occurrence = count.value_ptr.* + @as(usize, @intFromBool(!declaration and last == 'f'));
            return std.fmt.allocPrint(self.a, "{s}#{d}", .{ number, occurrence });
        }
        if (name[0] == '.') {
            // A NASM .local belongs to its preceding non-local label.
            // GAS .L symbols, in contrast, are scoped to the source file.
            if (!self.gas and self.scope.len != 0 and !std.mem.startsWith(u8, name, ".."))
                return std.mem.concat(self.a, u8, &.{ self.scope, name });
        }
        return name;
    }

    fn define(self: *Parser, name: []const u8, kind: u8, detail: []const u8, replace: bool) !void {
        const span = Span.of(self.text, name);
        if (!self.gas and (kind == 12 or kind == 13) and name[0] != '.' and !digits(name) and !eq(name, "@@")) {
            // Avoid multiplying a malformed, very long parent name into every
            // local symbol or reference in the remainder of the document.
            self.scope = if (name.len <= 256) name else try std.fmt.allocPrint(self.a, ":{d}", .{span.start});
        }
        const id = try self.key(name, true);
        if (id.len == 0) return;
        const prior = try self.seen.getOrPut(self.a, id);
        if (prior.found_existing and !replace) {
            try self.index.diagnostics.append(self.a, .{
                .span = span,
                .message = try std.fmt.allocPrint(self.a, "Duplicate assembly symbol '{s}'", .{name}),
            });
        }
        try self.index.symbols.append(self.a, .{ .name = name, .key = id, .span = span, .detail = detail, .kind = kind });
    }

    fn operand(self: *Parser, word: []const u8) !void {
        if (!wordByte(word[0]) or eq(word, ".")) return;
        const reg = registers.get(word);
        const id = if (reg != null) "" else try self.key(word, false);
        if (reg == null and (id.len == 0 or std.ascii.isDigit(word[0]) and !self.gas)) return;
        try self.index.links.append(self.a, .{ .span = Span.of(self.text, word), .key = id, .detail = reg orelse "" });
    }

    fn parseLine(self: *Parser, lex: *Lexer) !void {
        var first = lex.next() orelse return;
        while (true) {
            const second = lex.next();
            if (!wordByte(first[0])) {
                // Skip preprocessor/macro prefixes but consume the rest of the
                // line so multiline comments keep the right state.
                while (lex.next() != null) {}
                return;
            }
            if (second != null and eq(second.?, ":")) {
                try self.define(first, 12, "Assembly label", false);
                first = lex.next() orelse return;
                continue;
            }
            if (instruction(first)) |detail| {
                try self.index.links.append(self.a, .{ .span = Span.of(self.text, first), .key = "", .detail = detail });
            } else if (second) |next| {
                if (eq(next, "ENDP")) {
                    try self.operand(first);
                    break;
                }
                if (member(next, "PROC LABEL")) {
                    try self.define(first, 12, "Procedure", false);
                    break;
                }
                if (member(next, "EQU =")) {
                    try self.define(first, 14, "Assembly constant", eq(next, "="));
                    break;
                }
                if (member(next, "DB DW DD DQ DT RESB RESW RESD RESQ")) {
                    try self.define(first, 13, "Data label", false);
                    break;
                }
                if (member(first, ".equ .equiv .set .comm .lcomm") and wordByte(next[0])) {
                    try self.define(next, 14, "Assembly symbol", eq(first, ".set"));
                    break;
                }
            }
            if (second) |word| try self.operand(word);
            break;
        }
        while (lex.next()) |word| try self.operand(word);
    }
};

pub fn parse(a: Allocator, path: []const u8, text: []const u8, index: *m.Index) !void {
    var parser: Parser = .{ .a = a, .text = text, .index = index, .gas = eq(std.fs.path.extension(path), ".s") };
    defer parser.seen.deinit(a);
    defer parser.numbered.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var block = false;
    while (lines.next()) |line| {
        var lex: Lexer = .{ .line = line, .block = block };
        try parser.parseLine(&lex);
        block = lex.block;
    }
}

pub fn complete(a: Allocator, text: []const u8, offset: usize, index: *const m.Index, out: *m.Completions) !void {
    if (offset > text.len) return;
    var span = Span{ .start = offset, .end = offset };
    while (span.start != 0 and wordByte(text[span.start - 1])) span.start -= 1;
    while (span.end < text.len and wordByte(text[span.end])) span.end += 1;
    const start = if (std.mem.findScalarLast(u8, text[0..span.start], '\n')) |at| at + 1 else 0;
    var lex = Lexer{ .line = text[start..span.start] };
    var operation = true;
    while (lex.next()) |word| operation = eq(word, ":");
    if (lex.ignored or lex.block) return;
    const prefix = text[span.start..offset];
    if (operation) {
        for (pairs) |entry| {
            if (!std.ascii.startsWithIgnoreCase(entry[0], prefix)) continue;
            try out.add(a, .{ .label = entry[0], .kind = 14, .span = span, .detail = entry[1] });
        }
        return;
    }
    const registers_only = span.start > start and text[span.start - 1] == '%';
    if (!registers_only) {
        var scope: []const u8 = "";
        for (index.symbols.items) |symbol| {
            if (symbol.span.start >= span.start) break;
            if ((symbol.kind == 12 or symbol.kind == 13) and symbol.name[0] != '.' and !eq(symbol.name, "@@")) scope = symbol.name;
        }
        for (index.symbols.items) |symbol| {
            if (digits(symbol.name) or eq(symbol.name, "@@")) continue;
            var label = symbol.name;
            if (label[0] == '.' and symbol.key.len > label.len) {
                const parent = symbol.key[0 .. symbol.key.len - label.len];
                if (!std.mem.eql(u8, parent, scope) or (prefix.len != 0 and prefix[0] != '.')) label = symbol.key;
            }
            if (!std.ascii.startsWithIgnoreCase(label, prefix)) continue;
            try out.add(a, .{ .label = label, .kind = if (symbol.kind == 12) 3 else 6, .span = span, .detail = symbol.detail });
            if (out.items.items.len == 128) return;
        }
    }
    for (families) |family| {
        var words = std.mem.tokenizeScalar(u8, family[0], ' ');
        while (words.next()) |word| {
            if (std.ascii.startsWithIgnoreCase(word, prefix))
                try out.add(a, .{ .label = word, .kind = 6, .span = span, .detail = family[1] });
        }
    }
}

test "assembly keeps label definitions, instructions and registers distinct" {
    const text = "entry:\r\n    mov eax, 7\r\n    jmp done\r\ndone:\r\n    ret\r\ndone:\r\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index: m.Index = .{};
    try parse(a, "main.asm", text, &index);
    const mov = std.mem.find(u8, text, "mov").?;
    const jump = std.mem.find(u8, text, "done").?;
    try std.testing.expect(std.ascii.startsWithIgnoreCase(index.linkAt(mov).?.detail, "mov"));
    try std.testing.expectEqualStrings("32-bit register", index.linkAt(mov + 4).?.detail);
    const label = index.find(index.linkAt(jump).?.key).?;
    try std.testing.expectEqual(std.mem.find(u8, text, "done:").?, label.span.start);
    try std.testing.expectEqual(1, index.diagnostics.items.len);
    try std.testing.expectEqual(std.mem.findLast(u8, text, "done:").?, index.diagnostics.items[0].span.start);
    var out: m.Completions = .{};
    try complete(a, text, mov + 2, &index, &out);
    try std.testing.expectEqualStrings("mov", out.items.items[0].label);
    try std.testing.expectEqualStrings("mov", out.items.items[0].span.slice(text));
    out.items.clearRetainingCapacity();
    try complete(a, text, jump + 2, &index, &out);
    try std.testing.expectEqualStrings("done", out.items.items[0].label);
}

test "GAS references bind to repeated numeric labels in the requested direction" {
    const text =
        \\1: movq %rax, %r8
        \\   jne 1b
        \\   jmp 1f
        \\1: ret
        \\   .equ size, 42
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index: m.Index = .{};
    try parse(a, "main.S", text, &index);
    try std.testing.expectEqual(0, index.diagnostics.items.len);
    try std.testing.expectEqual(3, index.symbols.items.len);
    try std.testing.expectEqualStrings("size", index.find("size").?.name);
    try std.testing.expectEqual(0, index.find(index.linkAt(std.mem.find(u8, text, "1b").?).?.key).?.span.start);
    try std.testing.expectEqual(std.mem.findLast(u8, text, "1:").?, index.find(index.linkAt(std.mem.find(u8, text, "1f").?).?.key).?.span.start);
    try std.testing.expect(std.ascii.startsWithIgnoreCase(index.linkAt(std.mem.find(u8, text, "movq").?).?.detail, "mov"));
    var out: m.Completions = .{};
    try complete(a, text, std.mem.find(u8, text, "rax").? + 2, &index, &out);
    try std.testing.expectEqualStrings("rax", out.items.items[0].span.slice(text));
}

test "NASM local labels, MASM procedures, comments and strings" {
    const text =
        \\first PROC
        \\   jmp .done
        \\.done: RET ; ignored:
        \\first ENDP
        \\second: jmp .done
        \\.done: ret
        \\value DB "ghost:; first", 0
        \\/* inside:
        \\also_ignored: */ amount EQU 10
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index: m.Index = .{};
    try parse(a, "demo.asm", text, &index);
    try std.testing.expectEqual(0, index.diagnostics.items.len);
    try std.testing.expectEqual(6, index.symbols.items.len);
    try std.testing.expect(index.find("value") != null and index.find("amount") != null);
    const local1 = index.linkAt(std.mem.find(u8, text, ".done").?).?;
    const local2 = index.linkAt(std.mem.findLast(u8, text, "jmp").? + 4).?;
    try std.testing.expect(index.find(local1.key).?.span.start < index.find(local2.key).?.span.start);
    var out: m.Completions = .{};
    try complete(a, text, std.mem.find(u8, text, "ignored:").? + 1, &index, &out);
    try std.testing.expectEqual(0, out.items.items.len);
}

test "instructions take precedence over operand names and MASM anonymous labels resolve by direction" {
    const text =
        \\    jmp label
        \\label:
        \\    jmp @F
        \\@@: mov eax, 4
        \\    jne @B
        \\    jmp @F
        \\@@: ret
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: m.Index = .{};
    try parse(arena.allocator(), "main.asm", text, &index);
    try std.testing.expectEqual(0, index.diagnostics.items.len);
    try std.testing.expectEqual(3, index.symbols.items.len);
    for ([_][]const u8{ "label", "@F", "@B", "@F" }, [_]usize{ 0, 1, 1, 2 }, 0..) |word, target, i| {
        const at = if (i == 3) std.mem.findLast(u8, text, word).? else std.mem.find(u8, text, word).?;
        const id = index.linkAt(at).?.key;
        try std.testing.expectEqual(index.symbols.items[target].span.start, index.find(id).?.span.start);
    }
}

test "qualified NASM names and local completions follow the current section of code" {
    const text = "entry:\n.next: ret\nsecond:\n.other: jmp entry.next\n  jmp .ot\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index: m.Index = .{};
    try parse(a, "main.nasm", text, &index);
    const link = index.linkAt(std.mem.find(u8, text, "entry.next").?).?;
    try std.testing.expectEqualStrings(".next", index.find(link.key).?.name);
    var out: m.Completions = .{};
    try complete(a, text, std.mem.findLast(u8, text, ".ot").? + 1, &index, &out);
    try std.testing.expectEqual(1, out.items.items.len);
    try std.testing.expectEqualStrings(".other", out.items.items[0].label);
}
