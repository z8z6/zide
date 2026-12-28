const vk = @import("bindings");
const support = @import("support.zig");

/// One filtered image per set, visible to the fragment stage. Matches the
/// set-zero texture slot in shaders/sampled_quad.zig.
pub const sampled_image: vk.VkDescriptorSetLayoutBinding = .{
    .binding = 0,
    .descriptorType = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
    .descriptorCount = 1,
    .stageFlags = vk.VK_SHADER_STAGE_FRAGMENT_BIT,
};

pub fn writeSampledImage(device: vk.VkDevice, set: vk.VkDescriptorSet, info: vk.VkDescriptorImageInfo) void {
    write(device, set, sampled_image.binding, 0, sampled_image.descriptorType, .{ .images = &.{info} });
}

pub fn createLayout(device: vk.VkDevice, bindings: []const vk.VkDescriptorSetLayoutBinding) !vk.VkDescriptorSetLayout {
    const info: vk.VkDescriptorSetLayoutCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
        .bindingCount = @intCast(bindings.len),
        .pBindings = if (bindings.len == 0) null else bindings.ptr,
    };
    return support.create(vk.VkDescriptorSetLayout, vk.vkCreateDescriptorSetLayout, .{ device, &info, null }, "vkCreateDescriptorSetLayout");
}

pub const Pool = struct {
    device: vk.VkDevice,
    handle: vk.VkDescriptorPool,

    pub fn initSampledImages(device: vk.VkDevice, count: u32) !Pool {
        return init(device, count, &.{.{
            .type = sampled_image.descriptorType,
            .descriptorCount = count * sampled_image.descriptorCount,
        }});
    }

    pub fn init(device: vk.VkDevice, max_sets: u32, sizes: []const vk.VkDescriptorPoolSize) !Pool {
        const info: vk.VkDescriptorPoolCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
            .maxSets = max_sets,
            .poolSizeCount = @intCast(sizes.len),
            .pPoolSizes = if (sizes.len == 0) null else sizes.ptr,
        };
        const handle = try support.create(vk.VkDescriptorPool, vk.vkCreateDescriptorPool, .{ device, &info, null }, "vkCreateDescriptorPool");
        return .{ .device = device, .handle = handle };
    }

    /// Releases the pool and every set allocated from it.
    pub fn deinit(self: Pool) void {
        vk.vkDestroyDescriptorPool(self.device, self.handle, null);
    }

    pub fn allocate(self: Pool, layout: vk.VkDescriptorSetLayout) !vk.VkDescriptorSet {
        const info: vk.VkDescriptorSetAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
            .descriptorPool = self.handle,
            .descriptorSetCount = 1,
            .pSetLayouts = &layout,
        };
        return support.create(vk.VkDescriptorSet, vk.vkAllocateDescriptorSets, .{ self.device, &info }, "vkAllocateDescriptorSets");
    }
};

pub const Contents = union(enum) {
    images: []const vk.VkDescriptorImageInfo,
    buffers: []const vk.VkDescriptorBufferInfo,
    texel_buffer_views: []const vk.VkBufferView,
};

/// descriptor_type must match the layout binding and the kind of contents.
pub fn write(
    device: vk.VkDevice,
    set: vk.VkDescriptorSet,
    binding: u32,
    array_element: u32,
    descriptor_type: vk.VkDescriptorType,
    contents: Contents,
) void {
    var update: vk.VkWriteDescriptorSet = .{
        .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        .dstSet = set,
        .dstBinding = binding,
        .dstArrayElement = array_element,
        .descriptorType = descriptor_type,
    };
    switch (contents) {
        .images => |images| {
            update.descriptorCount = @intCast(images.len);
            update.pImageInfo = images.ptr;
        },
        .buffers => |buffers| {
            update.descriptorCount = @intCast(buffers.len);
            update.pBufferInfo = buffers.ptr;
        },
        .texel_buffer_views => |views| {
            update.descriptorCount = @intCast(views.len);
            update.pTexelBufferView = views.ptr;
        },
    }
    if (update.descriptorCount == 0) return;
    vk.vkUpdateDescriptorSets(device, 1, &update, 0, null);
}
