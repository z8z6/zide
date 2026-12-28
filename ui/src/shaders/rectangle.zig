const spirv = @import("std").spirv;
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);
const cool = V3{ 0.26, 0.66, 1 };
const warm = V3{ 1, 0.56, 0.21 };

fn k(x: f32) V3 {
    return @splat(x);
}

fn sq(x: f32) f32 {
    return x * x;
}

const quad = @import("quad.zig");
const sdf = @import("sdf.zig");
const lighting = @import("lighting.zig");
const Material = @import("material.zig").Material;
const paint = quad.paint;
const fragment_color = quad.color;

fn incident(pixel: V2) lighting.Sample {
    const frame = paint.inverse_size_light_position;
    const uv = V2{ pixel[0] * frame[0], pixel[1] * frame[1] };
    const source = V2{ frame[2], frame[3] };
    if (paint.focus_light > 0) return lighting.sampleFocus(uv, source, paint.light_strength);
    return lighting.sample(uv, source, paint.light_strength);
}

fn onControl() lighting.Sample {
    const geo = paint.center_half_size;
    const centre = V2{ geo[0], geo[1] };
    const pointer = V2{ paint.pointer[0], paint.pointer[1] };
    const delta = pointer - centre / @as(V2, @splat(paint.parameters[1]));
    return incident(centre).local(delta, paint.motion[1]);
}

export fn vertex() callconv(.spirv_vertex) void {
    quad.vertex();
}

