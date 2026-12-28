//! Mechanical range control painters. Geometry is in logical pixels, the
//! recessed surfaces and fine machining are evaluated in the GPU material.
const std = @import("std");
const ui = @import("controls.zig");
const State = @import("state.zig");
const Range = @import("slider.zig");
const Style = ui.Appearance.Style;
const Rect = ui.Rect;
const Point = ui.Point;

fn surface(c: anytype, r: Rect, style: Style, radius: f32, state: State) !void {
    if (r.empty()) return;
    try c.list.append(.{ .bounds = r, .clip = c.clip, .paint = .{ .rectangle = .{
        .material = style.material,
        .color = style.background,
        .radius = @min(radius, style.corner(radius)),
        .intensity = style.intensity,
        .detail = .{ 0, state.pressAmount(), state.hoverAmount(), @floatFromInt(@intFromBool(state.focused)) },
    } } });
}

pub fn fader(control: Range.Fader, c: anytype, r: Rect, interaction: State) !void {
    var state = interaction;
    state.disabled = state.disabled or !control.valid();
    const slot = c.resolve(.fader, state);
    const grip = c.resolve(.grip, state);
    const px = 1 / c.scale;
    const track = control.track(r);
    const center = track.x + track.width * control.fraction();
    const w = r.width - control.reserved(r);
    const h = @min(14, w * 0.55, r.height - 2 * px);
    if (h <= 1) return;
    const well = ui.rect(r.x + px, ui.cy(r) - h / 2, w - 2 * px, h);
    if (state.focused and !state.disabled) try c.fill(well.inset(-px), ui.alpha(c.colors().focus, 0.55), h / 2 + px);
    try surface(c, well, slot, h / 2, state);
    const knob_w = @min(21, (track.x - r.x) * 2 - 2 * px);
    const knob_h = h - 2.8;
    if (knob_h <= 1 or knob_w <= 0) return;
    const shift = state.pressAmount() * 0.82;
    const cap = ui.rect(center - knob_w / 2, ui.cy(well) - knob_h / 2 + shift - 0.4, knob_w, knob_h);
    const shadow = ui.rect(cap.x - 0.7, cap.y + 1.2 - shift, knob_w + 1.4, knob_h);
    try c.fill(shadow, ui.alpha(ui.rgb(0), if (state.disabled) 0.14 else 0.31), knob_h / 2);
    try surface(c, cap, grip, knob_h / 2, state);
    if (grip.material != .fader_grip and knob_w >= 13) {
        for ([_]f32{ -4, 0, 4 }) |x| try c.fill(ui.rect(center + x - 0.75, ui.cy(cap) - 3, 1.5, 6), grip.color, 0.75);
    }
    try control.paintValue(c, r, control.reserved(r), slot);
}

fn direction(t: f32) Point {
    const angle = std.math.pi * 1.5 * (t - 0.5);
    return .{ .x = @sin(angle), .y = -@cos(angle) };
}
fn polar(p: Point, dir: Point, distance: f32) Point {
    return .{ .x = p.x + dir.x * distance, .y = p.y + dir.y * distance };
}

pub fn knob(control: Range.Knob, c: anytype, r: Rect, interaction: State) !void {
    var state = interaction;
    state.disabled = state.disabled or !control.valid();
    const dial = c.resolve(.dial, state);
    const has_label = control.label.len > 0;
    const show = control.readout != null or has_label;
    const inline_text = show and r.width >= 106;
    const under: f32 = if (show and !inline_text and r.height >= 46) 15 else 0;
    const room = if (inline_text) r.width - 53 else r.width;
    const d = @min(room, r.height - under);
    if (d < 8) return;
    const center = Point{ .x = if (inline_text) r.x + d / 2 else ui.cx(r), .y = r.y + (r.height - under) / 2 };
    const margin = @min(9, d * 0.135);
    const radius = (d / 2 - margin);
    const t = control.fraction();
    const travel = 0.65 * state.pressAmount();
    const tick_on = c.resolve(.dial_tick, .{ .selected = true, .disabled = state.disabled });
    const tick_off = c.resolve(.dial_tick, .{ .disabled = state.disabled });
    if (d >= 29) {
        const steps: usize = if (d < 54) 10 else 20;
        for (0..steps + 1) |i| {
            const u = ui.f(i) / ui.f(steps);
            const major = (5 * i) % steps == 0;
            const dir = direction(u);
            const color = if (u <= t) tick_on.color else tick_off.color;
            const length = margin * @as(f32, if (major) 0.62 else 0.32);
            const outer = d * 0.5 - 1;
            try c.line(polar(center, dir, outer - length), polar(center, dir, outer), if (major) 1.45 else 1, color);
        }
    }
    const body = ui.rect(center.x - radius, center.y - radius, 2 * radius, 2 * radius);
    if (state.focused and !state.disabled) {
        try c.fill(body.inset(-1.5), ui.alpha(c.colors().focus, 0.75), radius + 1.5);
    } else {
        try c.fill(ui.rect(body.x - 0.5, body.y + 1.8 - travel, body.width + 1, body.height), ui.alpha(ui.rgb(0), 0.27), radius);
    }
    try surface(c, body, dial, radius, state);
    const direction_ = direction(t);
    const pivot = Point{ .x = center.x, .y = center.y + travel };
    const needle = polar(pivot, direction_, radius * 0.38);
    const tip = polar(pivot, direction_, radius * 0.79);
    const thickness = std.math.clamp(radius * 0.082, 1.2, 2.65);
    try c.line(needle, tip, thickness + 1.6, ui.alpha(dial.border, 0.76));
    try c.line(needle, tip, thickness, dial.color);
    if (!show) return;
    const size = dial.font_size orelse 12;
    if (inline_text) {
        const x = r.x + d + 6;
        const w = ui.right(r) - x;
        const pair = has_label and control.readout != null and r.height >= 32;
        const y = ui.cy(r);
        if (has_label) try c.fittedTitle(ui.rect(x, y - @as(f32, if (pair) 17 else 9), w, 18), c.tr(control.label), size * 0.95, .ui, c.colors().muted);
        if (control.readout != null and (!has_label or pair))
            try c.fittedTitle(ui.rect(x, y - @as(f32, if (pair) 0 else 9), w, 18), try control.valueText(c), size + 0.5, .code, dial.color);
    } else if (under > 0) {
        const value = if (control.readout != null) try control.valueText(c) else c.tr(control.label);
        try c.center(ui.rect(r.x, ui.bottom(r) - under, r.width, under), value, @min(size, 11.4), dial.color);
    }
}
