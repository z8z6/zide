//! Shared input and fragment output for passes sampling one 2D texture.
//! Set 0, binding 0 is the scene texture or the text atlas for this draw.
const spirv = @import("std").spirv;
const V2 = @Vector(2, f32);
const V4 = @Vector(4, f32);

pub const corners = [6]V2{
    .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 },
    .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 },
};
pub const uv_out = @extern(*addrspace(.output) V2, .{ .name = "uv", .decoration = .{ .location = 0 } });
pub const uv_in = @extern(*addrspace(.input) const V2, .{ .name = "uv", .decoration = .{ .location = 0 } });
pub const color = @extern(*addrspace(.output) V4, .{ .name = "color", .decoration = .{ .location = 0 } });
const Image = @SpirvType(.{ .image = .{
    .usage = .{ .sampled = f32 },
    .format = .unknown,
    .dim = .@"2d",
    .depth = .not_depth,
    .arrayed = false,
    .multisampled = false,
    .access = .unknown,
} });
const Texture = @SpirvType(.{ .sampled_image = Image });
pub const source = @extern(*addrspace(.constant) const Texture, .{
    .name = "source",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
});

// Export directly so the SPIR-V entry point has no extra call or branch.
pub fn fullscreenVertex() callconv(.spirv_vertex) void {
    const uv = corners[spirv.vertex_index];
    uv_out.* = uv;
    spirv.position_out.* = .{ uv[0] * 2 - 1, uv[1] * 2 - 1, 0, 1 };
}
