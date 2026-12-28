const Vulkan = @import("vulkan");
const vk = Vulkan.api;

const PostProcess = @This();
const Backdrop = @import("backdrop.zig");
const code align(@alignOf(u32)) = @embedFile("composite.spv").*;
const blur_code align(@alignOf(u32)) = @embedFile("blur.spv").*;
const binding = Vulkan.descriptors.sampled_image;

pub const Settings = struct {
    exposure: f32 = 1,
    vignette: f32 = 0.02,
};

const Blur = @import("shaders/parameters.zig").Blur;
const Paint = @import("shaders/parameters.zig").Composite;
const range: vk.VkPushConstantRange = .{
    .stageFlags = vk.VK_SHADER_STAGE_FRAGMENT_BIT,
    .size = @sizeOf(Paint),
};
const blur_range: vk.VkPushConstantRange = .{
    .stageFlags = vk.VK_SHADER_STAGE_FRAGMENT_BIT,
    .size = @sizeOf(Blur),
};

gpu: *const Vulkan.Context,
color_format: vk.VkFormat,
layout: vk.VkDescriptorSetLayout,
pool: Vulkan.descriptors.Pool,
descriptor: vk.VkDescriptorSet,
blur_descriptor: vk.VkDescriptorSet,
blur_target: ?Vulkan.RenderTarget = null,
backdrop: ?Backdrop = null,
blur_pipeline: Vulkan.Pipeline,
sampler: vk.VkSampler,
target: ?Vulkan.RenderTarget = null,
pipeline: ?Vulkan.Pipeline = null,
output_format: vk.VkFormat = vk.VK_FORMAT_UNDEFINED,
settings: Settings = .{},

pub fn init(gpu: *const Vulkan.Context) !PostProcess {
    const color_format = try selectColorFormat(gpu);
    const device = gpu.device;
    const layout = try Vulkan.descriptors.createLayout(device, &.{binding});
    errdefer vk.vkDestroyDescriptorSetLayout(device, layout, null);
    const pool = try Vulkan.descriptors.Pool.initSampledImages(device, 2);
    errdefer pool.deinit();
    const descriptor = try pool.allocate(layout);
    const blur_descriptor = try pool.allocate(layout);
    const blur_pipeline = try Vulkan.Pipeline.init(device, .{
        .format = color_format,
        .code = &blur_code,
        .descriptor_layouts = &.{layout},
        .push_constants = &.{blur_range},
    });
    errdefer blur_pipeline.deinit();
    const info: vk.VkSamplerCreateInfo = .{
        .sType = vk.VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
        .magFilter = vk.VK_FILTER_LINEAR,
        .minFilter = vk.VK_FILTER_LINEAR,
        .mipmapMode = vk.VK_SAMPLER_MIPMAP_MODE_NEAREST,
        .addressModeU = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        .addressModeV = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        .addressModeW = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
    };
    const sampler = try Vulkan.create(vk.VkSampler, vk.vkCreateSampler, .{ device, &info, null }, "vkCreateSampler (composite)");
    return .{
        .gpu = gpu,
        .color_format = color_format,
        .layout = layout,
        .pool = pool,
        .descriptor = descriptor,
        .blur_descriptor = blur_descriptor,
        .blur_pipeline = blur_pipeline,
        .sampler = sampler,
    };
}

/// The caller waits for rendering to finish before deinitializing the compositor.
pub fn deinit(self: PostProcess) void {
    if (self.backdrop) |backdrop| backdrop.deinit();
    if (self.pipeline) |pipeline| pipeline.deinit();
    self.blur_pipeline.deinit();
    self.pool.deinit();
    if (self.target) |target| target.deinit();
    if (self.blur_target) |target| target.deinit();
    vk.vkDestroySampler(self.gpu.device, self.sampler, null);
    vk.vkDestroyDescriptorSetLayout(self.gpu.device, self.layout, null);
}

pub fn prepare(self: *PostProcess, extent: vk.VkExtent2D, output_format: vk.VkFormat) !void {
    const format_changed = self.output_format != output_format;
    const extent_changed = if (self.target) |target|
        target.extent.width != extent.width or target.extent.height != extent.height
    else
        true;
    if (!format_changed and !extent_changed) return;

    const new_pipeline = if (format_changed) try Vulkan.Pipeline.init(self.gpu.device, .{
        .format = output_format,
        .code = &code,
        .descriptor_layouts = &.{self.layout},
        .push_constants = &.{range},
    }) else null;
    errdefer if (new_pipeline) |pipeline| pipeline.deinit();
    if (extent_changed) {
        const target = try Vulkan.RenderTarget.init(self.gpu, extent, self.color_format);
        errdefer target.deinit();
        if (self.target != null) try self.gpu.waitIdle();
        self.updateDescriptor(self.descriptor, target);
        if (self.target) |previous| previous.deinit();
        self.target = target;
        if (self.blur_target) |old| old.deinit();
        self.blur_target = null;
        if (self.backdrop) |backdrop| backdrop.deinit();
        self.backdrop = null;
    } else if (format_changed) {
        try self.gpu.waitIdle();
    }
    if (new_pipeline) |pipeline| {
        if (self.pipeline) |previous| previous.deinit();
        self.pipeline = pipeline;
        self.output_format = output_format;
    }
}

