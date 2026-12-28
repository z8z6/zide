//! Incremental UTF-8 and VT parser. A read may end in the middle of a
//! character, escape sequence or parameter. Shell output never executes
//! commands in the editor or changes its clipboard.
const std = @import("std");
const Grid = @import("grid.zig");
const Screen = @This();
const Allocator = std.mem.Allocator;
pub const Cell = Grid.Cell;
pub const max_cols = Grid.max_cols;
pub const max_rows = Grid.max_rows;

allocator: Allocator,
grid: Grid,
normal: ?Grid = null,
style: Grid.Style = .{},
cursor_visible: bool = true,
autowrap: bool = true,
bracketed: bool = false,
application_keys: bool = false,
state: enum { text, escape, csi, string, string_escape, charset } = .text,
params: [32]usize = @splat(0),
count: usize = 0,
private: bool = false,
oversize: bool = false,
utf8: [4]u8 = undefined,
have: u8 = 0,
need: u8 = 0,
reply: [256]u8 = undefined,
reply_len: usize = 0,

pub fn init(a: Allocator, cols: usize, rows: usize) !Screen {
    return .{ .allocator = a, .grid = try Grid.init(a, cols, rows, true) };
}
pub fn deinit(self: *Screen) void {
    self.grid.deinit(self.allocator);
    if (self.normal) |*g| g.deinit(self.allocator);
}
pub fn resize(self: *Screen, cols: usize, rows: usize) !void {
    if (self.grid.cols == cols and self.grid.rows == rows) return;
    var resized = try self.grid.resized(self.allocator, cols, rows);
    errdefer resized.deinit(self.allocator);
    if (self.normal) |*g| {
        const primary = try g.resized(self.allocator, cols, rows);
        g.deinit(self.allocator);
        g.* = primary;
    }
    self.grid.deinit(self.allocator);
    self.grid = resized;
}
fn blank(self: *Screen) Cell {
    return .{ .style = .{ .bg = self.style.bg } };
}
fn glyph(self: *Screen, cp: u21) void {
    self.grid.put(cp, self.style, self.autowrap);
}
pub fn feed(self: *Screen, bytes: []const u8) !void {
    for (bytes) |ch| {
        if (self.have != 0) {
            if (ch & 0xc0 == 0x80) {
                self.utf8[self.have] = ch;
                self.have += 1;
                if (self.have == self.need) {
                    self.glyph(std.unicode.utf8Decode(self.utf8[0..self.have]) catch 0xfffd);
                    self.have = 0;
                }
                continue;
            }
            self.have = 0;
            self.glyph(0xfffd);
        }
        if (self.state == .string or self.state == .string_escape) {
            if (ch == 7 or (self.state == .string_escape and ch == '\\')) self.state = .text else self.state = if (ch == 0x1b) .string_escape else .string;
            continue;
        }
        if (ch == 0x1b) {
            self.state = .escape;
            continue;
        }
        if (ch == 0x18 or ch == 0x1a) {
            self.state = .text;
            continue;
        }
        const g = &self.grid;
        if (ch < 0x20 or ch == 0x7f) {
            switch (ch) {
                '\r' => g.move(0, g.cursor.y),
                '\n', 11, 12 => g.feed(self.blank()),
                8 => g.move(g.cursor.x -| 1, g.cursor.y),
                '\t' => g.move((g.cursor.x / 8 + 1) * 8, g.cursor.y),
                else => {},
            }
            continue;
        }
        switch (self.state) {
            .text => {
                if (ch < 0x80) self.glyph(ch) else {
                    self.need = std.unicode.utf8ByteSequenceLength(ch) catch {
                        self.glyph(0xfffd);
                        continue;
                    };
                    self.utf8[0] = ch;
                    self.have = 1;
                }
            },
            .charset => self.state = .text,
            .escape => {
                self.state = .text;
                switch (ch) {
                    '[' => {
                        self.state = .csi;
                        self.private = false;
                        self.oversize = false;
                        self.count = 1;
                        self.params[0] = 0;
                    },
                    ']', 'P', '^', '_', 'X' => self.state = .string,
                    '(', ')', '*', '+', '#', '%' => self.state = .charset,
                    '7' => g.saved = g.cursor,
                    '8' => g.move(g.saved.x, g.saved.y),
                    'D' => g.feed(self.blank()),
                    'E' => {
                        g.move(0, g.cursor.y);
                        g.feed(self.blank());
                    },
                    'M' => if (g.cursor.y == g.top) g.scrollDown(g.top, 1, self.blank()) else g.move(g.cursor.x, g.cursor.y -| 1),
                    'c' => {
                        self.style = .{};
                        g.erase(2, .{});
                        g.move(0, 0);
                        g.top = 0;
                        g.bottom = g.rows;
                        self.cursor_visible = true;
                        self.autowrap = true;
                        self.bracketed = false;
                        self.application_keys = false;
                    },
                    else => {},
                }
            },
            .csi => switch (ch) {
                '0'...'9' => {
                    const p = &self.params[self.count - 1];
                    p.* = @min(65535, p.* * 10 + (ch - '0'));
                },
                ';', ':' => {
                    if (self.count == self.params.len) self.oversize = true else {
                        self.params[self.count] = 0;
                        self.count += 1;
                    }
                },
                '?' => self.private = true,
                0x40...0x7e => {
                    self.state = .text;
                    if (!self.oversize) try self.command(ch, self.params[0..self.count]);
                },
                else => {},
            },
            else => unreachable,
        }
    }
}

