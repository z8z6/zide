const layout = @import("../layout.zig");
const draw = @import("../draw_list.zig");

pub const Id = enum(usize) { _ };

pub const Panel = struct {
    axis: layout.Axis,
    padding: f32 = 0,
    gap: f32 = 0,
    background: ?draw.Color = null,
};

pub const Kind = union(enum) {
    panel: Panel,
    label: draw.Text,
    button: draw.Text,
    action: @import("button.zig"),
    toggle: @import("toggle.zig"),
    checkbox: @import("toggle.zig"),
    slider: @import("slider.zig").Slider,
    fader: @import("slider.zig").Fader,
    knob: @import("slider.zig").Knob,
    input: @import("text_field.zig"),
    search: @import("search_box.zig"),
    radio: @import("choice.zig"),
    segments: @import("choice.zig"),
    select: @import("choice.zig"),
    progress: @import("progress.zig"),

    pub fn textField(self: *Kind) ?*@import("text_field.zig") {
        return switch (self.*) {
            .input => |*input| input,
            .search => |*search| &search.field,
            else => null,
        };
    }

    pub fn focusable(self: *const Kind) bool {
        return switch (self.*) {
            .panel, .label, .progress => false,
            .select, .segments, .radio => |choice| choice.items.len != 0,
            inline .slider, .fader, .knob => |slider| slider.valid(),
            else => true,
        };
    }
};

pub const Interaction = @import("state.zig");

pub const Style = struct {
    width: ?layout.Length = null,
    height: ?layout.Length = null,
    padding: ?f32 = null,
    gap: ?f32 = null,
    direction: ?layout.Axis = null,
    background: ?draw.Color = null,
    @"background-light": ?draw.Color = null,
    color: ?draw.Color = null,
    @"color-light": ?draw.Color = null,
    @"font-size": ?f32 = null,
    @"button-style": ?draw.ButtonStyle = null,
    intensity: ?f32 = null,
    @"border-radius": ?f32 = null,
    material: ?draw.Material = null,

    /// A shared color on the child replaces a parent's light variant too.
    pub fn inheritMissing(self: *Style, parent: *const Style) void {
        const shared_bg = self.background != null;
        const shared_color = self.color != null;
        inline for (@typeInfo(Style).@"struct".field_names) |name| {
            const bg_light = comptime @import("std").mem.eql(u8, name, "background-light");
            const ink_light = comptime @import("std").mem.eql(u8, name, "color-light");
            if (@field(self, name) == null and !(shared_bg and bg_light) and !(shared_color and ink_light))
                @field(self, name) = @field(parent, name);
        }
    }

    pub fn textColor(self: *const Style, theme: @import("../theme.zig").Theme) ?draw.Color {
        return if (theme == .light) self.@"color-light" orelse self.color else self.color;
    }

    pub fn backgroundFor(self: Style, theme: @import("../theme.zig").Theme) ?draw.Color {
        return if (theme == .light) self.@"background-light" orelse self.background else self.background;
    }

    /// Both retained children and content painted by the host inherit only
    /// these properties. Backgrounds and layout remain local to the box.
    pub fn scope(self: *const Style, canvas: anytype) @TypeOf(canvas) {
        var child = canvas;
        if (self.textColor(canvas.list.theme)) |ink| child.text_color = ink;
        if (self.@"font-size") |size| child.text_size = size;
        if (self.@"button-style") |value| child.button_style = value;
        return child;
    }

    /// Resolve retained boxes and host-painted dock templates alike. Resolve
    /// the semantic material once, then apply the ID's explicit properties.
    pub fn surface(self: *const Style, view: draw.Appearance, fallback: draw.Rectangle) draw.Rectangle {
        const material = self.material orelse fallback.material;
        const tint = self.backgroundFor(view.theme);
        var out = fallback;
        out.material = material;
        if (material == .panel or material == .chrome) {
            const role: draw.Appearance.Role = if (material == .chrome) .chrome else .panel;
            const base = view.resolveSurface(role, fallback.color, fallback.radius, fallback.intensity, tint);
            out.material = base.material;
            out.color = base.background;
            out.radius = base.corner(fallback.radius);
            out.intensity = base.intensity;
            out.light_response = base.light_response;
        } else out.color = tint orelse out.color;
        out.radius = self.@"border-radius" orelse out.radius;
        out.intensity = self.intensity orelse out.intensity;
        return out;
    }
};

