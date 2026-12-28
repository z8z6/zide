//! One window-wide light field. The host moves its source once per frame.
//! The physical grain stays anchored even when the focused panel changes.
const std = @import("std");

const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);

pub const Light = struct {
    pub const Mode = enum {
        off,
        fixed,
        dynamic,
        focus,

        pub fn resolve(self: Mode, matte: bool, high_contrast: bool, reduced: bool) Mode {
            if (!matte or high_contrast or self == .off) return .off;
            return if (reduced and self == .dynamic) .fixed else self;
        }
    };

    /// Per-window state. A new selection starts at the current position,
    /// including when another transition is still in progress.
    pub const Focus = struct {
        pub const duration: f32 = 0.5;
        const Point = [2]f32;

        origin: Point = .{ 0, 0 },
        target: ?Point = null,
        started: f32 = 0,

        fn position(self: Focus, now: f32) Point {
            const end = self.target.?;
            const t = std.math.clamp((now - self.started) / duration, 0, 1);
            if (t >= 1) return end;
            const weight = t * t * (3 - 2 * t);
            var p: Point = undefined;
            inline for (0..2) |i| p[i] = self.origin[i] + (end[i] - self.origin[i]) * weight;
            return p;
        }

        pub fn follow(self: *Focus, goal: ?Point, now: f32, snap: bool) ?Point {
            const end = goal orelse {
                self.* = .{};
                return null;
            };
            if (snap or self.target == null or now < self.started) {
                self.* = .{ .target = end, .origin = end, .started = now - duration };
                return end;
            }
            const p = self.position(now);
            if (!std.meta.eql(self.target.?, end)) self.* = .{ .target = end, .origin = p, .started = now };
            return p;
        }
    };

    /// Rest position in window coordinates, independent of DPI and docking.
    position: [2]f32 = .{ 0.22, 0.16 },
    strength: f32 = 0.22,
    /// Set to zero for a stationary light, even with animations enabled.
    period_seconds: f32 = 24,

    pub const Frame = struct {
        position: [2]f32,
        power: f32,
        interactive: bool,
        focused: bool = false,

        pub fn sweep(self: Frame) f32 {
            return (self.position[0] - 0.5) * self.power;
        }
    };

    pub fn frame(self: Light, seconds: f32, mode: Mode) Frame {
        var result = Frame{
            .position = self.position,
            .power = if (mode != .off) std.math.clamp(self.strength / 0.22, 0, 1.5) else 0,
            .interactive = mode == .dynamic and self.strength > 0,
        };
        if (!result.interactive or self.period_seconds <= 0) return result;
        const phase = @mod(seconds, self.period_seconds) * (std.math.tau / self.period_seconds);
        const x = @cos(phase);
        const y = @sin(phase);
        result.position[0] += 0.28 * (1 - x) + 0.11 * x * y;
        result.position[1] -= 0.115 * y;
        return result;
    }
};

fn sq(x: f32) f32 {
    return x * x;
}

fn k(x: f32) V3 {
    return @splat(x);
}

