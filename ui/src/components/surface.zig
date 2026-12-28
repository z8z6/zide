//! Control finishes share the same physical-pixel grain as the window.
//! The host still owns hit bounds and colors. Never introduce a second
//! frame around keyboard legends, or put noise over text and color samples.
const std = @import("std");
const ui = @import("controls.zig");
const State = @import("state.zig");

/// Preserve the caller's tint and opacity. Grain is a fraction of the
/// toolbar finish. Other render styles keep the original solid color.
pub fn coat(c: anytype, b: ui.Rect, color: ui.Color, radius: f32, grain: f32) !void {
    if (b.empty() or color[3] <= 0.001) return;
    if (grain <= 0) return c.fill(b, color, radius);
    const finish = c.style(.panel);
    try c.paintRectangle(b, .{
        .color = color,
        .radius = radius,
        .material = finish.material,
        .intensity = std.math.clamp(grain * finish.intensity, 0, 1),
        .light_response = finish.light_response,
    });
}

fn pixel(c: anytype, b: ui.Rect) f32 {
    return @min(1 / @max(0.5, c.scale), b.width * 0.25, b.height * 0.25);
}

/// A stationary recessed well. A single lower lip catches the light under
/// the darker contact seam. Focus and error colors replace that seam rather
/// than growing the bounds or covering the text.
pub fn recess(c: anytype, b: ui.Rect, radius: f32, fill: ui.Color, mark: ?ui.Color, heat: f32) !void {
    return recessWith(c, b, radius, fill, mark, heat, 0.47);
}

pub fn recessWith(c: anytype, b: ui.Rect, radius: f32, fill: ui.Color, mark: ?ui.Color, heat: f32, intensity: f32) !void {
    if (b.empty()) return;
    const px = pixel(c, b);
    const r = @min(radius, b.width * 0.5, b.height * 0.5);
    if (mark) |tint| {
        try c.fill(b, tint, r);
    } else {
        const hover = std.math.clamp(heat, 0, 1);
        const rim = ui.mix(c.tone(0x42423f, 0xfafaf9), c.tone(0x646460, 0xffffff), hover);
        try c.fill(b, rim, r);
        const seam = ui.mix(c.tone(0x0d0d0c, 0xb8b8b5), c.tone(0x292928, 0x90908d), hover);
        try c.fill(ui.rect(b.x, b.y, b.width, b.height - px), seam, r);
    }
    const inner = b.inset(px);
    try c.paintRectangle(inner, .{ .color = fill, .radius = @max(0, r - px), .material = .matte, .intensity = intensity, .light_response = c.style(.field).light_response });
}

pub fn field(c: anytype, b: ui.Rect, state: State, radius: f32, fill: ui.Color) !void {
    const style = c.appearance().well(.field, state, fill);
    const r = style.corner(radius);
    if (style.material != .matte) return frameStyle(c, b, style, r);
    const marked = state.invalid or (state.focused and !state.disabled) or
        !std.meta.eql(style.border, if (state.hovered and !state.disabled) c.colors().dim else c.colors().edge);
    try recessWith(c, b, r, style.background, if (marked) style.border else null, state.hoverAmount(), style.intensity);
}

/// A frame one physical pixel wide. Unlike popup() this has no outside
/// shadow and can safely touch a native window boundary.
pub fn framed(c: anytype, b: ui.Rect, rim: ui.Color, radius: f32, fill: ui.Color, grain: f32) !void {
    var style = c.style(.panel);
    style.background = fill;
    style.border = rim;
    style.intensity = grain;
    style.radius = radius;
    try frameStyle(c, b, style, radius);
}

pub fn frameStyle(c: anytype, b: ui.Rect, style: ui.Appearance.Style, fallback_radius: f32) !void {
    if (b.empty()) return;
    const r = style.corner(fallback_radius);
    if (style.material == .flat) return c.border(b, style.border, r, style.background);
    const px = pixel(c, b);
    try c.fill(b, style.border, r);
    try insetSurface(c, b, style, r, px);
}

fn insetSurface(c: anytype, b: ui.Rect, style: ui.Appearance.Style, r: f32, px: f32) !void {
    var inside = style;
    inside.radius = @max(0, r - px);
    try c.paintStyle(b.inset(px), inside, 0);
}

pub fn dialog(c: anytype, b: ui.Rect, radius: f32) !void {
    try frameStyle(c, b, c.style(.dialog), radius);
}

pub fn popup(c: anytype, b: ui.Rect, radius: f32, menu: bool) !void {
    if (b.empty()) return;
    const style = c.resolve(if (menu) .menu else .popup, .{ .expanded = true });
    const r = style.corner(radius);
    if (menu and style.material == .matte) {
        // The menu face and its outer shadow share one distance field. A
        // second inset rectangle would draw the rim twice at fractional DPI.
        return c.paintRectangle(b, .{
            .color = style.background,
            .radius = r,
            .material = .popup,
            .detail = .{ style.intensity, style.light_response, 0, 0 },
        });
    }
    // Keep the outside shadow and one physical pixel of trim.
    try c.material(b, style.background, r, .popup, 1);
    if (style.material == .flat) return;
    const px = pixel(c, b);
    try insetSurface(c, b, style, r, px);
}

