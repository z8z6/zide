//! Shared selection model for radio buttons, segmented controls and drop-down lists.
const std = @import("std");
const ui = @import("controls.zig");
const State = @import("state.zig");
const Choice = @This();
pub const row_height = 28;
pub const Style = enum { radio, segments };

items: []const []const u8,
selected: usize = 0,
first: usize = 0,
highlight: usize = 0,
menu: ui.Rect = .{},

pub fn current(self: Choice) ?[]const u8 {
    if (self.selected >= self.items.len) return null;
    return self.items[self.selected];
}

pub fn choose(self: *Choice, i: usize) bool {
    if (i >= self.items.len or self.selected == i) return false;
    self.selected = i;
    return true;
}

pub fn at(self: Choice, bounds: ui.Rect, point: ui.Point) ?usize {
    if (!bounds.contains(point) or self.items.len == 0) return null;
    return @min(self.items.len - 1, ui.index((point.x - bounds.x) / bounds.width * ui.f(self.items.len)));
}

pub fn highlightedAt(self: Choice, p: ui.Point) ?usize {
    if (!self.menu.contains(p)) return null;
    const index = self.first + ui.index((p.y - self.menu.y) / row_height);
    return if (index < self.items.len) index else null;
}

pub fn reveal(self: *Choice) void {
    const rows = @max(1, ui.index(self.menu.height / row_height));
    if (self.highlight < self.first) self.first = self.highlight;
    if (self.highlight >= self.first + rows) self.first = self.highlight + 1 - rows;
    self.first = @min(self.first, self.items.len -| rows);
}

pub fn open(self: *Choice, anchor: ui.Rect, viewport: ui.Rect) void {
    const below = ui.bottom(viewport) - ui.bottom(anchor) - 6;
    const above = anchor.y - viewport.y - 6;
    const rows = @min(self.items.len, 8, @max(1, ui.index(@max(above, below) / row_height)));
    const height = ui.f(rows) * row_height;
    const y = if (height <= below or below >= above) ui.bottom(anchor) + 4 else anchor.y - height - 4;
    self.menu = ui.rect(anchor.x, y, anchor.width, height).intersect(viewport);
    self.highlight = @min(self.selected, self.items.len -| 1);
    self.reveal();
}

pub fn paint(self: Choice, canvas: anytype, r: ui.Rect, style: Style, state: State) !void {
    if (r.empty() or self.items.len == 0) return;
    const c = canvas.clipped(r);
    const colors = c.colors();
    const width = r.width / ui.f(self.items.len);
    if (style == .segments) {
        try ui.Surface.group(c, r, c.tone(0x161719, 0xf7f7f7));
        if (self.selected < self.items.len) {
            const cell = groupCell(r, self.items.len, self.selected, false);
            var active = state;
            active.hovered = state.hovered and cell.contains(state.pointer);
            active.pressed = state.pressed and active.hovered;
            if (!active.hovered) active.heat = 0;
            if (!active.hovered) active.depression = 0;
            try thumb(c, cell, active);
        }
    }
    var highlight = c.listHighlight(@src(), .{ .radius = if (style == .segments) c.style(.segment).corner(13) else 5 });
    for (self.items, 0..) |name, i| {
        const box = if (style == .segments) groupCell(r, self.items.len, i, false) else ui.rect(r.x + width * ui.f(i), r.y, width, r.height);
        const selected = self.selected == i;
        const hot = !state.disabled and state.hovered and box.contains(state.pointer);
        if (hot and c.list_hover) highlight.follow(if (style == .segments) box else box.inset(2));
        const ink = if (state.disabled) colors.dim else if (selected or hot) colors.ink else colors.sub;
        var interaction = state;
        interaction.hovered = hot;
        interaction.pressed = hot and state.pressed;
        interaction.heat = 0; // The sliding row supplies the hover highlight.
        interaction.focused = state.focused and selected;
        if (!hot) interaction.depression = 0;
        if (style == .radio) {
            interaction.selected = selected;
            const indicator = c.resolve(.indicator, interaction);
            const dot = ui.mid(ui.rect(box.x, box.y, 19, box.height), 15, 15);
            const top = try ui.Keycap.surface(c, dot, .{
                .profile = .knob,
                .resolved = indicator,
                .radius = indicator.corner(8),
                .travel = 1.25,
                .latched = selected,
            }, interaction);
            if (selected) try c.fill(ui.mid(top, 7, 7), if (state.disabled) colors.dim else colors.ink, 4);
            try c.fittedTitle(ui.rect(box.x + 24, box.y, width - 27, box.height), c.tr(name), indicator.font_size orelse 12.4, .ui, indicator.color);
        } else {
            try segmentContent(c, box, c.tr(name), null, selected, interaction, ink, false);
        }
    }
    if (style == .segments) try highlight.paintSheen() else try highlight.paint();
}

