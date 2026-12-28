//! Pure distance fields shared by SPIR-V shaders and host-side material tests.
const V2 = @Vector(2, f32);

pub fn rounded(p: V2, half: V2, radius: f32) f32 {
    const q = @abs(p) - half + @as(V2, @splat(radius));
    const x = @max(0, q[0]);
    const y = @max(0, q[1]);
    return @sqrt(x * x + y * y) + @min(0, @max(q[0], q[1])) - radius;
}

/// Distance in units of the horizontal and vertical falloff. Smooth the
/// coverage at both ends, including where the two edge fades meet.
pub fn softCoverage(p: V2, half: V2, falloff: V2) f32 {
    const outside = @max(@as(V2, @splat(0)), @abs(p) - (half - falloff));
    const q = outside / falloff;
    const t = @min(1, @sqrt(q[0] * q[0] + q[1] * q[1]));
    return 1 - t * t * (3 - 2 * t);
}

test "soft fill keeps the center opaque and fades to zero without a corner seam" {
    const t = @import("std").testing;
    const half = V2{ 80, 32 };
    const falloff = V2{ 24, 12 };
    try t.expectEqual(@as(f32, 1), softCoverage(.{ 56, 20 }, half, falloff));
    try t.expectEqual(@as(f32, 0.5), softCoverage(.{ -68, 0 }, half, falloff));
    try t.expectEqual(@as(f32, 0.5), softCoverage(.{ 0, 26 }, half, falloff));
    try t.expectEqual(@as(f32, 0), softCoverage(.{ 0, 32 }, half, falloff));
    try t.expectEqual(@as(f32, 0), softCoverage(.{ 76, -30 }, half, falloff));
}
