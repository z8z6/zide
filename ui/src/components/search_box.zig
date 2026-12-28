//! A single-line search control. The caller decides what to search.
//! Use independently with a canvas, or as the .search field of a Form.
const std = @import("std");
const ui = @import("controls.zig");
const Field = @import("text_field.zig");
const State = @import("state.zig");
const Search = @This();
const Allocator = std.mem.Allocator;

field: Field = .{},
placeholder: []const u8 = "开始输入以搜索",
clearable: bool = true,
radius: f32 = 16,

pub fn deinit(self: *Search, a: Allocator) void {
    self.field.deinit(a);
}
pub fn value(self: *const Search) []const u8 {
    return self.field.value();
}
pub fn set(self: *Search, a: Allocator, text: []const u8) !void {
    try self.field.set(a, text);
}
pub fn typeText(self: *Search, a: Allocator, utf8: []const u8) !bool {
    return self.field.typeText(a, utf8);
}
pub fn clear(self: *Search) bool {
    if (self.field.read_only or self.value().len == 0) return false;
    self.field.selectAll();
    return self.field.edit(.delete, false);
}
pub fn clearBounds(self: *const Search, box: ui.Rect) ui.Rect {
    if (!self.clearable or self.value().len == 0 or self.field.read_only or box.width < 62) return .{};
    const size = @min(27, box.height);
    return ui.rect(ui.right(box) - size - 3, ui.cy(box) - size / 2, size, size);
}
fn editor(self: *const Search, box: ui.Rect) ui.Rect {
    const lead: f32 = if (box.width < 50) 0 else 21;
    const end = self.clearBounds(box).width;
    return ui.rect(box.x + lead, box.y, @max(0, box.width - lead - end), box.height);
}
pub fn place(self: *Search, box: ui.Rect, p: ui.Point, extend: bool) void {
    self.field.place(p.x - self.editor(box).x, extend);
}

pub fn paint(self: *Search, canvas: anytype, box: ui.Rect, state: State) !void {
    const c = canvas.clipped(box);
    if (c.clip.empty()) return;
    const colors = c.colors();
    try c.fieldSurface(box, state, @min(box.height * 0.5, self.radius), c.tone(0x101113, 0xffffff));
    if (box.width >= 50) {
        try c.icon(ui.rect(box.x + 6, box.y, 20, box.height), .search, 15, if (state.disabled) colors.dim else c.list.theme.iconColor(.search));
    }
    const clear_box = self.clearBounds(box);
    if (!clear_box.empty()) {
        const hot = !state.disabled and clear_box.contains(state.pointer);
        if (hot) try c.coat(ui.mid(clear_box, 19, 19), ui.alpha(colors.ink, 0.12), 10, 0.45);
        try c.icon(clear_box, .close, 12, if (hot) colors.ink else colors.muted);
    }
    self.field.placeholder = self.placeholder;
    try self.field.paintContent(c, self.editor(box), state);
}
