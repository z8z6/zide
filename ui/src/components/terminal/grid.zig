//! A bounded row ring. History is independent of the live cursor, so the
//! shell can keep running while the reader scrolls back through its output.
const std = @import("std");
const columns = @import("../../columns.zig");
const Grid = @This();
const Allocator = std.mem.Allocator;
/// Store semantic defaults and the 16 ANSI slots above the literal RGB range.
/// Scrollback can then be rethemed without replaying the terminal stream.
pub const Color = enum(u32) {
    ink = 0x1000000,
    paper,
    ansi_start,
    _,

    pub fn literal(value: u24) Color {
        return @fromBackingInt(value);
    }

    pub fn ansi(index: usize) Color {
        std.debug.assert(index < 16);
        return @fromBackingInt(@backingInt(Color.ansi_start) + @as(u32, @intCast(index)));
    }

    pub fn resolve(self: Color, theme: @import("../../theme.zig").Theme) u24 {
        const dark = [_]u24{
            0x262729, 0xf17c78, 0x8dce8f, 0xe9c46d, 0x73aef2, 0xc6a0ec, 0x6bcfc7, 0xdadce1,
            0x888c95, 0xff9d92, 0xb5e8a6, 0xffdb85, 0x9cc9fd, 0xd9b5ff, 0x9be7e4, 0xffffff,
        };
        const light = [_]u24{
            0x181f2a, 0xb0243b, 0x216b36, 0x935008, 0x105bb6, 0x843c96, 0x006970, 0x354154,
            0x616d7f, 0xc33048, 0x257d38, 0xa25c00, 0x0266ca, 0x934ab4, 0x007d7b, 0x182332,
        };
        if (self == .ink) return if (theme == .dark) 0xdadce1 else 0x253147;
        if (self == .paper) return if (theme == .dark) 0x121315 else 0xfafbfd;
        const code = @backingInt(self);
        if (code <= 0xffffff) return @intCast(code);
        const i = code - @backingInt(Color.ansi_start);
        return if (theme == .dark) dark[i] else light[i];
    }
};

pub const Style = struct {
    fg: Color = .ink,
    bg: Color = .paper,
    bold: bool = false,
    underline: bool = false,
    inverse: bool = false,
};
pub const Cell = struct {
    cp: u21 = ' ', // zero is the trailing cell of a double-width glyph
    mark: u21 = 0,
    style: Style = .{},
    pub fn bytes(self: Cell, out: []u8) usize {
        if (self.cp == 0) return 0;
        var n: usize = std.unicode.utf8Encode(self.cp, out) catch unreachable;
        if (self.mark != 0) n += std.unicode.utf8Encode(self.mark, out[n..]) catch unreachable;
        return n;
    }
};
pub const Pos = struct { x: usize = 0, y: usize = 0 };
pub const max_cols = 512;
pub const max_rows = 256;
const history_lines = 1000;

cells: []Cell,
cols: usize,
rows: usize,
capacity: usize,
head: usize = 0,
history: usize = 0,
scroll: usize = 0,
top: usize = 0,
bottom: usize,
cursor: Pos = .{},
saved: Pos = .{},
wrap: bool = false,

pub fn init(a: Allocator, cols: usize, rows: usize, main: bool) !Grid {
    if (cols < 2 or rows == 0 or cols > max_cols or rows > max_rows) return error.InvalidTerminalSize;
    const cap = rows + if (main) @as(usize, history_lines) else 0;
    const cells = try a.alloc(Cell, cols * cap);
    @memset(cells[0 .. cols * rows], .{});
    return .{ .cells = cells, .cols = cols, .rows = rows, .capacity = cap, .bottom = rows };
}
pub fn deinit(self: *Grid, a: Allocator) void {
    a.free(self.cells);
}
fn line(self: *const Grid, offset: usize) []Cell {
    const start = (self.head + offset) % self.capacity * self.cols;
    return self.cells[start..][0..self.cols];
}
pub fn row(self: *const Grid, y: usize) []Cell {
    std.debug.assert(y < self.rows);
    return self.line(y);
}
pub fn visible(self: *const Grid, y: usize) []const Cell {
    return self.line(self.capacity - self.scroll + y);
}
pub fn resized(self: *const Grid, a: Allocator, cols: usize, rows: usize) !Grid {
    var next = try init(a, cols, rows, self.capacity > self.rows);
    const shift = (self.cursor.y + 1) -| rows;
    next.history = @min(next.capacity - rows, self.history + shift);
    next.scroll = @min(self.scroll, next.history);
    const width = @min(cols, self.cols);
    for (0..next.history + @min(rows, self.rows - shift)) |i| {
        const from = self.line(self.capacity + i + shift - next.history);
        const to = next.line(next.capacity + i - next.history);
        @memcpy(to[0..width], from[0..width]);
        @memset(to[width..], .{});
        if (width < self.cols and from[width].cp == 0) to[width - 1] = .{};
    }
    next.move(self.cursor.x, self.cursor.y - shift);
    next.saved = .{ .x = @min(cols - 1, self.saved.x), .y = @min(rows - 1, self.saved.y -| shift) };
    return next;
}
pub fn move(self: *Grid, x: usize, y: usize) void {
    self.cursor = .{ .x = @min(x, self.cols - 1), .y = @min(y, self.rows - 1) };
    self.wrap = false;
}
pub fn scrollUp(self: *Grid, start: usize, count: usize, fill: Cell) void {
    const stop = self.bottom;
    if (start >= stop) return;
    const n = @min(count, stop - start);
    if (start == 0 and stop == self.rows) {
        self.head = (self.head + n) % self.capacity;
        self.history = @min(self.capacity - self.rows, self.history + n);
        if (self.scroll != 0) self.scroll = @min(self.history, self.scroll + n);
    } else {
        for (start..stop - n) |i| @memcpy(self.row(i), self.row(i + n));
    }
    for (stop - n..stop) |i| @memset(self.row(i), fill);
}
pub fn scrollDown(self: *Grid, start: usize, count: usize, fill: Cell) void {
    if (start >= self.bottom) return;
    const n = @min(count, self.bottom - start);
    var i = self.bottom;
    while (i > start + n) {
        i -= 1;
        @memcpy(self.row(i), self.row(i - n));
    }
    for (start..start + n) |y| @memset(self.row(y), fill);
}
pub fn feed(self: *Grid, fill: Cell) void {
    self.wrap = false;
    if (self.cursor.y + 1 == self.bottom) self.scrollUp(self.top, 1, fill) else self.cursor.y = @min(self.rows - 1, self.cursor.y + 1);
}
// Column edits may bisect a wide glyph. Clear both cells at each cut
// before copying so a trailing zero can never attach to an unrelated glyph.
fn cutWide(r: []Cell, at: usize, fill: Cell) void {
    if (at > 0 and at < r.len and r[at].cp == 0) {
        r[at - 1] = fill;
        r[at] = fill;
    }
}