pub fn group(c: anytype, b: ui.Rect, fill: ui.Color) !void {
    const style = c.appearance().well(.toggle_group, .{}, fill);
    if (style.material != .matte_control) return c.paintStyle(b, style, 5);
    try c.list.append(.{ .bounds = b, .clip = c.clip, .paint = .{ .rectangle = .{
        .material = style.material,
        .color = style.background,
        .radius = style.corner(5),
        .intensity = style.intensity,
        .detail = .{ -1, 0, 0, 0 },
    } } });
}

pub fn selection(c: anytype) ui.Color {
    return c.resolve(.selection, .{ .selected = true }).background;
}

/// Tight rails keep both the empty and filled sections inside the hit area.
pub fn rail(c: anytype, b: ui.Rect, fraction: f32, style: ui.Appearance.Style, tint: ui.Color) !void {
    if (b.empty()) return;
    const radius = style.corner(b.height * 0.5);
    const part = ui.rect(b.x, b.y, b.width * fraction, b.height);
    if (style.material == .matte) {
        try recessWith(c, b, radius, style.background, null, 0, 0.47 * style.intensity);
    } else try c.paintStyle(b, style, radius);
    if (part.width > 0) try c.material(part, tint, radius, style.material, 0.62 * style.intensity);
}

test "input wells stay inside their hit area and retain the error and focus ring at fractional DPI" {
    const t = std.testing;
    const Draw = @import("../draw_list.zig");
    const Kit = ui.Toolkit(enum { query });
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var list: Draw.List = .{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    const b = ui.rect(13, 9, 150, 30);
    for (std.meta.tags(@import("../theme.zig").Theme)) |theme| {
        list.theme = theme;
        for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
            const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = t.allocator, .time = 0, .clip = b, .scale = scale };
            for ([_]State{ .{}, .{ .hovered = true }, .{ .focused = true }, .{ .invalid = true, .focused = true }, .{ .disabled = true } }) |state| {
                list.clear();
                try c.fieldSurface(b, state, 15, c.colors().field);
                const commands = list.commands.items;
                try t.expectEqual(@as(usize, if (state.focused) 2 else 3), commands.len);
                try t.expectEqual(b, commands[0].bounds);
                if (state.focused) try t.expectEqual(if (state.invalid) c.colors().red else c.colors().focus, commands[0].paint.rectangle.color);
                const inner = commands[commands.len - 1];
                try t.expectEqual(.matte, inner.paint.rectangle.material);
                try t.expectEqual(b.inset(1 / scale), inner.bounds);
                try t.expectEqual(b, inner.clip);
                try t.expect(inner.paint.rectangle.intensity > 0 and inner.paint.rectangle.intensity < 1);
            }
        }
    }
    try t.expectEqual(0, controls.hits.items.len);
}

test "style switches retain popup shadows, caller opacity and explicit flat buttons" {
    const t = std.testing;
    const Draw = @import("../draw_list.zig");
    const Kit = ui.Toolkit(enum { button });
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    const b = ui.rect(10, 10, 170, 35);
    const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = t.allocator, .time = 0, .clip = b, .scale = 1.25 };
    const tint = ui.alpha(ui.rgb(0x5c7246), 0.72);
    for ([_]Draw.RenderStyle{ .matte, .mica, .minimal, .matte }) |style| {
        list.render_style = style;
        list.clear();
        try c.coat(b, tint, 6, 2);
        try t.expectEqual(tint, list.commands.items[0].paint.rectangle.color);
        try t.expectEqual(@as(f32, 1), list.commands.items[0].paint.rectangle.intensity);
        try c.menuSurface(b, 6);
        try t.expectEqual(.popup, list.commands.items[1].paint.rectangle.material);
        try t.expectEqual(style == .matte, list.commands.items[1].paint.rectangle.detail[0] > 0);
        try c.popup(b);
        try c.dialogSurface(b, 8);
        try c.rowSelection(b, 3);
        try c.fieldSurface(b, .{}, 5, c.colors().field);
        _ = try ui.Keycap.surface(c, b, .{ .appearance = .flat }, .{});
        try t.expectEqual(.flat, list.commands.items[list.commands.items.len - 1].paint.rectangle.material);
        var coatings: usize = 0;
        for (list.commands.items) |command| {
            if (command.paint.rectangle.material == .matte) coatings += 1;
        }
        try t.expectEqual(@as(usize, if (style == .matte) 5 else 0), coatings);
    }
}
