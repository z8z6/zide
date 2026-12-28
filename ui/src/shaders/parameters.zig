//! Push constants shared by the host renderer and SPIR-V entry points.
//! Host-side arrays keep the C ABI. On the GPU these same consecutive
//! floats are vectors. Field order is part of the Vulkan interface.
const gpu = @import("builtin").os.tag == .vulkan;
const Float2 = if (gpu) @Vector(2, f32) else [2]f32;
const Float4 = if (gpu) @Vector(4, f32) else [4]f32;

pub const Rectangle = extern struct {
    rgba: Float4,
    center_half_size: Float4,
    inverse_size_light_position: Float4,
    parameters: Float4, // time, DPI scale, light theme flag, material intensity
    pointer: Float4,
    motion: Float4,
    detail: Float4,
    radius: f32,
    material: u32,
    light_strength: f32, // Legacy lit intensity or incident matte power.
    focus_light: f32 = 0,
};

pub const Face = extern struct {
    axis: Float4 = @splat(0),
    rotation: Float4 = @splat(0),
};

pub const Picture = extern struct {
    bounds: Float4, // destination origin and extent in normalized device coordinates
    style: Float4, // checker columns, checker rows, theme, opacity
};

pub const Plane = extern struct {
    center_scale: Float4,
    angles: Float4,
    geometry: Float4,
    tint: Float4,
    style: Float4,
};

pub const Backdrop = extern struct {
    bounds: Float4,
    tint: Float4,
    extent: Float2,
    scale: f32,
    radius: f32,
    opacity: f32,
};

pub const Composite = extern struct {
    exposure: f32,
    vignette: f32,
    encode_srgb: u32,
};

pub const Blur = extern struct {
    offset: Float2,
};

// The renderer targets devices supporting the Vulkan minimum push-constant
// capacity. Do not silently grow a block past that budget.
comptime {
    if (!gpu) {
        for (.{ Rectangle, Face, Plane, Picture, Backdrop, Composite, Blur }) |T| {
            if (@sizeOf(T) > 128 or @sizeOf(T) % 4 != 0)
                @compileError("invalid push constant size for " ++ @typeName(T));
        }
    }
}
