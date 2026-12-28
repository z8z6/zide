//! Segments with a sliding thumb for single selection and independent
//! caps for multiple selection. The host owns the
//! items and routes the same action IDs for pointer and keyboard input.
const std = @import("std");
const ui = @import("controls.zig");
const State = @import("state.zig");
const Choice = @import("choice.zig");

pub fn For(comptime Action: type) type {
    return struct {
        const Self = @This();
        pub const Mode = enum { single, multiple };
        pub const Axis = enum { horizontal, vertical };
        pub const Item = struct {
            action: Action,
            label: []const u8 = "",
            icon: ?ui.Icon = null,
            tip: []const u8 = "",
            selected: bool = false,
            disabled: bool = false,
        };

        items: []Item,
        mode: Mode = .single,
        axis: Axis = .horizontal,
        /// By default a single selection stays latched and multiple
        /// selections can all be switched off.
        allow_empty: ?bool = null,

        pub fn index(self: Self, action: Action) ?usize {
            for (self.items, 0..) |item, i| if (std.meta.eql(item.action, action)) return i;
            return null;
        }

        pub fn selected(self: Self, action: Action) bool {
            return self.items[self.index(action) orelse return false].selected;
        }

        /// Returns true only if the selection changed.
        pub fn toggle(self: Self, action: Action) bool {
            const i = self.index(action) orelse return false;
            const item = &self.items[i];
            if (item.disabled) return false;
            if (item.selected) {
                if (!(self.allow_empty orelse (self.mode == .multiple))) {
                    for (self.items, 0..) |other, j| {
                        if (i != j and other.selected) break;
                    } else return false;
                }
                item.selected = false;
            } else {
                if (self.mode == .single) for (self.items) |*other| {
                    other.selected = false;
                };
                item.selected = true;
            }
            return true;
        }

        /// Arrow navigation wraps and skips disabled buttons. Moving focus
        /// does not change a multi-selection until the host calls toggle.
        pub fn adjacent(self: Self, from: Action, forward: bool) ?Action {
            var i = self.index(from) orelse return null;
            for (0..self.items.len) |_| {
                i = if (forward) (i + 1) % self.items.len else if (i == 0) self.items.len - 1 else i - 1;
                if (!self.items[i].disabled) return self.items[i].action;
            }
            return null;
        }

        pub fn paint(self: Self, c: anytype, track: ui.Rect) !void {
            try draw(c, track, self.items, self.axis, self.mode, null);
        }

        /// Controlled single selection for immutable options backed by a
        /// setting. No second copy of the selected index needs to be kept.
        pub fn paintSingle(c: anytype, track: ui.Rect, items: []const Item, current: usize) !void {
            try draw(c, track, items, .horizontal, .single, current);
        }

        fn draw(canvas: anytype, track: ui.Rect, items: []const Item, axis: Axis, mode: Mode, current: ?usize) !void {
            if (items.len == 0 or track.width <= 4 or track.height <= 4) return;
            const c = canvas.clipped(track);
            const colors = c.colors();
            const vertical = axis == .vertical;
            const step = ((if (vertical) track.height else track.width) - 4) / ui.f(items.len);
            if (step <= 1) return;
            try ui.Surface.group(c, track, c.tone(0x202125, 0xe8ebf0));
            if (mode == .single) for (items, 0..) |item, i| {
                if (if (current) |v| v != i else !item.selected) continue;
                const active: State = if (item.disabled) .{ .disabled = true } else State.from(c, item.action);
                try Choice.thumb(c, Choice.groupCell(track, items.len, i, vertical), active);
                break;
            };
            var highlight = c.listHighlight(@src(), .{ .radius = c.style(.segment).corner(13) });
            for (items, 0..) |item, i| {
                const cell = Choice.groupCell(track, items.len, i, vertical);
                const on = if (current) |v| v == i else item.selected;
                var state: State = .{ .disabled = item.disabled };
                var heat: f32 = 0;
                if (!item.disabled) {
                    highlight.track(cell);
                    heat = try c.protectedHit(cell, item.action, item.tip);
                    state = State.from(c, item.action);
                    state.heat = 0;
                }
                const color = if (item.disabled) colors.dim else if (on) colors.ink else ui.mix(colors.sub, colors.ink, heat);
                try Choice.segmentContent(c, cell, item.label, item.icon, on, state, color, mode == .multiple);
            }
            try highlight.paintSheen();
        }
    };
}

test "single and multiple toggles, optional empty state and keyboard navigation" {
    const G = For(enum { a, b, c, d });
    var items = [_]G.Item{ .{ .action = .a, .selected = true }, .{ .action = .b, .disabled = true }, .{ .action = .c } };
    var group = G{ .items = &items };
    const t = std.testing;
    try t.expect(!group.toggle(.a));
    try t.expect(!group.toggle(.b));
    try t.expect(!group.toggle(.d));
    try t.expect(group.adjacent(.a, true).? == .c);
    try t.expect(group.adjacent(.a, false).? == .c);
    try t.expect(group.toggle(.c) and !group.selected(.a));
    group.mode = .multiple;
    try t.expect(group.toggle(.a) and group.selected(.c));
    try t.expect(group.toggle(.c) and group.toggle(.a));
    group.allow_empty = false;
    try t.expect(group.toggle(.a) and !group.toggle(.a));
    group.mode = .single;
    group.allow_empty = true;
    try t.expect(group.toggle(.a) and !group.selected(.a));
    for (&items) |*item| item.disabled = true;
    try t.expect(group.adjacent(.a, true) == null);
}

test "one rounded thumb travels under fixed labels, reverses and honors reduced motion" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { first, middle, last });
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var list: @import("../draw_list.zig").List = .{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    const track = ui.rect(0, 0, 244, 30);
    const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = t.allocator, .clip = track, .time = 0, .scale = 1.25 };
    const frame = struct {
        fn draw(canvas: Kit.Canvas, now: f32, index_: usize) !ui.Rect {
            var area = canvas;
            area.time = now;
            area.list.clear();
            area.controls.begin(now);
            area.controls.pointer = .{ .x = -15, .y = -15 };
            try area.segments(area.clip, &.{
                .{ .action = .first, .label = "A" }, .{ .action = .middle, .label = "B" }, .{ .action = .last, .label = "C" },
            }, index_);
            const commands = area.list.commands.items;
            try std.testing.expectEqual(5, commands.len);
            try std.testing.expect(commands[0].paint.rectangle.radius >= 12);
            try std.testing.expectEqual(.button_cap, commands[1].paint.rectangle.material);
            try std.testing.expect(commands[1].paint.rectangle.radius >= 10);
            try std.testing.expect(commands[2].paint == .text and commands[4].paint == .text);
            try std.testing.expectEqual(.last, area.controls.hit(.{ .x = 213, .y = 15 }).?.action);
            return commands[1].bounds;
        }
    }.draw;
    const start = try frame(c, 0, 0);
    try t.expectEqual(start, try frame(c, 0.2, 2));
    const halfway = try frame(c, 0.24, 2);
    try t.expect(halfway.x > start.x and halfway.x < 162);
    try t.expectEqual(halfway, try frame(c, 0.24, 0));
    try t.expect((try frame(c, 0.265, 0)).x < halfway.x);
    controls.reduce_motion = true;
    try t.expectEqual(@as(f32, 162), (try frame(c, 0.28, 2)).x);
}
