const std = @import("std");
const ui = @import("controls.zig");

value: f32 = 0,
tint: ?ui.Color = null,
height: f32 = 5,

pub fn paint(self: @This(), c: anytype, bounds: ui.Rect) !void {
    if (bounds.empty()) return;
    const h = @min(@max(self.height, 1), bounds.height);
    const r = ui.mid(bounds, bounds.width, h);
    const fraction = if (std.math.isFinite(self.value)) std.math.clamp(self.value, 0, 1) else 0;
    const tint = self.tint orelse c.style(.progress).background;
    const rail = c.appearance().well(.rail, .{}, c.colors().edge);
    try ui.Surface.rail(c, r, fraction, rail, tint);
}
