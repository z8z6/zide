pub const api = @import("bindings");
pub const Context = @import("context.zig");
pub const Swapchain = @import("swapchain.zig");
pub const MaskTexture = @import("mask_texture.zig");
pub const Commands = @import("commands.zig");
pub const Timestamps = @import("timestamps.zig");
pub const Presenter = @import("presenter.zig");
pub const Pipeline = @import("pipeline.zig");
pub const Buffer = @import("buffer.zig");
pub const Image = @import("image.zig");
pub const RenderTarget = @import("render_target.zig");
pub const Texture = @import("texture.zig");
pub const descriptors = @import("descriptors.zig");
pub const memory = @import("memory.zig");

const support = @import("support.zig");
pub const check = support.check;
pub const create = support.create;
pub const lastError = support.lastError;
pub const color_range = support.color_range;
pub const isSrgb = support.isSrgb;

test {
    _ = Swapchain;
    _ = MaskTexture;
}
