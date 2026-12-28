//! Explicit decisions are modal. Escape, the close button and any interrupted
//! dialog always mean cancel, including during an application shutdown.
const std = @import("std");
const win = @import("win");
const api = win.api;
const ui = @import("controls.zig");
const Popup = @import("popup.zig");
const columns = @import("../columns.zig");
const rect = ui.rect;
const Dialog = @This();

pub const Choice = enum { accept, discard, cancel };
pub const Options = struct {
    title: []const u8,
    detail: []const u8,
    hint: []const u8 = "",
    accept: []const u8,
    discard: bool = false,
    discard_label: []const u8 = "不保存",
    cancel_label: []const u8 = "取消",
    danger: bool = false,
};

options: Options,
focus: Choice = .cancel,
choice: Choice = .cancel,

pub fn ask(host: anytype, options: Options) !Choice {
    var model = Dialog{ .options = options, .focus = if (options.discard) .accept else .cancel };
    const w: f32 = 464;
    const bounds = Popup.center(host.owner, w, 246);
    var lines: [5][]const u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(host.desk.allocator);
    defer arena.deinit();
    const cells = ui.index((bounds.width - 52) / columns.cellWidth(13));
    // Even on a small screen keep the destination's basename in view.
    model.options.detail = try columns.elidePath(arena.allocator(), options.detail, cells * 3);
    const rows = Popup.wrap(model.options.detail, bounds.width - 52, 13, &lines);
    try host.run(&model, w, 133 + ui.f(rows) * 20 + (if (options.hint.len != 0) @as(f32, 26) else 0));
    return model.choice;
}
pub fn key(self: *Dialog, _: *win.Window, k: win.KeyEvent) !bool {
    switch (k.virtual_key) {
        api.VK_ESCAPE => return true,
        api.VK_TAB, api.VK_LEFT, api.VK_RIGHT => {
            const reverse = k.virtual_key == api.VK_LEFT or (k.virtual_key == api.VK_TAB and k.modifiers.shift);
            self.focus = switch (self.focus) {
                .cancel => if (reverse) .accept else if (self.options.discard) .discard else .accept,
                .discard => if (reverse) .cancel else .accept,
                .accept => if (reverse and self.options.discard) .discard else .cancel,
            };
        },
        api.VK_RETURN, api.VK_SPACE => if (k.action == .press) {
            self.choice = self.focus;
            return true;
        },
        else => {},
    }
    return false;
}

pub fn activate(self: *Dialog, action: Popup.Action, _: anytype, _: bool) !bool {
    self.choice = switch (action) {
        .accept => .accept,
        .discard => if (self.options.discard) .discard else .cancel,
        .cancel, .close => .cancel,
        else => return false,
    };
    return true;
}

pub fn paint(self: *Dialog, c: Popup.Canvas, b: ui.Rect) !void {
    const colors = c.colors();
    const o = self.options;
    const end = ui.right(b) - 20;
    const glyph: ui.Icon = if (o.discard) .save else .warning;
    const hue = if (o.danger) colors.red else c.list.theme.iconColor(glyph);
    try c.dialogSurface(b, 4);
    const x = b.x + 21;
    try c.fill(rect(x, b.y + 17, 30, 30), ui.alpha(hue, 0.13), 7);
    try c.icon(rect(x, b.y + 17, 30, 30), glyph, 18, hue);
    try c.strong(rect(x + 42, b.y + 15, b.width - 114, 34), c.tr(o.title), 15.9, colors.ink);
    try c.flatTool(rect(end - 17, b.y + 9, 26, 26), .close, .close, c.tr(o.cancel_label), false);
    var lines: [5][]const u8 = undefined;
    const n = Popup.wrap(o.detail, b.width - 52, 13, &lines);
    var y = b.y + 57;
    for (lines[0..n]) |line| {
        try c.label(rect(x + 1, y, b.width - 44, 20), line, 13, colors.ink);
        y += 20;
    }
    if (o.hint.len != 0) try c.label(rect(x + 1, y + 4, b.width - 44, 20), c.tr(o.hint), 12, colors.sub);
    const foot = ui.bottom(b) - 57;
    try c.hline(b.x + 1, foot, b.width - 2, colors.line);
    const button_y = foot + 13;
    try Popup.button(c, rect(end - 94, button_y, 94, 30), .accept, c.tr(o.accept), true, o.danger, self.focus == .accept);
    if (o.discard) try Popup.button(c, rect(end - 186, button_y, 84, 30), .discard, c.tr(o.discard_label), false, false, self.focus == .discard);
    try Popup.button(c, rect(if (o.discard) end - 272 else end - 180, button_y, 78, 30), .cancel, c.tr(o.cancel_label), false, false, self.focus == .cancel);
}
