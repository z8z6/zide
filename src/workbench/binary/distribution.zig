//! The histogram and the hex matrix share one set of exact byte counts.
//! The matrix keeps even a single occurrence visible next to a dominant byte.
const std = @import("std");
const ui = @import("../interface.zig");
const Model = @import("../../editor/binary/model.zig");
const action = @import("panel.zig").action;
const rect = ui.rect;
const f = ui.f;
const alpha = ui.alpha;
const digits = "0123456789ABCDEF";

fn tr(zh: []const u8, en: []const u8) []const u8 {
    return if (ui.i18n.language() == .zh) zh else en;
}

const Chart = struct {
    stats: *const Model.Distribution,
    current: u8,
    peak: u32,
    hover: ?u8,

    fn label(chart: Chart, c: ui.Canvas, byte: u8) ![]const u8 {
        const count = chart.stats.counts[byte];
        const percentage = f(count) * 100 / f(@max(chart.stats.scanned, 1));
        return c.format("0x{X:0>2}    {d}    {d:.2}%", .{ byte, count, percentage });
    }

    fn hit(chart: Chart, c: ui.Canvas, box: ui.Rect, byte: u8) !void {
        if (!c.interactive) return;
        const hint = if (box.contains(c.controls.pointer)) try chart.label(c, byte) else "";
        _ = try c.hit(box, action(.{ .sample = byte }), hint);
    }

    fn bars(chart: Chart, c: ui.Canvas, b: ui.Rect) !void {
        const p = c.colors();
        const plot = rect(b.x + 9, b.y + 2, b.width - 18, b.height - 18);
        if (plot.empty()) return;
        const dx = plot.width / 256;
        const y = ui.bottom(plot);
        try c.hline(plot.x, y, plot.width, p.edge);
        const mark = chart.hover orelse chart.current;
        for (chart.stats.counts, 0..) |count, i| {
            const x = plot.x + f(i) * dx;
            const byte: u8 = @intCast(i);
            if (i % 64 == 0) {
                try c.vline(x, plot.y, plot.height, alpha(p.muted, 0.17));
                try c.code(rect(x, y + 2, 28, 14), try c.format("{X:0>2}", .{i}), 10, p.muted);
            }
            try chart.hit(c, rect(x, plot.y, dx, plot.height), byte);
            if (count == 0) continue;
            const height = @max(1, plot.height * f(count) / f(chart.peak));
            const w = if (dx >= 3) dx - 1 else dx;
            try c.fill(rect(x, y - height, w, height), if (mark == i) p.gold else alpha(p.sky, 0.8), 0);
        }
        try c.code(rect(ui.right(plot) - 13, y + 2, 15, 14), "FF", 10, p.muted);
    }

    fn matrix(chart: Chart, c: ui.Canvas, b: ui.Rect) !void {
        const p = c.colors();
        const x_axis = b.height > 142 and b.width > 160;
        const y_axis = b.width > 145 and b.height > 170;
        const left: f32 = if (y_axis) 21 else 7;
        const top: f32 = if (x_axis) 17 else 3;
        const dx = (b.width - left - 7) / 16;
        const dy = (b.height - top - 4) / 16;
        if (@min(dx, dy) < 1) return;
        const gap: f32 = if (@min(dx, dy) >= 11) 2 else 1;
        for (0..16) |i| {
            const label_text = digits[i..][0..1];
            if (x_axis) try c.center(rect(b.x + left + dx * f(i), b.y, dx, top), label_text, @min(11, dx), if (i == chart.current % 16) p.sky else p.muted);
            if (y_axis) try c.center(rect(b.x, b.y + top + dy * f(i), left, dy), label_text, @min(11, dy), if (i == chart.current / 16) p.sky else p.muted);
        }
        const low = ui.mix(p.surface, p.muted, 0.1);
        for (chart.stats.counts, 0..) |count, i| {
            const cell = rect(b.x + left + dx * f(i % 16), b.y + top + dy * f(i / 16), dx, dy);
            const byte: u8 = @intCast(i);
            try chart.hit(c, cell, byte);
            const level = @sqrt(f(count) / f(chart.peak));
            const fill = if (count == 0) low else ui.mix(low, p.aqua, 0.17 + level * 0.83);
            const box = cell.inset(gap * 0.5);
            const radius = @min(2.5, @min(dx, dy) * 0.2);
            if (chart.current == byte or chart.hover == byte) {
                try c.border(box, if (chart.current == i) p.gold else p.ink, radius, fill);
            } else try c.fill(box, fill, radius);
            if (dx >= 26 and dy >= 18) {
                const value = try c.format("{X:0>2}", .{byte});
                try c.center(box, value, 10.5, if (level > 0.45) p.field else p.ink);
            }
        }
    }
};

pub fn paint(model: *const Model, state: *const Model.Distribution, c: ui.Canvas, b: ui.Rect, show_info: bool) !void {
    const p = c.colors();
    if (state.scanned == 0) {
        try c.center(b, tr("文件为空", "Empty file"), 12, p.muted);
        return;
    }
    const over = c.controls.hover;
    const chart = Chart{
        .stats = state,
        .current = model.bytes[model.cursor],
        .peak = std.mem.max(u32, &state.counts),
        .hover = if (c.interactive and over != null and over.? == .binary and over.?.binary == .sample) over.?.binary.sample else null,
    };
    const heading = rect(b.x, b.y, b.width, if (show_info and b.height > 95) 28 else 0);
    if (heading.height > 0) {
        try c.coat(heading, p.bar, 0, 0.65);
        const value = try chart.label(c, chart.hover orelse chart.current);
        const status = if (model.distributionPending())
            try c.format("{s} {d:.0}%", .{ tr("已统计", "Counted"), 100 * f(state.scanned) / f(model.bytes.len) })
        else
            try c.format("{d} B", .{state.scanned});
        const status_width = c.font(.ui, 11).width(status) + 12;
        const show_status = b.width > status_width + c.font(.code, 12).width(value) + 18;
        try c.fittedTitle(rect(heading.x + 10, heading.y, b.width - 12 - if (show_status) status_width else 0, 28), value, 12, .code, p.ink);
        if (show_status) try c.label(rect(ui.right(b) - status_width, heading.y, status_width, 28), status, 11, p.muted);
    }
    if (model.distributionPending()) {
        try c.hline(b.x, @max(b.y, ui.bottom(heading) - 1), b.width * f(state.scanned) / f(model.bytes.len), p.aqua);
    }
    const footer: f32 = if (show_info and b.height > 166) 24 else 0;
    const body = rect(b.x, ui.bottom(heading), b.width, b.height - heading.height - footer);
    const bars = b.width >= 274 and (body.height >= 253 or body.height < 128);
    const bar_h = if (!bars) 0 else if (body.height < 128) body.height else std.math.clamp(body.height * 0.26, 60, 120);
    if (bar_h > 0) try chart.bars(c, rect(body.x, body.y + 3, body.width, bar_h - 3));
    if (body.height > bar_h) try chart.matrix(c, rect(body.x, body.y + bar_h, body.width, body.height - bar_h));
    if (footer > 0) {
        const y = ui.bottom(body);
        for (0..5) |i| try c.fill(rect(b.x + 9 + f(i) * 10, y + 8, 8, 8), ui.mix(p.surface, p.aqua, 0.15 + 0.21 * f(i)), 1);
        try c.fittedTitle(rect(b.x + 65, y, b.width - 72, footer), tr("低 → 高", "Low → high"), 11, .ui, p.muted);
    }
}
