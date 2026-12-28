//! Sparse document annotations. Positions are always relative to the source
//! line. Only the view projects them into additional on-screen cells.
const std = @import("std");
const columns = @import("zide_ui").columns;
const Doc = @import("document.zig");
const Inlay = @import("../lsp/inlay.zig");
const wire = @import("../lsp/protocol.zig");
const Hints = @This();

pub const Item = struct {
    row: usize,
    byte: usize,
    column: usize,
    cells: usize,
    len: u8,
    kind: Inlay.Kind = .parameter,
    label: [Inlay.max_label]u8 = @splat(0),

    pub fn text(self: *const Item) []const u8 {
        return self.label[0..self.len];
    }

    pub fn width(self: *const Item, wrap: usize) usize {
        if (wrap == 0) return self.cells;
        // Leave room for the source, continuation indentation and a fold badge.
        return if (self.cells <= wrap / 3) self.cells else 0;
    }

    /// Types stay with the preceding glyph, parameters with the next one.
    /// A soft break can occur at precisely the annotation's source offset.
    pub fn beforeBreak(self: *const Item, offset: usize) bool {
        return self.byte < offset or (self.byte == offset and self.kind == .type_hint);
    }

    fn less(_: void, l: Item, r: Item) bool {
        return l.row < r.row or (l.row == r.row and l.byte < r.byte);
    }
};

// Keep a single, sorted slice for wrapping, hit testing and drawing. Record
// empty replies too, so returning to unannotated code costs no server work.
pub const page_limit = 32;
pub const item_limit = 4 * Inlay.limit;
const Entry = struct {
    page: Inlay.Page,
    count: usize,
    used: ?u64,
};

items: std.ArrayList(Item) = .empty,
pages: std.ArrayList(Entry) = .empty,
clock: u64 = 0,
revision: ?u64 = null,
generation: u64 = 0,

pub fn deinit(self: *Hints, a: std.mem.Allocator) void {
    self.items.deinit(a);
    self.pages.deinit(a);
}

pub fn clear(self: *Hints) void {
    if (self.items.items.len > 0) self.generation +%= 1;
    self.items.clearRetainingCapacity();
    self.pages.clearRetainingCapacity();
    self.revision = null;
}

/// A server refresh or a fold change needs new coverage but shouldn't flash
/// the old labels off while a replacement is being computed.
pub fn invalidate(self: *Hints) void {
    for (self.pages.items) |*entry| entry.used = null;
}

fn touch(self: *Hints) u64 {
    self.clock +%= 1;
    return self.clock;
}

/// A hit with zero labels is different from a page we haven't queried.
pub fn visit(self: *Hints, revision: u64, page: Inlay.Page) ?usize {
    if (self.revision != revision) return null;
    for (self.pages.items) |*entry| {
        if (!std.meta.eql(entry.page, page)) continue;
        if (entry.used == null) return null;
        entry.used = self.touch();
        return entry.count;
    }
    return null;
}

/// Keep unaffected labels in place during a settings change while the
/// new language-server request is in flight.
pub fn retain(self: *Hints, features: Inlay.Features) void {
    if (!features.enabled()) return self.clear();
    self.invalidate();
    var kept: usize = 0;
    for (self.items.items, 0..) |*item, i| {
        if (!features.accepts(item.kind)) continue;
        if (kept != i) self.items.items[kept] = item.*;
        kept += 1;
    }
    if (kept != self.items.items.len) self.generation +%= 1;
    self.items.items.len = kept;
}

pub fn active(self: *const Hints, revision: u64) []const Item {
    return if (self.revision == revision) self.items.items else &.{};
}

fn lowerBound(all: []const Item, row: usize) usize {
    var lo: usize = 0;
    var hi = all.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (all[mid].row < row) lo = mid + 1 else hi = mid;
    }
    return lo;
}

pub fn line(self: *const Hints, revision: u64, row: usize) []const Item {
    const all = self.active(revision);
    const lo = lowerBound(all, row);
    var hi = lo;
    while (hi < all.len and all[hi].row == row) hi += 1;
    return all[lo..hi];
}

