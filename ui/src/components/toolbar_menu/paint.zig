const translate = @import("../../messages.zig").tr;
const std = @import("std");
const ui = @import("../controls.zig");
const Hit = @import("root.zig").Hit;
const rect = ui.rect;
const right = ui.right;
const bottom = ui.bottom;

pub fn button(c: anytype, box: ui.Rect, action: @TypeOf(c).ActionType, label: []const u8, open: bool) !void {
    try barButton(c, null, box, action, label, open);
}

pub fn barButton(c: anytype, highlight: ?*ui.ListHighlight, box: ui.Rect, action: @TypeOf(c).ActionType, label: []const u8, open: bool) !void {
    var state = try c.state(box, action, "");
    const heat = state.heat orelse 0;
    var options = ui.Keycap.Surface.tool(c, open and c.interactive);
    options.quiet = !open or !c.interactive;
    if (highlight) |marker| {
        // Slide the same silhouette that the latched menu button uses.
        state.heat = 0;
        if (marker.target == null) {
            const style = options.resolve(c, state);
            options.resolved = style;
            marker.options.radius = options.corner(box, style);
        }
        marker.track(box);
    }
    const top = try ui.Keycap.surface(c, box, options, state);
    const ink = if (open) c.colors().ink else ui.mix(c.colors().sub, c.colors().ink, heat);
    try c.center(top, label, 12.8, ink);
}

const Row = struct {
    index: usize,
    y: f32,
    group: []const u8 = "",
    separator: bool = false,

    fn bounds(self: Row, page: anytype, height: f32) ui.Rect {
        const v = page.viewport;
        return rect(v.x, v.y + self.y - page.scroll, v.width, height);
    }
};

const group_height = 25;
const search_height = 42;
const back_height = 34;
const pad = 6;

/// Compute headers and scroll extents from the filtered rows. Source indices
/// never change, even when a heading or a disabled item is skipped.
fn arrange(menu: anytype, level: usize, rows: []Row, available: ui.Rect, origin: ui.Point) []const Row {
    const page = &menu.pages[level];
    const row_h = menu.options.row_height;
    var pending: []const u8 = "";
    var separator = false;
    var n: usize = 0;
    var height: f32 = 0;
    var selected_y: ?f32 = null;
    for (page.items, 0..) |item, i| {
        if (item.group.len != 0) pending = item.group;
        separator = separator or item.separator;
        if (!menu.matches(level, item)) continue;
        const rule = pending.len == 0 and separator and n > 0;
        if (pending.len > 0) height += group_height else if (rule) height += 9;
        rows[n] = .{ .index = i, .y = height, .group = pending, .separator = rule };
        if (page.selected == i) selected_y = height;
        n += 1;
        height += row_h;
        pending = "";
        separator = false;
    }
    if (n == 0) height = 40;
    var w = @min(@max(140, menu.options.width), available.width);
    const min_child = @min(221, w);
    var x = std.math.clamp(origin.x, available.x, right(available) - w);
    var y = @max(available.y, origin.y);
    var space = available.height;
    page.inline_page = false;
    if (level == 0) {
        // Keep the toolbar accessible. Context menus near the lower edge
        // move up rather than collapsing the row heights.
        if (y < available.y + available.height * 0.45) space = bottom(available) - y;
    } else {
        const parent = &menu.pages[level - 1];
        y = parent.anchor.y - pad;
        if (parent.child_side == .right) {
            x = right(parent.bounds) + 2;
            w = @min(w, right(available) - x);
        } else if (parent.child_side == .left) {
            w = @min(w, parent.bounds.x - available.x - 2);
            x = parent.bounds.x - w - 2;
        } else {
            page.inline_page = true;
            x = parent.bounds.x;
            y = parent.bounds.y;
            w = parent.bounds.width;
            space = bottom(available) - y;
        }
    }
    const head: f32 = if (page.inline_page) back_height else if (level == 0 and menu.options.show_search) search_height else 0;
    const h = @min(space, height + head + 2 * pad, @max(head + row_h + 2 * pad, menu.options.max_height orelse space));
    y = std.math.clamp(y, available.y, @max(available.y, bottom(available) - h));
    page.bounds = rect(x, y, w, h);
    page.child_side = if (right(available) - right(page.bounds) - 2 >= min_child)
        .right
    else if (x - available.x - 2 >= min_child)
        .left
    else
        .replace;
    page.viewport = rect(x + pad, y + pad + head, @max(0, w - 2 * pad), @max(0, h - head - 2 * pad));
    page.limit = @max(0, height - page.viewport.height);
    if (page.limit > 0) page.viewport.width = @max(0, page.viewport.width - 5);
    if (page.reveal) {
        if (selected_y) |top| {
            if (top < page.scroll) page.scroll = top;
            if (top + row_h > page.scroll + page.viewport.height) page.scroll = top + row_h - page.viewport.height;
            if (n > 0 and page.selected == rows[0].index) page.scroll = 0;
        }
        page.reveal = false;
    }
    page.scroll = std.math.clamp(page.scroll, 0, page.limit);
    if (selected_y) |top| page.anchor = rect(page.viewport.x, page.viewport.y + top - page.scroll, page.viewport.width, row_h);
    return rows[0..n];
}

