//! Shared pipeline for independent textured quads. All descriptors use the
//! post processor's single sampled-image layout and source-over blending.
const Vulkan = @import("vulkan");
const vk = Vulkan.api;
const Post = @import("post_process.zig");

pub fn SampledPass(comptime Paint: type, comptime count: usize) type {
    return struct {
        const Pass = @This();
        const range: vk.VkPushConstantRange = .{
            .stageFlags = vk.VK_SHADER_STAGE_VERTEX_BIT | vk.VK_SHADER_STAGE_FRAGMENT_BIT,
            .size = @sizeOf(Paint),
        };

        pipeline: Vulkan.Pipeline,
        pool: Vulkan.descriptors.Pool,
        sets: [count]vk.VkDescriptorSet,

        pub fn init(post: *const Post, code: []align(@alignOf(u32)) const u8) !Pass {
            const device = post.gpu.device;
            const pool = try Vulkan.descriptors.Pool.initSampledImages(device, count);
            errdefer pool.deinit();
            var sets: [count]vk.VkDescriptorSet = undefined;
            for (&sets) |*set| set.* = try pool.allocate(post.layout);
            return .{ .pool = pool, .sets = sets, .pipeline = try Vulkan.Pipeline.init(device, .{
                .format = post.color_format,
                .code = code,
                .descriptor_layouts = &.{post.layout},
                .push_constants = &.{range},
                .blend = .source_over,
            }) };
        }

        pub fn deinit(self: *Pass) void {
            self.pool.deinit();
            self.pipeline.deinit();
        }

        pub fn draw(self: *const Pass, buffer: vk.VkCommandBuffer, extent: vk.VkExtent2D, clip: vk.VkRect2D, slot: usize, paint: Paint) usize {
            Vulkan.Commands.setViewport(buffer, 0, 0, extent.width, extent.height);
            vk.vkCmdSetScissor(buffer, 0, 1, &clip);
            const pipeline = self.pipeline;
            vk.vkCmdBindPipeline(buffer, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline.handle);
            vk.vkCmdBindDescriptorSets(buffer, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline.layout, 0, 1, &self.sets[slot], 0, null);
            vk.vkCmdPushConstants(buffer, pipeline.layout, range.stageFlags, 0, range.size, &paint);
            vk.vkCmdDraw(buffer, 6, 1, 0, 0);
            return 1;
        }
    };
}
