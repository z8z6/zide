//! Shared gallery navigation. The component pages own their local state.
const translate = @import("strings.zig").tr;
const UI = @import("zide_ui");
const types = @import("types.zig");
const ui = UI.controls;
const rect = ui.rect;
const f = ui.f;
const Canvas = types.Canvas;

fn navigation(app: anytype, c: Canvas) !ui.Rect {
    const b = c.clip;
    const colors = c.colors();
    const compact = b.width < 808;
    const slim = b.width < 450;
    const rail: f32 = if (slim) 44 else if (compact) 58 else 173;
    const x: f32 = if (slim) 5 else 10;
    const gutter: f32 = if (slim) 10 else if (compact) 16 else 24;
    const h: f32 = if (slim) 55 else 80;
    try c.paintStyle(rect(rail, 0, b.width - rail, b.height), c.style(.panel), 0);
    try c.paintStyle(rect(0, 0, rail, b.height), c.style(.sidebar), 0);
    try c.vline(rail, 0, b.height, colors.line);
    const icon = if (compact) ui.mid(rect(0, 0, rail, h), 28, 28) else rect(18, 23, 30, 30);
    const badge = c.style(.badge);
    try c.paintStyle(icon, badge, 6);
    try c.icon(icon, .layers, 19, badge.color);
    if (!compact) try c.strong(rect(58, 21, 106, 33), "Zide UI", 16.5, colors.ink);
    const start = @min(h, @max(0, b.height - 70 - 20 * f(types.pages.len)));
    const stride: f32 = @min(43, @max(20, (b.height - start - 70) / f(types.pages.len)));
    var highlight = c.clipped(rect(0, start, rail, stride * f(types.pages.len))).listHighlight(@src(), .{ .radius = 7, .gap = 5 });
    for (types.pages, 0..) |page, i| {
        const info = page.info();
        const row = rect(x, start + f(i) * stride, rail - 2 * x, stride - 5);
        const heat = try c.listItem(&highlight, row, .{ .page = page }, try c.format("{s}   Ctrl + {d}", .{ c.tr(info.title), (i + 1) % 10 }));
        const active = page == app.page;
        if (active) try c.rowSelection(row, 7);
        const ink = if (active) colors.ink else ui.mix(colors.sub, colors.ink, heat);
        try c.icon(if (compact) row else rect(row.x + 11, row.y, 22, row.height), info.icon, 16, c.list.theme.iconColor(info.icon));
        if (!compact) try c.label(rect(row.x + 42, row.y, row.width - 48, row.height), c.tr(info.title), 13, ink);
    }
    try highlight.paint();
    if (b.height > 278) {
        if (compact) {
            const light = c.list.theme == .light;
            try c.tool(rect(x, b.height - 43, rail - 2 * x, 31), .{ .theme = if (light) .dark else .light }, if (light) .moon else .sun, translate(.switch_color_theme), false);
        } else {
            try c.segments(rect(12, b.height - 52, rail - 24, 33), &.{
                .{ .action = .{ .theme = .dark }, .icon = .moon, .label = translate(.dark) },
                .{ .action = .{ .theme = .light }, .icon = .sun, .label = translate(.light) },
            }, @intFromBool(c.list.theme == .light));
        }
    }
    const left = rail + gutter;
    const width = @max(0, b.width - left - gutter);
    const info = app.page.info();
    try c.strong(rect(left, if (slim) 10 else 11, width, 32), c.tr(info.title), if (slim) 16 else 20, colors.ink);
    if (!slim and width > 150) try c.fittedTitle(rect(left, 42, width - @as(f32, if (app.page == .charts and width > 417) 170 else 0), 21), c.tr(info.subtitle), 12.2, .ui, colors.muted);
    if (app.page == .charts and width > 220) {
        const w: f32 = if (width < 410) 116 else 150;
        try c.segments(rect(left + width - w, if (width < 418) 10 else 24, w, 32), &.{
            .{ .action = .{ .variant = false }, .label = translate(.standard) },
            .{ .action = .{ .variant = true }, .label = translate(.combined) },
        }, @intFromBool(app.charts.variant));
    }
    return rect(left, h, width, @max(1, b.height - h - gutter));
}

pub fn paint(app: anytype, c: Canvas, dt: f32) !void {
    const area = try navigation(app, c);
    if (area.empty()) return;
    switch (app.page) {
        .charts => try app.charts.paint(c, area),
        .forms => try app.fields.paint(c, area, dt),
        .toolbar => try app.toolbar.paint(c, area),
        .settings => try app.settings.paint(app, c, area),
        .colors => try app.colors.paint(c, area),
        .nodes => try app.nodes.paint(c, area),
        else => try app.tools.paint(c, area, app.page, app.desk.main.focused),
    }
    c.controls.update(c.controls.pointer, c.time);
    if (c.controls.keyboard == null and c.controls.pressed == null and c.time - c.controls.hover_at > 0.6) {
        const hit = c.controls.hit(c.controls.pointer) orelse return;
        if (hit.tip.len != 0) try c.tooltip(c.controls.pointer, hit.tip);
    }
}