export fn fragment() callconv(.{ .spirv_fragment = .{} }) void {
    const rgba = paint.rgba;
    var rgb: @Vector(3, f32) = .{ rgba[0], rgba[1], rgba[2] };
    if (paint.material == @backingInt(Material.soft_fill)) {
        const geo = paint.center_half_size;
        const pixel = V2{ spirv.frag_coord[0], spirv.frag_coord[1] };
        const falloff = V2{ paint.detail[0], paint.detail[1] } * @as(V2, @splat(paint.parameters[1]));
        const opacity = sdf.softCoverage(pixel - V2{ geo[0], geo[1] }, .{ geo[2], geo[3] }, falloff);
        if (paint.parameters[3] > 0) rgb = @import("matte.zig").panel(rgb, pixel, paint.parameters[3]);
        fragment_color.* = .{ rgb[0], rgb[1], rgb[2], rgba[3] * opacity };
        return;
    }
    if (paint.material >= @backingInt(Material.fader_track) and paint.material <= @backingInt(Material.dial)) {
        const geo = paint.center_half_size;
        const pixel = V2{ spirv.frag_coord[0], spirv.frag_coord[1] };
        const params = paint.parameters;
        const color = @import("hardware.zig").shade(paint.material, rgb, pixel, pixel - V2{ geo[0], geo[1] }, .{ geo[2], geo[3] }, paint.radius, params[1], params[2] > 0.5, params[3], paint.detail, onControl());
        fragment_color.* = .{ color[0], color[1], color[2], rgba[3] * cornerCoverage() };
        return;
    }
    if (paint.material == @backingInt(Material.matte_control)) {
        const geo = paint.center_half_size;
        const pixel = V2{ spirv.frag_coord[0], spirv.frag_coord[1] };
        const params = paint.parameters;
        const lamp = if (paint.detail[0] < 0) incident(pixel) else onControl();
        const color = @import("matte.zig").control(rgb, pixel, pixel - V2{ geo[0], geo[1] }, .{ geo[2], geo[3] }, paint.radius, params[1], params[2] > 0.5, params[3], paint.detail, lamp);
        fragment_color.* = .{ color[0], color[1], color[2], rgba[3] * cornerCoverage() };
        return;
    }
    if (paint.material == @backingInt(Material.corner_mask)) {
        fragment_color.* = .{ rgb[0], rgb[1], rgb[2], rgba[3] * (1 - cornerCoverage()) };
        return;
    }
    if (paint.material == @backingInt(Material.popup)) {
        popup(rgb, rgba[3]);
        return;
    }
    if (paint.material == 19) {
        @import("graph_node.zig").shell(rgb, rgba[3]);
        return;
    }
    if (paint.material == 20) {
        @import("graph_node.zig").pin(rgb, rgba[3]);
        return;
    }
    if (paint.material == 21 or paint.material == 22) {
        const geo = paint.center_half_size;
        const p = V2{ spirv.frag_coord[0] - geo[0], spirv.frag_coord[1] - geo[1] };
        const params = paint.parameters;
        const cap = @import("keycap.zig").shade(rgb, p, .{ geo[2], geo[3] }, paint.radius, params[1], params[2] > 0.5, params[3], paint.detail, paint.material == 22, onControl());
        fragment_color.* = .{ cap[0], cap[1], cap[2], cap[3] * rgba[3] };
        return;
    }
    if (paint.material == 23 or paint.material == 24) {
        const geo = paint.center_half_size;
        const x = saturate((spirv.frag_coord[0] - geo[0]) / @max(1, 2 * geo[2]) + 0.5);
        const y = saturate((spirv.frag_coord[1] - geo[1]) / @max(1, 2 * geo[3]) + 0.5);
        const ramp = paint.material == 24;
        const h = 6 * (if (ramp) x else paint.parameters[3]);
        const pure = V3{ saturate(@abs(h - 3) - 1), saturate(2 - @abs(h - 2)), saturate(2 - @abs(h - 4)) };
        const srgb = if (ramp) pure else (k(1 - x) + pure * k(x)) * k(1 - y);
        fragment_color.* = .{ linearChannel(srgb[0]), linearChannel(srgb[1]), linearChannel(srgb[2]), rgba[3] * cornerCoverage() };
        return;
    }
    if (paint.material == @backingInt(Material.matte)) {
        const pixel = V2{ spirv.frag_coord[0], spirv.frag_coord[1] };
        const matte = @import("matte.zig");
        const geo = paint.center_half_size;
        const pale = paint.parameters[2] > 0.5;
        const lamp = incident(pixel);
        const powder = matte.coating(rgb, pixel, paint.parameters[3], lamp, pale, 1);
        const color = matte.edgeLight(powder, lamp, pixel - V2{ geo[0], geo[1] }, .{ geo[2], geo[3] }, paint.radius, paint.parameters[1], pale);
        fragment_color.* = .{ color[0], color[1], color[2], rgba[3] * cornerCoverage() };
        return;
    }
    if (paint.material == @backingInt(Material.button_cap)) {
        const geo = paint.center_half_size;
        const p = V2{ spirv.frag_coord[0] - geo[0], spirv.frag_coord[1] - geo[1] };
        const params = paint.parameters;
        const lamp = onControl();
        const powder = @import("matte.zig").coating(rgb, .{ spirv.frag_coord[0], spirv.frag_coord[1] }, 0.49 * params[3], lamp, params[2] > 0.5, 0.77 - 0.46 * paint.detail[1]);
        const cap = @import("matte.zig").button(powder, p, .{ geo[2], geo[3] }, paint.radius, params[1], params[2] > 0.5, params[3], paint.detail, lamp);
        fragment_color.* = .{ cap[0], cap[1], cap[2], cap[3] * rgba[3] };
        return;
    }
    const vertical = paint.material == @backingInt(Material.vertical_cable);
    if (paint.material >= 16 and !vertical) {
        fragment_color.* = .{ rgba[0], rgba[1], rgba[2], rgba[3] * geometryCoverage() };
        return;
    }
    var coverage = cornerCoverage();
    if (paint.material >= 2) {
        const params = paint.parameters;
        const geometry = paint.center_half_size;
        const scale = params[1];
        const pixel = V2{ spirv.frag_coord[0], spirv.frag_coord[1] };
        const screen = pixel / @as(V2, @splat(scale));
        const local = (pixel - V2{ geometry[0] - geometry[2], geometry[1] - geometry[3] }) / @as(V2, @splat(scale));
        const size = V2{ geometry[2] * 2, geometry[3] * 2 } / @as(V2, @splat(scale));
        const time = params[0];
        const pale = params[2] > 0.5;
        const intensity = params[3];
        const motion = paint.motion;
        const pointer = paint.pointer;
        const look = V2{ motion[2], motion[3] };
        const d = screen - V2{ pointer[0], pointer[1] };
        const spot = @exp2(-(d[0] * d[0] + d[1] * d[1]) * 0.00016) * motion[1];
        const click = screen - V2{ pointer[2], pointer[3] };
        const age = motion[0];
        const wave = @sqrt(click[0] * click[0] + click[1] * click[1]) - age * 168;
        const ripple = @exp2(-wave * wave * 0.002) * saturate(1 - age * 1.8);
        const grain = hash(@floor(pixel[0]) * 17.134 + @floor(pixel[1]) * 0.371) - 0.5;
        if (paint.material == 12) {
            // Two adjacent brushed faces, shaded by their actual orientations.
            const turn = paint.detail;
            const seam = (turn[2] + 1) * geometry[3];
            const dy = pixel[1] - geometry[1] + geometry[3] - seam;
            const top_face = dy < 0;
            const normal = if (top_face) turn[1] else turn[0];
            const angle = if (top_face) -turn[0] else turn[1];
            const moving = 2 * turn[0] * turn[1];
            const u = local[0] / size[0];
            const v = local[1] / size[1];
            const glint = @exp2(-sq((u - 0.56 + 0.53 * angle) * 4.6));
            const brushed = hash(@floor(pixel[1]) * 0.413 + @floor(pixel[0] / 140) * 0.37) - 0.5;
            const bevel = @exp2(-@abs(dy - 0.35) * 1.32);
            const contact = @exp2(-@abs(dy) * 0.17);
            const depth = 0.36 + normal * normal * 0.64;
            const slope = 1.09 - 0.24 * v + 0.016 * brushed + 0.018 * grain;
            rgb *= k(slope * depth * (1 - 0.28 * moving * contact) + 0.03 * spot);
            rgb += V3{ 0.81, 0.87, 1 } * k(0.0027 * glint * normal + 0.009 * glint * moving * normal + moving * bevel * (0.029 + 0.022 * glint));
            if (local[1] * scale < 1) rgb += k(0.006);
            if ((size[1] - local[1]) * scale < 1) rgb = k(if (pale) 0.61 else 0.026);
        } else if (paint.material == 11) {
            const uv = local / size;
            const x = (uv[0] - 0.50) * size[0] / size[1];
            const y = uv[1] - 0.385;
            const glow = @exp2(-2.9 * x * x - 6 * y * y);
            const plane = @max(0.001, y);
            const gx = x * 5.2 / plane;
            const gy = 3.3 / plane;
            const grid_x = @abs(gx - @floor(gx + 0.5)) * plane;
            const grid_y = @abs(gy - @floor(gy + 0.5)) * plane * plane;
            const grid = saturate(1 - @min(grid_x * 230, grid_y * 330)) * saturate((plane - 0.12) * 3.9);
            const falloff = saturate((1 - uv[1]) * 6);
            const accent = rgb;
            const ground = @exp2(-3.5 * x * x - 70 * sq(uv[1] - 0.76));
            const oblique = saturate(intensity * 1.38);
            const backdrop = @exp2(-4.0 * sq(x + 0.08) - 10 * sq(y + 0.01));
            const pin = 0.0007 * grain;
            if (pale) {
                rgb = V3{ 0.77, 0.81, 0.87 } + k(0.098 * glow + pin * 10 + 0.02 * spot);
                rgb += (accent - k(0.5)) * k(0.145 * backdrop + oblique * 0.18 * ground);
                rgb -= k(0.095 * grid * falloff * oblique);
            } else {
                rgb = V3{ 0.0032, 0.0035, 0.0043 } + k(0.0039 * glow + pin + 0.0013 * spot);
                rgb += accent * k(0.015 * backdrop + oblique * (0.012 * ground + 0.008 * grid * falloff));
                rgb += k(0.003 * grid * falloff * oblique);
            }
        } else if (paint.material == 7) {
            const grid = paint.detail;
            const step = @max(6, grid[2]);
            const n = (local - V2{ grid[0], grid[1] }) / @as(V2, @splat(step));
            const dist = (n - @floor(n + @as(V2, @splat(0.5)))) * @as(V2, @splat(step));
            if (grid[3] > 0) {
                // One-pixel grid lines with a stronger subdivision every
                // fourth cell. Keep the contrast quiet under node labels.
                const major = n * @as(V2, @splat(0.25));
                const coarse = (major - @floor(major + @as(V2, @splat(0.5)))) * @as(V2, @splat(4 * step));
                const fine = saturate(1 - @min(@abs(dist[0]), @abs(dist[1])) * scale);
                const heavy = saturate(1.23 - @min(@abs(coarse[0]), @abs(coarse[1])) * scale);
                coverage *= (0.39 * fine + 0.55 * heavy) * grid[3];
            } else {
                const pin = saturate((0.76 - @sqrt(sq(dist[0]) + sq(dist[1]))) * scale + 0.48);
                coverage *= pin * (0.59 + 0.4 * spot);
            }
        } else if (paint.material == @backingInt(Material.cable) or vertical) {
            const path = paint.detail;
            const point: V2 = if (vertical) .{ local[1], local[0] } else local;
            const start: V2 = if (vertical) .{ path[1], path[0] } else .{ path[0], path[1] };
            const end: V2 = if (vertical) .{ path[3], path[2] } else .{ path[2], path[3] };
            const stroke = @import("cable.zig").sample(point, start, end, time, scale, saturate(intensity));
            coverage *= stroke[0];
            // Keep the coloured edges in the light theme so a bright moving
            // centre stays legible against the pale grid.
            const highlight = stroke[1] * (if (pale) 0.89 * stroke[2] else @as(f32, 0.76));
            rgb += (k(1) - rgb) * k(highlight);
        } else if (paint.material == @backingInt(Material.folder)) {
            // Keep the folder relief and preview shading fixed. The browser
            // supplies its own hover/selection state for the targeted entry.
            const uv = local / size;
            const light = @exp2(-sq(uv[0] - 0.28) * 1.5 - sq(uv[1]) * 1.7);
            const rim = saturate(1.5 - local[1] * scale);
            const base = saturate(1.8 - (size[1] - local[1]) * scale);
            rgb *= k(0.68 + 0.45 * light + 0.18 * rim - 0.38 * base + 0.015 * grain);
        } else if (paint.material == @backingInt(Material.tile)) {
            const uv = local / size;
            const top = @exp2(-sq((uv[0] - 0.51) * 1.7) - sq((uv[1] - 0.28) * 1.55));
            const gleam = @exp2(-sq((uv[0] + uv[1] * 0.37 - 0.44) * 3.8));
            if (pale) {
                rgb *= k(0.94 + top * 0.055 + 0.035 * gleam);
            } else rgb *= k(0.53 + top * 0.63 + 0.13 * gleam);
            rgb += k(0.0018 * grain + 0.006 * intensity * gleam);
        } else if (paint.material == 4) {
            const edge = saturate((size[0] - local[0]) / 68);
            coverage *= edge * edge * (3 - 2 * edge);
        } else {
            const uv = local / size;
            const frame = paint.inverse_size_light_position;
            const xy = pixel * V2{ frame[0], frame[1] };
            // Long reflections run across panel boundaries in screen space.
            const incidence = xy[0] + xy[1] * 0.26 + look[0] * 0.048 - look[1] * 0.018;
            const light = 0.5 + 0.5 * @cos(incidence * 11.5 + 0.67 * @sin(time * 0.25));
            const sheen = @exp2(-local[1] * 0.1);
            const edge = saturate(1.3 - local[1] * scale);
            const under = saturate(1.3 - (size[1] - local[1]) * scale);
            const stripe = @exp2(-@abs(d[0] + d[1] * 0.4) * 0.026) * spot;
            if (paint.material == 2) {
                const shift = 0.034 * @sin(time * 0.31);
                const cold = @exp2(-sq((incidence - 0.78 - shift) * 6.4));
                const gold = @exp2(-sq((incidence - 0.18 + shift) * 12.2));
                const bevel = @exp2(-@min(local[0], size[0] - local[0]) * 0.30);
                const grain_y = hash(@floor(pixel[1]) * 0.413 + @floor(screen[0] * 0.014) * 0.892) - 0.5;
                rgb *= k(0.77 + 0.23 * light + 0.27 * (1 - uv[1]) + sheen * 0.15 - under * 0.25 - bevel * 0.14);
                rgb += cool * k(0.0018 * grain + 0.00075 * grain_y + edge * (0.009 + cold * 0.029));
                rgb += warm * k(gold * (0.0028 + edge * 0.017));
                rgb += cool * k(cold * (0.0057 + sheen * 0.004) + intensity * (spot * 0.015 + ripple * 0.030 + stripe * edge * 0.21));
            } else if (paint.material == 3) {
                // Brushed champagne metal, with a broad perceptual highlight and a fine polished rim.
                const brush = hash(@floor(pixel[1]) * 0.417 + @floor(pixel[0] / 51) * 0.131) - 0.5;
                const reflection = @exp2(-sq((uv[0] - 0.32 + uv[1] * 0.19 - 0.21 * look[0]) * 5));
                rgb *= k(0.71 + 0.09 * light + 0.34 * (1 - uv[1]) + 0.033 * brush + 0.022 * grain - 0.21 * under + 0.11 * spot);
                rgb += V3{ 1, 0.89, 0.68 } * k(intensity * (0.24 * edge + 0.062 * reflection + 0.096 * stripe + 0.17 * ripple + 0.035 * sheen));
            } else if (paint.material == 5) {
                // Enamel inset. A warm core at the leading edge lights the recessed part.
                const radius = paint.radius / scale;
                const corner = @abs(local - size * @as(V2, @splat(0.5))) - size * @as(V2, @splat(0.5)) + @as(V2, @splat(radius));
                const gap = radius - @sqrt(sq(@max(0, corner[0])) + sq(@max(0, corner[1]))) - @min(@max(corner[0], corner[1]), 0);
                const rim = @exp2(-@abs(gap - 0.48) * scale * 1.6);
                const front = @exp2(-uv[0] * 3.1 - sq((uv[1] - 0.5) * 1.7));
                const airy = @exp2(-sq((uv[0] + uv[1] * 0.23 - 0.89 + 0.07 * look[0]) * 3.2));
                rgb *= k(0.78 + 0.29 * (1 - uv[1]) + 0.12 * light);
                rgb += warm * k((0.05 * front + rim * (0.016 + front * 0.133)) * intensity + 0.02 * ripple);
                rgb += cool * k(airy * 0.008 + 0.0018 * grain + 0.011 * spot + rim * 0.023 * (1 - uv[1]));
            } else {
                // The moving cap on a selected tab and the indeterminate build indicator.
                const progress = intensity > 1;
                const at = if (progress) fract(time * 0.62) * 1.55 - 0.25 else 0.48 + 0.35 * @sin(time * 0.78 + look[0] * 1.8);
                const gleam = @exp2(-sq((uv[0] - at) * 7.2));
                const core = saturate((1.25 - local[1]) * scale + 0.5);
                const blur = @exp2(-local[1] * 0.44);
                const blend = if (progress) gleam else 0.65 + 0.35 * gleam;
                rgb += V3{ 0.04, 0.24, 0.42 } * k(gleam);
                coverage *= blend * (core + (1 - core) * blur * (0.083 + gleam * 0.075));
            }
        }
    } else if (paint.material != 0) {
        const frame = paint.inverse_size_light_position;
        const inverse_size: @Vector(2, f32) = .{ frame[0], frame[1] };
        const uv = @as(@Vector(2, f32), .{ spirv.frag_coord[0], spirv.frag_coord[1] }) * inverse_size;
        const delta = uv - @as(@Vector(2, f32), .{ frame[2], frame[3] });
        const falloff = 1 / (1 + 9 * (delta[0] * delta[0] + delta[1] * delta[1]));
        rgb *= @as(@Vector(3, f32), @splat(1 + paint.light_strength * (falloff - 0.34)));
    }
    fragment_color.* = .{ rgb[0], rgb[1], rgb[2], rgba[3] * coverage };
}

