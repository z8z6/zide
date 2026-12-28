//! A small separable blur followed by a masked composite over the original
//! scene. The two intermediate images are allocated on first use per window.
const std = @import("std");
const Vulkan = @import("vulkan");
const vk = Vulkan.api;
const Post = @import("post_process.zig");
const Commands = Vulkan.Commands;
const Self = @This();
const code align(@alignOf(u32)) = @embedFile("backdrop.spv").*;

pub const Paint = @import("shaders/parameters.zig").Backdrop;
const range = vk.VkPushConstantRange{
    .stageFlags = vk.VK_SHADER_STAGE_FRAGMENT_BIT,
    .size = @sizeOf(Paint),
};

pipeline: Vulkan.Pipeline,
pool: Vulkan.descriptors.Pool,
a: Vulkan.RenderTarget,
b: Vulkan.RenderTarget,
sample_a: vk.VkDescriptorSet,
sample_b: vk.VkDescriptorSet,

pub fn init(post: *const Post) !Self {
    const device = post.gpu.device;
    const pipeline = try Vulkan.Pipeline.init(device, .{
        .format = post.color_format,
        .code = &code,
        .descriptor_layouts = &.{post.layout},
        .push_constants = &.{range},
        .blend = .source_over,
    });
    errdefer pipeline.deinit();
    const pool = try Vulkan.descriptors.Pool.initSampledImages(device, 2);
    errdefer pool.deinit();
    const size = post.target.?.extent;
    const extent = vk.VkExtent2D{ .width = (size.width + 7) / 8, .height = (size.height + 7) / 8 };
    const a = try Vulkan.RenderTarget.init(post.gpu, extent, post.color_format);
    errdefer a.deinit();
    const b = try Vulkan.RenderTarget.init(post.gpu, extent, post.color_format);
    errdefer b.deinit();
    const sample_a = try pool.allocate(post.layout);
    const sample_b = try pool.allocate(post.layout);
    post.updateDescriptor(sample_a, a);
    post.updateDescriptor(sample_b, b);
    return .{ .pipeline = pipeline, .pool = pool, .a = a, .b = b, .sample_a = sample_a, .sample_b = sample_b };
}

pub fn deinit(self: Self) void {
    self.pipeline.deinit();
    self.pool.deinit();
    self.a.deinit();
    self.b.deinit();
}

fn draw(self: *const Self, buffer: vk.VkCommandBuffer, source: vk.VkDescriptorSet, paint: Paint) void {
    vk.vkCmdBindPipeline(buffer, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, self.pipeline.handle);
    vk.vkCmdBindDescriptorSets(buffer, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, self.pipeline.layout, 0, 1, &source, 0, null);
    vk.vkCmdPushConstants(buffer, self.pipeline.layout, range.stageFlags, 0, range.size, &paint);
    vk.vkCmdDraw(buffer, 6, 1, 0, 0);
}

fn ready(buffer: vk.VkCommandBuffer, image: Vulkan.RenderTarget) void {
    vk.vkCmdEndRendering(buffer);
    Commands.transitionImage(buffer, image.image.handle, Vulkan.color_range, Commands.color_attachment, Commands.fragment_sampled);
}

fn discardForWrite(buffer: vk.VkCommandBuffer, image: Vulkan.RenderTarget) void {
    var discard = Commands.unused_image;
    discard.stage = vk.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
    Commands.transitionImage(buffer, image.image.handle, Vulkan.color_range, discard, Commands.color_attachment);
}

fn soften(self: *const Self, post: *const Post, buffer: vk.VkCommandBuffer, step: f32) void {
    const size = self.a.extent;
    discardForWrite(buffer, self.b);
    post.blurPass(buffer, self.sample_a, self.b, .{ step / @as(f32, @floatFromInt(size.width)), 0 });
    ready(buffer, self.b);
    discardForWrite(buffer, self.a);
    post.blurPass(buffer, self.sample_b, self.a, .{ 0, step / @as(f32, @floatFromInt(size.height)) });
    ready(buffer, self.a);
}

/// Each destination is discarded only after earlier texture reads finish.
/// Resume the full-size scene with LOAD so no pixels outside the mask change.
pub fn record(self: *const Self, post: *const Post, buffer: vk.VkCommandBuffer, clip: vk.VkRect2D, paint: Paint, softness: f32) usize {
    const full = post.target.?;
    ready(buffer, full);
    discardForWrite(buffer, self.a);
    Commands.beginColorPass(buffer, self.a.view, self.a.extent, .{ 0, 0, 0, 1 });
    var downsample = paint;
    downsample.scale = 0;
    self.draw(buffer, post.descriptor, downsample);
    ready(buffer, self.a);

    // A sparse first kernel leaves a grid over fine text at high DPI. Filter
    // neighboring texels first and add only the remaining Gaussian variance.
    const sigma = std.math.clamp(softness, 0.65, 2.5);
    self.soften(post, buffer, @min(sigma, 1));
    if (sigma > 1) self.soften(post, buffer, @sqrt(sigma * sigma - 1));

    var attachment = Commands.color_attachment;
    attachment.access |= vk.VK_ACCESS_COLOR_ATTACHMENT_READ_BIT;
    Commands.transitionImage(buffer, full.image.handle, Vulkan.color_range, Commands.fragment_sampled, attachment);
    Commands.resumeColorPass(buffer, full.view, full.extent);
    vk.vkCmdSetScissor(buffer, 0, 1, &clip);
    self.draw(buffer, self.sample_a, paint);
    const entire = vk.VkRect2D{ .extent = full.extent };
    vk.vkCmdSetScissor(buffer, 0, 1, &entire);
    return if (sigma > 1) 6 else 4;
}
