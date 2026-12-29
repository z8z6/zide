//! A small graph built solely from library nodes, hit tests and cable primitives.
const translate = @import("strings.zig").tr;
const std = @import("std");
const UI = @import("zide_ui");
const types = @import("types.zig");
const ui = UI.controls;
const Node = UI.GraphNode;
const Demo = @This();
const zero: ui.Point = .{ .x = 0, .y = 0 };
const count = 3;

grid: bool = true,
offsets: [count]ui.Point = @splat(zero),
pan: ui.Point = zero,
zoom: f32 = 1,
scale: f32 = 1,
bounds: ui.Rect = .{},
selected: ?usize = null,
grab: ui.Point = zero,

pub fn reset(self: *Demo) void {
    self.* = .{ .grid = self.grid };
}
pub fn press(self: *Demo, item: ?usize) void {
    self.selected = item;
    self.grab = if (item) |id| self.offsets[id] else self.pan;
}
pub fn drag(self: *Demo, item: ?usize, from: ui.Point, to: ui.Point) void {
    const dest = if (item) |id| &self.offsets[id] else &self.pan;
    const scale = if (item == null) 1 else self.scale;
    dest.* = .{ .x = self.grab.x + (to.x - from.x) / scale, .y = self.grab.y + (to.y - from.y) / scale };
}
pub fn wheel(self: *Demo, p: ui.Point, delta: f32) void {
    if (!self.bounds.contains(p)) return;
    const old = self.zoom;
    self.zoom = std.math.clamp(self.zoom * @exp2(-0.16 * delta), 0.56, 2.25);
    const x = p.x - ui.cx(self.bounds);
    const y = p.y - ui.cy(self.bounds);
    self.pan = .{ .x = x + (self.pan.x - x) * self.zoom / old, .y = y + (self.pan.y - y) * self.zoom / old };
}

const Link = struct { from: usize, out: usize, to: usize, in: usize };

pub fn paint(self: *Demo, c: types.Canvas, area: ui.Rect) !void {
    try c.border(area, c.colors().edge, 8, c.tone(0x202124, 0xe9edf3));
    const b = area.inset(1);
    self.bounds = b;
    const surface = c.clipped(b);
    _ = try surface.hit(b, .canvas, "");
    const green = c.tone(0x76db44, 0x438b22);
    const blue = c.tone(0x6ec5ff, 0x186bad);
    const narrow = b.width < 550;
    const natural: f32 = if (narrow) 396 else 688;
    const s = std.math.clamp(@min((b.width - 24) / natural, (b.height - 48) / 336), 0.52, 1.42) * self.zoom;
    self.scale = s;
    const origin = ui.Point{ .x = ui.cx(b) + self.pan.x, .y = ui.cy(b) + self.pan.y };
    if (self.grid) try Node.grid(surface, b, origin, 18 * s);
    const nodes = [_]Node{
        .{ .title = translate(.every_frame), .badge = ui.rgb(0xff4048), .scale = s, .outputs = &.{
            .{ .shape = .flow, .connected = true },
            .{ .label = translate(.delta_time), .color = green, .connected = true },
        } },
        .{
            .title = translate(.calculate_angle),
            .icon = .function,
            .accent = ui.rgb(0x187950),
            .scale = s,
            .inputs = &.{
                .{ .label = translate(.delta), .color = green, .connected = true },
                .{ .label = translate(.angular_speed), .color = green },
            },
            .outputs = &.{.{ .label = translate(.angle), .color = green, .connected = true }},
        },
        .{
            .title = translate(.apply_rotation),
            .icon = .cube,
            .accent = ui.rgb(0x1c63b0),
            .scale = s,
            .inputs = &.{
                .{ .shape = .flow, .connected = true },
                .{ .label = translate(.angle), .color = green, .connected = true },
                .{ .label = translate(.target), .color = blue },
            },
            .outputs = &.{.{ .shape = .flow }},
        },
    };
    const positions: [count][3]f32 = if (narrow) .{
        .{ -192, -128, 150 }, .{ -184, 18, 159 }, .{ 32, -60, 158 },
    } else .{
        .{ -327, -106, 158 }, .{ -94, 44, 187 }, .{ 154, -113, 173 },
    };
    var boxes: [count]ui.Rect = undefined;
    for (&boxes, nodes, positions, self.offsets) |*box, node, pos, offset| {
        box.* = ui.rect(origin.x + (pos[0] + offset.x) * s, origin.y + (pos[1] + offset.y) * s, pos[2] * s, node.height());
    }
    for ([_]Link{
        .{ .from = 0, .out = 0, .to = 2, .in = 0 },
        .{ .from = 0, .out = 1, .to = 1, .in = 0 },
        .{ .from = 1, .out = 0, .to = 2, .in = 1 },
    }) |wire| {
        const from = nodes[wire.from].anchor(boxes[wire.from], .{ .side = .output, .index = wire.out }).?;
        const to = nodes[wire.to].anchor(boxes[wire.to], .{ .side = .input, .index = wire.in }).?;
        const col = nodes[wire.from].outputs[wire.out].color orelse c.colors().ink;
        try surface.cable(from, to, col, if (self.selected == wire.from or self.selected == wire.to) 1 else 0.18);
    }
    for (0..count + 1) |index| {
        if (index == self.selected) continue;
        const i = if (index < count) index else self.selected orelse break;
        const box = boxes[i];
        const pin = nodes[i].hitPin(box, c.controls.pointer);
        const heat = try surface.hit(box, .{ .node = i }, if (pin) |port| if (port.side == .input) translate(.input) else translate(.output) else "");
        try nodes[i].paint(surface, box, .{ .hover = heat, .selected = self.selected == i, .hot_pin = pin });
    }
    try surface.textButton(ui.rect(ui.right(b) - 110, b.y + 12, 98, 29), .reset_nodes, .{ .icon = .crosshair, .label = translate(.reset_layout) });
    try surface.code(ui.rect(b.x + 15, ui.bottom(b) - 32, 90, 23), try c.format("{d}%", .{ui.index(self.zoom * 100 + 0.5)}), 12, c.colors().sub);
}
