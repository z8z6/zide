//! The two selectors and three actions stay in place as the title rolls.
//! Keep the exact same bounds for rendering, hit testing and the native caption.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Layer = @import("../layers.zig").Layer;
const m = @import("../../build/model.zig");
const rect = ui.rect;
const Rect = ui.Rect;
const C = ui.Canvas;

pub fn fullMenus(width: f32) bool {
    return width >= 872;
}
pub fn bounds(b: Rect) Rect {
    const end = ui.right(b) - @as(f32, if (b.width < 636) 181 else 205);
    const left = b.x + @as(f32, if (fullMenus(b.width)) 467 else 186);
    const width = @min(326, end - left);
    if (width < 34) return .{};
    return rect(end - width, ui.cy(b) - 14, width, 28);
}
pub fn monitorWidth(b: Rect, strip: Rect) f32 {
    return if (strip.empty()) @max(0, b.width - 142) else @max(0, strip.x - b.x - 29);
}

pub fn context(layer: *const Layer) ?m.Context {
    const mgr = &layer.builds;
    const book = mgr.book() orelse return null;
    const pin = book.settings.active;
    if (pin.empty()) return mgr.current();
    return book.entries.items[book.find(pin.key) orelse return null];
}
pub fn variant(ctx: m.Context) m.Str {
    if (ctx.config.len > 0) return ctx.config;
    if (ctx.profile.len > 0) return ctx.profile;
    return ctx.kind.label();
}
fn selector(c: C, r: Rect, cmd: ui.Command, text: m.Str, glyph: ?ui.Icon, expanded: bool) !void {
    const state = try c.state(r, .cmd(cmd), text);
    try @import("zide_ui").components.Choice.paintDropdown(c, r.inset(1), state, expanded, .{ .label = text, .icon = glyph, .compact = true, .toolbar = true });
}
pub fn paint(c: C, r: Rect, layer: *Layer, expanded: ?ui.Command) !void {
    if (r.empty()) return;
    const mgr = &layer.builds;
    const pin = if (mgr.book()) |book| book.settings.active else m.Pin{};
    const colors = c.colors();
    const ctx = context(layer);
    const tests = pin.mode == .tests;
    const standalone = !pin.empty() and pin.key.len == 0;
    const profile = if (ctx) |value| variant(value) else if (standalone) translate(.local) else translate(.config);
    const display = if (ctx != null and pin.profile.len == 0 and !tests) ctx.?.label(pin.target) else pin.display();
    const label = if (display.len > 0) display else if (tests) translate(.run_all) else if (!pin.empty()) translate(.build_default) else translate(.select_target);
    const actions = r.width >= 141;
    const action_w: f32 = if (actions) 99 else 0;
    const variant_w: f32 = if (r.width >= 225) @min(101, r.width - action_w - 42, @max(82, @ceil(c.font(.ui, 12.5).width(profile)) + 46)) else 0;
    var x = r.x;
    if (variant_w > 0) {
        try selector(c, rect(x, r.y, variant_w - 2, r.height), .pick_variant, profile, null, expanded == .pick_variant);
        x += variant_w;
    }
    const target_w = r.width - action_w - variant_w;
    const symbol: ui.Icon = if (tests) .flask else if (pin.empty()) .crosshair else .application;
    try selector(c, rect(x, r.y, target_w, r.height), .pick_target, label, symbol, expanded == .pick_target);
    if (!actions) return;
    x += target_w + 4;
    try c.vline(x, r.y + 6, r.height - 12, ui.alpha(colors.ink, 0.13));
    x += 5;
    const session = &layer.debug_session;
    const running = session.adapter != null and session.state == .running;
    const launch = @import("actions.zig").running(layer);
    const items = [_]struct { ui.Command, ui.Icon, m.Str }{
        .{ .build, .hammer, "构建当前目标" },
        if (launch) |mode| switch (mode) {
            .build => .{ .stop_program, .stop, "停止运行" },
            .tests => .{ .stop_tests, .stop, "停止测试" },
        } else .{ .run_target, .play_outline, if (tests) "运行测试" else "运行当前目标" },
        if (running) .{ .debug_pause, .pause, "暂停调试" } else .{ .debug_start, .debug, if (session.adapter != null and session.state == .paused) "继续执行" else "启动调试" },
    };
    for (items) |item| {
        const hit = rect(x, r.y, 30, r.height);
        const state = try c.state(hit, .cmd(item[0]), c.tr(item[2]));
        const face = try ui.Keycap.surface(c, ui.mid(hit, 26, 26), .toolbar(), state);
        const ink = c.list.theme.iconColor(item[1]);
        try c.icon(face, item[1], 16, ui.mix(ink, colors.ink, (state.heat orelse 0) * 0.26));
        if (item[0] == .build and layer.output.build.future != null)
            try c.fill(rect(ui.right(face) - 7, face.y + 4, 4, 4), colors.gold, 2);
        x += 30;
    }
}
test "title strip and monitor fit without swallowing the caption" {
    for (410..3000) |i| {
        const b = rect(0, 0, ui.f(i), 36);
        const strip = bounds(b);
        if (strip.empty()) continue;
        try std.testing.expect(strip.x >= (if (fullMenus(b.width)) @as(f32, 467) else 186));
        try std.testing.expect(ui.right(strip) <= b.width - 181);
        try std.testing.expect(monitorWidth(b, strip) + 17 < strip.x);
    }
}
