//! Extensions to the shared line scanner for compiled languages and Gradle.
//! Only state that survives a newline is saved in the document index.
const std = @import("std");
const syntax = @import("syntax.zig");
const Doc = @import("document.zig");
const Lexer = syntax.Lexer;
const Kind = syntax.Kind;
const Token = syntax.Token;
const words = syntax.words;

const keywords = struct {
    const go = words("break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var");
    const rust = words("as async await break const continue crate dyn else enum extern fn for if impl in let loop macro match mod move mut pub ref return self Self static struct super trait type union unsafe use where while yield");
    const csharp = words("abstract add alias and as ascending async await base break by case catch checked class const continue default delegate descending do else enum event explicit extern file finally fixed for foreach from get global goto group if implicit in init interface internal into is join let lock managed nameof namespace new not notnull on operator or orderby out override params partial private protected public readonly record ref remove required return scoped sealed select set sizeof stackalloc static struct switch this throw try typeof unchecked unmanaged unsafe using var virtual volatile when where while with yield");
    const typescript = words("abstract accessor as asserts async await break case catch class const constructor continue debugger declare default delete do else enum export extends finally for from function get if implements import in infer instanceof interface is keyof let module namespace new of override private protected public readonly return satisfies set static super switch this throw try type typeof unique using var void while with yield");
    const gradle = words("abstract actual annotation as assert break by case catch class const constructor continue data def default delegate do else enum expect extends external false field final finally for fun get if implements import in infix init inline instanceof interface internal is lateinit native new object open operator out override package private protected public record return sealed set static super suspend switch synchronized task this throw throws trait try typealias val var vararg void volatile when where while");
};
const types = struct {
    const go = words("any bool byte comparable complex64 complex128 error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr");
    const rust = words("bool char str i8 i16 i32 i64 i128 isize u8 u16 u32 u64 u128 usize f16 f32 f64 f128");
    const csharp = words("bool byte char decimal double dynamic float int long nint nuint object sbyte short string uint ulong ushort void");
    const typescript = words("any bigint boolean never number object string symbol unknown");
    const gradle = words("boolean byte char double float int long short");
};
const go_builtin = words("append cap clear close complex copy delete imag len make max min new panic print println real recover");
const gradle_blocks = words("allprojects android application artifacts buildscript configurations dependencies dependencyResolutionManagement distributions extensions java kotlin pluginManagement plugins publishing repositories settings sourceSets subprojects tasks testing");
const literals = words("true false null");

fn equal(value: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, value, name);
}

fn starts(value: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, value, prefix);
}

fn isWord(lex: *const Lexer, tok: Token, value: []const u8) bool {
    return equal(lex.line[tok.start..tok.end], value);
}

fn nestedComment(lex: *Lexer) Kind {
    const s = lex.line;
    var depth: u32 = if (lex.state == .nested_comment) lex.state.nested_comment else 0;
    while (lex.pos < s.len) {
        const tail = s[lex.pos..];
        if (starts(tail, "/*")) {
            depth += 1;
            lex.pos += 2;
        } else if (starts(tail, "*/")) {
            depth -= 1;
            lex.pos += 2;
            if (depth == 0) break;
        } else lex.pos += 1;
    }
    lex.state = if (depth == 0) .normal else .{ .nested_comment = depth };
    return .comment;
}

fn string(lex: *Lexer, quote: u8, escape: bool, doubled: bool) Kind {
    const s = lex.line;
    while (lex.pos < s.len) {
        const c = s[lex.pos];
        lex.pos += 1;
        if (c == quote) {
            if (doubled and lex.pos < s.len and s[lex.pos] == c) {
                lex.pos += 1;
                continue;
            }
            lex.state = .normal;
            break;
        }
        if (escape and c == '\\' and lex.pos < s.len) lex.pos += 1;
    }
    return .literal;
}

