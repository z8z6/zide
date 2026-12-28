const vk = @import("bindings");
const Context = @import("context.zig");
const memory = @import("memory.zig");
const support = @import("support.zig");

const Image = @This();

pub const Options = struct {
    extent: vk.VkExtent3D,
    format: vk.VkFormat,
    usage: vk.VkImageUsageFlags,
    image_type: vk.VkImageType = vk.VK_IMAGE_TYPE_2D,
    mip_levels: u32 = 1,
    array_layers: u32 = 1,
    samples: vk.VkSampleCountFlagBits = vk.VK_SAMPLE_COUNT_1_BIT,
    tiling: vk.VkImageTiling = vk.VK_IMAGE_TILING_OPTIMAL,
    memory_properties: vk.VkMemoryPropertyFlags = vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
};

pub const ViewOptions = struct {
    format: vk.VkFormat,
    range: vk.VkImageSubresourceRange,
    view_type: vk.VkImageViewType = vk.VK_IMAGE_VIEW_TYPE_2D,
    components: vk.VkComponentMapping = .{},
};

device: vk.VkDevice,
handle: vk.VkImage,
allocation: vk.VkDeviceMemory,

pub fn init(gpu: *const Context, options: Options) !Image {
    const device = gpu.device;
    const info: vk.VkImageCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .imageType = options.image_type,
        .format = options.format,
        .extent = options.extent,
        .mipLevels = options.mip_levels,
        .arrayLayers = options.array_layers,
        .samples = options.samples,
        .tiling = options.tiling,
        .usage = options.usage,
        .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
        .initialLayout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
    };
    const handle = try support.create(vk.VkImage, vk.vkCreateImage, .{ device, &info, null }, "vkCreateImage");
    errdefer vk.vkDestroyImage(device, handle, null);

    var requirements: vk.VkMemoryRequirements = undefined;
    vk.vkGetImageMemoryRequirements(device, handle, &requirements);
    const allocation = try memory.allocate(gpu, requirements, options.memory_properties);
    errdefer vk.vkFreeMemory(device, allocation.handle, null);
    try support.check(vk.vkBindImageMemory(device, handle, allocation.handle, 0), "vkBindImageMemory");
    return .{ .device = device, .handle = handle, .allocation = allocation.handle };
}

pub fn deinit(self: Image) void {
    vk.vkDestroyImage(self.device, self.handle, null);
    vk.vkFreeMemory(self.device, self.allocation, null);
}

/// Accepts owned or borrowed images. The caller owns the returned view.
pub fn createView(device: vk.VkDevice, image: vk.VkImage, options: ViewOptions) !vk.VkImageView {
    const info: vk.VkImageViewCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
        .image = image,
        .viewType = options.view_type,
        .format = options.format,
        .components = options.components,
        .subresourceRange = options.range,
    };
    return support.create(vk.VkImageView, vk.vkCreateImageView, .{ device, &info, null }, "vkCreateImageView");
}
