//! A panel's content offset and draggable thumb share the same viewport.
const std = @import("std");
const ui = @import("interface.zig");
const rect = ui.rect;
const Scroll = @This();

horizontal: bool = false,
view: ui.Rect = .{},
offset: f32 = 0,
excess: f32 = 0,
grab: f32 = 0,
thumb: ui.Rect = .{},

pub fn wheel(self: *Scroll, delta: f32) void {
    self.offset = std.math.clamp(self.offset + delta * 54, 0, self.excess);
}
pub fn press(self: *Scroll, p: ui.Point) void {
    const t = self.orient(self.thumb);
    self.grab = if (self.thumb.contains(p)) self.coordinate(p) - t.y else t.height / 2;
    self.drag(p);
}
pub fn drag(self: *Scroll, p: ui.Point) void {
    const b = self.orient(self.view);
    const t = self.orient(self.thumb);
    self.offset = std.math.clamp((self.coordinate(p) - b.y - self.grab) / @max(1, b.height - t.height), 0, 1) * self.excess;
}
fn coordinate(self: *const Scroll, p: ui.Point) f32 {
    return if (self.horizontal) p.x else p.y;
}
// Work along the y axis, transposing only at the screen boundary.
fn orient(self: *const Scroll, b: ui.Rect) ui.Rect {
    return if (self.horizontal) rect(b.y, b.x, b.height, b.width) else b;
}
pub fn begin(self: *Scroll, c: ui.Canvas, action: ui.Action, bounds: ui.Rect, content: f32) !f32 {
    const b = self.orient(bounds);
    const max = @max(0, content - b.height);
    const offset = std.math.clamp(self.offset, 0, max);
    if (c.interactive) {
        self.view = bounds;
        self.excess = max;
        self.offset = offset;
    }
    if (max > 0 and !b.empty()) {
        const track = rect(ui.right(b) - 10, b.y, 10, b.height);
        const heat = try c.protectedHit(self.orient(track), action, "");
        const h = @min(b.height, @max(22, b.height * b.height / content));
        const thumb = self.orient(rect(track.x, b.y + (b.height - h) * offset / max, track.width, h));
        if (c.interactive) self.thumb = thumb;
        const held = ui.Action.same(action, c.controls.pressed);
        try c.fill(thumb.inset(2), c.scrollThumb(heat, held), 3);
    }
    return b.y - offset;
}
