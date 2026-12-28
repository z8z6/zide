const vk = @import("bindings");
const Context = @import("context.zig");
const Image = @import("image.zig");
const support = @import("support.zig");

const RenderTarget = @This();

image: Image,
view: vk.VkImageView,
extent: vk.VkExtent2D,

/// Creates a color attachment that can be sampled by a subsequent pass.
pub fn init(gpu: *const Context, extent: vk.VkExtent2D, format: vk.VkFormat) !RenderTarget {
    const image = try Image.init(gpu, .{
        .format = format,
        .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
        .usage = vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_SAMPLED_BIT,
    });
    errdefer image.deinit();
    const view = try Image.createView(gpu.device, image.handle, .{ .format = format, .range = support.color_range });
    return .{ .image = image, .view = view, .extent = extent };
}

pub fn deinit(self: RenderTarget) void {
    vk.vkDestroyImageView(self.image.device, self.view, null);
    self.image.deinit();
}
