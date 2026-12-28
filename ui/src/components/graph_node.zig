//! A graph node is a borrowed description. Graph layout, links and actions
//! belong to the caller. The same geometry drives the socket hits and wires.
const std = @import("std");
const ui = @import("controls.zig");
const Node = @This();
const rect = ui.rect;
const right = ui.right;

pub const Side = enum { input, output };
pub const Shape = enum { value, flow, square };
pub const Pin = struct {
    label: []const u8 = "",
    shape: Shape = .value,
    color: ?ui.Color = null,
    connected: bool = false,
};
pub const Port = struct { side: Side, index: usize };
pub const State = struct {
    selected: bool = false,
    hover: f32 = 0,
    hot_pin: ?Port = null,
};

title: []const u8,
icon: ?ui.Icon = .diamond,
accent: ui.Color = ui.rgb(0xcc242c),
/// Optional square signal pin in the title bar.
badge: ?ui.Color = null,
inputs: []const Pin = &.{},
outputs: []const Pin = &.{},
scale: f32 = 1,
header_height: f32 = 27,
row_height: f32 = 25,
padding: f32 = 6,

pub fn height(self: Node) f32 {
    return self.scale * (self.header_height + self.padding * 2 + self.row_height * ui.f(@max(1, self.inputs.len, self.outputs.len)));
}

fn pins(self: Node, side: Side) []const Pin {
    return if (side == .input) self.inputs else self.outputs;
}
pub fn socket(self: Node, b: ui.Rect, port: Port) ?ui.Point {
    if (port.index >= self.pins(port.side).len or self.scale <= 0 or b.empty()) return null;
    const inset = @min(14 * self.scale, b.width / 2);
    const y = b.y + (self.header_height + self.padding + (ui.f(port.index) + 0.5) * self.row_height) * self.scale;
    if (y >= ui.bottom(b)) return null;
    return .{ .x = if (port.side == .input) b.x + inset else right(b) - inset, .y = y };
}

/// End the external cable at the edge. A connected pin draws the short
/// horizontal lead to its center, even for steep or backwards connections.
pub fn anchor(self: Node, b: ui.Rect, port: Port) ?ui.Point {
    const center = self.socket(b, port) orelse return null;
    return .{ .x = if (port.side == .input) b.x else right(b), .y = center.y };
}
pub fn hitPin(self: Node, b: ui.Rect, at: ui.Point) ?Port {
    if (!b.contains(at) or self.scale <= 0 or self.row_height <= 0) return null;
    const index = ui.index(((at.y - b.y) / self.scale - self.header_height - self.padding) / self.row_height);
    const port = Port{ .side = if (at.x < ui.cx(b)) .input else .output, .index = index };
    const center = self.socket(b, port) orelse return null;
    if (@abs(center.y - at.y) > 9 * self.scale or @abs(center.x - at.x) > 10 * self.scale) return null;
    return port;
}

pub fn grid(c: anytype, b: ui.Rect, origin: ui.Point, step: f32) !void {
    const grid_style = c.style(.graph);
    try c.paintStyle(b, grid_style, 0);
    try c.list.append(.{ .bounds = b, .clip = c.clip, .paint = .{ .rectangle = .{
        .material = .grid,
        .color = grid_style.border,
        .detail = .{ origin.x - b.x, origin.y - b.y, @max(6, step), 0.88 },
    } } });
}

