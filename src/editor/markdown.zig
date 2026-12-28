//! Read-only Markdown blocks and inline spans. All slices refer to the current
//! document and are consumed synchronously by the preview layout.
const std = @import("std");
const Doc = @import("document.zig");
const trim = " \t\r";
const starts = std.mem.startsWith;

pub const Kind = enum { heading, paragraph, quote, bullet, ordered, task, rule, code, table };
pub const Block = struct {
    kind: Kind,
    row: usize,
    end: usize, // Exclusive. For a fence, excludes the closing delimiter.
    content: []const u8,
    level: usize = 0,
    marker: []const u8 = "",
    checked: bool = false,
};

pub const Reader = struct {
    doc: *const Doc,
    row: usize = 0,

    pub fn next(self: *Reader) ?Block {
        const doc = self.doc;
        while (self.row < doc.lineCount()) {
            const row = self.row;
            self.row += 1;
            const raw = doc.line(row);
            const line = std.mem.trim(u8, raw, trim);
            if (line.len == 0) continue;
            var b = Block{ .kind = .paragraph, .row = row, .end = self.row, .content = line };
            const n = run(line);
            const after = line[n..];
            switch (line[0]) {
                '`', '~' => if (n >= 3 and (line[0] != '`' or std.mem.findScalar(u8, after, '`') == null)) {
                    b.kind = .code;
                    var info = std.mem.tokenizeAny(u8, after, trim);
                    b.content = info.next() orelse "";
                    while (self.row < doc.lineCount()) {
                        const close = std.mem.trim(u8, doc.line(self.row), trim);
                        self.row += 1;
                        if (close.len >= n and close[0] == line[0] and run(close) == close.len) break;
                        b.end = self.row;
                    }
                    return b;
                },
                '#' => if (n <= 6 and (after.len == 0 or std.ascii.isWhitespace(after[0]))) {
                    b.kind = .heading;
                    b.level = n;
                    const head = std.mem.trimEnd(u8, after, "#");
                    b.content = std.mem.trim(u8, if (head.len != 0 and std.ascii.isWhitespace(head[head.len - 1])) head else after, trim);
                    return b;
                },
                '>' => {
                    b.kind = .quote;
                    b.content = std.mem.trimStart(u8, after, trim);
                    b.level = n;
                    return b;
                },
                '-', '*', '_' => if (rule(line)) {
                    b.kind = .rule;
                    return b;
                },
                else => {},
            }
            if (listMarker(line)) |size| {
                b.kind = if (size > 1) .ordered else .bullet;
                b.marker = line[0..size];
                b.level = (raw.len - std.mem.trimStart(u8, raw, trim).len) / 2;
                const item = std.mem.trimStart(u8, line[size..], trim);
                b.content = item;
                if (item.len >= 3 and item[0] == '[' and item[2] == ']' and (item[1] == ' ' or std.ascii.toLower(item[1]) == 'x') and (item.len == 3 or std.ascii.isWhitespace(item[3]))) {
                    b.kind = .task;
                    b.checked = item[1] != ' ';
                    b.content = std.mem.trimStart(u8, item[3..], trim);
                }
                return b;
            }
            const next_line = std.mem.trim(u8, doc.line(self.row), trim);
            if (next_line.len != 0 and (next_line[0] == '-' or next_line[0] == '=') and run(next_line) == next_line.len) {
                b.kind = .heading;
                b.level = if (next_line[0] == '=') 1 else 2;
                self.row += 1;
                b.end = self.row;
            } else if (isTable(line, next_line)) {
                b.kind = .table;
                self.row += 1;
                while (self.row < doc.lineCount() and std.mem.findScalar(u8, doc.line(self.row), '|') != null) self.row += 1;
                b.end = self.row;
            }
            return b;
        }
        return null;
    }
};

fn run(s: []const u8) usize {
    var n: usize = 1;
    while (n < s.len and s[n] == s[0]) n += 1;
    return n;
}

fn rule(line: []const u8) bool {
    var n: usize = 0;
    for (line) |ch| {
        if (ch == line[0]) n += 1 else if (!std.ascii.isWhitespace(ch)) return false;
    }
    return n >= 3;
}

fn listMarker(line: []const u8) ?usize {
    var len: usize = 1;
    if (std.ascii.isDigit(line[0])) {
        while (len < line.len and len < 9 and std.ascii.isDigit(line[len])) len += 1;
        if (len >= line.len or (line[len] != '.' and line[len] != ')')) return null;
        len += 1;
    } else if (line[0] != '-' and line[0] != '+' and line[0] != '*') return null;
    return if (len < line.len and std.ascii.isWhitespace(line[len])) len else null;
}

pub const Alignment = enum { left, center, right };
pub const Cells = struct {
    rest: ?[]const u8,

    pub fn init(line: []const u8) Cells {
        const s = std.mem.trim(u8, line, trim);
        return .{ .rest = if (starts(u8, s, "|")) s[1..] else s };
    }

    pub fn next(self: *Cells) ?[]const u8 {
        const s = self.rest orelse return null;
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len) {
                i += 1;
            } else if (s[i] == '`') {
                const n = run(s[i..]);
                if (closingCode(s[i..], n)) |at| i += at + n - 1 else i += n - 1;
            } else if (s[i] == '|') {
                self.rest = if (i + 1 < s.len) s[i + 1 ..] else null;
                return std.mem.trim(u8, s[0..i], trim);
            }
        }
        self.rest = null;
        return std.mem.trim(u8, s, trim);
    }

    pub fn alignment(cell: []const u8) Alignment {
        if (!std.mem.endsWith(u8, cell, ":")) return .left;
        return if (starts(u8, cell, ":")) .center else .right;
    }
};

