const translate = @import("../../messages.zig").tr;
const std = @import("std");
const ui = @import("../controls.zig");
const rect = ui.rect;
const f = ui.f;

pub const Series = struct {
    name: []const u8,
    values: []const f32,
    color: ?ui.Color = null,
    hidden: bool = false,

    /// Short series and non-finite samples are gaps, never implicit zeros.
    pub fn at(self: Series, index: usize) ?f32 {
        if (index >= self.values.len or !std.math.isFinite(self.values[index])) return null;
        return self.values[index];
    }
};

pub const Value = struct {
    name: []const u8,
    value: f32,
    color: ?ui.Color = null,
    hidden: bool = false,
};

pub const Hit = union(enum) { point: usize, legend: usize };

pub const Options = struct {
    legend: bool = true,
    tooltip: bool = true,
    grid: bool = true,
    unit: []const u8 = "",
    decimals: u2 = 0,
    /// Highlight a point when the pointer leaves the chart.
    selected: ?usize = null,
    /// Show the values of the selected category even without a pointer.
    pin_tooltip: bool = false,
    /// Animate from 0 to 1 using the host's own time source.
    progress: f32 = 1,

    pub fn amount(self: Options, c: anytype) f32 {
        if (c.controls.reduce_motion or !std.math.isFinite(self.progress)) return 1;
        return std.math.clamp(self.progress, 0, 1);
    }
};

pub fn color(c: anytype, item: anytype, i: usize) ui.Color {
    if (item.color) |tint| return tint;
    return switch (i % 8) {
        0 => c.tone(0x6eabff, 0x3268ce),
        1 => c.tone(0x48d5bc, 0x088878),
        2 => c.tone(0xb69afd, 0x8456d3),
        3 => c.tone(0xffae68, 0xd87523),
        4 => c.tone(0xf48099, 0xc84969),
        5 => c.tone(0x95cc67, 0x578c29),
        6 => c.tone(0x77d4f2, 0x1685ad),
        else => c.tone(0xe6cc65, 0xa48508),
    };
}

pub fn label(c: anytype, labels: []const []const u8, i: usize) ![]const u8 {
    return if (i < labels.len) labels[i] else c.format("{d}", .{i + 1});
}

pub fn number(c: anytype, value: f32, options: Options) ![]const u8 {
    if (!std.math.isFinite(value)) return "—";
    return switch (options.decimals) {
        0 => c.format("{d:.0}{s}", .{ value, options.unit }),
        1 => c.format("{d:.1}{s}", .{ value, options.unit }),
        2 => c.format("{d:.2}{s}", .{ value, options.unit }),
        3 => c.format("{d:.3}{s}", .{ value, options.unit }),
    };
}

/// Only draw inline values when the complete string fits the mark.
pub fn inlineLabel(c: anytype, box: ui.Rect, text: []const u8, tint: ui.Color) !void {
    const size = 11.7;
    if (box.height < 16 or tint[3] < 0.85 or c.font(.strong, size).width(text) + 5 > box.width) return;
    try c.text(box, .{ .value = text, .size = size, .face = .strong, .centered = true, .color = ui.onColor(tint) });
}

pub fn dot(c: anytype, p: ui.Point, radius: f32, ink: ui.Color) !void {
    try c.fill(rect(p.x - radius, p.y - radius, radius * 2, radius * 2), ink, radius);
}

pub fn empty(c: anytype, r: ui.Rect) !void {
    try c.center(r, translate(.no_data), 12, c.colors().muted);
}

pub const Frame = struct {
    plot: ui.Rect,
    pointer: ui.Point,
    legend: ?usize = null,

    pub fn result(self: Frame, index: ?usize) ?Hit {
        if (self.legend) |i| return .{ .legend = i };
        if (index) |i| return .{ .point = i };
        return null;
    }

    pub fn tint(self: Frame, c: anytype, series: anytype, i: usize) ui.Color {
        const ink = color(c, series, i);
        return if (self.legend != null and self.legend.? != i) ui.alpha(ink, ink[3] * 0.24) else ink;
    }
};

