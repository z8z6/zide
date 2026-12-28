//! Shared horizontal and vertical bar geometry. An item only needs an icon
//! and a tip. A component may provide statusItem(canvas, fallback) to enrich
//! it with live values without taking over placement or input handling.
const std = @import("std");
const ui = @import("controls.zig");
const Row = @This();
const rect = ui.rect;

pub const Side = enum { start, end };
pub const Axis = enum { horizontal, vertical };
pub const height: f32 = 24;
pub const icon_width: f32 = 28;
pub const icon_height: f32 = 30;
pub const gap: f32 = 2;
pub const Value = struct {
    icon: ?ui.Icon = null,
    label: []const u8 = "",
    tint: ?ui.Color = null,
};
/// The content of one orientation. An absent tip inherits the item's tip.
/// Keep the two orientations separate so a wide counter can become an icon,
/// a short label or a pair of stacked readings in a vertical bar.
pub const Presentation = struct {
    icon: ?ui.Icon = null,
    label: []const u8 = "",
    tint: ?ui.Color = null,
    tip: ?[]const u8 = null,
    secondary: ?Value = null,
    mono: bool = false,
    min_width: f32 = 0,
    min_height: f32 = icon_height,

    fn primary(self: Presentation) Value {
        return .{ .icon = self.icon, .label = self.label, .tint = self.tint };
    }
    fn measure(self: Presentation, c: anytype, value: Value, compact: bool) f32 {
        const has_icon = value.icon != null;
        if (value.label.len == 0) return if (has_icon) icon_width else 0;
        const text = @ceil(c.font(if (self.mono) .code else .ui, 11.8).width(value.label));
        const extra: f32 = if (compact) 10 else if (has_icon) 33 else 16;
        return text + extra;
    }
    pub fn width(self: Presentation, c: anytype, compact: bool) f32 {
        var w = self.measure(c, self.primary(), compact);
        if (self.secondary) |value| w += self.measure(c, value, compact) + 1;
        return @max(if (compact) @as(f32, 0) else self.min_width, w);
    }
    fn draw(self: Presentation, c: anytype, r: ui.Rect, value: Value, heat: f32, compact: bool, active: bool, axis: Axis) !void {
        if (r.empty()) return;
        const colors = c.colors();
        const ink = if (active) colors.ink else ui.mix(colors.sub, colors.ink, heat);
        const tone = value.tint orelse if (value.icon) |kind| c.list.theme.iconColor(kind) else ink;
        const box = c.clipped(r);
        const has_icon = value.icon != null and (!compact or value.label.len == 0);
        if (has_icon and value.label.len == 0) return box.icon(r, value.icon.?, if (axis == .vertical) 17 else 15, tone);
        const font = box.font(if (self.mono) .code else .ui, 11.8);
        const lead: f32 = if (has_icon) 20 else 0;
        const space = r.width - lead - 5;
        if (space <= 0) return;
        const label = try font.fit(box.scratch, value.label, space);
        const text_width = font.width(label);
        const start = ui.cx(r) - (text_width + lead) / 2;
        if (has_icon) try box.icon(rect(start, r.y, 16, r.height), value.icon.?, 15, tone);
        try box.text(rect(start + lead, r.y, text_width + 2, r.height), .{
            .value = label,
            .color = if (has_icon) ink else tone,
            .size = 11.8,
            .face = if (self.mono) .code else .ui,
        });
    }
    fn paint(self: Presentation, c: anytype, r: ui.Rect, heat: f32, axis: Axis, active: bool) !void {
        const colors = c.colors();
        const compact = r.width + 0.1 < self.width(c, false);
        if (axis == .vertical and self.secondary != null) {
            const h = (r.height - 2) / 2;
            try self.draw(c, rect(r.x, r.y, r.width, h), self.primary(), heat, compact, active, axis);
            try c.hline(r.x + 7, ui.cy(r), r.width - 14, ui.alpha(colors.sub, 0.26));
            try self.draw(c, rect(r.x, ui.bottom(r) - h, r.width, h), self.secondary.?, heat, compact, active, axis);
        } else if (self.secondary) |other| {
            const a = self.measure(c, self.primary(), compact);
            const b = self.measure(c, other, compact);
            const left = @round((r.width - 1) * a / @max(1, a + b));
            try self.draw(c, rect(r.x, r.y, left, r.height), self.primary(), heat, compact, active, axis);
            try c.vline(r.x + left, ui.cy(r) - 6, 12, ui.alpha(colors.sub, 0.26));
            try self.draw(c, rect(r.x + left + 1, r.y, r.width - left - 1, r.height), other, heat, compact, active, axis);
        } else try self.draw(c, r, self.primary(), heat, compact, active, axis);
    }
};

