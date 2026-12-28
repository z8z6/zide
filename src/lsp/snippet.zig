//! Some web servers return snippets even to plaintext-only clients. Flatten
//! numeric tabstops to one editable field. Do not expand variables or commands.
const std = @import("std");

const Plain = struct {
    text: []const u8,
    start: ?usize = null,
    end: usize = 0,
};

pub fn plain(a: std.mem.Allocator, source: []const u8) !?Plain {
    if (source.len > 4096) return null;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(a);
    var first: ?usize = null;
    var last: usize = 0;
    var priority: ?u32 = null;
    var i: usize = 0;
    while (i < source.len) {
        const ch = source[i];
        i += 1;
        if (ch == '\\' and i < source.len and std.mem.findScalar(u8, "\\$}", source[i]) != null) {
            try buffer.append(a, source[i]);
            i += 1;
            continue;
        }
        if (ch != '$') {
            try buffer.append(a, ch);
            continue;
        }
        const brace = i < source.len and source[i] == '{';
        if (brace) i += 1;
        const begin = i;
        while (i < source.len and std.ascii.isDigit(source[i])) i += 1;
        if (i == begin) return null;
        const number = std.fmt.parseInt(u32, source[begin..i], 10) catch return null;
        const start = buffer.items.len;
        if (brace) {
            if (i >= source.len) return null;
            if (source[i] == ':') {
                i += 1;
                while (i < source.len and source[i] != '}') : (i += 1) {
                    if (source[i] == '$' or source[i] == '{') return null;
                    if (source[i] == '\\' and i + 1 < source.len and std.mem.findScalar(u8, "\\$}", source[i + 1]) != null) i += 1;
                    try buffer.append(a, source[i]);
                }
            }
            if (i >= source.len or source[i] != '}') return null;
            i += 1;
        }
        // $0 denotes the final position. Prefer the lowest positive index.
        if (priority == null or (number != 0 and (priority.? == 0 or number < priority.?))) {
            priority = number;
            first = start;
            last = buffer.items.len;
        }
    }
    return .{ .text = try buffer.toOwnedSlice(a), .start = first, .end = last };
}

test "plain completions retain the first editable value and never evaluate variables" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const css = (try plain(a, "border: ${1:1px} solid ${2:black};$0")).?;
    try t.expectEqualStrings("border: 1px solid black;", css.text);
    try t.expectEqualStrings("1px", css.text[css.start.?..css.end]);
    const tag = (try plain(a, "class=\"$1\"$0")).?;
    try t.expectEqualStrings("class=\"\"", tag.text);
    try t.expectEqual(7, tag.start.?);
    try t.expectEqual(tag.start.?, tag.end);
    const escaped = (try plain(a, "成本 \\$42$0")).?;
    try t.expectEqualStrings("成本 $42", escaped.text);
    try t.expectEqual(escaped.text.len, escaped.start.?);
    try t.expect(try plain(a, "${HOME}") == null);
    try t.expect(try plain(a, "${1:missing") == null);
}
