//! Shared transfer function for UI colors, type, artwork and contrast checks.
const std = @import("std");

fn decode(c: f32) f32 {
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
}

pub const bytes = blk: {
    @setEvalBranchQuota(100000);
    var table: [256]f32 = undefined;
    for (&table, 0..) |*v, i| v.* = decode(@as(f32, @floatFromInt(i)) / 255);
    break :blk table;
};

pub fn channel(c: f32) f32 {
    // Syntax and theme colors generally come from 8-bit hex values. Use the
    // table only for an exact match, preserving animated and mixed colors.
    if (c >= 0 and c <= 1) {
        const value = @round(c * 255);
        if (value / 255 == c) return bytes[@intFromFloat(value)];
    }
    return decode(c);
}

pub fn toLinear(srgb: [4]f32) [4]f32 {
    return .{ channel(srgb[0]), channel(srgb[1]), channel(srgb[2]), srgb[3] };
}

test "byte colors use the same curve as fractional colors and alpha is linear" {
    const t = std.testing;
    for (0..256) |i| {
        const x = @as(f32, @floatFromInt(i)) / 255;
        try t.expectApproxEqAbs(decode(x), channel(x), 0.000001);
    }
    const color = toLinear(.{ 0.23, 0.5, 0.98, 0.7 });
    try t.expectEqual([4]f32{ decode(0.23), decode(0.5), decode(0.98), 0.7 }, color);
}
