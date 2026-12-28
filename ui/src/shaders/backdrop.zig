//! Downsample the scene without skipping thin glyphs, then composite the
//! filtered texture with a stationary fine grain and a one-pixel inner rim.
const spirv = @import("std").spirv;
const quad = @import("sampled_quad.zig");
const sdf = @import("sdf.zig");
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);
const V4 = @Vector(4, f32);
const paint = @extern(*addrspace(.push_constant) const @import("parameters.zig").Backdrop, .{ .name = "paint" });

comptime {
    @export(&quad.fullscreenVertex, .{ .name = "vertex" });
}

fn sat(x: f32) f32 {
    return @min(1, @max(0, x));
}

fn k(x: f32) V3 {
    return @splat(x);
}

export fn fragment() callconv(.{ .spirv_fragment = .{} }) void {
    const uv = quad.uv_in.*;
    if (paint.scale == 0) {
        // Sixteen bilinear fetches cover an 8x8 block of source pixels.
        var sum: V4 = @splat(0);
        const axis = [_]f32{ -3, -1, 1, 3 };
        inline for (axis) |y| {
            inline for (axis) |x| {
                const dp = V2{ x, y } / paint.extent;
                sum += spirv.imageSampleImplicitLod(quad.source, uv + dp);
            }
        }
        quad.color.* = sum * @as(V4, @splat(1.0 / 16.0));
        return;
    }
    const sample = spirv.imageSampleImplicitLod(quad.source, uv);
    const pixel = uv * paint.extent;
    const half = V2{ paint.bounds[2] * 0.5, paint.bounds[3] * 0.5 };
    const p = pixel - V2{ paint.bounds[0], paint.bounds[1] } - half;
    const distance = sdf.rounded(p, half, @min(paint.radius, @min(half[0], half[1])));
    const rim = sat(distance + 0.5 + @max(1, paint.scale));
    const top = sat(0.5 - p[1] / paint.bounds[3]);
    const seed = @floor(pixel[0]) * 0.06711056 + @floor(pixel[1]) * 0.00583715;
    const noise = (seed - @floor(seed)) * 52.982;
    const tint = paint.tint;
    const grain = (noise - @floor(noise) - 0.5) * (0.003 + 0.016 * tint[1]);
    const base = V3{ sample[0], sample[1], sample[2] };
    var rgb = base * k(1 - tint[3]) + V3{ tint[0], tint[1], tint[2] } * k(tint[3]);
    rgb += k(grain + (top - 0.5) * 0.009);
    rgb += k((0.028 + top * 0.024 - 0.17 * tint[1]) * rim);
    quad.color.* = .{ rgb[0], rgb[1], rgb[2], sat(0.5 - distance) * sat(paint.opacity) };
}
