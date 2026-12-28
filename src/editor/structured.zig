//! Line-state lexers for configuration files, markup and build scripts.
//! They supply immediate, local colours and an outline while the server
//! starts. Every token is a source span, shared by painting and folding.
const std = @import("std");
const syntax = @import("syntax.zig");
const Lexer = syntax.Lexer;
const Token = syntax.Token;
const Kind = syntax.Kind;
const State = Lexer.State;
const space = " \t";

pub fn read(l: *Lexer) Kind {
    return switch (l.lang) {
        .json, .yaml, .toml => data(l),
        .html, .xml, .maven => markup(l),
        .csv => csv(l),
        .shell, .powershell => @import("scripts.zig").read(l),
        .llvm_ir, .mir, .mlir => @import("ir.zig").read(l),
        .css => style(l),
        .markdown => markdown(l),
        .cmake => cmake(l),
        .assembly => assembly(l),
        else => unreachable,
    };
}

fn starts(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

fn nameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c >= 128;
}

fn eatName(l: *Lexer, extras: []const u8) void {
    while (l.pos < l.line.len and (nameChar(l.line[l.pos]) or std.mem.findScalar(u8, extras, l.line[l.pos]) != null)) l.pos += 1;
}

fn rest(l: *Lexer, kind: Kind) Kind {
    l.pos = l.line.len;
    return kind;
}

fn lineStart(l: *Lexer) bool {
    return std.mem.trimStart(u8, l.line[0..l.pos], space).len == 0;
}

fn delimited(l: *Lexer, skip: usize, closing: []const u8, state: State, kind: Kind) Kind {
    const end = std.mem.findPos(u8, l.line, l.pos + skip, closing) orelse {
        l.state = state;
        return rest(l, kind);
    };
    l.pos = end + closing.len;
    l.state = .normal;
    return kind;
}

fn quoted(l: *Lexer, quote: u8, escapes: bool, continued: State, after: State) void {
    const s = l.line;
    while (l.pos < s.len) {
        const c = s[l.pos];
        l.pos += 1;
        if (c == quote) {
            if (l.lang == .yaml and quote == '\'' and l.pos < s.len and s[l.pos] == '\'') {
                l.pos += 1;
                continue;
            }
            l.state = after;
            return;
        }
        if (escapes and c == '\\' and l.pos < s.len) l.pos += 1;
    }
    l.state = continued;
}

fn tomlString(l: *Lexer, quote: u8) Kind {
    const s = l.line;
    if (l.state == .normal) l.pos += 3;
    while (l.pos < s.len) {
        const c = s[l.pos];
        l.pos += 1;
        if (c == '\\' and quote == '"' and l.pos < s.len) {
            l.pos += 1;
            continue;
        }
        if (c == quote and l.pos + 1 < s.len and s[l.pos] == quote and s[l.pos + 1] == quote) {
            l.pos += 2;
            const end = @min(s.len, l.pos + 2);
            while (l.pos < end and s[l.pos] == quote) l.pos += 1;
            l.state = .normal;
            return .literal;
        }
    }
    l.state = .{ .triple = quote };
    return .literal;
}

fn keyFollows(l: *Lexer) bool {
    const tail = std.mem.trimStart(u8, l.line[l.pos..], space);
    if (tail.len == 0) return false;
    return switch (l.lang) {
        .toml => tail[0] == '=' or tail[0] == '.',
        .json => tail[0] == ':',
        .yaml => tail[0] == ':' and (tail.len == 1 or std.ascii.isWhitespace(tail[1]) or tail[1] == '[' or tail[1] == '{'),
        else => unreachable,
    };
}

