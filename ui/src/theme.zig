//! Immutable foreground and control colours. Every draw list chooses its
//! own palette so an editor, a detached panel or a preview can render alone.
const std = @import("std");
const Icon = @import("components/icons.zig").Icon;
pub const Color = [4]f32;

pub fn rgb(hex: u24) Color {
    return .{
        @as(f32, @floatFromInt(hex >> 16)) / 255,
        @as(f32, @floatFromInt((hex >> 8) & 255)) / 255,
        @as(f32, @floatFromInt(hex & 255)) / 255,
        1,
    };
}

/// Use a functional group for an icon whose meaning depends on the host.
/// Utility controls are deliberately quiet. Selection stays on the surface.
pub const IconGroup = enum {
    neutral,
    execution,
    structure,
    workspace,
    search,
    console,
    vcs,
    settings,
    warning,
    danger,

    pub fn of(glyph: Icon) IconGroup {
        return switch (glyph) {
            .executable_file, .call_stack, .registers, .machine_code, .entry_point, .application, .cube, .hammer, .play, .play_outline, .debug, .flask, .crosshair, .step_over, .step_into, .step_out, .instructions, .check_circle => .execution,
            .visualization, .inheritance, .record_layout, .flow_graph, .section_layout, .program_segments, .data_directories, .symbol_table, .histogram, .global_symbol, .local_symbol, .file_details => .structure,
            .comment, .format_document, .word_wrap, .multi_row_tabs, .tabs, .definition, .type_symbol, .class_type, .interface_type, .basic_block, .flow_branch, .return_flow, .fold_all, .unfold_all => .structure,
            .folder_add, .file_list, .workspace, .duplicate_line, .select_all => .workspace,
            .references => .search,
            .thread => .execution,
            .clear_list => .console,
            .home, .file_start, .new_project, .library, .archive, .object_file, .save_as, .rename => .workspace,
            .binary_file, .export_symbol => .console,
            .image, .import_symbol => .search,
            .outline, .bookmark, .flag, .pin, .tree, .node_graph, .layers, .code, .function, .variable => .structure,
            .browser, .folder, .folder_open, .folder_back, .folder_front, .open, .files, .new_file, .save, .database => .workspace,
            .search, .funnel, .info => .search,
            .terminal, .log, .server, .pulse, .memory => .console,
            .branch => .vcs,
            .tools, .settings, .palette, .sliders, .sliders_h => .settings,
            .sun, .warning, .bell, .star, .pause => .warning,
            .trash, .lock, .error_circle, .stop, .mute => .danger,
            else => .neutral,
        };
    }
};

pub const Theme = enum {
    dark,
    light,

    pub fn colors(self: Theme) *const Palette {
        return switch (self) {
            .dark => &dark_palette,
            .light => &light_palette,
        };
    }

    /// Scroll indicators are blended on top of their actual panel. Vulkan
    /// blends in linear light, so a dark surface needs much less opacity.
    pub fn scrollThumb(self: Theme, heat: f32, held: bool) Color {
        const hover = std.math.clamp(heat, 0, 1);
        var color = self.tone(0x74777c, 0x626b79);
        color[3] = switch (self) {
            .dark => if (held) 0.53 else 0.16 + hover * 0.17,
            .light => if (held) 0.54 else 0.21 + hover * 0.17,
        };
        return color;
    }

    /// Colors have at least 3:1 contrast on menu, selection and bar surfaces.
    pub fn iconGroupColor(self: Theme, group: IconGroup) Color {
        return switch (group) {
            .execution => self.tone(0x7cd89d, 0x196b3d),
            .structure => self.tone(0xc5aeed, 0x674398),
            .workspace => self.tone(0xe9b57e, 0x874a13),
            .search => self.tone(0x88bdfa, 0x175d9d),
            .console => self.tone(0x75cfd7, 0x0a6675),
            .vcs => self.tone(0xed9eb8, 0x8b3b67),
            .settings => self.tone(0xa9bbd6, 0x445c83),
            .warning => self.tone(0xf2c375, 0x805009),
            .danger => self.tone(0xfa9195, 0x9d2941),
            .neutral => self.colors().sub,
        };
    }

    /// Brand assets and language badges keep their established colors.
    pub fn iconColor(self: Theme, glyph: Icon) Color {
        return switch (glyph) {
            .c => self.tone(0xa9bacd, 0x49647f),
            .cpp => self.tone(0x78afe4, 0x00599c),
            .python => self.tone(0xffdb55, 0x346c9c),
            .java => self.tone(0xe99c88, 0x9d2941),
            .mark => self.tone(0xc3a3f2, 0x7542aa),
            .zig => self.tone(0xe9aa77, 0x8b461b),
            .javascript => self.tone(0xf1d54b, 0x8d680c),
            .react => self.tone(0x6edbf8, 0x006e8b),
            .vue => self.tone(0x56c79a, 0x157653),
            .nodejs => self.tone(0x94d170, 0x41752a),
            .shell, .csv => self.tone(0x95d991, 0x276828),
            .rust => self.tone(0xe2e2e2, 0x242424),
            else => self.iconGroupColor(.of(glyph)),
        };
    }

    /// Component-specific colour pairs that don't have a shared UI role.
    pub fn tone(self: Theme, comptime dark_rgb: u24, comptime light_rgb: u24) Color {
        return if (self == .dark) comptime rgb(dark_rgb) else comptime rgb(light_rgb);
    }
};