fn cross(a: V2, b: V2) f32 {
    return a[0] * b[1] - a[1] * b[0];
}

fn length2(v: V2) f32 {
    return sq(v[0]) + sq(v[1]);
}

/// Analytic coverage in framebuffer pixels. The CPU supplies unit boundary
/// vectors for arcs so the fragment shader never needs to unwrap angles.
fn geometryCoverage() f32 {
    const geo = paint.center_half_size;
    const origin = V2{ geo[0], geo[1] };
    const scale = paint.parameters[1];
    const pixel = V2{ spirv.frag_coord[0], spirv.frag_coord[1] };
    const p = pixel - origin;
    const t = paint.detail;
    const a = V2{ t[0], t[1] };
    const b = V2{ t[2], t[3] };
    const mode = paint.parameters[3];
    if (paint.material == 16) {
        const radial = @sqrt(length2(p));
        var inside = @min(geo[2], geo[3]) - scale - radial;
        if (paint.radius > 0) inside = @min(inside, radial - paint.radius);
        if (mode != 0) {
            const left = cross(a, p);
            const right = cross(p, b);
            inside = @min(inside, if (mode > 0) @min(left, right) else @max(left, right));
        }
        return saturate(inside + 0.5);
    }
    const u = a * @as(V2, @splat(scale)) - origin;
    const v = b * @as(V2, @splat(scale)) - origin;
    const edge = v - u;
    const q = p - u;
    const d2 = @max(0.00001, length2(edge));
    if (paint.material == 17) {
        const along = saturate((q[0] * edge[0] + q[1] * edge[1]) / d2);
        const distance = @sqrt(length2(q - edge * @as(V2, @splat(along))));
        return saturate(0.5 + 0.5 * mode * scale - distance);
    }
    // Each radial seam is owned by exactly one triangle. Only the outer
    // edge needs fractional coverage, even with a translucent fill.
    if (cross(u, v) <= 0 or cross(u, p) < 0 or cross(p, v) <= 0) return 0;
    return saturate(0.5 + cross(edge, q) / @sqrt(d2));
}

