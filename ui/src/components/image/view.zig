//! The host routes input to this view. Pan uses logical points, zoom uses
//! physical pixels per source pixel, so 100% remains 1:1 at any display DPI.
const translate = @import("../../messages.zig").tr;
const std = @import("std");
const layout = @import("../../layout.zig");
const ui = @import("../controls.zig");
const rect = ui.rect;
const Rect = layout.Rect;
const Point = layout.Point;
const Image = @import("bitmap.zig");
const Info = @import("../panel_info.zig");
const View = @This();
const zero = Point{ .x = 0, .y = 0 };

pub const Action = enum { fit, actual, zoom_in, zoom_out, toggle };
bounds: Rect = .{},
scale: f32 = 1,
zoom: f32 = 1,
fit_zoom: f32 = 1,
fitting: bool = true,
pan: Point = zero,
source: Point = zero,

pub fn layoutImage(self: *View, box: Rect, image: *const Image, scale: f32) void {
    self.bounds = box;
    self.scale = @max(0.01, scale);
    self.source = .{ .x = @floatFromInt(image.source_width), .y = @floatFromInt(image.source_height) };
    if (box.empty()) return;
    self.fit_zoom = @min(1, box.width * self.scale / self.source.x, box.height * self.scale / self.source.y);
    if (self.fitting) self.zoom = self.fit_zoom;
    self.clampPan();
}

fn center(self: *const View) Point {
    return .{ .x = self.bounds.x + self.bounds.width * 0.5, .y = self.bounds.y + self.bounds.height * 0.5 };
}

pub fn destination(self: *const View) Rect {
    const mid = self.center();
    const w = self.source.x * self.zoom / self.scale;
    const h = self.source.y * self.zoom / self.scale;
    return .{
        .x = @round((mid.x + self.pan.x - w * 0.5) * self.scale) / self.scale,
        .y = @round((mid.y + self.pan.y - h * 0.5) * self.scale) / self.scale,
        .width = w,
        .height = h,
    };
}

fn clampPan(self: *View) void {
    const dest = self.destination();
    const limit_x = @max(0, (dest.width - self.bounds.width) * 0.5);
    const limit_y = @max(0, (dest.height - self.bounds.height) * 0.5);
    self.pan.x = std.math.clamp(self.pan.x, -limit_x, limit_x);
    self.pan.y = std.math.clamp(self.pan.y, -limit_y, limit_y);
}

pub fn panBy(self: *View, dx: f32, dy: f32) void {
    self.pan.x += dx;
    self.pan.y += dy;
    self.clampPan();
}

pub fn zoomAt(self: *View, point: Point, steps: f32) void {
    if (steps == 0 or self.bounds.empty()) return;
    const mid = self.center();
    const next = std.math.clamp(self.zoom * @exp2(steps * 0.25), @min(self.fit_zoom, 0.05), 32);
    const ratio = next / self.zoom;
    self.pan.x = self.pan.x * ratio + (point.x - mid.x) * (1 - ratio);
    self.pan.y = self.pan.y * ratio + (point.y - mid.y) * (1 - ratio);
    self.fitting = false;
    self.zoom = next;
    self.clampPan();
}

pub fn activate(self: *View, action: Action) void {
    switch (action) {
        .zoom_in, .zoom_out => self.zoomAt(self.center(), if (action == .zoom_in) 1 else -1),
        .toggle => self.activate(if (self.fitting) .actual else .fit),
        .actual, .fit => {
            self.fitting = action == .fit;
            self.zoom = if (self.fitting) self.fit_zoom else 1;
            self.pan = zero;
        },
    }
}

/// Returns false for shortcuts the host should handle, including Back and Escape.
pub fn handleKey(self: *View, code: u16) bool {
    const api = @import("win").api;
    switch (code) {
        api.VK_LEFT => self.panBy(36, 0),
        api.VK_RIGHT => self.panBy(-36, 0),
        api.VK_UP => self.panBy(0, 36),
        api.VK_DOWN => self.panBy(0, -36),
        api.VK_HOME, '0' => self.activate(.fit),
        '1' => self.activate(.actual),
        api.VK_ADD, api.VK_OEM_PLUS => self.activate(.zoom_in),
        api.VK_SUBTRACT, api.VK_OEM_MINUS => self.activate(.zoom_out),
        else => return false,
    }
    return true;
}

pub fn paint(self: *View, c: anytype, box: Rect, image: *const Image, options: Image.PaintOptions) !void {
    self.layoutImage(box, image, c.scale);
    if (!box.empty()) try c.clipped(box).image(self.destination(), image, options);
}

pub fn ViewerActions(comptime A: type) type {
    return struct {
        canvas: A,
        map: *const fn (Action) A,
        back: ?A = null,
        /// Without a toggle, keep dimensions inline for standalone viewers.
        info: ?Info.Button(A) = null,
    };
}

