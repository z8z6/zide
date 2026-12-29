//! Send events through this executable's Window listener. No global hooks,
//! input injection into other processes, or screen coordinates at fixed DPI.
const std = @import("std");
const Win = @import("win");
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const Surface = App.Surface;
const Mouse = @FieldType(Win.Event, "mouse_move");
const Point = ui.Point;

/// Native pointer tests can exercise copying without overwriting the desktop clipboard.
pub const Clipboard = struct {
    var bytes: [8192]u8 = undefined;
    var len: usize = 0;
    pub var busy: bool = false;

    pub fn write(_: *Win.Window, _: std.mem.Allocator, value: []const u8) anyerror!void {
        if (busy) return error.ClipboardBusy;
        if (value.len > bytes.len) return error.TestMessageTooLong;
        @memcpy(bytes[0..value.len], value);
        len = value.len;
    }

    pub fn expect(expected: []const u8) !void {
        defer len = 0;
        if (len == 0 or !std.mem.eql(u8, bytes[0..len], expected)) return error.BadClipboardText;
    }

    pub fn expectNoWrite() !void {
        if (len != 0) return error.UnexpectedClipboardWrite;
    }
};

pub fn checkInputCaret(s: anytype, bounds: ui.Rect) !void {
    const api = Win.api;
    const caret = s.controls.text_caret orelse return error.MissingTextCaret;
    if (!bounds.contains(.{ .x = caret.x, .y = caret.y })) return error.WrongTextOwner;
    const hwnd = s.window.hwnd;
    // Windows has only one native caret per GUI thread. Never change the
    // user's focus to perform this check if the test is in the background.
    if (api.GetFocus() != hwnd) return;
    const x: i32 = @intFromFloat(@round(caret.x * s.scale));
    const y: i32 = @intFromFloat(@round(caret.y * s.scale));
    const bottom: i32 = @intFromFloat(@round(ui.bottom(caret) * s.scale));
    var pos: api.POINT = undefined;
    if (api.GetCaretPos(&pos) == 0 or pos.x != x or pos.y != y) return error.WrongNativeCaret;
    const imc = api.ImmGetContext(hwnd) orelse return;
    defer _ = api.ImmReleaseContext(hwnd, imc);
    var composition: api.COMPOSITIONFORM = undefined;
    var candidate: api.CANDIDATEFORM = undefined;
    if (!s.window.ime.active and (api.ImmGetCompositionWindow(imc, &composition) == 0 or composition.dwStyle != api.CFS_POINT or
        composition.ptCurrentPos.x != x or composition.ptCurrentPos.y != y)) return error.WrongCompositionPosition;
    if (api.ImmGetCandidateWindow(imc, 0, &candidate) == 0 or candidate.dwStyle != api.CFS_EXCLUDE or
        candidate.ptCurrentPos.x != x or candidate.ptCurrentPos.y != y or
        candidate.rcArea.top != y or candidate.rcArea.bottom != bottom) return error.WrongCandidatePosition;
    std.debug.print("Native IME at ({d}, {d}), line bottom {d} OK\n", .{ x, y, bottom });
}

pub fn drawnText(s: *const Surface, label: []const u8) bool {
    for (s.list.commands.items) |cmd| {
        if (cmd.paint == .text and std.mem.eql(u8, cmd.paint.text.value, label)) return true;
    }
    return false;
}

// Language replies arrive during the timer callback, before the next paint.
// Verify the tooltip text is in the rendered frame before taking a screenshot.
pub fn tooltipDrawn(s: *Surface, needle: []const u8) bool {
    var inside = false;
    for (s.list.commands.items) |cmd| {
        if (cmd.paint == .rectangle and cmd.paint.rectangle.material == .soft_fill) inside = true;
        if (!inside or cmd.paint != .text) continue;
        if (std.mem.find(u8, cmd.paint.text.value, needle) != null) return true;
    }
    return false;
}

/// Aim at the right half of a glyph to catch accidental caret rounding.
pub fn codePoint(app: *App, offset: usize) ui.Point {
    const doc = app.layer.ws.doc();
    const v = &app.layer.view;
    const visual = doc.wrapping.visualAt(doc, offset, false);
    const part = doc.wrapping.line(doc, visual);
    const col = part.columnAt(doc.line(part.row), offset - doc.startOf(part.row));
    return .{
        .x = v.content().x + (ui.f(part.screenColumn(col)) + 0.82) * v.cell - doc.scroll_x,
        .y = v.content().y + 10 + (ui.f(visual) + 0.5) * v.line_height - doc.scroll_y,
    };
}

