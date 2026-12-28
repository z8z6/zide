//! Powder-coated panels and dished push buttons. All colours here are linear.
//! The grain is anchored to physical pixels. Only the incident light moves.
const sdf = @import("sdf.zig");
const Sample = @import("lighting.zig").Sample;
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);
const V4 = @Vector(4, f32);

fn k(v: f32) V3 {
    return @splat(v);
}
fn sat(v: f32) f32 {
    return @min(1, @max(0, v));
}
fn sq(x: f32) f32 {
    return x * x;
}
fn fract(x: f32) f32 {
    return x - @floor(x);
}

fn noise(p: V2) f32 {
    const a = fract(p[0] * 0.1031);
    const b = fract(p[1] * 0.11369);
    const t = (a + 17.3) * (b + 31.7);
    return fract((a + t) * (b + t * 0.37)) - 0.5;
}

/// Height and both partial derivatives of the same bilinear grain cell.
/// Reusing the four corners avoids sampling another layer for the normals.
fn clusters(p: V2) V3 {
    const cell = @floor(p);
    const f = p - cell;
    const a = noise(cell);
    const b = noise(cell + V2{ 1, 0 });
    const c = noise(cell + V2{ 0, 1 });
    const d = noise(cell + V2{ 1, 1 });
    const top = a + (b - a) * f[0];
    const bottom = c + (d - c) * f[0];
    return .{ top * (1 - f[1]) + bottom * f[1], (b - a) * (1 - f[1]) + (d - c) * f[1], bottom - top };
}

pub fn panel(base: V3, pixel: V2, intensity: f32) V3 {
    return coating(base, pixel, intensity, .{}, false, 0);
}

pub fn coating(base: V3, pixel: V2, intensity: f32, lamp: Sample, pale: bool, response: f32) V3 {
    const fine = noise(@floor(pixel));
    const coarse = clusters(pixel * V2{ 0.37, 0.37 } + V2{ 41, 93 });
    const amount = (fine * 0.74 + coarse[0] * 1.17) * sat(intensity);
    const amplitude = 0.002 + 0.027 * @sqrt(@max(0, (base[0] + base[1] + base[2]) / 3));
    const slope = -lamp.dot(coarse[1], coarse[2]);
    const lit = lamp.diffuse(base, pale, response * sat(intensity * 1.7), slope);
    return @min(k(1), @max(k(0), lit + k(amount * amplitude)));
}

/// A narrow bevel catches the key on exposed edges of the window furniture.
/// Use the unclipped bounds so scissoring a tab strip cannot add a seam.
pub fn edgeLight(base: V3, lamp: Sample, p: V2, half: V2, radius: f32, scale: f32, pale: bool) V3 {
    if (lamp.power <= 0.45) return base;
    const gap = half - @abs(p);
    const width = @max(1.1, 1.35 * scale);
    if (@min(gap[0], gap[1]) >= radius + width) return base;
    const d = -sdf.rounded(p, half, radius);
    const edge = sq(sat(1 - (d - 0.45) / width));
    const x = (if (p[0] < 0) -lamp.axis[0] else lamp.axis[0]);
    const y = (if (p[1] < 0) -lamp.axis[1] else lamp.axis[1]);
    const nx = sat(0.5 + 0.5 * (gap[1] - gap[0]) / @max(1, radius));
    const incidence = x * nx + y * (1 - nx);
    const shine: f32 = if (pale) 0.093 else 0.021;
    const shade: f32 = if (pale) 0.055 else 0.25;
    const falloff = edge * lamp.power;
    const glint = falloff * sat(incidence) * (0.21 + 0.79 * lamp.key) * shine;
    return @min(k(1), base * k(1 - falloff * sat(-incidence) * shade) + k(glint));
}

/// Use the popup's rounded distance for both the powder coat and the narrow
/// rolled edge. The gentle crown is local to the menu, but the grain is
/// sampled in window pixels so it stays still as the selection moves.
pub fn menu(base: V3, pixel: V2, p: V2, half: V2, distance: f32, scale: f32, pale: bool, intensity: f32, response: f32, lamp: Sample) V3 {
    const gain = sat(intensity);
    const grain = coating(base, pixel, gain, lamp, pale, response);
    const uv = p / @max(half, V2{ 1, 1 });
    const blend = sat(lamp.power * response);
    const light = -0.28 * uv[0] - 0.72 * uv[1];
    const turn = light + blend * (lamp.dot(uv[0], uv[1]) - light);
    const depth = @max(0, -distance / @max(0.75, scale));
    const roll = @exp2(-depth * 0.87);
    const highlight = sat(0.48 + 0.5 * turn);
    const crest = sat(1 - sq(uv[0]) * 0.7 - sq(uv[1]) * 0.28);
    const shade = if (pale)
        0.038 - 0.018 * crest + 0.084 * roll * (1 - highlight)
    else
        0.13 - 0.18 * crest + 0.52 * roll * (1 - highlight);
    const glint = if (pale) 0.028 * highlight else 0.005 * highlight;
    const face = grain * k(1 - shade * gain) + k(glint * (1 + roll) * gain);
    // One physical pixel of trim at every scale, stronger on the lit side.
    const rim = if (pale) -0.25 + 0.20 * highlight else 0.024 + 0.053 * highlight;
    return @min(k(1), @max(k(0), face + k(rim * sat(distance + 1.5) * gain)));
}