pub const Sample = struct {
    axis: V2 = .{ -0.46, -0.888 },
    power: f32 = 0,
    key: f32 = 0,
    fill: f32 = 0,
    focused: bool = false,

    pub fn dot(self: Sample, x: f32, y: f32) f32 {
        return self.axis[0] * x + self.axis[1] * y;
    }

    /// A wide reflection near the crown of a slightly curved cap. Its
    /// horizontal position follows the source even on a long, straight key.
    pub fn satin(self: Sample, x: f32, y: f32) f32 {
        if (self.power <= 0) return 0;
        const u = x - self.axis[0] * (0.83 + 0.37 * (y + 0.6));
        return self.power * (0.32 + 0.68 * self.key) * @exp2(-4.8 * sq(u) - 6.3 * sq(y + 0.57));
    }

    /// A nearby pointer nudges only the reflection on a raised control.
    /// Coordinates are in logical pixels relative to its centre.
    pub fn local(self: Sample, offset: V2, hover: f32) Sample {
        if (self.power <= 0 or hover <= 0) return self;
        const near = @max(0, 1 - (sq(offset[0]) + sq(offset[1])) / (96 * 96));
        const a = near * near * hover;
        if (a <= 0) return self;
        var result = self;
        result.axis = unit(self.axis[0] + a * offset[0] * 0.018, self.axis[1] + a * offset[1] * 0.009);
        result.key += 0.28 * a;
        return result;
    }

    /// Work in linear RGB. Broad diffuse response on dark lacquer, less
    /// headroom on pale surfaces, and an almost neutral cool shadow.
    pub fn diffuse(self: Sample, base: V3, pale: bool, amount: f32, slope: f32) V3 {
        const exposure = self.power * amount;
        if (self.focused) {
            // A satin highlight over the active strip. Keep unlit bars
            // neutral and avoid modulating the grain or colouring shadows.
            const sun = V3{ 1.2, 0.93, 0.67 };
            const direct = self.key * exposure;
            if (pale) return base * k(1 - 0.20 * (exposure - direct)) + sun * k(0.082 * direct);
            return base * k(1 + 0.44 * direct - 0.20 * exposure) + sun * k((0.055 + 0.016 * self.key) * direct);
        }
        const warm = V3{ 1.135, 1, 0.81 };
        const cool = V3{ 0.64, 0.84, 1.16 };
        if (pale) {
            const direct = self.key * (1 + 0.21 * slope);
            const bounced = (cool * k(0.025) - k(0.025)) * k(self.fill);
            return base + (warm * k(0.102 * direct) - base * k(0.087) + bounced) * k(exposure);
        }
        const gain = 1 + exposure * (0.39 * self.key - 0.17);
        const direct = self.key * (1 + 0.43 * slope);
        const sheen = 0.0036 * sq(sq(self.key));
        return base * k(gain) + (warm * k(0.014 * direct + sheen) + cool * k(0.0035 * self.fill)) * k(exposure);
    }
};

fn unit(x: f32, y: f32) V2 {
    const inverse = 1 / @sqrt(@max(0.0001, x * x + y * y));
    return .{ x * inverse, y * inverse };
}

/// Sample a single window-wide field, even for independently clipped elements.
/// The source stays above the surface, so a passing light never inverts relief.
pub fn sample(uv: V2, source: V2, power: f32) Sample {
    if (power <= 0) return .{};
    const delta = source - uv;
    const direction = unit(2.38 * (source[0] - 0.5) + 0.53 * delta[0], -0.87 + 0.57 * delta[1]);
    const spread = delta[0] + 0.17 * delta[1];
    return .{
        .axis = direction,
        .power = power,
        .key = @exp2(-7.6 * sq(spread) - 0.93 * sq(delta[1])),
        .fill = @exp2(-4.2 * sq(uv[0] + source[0] - 1) - 1.6 * sq(uv[1] - 0.88)),
    };
}

/// A soft core and a wider shoulder reach adjacent controls without washing
/// across the opposite edge of the window. The source always stays above
/// the bevel, even when it follows a toolbar near the bottom.
pub fn sampleFocus(uv: V2, source: V2, power: f32) Sample {
    if (power <= 0) return .{};
    const delta = source - uv;
    const u = sq(delta[0] + 0.24 * delta[1]);
    const horizontal = 0.82 * @exp2(-13 * u) + 0.18 * @exp2(-72 * u);
    const vertical = 0.18 + 0.82 * @exp2(-12 * sq(delta[1]));
    return .{
        .axis = unit(1.8 * (source[0] - 0.5) + 0.68 * delta[0], -0.95 + 0.34 * delta[1]),
        .power = 0.6 * power,
        .key = horizontal * vertical,
        .focused = true,
    };
}

