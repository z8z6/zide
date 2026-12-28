//! Reuse physical tokens across soft breaks, for files and short previews.
//! Paint only the visible bytes, but always classify the complete token.
const syntax = @import("syntax.zig");
const Scheme = @import("colors.zig");
const Doc = @import("document.zig");
const Wrapping = @import("wrapping.zig");
const Tabs = @import("zide_ui").columns.Tabs;
const Runs = @This();
const Semantic = @import("semantic_highlight.zig");

row: ?usize = null,
lexer: syntax.Lexer = undefined,
pending: ?syntax.Token = null,
semantic: Semantic.Line = .{},
tabs: Tabs = .{},
offset: usize = 0,
end: usize = 0,
column: usize = 0,

pub const Piece = struct {
    value: []const u8,
    column: usize,
    width: usize,
    role: Scheme.Role,
};

pub fn begin(self: *Runs, doc: *const Doc, part: Wrapping.Line) void {
    if (self.row != part.row) {
        self.row = part.row;
        self.lexer = syntax.Lexer.forLine(doc.index.lang, doc, part.row, doc.index.mini.items[part.row].state);
        self.semantic = doc.semantic.line(doc.revision, doc.text().len, self.lexer.base);
        self.pending = null;
    }
    self.tabs = part.tabs;
    self.offset = part.start;
    self.end = part.end;
    self.column = part.left;
}

/// Preview rows arrive in source order. A wrapped fragment restarts at
/// display column zero, while the lexer stays on the complete physical line.
pub fn snippet(self: *Runs, lang: syntax.Language, source: []const u8, base: usize, line: []const u8, start: usize, end: usize) void {
    if (self.row != base) {
        const state = if (self.row != null) self.lexer.state else syntax.Lexer.State.normal;
        self.row = base;
        self.lexer = .{ .lang = lang, .source = source, .line = line, .base = base, .state = state };
        self.semantic = .{};
        self.pending = null;
    }
    self.offset = start;
    self.end = end;
    self.column = 0;
}

pub fn next(self: *Runs) ?Piece {
    while (self.offset < self.end) {
        const tok = self.pending orelse self.lexer.next() orelse return null;
        if (tok.start >= self.end) {
            self.pending = tok;
            return null;
        }
        self.pending = null;
        if (tok.end <= self.offset) continue;
        const line = self.lexer.line;
        const a = @max(self.offset, tok.start);
        var z = @min(self.end, tok.end);
        const role = self.semantic.overlay(a, &z, Scheme.classify(self.lexer.lang, line, tok));
        if (tok.end > z) self.pending = tok;
        const column = self.column + self.tabs.width(line[self.offset..a], self.column);
        const width = self.tabs.width(line[a..z], column);
        self.offset = z;
        self.column = column + width;
        return .{ .value = line[a..z], .column = column, .width = width, .role = role };
    }
    return null;
}

test "a wrapped hover signature uses the same complete token for color on both rows" {
    const t = @import("std").testing;
    const sig = "fn validate(self: Forward) !void";
    var runs = Runs{};
    runs.snippet(.zig, sig, 0, sig, 0, 6);
    try t.expectEqual(Scheme.Role.keyword, runs.next().?.role);
    const prefix = runs.next().?;
    try t.expectEqualStrings("val", prefix.value);
    try t.expectEqual(Scheme.Role.function, prefix.role);
    try t.expect(runs.next() == null);
    runs.snippet(.zig, sig, 0, sig, 6, sig.len);
    const suffix = runs.next().?;
    try t.expectEqualStrings("idate", suffix.value);
    try t.expectEqual(prefix.role, suffix.role);
    try t.expectEqual(0, suffix.column);
}

test "semantic overlays split a local token across wraps without coloring header paths or comments" {
    const std = @import("std");
    const t = std.testing;
    const source = "#include <core/io.h>\n\tabcde // abcde";
    var doc = try Doc.init(t.allocator, "sample.cpp", source);
    defer doc.deinit();
    try doc.reflow(100);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const base: u32 = @intCast(doc.startOf(1));
    const spans = try arena.allocator().dupe(Semantic.Span, &.{
        .{ .start = 18, .end = 19, .role = .field },
        .{ .start = base + 2, .end = base + 5, .role = .parameter },
        .{ .start = base + 10, .end = base + 15, .role = .function },
    });
    doc.semantic.adopt(&arena, spans, doc.revision, doc.text().len);
    var runs = Runs{};
    runs.begin(&doc, doc.wrapping.line(&doc, 0));
    try t.expectEqual(Scheme.Role.preprocessor, runs.next().?.role);
    const header = runs.next().?;
    try t.expectEqualStrings("<core/io.h>", header.value);
    try t.expectEqual(Scheme.Role.literal, header.role);
    try t.expect(runs.next() == null);
    var part = doc.wrapping.line(&doc, 1);
    const end = part.end;
    part.end = 3;
    runs.begin(&doc, part);
    const first = runs.next().?;
    try t.expectEqualStrings("a", first.value);
    try t.expectEqual(doc.tabs.size, first.column);
    try t.expectEqual(Scheme.Role.normal, first.role);
    const second = runs.next().?;
    try t.expectEqualStrings("b", second.value);
    try t.expectEqual(Scheme.Role.parameter, second.role);
    try t.expect(runs.next() == null);
    part.start = part.end;
    part.end = end;
    part.left = first.column + 2;
    runs.begin(&doc, part);
    const wrapped = runs.next().?;
    try t.expectEqualStrings("cd", wrapped.value);
    try t.expectEqual(Scheme.Role.parameter, wrapped.role);
    try t.expectEqual(part.left, wrapped.column);
    try t.expectEqualStrings("e", runs.next().?.value);
    try t.expectEqual(Scheme.Role.comment, runs.next().?.role);
    try t.expect(runs.next() == null);
    const mini = try doc.wrapping.minimap.rectangles(&doc, 97, 100);
    for (mini) |rect| {
        if (rect.color == @backingInt(Scheme.Role.parameter)) break;
    } else return error.MissingSemanticMinimap;
}

test "typing invalidates affected lines only and shifts unchanged semantic colors through undo" {
    const std = @import("std");
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "demo.c", "first\nmiddle\nlast");
    defer doc.deinit();
    try doc.reflow(100);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const spans = try arena.allocator().dupe(Semantic.Span, &.{
        .{ .start = 0, .end = 5, .role = .parameter },
        .{ .start = 6, .end = 12, .role = .function },
        .{ .start = 13, .end = 17, .role = .macro },
    });
    doc.semantic.adopt(&arena, spans, doc.revision, doc.text().len);
    doc.move(8, false);
    try doc.insert("中\n");
    try doc.insert("123");
    try doc.reflow(100);
    var runs = Runs{};
    runs.begin(&doc, doc.wrapping.line(&doc, 0));
    try t.expectEqual(Scheme.Role.parameter, runs.next().?.role);
    runs.begin(&doc, doc.wrapping.line(&doc, 1));
    try t.expectEqual(Scheme.Role.normal, runs.next().?.role);
    runs.begin(&doc, doc.wrapping.line(&doc, 2));
    try t.expectEqual(Scheme.Role.number, runs.next().?.role);
    runs.begin(&doc, doc.wrapping.line(&doc, 3));
    try t.expectEqual(Scheme.Role.macro, runs.next().?.role);
    try doc.undo(false);
    try doc.undo(false);
    try doc.reflow(100);
    runs.begin(&doc, doc.wrapping.line(&doc, 1));
    try t.expectEqual(Scheme.Role.function, runs.next().?.role);
}