pub fn groupCell(track: ui.Rect, count: usize, i: usize, vertical: bool) ui.Rect {
    const inner = track.inset(2);
    const step = (if (vertical) inner.height else inner.width) / ui.f(count);
    const offset = ui.f(i) * step;
    return if (vertical) ui.rect(inner.x, inner.y + offset, inner.width, step) else ui.rect(inner.x + offset, inner.y, step, inner.height);
}

/// Draw the single moving cap first. Labels and interaction rectangles stay
/// put even when reversing direction part way through a transition.
pub fn thumb(c: anytype, cell: ui.Rect, state: State) !void {
    const position = try c.listHighlight(@src(), .{}).slide(cell);
    var active = state;
    active.selected = true;
    const finish = c.resolve(.segment, active);
    if (finish.background[3] > 0) _ = try ui.Keycap.surface(c, position, .{
        .role = .segment,
        .resolved = finish,
        .profile = .button,
        .travel = 1.55,
    }, active);
}

pub fn segment(c: anytype, cell: ui.Rect, text: []const u8, icon: ?ui.Icon, selected: bool, focused: bool, heat: f32, ink: ui.Color) !void {
    return paintSegment(c, cell, text, icon, selected, .{ .focused = focused, .heat = heat }, ink);
}

pub fn paintSegment(c: anytype, cell: ui.Rect, text: []const u8, icon: ?ui.Icon, selected: bool, state: State, ink: ui.Color) !void {
    try segmentContent(c, cell, text, icon, selected, state, ink, true);
}

pub fn segmentContent(c: anytype, cell: ui.Rect, text: []const u8, icon: ?ui.Icon, selected: bool, state: State, ink: ui.Color, separate_caps: bool) !void {
    if (cell.empty()) return;
    var interaction = state;
    interaction.selected = selected;
    var view = c.appearance();
    view.text_color = view.text_color orelse ink;
    const finish = view.resolve(.segment, interaction);
    const top = if ((separate_caps or !selected) and finish.background[3] > 0) try ui.Keycap.surface(c, cell, .{
        .role = .segment,
        .resolved = finish,
        .travel = 0.96,
    }, interaction) else if (selected and finish.material == .button_cap)
        ui.rect(cell.x, cell.y + 1.55 * state.pressAmount(), cell.width, cell.height - 1.55)
    else
        cell;
    const radius = finish.corner(13);
    if (!selected and !state.disabled and finish.background[3] == 0) {
        if (state.focused) try c.outline(cell, c.colors().focus);
        const press = state.pressAmount();
        if (press > 0) try c.fill(cell, ui.alpha(c.colors().ink, 0.09 * press), radius);
    }
    const label_color = finish.color;
    const icon_color = if (icon == null or state.disabled) label_color else c.list.theme.iconColor(icon.?);
    if (icon != null and text.len == 0) {
        try c.icon(top, icon.?, @max(1, @min(15, @min(top.width, top.height) - 2)), icon_color);
        return;
    }
    const size = finish.font_size orelse 12.2;
    const font = c.font(.ui, size);
    const glyph_width: f32 = if (icon != null and cell.width >= 58) 20 else 0;
    const fitted = try font.fit(c.scratch, text, cell.width - glyph_width - 5);
    if (glyph_width > 0) {
        const x = ui.cx(cell) - (glyph_width + font.width(fitted)) * 0.5;
        try c.icon(ui.rect(x, top.y, 15, top.height), icon.?, 14, icon_color);
    }
    try c.center(ui.rect(top.x + glyph_width, top.y, top.width - glyph_width, top.height), fitted, size, label_color);
}