fn data(l: *Lexer) Kind {
    const s = l.line;
    const start = l.pos;
    const c = s[start];
    const tail = s[start..];
    switch (l.state) {
        .comment => return delimited(l, 0, "*/", .comment, .comment),
        .triple => |q| return tomlString(l, q),
        .yaml_block => |indent| {
            if (start > indent) return rest(l, .literal);
            l.state = .normal;
        },
        .yaml_quote => |q| {
            quoted(l, q, q == '"', l.state, .normal);
            return .literal;
        },
        else => {},
    }
    if (l.lang == .json) {
        // JSONC and JSON have the same palette. Strictness belongs to LSP.
        if (starts(tail, "//")) return rest(l, .comment);
        if (starts(tail, "/*")) return delimited(l, 2, "*/", .comment, .comment);
    } else if (c == '#' and (l.lang == .toml or start == 0 or std.ascii.isWhitespace(s[start - 1]))) return rest(l, .comment);

    if (l.lang == .toml and c == '[' and lineStart(l)) {
        // Only a complete header can start a table. A bracket on its own
        // inside a multiline array must still participate in bracket folding.
        const count: usize = if (starts(tail, "[[")) 2 else 1;
        const closing: []const u8 = if (count == 2) "]]" else "]";
        if (std.mem.findPos(u8, tail, count, closing)) |end| {
            const after = std.mem.trimStart(u8, tail[end + count ..], space);
            if (end > count and (after.len == 0 or after[0] == '#') and std.mem.findScalar(u8, tail[count..end], ',') == null) {
                l.pos += end + count;
                return .type_name;
            }
        }
    }
    if (l.lang == .yaml) {
        if (starts(tail, "---") or starts(tail, "...")) {
            l.pos += 3;
            return .keyword;
        }
        if (c == '|' or c == '>') {
            l.state = .{ .yaml_block = @intCast(s.len - std.mem.trimStart(u8, s, space).len) };
            return rest(l, .literal);
        }
        if (c == '&' or c == '*' or c == '!') {
            l.pos += 1;
            eatName(l, ".:!");
            return .builtin;
        }
    }
    if (c == '"' or (c == '\'' and l.lang != .json)) {
        if (l.lang == .toml and tail.len >= 3 and tail[1] == c and tail[2] == c) return tomlString(l, c);
        l.pos += 1;
        quoted(l, c, c == '"', if (l.lang == .yaml) .{ .yaml_quote = c } else .normal, .normal);
        return if (keyFollows(l)) .field else .literal;
    }
    const sign = c == '-' or c == '+';
    if (std.ascii.isDigit(c) or (sign and tail.len > 1 and std.ascii.isDigit(tail[1]))) {
        eatName(l, if (l.lang == .toml) ".+:" else ".+");
        return if (keyFollows(l)) .field else .number;
    }
    if (nameChar(c) and !(l.lang == .yaml and c == '-' and (tail.len == 1 or std.ascii.isWhitespace(tail[1])))) {
        eatName(l, if (l.lang == .yaml) "." else "");
        if (keyFollows(l)) return .field;
        const value = s[start..l.pos];
        if (std.ascii.eqlIgnoreCase(value, "true") or std.ascii.eqlIgnoreCase(value, "false") or std.ascii.eqlIgnoreCase(value, "null")) return .special;
        if (l.lang == .toml and (std.mem.eql(u8, value, "inf") or std.mem.eql(u8, value, "nan"))) return .special;
        return if (l.lang == .yaml) .literal else .normal;
    }
    l.pos += 1;
    return .punctuation;
}

// A quoted field can span rows and contain an escaped double quote. Tabs
// are delimiters only for TSV. Braces in unquoted data stay ordinary text.
fn csv(l: *Lexer) Kind {
    const s = l.line;
    const start = l.pos;
    if (l.state != .csv_quote and s[start] == l.delimiter) {
        l.pos += 1;
        return .punctuation;
    }
    const header = l.base == 0;
    if (l.state == .csv_quote or s[start] == '"') {
        if (l.state != .csv_quote) l.pos += 1;
        l.state = .csv_quote;
        while (std.mem.findScalarPos(u8, s, l.pos, '"')) |at| {
            l.pos = at + 1;
            if (l.pos < s.len and s[l.pos] == '"') {
                l.pos += 1;
                continue;
            }
            l.state = .normal;
            return if (header) .field else .literal;
        }
        return rest(l, .literal);
    }
    l.pos = std.mem.findScalarPos(u8, s, l.pos, l.delimiter) orelse s.len;
    if (header) return .field;
    const field = std.mem.trimEnd(u8, s[start..l.pos], space);
    if (std.ascii.eqlIgnoreCase(field, "true") or std.ascii.eqlIgnoreCase(field, "false") or std.ascii.eqlIgnoreCase(field, "null")) return .special;
    if (std.mem.findAny(u8, field, "0123456789") != null and std.mem.findNone(u8, field, "-+.eE0123456789") == null) return .number;
    return .normal;
}

