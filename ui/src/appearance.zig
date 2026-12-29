//! A value describing one view. The host owns the optional palette and rules.
//! No global mutable theme and no allocation, string parsing or hashing on paint.
const std = @import("std");
const appearance = @import("theme.zig");
const Material = @import("shaders/material.zig").Material;
const Color = appearance.Color;
const Self = @This();
pub const State = @import("components/state.zig");

pub const ButtonStyle = enum { tactile, flat };
pub const Light = @import("shaders/lighting.zig").Light;
/// Content retains the matte grain without inheriting the light on the
/// surrounding chrome. Window furniture opts in by role below.
pub const panel_response: f32 = 0;

/// Independent of the colour palette. Only theme-aware surfaces use these
/// defaults. Literal ZSS materials and explicit button styles still work.
pub const RenderStyle = enum {
    mica,
    matte,
    minimal,

    pub const default: RenderStyle = .matte;

    // A retired preset must not invalidate the user's other preferences.
    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!RenderStyle {
        const name = try std.json.innerParse([]const u8, a, source, options);
        return std.meta.stringToEnum(RenderStyle, name) orelse .default;
    }

    pub fn chrome(self: RenderStyle) Material {
        return switch (self) {
            .mica => .mica_alt,
            .matte => .matte,
            .minimal => .flat,
        };
    }

    pub fn matteColor(theme: appearance.Theme) Color {
        return theme.tone(0x282826, 0xe4e4e2);
    }
};

theme: appearance.Theme = .dark,
render_style: RenderStyle = .default,
light_mode: Light.Mode = .dynamic,
button_style: ?ButtonStyle = null,
palette: ?*const appearance.Palette = null,
sheet: ?*const Sheet = null,
/// An optional, final layer of host-supplied rules, in declaration order.
overrides: []const Rule = &.{},
local: ?*const Rule = null,
/// Inherited text has lower priority than a component rule or an ID.
text_color: ?Color = null,
text_size: ?f32 = null,

pub fn colors(self: Self) *const appearance.Palette {
    if (self.palette) |palette| return palette;
    if (self.sheet) |sheet| if (sheet.palettes) |*palettes| return &palettes[@backingInt(self.theme)];
    return self.theme.colors();
}

pub fn buttonStyle(self: Self) ButtonStyle {
    return self.button_style orelse if (self.render_style == .minimal) .flat else .tactile;
}

/// Semantic roles are shared by retained widgets, direct painters and ZSS.
/// A hyphen in a ZSS selector maps to an underscore here.
pub const Role = enum {
    chrome,
    panel,
    toolbar,
    sidebar,
    footer,
    card,
    badge,
    chart,
    graph,
    popup,
    dialog,
    menu,
    menu_item,
    selection,
    list_item,
    button,
    primary_button,
    danger_button,
    tool_button,
    toolbar_button,
    toolbar_dropdown,
    key,
    compact_key,
    knob,
    field,
    dropdown,
    toggle_group,
    segment,
    indicator,
    toggle,
    rail,
    fader,
    grip,
    dial,
    dial_tick,
    progress,
    swatch,
    picker,
    hint,
    terminal,
    tool_hover,
};

pub const Style = struct {
    background: Color,
    color: Color,
    border: Color,
    material: Material,
    /// null means the painter chooses the radius from its geometry.
    radius: ?f32 = null,
    font_size: ?f32 = null,
    intensity: f32 = 1,
    /// Amount of incident light received by a matte surface, separate from grain.
    light_response: f32 = panel_response,

    pub fn corner(self: Style, fallback: f32) f32 {
        return @max(0, self.radius orelse fallback);
    }
};

pub const When = enum {
    base,
    selected,
    open,
    hover,
    focus,
    pressed,
    invalid,
    disabled,

    fn matches(self: When, state: State) bool {
        return switch (self) {
            .base => true,
            .selected => state.selected,
            .open => state.expanded,
            .hover => state.hovered and !state.disabled,
            .focus => state.focused and !state.disabled,
            .pressed => state.pressed and !state.disabled,
            .invalid => state.invalid,
            .disabled => state.disabled,
        };
    }
};