/// A shallow shared track and the low key that rides in it. Negative
/// relief shades the inside of the track. Positive values turn the rim
/// towards the light. The grain stays anchored as a menu highlight moves.
pub fn control(base: V3, pixel: V2, p: V2, half: V2, radius: f32, scale: f32, pale: bool, intensity: f32, detail: V4, lamp: Sample) V3 {
    const height = @max(0.5, half[1]);
    const unit = @max(0.7, @min(scale, height / 8));
    const depth = @max(0, -sdf.rounded(p, half, radius) / unit);
    const y = @min(1, @max(-1, p[1] / height));
    const left = sat((@abs(p[0]) - half[0] + radius) / @max(1, radius));
    const side = if (p[0] < 0) -left else left;
    const tilt = sat(lamp.power) * (lamp.dot(side, y) + y);
    const top = sat((-y + tilt) * 1.32 + 0.14 - left * 0.44);
    const bottom = sat((y - tilt) * 1.35 + 0.12 - left * 0.24);
    const rim = @exp2(-sq((depth - 0.48) * 1.48));
    const slope = @exp2(-depth * 0.81);
    const gain = sat(intensity);
    const press = sat(detail[1]);
    const response: f32 = if (detail[0] < 0) 0.12 else 0.58 - 0.35 * press;
    const grain = coating(base, pixel, gain * 0.75, lamp, pale, response);
    var surface = grain;
    if (detail[0] < 0) {
        const cavity = sat(0.6 * rim + slope * (0.18 + 0.68 * top));
        const shade: f32 = if (pale) 0.29 else 0.82;
        const catch_light: f32 = if (pale) 0.32 else 0.036;
        surface = grain * k(1 - shade * cavity) + k(bottom * rim * catch_light);
    } else {
        const lift = sat(detail[0]) * (1 - press * 0.9);
        const shade: f32 = if (pale) 0.23 else 0.51;
        const glint: f32 = if (pale) 0.23 else 0.074;
        const sheen = lamp.satin(p[0] / @max(1, half[0]), y);
        const bevel = rim * top * (1 + 0.14 * detail[2] + 0.78 * sheen);
        const falloff = lift * (0.13 * (y - tilt) + 0.84 * bottom * rim + 0.16 * slope);
        const push = press * (0.32 + top * slope * 0.94);
        surface = grain * k(1 - shade * (falloff + push)) + k(glint * (bevel + 0.18 * sheen) * lift);
        const focus: f32 = if (pale) 0.10 else 0.57;
        surface += (k(focus) - surface) * k(sat(detail[3]) * rim);
    }
    return @min(k(1), @max(k(0), base + (surface - base) * k(gain)));
}

