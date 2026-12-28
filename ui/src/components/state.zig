//! Shared visual state for retained controls and directly painted widgets.
focused: bool = false,
selected: bool = false,
expanded: bool = false,
hovered: bool = false,
pressed: bool = false,
/// Optional continuous values. Hand-painted widgets may supply just the flags.
depression: ?f32 = null,
heat: ?f32 = null,
disabled: bool = false,
invalid: bool = false,
pointer: @import("../layout.zig").Point = @import("controls.zig").none,

pub fn hoverAmount(self: @This()) f32 {
    if (self.disabled) return 0;
    return @import("std").math.clamp(self.heat orelse @as(f32, if (self.hovered) 1 else 0), 0, 1);
}

pub fn pressAmount(self: @This()) f32 {
    if (self.disabled) return 0;
    return @import("std").math.clamp(self.depression orelse @as(f32, if (self.pressed) 1 else 0), 0, 1);
}

pub fn from(c: anytype, action: @TypeOf(c).ActionType) @This() {
    const ctl = c.controls;
    const eql = @import("std").meta.eql;
    return .{
        .pointer = ctl.pointer,
        .heat = ctl.heat(action),
        .depression = ctl.travel.amount(action, ctl.now),
        .focused = if (ctl.keyboard) |a| eql(a, action) else false,
        .hovered = if (ctl.hover) |a| eql(a, action) else false,
        .pressed = if (ctl.pressed) |a| eql(a, action) else false,
    };
}

/// Only one button can be held by a pointer or armed by the keyboard.
/// Keep one reversible animation per surface, independent of row count.
pub fn Travel(comptime Id: type) type {
    return struct {
        const Self = @This();
        const std = @import("std");
        key: ?Id = null,
        start: f32 = 0,
        from: f32 = 0,
        held: bool = false,

        pub fn update(self: *Self, current: ?Id, now: f32, reduced: bool) void {
            if (reduced) {
                self.* = .{ .key = current, .held = current != null, .from = if (current != null) 1 else 0, .start = now };
                return;
            }
            if (current) |key| {
                if (self.held and std.meta.eql(key, self.key.?)) return;
                // Give immediate feedback, including clicks shorter than a frame.
                self.from = @max(self.amount(key, now), 0.56);
                self.key = key;
                self.held = true;
                self.start = now;
            } else if (self.held) {
                self.from = self.amount(self.key.?, now);
                self.start = now;
                self.held = false;
            } else if (now - self.start >= 0.105) {
                self.key = null;
            }
        }

        pub fn amount(self: Self, key: Id, now: f32) f32 {
            if (!std.meta.eql(key, self.key orelse return 0)) return 0;
            const t = @import("controls.zig").ease((now - self.start) / @as(f32, if (self.held) 0.048 else 0.105));
            return if (self.held) self.from + (1 - self.from) * t else self.from * (1 - t);
        }
    };
}

test "button travel reverses on release and has an immediate reduced-motion path" {
    const expect = @import("std").testing.expect;
    var t: Travel(u8) = .{};
    t.update(2, 0, false);
    const part = t.amount(2, 0.022);
    try expect(part > 0 and part < 1 and t.amount(3, 0.022) == 0);
    t.update(null, 0.022, false);
    try expect(t.amount(2, 0.022) == part and t.amount(2, 0.04) < part);
    t.update(2, 0.04, false);
    try expect(t.amount(2, 0.1) == 1);
    t.update(null, 0.1, false);
    try expect(t.amount(2, 0.21) == 0);
    t.update(2, 1, true);
    try expect(t.amount(2, 1) == 1);
    t.update(null, 1, true);
    try expect(t.amount(2, 1) == 0);
}