/// Sparse patches leave every unspecified property untouched. A shared
/// color replaces both scheme variants unless a light value is supplied.
pub const Patch = struct {
    background: ?Color = null,
    @"background-light": ?Color = null,
    color: ?Color = null,
    @"color-light": ?Color = null,
    @"border-color": ?Color = null,
    @"border-color-light": ?Color = null,
    @"border-radius": ?f32 = null,
    @"font-size": ?f32 = null,
    material: ?Material = null,
    intensity: ?f32 = null,

    pub fn apply(self: *const Patch, theme: appearance.Theme, out: *Style) void {
        const light = theme == .light;
        if ((if (light) self.@"background-light" else null) orelse self.background) |v| out.background = v;
        if ((if (light) self.@"color-light" else null) orelse self.color) |v| out.color = v;
        if ((if (light) self.@"border-color-light" else null) orelse self.@"border-color") |v| out.border = v;
        if (self.@"border-radius") |v| out.radius = @max(0, v);
        if (self.@"font-size") |v| out.font_size = std.math.clamp(v, 1, 256);
        if (self.material) |v| out.material = v;
        if (self.intensity) |v| out.intensity = std.math.clamp(v, 0, 1);
    }
};

pub const Rule = struct {
    role: Role,
    preset: ?RenderStyle = null,
    when: When = .base,
    patch: Patch,

    fn apply(rule: *const Rule, view: Self, state: State, out: *Style) void {
        if (rule.preset) |preset| if (preset != view.render_style) return;
        if (rule.when.matches(state)) rule.patch.apply(view.theme, out);
    }
};

/// Owned by a Context or by a standalone stylesheet. Only the matching
/// role and its explicit ancestors are visited, even for large lists.
pub const Sheet = struct {
    pub const count = @typeInfo(Role).@"enum".field_names.len;
    pub const Entry = struct {
        parent: ?Role = null,
        rules: std.ArrayList(Rule) = .empty,
    };
    entries: [count]Entry = @splat(.{}),
    active: bool = false,
    palettes: ?[2]appearance.Palette = null,

    pub fn deinit(self: *Sheet, allocator: std.mem.Allocator) void {
        for (&self.entries) |*entry| entry.rules.deinit(allocator);
        self.* = .{};
    }

    fn apply(self: *const Sheet, role: Role, view: Self, state: State, result: *Style, depth: usize) void {
        const entry = &self.entries[@backingInt(role)];
        if (entry.parent) |parent| {
            if (depth < count) self.apply(parent, view, state, result, depth + 1);
        }
        for (entry.rules.items) |*rule| rule.apply(view, state, result);
    }
};

pub fn style(self: Self, role: Role) Style {
    return self.resolve(role, .{});
}

pub fn resolve(self: Self, role: Role, state: State) Style {
    var result = self.defaults(role, state);
    self.cascade(role, state, &result);
    return result;
}

/// For controls whose host provides the field or track color. Matte uses
/// the preset tint for its recessed wells. Explicit rules still win.
pub fn well(self: Self, role: Role, state: State, tint: Color) Style {
    var result = self.defaults(role, state);
    if (result.material == .flat and !state.disabled) result.background = tint;
    self.cascade(role, state, &result);
    return result;
}

/// Layout tints override general rules. Matte chrome always shares a single
/// neutral tint across all window bars, overridable through @chrome.matte.
pub fn resolveSurface(self: Self, role: Role, base: Color, radius: f32, intensity: f32, layout_tint: ?Color) Style {
    var result = self.defaults(role, .{});
    const shared_chrome = role == .chrome and result.material == .matte;
    if (shared_chrome) {
        result.background[3] = base[3];
    } else result.background = base;
    result.radius = radius;
    result.intensity = intensity;
    self.cascade(role, .{}, &result);
    if (!shared_chrome) result.background = layout_tint orelse result.background;
    return result;
}

fn cascade(self: Self, role: Role, state: State, result: *Style) void {
    if (self.sheet) |sheet| sheet.apply(role, self, state, result, 0);
    for (self.overrides) |*rule| if (rule.role == role) rule.apply(self, state, result);
    if (self.local) |rule| if (rule.role == role) rule.apply(self, state, result);
    if (role != .chrome and (result.material == .mica or result.material == .mica_alt)) result.material = .flat;
}

fn mix(a: Color, b: Color, factor: f32) Color {
    var out: Color = undefined;
    inline for (0..4) |i| out[i] = a[i] + (b[i] - a[i]) * factor;
    return out;
}

