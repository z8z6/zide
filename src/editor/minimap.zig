//! One retained set of syntax rectangles per wrapping layout. No text,
//! font, theme, window position, pointer state or GPU resources are retained.
const std = @import("std");
const UI = @import("zide_ui");
const Doc = @import("document.zig");
const Runs = @import("syntax_runs.zig");
const Edit = @import("edit.zig");
const Item = UI.Draw.RectBatch.Item;
const f = UI.controls.f;
const columns = 83;
const Minimap = @This();

items: std.ArrayList(Item) = .empty,
width: f32 = 0,
height: f32 = 0,
epoch: u64 = 0,
dirty: ?struct { first: usize, end: usize } = null,

pub fn deinit(self: *Minimap, a: std.mem.Allocator) void {
    self.items.deinit(a);
}

pub fn invalidate(self: *Minimap) void {
    self.width = 0;
    self.dirty = null;
}

/// When row count, wrapping and projection stay aligned, a localized
/// lexical edit only changes samples inside this visual interval.
pub fn edited(self: *Minimap, doc: *const Doc, rows: Edit.Rows) void {
    if (self.width == 0) return;
    if (doc.index.revision != doc.revision or self.epoch +% 1 != doc.index.epoch)
        return self.invalidate();
    var first = rows.first;
    var end = @max(rows.newEnd(), first + doc.index.scanned_rows);
    if (doc.semantic.spans.len > 0) {
        if (doc.semantic.revision == doc.revision) return self.invalidate();
        first = @min(first, doc.rowAt(doc.semantic.prefix));
        end = @max(end, if (doc.semantic.suffix == 0) doc.lineCount() else doc.rowAt(doc.text().len -| doc.semantic.suffix));
    }
    self.dirty = .{
        .first = doc.wrapping.visual(doc, first, 0),
        .end = if (end >= doc.lineCount()) doc.visibleLines() else doc.wrapping.visual(doc, end, 0),
    };
}

fn lowerBound(items: []const Item, y: f32) usize {
    var lo: usize = 0;
    var hi = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].bounds.y < y) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// The caller has already brought the line index and soft wraps up to date.
/// Movement within the same view changes only the viewport and caret marks.
pub fn rectangles(self: *Minimap, doc: *const Doc, width: f32, height: f32) ![]const Item {
    if (width <= 14 or height <= 0) return &.{};
    const visible = doc.visibleLines();
    const reuse = width == self.width and height == self.height;
    if (reuse and self.dirty == null) return self.items.items;
    errdefer self.invalidate();
    if (!reuse) self.items.clearRetainingCapacity();
    const step = height / f(visible);
    const stride = if (height < 1) visible else @max(1, UI.controls.index(@ceil(1 / step)));
    const unit = (width - 14) / columns;
    var runs: Runs = .{};
    const old_len = self.items.items.len;
    const start = if (reuse) ((self.dirty.?.first + stride - 1) / stride) * stride else 0;
    const end = if (reuse) self.dirty.?.end else visible;
    var visual: usize = start;
    while (visual < end) : (visual += stride) {
        const part = doc.wrapping.line(doc, visual);
        if (doc.index.mini.items[part.row].width == 0) continue;
        const y = 9 + f(visual) * step;
        runs.begin(doc, part);
        while (runs.next()) |piece| {
            const col = part.screenColumn(piece.column);
            if (col >= columns) break;
            const size = @min(columns - col, piece.width);
            try self.items.append(doc.allocator, .{
                .bounds = UI.controls.rect(6 + f(col) * unit, y, @max(0.9, f(size) * unit - 0.4), 1.3),
                .color = @intCast(@backingInt(piece.role)),
            });
        }
    }
    if (reuse and start < end) {
        const old = self.items.items[0..old_len];
        const begin_item = lowerBound(old, 9 + f(start) * step);
        const end_item = if (visual >= visible) old_len else lowerBound(old, 9 + f(visual) * step);
        _ = Edit.replaceAppended(Item, &self.items, old_len, begin_item, end_item);
    }
    self.dirty = null;
    self.epoch = doc.index.epoch;
    self.width = width;
    self.height = height;
    return self.items.items;
}