fn repeatedQuote(lex: *Lexer) Kind {
    const s = lex.line;
    const fence = lex.state.repeated_quote;
    while (lex.pos < s.len) {
        if (s[lex.pos] != fence.char) {
            lex.pos += 1;
            continue;
        }
        const from = lex.pos;
        while (lex.pos < s.len and s[lex.pos] == fence.char) lex.pos += 1;
        if (lex.pos - from >= fence.count) {
            lex.state = .normal;
            break;
        }
    }
    return .literal;
}

// The terminator of r##"..."## needs the same number of hashes. Count runs
// once rather than comparing a long delimiter at every candidate quote.
fn rustString(lex: *Lexer) Kind {
    const s = lex.line;
    const hashes = lex.state.rust_string;
    while (std.mem.findScalarPos(u8, s, lex.pos, '"')) |at| {
        lex.pos = at + 1;
        while (lex.pos < s.len and lex.pos - at <= hashes and s[lex.pos] == '#') lex.pos += 1;
        if (lex.pos == at + 1 + hashes) {
            lex.state = .normal;
            return .literal;
        }
    }
    lex.pos = s.len;
    return .literal;
}

fn rustSpecial(lex: *Lexer, tail: []const u8) ?Kind {
    if (tail[0] == '\'' and tail.len > 1 and Lexer.ident(tail[1])) {
        var end: usize = 2;
        while (end < tail.len and Lexer.ident(tail[end])) end += 1;
        if (end == tail.len or tail[end] != '\'') {
            lex.pos += end;
            return .builtin;
        }
    }
    const prefix: usize = if (starts(tail, "br") or starts(tail, "cr")) 2 else if (tail[0] == 'r') 1 else return null;
    var end = prefix;
    while (end < tail.len and tail[end] == '#') end += 1;
    if (end < tail.len and tail[end] == '"' and end - prefix <= 255) {
        lex.pos += end + 1;
        lex.state = .{ .rust_string = @intCast(end - prefix) };
        return rustString(lex);
    }
    if (prefix == 1 and end == 2 and end < tail.len and Lexer.ident(tail[end])) {
        while (end < tail.len and Lexer.ident(tail[end])) end += 1;
        lex.pos += end;
        return .normal;
    }
    return null;
}

fn expressionStart(lex: *const Lexer) bool {
    const before = std.mem.trimEnd(u8, lex.line[0..lex.pos], " \t");
    if (before.len == 0 or std.mem.findScalar(u8, "=([,{:?!;>&|", before[before.len - 1]) != null) return true;
    return std.mem.endsWith(u8, before, "return") and (before.len == 6 or !Lexer.ident(before[before.len - 7]));
}

// A regexp may contain braces or slashes inside a character class. When an
// expression cannot begin here, keep the division operator as punctuation.
fn typescriptSpecial(lex: *Lexer, tail: []const u8) ?Kind {
    if (lex.tsx and tail[0] == '<') {
        const closing = starts(tail, "</");
        var n: usize = if (closing) 2 else 1;
        if (n >= tail.len or !Lexer.ident(tail[n]) or (!closing and !expressionStart(lex))) return null;
        while (n < tail.len and (Lexer.ident(tail[n]) or tail[n] == '-' or tail[n] == '.')) n += 1;
        lex.pos += n;
        return .type_name;
    }
    if (tail[0] != '/' or starts(tail, "//") or starts(tail, "/*") or !expressionStart(lex)) return null;
    var in_class = false;
    var n: usize = 1;
    while (n < tail.len) : (n += 1) {
        switch (tail[n]) {
            '\\' => n += 1,
            '[' => in_class = true,
            ']' => in_class = false,
            '/' => if (!in_class) {
                n += 1;
                while (n < tail.len and std.ascii.isAlphabetic(tail[n])) n += 1;
                lex.pos += n;
                return .literal;
            },
            else => {},
        }
    }
    return null;
}

