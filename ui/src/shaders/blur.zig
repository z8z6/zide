const spirv = @import("std").spirv;
const quad = @import("sampled_quad.zig");

const paint = @extern(*addrspace(.push_constant) const @import("parameters.zig").Blur, .{ .name = "paint" });

comptime {
    @export(&quad.fullscreenVertex, .{ .name = "vertex" });
}

// Each pair of neighboring Gaussian taps is combined by the linear sampler.
export fn fragment() callconv(.{ .spirv_fragment = .{} }) void {
    const uv = quad.uv_in.*;
    const dx = paint.offset;
    const a = dx * @as(@Vector(2, f32), @splat(1.4117647));
    const b = dx * @as(@Vector(2, f32), @splat(3.2941176));
    const c = dx * @as(@Vector(2, f32), @splat(5.1764706));
    const center = spirv.imageSampleImplicitLod(quad.source, uv);
    const near = spirv.imageSampleImplicitLod(quad.source, uv + a) + spirv.imageSampleImplicitLod(quad.source, uv - a);
    const middle = spirv.imageSampleImplicitLod(quad.source, uv + b) + spirv.imageSampleImplicitLod(quad.source, uv - b);
    const far = spirv.imageSampleImplicitLod(quad.source, uv + c) + spirv.imageSampleImplicitLod(quad.source, uv - c);
    const V4 = @Vector(4, f32);
    quad.color.* = center * @as(V4, @splat(0.19648255)) +
        near * @as(V4, @splat(0.29690696)) +
        middle * @as(V4, @splat(0.0944704)) +
        far * @as(V4, @splat(0.01038136));
}
