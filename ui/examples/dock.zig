//! Standalone example. No editor sources, project files or application commands.
const std = @import("std");
const UI = @import("zide_ui");
const Win = @import("win");
const Vulkan = @import("vulkan");
const Renderer = @import("zide_renderer");
const ui = UI.controls;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Tab = enum { canvas, palette, history, geometry };
const Model = UI.Dock(Tab, 4);
const Host = UI.DockView(Model);
const Action = union(enum) { dock: Host.Action, reset, add, minus };
const Desktop = Renderer.Desktop(Model, Action);
const Canvas = ui.Toolkit(Action).Canvas;
const Demo = struct {
    desk: Desktop = undefined,
    model: Model = .{},
    host: Host = .{},
    value: usize = 3,
    start: u64 = 0,

    fn reset(self: *Demo) void {
        self.model = .{ .native_windows = true };
        const m = &self.model;
        const left = m.group(&.{ .canvas, .geometry });
        const right = m.group(&.{.palette});
        const bottom = m.group(&.{.history});
        m.root = m.branch(left, m.branch(right, bottom, .vertical, 0.56), .horizontal, 0.62);
        _ = m.select(.canvas);
        self.host.close_group_tip = "Close tab group";
        self.host.menu_tip = "Cycle tabs: top / left / right";
    }
    pub fn describe(_: *const Demo, item: Tab) Host.Label {
        return .{
            .icon = switch (item) {
                .canvas => .layers,
                .geometry => .cube,
                .palette => .palette,
                .history => .outline,
            },
            .title = switch (item) {
                .canvas => "Canvas",
                .geometry => "Geometry",
                .palette => "Palette",
                .history => "History",
            },
            .tint = switch (item) {
                .canvas => ui.aqua,
                .geometry => ui.gold,
                .palette => ui.lilac,
                .history => ui.sky,
            },
            .tip = "Drop on an edge to split, in the center to float, or on the tab strip to merge.",
            .width = 116,
            .closeable = item != .canvas,
        };
    }
    fn panel(self: *Demo, c: Canvas, id: Model.Id) !void {
        const m = &self.model;
        const n = &m.nodes[id];
        if (n.kind != .tabs or n.bounds.empty()) return;
        const maximized = if (self.desk.group(id)) |tool| tool.window.maximized() else false;
        try self.host.paintGroup(c, m, id, self, .{ .native_maximized = maximized });
        const item = n.kind.tabs.current;
        const b = m.body(item, 34);
        const info = self.describe(item);
        const area = c.clipped(b);
        try area.icon(ui.mid(b, 84, 84), info.icon, 46, info.tint);
        try area.center(ui.rect(b.x, ui.cy(b) - 69, b.width, 39), info.title, 18, ui.ink);
        if (item == .palette) {
            for (0..6) |i| {
                const inks = [_]ui.Color{ ui.red, ui.gold, ui.aqua, ui.sky, ui.lilac, ui.sub };
                try area.fill(ui.rect(ui.cx(b) - 80 + ui.f(i) * 27, ui.cy(b) + 38, 23, 17), inks[i], 3);
            }
        } else {
            const y = ui.cy(b) + 35;
            try area.tool(ui.rect(ui.cx(b) - 59, y, 30, 26), .minus, .minimize, "Subtract", false);
            try area.center(ui.rect(ui.cx(b) - 29, y, 58, 26), try c.format("{d}", .{self.value}), 14, info.tint);
            try area.tool(ui.rect(ui.cx(b) + 29, y, 30, 26), .add, .plus, "Add", false);
        }
    }
    fn draw(self: *Demo, s: *Desktop.Surface, w: u32, h: u32, now: f32) !void {
        const c = s.begin(w, h, now, false);
        const m = &self.model;
        const b = c.clip;
        if (s.group) |id| {
            if (m.nodes[id].kind != .tabs or m.nodes[id].floating == null) return;
            try s.prepareTool(c, m, self.describe(m.nodes[id].kind.tabs.current).title);
            try self.panel(c, id);
        } else {
            m.arrange(ui.rect(6, 47, b.width - 12, b.height - 53), .{}, .canvas);
            try c.strong(ui.rect(15, 0, b.width - 165, 46), "Zide UI    /    Drop in the center to float", 14, ui.ink);
            const r = ui.rect(b.width - 124, 8, 116, 30);
            try c.textButton(r, .reset, .{ .label = "Reset layout" });
            for (&m.nodes, 0..) |*n, i| if (n.floating == null) try self.panel(c, @intCast(i));
            try self.host.paintDividers(c, m);
        }
        try self.host.paintPreview(c, m, s.group);
        s.controls.update(s.controls.pointer, now);
        s.window.cursor = .arrow;
        if (s.controls.pointerHit()) |hit| {
            if (hit.resize) |axis| s.window.cursor = if (axis == .horizontal) .horizontal else .vertical;
        }
        if (try s.renderer.draw(w, h, s.scale, now, ui.rgb(0x101114), s.list.commands.items)) s.request();
    }
    fn click(self: *Demo, s: *Desktop.Surface, a: Action) void {
        switch (a) {
            .add => self.value += 1,
            .minus => self.value -|= 1,
            .reset => self.reset(),
            .dock => |d| switch (d) {
                .tab => |tab| {
                    _ = self.model.select(tab);
                },
                .menu => |id| self.model.setTabPosition(id, switch (self.model.nodes[id].kind.tabs.position) {
                    .top => .left,
                    .left => .right,
                    .right => .top,
                }),
                .close => |item| self.model.hide(item),
                .close_group => |id| self.model.collapse(id),
                .zoom => |id| if (s.group != null) s.window.toggleMaximize() else self.model.toggleZoom(id),
                .return_group => |id| {
                    _ = self.model.redock(id);
                },
                else => {},
            },
        }
    }
    fn handle(ptr: *anyopaque, w: *Win.Window, event: Win.Event) !Win.Action {
        const self: *Demo = @ptrCast(@alignCast(ptr));
        const s = self.desk.lookup(w) orelse return .keep_open;
        defer if (!self.host.dragging()) self.desk.preview.hide();
        const now = ui.f(Win.api.GetTickCount64() - self.start) / 1000;
        const ctl = &s.controls;
        const m = &self.model;
        switch (event) {
            .redraw => |size| try self.draw(s, size.width, size.height, now),
            .timer => {
                try self.desk.sync(m, self, handle);
                self.desk.invalidate();
            },
            .close_requested => {
                if (s.group) |id| {
                    _ = m.redock(id);
                } else return .close;
            },
            .mouse_move => |mouse| {
                if (!mouse.buttons.left and ctl.pressed != null and self.host.isDockDrag()) return .keep_open;
                const p = ui.Point{ .x = ui.f(mouse.position.x) / s.scale, .y = ui.f(mouse.position.y) / s.scale };
                ctl.update(p, now);
                if (ctl.pressed != null) self.desk.aim(&self.host, m, s, p, mouse.modifiers.shift, 0.5);
            },
            .mouse_button => |btn| {
                if (btn.button != .left) return .keep_open;
                const p = ui.Point{ .x = ui.f(btn.mouse.position.x) / s.scale, .y = ui.f(btn.mouse.position.y) / s.scale };
                ctl.update(p, now);
                if (btn.pressed) {
                    const hit = ctl.hit(p) orelse return .keep_open;
                    if (w.capturePointer()) {
                        ctl.pressed = hit.action;
                        if (hit.action == .dock) self.host.press(m, hit.action.dock, p);
                    }
                } else if (ctl.pressed) |pressed| {
                    self.desk.aim(&self.host, m, s, p, btn.mouse.modifiers.shift, 0.5);
                    const did_drag = self.host.dragging();
                    _ = self.host.release(m);
                    ctl.pressed = null;
                    w.releasePointer();
                    if (!did_drag and std.meta.eql(ctl.hover, @as(?Action, pressed))) self.click(s, pressed);
                }
            },
            .capture_lost => {
                ctl.pressed = null;
                self.host.cancel();
            },
            .pointer_left => ctl.update(ui.none, now),
            .key => |key| switch (key.virtual_key) {
                Win.api.VK_ESCAPE => {
                    self.host.cancel();
                    ctl.pressed = null;
                    w.releasePointer();
                },
                Win.api.VK_SHIFT, Win.api.VK_LSHIFT, Win.api.VK_RSHIFT => {
                    if (key.action != .repeat and ctl.pressed != null and self.host.dragging() and
                        self.host.isDockDrag() and !std.meta.eql(ctl.pointer, ui.none))
                        self.desk.aim(&self.host, m, s, ctl.pointer, key.action != .release, 0.5);
                },
                else => {},
            },
            else => {},
        }
        return .keep_open;
    }
};

pub fn main(init: std.process.Init) !void {
    var window = try Win.Window.init(wide("Zide UI - Dock Demo"), 960, 635);
    defer window.deinit();
    var gpu = try Vulkan.Context.init("Zide UI demo", window.instance, window.hwnd);
    defer gpu.deinit();
    var demo: Demo = .{ .start = Win.api.GetTickCount64() };
    demo.reset();
    try demo.desk.init(init, &window, &gpu);
    defer demo.desk.deinit();
    try window.startTimer(1, 20);
    defer window.stopTimer(1);
    try window.run(&demo, Demo.handle);
}
