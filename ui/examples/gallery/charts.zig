//! The six charts consume ordinary slices. All values on this page are sample data.
const translate = @import("strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const UI = @import("zide_ui");
const Chart = UI.Charts;
const Canvas = @import("types.zig").Canvas;
const ui = UI.controls;
const rect = ui.rect;
const f = ui.f;
const Gallery = @This();

const titles = [_][]const u8{ "面积图", "柱状图", "折线图", "饼图", "雷达图", "径向图" };
const names = [_][]const u8{ "Area", "Bar", "Line", "Pie", "Radar", "Radial" };

variant: bool = false,
hidden: [6][4]bool = @splat(@splat(false)),
selected: [6]?usize = @splat(null),
hits: [6]?Chart.Hit = @splat(null),
scroll: f32 = 0,
max_scroll: f32 = 0,
since: f32 = 0,

pub fn activate(self: *Gallery, i: usize) void {
    if (self.hits[i]) |hit| switch (hit) {
        .legend => |j| {
            self.hidden[i][j] = !self.hidden[i][j];
            if ((i == 3 or i == 5) and self.selected[i] == j) self.selected[i] = null;
        },
        .point => |j| self.selected[i] = if (self.selected[i] == j) null else j,
    };
}

/// Use the same selection for pointer and keyboard users.
pub fn select(self: *Gallery, i: usize, forward: bool) void {
    const count: usize = switch (i) {
        3 => 4,
        5 => 3,
        else => 6,
    };
    var j = self.selected[i] orelse if (forward) count - 1 else 0;
    for (0..count) |_| {
        j = if (forward) (j + 1) % count else (j + count - 1) % count;
        if ((i == 3 or i == 5) and self.hidden[i][j]) continue;
        self.selected[i] = j;
        return;
    }
    self.selected[i] = null;
}

pub fn wheel(self: *Gallery, delta: f32) void {
    self.scroll = std.math.clamp(self.scroll + 58 * delta, 0, self.max_scroll);
}

pub fn paint(self: *Gallery, canvas: Canvas, area: ui.Rect) !void {
    if (area.empty()) return;
    const c = canvas.clipped(area);
    const columns: usize = if (area.width > 843) 3 else if (area.width > 535) 2 else 1;
    const rows = 6 / columns;
    const gap: f32 = 14;
    const height = std.math.clamp((area.height - gap * f(rows - 1)) / f(rows), 250, 392);
    const total = f(rows) * (height + gap) - gap;
    self.max_scroll = @max(0, total - area.height);
    const gutter: f32 = if (self.max_scroll > 0) 8 else 0;
    const width = @max(0, area.width - gutter - gap * f(columns - 1)) / f(columns);
    const focused: ?usize = if (c.controls.keyboard) |action| (if (action == .chart) action.chart else null) else null;
    if (focused) |i| {
        const top = f(i / columns) * (height + gap);
        const visible = @min(height, area.height);
        self.scroll = std.math.clamp(self.scroll, @max(0, top + visible - area.height), top);
    }
    self.scroll = @min(self.scroll, self.max_scroll);
    self.hits = @splat(null);
    for (0..6) |i| {
        const box = rect(area.x + f(i % columns) * (width + gap), area.y + f(i / columns) * (height + gap) - self.scroll, width, height);
        if (box.intersect(c.clip).empty()) continue;
        try ui.Surface.frameStyle(c, box, c.resolve(.card, .{ .focused = focused == i }), 6);
        const header = rect(box.x + 17, box.y + 11, box.width - 34, 25);
        try c.strong(header, c.tr(titles[i]), 14.6, c.colors().ink);
        if (UI.i18n.language() == .zh) try c.text(header, .{ .value = names[i], .face = .code, .size = 11.5, .right = true, .color = c.colors().muted });
        const plot = rect(box.x + 11, box.y + 49, box.width - 22, box.height - 60);
        _ = try c.hit(plot, .{ .chart = i }, "");
        const progress = ui.ease((c.time - self.since - f(i) * 0.035) / 0.48);
        var content = c;
        if (focused != null) content.interactive = false;
        self.hits[i] = try self.draw(content, plot, i, progress);
    }
    if (self.max_scroll > 0) {
        const h = area.height * area.height / total;
        try c.fill(rect(ui.right(area) - 3, area.y + self.scroll * (area.height - h) / self.max_scroll, 3, h), c.scrollThumb(0, false), 2);
    }
}

fn draw(self: *Gallery, c: Canvas, b: ui.Rect, i: usize, progress: f32) !?Chart.Hit {
    const months = [_][]const u8{ translate(.jan), translate(.feb), translate(.mar), translate(.apr), translate(.may), translate(.jun) };
    const alternate = self.variant;
    const hidden = self.hidden[i];
    const options = Chart.Options{
        .selected = self.selected[i],
        .progress = progress,
        .pin_tooltip = true,
        .unit = if (i == 5) "%" else "",
    };
    const blue = c.tone(0x78adff, 0x356dd1);
    const green = c.tone(0x50d4be, 0x008677);
    const purple = c.tone(0xbb9afa, 0x8850cb);
    const orange = c.tone(0xffb171, 0xd07628);
    switch (i) {
        0 => return (Chart.AreaChart{
            .labels = &months,
            .series = &.{
                .{ .name = translate(.desktop), .values = &.{ 110, 174, 136, 248, 202, 280 }, .hidden = hidden[0] },
                .{ .name = translate(.mobile), .values = &.{ 55, 96, 75, 116, 101, 147 }, .hidden = hidden[1] },
            },
            .options = options,
            .stacked = alternate,
            .opacity = if (alternate) 0.48 else 0.44,
            .fade = if (alternate) 0 else 0.93,
        }).paint(c, b),
        1 => return (Chart.BarChart{
            .labels = &months,
            .series = &.{
                .{ .name = translate(.current), .values = &.{ 72, 116, 82, 148, 89, 135 }, .color = purple, .hidden = hidden[0] },
                .{ .name = translate(.previous), .values = if (alternate) &.{ 57, -66, 52, 37, -47, 45 } else &.{ 46, 75, 99, 80, 54, 91 }, .color = blue, .hidden = hidden[1] },
            },
            .options = options,
            .horizontal = alternate,
            .stacked = alternate,
            .show_values = alternate,
        }).paint(c, b),
        2 => return (Chart.LineChart{
            .labels = &months,
            .series = &.{
                .{ .name = translate(.read), .values = &.{ 157, 283, 171, 246, 202, 350 }, .color = green, .hidden = hidden[0] },
                .{ .name = translate(.write), .values = &.{ 63, 147, 117, 70, 141, 118 }, .color = orange, .hidden = hidden[1] },
            },
            .options = options,
            .curve = if (alternate) .step else .smooth,
        }).paint(c, b),
        3 => return (Chart.PieChart{
            .values = &.{
                .{ .name = translate(.source), .value = 375, .hidden = hidden[0] },
                .{ .name = translate(.assets), .value = 260, .hidden = hidden[1] },
                .{ .name = translate(.docs), .value = 182, .hidden = hidden[2] },
                .{ .name = translate(.other), .value = 125, .hidden = hidden[3] },
            },
            .options = options,
            .hole = if (alternate) 0 else 0.64,
            .center_label = sharedText(.files),
            .label = if (alternate) .percent else .none,
        }).paint(c, b),
        4 => return (Chart.RadarChart{
            .labels = &.{ translate(.latency), translate(.throughput), translate(.stability), translate(.scale), translate(.power), translate(.capacity) },
            .series = &.{
                .{ .name = translate(.plan_a), .values = &.{ 85, 60, 91, 69, 65, 96 }, .color = purple, .hidden = hidden[0] },
                .{ .name = translate(.plan_b), .values = &.{ 58, 91, 61, 90, 83, 53 }, .color = green, .hidden = hidden[1] },
            },
            .options = options,
            .max = 100,
            .circular = alternate,
            .dots = !alternate,
        }).paint(c, b),
        5 => return (Chart.RadialChart{
            .values = &.{
                .{ .name = translate(.design), .value = if (alternate) 36 else 86, .hidden = hidden[0] },
                .{ .name = translate(.build), .value = if (alternate) 30 else 72, .hidden = hidden[1] },
                .{ .name = translate(.tests), .value = if (alternate) 18 else 53, .color = orange, .hidden = hidden[2] },
            },
            .options = options,
            .stacked = alternate,
            .hole = if (alternate) 0.70 else 0.46,
            .angle = if (alternate) 1.5 * std.math.pi else std.math.tau,
            .start = if (alternate) -0.75 * std.math.pi else 0,
            .center_label = if (alternate) translate(.progress) else translate(.average),
        }).paint(c, b),
        else => unreachable,
    }
}