pub fn special(lex: *Lexer) ?Kind {
    const s = lex.line;
    const tail = s[lex.pos..];
    switch (lex.state) {
        .normal => {},
        .nested_comment => return nestedComment(lex),
        .backtick => return string(lex, 96, lex.lang == .typescript, false),
        .verbatim => return string(lex, '"', false, true),
        .rust_string => return rustString(lex),
        .repeated_quote => return repeatedQuote(lex),
        else => return null,
    }
    if ((lex.lang == .rust or lex.lang == .gradle) and starts(tail, "/*")) return nestedComment(lex);
    if (lex.lang == .rust) return rustSpecial(lex, tail);
    if ((lex.lang == .go or lex.lang == .typescript) and tail[0] == 96) {
        lex.state = .backtick;
        lex.pos += 1;
        return string(lex, 96, lex.lang == .typescript, false);
    }
    if (lex.lang == .typescript) return typescriptSpecial(lex, tail);
    if (lex.lang == .csharp) {
        if (tail[0] == '#') {
            lex.pos += 1;
            while (lex.pos < s.len and Lexer.ident(s[lex.pos])) lex.pos += 1;
            return .builtin;
        }
        if (starts(tail, "@\"") or starts(tail, "$@\"") or starts(tail, "@$\"")) {
            lex.pos += if (tail[1] == '"') @as(usize, 2) else 3;
            lex.state = .verbatim;
            return string(lex, '"', false, true);
        }
    }
    if ((lex.lang == .csharp or lex.lang == .gradle) and (starts(tail, "\"\"\"") or (lex.lang == .gradle and starts(tail, "'''")))) {
        var count: usize = 3;
        if (lex.lang == .csharp) {
            while (count < tail.len and count < 65535 and tail[count] == '"') count += 1;
        }
        lex.state = .{ .repeated_quote = .{ .char = tail[0], .count = @intCast(count) } };
        lex.pos += count;
        return repeatedQuote(lex);
    }
    return null;
}

pub fn word(lex: *Lexer, name: []const u8) Kind {
    const start = lex.pos - name.len;
    const tail = std.mem.trimStart(u8, lex.line[lex.pos..], " \t");
    if (lex.lang == .rust and starts(tail, "!") and !starts(tail, "!=") and tail.len == lex.line.len - lex.pos) {
        lex.pos += 1;
        return .builtin;
    }
    if (name[0] == '@' and lex.lang != .csharp) return .builtin;
    if (lex.lang == .go) {
        if (equal(name, "nil") or equal(name, "iota")) return .special;
        if (go_builtin.has(name)) return .builtin;
    }
    if (lex.lang == .gradle and gradle_blocks.has(name)) return .builtin;
    if (literals.has(name) or (lex.lang == .typescript and equal(name, "undefined"))) return .special;
    switch (lex.lang) {
        inline .go, .rust, .csharp, .typescript, .gradle => |id| {
            if (@field(keywords, @tagName(id)).has(name)) return .keyword;
            if (@field(types, @tagName(id)).has(name)) return .type_name;
        },
        else => unreachable,
    }
    if (starts(tail, "(")) return .function;
    if (std.ascii.isUpper(name[0])) return .type_name;
    if (start != 0 and lex.line[start - 1] == '.') return .field;
    return .normal;
}

