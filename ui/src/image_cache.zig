//! Per-renderer GPU images. No frame retains a pointer to the host's pixels.
//! prepare() runs after the previous presenter's fence and before recording.
const Vulkan = @import("vulkan");
const vk = Vulkan.api;
const UI = @import("zide_ui");
const Post = @import("post_process.zig");
const Paint = @import("shaders/parameters.zig").Picture;
const code align(@alignOf(u32)) = @embedFile("image.spv").*;
const Cache = @This();
const capacity = 96;
const budget = 128 * 1024 * 1024;
const Entry = struct {
    id: u64,
    texture: Vulkan.Texture,
    bytes: usize,
    age: u8 = 0,
};

pass: @import("sampled_pass.zig").SampledPass(Paint, capacity),
entries: [capacity]?Entry = @splat(null),
bytes: usize = 0,

pub fn init(post: *const Post) !Cache {
    return .{ .pass = try .init(post, &code) };
}

pub fn deinit(self: *Cache) void {
    self.pass.deinit();
    for (self.entries) |slot| if (slot) |e| e.texture.deinit();
}

fn find(self: *const Cache, id: u64) ?usize {
    for (&self.entries, 0..) |*slot, i| if (slot.*) |*e| {
        if (e.id == id) return i;
    };
    return null;
}

fn evict(self: *Cache, i: usize) void {
    const entry = self.entries[i].?;
    self.bytes -= entry.bytes;
    entry.texture.deinit();
    self.entries[i] = null;
}

fn reserve(self: *Cache, bytes: usize) ?usize {
    while (true) {
        var oldest: ?usize = null;
        var free: ?usize = null;
        for (&self.entries, 0..) |*slot, i| {
            if (slot.*) |*e| {
                if (e.age != 0 and (oldest == null or e.age > self.entries[oldest.?].?.age)) oldest = i;
            } else if (free == null) free = i;
        }
        // Never reclaim a descriptor referenced by another draw in this frame.
        if (oldest == null or (free != null and self.bytes + bytes <= budget)) return free;
        self.evict(oldest.?);
    }
}

pub fn prepare(self: *Cache, post: *const Post, list: []const UI.Draw.Command) !void {
    for (&self.entries) |*slot| if (slot.*) |*e| {
        e.age +|= 1;
    };
    for (list) |item| if (item.paint == .image) {
        if (self.find(item.paint.image.source.id)) |i| self.entries[i].?.age = 0;
    };
    for (&self.entries, 0..) |*slot, i| if (slot.*) |*e| {
        if (e.age > 8) self.evict(i);
    };
    for (list) |item| {
        if (item.paint != .image) continue;
        const image = item.paint.image.source;
        if (self.find(image.id) != null) continue;
        const i = self.reserve(image.pixels.len) orelse continue;
        const texture = try Vulkan.Texture.init(post.gpu, .{
            .width = image.width,
            .height = image.height,
            .format = .rgba8_srgb,
            .filter = .linear,
        }, image.pixels);
        Vulkan.descriptors.writeSampledImage(post.gpu.device, self.pass.sets[i], texture.descriptorInfo());
        self.entries[i] = .{ .id = image.id, .texture = texture, .bytes = image.pixels.len };
        self.bytes += image.pixels.len;
    }
}

pub fn draw(self: *const Cache, buffer: vk.VkCommandBuffer, extent: vk.VkExtent2D, scale: f32, item: UI.Draw.Command, clip: vk.VkRect2D) usize {
    const picture = item.paint.image;
    const i = self.find(picture.source.id) orelse return 0;
    const rect = item.bounds;
    const dx = 2 * scale / @as(f32, @floatFromInt(extent.width));
    const dy = 2 * scale / @as(f32, @floatFromInt(extent.height));
    return self.pass.draw(buffer, extent, clip, i, .{
        .bounds = .{ rect.x * dx - 1, rect.y * dy - 1, rect.width * dx, rect.height * dy },
        .style = .{ rect.width / 9, rect.height / 9, @floatFromInt(@backingInt(picture.options.checker)), @min(1, picture.options.opacity) },
    });
}
