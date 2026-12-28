//! Proportional text layout in logical pixels. A headless canvas can fall
//! back to cell widths without linking the renderer or loading a font.
const std = @import("std");
const columns = @import("columns.zig");
const Face = @import("draw_list.zig").Face;
const Font = @This();

pub const Metrics = struct {
    context: *const anyopaque,
    advance: *const fn (*const anyopaque, Face, u21, f32) f32,
};

metrics: ?Metrics,
face: Face,
size: f32,
scale: f32,

fn advance(self: Font, cp: u21) f32 {
    if (self.metrics) |m| {
        if (!self.face.monospace() and cp != '\t') {
            return m.advance(m.context, self.face, cp, @min(256, @max(1, self.size * self.scale))) / self.scale;
        }
    }
    return columns.cellWidth(self.size) * @as(f32, @floatFromInt(columns.advance(cp, 0)));
}

test "a path keeps the whole basename if it fits and an oversized extension leaves a prefix" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const font = Font{ .metrics = null, .face = .ui, .size = 13.2, .scale = 1.5 };
    const basename = "资源清单-9.zig";
    const path = "client\\src\\文档\\" ++ basename;
    const room = font.width("…" ++ basename);
    try t.expectEqualStrings("…" ++ basename, try font.fit(a, path, room));
    try t.expectEqualStrings("…" ++ basename, try font.fit(a, "server/src/" ++ basename, room));
    const short = try font.fit(a, "project-3.zide-workspace", font.width("0123456789"));
    try t.expect(std.mem.startsWith(u8, short, "pro"));
    try t.expect(std.mem.endsWith(u8, short, "ace"));
}

pub fn width(self: Font, text: []const u8) f32 {
    const view = std.unicode.Utf8View.init(text) catch return 0;
    var it = view.iterator();
    var total: f32 = 0;
    while (it.nextCodepoint()) |cp| total += self.advance(cp);
    return total;
}

/// Split a path or label at a separator if possible. A single long path
/// component can wrap at any code point, keeping every byte in the tooltip.
pub fn lineEnd(self: Font, text: []const u8, room: f32) usize {
    var end: usize = 0;
    var split: usize = 0;
    var width_used: f32 = 0;
    while (end < text.len) {
        if (text[end] == '\n' or text[end] == '\r') break;
        const next = columns.next(text, end);
        const cp = std.unicode.utf8Decode(text[end..next]) catch return end;
        width_used += self.advance(cp);
        if (width_used > room) return if (split != 0) split else end;
        if ((cp == '/' or cp == '\\' or cp == ' ') and width_used >= room * 0.4) split = next;
        end = next;
    }
    return end;
}

/// Consume one visual line. Keep indentation and blank lines, treating CRLF
/// as one hard break. Make progress even when the first glyph is too wide.
pub fn takeLine(self: Font, remaining: *[]const u8, room: f32) []const u8 {
    const text = remaining.*;
    var end = self.lineEnd(text, room);
    if (end == 0 and text.len != 0 and text[0] != '\r' and text[0] != '\n') end = columns.next(text, 0);
    var next = end;
    if (next < text.len and text[next] == '\r') next += 1;
    if (next < text.len and text[next] == '\n') next += 1;
    remaining.* = text[next..];
    return text[0..end];
}

test "hard breaks, soft wrapping, indentation and very narrow UTF-8 lines" {
    const font = Font{ .metrics = null, .face = .code, .size = 12, .scale = 1 };
    var rest: []const u8 = "abcde\r\n\r\n  勘误\n😀\rX";
    for ([_][]const u8{ "abc", "de", "", "  勘误", "😀", "X" }, [_]f32{ 3, 3, 3, 8, 0, 1 }) |expected, cells| {
        try std.testing.expectEqualStrings(expected, font.takeLine(&rest, font.width("M") * cells + 0.01));
    }
    try std.testing.expectEqual(0, rest.len);
}

