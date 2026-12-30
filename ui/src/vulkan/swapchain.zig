const std = @import("std");
const vk = @import("bindings");
const Context = @import("context.zig");
const Image = @import("image.zig");
const support = @import("support.zig");

const Swapchain = @This();
const check = support.check;
const create = support.create;
const fail = support.fail;
const color_range = support.color_range;

pub const SwapImage = struct {
    handle: vk.VkImage = null,
    view: vk.VkImageView = null,
    present_ready: vk.VkSemaphore = null,
};

handle: vk.VkSwapchainKHR = null,
host_allocator: std.mem.Allocator = support.allocator,
extent: vk.VkExtent2D = .{},
format: vk.VkFormat = vk.VK_FORMAT_UNDEFINED,
present_mode: vk.VkPresentModeKHR = vk.VK_PRESENT_MODE_FIFO_KHR,
images: []SwapImage = &.{},

pub fn deinit(self: Swapchain, device: vk.VkDevice) void {
    for (self.images) |image| {
        vk.vkDestroySemaphore(device, image.present_ready, null);
        vk.vkDestroyImageView(device, image.view, null);
    }
    self.host_allocator.free(self.images);
    vk.vkDestroySwapchainKHR(device, self.handle, null);
}

pub fn rebuild(self: *Swapchain, gpu: *const Context, width: u32, height: u32) !bool {
    var caps: vk.VkSurfaceCapabilitiesKHR = undefined;
    try check(vk.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(gpu.physical_device, gpu.surface, &caps), "vkGetPhysicalDeviceSurfaceCapabilitiesKHR");
    const extent = if (caps.currentExtent.width == std.math.maxInt(u32)) vk.VkExtent2D{
        .width = std.math.clamp(width, caps.minImageExtent.width, caps.maxImageExtent.width),
        .height = std.math.clamp(height, caps.minImageExtent.height, caps.maxImageExtent.height),
    } else caps.currentExtent;
    if (extent.width == 0 or extent.height == 0) return false;
    if (caps.supportedUsageFlags & vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT == 0) {
        return fail("The Vulkan surface does not support drawing to swapchain images.");
    }

    const format = try surfaceFormat(gpu);
    const mode = try surfacePresentMode(gpu, caps.maxImageCount);
    const desired = @max(caps.minImageCount + 1, if (mode == vk.VK_PRESENT_MODE_MAILBOX_KHR) @as(u32, 3) else 2);
    const image_count = if (caps.maxImageCount == 0) desired else @min(desired, caps.maxImageCount);
    const alpha: vk.VkCompositeAlphaFlagBitsKHR = @as(u32, 1) << @intCast(@ctz(caps.supportedCompositeAlpha));
    const info = vk.VkSwapchainCreateInfoKHR{
        .sType = vk.VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR,
        .surface = gpu.surface,
        .minImageCount = image_count,
        .imageFormat = format.format,
        .imageColorSpace = format.colorSpace,
        .imageExtent = extent,
        .imageArrayLayers = 1,
        .imageUsage = vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
        .imageSharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
        .preTransform = caps.currentTransform,
        .compositeAlpha = alpha,
        .presentMode = mode,
        .clipped = vk.VK_TRUE,
        .oldSwapchain = self.handle,
    };
    if (self.handle != null) try check(vk.vkDeviceWaitIdle(gpu.device), "vkDeviceWaitIdle (resize)");
    var next: Swapchain = .{ .host_allocator = gpu.host_allocator, .extent = extent, .format = format.format, .present_mode = mode };
    errdefer next.deinit(gpu.device);
    var swapchain_handle: vk.VkSwapchainKHR = undefined;
    const result = vk.vkCreateSwapchainKHR(gpu.device, &info, null, &swapchain_handle);
    // The call retires oldSwapchain even when creation fails.
    self.deinit(gpu.device);
    self.* = .{};
    if (result == vk.VK_ERROR_OUT_OF_DATE_KHR) return false;
    try check(result, "vkCreateSwapchainKHR");
    next.handle = swapchain_handle;

    var count: u32 = 0;
    try check(vk.vkGetSwapchainImagesKHR(gpu.device, next.handle, &count, null), "vkGetSwapchainImagesKHR");
    const handles = try gpu.host_allocator.alloc(vk.VkImage, count);
    defer gpu.host_allocator.free(handles);
    try check(vk.vkGetSwapchainImagesKHR(gpu.device, next.handle, &count, handles.ptr), "vkGetSwapchainImagesKHR");
    next.images = try gpu.host_allocator.alloc(SwapImage, count);
    @memset(next.images, .{});
    for (next.images, handles[0..count]) |*image, handle| {
        image.handle = handle;
        image.view = try Image.createView(gpu.device, handle, .{ .format = format.format, .range = color_range });
        const semaphore: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
        image.present_ready = try create(vk.VkSemaphore, vk.vkCreateSemaphore, .{ gpu.device, &semaphore, null }, "vkCreateSemaphore (present)");
    }
    self.* = next;
    return true;
}

