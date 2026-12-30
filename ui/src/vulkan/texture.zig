const std = @import("std");
const vk = @import("bindings");
const Context = @import("context.zig");
const Buffer = @import("buffer.zig");
const Commands = @import("commands.zig");
const Image = @import("image.zig");
const support = @import("support.zig");

const Texture = @This();
const sampled_layout = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

pub const Format = enum(vk.VkFormat) {
    r8_unorm = vk.VK_FORMAT_R8_UNORM,
    rgba8_unorm = vk.VK_FORMAT_R8G8B8A8_UNORM,
    rgba8_srgb = vk.VK_FORMAT_R8G8B8A8_SRGB,

    fn bytesPerPixel(self: Format) usize {
        return switch (self) {
            .r8_unorm => 1,
            .rgba8_unorm, .rgba8_srgb => 4,
        };
    }
};

pub const Filter = enum(vk.VkFilter) {
    nearest = vk.VK_FILTER_NEAREST,
    linear = vk.VK_FILTER_LINEAR,
};

pub const AddressMode = enum(vk.VkSamplerAddressMode) {
    clamp_to_edge = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
    repeat = vk.VK_SAMPLER_ADDRESS_MODE_REPEAT,
};

pub const Options = struct {
    width: u32,
    height: u32,
    format: Format,
    filter: Filter = .nearest,
    address_mode: AddressMode = .clamp_to_edge,
};

extent: vk.VkExtent2D,
image: Image,
view: vk.VkImageView,
sampler: vk.VkSampler,

/// Uploads tightly packed rows to a single-level 2D texture and waits for the upload.
/// The caller must serialize access to gpu.queue during this call.
pub fn init(gpu: *const Context, options: Options, pixels: []const u8) !Texture {
    const pixel_count = std.math.mul(usize, options.width, options.height) catch return error.InvalidTextureSize;
    const byte_count = std.math.mul(usize, pixel_count, options.format.bytesPerPixel()) catch return error.InvalidTextureSize;
    if (byte_count == 0 or pixels.len != byte_count) return error.InvalidTextureSize;
    const texture = try initUndefined(gpu, options);
    errdefer texture.deinit();
    try texture.upload(gpu, pixels);
    return texture;
}

/// The first recorded upload must initialize the image before sampling.
pub fn initUndefined(gpu: *const Context, options: Options) !Texture {
    if (options.width == 0 or options.height == 0) return error.InvalidTextureSize;
    const format = @backingInt(options.format);
    const usage = vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT | vk.VK_IMAGE_USAGE_SAMPLED_BIT;
    var image_properties: vk.VkImageFormatProperties = undefined;
    const format_result = vk.vkGetPhysicalDeviceImageFormatProperties(
        gpu.physical_device,
        format,
        vk.VK_IMAGE_TYPE_2D,
        vk.VK_IMAGE_TILING_OPTIMAL,
        usage,
        0,
        &image_properties,
    );
    if (format_result == vk.VK_ERROR_FORMAT_NOT_SUPPORTED) return error.UnsupportedTextureFormat;
    try support.check(format_result, "vkGetPhysicalDeviceImageFormatProperties");
    if (options.width > image_properties.maxExtent.width or options.height > image_properties.maxExtent.height) {
        return error.InvalidTextureSize;
    }

    if (options.filter == .linear) {
        var properties: vk.VkFormatProperties = undefined;
        vk.vkGetPhysicalDeviceFormatProperties(gpu.physical_device, format, &properties);
        if (properties.optimalTilingFeatures & vk.VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT == 0) {
            return error.UnsupportedTextureFilter;
        }
    }

    const extent: vk.VkExtent3D = .{ .width = options.width, .height = options.height, .depth = 1 };
    const image = try Image.init(gpu, .{
        .format = format,
        .extent = extent,
        .usage = usage,
    });
    errdefer image.deinit();

    const device = gpu.device;
    const view = try Image.createView(device, image.handle, .{ .format = format, .range = support.color_range });
    errdefer vk.vkDestroyImageView(device, view, null);

    const filter = @backingInt(options.filter);
    const address_mode = @backingInt(options.address_mode);
    const sampler_info: vk.VkSamplerCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
        .magFilter = filter,
        .minFilter = filter,
        .mipmapMode = vk.VK_SAMPLER_MIPMAP_MODE_NEAREST,
        .addressModeU = address_mode,
        .addressModeV = address_mode,
        .addressModeW = address_mode,
    };
    const sampler = try support.create(vk.VkSampler, vk.vkCreateSampler, .{ device, &sampler_info, null }, "vkCreateSampler");
    errdefer vk.vkDestroySampler(device, sampler, null);

    return .{
        .extent = .{ .width = options.width, .height = options.height },
        .image = image,
        .view = view,
        .sampler = sampler,
    };
}

/// The caller waits for submitted commands that use this texture before destroying it.
pub fn deinit(self: Texture) void {
    vk.vkDestroySampler(self.image.device, self.sampler, null);
    vk.vkDestroyImageView(self.image.device, self.view, null);
    self.image.deinit();
}

pub fn descriptorInfo(self: Texture) vk.VkDescriptorImageInfo {
    return .{ .sampler = self.sampler, .imageView = self.view, .imageLayout = sampled_layout };
}

fn upload(self: Texture, gpu: *const Context, pixels: []const u8) !void {
    const staging = try Buffer.init(gpu, .{
        .size = pixels.len,
        .usage = vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
        .memory_properties = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT,
    });
    defer staging.deinit();
    try staging.write(0, pixels);

    const commands = try Commands.init(gpu);
    defer commands.deinit();
    const buffer = try commands.begin();
    self.recordUpload(buffer, staging.handle, &.{.{
        .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
        .imageExtent = .{ .width = self.extent.width, .height = self.extent.height, .depth = 1 },
    }}, .replace);
    try commands.submitAndWait(gpu.queue);
}

/// The source buffer must outlive GPU execution. Patches preserve previously
/// uploaded texels. A sparse first upload needs a cleared background.
pub fn recordUpload(self: Texture, buffer: vk.VkCommandBuffer, source: vk.VkBuffer, copies: []const vk.VkBufferImageCopy, mode: enum { replace, clear, patch }) void {
    std.debug.assert(copies.len > 0);
    const image = self.image.handle;
    const transfer_dst: Commands.ImageState = .{
        .layout = vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
        .stage = vk.VK_PIPELINE_STAGE_TRANSFER_BIT,
        .access = vk.VK_ACCESS_TRANSFER_WRITE_BIT,
    };
    const sampled: Commands.ImageState = .{
        .layout = sampled_layout,
        .stage = vk.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
        .access = vk.VK_ACCESS_SHADER_READ_BIT,
    };
    Commands.transitionImage(buffer, image, support.color_range, if (mode == .patch) sampled else Commands.unused_image, transfer_dst);
    if (mode == .clear) {
        const zero: vk.VkClearColorValue = .{ .float32 = @splat(0) };
        vk.vkCmdClearColorImage(buffer, image, transfer_dst.layout, &zero, 1, &support.color_range);
        Commands.transitionImage(buffer, image, support.color_range, transfer_dst, transfer_dst);
    }
    vk.vkCmdCopyBufferToImage(buffer, source, image, transfer_dst.layout, @intCast(copies.len), copies.ptr);
    Commands.transitionImage(buffer, image, support.color_range, transfer_dst, sampled);
}