fn defaults(self: Self, role: Role, state: State) Style {
    const t = self.theme;
    const p = self.colors();
    const matte = self.render_style == .matte;
    const tactile = self.buttonStyle() == .tactile;
    const raised = tactile and matte;
    const finish: Material = if (matte) .matte else .flat;
    const selection = if (matte) t.tone(0x535350, 0xe1e1df) else p.selected;
    var s = Style{
        .background = p.surface,
        .color = p.ink,
        .border = p.edge,
        .material = finish,
    };
    switch (role) {
        .chrome, .toolbar => {
            s.light_response = 1;
            s.background = if (matte) RenderStyle.matteColor(t) else p.bar;
            if (role == .chrome) s.material = self.render_style.chrome();
        },
        .panel => {},
        .sidebar => {
            s.background = if (matte) t.tone(0x222220, 0xececea) else t.tone(0x1b1c1f, 0xeff2f7);
            s.intensity = 0.67;
        },
        .footer, .terminal => {
            s.background = if (matte) t.tone(0x222220, 0xeaeae7) else t.tone(0x191b1e, 0xf0f3f9);
            s.intensity = 0.65;
        },
        .card => {
            s.background = if (state.selected) selection else if (matte) t.tone(0x2b2b29, 0xfafaf8) else t.tone(0x262628, 0xfdfefe);
            s.border = if (state.selected) p.focus else mix(p.line, p.muted, state.hoverAmount() * 0.8);
            s.intensity = 0.66;
        },
        .badge => {
            s.background = if (matte) t.tone(0x1f1f1d, 0xe4e4df) else t.tone(0x1f1f21, 0xe1e9f3);
            s.intensity = 0.5;
        },
        .chart => {
            s.background = if (matte) t.tone(0x171716, 0xf9f9f7) else t.tone(0x111111, 0xfafcfe);
            s.intensity = 0.4;
        },
        .graph => {
            s.background = if (matte) t.tone(0x1d1d1b, 0xf1f1ef) else t.tone(0x202124, 0xe9edf3);
            s.border = if (matte) t.tone(0x363633, 0xcdcdca) else t.tone(0x35373b, 0xc1cad8);
            s.intensity = 0.52;
        },
        .dialog => {
            s.light_response = 0.45;
            s.background = if (matte) t.tone(0x282826, 0xeeeeec) else p.popup;
            if (matte) s.border = t.tone(0x484845, 0xc9c9c6);
            s.intensity = 0.86;
        },
        .menu, .popup => {
            const tray = matte and role == .menu;
            s.light_response = if (tray) 0.33 else 0.18;
            s.background = if (role == .menu)
                (if (matte) t.tone(0x1b1b1a, 0xfdfdfc) else p.menu)
            else if (matte) t.tone(0x272725, 0xf3f3f1) else p.popup;
            s.intensity = if (tray) 0.94 else 0.78;
            if (tray) s.radius = 9;
        },
        .menu_item => {
            const hot = state.hovered and !state.disabled;
            s.background = if (hot) p.menu_selection else .{ 0, 0, 0, 0 };
            s.color = if (hot or state.selected) p.ink else p.sub;
            s.intensity = 0.58;
            if (matte) {
                s.radius = 14;
                if (hot or state.selected) {
                    s.material = .matte_control;
                    s.background = if (hot) t.tone(0x494947, 0xe0e0dc) else t.tone(0x323230, 0xefefeb);
                    s.intensity = if (hot) 0.92 else 0.58;
                }
            }
        },
        .selection => {
            s.background = selection;
            s.intensity = 0.54;
        },
        .list_item => {
            s.background = if (t == .dark) .{ 1, 1, 1, 0.047 } else if (matte) appearance.rgb(0xfcfcfa) else appearance.rgb(0xffffff);
            s.border = if (matte) appearance.rgb(0xd5d5d2) else appearance.rgb(0xd5dbe3);
            s.intensity = 0.55;
        },
        .toolbar_button, .toolbar_dropdown => {
            const selector = role == .toolbar_dropdown;
            // Keep the window material continuous behind the glyphs. Matte
            // shares the normal button treatment, Mica shows a translucent
            // wash, and minimal only paints a surface on interaction.
            if (raised) return self.resolve(if (selector) .dropdown else .tool_button, state);
            const mica = self.render_style == .mica;
            s.material = .flat;
            s.radius = if (mica) 6 else 4;
            const active = state.selected or state.expanded or state.focused;
            const heat = @max(state.hoverAmount(), state.pressAmount(), @as(f32, if (active) 1 else 0));
            if (selector and mica) {
                s.background = t.tone(0x252732, 0xffffff);
                s.background[3] = 0.39 + heat * 0.29;
            } else {
                s.background = t.tone(0xffffff, 0x191b26);
                s.background[3] = (if (mica) @as(f32, 0.065) else 0) + heat * 0.11;
            }
            s.border = p.ink;
            s.border[3] = if (mica) 0.13 else heat * 0.12;
        },
        .button, .primary_button, .danger_button, .tool_button, .dropdown, .key, .compact_key => {
            s.material = if (!tactile) .flat else if (role == .key or role == .compact_key or self.render_style == .mica) .keycap else .button_cap;
            s.background = if (s.material == .button_cap) t.tone(0x333331, 0xeff0ee) else if (raised) t.tone(0x434340, 0xe5e5e2) else t.tone(0x505258, 0xe0e3e8);
            switch (role) {
                .primary_button, .danger_button => {
                    s.color = if (raised) appearance.rgb(0xfafaf7) else p.on_primary;
                    s.background = if (role == .danger_button)
                        (if (raised) t.tone(0x963c39, 0x933834) else t.tone(0xb1323d, 0xad242f))
                    else if (raised) t.tone(0x595955, 0x50504d) else t.tone(0x1766b6, 0x1668ba);
                },
                .dropdown => {
                    s.background = if (raised) t.tone(0x41413f, 0xeff0ed) else t.tone(0x333539, 0xedeff2);
                    s.radius = 16;
                    s.border = if (raised) t.tone(0x21211f, 0xc8c8c4) else p.edge;
                },
                .tool_button => {
                    if (state.selected) s.background = selection else if (self.render_style == .mica) s.background = t.tone(0x35363a, 0xe6e9ed);
                },
                .compact_key => {
                    s.background = if (matte) t.tone(0x3c3c39, 0xeaeae7) else t.tone(0x35363a, 0xe6e9ed);
                    s.radius = 3.5;
                },
                else => {},
            }
        },
        .toggle_group => {
            s.material = if (matte) .matte_control else .flat;
            s.background = if (matte) t.tone(0x1b1b19, 0xdadad7) else t.tone(0x202125, 0xe8ebf0);
            s.radius = 15;
            s.intensity = 0.85;
        },
        .segment => {
            s.material = if (!tactile) .flat else if (matte) .button_cap else .keycap;
            s.background = if (state.selected) (if (matte) t.tone(0x494947, 0xeff0ed) else p.selected) else .{ 0, 0, 0, 0 };
            s.color = if (state.selected or state.hovered) p.ink else p.sub;
            s.radius = 13;
            s.intensity = if (matte) 1 else 0.55;
        },
        .knob, .indicator => {
            s.material = if (self.render_style == .minimal) .flat else .control_knob;
            s.background = if (role == .knob)
                (if (matte) t.tone(0xe6e5df, 0xf9f9f6) else appearance.rgb(0xf1f2f4))
            else if (state.selected) (if (matte) t.tone(0x73736e, 0x585855) else t.tone(0x696d73, 0x54575b)) else if (matte) t.tone(0x41413e, 0xe5e5e2) else t.tone(0x47494e, 0xe5e8ec);
        },
        .toggle => {
            s.color = p.sub;
            s.background = if (state.selected) (if (matte) t.tone(0x888882, 0x5a5a57) else p.switch_on) else if (matte) t.tone(0x31312e, 0xc8c8c5) else p.switch_off;
            s.border = if (matte) t.tone(0x181816, 0xf9f9f7) else p.edge;
        },
        .field => {
            s.light_response = 0.08;
            s.background = if (state.disabled) (if (matte) t.tone(0x242422, 0xeaeae8) else p.surface) else if (matte) t.tone(0x191918, 0xf9f9f7) else p.field;
            s.border = if (state.invalid) p.red else if (state.focused and !state.disabled) p.focus else if (state.hovered and !state.disabled) p.dim else p.edge;
            s.intensity = 0.47;
        },
        .rail => s.background = if (matte) t.tone(0x30302d, 0xd1d1ce) else p.field,
        .fader => {
            s.material = if (self.render_style == .minimal) .flat else .fader_track;
            s.background = t.tone(0x070707, 0xb7b8b7);
            s.color = p.sub;
        },
        .grip => {
            s.material = if (self.render_style == .minimal) .flat else .fader_grip;
            s.background = t.tone(0x363635, 0xededeb);
            s.color = t.tone(0x10100f, 0x898986);
        },
        .dial => {
            s.material = if (self.render_style == .minimal) .flat else .dial;
            s.background = t.tone(0x373735, 0xe1e2df);
            s.color = t.tone(0xe5e5de, 0x393a38);
            s.border = t.tone(0x10100f, 0x939591);
        },
        .dial_tick => {
            s.material = .flat;
            s.color = if (state.selected) t.tone(0xc6c8c7, 0x494e50) else t.tone(0x5f605e, 0xacaeac);
        },
        .progress => s.background = if (matte) p.focus else p.accent,
        .swatch => s.border = p.line,
        .picker => {
            s.background = if (matte) t.tone(0x1c1c1a, 0xfafaf8) else t.tone(0x191b1e, 0xffffff);
            s.border = p.line;
            s.intensity = 0.5;
        },
        .hint => {
            s.background = if (matte) t.tone(0x222220, 0xefefec) else t.tone(0x202226, 0xf1f4f8);
            s.intensity = 0.65;
        },
        .tool_hover => {
            s.light_response = 0.18;
            s.material = if (matte) .matte else if (self.render_style == .minimal) .flat else .metal;
            s.background = if (state.pressed) p.ink else p.sub;
            s.intensity = 0.45;
        },
    }
    s.font_size = self.text_size;
    s.color = if (state.disabled) p.dim else self.text_color orelse s.color;
    return s;
}

