//! Linear and rotary controls share clamping, stepping, keyboard input and
//! numeric readouts. A gesture lives in the capturing host, never in a widget.
const std = @import("std");
const ui = @import("controls.zig");
const State = @import("state.zig");

pub const Slider = Control(.slider);
pub const Fader = Control(.fader);
pub const Knob = Control(.knob);

pub const Gesture = struct {
    origin: ui.Point = .{ .x = 0, .y = 0 },
    offset: f32 = 0,
    fraction: f32 = 0,
    precision: f32 = 1,
};

const Display = struct {
    width: f32 = 48,
    suffix: []const u8 = "",
    decimals: u2 = 0,
};
const Direction = enum { left, right, up, down, home, end, page_up, page_down };
const Shape = enum { slider, fader, knob };

fn Control(comptime shape: Shape) type {
    return struct {
        const Self = @This();
        pub const Key = Direction;
        pub const Readout = Display;

        min: f32 = 0,
        max: f32 = 1,
        step: f32 = 0.01,
        value: f32 = 0,
        readout: ?Readout = null,
        /// Optional rotary caption. The dial can also be used without text.
        label: if (shape == .knob) []const u8 else void = if (shape == .knob) "" else {},

        pub fn valid(self: Self) bool {
            return std.math.isFinite(self.min) and std.math.isFinite(self.max) and self.max > self.min and
                std.math.isFinite(self.max - self.min) and std.math.isFinite(self.step) and self.step >= 0;
        }

        pub fn fraction(self: Self) f32 {
            if (!self.valid() or !std.math.isFinite(self.value)) return 0;
            return std.math.clamp((self.value - self.min) / (self.max - self.min), 0, 1);
        }

        /// Zero step gives continuous movement. The final endpoint remains reachable
        /// for ranges whose length is not a multiple of the step.
        pub fn set(self: *Self, requested: f32) bool {
            if (!self.valid() or !std.math.isFinite(requested)) return false;
            var next = std.math.clamp(requested, self.min, self.max);
            if (self.step > 0 and next != self.max) {
                const count = @round((next - self.min) / self.step);
                next = std.math.clamp(self.min + count * self.step, self.min, self.max);
            }
            if (next == self.value) return false;
            self.value = next;
            return true;
        }

        pub fn key(self: *Self, code: Key) bool {
            const unit = if (self.step > 0) self.step else (self.max - self.min) / 100;
            const next = switch (code) {
                .home => self.min,
                .end => self.max,
                .left, .down => if (self.value >= self.max and self.step > 0)
                    self.min + (@ceil((self.max - self.min) / unit) - 1) * unit
                else
                    self.value - unit,
                .right, .up => self.value + unit,
                .page_down => self.value - 10 * unit,
                .page_up => self.value + 10 * unit,
            };
            return self.set(next);
        }

        pub fn reserved(self: Self, r: ui.Rect) f32 {
            const label = self.readout orelse return 0;
            return if (r.width >= label.width + 56) @max(0, label.width) else 0;
        }
        /// Segment traveled by the centre of the thumb. Painting and hit testing
        /// use the same limits, including the space reserved for a readout.
        pub fn track(self: Self, r: ui.Rect) ui.Rect {
            const w = @max(0, r.width - self.reserved(r));
            const pad = @min(if (shape == .fader) @as(f32, 12.5) else 9, w * 0.25);
            return ui.rect(r.x + pad, ui.cy(r) - 2, w - 2 * pad, 4);
        }

        pub fn drag(self: *Self, r: ui.Rect, x: f32) bool {
            if (shape == .knob) @compileError("Rotary controls need an initial angle. Use begin and dragFrom.");
            const rail = self.track(r);
            if (rail.width <= 0 or !std.math.isFinite(x)) return false;
            const t = std.math.clamp((x - rail.x) / rail.width, 0, 1);
            return self.set(if (t == 1) self.max else self.min + (self.max - self.min) * t);
        }

        pub fn begin(self: Self, r: ui.Rect, p: ui.Point, fine: bool) Gesture {
            const t = self.fraction();
            var result = Gesture{ .origin = p, .fraction = t, .precision = if (fine) 0.1 else 1 };
            if (shape == .fader) {
                const rail = self.track(r);
                const dx = p.x - (rail.x + t * rail.width);
                if (@abs(dx) <= 11) result.offset = dx;
            }
            return result;
        }

        /// Turn clockwise by dragging up or right. Relative movement avoids an
        /// angle discontinuity at the dial's lower gap. Shift is sampled at press.
        pub fn dragFrom(self: *Self, r: ui.Rect, p: ui.Point, gesture: Gesture) bool {
            if (shape != .knob) return self.drag(r, p.x - gesture.offset);
            const delta = (p.x - gesture.origin.x) - (p.y - gesture.origin.y);
            if (!std.math.isFinite(delta)) return false;
            const t = std.math.clamp(gesture.fraction + delta * gesture.precision / 150, 0, 1);
            return self.set(if (t == 1) self.max else self.min + (self.max - self.min) * t);
        }

        pub fn valueText(self: Self, c: anytype) ![]const u8 {
            const label = self.readout orelse return "";
            return switch (label.decimals) {
                0 => c.format("{d:.0}{s}", .{ self.value, label.suffix }),
                1 => c.format("{d:.1}{s}", .{ self.value, label.suffix }),
                2 => c.format("{d:.2}{s}", .{ self.value, label.suffix }),
                3 => c.format("{d:.3}{s}", .{ self.value, label.suffix }),
            };
        }

        pub fn paintValue(self: Self, c: anytype, r: ui.Rect, room: f32, style: ui.Appearance.Style) !void {
            if (self.readout == null or room <= 1) return;
            try c.text(ui.rect(ui.right(r) - room, r.y, room, r.height), .{
                .value = try self.valueText(c),
                .right = true,
                .face = .code,
                .size = style.font_size orelse 12.4,
                .color = style.color,
            });
        }

        pub fn paint(self: Self, canvas: anytype, r: ui.Rect, state: State) !void {
            if (r.empty()) return;
            const c = canvas.clipped(r);
            if (shape == .fader) return @import("hardware.zig").fader(self, c, r, state);
            if (shape == .knob) return @import("hardware.zig").knob(self, c, r, state);
            const colors = c.colors();
            const rail = self.track(r);
            const x = rail.x + rail.width * self.fraction();
            const active = !state.disabled and self.valid();
            const tint = if (active) colors.focus else colors.dim;
            var interaction = state;
            interaction.disabled = !active;
            const style = c.appearance().well(.rail, interaction, colors.switch_off);
            try self.paintValue(c, r, self.reserved(r), style);
            try ui.Surface.rail(c, rail, self.fraction(), style, tint);
            const d: f32 = if (active and (state.hovered or state.pressed)) 15 else 13;
            const knob = ui.rect(x - d / 2, ui.cy(r) - d / 2, d, d);
            if (state.focused and active) try c.fill(knob.inset(-2), ui.alpha(tint, 0.35), 10);
            const thumb = c.resolve(.knob, interaction);
            interaction.focused = false;
            const top = try ui.Keycap.surface(c, knob, .{
                .profile = .knob,
                .resolved = thumb,
                .travel = 1.2,
                .radius = thumb.corner(d * 0.5),
                .relief = 0.72,
            }, interaction);
            const mark = d - @as(f32, if (state.pressed) 6 else 7);
            try c.fill(ui.mid(top, mark, mark), tint, mark * 0.5);
        }
    };
}

test "slider clamps drag, shares snapping with keys and supports partial end steps" {
    const t = std.testing;
    var s = Slider{ .min = -5, .max = 5, .step = 3 };
    const bounds = ui.rect(10, 0, 118, 30);
    try t.expect(s.drag(bounds, -100));
    try t.expectEqual(-5, s.value);
    try t.expect(s.drag(bounds, 69));
    try t.expectEqual(1, s.value);
    try t.expect(s.drag(bounds, 300));
    try t.expectEqual(5, s.value);
    try t.expect(s.key(.left));
    try t.expectEqual(4, s.value);
    try t.expect(s.key(.home));
    try t.expect(!s.key(.down));
    try t.expect(!s.set(std.math.nan(f32)));
    s.max = s.min;
    try t.expect(!s.drag(bounds, 67));
    try t.expectEqual(0, s.fraction());
}