pub const Palette = struct {
    ink: Color,
    sub: Color,
    muted: Color,
    dim: Color,
    line: Color,
    edge: Color,
    surface: Color,
    field: Color,
    bar: Color,
    popup: Color,
    menu: Color,
    menu_selection: Color,
    selected: Color,
    focus: Color,
    switch_on: Color,
    switch_off: Color,
    on_primary: Color,
    gold: Color,
    primary: Color,
    accent: Color,
    success: Color,
    aqua: Color,
    sky: Color,
    lilac: Color,
    red: Color,
};

const dark_palette = Palette{
    .ink = rgb(0xe7e7e9),
    .sub = rgb(0xbebec2),
    .muted = rgb(0x96969c),
    .dim = rgb(0x818181),
    .line = rgb(0x303033),
    .edge = rgb(0x3b3b3f),
    .surface = rgb(0x252526),
    .field = rgb(0x101011),
    .bar = rgb(0x202227),
    .popup = rgb(0x24252a),
    .menu = rgb(0x191a1d),
    .menu_selection = rgb(0x505050),
    .selected = rgb(0x565656),
    .focus = rgb(0xb4b4b4),
    .switch_on = rgb(0x858585),
    .switch_off = rgb(0x515151),
    .on_primary = rgb(0xe7e7e9),
    .gold = rgb(0xf8bb69),
    .primary = rgb(0x0070e0),
    .accent = rgb(0x459eff),
    .success = rgb(0x63d672),
    .aqua = rgb(0x69d1c7),
    .sky = rgb(0x87bdfb),
    .lilac = rgb(0xc1a5f4),
    .red = rgb(0xff8890),
};

const light_palette = Palette{
    .ink = rgb(0x1c2636),
    .sub = rgb(0x354155),
    .muted = rgb(0x505f73),
    .dim = rgb(0x637286),
    .line = rgb(0xd0d7e1),
    .edge = rgb(0xbdc7d5),
    .surface = rgb(0xf9fbfe),
    .field = rgb(0xffffff),
    .bar = rgb(0xedf0f6),
    .popup = rgb(0xf1f3f8),
    .menu = rgb(0xffffff),
    .menu_selection = rgb(0xe7e7e7),
    .selected = rgb(0xe1e1e1),
    .focus = rgb(0x595959),
    .switch_on = rgb(0x575757),
    .switch_off = rgb(0xb4b4b4),
    .on_primary = rgb(0xffffff),
    .gold = rgb(0x91500d),
    .primary = rgb(0x0868c5),
    .accent = rgb(0x075fb6),
    .success = rgb(0x156e38),
    .aqua = rgb(0x05695f),
    .sky = rgb(0x175c9f),
    .lilac = rgb(0x704398),
    .red = rgb(0xb02039),
};

