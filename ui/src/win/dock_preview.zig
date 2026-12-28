//! A click-through, non-activating sheet for a drop outside our Vulkan surfaces.
//! DWM composites the real background. No desktop pixels enter the process.
const std = @import("std");
const win = @import("bindings");
const Window = @import("window.zig");
const Self = @This();
const class_name = std.unicode.utf8ToUtf16LeStringLiteral("ZideUIDockPreview");
const tint_alpha: u8 = 61; // 24% tint, matching the dock surface.

hwnd: win.HWND = null,
instance: win.HINSTANCE = null,
visible: bool = false,
acrylic: bool = false,
dark: ?bool = null,
high_contrast: bool = false,
bounds: ?win.RECT = null,

pub fn deinit(self: *Self) void {
    if (self.hwnd != null) _ = win.DestroyWindow(self.hwnd);
    if (self.instance != null) _ = win.UnregisterClassW(class_name, self.instance);
    self.* = .{};
}

pub fn hide(self: *Self) void {
    if (!self.visible) return;
    self.visible = false;
    _ = win.ShowWindow(self.hwnd, win.SW_HIDE);
}

/// The standard system backdrop goes solid on an inactive popup. Probe the
/// optional, tintable Win32 accent policy and keep a plain layered fallback.
/// It is absent from the Windows headers and must never be a static import.
fn enableAcrylic(hwnd: win.HWND, tint: win.COLORREF) bool {
    const Policy = extern struct {
        state: u32 = 4, // ACCENT_ENABLE_ACRYLICBLURBEHIND
        flags: u32 = 0,
        abgr: u32,
        animation: u32 = 0,
    };
    const Attribute = extern struct {
        kind: u32 = 19, // WCA_ACCENT_POLICY
        data: *const Policy,
        size: usize = @sizeOf(Policy),
    };
    const module = win.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("user32.dll")) orelse return false;
    const set: *const fn (win.HWND, *const Attribute) callconv(.winapi) win.BOOL =
        @ptrCast(win.GetProcAddress(module, "SetWindowCompositionAttribute") orelse return false);
    const policy = Policy{ .abgr = (@as(u32, tint_alpha) << 24) | tint };
    return set(hwnd, &.{ .data = &policy }) != 0;
}

fn create(self: *Self, source: *Window, x: i32, y: i32, dark: bool) bool {
    const wc = win.WNDCLASSEXW{
        .cbSize = @sizeOf(win.WNDCLASSEXW),
        .lpfnWndProc = procedure,
        .hInstance = source.instance,
        .lpszClassName = class_name,
    };
    if (win.RegisterClassExW(&wc) != 0) {
        self.instance = source.instance;
    } else if (win.GetLastError() != win.ERROR_CLASS_ALREADY_EXISTS) return false;
    const flags = win.WS_EX_TOOLWINDOW | win.WS_EX_NOACTIVATE | win.WS_EX_TRANSPARENT | win.WS_EX_TOPMOST;
    self.hwnd = win.CreateWindowExW(flags, class_name, null, win.WS_POPUP, x, y, 100, 80, null, null, source.instance, null) orelse return false;
    const shape: win.DWORD = win.DWMWCP_ROUND;
    _ = win.DwmSetWindowAttribute(self.hwnd, win.DWMWA_WINDOW_CORNER_PREFERENCE, &shape, @sizeOf(win.DWORD));
    self.high_contrast = source.appearance.high_contrast;
    self.dark = dark;
    const mode: win.BOOL = @intFromBool(dark);
    _ = win.DwmSetWindowAttribute(self.hwnd, win.DWMWA_USE_IMMERSIVE_DARK_MODE, &mode, @sizeOf(win.BOOL));
    const tint: win.COLORREF = if (dark) 0x5e5b59 else 0xdfd5d0;
    const margins = win.MARGINS{ .cxLeftWidth = -1, .cxRightWidth = -1, .cyTopHeight = -1, .cyBottomHeight = -1 };
    self.acrylic = !self.high_contrast and win.DwmExtendFrameIntoClientArea(self.hwnd, &margins) >= 0 and
        enableAcrylic(self.hwnd, tint);
    if (!self.acrylic) {
        // Older compositors still get a translucent, rounded placement guide.
        _ = win.DwmExtendFrameIntoClientArea(self.hwnd, &.{});
        _ = win.SetWindowLongPtrW(self.hwnd, win.GWLP_USERDATA, tint);
        _ = win.SetWindowLongPtrW(self.hwnd, win.GWL_EXSTYLE, flags | win.WS_EX_LAYERED);
        if (win.SetLayeredWindowAttributes(self.hwnd, 0, tint_alpha, win.LWA_ALPHA) == 0) {
            self.deinit();
            return false;
        }
    }
    return true;
}

