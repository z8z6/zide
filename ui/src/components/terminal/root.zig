//! Dockable terminal view. The vertical session rail remains usable in
//! a narrow floating window. A split only changes the visible pair.
const std = @import("std");
const Win = @import("win");
const vk = Win.api;
const ui = @import("../controls.zig");
pub const Session = Sessions.Session;
pub const Shell = Sessions.Shell;
const Sessions = @import("sessions.zig");
const drawing = @import("paint.zig");
const Terminal = @This();
const Pos = ui.Point;
const Rect = ui.Rect;
const Pane = struct { id: usize, body: Rect, text: Rect };
const cell = drawing.cell;
const line = drawing.line;

sessions: Sessions = .{},
default_title: []const u8 = "PowerShell",
open_shortcut: []const u8 = "",
split_shortcut: []const u8 = "",
rail_width: f32 = 175,
ratio: f32 = 0.5,
rail: Rect = .{},
area: Rect = .{},
panes: [2]Pane = undefined,
visible: usize = 0,

/// Map these local actions to the host's controls.Toolkit action type when painting.
pub const Action = union(enum) {
    open: Shell,
    close_active,
    split,
    choose: usize,
    close: usize,
    pane: usize,
    divider,
    rail,

    pub fn focusable(self: Action) bool {
        return self != .pane and self != .divider and self != .rail;
    }
};

pub fn identity(action: Action) Action {
    return action;
}

pub fn count(self: *const Terminal) usize {
    return self.sessions.list.items.len;
}

pub fn current(self: *const Terminal) ?*Session {
    return self.sessions.current();
}

/// The host holds mouse capture. Keep only the returned value and the
/// pointer origin until release so no session pointer outlives its pane.
pub fn press(self: *Terminal, action: Action, p: Pos) f32 {
    switch (action) {
        .pane => |id| self.selectText(p, id, true),
        .rail => return self.rail.width,
        .divider => return self.ratio,
        else => {},
    }
    return 0;
}

pub fn drag(self: *Terminal, action: Action, initial: f32, origin: Pos, p: Pos) void {
    switch (action) {
        .pane => |id| self.selectText(p, id, false),
        .rail => self.dragRail(initial, p.x - origin.x),
        .divider => self.dragDivider(initial, p.y - origin.y),
        else => {},
    }
}

/// A view borrows live sessions by number and never owns shell processes.
pub const ViewState = struct {
    selection: Sessions.View = .{},
    focused: bool = false,
    split_ratio: f32 = 0.5,
    rail_width: f32 = 175,
};

pub fn captureView(self: *const Terminal, visible: bool) ViewState {
    return .{
        .selection = self.sessions.capture(),
        .focused = visible and self.hasFocus(),
        .split_ratio = self.ratio,
        .rail_width = self.rail_width,
    };
}

pub fn restoreView(self: *Terminal, view: ViewState) void {
    self.sessions.restore(view.selection);
    self.setFocus(view.focused);
    self.ratio = view.split_ratio;
    self.rail_width = view.rail_width;
    self.invalidateLayout();
}

// Pane hit regions contain list indices that expire after a session change.
fn invalidateLayout(self: *Terminal) void {
    self.visible = 0;
    self.rail = .{};
    self.area = .{};
}

pub fn hasSession(self: *const Terminal) bool {
    return self.sessions.current() != null;
}

pub fn hasFocus(self: *const Terminal) bool {
    return self.sessions.focused;
}

pub fn setFocus(self: *Terminal, focused: bool) void {
    self.sessions.focused = focused and self.hasSession();
}

pub fn step(self: *Terminal, backwards: bool) void {
    self.sessions.step(backwards);
    self.invalidateLayout();
}

pub fn deinit(self: *Terminal, a: std.mem.Allocator) void {
    self.sessions.deinit(a);
}
pub fn poll(self: *Terminal) !bool {
    return self.sessions.poll();
}
pub fn input(self: *Terminal, bytes: []const u8) !void {
    if (self.current()) |s| try s.send(bytes);
}
pub fn dragRail(self: *Terminal, initial: f32, dx: f32) void {
    self.rail_width = std.math.clamp(initial - dx, 115, 293);
}
pub fn dragDivider(self: *Terminal, initial: f32, dy: f32) void {
    self.ratio = std.math.clamp(initial + dy / @max(1, self.area.height), 0.14, 0.86);
}
pub fn activate(self: *Terminal, a: std.mem.Allocator, cwd: []const u8, action: Action) !void {
    const sessions = &self.sessions;
    switch (action) {
        .open => |shell| try sessions.start(a, shell, cwd, false),
        .close_active => sessions.close(a, sessions.active),
        .close => |id| sessions.close(a, id),
        .choose => |id| sessions.choose(id),
        .pane, .rail, .divider => return, // handled by pointer motion
        .split => try sessions.toggleSplit(a, cwd),
    }
    self.invalidateLayout();
}

pub fn paint(self: *Terminal, canvas: anytype, bounds: Rect, focused: bool, comptime map: anytype) !void {
    try drawing.paint(self, canvas, bounds, focused, map);
}

