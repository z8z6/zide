//! Single-line UTF-8 input. Offsets refer to bytes at code point boundaries.
//! Text and selection are owned by this field. Labels and placeholders are borrowed.
const std = @import("std");
const win = @import("win");
const keyCode = @import("keys.zig").keyCode;
const columns = @import("../columns.zig");
const ui = @import("controls.zig");
const State = @import("state.zig");
const Field = @This();
const Allocator = std.mem.Allocator;
const font = 12.4;
const inset = 8;

/// Retain the measured size so pointer placement matches the last draw.
painted_size: f32 = font,

bytes: std.ArrayList(u8) = .empty,
caret: usize = 0,
anchor: usize = 0,
first: usize = 0,
placeholder: []const u8 = "",
max_bytes: usize = 32768,
read_only: bool = false,
path: bool = false,

pub const Edit = enum { home, end, left, right, backspace, delete, select_all };

pub fn selection(self: *const Field) []const u8 {
    return self.value()[@min(self.anchor, self.caret)..@max(self.anchor, self.caret)];
}

fn valid(text: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |ch| if (ch < 32 or ch == 127) return false;
    return true;
}

pub fn deinit(self: *Field, a: Allocator) void {
    self.bytes.deinit(a);
    self.* = .{};
}
pub fn value(self: *const Field) []const u8 {
    return self.bytes.items;
}
pub fn selectAll(self: *Field) void {
    self.anchor = 0;
    self.caret = self.value().len;
}
pub fn set(self: *Field, a: Allocator, text: []const u8) !void {
    if (!valid(text)) return error.InvalidText;
    if (text.len > self.max_bytes) return error.TextTooLong;
    // A slice of the old value fits the current capacity. Copy towards the
    // beginning before changing the length so set(selection()) is safe.
    try self.bytes.ensureTotalCapacity(a, text.len);
    std.mem.copyForwards(u8, self.bytes.items.ptr[0..text.len], text);
    self.bytes.items.len = text.len;
    self.first = 0;
    self.selectAll();
}
/// Report an accepted edit, including replacement by a string of equal length.
pub fn typeText(self: *Field, a: Allocator, text: []const u8) !bool {
    const before = self.value().len;
    const replaced = self.selection().len != 0;
    try self.insert(a, text);
    return self.value().len != before or (replaced and self.selection().len == 0);
}

pub fn insert(self: *Field, a: Allocator, text: []const u8) !void {
    if (self.read_only or !valid(text)) return;
    const start = @min(self.caret, self.anchor);
    const size = @max(self.caret, self.anchor) - start;
    if (text.len > self.max_bytes -| (self.bytes.items.len - size)) return;
    if (text.len != 0 and self.bytes.items.len != 0 and @intFromPtr(text.ptr) >= @intFromPtr(self.bytes.items.ptr) and
        @intFromPtr(text.ptr) < @intFromPtr(self.bytes.items.ptr) + self.bytes.items.len)
    {
        const copy = try a.dupe(u8, text);
        defer a.free(copy);
        return self.insert(a, copy);
    }
    try self.bytes.replaceRange(a, start, size, text);
    self.caret = start + text.len;
    self.anchor = self.caret;
    self.first = @min(self.first, start);
}

/// Editing and navigation work without Win32. True means that bytes changed.
pub fn edit(self: *Field, code: Edit, extend: bool) bool {
    const text = self.value();
    switch (code) {
        .select_all => {
            self.selectAll();
            return false;
        },
        .home => self.caret = 0,
        .end => self.caret = text.len,
        .left => self.caret = if (!extend and self.anchor != self.caret) @min(self.anchor, self.caret) else columns.prev(text, self.caret),
        .right => self.caret = if (!extend and self.anchor != self.caret) @max(self.anchor, self.caret) else columns.next(text, self.caret),
        .backspace, .delete => {
            if (self.read_only) return false;
            if (self.caret == self.anchor) self.anchor = if (code == .backspace) columns.prev(text, self.caret) else columns.next(text, self.caret);
            const len = self.selection().len;
            if (len == 0) return false;
            const start = @min(self.caret, self.anchor);
            self.bytes.replaceRangeAssumeCapacity(start, len, "");
            self.caret = start;
            self.anchor = start;
            self.first = @min(self.first, start);
            return true;
        },
    }
    if (!extend) self.anchor = self.caret;
    return false;
}

