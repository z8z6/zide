//! Identical homogeneous transform for glyphs and procedural control surfaces.
//! Keeping W lets the rasterizer interpolate both UVs and material coordinates.
const V4 = @Vector(4, f32);

pub fn project(x: f32, y: f32, axis: V4, rotation: V4) V4 {
    if (axis[2] <= 0) return .{ x, y, 0, 1 };
    const local = (y - axis[1]) / axis[2];
    const w = 1 + (local * rotation[1] + 1 - rotation[0]) * axis[3];
    return .{
        x + axis[0] * (w - 1),
        axis[1] * w + (local * rotation[0] + rotation[1]) * axis[2] * rotation[3],
        0.5 * w,
        w,
    };
}
