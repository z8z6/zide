//! Source-only C linkage lookup. Use the C++ editor lexer for both dialects,
//! skip executable bodies, and rank actual definitions above prototypes.
const std = @import("std");
const Stream = @import("source_tokens.zig");
const Symbol = @This();
const Kind = enum(u8) { declaration, macro, data, body };
offset: usize,
kind: Kind,

fn suffix(source: Stream) ?Kind {
    var s = source;
    if (!s.paired("(", ")")) return null;
    while (s.next()) |t| {
        if (t.is("{")) return .body;
        if (t.is(";")) return .declaration;
        if (t.is("__attribute__") or t.is("__declspec") or t.is("noexcept") or t.is("throw")) {
            if (s.eat("(") and !s.paired("(", ")")) return null;
        } else if (t.is("[")) {
            if (!s.paired("[", "]")) return null;
        } else return null;
    }
    return null;
}

const Context = struct {
    typed: bool = false,
    is_static: bool = false,
    is_extern: bool = false,
    is_typedef: bool = false,
    assignment: bool = false,
    tag: bool = false,
    linkage_block: bool = false,

    fn classify(self: Context, source: Stream, header: bool) ?Kind {
        if (self.assignment or (!header and self.is_static)) return null;
        var s = source;
        if (self.tag) {
            if (s.eat("{")) return .data;
            if (s.eat(";")) return .declaration;
        }
        if (!self.typed) return null;
        if (s.eat("(")) return suffix(s);
        if (s.eat("=")) return .data;
        // SDKs often declare the type and several pointer aliases together.
        // A comma ends a declarator here, but not in a call or initializer.
        if (self.is_typedef and s.eat(",")) return .data;
        if (s.eat(";")) return if (self.is_extern) .declaration else .data;
        if (s.eat("[") and s.paired("[", "]") and (s.eat("=") or s.eat(";"))) return if (self.is_extern) .declaration else .data;
        return null;
    }
};

/// Only top-level declarations and extern "C" blocks contribute symbols.
/// The fast substring check avoids lexing most files in a large checkout.
pub fn find(text: []const u8, name: []const u8, header: bool) ?Symbol {
    if (name.len == 0 or std.mem.find(u8, text, name) == null) return null;
    var s = Stream.init(.cpp, text);
    var state = Context{};
    var best: ?Symbol = null;
    var directive_row: ?usize = null;
    while (s.next()) |t| {
        if (directive_row == t.row) {
            if (t.is("\\")) directive_row = t.row + 1;
            continue;
        }
        if (t.kind == .builtin and t.text[0] == '#') {
            directive_row = t.row;
            if (t.is("#define") or (t.is("#") and s.eat("define"))) {
                const key = s.peek() orelse break;
                if (key.row == t.row and key.is(name)) best = .{ .offset = key.offset, .kind = .macro };
            }
            continue;
        }
        if (t.is(";") or t.is("}")) {
            state = .{};
            continue;
        }
        if (t.is("{")) {
            if (!state.linkage_block) _ = s.paired("{", "}");
            state = if (state.is_typedef) .{ .typed = true, .is_typedef = true } else .{};
            continue;
        }
        if (t.is("(")) {
            _ = s.paired("(", ")");
            continue;
        }
        if (t.is("=")) state.assignment = true;
        if (t.is("extern")) state.is_extern = true;
        if (t.is("static")) state.is_static = true;
        if (t.is("typedef")) state.is_typedef = true;
        state.linkage_block = t.is("\"C\"") and state.is_extern;
        if (t.is(name)) {
            if (state.classify(s, header)) |kind| {
                const match = Symbol{ .offset = t.offset, .kind = kind };
                if (kind == .body) return match;
                if (best == null or @backingInt(kind) > @backingInt(best.?.kind)) best = match;
            }
        }
        state.tag = t.is("struct") or t.is("union") or t.is("enum");
        if (t.name() and !t.is("extern") and !t.is("static") and !t.is("inline")) state.typed = true;
    }
    return best;
}