fn respond(self: *Screen, comptime fmt: []const u8, args: anytype) void {
    const answer = std.fmt.bufPrint(self.reply[self.reply_len..], fmt, args) catch return;
    self.reply_len += answer.len;
}
fn alternate(self: *Screen, on: bool) !void {
    if (on == (self.normal != null)) return;
    if (on) {
        const alt = try Grid.init(self.allocator, self.grid.cols, self.grid.rows, false);
        self.normal = self.grid;
        self.grid = alt;
    } else {
        self.grid.deinit(self.allocator);
        self.grid = self.normal.?;
        self.normal = null;
    }
}
fn command(self: *Screen, code: u8, params: []const usize) !void {
    const g = &self.grid;
    const p = g.cursor;
    const value = params[0];
    const n = @max(1, value);
    const second = if (params.len > 1) params[1] else 0;
    const fill = self.blank();
    if (self.private) {
        if (code == 'h' or code == 'l') for (params) |v| {
            const on = code == 'h';
            switch (v) {
                1 => self.application_keys = on,
                7 => self.autowrap = on,
                25 => self.cursor_visible = on,
                47, 1047, 1049 => try self.alternate(on),
                2004 => self.bracketed = on,
                else => {},
            }
        };
        return;
    }
    switch (code) {
        'A' => g.move(p.x, p.y -| n),
        'B', 'e' => g.move(p.x, p.y + n),
        'C', 'a' => g.move(p.x + n, p.y),
        'D' => g.move(p.x -| n, p.y),
        'E' => g.move(0, p.y + n),
        'F' => g.move(0, p.y -| n),
        'G', 0x60 => g.move(n - 1, p.y),
        'd' => g.move(p.x, n - 1),
        'H', 'f' => g.move(second -| 1, n - 1),
        'J' => g.erase(value, fill),
        'K' => switch (value) {
            0 => g.clearColumns(p.x, g.cols, fill),
            1 => g.clearColumns(0, p.x + 1, fill),
            2 => g.clearColumns(0, g.cols, fill),
            else => {},
        },
        'S' => g.scrollUp(g.top, n, fill),
        'T' => g.scrollDown(g.top, n, fill),
        'L' => if (p.y >= g.top) g.scrollDown(p.y, n, fill),
        'M' => if (p.y >= g.top) g.scrollUp(p.y, n, fill),
        'X' => g.clearColumns(p.x, @min(p.x + n, g.cols), fill),
        'P' => g.editColumns(.delete, n, fill),
        '@' => g.editColumns(.insert, n, fill),
        'r' => {
            const bot = if (second == 0) g.rows else @min(g.rows, second);
            if (n <= bot) {
                g.top = n - 1;
                g.bottom = bot;
                g.move(0, 0);
            }
        },
        's' => g.saved = p,
        'u' => g.move(g.saved.x, g.saved.y),
        'm' => self.sgr(params),
        'n' => switch (value) {
            5 => self.respond("\x1b[0n", .{}),
            6 => self.respond("\x1b[{d};{d}R", .{ p.y + 1, p.x + 1 }),
            else => {},
        },
        'c' => self.respond("\x1b[?1;2c", .{}),
        else => {},
    }
}
fn palette(index: usize) Grid.Color {
    if (index < 16) return .ansi(index);
    if (index >= 232) return .literal(@intCast((8 + @as(usize, @min(23, index - 232)) * 10) * 0x010101));
    const levels = [_]usize{ 0, 95, 135, 175, 215, 255 };
    const v = index - 16;
    return .literal(@intCast((levels[v / 36] << 16) | (levels[v / 6 % 6] << 8) | levels[v % 6]));
}
fn sgr(self: *Screen, p: []const usize) void {
    var i: usize = 0;
    const s = &self.style;
    while (i < p.len) : (i += 1) {
        const k = p[i];
        switch (k) {
            0 => s.* = .{},
            1 => s.bold = true,
            22 => s.bold = false,
            4 => s.underline = true,
            24 => s.underline = false,
            7 => s.inverse = true,
            27 => s.inverse = false,
            30...37 => s.fg = palette(k - 30),
            39 => s.fg = .ink,
            40...47 => s.bg = palette(k - 40),
            49 => s.bg = .paper,
            90...97 => s.fg = palette(k - 90 + 8),
            100...107 => s.bg = palette(k - 100 + 8),
            38, 48 => {
                const val: Grid.Color = blk: {
                    if (i + 2 < p.len and p[i + 1] == 5) {
                        i += 2;
                        break :blk palette(p[i]);
                    }
                    if (i + 4 < p.len and p[i + 1] == 2) {
                        i += 4;
                        break :blk Grid.Color.literal(@intCast((@as(usize, @min(255, p[i - 2])) << 16) | (@as(usize, @min(255, p[i - 1])) << 8) | @min(255, p[i])));
                    }
                    continue;
                };
                if (k == 38) s.fg = val else s.bg = val;
            },
            else => {},
        }
    }
}