/// Keep both ends of filenames and disambiguating paths. Preserve a whole
/// basename or extension whenever it fits, including on a fractional DPI.
pub fn fit(self: Font, a: std.mem.Allocator, text: []const u8, room: f32) ![]const u8 {
    if (room <= 0) return "";
    if (self.width(text) <= room) return text;
    var available = room - self.advance('…');
    if (available < 0) return "";

    const slash = std.mem.findLastAny(u8, text, "/\\");
    const name = if (slash) |i| text[i + 1 ..] else text;
    const ext = std.fs.path.extension(name);
    const tolerance = 0.001; // logical pixels, for fractional advances
    const extension = self.width(ext);
    var keep = available * 0.38;
    if (extension <= available + tolerance) keep = @max(keep, extension);
    // Sibling names such as untitled-1.zig and untitled-2.zig need the
    // number before the extension even when their tabs are inactive.
    const stem_end = name.len - ext.len;
    var number = stem_end;
    while (number > 0 and std.ascii.isDigit(name[number - 1])) number -= 1;
    if (number < stem_end) {
        const numbered = self.width(name[number..]);
        if (numbered <= available + tolerance) keep = @max(keep, numbered);
    } else if (stem_end != 0 and ext.len != 0) {
        // Avoid running the ellipsis directly into the dot of an extension.
        const last = columns.prev(name, stem_end);
        const tail = self.width(name[last..]);
        if (tail <= available * 0.7) keep = @max(keep, tail);
    }
    if (slash) |i| {
        const base = self.width(name);
        const tail = base + self.advance(text[i]);
        if (tail <= available + tolerance) {
            keep = @max(keep, tail);
        } else if (base <= available + tolerance) {
            keep = @max(keep, base);
        }
    }
    var back = text.len;
    var tail_width: f32 = 0;
    while (back > 0 and tail_width + tolerance < keep) {
        const prev = columns.prev(text, back);
        const w = self.advance(try std.unicode.utf8Decode(text[prev..back]));
        if (w > available + tolerance) break;
        tail_width += w;
        available -= w;
        back = prev;
    }

    var front: usize = 0;
    while (front < back) {
        const next = columns.next(text, front);
        const w = self.advance(try std.unicode.utf8Decode(text[front..next]));
        if (w > available + tolerance) break;
        available -= w;
        front = next;
    }
    return std.mem.concat(a, u8, &.{ text[0..front], "…", text[back..] });
}

test "proportional glyphs, Unicode and distinguishing suffixes fit at fractional DPI" {
    const t = std.testing;
    const FaceMetrics = struct {
        fn glyph(_: *const anyopaque, _: Face, cp: u21, pixels: f32) f32 {
            const fraction: f32 = switch (cp) {
                'i', 'l', '.' => 0.25,
                'W' => 0.95,
                0x2e80...0x10ffff => 1,
                else => 0.57,
            };
            return fraction * pixels;
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
        const font = Font{ .metrics = .{ .context = &scale, .advance = FaceMetrics.glyph }, .face = .ui, .size = 13.2, .scale = scale };
        try t.expect(font.width("WWW.zig") > font.width("iii.zig"));
        const path = "项目A/特别长的路径/Viewport_WWW_文档🦊.zig";
        try t.expectEqualStrings(path, try font.fit(a, path, font.width(path)));
        for (0..300) |pixels| {
            const room: f32 = @floatFromInt(pixels);
            const label = try font.fit(a, path, room);
            try t.expect(std.unicode.utf8ValidateSlice(label));
            try t.expect(font.width(label) <= room + 0.001);
            if (room >= font.width("….zig")) try t.expect(std.mem.endsWith(u8, label, ".zig"));
        }
        const first = try font.fit(a, "untitled-11.zig", 54);
        const second = try font.fit(a, "untitled-12.zig", 54);
        try t.expect(std.mem.endsWith(u8, first, "11.zig"));
        try t.expect(std.mem.endsWith(u8, second, "12.zig"));
    }
}
