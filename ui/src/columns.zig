const std = @import("std");

// Byte offsets are used for editing. The layout and hit testing share this
// cell metric, including tabs and East Asian full-width characters.
pub const tab_size = 4;

pub fn cellWidth(size: f32) f32 {
    return size * 0.59;
}

pub fn advance(cp: u21, column: usize) usize {
    return (Tabs{}).advance(cp, column);
}
pub fn width(bytes: []const u8, start: usize) usize {
    return (Tabs{}).width(bytes, start);
}
pub fn offsetAt(bytes: []const u8, column: usize) usize {
    return (Tabs{}).offsetAt(bytes, column);
}
pub fn offsetAtFrom(bytes: []const u8, start_column: usize, column: usize) usize {
    return (Tabs{}).offsetAtFrom(bytes, start_column, column);
}

/// Document-specific tab stops. Other controls retain their own metrics.
pub const Tabs = struct {
    size: u8 = tab_size,

    pub fn advance(self: Tabs, cp: u21, column: usize) usize {
        const step = @max(self.size, 1);
        return switch (cp) {
            '\t' => step - column % step,
            0x300...0x36f, 0x200b...0x200f, 0xfe00...0xfe0f => 0,
            0x1100...0x115f, 0x2329...0x232a, 0x2e80...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe10...0xfe19, 0xfe30...0xfe6f, 0xff01...0xff60, 0xffe0...0xffe6, 0x1f300...0x1faff, 0x20000...0x3fffd => 2,
            else => 1,
        };
    }

    pub fn width(self: Tabs, bytes: []const u8, start: usize) usize {
        var col = start;
        var it = std.unicode.Utf8View.initUnchecked(bytes).iterator();
        while (it.nextCodepoint()) |cp| col += self.advance(cp, col);
        return col - start;
    }

    pub fn offsetAt(self: Tabs, bytes: []const u8, column: usize) usize {
        return self.offsetAtFrom(bytes, 0, column);
    }

    /// Both columns are relative to the original line. A visual continuation
    /// must preserve its tab stops even when it starts between two of them.
    pub fn offsetAtFrom(self: Tabs, bytes: []const u8, start_column: usize, column: usize) usize {
        var col = start_column;
        var it = std.unicode.Utf8View.initUnchecked(bytes).iterator();
        while (it.i < bytes.len) {
            const start = it.i;
            const n = self.advance(it.nextCodepoint().?, col);
            if (column < col + (n + 1) / 2) return start;
            col += n;
        }
        return bytes.len;
    }
};

pub fn prev(bytes: []const u8, pos: usize) usize {
    var i = pos -| 1;
    while (i > 0 and (bytes[i] & 0xc0) == 0x80) i -= 1;
    return i;
}

pub fn next(bytes: []const u8, pos: usize) usize {
    var i = @min(pos + 1, bytes.len);
    while (i < bytes.len and (bytes[i] & 0xc0) == 0x80) i += 1;
    return i;
}

/// Shorten a path between its root and basename without splitting UTF-8.
pub fn elidePath(a: std.mem.Allocator, path: []const u8, cells: usize) ![]const u8 {
    const count = width(path, 0);
    if (count <= cells) return path;
    if (cells < 4) return "…";
    const prefix: usize = if (cells > 10 and path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '/' or path[2] == '\\')) 3 else if (path[0] == '/') 1 else 0;
    const skip = count - (cells - prefix - 2);
    var start = offsetAt(path, skip);
    const max_cut = @min(path.len, start + (cells - prefix) / 3);
    if (std.mem.findAny(u8, path[start..max_cut], "\\/")) |cut| start += cut;
    return std.mem.concat(a, u8, &.{ path[0..prefix], "…", path[start..] });
}

test "narrow path labels preserve UTF-8, drive and basename" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const full = "E:\\project\\长路径\\项目数据\\.zide";
    const short = try elidePath(arena.allocator(), full, 17);
    try t.expect(std.unicode.utf8ValidateSlice(short));
    try t.expect(width(short, 0) <= 17);
    try t.expect(std.mem.startsWith(u8, short, "E:\\"));
    try t.expect(std.mem.endsWith(u8, short, ".zide"));
    try t.expectEqualStrings(full, try elidePath(arena.allocator(), full, 100));
}

test "tabs and double width text have stable caret stops" {
    const s = "a\t汉字🦊";
    try std.testing.expectEqual(10, width(s, 0));
    try std.testing.expectEqual(5, offsetAt(s, 6));
    try std.testing.expectEqual(8, prev(s, s.len));
    try std.testing.expectEqual(5, next(s, 2));
}