/// The seat stays fixed. The face, the crescent on its bevel and the legend
/// move down together, revealing a little more of the upper wall.
pub fn button(base: V3, p: V2, half: V2, radius: f32, scale: f32, pale: bool, relief: f32, detail: V4, lamp: Sample) V4 {
    const depth = detail[0] * scale;
    const press = detail[1];
    const heat = detail[2];
    const focus = detail[3];
    const light = pale and base[0] + base[1] + base[2] > 1.1;
    const unit = @max(0.7, @min(scale, @min(half[0], half[1]) / 19));
    const seam = @max(0.9, unit);
    const outline = sdf.rounded(p, half, radius);
    const edge = sat(0.5 - outline);
    const q = p - V2{ 0, press * depth * 0.75 };
    // The near edge disappears under the seat as the cap travels. Keep
    // the original seam visible even at the bottom of a full stroke.
    const inset = -@max(outline, sdf.rounded(q, half, radius));
    const face = sat(inset - seam + 0.5);
    const d = @max(0, inset / unit);

    // A capsule has a straight centre and two semicircular ends. Evaluate
    // the bevel normal at the displaced face, keeping the seat stationary.
    const x = (q[0] - @min(@max(q[0], radius - half[0]), half[0] - radius)) / @max(1, radius);
    const y = @min(1, @max(-1, q[1] / @max(1, half[1])));
    const mix = sat(lamp.power);
    const nx = -0.68 * (1 - mix) + mix * lamp.axis[0];
    const ny = -0.91 * (1 - mix) + mix * lamp.axis[1];
    const facing = nx * x + ny * y;
    const key = sat(facing);
    const turn = sat(0.54 + (1 - mix) * (0.52 * y + 0.38 * x) - mix * 0.57 * facing);
    // The shallow bowl catches a broad return opposite the sharp rim.
    const bowl = -0.087 + 0.51 * sq(@max(0, 0.27 + (1 - mix) * (y + 0.60 * x) - mix * facing)) + 0.08 * x * x;
    const roll = sat((6.4 - d) * 0.245);
    const shade = (bowl + 0.12 + 0.29 * turn) * roll * roll * (3 - 2 * roll);
    const arc = @exp2(-sq((d - 3.85) * 1.08)) * key * (0.007 + 0.032 * sq(key + (mix * 1.46 * nx - (1 - mix)) * x));
    const lip = @exp2(-sq((d - 1.65) * 1.15)) * key * 0.009;
    const sheen = lamp.satin(q[0] / @max(1, half[0]), y);
    const gleam = ((arc + lip) * (1 + heat * 0.35 + 0.85 * sheen) + 0.012 * sheen) * (1 - 0.82 * press);
    const gain: f32 = if (light) 0.23 else 1;
    const diffuse = 1 + gain * (bowl - shade - press * (0.21 + key * roll * 0.4));
    const top = base * k(@max(0.12, diffuse)) + k(gleam * @as(f32, if (light) 1.85 else 1));
    const gap: f32 = if (light) 0.30 else 0.004;
    const focus_color: f32 = if (pale) 0.042 else 0.49;
    const rim = k(gap + (focus_color - gap) * focus);
    const cap = rim + (top - rim) * k(face);
    const rgb = @min(k(1), base + (cap - base) * k(relief));

    // Contact shadow is part of this draw. Its offset collapses on press.
    const fall = @max(0, outline / unit);
    const shadow = @as(f32, if (pale) 0.18 else 0.43) * (0.36 + 0.64 * turn) *
        @exp2(-fall * 1.36) * sat(3 - fall) * (1 - 0.82 * press) * relief;
    const alpha = edge + (1 - edge) * shadow;
    const color = rgb * k(edge / @max(0.00001, alpha));
    return .{ color[0], color[1], color[2], alpha };
}

test "menu powder is stable and the rolled highlight follows the lamp" {
    const t = @import("std").testing;
    const left = Sample{ .power = 1, .axis = .{ -0.9, -0.4 }, .key = 0.42 };
    const right = Sample{ .power = 1, .axis = .{ 0.9, -0.4 }, .key = 0.42 };
    const pixel = V2{ 180.5, 60.5 };
    for ([_]bool{ false, true }) |pale| {
        const base = k(if (pale) 0.98 else 0.011);
        for ([_]f32{ 1.0, 1.25, 1.5, 2.0 }) |scale| {
            const half = V2{ 110 * scale, 70 * scale };
            const p = V2{ -half[0] + 0.5, 0 };
            const bright = menu(base, pixel, p, half, -0.5, scale, pale, 0.94, 0.33, left);
            const dim = menu(base, pixel, p, half, -0.5, scale, pale, 0.94, 0.33, right);
            try t.expect(bright[0] > dim[0]);
            try t.expectEqual(bright, menu(base, pixel, p, half, -0.5, scale, pale, 0.94, 0.33, left));
            try t.expectEqual(base, menu(base, pixel, p, half, -0.5, scale, pale, 0, 0.33, left));
            const face = menu(base, pixel, .{ 0, 0 }, half, -half[1], scale, pale, 0.94, 0.33, left);
            try t.expect(@abs(face[0] - base[0]) < (if (pale) @as(f32, 0.08) else 0.018));
        }
    }
}

test "stationary neutral powder stays close to the surface colour in both themes" {
    const std = @import("std");
    for ([_]f32{ 0.021, 0.78 }) |tone| {
        const base = k(tone);
        var sum: f32 = 0;
        var energy: f32 = 0;
        for (0..64) |y| for (0..64) |x| {
            const pixel = V2{ @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5 };
            const rgb = panel(base, pixel, 1);
            try std.testing.expectEqual(rgb, panel(base, pixel, 1));
            try std.testing.expectEqual(base, panel(base, pixel, 0));
            try std.testing.expect(rgb[0] == rgb[1] and rgb[1] == rgb[2]);
            const delta = rgb[0] - tone;
            sum += delta;
            energy += delta * delta;
        };
        const deviation = @sqrt(energy / 4096);
        try std.testing.expect(deviation > 0.001 and deviation < 0.01);
        try std.testing.expect(@abs(sum / 4096) < deviation / 8);
    }
}