pub const Node = struct {
    kind: Kind,
    length: layout.Length,
    style: Style = .{},
    first_child: ?Id = null,
    last_child: ?Id = null,
    next_sibling: ?Id = null,
    bounds: layout.Rect = .{},
    clip: layout.Rect = .{},
    hidden: bool = false,
    disabled: bool = false,
    inert: bool = false,
    invalid: bool = false,
    /// Optional label association, also used for clicking a form caption.
    label_for: ?Id = null,
    /// Translate this caption on paint. Data labels stay literal by default.
    localize_label: bool = false,
    override_length: ?layout.Length = null,
    override_material: ?draw.Material = null,
    intensity: f32 = 1,

    pub fn mainLength(self: *const Node, axis: layout.Axis) layout.Length {
        if (self.override_length) |value| return value;
        return (if (axis == .horizontal) self.style.width else self.style.height) orelse self.length;
    }

    pub fn childBounds(self: *const Node, axis: layout.Axis, slot: layout.Rect) layout.Rect {
        var bounds = slot;
        const cross = if (axis == .horizontal) self.style.height else self.style.width;
        if (cross) |size| {
            if (size == .fixed) {
                if (axis == .horizontal) bounds.height = @min(bounds.height, size.fixed) else bounds.width = @min(bounds.width, size.fixed);
            }
        }
        return bounds;
    }

    fn localRule(self: *const Node) ?draw.Appearance.Rule {
        const style = &self.style;
        const role: draw.Appearance.Role = switch (self.kind) {
            .panel, .label => return null,
            .action => |action| action.role(),
            .button => .button,
            .toggle => .toggle,
            .checkbox, .radio => .indicator,
            .slider => .rail,
            .fader => .fader,
            .knob => .dial,
            .input, .search => .field,
            .segments => .toggle_group,
            .select => .dropdown,
            .progress => .progress,
        };
        return .{ .role = role, .patch = .{
            .background = style.background,
            .@"background-light" = style.@"background-light",
            .color = style.color,
            .@"color-light" = style.@"color-light",
            .@"border-radius" = style.@"border-radius",
            .intensity = style.intensity,
            .@"font-size" = style.@"font-size",
            .material = if (self.kind == .button) null else style.material,
        } };
    }

    pub fn paint(self: *Node, canvas: anytype, interaction: Interaction, expanded: bool) !void {
        var c = canvas.clipped(self.clip);
        const local = self.localRule();
        if (local) |*rule| c.local_style = rule;
        const list = c.list;
        const radius = self.bounds.cornerRadius(self.style.@"border-radius" orelse 0);
        switch (self.kind) {
            .panel => |panel| if (self.style.backgroundFor(list.theme) orelse panel.background) |color| {
                var style = self.style;
                style.material = self.override_material orelse style.material;
                var box = style.surface(c.appearance(), .{ .color = color, .material = .panel, .intensity = self.intensity });
                box.radius = self.bounds.cornerRadius(box.radius);
                try list.append(.{ .bounds = self.bounds, .clip = self.clip, .paint = .{ .rectangle = box } });
            },
            .label => |text| {
                var caption = text;
                caption.color = c.appearance().text_color orelse caption.color;
                caption.size = c.appearance().text_size orelse caption.size;
                if (self.localize_label) caption.value = c.tr(text.value);
                try list.append(.{ .bounds = self.bounds, .clip = self.clip, .paint = .{ .text = caption } });
            },
            .action => |button| try button.paint(c, self.bounds, interaction),
            .toggle => |*toggle| try toggle.paint(c, self.bounds, interaction),
            .checkbox => |*toggle| try toggle.paintCheckbox(c, self.bounds, interaction),
            .input => |*input| try input.paint(c, self.bounds, interaction),
            .search => |*search| try search.paint(c, self.bounds, interaction),
            inline .slider, .fader, .knob => |slider| try slider.paint(c, self.bounds, interaction),
            .radio, .segments => |choice| try choice.paint(c, self.bounds, if (self.kind == .radio) .radio else .segments, interaction),
            .select => |choice| try choice.paintSelect(c, self.bounds, interaction, expanded),
            .progress => |progress| try progress.paint(c, self.bounds),
            .button => |label| {
                const custom = self.override_material orelse self.style.material;
                const surface = self.style.backgroundFor(list.theme);
                const face = if (custom == null or custom.? == .keycap)
                    try @import("keycap.zig").surface(c, self.bounds, .{
                        .appearance = if (custom == .keycap) .tactile else null,
                        .profile = if (custom == .keycap) .key else .button,
                        .travel = if (custom == .keycap) 2.5 else 1.6,
                        .color = surface,
                        .radius = if (self.style.@"border-radius" != null) radius else null,
                    }, interaction)
                else blk: {
                    // An explicit ZSS material still belongs to the caller.
                    const fill = surface orelse c.colors().surface;
                    if (interaction.focused) try c.fill(self.bounds, c.colors().focus, radius);
                    const inset: f32 = if (interaction.focused) 1 / c.scale else 0;
                    const area = self.bounds.inset(inset);
                    const tint = @import("controls.zig").mix(fill, c.colors().ink, if (interaction.pressed) 0.15 else if (interaction.hovered) 0.08 else 0);
                    try self.paintRectangle(list, area, tint, @max(0, radius - inset), custom.?);
                    break :blk self.bounds;
                };
                var text = label;
                var view = c.appearance();
                view.text_color = view.text_color orelse text.color;
                const text_style = view.resolve(.button, interaction);
                text.color = text_style.color;
                text.size = text_style.font_size orelse text.size;
                text.centered = true;
                try list.append(.{ .bounds = face.inset(self.style.padding orelse 7), .clip = self.clip, .paint = .{ .text = text } });
            },
        }
    }

    fn paintRectangle(self: *const Node, list: *draw.List, bounds: layout.Rect, color: draw.Color, radius: f32, material: draw.Material) !void {
        try list.append(.{
            .bounds = bounds,
            .clip = self.clip,
            .paint = .{ .rectangle = .{
                .color = color,
                .radius = radius,
                .material = self.override_material orelse material,
                .intensity = self.style.intensity orelse self.intensity,
            } },
        });
    }
};

