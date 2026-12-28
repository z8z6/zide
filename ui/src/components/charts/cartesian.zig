const std = @import("std");
const ui = @import("../controls.zig");
const common = @import("common.zig");
const Axis = @import("axis.zig");
const f = ui.f;
const rect = ui.rect;
pub const Curve = Axis.Curve;
pub const Kind = enum { area, bar, line };

pub fn Chart(comptime kind: Kind) type {
    return struct {
        const Self = @This();
        series: []const common.Series,
        labels: []const []const u8 = &.{},
        options: common.Options = .{},
        min: ?f32 = null,
        max: ?f32 = null,
        axes: bool = true,
        curve: Curve = .smooth,
        dots: bool = kind == .line,
        thickness: f32 = 2,
        opacity: f32 = 0.23,
        /// Fade the area towards its baseline. 0 is solid, 1 ends transparent.
        fade: f32 = 0,
        stacked: bool = false,
        horizontal: bool = false,
        bar_radius: f32 = 3,
        show_values: bool = false,

        pub fn paint(self: Self, canvas: anytype, bounds: ui.Rect) !?common.Hit {
            const c = canvas.clipped(bounds);
            if (c.clip.empty()) return null;
            const frame = try common.layout(c, bounds, self.series, self.options);
            const horizontal = kind == .bar and self.horizontal;
            const stacked = self.stacked and kind != .line;
            const plot = Axis.plotArea(frame.plot, horizontal, self.axes);
            if (plot.width < 16 or plot.height < 16) return frame.result(null);
            var count = self.labels.len;
            var visible: usize = 0;
            for (self.series) |s| {
                count = @max(count, s.values.len);
                if (!s.hidden) visible += 1;
            }
            const axis = Axis.range(self.series, count, stacked, self.min, self.max) orelse {
                try common.empty(c, plot);
                return frame.result(null);
            };
            try axis.paint(c, frame.plot, plot, count, self.labels, kind == .bar, horizontal, self.axes, self.options.grid);
            const hovered = nearest(plot, frame.pointer, count, kind == .bar, horizontal);
            const focus = hovered orelse self.options.selected;
            if (focus) |index| {
                if (index < count) {
                    if (kind == .bar) {
                        const size = if (horizontal) plot.height / f(count) else plot.width / f(count);
                        const offset = size * f(index);
                        const band = if (horizontal) rect(plot.x, plot.y + offset, plot.width, size) else rect(plot.x + offset, plot.y, size, plot.height);
                        try c.fill(band, ui.alpha(c.colors().ink, 0.05), 3);
                    } else try c.vline(Axis.position(plot, index, count, false), plot.y, plot.height, c.colors().dim);
                }
            }
            const sums = try c.scratch.alloc(Stack, if (stacked) count else 0);
            @memset(sums, .{});
            const amount = self.options.amount(c);
            var column: usize = 0;
            for (self.series, 0..) |s, j| {
                if (s.hidden) continue;
                const tint = frame.tint(c, s, j);
                const line = try c.scratch.alloc(f32, if (kind == .bar) 0 else count);
                const base = try c.scratch.alloc(f32, if (kind == .area and stacked) count else 0);
                @memset(line, std.math.nan(f32));
                @memset(base, std.math.nan(f32));
                for (0..count) |i| {
                    const sample = s.at(i) orelse continue;
                    const bottom: f64 = if (stacked) sums[i].add(sample) else 0;
                    const start = axis.ratio(bottom * amount);
                    const end = axis.ratio((bottom + sample) * amount);
                    if (kind == .bar) {
                        const slot = (if (horizontal) plot.height else plot.width) / f(count);
                        const group = @min(slot * 0.74, if (stacked) 59 else f(visible) * 41);
                        const stride = group / (if (stacked) 1 else f(visible));
                        const gap = @min(stride * 0.15, 3.5);
                        const offset = (f(i) + 0.5) * slot - group / 2 + (if (stacked) 0 else f(column) * stride) + gap / 2;
                        const extent = @abs(end - start);
                        if (extent == 0) continue;
                        const box = if (horizontal)
                            rect(plot.x + @min(start, end) * plot.width, plot.y + offset, extent * plot.width, stride - gap)
                        else
                            rect(plot.x + offset, ui.bottom(plot) - @max(start, end) * plot.height, stride - gap, extent * plot.height);
                        try c.fill(box, tint, @min(if (stacked) @as(f32, 1) else self.bar_radius, box.height * 0.5, box.width * 0.5));
                        if (self.show_values and amount == 1) try common.inlineLabel(c, box, try common.number(c, sample, self.options), tint);
                    } else {
                        line[i] = end;
                        if (stacked) base[i] = start;
                    }
                }
                if (kind != .bar) {
                    const stroke = @max(0.5, self.thickness);
                    const alpha = if (kind == .area) std.math.clamp(self.opacity, 0, 1) else 0;
                    if (count > 1 and self.curve == .step) {
                        try steps(c, plot, line, base, axis.ratio(0), stroke, alpha, self.fade, tint);
                    } else if (count > 1) {
                        try c.plot(plot, .{
                            .data = try Axis.samples(c.scratch, line, self.curve, plot.width),
                            .color = tint,
                            .thickness = stroke,
                            .area = alpha,
                            .fade = self.fade,
                            .baseline = axis.ratio(0),
                            .lower = if (stacked) try Axis.samples(c.scratch, base, self.curve, plot.width) else null,
                        });
                    }
                    const show = self.dots and plot.width / f(count) >= 8;
                    for (line, 0..) |v, i| {
                        if (!std.math.isFinite(v)) continue;
                        const hot = focus == i;
                        const isolated = (i == 0 or !std.math.isFinite(line[i - 1])) and (i + 1 == count or !std.math.isFinite(line[i + 1]));
                        if (!hot and !isolated and !show and !self.show_values) continue;
                        const p = position(plot, i, count, v, stroke);
                        if (self.show_values and amount == 1) {
                            const label = try common.number(c, s.values[i], self.options);
                            const w = c.font(.ui, 11).width(label) + 4;
                            if (w < plot.width / f(count)) {
                                const x = std.math.clamp(p.x - w / 2, plot.x, ui.right(plot) - w);
                                const y = if (p.y - plot.y < 19) p.y + 5 else p.y - 21;
                                try c.center(rect(x, y, w, 16), label, 11, tint);
                            }
                        }
                        if (!hot and !isolated and !show) continue;
                        if (hot) try common.dot(c, p, 5.7, c.colors().surface);
                        try common.dot(c, p, if (hot) 4 else 3, tint);
                    }
                }
                column += 1;
            }
            if (focus) |i| {
                if (i < count and (hovered != null or (self.options.pin_tooltip and frame.legend == null))) {
                    const anchor = if (hovered != null) frame.pointer else if (horizontal)
                        ui.Point{ .x = ui.cx(plot), .y = plot.y + plot.height * (f(i) + 0.5) / f(count) }
                    else
                        ui.Point{ .x = Axis.position(plot, i, count, kind == .bar), .y = ui.cy(plot) };
                    try common.seriesTip(c, anchor, self.series, self.labels, i, self.options);
                }
            }
            return frame.result(hovered);
        }
    };
}

