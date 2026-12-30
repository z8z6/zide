//! A bounded same-file preview for the interval before a language server
//! responds, and for documents that have no server. Never borrow editor text
//! across edits or keep a server message alive for the duration of a tooltip.
const std = @import("std");
const Doc = @import("document.zig");
const syntax = @import("syntax.zig");
const Preview = @This();
const storage_keywords = syntax.words("const var let val");

bytes: [4096]u8 = undefined,
len: usize = 0,
code_len: usize = 0,
lang: syntax.Language = .plain,

pub fn text(self: *const Preview) []const u8 {
    return self.bytes[0..self.len];
}

pub fn clear(self: *Preview) void {
    self.len = 0;
    self.code_len = 0;
    self.lang = .plain;
}

fn append(self: *Preview, value: []const u8) void {
    var n = @min(value.len, self.bytes.len - self.len);
    while (n > 0 and n < value.len and value[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(self.bytes[self.len..][0..n], value[0..n]);
    self.len += n;
}

pub fn signature(self: *const Preview) []const u8 {
    return self.bytes[0..self.code_len];
}

pub fn notes(self: *const Preview) []const u8 {
    return std.mem.trimStart(u8, self.bytes[self.code_len..self.len], "\n");
}

pub fn addNotes(self: *Preview, value: []const u8) void {
    var lines = std.mem.splitScalar(u8, value, '\n');
    var gap = false;
    while (lines.next()) |raw| {
        const line = trim(raw);
        if (line.len == 0 or std.mem.eql(u8, line, "---")) {
            gap = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "```") or std.mem.startsWith(u8, line, "~~~") or
            std.mem.startsWith(u8, line, "Source: *[")) continue;
        if (self.len > 0) self.append(if (gap and self.len > self.code_len) "\n\n" else "\n");
        gap = false;
        // A text-only preview retains link captions without displaying long
        // URLs or invoking commands from the hover response.
        var remaining = line;
        while (remaining.len > 0) {
            const at = std.mem.findAny(u8, remaining, "`[&\\") orelse break;
            self.append(remaining[0..at]);
            remaining = remaining[at..];
            if (remaining[0] == '\\' and remaining.len > 1 and std.mem.findScalar(u8, "`*_[]<>", remaining[1]) != null) {
                if (remaining[1] != '`') self.append(remaining[1..2]);
                remaining = remaining[2..];
                continue;
            }
            if (remaining[0] == '[') {
                if (std.mem.find(u8, remaining, "](")) |caption| {
                    if (std.mem.findScalarPos(u8, remaining, caption + 2, ')')) |end| {
                        self.append(remaining[1..caption]);
                        remaining = remaining[end + 1 ..];
                        continue;
                    }
                }
            }
            if (std.mem.startsWith(u8, remaining, "&lt;") or std.mem.startsWith(u8, remaining, "&gt;")) {
                self.append(if (remaining[1] == 'l') "<" else ">");
                remaining = remaining[4..];
                continue;
            }
            if (remaining[0] != '`') self.append(remaining[0..1]);
            remaining = remaining[1..];
        }
        self.append(remaining);
    }
}

/// Local expansions are source text, not server Markdown. Preserve literal
/// brackets, escape sequences and translated strings exactly as written.
pub fn reflection(self: *Preview, expr: []const u8, values: []const u8, example: ?usize) void {
    self.clear();
    self.lang = .zig;
    self.append(expr);
    self.code_len = self.len;
    if (example) |line| {
        self.append("\n≈ ");
        self.append(@import("../strings.zig").tr(.zig_example));
        var buf: [32]u8 = undefined;
        self.append(std.fmt.bufPrint(&buf, " · L{d}", .{line}) catch "");
    }
    self.append("\n");
    self.append(values);
}

pub fn server(self: *Preview, value: []const u8) void {
    if (std.mem.trim(u8, value, " \t\r\n").len == 0) return;
    const parts = @import("hover_format.zig").split(self.lang, value);
    var result = Preview{ .lang = self.lang };
    result.append(if (parts.code.len != 0) parts.code else self.signature());
    result.code_len = result.len;
    result.addNotes(parts.before);
    result.addNotes(parts.after);
    // Some servers omit ordinary // comments. Keep local documentation
    // only for a matching declaration with no server documentation.
    const local_sig = std.mem.trimEnd(u8, self.signature(), ";");
    if (result.notes().len == 0 and local_sig.len > 0 and std.mem.find(u8, result.signature(), local_sig) != null) {
        result.addNotes(self.notes());
    }
    if (parts.context.len != 0) result.addNotes(parts.context);
    if (result.len != 0) self.* = result;
}

fn trim(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r");
}

fn comment(line: []const u8, hash: bool) ?[]const u8 {
    const s = trim(line);
    if (std.mem.startsWith(u8, s, "//")) return std.mem.trimStart(u8, s, "/! \t");
    if (hash and std.mem.startsWith(u8, s, "#")) return std.mem.trimStart(u8, s, "# \t");
    return null;
}

fn documentation(self: *Preview, doc: *const Doc, row: usize) void {
    if (row == 0) return;
    const hash = switch (doc.index.lang) {
        .python, .shell, .powershell, .yaml, .toml, .cmake => true,
        else => false,
    };
    const block = std.mem.endsWith(u8, trim(doc.line(row - 1)), "*/");
    var first = row;
    while (first > row -| 12) {
        const line = trim(doc.line(first - 1));
        if (!block and comment(line, hash) == null) break;
        first -= 1;
        if (block and std.mem.startsWith(u8, line, "/*")) break;
    }
    if (block and !std.mem.startsWith(u8, trim(doc.line(first)), "/*")) return;
    for (first..row) |i| {
        const line = trim(doc.line(i));
        const body = if (block) blk: {
            const start = if (i == first) line[2..] else line;
            const end = if (std.mem.endsWith(u8, start, "*/")) start[0 .. start.len - 2] else start;
            break :blk trim(std.mem.trimStart(u8, end, "*! \t"));
        } else comment(line, hash).?;
        if (body.len == 0) continue;
        self.append("\n");
        self.append(body);
    }
}

pub fn local(self: *Preview, doc: *const Doc, range: Doc.Range) void {
    self.clear();
    self.lang = doc.index.lang;
    const offset = declaration(doc, range) orelse return;
    const row = doc.rowAt(offset);
    const line = doc.line(row);
    const tail = offset + (range.end - range.start) - doc.startOf(row);
    // Don't put the body of an inline function into the signature.
    const opening = std.mem.findScalarPos(u8, line, tail, '{') orelse line.len;
    const declaration_text = trim(line[0..opening]);
    if (declaration_text.len == 0) return;
    self.append(declaration_text);
    self.code_len = self.len;
    self.documentation(doc, row);
}

// Local variables are often absent from document outlines. Look for explicit
// declarations only, in a small window ending at the hovered line.
fn variable(doc: *const Doc, row: usize, name: []const u8) ?usize {
    const lang = doc.index.lang;
    const bytes = doc.line(row);
    if (bytes.len > 2048 or std.mem.find(u8, bytes, name) == null) return null;
    var lexer = syntax.Lexer.forLine(lang, doc, row, doc.index.mini.items[row].state);
    var prev: ?syntax.Token = null;
    while (lexer.next()) |token| {
        if (token.kind == .comment or token.kind == .literal) return null;
        const word = bytes[token.start..token.end];
        if (std.mem.eql(u8, word, name)) {
            const rest = std.mem.trimStart(u8, bytes[token.end..], " \t");
            if (prev) |p| {
                const before = bytes[p.start..p.end];
                const typed = (lang == .c or lang == .cpp or lang == .java or lang == .csharp) and
                    (p.kind == .type_name or std.mem.eql(u8, before, "auto"));
                if (typed or storage_keywords.has(before)) return doc.startOf(row) + token.start;
            } else if ((lang == .python and (std.mem.startsWith(u8, rest, ":") or (std.mem.startsWith(u8, rest, "=") and !std.mem.startsWith(u8, rest, "==")))) or
                (lang == .go and std.mem.startsWith(u8, rest, ":="))) return doc.startOf(row) + token.start;
        }
        if (token.kind == .punctuation) break;
        prev = token;
    }
    return null;
}

pub fn declaration(doc: *const Doc, range: Doc.Range) ?usize {
    if (doc.index.revision != doc.revision or range.end > doc.text().len or range.start >= range.end or range.end - range.start > 256) return null;
    const name = doc.text()[range.start..range.end];
    const row = doc.rowAt(range.start);
    const field = range.start != 0 and doc.text()[range.start - 1] == '.';
    if (!field and !doc.index.lang.structuredSyntax() and doc.index.lang != .zon) {
        var i = row + 1;
        var indent = doc.index.mini.items[row].indent;
        while (i > row -| 80) {
            i -= 1;
            const line = doc.index.mini.items[i];
            if (line.width == 0 or line.indent > indent or line.kind == .comment) continue;
            indent = line.indent;
            if (variable(doc, i, name)) |pos| return pos;
        }
    }
    var found: ?usize = null;
    for (doc.index.symbols.items) |symbol| {
        if (!std.mem.eql(u8, symbol.name(doc), name)) continue;
        if (symbol.start == range.start) return symbol.start;
        if (found != null) return null; // Ambiguous overloads require semantic resolution.
        found = symbol.start;
    }
    return found;
}

test "preview owns function signatures and multilingual documentation" {
    const t = std.testing;
    const source = "/// 计算采样数。\n/// Preserves channels.\nfn sample(n: u32) u32 { return n; }\nconst next = sample(2);";
    var doc = try Doc.init(t.allocator, "hover.zig", source);
    defer doc.deinit();
    try doc.index.update(&doc);
    const at = std.mem.findLast(u8, source, "sample").?;
    var preview = Preview{};
    preview.local(&doc, doc.word(at));
    try t.expectEqualStrings("fn sample(n: u32) u32\n计算采样数。\nPreserves channels.", preview.text());
    preview.server(" \n ");
    try t.expect(preview.len != 0);
    preview.server("fn sample(n: u32) u32");
    try t.expectEqualStrings("fn sample(n: u32) u32\n计算采样数。\nPreserves channels.", preview.text());
    preview.server("fn sample(n: u64) u64\nExtra details");
    try t.expectEqualStrings("fn sample(n: u64) u64\nExtra details", preview.text());
}

test "local variables use adjacent comments and avoid sibling scopes" {
    const t = std.testing;
    const source = "void f() {\n  /** In frames. */\n  int count = 4;\n  use(count);\n}\nvoid g() {\n  use(count);\n}";
    var doc = try Doc.init(t.allocator, "count.cpp", source);
    defer doc.deinit();
    try doc.index.update(&doc);
    var preview = Preview{};
    preview.local(&doc, doc.word(std.mem.find(u8, source, "use(count)").? + 5));
    try t.expectEqualStrings("int count = 4;\nIn frames.", preview.text());
    preview.local(&doc, doc.word(std.mem.findLast(u8, source, "count").?));
    try t.expectEqual(@as(usize, 0), preview.len);
}

test "hover documentation remains readable without Markdown or source URIs" {
    const t = std.testing;
    var preview = Preview{ .lang = .cpp };
    preview.server("```cpp\nint size()\n```\nUses \\`sizeof(T)\\`. See [docs](https://example.org/).\nSource: *[local](file:///a)*");
    try t.expectEqualStrings("int size()", preview.signature());
    try t.expectEqualStrings("Uses sizeof(T). See docs.", preview.notes());
    preview.clear();
    preview.lang = .css;
    preview.server("Syntax: &lt;color&gt;");
    try t.expectEqualStrings("", preview.signature());
    try t.expectEqualStrings("Syntax: <color>", preview.notes());
}