fn fract(x: f32) f32 {
    return x - @floor(x);
}
fn hash(value: f32) f32 {
    return fract(@sin(value * 91.3458) * 47453.55);
}
fn saturate(x: f32) f32 {
    return @min(1, @max(0, x));
}
fn linearChannel(x: f32) f32 {
    if (x <= 0.04045) return x / 12.92;
    return @exp2(@log2((x + 0.055) / 1.055) * 2.4);
}
fn cornerCoverage() f32 {
    if (paint.radius <= 0) return 1;
    const geo = paint.center_half_size;
    const p = V2{ spirv.frag_coord[0] - geo[0], spirv.frag_coord[1] - geo[1] };
    return saturate(0.5 - sdf.rounded(p, .{ geo[2], geo[3] }, paint.radius));
}

/// A solid surface with a quiet keyline. Only the outer edge blends into
/// the scene. The shadow and the fill share one clipped draw call.
fn popup(base: V3, opacity: f32) void {
    const geo = paint.center_half_size;
    const p = V2{ spirv.frag_coord[0] - geo[0], spirv.frag_coord[1] - geo[1] };
    const half = V2{ geo[2], geo[3] };
    const distance = sdf.rounded(p, half, paint.radius);
    const coverage = saturate(0.5 - distance);
    const scale = paint.parameters[1];
    const pale = paint.parameters[2] > 0.5;
    const d = distance / scale;
    const lamp = incident(.{ geo[0], geo[1] });
    const drop = sdf.rounded(p - V2{ -lamp.axis[0] * lamp.power * 7 * scale, 8 * scale }, half, paint.radius) / scale;
    const ambient = 0.56 * @exp2(-@max(0, drop) * 0.12);
    const contact = 0.36 * @exp2(-@max(0, d) * 0.53);
    const strength: f32 = if (pale) 0.38 else 1;
    const shadow = (ambient + contact) * saturate((40 - d) * 0.125) * strength * saturate(paint.parameters[3]);
    const alpha = coverage + (1 - coverage) * shadow;
    const trim: f32 = if (pale) -0.24 else 0.059;
    var surface = base + k(trim * saturate(distance + 1.5));
    if (paint.detail[0] > 0 and coverage > 0) {
        const pixel = V2{ spirv.frag_coord[0], spirv.frag_coord[1] };
        surface = @import("matte.zig").menu(base, pixel, p, half, distance, scale, pale, paint.detail[0], paint.detail[1], incident(pixel));
    }
    const rgb = surface * k(coverage / @max(0.00001, alpha));
    fragment_color.* = .{ rgb[0], rgb[1], rgb[2], opacity * alpha };
}
