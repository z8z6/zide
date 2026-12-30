const std = @import("std");
const vk = @import("bindings");
const Context = @import("context.zig");
const support = @import("support.zig");
const create = support.create;

/// Optional callbacks so the standalone backend has no UI dependency.
pub const Tracker = struct {
    ctx: *anyopaque,
    reserve: *const fn (*anyopaque, usize, usize) bool,
    finish: *const fn (*anyopaque, usize, bool, usize) void,
    release: *const fn (*anyopaque, usize) void,
};

pub const Allocation = struct {
    handle: vk.VkDeviceMemory,
    properties: vk.VkMemoryPropertyFlags,
    size: usize,
    tracker: ?Tracker,

    pub fn deinit(self: Allocation, device: vk.VkDevice) void {
        vk.vkFreeMemory(device, self.handle, null);
        if (self.tracker) |t| t.release(t.ctx, self.size);
    }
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
        const size = std.math.cast(usize, requirements.size) orelse return error.OutOfMemory;
        const ra = @returnAddress();
        const tracker = gpu.memory_tracker;
        if (tracker) |t| if (!t.reserve(t.ctx, size, ra)) return error.OutOfMemory;
        const handle = create(vk.VkDeviceMemory, vk.vkAllocateMemory, .{ gpu.device, &info, null }, "vkAllocateMemory") catch |err| {
            if (tracker) |t| t.finish(t.ctx, size, false, ra);
            return err;
        };
        if (tracker) |t| t.finish(t.ctx, size, true, ra);
        return .{
            .handle = handle,
            .properties = memory_type.propertyFlags,
            .size = size,
            .tracker = tracker,
        };
    }
    return error.NoCompatibleVulkanMemoryType;
}
