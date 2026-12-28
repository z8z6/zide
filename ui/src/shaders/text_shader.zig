const spirv = @import("std").spirv;
const quad = @import("sampled_quad.zig");
const V2 = @Vector(2, f32);
const V4 = @Vector(4, f32);
const bounds = @extern(*addrspace(.input) const V4, .{ .name = "bounds", .decoration = .{ .location = 0 } });
const region = @extern(*addrspace(.input) const V4, .{ .name = "region", .decoration = .{ .location = 1 } });
const tint = @extern(*addrspace(.input) const V4, .{ .name = "tint", .decoration = .{ .location = 2 } });
const tint_out = @extern(*addrspace(.output) V4, .{ .name = "tint_out", .decoration = .{ .location = 1 } });
const tint_in = @extern(*addrspace(.input) const V4, .{ .name = "tint_out", .decoration = .{ .location = 1 } });
const face = @extern(*addrspace(.push_constant) const @import("parameters.zig").Face, .{ .name = "face" });

export fn vertex() callconv(.spirv_vertex) void {
    const p = quad.corners[spirv.vertex_index];
    const rect = bounds.*;
    const atlas = region.*;
    quad.uv_out.* = .{ atlas[0] + p[0] * atlas[2], atlas[1] + p[1] * atlas[3] };
    const x = rect[0] + p[0] * rect[2];
    const y = rect[1] + p[1] * rect[3];
    const axis = face.axis;
    if (axis[2] > 0) {
        // Rotate each vertex about X at a distance of half the face height
        // behind the resting plane. UVs retain perspective interpolation.
        const r = face.rotation;
        const local = (y - axis[1]) / axis[2];
        const w = 1 + (local * r[1] + 1 - r[0]) * axis[3];
        const light = r[2];
        tint_out.* = tint.* * V4{ if (tint.*[0] < 0) 1 else light, light, light, 1 };
        spirv.position_out.* = .{ x + axis[0] * (w - 1), axis[1] * w + (local * r[0] + r[1]) * axis[2] * r[3], 0.5 * w, w };
    } else {
        tint_out.* = tint.*;
        spirv.position_out.* = .{ x, y, 0, 1 };
    }
}

export fn fragment() callconv(.{ .spirv_fragment = .{} }) void {
    const coverage = spirv.imageSampleImplicitLod(quad.source, quad.uv_in.*)[0];
    const rgba = tint_in.*;
    // Full-color icons store four adjacent masks in the same R8 atlas.
    if (rgba[0] < 0) {
        const step = V2{ -rgba[0], 0 };
        const r = spirv.imageSampleImplicitLod(quad.source, quad.uv_in.* + step)[0];
        const g = spirv.imageSampleImplicitLod(quad.source, quad.uv_in.* + step + step)[0];
        const b = spirv.imageSampleImplicitLod(quad.source, quad.uv_in.* + step + step + step)[0];
        quad.color.* = .{ r * rgba[1], g * rgba[1], b * rgba[1], rgba[3] * coverage };
        return;
    }
    quad.color.* = .{ rgba[0], rgba[1], rgba[2], rgba[3] * coverage };
}
