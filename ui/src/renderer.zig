const std = @import("std");
const Vulkan = @import("vulkan");
const vk = Vulkan.api;
const TextCache = @import("text_cache.zig");
const Draw = @import("zide_ui").Draw;
const Rect = @import("zide_ui").layout.Rect;
const PostProcess = @import("post_process.zig");

const Renderer = @This();
/// Save only this renderer’s last composite as a BMP for visual regression tests.
pub const saveFrame = @import("frame_capture.zig").save;
pub const Viewport = @import("viewport.zig");
pub const Desktop = @import("desktop.zig").Desktop;
pub const SimpleDesktop = @import("desktop.zig").SimpleDesktop;
const rectangle_code align(@alignOf(u32)) = @embedFile("rectangle.spv").*;
const text_code align(@alignOf(u32)) = @embedFile("text.spv").*;
const quad = @import("shaders/quad.zig");
const mica_code align(@alignOf(u32)) = @embedFile("mica.spv").*;
const RectanglePaint = quad.Paint;
const rectangle_range: vk.VkPushConstantRange = .{
    .stageFlags = vk.VK_SHADER_STAGE_FRAGMENT_BIT,
    .offset = 0,
    .size = @sizeOf(RectanglePaint),
};

pub const Light = @import("zide_ui").Light;

pub const Motion = struct {
    pointer: [2]f32 = .{ -500, -500 },
    click: [2]f32 = .{ -500, -500 },
    view: [2]f32 = .{ 0, 0 },
    click_age: f32 = 2,
    hover: f32 = 0,
};
pub const Statistics = struct {
    frames: u64 = 0,
    draw_calls: usize = 0,
    quads: usize = 0,
    previous_gpu_ms: ?f32 = null,
};

gpu: *const Vulkan.Context,
presenter: Vulkan.Presenter,
rectangle_pipeline: ?Vulkan.Pipeline = null,
mica_pipeline: ?Vulkan.Pipeline = null,
text_pipeline: ?Vulkan.Pipeline = null,
pipeline_format: vk.VkFormat = vk.VK_FORMAT_UNDEFINED,
text: TextCache,
post: PostProcess,
light: Light = .{},
/// Centre of the active UI strip in normalized window coordinates.
/// Unbound windows (for example dialogs) use the stationary light.
focus_target: ?[2]f32 = null,
focus_track: Light.Focus = .{},
motion: Motion = .{},
appearance: @import("win").Appearance = .{},
activation: f32 = 1,
theme: @import("zide_ui").Theme = .dark,
render_style: Draw.RenderStyle = .default,
light_mode: Light.Mode = .dynamic,
reduce_motion: bool = false,
overlay_start: usize = 0,
defocus: f32 = 0,
timer: Vulkan.Timestamps = .{},
stats: Statistics = .{},
planes: ?@import("planes.zig") = null,
images: ?@import("image_cache.zig") = null,
capture_slot: ?u8 = null,

pub fn init(gpu: *const Vulkan.Context, process: std.process.Init) !Renderer {
    var presenter = try Vulkan.Presenter.init(gpu);
    errdefer presenter.deinit();
    var text = try TextCache.init(process);
    errdefer text.deinit();
    return .{ .gpu = gpu, .presenter = presenter, .text = text, .post = try PostProcess.init(gpu) };
}

pub fn forWindow(primary: *const Renderer, gpu: *const Vulkan.Context) !Renderer {
    var presenter = try Vulkan.Presenter.init(gpu);
    errdefer presenter.deinit();
    var text = try TextCache.forWindow(&primary.text);
    errdefer text.deinit();
    return .{ .gpu = gpu, .presenter = presenter, .text = text, .post = try PostProcess.init(gpu), .light = primary.light };
}

pub fn deinit(self: *Renderer) void {
    self.presenter.deinit();
    self.timer.deinit(self.gpu.device);
    if (self.planes) |*planes| planes.deinit();
    if (self.images) |*images| images.deinit();
    if (self.text_pipeline) |pipeline| pipeline.deinit();
    if (self.rectangle_pipeline) |pipeline| pipeline.deinit();
    if (self.mica_pipeline) |pipeline| pipeline.deinit();
    self.text.deinit();
    self.post.deinit();
}

fn updatePipelines(self: *Renderer, format: vk.VkFormat) !void {
    if (self.pipeline_format == format) return;

    const rectangle = try Vulkan.Pipeline.init(self.gpu.device, .{
        .format = format,
        .code = &rectangle_code,
        .push_constants = &.{rectangle_range},
        .blend = .source_over,
    });
    errdefer rectangle.deinit();
    const mica = try Vulkan.Pipeline.init(self.gpu.device, .{
        .format = format,
        .code = &mica_code,
        .push_constants = &.{rectangle_range},
        .blend = .source_over,
    });
    errdefer mica.deinit();
    const text_layout = try Vulkan.descriptors.createLayout(self.gpu.device, &.{Vulkan.MaskTexture.binding});
    defer vk.vkDestroyDescriptorSetLayout(self.gpu.device, text_layout, null);
    const text = try Vulkan.Pipeline.init(self.gpu.device, .{
        .format = format,
        .code = &text_code,
        .push_constants = &.{TextCache.face_range},
        .descriptor_layouts = &.{text_layout},
        .bindings = &.{TextCache.binding},
        .attributes = &TextCache.attributes,
        .blend = .source_over,
    });

    if (self.rectangle_pipeline) |pipeline| pipeline.deinit();
    if (self.mica_pipeline) |pipeline| pipeline.deinit();
    if (self.text_pipeline) |pipeline| pipeline.deinit();
    self.rectangle_pipeline = rectangle;
    self.mica_pipeline = mica;
    self.text_pipeline = text;
    self.pipeline_format = format;
}

