//! A keyboard legend, or just the moving surface for a custom button.
//! Callers own the hit rectangle. Only the content follows the key travel.
const std = @import("std");
const ui = @import("controls.zig");
const State = @import("state.zig");

label: []const u8,
size: f32 = 11.5,
compact: bool = false,
ink: ?ui.Color = null,

pub const Surface = struct {
    /// Ordinary controls inherit the window style. Actual shortcut legends
    /// and quiet panel controls can explicitly choose their own appearance.
    appearance: ?@import("../draw_list.zig").ButtonStyle = null,
    role: ?ui.Appearance.Role = null,
    resolved: ?ui.Appearance.Style = null,
    color: ?ui.Color = null,
    /// Push buttons default to a full capsule. Legends keep rounded corners.
    radius: ?f32 = null,
    travel: f32 = 2.5,
    dish: f32 = 1,
    relief: f32 = 1,
    /// Shortcut legends and grouped controls have no surrounding seat.
    profile: enum { key, button, knob } = .key,
    latched: bool = false,
    /// Leave low-priority icon buttons bare until hover or focus.
    quiet: bool = false,

    pub fn compactKey(_: anytype) Surface {
        return .{ .role = .compact_key, .travel = 1.5, .relief = 0.74 };
    }

    pub fn tool(_: anytype, active: bool) Surface {
        return .{ .role = .tool_button, .profile = .button, .travel = 1.4, .latched = active };
    }

    pub fn toolbar() Surface {
        return .{ .role = .toolbar_button, .profile = .button, .travel = 1.4 };
    }

    pub fn resolve(self: Surface, c: anytype, state: State) ui.Appearance.Style {
        if (self.resolved) |value| return value;
        var interaction = state;
        interaction.selected = state.selected or self.latched;
        var view = c.appearance();
        if (self.appearance) |value| view.button_style = value;
        return view.resolve(self.role orelse switch (self.profile) {
            .key => .key,
            .button => .button,
            .knob => .knob,
        }, interaction);
    }

    /// Shared by the key and any sliding highlight behind it.
    pub fn corner(self: Surface, box: ui.Rect, style: ui.Appearance.Style) f32 {
        const capsule = self.appearance != .flat and style.material == .button_cap;
        return @max(0, self.radius orelse style.corner(if (capsule) @min(box.width, box.height) * 0.5 else 4.5));
    }
};

pub fn surface(c: anytype, box: ui.Rect, options: Surface, state: State) !ui.Rect {
    if (box.empty() or box.intersect(c.clip).empty()) return box;
    const colors = c.colors();
    const focus = state.focused and !state.disabled;
    const heat = state.hoverAmount();
    const amount = state.pressAmount();
    const pressed = @max(amount, @as(f32, if (options.latched) 0.72 else 0));
    const opacity: f32 = if (options.quiet and !focus) @max(heat, pressed) else 1;
    if (opacity <= 0.001) return box;
    const travel = @min(box.height * 0.17, @max(0, options.travel));
    const style = options.resolve(c, state);
    const material = if (options.appearance == .flat) @import("../draw_list.zig").Material.flat else style.material;
    const button = material == .button_cap;
    const base = options.color orelse style.background;
    const radius = options.corner(box, style);
    const strength = std.math.clamp(options.relief * style.intensity, 0, 1);
    switch (material) {
        .keycap, .button_cap, .control_knob, .matte_control => {},
        else => {
            const tint = ui.mix(base, colors.ink, heat * 0.085 + amount * 0.14);
            const fill = if (state.disabled) ui.mix(colors.surface, base, 0.4) else tint;
            try c.material(box, ui.alpha(fill, base[3] * opacity), radius, material, strength);
            if (focus) try c.outline(box, colors.focus);
            return box;
        },
    }
    const tint = switch (material) {
        .keycap => if (focus) @as(f32, 0.16) else heat * 0.073,
        .button_cap => heat * 0.06 * (1 - 0.85 * pressed),
        else => heat * 0.073,
    };
    const face = if (state.disabled) ui.mix(colors.surface, base, 0.44) else ui.mix(base, colors.ink, tint);
    const clip = c.clip.intersect(if (button) box.inset(-3) else box);
    try c.list.append(.{ .bounds = box, .clip = clip, .paint = .{ .rectangle = .{
        .material = material,
        .color = ui.alpha(face, base[3] * opacity),
        .radius = radius,
        .intensity = strength * @as(f32, if (state.disabled) 0.38 else 1),
        .detail = .{ travel, pressed, if (material == .keycap) std.math.clamp(options.dish, 0, 1) else heat, if (focus) 1 else 0 },
    } } });
    const depth = travel * opacity;
    return ui.rect(box.x, box.y + depth * pressed, box.width, box.height - depth);
}