pub fn layout(c: anytype, bounds: ui.Rect, entries: anytype, options: Options) !Frame {
    const pointer = c.controls.pointer;
    var frame = Frame{ .plot = bounds, .pointer = if (c.interactive and c.clip.contains(pointer)) pointer else ui.none };
    if (!options.legend or entries.len == 0 or bounds.height < 110 or bounds.width < 92) return frame;
    const font = c.font(.ui, 11.7);
    const per_row = @max(1, ui.index(bounds.width / 65));
    const rows = @min(@as(usize, if (bounds.height >= 180) 2 else 1), (entries.len - 1) / per_row + 1);
    const n = @min(entries.len, rows * per_row);
    const columns = (n + rows - 1) / rows;
    const y = ui.bottom(bounds) - 22 * f(rows);
    frame.plot.height -= 22 * f(rows) + 4;
    var cell: f32 = 0;
    for (entries[0..n]) |entry| cell = @max(cell, 30 + font.width(entry.name));
    cell = @min(cell, bounds.width / f(columns));
    for (entries[0..n], 0..) |entry, i| {
        const row = i / columns;
        const count = @min(columns, n - row * columns);
        const x = ui.cx(bounds) - cell * f(count) / 2 + cell * f(i % columns);
        const box = rect(x, y + 22 * f(row), cell, 22);
        const hot = box.contains(frame.pointer);
        if (hot) frame.legend = i;
        const text = try font.fit(c.scratch, entry.name, cell - 18);
        const left = ui.cx(box) - (font.width(text) + 14) / 2;
        try c.fill(rect(left, ui.cy(box) - 4, 8, 8), if (entry.hidden) c.colors().dim else color(c, entry, i), 2.5);
        try c.label(rect(left + 14, box.y, cell - 11, 22), text, 11.7, if (entry.hidden) c.colors().dim else if (hot) c.colors().ink else c.colors().sub);
    }
    return frame;
}

pub const TipRow = struct { label: []const u8, value: []const u8, color: ui.Color };

pub fn tooltip(c: anytype, at: ui.Point, title: []const u8, rows: []const TipRow) !void {
    const area = c.clip.inset(3);
    if (area.width < 96 or area.height < 54 or rows.len == 0) return;
    const n = @min(rows.len, ui.index((area.height - 33) / 20));
    const font = c.font(.ui, 11.7);
    const mono = c.font(.code, 11.7);
    var width = @max(126, font.width(title) + 22);
    var values: f32 = 0;
    for (rows[0..n]) |row| {
        const w = mono.width(row.value);
        values = @max(values, w);
        width = @max(width, font.width(row.label) + w + 52);
    }
    width = @min(area.width, @ceil(width));
    values = @min(width * 0.59, values + 3);
    const h = 33 + 20 * f(n);
    const x = if (at.x + width + 13 < ui.right(area)) at.x + 13 else @max(area.x, at.x - 13 - width);
    const y = std.math.clamp(at.y - 18, area.y, ui.bottom(area) - h);
    const box = rect(x, y, width, h);
    try c.dialogSurface(box, 7);
    try c.fittedTitle(rect(x + 10, y + 4, width - 20, 22), title, 11.9, .strong, c.colors().ink);
    for (rows[0..n], 0..) |row, i| {
        const top = y + 25 + 20 * f(i);
        try c.fill(rect(x + 10, top + 6, 7, 8), row.color, 2);
        try c.fittedTitle(rect(x + 23, top, width - values - 36, 20), row.label, 11.7, .ui, c.colors().sub);
        try c.text(rect(x + width - values - 9, top, values, 20), .{
            .value = try mono.fit(c.scratch, row.value, values),
            .size = 11.7,
            .face = .code,
            .right = true,
            .color = c.colors().ink,
        });
    }
}

pub fn seriesTip(c: anytype, at: ui.Point, series: []const Series, labels: []const []const u8, index: usize, options: Options) !void {
    if (!options.tooltip) return;
    const rows = try c.scratch.alloc(TipRow, series.len);
    var count: usize = 0;
    for (series, 0..) |s, i| {
        if (s.hidden) continue;
        const value = s.at(index) orelse continue;
        rows[count] = .{ .label = s.name, .value = try number(c, value, options), .color = color(c, s, i) };
        count += 1;
    }
    try tooltip(c, at, try label(c, labels, index), rows[0..count]);
}