// Returns true when a new paint is needed after the surface changed.
pub fn draw(
    self: *Renderer,
    width: u32,
    height: u32,
    scale: f32,
    time: f32,
    clear_color: Draw.Color,
    list: []const Draw.Command,
) !bool {
    if (!try self.presenter.prepare(width, height)) return false;
    try self.updatePipelines(self.post.color_format);
    try self.post.prepare(self.presenter.swapchain.extent, self.presenter.format());
    const blur = self.defocus > 0.045;
    if (blur) try self.post.prepareBlur();

    const frame = (try self.presenter.acquire()) orelse return true;
    if (self.capture_slot != null and self.planes == null) self.planes = try .init(&self.post);
    if (self.planes) |*planes| try planes.prepare(&self.post, self.capture_slot);
    if (self.images == null) {
        for (list) |item| if (item.paint == .image) {
            self.images = try .init(&self.post);
            break;
        };
    }
    if (self.images) |*images| try images.prepare(&self.post, list);
    const commands = Vulkan.Commands;
    const target = self.post.target.?;
    const mode = self.light_mode.resolve(self.render_style == .matte, self.appearance.high_contrast, self.reduce_motion);
    var lighting = self.light.frame(time, mode);
    const goal = if (mode == .focus) self.focus_target else null;
    if (self.focus_track.follow(goal, time, self.reduce_motion)) |position| {
        lighting.position = position;
        lighting.focused = true;
    }
    try self.text.prepare(self.gpu, list, scale, target.extent);
    const previous_gpu_ms = self.timer.start(self.gpu.device, frame.buffer);
    var draws: usize = if (blur) 3 else 1; // composite and both optional blur passes
    commands.transitionImage(frame.buffer, target.image.handle, Vulkan.color_range, commands.unused_image, commands.color_attachment);
    commands.beginColorPass(frame.buffer, target.view, target.extent, linearColor(clear_color));
    var start: usize = 0;
    const flat = TextCache.Projection{ .clip = .{ .extent = target.extent } };
    var face = flat;
    for (list, 0..) |item, i| {
        if ((blur or self.capture_slot != null) and i == self.overlay_start) {
            draws += self.text.record(frame.buffer, self.text_pipeline.?, start, i, face);
            if (self.capture_slot) |slot| {
                self.planes.?.capture(&self.post, frame.buffer, slot);
                self.capture_slot = null;
                draws += 1;
            }
            if (blur) self.post.blurWorkspace(frame.buffer, scale * self.defocus);
            start = i;
        }
        if (item.batched()) continue;
        draws += self.text.record(frame.buffer, self.text_pipeline.?, start, i, face);
        if (item.paint == .backdrop) {
            if (pixelScissor(item.bounds.intersect(item.clip), scale, target.extent)) |clip| {
                if (self.post.backdrop == null) self.post.backdrop = try .init(&self.post);
                const filter = item.paint.backdrop;
                draws += self.post.backdrop.?.record(&self.post, frame.buffer, clip, .{
                    .bounds = .{ item.bounds.x * scale, item.bounds.y * scale, item.bounds.width * scale, item.bounds.height * scale },
                    .tint = linearColor(filter.tint),
                    .extent = .{ @floatFromInt(target.extent.width), @floatFromInt(target.extent.height) },
                    .scale = scale,
                    .radius = filter.radius * scale,
                    .opacity = filter.opacity,
                }, scale * filter.softness);
            }
        } else if (item.paint == .face) {
            face = flat;
            if (item.paint.face) |turn| if (pixelScissor(item.clip, scale, target.extent)) |clip| {
                face = TextCache.Projection.project(clip, target.extent, turn);
            };
        } else if (item.paint == .image) {
            if (pixelScissor(item.clip, scale, target.extent)) |clip| {
                draws += self.images.?.draw(frame.buffer, target.extent, scale, item, clip);
            }
        } else if (item.paint == .plane) {
            if (self.planes) |*planes| if (pixelScissor(item.clip, scale, target.extent)) |clip| {
                draws += planes.draw(frame.buffer, target.extent, scale, item.paint.plane, clip, lighting.sweep());
            };
        } else draws += self.drawControl(frame.buffer, item, scale, target.extent, time, lighting);
        start = i + 1;
    }
    draws += self.text.record(frame.buffer, self.text_pipeline.?, start, list.len, face);
    if (self.capture_slot) |slot| {
        self.planes.?.capture(&self.post, frame.buffer, slot);
        self.capture_slot = null;
        draws += 1;
    }
    if (blur and self.overlay_start >= list.len) self.post.blurWorkspace(frame.buffer, scale * self.defocus);
    vk.vkCmdEndRendering(frame.buffer);
    commands.transitionImage(frame.buffer, target.image.handle, Vulkan.color_range, commands.color_attachment, commands.fragment_sampled);
    self.post.record(frame);
    self.timer.finish(frame.buffer);
    const retry = try self.presenter.present();
    if (!retry) self.stats = .{
        .frames = self.stats.frames + 1,
        .draw_calls = draws,
        .quads = self.text.quads.items.len,
        .previous_gpu_ms = previous_gpu_ms,
    };
    return retry;
}