pub fn paintSelect(self: Choice, canvas: anytype, r: ui.Rect, state: State, expanded: bool) !void {
    try paintDropdown(canvas, r, state, expanded, .{ .label = canvas.tr(self.current() orelse "—") });
}

/// A field can display an icon and an already-localized value even when
/// the host owns the menu rows (e.g. a virtualized list).
pub const Dropdown = struct {
    label: []const u8,
    icon: ?ui.Icon = null,
    icon_color: ?ui.Color = null,
    compact: bool = false,
    toolbar: bool = false,
};

pub fn paintDropdown(canvas: anytype, r: ui.Rect, state: State, expanded: bool, value: Dropdown) !void {
    if (r.empty()) return;
    const c = canvas.clipped(r);
    const colors = c.colors();
    var interaction = state;
    interaction.expanded = expanded;
    const role: ui.Appearance.Role = if (value.toolbar) .toolbar_dropdown else .dropdown;
    const finish = c.resolve(role, interaction);
    const top = try ui.Keycap.surface(canvas, r, .{
        .role = role,
        .profile = .button,
        .resolved = finish,
        .latched = expanded,
        .travel = 1.7,
    }, interaction);
    if (state.invalid) try c.outline(r, colors.red);
    const arrow: f32 = if (value.compact) @min(24, r.width * 0.44) else 34;
    const split = ui.right(top) - arrow;
    if (r.width > 58 and r.height > 13) {
        try c.vline(split, top.y + 6, top.height - 12, finish.border);
        if (finish.material == .button_cap) try c.vline(split + 1 / c.scale, top.y + 6, top.height - 12, ui.alpha(ui.rgb(0xffffff), 0.055));
    }
    var x = top.x + if (value.compact) @as(f32, 10) else @min(14, @max(8, top.height * 0.48));
    if (value.icon) |glyph| {
        const side = @min(17, split - top.x - 6);
        if (side > 5) {
            if (split - top.x < 36) x = (top.x + split - side) / 2 + 1;
            try c.icon(ui.rect(x, top.y, side, top.height), glyph, side, if (state.disabled) colors.dim else value.icon_color orelse c.list.theme.iconColor(glyph));
            x += side + 5;
        }
    }
    const gap: f32 = if (value.compact) 3 else 6;
    if (split > x + gap) try c.fittedTitle(ui.rect(x, top.y, split - x - gap, top.height), value.label, finish.font_size orelse 12.5, .ui, finish.color);
    try c.icon(ui.rect(split - 1, top.y, arrow, top.height), if (expanded) .up else .down, if (value.compact) 11.5 else 13, if (state.disabled) colors.dim else finish.color);
}

pub fn paintMenu(self: Choice, c: anytype) !void {
    try self.paintMenuPressed(c, null);
}

pub fn paintMenuPressed(self: Choice, c: anytype, pressed: ?usize) !void {
    if (self.menu.empty()) return;
    // Full-width fields may touch the form's clip. Fit the trim inside it
    // without shifting the option rows relative to highlightedAt().
    const frame = self.menu.inset(-2).intersect(c.clip);
    if (frame.empty()) return;
    try c.menuSurface(frame, 5);
    const content = frame.inset(2);
    if (content.empty()) return;
    const area = c.clipped(content);
    var highlight = area.listHighlight(@src(), .{ .role = .menu_item, .radius = 3 });
    const count = @min(self.items.len -| self.first, ui.index(@ceil(self.menu.height / row_height)));
    const matte = c.list.render_style == .matte;
    const gutter: f32 = if (matte and self.items.len > count) 6 else 0;
    for (0..count) |j| {
        const i = j + self.first;
        const span = if (matte) content else self.menu;
        const row = ui.rect(span.x, self.menu.y + ui.f(j) * row_height, span.width - gutter, row_height);
        const hot = i == self.highlight;
        const style = try highlight.menuItemState(row.inset(1), .{ .selected = i == self.selected, .hovered = hot, .pressed = matte and hot and pressed == i });
        const pad: f32 = if (matte and row.width > 76) 3 else 0;
        if (i == self.selected) try area.icon(ui.rect(row.x + 4 + pad, row.y, 20, row.height), .check, 13, style.color);
        try area.fittedTitle(ui.rect(row.x + 27 + pad, row.y, row.width - 34 - 2 * pad, row.height), c.tr(self.items[i]), style.font_size orelse 12.4, .ui, style.color);
    }
    try highlight.paint();
    if (self.items.len > count) {
        const h = self.menu.height * ui.f(count) / ui.f(self.items.len);
        const y = self.menu.y + (self.menu.height - h) * ui.f(self.first) / ui.f(self.items.len - count);
        try area.fill(ui.rect(ui.right(content) - 4, y, 3, h), area.scrollThumb(0, false), 2);
    }
}