/// Ready-to-use image inspector. Route wheel and drag events on the
/// canvas to zoomAt and panBy, and toolbar actions to activate.
pub fn paintViewer(self: *View, c: anytype, b: Rect, image: *const Image, actions: ViewerActions(@TypeOf(c).ActionType)) !void {
    if (b.empty()) return;
    const colors = c.colors();
    const bar = rect(b.x, b.y, b.width, @min(31, b.height));
    const parts = Info.split(rect(b.x, ui.bottom(bar), b.width, b.height - bar.height), if (actions.info) |info| info.open else false);
    const area = parts.body;
    try c.fill(b, c.tone(0x151517, 0xf1f2f4), 0);
    _ = try c.hit(area, actions.canvas, translate(.wheel_to_zoom_drag_to_pan_double_click));
    // An inactive workspace snapshot must not move an interactive viewport.
    var snapshot = self.*;
    const view = if (c.interactive) self else &snapshot;
    try view.paint(c, area, image, .{ .checker = if (c.list.theme == .light) .light else .dark });

    try c.fill(bar, c.tone(0x202023, 0xf9f9fb), 0);
    try c.hline(bar.x, ui.bottom(bar) - 1, bar.width, colors.line);
    var start = bar.x + 10;
    if (actions.back) |back| {
        try c.flatTool(rect(bar.x + 3, bar.y + 3, 24, 24), back, .left, translate(.back), false);
        start += 22;
    }
    const room = ui.right(bar) - start + 10;
    if (room < 28) return;
    var end = ui.right(bar) - 4;
    end -= 24;
    try c.flatTool(rect(end, bar.y + 3, 24, 24), actions.map(.fit), .focus, translate(.fit_to_window), view.fitting);
    if (room >= 70) {
        end -= 38;
        try c.textButton(rect(end, bar.y + 3, 36, 24), actions.map(.actual), .{
            .label = "1:1",
            .appearance = .flat,
            .style = .subtle,
        });
    }
    if (room >= (if (actions.info == null) @as(f32, 174) else 202)) {
        end -= 24;
        try c.flatTool(rect(end, bar.y + 3, 24, 24), actions.map(.zoom_in), .plus, translate(.zoom_in), false);
        end -= 49;
        try c.center(rect(end, bar.y, 49, 30), try c.format("{d}%", .{ui.index(view.zoom * 100 + 0.5)}), 11.5, colors.sub);
        end -= 24;
        try c.flatTool(rect(end, bar.y + 3, 24, 24), actions.map(.zoom_out), .minimize, translate(.zoom_out), false);
    }
    if (actions.info) |info| {
        if (end - start >= 20) try info.paint(c, rect(start - 5, bar.y + 3, 24, 24));
        if (parts.info == null) return;
    }
    if (parts.info != null or end > start + 82) {
        const size = try c.format("{d} × {d}", .{ image.source_width, image.source_height });
        const detail = if (image.width != image.source_width or image.height != image.source_height)
            try c.format("{s}   ·   {s} {d} × {d}", .{ size, translate(.preview), image.width, image.height })
        else if (image.frame_count > 1)
            try c.format("{s}   ·   {s} {d}", .{ size, translate(.images), image.frame_count })
        else
            size;
        if (parts.info) |r| {
            try Info.line(c, r, detail, "");
        } else try c.label(rect(start, bar.y, end - start - 4, 30), detail, 12, colors.sub);
    }
}

test "aspect fit, zoom about the pointer, clamped pan and 1:1 at high DPI" {
    const a = std.testing.allocator;
    var bitmap = try Image.fromRgba(a, 1, 1, "abcd");
    defer bitmap.deinit(a);
    bitmap.source_width = 800;
    bitmap.source_height = 400;
    var view: View = .{};
    const box = Rect{ .x = 10, .y = 20, .width = 200, .height = 150 };
    view.layoutImage(box, &bitmap, 2);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 45, .width = 200, .height = 100 }, view.destination());
    view.zoomAt(.{ .x = 160, .y = 95 }, 4);
    try std.testing.expectEqual(@as(f32, 1), view.zoom);
    try std.testing.expectEqual(@as(f32, -140), view.destination().x);
    view.panBy(400, 500);
    try std.testing.expectEqual(@as(f32, 10), view.destination().x);
    try std.testing.expectEqual(@as(f32, 20), view.destination().y);
    view.activate(.toggle);
    try std.testing.expect(view.fitting and view.zoom == 0.5);
    view.activate(.actual);
    try std.testing.expectEqual(@as(f32, 400), view.destination().width);
    view.layoutImage(.{}, &bitmap, 2);
    view.zoomAt(zero, 2);
    try std.testing.expect(view.zoom == 1);
}
