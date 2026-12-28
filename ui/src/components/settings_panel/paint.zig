const std = @import("std");
const ui = @import("../controls.zig");
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;
const Target = @import("root.zig").Target;
const Group = struct { index: usize, y: f32, count: usize = 0 };
const Row = struct { index: usize, y: f32, height: f32, stacked: bool };
const heading = 38;
const nav_step = 32;

const i18n = @import("../../i18n.zig");

fn matches(query: []const u8, group: []const u8, entry: anytype) bool {
    var terms = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (terms.next()) |term| {
        if (!i18n.matches(group, term) and
            !i18n.matches(entry.title, term) and
            !i18n.matches(entry.description, term) and
            std.ascii.findIgnoreCase(entry.keywords, term) == null) return false;
    }
    return true;
}

fn resolveSelection(panel: anytype, groups: []const Group, extent: f32) void {
    const previous = panel.active;
    panel.limit = @max(0, extent - panel.viewport.height);
    panel.scroll = @min(panel.scroll, panel.limit);
    panel.active = null;
    var selected: usize = 0;
    for (groups, 0..) |group, i| {
        if (panel.pinned == group.index) {
            selected = i;
            panel.scroll = @min(group.y, panel.limit);
            break;
        }
        if (group.y <= panel.scroll + 12 or (panel.limit > 0 and panel.scroll >= panel.limit)) selected = i;
    } else panel.pinned = null;
    panel.nav_limit = @max(0, ui.f(groups.len) * nav_step - panel.navigation.height);
    if (groups.len > 0) {
        panel.active = groups[selected].index;
        if (panel.reveal or panel.active != previous) {
            const y = ui.f(selected) * nav_step;
            panel.nav_offset = @max(y + nav_step - panel.navigation.height, @min(panel.nav_offset, y));
        }
    }
    panel.reveal = false;
    panel.nav_offset = std.math.clamp(panel.nav_offset, 0, panel.nav_limit);
}

fn paintScroll(panel: anytype, c: anytype, comptime map: anytype) !void {
    panel.track = .{};
    panel.thumb = .{};
    const viewport = panel.viewport;
    if (panel.limit <= 0 or viewport.height <= 8) return;
    const track = rect(right(viewport), viewport.y + 2, 11, viewport.height - 4);
    const h = @min(track.height * 0.86, @max(24, track.height * viewport.height / (viewport.height + panel.limit)));
    const y = track.y + (track.height - h) * panel.scroll / panel.limit;
    panel.track = track;
    panel.thumb = rect(track.x, y, track.width, h);
    _ = try c.protectedHit(track, map(.track), "");
    const state = try c.state(panel.thumb, map(.thumb), "");
    const hot = state.pressed or state.hovered;
    const width: f32 = if (hot) 7 else 5;
    try c.fill(ui.mid(panel.thumb, width, h), c.scrollThumb(state.heat orelse if (hot) 1 else 0, state.pressed), width * 0.5);
}

fn paintNavigation(panel: anytype, c: anytype, sections: anytype, groups: []const Group, small: bool, comptime map: anytype) !void {
    const bounds = panel.navigation;
    const nav = c.clipped(bounds);
    const colors = c.colors();
    var highlight = nav.listHighlight(@src(), .{ .radius = 6, .gap = 3 });
    for (groups, 0..) |group, order| {
        const item = sections[group.index];
        const r = rect(bounds.x, bounds.y + ui.f(order) * nav_step - panel.nav_offset, bounds.width, nav_step - 3);
        if (r.intersect(nav.clip).empty()) continue;
        const active = panel.active == group.index;
        const a = map(.{ .category = group.index });
        const state = try nav.state(r, a, c.tr(item.title));
        const heat = nav.controls.heat(a);
        highlight.track(r);
        if (state.focused) {
            try ui.Surface.framed(nav, r, colors.focus, 6, if (active) ui.Surface.selection(c) else colors.bar, 0.54);
        } else if (active) try nav.rowSelection(r, 6);
        const icon = if (small) r else rect(r.x + 7, r.y, 22, r.height);
        try nav.icon(icon, item.icon, 15, c.list.theme.iconColor(item.icon));
        if (small) continue;
        const count_width: f32 = if (r.width > 136) 27 else 0;
        const label = rect(r.x + 35, r.y, r.width - 40 - count_width, r.height);
        try nav.fittedTitle(label, c.tr(item.title), 13, if (active) .strong else .ui, if (active) colors.ink else ui.mix(colors.sub, colors.ink, heat));
        if (count_width > 0) try nav.center(rect(right(r) - 28, r.y, 23, r.height), try c.format("{d}", .{group.count}), 11.6, if (active) colors.sub else colors.muted);
    }
    try highlight.paint();
}