test "a matte dropdown keeps the check and its seat still when the hovered cap is pressed" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { option });
    var controls: Kit.Controls = .{ .allocator = t.allocator, .reduce_motion = true };
    defer controls.deinit();
    var list = @import("../draw_list.zig").List{ .allocator = t.allocator };
    defer list.deinit();
    const clip = ui.rect(0, 0, 190, 240);
    const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = t.allocator, .clip = clip, .scale = 1.25, .time = 0 };
    var choice = Choice{ .items = &.{ "A", "B", "C", "D", "E", "F", "G", "H" }, .selected = 1 };
    choice.open(ui.rect(clip.x, 2, clip.width, 32), clip);
    choice.highlight = 3;
    for (std.meta.tags(@import("../theme.zig").Theme)) |theme| {
        list.theme = theme;
        list.clear();
        try choice.paintMenuPressed(c, choice.highlight);
        const menu = list.commands.items[0].paint.rectangle;
        try t.expect(menu.material == .popup and menu.detail[0] > 0);
        const seat = list.commands.items[1];
        const cap = list.commands.items[2];
        try t.expect(seat.paint.rectangle.material == .matte_control and seat.paint.rectangle.detail[0] < 0);
        try t.expect(cap.paint.rectangle.material == .matte_control and cap.paint.rectangle.detail[0] > 0);
        try t.expectEqual(@as(f32, 1), cap.paint.rectangle.detail[1]);
        try t.expectEqual(2 * row_height, cap.bounds.y - seat.bounds.y);
        try t.expectEqual(seat.bounds.width, cap.bounds.width);
        try t.expect(ui.right(cap.bounds) < ui.right(clip) - 6);
        try t.expect(cap.bounds.x >= clip.x + 2);
        try t.expectEqual(@as(?usize, choice.highlight), choice.highlightedAt(.{ .x = ui.cx(cap.bounds), .y = ui.cy(cap.bounds) }));
        for (list.commands.items) |cmd| {
            if (cmd.paint == .icon and cmd.paint.icon.kind == .check) {
                try t.expectEqual(ui.cy(seat.bounds), ui.cy(cmd.bounds));
                break;
            }
        } else return error.MissingCheckMark;
    }
}

test "a full-width dropdown fits its trim inside either edge of the form without moving its rows" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { option });
    var controls: Kit.Controls = .{ .allocator = t.allocator, .reduce_motion = true };
    defer controls.deinit();
    var list = @import("../draw_list.zig").List{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    const clip = ui.rect(14, 8, 180, 175);
    const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = t.allocator, .clip = clip, .scale = 1.5, .time = 0 };
    for ([_]f32{ clip.y, ui.bottom(clip) - 32 }) |y| {
        list.clear();
        var choice = Choice{ .items = &.{ "Sea", "Mint", "Sky" }, .selected = 1 };
        choice.open(ui.rect(clip.x, y, clip.width, 32), clip);
        const hit = ui.Point{ .x = ui.right(clip) - 1, .y = choice.menu.y + 1.5 * row_height };
        try choice.paintMenu(c);
        const backdrop = list.commands.items[0];
        try t.expectEqual(.popup, backdrop.paint.rectangle.material);
        try t.expectEqual(clip.x, backdrop.bounds.x);
        try t.expectEqual(ui.right(clip), ui.right(backdrop.bounds));
        try t.expectEqual(@as(?usize, 1), choice.highlightedAt(hit));
    }
}