pub fn clearColumns(self: *Grid, start: usize, end: usize, fill: Cell) void {
    const r = self.row(self.cursor.y);
    cutWide(r, start, fill);
    cutWide(r, end, fill);
    @memset(r[start..end], fill);
    self.wrap = false;
}

pub fn editColumns(self: *Grid, op: enum { insert, delete }, count: usize, fill: Cell) void {
    const r = self.row(self.cursor.y);
    const x = self.cursor.x;
    const n = @min(count, r.len - x);
    if (n == 0) return;
    cutWide(r, x, fill);
    switch (op) {
        .insert => {
            cutWide(r, r.len - n, fill);
            std.mem.copyBackwards(Cell, r[x + n ..], r[x .. r.len - n]);
            @memset(r[x..][0..n], fill);
        },
        .delete => {
            cutWide(r, x + n, fill);
            std.mem.copyForwards(Cell, r[x .. r.len - n], r[x + n ..]);
            @memset(r[r.len - n ..], fill);
        },
    }
    self.wrap = false;
}

pub fn erase(self: *Grid, mode: usize, fill: Cell) void {
    const y = self.cursor.y;
    const x = self.cursor.x;
    switch (mode) {
        0 => {
            self.clearColumns(x, self.cols, fill);
            for (y + 1..self.rows) |i| @memset(self.row(i), fill);
        },
        1 => {
            self.clearColumns(0, x + 1, fill);
            for (0..y) |i| @memset(self.row(i), fill);
        },
        2 => for (0..self.rows) |i| {
            @memset(self.row(i), fill);
        },
        3 => {
            self.history = 0;
            self.scroll = 0;
        },
        else => {},
    }
    self.wrap = false;
}
pub fn put(self: *Grid, cp: u21, style: Style, autowrap: bool) void {
    const w = columns.advance(cp, self.cursor.x);
    if (w == 0) {
        var x = if (self.wrap) self.cursor.x else self.cursor.x -| 1;
        const r = self.row(self.cursor.y);
        if (r[x].cp == 0) x -|= 1;
        r[x].mark = cp;
        return;
    }
    if ((self.wrap or self.cursor.x + w > self.cols) and autowrap) {
        self.cursor.x = 0;
        self.feed(.{ .style = .{ .bg = style.bg } });
    }
    if (self.cursor.x + w > self.cols) return;
    self.wrap = false;
    const r = self.row(self.cursor.y);
    const x = self.cursor.x;
    cutWide(r, x, .{});
    cutWide(r, x + w, .{});
    r[x] = .{ .cp = cp, .style = style };
    if (w == 2 and x + 1 < self.cols) r[x + 1] = .{ .cp = 0, .style = style };
    self.wrap = x + w >= self.cols;
    self.cursor.x = @min(self.cols - 1, x + w);
}

/// UTF-8 copy of a half-open selection on the visible grid.
pub fn text(self: *const Grid, a: Allocator, first: usize, end: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const limit = @min(end, self.rows * self.cols);
    var offset = first;
    while (offset < limit) {
        const r = self.visible(offset / self.cols);
        const next = @min(limit, offset + self.cols - offset % self.cols);
        var to = next - offset + offset % self.cols;
        var left = offset % self.cols;
        if (left > 0 and r[left].cp == 0) left -= 1;
        while (to > left and r[to - 1].cp == ' ') to -= 1;
        for (r[left..to]) |cell| {
            var buf: [8]u8 = undefined;
            const n = cell.bytes(&buf);
            try out.appendSlice(a, buf[0..n]);
        }
        offset = next;
        if (offset < limit) try out.appendSlice(a, "\r\n");
    }
    return out.toOwnedSlice(a);
}