/// Sort and materialize a bounded server reply. An invalid UTF-16 position
/// (including one in the middle of a surrogate pair) is not a usable anchor.
pub fn apply(self: *Hints, doc: *const Doc, revision: u64, page: Inlay.Page, incoming: []const Inlay.Hint) !bool {
    if (revision != doc.revision) return false;
    var list: std.ArrayList(Item) = .empty;
    defer list.deinit(doc.allocator);
    try list.ensureTotalCapacity(doc.allocator, @min(Inlay.limit, incoming.len));
    for (incoming[0..@min(Inlay.limit, incoming.len)]) |hint| {
        const row = hint.position.line;
        if (row < page.first or row >= page.end) continue;
        if (row >= doc.lineCount() or hint.name.len == 0 or hint.name.len > Inlay.max_label) continue;
        const bytes = doc.line(row);
        const at = wire.byteOffset(bytes, .{ .line = 0, .character = hint.position.character }) catch continue;
        if (hint.kind == .parameter) {
            if (hint.name.len > Inlay.max_name or at >= bytes.len or std.ascii.isWhitespace(bytes[at])) continue;
            // Don't repeat 'width: width'. Preserve 'width: widthPx'.
            if (std.mem.startsWith(u8, bytes[at..], hint.name)) {
                const rest = std.mem.trimStart(u8, bytes[at + hint.name.len ..], " \t");
                if (rest.len == 0 or rest[0] == ',' or rest[0] == ')') continue;
            }
        } else {
            if (at == 0 or at > bytes.len) continue;
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, bytes[at..], " \t"), hint.name)) continue;
        }
        var item = Item{
            .row = row,
            .byte = at,
            .kind = hint.kind,
            .column = doc.tabs.width(bytes[0..at], 0),
            .cells = 0,
            .len = @intCast(hint.name.len),
        };
        @memcpy(item.label[0..hint.name.len], hint.name);
        if (hint.kind == .parameter) {
            item.label[item.len] = ':';
            item.len += 1;
        }
        item.cells = (columns.width(item.text(), 0) * 4 + 4) / 5 + 1;
        list.appendAssumeCapacity(item);
    }
    std.mem.sort(Item, list.items, {}, Item.less);
    var n: usize = 0;
    for (list.items) |h| {
        if (n > 0 and h.row == list.items[n - 1].row and h.byte == list.items[n - 1].byte) continue;
        list.items[n] = h;
        n += 1;
    }
    list.items.len = n;
    return self.replace(doc.allocator, revision, page, list.items);
}

fn same(a: []const Item, b: []const Item) bool {
    if (a.len != b.len) return false;
    for (a, b) |*old, *new| {
        if (old.row != new.row or old.byte != new.byte or old.kind != new.kind or !std.mem.eql(u8, old.text(), new.text())) return false;
    }
    return true;
}

fn replace(self: *Hints, a: std.mem.Allocator, revision: u64, page: Inlay.Page, labels: []const Item) !bool {
    const current = self.active(revision);
    const old_len = lowerBound(current, page.end) - lowerBound(current, page.first);
    const count = current.len - old_len + labels.len;
    // Allocate before changing the old snapshot. A failed update leaves
    // both the display and its coverage intact.
    try self.pages.ensureTotalCapacity(a, @min(page_limit, self.pages.items.len + 1));
    try self.items.ensureTotalCapacity(a, @min(item_limit, count));
    if (self.revision != revision) {
        self.items.clearRetainingCapacity();
        self.pages.clearRetainingCapacity();
    }
    self.revision = revision;
    for (self.pages.items, 0..) |entry, i| {
        if (std.meta.eql(entry.page, page)) {
            _ = self.pages.swapRemove(i);
            break;
        }
    }
    var changed = false;
    while (self.pages.items.len >= page_limit or self.items.items.len - old_len + labels.len > item_limit) {
        var oldest: usize = 0;
        for (self.pages.items, 0..) |entry, i| {
            if ((entry.used orelse 0) < (self.pages.items[oldest].used orelse 0)) oldest = i;
        }
        const evicted = self.pages.swapRemove(oldest).page;
        const start = lowerBound(self.items.items, evicted.first);
        const end = lowerBound(self.items.items, evicted.end);
        self.items.replaceRangeAssumeCapacity(start, end - start, &.{});
        changed = changed or start != end;
    }
    self.pages.appendAssumeCapacity(.{ .page = page, .count = labels.len, .used = self.touch() });
    const start = lowerBound(self.items.items, page.first);
    if (!same(self.items.items[start..][0..old_len], labels)) {
        self.items.replaceRangeAssumeCapacity(start, old_len, labels);
        changed = true;
    }
    if (!changed) return false;
    self.generation +%= 1;
    return true;
}