pub const Item = struct {
    /// Shared shorthand, used whenever a direction has no override.
    icon: ?ui.Icon = null,
    label: []const u8 = "",
    tint: ?ui.Color = null,
    min_width: f32 = 0,
    tip: []const u8 = "",
    badge: ?ui.Color = null,
    active: bool = false,
    horizontal: ?Presentation = null,
    vertical: ?Presentation = null,

    pub fn forComponent(self: Item, c: anytype, component: anytype) !Item {
        if (@hasDecl(@TypeOf(component.*), "statusItem")) return component.statusItem(c, self);
        return self;
    }

    pub fn presentation(self: Item, axis: Axis) Presentation {
        const custom = switch (axis) {
            .horizontal => self.horizontal,
            .vertical => self.vertical,
        };
        return custom orelse .{ .icon = self.icon, .label = self.label, .tint = self.tint, .min_width = self.min_width };
    }
    pub fn width(self: Item, c: anytype, compact: bool) f32 {
        return self.presentation(.horizontal).width(c, compact);
    }
    pub fn extent(self: Item, c: anytype, axis: Axis, compact: bool) f32 {
        const content = self.presentation(axis);
        return switch (axis) {
            .horizontal => content.width(c, compact),
            .vertical => @max(content.min_height, if (content.secondary != null) @as(f32, 48) else icon_height),
        };
    }
    /// Passive metadata uses a null action. All clickable items share the
    /// same hit area and visual feedback, including two-value readouts.
    pub fn paint(self: Item, canvas: anytype, r: ui.Rect, action: ?@TypeOf(canvas).ActionType) !void {
        try self.paintAlong(canvas, r, action, .horizontal);
    }
    pub fn paintAlong(self: Item, canvas: anytype, r: ui.Rect, action: ?@TypeOf(canvas).ActionType, axis: Axis) !void {
        try self.paintCell(canvas, r, action, axis, null);
    }
    fn paintCell(self: Item, canvas: anytype, r: ui.Rect, action: ?@TypeOf(canvas).ActionType, axis: Axis, highlight: ?*ui.ListHighlight) !void {
        const c = canvas.clipped(r);
        if (c.clip.empty()) return;
        const colors = c.colors();
        const content = self.presentation(axis);
        if (action != null) {
            if (highlight) |marker| marker.track(r);
        }
        const state = if (action) |a| try c.state(r, a, content.tip orelse self.tip) else @import("state.zig"){};
        const heat = if (action) |a| c.controls.heat(a) else 0;
        // An icon hosted on any edge uses the same moving face as a
        // toolbar button. Keep the entire cell clickable, including its rim.
        const cap = action != null and content.icon != null and content.label.len == 0 and
            content.secondary == null and c.style(.tool_button).material == .button_cap;
        var face = r;
        if (cap) {
            const side = @min(r.width, r.height);
            face = try ui.Keycap.surface(canvas, ui.mid(r, side, side).inset(0.5), .tool(c, self.active), state);
        } else {
            const fill = if (self.active) colors.selected else ui.alpha(colors.ink, if (state.pressed) 0.17 else 0.09 * heat);
            if (state.focused) try c.border(r, colors.focus, 4, if (self.active) fill else colors.bar) else if (self.active or (heat > 0 and highlight == null) or state.pressed) try c.fill(r, fill, 4);
        }
        try content.paint(c, face, heat, axis, self.active);
        if (self.badge) |color| try c.fill(rect(ui.right(r) - 9, r.y + 3, 6, 6), color, 3);
    }
};

remaining: ui.Rect,
axis: Axis = .horizontal,
highlight: ?*ui.ListHighlight = null,

pub fn init(b: ui.Rect) Row {
    const h = @min(height, b.height);
    return .{ .remaining = rect(b.x + 4, ui.cy(b) - h / 2, b.width - 8, h) };
}

pub fn vertical(b: ui.Rect) Row {
    return .{ .axis = .vertical, .remaining = b.inset(4) };
}
pub fn available(self: Row) f32 {
    return if (self.axis == .horizontal) self.remaining.width else self.remaining.height;
}
/// Reserve a whole cell or leave the row untouched. Allocate from both ends
/// and use the remaining space for a view switcher, spacer or overflow menu.
pub fn take(self: *Row, side: Side, length: f32) ui.Rect {
    const r = self.remaining;
    const space = self.available();
    if (!(length > 0 and length <= space)) return .{};
    const used = @min(length + gap, space);
    if (self.axis == .vertical) {
        if (side == .start) self.remaining.y += used;
        self.remaining.height -= used;
        return rect(r.x, if (side == .start) r.y else ui.bottom(r) - length, r.width, length);
    }
    if (side == .start) self.remaining.x += used;
    self.remaining.width -= used;
    return rect(if (side == .start) r.x else ui.right(r) - length, r.y, length, r.height);
}
pub fn put(self: *Row, c: anytype, side: Side, item: Item, action: ?@TypeOf(c).ActionType) !void {
    const full = item.extent(c, self.axis, false);
    const length = if (full > self.available()) item.extent(c, self.axis, true) else full;
    try self.paintItem(c, self.take(side, length), item, action);
}
pub fn paintItem(self: *const Row, c: anytype, box: ui.Rect, item: Item, action: ?@TypeOf(c).ActionType) !void {
    try item.paintCell(c, box, action, self.axis, self.highlight);
}
pub fn divider(self: *Row, c: anytype, side: Side) !void {
    const cell = self.take(side, 9);
    if (cell.empty()) return;
    const tint = ui.alpha(c.colors().sub, 0.23);
    if (self.axis == .vertical) try c.hline(cell.x + 6, ui.cy(cell), cell.width - 12, tint) else try c.vline(ui.cx(cell), ui.cy(cell) - 7, 14, tint);
}