/// Compact menu hints use the same individual keys as the recorder. Only
/// split the spaced separator, so the last key in "Ctrl + +" is literal.
pub fn paint(self: @This(), canvas: anytype, box: ui.Rect, state: State) !void {
    const c = canvas.clipped(box);
    if (c.clip.empty()) return;
    var face: Surface = if (self.compact) .compactKey(c) else .{};
    // Shortcut legends follow the preset independently of ordinary button overrides.
    var view = c.appearance();
    view.button_style = null;
    const style = view.resolve(face.role orelse .key, state);
    face.resolved = style;
    const size = style.font_size orelse self.size;
    const ink = if (state.disabled) style.color else self.ink orelse style.color;
    if (!self.compact or std.mem.find(u8, self.label, " + ") == null) return paintKey(c, box, state, face, self.label, size, ink);
    const font = c.font(.ui, size);
    const gap = 3;
    var parts = std.mem.splitSequence(u8, self.label, " + ");
    var count: usize = 0;
    var width: f32 = 0;
    while (parts.next()) |label| {
        if (label.len == 0) continue;
        width += @ceil(font.width(label));
        count += 1;
    }
    if (count == 0) return;
    width += ui.f(count - 1) * gap;
    const padding = @min(11, (box.width - width) / ui.f(count));
    if (padding < 4) return c.fittedTitle(box, self.label, size, .ui, ink);
    var x = ui.cx(box) - (width + padding * ui.f(count)) * 0.5;
    parts.reset();
    while (parts.next()) |label| {
        if (label.len == 0) continue;
        const w = @ceil(font.width(label)) + padding;
        try paintKey(c, ui.rect(x, box.y, w, box.height), state, face, label, size, ink);
        x += w + gap;
    }
}

fn paintKey(canvas: anytype, box: ui.Rect, state: State, face: Surface, label: []const u8, size: f32, ink: ui.Color) !void {
    const c = canvas.clipped(box);
    if (c.clip.empty()) return;
    const top = try surface(c, box, face, state);
    const text = try c.font(.ui, size).fit(c.scratch, label, box.width - 4);
    if (text.len != 0) try c.center(top, text, size, ink);
}

test "one clipped button, fixed hit bounds and equal travel for icon and legend" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { save });
    var ctl = Kit.Controls{ .allocator = t.allocator, .reduce_motion = true };
    defer ctl.deinit();
    var list = @import("../draw_list.zig").List{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const clip = ui.rect(5, 0, 90, 60);
    const box = ui.rect(0, 4, 100, 30);
    const c = Kit.Canvas{ .clip = clip, .scale = 1.25, .list = &list, .controls = &ctl, .scratch = scratch.allocator(), .time = 0 };
    var icon_y: f32 = 0;
    var text_y: f32 = 0;
    for ([_]bool{ false, true }) |down| {
        list.clear();
        ctl.hover = .save;
        ctl.pressed = if (down) .save else null;
        ctl.begin(0);
        try c.textButton(box, .save, .{ .icon = .save, .label = "Save" });
        const cmds = list.commands.items;
        try t.expectEqual(3, cmds.len);
        try t.expectEqual(box, cmds[0].bounds);
        const cap = cmds[0].paint.rectangle;
        try t.expectEqual(.button_cap, cap.material);
        try t.expectEqual(box.height / 2, cap.radius);
        try t.expectEqual(@as(f32, if (down) 1 else 0), cap.detail[1]);
        try t.expectEqual(box.intersect(clip), ctl.hits.items[0].bounds);
        try t.expect(ctl.hit(.{ .x = 3, .y = 6 }) == null and ctl.hit(.{ .x = 8, .y = 6 }) != null);
        try t.expect(cmds[1].paint == .icon and cmds[2].paint == .text);
        if (down) {
            try t.expectApproxEqAbs(cap.detail[0], cmds[1].bounds.y - icon_y, 0.001);
            try t.expectApproxEqAbs(cap.detail[0], cmds[2].bounds.y - text_y, 0.001);
        }
        icon_y = cmds[1].bounds.y;
        text_y = cmds[2].bounds.y;

        // Shortcut legends remain borderless even next to dished buttons.
        try (@This(){ .label = "S" }).paint(c, box, State.from(c, .save));
        const key = list.commands.items[3].paint.rectangle;
        try t.expectEqual(.keycap, key.material);
        try t.expectEqual(cap.detail[1], key.detail[1]);
        try t.expect(key.radius < cap.radius);
    }
}

