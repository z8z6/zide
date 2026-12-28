const std = @import("std");
const ui = @import("../controls.zig");
const common = @import("common.zig");
const f = ui.f;
const rect = ui.rect;
const tau: f32 = std.math.tau;

pub fn point(center: ui.Point, distance: f32, angle: f32) ui.Point {
    return .{ .x = center.x + distance * @sin(angle), .y = center.y - distance * @cos(angle) };
}

pub const Pointer = struct {
    distance: f32,
    angle: f32,

    pub fn init(center: ui.Point, p: ui.Point) Pointer {
        const x = p.x - center.x;
        const y = p.y - center.y;
        return .{ .distance = @sqrt(x * x + y * y), .angle = @mod(std.math.atan2(x, -y), tau) };
    }

    pub fn inside(p: Pointer, inner: f32, outer: f32, start: f32, sweep: f32) bool {
        return p.distance >= inner and p.distance <= outer and @mod(p.angle - start, tau) < sweep;
    }
};

const Stats = struct {
    total: f64 = 0,
    count: usize = 0,

    fn measure(values: []const common.Value, zeros: bool) Stats {
        var result: Stats = .{};
        for (values) |entry| {
            if (!valid(entry) or (!zeros and entry.value == 0)) continue;
            result.count += 1;
            result.total += entry.value;
        }
        return result;
    }
};

fn valid(v: common.Value) bool {
    return !v.hidden and std.math.isFinite(v.value) and v.value >= 0;
}

fn caption(c: anytype, center: ui.Point, radius: f32, text: []const u8, label: []const u8) !void {
    if (radius < 20) return;
    const w = radius * 1.77;
    const size = std.math.clamp(radius * 0.4, 12, 24);
    const show_label = label.len > 0 and radius >= 29;
    const value = try c.font(.strong, size).fit(c.scratch, text, w);
    try c.text(rect(center.x - w / 2, center.y - size * 0.7 - @as(f32, if (show_label) 8 else 0), w, size * 1.4), .{
        .value = value,
        .face = .strong,
        .size = size,
        .centered = true,
        .color = c.colors().ink,
    });
    if (show_label) try c.center(rect(center.x - w / 2, center.y + 4, w, 19), try c.font(.ui, 11.5).fit(c.scratch, label, w), 11.5, c.colors().muted);
}

fn showTip(c: anytype, v: common.Value, i: usize, options: common.Options, ratio: f32) !void {
    if (!options.tooltip) return;
    const rows = [_]common.TipRow{.{
        .color = common.color(c, v, i),
        .label = try c.format("{d:.1}%", .{ratio * 100}),
        .value = try common.number(c, v.value, options),
    }};
    try common.tooltip(c, c.controls.pointer, v.name, &rows);
}

pub const PieChart = struct {
    values: []const common.Value,
    options: common.Options = .{},
    /// Omit labels on slices that are too small to contain the text.
    label: enum { none, name, value, percent } = .none,
    /// 0 draws a pie. Values in (0, 1) leave a hole for the total.
    hole: f32 = 0,
    gap: f32 = 2,
    start: f32 = 0,
    angle: f32 = tau,
    center_text: ?[]const u8 = null,
    center_label: []const u8 = "总计",

    pub fn paint(self: PieChart, canvas: anytype, bounds: ui.Rect) !?common.Hit {
        const c = canvas.clipped(bounds);
        if (c.clip.empty()) return null;
        const frame = try common.layout(c, bounds, self.values, self.options);
        const b = frame.plot;
        const stats = Stats.measure(self.values, false);
        if (stats.total <= 0 or self.angle <= 0) {
            try common.empty(c, b);
            return frame.result(null);
        }
        const center = ui.Point{ .x = ui.cx(b), .y = ui.cy(b) };
        const radius = @min(b.width, b.height) / 2 - 6;
        if (radius < 6) return frame.result(null);
        const inner = radius * std.math.clamp(self.hole, 0, 0.94);
        const pointer = Pointer.init(center, frame.pointer);
        const span = @min(tau, self.angle) * self.options.amount(c);
        const gap = if (stats.count > 1) @max(0, self.gap) / radius else 0;
        var cursor = self.start;
        var hovered: ?usize = null;
        for (self.values, 0..) |entry, i| {
            if (!valid(entry) or entry.value == 0) continue;
            const size = span * @as(f32, @floatCast(entry.value / stats.total));
            const spacing = @min(gap, size * 0.35);
            const start = cursor + spacing * 0.5;
            const sweep = size - spacing;
            const hot = pointer.inside(inner, radius, start, sweep);
            if (hot) hovered = i;
            const active = hot or frame.legend == i or (self.options.selected == i and pointer.distance > radius);
            const tint = frame.tint(c, entry, i);
            try c.sector(center, inner, if (active) radius + 4 else radius, start, sweep, tint);
            if (self.label != .none and self.options.amount(c) == 1) {
                const distance = @max(radius * 0.62, (radius + inner) / 2);
                const p = point(center, distance, start + sweep / 2);
                const limit = @min(distance - inner, radius - distance, distance * @sin(@min(sweep, std.math.pi) / 2));
                const text = switch (self.label) {
                    .name => entry.name,
                    .value => try common.number(c, entry.value, self.options),
                    .percent => try c.format("{d:.0}%", .{100 * (entry.value / stats.total)}),
                    .none => unreachable,
                };
                const w = @max(0, 2 * (limit - 3));
                try common.inlineLabel(c, rect(p.x - w / 2, p.y - w / 2, w, w), text, tint);
            }
            cursor += size;
        }
        const selected = hovered orelse frame.legend orelse self.options.selected;
        if (selected != null and selected.? < self.values.len and valid(self.values[selected.?])) {
            const v = self.values[selected.?];
            try caption(c, center, inner, try common.number(c, v.value, self.options), v.name);
        } else if (inner >= 20) {
            try caption(c, center, inner, self.center_text orelse try c.format("{d:.0}{s}", .{ stats.total, self.options.unit }), c.tr(self.center_label));
        }
        if (hovered) |i| {
            const v = self.values[i];
            try showTip(c, v, i, self.options, @floatCast(v.value / stats.total));
        }
        return frame.result(hovered);
    }
};