fn isTable(head: []const u8, separator: []const u8) bool {
    if (std.mem.findScalar(u8, head, '|') == null or std.mem.findScalar(u8, separator, '|') == null) return false;
    var cells = Cells.init(head);
    var columns = Cells.init(separator);
    while (columns.next()) |col| {
        if (cells.next() == null) return false;
        const dashes = std.mem.trim(u8, col, ":");
        if (dashes.len == 0 or dashes[0] != '-' or run(dashes) != dashes.len) return false;
    }
    return cells.next() == null;
}

pub const Style = packed struct {
    bold: bool = false,
    italic: bool = false,
    strike: bool = false,
    code: bool = false,
    image: bool = false,
};
pub const Span = struct {
    value: []const u8,
    style: Style = .{},
    link: []const u8 = "",
};

/// Limit lookahead while the user is typing incomplete Markdown. Unmatched
/// punctuation stays literal. Inline code never recursively interprets markup.
const lookahead = 4096;

fn closingCode(s: []const u8, n: usize) ?usize {
    var i = n;
    const limit = @min(s.len, n + lookahead);
    while (i < limit) {
        const at = std.mem.findScalarPos(u8, s[0..limit], i, '`') orelse break;
        const size = run(s[at..]);
        if (size == n) return at;
        i = at + size;
    }
    return null;
}

const Match = struct { span: Span, end: usize };

fn delimited(s: []const u8, before: u8, inherited: Span) ?Match {
    const ch = s[0];
    var span = inherited;
    if (ch == '`') {
        const n = run(s);
        const stop = closingCode(s, n) orelse return null;
        span.style.code = true;
        span.value = s[n..stop];
        if (starts(u8, span.value, " ") and std.mem.endsWith(u8, span.value, " ") and std.mem.trim(u8, span.value, " ").len > 0)
            span.value = span.value[1 .. span.value.len - 1];
        return .{ .span = span, .end = stop + n };
    }
    const chars = s[0..@min(s.len, lookahead)];
    if (ch == '<') {
        if (!starts(u8, chars, "<https://") and !starts(u8, chars, "<http://") and !starts(u8, chars, "<mailto:")) return null;
        const stop = std.mem.findScalar(u8, chars, '>') orelse return null;
        span.value = chars[1..stop];
        span.link = span.value;
        return .{ .span = span, .end = stop + 1 };
    }
    if (ch == '[' or (ch == '!' and starts(u8, chars, "!["))) {
        const open = std.mem.find(u8, chars, "](") orelse return null;
        const first: usize = if (ch == '!') 2 else 1;
        if (open < first or std.mem.findAny(u8, chars[first..open], "[]") != null) return null;
        var depth: usize = 1;
        var end = open + 2;
        while (end < chars.len) : (end += 1) {
            if (chars[end] == '\\') {
                end += 1;
            } else if (chars[end] == '(') {
                depth += 1;
            } else if (chars[end] == ')') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (depth != 0) return null;
        span.style.image = ch == '!';
        span.link = std.mem.trim(u8, chars[open + 2 .. end], trim);
        span.value = if (first == open) span.link else chars[first..open];
        return .{ .span = span, .end = end + 1 };
    }
    if (ch != '*' and ch != '_' and ch != '~') return null;
    const n = run(chars);
    if (n > 3 or (ch == '~' and n != 2) or n == chars.len or std.ascii.isWhitespace(chars[n])) return null;
    if (ch == '_' and std.ascii.isAlphanumeric(before)) return null;
    var i = n;
    while (i < chars.len) {
        if (chars[i] == '\\') {
            i += 2;
        } else if (chars[i] == '`') {
            const count = run(chars[i..]);
            if (closingCode(chars[i..], count)) |stop| i += stop + count else i += count;
        } else if (chars[i] == ch) {
            const size = run(chars[i..]);
            const end = i + size;
            if (size == n and !std.ascii.isWhitespace(chars[i - 1]) and !(ch == '_' and end < chars.len and std.ascii.isAlphanumeric(chars[end]))) {
                if (ch == '~') span.style.strike = true else {
                    if (n >= 2) span.style.bold = true;
                    if (n != 2) span.style.italic = true;
                }
                span.value = chars[n..i];
                return .{ .span = span, .end = end };
            }
            i = end;
        } else i += 1;
    }
    return null;
}

pub fn spans(a: std.mem.Allocator, result: *std.ArrayList(Span), parent: Span, depth: usize) !void {
    if (parent.style.code or parent.style.image or depth >= 8) return result.append(a, parent);
    const s = parent.value;
    var i: usize = 0;
    var start: usize = 0;
    var plain = parent;
    while (std.mem.findAnyPos(u8, s, i, "\\`*_~[!<")) |at| {
        if (s[at] == '\\' and at + 1 < s.len and std.ascii.isAscii(s[at + 1]) and !std.ascii.isAlphanumeric(s[at + 1]) and !std.ascii.isWhitespace(s[at + 1])) {
            plain.value = s[start..at];
            if (plain.value.len != 0) try result.append(a, plain);
            start = at + 1;
            i = at + 2;
        } else if (delimited(s[at..], if (at != 0) s[at - 1] else ' ', parent)) |m| {
            plain.value = s[start..at];
            if (plain.value.len != 0) try result.append(a, plain);
            try spans(a, result, m.span, depth + 1);
            i = at + m.end;
            start = i;
        } else {
            i = at + switch (s[at]) {
                '`', '*', '_', '~' => run(s[at..]),
                else => @as(usize, 1),
            };
        }
    }
    plain.value = s[start..];
    if (plain.value.len != 0) try result.append(a, plain);
}
