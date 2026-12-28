//! One axis per label. A missing vertex breaks the two adjacent edges.
const std = @import("std");
const ui = @import("../controls.zig");
const common = @import("common.zig");
const polar = @import("polar.zig");
const f = ui.f;
const rect = ui.rect;
const Radar = @This();
const tau: f32 = std.math.tau;

series: []const common.Series,
labels: []const []const u8,
options: common.Options = .{},
max: ?f32 = null,
levels: u8 = 4,
circular: bool = false,
dots: bool = true,
opacity: f32 = 0.2,
thickness: f32 = 1.8,

pub fn paint(self: Radar, canvas: anytype, bounds: ui.Rect) !?common.Hit {
    const c = canvas.clipped(bounds);
    if (c.clip.empty()) return null;
    const frame = try common.layout(c, bounds, self.series, self.options);
    const b = frame.plot;
    const n = self.labels.len;
    var peak: f32 = 0;
    var any = false;
    for (self.series) |s| {
        if (s.hidden) continue;
        for (0..n) |i| if (s.at(i)) |value| {
            peak = @max(peak, value);
            any = true;
        };
    }
    const max = self.max orelse @max(1, peak);
    if (n < 3 or !any or !std.math.isFinite(max) or max <= 0) {
        try common.empty(c, b);
        return frame.result(null);
    }
    const center = ui.Point{ .x = ui.cx(b), .y = ui.cy(b) };
    const radius = @min(b.width / 2 - 48, b.height / 2 - 21);
    if (radius < 6) return frame.result(null);
    const step = tau / f(n);
    const pointer = polar.Pointer.init(center, frame.pointer);
    const hovered: ?usize = if (pointer.distance <= radius + 6) ui.index(@round(pointer.angle / step)) % n else null;
    const focus = hovered orelse self.options.selected;
    const levels = std.math.clamp(self.levels, 1, 12);
    const colors = c.colors();
    if (self.options.grid) {
        for (1..@as(usize, levels) + 1) |j| {
            const distance = radius * f(j) / f(levels);
            if (self.circular) {
                try c.sector(center, @max(0, distance - 0.8), distance, 0, tau, colors.edge);
            } else {
                for (0..n) |i| try c.line(polar.point(center, distance, step * f(i)), polar.point(center, distance, step * f((i + 1) % n)), 0.8, colors.edge);
            }
        }
    }
    for (self.labels, 0..) |text, i| {
        const angle = step * f(i);
        const end = polar.point(center, radius, angle);
        if (self.options.grid or focus == i) try c.line(center, end, 0.85, if (focus == i) colors.muted else colors.line);
        const p = polar.point(center, radius + 13, angle);
        const width = @min(68, 2 * (b.width / 2 - @abs(center.x - p.x)));
        const cell = rect(p.x - width / 2, p.y - 8, width, 16);
        try c.center(cell, try c.font(.ui, 11.4).fit(c.scratch, text, width - 2), 11.4, if (focus == i) colors.ink else colors.sub);
    }
    const fan = ui.mid(b, radius * 2 + 4, radius * 2 + 4);
    const points = try c.scratch.alloc(?ui.Point, n);
    for (self.series, 0..) |s, j| {
        if (s.hidden) continue;
        const tint = frame.tint(c, s, j);
        for (points, 0..) |*p, i| {
            p.* = if (s.at(i)) |value|
                polar.point(center, radius * std.math.clamp(value / max, 0, 1) * self.options.amount(c), step * f(i))
            else
                null;
        }
        for (points, 0..) |p, i| {
            const a = p orelse continue;
            const next = points[(i + 1) % n] orelse continue;
            if (self.opacity > 0) try c.fan(fan, a, next, ui.alpha(tint, tint[3] * self.opacity));
            try c.line(a, next, self.thickness, tint);
        }
        for (points, 0..) |p, i| {
            const v = p orelse continue;
            if (self.dots or focus == i) try common.dot(c, v, if (focus == i) 4.2 else 2.7, tint);
        }
    }
    if (focus) |i| {
        if (i < n and (hovered != null or (self.options.pin_tooltip and frame.legend == null))) {
            const anchor = if (hovered != null) frame.pointer else polar.point(center, radius * 0.75, f(i) * step);
            try common.seriesTip(c, anchor, self.series, self.labels, i, self.options);
        }
    }
    return frame.result(hovered);
}
