//! Axis scaling and interpolation do not depend on the renderer.
const std = @import("std");
const ui = @import("../controls.zig");
const common = @import("common.zig");
const Series = common.Series;
const f = ui.f;
const rect = ui.rect;
const Axis = @This();

pub const Curve = enum { linear, smooth, step };
low: f64,
high: f64,
ticks: usize = 4,

pub fn ratio(self: Axis, value: f64) f32 {
    return @floatCast(std.math.clamp((value - self.low) / (self.high - self.low), 0, 1));
}

/// Accumulate positive and negative stacks independently. Use wider arithmetic
/// than the input data so extreme finite samples do not overflow the scale.
pub fn range(series: []const Series, count: usize, stacked: bool, min: ?f32, max: ?f32) ?Axis {
    var low: f64 = 0;
    var high: f64 = 0;
    var any = false;
    for (0..count) |i| {
        var positive: f64 = 0;
        var negative: f64 = 0;
        for (series) |s| {
            if (s.hidden) continue;
            const v: f64 = s.at(i) orelse continue;
            any = true;
            if (stacked) {
                if (v >= 0) positive += v else negative += v;
            } else {
                positive = @max(positive, v);
                negative = @min(negative, v);
            }
        }
        high = @max(positive, high);
        low = @min(negative, low);
    }
    if (!any) return null;
    if (high == low) high = 1;
    const guess = (high - low) / 4;
    const power = std.math.pow(f64, 10, @floor(@log10(guess)));
    const fraction = guess / power;
    const step = power * @as(f64, if (fraction <= 1) 1 else if (fraction <= 2) 2 else if (fraction <= 2.5) 2.5 else if (fraction <= 5) 5 else 10);
    const lower = @floor(low / step) * step;
    const upper = @ceil(high / step) * step;
    const a: f64 = if (min) |v| v else lower;
    const b: f64 = if (max) |v| v else upper;
    if (!std.math.isFinite(a) or !std.math.isFinite(b) or b <= a) return null;
    return .{ .low = a, .high = b, .ticks = if (min != null or max != null) 4 else @intFromFloat(@round((upper - lower) / step)) };
}

fn tangent(a: f32, b: f32) f32 {
    return if (a * b <= 0) 0 else 2 * a * b / (a + b);
}

/// Monotone Hermite interpolation keeps turning points and flat stretches
/// inside their measured interval, without bridging missing observations.
pub fn samples(a: std.mem.Allocator, raw: []const f32, curve: Curve, width: f32) ![]const f32 {
    if (curve != .smooth or raw.len < 2) return raw;
    const steps = @min(32, ui.index(@ceil(width / f(raw.len - 1))));
    if (steps < 2) return raw;
    const out = try a.alloc(f32, (raw.len - 1) * steps + 1);
    for (0..raw.len - 1) |i| {
        const span = out[i * steps ..][0..steps];
        span[0] = raw[i];
        if (!std.math.isFinite(raw[i]) or !std.math.isFinite(raw[i + 1])) {
            @memset(span[1..], std.math.nan(f32));
            continue;
        }
        const d = raw[i + 1] - raw[i];
        const m0 = if (i == 0 or !std.math.isFinite(raw[i - 1])) d else tangent(raw[i] - raw[i - 1], d);
        const m1 = if (i + 2 >= raw.len or !std.math.isFinite(raw[i + 2])) d else tangent(d, raw[i + 2] - raw[i + 1]);
        for (1..steps) |j| {
            const t = f(j) / f(steps);
            span[j] = raw[i] + t * (m0 + t * (3 * d - 2 * m0 - m1 + t * (m0 + m1 - 2 * d)));
        }
    }
    out[out.len - 1] = raw[raw.len - 1];
    return out;
}

pub fn position(plot: ui.Rect, index: usize, count: usize, is_bar: bool) f32 {
    if (is_bar or count == 1) return plot.x + plot.width * (f(index) + 0.5) / f(count);
    return plot.x + plot.width * f(index) / f(count - 1);
}