pub fn paint(comptime Panel: type, panel: *Panel, canvas: anytype, b: ui.Rect, sections: []const Panel.Section, comptime map: fn (Target) @TypeOf(canvas).ActionType) ![]const Panel.Slot {
    panel.bounds = b;
    const c = canvas.clipped(b);
    const colors = c.colors();
    const small = b.width < 524;
    const rail = @min(b.width, if (small) @as(f32, 48) else @round(std.math.clamp(b.width * 0.21, 143, 218)));
    const margin: f32 = if (small) 10 else 22;
    const toolbar = @min(b.height, if (b.height < 242) @as(f32, 42) else 48);
    const x = b.x + rail;
    const width = @max(0, b.width - rail);
    const y = b.y + toolbar;
    const nav_pad: f32 = if (small) 6 else 10;
    panel.navigation = rect(b.x + nav_pad, y + 6, rail - 2 * nav_pad, @max(0, b.height - toolbar - 12));
    panel.viewport = rect(x, y, @max(0, width - 11), b.height - toolbar);
    const area = c.clipped(panel.viewport);
    const body_width = @max(0, panel.viewport.width - 2 * margin);
    const start = x + margin;

    // Resolve the filtered geometry before clipping. The headings, linked
    // navigation, controls and scrollbar all use the same content coordinates.
    var length: usize = 0;
    for (sections) |section| length += section.items.len;
    const groups = try c.scratch.alloc(Group, sections.len);
    const rows = try c.scratch.alloc(Row, length);
    var n: usize = 0;
    var extent: f32 = 0;
    panel.matches = 0;
    for (sections, 0..) |section, i| {
        const group = &groups[n];
        group.* = .{ .index = i, .y = extent };
        for (section.items, 0..) |entry, j| {
            if (!matches(panel.search.value(), section.title, entry)) continue;
            if (group.count == 0) extent += heading;
            const label_space = body_width - entry.width;
            const stacked = if (label_space >= 216 or entry.width <= 72) false else blk: {
                const text_width = @max(c.font(.strong, 13.6).width(c.tr(entry.title)), c.font(.ui, 12.1).width(c.tr(entry.description)));
                const padding: f32 = if (entry.icon != null) 40 else 16;
                break :blk label_space < @max(100, text_width + padding);
            };
            const text_height: f32 = if (entry.description.len == 0) 22 else 42;
            const h = if (stacked) text_height + entry.height + 27 else @max(text_height, entry.height) + 12;
            if (panel.pending_entry) |id| {
                if (std.meta.eql(id, entry.id)) {
                    panel.pinned = null;
                    const top = @max(0, extent - 5);
                    const lower = extent + h + 5 - panel.viewport.height;
                    panel.scroll = @max(lower, @min(panel.scroll, top));
                }
            }
            rows[panel.matches] = .{ .index = j, .y = extent, .height = h, .stacked = stacked };
            group.count += 1;
            panel.matches += 1;
            extent += h;
        }
        if (group.count > 0) {
            n += 1;
            extent += 9;
        }
    }
    panel.pending_entry = null;
    resolveSelection(panel, groups[0..n], extent);

    _ = try c.hit(b, map(.body), "");
    const sidebar = rect(b.x, b.y, rail, b.height);
    try c.paintStyle(sidebar, c.style(.sidebar), 0);
    try c.toolbarSurface(rect(x, b.y, width, toolbar), 0);
    try c.vline(x - 1 / c.scale, b.y, b.height, colors.edge);
    if (small) {
        try c.icon(rect(b.x, b.y, rail, toolbar), .settings, 17, c.list.theme.iconColor(.settings));
    } else {
        try c.fittedTitle(rect(b.x + 20, b.y + 1, rail - 30, toolbar), c.tr(panel.title), 14, .strong, colors.ink);
    }
    const show_hint = width >= 410 and panel.search.value().len == 0;
    const reserve: f32 = if (show_hint) 64 else 0;
    panel.search_bounds = rect(start, b.y + (toolbar - 32) / 2, @max(0, width - margin * 2 - reserve), 32);
    var state = try c.state(panel.search_bounds, map(.search), "");
    state.focused = panel.searching and c.interactive;
    try panel.search.paint(c, panel.search_bounds, state);
    const clear = panel.search.clearBounds(panel.search_bounds);
    if (!clear.empty()) _ = try c.hit(clear, map(.clear), "");
    if (show_hint) {
        const cap = rect(right(panel.search_bounds) + 9, b.y + (toolbar - 20) * 0.5, reserve - 9, 20);
        try (ui.Keycap{ .label = "Ctrl + F", .compact = true, .ink = colors.sub }).paint(c, cap, .{});
    }
    try c.hline(x, y - 1 / c.scale, width, colors.edge);
    try paintNavigation(panel, c, sections, groups[0..n], small, map);
    try paintScroll(panel, c, map);
    if (n == 0) {
        try area.center(panel.viewport, c.tr(panel.empty_text), 13, colors.sub);
        return &.{};
    }

    const slots = try c.scratch.alloc(Panel.Slot, panel.matches);
    var visible: usize = 0;
    var offset: usize = 0;
    var highlight = area.listHighlight(@src(), .{ .radius = 6, .gap = 2, .intensity = 0.65 });
    const origin = y - panel.scroll;
    for (groups[0..n]) |group| {
        const section = sections[group.index];
        const title = rect(start, origin + group.y, body_width, heading);
        if (!title.intersect(area.clip).empty()) {
            try area.fittedTitle(title, c.tr(section.title), 16.2, .strong, colors.ink);
            const line_x = start + c.font(.strong, 16.2).width(c.tr(section.title)) + 14;
            if (right(title) > line_x) try area.hline(line_x, ui.cy(title), right(title) - line_x, colors.edge);
        }
        for (rows[offset..][0..group.count]) |row| {
            const r = rect(start, origin + row.y, body_width, row.height);
            if (r.intersect(area.clip).empty()) continue;
            const item = section.items[row.index];
            const w = @min(@max(0, item.width), r.width);
            const h = @max(0, item.height);
            const control = if (row.stacked)
                rect(r.x, bottom(r) - 10 - h, w, h)
            else
                rect(right(r) - w, ui.cy(r) - h * 0.5, w, h);
            const label_width = if (row.stacked) r.width else @max(0, r.width - w - 16);
            highlight.track(rect(r.x - 7, r.y + 1, r.width + 14, r.height - 2));
            const mid = if (row.stacked) control.y - 7 - (if (item.description.len == 0) @as(f32, 11) else 21) else ui.cy(r);
            const title_y = if (item.description.len == 0) mid - 11 else mid - 21;
            const inset: f32 = if (item.icon != null and label_width >= 60) 24 else 0;
            if (inset > 0) try area.icon(rect(r.x, title_y, 17, 22), item.icon.?, 15, c.list.theme.iconColor(item.icon.?));
            const label = rect(r.x + inset, title_y, label_width - inset, 22);
            try area.fittedTitle(label, c.tr(item.title), 13.6, .strong, colors.ink);
            if (item.description.len > 0) {
                const desc = rect(label.x, title_y + 22, label.width, 20);
                try area.fittedTitle(desc, c.tr(item.description), 12.1, .ui, colors.sub);
                if (c.font(.ui, 12.1).width(c.tr(item.description)) > desc.width) _ = try area.hit(desc, map(.body), c.tr(item.description));
            }
            slots[visible] = .{ .id = item.id, .bounds = r, .control = control };
            visible += 1;
        }
        offset += group.count;
    }
    try highlight.paint();
    return slots[0..visible];
}