fn markup(l: *Lexer) Kind {
    const s = l.line;
    const tail = s[l.pos..];
    const c = tail[0];
    switch (l.state) {
        .comment => return delimited(l, 0, "-->", .comment, .comment),
        .cdata => return delimited(l, 0, "]]>", .cdata, .literal),
        .markup_quote => |q| {
            quoted(l, q, false, l.state, .markup_tag);
            return .literal;
        },
        else => {},
    }
    if (starts(tail, "<!--")) return delimited(l, 4, "-->", .comment, .comment);
    if (starts(tail, "<![CDATA[")) return delimited(l, 9, "]]>", .cdata, .literal);
    if (c == '<') {
        l.pos += 1;
        const closing = tail.len > 1 and tail[1] == '/';
        const directive = tail.len > 1 and (tail[1] == '?' or tail[1] == '!');
        if (closing or directive) l.pos += 1;
        const start = l.pos;
        eatName(l, ":.");
        if (l.pos == start) return .punctuation;
        l.state = .markup_tag;
        return if (directive) .builtin else .type_name;
    }
    if (l.state == .markup_tag) {
        if (c == '>' or starts(tail, "/>") or starts(tail, "?>")) {
            l.pos += if (c == '>') @as(usize, 1) else 2;
            l.state = .normal;
            return .punctuation;
        }
        if (c == '"' or c == '\'') {
            l.pos += 1;
            quoted(l, c, false, .{ .markup_quote = c }, .markup_tag);
            return .literal;
        }
        if (nameChar(c)) {
            eatName(l, ":.");
            return .field;
        }
        l.pos += 1;
        return .punctuation;
    }
    if (c == '&') {
        l.pos += 1;
        eatName(l, "#");
        if (l.pos < s.len and s[l.pos] == ';') {
            l.pos += 1;
            return .special;
        }
        return .normal;
    }
    if (l.lang == .maven and c == '$' and tail.len >= 2 and tail[1] == '{') {
        if (std.mem.findAnyPos(u8, s, l.pos + 2, "}<$")) |end| {
            if (s[end] == '}') {
                l.pos = end + 1;
                return .builtin;
            }
        }
    }
    const separators: []const u8 = if (l.lang == .maven) "<&$" else "<&";
    l.pos = std.mem.findAnyPos(u8, s, l.pos + 1, separators) orelse s.len;
    return .normal;
}

fn style(l: *Lexer) Kind {
    const s = l.line;
    const start = l.pos;
    const tail = s[start..];
    const c = tail[0];
    if (l.state == .comment) return delimited(l, 0, "*/", .comment, .comment);
    if (starts(tail, "/*")) return delimited(l, 2, "*/", .comment, .comment);
    if (c == '"' or c == '\'') {
        l.pos += 1;
        quoted(l, c, true, .normal, .normal);
        return .literal;
    }
    if (c == '@' or c == '!' or c == '#' or c == '.') {
        l.pos += 1;
        eatName(l, "");
        if (c == '@' or c == '!') return .builtin;
        if (c == '.' and tail.len > 1 and std.ascii.isDigit(tail[1])) return .number;
        if (c == '#' and (std.mem.findScalar(usize, &.{ 3, 4, 6, 8 }, l.pos - start - 1) != null)) {
            for (s[start + 1 .. l.pos]) |v| {
                if (!std.ascii.isHex(v)) break;
            } else if (!starts(std.mem.trimStart(u8, s[l.pos..], space), "{")) return .number;
        }
        return .type_name;
    }
    if (std.ascii.isDigit(c) or (c == '-' and tail.len > 1 and std.ascii.isDigit(tail[1]))) {
        eatName(l, ".%");
        return .number;
    }
    if (nameChar(c)) {
        eatName(l, "");
        const after = std.mem.trimStart(u8, s[l.pos..], space);
        if (starts(after, "(")) return .function;
        if (starts(after, "{")) return .type_name;
        if (starts(after, ":")) {
            if (l.css_boundary <= l.pos) l.css_boundary = std.mem.findAnyPos(u8, s, l.pos, "{};") orelse s.len;
            if (l.css_boundary < s.len and s[l.css_boundary] == '{') return .type_name;
            return .field;
        }
        return .normal;
    }
    l.pos += 1;
    return .punctuation;
}

