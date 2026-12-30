//! Lightweight, incremental index for searches and content-browser previews.
//! No GUI types and no file edits. The cache owns names, never document pointers.
const std = @import("std");
const Scheme = @import("colors.zig");
const syntax = @import("syntax.zig");
const Doc = @import("document.zig");
const Allocator = std.mem.Allocator;
const Catalog = @This();
pub const Symbol = struct {
    name: []const u8,
    row: usize,
    kind: syntax.SymbolKind,
};
pub const Preview = struct {
    pub const Span = struct { left: u8 = 0, width: u8 = 0, kind: Scheme.Role = .normal };
    pub const Row = struct { used: usize = 0, spans: [10]Span = @splat(.{}) };
    rows: [14]Row = @splat(.{}),
    lines: usize = 0,
    pub fn collect(doc: *const Doc) Preview {
        var self: Preview = .{ .lines = doc.lineCount() };
        const lang = syntax.Language.detect(doc.path);
        var state: syntax.Lexer.State = .normal;
        for (0..@min(self.rows.len, doc.lineCount())) |row| {
            const line = doc.line(row);
            const out = &self.rows[row];
            var lexer = syntax.Lexer.forLine(lang, doc, row, state);
            while (lexer.next()) |t| {
                if (t.start > 61 or out.used == out.spans.len) continue;
                out.spans[out.used] = .{ .left = @intCast(t.start), .width = @intCast(@min(62, t.end) - t.start), .kind = Scheme.classify(lang, line, t) };
                out.used += 1;
            }
            state = lexer.state;
        }
        return self;
    }
};

arena: std.heap.ArenaAllocator.State = .{},
symbols: []const Symbol = &.{},
preview: ?*const Preview = null,
pub fn deinit(self: *Catalog, a: Allocator) void {
    self.arena.promote(a).deinit();
    self.* = .{};
}
pub fn load(self: *Catalog, a: Allocator, io: std.Io, path: []const u8) !void {
    const scratch = @import("zide_ui").Memory.select(a, .scratch);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, scratch, .limited(512 * 1024));
    defer scratch.free(raw);
    var doc = try Doc.init(scratch, path, raw);
    defer doc.deinit();
    try self.index(a, &doc);
}
pub fn index(self: *Catalog, a: Allocator, doc: *Doc) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const cache = arena.allocator();
    const preview = try cache.create(Preview);
    preview.* = Preview.collect(doc);
    var outlines: syntax.Index = .{ .allocator = @import("zide_ui").Memory.select(a, .scratch) };
    defer outlines.deinit();
    if (doc.text().len <= 512 * 1024 and syntax.Language.detect(doc.path) != .plain) try outlines.outline(doc);
    const items = outlines.symbols.items[0..@min(1024, outlines.symbols.items.len)];
    const entries = try cache.alloc(Symbol, items.len);
    for (items, entries) |symbol, *e| e.* = .{ .name = try cache.dupe(u8, symbol.name(doc)), .row = symbol.row, .kind = symbol.kind };
    self.deinit(a);
    self.* = .{ .arena = arena.state, .symbols = entries, .preview = preview };
}
test "project symbols and thumbnails survive closing the source buffer" {
    const a = std.testing.allocator;
    var c: Catalog = .{};
    defer c.deinit(a);
    {
        var d = try Doc.init(a, "sample.zig", "pub fn render() void {}\nconst Value = u32;\n");
        defer d.deinit();
        try c.index(a, &d);
    }
    try std.testing.expectEqualStrings("render", c.symbols[0].name);
    try std.testing.expectEqual(2, c.symbols.len);
    try std.testing.expect(c.preview.?.rows[0].used > 2);
}
