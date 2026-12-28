//! Procedural hardware in linear light. The seat stays still while the
//! thumb and dial depress. No image, time input or screen-sized effect.
const matte = @import("matte.zig");
const Sample = @import("lighting.zig").Sample;
const sdf = @import("sdf.zig");
const Material = @import("material.zig").Material;
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);
const V4 = @Vector(4, f32);

fn k(x: f32) V3 {
    return @splat(x);
}
fn sat(x: f32) f32 {
    return @min(1, @max(0, x));
}
fn sq(x: f32) f32 {
    return x * x;
}
fn band(x: f32, center: f32, sharpness: f32) f32 {
    return @exp2(-sq((x - center) * sharpness));
}

fn facing(p: V2, half: V2, r: f32, lamp: Sample) f32 {
    const x = (p[0] - @min(@max(p[0], r - half[0]), half[0] - r)) / @max(1, r);
    const y = p[1] / @max(1, half[1]);
    return y - (y + lamp.dot(x, y)) * sat(lamp.power);
}

fn slot(base: V3, p: V2, half: V2, r: f32, scale: f32, light: bool, lamp: Sample) V3 {
    const d = -sdf.rounded(p, half, r) / scale;
    const y = facing(p, half, r, lamp);
    const inner = @exp2(-@max(d, 0) * 0.87);
    const occlusion = (if (light) @as(f32, 0.44) else 0.82) * (0.55 - 0.45 * y);
    const edge = band(d, 0.36, 1.66) * sat(y * 1.25) * @as(f32, if (light) 0.41 else 0.038);
    return base * k(1 - inner * occlusion) + k(edge);
}

fn grip(base: V3, p: V2, half: V2, r: f32, scale: f32, light: bool, press: f32, heat: f32, lamp: Sample) V3 {
    const d = -sdf.rounded(p, half, r) / scale;
    const y = facing(p, half, r, lamp);
    const slope = @as(f32, if (light) 0.095 else 0.29) * y;
    const rim = band(d, 0.57, 1.43);
    const lift = (1 - 0.52 * press) * @as(f32, if (light) 0.19 else 0.032);
    const top = lift * sat(-y) * rim;
    const fall = @as(f32, if (light) 0.28 else 0.64) * rim * sat(y);
    var color = base * k(1 - slope - fall - 0.14 * press + 0.14 * heat) + k(top);
    // The far wall of each flute catches light opposite the raised rim.
    const unit = @max(0.48, @min(scale, @min(half[1] / 5.1, half[0] / 9.75)));
    const x = p[0] / unit;
    const gap: f32 = 4;
    const local = x - gap * @min(1, @max(-1, @floor(x / gap + 0.5)));
    const cut = V2{ local * unit, p[1] + 0.06 * unit };
    const h = V2{ 0.82 * unit, 3.08 * unit };
    const groove = sat(0.50 - sdf.rounded(cut, h, h[0]));
    const shift = 0.62 - sat(lamp.power) * (0.62 + lamp.axis[0]);
    const lip = sat(0.5 - sdf.rounded(cut - V2{ shift * unit, 0.76 * unit }, h, h[0]));
    color += k(lip * @as(f32, if (light) 0.23 else 0.048));
    return color * k(1 - groove * @as(f32, if (light) 0.68 else 0.94));
}

