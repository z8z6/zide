const std = @import("std");
const vk = @import("bindings");
const Context = @import("context.zig");
const Commands = @import("commands.zig");
const Swapchain = @import("swapchain.zig");
const support = @import("support.zig");
const check = support.check;
const create = support.create;

const Presenter = @This();
const color_attachment = Commands.color_attachment;
const forever = std.math.maxInt(u64);

const State = union(enum) {
    idle,
    recording: struct { index: u32, suboptimal: bool },
    failed,
};

gpu: *const Context,
commands: Commands,
swapchain: Swapchain = .{},
image_ready: vk.VkSemaphore = null,
frame_done: vk.VkFence = null,
client_size: vk.VkExtent2D = .{},
needs_rebuild: bool = true,
state: State = .idle,

pub fn init(gpu: *const Context) !Presenter {
    var self: Presenter = .{ .gpu = gpu, .commands = try Commands.init(gpu) };
    errdefer self.deinit();
    const semaphore: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
    self.image_ready = try create(vk.VkSemaphore, vk.vkCreateSemaphore, .{ gpu.device, &semaphore, null }, "vkCreateSemaphore (image ready)");
    const fence: vk.VkFenceCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,
        .flags = vk.VK_FENCE_CREATE_SIGNALED_BIT,
    };
    self.frame_done = try create(vk.VkFence, vk.vkCreateFence, .{ gpu.device, &fence, null }, "vkCreateFence");
    return self;
}

pub fn deinit(self: *Presenter) void {
    const device = self.gpu.device;
    _ = vk.vkDeviceWaitIdle(device);
    self.swapchain.deinit(device);
    vk.vkDestroyFence(device, self.frame_done, null);
    vk.vkDestroySemaphore(device, self.image_ready, null);
    self.commands.deinit();
}

pub fn prepare(self: *Presenter, width: u32, height: u32) !bool {
    if (self.state != .idle) return error.InvalidFrameState;
    if (width == 0 or height == 0) return false;
    if (!self.needs_rebuild and self.client_size.width == width and self.client_size.height == height) return true;

    self.needs_rebuild = true;
    if (!try self.swapchain.rebuild(self.gpu, width, height)) return false;
    self.client_size = .{ .width = width, .height = height };
    self.needs_rebuild = false;
    return true;
}

pub fn format(self: *const Presenter) vk.VkFormat {
    return self.swapchain.format;
}

pub const Frame = struct {
    buffer: vk.VkCommandBuffer,
    view: vk.VkImageView,
    extent: vk.VkExtent2D,
};

// A null result asks the caller for another redraw after the surface changes.
pub fn acquire(self: *Presenter) !?Frame {
    if (self.state != .idle or self.needs_rebuild) return error.InvalidFrameState;
    const device = self.gpu.device;
    self.state = .failed;
    try check(vk.vkWaitForFences(device, 1, &self.frame_done, vk.VK_TRUE, forever), "vkWaitForFences");

    var index: u32 = undefined;
    const result = vk.vkAcquireNextImageKHR(device, self.swapchain.handle, forever, self.image_ready, null, &index);
    if (result == vk.VK_ERROR_OUT_OF_DATE_KHR) {
        self.needs_rebuild = true;
        self.state = .idle;
        return null;
    }
    if (result != vk.VK_SUBOPTIMAL_KHR) try check(result, "vkAcquireNextImageKHR");

    const buffer = try self.commands.begin();
    const image = self.swapchain.images[index];
    Commands.transitionImage(buffer, image.handle, support.color_range, .{
        .layout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
        .stage = color_attachment.stage,
    }, color_attachment);
    self.state = .{ .recording = .{ .index = index, .suboptimal = result == vk.VK_SUBOPTIMAL_KHR } };
    return .{ .buffer = buffer, .view = image.view, .extent = self.swapchain.extent };
}

// Submits the recorded passes and returns true if the caller should request a redraw.
pub fn present(self: *Presenter) !bool {
    const pending = switch (self.state) {
        .recording => |frame| frame,
        else => return error.InvalidFrameState,
    };
    self.state = .failed;
    const image = self.swapchain.images[pending.index];
    const buffer = self.commands.buffer;
    Commands.transitionImage(buffer, image.handle, support.color_range, color_attachment, .{
        .layout = vk.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
        .stage = vk.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,
    });
    try self.commands.end();

    const wait_stage: vk.VkPipelineStageFlags = color_attachment.stage;
    const submit: vk.VkSubmitInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO,
        .waitSemaphoreCount = 1,
        .pWaitSemaphores = &self.image_ready,
        .pWaitDstStageMask = &wait_stage,
        .commandBufferCount = 1,
        .pCommandBuffers = &buffer,
        .signalSemaphoreCount = 1,
        .pSignalSemaphores = &image.present_ready,
    };
    try check(vk.vkResetFences(self.gpu.device, 1, &self.frame_done), "vkResetFences");
    try check(vk.vkQueueSubmit(self.gpu.queue, 1, &submit, self.frame_done), "vkQueueSubmit (presenter)");
    const info: vk.VkPresentInfoKHR = .{
        .sType = vk.VK_STRUCTURE_TYPE_PRESENT_INFO_KHR,
        .waitSemaphoreCount = 1,
        .pWaitSemaphores = &image.present_ready,
        .swapchainCount = 1,
        .pSwapchains = &self.swapchain.handle,
        .pImageIndices = &pending.index,
    };
    const result = vk.vkQueuePresentKHR(self.gpu.queue, &info);
    if (result != vk.VK_ERROR_OUT_OF_DATE_KHR and result != vk.VK_SUBOPTIMAL_KHR) try check(result, "vkQueuePresentKHR");
    self.needs_rebuild = pending.suboptimal or result != vk.VK_SUCCESS;
    self.state = .idle;
    return result == vk.VK_ERROR_OUT_OF_DATE_KHR;
}