/// Some SDK declarations are hidden behind a preprocessor branch clangd
/// did not select. Only fall back to a real declaration in this header.
pub fn inHeader(text: []const u8, at: usize) ?usize {
    var stream = Stream.init(.cpp, text);
    while (stream.next()) |token| {
        if (token.offset > at) return null;
        if (token.offset + token.text.len < at or !token.name()) continue;
        const match = find(text, token.text, true) orelse return null;
        if (match.offset == token.offset) return null;
        return match.offset;
    }
    return null;
}

test "C definition lookup skips comments, calls, initializers, strings and private functions" {
    const t = std.testing;
    const text =
        \\// int mix(void) { return 1; }
        \\const char *s = "int mix(void) {}";
        \\int v = mix();
        \\int f(void) { if (mix()) {} return mix(); }
        \\static int mix(void) { return 2; }
        \\#define B(x) mix(x)
    ;
    try t.expect(find(text, "mix", false) == null);
    const source = text ++ "\nextern \"C\" {\nint mix(int); \nint mix(\n int x\n) __attribute__((hot)) { return x; }\n}";
    const match = find(source, "mix", false).?;
    try t.expectEqual(Kind.body, match.kind);
    try t.expectEqual(std.mem.findLast(u8, source, "mix").?, match.offset);
    try t.expectEqual(Kind.body, find("static inline int mix(int x) {return x;}", "mix", true).?.kind);
}

test "C declarations, header macros, typedefs and globals remain navigable" {
    const t = std.testing;
    try t.expectEqual(Kind.declaration, find("int test(int x);", "test", true).?.kind);
    try t.expectEqual(Kind.macro, find("#define SCALE(x) x * 2", "SCALE", true).?.kind);
    try t.expectEqual(Kind.data, find("typedef struct { int x; } Sample;", "Sample", true).?.kind);
    try t.expectEqual(Kind.data, find("unsigned rate = 1;", "rate", false).?.kind);
    try t.expectEqual(Kind.declaration, find("extern unsigned rate;", "rate", true).?.kind);
}

test "all aliases in a C typedef list point at their exact declarators" {
    const t = std.testing;
    const header =
        \\typedef struct tagFrame { int index; }
        \\  Frame, *PFrame, **PPFrame,
        \\  *LPFrame;
        \\typedef unsigned short Code, *PCODE;
        \\int open(const Frame *arg, Code mode);
        \\int value = compute(fake, 2);
    ;
    for ([_][]const u8{ "Frame,", "PFrame,", "PPFrame,", "LPFrame;", "Code,", "PCODE;" }) |alias| {
        const name = alias[0 .. alias.len - 1];
        const pos = std.mem.find(u8, header, alias).?;
        const match = find(header, name, true).?;
        try t.expectEqual(Kind.data, match.kind);
        try t.expectEqual(pos, match.offset);
    }
    try t.expect(find(header, "fake", true) == null);
    try t.expect(find(header, "arg", true) == null);
    const at = std.mem.find(u8, header, "Frame *arg").?;
    try t.expectEqual(std.mem.find(u8, header, "Frame,").?, inHeader(header, at).?);
}

test "same-header fallback recovers a type in a function pointer, skipping comments and self" {
    const t = std.testing;
    const text =
        \\// Key
        \\typedef struct Key { int id; } Key;
        \\typedef void (*Visit)(const Key*, const Missing*);
    ;
    const offset = std.mem.find(u8, text, "Key {").?;
    try t.expectEqual(offset, inHeader(text, std.mem.find(u8, text, "Key*").? + 1).?);
    try t.expect(inHeader(text, offset + 1) == null);
    try t.expect(inHeader(text, 4) == null);
    try t.expect(inHeader(text, std.mem.find(u8, text, "Missing").? + 1) == null);
}
