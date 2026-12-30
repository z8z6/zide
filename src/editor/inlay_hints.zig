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
    zig_note: bool = false,
    label: [Inlay.max_label]u8 = @splat(0),

    pub fn text(self: *const Item) []const u8 {
        return self.label[0..self.len];
    }

    pub fn width(self: *const Item, wrap: usize) usize {
        if (wrap == 0) return self.cells;
        if (self.zig_note and wrap >= 9) return @min(self.cells, wrap / 3);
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

/// Half-open replacement in source bytes relative to the respective lines.
/// The unchanged suffix starts at (old_row, old_end) before the edit, and
/// at (new_row, new_end) afterwards.
pub const Edit = struct {
    row: usize,
    start: usize,
    removed: []const u8,
    old_row: usize,
    old_end: usize,
    new_row: usize,
    new_end: usize,

    // Renaming or backspacing part of a word need not remove its label.
    // Don't transfer labels across a removed separator or a deleted word.
    fn wordAnchor(self: Edit, item: *const Item, bytes: []const u8) ?usize {
        if (self.row != self.old_row or self.row != self.new_row) return null;
        const at = switch (item.kind) {
            .type_hint => if (item.byte == self.old_end and self.new_end > 0 and
                identifierByte(bytes[self.new_end - 1])) self.new_end else return null,
            .parameter => if (item.byte == self.start and self.start < bytes.len and
                identifierByte(bytes[self.start])) self.start else return null,
        };
        for (self.removed) |ch| if (!identifierByte(ch)) return null;
        for (bytes[self.start..self.new_end]) |ch| if (!identifierByte(ch)) return null;
        return at;
    }
};

fn identifierByte(ch: u8) bool {
    return ch >= 0x80 or std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$';
}

/// Carry display positions forward without treating the old server reply
/// as fresh coverage. Ordinary typing visits only hints on the edited line.
pub fn edited(self: *Hints, doc: *const Doc, previous: u64, e: Edit) void {
    if (self.revision == null) return;
    if (self.revision != previous) return self.clear();
    self.revision = doc.revision;
    self.invalidate();
    const first = lowerBound(self.items.items, e.row);
    if (first == self.items.items.len) return;
    const end = lowerBound(self.items.items, e.old_row + 1);
    var kept = first;
    var changed = false;
    var byte: usize = 0;
    var column: usize = 0;
    for (self.items.items[first..end], first..) |*item, i| {
        const left = item.row == e.row and item.beforeBreak(e.start);
        const right = item.row == e.old_row and !item.beforeBreak(e.old_end);
        const row = if (left) e.row else e.new_row;
        const bytes = doc.line(row);
        var at = if (left)
            item.byte
        else if (right)
            e.new_end + (item.byte - e.old_end)
        else
            e.wordAnchor(item, bytes) orelse continue;
        if (left and at == e.start) {
            // A typed suffix extends the identifier to the left of a type.
            const limit = if (e.row == e.new_row) e.new_end else bytes.len;
            while (at < limit and identifierByte(bytes[at])) at += 1;
        } else if (right and e.old_row == e.row and e.start == e.old_end and
            e.new_row == e.row and item.byte == e.start and at < bytes.len and
            identifierByte(bytes[at]) and at > e.start and identifierByte(bytes[at - 1]))
        {
            // Extending the front of an argument keeps its label before it.
            while (at > e.start and identifierByte(bytes[at - 1])) at -= 1;
        }
        if (item.kind == .type_hint and item.text().len != 0 and item.text()[0] == ':') {
            const suffix = std.mem.trimStart(u8, bytes[at..], " \t");
            if (suffix.len != 0 and suffix[0] == ':' and !std.mem.startsWith(u8, suffix, ":=")) continue;
        }
        if (item.kind == .parameter and (at >= bytes.len or std.ascii.isWhitespace(bytes[at]))) continue;
        if (kept > first and self.items.items[kept - 1].row == row and self.items.items[kept - 1].byte >= at) continue;
        if (row != item.row or at != item.byte or !left) {
            // Tab stops depend on the new prefix. Measure each byte of the
            // suffix line at most once, even on calls with many arguments.
            const old_column = item.column;
            if (row != e.new_row) {
                item.column = doc.tabs.width(bytes[0..at], 0);
            } else {
                column += doc.tabs.width(bytes[byte..at], column);
                byte = at;
                item.column = column;
            }
            if (row != item.row or at != item.byte or item.column != old_column) changed = true;
            item.row = row;
            item.byte = at;
        }
        if (kept != i) self.items.items[kept] = item.*;
        kept += 1;
    }
    if (kept != end) {
        self.items.replaceRangeAssumeCapacity(kept, end - kept, &.{});
        changed = true;
    }
    if (e.new_row != e.old_row) {
        for (self.items.items[kept..]) |*item| item.row = item.row - e.old_row + e.new_row;
        self.repage(doc.index.lang == .python, e.new_row);
        changed = true;
    }
    if (changed) self.generation +%= 1;
}

/// A newline can split a cached page. Keep the shifted labels evictable
/// while the viewport schedules new requests for their current source rows.
fn repage(self: *Hints, python: bool, focus: usize) void {
    self.pages.clearRetainingCapacity();
    var first: usize = 0;
    var next: usize = 0;
    while (next < self.items.items.len) {
        const page = Inlay.Page.at(self.items.items[next].row, python);
        if (self.pages.items.len == page_limit) {
            // A split at the bottom of a full cache must not evict the
            // variable being edited. Discard the more distant end instead.
            if (page.first -| focus > focus -| self.pages.items[0].page.end) break;
            first += self.pages.orderedRemove(0).count;
        }
        const end = lowerBound(self.items.items, page.end);
        self.pages.appendAssumeCapacity(.{ .page = page, .count = end - next, .used = null });
        next = end;
    }
    self.items.shrinkRetainingCapacity(next);
    if (first != 0) self.items.replaceRangeAssumeCapacity(0, first, &.{});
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

pub fn pageItems(self: *const Hints, revision: u64, page: Inlay.Page) []const Item {
    const all = self.active(revision);
    return all[lowerBound(all, page.first)..lowerBound(all, page.end)];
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
    const old_len = self.pageItems(revision, page).len;
    const count = current.len - old_len + labels.len;
    // Allocate before changing the old snapshot. A failed update leaves
    // both the display and its coverage intact.
    // A line insertion must be able to split pages without allocating in
    // the middle of an already committed document edit.
    try self.pages.ensureTotalCapacity(a, page_limit);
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

test "editing invalidates page coverage without losing cached labels on other lines" {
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
    try t.expectEqual(2, cache.active(doc.revision).len);
    for ([_]Inlay.Page{ first, second, last }) |page| try t.expect(cache.visit(doc.revision, page) == null);
    try t.expect(!try cache.apply(&doc, rev, second, &annotations));
    try t.expect(try cache.apply(&doc, doc.revision, second, &annotations));
    try t.expectEqual(4, cache.active(doc.revision).len);
    try t.expectEqual(3, cache.pages.items.len);

    // The line at the page boundary must switch pages in both directions.
    doc.move(doc.startOf(127), false);
    try doc.insert("\n");
    try t.expectEqual(0, cache.line(doc.revision, 127).len);
    try t.expectEqualStrings(": u32", cache.line(doc.revision, 128)[0].text());
    try t.expectEqual(2, cache.line(doc.revision, 129).len);
    try t.expectEqualStrings(": T", cache.line(doc.revision, 261)[0].text());
    try t.expect(!try cache.apply(&doc, doc.revision, first, &.{}));
    try doc.undo(false);
    try t.expectEqualStrings(": u32", cache.line(doc.revision, 127)[0].text());
    try t.expectEqual(2, cache.line(doc.revision, 128).len);
    try t.expectEqualStrings(": T", cache.line(doc.revision, 260)[0].text());
    try doc.replace(.{ .start = doc.startOf(127), .end = doc.startOf(129) }, "", null);
    try t.expectEqual(1, cache.active(doc.revision).len);
    try t.expectEqualStrings(": T", cache.line(doc.revision, 258)[0].text());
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

test "splitting a full cache keeps the type next to the edit at the end of a long file" {
    const t = std.testing;
    const source: [page_limit * 128][4]u8 = @splat("x=1\n".*);
    var doc = try Doc.init(t.allocator, "large.zig", std.mem.asBytes(&source));
    defer doc.deinit();
    const cache = &doc.inlay_hints;
    for (0..page_limit) |i| {
        const page = Inlay.Page.at(i * 128, false);
        _ = try cache.apply(&doc, doc.revision, page, &.{
            .{ .kind = .type_hint, .name = ": u32", .position = .{ .line = page.first, .character = 1 } },
            .{ .kind = .type_hint, .name = ": i32", .position = .{ .line = page.end - 1, .character = 1 } },
        });
    }
    doc.move(doc.startOf(source.len - 1), false);
    try doc.insert("\n");
    try t.expectEqual(page_limit, cache.pages.items.len);
    try t.expectEqual(0, cache.line(doc.revision, 0).len);
    try t.expectEqualStrings(": i32", cache.line(doc.revision, source.len)[0].text());
    try t.expect(!try cache.apply(&doc, doc.revision, .at(source.len, false), &.{
        .{ .kind = .type_hint, .name = ": i32", .position = .{ .line = source.len, .character = 1 } },
    }));
    try doc.undo(false);
    try t.expectEqualStrings(": i32", cache.line(doc.revision, source.len - 1)[0].text());
}

test "a split line and its undo preserve UTF-8 anchors and tab stop widths" {
    const t = std.testing;
    const src = "const value = mix(12,\t34);";
    var doc = try Doc.init(t.allocator, "demo.zig", src);
    defer doc.deinit();
    const cache = &doc.inlay_hints;
    const split = std.mem.find(u8, src, "12").?;
    const hints = [_]Inlay.Hint{
        .{ .kind = .type_hint, .name = ": f32", .position = try wire.position(src, "const value".len) },
        .{ .name = "first", .position = try wire.position(src, split) },
        .{ .name = "second", .position = try wire.position(src, std.mem.find(u8, src, "34").?) },
    };
    try t.expect(try cache.apply(&doc, doc.revision, .at(0, false), &hints));
    doc.move(split, false);
    try doc.insert("\n\t/* 中文 */ ");
    try t.expectEqual(1, cache.line(doc.revision, 0).len);
    try t.expectEqual(2, cache.line(doc.revision, 1).len);
    for (cache.line(doc.revision, 1), [_][]const u8{ "12", "34" }) |*item, token| {
        const bytes = doc.line(1);
        try t.expectEqual(std.mem.find(u8, bytes, token).?, item.byte);
        try t.expectEqual(doc.tabs.width(bytes[0..item.byte], 0), item.column);
    }
    try doc.undo(false);
    try t.expect(!try cache.apply(&doc, doc.revision, .at(0, false), &hints));
    for (cache.line(doc.revision, 0)) |*item| try t.expectEqual(doc.tabs.width(src[0..item.byte], 0), item.column);
    try doc.replace(.{ .start = 0, .end = doc.text().len }, "fn f() void {}", null);
    try t.expectEqual(0, cache.active(doc.revision).len);
}

test "parameter labels use UTF-16 positions and follow arguments through edits" {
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
    const shifted = d.inlay_hints.line(d.revision, 0);
    try t.expectEqual(2, shifted.len);
    try t.expectEqual(twelve, shifted[0].byte);
    try t.expectEqual(std.mem.find(u8, src, "0.5").? + 1, shifted[1].byte);
    try t.expect(!try d.inlay_hints.apply(&d, rev, .at(0, false), &params));
    try d.undo(false);
    try t.expectEqualStrings(src, d.text());
    try t.expectEqual(2, d.inlay_hints.line(d.revision, 0).len);
    try t.expect(!try d.inlay_hints.apply(&d, d.revision, .at(0, false), &params));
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
    try t.expectEqual(2, d.inlay_hints.active(d.revision).len);
    try t.expectEqual(name_end + "数".len, d.inlay_hints.line(d.revision, 0)[0].byte);
    try t.expect(!try d.inlay_hints.apply(&d, revision, .at(0, false), &hints));
    try d.undo(false);
    try t.expectEqual(name_end, d.inlay_hints.line(d.revision, 0)[0].byte);
    try d.insert(": u32");
    try t.expectEqual(0, d.inlay_hints.line(d.revision, 0).len);
    try t.expectEqual(1, d.inlay_hints.line(d.revision, 1).len);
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
