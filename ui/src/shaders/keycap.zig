//! Buttons and keys have only a face and skirt. Switches have a machined rim,
//! a reflected strip light and a small shadow that follows their travel.
//! Distances are in framebuffer pixels. Colour calculations use linear RGB.
const sdf = @import("sdf.zig");
const lacquer = @import("lacquer.zig");
const Sample = @import("lighting.zig").Sample;
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);
const V4 = @Vector(4, f32);

fn sat(v: f32) f32 {
    return @min(1, @max(0, v));
}
fn k(v: f32) V3 {
    return @splat(v);
}

/// Shared node lighting, scaled down to a switch. Attenuate the top
/// reflection quickly to keep the centre of a small knob legible.
fn knobLight(base: V3, u: f32, t: f32, height: f32, d: f32, width: f32, light: bool, heat: f32, press: f32) V3 {
    const y = t * height;
    const stripe = lacquer.reflection(u - heat * 0.11, t);
    const gloss = lacquer.gloss(y * @max(1.12, 25 / height));
    const ridge = lacquer.ridge(d - width, width);
    const upper = @exp2(-@max(0, y - 1.3) * 0.61);
    const falloff = 1 - u;
    const slope: f32 = if (light)
        0.88 + 0.092 * falloff + 0.128 * (1 - t)
    else
        0.42 + 0.62 * falloff + 0.34 * (1 - t);
    const shine = gloss * (0.033 + 0.078 * stripe);
    const glint = ridge * (0.006 + 0.017 * falloff + 0.012 * heat + upper * (0.157 + 0.155 * stripe));
    const reflection = (shine + glint) * (1 - press * 0.68) * (1 + heat * 0.23);
    const back = @exp2(-@max(0, y) * 0.85);
    const edge = sat(1.25 + d / width) * t;
    const gain: f32 = if (light) 0.48 else 1;
    const shade_face = 1 - gain * (press * (0.15 + back * 0.49) + 0.23 * edge);
    return base * k(slope * shade_face) + k(reflection);
}

pub fn shade(base: V3, p: V2, half: V2, radius: f32, scale: f32, pale: bool, relief: f32, detail: V4, knob: bool, lamp: Sample) V4 {
    const travel = @min(detail[0] * scale, half[1] * 0.34);
    const press = detail[1];
    const width = @max(0.94, scale * 0.86);
    const rim: f32 = if (knob) @min(width, 0.28 * @min(half[0], half[1])) else 0;
    const outline = sdf.rounded(p, half, radius);
    const extent = @max(half - V2{ rim, rim + travel * 0.5 }, V2{ 0.25, 0.25 });
    const pos = p - V2{ 0, travel * (press - 0.5) };
    const corner = @min(@max(0, radius - rim), extent[0], extent[1]);
    const d = sdf.rounded(pos, extent, corner);
    const uv = pos / extent;
    const y = @min(1, @max(-1, uv[1]));
    const x = @min(1, @max(-1, uv[0]));
    const horizontal = x * (1 - sat(lamp.power) * (1 + 1.5 * lamp.axis[0]));
    const coat = lamp.diffuse(base, pale, relief * (0.42 - 0.28 * press), 0);

    const edge = sat(0.5 - outline);
    const coverage = sat(0.5 - d);
    if (!knob) {
        // The concave face catches more light on the near edge. No socket,
        // focus outline or surrounding plate is drawn around keyboard keys.
        const dish = detail[2];
        const bowl = 0.93 + 0.135 * y + 0.26 * y * y + 0.08 * x * x;
        const diffuse = 1 + (bowl - 1) * dish - 0.036 * horizontal - press * 0.16;
        const bevel = sat(1.38 + d / width);
        const from_top = sat(-y * 1.3 - 0.18 * horizontal);
        const from_side = sat(-horizontal * 0.95) * (1 - y * y);
        const specular = bevel * (0.009 + 0.057 * from_top + 0.023 * from_side) * (1 - press * 0.68);
        const gain: f32 = if (pale) 0.52 else 1;
        const top = coat * k(1 + gain * relief * (diffuse - 1 - 0.08 * bevel * sat(y))) + k(specular * relief);
        const side: f32 = if (pale) 0.67 - 0.05 * y else 0.47 * (0.8 + 0.2 * y);
        const well = base * k(1 - (1 - side) * relief);
        const rgb = @min(k(1), well + (top - well) * k(coverage));
        return .{ rgb[0], rgb[1], rgb[2], edge };
    }

    const heat = detail[2];
    const focus = detail[3];
    const light = pale and base[0] + base[1] + base[2] > 1.18;
    const lit = knobLight(coat, sat(0.5 + 0.5 * horizontal), 0.5 + 0.5 * y, @max(1, 2 * extent[1] / scale), d, width, light, heat, press);
    const top = base + (lit - base) * k(relief);
    const socket = if (light)
        V3{ 0.284, 0.302, 0.334 }
    else if (pale)
        base * k(0.3) + k(0.008)
    else
        V3{ 0.0022, 0.0025, 0.0031 };
    const trim = base + (socket - base) * k(relief);
    const focus_color: f32 = if (pale) 0.102 else 0.49;
    const ring = trim + (k(focus_color) - trim) * k(focus);
    const side: f32 = if (light) 0.64 + 0.01 * y else 0.31 + 0.08 * y;
    const wall = base * k(1 - (1 - side) * relief);
    const shell = ring + (wall - ring) * k(sat(0.5 - outline - rim));
    const rgb = @min(k(1), shell + (top - shell) * k(coverage));

    // One coverage calculation for both contact and cast shadows. A
    // depressed switch is nearly flush and casts very little shadow.
    const offset = 1.45 * scale * (1 - press);
    const drop = sdf.rounded(p - V2{ 0, offset }, half, radius) / scale;
    const dist = outline / scale;
    const strength: f32 = if (pale) 0.32 else 0.95;
    const shadow = (0.27 * @exp2(-@max(0, drop) * 1.18) + 0.41 * @exp2(-@max(0, dist) * 2.1)) *
        strength * sat((5 - dist) * 0.5) * (1 - press * 0.74) * relief;
    const alpha = edge + (1 - edge) * shadow;
    const color = rgb * k(edge / @max(0.00001, alpha));
    return .{ color[0], color[1], color[2], alpha };
}

