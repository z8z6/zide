//! The overview and the transition use the same projected layer geometry.
//! Depth order is also the picking order. Back layers stay editable in memory.
const translate = @import("../../strings.zig").tr;
const messages = @import("../../strings.zig").catalog;
const std = @import("std");
const ui = @import("../interface.zig");
const Core = @import("zide_ui");
const Layers = @import("../layers.zig");
const Layer = Layers.Layer;
const Camera = @import("layer_camera.zig");
const Plane = Core.Draw.Plane;
const Canvas = ui.Canvas;
const Rect = ui.Rect;
const rect = ui.rect;
const f = ui.f;
const cy = ui.cy;
const right = ui.right;
const Deck = @This();
pub const Pending = struct { layer: *Layer, remove: bool = false };
const Flight = struct {
    from: ?Plane = null,
    to: Plane,
    start: f32,
    direction: f32,
    overview: bool,
};
open: bool = false,
selection: usize = 0,
hover: [Layers.capacity]f32 = @splat(0),
position: f32 = 0,
first: usize = 0,
started: f32 = 0,
pending: ?Pending = null,
flight: ?Flight = null,
angle: f32 = Camera.side_angle,
wanted_angle: f32 = Camera.side_angle,
grab: f32 = 0,
viewport: Rect = .{},
planes: [Layers.capacity]?Plane = @splat(null),
order: [Layers.capacity]usize = undefined,
n: usize = 0,

