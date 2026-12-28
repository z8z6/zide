//! Replay the final composite into a private transfer image. The swapchain and
//! all other windows remain untouched. Pixels match the native presentation format.
const std = @import("std");
const Vulkan = @import("vulkan");
const Renderer = @import("renderer.zig");
const vk = Vulkan.api;
const Cmd = Vulkan.Commands;
pub fn save(io: std.Io, a: std.mem.Allocator, renderer: *Renderer, path: []const u8) !void {
    const gpu = renderer.gpu;
    try gpu.waitIdle();
    const extent = (renderer.post.target orelse return error.MissingFrame).extent;
    const format = renderer.presenter.format();
    const swap = switch (format) {
        vk.VK_FORMAT_B8G8R8A8_UNORM, vk.VK_FORMAT_B8G8R8A8_SRGB => false,
        vk.VK_FORMAT_R8G8B8A8_UNORM, vk.VK_FORMAT_R8G8B8A8_SRGB => true,
        else => return error.UnsupportedCaptureFormat,
    };
    const size = extent.width * extent.height * 4;
    const image = try Vulkan.Image.init(gpu, .{
        .format = format,
        .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
        .usage = vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
    });
    defer image.deinit();
    const view = try Vulkan.Image.createView(gpu.device, image.handle, .{ .format = format, .range = Vulkan.color_range });
    defer vk.vkDestroyImageView(gpu.device, view, null);
    const pixels = try Vulkan.Buffer.init(gpu, .{ .size = size, .usage = vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT, .memory_properties = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT });
    defer pixels.deinit();
    const cmd = try Cmd.init(gpu);
    defer cmd.deinit();
    const buf = try cmd.begin();
    Cmd.transitionImage(buf, image.handle, Vulkan.color_range, Cmd.unused_image, Cmd.color_attachment);
    renderer.post.record(.{ .buffer = buf, .view = view, .extent = extent });
    Cmd.transitionImage(buf, image.handle, Vulkan.color_range, Cmd.color_attachment, .{ .layout = vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, .stage = vk.VK_PIPELINE_STAGE_TRANSFER_BIT, .access = vk.VK_ACCESS_TRANSFER_READ_BIT });
    const region: vk.VkBufferImageCopy = .{ .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 }, .imageExtent = .{ .width = extent.width, .height = extent.height, .depth = 1 } };
    vk.vkCmdCopyImageToBuffer(buf, image.handle, vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, pixels.handle, 1, &region);
    try cmd.submitAndWait(gpu.queue);
    var data: ?*anyopaque = null;
    try Vulkan.check(vk.vkMapMemory(gpu.device, pixels.allocation.handle, 0, vk.VK_WHOLE_SIZE, 0, &data), "capture");
    defer vk.vkUnmapMemory(gpu.device, pixels.allocation.handle);
    const bytes = @as([*]const u8, @ptrCast(data.?))[0..size];
    var header: [54]u8 = @splat(0);
    @memcpy(header[0..2], "BM");
    const put = std.mem.writeInt;
    put(u32, header[2..6], 54 + size, .little);
    put(u32, header[10..14], 54, .little);
    put(u32, header[14..18], 40, .little);
    put(u32, header[18..22], extent.width, .little);
    put(i32, header[22..26], -@as(i32, @intCast(extent.height)), .little);
    put(u16, header[26..28], 1, .little);
    put(u16, header[28..30], 32, .little);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, &header);
    if (swap) {
        const converted = try a.dupe(u8, bytes);
        defer a.free(converted);
        var i: usize = 0;
        while (i < size) : (i += 4) std.mem.swap(u8, &converted[i], &converted[i + 2]);
        try file.writeStreamingAll(io, converted);
    } else try file.writeStreamingAll(io, bytes);
}