pub const Keys = struct {
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
};
pub const ctrl = Keys{ .control = true };
pub const ctrl_alt = Keys{ .control = true, .alt = true };
pub fn send(s: *Surface, event: Win.Event) !void {
    const listener = s.window.listener orelse return error.MissingListener;
    const action = try listener.handler(listener.context, s.window, event);
    if (action != .keep_open) return error.UnexpectedClose;
}
pub fn key(s: *Surface, code: u16, modifiers: Keys) !void {
    try keyAction(s, code, modifiers, .press);
    try keyAction(s, code, modifiers, .release);
}
pub fn keyAction(s: *Surface, code: u16, modifiers: Keys, action: @FieldType(Win.KeyEvent, "action")) !void {
    var k: Win.KeyEvent = std.mem.zeroes(Win.KeyEvent);
    k.virtual_key = code;
    k.repeat_count = 1;
    k.modifiers = .{ .control = modifiers.control, .alt = modifiers.alt, .shift = modifiers.shift };
    k.action = action;
    try send(s, .{ .key = k });
}
pub fn typeText(s: *Surface, text: []const u8) !void {
    var iter = (try std.unicode.Utf8View.init(text)).iterator();
    while (iter.nextCodepoint()) |cp| try send(s, .{ .text_input = .{ .codepoint = cp, .repeat_count = 1 } });
}
fn at(s: *Surface, p: Point) Mouse {
    var m = std.mem.zeroes(Mouse);
    m.position = .{ .x = @intFromFloat(@round(p.x * s.scale)), .y = @intFromFloat(@round(p.y * s.scale)) };
    return m;
}
pub fn wheel(s: *Surface, p: Point, delta: i16) !void {
    try wheelWith(s, p, delta, .{});
}
pub fn wheelWith(s: *Surface, p: Point, delta: i16, keys: Keys) !void {
    var mouse = at(s, p);
    mouse.modifiers = .{ .control = keys.control, .alt = keys.alt, .shift = keys.shift };
    try send(s, .{ .mouse_wheel = .{ .mouse = mouse, .axis = .vertical, .delta = delta } });
}
pub fn rightClick(s: *Surface, p: Point) !void {
    try send(s, .{ .mouse_button = .{ .mouse = at(s, p), .button = .right, .pressed = true } });
    try send(s, .{ .mouse_button = .{ .mouse = at(s, p), .button = .right, .pressed = false } });
}
pub fn sideClick(s: *Surface, p: Point, forward: bool) !void {
    for ([_]bool{ true, false }) |pressed| {
        var mouse = at(s, p);
        if (forward) mouse.buttons.x2 = pressed else mouse.buttons.x1 = pressed;
        try send(s, .{ .mouse_button = .{ .mouse = mouse, .button = if (forward) .x2 else .x1, .pressed = pressed } });
    }
}
pub fn click(s: *Surface, p: Point) !void {
    try mouseLeft(s, p, true);
    try mouseLeft(s, p, false);
}
pub fn mouseLeft(s: *Surface, p: Point, pressed: bool) !void {
    try mouseLeftWith(s, p, pressed, .{});
}
pub fn mouseLeftWith(s: *Surface, p: Point, pressed: bool, keys: Keys) !void {
    var mouse = at(s, p);
    mouse.modifiers = .{ .control = keys.control, .alt = keys.alt, .shift = keys.shift };
    mouse.buttons.left = pressed;
    try send(s, .{ .mouse_button = .{ .mouse = mouse, .button = .left, .pressed = pressed } });
}
pub fn drag(s: *Surface, from: Point, to: Point, force: bool) !void {
    try mouseLeftWith(s, from, true, .{ .shift = force });
    try dragTo(s, to, force);
    try mouseLeftWith(s, to, false, .{ .shift = force });
}
pub fn dragTo(s: *Surface, to: Point, force: bool) !void {
    var dest = at(s, to);
    dest.modifiers.shift = force;
    dest.buttons.left = true;
    try send(s, .{ .mouse_move = dest });
}
pub fn findTarget(s: anytype, action: @TypeOf(s.controls).ActionType) ?Point {
    for (s.controls.hits.items) |hit| if (std.meta.eql(action, hit.action)) {
        const p = Point{ .x = ui.cx(hit.bounds), .y = ui.cy(hit.bounds) };
        const real = s.controls.hit(p) orelse continue;
        if (std.meta.eql(real.action, action)) return p;
    };
    return null;
}
pub fn target(s: anytype, action: @TypeOf(s.controls).ActionType) !Point {
    if (findTarget(s, action)) |p| return p;
    std.debug.print("Missing or covered test control {any}\n", .{action});
    return error.NoSuchControl;
}
pub fn tab(s: *Surface, it: ui.Dock.Item) !Point {
    return target(s, .{ .dock = .{ .tab = it } });
}

pub fn menuItem(app: *App, s: *Surface, cmd: ui.Command) !Point {
    const menu = &app.overlay.toolbar;
    if (menu.isOpen()) for (menu.pages[0].items, 0..) |item, i| {
        if (item.cmd == cmd) return target(s, .{ .toolbar = .{ .row = .{ .level = 0, .index = i } } });
    };
    return error.MissingWindowAction;
}

pub fn move(s: *Surface, p: Point) !void {
    try send(s, .{ .mouse_move = at(s, p) });
}

/// A native mouse move or leave can race the synthetic event during the
/// dwell interval. Keep targeting the tested glyph without moving the OS cursor.
pub fn waitForHover(app: *App, p: Point) !bool {
    const hover = &app.layer.language.hover;
    if (hover.symbol == null or !hover.symbol.?.bounds.contains(p)) {
        try move(&app.desk.main, p);
        return false;
    }
    return hover.visible(null) and !hover.pending;
}
fn screenParam(s: *Surface, p: Point) Win.api.LPARAM {
    const pt = s.screenPoint(p);
    const x: u16 = @truncate(@as(u32, @bitCast(pt.x)));
    const y: u16 = @truncate(@as(u32, @bitCast(pt.y)));
    const lp: usize = @as(usize, x) | (@as(usize, y) << 16);
    return @bitCast(lp);
}
/// Exercise native non-client routing without moving the user's mouse.
pub fn caption(s: *Surface, p: Point) void {
    const api = Win.api;
    _ = api.SendMessageW(s.window.hwnd, api.WM_NCMOUSEMOVE, api.HTCAPTION, screenParam(s, p));
}
pub fn frameHit(s: *Surface, p: Point) Win.api.LRESULT {
    const api = Win.api;
    return api.SendMessageW(s.window.hwnd, api.WM_NCHITTEST, 0, screenParam(s, p));
}
pub fn doubleClickCaption(s: *Surface, p: Point) void {
    const api = Win.api;
    _ = api.SendMessageW(s.window.hwnd, api.WM_NCLBUTTONDBLCLK, api.HTCAPTION, screenParam(s, p));
}