test "key travel moves the light and exposes the upper seam within a fixed socket" {
    const std = @import("std");
    for ([_]f32{ 1, 1.25, 2 }) |scale| {
        for ([_]bool{ false, true }) |pale| {
            const rgb = k(if (pale) 0.79 else 0.07);
            const size = V2{ 20 * scale, 10 * scale };
            const back = V2{ 0, -size[1] + 1.5 };
            const front = V2{ 0, size[1] - 1.5 };
            const up = V4{ 2, 0, 1, 0 };
            const down = V4{ 2, 1, 1, 0 };
            const a = shade(rgb, back, size, 4 * scale, scale, pale, 1, up, false, .{});
            const b = shade(rgb, back, size, 4 * scale, scale, pale, 1, down, false, .{});
            const c = shade(rgb, front, size, 4 * scale, scale, pale, 1, up, false, .{});
            const e = shade(rgb, front, size, 4 * scale, scale, pale, 1, down, false, .{});
            try std.testing.expect(a[0] > b[0] and c[0] < e[0]);
            try std.testing.expect(a[3] == 1 and b[3] == 1);
            try std.testing.expectEqual(@as(f32, 0), shade(rgb, size, size, 4 * scale, scale, pale, 1, up, false, .{})[3]);
        }
    }
}

test "a clipped or tiny key is finite and flat relief preserves its colour" {
    const std = @import("std");
    const top = shade(.{ 0.25, 0.45, 0.75 }, .{ 0, 0 }, .{ 0.5, 0.5 }, 0.5, 2, true, 0, .{ 2, 0.5, 0, 0 }, false, .{});
    try std.testing.expectEqual(V4{ 0.25, 0.45, 0.75, 1 }, top);
}

test "the switch bevel flattens on press while buttons and keycaps stay borderless" {
    const std = @import("std");
    for ([_]bool{ false, true }) |pale| {
        const base = k(if (pale) 0.77 else 0.064);
        for ([_]f32{ 1, 1.25, 2 }) |scale| {
            const half = V2{ 50 * scale, 16 * scale };
            const back = V2{ 0, -half[1] + 1.65 * scale };
            const below = V2{ 0, half[1] + scale };
            const side = V2{ half[0] - 0.5, 0 };
            const up = V4{ 2, 0, 0, 0 };
            const down = V4{ 2, 1, 0, 0 };
            const ridge = shade(base, back, half, 5 * scale, scale, pale, 1, up, true, .{});
            const centre = shade(base, .{ 0, 0 }, half, 5 * scale, scale, pale, 1, up, true, .{});
            const shadow = shade(base, below, half, 5 * scale, scale, pale, 1, up, true, .{});
            const flush = shade(base, below, half, 5 * scale, scale, pale, 1, down, true, .{});
            const key = shade(base, side, half, 5 * scale, scale, pale, 1, .{ 2, 0, 1, 0 }, false, .{});
            const focused = shade(base, side, half, 5 * scale, scale, pale, 1, .{ 2, 0, 1, 1 }, false, .{});
            try std.testing.expect(ridge[0] > centre[0]);
            try std.testing.expect(ridge[0] > shade(base, back, half, 5 * scale, scale, pale, 1, down, true, .{})[0]);
            try std.testing.expect(shadow[3] > flush[3] and shadow[3] < 1);
            try std.testing.expect(key[0] > 0.8 * base[0]);
            try std.testing.expectEqual(key, focused);
            try std.testing.expectEqual(@as(f32, 0), shade(base, below, half, 5 * scale, scale, pale, 1, up, false, .{})[3]);
        }
    }
}