test "switching style keeps tool hit bounds, panel controls and explicit overrides" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { tool, close });
    const Draw = @import("../draw_list.zig");
    var ctl = Kit.Controls{ .allocator = t.allocator, .reduce_motion = true };
    defer ctl.deinit();
    var list = Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    const box = ui.rect(4, 3, 52, 30);
    const c = Kit.Canvas{ .clip = box, .scale = 1.5, .list = &list, .controls = &ctl, .scratch = t.allocator, .time = 0 };
    for ([_]Draw.RenderStyle{ .matte, .mica, .minimal }, [_]Draw.Material{ .button_cap, .keycap, .flat }) |style, material| {
        list.render_style = style;
        ctl.hover = .tool;
        ctl.begin(0);
        list.clear();
        try c.tool(box, .tool, .plus, "New", false);
        const cap = list.commands.items[0];
        try t.expectEqual(material, cap.paint.rectangle.material);
        if (style == .matte) try t.expectEqual(cap.bounds.height, cap.bounds.width);
        try t.expectEqual(box, ctl.hits.items[0].bounds);
        try t.expectEqual(.tool, ctl.hit(.{ .x = box.x + 1, .y = box.y + 1 }).?.action);
        list.clear();
        try c.flatTool(box, .close, .close, "Close", false);
        try t.expectEqual(1, list.commands.items.len);
        try t.expect(list.commands.items[0].paint == .icon);
        list.clear();
        try c.textButton(box, .tool, .{ .label = "New", .appearance = .flat });
        try t.expectEqual(.flat, list.commands.items[0].paint.rectangle.material);
    }
}

test "button, flat tool and icon-only segments share functional colors except when disabled" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { build, run, debug, locate, target, inactive });
    var ctl = Kit.Controls{ .allocator = t.allocator, .reduce_motion = true };
    defer ctl.deinit();
    var list = @import("../draw_list.zig").List{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const box = ui.rect(0, 0, 150, 30);
    const c = Kit.Canvas{ .clip = box, .scale = 1, .list = &list, .controls = &ctl, .scratch = scratch.allocator(), .time = 0 };
    for ([_]@import("../theme.zig").Theme{ .dark, .light }) |theme| {
        ctl.begin(0);
        list.clear();
        list.theme = theme;
        try c.textButton(box, .build, .{ .icon = .hammer, .label = "Build" });
        try c.flatTool(box, .run, .play_outline, "Run", false);
        try c.tool(box, .debug, .debug, "Debug", false);
        try c.flatToolGroup(box, .locate, .crosshair, "Find", false, .search);
        try c.segments(box, &.{
            .{ .action = .target, .icon = .application },
            .{ .action = .inactive, .icon = .flask, .disabled = true },
        }, 0);
        var count: usize = 0;
        for (list.commands.items) |cmd| {
            if (cmd.paint != .icon) continue;
            count += 1;
            const icon = cmd.paint.icon;
            const expected = switch (icon.kind) {
                .crosshair => theme.iconGroupColor(.search),
                .flask => theme.colors().dim,
                else => theme.iconGroupColor(.execution),
            };
            try t.expectEqual(expected, icon.color);
        }
        try t.expectEqual(6, count);
    }
}

