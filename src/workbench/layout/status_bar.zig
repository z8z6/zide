//! Compose Zide's three status bars with the same UI library item contract.
const translate = @import("../../strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const messages = @import("../../strings.zig").catalog;
const Bar = @import("zide_ui").StatusBar;
const ui = @import("../interface.zig");
const Views = @import("views.zig");
const Panels = @import("panel_catalog.zig");
const Layout = @import("status_layout.zig");
const Chrome = @import("../chrome.zig");
const Icons = @import("../icons.zig");
const Layer = @import("../layers.zig").Layer;
const rect = ui.rect;
const Canvas = ui.Canvas;

pub fn paint(chrome: *Chrome, c: Canvas, layer: *Layer) !void {
    const frame = &layer.frame;
    if (frame.status.bottom) {
        const area = c.clipped(frame.bounds(.bottom));
        // The retained #bottom-toolbar normally paints chrome. A layout
        // without that rule must still provide the same matte background.
        if (frame.node(.bottom).style.material == null and c.style(.chrome).material == .matte)
            try area.paintStyle(area.clip, c.style(.chrome), 0);
        try footer(chrome, area, layer);
    }
    try rail(chrome, c.clipped(frame.left_bar), layer, .left);
    try rail(chrome, c.clipped(frame.right_bar), layer, .right);
}

fn describe(chrome: *Chrome, c: Canvas, layer: *Layer, it: Panels.Item) !Bar.Item {
    var item = Bar.Item{ .icon = it.icon(), .tip = it.label(), .active = layer.frame.dock.isActive(it) };
    switch (it) {
        .browser => {
            return item.forComponent(c, &layer.browser);
        },
        .terminal => {
            return item.forComponent(c, &layer.terminal);
        },
        .problems => {
            const issues = layer.ws.doc().index.issues.items.len;
            item.tip = try c.formatText(messages.message(.problem_count), .{issues});
            if (issues == 0) item.icon = .check_circle;
            return item;
        },
        .remote => {
            const Hub = @import("../remote/hub.zig");
            if (layer.ws.remote()) |r| {
                item.tip = try c.format("{s} · {s}", .{ r.connection.profile.name, Hub.stateLabel(r) });
                item.tint = Hub.stateColor(c.list.theme, r);
            }
            return item.forComponent(c, &layer.hub);
        },
        .performance => {
            return item.forComponent(c, chrome.monitor);
        },
        .settings => return item.forComponent(c, &layer.settings.panel),
        .cache => return item.forComponent(c, &layer.cache),
        .graph => return item.forComponent(c, &layer.graph),
        .outline, .bookmarks, .details => return item.forComponent(c, &layer.inspector),
        .targets => {
            if (layer.output.busy() or layer.debug_session.adapter != null) {
                item.badge = c.colors().gold;
                item.tip = try c.format("{s} · {s}", .{ item.tip, translate(.executing) });
            }
            return item;
        },
        .output, .code_colors, .language_paths, .debugger, .disassembly, .git, .search_panel, .refactor => return item,
        _ => unreachable,
    }
}

fn rail(chrome: *Chrome, c: Canvas, layer: *Layer, edge: Layout.Edge) !void {
    const b = c.clip;
    if (b.empty()) return;
    if (c.style(.chrome).material == .matte) {
        try c.paintStyle(b, c.style(.chrome), 4);
    } else try c.border(b, c.colors().line, 4, c.tone(0x191a1e, 0xf4f6fa));
    var highlight = c.listHighlight(@src(), .{ .gap = Bar.gap, .radius = if (c.style(.tool_button).material == .button_cap) 14 else 4 });
    var bar = Bar.vertical(b);
    bar.highlight = &highlight;
    const placement = Layout.Place.from(edge);
    const state = layer.frame.status;
    const buttons = [_]Panels.Item{ .settings, .cache, .remote, .performance };
    var items: [Panels.tools.len]?Bar.Item = @splat(null);
    var needed: f32 = 0;
    for (Panels.tools, 0..) |it, i| {
        if (state.position(it) != placement) continue;
        const item = try describe(chrome, c, layer, it);
        items[i] = item;
        needed += item.extent(c, .vertical, false) + Bar.gap;
    }
    const overflow = needed - Bar.gap > bar.available();
    if (overflow or needed == 0) {
        try bar.put(c, .end, .{ .icon = if (overflow) .more else .plus, .tip = if (overflow) translate(.all_panels) else translate(.configure_status_bar_items) }, .cmd(if (overflow) .tabs_menu else .status_settings));
    }
    // Keep workspace utilities at the bottom of either side bar.
    for (buttons) |it| {
        const i = @backingInt(it);
        if (items[i]) |item| try bar.put(c, .end, item, .{ .status = it });
        items[i] = null;
    }
    for (Panels.definitions) |def| {
        if (items[@backingInt(def.item)]) |item| try bar.put(c, .start, item, .{ .status = def.item });
    }
    try highlight.paint();
}

fn footer(chrome: *Chrome, c: Canvas, layer: *Layer) !void {
    const b = c.clip;
    if (b.empty()) return;
    try c.hline(b.x, b.y, b.width, ui.alpha(c.colors().ink, 0.035));
    const state = layer.frame.status;
    const doc = layer.ws.doc();
    var highlight = c.listHighlight(@src(), .{ .gap = Bar.gap, .radius = if (c.style(.tool_button).material == .button_cap) 12 else 4 });
    var bar = Bar.init(b);
    bar.highlight = &highlight;
    const bell = Bar.Item{
        .icon = .bell,
        .tip = if (chrome.unread == 0) sharedText(.notifications) else try c.formatText(messages.message(.notifications_unread), .{chrome.unread}),
        .badge = if (chrome.unread != 0) c.colors().gold else null,
    };
    try bar.put(c, .end, bell, .cmd(.notifications));
    try bar.divider(c, .end);
    const show_monitor = state.position(.performance) == .bottom;
    const monitor = if (show_monitor) try describe(chrome, c, layer, .performance) else Bar.Item{};
    const min_views: f32 = @min(164, @max(30, bar.available() * 0.36));
    const min_monitor = monitor.width(c, true);
    const max_icons = ui.index(@max(0, bar.available() - min_views - min_monitor - 26) / (Bar.icon_width + Bar.gap));
    var total: usize = 0;
    for (Panels.tools) |it| {
        if (it != .performance and state.position(it) == .bottom) total += 1;
    }
    var count: usize = 0;
    for (Panels.definitions) |def| {
        const it = def.item;
        if (it == .performance or state.position(it) != .bottom) continue;
        if (count >= max_icons) break;
        if (count + 1 == max_icons and total > max_icons) {
            try bar.put(c, .start, .{ .icon = .more, .tip = translate(.all_panels) }, .cmd(.tabs_menu));
            break;
        }
        try bar.put(c, .start, try describe(chrome, c, layer, it), .{ .status = it });
        count += 1;
    }
    if (count > 0) try bar.divider(c, .start);
    const loc = doc.location();
    const position = Bar.Item{
        .label = try c.formatText(messages.message(.ln_col), .{ loc.row + 1, loc.col + 1 }),
        .min_width = if (b.width >= 670) 110 else 90,
        .tip = translate(.go_to_line),
    };
    const position_w = position.width(c, false);
    const reserve = min_views + monitor.width(c, false) + position_w + 28;
    if (doc.image) |*picture| {
        const image = &picture.bitmap;
        if (bar.available() > reserve + 110) try bar.put(c, .end, .{ .icon = .image, .label = try c.format("{d} × {d}", .{ image.source_width, image.source_height }), .min_width = 88 }, null);
    } else if (doc.binary) |*model| {
        if (bar.available() > reserve + 140) try bar.put(c, .end, .{ .icon = Icons.binaryFile(c.list.theme, model.info.kind).kind, .label = try c.format("{s}   0x{X:0>8}", .{ model.info.format.label(), model.cursor }), .min_width = 130 }, .cmd(.go_to));
    } else if (doc.isText() and bar.available() > reserve + 195) {
        const language = c.tr(doc.index.lang.fileLabel(doc.path));
        const glyph = Icons.fileGlyph(doc.index.lang, doc.path);
        if (layer.language.manager.forDoc(&layer.ws, doc)) |slot| {
            const label = slot.session.opts.server.label();
            const tip = switch (slot.state) {
                .starting => translate(.starting_language_service),
                .failed, .stopping => translate(.language_service_stopped),
                .ready => label,
            };
            const progress = slot.session.progress.percent.load(.acquire);
            const caption = if (bar.available() > reserve + 241 and progress >= 0 and progress < 100)
                try c.format("{s} · {d}%", .{ language, progress })
            else
                language;
            try bar.put(c, .end, .{ .icon = glyph, .label = caption, .min_width = 54, .tip = tip, .tint = if (slot.state == .failed) c.colors().red else if (slot.state == .starting) c.colors().gold else c.colors().sub }, if (slot.state == .failed) .cmd(.language_restart) else null);
        } else try bar.put(c, .end, .{ .icon = glyph, .label = language, .min_width = 54 }, null);
        try bar.put(c, .end, .{ .label = if (doc.has_bom) "UTF-8 BOM" else "UTF-8", .min_width = 56 }, null);
        try bar.put(c, .end, .{ .label = if (doc.crlf) "CRLF" else "LF", .min_width = 43 }, null);
    }
    if (doc.isText() and bar.available() >= min_views + min_monitor + position_w + 20) try bar.put(c, .end, position, .cmd(.go_to));
    if (show_monitor) {
        const full = monitor.width(c, false);
        const width = if (bar.available() >= full + min_views + 14) full else min_monitor;
        if (bar.available() >= width) {
            try bar.paintItem(c, bar.take(.end, width), monitor, .{ .status = .performance });
        } else {
            try bar.put(c, .end, .{ .icon = .pulse, .tip = monitor.tip, .active = monitor.active }, .{ .status = .performance });
        }
        try bar.divider(c, .end);
    }
    try switcher(c, &layer.views, &bar);
    try highlight.paint();
}

fn switcher(c: Canvas, views: *const Views, bar: *const Bar) !void {
    const area = bar.remaining;
    if (area.width < 24) return;
    // Keep the default three views reachable ahead of the add button on
    // small screens. Icon-only segments still provide full tooltips.
    const min_cells = ui.f(@min(3, views.len)) * 29;
    const plus: f32 = if (views.len < Views.capacity and area.width >= min_cells + Bar.icon_width + Bar.gap) Bar.icon_width + Bar.gap else 0;
    const space = area.width - plus;
    const font = c.font(.ui, c.style(.segment).font_size orelse 12.2);
    var target: f32 = 66;
    for (views.pages[0..views.len]) |page| {
        var buffer: [72]u8 = undefined;
        target = @max(target, @min(118, font.width(page.displayName(&buffer)) + 27));
    }
    // Keep a window of names around the active view on narrow footers.
    const visible = @max(1, @min(views.len, ui.index(space / 29)));
    const first = @min(views.len - visible, views.current -| (visible / 2));
    const width = @min(space, ui.f(visible) * target);
    var items: [Views.capacity]Canvas.Segment = undefined;
    for (0..visible) |j| {
        const idx = first + j;
        const page = views.pages[idx];
        var buffer: [72]u8 = undefined;
        const title = page.displayName(&buffer);
        items[j] = .{
            .action = .{ .view = idx },
            .label = if (width / ui.f(visible) < 52) "" else try c.scratch.dupe(u8, title),
            .icon = if (width / ui.f(visible) < 52) switch (idx) {
                0 => .layout,
                1 => .code,
                2 => .terminal,
                else => .files,
            } else null,
            .tip = try c.formatText(messages.message(.ctrl_alt_scroll_to_switch_double_click_to), .{ title, idx + 1 }),
        };
    }
    try c.segments(rect(area.x, area.y, width - Bar.gap, area.height), items[0..visible], views.current - first);
    if (plus > 0) try bar.paintItem(c, rect(area.x + width, area.y, Bar.icon_width, area.height), .{ .icon = .plus, .tip = translate(.duplicate_view) }, .cmd(.new_view));
}
