//! Shared layout for standard rectangles and Mica surfaces. Bounds always
//! describe the unclipped shape, independent of scissor or shadow padding.
const spirv = @import("std").spirv;

pub const MicaLayer = enum(u32) { content, chrome };

pub const Paint = @import("parameters.zig").Rectangle;

pub const paint = @extern(*addrspace(.push_constant) const Paint, .{ .name = "paint" });
pub const color = @extern(*addrspace(.output) @Vector(4, f32), .{
    .name = "fragment_color",
    .decoration = .{ .location = 0 },
});

const positions = [6]@Vector(2, f32){
    .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 },
    .{ -1, 1 },  .{ 1, -1 }, .{ 1, 1 },
};

pub fn vertex() void {
    const point = positions[spirv.vertex_index];
    spirv.position_out.* = .{ point[0], point[1], 0.0, 1.0 };
}
