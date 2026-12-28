const std = @import("std");
const vk = @import("bindings");
const win = @import("win").api;

pub const color_range: vk.VkImageSubresourceRange = .{
    .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT,
    .levelCount = 1,
    .layerCount = 1,
};

pub fn isSrgb(format: vk.VkFormat) bool {
    return format == vk.VK_FORMAT_B8G8R8A8_SRGB or format == vk.VK_FORMAT_R8G8B8A8_SRGB;
}

pub const allocator = std.heap.page_allocator;

pub fn allocate(comptime T: type, count: usize) ![]T {
    return allocator.alloc(T, count) catch fail("Out of memory while creating Vulkan resources.");
}

var error_buffer: [256]u8 = undefined;
var last_error: [*:0]const u8 = "Unknown Vulkan error";

pub fn lastError() [*:0]const u8 {
    return last_error;
}

pub fn check(result: vk.VkResult, operation: []const u8) error{VulkanFailed}!void {
    if (result == vk.VK_SUCCESS) return;
    const message = std.fmt.bufPrintSentinel(&error_buffer, "{s} failed (VkResult {d}).", .{ operation, result }, 0) catch
        "Vulkan call failed.";
    return fail(message.ptr);
}

// Use only for single-object calls whose last argument is the output handle.
// Publish that handle after success, so rollback never reads a failed output.
pub fn create(comptime Handle: type, comptime function: anytype, args: anytype, operation: []const u8) !Handle {
    var handle: Handle = undefined;
    try check(@call(.auto, function, args ++ .{&handle}), operation);
    return handle;
}

pub fn fail(message: [*:0]const u8) error{VulkanFailed} {
    last_error = message;
    win.OutputDebugStringA(message);
    return error.VulkanFailed;
}
