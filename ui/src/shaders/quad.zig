//! Shared layout for standard rectangles and Mica surfaces. Bounds always
//! describe the unclipped shape, independent of scissor or shadow padding.
const spirv = @import("std").spirv;
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);
const V4 = @Vector(4, f32);

pub const MicaLayer = enum(u32) { content, chrome };

pub const Paint = @import("parameters.zig").Rectangle;

pub const paint = @extern(*addrspace(.push_constant) const Paint, .{ .name = "paint" });
const color = @extern(*addrspace(.output) V4, .{
    .name = "fragment_color",
    .decoration = .{ .location = 0 },
});

const bounds = @extern(*addrspace(.input) const V4, .{ .name = "bounds", .decoration = .{ .location = 0 } });
const axis = @extern(*addrspace(.input) const V4, .{ .name = "axis", .decoration = .{ .location = 1 } });
const rotation = @extern(*addrspace(.input) const V4, .{ .name = "rotation", .decoration = .{ .location = 2 } });
const surface_out = @extern(*addrspace(.output) V3, .{ .name = "surface", .decoration = .{ .location = 0 } });
const surface_in = @extern(*addrspace(.input) const V3, .{ .name = "surface", .decoration = .{ .location = 0 } });

pub fn vertex() void {
    const corner = @import("sampled_quad.zig").corners[spirv.vertex_index];
    const b = bounds.*;
    const x = b[0] + corner[0] * b[2];
    const y = b[1] + corner[1] * b[3];
    surface_out.* = .{ (x + 1) * 0.5, (y + 1) * 0.5, rotation.*[2] };
    spirv.position_out.* = @import("face.zig").project(x, y, axis.*, rotation.*);
}

// Static draws retain exact framebuffer coordinates. On a turning face,
// evaluate the material at the corresponding pixel of the unturned control.
pub fn pixel() V2 {
    const src = surface_in.*;
    if (src[2] == 0) return .{ spirv.frag_coord[0], spirv.frag_coord[1] };
    const inv = paint.inverse_size_light_position;
    return .{ src[0] / inv[0], src[1] / inv[1] };
}

pub fn write(rgba: V4) void {
    const shade = surface_in.*[2];
    const light = if (shade > 0) shade else 1;
    color.* = rgba * V4{ light, light, light, 1 };
}