pub fn plotArea(bounds: ui.Rect, horizontal: bool, axes: bool) ui.Rect {
    if (!axes) return bounds.inset(6);
    const left = @min(bounds.width * 0.24, if (horizontal) @as(f32, 64) else 40);
    return rect(bounds.x + left, bounds.y + 9, bounds.width - left - 14, bounds.height - 34);
}

fn tickText(c: anytype, value: f64, step: f64) ![]const u8 {
    if (@abs(value) < @abs(step) * 0.0001) return "0";
    if (@abs(value) >= 1e9) return c.format("{d:.1}B", .{value / 1e9});
    if (@abs(value) >= 1e6) return c.format("{d:.1}M", .{value / 1e6});
    if (@abs(value) >= 1000) return c.format("{d:.1}k", .{value / 1000});
    if (@abs(step) < 0.01) return c.format("{e:.1}", .{value});
    if (value == @round(value)) return c.format("{d:.0}", .{value});
    return if (step < 0.1 or step * 10 != @round(step * 10)) c.format("{d:.2}", .{value}) else c.format("{d:.1}", .{value});
}

pub fn paint(self: Axis, c: anytype, bounds: ui.Rect, plot: ui.Rect, count: usize, labels: []const []const u8, is_bar: bool, horizontal: bool, axes: bool, grid: bool) !void {
    const colors = c.colors();
    const step = (self.high - self.low) / @as(f64, @floatFromInt(self.ticks));
    const tick_stride = @max(1, ui.index(@ceil(f(self.ticks) * (if (horizontal) @as(f32, 44) else 17) / (if (horizontal) plot.width else plot.height))));
    for (0..self.ticks + 1) |i| {
        if (i % tick_stride != 0 and i != self.ticks) continue;
        const t = f(i) / f(self.ticks);
        const x = plot.x + plot.width * t;
        const y = ui.bottom(plot) - plot.height * t;
        if (grid) {
            if (horizontal) try c.vline(x, plot.y, plot.height, colors.line) else try c.hline(plot.x, y, plot.width, colors.line);
        }
        if (!axes) continue;
        const label = try tickText(c, self.low + @as(f64, @floatFromInt(i)) * step, step);
        if (horizontal) {
            try c.center(rect(x - 23, ui.bottom(plot) + 5, 46, 16), label, 10.4, colors.muted);
        } else {
            try c.text(rect(bounds.x, y - 8, plot.x - bounds.x - 7, 16), .{
                .value = label,
                .face = .code,
                .size = 10.3,
                .right = true,
                .color = colors.muted,
            });
        }
    }
    if (self.low < 0 and self.high > 0) {
        if (horizontal) try c.vline(plot.x + plot.width * self.ratio(0), plot.y, plot.height, colors.dim) else try c.hline(plot.x, ui.bottom(plot) - plot.height * self.ratio(0), plot.width, colors.dim);
    }
    if (!axes) return;
    const slots = @max(1, ui.index(if (horizontal) plot.height / 18 else plot.width / 37));
    const stride = if (slots >= count) 1 else (count - 1) / slots + 1;
    const available = if (horizontal) plot.x - bounds.x - 7 else @min(70, plot.width * f(stride) / f(count));
    const font = c.font(.ui, 10.9);
    for (0..count) |i| {
        if (i % stride != 0) continue;
        const value = try font.fit(c.scratch, try common.label(c, labels, i), available - 2);
        if (horizontal) {
            const y = plot.y + (f(i) + 0.5) / f(count) * plot.height;
            try c.text(rect(bounds.x, y - 8, available, 16), .{ .value = value, .size = 10.9, .right = true, .color = colors.muted });
        } else {
            const x = position(plot, i, count, is_bar);
            const left = std.math.clamp(x - available / 2, bounds.x, ui.right(bounds) - available);
            try c.center(rect(left, ui.bottom(plot) + 5, available, 16), value, 10.9, colors.muted);
        }
    }
}
