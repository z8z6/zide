const translate = @import("../strings.zig").tr;
const std = @import("std");
const ui = @import("interface.zig");
const Frame = @import("layout/frame.zig");
const Window = @import("win").Window;
const api = @import("win").api;
const Roller = @import("zide_ui").Roller;
const Canvas = ui.Canvas;
const Command = ui.Command;
const Toolbar = @import("commands/toolbar.zig");
const Rect = ui.Rect;
const rect = ui.rect;
const rgb = ui.rgb;
const alpha = ui.alpha;
const right = ui.right;
const bottom = ui.bottom;
const mix = ui.mix;
const Chrome = @This();
const Strip = @import("targets/strip.zig");

active_menu: ?Command = null,
active_selector: ?Command = null,
unread: usize = 0,
sound: bool = true,
building: bool = false,
layer_index: usize = 0,
layer_count: usize = 1,
layer_tint: ui.Color = ui.sky,

monitor: *const @import("zide_ui").components.Performance = undefined,
remote_history: ?*const @import("zide_ui").metrics.ProcessHistory = null,
remote_label: []const u8 = "",
roll: Roller = .{},
clock: api.SYSTEMTIME = std.mem.zeroes(api.SYSTEMTIME),

pub fn updateClock(self: *Chrome) bool {
    const prev = self.clock;
    api.GetLocalTime(&self.clock);
    return self.clock.wSecond != prev.wSecond or self.clock.wMinute != prev.wMinute or self.clock.wHour != prev.wHour;
}

pub fn advance(self: *Chrome, c: Canvas, frame: *Frame, pinned: bool, blocked: bool) void {
    const b = frame.bounds(.title);
    const controls = c.controls;
    const point = controls.pointer;
    const over = !blocked and b.contains(point) and (controls.pressed == null or self.roll.target);
    self.roll.update(c.time, over, pinned, controls.reduce_motion);
    if (self.clock.wYear == 0) _ = self.updateClock();
}
/// At rest both the reading and the menu use the regular pixel-exact atlas.
/// Only moving faces need a camera transform.
pub fn titleBar(self: *Chrome, canvas: Canvas, frame: *Frame, window: *Window, layer: ?*@import("layers.zig").Layer) !void {
    const overview = layer == null;
    var c = canvas.clipped(frame.bounds(.title));
    const b = c.clip;
    if (b.empty()) return;
    const strip = if (layer) |l| (if (l.ws.remote() == null) Strip.bounds(b) else Rect{}) else Rect{};
    const t = self.roll.phase();
    const turns = Roller.Turns.at(b, t);
    const rotating = t > 0 and t < 1;
    const style = frame.node(.title).style;
    const base = style.backgroundFor(c.list.theme) orelse c.tone(0x1b1b1c, 0xe4e9f1);
    if (style.material == .chrome or style.material == .mica_alt or style.material == .mica or style.material == .matte) {
        // Retain the backdrop across both faces of the turning title bar.
        if (overview) try c.material(b, base, 0, style.material.?, 1);
        if (rotating) try c.roller(alpha(base, 0.68), turns);
    } else try c.roller(base, turns);
    if (t < 1) {
        if (rotating) try c.face(turns.front);
        try self.readout(c, strip);
    }
    if (t > 0) {
        if (rotating) try c.face(turns.top);
        c.interactive = !rotating;
        if (overview) try self.overviewTitle(c, window) else try self.title(c, window);
    }
    if (rotating) try c.face(null);
    if (t < 1) {
        // Hidden menu buttons give their part of the title back to the OS.
        window.title_height = b.height;
        window.brand_width = 0;
        window.drag_left = 0;
        window.drag_right = right(b);
    }
    if (!strip.empty()) {
        window.drag_right = strip.x;
        try Strip.paint(canvas.clipped(b), strip, layer.?, self.active_selector);
    }
}
fn readout(self: *const Chrome, c: Canvas, strip: Rect) !void {
    const b = c.clip;
    const y = ui.cy(b);
    const span = Strip.monitorWidth(b, strip);
    if (span > 144) try self.monitor.strip(c, rect(b.x + 17, b.y, span, b.height), self.remote_history, self.remote_label);
    const local = self.clock;
    const stamp = try c.format("{d:0>2}:{d:0>2}:{d:0>2}", .{ local.wHour, local.wMinute, local.wSecond });
    const edge = right(b) - 18;
    try c.text(rect(edge - 92, y - 13, 92, 26), .{ .value = stamp, .size = 14.2, .face = .code, .color = c.colors().ink, .right = true, .tracking = 0.3 });
}

