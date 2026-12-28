//! Opaque sRGB color editor. The host owns the committed color and focus.
//! Drag the two HSV surfaces, or edit and commit a three/six digit hex value.
//! No dependence on editor preferences, Win32 or a particular input dispatcher.
const std = @import("std");
const ui = @import("controls.zig");
const Picker = @This();
const rect = ui.rect;

pub const Part = enum { field, hue, hex };
pub const Key = enum { left, right, up, down, home, end };
pub const Layout = struct {
    field: ui.Rect,
    hue: ui.Rect,
    hex: ui.Rect,
    chip: ui.Rect,
    readout: ui.Rect,
    pub fn bounds(self: Layout, part: Part) ui.Rect {
        return switch (part) {
            .field => self.field,
            .hue => self.hue,
            .hex => self.hex,
        };
    }
};
pub fn layout(r: ui.Rect) Layout {
    const h = @max(1, r.height - 72);
    const w = @max(1, r.width);
    const y = r.y + h;
    const size = @min(28, w * 0.22);
    const width = @min(108, @max(0, w - size - 7));
    return .{
        .field = rect(r.x, r.y, w, h),
        .hue = rect(r.x, y + 7, w, 23),
        .chip = rect(r.x, y + 39, size, 28),
        .hex = rect(r.x + size + 7, y + 39, width, 28),
        .readout = rect(r.x + size + width + 17, y + 39, @max(0, w - size - width - 17), 28),
    };
}

hue: f32 = 0,
saturation: f32 = 0,
brightness: f32 = 0,
draft: [6]u8 = undefined,
length: u8 = 0,
editing: bool = false,
select_all: bool = false,

pub fn init(hex: u24) Picker {
    var self = Picker{};
    self.set(hex);
    return self;
}

pub fn set(self: *Picker, hex: u24) void {
    const channels = ui.rgb(hex);
    const r = channels[0];
    const g = channels[1];
    const b = channels[2];
    const hi = @max(r, g, b);
    const diff = hi - @min(r, g, b);
    self.brightness = hi;
    self.saturation = if (hi == 0) 0 else diff / hi;
    // Hue is undefined on the gray axis. Keep the previous hue so that
    // users can lower saturation to zero and raise it again.
    if (diff > 0) {
        const h = if (hi == r) (g - b) / diff else if (hi == g) 2 + (b - r) / diff else 4 + (r - g) / diff;
        self.hue = (if (h < 0) h + 6 else h) / 6;
    }
    self.cancel();
}
fn clamp(x: f32) f32 {
    return std.math.clamp(x, 0, 1);
}
fn channel(x: f32) u24 {
    return @intFromFloat(@round(clamp(x) * 255));
}
pub fn value(self: Picker) u24 {
    const h = self.hue * 6;
    const s = self.saturation;
    const v = self.brightness;
    const r = clamp(@abs(h - 3) - 1);
    const g = clamp(2 - @abs(h - 2));
    const b = clamp(2 - @abs(h - 4));
    return (channel((1 - s + s * r) * v) << 16) | (channel((1 - s + s * g) * v) << 8) | channel((1 - s + s * b) * v);
}
pub fn parseHex(input: []const u8) ?u24 {
    const text = std.mem.trim(u8, input, " \t\r\n");
    const chars = if (std.mem.startsWith(u8, text, "#")) text[1..] else text;
    if (chars.len != 3 and chars.len != 6) return null;
    var result: u24 = 0;
    for (chars) |ch| {
        if (!std.ascii.isHex(ch)) return null;
        const digit: u24 = if (ch <= '9') ch - '0' else std.ascii.toUpper(ch) - 'A' + 10;
        result = if (chars.len == 3) (result << 8) | digit * 17 else (result << 4) | digit;
    }
    return result;
}
pub fn begin(self: *Picker) void {
    _ = std.fmt.bufPrint(&self.draft, "{X:0>6}", .{self.value()}) catch unreachable;
    self.length = 6;
    self.editing = true;
    self.select_all = true;
}
pub fn cancel(self: *Picker) void {
    self.editing = false;
    self.select_all = false;
    self.length = 0;
}
pub fn typeHex(self: *Picker, input: []const u8) bool {
    if (!self.editing) return false;
    const chars = if (std.mem.startsWith(u8, input, "#")) input[1..] else input;
    const old = if (self.select_all) @as(u8, 0) else self.length;
    if (chars.len == 0 or chars.len > self.draft.len - old) return false;
    for (chars) |ch| if (!std.ascii.isHex(ch)) return false;
    self.select_all = false;
    for (chars, 0..) |ch, i| self.draft[old + i] = std.ascii.toUpper(ch);
    self.length = old + @as(u8, @intCast(chars.len));
    return true;
}
pub fn backspace(self: *Picker) void {
    if (!self.editing) return;
    self.length = if (self.select_all) 0 else self.length -| 1;
    self.select_all = false;
}
pub fn commit(self: *Picker) bool {
    if (!self.editing) return false;
    const next = parseHex(self.draft[0..self.length]) orelse return false;
    self.set(next);
    return true;
}

