//! A single dock for catalog browsing and saved program/test configurations.
//! The committed choice lives in the workspace manager, not the current page.
const translate = @import("../../strings.zig").tr;
const ui = @import("../interface.zig");
const Layer = @import("../layers.zig").Layer;
const Panel = @This();
const m = @import("../../build/model.zig");
const rect = ui.rect;
const Action = ui.Action;

browser: @import("build.zig") = .{ .mode = .build },
editor: @import("launch.zig") = .{ .kind = .run },
configuring: bool = false,
reported_entry: ?usize = null,
reported_scan: bool = false,
picker: @import("picker.zig") = .{},

pub fn reset(self: *Panel, a: m.Allocator) void {
    self.picker.deinit(a);
    self.browser.reset(a);
    self.editor.reset(a);
    self.* = .{};
}
pub fn focus(self: *Panel, active: bool) void {
    self.browser.focused = active and !self.configuring;
    self.editor.focused = active and self.configuring;
}
pub fn page(self: *Panel, mode: ?m.Mode) void {
    self.configuring = mode == null;
    if (mode) |value| self.browser.setMode(value);
    self.focus(true);
}
pub fn wheel(self: *Panel, p: ui.Point, delta: f32) void {
    if (self.configuring) self.editor.wheel(p, delta) else self.browser.wheel(p, delta);
}
pub fn launchAction(kind: m.LaunchKind, op: @import("launch.zig").Op) Action {
    return .{ .launch_item = .{ .kind = kind, .op = op } };
}
pub fn paint(self: *Panel, c: ui.Canvas, b: ui.Rect, layer: *Layer, active: bool) !void {
    if (layer.builds.book() == null or layer.ws.remote() != null or b.height < 88 or b.width < 126)
        return self.browser.paint(c, b, layer, active);
    const tests = self.browser.mode == .tests;
    const y = b.y + 5;
    try c.coat(rect(b.x, b.y, b.width, 36), c.colors().bar, 0, 0.45);
    var x = ui.right(b) - 7;
    if (!self.configuring and b.width >= 185) {
        const label = if (tests) "从用例创建" else "从目标创建";
        const op = launchAction(if (tests) .tests else .run, .linked);
        const wide = b.width >= 528;
        x -= if (wide) @as(f32, 118) else 26;
        if (wide) try c.textButton(rect(x, y, 118, 26), op, .{ .icon = .plus, .label = label, .style = .subtle }) else try c.flatTool(rect(x, y, 26, 26), op, .plus, c.tr(label), false);
        if (tests and b.width >= 230) {
            x -= 31;
            try c.flatTool(rect(x, y, 26, 26), launchAction(.tests, .all), .flask, translate(.create_from_all_tests), false);
        }
    }
    const w = @min(417, x - b.x - 14);
    const text = w >= 228;
    try c.segments(rect(b.x + 7, y, w, 26), &.{
        .{ .action = .cmd(.target_programs), .icon = .crosshair, .label = if (text) translate(.project_targets) else "", .tip = translate(.project_targets) },
        .{ .action = .cmd(.target_tests), .icon = .flask, .label = if (text) translate(.tests) else "", .tip = translate(.test_cases) },
        .{ .action = .cmd(.target_configs), .icon = .debug, .label = if (w >= 370) translate(.run_and_debug) else if (text) translate(.config) else "", .tip = translate(.run_and_debug_configurations) },
    }, if (self.configuring) 2 else @as(usize, @intFromBool(tests)));
    const area = rect(b.x, b.y + 36, b.width, b.height - 36);
    if (self.configuring) try self.editor.paint(c.clipped(area), area, layer, active) else try self.browser.paint(c.clipped(area), area, layer, active);
}
