//! Per-document scheduling on the UI thread. A full result stays valid across
//! scrolling, soft wraps, zoom and folding. Only range providers track rows.
const std = @import("std");
const Doc = @import("../editor/document.zig");
const Tokens = @import("semantic_tokens.zig");
const Range = @import("protocol.zig").Range;
const Window = @This();

revision: ?u64 = null,
first: usize = 0,
last: usize = 0,
partial: bool = false,
due: ?u64 = null,
ticket: u64 = 0,

const overscan = 64;

pub fn refresh(self: *Window, now: u64) void {
    self.ticket = 0;
    // Several refreshes can arrive together as the server finishes indexing.
    if (self.due == null) self.due = now + 90;
}

pub fn needsRequest(self: *Window, doc: *const Doc, modes: Tokens.Modes, first: usize, last: usize, now: u64) bool {
    if (!modes.enabled() or doc.text().len == 0) return false;
    // Prefer a reusable full/delta base. For very large files bound the JSON
    // payload when a server can compute a visible window instead.
    const partial = modes.range and (!modes.full or doc.text().len > (if (modes.delta) @as(usize, 512 * 1024) else 96 * 1024));
    const changed = self.revision != doc.revision;
    if (changed or self.partial != partial or (partial and (first < self.first or last > self.last))) {
        const delay: u64 = if (self.revision == null) 0 else if (changed) 100 else 65;
        self.* = .{
            .revision = doc.revision,
            .first = first -| overscan,
            .last = @min(doc.lineCount() - 1, last + overscan),
            .partial = partial,
            .due = now + delay,
        };
    }
    return if (self.due) |due| now >= due else false;
}

pub fn range(self: *const Window, doc: *const Doc) ?Range {
    if (!self.partial) return null;
    const end = @min(self.last + 1, doc.lineCount() - 1);
    return .{
        .start = .{ .line = self.first, .character = 0 },
        .end = .{ .line = end, .character = if (end == self.last) std.unicode.calcUtf16LeLen(doc.line(end)) catch 0 else 0 },
    };
}

pub fn submitted(self: *Window, ticket: u64) void {
    self.due = null;
    self.ticket = ticket;
}

const test_lines: [500]u8 = @splat('\n');

test "full tokens ignore scrolling, coalesce typing and invalidate a pending ticket on refresh" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "symbol.cpp", &test_lines);
    defer doc.deinit();
    const modes = Tokens.Modes{ .full = true, .range = true, .delta = true };
    var window = Window{};
    try t.expect(window.needsRequest(&doc, modes, 0, 47, 10));
    try t.expect(window.range(&doc) == null);
    window.submitted(1);
    try t.expect(!window.needsRequest(&doc, modes, 300, 331, 500));
    try doc.insert(" ");
    try t.expect(!window.needsRequest(&doc, modes, 0, 22, 501));
    try doc.insert(" ");
    try t.expect(!window.needsRequest(&doc, modes, 0, 22, 590));
    try t.expect(!window.needsRequest(&doc, modes, 0, 22, 688));
    try t.expect(window.needsRequest(&doc, modes, 0, 22, 690));
    window.submitted(2);
    window.refresh(720);
    window.refresh(740);
    try t.expectEqual(0, window.ticket);
    try t.expect(window.needsRequest(&doc, modes, 0, 22, 810));
}

test "range-only providers prefetch adjacent rows and use UTF-16 for a final line" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "symbol.cpp", &test_lines ++ "中🙂");
    defer doc.deinit();
    const modes = Tokens.Modes{ .range = true };
    var window = Window{};
    try t.expect(!window.needsRequest(&doc, .{}, 0, 22, 10));
    try t.expect(window.needsRequest(&doc, modes, 100, 132, 10));
    try t.expectEqual(36, window.range(&doc).?.start.line);
    try t.expectEqual(197, window.range(&doc).?.end.line);
    window.submitted(3);
    try t.expect(!window.needsRequest(&doc, modes, 110, 160, 100));
    try t.expect(!window.needsRequest(&doc, modes, 460, 500, 110));
    try t.expect(window.needsRequest(&doc, modes, 460, 500, 180));
    try t.expectEqual(3, window.range(&doc).?.end.character);
}
