//! Request missing source pages, prioritizing visible rows over prefetch.
//! Scrolling back to a cached page never needs a round trip.
const std = @import("std");
const Doc = @import("../editor/document.zig");
const Hints = @import("../editor/inlay_hints.zig");
const Inlay = @import("inlay.zig");
const Window = @This();

revision: ?u64 = null,
folds: u64 = 0,
page: ?Inlay.Page = null,
due: ?u64 = null,
ticket: u64 = 0,
failures: u8 = 0,

fn nextPage(doc: *Doc, first: usize, last: usize) ?Inlay.Page {
    const folds = &doc.index.folds;
    const python = doc.index.lang == .python;
    const margin: usize = if (python) 8 else 24;
    // Visit the viewport first, then the neighboring pages. Count visible
    // rows for prefetch, so a closed function can't consume the margin.
    const spans = [_]Inlay.Page{
        .{ .first = first, .end = last + 1 },
        .{ .first = Inlay.Page.at(last, python).end, .end = @min(doc.lineCount(), folds.source(folds.visual(last) + margin) + 1) },
        .{ .first = folds.source(folds.visual(first) -| margin), .end = Inlay.Page.at(first, python).first },
    };
    // A screen of many collapsed functions can span thousands of physical
    // lines. Avoid cycling through more pages than the cache can retain.
    var pages: usize = 0;
    var items: usize = 0;
    for (spans) |span| {
        var row = span.first;
        while (row < span.end) {
            if (folds.hidden(row)) {
                row = folds.source(folds.visual(row) + 1);
                continue;
            }
            if (pages == Hints.page_limit or items + Inlay.limit > Hints.item_limit) return null;
            const page = Inlay.Page.at(row, python);
            items += doc.inlay_hints.visit(doc.revision, page) orelse return page;
            pages += 1;
            row = page.end;
        }
    }
    return null;
}

pub fn needsRequest(self: *Window, doc: *Doc, first: usize, last: usize, now: u64) bool {
    const folds = &doc.index.folds;
    const reset = self.revision != doc.revision or self.folds != folds.generation;
    if (reset) {
        self.* = .{ .revision = doc.revision, .folds = folds.generation };
        doc.inlay_hints.invalidate();
    }
    const wanted = nextPage(doc, first, last);
    if (!std.meta.eql(self.page, wanted)) {
        self.page = wanted;
        self.ticket = 0;
        self.failures = 0;
        self.due = if (wanted == null) null else now + @as(u64, if (reset) 80 else 24);
    }
    return if (self.due) |due| now >= due else false;
}

pub fn failed(self: *Window, now: u64) void {
    self.ticket = 0;
    self.failures +|= 1;
    self.due = if (self.failures <= 2) now + 250 * @as(u64, self.failures) else null;
}

/// Split across large closed ranges rather than asking the server for the
/// hidden parts of a file. Bounds are derived from physical source rows.
pub fn ranges(self: *const Window, doc: *const Doc, out: []Inlay.Range) []const Inlay.Range {
    const folds = &doc.index.folds;
    const page = self.page orelse return out[0..0];
    var row = page.first;
    const last = @min(page.end, doc.lineCount()) - 1;
    var n: usize = 0;
    while (row <= last and n < out.len) {
        if (folds.hidden(row)) {
            row = folds.source(folds.visual(row) + 1);
            continue;
        }
        const first = row;
        while (row < last) {
            if (folds.at(row)) |fold| {
                if (fold.closed and fold.last - row > 12) break;
            }
            row += 1;
        }
        out[n] = .{
            .start = .{ .line = first, .character = 0 },
            .end = .{ .line = row, .character = std.unicode.calcUtf16LeLen(doc.line(row)) catch 0 },
        };
        n += 1;
        row += 1;
    }
    return out[0..n];
}

