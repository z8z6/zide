//! Socket-to-socket stroke. Work in logical pixels so speed and dash length
//! stay consistent when a node moves or its window changes DPI.
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);

fn sat(x: f32) f32 {
    return @min(1, @max(0, x));
}

fn dot(a: V2, b: V2) f32 {
    return a[0] * b[0] + a[1] * b[1];
}

fn smooth(x: f32) f32 {
    const u = sat(x);
    return u * u * (3 - 2 * u);
}

// A crisp leading edge and a longer tail make the direction unambiguous.
// Time zero is the renderer's still frame for reduced motion.
fn flow(along: f32, time: f32) f32 {
    if (time <= 0) return 0;
    const period = 112;
    const cycle = time - along / period;
    const behind = (cycle - @floor(cycle)) * period;
    return smooth(behind / 3) * smooth((36 - behind) / 26);
}

/// Returns coverage, pulse strength and the mask for a bright inner stroke.
/// Only the stroke has coverage, with a one-pixel antialiased edge.
pub fn sample(local: V2, start: V2, end: V2, time: f32, scale: f32, hot: f32) V3 {
    var previous = start;
    var best: f32 = 1.0e9;
    var along: f32 = 0;
    var length: f32 = 0;
    for (0..18) |j| {
        const t = (@as(f32, @floatFromInt(j)) + 1) / 18.0;
        const s = t * t * (3 - 2 * t);
        const x = t + 0.58 * (t - s);
        const position = start + (end - start) * V2{ x, s };
        const segment = position - previous;
        const offset = local - previous;
        const len2 = dot(segment, segment);
        const len = @sqrt(len2);
        const u = sat(dot(offset, segment) / @max(0.0001, len2));
        const p = offset - segment * @as(V2, @splat(u));
        const d2 = dot(p, p);
        if (d2 < best) {
            best = d2;
            along = length + u * len;
        }
        length += len;
        previous = position;
    }
    const pulse = flow(along, time);
    const radius = 0.84 + hot * 0.41 + pulse * 0.65;
    const distance = @sqrt(best);
    const coverage = sat((radius - distance) * scale + 0.5);
    const inner = sat((radius - 0.87 - distance) * scale + 0.5);
    return .{ coverage * @min(1, 0.68 + hot * 0.18 + pulse * 0.40), pulse, inner };
}

test "cable flow travels from output to input, stays inside the stroke and can stop" {
    const t = @import("std").testing;
    const start = V2{ 0, 0 };
    const end = V2{ 200, 0 };
    const a = sample(.{ 50, 0 }, start, end, 0.5, 1, 0);
    const b = sample(.{ 78, 0 }, start, end, 0.75, 2, 0);
    try t.expect(a[1] > 0.99 and b[1] > 0.99);
    try t.expect(sample(.{ 50, 0 }, start, end, 0.75, 1, 0)[1] < 0.04);
    try t.expectEqual(@as(f32, 0), sample(.{ 50, 3 }, start, end, 0.5, 1, 1)[0]);
    try t.expectEqual(@as(f32, 0), sample(.{ 50, 0 }, start, end, 0, 1, 1)[1]);
    try t.expect(sample(.{ 150, 0 }, end, start, 0.5, 1, 0)[1] > 0.99);
    try t.expect(sample(.{ 0, 0 }, start, start, 1, 1, 0)[0] > 0);
}