fn header(c: anytype, b: ui.Rect, label: []const u8) !void {
    const text = try c.font(.ui, 11).fit(c.scratch, label, @max(0, b.width - 40));
    const width = c.font(.ui, 11).width(text);
    try c.label(rect(b.x + 8, b.y, width + 2, b.height), text, 11, c.colors().muted);
    const x = b.x + width + 18;
    try c.hline(x, ui.cy(b), right(b) - x - 8, ui.alpha(c.colors().muted, 0.42));
}

fn drawItem(c: anytype, b: ui.Rect, item: anytype, active: bool, checked: bool, style: ui.Appearance.Style) !void {
    const text = style.color;
    const colors = c.colors();
    const hover = active and !item.disabled;
    const tint = if (item.disabled) colors.dim else if (hover) text else colors.sub;
    const status = rect(b.x + 3, b.y, 22, b.height);
    if (item.checkbox and c.style(.indicator).material == .control_knob) {
        const top = try ui.Keycap.surface(c, ui.mid(status, 16, 16), .{
            .profile = .knob,
            .radius = 3.5,
            .role = .indicator,
            .travel = 1.2,
            .latched = checked,
        }, .{ .hovered = hover, .disabled = item.disabled });
        if (checked) try c.icon(top, .check, 12, if (item.disabled) colors.dim else ui.rgb(0xffffff));
    } else {
        if (item.checkbox) try c.border(ui.mid(status, 16, 16), colors.dim, 3, if (hover) colors.bar else colors.field);
        if (checked) try c.icon(status, .check, if (item.checkbox) 12 else 16, if (item.checkbox) colors.ink else text);
    }
    try c.icon(rect(b.x + 29, b.y, 20, b.height), item.icon, 15.5, if (item.disabled) colors.dim else item.iconColor(c.list.theme));
    const left = b.x + 56;
    var end = right(b) - 10;
    if (item.children.len > 0) {
        try c.icon(rect(end - 13, b.y, 14, b.height), .right, 12, tint);
        end -= 22;
    } else if (item.shortcut.len > 0) {
        const width = @ceil(c.font(.ui, 11.4).width(item.shortcut)) + 12;
        if (end - left >= width + 58) {
            const cap = ui.mid(rect(end - width, b.y, width, b.height), width, @min(19, b.height - 2));
            try (ui.Keycap{
                .label = item.shortcut,
                .compact = true,
                .size = 11.4,
                .ink = if (hover) text else colors.sub,
            }).paint(c, cap, .{});
            end -= width + 10;
        }
    }
    try c.fittedTitle(rect(left, b.y, end - left, b.height), c.tr(item.name), style.font_size orelse 13.3, .ui, text);
}

fn layoutPages(menu: anytype, scratch: std.mem.Allocator, lists: [][]const Row, available: ui.Rect, origin: ui.Point) !usize {
    var first: usize = 0;
    for (0..menu.depth) |level| {
        const page = &menu.pages[level];
        const buffer = try scratch.alloc(Row, page.items.len);
        lists[level] = arrange(menu, level, buffer, available, origin);
        if (page.inline_page) first = level;
    }
    return first;
}

fn pointerHit(menu: anytype, first: usize, lists: []const []const Row, p: ui.Point) ?Hit {
    var level = menu.depth;
    while (level > first) {
        level -= 1;
        const page = &menu.pages[level];
        if (!page.bounds.contains(p)) continue;
        if (page.viewport.contains(p)) for (lists[level]) |row| {
            if (row.bounds(page, menu.options.row_height).contains(p) and !page.items[row.index].disabled)
                return .{ .row = .{ .level = level, .index = row.index } };
        };
        return .block;
    }
    return null;
}