pub fn modeName(self: *const Swapchain) []const u8 {
    return switch (self.present_mode) {
        vk.VK_PRESENT_MODE_MAILBOX_KHR => "Mailbox",
        vk.VK_PRESENT_MODE_IMMEDIATE_KHR => "Immediate",
        else => "FIFO",
    };
}

fn surfacePresentMode(gpu: *const Context, max_images: u32) !vk.VkPresentModeKHR {
    const op = "vkGetPhysicalDeviceSurfacePresentModesKHR";
    while (true) {
        var count: u32 = 0;
        try check(vk.vkGetPhysicalDeviceSurfacePresentModesKHR(gpu.physical_device, gpu.surface, &count, null), op);
        if (count == 0) return fail("The Vulkan surface reports no presentation modes.");
        const modes = try gpu.host_allocator.alloc(vk.VkPresentModeKHR, count);
        defer gpu.host_allocator.free(modes);
        const result = vk.vkGetPhysicalDeviceSurfacePresentModesKHR(gpu.physical_device, gpu.surface, &count, modes.ptr);
        if (result == vk.VK_INCOMPLETE) continue;
        try check(result, op);
        return preferredMode(modes[0..count], max_images);
    }
}

fn preferredMode(modes: []const vk.VkPresentModeKHR, max_images: u32) vk.VkPresentModeKHR {
    // Mailbox replaces stale pending frames without tearing. Leave room
    // for a displayed, queued and in-progress image. Zero means no limit.
    const mailbox = std.mem.findScalar(vk.VkPresentModeKHR, modes, vk.VK_PRESENT_MODE_MAILBOX_KHR) != null;
    if (mailbox and (max_images == 0 or max_images >= 3)) return vk.VK_PRESENT_MODE_MAILBOX_KHR;
    if (std.mem.findScalar(vk.VkPresentModeKHR, modes, vk.VK_PRESENT_MODE_IMMEDIATE_KHR) != null) return vk.VK_PRESENT_MODE_IMMEDIATE_KHR;
    return vk.VK_PRESENT_MODE_FIFO_KHR;
}

test "presentation uses the latest frame when there is room and respects the surface modes" {
    const fifo: vk.VkPresentModeKHR = vk.VK_PRESENT_MODE_FIFO_KHR;
    const immediate: vk.VkPresentModeKHR = vk.VK_PRESENT_MODE_IMMEDIATE_KHR;
    const mailbox: vk.VkPresentModeKHR = vk.VK_PRESENT_MODE_MAILBOX_KHR;
    try std.testing.expectEqual(mailbox, preferredMode(&.{ fifo, immediate, mailbox }, 0));
    try std.testing.expectEqual(mailbox, preferredMode(&.{ mailbox, fifo }, 3));
    try std.testing.expectEqual(immediate, preferredMode(&.{ mailbox, fifo, immediate }, 2));
    try std.testing.expectEqual(immediate, preferredMode(&.{ fifo, immediate }, 0));
    try std.testing.expectEqual(fifo, preferredMode(&.{ mailbox, fifo }, 2));
    try std.testing.expectEqual(fifo, preferredMode(&.{fifo}, 0));
}

fn surfaceFormat(gpu: *const Context) !vk.VkSurfaceFormatKHR {
    var count: u32 = 0;
    try check(vk.vkGetPhysicalDeviceSurfaceFormatsKHR(gpu.physical_device, gpu.surface, &count, null), "vkGetPhysicalDeviceSurfaceFormatsKHR");
    if (count == 0) return fail("The Vulkan surface reports no usable image formats.");
    const formats = try gpu.host_allocator.alloc(vk.VkSurfaceFormatKHR, count);
    defer gpu.host_allocator.free(formats);
    try check(vk.vkGetPhysicalDeviceSurfaceFormatsKHR(gpu.physical_device, gpu.surface, &count, formats.ptr), "vkGetPhysicalDeviceSurfaceFormatsKHR");
    if (count == 0) return fail("The Vulkan surface reports no usable image formats.");
    // An sRGB attachment blends linear fragment values before encoding for display.
    for (formats[0..count]) |format| {
        if (format.colorSpace == vk.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR and support.isSrgb(format.format)) return format;
    }
    for (formats[0..count]) |format| {
        if (format.format == vk.VK_FORMAT_B8G8R8A8_UNORM and format.colorSpace == vk.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR) return format;
    }
    return formats[0];
}