pub fn drag(self: *Picker, part: Part, bounds: ui.Rect, p: ui.Point) bool {
    const r = layout(bounds).bounds(part);
    if (part == .hex or bounds.empty() or !std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return false;
    self.cancel();
    const old = self.value();
    const x = clamp((p.x - r.x) / r.width);
    if (part == .hue) self.hue = x else {
        self.saturation = x;
        self.brightness = 1 - clamp((p.y - r.y) / r.height);
    }
    return old != self.value();
}
pub fn key(self: *Picker, part: Part, k: Key, coarse: bool) bool {
    if (part == .hex) return false;
    const old = self.value();
    const delta: f32 = if (coarse) 0.05 else 0.005;
    const val = if (part == .hue) &self.hue else if (k == .up or k == .down) &self.brightness else &self.saturation;
    val.* = switch (k) {
        .left, .down => clamp(val.* - delta),
        .right, .up => clamp(val.* + delta),
        .home => 0,
        .end => 1,
    };
    return self.value() != old;
}

pub fn paint(self: Picker, canvas: anytype, bounds: ui.Rect, focus: ?Part) !void {
    if (bounds.empty()) return;
    const c = canvas.clipped(bounds);
    const p = c.colors();
    const l = layout(bounds);
    try c.material(l.field, ui.rgb(0xffffff), 5, .color_field, self.hue);
    const bar = rect(l.hue.x, ui.cy(l.hue) - 6, l.hue.width, 12);
    try c.material(bar, ui.rgb(0xffffff), 5, .hue_ramp, 1);
    const chip = ui.rgb(self.value());
    const swatch = c.style(.swatch);
    try c.border(l.chip, swatch.border, swatch.corner(4), chip);
    try c.fieldSurface(l.hex, .{ .focused = self.editing or focus == .hex }, 5, p.menu);
    const label = if (self.editing) try c.format("#{s}", .{self.draft[0..self.length]}) else try c.format("#{X:0>6}", .{self.value()});
    if (self.editing and self.select_all) try c.fill(l.hex.inset(4), p.menu_selection, 3);
    try c.text(l.hex.inset(2), .{ .value = label, .size = 13, .face = .code, .color = p.ink, .centered = true });
    if (self.editing and !self.select_all) {
        const x = ui.cx(l.hex) + ui.f(label.len) * 4.05 + 1;
        try c.fill(rect(x, ui.cy(l.hex) - 7, 1, 14), p.ink, 0);
    }
    if (l.readout.width > 86) {
        const rgb = self.value();
        const val = try c.format("{d}  {d}  {d}", .{ rgb >> 16, (rgb >> 8) & 255, rgb & 255 });
        try c.text(l.readout, .{ .value = val, .face = .code, .size = 11.5, .color = p.sub, .right = true });
    }
    for ([_]Part{ .field, .hue }) |part| {
        const area = l.bounds(part);
        const x = area.x + area.width * (if (part == .field) self.saturation else self.hue);
        const y = if (part == .field) area.y + area.height * (1 - self.brightness) else ui.cy(area);
        const r: f32 = if (focus == part) 7 else 6;
        const pos = ui.Point{ .x = std.math.clamp(x, area.x + @min(3, area.width / 2), ui.right(area) - @min(3, area.width / 2)), .y = @max(area.y + 3, @min(ui.bottom(area) - 3, y)) };
        try c.sector(pos, r - 2.5, r + 1, 0, std.math.tau, ui.alpha(ui.rgb(0x08090d), 0.82));
        try c.sector(pos, r - 1.8, r, 0, std.math.tau, ui.rgb(0xffffff));
    }
}

test "matte adds a recessed hex editor without tinting the HSV field, ramp or swatch" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { color });
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var list: @import("../draw_list.zig").List = .{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    const b = rect(0, 0, 260, 204);
    const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = arena.allocator(), .time = 0, .clip = b, .scale = 1.5 };
    var picker: Picker = .{};
    picker.set(0xc78331);
    try picker.paint(c, b, .hex);
    const commands = list.commands.items;
    try t.expectEqual(.color_field, commands[0].paint.rectangle.material);
    try t.expectEqual(.hue_ramp, commands[1].paint.rectangle.material);
    try t.expectEqual(.flat, commands[3].paint.rectangle.material);
    try t.expectEqual(ui.rgb(0xc78331), commands[3].paint.rectangle.color);
    try t.expectEqual(.matte, commands[5].paint.rectangle.material);
}

test "RGB round trips, hue survives gray, and hex edits are transactional" {
    const t = std.testing;
    for ([_]u24{ 0, 0xffffff, 0xfe713b, 0x0055ff, 0x72869a, 0x27b563, 0x2244cc, 0x7acdf2, 0xab11aa }) |hex| try t.expectEqual(hex, init(hex).value());
    var p = init(0x00ff00);
    const h = p.hue;
    p.set(0x808080);
    try t.expectEqual(h, p.hue);
    p.begin();
    try t.expect(!p.typeHex("ABG123"));
    try t.expect(p.typeHex("ab") and !p.commit());
    try t.expectEqual(0x808080, p.value());
    try t.expect(p.typeHex("C") and p.commit());
    try t.expectEqual(0xaabbcc, p.value());
    try t.expectEqual(0x00aa33, parseHex(" #00aA33\r\n").?);
    try t.expect(parseHex("#-12345") == null);
    p.begin();
    p.backspace();
    p.cancel();
    try t.expectEqual(0xaabbcc, p.value());
}
test "HSV edges clamp and keyboard uses the same coordinates" {
    const t = std.testing;
    var p = init(0xff0000);
    const r = rect(2, 4, 230, 210);
    try t.expect(p.drag(.field, r, .{ .x = -40, .y = 0 }));
    try t.expectEqual(0xffffff, p.value());
    _ = p.drag(.hue, r, .{ .x = 117, .y = 150 });
    _ = p.drag(.field, r, .{ .x = 300, .y = 0 });
    try t.expectEqual(0x00ffff, p.value());
    try t.expect(p.key(.field, .down, true));
    try t.expect(p.key(.field, .home, false));
    try t.expect(!p.drag(.field, r, .{ .x = std.math.nan(f32), .y = 0 }));
}
