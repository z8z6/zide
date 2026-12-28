//! A low-frequency colour field shared across the window. Each coefficient
//! is a small addition in linear light, independent of the panel base colour.
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);

fn lobe(p: V2, origin: V2, falloff: V2) V3 {
    const d = (p - origin) * falloff;
    return @splat(@exp2(-d[0] * d[0] - d[1] * d[1]));
}

/// The system accent influences the cool part of the field. Its contribution
/// is bounded so a very bright or unsaturated accent cannot wash out text.
pub fn colour(uv: V2, accent: V3) V3 {
    const x = uv[0];
    const y = uv[1];
    const p = V2{ x + 0.095 * y * (1 - 1.5 * x), y + 0.19 * (x - 0.46) * (x - 0.46) };
    const ocean = V3{ 0.003, 0.009, 0.020 } + accent * accent * @as(V3, @splat(0.017));
    var result = V3{ 0.001, 0.023, 0.020 } * lobe(p, .{ -0.04, 0.25 }, .{ 4.7, 2.8 });
    result += ocean * lobe(p, .{ 0.28, -0.03 }, .{ 4.1, 2.9 });
    result += V3{ 0.021, 0.005, 0.033 } * lobe(p, .{ 0.60, 0.21 }, .{ 4.8, 3.1 });
    result += V3{ 0.031, 0.010, 0.004 } * lobe(p, .{ 0.95, 0.04 }, .{ 4.1, 4.0 });
    result += V3{ 0.001, 0.018, 0.017 } * lobe(p, .{ 1.04, 0.62 }, .{ 4.9, 3.0 });
    result += ocean * lobe(p, .{ 0.69, 0.90 }, .{ 4.4, 3.2 });
    result += V3{ 0.025, 0.005, 0.014 } * lobe(p, .{ 0.37, 1.04 }, .{ 4.7, 3.3 });
    result += V3{ 0.020, 0.011, 0.003 } * lobe(p, .{ 0.03, 0.89 }, .{ 4.0, 4.0 });
    return result;
}

/// On pale bases, pull the complementary channels down as well as lifting
/// the dominant hue. Purely additive lighting would clip pastel gradients.
pub fn pearl(tint: V3) V3 {
    const peak = @max(tint[0], tint[1], tint[2]);
    return (tint - @as(V3, @splat(peak * 0.76))) * @as(V3, @splat(6.8));
}

test "pastel Mica keeps its colour at the light end of the range" {
    const testing = @import("std").testing;
    const hue = pearl(colour(.{ 0, 0.21 }, @splat(0.35)));
    try testing.expect(hue[1] > hue[0] + 0.1 and hue[0] < 0);
    for (0..41) |i| for (0..31) |j| {
        const x = @as(f32, @floatFromInt(i)) / 40;
        const y = @as(f32, @floatFromInt(j)) / 30;
        const c = pearl(colour(.{ x, y }, .{ 0, 0.4, 1 }));
        inline for (0..3) |k| try testing.expect(c[k] > -0.28 and c[k] < 0.09);
    };
}

test "Mica adds bounded light even with a white system accent" {
    const testing = @import("std").testing;
    for (0..41) |i| for (0..31) |j| {
        const x = @as(f32, @floatFromInt(i)) / 40;
        const y = @as(f32, @floatFromInt(j)) / 30;
        const c = colour(.{ x, y }, @splat(1));
        inline for (0..3) |k| try testing.expect(c[k] >= 0 and c[k] < 0.054);
    };
}

test "Mica keeps warm and cool regions for a neutral desktop" {
    const testing = @import("std").testing;
    const left = colour(.{ 0, 0.22 }, @splat(0.4));
    const right = colour(.{ 0.96, 0.04 }, @splat(0.4));
    const centre = colour(.{ 0.59, 0.20 }, @splat(0.4));
    try testing.expect(left[1] > left[0] + 0.012);
    try testing.expect(right[0] > right[2] + 0.012);
    try testing.expect(centre[2] > centre[1] + 0.012);
}
