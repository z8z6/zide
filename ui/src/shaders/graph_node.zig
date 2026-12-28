//! Shared graph surface and sockets. Work in framebuffer pixels for edge
//! coverage, node-local units for lighting, and linear RGB for compositing.
const spirv = @import("std").spirv;
const quad = @import("quad.zig");
const sdf = @import("sdf.zig");
const lacquer = @import("lacquer.zig");
const paint = quad.paint;
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);

fn v(x: f32) V3 {
    return @splat(x);
}
fn sat(x: f32) f32 {
    return @min(1, @max(0, x));
}
fn mix(a: V3, b: V3, amount: f32) V3 {
    return a + (b - a) * v(sat(amount));
}
fn sq(x: f32) f32 {
    return x * x;
}
fn local() V2 {
    return .{ spirv.frag_coord[0] - paint.center_half_size[0], spirv.frag_coord[1] - paint.center_half_size[1] };
}

pub fn shell(tint: V3, opacity: f32) void {
    const half = V2{ paint.center_half_size[2], paint.center_half_size[3] };
    const p = local();
    const scale = @max(0.05, paint.parameters[1] * paint.detail[1]);
    const light = paint.parameters[2] > 0.5;
    const hover = sat(paint.parameters[3]);
    const selected = sat(paint.detail[2]);
    const d = sdf.rounded(p, half, paint.radius);
    const u = sat(0.5 + 0.5 * p[0] / @max(1, half[0]));
    const y = (p[1] + half[1]) / scale;
    const header = @max(1, paint.detail[0]);
    const seam = y - header;
    const body_y = sat(seam / @max(1, 2 * half[1] / scale - header));

    // A coloured lacquer cap, darker on the right, with a broad reflection
    // along the top. Keep the area immediately behind the title subdued.
    const falloff = sat(1 - u * 0.96);
    const gloss = lacquer.gloss(y);
    const stripe = lacquer.reflection(u, y / header);
    const cap = tint * v((0.046 + 0.56 * falloff) * (0.86 + 0.36 * gloss + 0.18 * hover)) +
        v(0.009 + 0.015 * u + gloss * (0.037 + 0.066 * stripe));
    const shade = @exp2(-@max(0, seam) * 0.058);
    const body = if (light)
        mix(V3{ 0.93, 0.946, 0.969 }, V3{ 0.756, 0.793, 0.848 }, body_y * 0.7 + 0.13 * u) + v(hover * 0.036)
    else
        V3{ 0.0041, 0.0047, 0.0052 } + v(0.008 * shade + 0.0021 * (1 - u) + hover * 0.006);
    var rgb = mix(cap, body * v(1 - 0.27 * @exp2(-@max(0, seam) * 1.35)), sat(seam * scale + 0.5));

    // A continuous bevel follows the rounded contour, including its corners.
    const width = @max(0.88, 0.94 * scale);
    const ridge = lacquer.ridge(d, width);
    const upper = @exp2(-@max(0, y - 2) * 0.46);
    const side_light = (1 - u) * 0.011 + 0.003 + 0.017 * hover;
    rgb += v(ridge * (side_light + upper * (0.22 + 0.12 * stripe)));
    const border = if (light) V3{ 0.108, 0.134, 0.17 } else V3{ 0.0011, 0.0014, 0.0021 };
    rgb = mix(rgb, border, sat(d + width + 0.5));

    const edge = sat(0.5 - d);
    const ring = sat(0.5 + @max(1.2, scale * 1.65) - d) * selected;
    const mask = @max(edge, ring);
    const focus = v(if (light) 0.09 else 0.59);
    rgb = mix(rgb, focus, ring * sat(d + 0.56));

    // Blend the contact shadow and the wider drop shadow once, so adjacent
    // outlines and the underlay never receive a second layer of darkening.
    const drop = sdf.rounded(p - V2{ 0, scale * 2.9 }, half, paint.radius) / scale;
    const shadow = (0.51 * @exp2(-@max(0, drop) * 0.43) + 0.36 * @exp2(-@max(0, d / scale) * 0.84)) *
        sat((16 - d / scale) * 0.25) * (if (light) @as(f32, 0.40) else 1);
    const alpha = mask + (1 - mask) * shadow;
    const color = rgb * v(mask / @max(0.00001, alpha));
    quad.color.* = .{ color[0], color[1], color[2], opacity * alpha };
}

pub fn pin(tint: V3, opacity: f32) void {
    const scale = @max(0.05, paint.parameters[1] * paint.detail[3]);
    const p = local() / @as(V2, @splat(scale));
    const shape = paint.detail[0];
    const connected = paint.detail[1] > 0.5;
    const light = paint.parameters[2] > 0.5 and shape != 2;
    var d: f32 = 0;
    if (shape == 1) {
        // A five-sided execution socket with a forward-facing tip.
        d = @max(@max(-5.1 - p[0], @abs(p[1]) - 6), (p[0] + @abs(p[1]) - 6.1) * 0.7071);
    } else if (shape == 2) {
        d = sdf.rounded(p, .{ 5.1, 5.1 }, 1.45);
    } else {
        d = @sqrt(sq(p[0]) + sq(p[1])) - 5;
    }
    const edge = sat(0.5 - d * scale);
    const rim = sat(0.5 - (d - 1.15) * scale);
    const empty = if (light) V3{ 0.94, 0.96, 1.0 } else V3{ 0.002, 0.003, 0.004 };
    const ink = tint * v(1.0 + 0.21 * sat(-p[1] * 0.2) + 0.22 * sat(paint.parameters[3]));
    const interior = if (connected) ink else mix(ink, empty, sat(0.5 - (d + 1.65) * scale));
    const trim = if (light) V3{ 0.59, 0.63, 0.71 } else V3{ 0.001, 0.002, 0.003 };
    var color = mix(trim, interior, edge);
    var alpha = rim;
    if (shape == 0 and paint.detail[2] > 0) {
        const arrow = @max(5.8 - p[0], (p[0] + @abs(p[1]) - 9.1) * 0.7071);
        const fill = sat(0.5 - arrow * scale);
        color = mix(color, ink, fill);
        alpha = @max(alpha, fill);
    }
    quad.color.* = .{ color[0], color[1], color[2], opacity * alpha };
}
