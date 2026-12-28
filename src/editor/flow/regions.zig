//! Locate function bodies once per revision using the editor's IR lexer.
//! Only byte ranges are kept. A document edit can move the entire buffer.
const std = @import("std");
const Doc = @import("../document.zig");
const syntax = @import("../syntax.zig");
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const starts = std.mem.startsWith;

pub const Span = struct {
    start: usize,
    end: usize,

    pub fn token(base: usize, item: syntax.Token) Span {
        return .{ .start = base + item.start, .end = base + item.end };
    }

    pub fn text(self: Span, doc: *const Doc) []const u8 {
        return doc.text()[self.start..self.end];
    }
};

pub const Region = struct {
    name: ?Span = null,
    start: usize,
    body: usize,
    end: usize,
    parent: ?usize = null,

    pub fn label(self: Region, doc: *const Doc) []const u8 {
        return if (self.name) |name| name.text(doc) else doc.name();
    }
};

/// The previous top-level function remains visible between definitions.
/// Nested MLIR regions are selected only while the caret is inside them.
pub fn at(regions: []const Region, pos: usize) ?usize {
    if (regions.len == 0) return null;
    var low: usize = 0;
    var high = regions.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (regions[mid].start > pos) high = mid else low = mid + 1;
    }
    var i = low -| 1;
    while (regions[i].parent) |parent| {
        if (pos < regions[i].end) break;
        i = parent;
    }
    return i;
}

pub fn scan(a: Allocator, doc: *const Doc, out: *std.ArrayList(Region)) !void {
    out.clearRetainingCapacity();
    switch (doc.index.lang) {
        .mir => try machine(a, doc, out),
        .llvm_ir, .mlir => try braced(a, doc, out),
        else => {},
    }
}

fn machine(a: Allocator, doc: *const Doc, out: *std.ArrayList(Region)) !void {
    var name: ?Span = null;
    var first: ?usize = null;
    var current: ?usize = null;
    var body_indent: usize = 0;
    var snippet: ?usize = null;
    var yaml = false;
    for (0..doc.lineCount()) |row| {
        const raw = doc.line(row);
        const code = std.mem.trimStart(u8, raw, " \t");
        if (code.len == 0 or code[0] == '#' or code[0] == ';') continue;
        const indent = raw.len - code.len;
        const base = doc.startOf(row) + indent;
        if (current) |i| {
            if (indent > body_indent) continue;
            out.items[i].end = doc.startOf(row);
            current = null;
            first = null;
            name = null;
        }
        if (starts(u8, code, "---") or starts(u8, code, "...")) {
            yaml = true;
            name = null;
            first = null;
        } else if (starts(u8, code, "name:") and (first == null or indent == 0)) {
            var lex = syntax.Lexer{ .lang = .mir, .line = code, .pos = 5 };
            const id = lex.next() orelse continue;
            if (id.kind == .comment) continue;
            name = Span.token(base, id);
            first = base;
        } else if (starts(u8, code, "body:")) {
            current = out.items.len;
            body_indent = indent;
            try out.append(a, .{ .name = name, .start = first orelse base, .body = doc.startOf(row + 1), .end = doc.text().len });
        } else if (!yaml and snippet == null and starts(u8, code, "bb.")) {
            snippet = base;
        }
    }
    if (out.items.len == 0 and snippet != null) {
        try out.append(a, .{ .name = name, .start = first orelse 0, .body = snippet.?, .end = doc.text().len });
    }
}

const Header = struct {
    start: usize,
    name: ?Span = null,
    parens: usize = 0,
    arguments_done: bool = false,
    attributes: bool = false,
};

const Brace = struct {
    body: usize,
    scope: ?usize = null,
    owner: ?usize,
    operation: ?Span = null,
};

fn braced(a: Allocator, doc: *const Doc, out: *std.ArrayList(Region)) !void {
    const mlir = doc.index.lang == .mlir;
    var stack: std.ArrayList(Brace) = .empty;
    defer stack.deinit(a);
    var header: ?Header = null;
    var parent: ?usize = null;
    var snippet: ?usize = null;
    var closing_attribute: ?usize = null;
    for (0..doc.lineCount()) |row| {
        var lex = syntax.Lexer.forLine(doc.index.lang, doc, row, .normal);
        var operation: ?Span = null;
        var first = true;
        while (lex.next()) |tok| {
            if (tok.kind == .comment) break;
            const value = lex.line[tok.start..tok.end];
            const span = Span.token(lex.base, tok);
            const head = first;
            first = false;
            if (head or (mlir and tok.kind == .function and operation != null and operation.?.text(doc)[0] == '%')) operation = span;
            if ((!mlir and eq(u8, value, "define")) or
                (mlir and (eq(u8, value, "func") or std.mem.endsWith(u8, value, ".func")) and value[0] != '@' and value[0] != '%'))
            {
                header = .{ .start = if (head) lex.base else span.start };
                closing_attribute = null;
                continue;
            }
            if (eq(u8, value, "}")) {
                const frame = stack.pop() orelse continue;
                if (frame.scope) |i| out.items[i].end = span.start;
                parent = frame.owner;
                if (header != null and header.?.attributes and closing_attribute == stack.items.len) {
                    header.?.attributes = false;
                    closing_attribute = null;
                }
                continue;
            }
            if (header) |*h| {
                if (h.name == null and value[0] == '@') {
                    h.name = span;
                } else if (h.name != null) {
                    if (eq(u8, value, "(")) h.parens += 1;
                    if (eq(u8, value, ")") and h.parens > 0) {
                        h.parens -= 1;
                        h.arguments_done = h.parens == 0;
                    }
                    if (mlir and eq(u8, value, "attributes")) {
                        h.attributes = true;
                        closing_attribute = stack.items.len;
                    }
                }
            }
            if (eq(u8, value, "{")) {
                var frame = Brace{ .body = span.end, .owner = parent, .operation = operation };
                if (header) |h| {
                    if (h.arguments_done and h.parens == 0 and !h.attributes) {
                        frame.scope = out.items.len;
                        try out.append(a, .{ .name = h.name, .start = h.start, .body = span.end, .end = doc.text().len, .parent = parent });
                        parent = frame.scope;
                        header = null;
                    }
                }
                try stack.append(a, frame);
                continue;
            }
            if (!head) continue;
            const tail = std.mem.trimStart(u8, lex.line[tok.end..], " \t");
            if (mlir and value[0] == '^' and (starts(u8, tail, ":") or starts(u8, tail, "("))) {
                // Regions without a label (e.g. scf.if with only a yield)
                // remain part of the parent card. A label introduces a new
                // local namespace even when a sibling uses the same name.
                if (stack.items.len != 0) {
                    const frame = &stack.items[stack.items.len - 1];
                    if (frame.scope == null) {
                        frame.scope = out.items.len;
                        try out.append(a, .{ .name = frame.operation, .start = frame.body, .body = frame.body, .end = doc.text().len, .parent = frame.owner });
                        parent = frame.scope;
                    }
                } else if (snippet == null) snippet = span.start;
            } else if (!mlir and parent == null and starts(u8, tail, ":") and snippet == null) {
                snippet = span.start;
            }
        }
    }
    if (out.items.len == 0 and snippet != null) {
        try out.append(a, .{ .start = 0, .body = 0, .end = doc.text().len });
    }
}
