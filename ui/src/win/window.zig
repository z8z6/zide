//! 封装了 win32 的窗口操作

const std = @import("std");
const win = @import("bindings");
const events = @import("events.zig");
const input = @import("input.zig");
const Corners = @import("corners.zig");
const win32Error = @import("diagnostics.zig").win32Error;

const Window = @This();
const Ime = @import("ime.zig");
pub const TextTarget = Ime.Target;
pub const Preedit = Ime.Preedit;
const class_name = std.unicode.utf8ToUtf16LeStringLiteral("ZideUIWindow");
const Event = events.Event;
const Size = events.Size;

pub const Handler = *const fn (context: *anyopaque, window: *Window, event: Event) anyerror!events.Action;
pub const IdleHandler = *const fn (context: *anyopaque) void;

const Listener = struct {
    context: *anyopaque,
    handler: Handler,
};

instance: win.HINSTANCE,
hwnd: win.HWND,
/// Application lifetime, DPI and error propagation. Tool windows deliberately
/// have no Win32 owner so that the main window can cover them.
owner: ?*Window = null,
listener: ?Listener = null,
event_error: ?anyerror = null,
stopping: bool = false,
painting: bool = false,
text_decoder: input.TextDecoder = .{},
ime: Ime = .{},
tracking_pointer: bool = false,
tracking_caption: bool = false,
custom_frame: bool = false,
popup: ?Popup = null,
corners: Corners = .{},
appearance: @import("appearance.zig") = .{},
/// Optional nonrectangular caption, in logical units. Resize borders win.
caption_hit: ?struct {
    context: *const anyopaque,
    contains: *const fn (*const anyopaque, f32, f32) bool,
} = null,
drag_left: f32 = 0,
drag_right: f32 = 0,
title_height: f32 = 0,
brand_width: f32 = 100,
/// Multiplier for the application's logical UI units, independent of monitor DPI.
/// Owned windows use their owner's setting, with their own monitor's DPI.
ui_zoom: f32 = 1,
cursor: enum(u16) { arrow = 32512, text = 32513, horizontal = 32644, vertical = 32645, hand = 32649, diagonal = 32642, move = 32646 } = .arrow,

// MAKEINTRESOURCE carries an integer, including odd values such as
// IDC_IBEAM. LoadCursorA accepts byte-aligned resource identifiers. No string
// is passed here, so A and W look up exactly the same system cursor.
fn systemCursor(id: u16) win.HCURSOR {
    return win.LoadCursorA(null, @ptrFromInt(id));
}

/// A modifier key can change a stationary pointer's shape. Windows will not
/// send another WM_SETCURSOR until the mouse moves.
pub fn setCursor(self: *Window, shape: @FieldType(Window, "cursor")) void {
    if (self.cursor == shape) return;
    self.cursor = shape;
    if (win.GetCapture() == self.hwnd) {
        _ = win.SetCursor(systemCursor(@backingInt(shape)));
        return;
    }
    if (!self.tracking_pointer or self.tracking_caption) return;
    var p: win.POINT = undefined;
    if (win.GetCursorPos(&p) != 0 and win.WindowFromPoint(p) == self.hwnd)
        _ = win.SetCursor(systemCursor(@backingInt(shape)));
}

// 需要注意 win32 的字符串的 UTF-16
pub fn init(title: [:0]const u16, width: i32, height: i32) !Window {
    return initWithIcon(title, width, height, null);
}

// LoadImageA returns different opaque handle types depending on its third
// argument. Declare the IMAGE_ICON form directly. Win32 handle values need
// not have the alignment of the C header's dummy HICON__ structure.
const IconLoader = struct {
    extern "user32" fn LoadImageA(instance: win.HINSTANCE, name: [*]const u8, kind: u32, width: c_int, height: c_int, flags: u32) callconv(.winapi) win.HICON;
};

// The module owns LR_SHARED icons for the process lifetime.
fn loadClassIcon(instance: win.HINSTANCE, resource: ?u16, small: bool) !win.HICON {
    const id = resource orelse return null;
    if (id == 0) return error.InvalidIconResource;
    const width = win.GetSystemMetrics(if (small) win.SM_CXSMICON else win.SM_CXICON);
    const height = win.GetSystemMetrics(if (small) win.SM_CYSMICON else win.SM_CYICON);
    return IconLoader.LoadImageA(instance, @ptrFromInt(id), win.IMAGE_ICON, width, height, win.LR_SHARED) orelse
        return win32Error("LoadImageA");
}