test "raised and flat buttons can coexist with quiet panel actions" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { raised, flat, panel });
    var ctl = Kit.Controls{ .allocator = t.allocator, .reduce_motion = true };
    defer ctl.deinit();
    var list = @import("../draw_list.zig").List{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    const box = ui.rect(0, 0, 150, 30);
    const c = Kit.Canvas{ .clip = box, .scale = 1, .list = &list, .controls = &ctl, .scratch = t.allocator, .time = 0 };
    try c.textButton(box, .raised, .{ .label = "Apply" });
    try t.expectEqual(.button_cap, list.commands.items[0].paint.rectangle.material);
    list.clear();
    try c.textButton(box, .flat, .{ .label = "OK", .appearance = .flat });
    try t.expectEqual(.flat, list.commands.items[0].paint.rectangle.material);
    try t.expectEqual(box.y, list.commands.items[1].bounds.y);
    list.clear();
    try c.flatTool(box, .panel, .more, "Menu", false);
    try t.expectEqual(1, list.commands.items.len);
    try t.expect(list.commands.items[0].paint == .icon);
    ctl.hover = .panel;
    ctl.pressed = .panel;
    ctl.begin(1);
    list.clear();
    try c.flatTool(box, .panel, .more, "Menu", false);
    try t.expectEqual(.flat, list.commands.items[0].paint.rectangle.material);
    try t.expectEqual(.panel, ctl.hit(.{ .x = 2, .y = 4 }).?.action);
    list.clear();
    list.button_style = .flat;
    try c.textButton(box, .flat, .{ .label = "OK" });
    try t.expectEqual(.flat, list.commands.items[0].paint.rectangle.material);
    try (@This(){ .label = "K" }).paint(c, box, .{});
    try t.expectEqual(.keycap, list.commands.items[2].paint.rectangle.material);
}

test "disabled keys ignore interactions and a retained button honours explicit materials" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { example });
    var ctl = Kit.Controls{ .allocator = t.allocator };
    defer ctl.deinit();
    var list = @import("../draw_list.zig").List{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    const box = ui.rect(0, 0, 150, 30);
    const c = Kit.Canvas{ .clip = box, .scale = 1, .list = &list, .controls = &ctl, .scratch = t.allocator, .time = 0 };
    const idle = try surface(c, box, .{}, .{ .disabled = true });
    const held = try surface(c, box, .{}, .{ .disabled = true, .pressed = true, .hovered = true, .focused = true });
    try t.expectEqual(idle, held);
    try t.expectEqual(list.commands.items[0].paint.rectangle, list.commands.items[1].paint.rectangle);
    var node = @import("widget.zig").Node{ .bounds = box, .clip = box, .length = .fill, .kind = .{ .button = .{ .value = "Open", .size = 13 } } };
    try node.paint(c, .{}, false);
    try t.expectEqual(.button_cap, list.commands.items[2].paint.rectangle.material);
    node.style.material = .satin;
    try node.paint(c, .{}, false);
    try t.expectEqual(.satin, list.commands.items[4].paint.rectangle.material);
}

test "compact multi-key hints have separate faces, including a literal plus" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { hint });
    var ctl = Kit.Controls{ .allocator = t.allocator };
    defer ctl.deinit();
    var list = @import("../draw_list.zig").List{ .allocator = t.allocator };
    defer list.deinit();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const box = ui.rect(0, 0, 145, 20);
    const c = Kit.Canvas{ .clip = box, .scale = 1.25, .list = &list, .controls = &ctl, .scratch = scratch.allocator(), .time = 0 };
    const hint = @This(){ .label = "Ctrl + Shift + +", .compact = true };
    try hint.paint(c, box, .{ .focused = true });
    const items = list.commands.items;
    try t.expectEqual(6, items.len);
    for ([_][]const u8{ "Ctrl", "Shift", "+" }, 0..) |key, i| {
        const shape = items[2 * i];
        try t.expectEqual(.keycap, shape.paint.rectangle.material);
        try t.expectEqualStrings(key, items[2 * i + 1].paint.text.value);
        if (i != 0) try t.expect(shape.bounds.x > ui.right(items[2 * i - 2].bounds));
    }
    try t.expect(ctl.hits.items.len == 0);
}