test "out-of-order pages merge, empty replies replace only their rows and edits invalidate all pages" {
    const t = std.testing;
    const source: [384][4]u8 = @splat("x=1\n".*);
    var doc = try Doc.init(t.allocator, "page.zig", std.mem.asBytes(&source));
    defer doc.deinit();
    const cache = &doc.inlay_hints;
    const rev = doc.revision;
    const first = Inlay.Page.at(0, false);
    const second = Inlay.Page.at(128, false);
    const last = Inlay.Page.at(256, false);
    const annotations = [_]Inlay.Hint{
        .{ .kind = .type_hint, .name = ": u32", .position = .{ .line = 127, .character = 1 } },
        .{ .kind = .type_hint, .name = ": i32", .position = .{ .line = 128, .character = 1 } },
        .{ .name = "n", .position = .{ .line = 128, .character = 2 } },
        .{ .kind = .type_hint, .name = ": T", .position = .{ .line = 260, .character = 1 } },
    };
    try t.expect(try cache.apply(&doc, rev, last, &annotations));
    try t.expectEqual(1, cache.active(rev).len);
    try t.expect(try cache.apply(&doc, rev, first, &annotations));
    try t.expect(try cache.apply(&doc, rev, second, &annotations));
    try t.expectEqual(4, cache.active(rev).len);
    try t.expectEqualStrings(": u32", cache.line(rev, 127)[0].text());
    try t.expectEqualStrings("n:", cache.line(rev, 128)[1].text());
    const generation = cache.generation;
    cache.invalidate();
    try t.expect(cache.visit(rev, second) == null);
    try t.expectEqual(2, cache.line(rev, 128).len);
    try t.expect(!try cache.apply(&doc, rev, second, &annotations));
    try t.expectEqual(generation, cache.generation);
    try t.expectEqual(2, cache.visit(rev, second).?);
    try t.expect(try cache.apply(&doc, rev, second, &.{}));
    try t.expectEqual(0, cache.visit(rev, second).?);
    try t.expectEqual(0, cache.line(rev, 128).len);
    try t.expectEqualStrings(": u32", cache.line(rev, 127)[0].text());
    try t.expectEqualStrings(": T", cache.line(rev, 260)[0].text());
    try doc.insert(" ");
    try t.expectEqual(0, cache.active(doc.revision).len);
    try t.expect(!try cache.apply(&doc, rev, second, &annotations));
    try t.expect(try cache.apply(&doc, doc.revision, second, &annotations));
    try t.expectEqual(2, cache.active(doc.revision).len);
    try t.expectEqual(1, cache.pages.items.len);
}

test "bounded page cache evicts least recently used labels and empty coverage together" {
    const t = std.testing;
    var cache = Hints{};
    defer cache.deinit(t.allocator);
    const labels = try t.allocator.alloc(Item, Inlay.limit);
    defer t.allocator.free(labels);
    for (0..item_limit / Inlay.limit) |i| {
        const page = Inlay.Page.at(i * 128, false);
        for (labels, 0..) |*item, byte| {
            item.* = .{ .row = page.first, .byte = byte, .column = byte, .cells = 2, .len = 0 };
        }
        try t.expect(try cache.replace(t.allocator, 1, page, labels));
    }
    try t.expectEqual(item_limit, cache.active(1).len);
    try t.expectEqual(Inlay.limit, cache.visit(1, .at(0, false)).?);
    labels[0].row = 1024;
    try t.expect(try cache.replace(t.allocator, 1, .at(1024, false), labels[0..1]));
    try t.expect(cache.visit(1, .at(128, false)) == null);
    try t.expectEqual(0, cache.line(1, 128).len);
    try t.expectEqual(Inlay.limit, cache.line(1, 0).len);
    try t.expectEqual(1, cache.line(1, 1024).len);

    cache.clear();
    for (0..page_limit) |i| try t.expect(!try cache.replace(t.allocator, 2, .at(i * 128, false), &.{}));
    try t.expectEqual(0, cache.visit(2, .at(0, false)).?);
    try t.expect(!try cache.replace(t.allocator, 2, .at(page_limit * 128, false), &.{}));
    try t.expectEqual(page_limit, cache.pages.items.len);
    try t.expect(cache.visit(2, .at(128, false)) == null);
    try t.expectEqual(0, cache.visit(2, .at(0, false)).?);
}

test "labels use UTF-16 positions, never modify source and disappear on edit" {
    const t = std.testing;
    const src = "mix(\"😀中\", 12, width, 0.5)";
    var d = try Doc.init(t.allocator, "sample.cpp", src);
    defer d.deinit();
    const twelve = std.mem.find(u8, src, "12").?;
    const params = [_]Inlay.Hint{
        .{ .name = "amount", .position = try wire.position(src, std.mem.find(u8, src, "0.5").?) },
        .{ .name = "width", .position = try wire.position(src, std.mem.find(u8, src, "width").?) },
        .{ .name = "height", .position = try wire.position(src, twelve) },
        .{ .name = "height", .position = try wire.position(src, twelve) },
        .{ .name = "invalid", .position = .{ .line = 0, .character = 6 } },
        .{ .name = "outside", .position = .{ .line = 1, .character = 3 } },
    };
    const rev = d.revision;
    try t.expect(try d.inlay_hints.apply(&d, rev, .at(0, false), &params));
    try t.expect(!try d.inlay_hints.apply(&d, rev, .at(0, false), &params));
    const applied = d.inlay_hints.line(rev, 0);
    try t.expectEqual(2, applied.len);
    try t.expectEqual(twelve, applied[0].byte);
    try t.expectEqualStrings("height:", applied[0].text());
    try d.reflow(0);
    d.move(twelve, false);
    try t.expectEqual(d.location().col + applied[0].cells, d.displayLocation().col);
    d.select(0, src.len);
    try t.expectEqualStrings(src, d.selection());
    try t.expect(!d.dirty());
    d.move(twelve, false);
    try d.insert("1");
    try t.expectEqual(0, d.inlay_hints.active(d.revision).len);
    try t.expect(!try d.inlay_hints.apply(&d, rev, .at(0, false), &params));
    try d.undo(false);
    try t.expectEqualStrings(src, d.text());
    d.inlay_hints.clear();
    try d.reflow(0);
    try t.expectEqual(d.location().col, d.displayLocation().col);
}

