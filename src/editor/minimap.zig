//! One retained set of syntax rectangles per wrapping layout. No text,
//! font, theme, window position, pointer state or GPU resources are retained.
const std = @import("std");
const UI = @import("zide_ui");
const Doc = @import("document.zig");
const Runs = @import("syntax_runs.zig");
const Item = UI.Draw.RectBatch.Item;
const f = UI.controls.f;
const columns = 83;
const Minimap = @This();

items: std.ArrayList(Item) = .empty,
width: f32 = 0,
height: f32 = 0,

pub fn deinit(self: *Minimap, a: std.mem.Allocator) void {
    self.items.deinit(a);
}

pub fn invalidate(self: *Minimap) void {
    self.width = 0;
}

/// The caller has already brought the line index and soft wraps up to date.
/// Movement within the same view changes only the viewport and caret marks.
pub fn rectangles(self: *Minimap, doc: *const Doc, width: f32, height: f32) ![]const Item {
    if (width <= 14 or height <= 0) return &.{};
    if (width == self.width and height == self.height) return self.items.items;
    self.invalidate();
    self.items.clearRetainingCapacity();
    const visible = doc.visibleLines();
    const step = height / f(visible);
    const stride = if (height < 1) visible else @max(1, UI.controls.index(@ceil(1 / step)));
    const unit = (width - 14) / columns;
    var runs: Runs = .{};
    var visual: usize = 0;
    while (visual < visible) : (visual += stride) {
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
    const edited = try cache.rectangles(&doc, 97, 100);
    try t.expectEqual(@as(u8, @backingInt(@import("colors.zig").Role.comment)), edited[0].color);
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
