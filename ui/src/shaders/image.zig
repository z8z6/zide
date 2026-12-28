const spirv = @import("std").spirv;
const quad = @import("sampled_quad.zig");
const paint = @extern(*addrspace(.push_constant) const @import("parameters.zig").Picture, .{ .name = "paint" });

export fn vertex() callconv(.spirv_vertex) void {
    const uv = quad.corners[spirv.vertex_index];
    quad.uv_out.* = uv;
    const r = paint.bounds;
    spirv.position_out.* = .{ r[0] + uv[0] * r[2], r[1] + uv[1] * r[3], 0, 1 };
}

export fn fragment() callconv(.{ .spirv_fragment = .{} }) void {
    const uv = quad.uv_in.*;
    const pixel = spirv.imageSampleImplicitLod(quad.source, uv);
    const style = paint.style;
    if (style[2] == 0) {
        quad.color.* = .{ pixel[0], pixel[1], pixel[2], pixel[3] * style[3] };
        return;
    }
    const tile = @floor(uv[0] * style[0]) + @floor(uv[1] * style[1]);
    const parity = tile - 2 * @floor(tile * 0.5);
    const bg = if (style[2] > 1) 0.71 + parity * 0.13 else 0.026 + parity * 0.018;
    const alpha = pixel[3];
    const base = bg * (1 - alpha);
    quad.color.* = .{ pixel[0] * alpha + base, pixel[1] * alpha + base, pixel[2] * alpha + base, style[3] };
}