test "theme changes recolour ANSI history without changing explicit RGB values" {
    const t = std.testing;
    var screen = try Screen.init(t.allocator, 16, 3);
    defer screen.deinit();
    try screen.feed("x\x1b[31my\x1b[38;2;241;124;120mz\x1b[39;49mw");
    const row = screen.grid.row(0);
    try t.expect(row[0].style.fg.resolve(.light) != row[0].style.fg.resolve(.dark));
    try t.expect(row[1].style.fg.resolve(.light) != row[1].style.fg.resolve(.dark));
    try t.expectEqual(row[1].style.fg.resolve(.dark), row[2].style.fg.resolve(.dark));
    try t.expectEqual(@as(u24, 0xf17c78), row[2].style.fg.resolve(.light));
    try t.expectEqualDeep(row[0].style, row[3].style);
    try t.expectEqual(palette(14), Grid.Color.ansi(14));
    try t.expectEqual(palette(196).resolve(.light), palette(196).resolve(.dark));
}

test "UTF-8, wide characters, SGR and split escape sequences stay aligned" {
    const t = std.testing;
    var s = try init(t.allocator, 16, 3);
    defer s.deinit();
    for ("A中文\x1b[38;2;8;140;75mZ\x1b[0m") |ch| try s.feed(&.{ch});
    try t.expectEqual(6, s.grid.cursor.x);
    try t.expectEqual('中', s.grid.row(0)[1].cp);
    try t.expectEqual(0, s.grid.row(0)[2].cp);
    try t.expectEqual(Grid.Color.literal(0x088c4b), s.grid.row(0)[5].style.fg);
    try s.feed("\x1b]0;ignored\x1b\\\x1b[6n");
    try t.expectEqualStrings("\x1b[1;7R", s.reply[0..s.reply_len]);
    const selected = try s.grid.text(t.allocator, 0, 6);
    defer t.allocator.free(selected);
    try t.expectEqualStrings("A中文Z", selected);
}
test "scrollback stays in place, alternate screen restores the original and resize retains the prompt" {
    const t = std.testing;
    var s = try init(t.allocator, 8, 2);
    defer s.deinit();
    try s.feed("abc\r\ndef\r\nghi");
    try t.expectEqual(1, s.grid.history);
    s.grid.scroll = 1;
    try s.feed("\r\njkl");
    try t.expectEqual('a', s.grid.visible(0)[0].cp);
    try s.feed("\x1b[?1049h\x1b[?25lALT");
    try t.expect(!s.cursor_visible);
    try s.resize(10, 3);
    try t.expectEqual('A', s.grid.row(0)[0].cp);
    try s.feed("\x1b[?1049l\x1b[?25h");
    try t.expect(s.cursor_visible);
    try t.expectEqual('j', s.grid.row(1)[0].cp);
    try s.resize(6, 1);
    try t.expectEqual('j', s.grid.row(0)[0].cp);
    try s.feed("\rOK\x1b[K");
    try t.expectEqual(' ', s.grid.row(0)[2].cp);
}
test "terminal limits malformed escape sequences and bounds large cursor operations" {
    var s = try init(std.testing.allocator, 8, 3);
    defer s.deinit();
    try s.feed("\x1b[999999999999;999999999H\x1b[8888888P\x1b[99999@");
    try s.feed("\x1b[1;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;;m\xff\x80\x1b[2J");
    try s.feed("\x1b[2;3r\x1b[3;1HX\n\x1b[3J");
    try std.testing.expectEqual('X', s.grid.row(1)[0].cp);
    try std.testing.expectEqual(0, s.grid.history);
}

test "column operations cannot leave half a wide glyph" {
    const t = std.testing;
    var s = try init(t.allocator, 6, 2);
    defer s.deinit();
    try s.feed("A中文B");
    const half = try s.grid.text(t.allocator, 2, 3);
    defer t.allocator.free(half);
    try t.expectEqualStrings("中", half);
    try s.feed("\x1b[3G\x1b[X");
    try t.expectEqual(' ', s.grid.row(0)[1].cp);
    try t.expectEqual(' ', s.grid.row(0)[2].cp);
    try s.feed("\x1b[4G\x1b[P");
    try t.expectEqual(' ', s.grid.row(0)[3].cp);
    try t.expectEqual('B', s.grid.row(0)[4].cp);
    try s.feed("\x1b[5G汉\r\x1b[@");
    try t.expectEqual(' ', s.grid.row(0)[5].cp);
    try s.feed("\x1b[?7l\x1b[6G字");
    try t.expectEqual(' ', s.grid.row(0)[5].cp);
}
