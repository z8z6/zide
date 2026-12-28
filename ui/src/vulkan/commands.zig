const vk = @import("bindings");
const Context = @import("context.zig");
const support = @import("support.zig");
const check = support.check;
const create = support.create;

const Commands = @This();

device: vk.VkDevice,
pool: vk.VkCommandPool,
buffer: vk.VkCommandBuffer,

pub fn init(gpu: *const Context) !Commands {
    const pool_info: vk.VkCommandPoolCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        .queueFamilyIndex = gpu.queue_family,
    };
    const pool = try create(vk.VkCommandPool, vk.vkCreateCommandPool, .{ gpu.device, &pool_info, null }, "vkCreateCommandPool");
    errdefer vk.vkDestroyCommandPool(gpu.device, pool, null);
    const allocation: vk.VkCommandBufferAllocateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = pool,
        .level = vk.VK_COMMAND_BUFFER_LEVEL_PRIMARY,
        .commandBufferCount = 1,
    };
    const buffer = try create(vk.VkCommandBuffer, vk.vkAllocateCommandBuffers, .{ gpu.device, &allocation }, "vkAllocateCommandBuffers");
    return .{ .device = gpu.device, .pool = pool, .buffer = buffer };
}

pub fn deinit(self: Commands) void {
    vk.vkDestroyCommandPool(self.device, self.pool, null);
}

// The caller waits for any previous submission before recording again.
pub fn begin(self: Commands) !vk.VkCommandBuffer {
    try check(vk.vkResetCommandPool(self.device, self.pool, 0), "vkResetCommandPool");
    const info: vk.VkCommandBufferBeginInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        .flags = vk.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    try check(vk.vkBeginCommandBuffer(self.buffer, &info), "vkBeginCommandBuffer");
    return self.buffer;
}

pub fn end(self: Commands) !void {
    try check(vk.vkEndCommandBuffer(self.buffer), "vkEndCommandBuffer");
}

pub fn submitAndWait(self: Commands, queue: vk.VkQueue) !void {
    try self.end();
    const submit: vk.VkSubmitInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .commandBufferCount = 1,
        .pCommandBuffers = &self.buffer,
    };
    try check(vk.vkQueueSubmit(queue, 1, &submit, null), "vkQueueSubmit (one-time commands)");
    try check(vk.vkQueueWaitIdle(queue), "vkQueueWaitIdle (one-time commands)");
}

pub const ImageState = struct {
    layout: vk.VkImageLayout,
    stage: vk.VkPipelineStageFlags,
    access: vk.VkAccessFlags = 0,
};

pub const color_attachment: ImageState = .{
    .layout = vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
    .stage = vk.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
    .access = vk.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
};

pub const fragment_sampled: ImageState = .{
    .layout = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
    .stage = vk.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
    .access = vk.VK_ACCESS_SHADER_READ_BIT,
};

pub const unused_image: ImageState = .{
    .layout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
    .stage = vk.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
};

pub fn beginColorPass(buffer: vk.VkCommandBuffer, view: vk.VkImageView, extent: vk.VkExtent2D, clear: [4]f32) void {
    colorPass(buffer, view, extent, clear);
}

pub fn resumeColorPass(buffer: vk.VkCommandBuffer, view: vk.VkImageView, extent: vk.VkExtent2D) void {
    colorPass(buffer, view, extent, null);
}

fn colorPass(buffer: vk.VkCommandBuffer, view: vk.VkImageView, extent: vk.VkExtent2D, clear: ?[4]f32) void {
    const attachment: vk.VkRenderingAttachmentInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
        .imageView = view,
        .imageLayout = color_attachment.layout,
        .loadOp = if (clear == null) vk.VK_ATTACHMENT_LOAD_OP_LOAD else vk.VK_ATTACHMENT_LOAD_OP_CLEAR,
        .storeOp = vk.VK_ATTACHMENT_STORE_OP_STORE,
        .clearValue = .{ .color = .{ .float32 = clear orelse @splat(0) } },
    };
    const rendering: vk.VkRenderingInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_RENDERING_INFO,
        .renderArea = .{ .extent = extent },
        .layerCount = 1,
        .colorAttachmentCount = 1,
        .pColorAttachments = &attachment,
    };
    vk.vkCmdBeginRendering(buffer, &rendering);
    setViewport(buffer, 0, 0, extent.width, extent.height);
    vk.vkCmdSetScissor(buffer, 0, 1, &rendering.renderArea);
}

pub fn transitionImage(
    buffer: vk.VkCommandBuffer,
    image: vk.VkImage,
    range: vk.VkImageSubresourceRange,
    from: ImageState,
    to: ImageState,
) void {
    const barrier: vk.VkImageMemoryBarrier = .{
        .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .srcAccessMask = from.access,
        .dstAccessMask = to.access,
        .oldLayout = from.layout,
        .newLayout = to.layout,
        .srcQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = vk.VK_QUEUE_FAMILY_IGNORED,
        .image = image,
        .subresourceRange = range,
    };
    vk.vkCmdPipelineBarrier(buffer, from.stage, to.stage, 0, 0, null, 0, null, 1, &barrier);
}

pub fn setViewport(buffer: vk.VkCommandBuffer, x: f32, y: f32, width: u32, height: u32) void {
    const viewport: vk.VkViewport = .{
        .x = x,
        .y = y,
        .width = @floatFromInt(width),
        .height = @floatFromInt(height),
        .maxDepth = 1,
    };
    vk.vkCmdSetViewport(buffer, 0, 1, &viewport);
}