pub fn wheel(self: *Terminal, p: Pos, delta: f32) void {
    if (self.rail.contains(p)) {
        if (delta < 0) self.sessions.first -|= 1 else self.sessions.first += 1;
        return;
    }
    for (self.panes[0..self.visible]) |panel| {
        if (panel.id >= self.sessions.list.items.len or !panel.body.contains(p)) continue;
        const n: isize = @intFromFloat(@max(1, @abs(delta) * 3));
        self.sessions.list.items[panel.id].scroll(if (delta < 0) n else -n);
    }
}
pub fn selectText(self: *Terminal, p: Pos, id: usize, begin: bool) void {
    if (id >= self.sessions.list.items.len) return;
    for (self.panes[0..self.visible]) |panel| {
        if (panel.id != id) continue;
        const s = self.sessions.list.items[id];
        const g = &s.screen.grid;
        const x = @min(g.cols, ui.index(@max(0, (p.x - panel.text.x) / cell + 0.5)));
        const y = @min(g.rows - 1, ui.index(@max(0, (p.y - panel.text.y) / line)));
        const pos = y * g.cols + x;
        if (begin) {
            self.sessions.choose(id);
            s.selection.anchor = pos;
        }
        s.selection.end = pos;
        return;
    }
}
pub const PasteConfirmation = struct {
    context: *anyopaque,
    confirm: *const fn (*anyopaque) anyerror!bool,
};

pub fn key(self: *Terminal, window: *Win.Window, allocator: std.mem.Allocator, k: Win.KeyEvent) !void {
    return self.keyWithPrompt(window, allocator, k, null);
}

/// The host owns confirmation UI. Never submit multiline clipboard text
/// without a positive response for that exact clipboard snapshot.
pub fn keyWithPrompt(self: *Terminal, window: *Win.Window, allocator: std.mem.Allocator, k: Win.KeyEvent, prompt: ?PasteConfirmation) !void {
    const set = &self.sessions;
    const s = set.current() orelse return;
    const code = k.virtual_key;
    const ctrl = k.modifiers.control;
    const shift = k.modifiers.shift;
    if (k.modifiers.alt and (code == vk.VK_UP or code == vk.VK_DOWN)) {
        self.step(code == vk.VK_UP);
        return;
    }
    if ((ctrl and code == 'V') or (shift and code == vk.VK_INSERT)) {
        const data = try Win.desktop.getText(window, allocator);
        defer allocator.free(data);
        if (std.mem.findScalar(u8, data, '\n') != null or std.mem.findScalar(u8, data, '\r') != null) {
            const ask = prompt orelse return error.PasteConfirmationRequired;
            if (!try ask.confirm(ask.context)) return;
        }
        return s.paste(allocator, data);
    }
    if (ctrl and code == 'C' and (s.selection.active() or shift)) {
        if (s.selection.active()) {
            const bytes = try s.screen.grid.text(allocator, s.selection.lo(), s.selection.hi());
            defer allocator.free(bytes);
            try Win.desktop.putText(window, allocator, bytes);
            s.selection = .{};
        }
        return;
    }
    if (shift and (code == vk.VK_PRIOR or code == vk.VK_NEXT)) {
        const rows: isize = @intCast(s.screen.grid.rows);
        s.scroll(if (code == vk.VK_PRIOR) rows else -rows);
        return;
    }
    if (code == vk.VK_RETURN and s.exit_code != null) return set.restart(allocator);
    if (ctrl and code >= 'A' and code <= 'Z') return s.send(&.{@intCast(code - 'A' + 1)});
    const appkeys = s.screen.application_keys;
    const data: []const u8 = switch (code) {
        vk.VK_RETURN => "\r",
        vk.VK_BACK => if (ctrl) "\x17" else "\x7f",
        vk.VK_TAB => if (shift) "\x1b[Z" else "\t",
        vk.VK_ESCAPE => "\x1b",
        vk.VK_UP => if (appkeys) "\x1bOA" else "\x1b[A",
        vk.VK_DOWN => if (appkeys) "\x1bOB" else "\x1b[B",
        vk.VK_RIGHT => if (ctrl) "\x1b[1;5C" else if (appkeys) "\x1bOC" else "\x1b[C",
        vk.VK_LEFT => if (ctrl) "\x1b[1;5D" else if (appkeys) "\x1bOD" else "\x1b[D",
        vk.VK_HOME => "\x1b[H",
        vk.VK_END => "\x1b[F",
        vk.VK_DELETE => "\x1b[3~",
        vk.VK_INSERT => "\x1b[2~",
        vk.VK_PRIOR => "\x1b[5~",
        vk.VK_NEXT => "\x1b[6~",
        vk.VK_F1 => "\x1bOP",
        vk.VK_F2 => "\x1bOQ",
        vk.VK_F3 => "\x1bOR",
        vk.VK_F4 => "\x1bOS",
        vk.VK_F5 => "\x1b[15~",
        vk.VK_F6 => "\x1b[17~",
        else => return,
    };
    for (0..@min(k.repeat_count, 64)) |_| try s.send(data);
}
