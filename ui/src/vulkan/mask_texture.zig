const vk = @import("bindings");
const Context = @import("context.zig");
const Texture = @import("texture.zig");
const descriptors = @import("descriptors.zig");

const MaskTexture = @This();

pub const binding = descriptors.sampled_image;

texture: Texture,
descriptor_layout: vk.VkDescriptorSetLayout,
descriptor_pool: descriptors.Pool,
descriptor: vk.VkDescriptorSet,

pub fn init(gpu: *const Context, width: u32, height: u32, pixels: []const u8) !MaskTexture {
    const texture = try Texture.init(gpu, .{ .width = width, .height = height, .format = .r8_unorm }, pixels);
    errdefer texture.deinit();

    const device = gpu.device;
    const layout = try descriptors.createLayout(device, &.{binding});
    errdefer vk.vkDestroyDescriptorSetLayout(device, layout, null);
    const pool = try descriptors.Pool.initSampledImages(device, 1);
    errdefer pool.deinit();
    const descriptor = try pool.allocate(layout);
    descriptors.writeSampledImage(device, descriptor, texture.descriptorInfo());

    return .{ .texture = texture, .descriptor_layout = layout, .descriptor_pool = pool, .descriptor = descriptor };
}

pub fn deinit(self: MaskTexture) void {
    self.descriptor_pool.deinit();
    vk.vkDestroyDescriptorSetLayout(self.descriptor_pool.device, self.descriptor_layout, null);
    self.texture.deinit();
}
