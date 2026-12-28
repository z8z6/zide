//! GPU-only cache of live UI surfaces. Snapshots are taken before modal
//! controls and never require CPU readback, disk files or a second renderer.
const std = @import("std");
const Vulkan = @import("vulkan");
const vk = Vulkan.api;
const Cmd = Vulkan.Commands;
const Post = @import("post_process.zig");
const Text = @import("text_cache.zig");
const Plane = @import("zide_ui").Draw.Plane;
const Cache = @This();
const code align(@alignOf(u32)) = @embedFile("plane.spv").*;
const Paint = @import("shaders/parameters.zig").Plane;
const cap = Plane.capacity;
pass: @import("sampled_pass.zig").SampledPass(Paint, cap),
images: [cap]?Vulkan.RenderTarget = @splat(null),
retire: [cap]bool = @splat(false),

pub fn init(post: *const Post) !Cache {
    return .{ .pass = try .init(post, &code) };
}
pub fn deinit(self: *Cache) void {
    self.pass.deinit();
    for (self.images) |image| if (image) |target| target.deinit();
}
/// Called once the preceding presenter fence protects all descriptors.
pub fn prepare(self: *Cache, post: *const Post, slot: ?u8) !void {
    for (&self.images, 0..) |*image, i| {
        if (self.retire[i]) {
            if (image.*) |target| target.deinit();
            image.* = null;
            self.retire[i] = false;
        }
    }
    const id = slot orelse return;
    if (id >= cap) return error.InvalidPlane;
    const src = post.target.?.extent;
    const factor = @min(1, 1280.0 / f(src.width), 900.0 / f(src.height));
    const extent = vk.VkExtent2D{ .width = @intFromFloat(@max(1, @round(f(src.width) * factor))), .height = @intFromFloat(@max(1, @round(f(src.height) * factor))) };
    if (self.images[id]) |old| if (std.meta.eql(old.extent, extent)) return;
    const image = try Vulkan.RenderTarget.init(post.gpu, extent, post.color_format);
    post.updateDescriptor(self.pass.sets[id], image);
    if (self.images[id]) |old| old.deinit();
    self.images[id] = image;
}
/// The workspace is still in an open color pass. Downsample it and resume
/// that pass with LOAD before drawing the modal foreground.
pub fn capture(self: *Cache, post: *const Post, buffer: vk.VkCommandBuffer, id: u8) void {
    const src = post.target.?;
    const dest = self.images[id].?;
    vk.vkCmdEndRendering(buffer);
    Cmd.transitionImage(buffer, src.image.handle, Vulkan.color_range, Cmd.color_attachment, Cmd.fragment_sampled);
    Cmd.transitionImage(buffer, dest.image.handle, Vulkan.color_range, Cmd.unused_image, Cmd.color_attachment);
    post.blurPass(buffer, post.descriptor, dest, .{ 0.58 / f(src.extent.width), 0.0 });
    vk.vkCmdEndRendering(buffer);
    Cmd.transitionImage(buffer, dest.image.handle, Vulkan.color_range, Cmd.color_attachment, Cmd.fragment_sampled);
    var loaded = Cmd.color_attachment;
    loaded.access |= vk.VK_ACCESS_COLOR_ATTACHMENT_READ_BIT;
    Cmd.transitionImage(buffer, src.image.handle, Vulkan.color_range, Cmd.fragment_sampled, loaded);
    Cmd.resumeColorPass(buffer, src.view, src.extent);
}
fn f(n: u32) f32 {
    return @floatFromInt(n);
}
pub fn draw(self: *const Cache, buffer: vk.VkCommandBuffer, extent: vk.VkExtent2D, scale: f32, plane: Plane, clip: vk.VkRect2D, sweep: f32) usize {
    if (plane.slot >= cap or self.images[plane.slot] == null) return 0;
    const p = plane.transform;
    const r = p.box;
    const dx = 2 * scale / f(extent.width);
    const dy = 2 * scale / f(extent.height);
    const paint = Paint{
        .center_scale = .{ (r.x + 0.5 * r.width) * dx - 1, (r.y + 0.5 * r.height) * dy - 1, dx, dy },
        .angles = .{ @cos(p.yaw), @sin(p.yaw), @cos(p.pitch), @sin(p.pitch) },
        .geometry = .{ r.width, r.height, 1 / p.distance(), scale },
        .tint = Text.linearColor(plane.tint),
        .style = .{ plane.intensity, plane.opacity, plane.rim, sweep },
    };
    return self.pass.draw(buffer, extent, clip, plane.slot, paint);
}