pub fn paint(self: *Chrome, c: Canvas, layer: *@import("layers.zig").Layer, window: *Window) !void {
    const frame = &layer.frame;
    if (c.interactive) try self.titleBar(c, frame, window, layer) else {
        const area = c.clipped(frame.bounds(.title));
        const strip = if (layer.ws.remote() == null) Strip.bounds(area.clip) else Rect{};
        try self.readout(area, strip);
        try Strip.paint(area, strip, layer, null);
    }
    try @import("layout/status_bar.zig").paint(self, c, layer);
}

// The gap between the menus and the target selector remains draggable.
fn title(self: *Chrome, c: Canvas, window: *Window) !void {
    const colors = c.colors();
    const b = c.clip;
    const y = ui.cy(b);
    const full = Strip.fullMenus(b.width);
    var x = try brand(c, window);
    if (full) {
        var highlight = c.listHighlight(@src(), .{});
        inline for (Toolbar.title_items) |item| {
            const busy = self.building and item.cmd == .build_menu;
            const label = if (busy) translate(.build_in_progress) else c.tr(item.name);
            const r = rect(x, y - 13, @max(45, @ceil(c.font(.ui, 13).width(label)) + 18), 26);
            try ui.ToolbarMenu.barButton(c, &highlight, r, .cmd(item.cmd), label, self.active_menu == item.cmd);
            x += r.width;
        }
        try highlight.paint();
    } else {
        const button = rect(x, y - 13, 47, 26);
        try ui.ToolbarMenu.button(c, button, .cmd(.main_menu), translate(.menu), self.active_menu != null);
        x += 49;
    }
    window.drag_left = x;
    const end = (try systemButtons(c, window)) - 66;
    const workspaces = rect(end, y - 13, 65, 26);
    const state = try c.state(workspaces, .cmd(.layer_overview), translate(.layer_overview));
    const top = try ui.Keycap.surface(c, workspaces.inset(1), .toolbar(), state);
    const heat = state.heat orelse 0;
    try c.text(top, .{ .value = try c.format("{d} / {d}", .{ self.layer_index + 1, self.layer_count }), .face = .code, .size = 12.1, .centered = true, .color = mix(if (self.layer_count > 1) self.layer_tint else colors.sub, colors.ink, heat) });
    window.drag_right = end;
}
fn overviewTitle(_: *Chrome, c: Canvas, window: *Window) !void {
    const colors = c.colors();
    const b = c.clip;
    const y = ui.cy(b);
    const left = try brand(c, window);
    const back = rect(left + 2, y - 13, @max(85, c.font(.ui, 12.6).width(translate(.back_to_editor)) + 20), 26);
    const state = try c.state(back, .cmd(.layer_overview), translate(.return_to_current_project_esc));
    const top = try ui.Keycap.surface(c, back, .toolbar(), state);
    try c.center(top, translate(.back_to_editor), 12.6, mix(colors.sub, colors.ink, state.heat orelse 0));
    const end = try systemButtons(c, window);
    window.drag_left = right(back);
    window.drag_right = end;
}
fn brand(c: Canvas, window: *Window) !f32 {
    const b = c.clip;
    window.title_height = b.height;
    window.brand_width = 40;
    const area = rect(b.x, b.y, window.brand_width, b.height);
    try c.artwork(area, @embedFile("app-icon.bgra"), @min(26, b.height), 1);
    const x = b.x + window.brand_width;
    try c.vline(x, ui.cy(b) - 8, 16, c.colors().edge);
    return x + 7;
}
fn systemButtons(c: Canvas, window: *Window) !f32 {
    const colors = c.colors();
    const b = c.clip;
    var end = right(b) - 2;
    const sys = [_]struct { Command, ui.Icon }{
        .{ .quit, .close }, .{ .maximize, if (window.maximized()) .restore else .maximize }, .{ .minimize, .minimize },
    };
    for (sys) |item| {
        const w: f32 = if (b.width < 636) 32 else 40;
        end -= w;
        const r = rect(end, b.y, w, b.height);
        const state = try c.state(r, .cmd(item[0]), "");
        const style = c.resolve(.toolbar_button, state);
        const raised = style.material == .button_cap;
        var options = ui.Keycap.Surface.toolbar();
        options.resolved = style;
        options.quiet = !raised;
        if (item[0] == .quit) options.color = mix(style.background, rgb(0xbc2934), state.hoverAmount());
        const top = try ui.Keycap.surface(c, if (raised) ui.mid(r, 26, 26) else r.inset(2), options, state);
        try c.icon(top, item[1], 12.5, mix(colors.sub, if (item[0] == .quit) colors.on_primary else colors.ink, state.heat orelse 0));
    }
    try c.vline(end - 4, ui.cy(b) - 8, 16, colors.edge);
    return end - 9;
}
pub fn keycap(c: Canvas, r: Rect, label: []const u8) !void {
    try (ui.Keycap{ .label = label, .compact = true, .size = 11.5, .ink = c.colors().sub }).paint(c, r, .{});
}