test "the softbox traverses both sides, loops smoothly and respects motion and contrast" {
    const t = std.testing;
    const light = Light{};
    const rest = light.frame(0, .dynamic);
    const right = light.frame(12, .dynamic);
    try t.expect(rest.sweep() < -0.25 and right.sweep() > 0.25);
    try t.expectEqualDeep(rest, light.frame(24, .dynamic));
    const still = Light.Mode.dynamic.resolve(true, false, true);
    try t.expectEqualDeep(rest.position, light.frame(13, still).position);
    try t.expect(!light.frame(13, still).interactive);
    try t.expectEqual(.off, Light.Mode.dynamic.resolve(true, true, false));
    try t.expectEqual(.off, Light.Mode.fixed.resolve(false, false, false));
    try t.expectEqual(.off, Light.Mode.off.resolve(true, false, true));
    try t.expectEqualDeep(rest, (Light{ .period_seconds = 0 }).frame(9, .dynamic));
    try t.expectEqual(@as(f32, 0), light.frame(5, .off).power);
    try t.expectEqual(@as(f32, 0), (Light{ .strength = 0 }).frame(5, .dynamic).power);
    var previous = rest;
    for (1..1441) |i| {
        const next = light.frame(@as(f32, @floatFromInt(i)) / 60, .dynamic);
        try t.expect(@abs(next.position[0] - previous.position[0]) < 0.002);
        try t.expect(@abs(next.position[1] - previous.position[1]) < 0.001);
        previous = next;
    }
}

test "direction and warmth follow the source, and pointer reflections have a finite reach" {
    const t = std.testing;
    const light = Light{};
    const left = sample(.{ 0.25, 0.2 }, light.frame(0, .dynamic).position, 1);
    const right = sample(.{ 0.25, 0.2 }, light.frame(12, .dynamic).position, 1);
    try t.expect(left.axis[0] < 0 and right.axis[0] > 0 and left.axis[1] < 0 and right.axis[1] < 0);
    try t.expect(left.key > right.key + 0.55);
    try t.expectEqualDeep(left, left.local(.{ 0, -96 }, 1));
    try t.expectEqualDeep(left, left.local(.{ 11, 0 }, 0));
    try t.expect(left.local(.{ 25, 0 }, 1).axis[0] > left.axis[0]);
    try t.expectEqualDeep(k(0.02), left.diffuse(k(0.02), false, 0, 1));
    const lit = left.diffuse(k(0.02), false, 1, 0);
    try t.expect(lit[0] > lit[2] and lit[0] < 0.05);
}

test "focus is stationary at rest and retargets mid-flight without jumping" {
    const t = std.testing;
    const editor = [2]f32{ 0.25, 0.125 };
    const outline = [2]f32{ 0.875, 0.125 };
    const files = [2]f32{ 0.375, 0.75 };
    var track = Light.Focus{};
    try t.expectEqual(editor, track.follow(editor, 1, false).?);
    try t.expectEqual(editor, track.follow(outline, 12, false).?);
    const middle = track.follow(outline, 12.25, false).?;
    try t.expectEqual([2]f32{ 0.5625, 0.125 }, middle);
    try t.expectEqual(middle, track.follow(files, 12.25, false).?);
    try t.expectEqual(files, track.follow(files, 12.75, false).?);
    try t.expectEqual(files, track.follow(files, 87, false).?);
    try t.expectEqual(outline, track.follow(outline, 88, true).?);
    try t.expectEqual(outline, track.follow(editor, 89, false).?);
    try t.expect(track.follow(null, 89.1, false) == null);
    try t.expectEqual(files, track.follow(files, 89.2, false).?);
    try t.expectEqual(.focus, Light.Mode.focus.resolve(true, false, true));
    try t.expectEqual(.off, Light.Mode.focus.resolve(true, true, false));
    try t.expectEqual(.off, Light.Mode.focus.resolve(false, false, false));
    try t.expect(!(Light{}).frame(37, .focus).interactive);
}

test "focus warms the active strip without a moving fill or light on content" {
    const t = std.testing;
    const p = V2{ 0.32, 0.09 };
    const lamp = sampleFocus(p, p, 1);
    try t.expect(lamp.key > 0.99 and lamp.focused);
    try t.expect(sampleFocus(p, .{ 0.88, 0.12 }, 1).key < 0.08);
    try t.expect(sampleFocus(p, .{ 0.32, 0.77 }, 1).key < 0.2);
    for ([_]bool{ false, true }) |pale| {
        const base = k(if (pale) 0.78 else 0.022);
        const lit = lamp.diffuse(base, pale, 1, -1);
        try t.expect(lit[0] > lit[2] and lit[2] > base[2]);
        try t.expectEqualDeep(lit, lamp.diffuse(base, pale, 1, 1));
        try t.expectEqualDeep(base, sampleFocus(p, p, 0).diffuse(base, pale, 1, 1));
    }
}