test "inferred types belong to the preceding identifier across wraps and end of line" {
    const t = std.testing;
    const source = "const 采样 = convert(12);\nvalue";
    var d = try Doc.init(t.allocator, "sample.zig", source);
    defer d.deinit();
    const name_end = "const 采样".len;
    const hints = [_]Inlay.Hint{
        .{ .kind = .type_hint, .name = ": u32", .position = try wire.position(source, name_end) },
        .{ .name = "n", .position = try wire.position(source, std.mem.find(u8, source, "12").?) },
        .{ .kind = .type_hint, .name = ": T", .position = try wire.position(source, source.len) },
    };
    try t.expect(try d.inlay_hints.apply(&d, d.revision, .at(0, false), &hints));
    for (5..56) |width| {
        try d.reflow(width);
        var count: usize = 0;
        for (0..d.visibleLines()) |visual| {
            const part = d.wrapping.line(&d, visual);
            try t.expect(part.screenColumn(part.right) <= width);
            for (part.hints) |*h| {
                count += 1;
                if (h.kind == .type_hint) try t.expect(h.byte > part.start and h.byte <= part.end);
                for (part.beforeColumn(h.column)..part.screenColumn(h.column)) |cell| {
                    try t.expectEqual(d.startOf(part.row) + h.byte, d.wrapping.hit(&d, visual, cell).pos);
                    try t.expect(part.byteAtCell(d.line(part.row), cell) == null);
                }
            }
        }
        try t.expectEqual(hints.len, count);
    }
    d.select(0, source.len);
    try t.expectEqualStrings(source, d.selection());
    d.inlay_hints.retain(.{ .parameters = false, .types = true });
    try t.expectEqual(2, d.inlay_hints.active(d.revision).len);
    try t.expectEqual(Inlay.Kind.type_hint, d.inlay_hints.active(d.revision)[0].kind);
    const revision = d.revision;
    d.move(name_end, false);
    try d.insert("数");
    try t.expectEqual(0, d.inlay_hints.active(d.revision).len);
    try t.expect(!try d.inlay_hints.apply(&d, revision, .at(0, false), &hints));
}

test "all soft wrap widths round trip clicks, labels, tabs and nested arguments" {
    const t = std.testing;
    const src = "\treturn draw(color(0.25, 0.5), \"窗户\", 128, 256, true);";
    var d = try Doc.init(t.allocator, "window.zig", src);
    defer d.deinit();
    const arguments = [_][]const u8{ "color", "0.25", "0.5", "\"窗户\"", "128", "256", "true" };
    const names = [_][]const u8{ "tint", "luma", "alpha", "title", "width", "height", "visible" };
    var labels: [arguments.len]Inlay.Hint = undefined;
    for (arguments, names, &labels) |token, name, *hint| {
        hint.* = .{ .name = name, .position = try wire.position(src, std.mem.find(u8, src, token).?) };
    }
    try t.expect(try d.inlay_hints.apply(&d, d.revision, .at(0, false), &labels));
    for (6..105) |width| {
        try d.reflow(width);
        var seen: usize = 0;
        for (0..d.visibleLines()) |visual| {
            const line_part = d.wrapping.line(&d, visual);
            try t.expect(line_part.screenColumn(line_part.right) <= width);
            for (line_part.hints) |*h| {
                seen += 1;
                const left = line_part.beforeColumn(h.column);
                const right = line_part.screenColumn(h.column);
                for (left..right + 1) |cell| try t.expectEqual(h.byte, d.wrapping.hit(&d, visual, cell).pos);
            }
            var i = line_part.start;
            while (i < line_part.end) : (i = columns.next(src, i)) {
                const col = line_part.screenColumn(line_part.columnAt(src, i));
                try t.expectEqual(i, d.wrapping.hit(&d, visual, col).pos);
                d.move(i, false);
                try t.expectEqual(visual, d.displayLocation().row);
                try t.expectEqual(col, d.displayLocation().col);
            }
        }
        try t.expectEqual(labels.len, seen);
    }
}