pub fn paint(self: Node, canvas: anytype, b: ui.Rect, state: State) !void {
    const s = self.scale;
    if (s <= 0 or b.empty() or b.intersect(canvas.clip).empty()) return;
    try canvas.list.append(.{ .bounds = b, .clip = canvas.clip, .paint = .{ .rectangle = .{
        .color = self.accent,
        .material = .graph_node,
        .radius = 7 * s,
        .detail = .{ self.header_height, s, if (state.selected) 1 else 0, 0 },
        .intensity = state.hover,
    } } });
    const c = canvas.clipped(b);
    const h = self.header_height * s;
    const head = rect(b.x, b.y, b.width, h);
    const ink = ui.rgb(0xfaf9f8);
    var left = b.x + 10 * s;
    if (self.icon) |glyph| {
        try c.icon(rect(b.x + 6 * s, head.y + s, 19 * s, h - s), glyph, 15.8 * s, ink);
        left = b.x + 28 * s;
    }
    const show_badge = self.badge != null and b.width >= 74 * s;
    if (show_badge) {
        try paintSocket(c, .{ .x = right(b) - 13 * s, .y = ui.cy(head) + 0.5 * s }, s, .square, self.badge.?, false, false, state.hover);
    }
    const tail: f32 = if (show_badge) 23 else 8;
    const label = rect(left, head.y + 0.6 * s, right(b) - left - tail * s, h);
    const size = 13.5 * s;
    if (label.width > 4 and size >= 5) {
        const title = try c.font(.strong, size).fit(c.scratch, self.title, label.width - 1);
        try c.strong(rect(label.x, label.y + 0.9 * s, label.width, label.height), title, size, ui.alpha(ui.rgb(0), 0.55));
        try c.strong(label, title, size, ink);
    }
    for ([_]Side{ .input, .output }) |side| {
        const output = side == .output;
        const other = if (output) self.inputs else self.outputs;
        for (self.pins(side), 0..) |pin, i| {
            const port = Port{ .side = side, .index = i };
            const center = self.socket(b, port) orelse break;
            const active = if (state.hot_pin) |hot| std.meta.eql(hot, port) else false;
            const tint = pin.color orelse if (pin.shape == .flow) c.colors().ink else c.colors().aqua;
            if (pin.connected) {
                const edge = self.anchor(b, port).?;
                try c.line(edge, center, 1.6 * s, ui.alpha(tint, 0.85));
            }
            try paintSocket(c, center, s, pin.shape, tint, pin.connected, output, if (active) 1 else 0);
            if (pin.label.len == 0) continue;
            const paired = i < other.len;
            const inset = 25 * s;
            const space = if (!paired) b.width - inset - 11 * s else if (other[i].label.len == 0) b.width - 2 * inset else b.width * 0.5 - inset - 3 * s;
            const font_size = 12.3 * s;
            if (space < 4 or font_size < 5) continue;
            const x = if (output) right(b) - inset - space else b.x + inset;
            const r = rect(x, center.y - self.row_height * s * 0.5, space, self.row_height * s);
            const text = try c.font(.ui, font_size).fit(c.scratch, pin.label, space - 1);
            try c.text(r, .{ .value = text, .size = font_size, .color = if (active) tint else c.colors().ink, .right = output });
        }
    }
}

fn paintSocket(c: anytype, p: ui.Point, scale: f32, shape: Shape, tint: ui.Color, connected: bool, output: bool, heat: f32) !void {
    const pad = 10.5 * scale;
    try c.list.append(.{ .bounds = rect(p.x - pad, p.y - pad, 2 * pad, 2 * pad), .clip = c.clip, .paint = .{ .rectangle = .{
        .color = tint,
        .material = .graph_pin,
        .intensity = heat,
        .detail = .{ ui.f(@backingInt(shape)), if (connected) 1 else 0, if (output) 1 else 0, scale },
    } } });
}

test "typed ports, link anchors and pointer targets share scaled geometry" {
    const t = std.testing;
    const node = Node{
        .title = "事件",
        .inputs = &.{.{ .label = "输入" }},
        .outputs = &.{ .{ .shape = .flow, .connected = true }, .{ .label = "间隔" } },
        .badge = ui.red,
        .scale = 1.5,
    };
    const b = rect(91, -12, 330, node.height());
    const port = Port{ .side = .output, .index = 1 };
    const socket_pos = node.socket(b, port).?;
    const edge = node.anchor(b, port).?;
    try t.expectEqual(socket_pos.y, edge.y);
    try t.expectEqual(right(b), edge.x);
    try t.expectEqual(port, node.hitPin(b, socket_pos).?);
    try t.expect(node.socket(b, .{ .side = .input, .index = 1 }) == null);
    try t.expect(node.hitPin(b, .{ .x = b.x + 18, .y = b.y + 12 }) == null);
    try t.expect(node.hitPin(b, .{ .x = ui.cx(b), .y = edge.y }) == null);
    const Draw = @import("../draw_list.zig");
    const Kit = ui.Toolkit(enum { test_hit });
    var list = Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    var ctl = Kit.Controls{ .allocator = t.allocator };
    defer ctl.deinit();
    const c = Kit.Canvas{ .list = &list, .clip = b, .controls = &ctl, .scratch = scratch.allocator(), .scale = 1.5, .time = 0 };
    try node.paint(c, b, .{ .selected = true });
    try t.expectEqual(.graph_node, list.commands.items[0].paint.rectangle.material);
    var count: usize = 0;
    for (list.commands.items) |item| {
        if (item.paint == .rectangle and item.paint.rectangle.material == .graph_pin) count += 1;
    }
    try t.expectEqual(4, count);
}
