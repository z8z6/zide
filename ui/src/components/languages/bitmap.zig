//! The originals are baked once into 64px premultiplied BGRA. Keep the
//! existing single-channel text atlas and pack A, R, G, B side by side.
const std = @import("std");
const side = 64;
pub const Source = *const [side * side * 4]u8;
const linear = @import("../../srgb.zig").bytes;

fn byte(x: f32) u8 {
    return @intFromFloat(@min(255, @max(0, x * 255 + 0.5)));
}

pub fn render(a: std.mem.Allocator, source: Source, size: u32, color: bool) ![]u8 {
    const stride = if (color) (size + 1) * 4 else size;
    const pixels = try a.alloc(u8, size * stride);
    @memset(pixels, 0);
    // Box filter on the exact source footprint. Average linear, premultiplied
    // colors so antialiased edges work against both light and dark surfaces.
    for (0..size) |y| for (0..size) |x| {
        const x0 = x * side;
        const x1 = x0 + side;
        const y0 = y * side;
        const y1 = y0 + side;
        var rgb: [3]f32 = @splat(0);
        var area: f32 = 0;
        for (y0 / size..(y1 + size - 1) / size) |sy| {
            const h = @min(y1, (sy + 1) * size) - @max(y0, sy * size);
            for (x0 / size..(x1 + size - 1) / size) |sx| {
                const p = source[(sy * side + sx) * 4 ..][0..4];
                if (p[3] == 0) continue;
                const w = @min(x1, (sx + 1) * size) - @max(x0, sx * size);
                const weight: f32 = @floatFromInt(w * h * p[3]);
                area += weight;
                if (color) for (&rgb, 0..) |*channel, i| {
                    const value = (@as(u32, p[2 - i]) * 255 + p[3] / 2) / p[3];
                    channel.* += weight * linear[@min(value, 255)];
                };
            }
        }
        const dest = y * stride + x;
        pixels[dest] = byte(area / (side * side * 255));
        if (color and area > 0) for (rgb, 1..) |channel, i| {
            pixels[dest + i * (size + 1)] = byte(channel / area);
        };
    };
    return pixels;
}
