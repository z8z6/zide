//! Last-resort startup card. When the renderer or a font failed to load,
//! the only dependencies here are the window system and a device context.
const std = @import("std");
const win = @import("bindings");
const Window = @import("window.zig");
const events = @import("events.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Card = @This();

pub const Labels = struct {
    title: [:0]const u16 = wide("Zide"),
    heading: []const u16 = wide("Zide 无法启动或继续渲染"),
    close: []const u16 = wide("关闭"),
};

labels: Labels,
detail: []const u16,
button: win.RECT = std.mem.zeroes(win.RECT),
hover: bool = false,
pressed: bool = false,

pub fn show(message: []const u8, labels: Labels) !void {
    var text: [1024]u16 = undefined;
    const len = try std.unicode.utf8ToUtf16Le(&text, message[0..@min(text.len, message.len)]);
    var card = Card{ .labels = labels, .detail = text[0..len] };
    var window = try Window.init(labels.title, 464, 206);
    defer window.deinit();
    _ = win.SetWindowLongPtrW(window.hwnd, win.GWL_STYLE, win.WS_POPUP);
    window.popup = .dialog;
    window.custom_frame = true;
    window.title_height = 46;
    window.drag_right = 464;
    const w = win.MulDiv(464, @intCast(window.dpi()), 96);
    const h = win.MulDiv(206, @intCast(window.dpi()), 96);
    window.place(@divTrunc(win.GetSystemMetrics(win.SM_CXSCREEN) - w, 2), @divTrunc(win.GetSystemMetrics(win.SM_CYSCREEN) - h, 2), w, h);
    try window.run(&card, onEvent);
}

fn inside(self: *const Card, m: events.MouseState) bool {
    const b = self.button;
    return m.position.x >= b.left and m.position.x < b.right and m.position.y >= b.top and m.position.y < b.bottom;
}

fn onEvent(ctx: *anyopaque, window: *Window, event: events.Event) !events.Action {
    const self: *Card = @ptrCast(@alignCast(ctx));
    switch (event) {
        .redraw => {
            try self.paint(window);
            if (@hasDecl(@import("root"), "failureFrame")) try @import("root").failureFrame(window);
            return .keep_open;
        },
        .close_requested => return .close,
        .key => |k| if (k.action == .press and (k.virtual_key == win.VK_ESCAPE or k.virtual_key == win.VK_RETURN or k.virtual_key == win.VK_SPACE)) return .close,
        .mouse_move => |m| {
            self.hover = self.inside(m);
            window.cursor = if (self.hover) .hand else .arrow;
        },
        .pointer_left => self.hover = false,
        .capture_lost => self.pressed = false,
        .mouse_button => |btn| if (btn.button == .left) {
            if (btn.pressed) {
                self.pressed = self.inside(btn.mouse);
                if (self.pressed) _ = window.capturePointer();
            } else {
                const clicked = self.pressed and self.inside(btn.mouse);
                self.pressed = false;
                window.releasePointer();
                if (clicked) return .close;
            }
        },
        else => return .keep_open,
    }
    window.requestRedraw();
    return .keep_open;
}

fn fill(dc: win.HDC, box: win.RECT, bgr: u32) void {
    const brush = win.CreateSolidBrush(bgr) orelse return;
    defer _ = win.DeleteObject(brush);
    _ = win.FillRect(dc, &box, brush);
}

fn label(dc: win.HDC, bounds: win.RECT, text: []const u16, size: i32, bgr: u32, flags: u32) void {
    var box = bounds;
    const font = win.CreateFontW(-size, 0, 0, 0, win.FW_NORMAL, 0, 0, 0, win.DEFAULT_CHARSET, 0, 0, win.CLEARTYPE_QUALITY, 0, wide("Microsoft YaHei UI"));
    defer if (font != null) {
        _ = win.DeleteObject(font);
    };
    const previous = if (font != null) win.SelectObject(dc, font) else null;
    defer if (previous != null) {
        _ = win.SelectObject(dc, previous);
    };
    _ = win.SetTextColor(dc, bgr);
    _ = win.DrawTextW(dc, text.ptr, @intCast(text.len), &box, flags | win.DT_NOPREFIX);
}

fn paint(self: *Card, window: *Window) !void {
    const dc = win.GetDC(window.hwnd) orelse return error.NoDeviceContext;
    defer _ = win.ReleaseDC(window.hwnd, dc);
    var b: win.RECT = undefined;
    if (win.GetClientRect(window.hwnd, &b) == 0) return error.WindowFailed;
    const unit = @as(i32, @intCast(window.dpi()));
    const x = win.MulDiv(20, unit, 96);
    const y = b.bottom - win.MulDiv(62, unit, 96);
    fill(dc, b, 0x292624);
    _ = win.SetBkMode(dc, win.TRANSPARENT);
    label(dc, .{ .left = x, .top = x, .right = b.right - x, .bottom = 3 * x }, self.labels.heading, win.MulDiv(17, unit, 96), 0x9393ff, win.DT_SINGLELINE);
    label(dc, .{ .left = x, .top = 3 * x, .right = b.right - x, .bottom = y - 6 }, self.detail, win.MulDiv(13, unit, 96), 0xe8e6e5, win.DT_WORDBREAK | win.DT_END_ELLIPSIS);
    fill(dc, .{ .left = 0, .top = y, .right = b.right, .bottom = y + 1 }, 0x474442);
    self.button = .{ .left = b.right - 6 * x, .top = y + win.MulDiv(14, unit, 96), .right = b.right - x, .bottom = b.bottom - win.MulDiv(14, unit, 96) };
    fill(dc, self.button, if (self.pressed) 0x95501d else if (self.hover) 0xce7927 else 0xb66617);
    label(dc, self.button, self.labels.close, win.MulDiv(13, unit, 96), 0xffffff, win.DT_CENTER | win.DT_VCENTER | win.DT_SINGLELINE);
}
