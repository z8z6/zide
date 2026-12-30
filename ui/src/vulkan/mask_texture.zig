const std = @import("std");
const vk = @import("bindings");
const Context = @import("context.zig");
const Texture = @import("texture.zig");
const descriptors = @import("descriptors.zig");

const MaskTexture = @This();

pub const binding = descriptors.sampled_image;

/// Only new R8 rectangles need CPU storage. Their copies share the vertex
/// stream, after the instance bytes, and execute before the first draw.
pub const Updates = struct {
    pixels: std.ArrayList(u8) = .empty,
    copies: std.ArrayList(vk.VkBufferImageCopy) = .empty,
    clear_first: bool = true,

    pub fn deinit(self: *Updates, a: std.mem.Allocator) void {
        self.pixels.deinit(a);
        self.copies.deinit(a);
    }

    pub fn reset(self: *Updates) void {
        self.pixels.clearRetainingCapacity();
        self.copies.clearRetainingCapacity();
        self.clear_first = true;
    }

    pub fn add(self: *Updates, a: std.mem.Allocator, x: u32, y: u32, width: u32, height: u32, bytes: []const u8) !void {
        std.debug.assert(bytes.len == @as(usize, width) * height);
        if (bytes.len == 0) return;
        const offset = std.mem.alignForward(usize, self.pixels.items.len, 4);
        try self.copies.ensureUnusedCapacity(a, 1);
        const previous = self.pixels.items.len;
        try self.pixels.resize(a, offset + bytes.len);
        @memset(self.pixels.items[previous..offset], 0);
        @memcpy(self.pixels.items[offset..], bytes);
        self.copies.appendAssumeCapacity(.{
            .bufferOffset = offset,
            .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
            .imageOffset = .{ .x = @intCast(x), .y = @intCast(y) },
            .imageExtent = .{ .width = width, .height = height, .depth = 1 },
        });
    }

    pub fn record(self: *Updates, a: std.mem.Allocator, atlas: MaskTexture, cmd: vk.VkCommandBuffer, stream: @import("buffer.zig"), offset: usize) !void {
        if (self.copies.items.len == 0) return;
        std.debug.assert(offset % 4 == 0);
        try stream.write(offset, self.pixels.items);
        for (self.copies.items) |*copy| copy.bufferOffset += offset;
        atlas.texture.recordUpload(cmd, stream.handle, self.copies.items, if (self.clear_first) .clear else .patch);
        self.clear_first = false;
        self.copies.clearRetainingCapacity();
        // Do not retain an entire atlas after a single unusually large frame.
        if (self.pixels.capacity > 512 * 1024) self.pixels.clearAndFree(a) else self.pixels.clearRetainingCapacity();
    }
};

texture: Texture,
descriptor_layout: vk.VkDescriptorSetLayout,
descriptor_pool: descriptors.Pool,
descriptor: vk.VkDescriptorSet,

pub fn init(gpu: *const Context, width: u32, height: u32, pixels: []const u8) !MaskTexture {
    const texture = try Texture.init(gpu, .{ .width = width, .height = height, .format = .r8_unorm }, pixels);
    return bind(gpu, texture);
}

pub fn initUndefined(gpu: *const Context, width: u32, height: u32) !MaskTexture {
    const texture = try Texture.initUndefined(gpu, .{ .width = width, .height = height, .format = .r8_unorm });
    return bind(gpu, texture);
}

fn bind(gpu: *const Context, texture: Texture) !MaskTexture {
    errdefer texture.deinit();

    const device = gpu.device;
    const layout = try descriptors.createLayout(device, &.{binding});
    errdefer vk.vkDestroyDescriptorSetLayout(device, layout, null);
    const pool = try descriptors.Pool.initSampledImages(device, 1);
    errdefer pool.deinit();
    const descriptor = try pool.allocate(layout);
    descriptors.writeSampledImage(device, descriptor, texture.descriptorInfo());

    return .{ .texture = texture, .descriptor_layout = layout, .descriptor_pool = pool, .descriptor = descriptor };
}

pub fn deinit(self: MaskTexture) void {
    self.descriptor_pool.deinit();
    vk.vkDestroyDescriptorSetLayout(self.descriptor_pool.device, self.descriptor_layout, null);
    self.texture.deinit();
}

test "atlas patches align odd widths, own pixels and drop stale copies on reset" {
    const t = std.testing;
    var updates: Updates = .{};
    defer updates.deinit(t.allocator);
    var glyph = [_]u8{ 70, 80, 90 };
    try updates.add(t.allocator, 8, 11, 3, 1, &glyph);
    glyph[1] = 0;
    try updates.add(t.allocator, 14, 11, 1, 2, &.{ 30, 40 });
    try t.expectEqualSlices(u8, &.{ 70, 80, 90, 0, 30, 40 }, updates.pixels.items);
    try t.expectEqual(4, updates.copies.items[1].bufferOffset);
    try t.expectEqual(14, updates.copies.items[1].imageOffset.x);
    try t.expectEqual(2, updates.copies.items[1].imageExtent.height);
    updates.clear_first = false;
    updates.reset();
    try t.expect(updates.clear_first);
    try t.expectEqual(0, updates.copies.items.len);
    try t.expectEqual(0, updates.pixels.items.len);
}