pub fn paint(menu: anytype, c: anytype, origin: ui.Point, actions: anytype) !ui.Rect {
    const available = c.clip.inset(4);
    if (available.width < 64 or available.height < 36) return .{};
    const pointer = if (c.interactive) c.controls.pointer else ui.none;
    var lists: [menu.pages.len][]const Row = undefined;
    var first = try layoutPages(menu, c.scratch, &lists, available, origin);
    // Resolve the cascade before registering hits or drawing. A dismissed
    // page must disappear even if reduced motion leaves this as the last frame.
    if (c.interactive) {
        menu.hover(pointerHit(menu, first, &lists, pointer), pointer, c.time, c.controls.reduce_motion);
        if (menu.pages[menu.depth - 1].bounds.empty())
            first = try layoutPages(menu, c.scratch, &lists, available, origin);
    }
    menu.search_bounds = .{};
    for (first..menu.depth) |level| {
        const page = &menu.pages[level];
        const b = page.bounds;
        const v = page.viewport;
        try c.menuSurface(b, 4);
        _ = try c.hit(b, actions.map(.block), "");
        const panel = c.clipped(b);
        if (page.inline_page) {
            const back = rect(b.x + pad, b.y + pad, b.width - 2 * pad, back_height - 4);
            _ = try panel.hit(back, actions.map(.back), "");
            if (panel.list.render_style == .matte) {
                var mark = panel.listHighlight(@src(), .{ .id = level, .radius = 3, .role = .menu_item });
                _ = try mark.menuItem(back, false, back.contains(pointer), false);
                try mark.paint();
            } else if (back.contains(pointer)) try panel.paintStyle(back, panel.resolve(.menu_item, .{ .hovered = true }), 3);
            try panel.icon(rect(back.x + 4, back.y, 24, back.height), .left, 13, c.colors().ink);
            try panel.fittedTitle(rect(back.x + 34, back.y, back.width - 40, back.height), c.tr(page.title), 13, .strong, c.colors().ink);
            try panel.hline(back.x, bottom(back) + 1, back.width, c.colors().edge);
        } else if (level == 0 and menu.options.show_search) {
            const box = rect(b.x + 11, b.y + 10, b.width - 22, 28);
            menu.search_bounds = box;
            _ = try panel.hit(box, actions.map(.search), "");
            _ = try panel.hit(menu.search.clearBounds(box), actions.map(.clear), translate(.clear_search));
            try menu.search.paint(panel, box, .{
                .pointer = pointer,
                .hovered = box.contains(pointer),
                .focused = menu.depth == 1,
            });
        }
        const body = c.clipped(v);
        var highlight = body.listHighlight(@src(), .{ .id = level, .radius = 3, .role = .menu_item });
        if (lists[level].len == 0) try body.center(v, translate(.no_matching_options), 12, c.colors().muted);
        for (lists[level]) |row| {
            var item = page.items[row.index];
            item.shortcut = menu.shortcut(item);
            const box = row.bounds(page, menu.options.row_height);
            if (row.group.len > 0) {
                const heading = rect(box.x, box.y - group_height, box.width, group_height);
                if (!heading.intersect(body.clip).empty()) try header(body, heading, c.tr(row.group));
            } else if (row.separator) try body.hline(box.x + 8, box.y - 5, box.width - 16, c.colors().edge);
            if (box.intersect(body.clip).empty()) continue;
            const hit: Hit = .{ .row = .{ .level = level, .index = row.index } };
            const action = actions.map(hit);
            if (!item.disabled) _ = try body.hit(box, action, "");
            var checked = item.checked;
            for (actions.checks) |mark| {
                if (!std.meta.eql(mark.cmd, item.cmd)) continue;
                checked = mark.checked;
                break;
            }
            const active = page.selected == row.index;
            const held = if (c.controls.pressed) |pressed| std.meta.eql(pressed, action) else false;
            // Adjacent checked rows need a hairline of exposed powder between
            // the two bevels. The full row still handles pointer navigation.
            const matte = c.list.render_style == .matte;
            const style = try highlight.menuItemState(if (matte) box.inset(0.5) else box, .{
                .selected = checked,
                .hovered = active,
                .disabled = item.disabled,
                .pressed = held and matte,
                .depression = if (active and matte) c.controls.travel.amount(action, c.time) else 0,
            });
            try drawItem(body, box, item, active, checked, style);
        }
        try highlight.paint();
        if (page.limit > 0) {
            const h = @min(v.height, @max(17, v.height * v.height / (v.height + page.limit)));
            try panel.fill(rect(right(b) - 5, v.y + (v.height - h) * page.scroll / page.limit, 3, h), panel.scrollThumb(0, false), 2);
        }
    }
    return menu.pages[0].bounds;
}
