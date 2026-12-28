//! Small, per-window inputs for opaque backdrops. Only query Win32 on
//! placement or personalization changes. No wallpaper file or screen capture.
const win = @import("bindings");
const Appearance = @This();

accent: [3]f32 = .{ 0.26, 0.56, 0.84 },
offset: [2]f32 = .{ 0, 0 },
high_contrast: bool = false,

pub fn refresh(self: *Appearance) void {
    var argb: win.DWORD = 0;
    var solid: win.BOOL = 0;
    if (win.DwmGetColorizationColor(&argb, &solid) >= 0) {
        self.accent = .{ channel(argb >> 16), channel(argb >> 8), channel(argb) };
    }
    var contrast: win.HIGHCONTRASTW = .{ .cbSize = @sizeOf(win.HIGHCONTRASTW) };
    if (win.SystemParametersInfoW(win.SPI_GETHIGHCONTRAST, contrast.cbSize, &contrast, 0) != 0)
        self.high_contrast = (contrast.dwFlags & win.HCF_HIGHCONTRASTON) != 0;
}

fn channel(value: win.DWORD) f32 {
    return @as(f32, @floatFromInt(value & 255)) / 255;
}

/// How far the window centre is from the screen centre, in screen units.
/// Use signed coordinates so monitors to the left of the primary work too.
pub fn place(self: *Appearance, hwnd: win.HWND) void {
    if (win.IsIconic(hwnd) != 0) return;
    const monitor = win.MonitorFromWindow(hwnd, win.MONITOR_DEFAULTTONEAREST);
    var info: win.MONITORINFO = .{ .cbSize = @sizeOf(win.MONITORINFO) };
    var r: win.RECT = undefined;
    if (win.GetMonitorInfoW(monitor, &info) == 0 or win.GetWindowRect(hwnd, &r) == 0) return;
    const m = info.rcMonitor;
    self.offset = .{
        axis(r.left - m.left, r.right - m.right, m.right - m.left),
        axis(r.top - m.top, r.bottom - m.bottom, m.bottom - m.top),
    };
}

fn axis(first: i32, last: i32, span: i32) f32 {
    return @as(f32, @floatFromInt(first + last)) / (2 * @as(f32, @floatFromInt(@max(1, span))));
}
