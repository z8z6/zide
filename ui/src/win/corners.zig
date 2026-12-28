//! Window shape belongs to the compositor. Vulkan keeps a rectangular client
//! area and the same swapchain extent on every version of Windows.
const std = @import("std");
const win = @import("bindings");
const Corners = @This();

manual: bool = false,
updating: bool = false,
applied: ?Shape = null,

/// Windows 11 handles maximized and snapped windows itself. A native region
/// would disable DWM rounding, so only use one when the attribute is rejected
/// and the application owns the whole frame.
pub fn configure(self: *Corners, hwnd: win.HWND, owns_frame: bool) void {
    const preference: win.DWORD = win.DWMWCP_ROUNDSMALL;
    const result = win.DwmSetWindowAttribute(hwnd, win.DWMWA_WINDOW_CORNER_PREFERENCE, &preference, @sizeOf(win.DWORD));
    self.manual = result < 0 and owns_frame;
    self.sync(hwnd);
}

pub fn sync(self: *Corners, hwnd: win.HWND) void {
    if ((!self.manual and self.applied == null) or self.updating or win.IsIconic(hwnd) != 0) return;
    var next: ?Shape = null;
    if (self.manual and win.IsZoomed(hwnd) == 0) {
        var rect: win.RECT = undefined;
        if (win.GetWindowRect(hwnd, &rect) == 0) return;
        next = Shape.forWindow(rect.right - rect.left, rect.bottom - rect.top, win.GetDpiForWindow(hwnd));
    }
    if (std.meta.eql(self.applied, next)) return;

    // SetWindowRgn can deliver another WM_WINDOWPOSCHANGED synchronously.
    self.updating = true;
    defer self.updating = false;
    const redraw = win.IsWindowVisible(hwnd);
    if (next) |shape| {
        const region = shape.create();
        if (region != null) {
            if (win.SetWindowRgn(hwnd, region, redraw) != 0) {
                // On success the OS owns the handle and frees the previous one.
                self.applied = shape;
                return;
            }
            _ = win.DeleteObject(region);
        }
    }
    // On maximize or allocation failure never leave a stale smaller mask.
    if (self.applied != null and win.SetWindowRgn(hwnd, null, redraw) != 0) self.applied = null;
}

const Shape = struct {
    width: i32,
    height: i32,
    diameter: i32,

    fn forWindow(width: i32, height: i32, dpi: u32) ?Shape {
        if (width < 4 or height < 4) return null;
        return .{ .width = width, .height = height, .diameter = @min(width, height, pixels(8, dpi)) };
    }

    fn create(self: Shape) win.HRGN {
        // GDI's rounded outline ends one pixel short of the supplied bounds.
        return win.CreateRoundRectRgn(0, 0, self.width + 1, self.height + 1, self.diameter, self.diameter);
    }
};

fn pixels(dip: u32, dpi: u32) i32 {
    const d: u64 = if (dpi == 0) 96 else dpi;
    return @intCast((dip * d + 95) / 96);
}

/// Extend the diagonal target along the edges of the arc. Keep its inward
/// depth unchanged so title-bar buttons and client controls remain clickable.
pub fn resizeHit(p: win.POINT, r: win.RECT, dpi: u32, tool: bool) ?win.LRESULT {
    const edge = pixels(if (tool) 8 else 5, dpi);
    const reach = pixels(12, dpi);
    const left = p.x < r.left + edge;
    const right = p.x >= r.right - edge;
    const top = p.y < r.top + edge;
    const bottom = p.y >= r.bottom - edge;
    if (!left and !right and !top and !bottom) return null;
    if (p.y < r.top + reach) {
        if (p.x < r.left + reach) return win.HTTOPLEFT;
        if (p.x >= r.right - reach) return win.HTTOPRIGHT;
    }
    if (p.y >= r.bottom - reach) {
        if (p.x < r.left + reach) return win.HTBOTTOMLEFT;
        if (p.x >= r.right - reach) return win.HTBOTTOMRIGHT;
    }
    if (left) return win.HTLEFT;
    if (right) return win.HTRIGHT;
    return if (top) win.HTTOP else win.HTBOTTOM;
}

test "rounded native region preserves all four straight edges at different monitor scales" {
    const t = std.testing;
    try t.expect(Shape.forWindow(0, 480, 96) == null);
    try t.expectEqual(8, Shape.forWindow(320, 180, 0).?.diameter);
    for ([_]u32{ 96, 144, 192 }) |dpi| {
        const shape = Shape.forWindow(320, 180, dpi).?;
        try t.expectEqual(@as(i32, @intCast(dpi / 12)), shape.diameter);
        const region = shape.create();
        try t.expect(region != null);
        defer _ = win.DeleteObject(region);
        var box: win.RECT = undefined;
        try t.expect(win.GetRgnBox(region, &box) != 0);
        try t.expectEqual(shape.width, box.right);
        try t.expectEqual(shape.height, box.bottom);
        try t.expect(win.PtInRegion(region, 0, 0) == 0);
        try t.expect(win.PtInRegion(region, 319, 179) == 0);
        try t.expect(win.PtInRegion(region, 0, 90) != 0);
        try t.expect(win.PtInRegion(region, 319, 90) != 0);
        try t.expect(win.PtInRegion(region, 160, 0) != 0);
        try t.expect(win.PtInRegion(region, 160, 179) != 0);
    }
}

test "native diagonal resize stays on the edge and ignores application zoom" {
    const t = std.testing;
    const bounds: win.RECT = .{ .left = 0, .top = 0, .right = 640, .bottom = 480 };
    try t.expectEqual(win.HTTOPLEFT, resizeHit(.{ .x = 9, .y = 3 }, bounds, 96, false).?);
    try t.expectEqual(win.HTTOPRIGHT, resizeHit(.{ .x = 638, .y = 14 }, bounds, 144, false).?);
    try t.expectEqual(win.HTBOTTOMLEFT, resizeHit(.{ .x = 18, .y = 474 }, bounds, 192, true).?);
    try t.expectEqual(win.HTBOTTOMRIGHT, resizeHit(.{ .x = 635, .y = 470 }, bounds, 96, true).?);
    try t.expectEqual(win.HTLEFT, resizeHit(.{ .x = 6, .y = 200 }, bounds, 144, false).?);
    try t.expectEqual(win.HTTOP, resizeHit(.{ .x = 160, .y = 1 }, bounds, 96, false).?);
    try t.expect(resizeHit(.{ .x = 5, .y = 5 }, bounds, 96, false) == null);
    try t.expect(resizeHit(.{ .x = 8, .y = 15 }, bounds, 144, false) == null);
    try t.expect(resizeHit(.{ .x = 25, .y = 17 }, bounds, 192, true) == null);
}