fn drawControl(
    self: *const Renderer,
    commands: vk.VkCommandBuffer,
    item: Draw.Command,
    scale: f32,
    target_extent: vk.VkExtent2D,
    time: f32,
    lighting: Light.Frame,
) usize {
    const rectangle = item.paint.rectangle;
    const layer: ?quad.MicaLayer = switch (rectangle.material) {
        .mica => .content,
        .mica_alt => .chrome,
        else => null,
    };
    const region = switch (rectangle.material) {
        .popup => item.bounds.inset(-40),
        .button_cap => item.bounds.inset(-3),
        .graph_node => item.bounds.inset(-16 * rectangle.detail[1]),
        else => item.bounds,
    };
    const scissor = pixelScissor(region.intersect(item.clip), scale, target_extent) orelse return 0;
    vk.vkCmdSetScissor(commands, 0, 1, &scissor);
    const x: f32 = @floatFromInt(scissor.offset.x);
    const y: f32 = @floatFromInt(scissor.offset.y);
    Vulkan.Commands.setViewport(commands, x, y, scissor.extent.width, scissor.extent.height);

    // Use the full bounds for the corners, even where the scissor clips the rectangle.
    const left = @round(item.bounds.x * scale);
    const top = @round(item.bounds.y * scale);
    const half_width = (@round((item.bounds.x + item.bounds.width) * scale) - left) * 0.5;
    const half_height = (@round((item.bounds.y + item.bounds.height) * scale) - top) * 0.5;
    const width: f32 = @floatFromInt(target_extent.width);
    const height: f32 = @floatFromInt(target_extent.height);
    const source = if (rectangle.material == .lit) self.light.position else lighting.position;
    var paint: RectanglePaint = .{
        .rgba = linearColor(rectangle.color),
        .center_half_size = .{ left + half_width, top + half_height, half_width, half_height },
        .inverse_size_light_position = .{ 1 / width, 1 / height, source[0], source[1] },
        .parameters = .{ time, scale, if (self.theme == .light) 1 else 0, rectangle.intensity },
        .pointer = self.motion.pointer ++ self.motion.click,
        .motion = .{ self.motion.click_age, self.motion.hover, self.motion.view[0], self.motion.view[1] },
        .detail = rectangle.detail,
        .radius = @min(rectangle.radius * scale, @min(half_width, half_height)),
        .material = @backingInt(rectangle.material),
        .light_strength = switch (rectangle.material) {
            .lit => self.light.strength,
            .matte => lighting.power * rectangle.light_response,
            else => lighting.power,
        },
        .focus_light = if (lighting.focused) 1 else 0,
    };
    if (!lighting.interactive) switch (rectangle.material) {
        .keycap, .control_knob, .button_cap, .matte_control, .fader_track, .fader_grip, .dial => paint.motion[1] = 0,
        else => {},
    };
    if (layer) |surface| {
        paint.material = @backingInt(surface);
        paint.inverse_size_light_position = .{ 1 / width, 1 / height, self.appearance.offset[0], self.appearance.offset[1] };
        paint.detail = self.appearance.accent ++ [1]f32{if (self.appearance.high_contrast) 0 else self.activation};
    }
    const pipeline = if (layer != null) self.mica_pipeline.? else self.rectangle_pipeline.?;
    vk.vkCmdBindPipeline(commands, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline.handle);
    vk.vkCmdPushConstants(commands, pipeline.layout, rectangle_range.stageFlags, 0, rectangle_range.size, &paint);
    vk.vkCmdDraw(commands, 6, 1, 0, 0);
    return 1;
}
fn pixelScissor(rect: Rect, scale: f32, extent: vk.VkExtent2D) ?vk.VkRect2D {
    const width: f32 = @floatFromInt(extent.width);
    const height: f32 = @floatFromInt(extent.height);
    const left: i32 = @intFromFloat(std.math.clamp(@round(rect.x * scale), 0, width));
    const top: i32 = @intFromFloat(std.math.clamp(@round(rect.y * scale), 0, height));
    const right: i32 = @intFromFloat(std.math.clamp(@round((rect.x + rect.width) * scale), 0, width));
    const bottom: i32 = @intFromFloat(std.math.clamp(@round((rect.y + rect.height) * scale), 0, height));
    if (left >= right or top >= bottom) return null;
    return .{ .offset = .{ .x = left, .y = top }, .extent = .{ .width = @intCast(right - left), .height = @intCast(bottom - top) } };
}

const linearColor = TextCache.linearColor;