test "matte menu labels stay legible on the tray, checked seat and active cap" {
    const t = std.testing;
    for (std.meta.tags(appearance.Theme)) |theme| {
        const view: Self = .{ .theme = theme, .render_style = .matte };
        const menu = view.resolve(.menu, .{ .expanded = true });
        for ([_]State{ .{}, .{ .selected = true }, .{ .hovered = true }, .{ .selected = true, .hovered = true, .pressed = true } }) |state| {
            const row = view.resolve(.menu_item, state);
            const surface = if (row.background[3] > 0) row.background else menu.background;
            try t.expect(appearance.contrast(row.color, surface) >= 4.5);
            if (state.hovered or state.selected) try t.expectEqual(.matte_control, row.material);
        }
        const disabled = view.resolve(.menu_item, .{ .hovered = true, .disabled = true });
        try t.expectEqual(@as(f32, 0), disabled.background[3]);
    }
}

test "toolbar roles follow material and interaction without affecting normal buttons" {
    const t = std.testing;
    for ([_]appearance.Theme{ .dark, .light }) |theme| {
        const matte: Self = .{ .theme = theme, .render_style = .matte };
        const mica: Self = .{ .theme = theme, .render_style = .mica };
        const minimal: Self = .{ .theme = theme, .render_style = .minimal };
        for ([_]Role{ .toolbar_button, .toolbar_dropdown }) |role| {
            try t.expectEqual(.button_cap, matte.style(role).material);
            try t.expectEqual(.flat, mica.style(role).material);
            try t.expectEqual(.flat, minimal.style(role).material);
            try t.expectEqual(@as(f32, 0), minimal.style(role).background[3]);
            try t.expect(mica.style(role).background[3] < 0.5);
            try t.expect(minimal.resolve(role, .{ .hovered = true }).background[3] > 0);
        }
        try t.expectEqual(.keycap, mica.style(.tool_button).material);
    }
}

test "matte data surfaces retain their grain without receiving the window light" {
    const t = std.testing;
    for ([_]appearance.Theme{ .dark, .light }) |theme| {
        const view = Self{ .theme = theme, .render_style = .matte };
        for ([_]Role{ .panel, .sidebar, .card, .badge, .footer, .list_item, .selection, .chart, .graph, .terminal }) |role| {
            for ([_]State{ .{}, .{ .selected = true }, .{ .hovered = true } }) |state| {
                const surface = view.resolve(role, state);
                try t.expectEqual(.matte, surface.material);
                try t.expect(surface.intensity > 0);
                try t.expectEqual(@as(f32, 0), surface.light_response);
            }
        }
        for ([_]Role{ .chrome, .toolbar, .field }) |role| {
            const surface = view.style(role);
            try t.expectEqual(.matte, surface.material);
            try t.expect(surface.light_response > 0);
        }
    }
}