// Capture spans while consuming the actual tokens. Imports hidden in
// comments and strings must not create bogus edges in the project graph.
pub const Declarations = struct {
    go_imports: bool = false,
    ts_clause: enum { none, named, from, specifier } = .none,

    fn include(index: *syntax.Index, lex: *const Lexer, row: usize, start: usize, end: usize) !void {
        if (start >= end) return;
        try index.imports.append(index.allocator, .{ .row = row, .start = lex.base + start, .end = lex.base + end });
    }

    fn includeLiteral(index: *syntax.Index, lex: *const Lexer, row: usize, tok: Token) !void {
        if (tok.kind != .literal or tok.end - tok.start <= 2) return;
        const value = lex.line[tok.start..tok.end];
        if (value[0] == value[value.len - 1]) try include(index, lex, row, tok.start + 1, tok.end - 1);
    }

    fn goImports(self: *Declarations, index: *syntax.Index, row: usize, first: Token, lex: *Lexer) !void {
        if (!self.go_imports and !isWord(lex, first, "import")) return;
        var current: ?Token = if (self.go_imports) first else lex.next();
        while (current) |tok| : (current = lex.next()) {
            if (isWord(lex, tok, "(")) self.go_imports = true;
            if (isWord(lex, tok, ")")) {
                self.go_imports = false;
                return;
            }
            if (tok.kind == .literal) {
                try includeLiteral(index, lex, row, tok);
                if (!self.go_imports) return;
            }
        }
    }

    // Keep a pending named import across newlines until its closing brace
    // and the "from" specifier. Dynamic import() expressions are excluded.
    fn tsImports(self: *Declarations, index: *syntax.Index, row: usize, first: Token, lex: *Lexer) !void {
        var current: ?Token = first;
        var side_effect = false;
        if (self.ts_clause != .named and (isWord(lex, first, "import") or isWord(lex, first, "export"))) {
            self.ts_clause = .none;
            side_effect = isWord(lex, first, "import");
            current = lex.next();
        } else if (self.ts_clause == .none) return;
        while (current) |tok| : (current = lex.next()) {
            if (tok.kind == .comment) continue;
            if (self.ts_clause == .named) {
                if (isWord(lex, tok, "}")) self.ts_clause = .from;
                continue;
            }
            if (self.ts_clause == .specifier or (side_effect and tok.kind == .literal)) {
                self.ts_clause = .none;
                return includeLiteral(index, lex, row, tok);
            }
            side_effect = false;
            if (isWord(lex, tok, "from")) {
                self.ts_clause = .specifier;
            } else if (self.ts_clause == .from) {
                self.ts_clause = .none;
                return;
            } else if (isWord(lex, tok, "{")) {
                self.ts_clause = .named;
            } else if (tok.kind == .keyword and !isWord(lex, tok, "type") and !isWord(lex, tok, "as")) {
                return;
            } else if (tok.kind == .punctuation and !isWord(lex, tok, ",") and !isWord(lex, tok, "*")) return;
        }
    }

    fn imports(self: *Declarations, index: *syntax.Index, row: usize, first: Token, lex: *const Lexer) !void {
        if (first.kind == .comment) return;
        var copy = lex.*;
        var token = first;
        switch (lex.lang) {
            .go => return self.goImports(index, row, first, &copy),
            .typescript => return self.tsImports(index, row, first, &copy),
            .csharp => {
                if (isWord(lex, token, "global")) token = copy.next() orelse return;
                if (!isWord(lex, token, "using")) return;
            },
            .rust => {
                if (isWord(lex, token, "pub")) token = copy.next() orelse return;
                if (!isWord(lex, token, "use")) return;
            },
            .gradle => if (!isWord(lex, token, "import")) return,
            else => unreachable,
        }
        const line = lex.line;
        var name = std.mem.trimStart(u8, line[token.end..], " \t");
        if (starts(name, "static ") or starts(name, "static\t")) name = std.mem.trimStart(u8, name[7..], " \t");
        if (lex.lang == .csharp) {
            var first_end: usize = 0;
            while (first_end < name.len and Lexer.ident(name[first_end])) first_end += 1;
            const after = std.mem.trimStart(u8, name[first_end..], " \t");
            if (starts(after, "=")) name = std.mem.trimStart(u8, after[1..], " \t");
        }
        const start = line.len - name.len;
        var n: usize = 0;
        while (n < name.len and (Lexer.ident(name[n]) or name[n] == '.' or name[n] == ':')) n += 1;
        const end = std.mem.trimEnd(u8, name[0..n], ".:").len;
        if (lex.lang == .csharp and !starts(std.mem.trimStart(u8, name[n..], " \t"), ";")) return;
        try include(index, lex, row, start, start + end);
    }

    fn identifier(t: Token) bool {
        return t.kind == .normal or t.kind == .function or t.kind == .type_name;
    }

    fn declaration(lex: *const Lexer, prev: Token, tok: Token) ?syntax.SymbolKind {
        if (!identifier(tok)) return null;
        const prefix = lex.line[prev.start..prev.end];
        const left = lex.line[0..tok.start];
        const tail = std.mem.trimStart(u8, lex.line[tok.end..], " \t");
        if (prev.kind == .keyword) {
            if (equal(prefix, "func") or equal(prefix, "fn") or equal(prefix, "function") or equal(prefix, "fun") or equal(prefix, "task")) return .function;
            if (equal(prefix, "class") or equal(prefix, "struct") or equal(prefix, "interface") or equal(prefix, "trait") or equal(prefix, "enum") or equal(prefix, "type") or equal(prefix, "mod") or equal(prefix, "namespace") or equal(prefix, "record") or equal(prefix, "object")) return .type_name;
            if (equal(prefix, "const") or equal(prefix, "var") or equal(prefix, "val") or equal(prefix, "def")) {
                if (tok.kind == .function or std.mem.find(u8, tail, "=>") != null) return .function;
                if (std.mem.trimStart(u8, left, " \t").len == left.len) return .constant;
            }
        }
        // A Go receiver sits between "func" and the method name.
        if (lex.lang == .go and equal(prefix, ")") and tok.kind == .function and starts(std.mem.trimStart(u8, left, " \t"), "func ")) return .function;
        if (lex.lang == .csharp and tok.kind == .function and (identifier(prev) or equal(prefix, ">") or equal(prefix, "]")) and std.mem.findAny(u8, left, "({=") == null) return .function;
        if (lex.lang == .typescript and tok.kind == .function and std.mem.findAny(u8, left, "=({.") == null and std.mem.findScalar(u8, tail, '{') != null) return .function;
        return null;
    }

    pub fn collect(self: *Declarations, index: *syntax.Index, doc: *const Doc, row: usize, first: ?Token, lex: *Lexer) !void {
        const head = first orelse return;
        const ts_import = lex.lang == .typescript and (self.ts_clause == .named or isWord(lex, head, "import"));
        try self.imports(index, row, head, lex);
        if (ts_import) {
            // An imported "type Foo" belongs to its defining module.
            while (lex.next() != null) {}
            return;
        }
        var found = false;
        var gradle_task = false;
        if (lex.lang == .gradle and head.kind == .builtin) {
            const after = std.mem.trimStart(u8, lex.line[head.end..], " \t");
            if (starts(after, "{")) {
                try index.addSymbol(doc, row, head, .selector);
                found = true;
            }
            gradle_task = isWord(lex, head, "tasks") and (starts(after, ".register") or starts(after, ".create"));
        }
        if (lex.lang == .typescript and head.kind == .function) {
            const after = std.mem.trimStart(u8, lex.line[head.end..], " \t");
            if (std.mem.find(u8, after, ") {") != null) {
                try index.addSymbol(doc, row, head, .function);
                found = true;
            }
        }
        var prev = head;
        while (lex.next()) |tok| {
            if (!found) {
                if (declaration(lex, prev, tok)) |kind| {
                    try index.addSymbol(doc, row, tok, kind);
                    found = true;
                } else if (gradle_task and tok.kind == .literal and tok.end - tok.start > 2 and lex.line[tok.start] == lex.line[tok.end - 1]) {
                    try index.addSymbol(doc, row, .{ .start = tok.start + 1, .end = tok.end - 1, .kind = .function }, .function);
                    found = true;
                }
            }
            prev = tok;
        }
    }
};
