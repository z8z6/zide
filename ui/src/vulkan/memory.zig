const vk = @import("bindings");
const Context = @import("context.zig");
const support = @import("support.zig");
const create = support.create;

pub const Allocation = struct {
    handle: vk.VkDeviceMemory,
    properties: vk.VkMemoryPropertyFlags,
};

pub fn allocate(gpu: *const Context, requirements: vk.VkMemoryRequirements, flags: vk.VkMemoryPropertyFlags) !Allocation {
    var properties: vk.VkPhysicalDeviceMemoryProperties = undefined;
    vk.vkGetPhysicalDeviceMemoryProperties(gpu.physical_device, &properties);
    for (properties.memoryTypes[0..properties.memoryTypeCount], 0..) |memory_type, index| {
        const type_bit = @as(u32, 1) << @intCast(index);
        if (requirements.memoryTypeBits & type_bit == 0 or memory_type.propertyFlags & flags != flags) continue;
        const info: vk.VkMemoryAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize = requirements.size,
            .memoryTypeIndex = @intCast(index),
        };
        return .{
            .handle = try create(vk.VkDeviceMemory, vk.vkAllocateMemory, .{ gpu.device, &info, null }, "vkAllocateMemory"),
            .properties = memory_type.propertyFlags,
        };
    }
    return error.NoCompatibleVulkanMemoryType;
}