pub fn key(self: *Field, a: Allocator, window: *win.Window, k: win.KeyEvent) !void {
    const code = k.virtual_key;
    if (k.action == .release) return;
    if (k.modifiers.control) switch (code) {
        'A' => return self.selectAll(),
        'V' => {
            const clip = try win.desktop.getText(window, a);
            defer a.free(clip);
            return self.insert(a, clip);
        },
        'C', 'X' => {
            if (self.anchor == self.caret) return;
            try win.desktop.putText(window, a, self.selection());
            if (code == 'X') try self.insert(a, "");
            return;
        },
        else => {},
    };
    _ = self.edit(keyCode(Edit, code) orelse return, k.modifiers.shift);
}

pub fn place(self: *Field, x: f32, extend: bool) void {
    const col = ui.index(@max(0, (x - inset) / columns.cellWidth(self.painted_size) + 0.5));
    self.caret = self.first + columns.offsetAt(self.value()[self.first..], col);
    if (!extend) self.anchor = self.caret;
}

pub fn paint(self: *Field, canvas: anytype, box: ui.Rect, state: State) !void {
    try self.paintWithSuffix(canvas, box, state, "");
}

/// A read-only completion follows the editable value. It never participates
/// in selection, clipboard operations, or the value returned to the host.
pub fn paintWithSuffix(self: *Field, canvas: anytype, box: ui.Rect, state: State, suffix: []const u8) !void {
    if (box.empty()) return;
    const c = canvas.clipped(box);
    try c.fieldSurface(box, state, 5, c.colors().field);
    try self.drawContent(c, box, state, suffix);
}

pub fn paintContent(self: *Field, c: anytype, box: ui.Rect, state: State) !void {
    try self.drawContent(c, box, state, "");
}

fn drawContent(self: *Field, c: anytype, box: ui.Rect, state: State, suffix: []const u8) !void {
    const focused = state.focused and !state.disabled;
    const colors = c.colors();
    const r = ui.rect(box.x + inset, box.y, box.width - 2 * inset, box.height);
    if (r.empty()) return;
    const area = c.clipped(r);
    const style = c.resolve(.field, state);
    self.painted_size = style.font_size orelse font;
    const cell = columns.cellWidth(self.painted_size);
    const ink = style.color;
    const capacity = @max(2, ui.index(r.width / cell) -| 1);
    const text = self.value();
    const visible = @max(2, capacity -| @min(capacity / 2, columns.width(suffix, 0)));
    const cursor = columns.width(if (focused) text[0..self.caret] else text, 0);
    self.first = if (focused or self.path) columns.offsetAt(text, cursor -| visible) else 0;
    const start_col = columns.width(text[0..self.first], 0);
    if (focused) {
        const other = columns.width(text[0..self.anchor], 0);
        const left = @min(cursor, other) -| start_col;
        const right = @max(cursor, other) -| start_col;
        if (left < right) try area.fill(ui.rect(r.x + ui.f(left) * cell, ui.cy(r) - 9, ui.f(right - left) * cell, 18), colors.selected, 2);
    }
    if (text.len == 0) {
        try area.label(r, c.tr(self.placeholder), style.font_size orelse 12, colors.muted);
    } else {
        const shown = if (self.path and !focused and self.first > 0)
            try columns.elidePath(c.scratch, text, visible)
        else
            text[self.first..];
        try area.code(r, shown, self.painted_size, ink);
        if (suffix.len > 0) {
            const offset = ui.f(columns.width(shown, 0)) * cell;
            const rest = ui.rect(r.x + offset, r.y, r.width - offset, r.height);
            try area.fittedTitle(rest, suffix, self.painted_size, .code, colors.sub);
        }
    }
    if (focused and !self.read_only) {
        const x = r.x + ui.f(cursor -| start_col) * cell;
        const y = ui.cy(r) - 8;
        area.textCaret(x, y, 16);
        if (self.caret == self.anchor) try area.vline(x, y, 16, colors.ink);
    }
}

test "selection and insertion keep UTF-8 filenames intact" {
    const t = std.testing;
    var field: Field = .{};
    defer field.deinit(t.allocator);
    try field.set(t.allocator, "old name");
    try field.insert(t.allocator, "界面.zig");
    field.caret = "界面".len;
    field.anchor = "界".len;
    try field.insert(t.allocator, "限");
    try field.insert(t.allocator, "a\nb");
    try t.expectEqualStrings("界限.zig", field.value());
    field.place(inset + 2 * columns.cellWidth(font), false);
    field.place(inset + 4 * columns.cellWidth(font), true);
    try t.expectEqualStrings("限", field.value()[field.anchor..field.caret]);
}