test "push buttons keep their seat and lose their shadow as the cap moves" {
    const expect = @import("std").testing.expect;
    const up = V4{ 1.6, 0, 0, 0 };
    const down = V4{ 1.6, 1, 0, 0 };
    for ([_]bool{ false, true }) |light| {
        const base = k(if (light) 0.86 else 0.033);
        for ([_]f32{ 1, 1.25, 1.5, 2 }) |scale| {
            for ([_]f32{ 20, 46 }) |w| {
                const r = 20 * scale;
                const half = V2{ w * scale, r };
                const edge = V2{ 0, r - 0.5 };
                const below = V2{ 0, r + 0.5 };
                const back = V2{ 0, 3.85 * scale - r };
                const centre = button(base, .{ 0, 0 }, half, r, scale, light, 1, up, .{});
                const rim = button(base, edge, half, r, scale, light, 1, up, .{});
                const pressed = button(base, edge, half, r, scale, light, 1, down, .{});
                try expect(rim[0] < centre[0] and pressed[0] < centre[0]);
                try expect(centre[0] > button(base, .{ 0, 0 }, half, r, scale, light, 1, down, .{})[0]);
                try expect(button(base, back, half, r, scale, light, 1, up, .{})[0] > button(base, back, half, r, scale, light, 1, down, .{})[0]);
                try expect(button(base, below, half, r, scale, light, 1, up, .{})[3] > button(base, below, half, r, scale, light, 1, down, .{})[3]);
                try expect(button(base, half, half, r, scale, light, 1, up, .{})[3] == 0);
            }
        }
    }
}

test "matte group has a lower lip and its key loses lift on press in both palettes" {
    const t = @import("std").testing;
    const extent = V2{ 43, 13 };
    for ([_]bool{ false, true }) |pale| {
        const base = k(if (pale) 0.78 else 0.044);
        const probe = V2{ 18, 28 };
        const up = V2{ 0, -12.5 };
        const down = V2{ 0, 12.5 };
        const well = V4{ -1, 0, 0, 0 };
        const key = V4{ 1, 0, 0, 0 };
        const press = V4{ 1, 1, 0, 0 };
        const lip = control(base, probe, down, extent, 4, 1, pale, 1, well, .{});
        const seam = control(base, probe, up, extent, 4, 1, pale, 1, well, .{});
        const rim = control(base, probe, up, extent, 4, 1, pale, 1, key, .{});
        const pushed = control(base, probe, up, extent, 4, 1, pale, 1, press, .{});
        try t.expect(lip[0] > seam[0]);
        try t.expect(rim[0] > pushed[0]);
        try t.expectEqual(base, control(base, probe, up, extent, 4, 1, pale, 0, press, .{}));
        try t.expectEqual(rim, control(base, probe, up, extent, 4, 1, pale, 1, key, .{}));
    }
}

test "light changes bevel direction and shadow without shifting the cap" {
    const t = @import("std").testing;
    const left = Sample{ .power = 1, .axis = .{ -0.6, -0.8 }, .key = 0.82 };
    const right = Sample{ .power = 1, .axis = .{ 0.6, -0.8 }, .key = 0.82 };
    const half = V2{ 18, 18 };
    const up = V4{ 1.6, 0, 0, 0 };
    for ([_]bool{ false, true }) |pale| {
        const base = k(if (pale) 0.67 else 0.043);
        const a = button(base, .{ -10, -10 }, half, 18, 1, pale, 1, up, left);
        const b = button(base, .{ -10, -10 }, half, 18, 1, pale, 1, up, right);
        const mirror = button(base, .{ 10, -10 }, half, 18, 1, pale, 1, up, right);
        try t.expect(a[0] > b[0] and a[3] == b[3]);
        try t.expectEqual(a, mirror);
        const edge = V2{ 18.75, 0 };
        try t.expect(button(base, edge, half, 18, 1, pale, 1, up, left)[3] > button(base, edge, half, 18, 1, pale, 1, up, right)[3]);
        const side = V2{ -17.5, 0 };
        try t.expect(edgeLight(base, left, side, half, 4, 1, pale)[0] > edgeLight(base, right, side, half, 4, 1, pale)[0]);
        try t.expectEqual(base, edgeLight(base, left, .{ 0, 0 }, half, 4, 1, pale));
    }
}

test "stationary grain can retain all of its texture with zero light response" {
    const t = @import("std").testing;
    const lamp = Sample{ .power = 1, .axis = .{ 0.6, -0.8 }, .key = 0.91 };
    for ([_]bool{ false, true }) |pale| {
        const base = k(if (pale) 0.88 else 0.021);
        const pixel = V2{ 682.5, 214.5 };
        try t.expectEqual(panel(base, pixel, 0.7), coating(base, pixel, 0.7, lamp, pale, 0));
        try t.expectEqual(base, coating(base, pixel, 0, lamp, pale, 1));
        try t.expect(lamp.satin(0.55, -0.6) > lamp.satin(-0.55, -0.6));
    }
}
