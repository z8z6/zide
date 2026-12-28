// Keep these values in sync with the fragment entry point in shaders/rectangle.zig.
pub const Material = enum(u32) {
    flat,
    lit,
    metal,
    satin,
    scrim,
    inlay,
    filament,
    grid,
    cable,
    tile,
    folder,
    stage,
    roller,
    /// Solid interior with an outside shadow and one physical pixel of trim.
    /// Matte menus use detail.xy for grain intensity and light response.
    popup,
    /// Opaque tints of differing strength for window chrome.
    mica,
    mica_alt,
    /// Geometry drawn without lighting. See shaders/rectangle.zig.
    sector,
    segment,
    fan,
    /// Signed distance surfaces for node shells and typed sockets.
    graph_node,
    graph_pin,
    /// Borderless buttons / keyboard legends, and rounded switch hardware.
    keycap,
    control_knob,
    /// A continuous HSV field and a horizontal hue ramp, encoded in sRGB.
    color_field,
    hue_ramp,
    /// Fine-grained opaque panels and recessed round or pill-shaped buttons.
    matte,
    button_cap,
    /// A layout role resolved by List before any commands reach the GPU.
    chrome,
    /// Opaque content surfaces retain their ZSS tint under every style.
    panel,
    /// Paint only the exterior of a rounded rectangle, scissored to corners.
    corner_mask,
    /// A recessed trough or a low, tactile selection inside a group.
    matte_control,
    /// Recessed slot, fluted thumb and turned metal rotary face.
    fader_track,
    fader_grip,
    dial,
    /// An opaque center and independently feathered horizontal/vertical edges.
    soft_fill,
    /// A directed curve with vertical tangents for top-to-bottom graphs.
    vertical_cable,
};
