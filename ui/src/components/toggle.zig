//! A label is optional. The whole row is a target for pointer and keyboard input.
const std = @import("std");
const ui = @import("controls.zig");
const State = @import("state.zig");
const Toggle = @This();

checked: bool = false,
label: []const u8 = "",
position: ?f32 = null,
last_paint: f32 = 0,

pub fn flip(self: *Toggle) void {
    self.checked = !self.checked;
}

pub fn paint(self: *Toggle, canvas: anytype, r: ui.Rect, state: State) !void {
    if (r.empty()) return;
    const c = canvas.clipped(r);
    const colors = c.colors();
    const target: f32 = if (self.checked) 1 else 0;
    const dt = std.math.clamp(c.time - self.last_paint, 0, 0.2);
    const position = if (c.controls.reduce_motion) target else ui.damp(self.position orelse target, target, dt, 25);
    self.position = position;
    self.last_paint = c.time;
    const width = @min(r.width - 4, 35);
    const h = @min(r.height - 4, 19, width * 0.56);
    if (h < 5) return;
    const track = ui.rect(ui.right(r) - width - 2, ui.cy(r) - h * 0.5, width, h);
    var interaction = state;
    interaction.selected = false;
    const off = c.resolve(.toggle, interaction);
    interaction.selected = true;
    const on = c.resolve(.toggle, interaction);
    const finish = if (self.checked) on else off;
    if (self.label.len != 0) try c.fittedTitle(ui.rect(r.x, r.y, r.width - width - 14, r.height), c.tr(self.label), finish.font_size orelse 12.8, .ui, finish.color);
    const recessed = finish.material == .matte;
    const radius = finish.corner(h * 0.5);
    if (state.focused and !state.disabled) {
        // A thin gap keeps the keyboard indicator visible even when the
        // active track has the same graphite tint as the focus ring.
        const margin = if (recessed) 2 / @max(1, c.scale) else 2;
        try c.fill(track.inset(-margin), colors.focus, radius + margin);
        if (recessed) try c.fill(track.inset(-margin * 0.5), finish.border, radius + margin * 0.5);
    }
    const ink = ui.mix(off.background, on.background, position);
    const bg = if (state.disabled) ui.mix(colors.surface, ink, 0.38) else ui.mix(ink, colors.ink, if (state.hovered) 0.09 else 0);
    if (recessed) {
        try ui.Surface.recessWith(c, track, radius, bg, null, state.hoverAmount(), 0.47 * finish.intensity);
    } else try c.material(track, bg, radius, finish.material, finish.intensity);
    const knob = h - 5;
    const k = if (state.pressed and !state.disabled) knob + 2 else knob;
    const start = track.x + 2.5 + (width - k - 5) * position;
    interaction.selected = self.checked;
    const thumb = c.resolve(.knob, interaction);
    interaction.focused = false; // The track already carries the keyboard focus ring.
    _ = try ui.Keycap.surface(c, ui.rect(start - 0.6, track.y + 1.9, k + 1.2, knob + 1.2), .{
        .profile = .knob,
        .resolved = thumb,
        .travel = 1.2,
        .radius = thumb.corner(h * 0.5),
        .relief = 0.72,
    }, interaction);
}

pub fn paintCheckbox(self: *const Toggle, canvas: anytype, r: ui.Rect, state: State) !void {
    if (r.empty()) return;
    const c = canvas.clipped(r);
    const colors = c.colors();
    const square = ui.mid(ui.rect(r.x, r.y, 20, r.height), 15, 15);
    var interaction = state;
    interaction.selected = self.checked;
    const indicator = c.resolve(.indicator, interaction);
    const top = try ui.Keycap.surface(c, square, .{
        .profile = .knob,
        .resolved = indicator,
        .travel = 1.4,
        .radius = indicator.corner(3.5),
        .latched = self.checked,
    }, state);
    if (self.checked) try c.icon(top, .check, 13, if (state.disabled) colors.dim else ui.rgb(0xffffff));
    try c.fittedTitle(ui.rect(r.x + 26, r.y, r.width - 26, r.height), c.tr(self.label), indicator.font_size orelse 12.6, .ui, indicator.color);
}
