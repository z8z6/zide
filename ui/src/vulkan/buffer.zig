const std = @import("std");
const vk = @import("bindings");
const Context = @import("context.zig");
const memory = @import("memory.zig");
const support = @import("support.zig");

const Buffer = @This();

pub const Options = struct {
    size: vk.VkDeviceSize,
    usage: vk.VkBufferUsageFlags,
    memory_properties: vk.VkMemoryPropertyFlags,
};

device: vk.VkDevice,
handle: vk.VkBuffer,
size: vk.VkDeviceSize,
allocation: memory.Allocation,

pub fn init(gpu: *const Context, options: Options) !Buffer {
    if (options.size == 0) return error.EmptyBuffer;
    const device = gpu.device;
    const info: vk.VkBufferCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = options.size,
        .usage = options.usage,
        .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
    };
    const handle = try support.create(vk.VkBuffer, vk.vkCreateBuffer, .{ device, &info, null }, "vkCreateBuffer");
    errdefer vk.vkDestroyBuffer(device, handle, null);

    var requirements: vk.VkMemoryRequirements = undefined;
    vk.vkGetBufferMemoryRequirements(device, handle, &requirements);
    const allocation = try memory.allocate(gpu, requirements, options.memory_properties);
    errdefer vk.vkFreeMemory(device, allocation.handle, null);
    try support.check(vk.vkBindBufferMemory(device, handle, allocation.handle, 0), "vkBindBufferMemory");
    return .{ .device = device, .handle = handle, .size = options.size, .allocation = allocation };
}

pub fn deinit(self: Buffer) void {
    vk.vkDestroyBuffer(self.device, self.handle, null);
    vk.vkFreeMemory(self.device, self.allocation.handle, null);
}

/// The caller synchronizes access to this allocation with the GPU and other threads.
pub fn write(self: Buffer, offset: usize, data: []const u8) !void {
    const end = std.math.add(usize, offset, data.len) catch return error.BufferWriteOutOfBounds;
    if (end > self.size) return error.BufferWriteOutOfBounds;
    if (data.len == 0) return;
    if (self.allocation.properties & vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT == 0) return error.BufferNotHostVisible;

    var mapped: ?*anyopaque = null;
    try support.check(vk.vkMapMemory(self.device, self.allocation.handle, 0, vk.VK_WHOLE_SIZE, 0, &mapped), "vkMapMemory");
    defer vk.vkUnmapMemory(self.device, self.allocation.handle);
    const destination: [*]u8 = @ptrCast(mapped.?);
    @memcpy(destination[offset..end], data);

    if (self.allocation.properties & vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT == 0) {
        // Flush the entire allocation so the range obeys nonCoherentAtomSize.
        const range: vk.VkMappedMemoryRange = .{
            .sType = vk.VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE,
            .memory = self.allocation.handle,
            .size = vk.VK_WHOLE_SIZE,
        };
        try support.check(vk.vkFlushMappedMemoryRanges(self.device, 1, &range), "vkFlushMappedMemoryRanges");
    }
}
