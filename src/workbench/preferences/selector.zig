//! Adapter between persisted workbench values and the UI library's Choice.
//! Labels have static storage. An open menu never borrows a frame allocator.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Choice = @import("zide_ui").components.Choice;
const Options = @import("../../editor/options.zig");
const api = @import("win").api;
const Select = @This();
const App = @import("../app.zig");

const sizes = blk: {
    var names: [ui.Typography.maximum - ui.Typography.minimum + 1][]const u8 = undefined;
    for (&names, ui.Typography.minimum..) |*name, px| name.* = std.fmt.comptimePrint("{d} px", .{px});
    break :blk names;
};
const columns = blk: {
    var names: [Options.columns.len][]const u8 = undefined;
    for (&names, Options.columns) |*name, column| name.* = std.fmt.comptimePrint("{d}", .{column});
    break :blk names;
};

pub const Field = enum {
    ui_font,
    ui_size,
    editor_font,
    delay,
    wrap_column,

    fn model(self: Field, app: *const App) Choice {
        const t = app.typography;
        const options = app.editor_options;
        return switch (self) {
            .ui_font => .{ .items = &.{ "系统", "微软雅黑", "黑体" }, .selected = @backingInt(t.fonts.ui) },
            .ui_size => .{ .items = &sizes, .selected = t.size - ui.Typography.minimum },
            .editor_font => .{ .items = &.{ "自动", "Consolas", "Courier New" }, .selected = @backingInt(t.fonts.editor) },
            .delay => .{ .items = &.{ "0.5 s", "1 s", "2 s", "5 s" }, .selected = std.mem.findScalar(u16, &Options.delays, options.delay_ms).? },
            .wrap_column => .{ .items = &columns, .selected = std.mem.findScalar(u16, &Options.columns, options.wrap_column).? },
        };
    }

    fn action(self: Field, i: usize) ui.Action {
        return switch (self) {
            .ui_font => .{ .typography = .{ .interface = @fromBackingInt(@intCast(i)) } },
            .ui_size => .{ .typography = .{ .size = @intCast(i + ui.Typography.minimum) } },
            .editor_font => .{ .typography = .{ .editor = @fromBackingInt(@intCast(i)) } },
            .delay => .{ .editor_option = .{ .delay = Options.delays[i] } },
            .wrap_column => .{ .editor_option = .{ .column = Options.columns[i] } },
        };
    }

    pub fn step(self: Field, app: *App, forward: bool) !void {
        const m = self.model(app);
        const next = if (forward) @min(m.items.len - 1, m.selected + 1) else m.selected -| 1;
        if (next != m.selected) try app.act(self.action(next));
        app.controls.keyboard = .{ .setting_select = self };
    }
};

active: ?Field = null,
choice: Choice = .{ .items = &.{} },
anchor: ui.Rect = .{},

pub fn open(self: *Select, app: *App, field: Field) void {
    self.active = field;
    self.choice = field.model(app);
    self.choice.highlight = self.choice.selected;
    app.layer.settings.panel.searching = false;
    app.controls.keyboard = .{ .setting_select = field };
}
pub fn close(self: *Select) void {
    self.active = null;
    self.anchor = .{};
}

pub fn paint(self: *Select, c: ui.Canvas, r: ui.Rect, app: *const App, field: Field) !void {
    const expanded = self.active == field and c.interactive;
    if (expanded) self.anchor = r.intersect(c.clip);
    const control = field.model(app);
    const tip = switch (field) {
        .editor_font => if (control.selected == 0) translate(.prefer_cascadia_mono) else "",
        .ui_font => if (control.selected == 0) translate(.segoe_ui_with_cjk_fallback) else "",
        else => "",
    };
    try control.paintSelect(c, r, try c.state(r, .{ .setting_select = field }, tip), expanded);
}

/// Painted once at the front of the owning surface, after dock groups and
/// dividers. The open list traps pointer input without clipping to the row.
pub fn paintMenu(self: *Select, c: ui.Canvas) !void {
    if (self.active == null) return;
    if (self.anchor.empty()) return self.close();
    const highlight = self.choice.highlight;
    self.choice.open(self.anchor, c.clip.inset(4));
    self.choice.highlight = highlight;
    self.choice.reveal();
    c.controls.modal();
    _ = try c.hit(c.clip, .dismiss_select, "");
    const pressed = if (c.controls.pressed) |a| if (a == .select_row) a.select_row else null else null;
    try self.choice.paintMenuPressed(c, pressed);
    const menu = self.choice.menu;
    for (self.choice.first..self.choice.items.len) |i| {
        const y = menu.y + ui.f(i - self.choice.first) * Choice.row_height;
        if (y >= ui.bottom(menu)) break;
        const row = ui.rect(menu.x, y, menu.width, Choice.row_height).intersect(menu);
        _ = try c.protectedHit(row, .{ .select_row = i }, "");
    }
}

pub fn commit(self: *Select, app: *App, i: usize) !void {
    const field = self.active orelse return;
    if (i >= self.choice.items.len) return;
    self.close();
    defer app.controls.keyboard = .{ .setting_select = field };
    try app.act(field.action(i));
}

pub fn step(self: *Select, forward: bool) void {
    const m = &self.choice;
    if (m.items.len == 0) return;
    m.highlight = if (forward) @min(m.highlight + 1, m.items.len - 1) else m.highlight -| 1;
    m.reveal();
}

pub fn key(self: *Select, app: *App, code: u16) !void {
    switch (code) {
        api.VK_UP, api.VK_LEFT => self.step(false),
        api.VK_DOWN, api.VK_RIGHT => self.step(true),
        api.VK_HOME, api.VK_PRIOR => self.choice.highlight = 0,
        api.VK_END, api.VK_NEXT => self.choice.highlight = self.choice.items.len -| 1,
        api.VK_RETURN, api.VK_SPACE => return self.commit(app, self.choice.highlight),
        api.VK_TAB, api.VK_ESCAPE => self.close(),
        else => return,
    }
    self.choice.reveal();
}