fn position(plot: ui.Rect, i: usize, count: usize, v: f32, stroke: f32) ui.Point {
    return .{ .x = Axis.position(plot, i, count, false), .y = ui.bottom(plot) - stroke / 2 - (plot.height - stroke) * v };
}

/// A step holds the old value all the way to the next observation. Giving the
/// vertical edge its own segment also preserves its width at fractional DPI.
fn steps(c: anytype, plot: ui.Rect, line: []const f32, base: []const f32, zero: f32, stroke: f32, opacity: f32, fade: f32, tint: ui.Color) !void {
    for (1..line.len) |i| {
        if (!std.math.isFinite(line[i - 1]) or !std.math.isFinite(line[i])) continue;
        const a = position(plot, i - 1, line.len, line[i - 1], stroke);
        const b = position(plot, i, line.len, line[i], stroke);
        const corner = ui.Point{ .x = b.x, .y = a.y };
        if (opacity > 0) {
            const lower = if (base.len == 0) zero else base[i - 1];
            const y = ui.bottom(plot) - lower * plot.height;
            try c.fadeY(rect(a.x, @min(a.y, y), b.x - a.x, @abs(a.y - y)), ui.alpha(tint, tint[3] * opacity), if (y > a.y) fade else -fade);
        }
        try c.line(a, corner, stroke, tint);
        if (b.y != a.y) try c.line(corner, b, stroke, tint);
    }
}

const Stack = struct {
    positive: f64 = 0,
    negative: f64 = 0,
    fn add(self: *Stack, value: f32) f64 {
        const acc = if (value < 0) &self.negative else &self.positive;
        const old = acc.*;
        acc.* += value;
        return old;
    }
};

fn nearest(plot: ui.Rect, p: ui.Point, count: usize, is_bar: bool, horizontal: bool) ?usize {
    if (count == 0 or !plot.contains(p)) return null;
    const t = if (horizontal) (p.y - plot.y) / plot.height else (p.x - plot.x) / plot.width;
    return @min(count - 1, if (is_bar) ui.index(f(count) * t) else ui.index(@round(f(count - 1) * t)));
}

test "positive and negative stacks, monotone samples, gaps and picking" {
    const t = std.testing;
    const series = [_]common.Series{
        .{ .name = "A", .values = &.{ 3, -8, 10 } },
        .{ .name = "B", .values = &.{ 7, -3, 5 } },
    };
    const range = Axis.range(&series, 3, true, null, null).?;
    try t.expect(range.low <= -11 and range.high >= 15);
    try t.expectEqual(0, range.ratio(range.low));
    try t.expectEqual(1, range.ratio(range.high));
    const out = try Axis.samples(t.allocator, &.{ 0, 0.8, 0.3, std.math.nan(f32), 1 }, .smooth, 160);
    defer t.allocator.free(out);
    for (out[0..65]) |v| try t.expect(v >= 0 and v <= 0.8);
    try t.expect(std.math.isNan(out[70]));
    const b = rect(5, 10, 180, 100);
    try t.expectEqual(4, nearest(b, .{ .x = 174, .y = 23 }, 5, false, false).?);
    try t.expectEqual(0, nearest(b, .{ .x = 174, .y = 23 }, 5, true, true).?);
}