/// Pass an optional ICON resource ID from the host executable. All owned
/// tool windows use the same registered class.
pub fn initWithIcon(title: [:0]const u16, width: i32, height: i32, icon_resource: ?u16) !Window {
    const instance = win.GetModuleHandleW(null) orelse return win32Error("GetModuleHandleW");
    const window_class: win.WNDCLASSEXW = .{
        .cbSize = @sizeOf(win.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = windowProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = try loadClassIcon(instance, icon_resource, false),
        .hIconSm = try loadClassIcon(instance, icon_resource, true),
        .hCursor = systemCursor(32512), // IDC_ARROW
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = class_name,
    };
    if (win.RegisterClassExW(&window_class) == 0) return win32Error("RegisterClassExW");
    errdefer _ = win.UnregisterClassW(class_name, instance);

    const system_dpi: c_int = @intCast(win.GetDpiForSystem());
    var area: win.RECT = undefined;
    const has_area = win.SystemParametersInfoW(win.SPI_GETWORKAREA, 0, &area, 0) != 0;
    const w = win.MulDiv(width, system_dpi, 96);
    const h = win.MulDiv(height, system_dpi, 96);
    const hwnd = win.CreateWindowExW(
        0,
        class_name,
        title.ptr,
        win.WS_OVERLAPPEDWINDOW,
        win.CW_USEDEFAULT,
        win.CW_USEDEFAULT,
        if (has_area) @min(w, area.right - area.left - 36) else w,
        if (has_area) @min(h, area.bottom - area.top - 36) else h,
        null,
        null,
        instance,
        null,
    ) orelse return win32Error("CreateWindowExW");

    return .{ .instance = instance, .hwnd = hwnd };
}

/// Normal top-level windows participate in task switching, including after
/// being covered or minimized. Popups keep their Win32 owners separately.
pub fn initTool(owner: *Window, title: [:0]const u16, x: i32, y: i32, width: i32, height: i32) !Window {
    const hwnd = win.CreateWindowExW(0, class_name, title.ptr, win.WS_OVERLAPPEDWINDOW, x, y, width, height, null, null, owner.instance, null) orelse return win32Error("CreateWindowExW (tool)");
    return .{ .instance = owner.instance, .hwnd = hwnd, .owner = owner, .custom_frame = true, .brand_width = 0 };
}

pub const Popup = enum { notification, dialog };

/// Owned popups have a separate HWND and no taskbar button. Notifications
/// must not interrupt typing, even when the user clicks their close button.
pub fn initPopup(owner: *Window, title: [:0]const u16, kind: Popup, x: i32, y: i32) !Window {
    var flags: win.DWORD = win.WS_EX_TOOLWINDOW;
    if (kind == .notification) flags |= win.WS_EX_NOACTIVATE;
    const hwnd = win.CreateWindowExW(flags, class_name, title.ptr, win.WS_POPUP, x, y, 320, 96, owner.hwnd, null, owner.instance, null) orelse return win32Error("CreateWindowExW (popup)");
    return .{ .instance = owner.instance, .hwnd = hwnd, .owner = owner, .popup = kind, .custom_frame = kind == .dialog, .brand_width = 0 };
}

/// Native docking previews and actual viewports must agree near monitor edges.
pub fn fitToMonitor(x: i32, y: i32, width: i32, height: i32) win.RECT {
    var area: win.MONITORINFO = .{ .cbSize = @sizeOf(win.MONITORINFO) };
    const pt = win.POINT{ .x = x + 32, .y = y + 16 };
    const monitor = win.MonitorFromPoint(pt, win.MONITOR_DEFAULTTONEAREST);
    if (win.GetMonitorInfoW(monitor, &area) == 0) return .{ .left = x, .top = y, .right = x + width, .bottom = y + height };
    const work = area.rcWork;
    const w = @min(width, work.right - work.left);
    const h = @min(height, work.bottom - work.top);
    const left = std.math.clamp(x, work.left, work.right - w);
    const top = std.math.clamp(y, work.top, work.bottom - h);
    return .{ .left = left, .top = top, .right = left + w, .bottom = top + h };
}

pub fn place(self: *Window, x: i32, y: i32, width: i32, height: i32) void {
    const r = fitToMonitor(x, y, width, height);
    _ = win.SetWindowPos(self.hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, win.SWP_NOACTIVATE | win.SWP_NOZORDER);
}

pub fn deinit(self: *Window) void {
    self.ime.finish();
    self.ime.release();
    self.listener = null;
    if (win.IsWindow(self.hwnd) != 0) {
        _ = win.SetWindowLongPtrW(self.hwnd, win.GWLP_USERDATA, 0);
        _ = win.DestroyWindow(self.hwnd);
    }
    if (self.owner == null) _ = win.UnregisterClassW(class_name, self.instance);
}

// Keep this Window at a stable address from run through deinit. Win32 stores its
// address in the HWND and invokes the handler on the message-pump thread.
pub fn show(self: *Window, context: *anyopaque, handler: Handler) !void {
    win.SetLastError(0);
    const previous = win.SetWindowLongPtrW(self.hwnd, win.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
    if (previous == 0 and win.GetLastError() != 0) return win32Error("SetWindowLongPtrW");

    self.appearance.refresh();
    self.appearance.place(self.hwnd);
    self.listener = .{ .context = context, .handler = handler };
    self.event_error = null;
    self.stopping = false;
    self.text_decoder = .{};
    if (self.custom_frame) _ = win.SetWindowPos(self.hwnd, null, 0, 0, 0, 0, win.SWP_NOACTIVATE | win.SWP_NOZORDER | win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_FRAMECHANGED);
    self.corners.configure(self.hwnd, self.custom_frame or self.popup != null);
    _ = win.ShowWindow(self.hwnd, if (self.owner == null) win.SW_SHOWDEFAULT else if (self.popup == .notification) win.SW_SHOWNOACTIVATE else win.SW_SHOW);
    _ = win.UpdateWindow(self.hwnd);
}

pub fn run(self: *Window, context: *anyopaque, handler: Handler) !void {
    return self.runWithIdle(context, handler, null);
}

/// Let applications invalidate animated windows after pending input, paints
/// and timers have drained. GetMessage still blocks when no frame is needed.
pub fn runWithIdle(self: *Window, context: *anyopaque, handler: Handler, idle: ?IdleHandler) !void {
    try self.show(context, handler);
    defer self.listener = null;
    var message: win.MSG = undefined;
    while (true) {
        if (idle) |on_idle| {
            if (!self.stopping and win.PeekMessageW(&message, null, 0, 0, win.PM_NOREMOVE) == 0) on_idle(context);
        }
        switch (win.GetMessageW(&message, null, 0, 0)) {
            -1 => return win32Error("GetMessageW"),
            0 => {
                if (self.event_error) |err| return err;
                return;
            },
            else => {
                _ = win.TranslateMessage(&message);
                _ = win.DispatchMessageW(&message);
            },
        }
    }
}

/// Dispatch paints for the whole thread while the owner is disabled. A
/// dialog closes its own loop only. Preserve an outer quit request.
pub fn runDialog(self: *Window, context: *anyopaque, handler: Handler) !void {
    std.debug.assert(self.popup == .dialog and self.owner != null);
    const owner = self.owner.?.hwnd;
    const restore = win.IsWindowEnabled(owner) != 0;
    if (restore) _ = win.EnableWindow(owner, 0);
    defer {
        // Hiding the active popup while its owner is disabled lets Windows
        // activate a different application. Hand off within this thread first.
        if (restore and win.IsWindow(owner) != 0) {
            _ = win.EnableWindow(owner, 1);
            if (win.GetActiveWindow() == self.hwnd) {
                _ = win.SetActiveWindow(owner);
                _ = win.SetFocus(owner);
            }
        }
        if (win.IsWindowVisible(self.hwnd) != 0) _ = win.ShowWindow(self.hwnd, win.SW_HIDE);
    }
    try self.show(context, handler);
    defer self.listener = null;
    var message: win.MSG = undefined;
    while (!self.stopping) {
        switch (win.GetMessageW(&message, null, 0, 0)) {
            -1 => return win32Error("GetMessageW (dialog)"),
            0 => {
                win.PostQuitMessage(@truncate(@as(isize, @bitCast(message.wParam))));
                return;
            },
            else => {
                _ = win.TranslateMessage(&message);
                _ = win.DispatchMessageW(&message);
            },
        }
    }
    if (self.event_error) |err| return err;
}

pub fn requestRedraw(self: *Window) void {
    _ = win.InvalidateRect(self.hwnd, null, 0);
}

pub fn startTimer(self: *Window, id: usize, interval_ms: u32) !void {
    if (win.SetTimer(self.hwnd, id, interval_ms, null) == 0) return win32Error("SetTimer");
}

pub fn stopTimer(self: *Window, id: usize) void {
    _ = win.KillTimer(self.hwnd, id);
}

pub fn capturePointer(self: *Window) bool {
    _ = win.SetCapture(self.hwnd);
    return win.GetCapture() == self.hwnd;
}

pub fn releasePointer(self: *Window) void {
    if (win.GetCapture() == self.hwnd) _ = win.ReleaseCapture();
}

pub fn uiZoom(self: *const Window) f32 {
    if (self.owner) |owner| return owner.uiZoom();
    return if (self.ui_zoom > 0 and std.math.isFinite(self.ui_zoom)) self.ui_zoom else 1;
}

pub fn logicalScale(self: *const Window) f32 {
    return @as(f32, @floatFromInt(self.dpi())) / 96 * self.uiZoom();
}

/// Client pixels, independent of the window's desktop position.
pub fn setTextCaret(self: *Window, area: ?win.RECT) void {
    self.ime.update(self.hwnd, area);
}

pub fn dpi(self: *const Window) u32 {
    const native_dpi = win.GetDpiForWindow(self.hwnd);
    return if (native_dpi == 0) 96 else native_dpi;
}

pub fn maximized(self: *const Window) bool {
    return win.IsZoomed(self.hwnd) != 0;
}

pub fn toggleMaximize(self: *Window) void {
    _ = win.ShowWindow(self.hwnd, if (self.maximized()) win.SW_RESTORE else win.SW_MAXIMIZE);
}

pub fn activate(self: *Window) void {
    if (win.IsIconic(self.hwnd) != 0) _ = win.ShowWindow(self.hwnd, win.SW_RESTORE);
    _ = win.SetForegroundWindow(self.hwnd);
}

pub fn topmost(self: *const Window) bool {
    return win.GetWindowLongPtrW(self.hwnd, win.GWL_EXSTYLE) & win.WS_EX_TOPMOST != 0;
}

pub fn setTopmost(self: *Window, enabled: bool) !void {
    // HWND_TOPMOST and HWND_NOTOPMOST are unaligned pseudo-handles.
    const Order = struct {
        extern "user32" fn SetWindowPos(hwnd: win.HWND, after: isize, x: i32, y: i32, w: i32, h: i32, flags: u32) callconv(.winapi) i32;
    };
    const flags = win.SWP_NOACTIVATE | win.SWP_NOMOVE | win.SWP_NOSIZE;
    if (Order.SetWindowPos(self.hwnd, if (enabled) -1 else -2, 0, 0, 0, 0, flags) == 0) return win32Error("SetWindowPos (topmost)");
}

fn hitFrame(self: *Window, lparam: win.LPARAM) win.LRESULT {
    const pos: usize = @bitCast(lparam);
    var p: win.POINT = .{ .x = @as(i16, @bitCast(@as(u16, @truncate(pos)))), .y = @as(i16, @bitCast(@as(u16, @truncate(pos >> 16)))) };
    var r: win.RECT = undefined;
    if (win.ScreenToClient(self.hwnd, &p) == 0 or win.GetClientRect(self.hwnd, &r) == 0) return win.HTCLIENT;
    const native_dpi = self.dpi();
    if (self.popup == null and !self.maximized()) {
        if (Corners.resizeHit(p, r, native_dpi, self.owner != null)) |hit| return hit;
    }
    // Keep the OS resize border in native DPI units. Caption coordinates come from the canvas.
    const logical = @as(f32, @floatFromInt(native_dpi)) / 96 * self.uiZoom();
    const x = @as(f32, @floatFromInt(p.x)) / logical;
    const y = @as(f32, @floatFromInt(p.y)) / logical;
    if (self.caption_hit) |test_area| return if (test_area.contains(test_area.context, x, y)) win.HTCAPTION else win.HTCLIENT;
    if (y < self.title_height and ((x >= self.drag_left and x < self.drag_right) or x < self.brand_width or y < 6)) return win.HTCAPTION;
    return win.HTCLIENT;
}

fn windowProc(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) callconv(.winapi) win.LRESULT {
    const data = win.GetWindowLongPtrW(hwnd, win.GWLP_USERDATA);
    if (data == 0) return win.DefWindowProcW(hwnd, message, wparam, lparam);
    const self: *Window = @ptrFromInt(@as(usize, @bitCast(data)));

    if (self.popup == .notification and message == win.WM_MOUSEACTIVATE) return win.MA_NOACTIVATE;
    if (self.custom_frame) switch (message) {
        win.WM_NCCALCSIZE => if (wparam != 0) {
            if (self.maximized()) {
                // A maximized overlapped window extends beyond the display by its resize border.
                const rect: *win.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                const monitor = win.MonitorFromRect(rect, win.MONITOR_DEFAULTTONEAREST);
                var info: win.MONITORINFO = .{ .cbSize = @sizeOf(win.MONITORINFO) };
                if (win.GetMonitorInfoW(monitor, &info) != 0) rect.* = info.rcWork;
            }
            return 0;
        },
        win.WM_NCHITTEST => return self.hitFrame(lparam),
        // A native drag zone receives nonclient mouse messages even when
        // the rest of the window is completely custom-drawn.
        win.WM_NCMOUSEMOVE => {
            if (!self.tracking_caption) {
                var tracking = win.TRACKMOUSEEVENT{ .cbSize = @sizeOf(win.TRACKMOUSEEVENT), .dwFlags = win.TME_LEAVE | win.TME_NONCLIENT, .hwndTrack = hwnd };
                self.tracking_caption = win.TrackMouseEvent(&tracking) != 0;
            }
            if (input.captionMove(hwnd, lparam)) |e| self.emit(e);
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        win.WM_NCMOUSELEAVE => {
            self.tracking_caption = false;
            self.pointerLeave();
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        win.WM_GETMINMAXINFO => {
            const info: *win.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const d: c_int = @intCast(self.dpi());
            info.ptMinTrackSize = .{ .x = win.MulDiv(if (self.owner == null) 410 else 260, d, 96), .y = win.MulDiv(if (self.owner == null) 260 else 165, d, 96) };
            return 0;
        },
        win.WM_SETCURSOR => switch (@as(usize, @bitCast(lparam)) & 0xffff) {
            win.HTCAPTION, win.HTCLIENT => |hit| {
                const shape: @TypeOf(self.cursor) = if (hit == win.HTCAPTION) .arrow else self.cursor;
                _ = win.SetCursor(systemCursor(@backingInt(shape)));
                return win.TRUE;
            },
            else => {},
        },
        else => {},
    };
    switch (message) {
        win.WM_PAINT => self.paint() catch |err| self.stop(err),
        win.WM_SIZE => {
            if (wparam != win.SIZE_MINIMIZED) self.corners.sync(hwnd);
            self.appearance.place(hwnd);
            self.resize(wparam == win.SIZE_MINIMIZED) catch |err| self.stop(err);
        },
        win.WM_MOVE, win.WM_DISPLAYCHANGE => {
            self.appearance.place(hwnd);
            self.requestRedraw();
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        win.WM_DWMCOLORIZATIONCOLORCHANGED, win.WM_SETTINGCHANGE, win.WM_THEMECHANGED, win.WM_DWMCOMPOSITIONCHANGED => {
            if (message == win.WM_THEMECHANGED or message == win.WM_DWMCOMPOSITIONCHANGED)
                self.corners.configure(hwnd, self.custom_frame or self.popup != null);
            self.appearance.refresh();
            self.requestRedraw();
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        win.WM_DPICHANGED => self.applyDpiChange(lparam) catch |err| self.stop(err),
        win.WM_CLOSE => self.emit(.close_requested),
        win.WM_SETFOCUS => {
            self.ime.refresh(hwnd);
            self.emit(.focus_gained);
        },
        win.WM_DESTROY => {
            self.ime.finish();
            self.ime.release();
            if (self.listener != null) self.stop(null);
        },
        win.WM_INPUTLANGCHANGE, win.WM_IME_SETCONTEXT => {
            if (message == win.WM_INPUTLANGCHANGE) self.ime.finish();
            // Windows still owns the candidate list. Suppress only its
            // composition window for editors that paint the preedit.
            const param = if (message == win.WM_IME_SETCONTEXT and self.ime.target != null)
                lparam & ~@as(win.LPARAM, win.ISC_SHOWUICOMPOSITIONWINDOW)
            else
                lparam;
            const result = win.DefWindowProcW(hwnd, message, wparam, param);
            if (message == win.WM_INPUTLANGCHANGE or wparam != 0) self.ime.refresh(hwnd);
            return result;
        },
        win.WM_IME_NOTIFY => {
            if (wparam == win.IMN_OPENCANDIDATE) self.ime.refresh(hwnd);
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        win.WM_IME_STARTCOMPOSITION => {
            self.emit(.ime_begin);
            self.ime.refresh(hwnd);
            if (!self.ime.active) return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        win.WM_IME_COMPOSITION => {
            if (!self.ime.active) return win.DefWindowProcW(hwnd, message, wparam, lparam);
            const allocator = self.ime.allocator;
            var committed: Ime.Text = .{};
            defer committed.clear(allocator);
            const result = self.ime.readComposition(hwnd, @bitCast(lparam), &committed) catch {
                // Preserve the IME's own commit path if no context is available.
                self.ime.finish();
                self.requestRedraw();
                return win.DefWindowProcW(hwnd, message, wparam, lparam);
            };
            if (result.len != 0) self.emit(.{ .ime_commit = result });
            self.requestRedraw();
        },
        win.WM_IME_ENDCOMPOSITION => {
            if (!self.ime.active) return win.DefWindowProcW(hwnd, message, wparam, lparam);
            self.ime.finish();
            self.requestRedraw();
        },
        win.WM_KEYDOWN, win.WM_KEYUP => {
            if (self.ime.active) {
                if (message == win.WM_KEYDOWN) switch (wparam) {
                    win.VK_RETURN => self.ime.complete(hwnd),
                    win.VK_ESCAPE => {
                        self.ime.cancel(hwnd);
                        self.requestRedraw();
                    },
                    else => {},
                };
                return 0;
            }
            self.emit(input.keyEvent(message, wparam, lparam));
        },
        win.WM_SYSKEYDOWN, win.WM_SYSKEYUP => {
            self.emit(input.keyEvent(message, wparam, lparam));
            // The custom frame has no native menu bar. Forward Alt to the
            // editor but don't let DefWindowProc enter menu mode on release.
            // Other system keys (including Alt+Space and Alt+F4) stay native.
            if (self.custom_frame and wparam == win.VK_MENU) return 0;
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        // Both messages deliver UTF-16 units to this Unicode window. Consume
        // IME commits here so DefWindowProc cannot repost them as WM_CHAR.
        win.WM_CHAR, win.WM_IME_CHAR => if (self.text_decoder.pushUtf16(wparam, lparam)) |event| self.emit(event),
        win.WM_UNICHAR => {
            if (wparam == win.UNICODE_NOCHAR) return win.TRUE;
            if (self.text_decoder.pushUnicode(wparam, lparam)) |event| self.emit(event);
        },
        win.WM_KILLFOCUS => {
            self.ime.cancel(hwnd);
            self.ime.release();
            self.text_decoder = .{};
            self.emit(.focus_lost);
            return win.DefWindowProcW(hwnd, message, wparam, lparam);
        },
        win.WM_MOUSEMOVE => {
            if (!self.tracking_pointer) {
                var tracking: win.TRACKMOUSEEVENT = .{
                    .cbSize = @sizeOf(win.TRACKMOUSEEVENT),
                    .dwFlags = win.TME_LEAVE,
                    .hwndTrack = hwnd,
                };
                self.tracking_pointer = win.TrackMouseEvent(&tracking) != 0;
            }
            self.emit(input.mouseMove(wparam, lparam));
        },
        win.WM_MOUSELEAVE => {
            self.tracking_pointer = false;
            self.pointerLeave();
        },
        win.WM_CAPTURECHANGED => self.emit(.capture_lost),
        win.WM_TIMER => self.emit(.{ .timer = wparam }),
        win.WM_LBUTTONDOWN, win.WM_LBUTTONUP => self.emit(input.mouseButton(.left, message == win.WM_LBUTTONDOWN, wparam, lparam)),
        win.WM_RBUTTONDOWN, win.WM_RBUTTONUP => self.emit(input.mouseButton(.right, message == win.WM_RBUTTONDOWN, wparam, lparam)),
        win.WM_MBUTTONDOWN, win.WM_MBUTTONUP => self.emit(input.mouseButton(.middle, message == win.WM_MBUTTONDOWN, wparam, lparam)),
        win.WM_XBUTTONDOWN, win.WM_XBUTTONUP => {
            const event = input.mouseExtraButton(message == win.WM_XBUTTONDOWN, wparam, lparam) orelse
                return win.DefWindowProcW(hwnd, message, wparam, lparam);
            self.emit(event);
            return win.TRUE;
        },
        win.WM_MOUSEWHEEL, win.WM_MOUSEHWHEEL => {
            if (input.mouseWheel(hwnd, message, wparam, lparam)) |event| self.emit(event) else |err| self.stop(err);
        },
        else => return win.DefWindowProcW(hwnd, message, wparam, lparam),
    }
    return 0;
}

fn pointerLeave(self: *Window) void {
    // A delayed leave for the client area may arrive after the first
    // caption move or vice versa. Never clear that newer hover.
    var point: win.POINT = undefined;
    if (self.custom_frame and win.GetCursorPos(&point) != 0 and win.WindowFromPoint(point) == self.hwnd) return;
    self.emit(.pointer_left);
}

fn applyDpiChange(self: *Window, lparam: win.LPARAM) !void {
    const bounds: *const win.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
    if (win.SetWindowPos(
        self.hwnd,
        null,
        bounds.left,
        bounds.top,
        bounds.right - bounds.left,
        bounds.bottom - bounds.top,
        win.SWP_NOZORDER | win.SWP_NOACTIVATE,
    ) == 0) return win32Error("SetWindowPos (DPI change)");
    self.corners.sync(self.hwnd);
    self.requestRedraw();
}

fn resize(self: *Window, minimized: bool) !void {
    if (self.listener == null or self.stopping) return;
    const size = if (minimized) Size{ .width = 0, .height = 0 } else try self.clientSize();
    self.emit(.{ .resized = size });
}

fn paint(self: *Window) !void {
    if (self.painting) return;
    self.painting = true;
    defer self.painting = false;

    var paint_info: win.PAINTSTRUCT = undefined;
    if (win.BeginPaint(self.hwnd, &paint_info) == null) return win32Error("BeginPaint");
    defer _ = win.EndPaint(self.hwnd, &paint_info);

    if (self.listener == null or self.stopping or win.IsIconic(self.hwnd) != 0) return;
    const size = try self.clientSize();
    if (size.width == 0 or size.height == 0) return;
    self.emit(.{ .redraw = size });
}

fn clientSize(self: *const Window) !Size {
    var client: win.RECT = undefined;
    if (win.GetClientRect(self.hwnd, &client) == 0) return win32Error("GetClientRect");
    return .{
        .width = @intCast(@max(0, client.right - client.left)),
        .height = @intCast(@max(0, client.bottom - client.top)),
    };
}

fn emit(self: *Window, event: Event) void {
    if (self.stopping) return;
    const listener = self.listener orelse return;
    const action = listener.handler(listener.context, self, event) catch |err| {
        self.stop(err);
        return;
    };
    if (action == .close) self.stop(null);
}

fn stop(self: *Window, err: ?anyerror) void {
    if (self.stopping) return;
    self.stopping = true;
    self.event_error = err;
    if (self.owner) |parent| {
        // Only owned dialogs use runDialog. A standalone failure card still
        // needs to stop its own main loop via PostQuitMessage.
        if (self.popup == .dialog) return;
        if (err != null and self.popup == null) parent.stop(err) else _ = win.ShowWindow(self.hwnd, win.SW_HIDE);
        return;
    }
    win.PostQuitMessage(0);
}
