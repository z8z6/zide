//! Optional metadata for compact panel toolbars. The host owns the open
//! state and receives actions in the same way as any other tool button.
const ui = @import("controls.zig");
const rect = ui.rect;

pub fn Button(comptime Action: type) type {
    return struct {
        action: Action,
        open: bool,
        tip: []const u8,
        warning: bool = false,

        pub fn paint(self: @This(), c: anytype, b: ui.Rect) !void {
            try c.flatTool(b, self.action, if (self.warning) .warning else .info, self.tip, self.open);
        }
    };
}

/// Keep a usable viewport even while the panel is resized to a single row.
pub const Area = struct {
    body: ui.Rect,
    info: ?ui.Rect = null,
};
pub fn split(b: ui.Rect, open: bool) Area {
    if (!open or b.height < 57) return .{ .body = b };
    const h = 27;
    return .{
        .info = rect(b.x, b.y, b.width, h),
        .body = rect(b.x, b.y + h, b.width, b.height - h),
    };
}

/// The full value remains available when a docked panel is too narrow.
pub fn line(c: anytype, b: ui.Rect, title: []const u8, detail: []const u8) !void {
    const colors = c.colors();
    try c.fill(b, ui.alpha(colors.sub, 0.047), 0);
    try c.hline(b.x, ui.bottom(b) - 1, b.width, colors.line);
    if (b.width < 24) return;
    const w = b.width - 20;
    const tw = if (detail.len == 0) w else @min(w * 0.56, @ceil(c.font(.ui, 12).width(title)) + 3);
    try c.fittedTitle(rect(b.x + 10, b.y, tw, b.height), title, 12, .ui, colors.ink);
    if (detail.len != 0 and w > tw + 20)
        try c.fittedTitle(rect(b.x + 21 + tw, b.y, w - tw - 11, b.height), detail, 11.5, .ui, colors.sub);
    _ = try c.hit(b, .block, if (detail.len == 0) title else try c.format("{s}   {s}", .{ title, detail }));
}