pub fn show(self: *Deck, index: usize, now: f32) void {
    self.open = true;
    self.flight = null;
    self.selection = index;
    self.planes = @splat(null);
    self.position = f(index);
    self.started = now;
    self.hover = @splat(0);
    self.first = 0;
    self.n = 0;
}
pub fn step(self: *Deck, count: usize, reverse: bool) void {
    if (count == 0) return;
    self.selection = if (reverse) (self.selection + count - 1) % count else (self.selection + 1) % count;
}
pub fn rotate(self: *Deck) void {
    self.wanted_angle = if (@abs(self.wanted_angle) > 0.25) 0 else Camera.side_angle;
}
pub fn orbit(self: *Deck, dx: f32) void {
    self.wanted_angle = std.math.clamp(self.grab + dx / 340, -Camera.limit, Camera.limit);
}
pub fn pick(self: *const Deck, p: ui.Point) ?usize {
    if (!self.viewport.contains(p)) return null;
    var i = self.n;
    while (i > 0) {
        i -= 1;
        const idx = self.order[i];
        if (self.planes[idx]) |sheet| if (sheet.opacity > 0.04 and sheet.transform.contains(p)) return idx;
    }
    return null;
}
pub fn enter(self: *Deck, layers: *const Layers, active: *Layer, target: *Layer, theme: ui.Theme, now: f32, reduced: bool) void {
    defer self.open = false;
    self.pending = null;
    self.flight = null;
    if (reduced) return;
    const n = layers.index(target);
    if (self.open) {
        if (self.planes[n]) |plane| self.flight = .{ .to = plane, .start = now, .direction = 1, .overview = true };
    } else if (target != active) {
        self.flight = .{ .from = .{ .transform = .{ .box = .{} }, .slot = active.slot, .tint = active.tint(theme) }, .to = .{ .transform = .{ .box = .{} }, .slot = target.slot, .tint = target.tint(theme) }, .start = now, .direction = if (n > layers.index(active)) 1 else -1, .overview = false };
    }
}
fn blend(a: f32, b: f32, p: f32) f32 {
    return a + (b - a) * p;
}
fn interpolate(a: Rect, b: Rect, p: f32) Rect {
    return rect(blend(a.x, b.x, p), blend(a.y, b.y, p), blend(a.width, b.width, p), blend(a.height, b.height, p));
}
pub fn transition(self: *Deck, c: Canvas, screen: Rect) !void {
    const flight = self.flight orelse return;
    const t = std.math.clamp((c.time - flight.start) / @as(f32, if (flight.overview) 0.35 else 0.28), 0, 1);
    if (t >= 1 or c.controls.reduce_motion) {
        self.flight = null;
        return;
    }
    const p = ui.ease(t);
    const b = c.clip;
    const x = screen.width;
    const y = screen.height;
    const ramp = 1 - ui.ease((t - 0.76) / 0.24);
    try c.fill(b, ui.alpha(c.tone(0x0b0c0f, 0xdce3ee), ramp), 0);
    var to = flight.to;
    const sign = flight.direction;
    if (flight.from) |plane| {
        var from = plane;
        from.transform = .{ .box = rect(-x * sign * 0.32 * p, 0.11 * y * p, x * (1 - 0.18 * p), y * (1 - 0.18 * p)), .yaw = -0.36 * p * sign, .pitch = 0.072 * p, .focal = 2 * x };
        from.intensity = 1 - p * 0.76;
        from.rim = p;
        from.opacity = 1 - p * p;
        try c.plane(from);
        to.transform = .{ .box = rect(x * 0.13 + sign * x * 0.42, y * 0.13, x * 0.74, y * 0.74), .yaw = 0.52 * sign, .pitch = 0.07, .focal = x * 1.5 };
        to.opacity = ui.ease(t * 3);
        to.rim = 1;
    }
    to.transform.box = interpolate(to.transform.box, screen, p);
    to.transform.yaw *= 1 - p;
    to.transform.pitch *= 1 - p;
    to.intensity = blend(to.intensity, 1, p);
    to.opacity *= ramp;
    to.rim *= 1 - p;
    try c.plane(to);
}
fn camera(self: *Deck, c: Canvas, b: Rect, layers: *const Layers, active: *Layer, screen: Rect, dt: f32) !void {
    if (b.empty()) return;
    const t = if (c.controls.reduce_motion) 1 else ui.ease((c.time - self.started) / 0.35);
    const a = if (c.controls.reduce_motion) 1 else 1 - @exp2(-dt * 21);
    self.angle = blend(self.angle, self.wanted_angle, a);
    if (@abs(self.angle - self.wanted_angle) < 0.001) self.angle = self.wanted_angle;
    self.position = blend(self.position, f(self.selection), a);
    if (@abs(self.position - f(self.selection)) < 0.002) self.position = f(self.selection);
    self.planes = @splat(null);
    self.n = 0;
    const stage = c.clipped(b);
    self.viewport = b;
    _ = try stage.hit(b, .layer_surface, "");
    const ratio = screen.width / @max(screen.height, 1);
    const view = Camera.init(b, layers.len, self.position, self.angle, ratio);
    for (layers.items(), 0..) |layer, i| {
        const pose = view.place(i, layer.preview_aspect orelse ratio);
        if (pose.visible < 0.001 and (t >= 1 or layer != active)) continue;
        const focus = pose.focus;
        var sheet = Plane{
            .slot = layer.slot,
            .transform = pose.transform,
            .rim = 0.37 + 0.63 * focus,
            .intensity = blend(0.86, 0.49, view.tilt) * (1 - focus) + 1.07 * focus,
            .opacity = pose.visible,
            .tint = layer.tint(c.list.theme),
        };
        if (layer == active and t < 1) {
            sheet.transform.box = interpolate(screen, sheet.transform.box, t);
            sheet.transform.yaw *= t;
            sheet.transform.pitch *= t;
            sheet.rim *= t;
            sheet.opacity = blend(1, sheet.opacity, t);
        } else sheet.opacity *= t;
        self.planes[i] = sheet;
        const distance = @abs(f(i) - self.position);
        var k = self.n;
        while (k > 0 and @abs(f(self.order[k - 1]) - self.position) < distance) : (k -= 1) self.order[k] = self.order[k - 1];
        self.order[k] = i;
        self.n += 1;
    }
    const hot = self.pick(c.controls.pointer);
    for (self.order[0..self.n]) |i| {
        var plane = self.planes[i].?;
        const hover = hot == i or (if (c.controls.hover) |item| item == .layer_preview and item.layer_preview == i else false);
        const next: f32 = if (hover) 1 else 0;
        self.hover[i] = if (c.controls.reduce_motion) next else ui.damp(self.hover[i], next, dt, 28);
        plane.intensity += self.hover[i] * (if (self.selection != i) @as(f32, 0.29) else 0.066);
        plane.rim = @min(1, plane.rim + 0.31 * self.hover[i]);
        try stage.plane(plane);
    }
}
pub fn paint(self: *Deck, canvas: Canvas, layers: *const Layers, active: *Layer, screen: Rect, dt: f32) !void {
    const b = canvas.clip;
    if (b.empty()) return;
    const c = canvas.clipped(b);
    const colors = c.colors();
    _ = try c.hit(b, .block, "");
    const small = b.width < 725 or b.height < 385;
    const sidebar: f32 = if (small) 0 else @min(259, b.width * 0.262);
    const stage = rect(b.x + sidebar, b.y, b.width - sidebar, b.height);
    const left = @min(layers.len - 1, ui.index(self.position));
    const shade = ui.mix(layers.list[left].tint(c.list.theme), layers.list[@min(left + 1, layers.len - 1)].tint(c.list.theme), self.position - f(left));
    try c.material(stage, shade, 0, .stage, @abs(self.angle));
    const header = if (small) @as(f32, 40) else 56;
    const area = rect(stage.x, stage.y + header, stage.width, stage.height - header - 12);
    try self.camera(c, area, layers, active, screen, dt);
    if (!small) try self.panel(c, rect(b.x, b.y, sidebar, b.height), layers, active);
    const top = rect(stage.x + 16, stage.y + 5, stage.width - 32, header - 10);
    const status = try c.formatText(messages.message(.layer), .{ self.selection + 1, layers.len });
    try c.icon(rect(top.x, top.y, 22, top.height), .layers, 17, layers.list[self.selection].tint(c.list.theme));
    try c.strong(rect(top.x + 29, top.y, 145, top.height), status, 13.2, colors.ink);
    const end = right(top);

    if (top.width >= 228) {
        const side = @abs(self.wanted_angle) > 0.25;
        const full = top.width > 420;
        const strip = rect(end - (if (full) @as(f32, 154) else 66), cy(top) - 15, if (full) 154 else 66, 30);
        try c.border(strip, c.tone(0x35373c, 0xb9c4d2), 6, c.tone(0x111215, 0xe3e9f2));
        for (0..2) |i| {
            const first = i == 0;
            const cell = rect(strip.x + 2 + f(i) * (strip.width - 4) * 0.5, strip.y + 2, (strip.width - 4) * 0.5, 26);
            const active_view = first == side;
            const tip = if (first) translate(.side_view_space_to_switch) else translate(.tile_all_layers_space_to_switch);
            const fan = try c.hit(cell, if (active_view) .block else .cmd(.rotate_layers), tip);
            if (active_view or fan > 0) try c.fill(cell, if (active_view) colors.selected else ui.alpha(colors.ink, fan * 0.08), 4);
            const tone = if (active_view) colors.ink else colors.muted;
            try c.icon(rect(cell.x + 1, cell.y, 29, 26), if (first) .cube else .grid, 15, tone);
            if (full) try c.label(rect(cell.x + 32, cell.y, 41, 26), if (first) translate(.side) else translate(.tile), 12.5, tone);
        }
    }
}
fn panel(self: *Deck, c: Canvas, r: Rect, layers: *const Layers, active: *Layer) !void {
    const colors = c.colors();
    try c.fill(r, c.tone(0x171719, 0xf2f5fa), 0);
    try c.vline(right(r) - 1, r.y, r.height, colors.line);
    try c.strong(rect(r.x + 19, r.y + 13, r.width - 40, 33), translate(.project_layers), 17.4, colors.ink);
    const list_y = r.y + 60;
    const limit = @max(1, ui.index((r.height - 71) / 59));
    if (self.selection < self.first) self.first = self.selection;
    if (self.selection >= self.first + limit) self.first = self.selection + 1 - limit;
    self.first = @min(self.first, layers.len -| limit);
    const hovered_plane = self.pick(c.controls.pointer);
    var highlight = c.clipped(r).listHighlight(@src(), .{ .radius = 5, .gap = 5 });
    for (self.first..@min(layers.len, self.first + limit)) |i| {
        const layer = layers.list[i];
        const row = rect(r.x + 10, list_y + f(i - self.first) * 59, r.width - 20, 54);
        _ = try c.listItem(&highlight, row, .{ .layer_preview = i }, layer.ws.folders.file orelse layer.ws.folders.paths[0]);
        if (hovered_plane == i) highlight.follow(row);
        const focus = i == self.selection;
        if (focus) try c.fill(row, colors.selected, 5);
        const label = rect(row.x + 8, cy(row) - 14, 30, 28);
        try c.fill(label, ui.alpha(layer.tint(c.list.theme), if (focus) 0.13 else 0.064), 4);
        try c.center(label, try c.format("{d:0>2}", .{i + 1}), 12.3, layer.tint(c.list.theme));
        const x = row.x + 49;
        try c.strong(rect(x, row.y + 6, row.width - 82, 21), layer.name(), 13.6, if (focus) colors.ink else colors.sub);
        const unsaved = layer.dirtyCount();
        const desc = if (unsaved > 0) try c.formatText(messages.message(.unsaved_files), .{unsaved}) else if (layer.output.build.future != null) translate(.building) else layer.ws.doc().name();
        try c.label(rect(x, row.y + 26, row.width - 64, 21), desc, 11.7, if (unsaved > 0) colors.gold else colors.muted);
        if (layer == active) try c.icon(rect(right(row) - 27, row.y + 5, 19, 22), .check, 14, layer.tint(c.list.theme));
    }
    try highlight.paint();
}
