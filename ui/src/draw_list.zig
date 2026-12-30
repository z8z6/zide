const std = @import("std");
const Rect = @import("layout.zig").Rect;

const theme_mod = @import("theme.zig");
pub const Color = theme_mod.Color;
pub const linearColor = @import("srgb.zig").toLinear;
pub const Plane = struct {
    pub const capacity = 8;
    slot: u8,
    transform: @import("projection.zig"),
    tint: Color = .{ 0.8, 0.8, 0.8, 1 },
    intensity: f32 = 1,
    opacity: f32 = 1,
    rim: f32 = 0,
};
pub const Material = @import("shaders/material.zig").Material;
pub const Appearance = @import("appearance.zig");
pub const Icon = @import("components/icons.zig").Icon;
pub const Face = enum {
    ui,
    strong,
    code,
    display,
    editor,

    pub fn monospace(self: Face) bool {
        return self == .code or self == .editor;
    }
};

pub const Fonts = struct {
    pub const Interface = enum { system, yahei, simhei };
    pub const Editor = enum { auto, consolas, courier };
    ui: Interface = .system,
    editor: Editor = .auto,
};
/// Chronological samples scaled to [0, 1]. Non-finite values break the path.
pub const Plot = struct {
    data: []const f32,
    color: Color,
    thickness: f32 = 1.3,
    area: f32 = 0.09,
    /// Fraction of the fill opacity lost towards the baseline, in [0, 1].
    fade: f32 = 0,
    /// Normalized zero line or a second path for a stacked fill.
    baseline: f32 = 0,
    lower: ?[]const f32 = null,

    pub const Span = struct { low: f32, high: f32, base: f32 };

    fn at(data: []const f32, x: f32) f32 {
        const i = @min(data.len - 1, @as(usize, @intFromFloat(x)));
        const t = x - @floor(x);
        if (t == 0 or i + 1 == data.len) return data[i];
        return data[i] + t * (data[i + 1] - data[i]);
    }

    /// Cover the entire pixel, including every sample boundary it crosses.
    /// This preserves narrow spikes when there are more samples than pixels.
    pub fn span(self: Plot, from: f32, to: f32) ?Span {
        if (self.data.len == 0 or !std.math.isFinite(from) or !std.math.isFinite(to) or from < 0 or to < from or
            to > @as(f32, @floatFromInt(self.data.len))) return null;
        if (self.lower) |lower| if (lower.len != self.data.len) return null;
        const left = at(self.data, from);
        const right = at(self.data, to);
        if (!std.math.isFinite(left) or !std.math.isFinite(right)) return null;
        var low = @min(left, right);
        var high = @max(left, right);
        var i = @as(usize, @intFromFloat(from)) + 1;
        while (i < self.data.len and @as(f32, @floatFromInt(i)) < to) : (i += 1) {
            const v = self.data[i];
            if (!std.math.isFinite(v)) return null;
            low = @min(low, v);
            high = @max(high, v);
        }
        return .{
            .low = std.math.clamp(low, 0, 1),
            .high = std.math.clamp(high, 0, 1),
            .base = if (self.lower) |lower| at(lower, (from + to) * 0.5) else self.baseline,
        };
    }
};

test "plot spans connect interpolated endpoints without skipping peaks or bridging gaps" {
    const t = std.testing;
    const plot = Plot{
        .data = &.{ 0, 1, 0.25, 0, std.math.nan(f32), 1 },
        .lower = &.{ 0, 0.2, 0.4, 0.6, 0.8, 1 },
        .color = @splat(1),
    };
    const peak = plot.span(0.5, 2.5).?;
    try t.expectEqual(1, peak.high);
    try t.expectEqual(0.125, peak.low);
    try t.expectApproxEqAbs(0.3, peak.base, 0.0001);
    try t.expectEqual(0, plot.span(2.5, 3).?.low);
    try t.expect(plot.span(3, 5) == null);
    try t.expect(plot.span(3, 3.5) == null);
}
/// A group of flat, local-space rectangles sharing a clip and a palette.
/// Items and colors are borrowed until the frame is rendered. The order is
/// significant for translucent, overlapping fills.
pub const RectBatch = struct {
    pub const Item = struct { bounds: Rect, color: u8 };
    items: []const Item,
    colors: []const Color,
    opacity: f32 = 1,
};

pub const Rectangle = struct {
    color: Color,
    radius: f32 = 0,
    material: Material = .flat,
    intensity: f32 = 1,
    light_response: f32 = Appearance.panel_response,
    detail: [4]f32 = @splat(0),
    /// Flat fills only. A positive fraction fades towards the bottom.
    fade_y: f32 = 0,
};

pub const FontStyle = @import("truetype.zig").Style;
/// Filter the already painted scene inside a rounded rectangle only. The
/// alpha of the tint controls how much of the softened scene shows through.
pub const Backdrop = struct {
    tint: Color,
    radius: f32 = 8,
    softness: f32 = 1,
    /// Opacity of the composite, separate from the color of the glass.
    opacity: f32 = 1,
};
pub const Text = struct {
    value: []const u8,
    size: f32,
    color: Color = .{ 0.91, 0.94, 0.98, 1 },
    centered: bool = false,
    right: bool = false,
    face: Face = .ui,
    font_style: FontStyle = .{},
    tracking: f32 = 0,
};

/// Immutable, premultiplied 64x64 BGRA supplied by the host. The renderer
/// can cache each size independently for the lifetime of the source.
pub const Artwork = struct {
    pub const Source = @import("components/icons.zig").bitmap.Source;
    source: Source,
    opacity: f32 = 1,
};

