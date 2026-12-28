const spirv = @import("std").spirv;
const quad = @import("sampled_quad.zig");

const V2 = @Vector(2, f32);
const paint = @extern(*addrspace(.push_constant) const @import("parameters.zig").Plane, .{ .name = "paint" });

export fn vertex() callconv(.spirv_vertex) void {
    const uv = quad.corners[spirv.vertex_index] * @as(V2, @splat(1.16)) - @as(V2, @splat(0.08));
    quad.uv_out.* = uv;
    const tr = paint.center_scale;
    const r = paint.angles;
    const size = paint.geometry;
    const x = (uv[0] - 0.5) * size[0];
    const y = (uv[1] - 0.5) * size[1];
    const depth = x * r[1];
    const w = 1 + (depth * r[2] + y * r[3]) * size[2];
    spirv.position_out.* = .{ tr[0] * w + x * r[0] * tr[2], tr[1] * w + (y * r[2] - depth * r[3]) * tr[3], 0.5 * w, w };
}

const rounded = @import("sdf.zig").rounded;
fn sat(v: f32) f32 {
    return @max(0, @min(v, 1));
}
const V3 = @Vector(3, f32);
fn k(n: f32) V3 {
    return @splat(n);
}

export fn fragment() callconv(.{ .spirv_fragment = .{} }) void {
    const uv = quad.uv_in.*;
    const sampled = spirv.imageSampleImplicitLod(quad.source, uv);
    const size = paint.geometry;
    const half = V2{ size[0] * 0.5, size[1] * 0.5 };
    const pos = (uv - @as(V2, @splat(0.5))) * half * @as(V2, @splat(2));
    const style = paint.style;
    const rim = style[2];
    const angle = paint.angles[1];
    const accent = V3{ paint.tint[0], paint.tint[1], paint.tint[2] };
    const radius = 7 * rim;
    const d = rounded(pos, half, radius);
    const face = sat(0.5 - d * size[3]);
    const wall = sat(0.5 - rounded(pos + V2{ 4.2 * angle * rim, -2.3 * rim }, half, radius) * size[3]);
    const edge = sat(1.8 - @abs(d + 0.8) * size[3]);
    const margin = @min(@min(uv[0], uv[1]), 1 - @max(uv[0], uv[1]));
    const fade = sat((margin + 0.08) / 0.062);
    const drop = @min(14, half[1] * 0.048);
    const sweep = style[3];
    const shadow = 0.7 * @exp2(-@max(0, rounded(pos - V2{ (-0.38 - 1.6 * sweep) * drop, drop }, half, radius)) * 0.115) * fade * fade * (3 - 2 * fade);
    const top = sat(1 - uv[1] * 1.35);
    const highlight = 0.029 * @exp2(-@abs(uv[0] + uv[1] * 0.32 - 0.46 + angle * 0.24 - sweep) * 4.8);
    const image = V3{ sampled[0], sampled[1], sampled[2] };
    const glass = image * k(style[0] * (1 - 0.23 * rim * uv[0])) + k(rim * highlight * (0.25 + top));
    const stroke = accent * k(0.32 + 0.48 * top) + k(0.085 + 0.145 * top + 0.18 * sweep * (uv[0] - 0.5));
    const front = glass + k(edge * rim) * (stroke - glass);
    const body = accent * k(0.06 + 0.11 * top) + k(0.013);
    const jet = body * k(wall);
    const rgb = jet + k(face) * (front - jet);
    quad.color.* = .{ rgb[0], rgb[1], rgb[2], style[1] * @max(face, rim * @max(wall, shadow)) };
}