test "retained panel backgrounds inherit the finish unless a material was specified" {
    const t = @import("std").testing;
    const ui = @import("controls.zig");
    const Kit = ui.Toolkit(enum { action });
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var list = draw.List{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    const box = ui.rect(0, 0, 128, 56);
    const c = Kit.Canvas{ .clip = box, .scale = 1, .list = &list, .controls = &controls, .scratch = t.allocator, .time = 0 };
    const tint = ui.alpha(ui.rgb(0x383632), 0.86);
    var node = Node{ .kind = .{ .panel = .{ .axis = .vertical, .background = tint } }, .length = .fill, .bounds = box, .clip = box };
    for ([_]draw.RenderStyle{ .matte, .mica, .minimal }) |style| {
        list.render_style = style;
        list.clear();
        node.style.material = null;
        node.override_material = null;
        try node.paint(c, .{}, false);
        try t.expectEqual(if (style == .matte) draw.Material.matte else .flat, list.commands.items[0].paint.rectangle.material);
        try t.expectEqual(tint, list.commands.items[0].paint.rectangle.color);
        node.style.material = .flat;
        try node.paint(c, .{}, false);
        try t.expectEqual(.flat, list.commands.items[1].paint.rectangle.material);
        node.override_material = .satin;
        try node.paint(c, .{}, false);
        try t.expectEqual(.satin, list.commands.items[2].paint.rectangle.material);
    }
}