pub fn prepareBlur(self: *PostProcess) !void {
    if (self.blur_target != null) return;
    const extent = self.target.?.extent;
    const half = vk.VkExtent2D{ .width = (extent.width + 1) / 2, .height = (extent.height + 1) / 2 };
    self.blur_target = try Vulkan.RenderTarget.init(self.gpu, half, self.color_format);
    self.updateDescriptor(self.blur_descriptor, self.blur_target.?);
}

pub fn blurPass(self: *const PostProcess, buffer: vk.VkCommandBuffer, source: vk.VkDescriptorSet, dest: Vulkan.RenderTarget, offset: [2]f32) void {
    const pipeline = self.blur_pipeline;
    Vulkan.Commands.beginColorPass(buffer, dest.view, dest.extent, .{ 0, 0, 0, 1 });
    vk.vkCmdBindPipeline(buffer, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline.handle);
    vk.vkCmdBindDescriptorSets(buffer, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline.layout, 0, 1, &source, 0, null);
    const paint = Blur{ .offset = offset };
    vk.vkCmdPushConstants(buffer, pipeline.layout, blur_range.stageFlags, 0, blur_range.size, &paint);
    vk.vkCmdDraw(buffer, 6, 1, 0, 0);
}

/// Defocus the rendered workspace, then leave the second pass open so the
/// dialog and its text are composited at full resolution.
pub fn blurWorkspace(self: *const PostProcess, buffer: vk.VkCommandBuffer, pixels: f32) void {
    const target = self.target.?;
    const scratch = self.blur_target.?;
    const cmd = Vulkan.Commands;
    vk.vkCmdEndRendering(buffer);
    cmd.transitionImage(buffer, target.image.handle, Vulkan.color_range, cmd.color_attachment, cmd.fragment_sampled);
    cmd.transitionImage(buffer, scratch.image.handle, Vulkan.color_range, cmd.unused_image, cmd.color_attachment);
    self.blurPass(buffer, self.descriptor, scratch, .{ pixels / @as(f32, @floatFromInt(target.extent.width)), 0 });
    vk.vkCmdEndRendering(buffer);
    cmd.transitionImage(buffer, scratch.image.handle, Vulkan.color_range, cmd.color_attachment, cmd.fragment_sampled);
    cmd.transitionImage(buffer, target.image.handle, Vulkan.color_range, cmd.fragment_sampled, cmd.color_attachment);
    self.blurPass(buffer, self.blur_descriptor, target, .{ 0, pixels / @as(f32, @floatFromInt(target.extent.height)) });
}

pub fn updateDescriptor(self: *const PostProcess, descriptor: vk.VkDescriptorSet, target: Vulkan.RenderTarget) void {
    Vulkan.descriptors.writeSampledImage(self.gpu.device, descriptor, .{
        .sampler = self.sampler,
        .imageView = target.view,
        .imageLayout = Vulkan.Commands.fragment_sampled.layout,
    });
}

pub fn record(self: *const PostProcess, frame: Vulkan.Presenter.Frame) void {
    Vulkan.Commands.beginColorPass(frame.buffer, frame.view, frame.extent, .{ 0, 0, 0, 1 });
    const pipeline = self.pipeline.?;
    const paint: Paint = .{
        .exposure = self.settings.exposure,
        .vignette = self.settings.vignette,
        .encode_srgb = @intFromBool(!Vulkan.isSrgb(self.output_format)),
    };
    vk.vkCmdBindPipeline(frame.buffer, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline.handle);
    vk.vkCmdBindDescriptorSets(frame.buffer, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline.layout, 0, 1, &self.descriptor, 0, null);
    vk.vkCmdPushConstants(frame.buffer, pipeline.layout, range.stageFlags, 0, range.size, &paint);
    vk.vkCmdDraw(frame.buffer, 6, 1, 0, 0);
    vk.vkCmdEndRendering(frame.buffer);
}

fn selectColorFormat(gpu: *const Vulkan.Context) !vk.VkFormat {
    const required = vk.VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT |
        vk.VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT |
        vk.VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT |
        vk.VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT;
    for ([_]vk.VkFormat{ vk.VK_FORMAT_R16G16B16A16_SFLOAT, vk.VK_FORMAT_R8G8B8A8_UNORM }) |format| {
        var properties: vk.VkFormatProperties = undefined;
        vk.vkGetPhysicalDeviceFormatProperties(gpu.physical_device, format, &properties);
        if (properties.optimalTilingFeatures & required == required) return format;
    }
    return error.NoOffscreenColorFormat;
}