const channel = @import("srgb.zig").channel;
pub fn luminance(c: Color) f32 {
    return 0.2126 * channel(c[0]) + 0.7152 * channel(c[1]) + 0.0722 * channel(c[2]);
}
pub fn contrast(a: Color, b: Color) f32 {
    const x = luminance(a);
    const y = luminance(b);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

/// The crossover of black and white contrast on an opaque sRGB swatch.
pub fn onColor(background: Color) Color {
    return if (luminance(background) > 0.179) rgb(0x000000) else rgb(0xffffff);
}

test "functional groups use one swatch per job in either theme" {
    const t = std.testing;
    for ([_]Theme{ .dark, .light }) |theme| {
        for ([_]Icon{ .hammer, .debug, .play_outline, .crosshair, .application, .flask, .step_into }) |glyph|
            try t.expectEqual(theme.iconGroupColor(.execution), theme.iconColor(glyph));
        try t.expectEqual(theme.iconColor(.outline), theme.iconColor(.bookmark));
        try t.expectEqual(theme.iconColor(.log), theme.iconColor(.terminal));
        try t.expectEqual(theme.colors().sub, theme.iconColor(.close));
        const groups = std.enums.values(IconGroup);
        for (groups, 0..) |group, i| {
            const color = theme.iconGroupColor(group);
            for (groups[0..i]) |previous| try t.expect(!std.meta.eql(color, theme.iconGroupColor(previous)));
        }
    }
}

test "selected surfaces are neutral and retain contrast for every icon family" {
    for ([_]Theme{ .dark, .light }) |theme| {
        const p = theme.colors();
        try std.testing.expect(if (theme == .dark)
            luminance(p.menu) < luminance(p.popup)
        else
            luminance(p.menu) > luminance(p.popup));
        try std.testing.expect(contrast(p.menu, p.menu_selection) >= 1.2);
        try std.testing.expect(contrast(p.ink, p.menu_selection) >= 4.5);
        try std.testing.expect(p.selected[0] == p.selected[1] and p.selected[1] == p.selected[2]);
        try std.testing.expect(contrast(p.ink, p.selected) >= 4.5);
        for (std.enums.values(Icon)) |kind| {
            const color = theme.iconColor(kind);
            try std.testing.expect(contrast(color, p.selected) >= 3);
            try std.testing.expect(contrast(color, p.bar) >= 3);
            try std.testing.expect(contrast(color, p.menu_selection) >= 3);
        }
    }
}

test "scrollbar contrast stays low at rest and increases on hover and drag" {
    const t = std.testing;
    for ([_]Theme{ .dark, .light }) |theme| {
        const p = theme.colors();
        const idle = theme.scrollThumb(0, false);
        const hover = theme.scrollThumb(1, false);
        const drag = theme.scrollThumb(0, true);
        try t.expect(idle[3] < hover[3] and hover[3] < drag[3]);
        for ([_]Color{ p.surface, p.field, p.popup, p.bar }) |bg| {
            const delta = luminance(idle) - luminance(bg);
            const ratio = (luminance(bg) + 0.05 + delta * idle[3]) / (luminance(bg) + 0.05);
            const relative = @max(ratio, 1.0 / ratio);
            try t.expect(relative > 1.1 and relative < 1.6);
            try t.expect(if (theme == .dark) delta > 0 else delta < 0);
        }
    }
}

test "text and functional accents stay readable on both surfaces" {
    for ([_]Theme{ .dark, .light }) |theme| {
        const p = theme.colors();
        for ([_]Color{ p.lilac, p.aqua, p.sky, p.gold }) |swatch| try std.testing.expect(contrast(swatch, onColor(swatch)) >= 4.5);
        for ([_]Color{ p.field, p.surface, p.bar, p.popup, p.menu }) |bg| {
            try std.testing.expect(contrast(p.ink, bg) >= 7);
            try std.testing.expect(contrast(p.sub, bg) >= 4.5);
            for ([_]Color{ p.muted, p.accent, p.success, p.red, p.gold, p.sky, p.lilac, p.aqua }) |fg| {
                try std.testing.expect(contrast(fg, bg) >= 3);
            }
        }
        try std.testing.expect(contrast(p.ink, p.selected) >= 4.5);
    }
}
