//! UI sizes are logical pixels at 96 DPI. The workbench is designed around
//! 13 px labels. Scale its geometry with the text and compensate the code
//! grid independently so changing either preference never changes the other.
const std = @import("std");
const Fonts = @import("zide_ui").Draw.Fonts;
const Typography = @This();

pub const minimum = 10;
pub const maximum = 16;
pub const default_size = 11;

pub const EditorSize = struct {
    pub const min: f32 = 11;
    pub const max: f32 = 26;
    pub const initial: f32 = 15;

    pub fn clamp(size: f32) f32 {
        return std.math.clamp(size, min, max);
    }

    pub fn valid(size: f32) bool {
        return size >= min and size <= max;
    }
};

size: u8 = default_size,
fonts: Fonts = .{},

pub const Change = union(enum) {
    size: u8,
    interface: Fonts.Interface,
    editor: Fonts.Editor,

    pub fn adjacent(self: Change, left: bool) Change {
        return switch (self) {
            .size => |size| .{ .size = if (left) @max(minimum, size -| 1) else @min(maximum, size +| 1) },
            .interface => |font| .{ .interface = step(font, left) },
            .editor => |font| .{ .editor = step(font, left) },
        };
    }

    fn step(value: anytype, left: bool) @TypeOf(value) {
        const n = @typeInfo(@TypeOf(value)).@"enum".field_names.len;
        const i = @backingInt(value);
        return @fromBackingInt(if (left) i -| 1 else @min(n - 1, i +| 1));
    }
};

pub fn zoom(self: Typography) f32 {
    return @as(f32, @floatFromInt(self.size)) / 13.0;
}

pub fn changed(self: Typography, choice: Change) Typography {
    var updated = self;
    switch (choice) {
        .size => |size| updated.size = std.math.clamp(size, minimum, maximum),
        .interface => |font| updated.fonts.ui = font,
        .editor => |font| updated.fonts.editor = font,
    }
    return updated;
}

pub fn apply(self: Typography, app: anytype) !void {
    const main = app.desk.main.window;
    try app.desk.primary.text.fonts.select(app.process, self.fonts);
    const ratio = main.uiZoom() / self.zoom();
    main.ui_zoom = self.zoom();
    app.typography = self;
    for (app.layers.items()) |layer| {
        layer.preview_theme = null;
        if (ratio == 1) continue;
        for (layer.ws.tabs.items) |*doc| {
            doc.scroll_x *= ratio;
            doc.scroll_y *= ratio;
            doc.goal_y *= ratio;
        }
    }
}

pub fn commit(choice: Change, app: anytype) !void {
    const before = app.typography;
    const after = before.changed(choice);
    if (std.meta.eql(before, after)) return;
    try after.apply(app);
    // Previous font files are already loaded. Restore both geometry and
    // rendering if the preferences file could not be replaced.
    errdefer before.apply(app) catch unreachable;
    try @import("store.zig").savePreview(app);
}

test "UI zoom, interface and document font preferences are independent" {
    const t = std.testing;
    const start: Typography = .{};
    const larger = start.changed(.{ .size = 14 });
    try t.expect(start.zoom() < 1 and larger.zoom() > 1);
    try t.expectEqual(start.fonts, larger.fonts);
    const custom = larger.changed(.{ .editor = .courier }).changed(.{ .interface = .simhei });
    try t.expectEqual(larger.zoom(), custom.zoom());
    try t.expectEqual(.courier, custom.fonts.editor);
    try t.expectEqual(.simhei, custom.fonts.ui);
    try t.expectEqual(.consolas, (Change{ .editor = .auto }).adjacent(false).editor);
    try t.expectEqual(.simhei, (Change{ .interface = .simhei }).adjacent(false).interface);
    try t.expectEqual(minimum, (Change{ .size = minimum }).adjacent(true).size);
    try t.expectEqual(maximum, (Change{ .size = maximum }).adjacent(false).size);
}