fn runLength(s: []const u8) usize {
    var n: usize = 1;
    while (n < s.len and s[n] == s[0]) n += 1;
    return n;
}

pub fn heading(line: []const u8) ?u8 {
    const tail = std.mem.trimStart(u8, line, space);
    if (tail.len == 0 or tail[0] != '#' or line.len - tail.len > 3) return null;
    const n = runLength(tail);
    if (n > 6 or (n < tail.len and !std.ascii.isWhitespace(tail[n]))) return null;
    return @intCast(n);
}

fn markdown(l: *Lexer) Kind {
    const s = l.line;
    const tail = s[l.pos..];
    const c = tail[0];
    if (l.state == .fence) {
        const fence = l.state.fence;
        if (l.pos <= 3 and c == fence.char) {
            const count = runLength(tail);
            if (count >= fence.count and std.mem.trim(u8, tail[count..], space).len == 0) l.state = .normal;
        }
        return rest(l, .literal);
    }
    if (l.state == .comment) return delimited(l, 0, "-->", .comment, .comment);
    if (starts(tail, "<!--")) return delimited(l, 4, "-->", .comment, .comment);
    if (l.pos <= 3 and lineStart(l)) {
        if (heading(s) != null) return rest(l, .type_name);
        if (starts(tail, "```") or starts(tail, "~~~")) {
            l.state = .{ .fence = .{ .char = c, .count = @intCast(@min(runLength(tail), 65535)) } };
            return rest(l, .literal);
        }
        if (c == '>' or ((c == '*' or c == '-' or c == '+') and tail.len > 1 and std.ascii.isWhitespace(tail[1]))) {
            l.pos += 1;
            return .keyword;
        }
    }
    if (c == '`') {
        const n = runLength(tail);
        const close = std.mem.findPos(u8, tail, n, tail[0..n]) orelse return rest(l, .literal);
        l.pos += close + n;
        return .literal;
    }
    if (c == '[' or starts(tail, "![")) {
        // A new opening bracket starts a fresh candidate. Searching the
        // entire suffix for every unfinished label stalls the editor on
        // pasted tables or incomplete generated Markdown.
        const skip: usize = if (c == '!') 2 else 1;
        if (std.mem.findAnyPos(u8, tail, skip, "[]")) |end| {
            if (tail[end] == ']') {
                l.pos += end + 1;
                if (starts(s[l.pos..], "(")) {
                    if (std.mem.findAnyPos(u8, s, l.pos + 1, ")[")) |close| {
                        if (s[close] == ')') l.pos = close + 1;
                    }
                }
                return .function;
            }
        }
    }
    if (c == '*' or c == '_') {
        const n = runLength(tail);
        if (std.mem.findPos(u8, tail, n, tail[0..n])) |end| {
            l.pos += end + n;
            return .keyword;
        }
        // Re-checking every suffix of an unmatched horizontal rule would
        // rescan a single run of delimiters quadratically.
        l.pos += n;
        return .normal;
    }
    l.pos = std.mem.findAnyPos(u8, s, l.pos + 1, "<[!`*_") orelse s.len;
    return .normal;
}

fn cmakeBracket(l: *Lexer, count: u32, comment: bool) Kind {
    const s = l.line;
    while (std.mem.findScalarPos(u8, s, l.pos, ']')) |at| {
        l.pos = at + 1;
        while (l.pos < s.len and s[l.pos] == '=') l.pos += 1;
        if (l.pos - at - 1 == count and l.pos < s.len and s[l.pos] == ']') {
            l.pos += 1;
            l.state = .normal;
            return if (comment) .comment else .literal;
        }
    }
    l.state = if (comment) .{ .cmake_comment = count } else .{ .cmake_argument = count };
    return rest(l, if (comment) .comment else .literal);
}

