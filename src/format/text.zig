//! All formatting providers share one validation, whitespace and undo path.
const std = @import("std");
const Doc = @import("../editor/document.zig");
const Settings = @import("settings.zig");
const Allocator = std.mem.Allocator;
const bom = "\xef\xbb\xbf";

pub fn normalize(a: Allocator, lang: Settings.Language, config: Settings.Config, raw: []const u8) ![]const u8 {
    if (raw.len > Doc.max_bytes or !std.unicode.utf8ValidateSlice(raw) or std.mem.findScalar(u8, raw, 0) != null) return error.InvalidFormatterOutput;
    const value = if (std.mem.startsWith(u8, raw, bom)) raw[bom.len..] else raw;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, value.len + 1);
    var lines = std.mem.splitScalar(u8, value, '\n');
    while (lines.next()) |line| {
        const more = lines.index != null;
        var bytes = if (more and std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
        if (config.trim_trailing and lang != .csv) {
            const trim = std.mem.trimEnd(u8, bytes, " \t");
            // Two trailing spaces are an explicit hard break in Markdown.
            if (lang == .markdown and trim.len != 0 and std.mem.endsWith(u8, bytes, "  ")) {
                out.appendSliceAssumeCapacity(trim);
                bytes = "  ";
            } else bytes = trim;
        }
        out.appendSliceAssumeCapacity(bytes);
        if (more) out.appendAssumeCapacity('\n');
    }
    if (config.final_newline and out.items.len > 0 and out.items[out.items.len - 1] != '\n') out.appendAssumeCapacity('\n');
    if (out.items.len > Doc.max_bytes) return error.FileTooLarge;
    return out.items;
}

fn nextNonSpace(text: []const u8, from: usize) usize {
    var i = from;
    while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
    return i;
}

fn remap(old: []const u8, new: []const u8, start: usize, suffix: usize, pos: usize) usize {
    if (pos < start) return pos;
    if (pos >= old.len - suffix) return new.len - (old.len - pos);
    // Keep the caret attached to its token when indentation or line breaks
    // change. If a formatter rewrote the token, fall back to a UTF-8 boundary.
    var i = start;
    var j = start;
    while (i <= pos and i < old.len and j < new.len) {
        const left = nextNonSpace(old, i);
        const right = nextNonSpace(new, j);
        if (pos <= left) return if (pos == left) right else j + @min(pos - i, right - j);
        if (left == old.len or right == new.len or old[left] != new[right]) break;
        i = left + 1;
        j = right + 1;
    }
    var p = @min(new.len - suffix, j + (pos -| i));
    while (p > 0 and p < new.len and new[p] & 0xc0 == 0x80) p -= 1;
    return p;
}

pub fn apply(doc: *Doc, data: []const u8) !bool {
    const before = doc.text();
    if (std.mem.trim(u8, data, " \t\r\n").len == 0 and std.mem.trim(u8, before, " \t\r\n").len != 0)
        return error.EmptyFormatterOutput;
    var start = std.mem.findDiff(u8, before, data) orelse return false;
    while (start > 0 and start < before.len and before[start] & 0xc0 == 0x80) start -= 1;
    var suffix: usize = 0;
    while (suffix < @min(before.len, data.len) - start and before[before.len - 1 - suffix] == data[data.len - 1 - suffix]) suffix += 1;
    while (suffix > 0 and before[before.len - suffix] & 0xc0 == 0x80) suffix -= 1;
    try doc.replace(.{ .start = start, .end = before.len - suffix }, data[start .. data.len - suffix], .{
        .anchor = remap(before, data, start, suffix, doc.caret.anchor),
        .pos = remap(before, data, start, suffix, doc.caret.pos),
    });
    doc.reveal = true;
    return true;
}

test "format is one undo step, preserving a Unicode selection and original CRLF and BOM" {
    const t = std.testing;
    const raw = bom ++ "f(甲,😀);  \r\n";
    var doc = try Doc.init(t.allocator, "t.cpp", raw);
    defer doc.deinit();
    const from = std.mem.find(u8, doc.text(), "😀").?;
    doc.select(from, from + "😀".len);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try normalize(a, .cpp, .{ .trim_trailing = true }, bom ++ "f(\r\n  甲,  😀);  ");
    try t.expect(try apply(&doc, data));
    try t.expect(!try apply(&doc, data));
    try t.expectEqualStrings("😀", doc.selection());
    try t.expectEqualStrings("f(\n  甲,  😀);\n", doc.text());
    try t.expect(doc.crlf and doc.has_bom and doc.dirty());
    try t.expectError(error.EmptyFormatterOutput, apply(&doc, "\n"));
    try t.expectError(error.InvalidFormatterOutput, normalize(a, .cpp, .{}, "\xff"));
    try doc.undo(false);
    try t.expectEqualStrings("😀", doc.selection());
    try t.expectEqualStrings("f(甲,😀);  \n", doc.text());
    try t.expect(!doc.dirty());
    try doc.undo(true);
    try t.expectEqualStrings(data, doc.text());
}

test "optional trimming preserves intentional Markdown breaks and CSV values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("a  \nb\n", try normalize(a, .markdown, .{ .trim_trailing = true }, "a   \nb "));
    try t.expectEqualStrings("a,b  \n", try normalize(a, .csv, .{ .trim_trailing = true }, "a,b  \n"));
}