test "scroll keeps the minimap, wrapping, folding, editing and undo invalidate it" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "sample.zig",
        \\fn draw() void {
        \\    const value = calculate(42);
        \\    render(value);
        \\}
    );
    defer doc.deinit();
    try doc.reflow(100);
    const cache = &doc.wrapping.minimap;
    const original = try t.allocator.dupe(Item, try cache.rectangles(&doc, 97, 100));
    defer t.allocator.free(original);
    try t.expect(original.len > 12);
    try t.expectEqual(@as(u8, @backingInt(@import("colors.zig").Role.keyword)), original[0].color);
    doc.scroll_y = 20;
    doc.move(doc.startOf(1), false);
    try doc.reflow(100);
    try t.expectEqual(97, cache.width);
    try t.expectEqualSlices(Item, original, try cache.rectangles(&doc, 97, 100));
    const wider = try cache.rectangles(&doc, 128, 100);
    try t.expect(wider[0].bounds.width > original[0].bounds.width);
    try t.expect((try cache.rectangles(&doc, 97, 1)).len < original.len);
    try t.expectEqual(0, (try cache.rectangles(&doc, 97, 0)).len);

    try doc.reflow(14);
    try t.expectEqual(0, cache.width);
    try t.expect(doc.visibleLines() > doc.lineCount());
    const wrapped = try cache.rectangles(&doc, 97, 100);
    try t.expect(wrapped[wrapped.len - 1].bounds.y > original[original.len - 1].bounds.y);
    try doc.fold(0, .collapse);
    try doc.reflow(100);
    try t.expect((try cache.rectangles(&doc, 97, 100)).len < original.len);
    try doc.fold(0, .expand);
    try doc.reflow(100);
    try t.expectEqualSlices(Item, original, try cache.rectangles(&doc, 97, 100));

    doc.move(0, false);
    try doc.insert("// ");
    try doc.reflow(100);
    const changed = try cache.rectangles(&doc, 97, 100);
    try t.expectEqual(@as(u8, @backingInt(@import("colors.zig").Role.comment)), changed[0].color);
    try doc.undo(false);
    try doc.reflow(100);
    try t.expectEqualSlices(Item, original, try cache.rectangles(&doc, 97, 100));
}

test "minimap columns follow indentation and inlays without a document edit" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "sample.zig", "\trender(42);");
    defer doc.deinit();
    try doc.reflow(100);
    const cache = &doc.wrapping.minimap;
    const x = (try cache.rectangles(&doc, 97, 30))[0].bounds.x;
    doc.setIndent(4, false);
    try doc.reflow(100);
    const plain = try cache.rectangles(&doc, 97, 30);
    try t.expectEqual(x + 2, plain[0].bounds.x);
    const number = plain[2].bounds.x;
    try t.expect(try doc.inlay_hints.apply(&doc, doc.revision, .at(0, false), &.{.{
        .name = "size",
        .position = .{ .line = 0, .character = 8 },
    }}));
    try doc.reflow(100);
    try t.expect((try cache.rectangles(&doc, 97, 30))[2].bounds.x > number);
    doc.inlay_hints.clear();
    try doc.reflow(100);
    try t.expectEqual(number, (try cache.rectangles(&doc, 97, 30))[2].bounds.x);
    try t.expect(!doc.dirty());
}

test "partial minimap updates match a fresh scan with sparse and dense samples" {
    const t = std.testing;
    for ([_]f32{ 2.5, 20, 31.75 }) |height| {
        var doc = try Doc.init(t.allocator, "sample.cpp",
            \\int first = 1;
            \\int second = 2;
            \\int third = 3;
            \\int fourth = 4; */
            \\int last = 5;
            \\
        );
        defer doc.deinit();
        try doc.reflow(80);
        const map = &doc.wrapping.minimap;
        _ = try map.rectangles(&doc, 110, height);
        for ([_]usize{ 1, 1, 4, 0, 2, 3, 4, 5 }, [_][]const u8{ "/*", "*/", "int a; ", "//", "{}", "/*", "", "const auto k = 1;" }) |row, bytes| {
            const pos = doc.startOf(row);
            try doc.replace(.{ .start = pos, .end = if (bytes.len == 0) doc.endOf(row) else pos }, bytes, null);
            try doc.reflow(80);
            try t.expect(map.dirty != null);
            var fresh: Minimap = .{};
            defer fresh.deinit(t.allocator);
            const expected = try fresh.rectangles(&doc, 110, height);
            try t.expectEqualDeep(expected, try map.rectangles(&doc, 110, height));
            try t.expect(map.dirty == null);
        }
        try doc.undo(false);
        try doc.reflow(80);
        try doc.undo(false);
        try doc.reflow(80);
        var fresh: Minimap = .{};
        defer fresh.deinit(t.allocator);
        try t.expectEqualDeep(try fresh.rectangles(&doc, 110, height), try map.rectangles(&doc, 110, height));
    }
}