fn cmake(l: *Lexer) Kind {
    const s = l.line;
    const start = l.pos;
    const tail = s[start..];
    const c = tail[0];
    switch (l.state) {
        .cmake_comment => |n| return cmakeBracket(l, n, true),
        .cmake_argument => |n| return cmakeBracket(l, n, false),
        .triple => {
            quoted(l, '"', true, l.state, .normal);
            return .literal;
        },
        else => {},
    }
    if (c == '[' or starts(tail, "#[")) {
        const first = start + @as(usize, if (c == '#') 2 else 1);
        var end = first;
        while (end < s.len and s[end] == '=') end += 1;
        if (end < s.len and s[end] == '[') {
            l.pos = end + 1;
            return cmakeBracket(l, @intCast(end - first), c == '#');
        }
    }
    if (c == '#') return rest(l, .comment);
    if (c == '"') {
        l.pos += 1;
        quoted(l, c, true, .{ .triple = c }, .normal);
        return .literal;
    }
    if (c == '$' and (starts(tail, "${") or starts(tail, "$ENV{") or starts(tail, "$CACHE{") or starts(tail, "$<"))) {
        const close: u8 = if (tail[1] == '<') '>' else '}';
        l.pos = if (std.mem.findScalarPos(u8, s, start + 2, close)) |p| p + 1 else s.len;
        return .builtin;
    }
    if (nameChar(c)) {
        eatName(l, ".:/");
        if (starts(std.mem.trimStart(u8, s[l.pos..], space), "(")) return .function;
        if (std.ascii.isDigit(c)) return .number;
        const name = s[start..l.pos];
        for ([_][]const u8{ "TRUE", "FALSE", "ON", "OFF" }) |flag| if (std.ascii.eqlIgnoreCase(name, flag)) return .special;
        if (std.ascii.isUpper(c)) return .keyword;
        return .normal;
    }
    l.pos += 1;
    return .punctuation;
}

/// Accept Intel and AT&T x86 names as well as ARM integer/vector registers.
pub fn isRegister(value: []const u8) bool {
    const bare = if (starts(value, "%")) value[1..] else value;
    var buf: [8]u8 = undefined;
    if (bare.len == 0 or bare.len > buf.len) return false;
    const name = std.ascii.lowerString(&buf, bare);
    if (std.mem.findAny(u8, name, "0123456789")) |i| {
        const prefix = name[0..i];
        var end = i + 1;
        while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
        const n = std.fmt.parseInt(u8, name[i..end], 10) catch return false;
        if (std.mem.eql(u8, prefix, "r")) return n <= 31 and (end == name.len or (end + 1 == name.len and std.mem.findScalar(u8, "bwd", name[end]) != null));
        if (end != name.len or n > 31) return false;
        for ([_][]const u8{ "w", "x", "v", "q", "d", "s", "h", "b", "mm", "xmm", "ymm", "zmm", "cr", "dr", "st", "k" }) |reg| if (std.mem.eql(u8, reg, prefix)) return true;
        return false;
    }
    const word = if (name.len == 3 and (name[0] == 'e' or name[0] == 'r')) name[1..] else name;
    for ([_][]const u8{ "ax", "bx", "cx", "dx", "si", "di", "bp", "sp", "ip" }) |reg| if (std.mem.eql(u8, reg, word)) return true;
    for ([_][]const u8{ "ah", "bh", "ch", "dh", "al", "bl", "cl", "dl", "dil", "sil", "bpl", "spl", "pc", "lr", "fp", "xzr", "wzr", "cs", "ds", "es", "fs", "gs", "ss", "eflags", "rflags" }) |reg| if (std.mem.eql(u8, reg, name)) return true;
    return false;
}