fn dial(base: V3, p: V2, half: V2, scale: f32, light: bool, press: f32, heat: f32, lamp: Sample) V3 {
    const radius = @max(1, @min(half[0], half[1]));
    const unit = @max(0.64, @min(scale, radius / 18));
    const d = @sqrt(p[0] * p[0] + p[1] * p[1]);
    const depth = (radius - d) / unit;
    const axis = lamp.dot(p[0], p[1]) / @max(0.6, d);
    const key = sat(0.5 + 0.5 * axis);
    const edge = @as(f32, if (light) 0.35 else 0.062) * (1 - key) * band(depth, 0.38, 1.75);
    const seat = base * k(if (light) 0.41 else 0.08) + k(edge);
    const lift = 1 - 0.75 * press;
    const bevel = band(depth, 2.72, 0.93) * lift;
    const polish = band(depth, 4.15, 1.59);
    const slope = (1 - sat(depth * 0.22)) * (key - 0.62);
    // Highlight lobes along one axis of the circular brushing, with a
    // subtler pair on the opposing arc. Suppress the singularity at centre.
    const grain = sq(sq(axis)) * sat(d / radius * 1.75);
    const radial = d / unit;
    const turn = @abs(radial * 0.54 - @floor(radial * 0.54 + 0.5));
    const brush = (turn - 0.25) * sat(depth - 4.3);
    const face = (0.99 + 0.21 * axis * d / radius + 0.21 * grain + 0.115 * brush + 0.85 * slope) - 0.08 * press + 0.10 * heat;
    const dull = 1 - band(depth, 3.46, 1.39) * 0.39;
    const diffuse = 1 + (face * dull - 1) * @as(f32, if (light) 0.45 else 1);
    const glint = bevel * (0.12 + 0.88 * sq(key)) + polish * key * 0.21;
    const metal = base * k(diffuse) + k(glint * @as(f32, if (light) 0.33 else 0.119) * (1 + 0.48 * lamp.power * lamp.key));
    return seat + (metal - seat) * k(sat((depth - 1.73 - 0.44 * press) * 1.75));
}

pub fn shade(material: u32, base: V3, pixel: V2, p: V2, half: V2, radius: f32, scale: f32, pale: bool, intensity: f32, detail: V4, lamp: Sample) V3 {
    const gain = sat(intensity);
    const light = pale and base[0] + base[1] + base[2] > 0.48;
    const coat = matte.coating(base, pixel, gain * 0.43, lamp, pale, 0.7);
    const unit = @max(0.65, scale);
    const shaded = if (material == @backingInt(Material.fader_track))
        slot(base, p, half, radius, unit, light, lamp)
    else if (material == @backingInt(Material.fader_grip))
        grip(coat, p, half, radius, unit, light, sat(detail[1]), sat(detail[2]), lamp)
    else
        dial(coat, p, half, unit, light, sat(detail[1]), sat(detail[2]), lamp);
    return @min(k(1), @max(k(0), base + (shaded - base) * k(gain)));
}

test "thumb has three grooves, slot catches lower light and dial materials stay finite" {
    const t = @import("std").testing;
    for ([_]f32{ 0.75, 1, 1.5, 2 }) |scale| {
        const half = V2{ 10.5 * scale, 5.5 * scale };
        const plain = k(0.043);
        for ([_]f32{ -4, 0, 4 }) |x| {
            const cut = grip(plain, .{ x * scale, 0 }, half, 5 * scale, scale, false, 0, 0, .{});
            const ridge = grip(plain, .{ (x + 2) * scale, 0 }, half, 5 * scale, scale, false, 0, 0, .{});
            try t.expect(cut[0] < ridge[0] * 0.55);
        }
        try t.expect(slot(plain, .{ 0, 5 * scale }, half, 5 * scale, scale, false, .{})[0] > slot(plain, .{ 0, -5 * scale }, half, 5 * scale, scale, false, .{})[0]);
        for (0..51) |i| {
            const x = (@as(f32, @floatFromInt(i)) - 25) * scale;
            const v = shade(@backingInt(Material.dial), plain, .{ x, 0 }, .{ x, 0 }, .{ 25 * scale, 25 * scale }, 25 * scale, scale, false, 1, .{ 0, 0, 0, 0 }, .{});
            try t.expect(v[0] >= 0 and v[0] <= 1);
        }
    }
}

test "a moving source shifts the dial highlight and reverses the lip of a recessed fader" {
    const t = @import("std").testing;
    const left = Sample{ .power = 1, .axis = .{ -0.6, -0.8 }, .key = 0.7 };
    const right = Sample{ .power = 1, .axis = .{ 0.6, -0.8 }, .key = 0.7 };
    const p = V2{ -13, -13 };
    const half = V2{ 21, 21 };
    const cap = k(0.07);
    try t.expect(dial(cap, p, half, 1, false, 0, 0, left)[0] > dial(cap, p, half, 1, false, 0, 0, right)[0]);
    const side = V2{ -20.5, 0 };
    try t.expect(slot(cap, side, half, 6, 1, false, left)[0] < slot(cap, side, half, 6, 1, false, right)[0]);
}
