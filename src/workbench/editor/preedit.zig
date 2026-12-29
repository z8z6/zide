//! Project uncommitted IME text onto the active visual line. The document,
//! its selection, undo log, and language-server revision stay unchanged.
const std = @import("std");
const Doc = @import("../../editor/document.zig");
const Preedit = @This();
pub const Input = @import("win").Window.Preedit;

visual: usize,
start: usize,
end: usize,
prefix_origin: f32,
suffix_origin: f32,
x: f32,
width: f32,
cursor_x: f32,
text: []const u8,

fn cells(n: usize, cell: f32) f32 {
    return @as(f32, @floatFromInt(n)) * cell;
}

pub fn init(doc: *const Doc, input: Input, origin: f32, cell: f32, left: f32, right: f32) Preedit {
    const visual = doc.wrapping.visualAt(doc, doc.caret.pos, doc.caret.trailing);
    const part = doc.wrapping.line(doc, visual);
    const base = doc.startOf(part.row);
    const bytes = doc.line(part.row);
    const range = doc.caret.range();
    const start = std.math.clamp(range.start -| base, part.start, part.end);
    const end = std.math.clamp(range.end -| base, part.start, part.end);
    const first_col = part.screenColumn(part.columnAt(bytes, start));
    const last_col = part.screenColumn(part.columnAt(bytes, end));
    const width = cells(doc.tabs.width(input.text, first_col), cell);
    const cursor = cells(doc.tabs.width(input.text[0..input.cursor], first_col), cell);
    const offset = cells(first_col, cell);
    // Pan only this temporary row when composing near the right edge.
    // A very long phrase follows its insertion point instead of clipping it.
    const limit = @max(left, right - 2);
    const x = std.math.clamp(@min(origin + offset, limit - width), left - cursor, limit - cursor);
    return .{
        .visual = visual,
        .start = start,
        .end = end,
        .prefix_origin = x - offset,
        .suffix_origin = x + width - cells(last_col, cell),
        .x = x,
        .width = width,
        .cursor_x = x + cursor,
        .text = input.text,
    };
}

test "preedit replaces only the visible selection and tracks a wide character without editing the document" {
    const t = std.testing;
    const source = "\t中value + x";
    var doc = try Doc.init(t.allocator, "ime.zig", source);
    defer doc.deinit();
    try doc.reflow(0);
    doc.select("\t中".len, "\t中value".len);
    const revision = doc.revision;
    const p = init(&doc, .{ .text = "汉zi", .cursor = "汉".len }, 10, 8, 10, 500);
    try t.expectEqualStrings("value", doc.line(0)[p.start..p.end]);
    try t.expectEqual(@as(f32, 32), p.width);
    try t.expectEqual(p.x + 16, p.cursor_x);
    try t.expectEqual(p.prefix_origin - 8, p.suffix_origin);
    const narrow = init(&doc, .{ .text = "zhongwen", .cursor = 8 }, 10, 8, 10, 60);
    try t.expect(narrow.cursor_x <= 58 and narrow.cursor_x >= 10);
    try t.expectEqual(revision, doc.revision);
    try t.expectEqualStrings(source, doc.text());
    try t.expectEqualStrings("value", doc.selection());
}