fn assembly(l: *Lexer) Kind {
    const s = l.line;
    const start = l.pos;
    const tail = s[start..];
    const c = tail[0];
    if (l.state == .comment) return delimited(l, 0, "*/", .comment, .comment);
    if (starts(tail, "/*")) return delimited(l, 2, "*/", .comment, .comment);
    if (c == ';' or starts(tail, "//") or (c == '#' and (tail.len < 2 or !(std.ascii.isDigit(tail[1]) or tail[1] == '-')))) return rest(l, .comment);
    if (c == '"' or c == '\'') {
        l.pos += 1;
        quoted(l, c, true, .normal, .normal);
        return .literal;
    }
    if (nameChar(c) or c == '.' or c == '%' or c == '$' or c == '#') {
        const before = std.mem.trimEnd(u8, s[0..start], space);
        eatName(l, ".%$#@");
        const name = s[start..l.pos];
        if (starts(std.mem.trimStart(u8, s[l.pos..], space), ":")) return .type_name;
        if (std.ascii.isDigit(c) or ((c == '-' or c == '$' or c == '#') and tail.len > 1 and (std.ascii.isDigit(tail[1]) or tail[1] == '-'))) return .number;
        if (isRegister(name)) return .builtin;
        if (c == '.' or c == '%') return .keyword;
        if (before.len == 0 or before[before.len - 1] == ':') return .function;
        for ([_][]const u8{ "ptr", "byte", "word", "dword", "qword", "short", "offset" }) |word| if (std.ascii.eqlIgnoreCase(name, word)) return .keyword;
        return .normal;
    }
    l.pos += 1;
    return .punctuation;
}

pub const Symbol = struct { token: Token, kind: syntax.SymbolKind };

/// Keep at most one outline entry per source line. These local spans are
/// also used by the workspace catalog without starting a language server.
pub fn symbol(l: *Lexer, first: ?Token) ?Symbol {
    var token = first orelse return null;
    const s = l.line;
    const text = s[token.start..token.end];
    const kind: syntax.SymbolKind = switch (l.lang) {
        .toml, .yaml, .json, .zon => blk: {
            if (l.lang == .zon and std.mem.eql(u8, text, ".")) token = l.next() orelse return null;
            if (l.lang == .yaml and std.mem.eql(u8, text, "-")) token = l.next() orelse return null;
            if (l.lang == .toml and token.kind == .type_name) {
                const n: usize = if (starts(text, "[[")) 2 else 1;
                token.start += n;
                token.end -= n;
                break :blk .type_name;
            }
            if (token.kind != .field) return null;
            if (l.lang == .zon and !keyFollowsZon(s[token.end..])) return null;
            if (s[token.start] == '"' or s[token.start] == '\'') {
                token.start += 1;
                token.end -= 1;
            }
            break :blk .constant;
        },
        .css => if (token.kind == .type_name or token.kind == .builtin) .selector else return null,
        .assembly => if (token.kind == .type_name) .function else return null,
        .markdown => blk: {
            if (token.kind != .type_name) return null;
            token.start += heading(s) orelse return null;
            while (token.start < token.end and std.ascii.isWhitespace(s[token.start])) token.start += 1;
            break :blk .type_name;
        },
        .shell, .powershell => return @import("scripts.zig").symbol(l, token),
        .llvm_ir, .mir, .mlir => return @import("ir.zig").symbol(l, token),
        .html, .xml, .maven => blk: {
            if (token.kind != .type_name or starts(text, "</")) return null;
            token.start += 1;
            break :blk .type_name;
        },
        .cmake => blk: {
            if (token.kind != .function) return null;
            const function = std.ascii.eqlIgnoreCase(text, "function") or std.ascii.eqlIgnoreCase(text, "macro");
            if (!function and !std.ascii.eqlIgnoreCase(text, "add_library") and !std.ascii.eqlIgnoreCase(text, "add_executable") and !std.ascii.eqlIgnoreCase(text, "project") and !std.ascii.eqlIgnoreCase(text, "set")) return null;
            const open = l.next() orelse return null;
            if (s[open.start] != '(') return null;
            token = l.next() orelse return null;
            if (token.kind == .punctuation or token.kind == .comment) return null;
            break :blk if (function) .function else .constant;
        },
        else => return null,
    };
    if (token.start >= token.end) return null;
    return .{ .token = token, .kind = kind };
}

fn keyFollowsZon(tail: []const u8) bool {
    return starts(std.mem.trimStart(u8, tail, space), "=");
}
