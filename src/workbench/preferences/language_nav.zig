//! Shared navigation and scrolling for the two language preference panels.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Lang = @import("../../languages/registry.zig").Language;
const rect = ui.rect;
const f = ui.f;
pub const Section = enum { colors, paths };
pub const Target = struct { section: Section, lang: ?Lang };
const groups = [_]?Lang{
    null,
    .zig,
    .zon,
    .c,
    .cpp,
    .go,
    .rust,
    .csharp,
    .java,
    .python,
    .typescript,
    .shell,
    .powershell,
    .assembly,
    .llvm_ir,
    .mlir,
    .mir,
    .cmake,
    .gradle,
    .maven,
    .toml,
    .json,
    .yaml,
    .csv,
    .html,
    .css,
    .xml,
    .markdown,
    .zss,
    .plain,
};

test "all language servers and all color schemes are reachable exactly once" {
    for (std.meta.tags(Lang)) |lang| {
        try std.testing.expectEqual(1, std.mem.countScalar(?Lang, &groups, lang));
    }
}

pub fn title(lang: ?Lang) []const u8 {
    if (lang == .typescript) return "JavaScript / TS";
    return if (lang) |l| if (l == .plain) translate(.plain_text) else l.label() else translate(.common);
}

pub fn icon(lang: ?Lang) ui.Icon {
    return if (lang) |l| @import("../icons.zig").language(l) else .palette;
}

pub fn tint(c: ui.Canvas, lang: ?Lang) ui.Color {
    return c.list.theme.iconColor(icon(lang));
}

fn navigationLabel(section: Section, lang: ?Lang) []const u8 {
    return if (section == .paths and lang == null) translate(.global) else title(lang);
}

fn navigationIcon(section: Section, lang: ?Lang) ui.Icon {
    return if (section == .paths and lang == null) .settings else icon(lang);
}

fn centered(c: ui.Canvas, r: ui.Rect, section: Section, lang: ?Lang, size: f32, ink: ui.Color) !void {
    const label = navigationLabel(section, lang);
    const w = @ceil(c.font(.ui, size).width(label));
    if (w + 20 > r.width) return c.center(r, label, size, ink);
    const x = @floor(ui.cx(r) - (w + 18) / 2);
    const glyph = navigationIcon(section, lang);
    try c.icon(rect(x, r.y, 15, r.height), glyph, 14, c.list.theme.iconColor(glyph));
    try c.label(rect(x + 18, r.y, w + 1, r.height), label, size, ink);
}

pub const List = struct {
    scroll: Scroll = .{},
    current: ?Lang = null,

    pub fn paint(self: *List, c: ui.Canvas, b: ui.Rect, section: Section, selected: ?Lang) !ui.Rect {
        const entries: []const ?Lang = &groups;
        const colors = c.colors();
        const vertical = b.width >= if (section == .colors) @as(f32, 620) else 486;
        if (!vertical or b.height < 135) {
            if (c.interactive) self.scroll.view = .{};
            const cols = std.math.clamp(ui.index(b.width / 64), 1, groups.len);
            const rows = (groups.len + cols - 1) / cols;
            if (rows > 2 or b.height < 340) {
                const y = b.y + 4;
                const i = std.mem.findScalar(?Lang, entries, selected) orelse 0;
                const prev = groups[(i + groups.len - 1) % groups.len];
                const next = groups[(i + 1) % groups.len];
                try c.tool(rect(b.x + 4, y, 26, 24), .{ .language_group = .{ .section = section, .lang = prev } }, .left, navigationLabel(section, prev), false);
                try c.tool(rect(ui.right(b) - 30, y, 26, 24), .{ .language_group = .{ .section = section, .lang = next } }, .right, navigationLabel(section, next), false);
                try centered(c, rect(b.x + 31, y, b.width - 62, 24), section, selected, 13, colors.ink);
                return rect(b.x, b.y + 33, b.width, b.height - 33);
            }
            const w = (b.width - 12) / f(cols);
            var highlight = c.listHighlight(@src(), .{ .gap = 2 });
            for (groups, 0..) |lang, i| {
                const cell = rect(b.x + 6 + f(i % cols) * w, b.y + 4 + f(i / cols) * 27, w - 2, 25);
                _ = try c.listItem(&highlight, cell, .{ .language_group = .{ .section = section, .lang = lang } }, navigationLabel(section, lang));
                if (lang == selected) try c.rowSelection(cell, 4);
                try centered(c, cell, section, lang, 11.8, if (lang == selected) colors.ink else colors.sub);
            }
            try highlight.paint();
            const h = f(rows) * 27 + 7;
            try c.hline(b.x, b.y + h - 1, b.width, colors.line);
            return rect(b.x, b.y + h, b.width, b.height - h);
        }
        const w = std.math.clamp(@floor(b.width * 0.18), 136, 180);
        const nav = rect(b.x, b.y, w, b.height);
        try c.coat(nav, c.tone(0x19191b, 0xeff1f4), 0, 0.6);
        try c.vline(ui.right(nav) - 1, nav.y, nav.height, colors.line);
        try c.label(rect(nav.x + 16, nav.y + 8, w - 28, 25), translate(.language), 11.5, colors.muted);
        const view = rect(b.x, b.y + 36, w - 1, b.height - 40);
        const area = c.clipped(view);
        const step = std.math.clamp(@floor(view.height / f(groups.len)), 25, 34);
        const total = step * f(groups.len);
        if (c.interactive and (self.current != selected or self.scroll.view.height != view.height)) {
            const target = f(std.mem.findScalar(?Lang, entries, selected) orelse 0) * step;
            self.scroll.offset = @min(target, @max(self.scroll.offset, target + step - view.height));
            self.current = selected;
        }
        const origin = try self.scroll.begin(area, .{ .pref_scroll = if (section == .colors) .color_list else .language_list }, view, total);
        var highlight = area.listHighlight(@src(), .{ .gap = 2, .radius = 5 });
        for (groups, 0..) |lang, i| {
            const r = rect(b.x + 6, origin + f(i) * step, w - (if (total > view.height) @as(f32, 18) else 13), step - 2);
            if (ui.bottom(r) <= view.y or r.y >= ui.bottom(view)) continue;
            if (lang == selected) try area.rowSelection(r, 5);
            const label = navigationLabel(section, lang);
            const glyph = navigationIcon(section, lang);
            const heat = try area.listItem(&highlight, r, .{ .language_group = .{ .section = section, .lang = lang } }, label);
            try area.icon(rect(r.x + 6, r.y, 18, r.height), glyph, 15, c.list.theme.iconColor(glyph));
            try area.label(rect(r.x + 29, r.y, r.width - 32, r.height), label, 12.4, if (lang == selected) colors.ink else ui.mix(colors.sub, colors.ink, heat));
        }
        try highlight.paint();
        return rect(b.x + w, b.y, b.width - w, b.height);
    }
};

pub const Area = enum { roles, picker, paths, color_list, language_list };
pub const Scroll = @import("../panel_scroll.zig");
