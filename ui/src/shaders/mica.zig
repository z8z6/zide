//! Window-relative Mica for title bars, tabs and status bars.
const spirv = @import("std").spirv;
const quad = @import("quad.zig");
const sdf = @import("sdf.zig");
const field = @import("mica_field.zig");
const paint = quad.paint;
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);

export fn vertex() callconv(.spirv_vertex) void {
    quad.vertex();
}

fn k(f: f32) V3 {
    return @splat(f);
}

fn sat(f: f32) f32 {
    return @min(1, @max(0, f));
}

fn fract(v: f32) f32 {
    return v - @floor(v);
}

export fn fragment() callconv(.{ .spirv_fragment = .{} }) void {
    const pixel = V2{ spirv.frag_coord[0], spirv.frag_coord[1] };
    const frame = paint.inverse_size_light_position;
    const geo = paint.center_half_size;
    const half = V2{ geo[2], geo[3] };
    const p = pixel - V2{ geo[0], geo[1] };
    const distance = sdf.rounded(p, half, paint.radius);
    const coverage = sat(0.5 - distance);
    const pale = paint.parameters[2] > 0.5;
    const intensity = sat(paint.parameters[3]);
    const chrome = paint.material == @backingInt(quad.MicaLayer.chrome);
    const local = p / @max(half, @as(V2, @splat(1))) * @as(V2, @splat(0.5)) + @as(V2, @splat(0.5));
    const uv = pixel * V2{ frame[0], frame[1] } + V2{ frame[2] * 0.37, frame[3] * 0.29 };
    // Adjacent strips share window coordinates, even across splitters.
    const info = paint.detail;
    const tint = field.colour(uv, .{ info[0], info[1], info[2] });
    const focus = sat(info[3]);
    const weight: f32 = if (chrome) 1.17 * intensity else 0.34 * intensity;
    const grain = fract(52.982 * fract(pixel[0] * 0.06711 + pixel[1] * 0.00584)) - 0.5;
    const base = V3{ paint.rgba[0], paint.rgba[1], paint.rgba[2] };
    var rgb = base;
    if (pale) {
        const slope: f32 = if (chrome) 0.047 else 0.009;
        const gain: f32 = if (chrome) 1 else 0.73;
        rgb *= k(1 + (0.5 - local[1]) * slope);
        rgb += field.pearl(tint) * k(weight * gain * focus) + k(grain * 0.008 * focus);
    } else {
        const slope: f32 = if (chrome) 0.15 else 0.035;
        rgb *= k(1 + (0.5 - local[1]) * slope);
        rgb += tint * k(weight * focus) + k(grain * (0.00072 + 0.00115 * weight) * focus);
    }
    if (chrome) {
        // One physical pixel of reflected light on the upper edge.
        const light = (1 - local[1]) * (1 - 0.30 * local[0]);
        const line = sat(distance + 1.45);
        const lift: f32 = if (pale) 0.19 else 0.023;
        rgb += k(line * lift * (0.16 + light * light));
    }
    quad.color.* = .{ rgb[0], rgb[1], rgb[2], paint.rgba[3] * coverage };
}