const Image = @import("components/image/bitmap.zig");
pub const Picture = struct {
    source: *const Image,
    options: Image.PaintOptions = .{},
};

pub const Command = struct {
    bounds: Rect,
    clip: Rect,
    paint: union(enum) {
        face: ?@import("components/roller.zig").Face,
        rectangle: Rectangle,
        rect_batch: RectBatch,
        backdrop: Backdrop,
        text: Text,
        plot: Plot,
        plane: Plane,
        image: Picture,
        icon: struct { kind: Icon, color: Color },
        artwork: Artwork,
    },

    pub fn batched(self: Command) bool {
        return switch (self.paint) {
            .plane, .image, .face, .backdrop => false,
            .rectangle => |r| r.material == .flat and r.radius <= 0,
            else => true,
        };
    }
};

pub const ButtonStyle = Appearance.ButtonStyle;
pub const RenderStyle = Appearance.RenderStyle;

pub const List = struct {
    theme: theme_mod.Theme = .dark,
    render_style: RenderStyle = .default,
    light_mode: Appearance.Light.Mode = .dynamic,
    button_style: ?ButtonStyle = null,
    palette: ?*const theme_mod.Palette = null,
    sheet: ?*const Appearance.Sheet = null,
    overrides: []const Appearance.Rule = &.{},
    local: ?*const Appearance.Rule = null,
    text_color: ?Color = null,
    text_size: ?f32 = null,
    allocator: std.mem.Allocator,
    commands: std.ArrayList(Command) = .empty,

    pub fn deinit(self: *List) void {
        self.commands.deinit(self.allocator);
    }

    pub fn clear(self: *List) void {
        self.commands.clearRetainingCapacity();
    }

    /// The first view often arrives before syntax colors, diagnostics or
    /// inlay hints split its text into shorter runs. Allow room for a second
    /// set of runs once, using the actual window rather than a global size.
    pub fn initialCapacity(observed: usize) usize {
        return @max(observed, @min(4096, observed *| 2));
    }

    pub fn reserveRuns(self: *List) void {
        // Reservation is optional. If the budget is tight, later appends
        // can still use all of the space the window has already acquired.
        self.commands.ensureTotalCapacityPrecise(self.allocator, initialCapacity(self.commands.items.len)) catch {};
    }

    pub fn setAppearance(self: *List, value: Appearance) void {
        self.theme = value.theme;
        self.render_style = value.render_style;
        self.light_mode = value.light_mode;
        self.button_style = value.button_style;
        self.palette = value.palette;
        self.sheet = value.sheet;
        self.overrides = value.overrides;
        self.local = value.local;
        self.text_color = value.text_color;
        self.text_size = value.text_size;
    }

    pub fn appearance(self: *const List) Appearance {
        return .{
            .theme = self.theme,
            .render_style = self.render_style,
            .light_mode = self.light_mode,
            .button_style = self.button_style,
            .palette = self.palette,
            .sheet = self.sheet,
            .overrides = self.overrides,
            .local = self.local,
            .text_color = self.text_color,
            .text_size = self.text_size,
        };
    }

    pub fn buttonStyle(self: *const List) ButtonStyle {
        return self.appearance().buttonStyle();
    }

    pub fn append(self: *List, command: Command) !void {
        if (command.bounds.intersect(command.clip).empty()) return;
        const out = try self.commands.addOne(self.allocator);
        out.* = command;
        if (out.paint != .rectangle) return;
        const surface = &out.paint.rectangle;
        const role: Appearance.Role = switch (surface.material) {
            .panel => .panel,
            .chrome => .chrome,
            else => return,
        };
        const style = self.appearance().resolveSurface(role, surface.color, surface.radius, surface.intensity, null);
        surface.material = style.material;
        surface.color = style.background;
        surface.radius = style.corner(surface.radius);
        surface.intensity = style.intensity;
        surface.light_response = style.light_response;
    }
};

test "chrome resolves before batching while explicit layout materials retain their colour" {
    const t = std.testing;
    var list = List{ .allocator = t.allocator };
    defer list.deinit();
    try t.expectEqual(.matte, list.render_style);
    try t.expectEqual(.dynamic, list.light_mode);
    list.setAppearance(.{ .light_mode = .fixed });
    try t.expectEqual(.fixed, list.appearance().light_mode);
    const area = Rect{ .x = 4, .y = 6, .width = 100, .height = 30 };
    const color = Color{ 0.5, 0.4, 0.3, 0.8 };
    for ([_]RenderStyle{ .matte, .mica, .minimal }, [_]Material{ .matte, .mica_alt, .flat }) |style, material| {
        list.clear();
        list.render_style = style;
        for ([_]Material{ .chrome, .panel, .mica_alt, .flat, .matte }) |requested| {
            try list.append(.{ .bounds = area, .clip = area, .paint = .{ .rectangle = .{ .color = color, .material = requested } } });
            const cmd = list.commands.items[list.commands.items.len - 1];
            const paint = cmd.paint.rectangle;
            try t.expectEqual(@as(f32, if (requested == .chrome) 1 else 0), paint.light_response);
            const expected: Material = switch (requested) {
                .chrome => material,
                .panel => if (style == .matte) .matte else .flat,
                else => requested,
            };
            try t.expectEqual(expected, paint.material);
            try t.expectEqual(paint.material == .flat, cmd.batched());
            try t.expectEqual(color[3], paint.color[3]);
            if (requested != .chrome or style != .matte) try t.expectEqual(color, paint.color);
        }
    }
}