test "scrolling in a page coalesces work, prefetch fills the next page and returning is a cache hit" {
    const t = std.testing;
    const source = comptime blk: {
        var text: []const u8 = "";
        for (0..180) |_| text = text ++ "line\n";
        break :blk text;
    };
    var doc = try Doc.init(t.allocator, "demo.c", source);
    defer doc.deinit();
    try doc.index.update(&doc);
    var window = Window{};
    try t.expect(!window.needsRequest(&doc, 20, 50, 100));
    try t.expect(!window.needsRequest(&doc, 24, 54, 170));
    try t.expect(window.needsRequest(&doc, 24, 54, 180));
    var buffer: [8]Inlay.Range = undefined;
    const slices = window.ranges(&doc, &buffer);
    try t.expectEqual(1, slices.len);
    try t.expectEqual(0, slices[0].start.line);
    try t.expectEqual(127, slices[0].end.line);
    _ = try doc.inlay_hints.apply(&doc, doc.revision, window.page.?, &.{});
    try t.expect(!window.needsRequest(&doc, 30, 60, 220));
    try t.expect(!window.needsRequest(&doc, 80, 110, 221));
    try t.expect(window.needsRequest(&doc, 80, 110, 245));
    const second = window.ranges(&doc, &buffer);
    try t.expectEqual(128, second[0].start.line);
    try t.expectEqual(180, second[0].end.line);
    _ = try doc.inlay_hints.apply(&doc, doc.revision, window.page.?, &.{});
    try t.expect(!window.needsRequest(&doc, 120, 150, 260));
    try t.expect(!window.needsRequest(&doc, 20, 50, 300));
    try t.expect(window.page == null);
    doc.revision += 1;
    try t.expect(!window.needsRequest(&doc, 40, 70, 302));
    try t.expect(window.needsRequest(&doc, 40, 70, 382));
}

test "folded pages are skipped, reopening a fold refreshes them and old tickets expire" {
    const t = std.testing;
    const source: [300]u8 = @splat('\n');
    var doc = try Doc.init(t.allocator, "fold.zig", &source ++ "中🙂");
    defer doc.deinit();
    try doc.index.update(&doc);
    try doc.index.folds.selection(t.allocator, 4, 265);
    var w = Window{};
    var ranges_buf: [8]Inlay.Range = undefined;
    try t.expect(!w.needsRequest(&doc, 0, 280, 0));
    const first = w.ranges(&doc, &ranges_buf);
    try t.expectEqual(1, first.len);
    try t.expectEqual(4, first[0].end.line);
    _ = try doc.inlay_hints.apply(&doc, doc.revision, w.page.?, &.{});
    try t.expect(!w.needsRequest(&doc, 0, 280, 100));
    const next = w.ranges(&doc, &ranges_buf);
    try t.expectEqual(1, next.len);
    try t.expectEqual(266, next[0].start.line);
    try t.expectEqual(300, next[0].end.line);
    try t.expectEqual(3, next[0].end.character);
    w.ticket = 7;
    doc.index.folds.apply(4, .expand);
    try t.expect(!w.needsRequest(&doc, 0, 35, 130));
    try t.expectEqual(0, w.ticket);
    try t.expectEqual(127, w.ranges(&doc, &ranges_buf)[0].end.line);
}

test "temporary failures back off and never mark a missing page as ready" {
    const t = std.testing;
    const source: [500]u8 = @splat('\n');
    var doc = try Doc.init(t.allocator, "slow.cpp", &source);
    defer doc.deinit();
    try doc.index.update(&doc);
    var w = Window{};
    try t.expect(!w.needsRequest(&doc, 0, 30, 0));
    w.failed(100);
    try t.expect(!w.needsRequest(&doc, 1, 31, 349));
    try t.expect(w.needsRequest(&doc, 1, 31, 350));
    w.failed(400);
    try t.expect(w.needsRequest(&doc, 0, 30, 900));
    w.failed(1000);
    try t.expect(!w.needsRequest(&doc, 0, 30, 4000));
    try t.expect(doc.inlay_hints.visit(doc.revision, .at(0, false)) == null);
    try t.expect(!w.needsRequest(&doc, 300, 330, 4010));
    try t.expect(w.needsRequest(&doc, 300, 330, 4040));
}
