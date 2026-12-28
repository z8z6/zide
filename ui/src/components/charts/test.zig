const std = @import("std");
const t = std.testing;
const Draw = @import("../../draw_list.zig");
const ui = @import("../controls.zig");
const charts = @import("root.zig");
const Kit = ui.Toolkit(enum { none });

fn finite(r: ui.Rect) bool {
    return std.math.isFinite(r.x) and std.math.isFinite(r.y) and std.math.isFinite(r.width) and std.math.isFinite(r.height);
}

test "all six charts render with an unrelated canvas, clipping, hover and empty datasets" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    var controls = Kit.Controls{ .allocator = t.allocator, .pointer = .{ .x = 202, .y = 117 } };
    defer controls.deinit();
    const b = ui.rect(0, 0, 300, 250);
    const c = Kit.Canvas{ .clip = b, .controls = &controls, .time = 0, .scale = 1.5, .scratch = arena.allocator(), .list = &list };
    const labels = &.{ "A", "B", "C", "D", "E" };
    const series = [_]charts.Series{
        .{ .name = "A", .values = &.{ 5, 0, std.math.nan(f32), -2, 7 } },
        .{ .name = "B", .values = &.{ 3, 2, 4, -3 } },
    };
    const values = [_]charts.Value{
        .{ .name = "甲", .value = 75 },
        .{ .name = "乙", .value = 25 },
        .{ .name = "丙", .value = std.math.nan(f32) },
        .{ .name = "丁", .value = -2 },
    };
    inline for (.{
        charts.AreaChart{ .series = &series, .labels = labels, .stacked = true },
        charts.BarChart{ .series = &series, .stacked = true },
        charts.BarChart{ .series = &series, .horizontal = true },
        charts.LineChart{ .series = &series, .curve = .step },
        charts.PieChart{ .values = &values, .hole = 0.43 },
        charts.RadarChart{ .series = &series, .labels = labels },
        charts.RadialChart{ .values = &values, .hole = 0.22 },
    }) |chart| {
        list.clear();
        const hover = try chart.paint(c, b) orelse return error.MissingHit;
        try t.expect(hover == .point);
        try t.expect(list.commands.items.len > 5);
        for (list.commands.items) |cmd| {
            try t.expect(finite(cmd.bounds) and finite(cmd.clip));
            try t.expect(!cmd.bounds.intersect(cmd.clip).empty());
            if (cmd.paint == .plot) {
                const plot = cmd.paint.plot;
                if (plot.lower) |lower| try t.expectEqual(plot.data.len, lower.len);
                for (plot.data) |v| try t.expect(std.math.isNan(v) or (v >= 0 and v <= 1));
            }
        }
        try t.expect(try chart.paint(c, ui.rect(0, 0, 0, 0)) == null);
    }
    inline for (.{
        charts.AreaChart{ .series = &.{} },
        charts.BarChart{ .series = &.{} },
        charts.LineChart{ .series = &.{} },
        charts.PieChart{ .values = &.{} },
        charts.RadarChart{ .series = &.{}, .labels = labels },
        charts.RadialChart{ .values = &.{} },
    }) |chart| {
        list.clear();
        try t.expect(try chart.paint(c, b) == null);
        try t.expectEqual(1, list.commands.items.len);
    }
    controls.pointer = .{ .x = 150, .y = 112 };
    try t.expect(try (charts.PieChart{ .values = &values, .hole = 0.5 }).paint(c, b) == null);
    controls.pointer = .{ .x = 202, .y = 117 };
    const clipped = c.clipped(ui.rect(30, 10, 130, 210));
    try t.expect(try (charts.LineChart{ .series = &series }).paint(clipped, b) == null);
}

test "step corners meet exactly and stacked zero rings paint a single track" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    var controls = Kit.Controls{ .allocator = t.allocator };
    defer controls.deinit();
    const b = ui.rect(0, 0, 237, 135);
    const c = Kit.Canvas{ .clip = b, .controls = &controls, .time = 0, .scale = 1.25, .scratch = arena.allocator(), .list = &list };
    const options = charts.Options{ .legend = false, .grid = false, .tooltip = false };
    _ = try (charts.LineChart{
        .series = &.{.{ .name = "", .values = &.{ 2, 8, std.math.nan(f32), 4, 1 } }},
        .options = options,
        .axes = false,
        .dots = false,
        .curve = .step,
    }).paint(c, b);
    try t.expectEqual(4, list.commands.items.len);
    for ([_]usize{ 0, 2 }) |i| {
        const flat = list.commands.items[i].paint.rectangle.detail;
        const edge = list.commands.items[i + 1].paint.rectangle.detail;
        try t.expectEqual(flat[1], flat[3]);
        try t.expectEqual(flat[2], edge[0]);
        try t.expectEqual(flat[3], edge[1]);
        try t.expectEqual(edge[0], edge[2]);
    }
    list.clear();
    _ = try (charts.RadialChart{
        .values = &.{ .{ .name = "X", .value = 0 }, .{ .name = "Y", .value = 0 } },
        .stacked = true,
        .options = options,
    }).paint(c, b);
    var tracks: usize = 0;
    for (list.commands.items) |cmd| {
        if (cmd.paint == .rectangle and cmd.paint.rectangle.material == .sector) tracks += 1;
    }
    try t.expectEqual(1, tracks);
}