pub const RadialChart = struct {
    values: []const common.Value,
    options: common.Options = .{},
    max: f32 = 100,
    hole: f32 = 0.44,
    gap: f32 = 4,
    start: f32 = 0,
    angle: f32 = tau,
    rounded: bool = true,
    stacked: bool = false,
    center_text: ?[]const u8 = null,
    center_label: []const u8 = "",

    pub fn paint(self: RadialChart, canvas: anytype, bounds: ui.Rect) !?common.Hit {
        const c = canvas.clipped(bounds);
        if (c.clip.empty()) return null;
        const frame = try common.layout(c, bounds, self.values, self.options);
        const b = frame.plot;
        const stats = Stats.measure(self.values, true);
        if (stats.count == 0 or !std.math.isFinite(self.max) or self.max <= 0 or self.angle <= 0) {
            try common.empty(c, b);
            return frame.result(null);
        }
        const radius = @min(b.width, b.height) / 2 - 5;
        if (radius < 6) return frame.result(null);
        const center = ui.Point{ .x = ui.cx(b), .y = ui.cy(b) };
        const pointer = Pointer.init(center, frame.pointer);
        const rings = if (self.stacked) 1 else stats.count;
        const hole = std.math.clamp(self.hole, 0, 0.94) * radius;
        const step = (radius - hole) / f(rings);
        const width = step - if (rings > 1) std.math.clamp(self.gap, 0, step * 0.7) else 0;
        const span = @min(self.angle, tau);
        const amount = self.options.amount(c);
        var cursor: f32 = 0;
        var ring: usize = 0;
        if (self.stacked) try c.sector(center, hole, radius, self.start, span, ui.alpha(c.colors().muted, 0.14));
        var hovered: ?usize = null;
        for (self.values, 0..) |v, i| {
            if (!valid(v)) continue;
            const outer = radius - f(ring) * step;
            const inner = outer - width;
            if (!self.stacked) try c.sector(center, inner, outer, self.start, span, ui.alpha(c.colors().muted, 0.14));
            const remaining = @max(0, span - cursor);
            const size = @min(remaining, span * @min(1, v.value / self.max) * amount);
            const pad = if (self.stacked) @min(size * 0.3, @max(0, self.gap) / radius) else 0;
            const start = self.start + cursor + pad * 0.5;
            const sweep = size - pad;
            const hot = pointer.inside(inner, outer, start, if (self.stacked) sweep else span);
            if (hot) hovered = i;
            const color = frame.tint(c, v, i);
            try c.sector(center, inner, outer, start, sweep, color);
            if (!self.stacked and self.rounded and sweep > 0 and sweep < tau) {
                const distance = inner + width / 2;
                try common.dot(c, point(center, distance, start), width / 2, color);
                try common.dot(c, point(center, distance, start + sweep), width / 2, color);
            }
            if (hot or frame.legend == i or self.options.selected == i) {
                try c.sector(center, inner, outer, start, sweep, ui.alpha(c.colors().ink, 0.17));
            }
            if (self.stacked) cursor += size else ring += 1;
        }
        const selected = hovered orelse frame.legend orelse self.options.selected;
        if (selected != null and selected.? < self.values.len and valid(self.values[selected.?])) {
            const v = self.values[selected.?];
            try caption(c, center, hole, try common.number(c, v.value, self.options), v.name);
        } else if (self.center_text) |text| {
            try caption(c, center, hole, text, c.tr(self.center_label));
        } else {
            try caption(c, center, hole, try c.format("{d:.0}{s}", .{ stats.total / @as(f64, @floatFromInt(if (self.stacked) 1 else stats.count)), self.options.unit }), c.tr(self.center_label));
        }
        if (hovered) |i| try showTip(c, self.values[i], i, self.options, self.values[i].value / self.max);
        return frame.result(hovered);
    }
};

test "clockwise hit testing wraps through twelve o'clock and respects the hole" {
    const t = std.testing;
    const center = ui.Point{ .x = 50, .y = 50 };
    const p = Pointer.init(center, point(center, 8, 0.2));
    try t.expect(p.inside(6, 10, tau - 0.3, 0.7));
    try t.expect(!p.inside(9, 10, 0, tau));
    try t.expect(!p.inside(0, 10, 0.6, 0.8));
}
