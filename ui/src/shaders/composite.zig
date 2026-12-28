const spirv = @import("std").spirv;
const quad = @import("sampled_quad.zig");

const paint = @extern(*addrspace(.push_constant) const @import("parameters.zig").Composite, .{ .name = "paint" });

comptime {
    @export(&quad.fullscreenVertex, .{ .name = "vertex" });
}

export fn fragment() callconv(.{ .spirv_fragment = .{} }) void {
    const uv = quad.uv_in.*;
    const pixel = spirv.imageSampleImplicitLod(quad.source, uv);
    const centered = uv * @as(@Vector(2, f32), @splat(2)) - @as(@Vector(2, f32), @splat(1));
    const distance_squared = (centered[0] * centered[0] + centered[1] * centered[1]) * 0.5;
    const multiplier = paint.exposure * (1 - paint.vignette * distance_squared);
    quad.color.* = .{ outputChannel(pixel[0] * multiplier), outputChannel(pixel[1] * multiplier), outputChannel(pixel[2] * multiplier), 1 };
}

fn outputChannel(value: f32) f32 {
    const linear = @min(1, @max(0, value));
    if (paint.encode_srgb == 0) return linear;
    if (linear <= 0.0031308) return linear * 12.92;
    return 1.055 * @exp2(@log2(linear) * (1.0 / 2.4)) - 0.055;
}
