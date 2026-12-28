const win = @import("bindings");
const events = @import("events.zig");
const diagnostics = @import("diagnostics.zig");

const Event = events.Event;
const MouseButton = events.MouseButton;
const Point = events.Point;

pub const TextDecoder = struct {
    high_surrogate: ?u16 = null,

    pub fn pushUtf16(self: *TextDecoder, wparam: win.WPARAM, lparam: win.LPARAM) ?Event {
        const unit: u16 = @truncate(wparam);
        const high = self.high_surrogate;
        self.high_surrogate = null;
        switch (unit) {
            0xd800...0xdbff => {
                self.high_surrogate = unit;
                return null;
            },
            0xdc00...0xdfff => {
                const lead = high orelse return null;
                const codepoint = 0x10000 + ((@as(u21, lead) - 0xd800) << 10) + (@as(u21, unit) - 0xdc00);
                return textEvent(codepoint, lparam);
            },
            else => return textEvent(unit, lparam),
        }
    }

    pub fn pushUnicode(self: *TextDecoder, wparam: win.WPARAM, lparam: win.LPARAM) ?Event {
        self.high_surrogate = null;
        if (wparam > 0x10ffff) return null;
        return textEvent(@intCast(wparam), lparam);
    }
};

fn textEvent(codepoint: u21, lparam: win.LPARAM) ?Event {
    // Tab, Enter, Backspace and shortcut-generated control characters belong to key handling.
    return switch (codepoint) {
        0...0x1f, 0x7f...0x9f, 0xd800...0xdfff => null,
        else => .{ .text_input = .{ .codepoint = codepoint, .repeat_count = @max(1, lowWord(@bitCast(lparam))) } },
    };
}

pub fn keyEvent(message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) Event {
    const flags: usize = @bitCast(lparam);
    const released = message == win.WM_KEYUP or message == win.WM_SYSKEYUP;
    return .{ .key = .{
        .virtual_key = @truncate(wparam),
        .scan_code = @truncate(flags >> 16),
        .extended = (flags & (1 << 24)) != 0,
        .action = if (released) .release else if ((flags & (1 << 30)) != 0) .repeat else .press,
        .repeat_count = @max(1, lowWord(flags)),
        .modifiers = .{
            .shift = win.GetKeyState(win.VK_SHIFT) < 0,
            .control = win.GetKeyState(win.VK_CONTROL) < 0,
            .alt = win.GetKeyState(win.VK_MENU) < 0,
        },
    } };
}

pub fn mouseMove(wparam: win.WPARAM, lparam: win.LPARAM) Event {
    return .{ .mouse_move = mouseState(mousePoint(lparam), lowWord(wparam)) };
}

pub fn captionMove(hwnd: win.HWND, lparam: win.LPARAM) ?Event {
    const screen = mousePoint(lparam);
    var client = win.POINT{ .x = screen.x, .y = screen.y };
    if (win.ScreenToClient(hwnd, &client) == 0) return null;
    return .{ .mouse_move = mouseState(.{ .x = client.x, .y = client.y }, 0) };
}

pub fn mouseButton(button: MouseButton, pressed: bool, wparam: win.WPARAM, lparam: win.LPARAM) Event {
    return .{ .mouse_button = .{
        .mouse = mouseState(mousePoint(lparam), lowWord(wparam)),
        .button = button,
        .pressed = pressed,
    } };
}

pub fn mouseExtraButton(pressed: bool, wparam: win.WPARAM, lparam: win.LPARAM) ?Event {
    const button: MouseButton = switch (highWord(wparam)) {
        win.XBUTTON1 => .x1,
        win.XBUTTON2 => .x2,
        else => return null,
    };
    return mouseButton(button, pressed, wparam, lparam);
}

pub fn mouseWheel(hwnd: win.HWND, message: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) !Event {
    const screen = mousePoint(lparam);
    var client: win.POINT = .{ .x = screen.x, .y = screen.y };
    if (win.ScreenToClient(hwnd, &client) == 0) return diagnostics.win32Error("ScreenToClient");
    return .{ .mouse_wheel = .{
        .mouse = mouseState(.{ .x = client.x, .y = client.y }, lowWord(wparam)),
        .axis = if (message == win.WM_MOUSEWHEEL) .vertical else .horizontal,
        .delta = @bitCast(highWord(wparam)),
    } };
}

fn mouseState(position: Point, keys: u16) events.MouseState {
    return .{
        .position = position,
        .buttons = .{
            .left = keys & win.MK_LBUTTON != 0,
            .right = keys & win.MK_RBUTTON != 0,
            .middle = keys & win.MK_MBUTTON != 0,
            .x1 = keys & win.MK_XBUTTON1 != 0,
            .x2 = keys & win.MK_XBUTTON2 != 0,
        },
        .modifiers = .{
            .shift = keys & win.MK_SHIFT != 0,
            .control = keys & win.MK_CONTROL != 0,
            .alt = win.GetKeyState(win.VK_MENU) < 0,
        },
    };
}

fn mousePoint(lparam: win.LPARAM) Point {
    const packed_position: usize = @bitCast(lparam);
    return .{
        .x = @as(i16, @bitCast(lowWord(packed_position))),
        .y = @as(i16, @bitCast(highWord(packed_position))),
    };
}

fn lowWord(value: usize) u16 {
    return @truncate(value);
}

fn highWord(value: usize) u16 {
    return @truncate(value >> 16);
}