test "default icon, live component values and passive metadata share one disjoint row" {
    const t = std.testing;
    const Draw = @import("../draw_list.zig");
    const Kit = ui.Toolkit(enum { plain, live });
    const Default = struct {};
    const Live = struct {
        pub fn statusItem(_: *const @This(), _: Kit.Canvas, base: Item) !Item {
            var item = base;
            item.horizontal = .{ .label = "123 FPS", .secondary = .{ .icon = .memory, .label = "456 MiB" } };
            item.vertical = .{ .icon = .pulse, .tip = "123 FPS / 456 MiB" };
            return item;
        }
    };
    var list = Draw.List{ .allocator = t.allocator, .render_style = .minimal };
    defer list.deinit();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    var ctl = Kit.Controls{ .allocator = t.allocator };
    defer ctl.deinit();
    const c = Kit.Canvas{ .list = &list, .clip = rect(0, 90, 286, 28), .controls = &ctl, .scratch = scratch.allocator(), .scale = 1.25, .time = 0 };
    var bar = Row.init(c.clip);
    const item = try (Item{ .icon = .terminal, .tip = "Terminal" }).forComponent(c, &Default{});
    try bar.put(c, .start, item, .plain);
    try t.expectEqual(1, list.commands.items.len);
    try t.expect(list.commands.items[0].paint == .icon);
    const live = try (Item{ .icon = .pulse }).forComponent(c, &Live{});
    try bar.put(c, .end, live, .live);
    try bar.put(c, .end, .{ .label = "LF" }, null);
    try t.expectEqual(2, ctl.hits.items.len);
    const a = ctl.hits.items[0].bounds;
    const b = ctl.hits.items[1].bounds;
    try t.expect(a.intersect(b).empty() and a.height == b.height and a.y == b.y);
    try t.expectEqual(icon_width, a.width);
    const space = bar.remaining;
    try t.expect(bar.take(.start, 1000).empty());
    try t.expectEqual(space, bar.remaining);
    ctl.begin(1);
    var rail = Row.vertical(rect(0, 90, 36, 128));
    var side = c;
    side.clip.height = 128;
    try rail.put(side, .start, item, .plain);
    try t.expectEqualStrings("123 FPS", live.presentation(.horizontal).label);
    try t.expectEqualStrings("", live.presentation(.vertical).label);
    const before = list.commands.items.len;
    try rail.put(side, .end, live, .live);
    try t.expectEqual(before + 1, list.commands.items.len);
    try t.expectEqual(.pulse, list.commands.items[before].paint.icon.kind);
    try t.expectEqual(2, ctl.hits.items.len);
    try t.expect(ui.bottom(ctl.hits.items[0].bounds) < ctl.hits.items[1].bounds.y);
    try t.expectEqual(ctl.hits.items[0].bounds.height, ctl.hits.items[1].bounds.height);
    try t.expectEqualStrings("123 FPS / 456 MiB", ctl.hits.items[1].tip);
    // The same interactive icons have inset caps in matte mode. The text
    // readout, as well as all hit and tooltip geometry, is unchanged.
    list.render_style = .matte;
    ctl.begin(2);
    list.clear();
    bar = Row.init(c.clip);
    rail = Row.vertical(rect(0, 90, 36, 128));
    try bar.put(c, .start, item, .plain);
    try rail.put(side, .end, live, .live);
    for ([_]usize{ 0, 2 }) |i| {
        const cap = list.commands.items[i];
        try t.expectEqual(.button_cap, cap.paint.rectangle.material);
        try t.expectEqual(cap.bounds.height, cap.bounds.width);
        try t.expect(list.commands.items[i + 1].paint == .icon);
    }
    try t.expectEqual(a, ctl.hits.items[0].bounds);
    try t.expectEqualStrings("123 FPS / 456 MiB", ctl.hits.items[1].tip);
    list.clear();
    try bar.put(c, .end, live, .live);
    for (list.commands.items) |cmd| if (cmd.paint == .rectangle) try t.expect(cmd.paint.rectangle.material != .button_cap);
}