fn pixels(value: f32, scale: f32) i32 {
    return @intFromFloat(@round(value * scale));
}

/// Origin is in virtual desktop pixels. Dimensions use the monitor's UI scale.
pub fn show(self: *Self, source: *Window, x: i32, y: i32, width: f32, height: f32, dark: bool) void {
    if (self.hwnd != null and (self.dark != dark or self.high_contrast != source.appearance.high_contrast)) self.deinit();
    if (self.hwnd == null and !self.create(source, x, y, dark)) return;
    // Moving to another display can update GetDpiForWindow synchronously.
    for (0..2) |_| {
        const dpi = win.GetDpiForWindow(self.hwnd);
        const scale = if (dpi == 0) source.logicalScale() else @as(f32, @floatFromInt(dpi)) / 96 * source.uiZoom();
        const box = Window.fitToMonitor(x, y, pixels(width, scale), pixels(height, scale));
        if (self.visible and self.bounds != null and std.meta.eql(box, self.bounds.?)) return;
        const w = box.right - box.left;
        const h = box.bottom - box.top;
        if (!self.acrylic and (self.bounds == null or self.bounds.?.right - self.bounds.?.left != w or self.bounds.?.bottom - self.bounds.?.top != h)) {
            const arc = pixels(16, scale);
            if (win.CreateRoundRectRgn(0, 0, w + 1, h + 1, arc, arc)) |region| {
                if (win.SetWindowRgn(self.hwnd, region, 1) == 0) _ = win.DeleteObject(region);
            }
        }
        if (win.SetWindowPos(self.hwnd, null, box.left, box.top, w, h, win.SWP_NOZORDER | win.SWP_NOACTIVATE | win.SWP_SHOWWINDOW) == 0) return self.hide();
        self.bounds = box;
        self.visible = true;
        if (win.GetDpiForWindow(self.hwnd) == dpi) break;
    }
}

fn procedure(hwnd: win.HWND, message: win.UINT, w: win.WPARAM, l: win.LPARAM) callconv(.winapi) win.LRESULT {
    switch (message) {
        win.WM_NCHITTEST => return win.HTTRANSPARENT,
        win.WM_MOUSEACTIVATE => return win.MA_NOACTIVATE,
        win.WM_ERASEBKGND => return 1,
        win.WM_PAINT => {
            var ps: win.PAINTSTRUCT = undefined;
            const dc = win.BeginPaint(hwnd, &ps) orelse return 0;
            defer _ = win.EndPaint(hwnd, &ps);
            // Black GDI pixels are transparent over the extended DWM frame.
            const tint: win.COLORREF = @intCast(win.GetWindowLongPtrW(hwnd, win.GWLP_USERDATA));
            if (win.CreateSolidBrush(tint)) |brush| {
                _ = win.FillRect(dc, &ps.rcPaint, brush);
                _ = win.DeleteObject(brush);
            }
            return 0;
        },
        else => return win.DefWindowProcW(hwnd, message, w, l),
    }
}
