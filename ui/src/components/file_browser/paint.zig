//! Toolbar actions, icon themes and optional thumbnails are provided by the host.
const translate = @import("../../messages.zig").tr;
const shared = @import("../../i18n.zig").shared;
const std = @import("std");
const ui = @import("../controls.zig");
const Browser = @import("root.zig");
const Theme = @import("../../theme.zig").Theme;
const data = @import("source.zig");
const columns = @import("../../columns.zig");
const rect = ui.rect;
const f = ui.f;
const rgb = ui.rgb;
const right = ui.right;
const bottom = ui.bottom;

pub const FileIcon = struct {
    kind: ui.Icon = .file,
    color: ui.Color,
    label: []const u8 = "文件",
};

fn heading(title: []const u8) []const u8 {
    return if (title.len == 0) translate(.files) else title;
}

fn fileIcon(theme: Theme, _: []const u8) FileIcon {
    return .{ .color = theme.colors().muted };
}

pub fn Tool(comptime A: type) type {
    return struct {
        action: A,
        icon: ui.Icon,
        tip: []const u8,
        min_width: f32 = 0,
    };
}

pub fn Options(comptime A: type, comptime Item: type) type {
    return struct {
        map: *const fn (Browser.Action) A,
        primary: ?struct { action: A, label: []const u8, tip: []const u8, icon: ui.Icon = .plus } = null,
        tools: []const Tool(A) = &.{},
        /// File metadata is supplied by the host, never read during layout.
        selected_bytes: ?u64 = null,
        selection: ?*const Browser.Selection = null,
        remove_root_tip: ?[]const u8 = null,
        file_icon: *const fn (Theme, []const u8) FileIcon = fileIcon,
        /// Return true if a thumbnail was drawn. The browser adds an icon badge.
        preview_provider: ?struct {
            context: *const anyopaque,
            /// A host with an open document can refine the suffix-based badge.
            icon: ?*const fn (*const anyopaque, *const Item, Theme) ?FileIcon = null,
            paint: *const fn (*const anyopaque, *const Item, ui.Toolkit(A).Canvas, ui.Rect, f32) anyerror!bool,
        } = null,
        preview: ?*const fn (*const Item, ui.Toolkit(A).Canvas, ui.Rect, f32) anyerror!bool = null,
    };
}

pub fn paint(self: *Browser, canvas: anytype, b: ui.Rect, source: anytype, options: anytype) !void {
    if (b.empty()) return;
    const c = canvas.clipped(b);
    const colors = c.colors();
    const bar = rect(b.x, b.y, b.width, 36);
    try c.toolbarSurface(bar, 0);
    try c.hline(b.x, bottom(bar) - 1, b.width, colors.field);
    var x = b.x + 7;
    if (options.primary) |button| {
        if (b.width > 440) {
            const create = rect(x, b.y + 5, 65, 25);
            const state = try c.state(create, button.action, button.tip);
            try (@import("../button.zig"){ .label = button.label, .icon = button.icon }).paint(c, create, state);
            x += 72;
        }
    }
    for ([_]struct { Browser.Navigation, ui.Icon, []const u8, bool }{
        .{ .back, .back, translate(.go_back), self.history_position > 0 },
        .{ .forward, .forward, translate(.forward), self.history_position + 1 < self.history_count },
        .{ .up, .up, translate(.up), self.dir != null },
    }) |entry| {
        if (b.width < 315 and entry[0] != .up) continue;
        const r = rect(x, b.y + 5, 25, 25);
        const state = if (entry[3]) try c.state(r, options.map(.{ .navigate = entry[0] }), entry[2]) else @import("../state.zig"){ .disabled = true };
        const face = try ui.Keycap.surface(c, r.inset(0.6), .tool(c, false), state);
        try c.icon(face, entry[1], 15, if (entry[3]) colors.ink else c.tone(0x818180, 0x929292));
        x += 27;
    }
    var end = right(b) - 5;
    if (b.width >= 155) {
        end -= 28;
        try c.tool(rect(end, b.y + 5, 25, 25), options.map(.{ .navigate = .view }), if (self.grid) .file_list else .grid, if (self.grid) translate(.list_view) else translate(.grid_view), false);
    }
    for (options.tools) |tool| {
        if (b.width < tool.min_width or end - x < 126) continue;
        end -= 28;
        try c.tool(rect(end, b.y + 5, 25, 25), tool.action, tool.icon, tool.tip, false);
    }
    const room = end - x - 6;
    const second_row = self.dir != null and room < 258 and b.height >= 134 and b.width >= 112;
    const reserve: f32 = if (!second_row and self.dir != null and room >= 129) 94 else 0;
    const w = @max(0, @min(216, room - reserve, if (b.width < 400) b.width else @max(110, b.width * 0.27)));
    self.filter_rect = rect(end - w - 6, b.y + 6, w, 23);
    const query = self.query[0..self.len];
    const input = self.filter_rect;
    const heat = try c.hit(input, options.map(.{ .navigate = .filter }), translate(.filter_files_and_folders_by_name));
    try c.fieldSurface(input, .{ .focused = self.filtering, .hovered = heat > 0, .heat = heat }, 5, colors.field);
    try c.icon(rect(input.x + 4, input.y, 19, 23), .search, 13, c.list.theme.iconColor(.search));
    const field = rect(input.x + 26, input.y, w - 33, input.height);
    if (self.len == 0 and !self.filtering) try c.label(field, c.tr(source.search), 11.8, colors.muted) else {
        const width = f(columns.width(query, 0)) * columns.cellWidth(12.5);
        const start = @min(field.x, right(field) - width - 2);
        const text_area = c.clipped(field);
        try text_area.code(rect(start, field.y, width + 3, field.height), query, 12.5, colors.ink);
        if (self.filtering) {
            text_area.textCaret(start + width + 1, field.y + 5, 13);
            try text_area.vline(start + width + 1, field.y + 5, 13, colors.ink);
        }
    }
    const path = if (second_row) rect(b.x + 5, b.y + 37, b.width - 10, 26) else rect(x + 4, b.y + 4, input.x - x - 10, 27);
    self.path_bounds = if (path.width >= 64) path.intersect(c.clip) else .{};
    if (second_row) try c.toolbarSurface(rect(b.x, b.y + 36, b.width, 29), 0);
    if (!self.path_bounds.empty()) try breadcrumbs(self, c.clipped(path), source, options);
    const top: f32 = if (second_row) 65 else 36;
    const status_h: f32 = 22;
    const body = rect(b.x, b.y + top, b.width, @max(0, b.height - top - status_h));
    const width: f32 = if (b.width > 460) std.math.clamp(self.tree_width, 118, @min(b.width * 0.45, 340)) else 0;
    self.tree = rect(body.x, body.y, width, body.height);
    if (width > 0) {
        try paintTree(self, c.clipped(self.tree), source, options);
        const divider = right(self.tree);
        const grip = try c.divider(rect(divider, body.y, 1.5, body.height), .horizontal, options.map(.divider), translate(.resize_directory_tree));
        try c.fill(rect(divider, body.y, 1.5, body.height), ui.mix(colors.field, colors.accent, grip), 0);
    }
    const area = rect(right(self.tree) + 2, body.y, body.width - width - 2, body.height);
    self.view = area.intersect(c.clip);
    try paintEntries(self, c.clipped(self.view), source, options);
    const status = rect(b.x, bottom(b) - status_h, b.width, status_h);
    try c.paintStyle(status, c.style(.footer), 0);
    const total = try shared.count(c.scratch, self.total, .one_item, .item_count);
    const count = if (self.multi_select and options.selection != null) options.selection.?.ids.items.len else @as(usize, @intFromBool(self.selected != null));
    const selected = try c.formatText(shared.message(.selected_count), .{count});
    const caption = try c.format("{s}{s}   ·   {s}", .{ total, if (source.truncated) translate(.partial) else "", selected });
    const size = if (options.selected_bytes) |n| try c.formatBytes(n) else "";
    const font = c.font(.ui, 11.3);
    const reserved = if (size.len != 0) @ceil(font.width(size)) + 10 else 0;
    const available = @max(0, status.width - reserved - 18);
    const left = if (font.width(caption) <= available) caption else try c.format("{d} / {d}", .{ count, self.total });
    try c.label(rect(status.x + 9, status.y, available, status_h), left, 11.3, colors.muted);
    if (size.len != 0) try c.text(rect(right(status) - reserved - 9, status.y, reserved, status_h), .{ .value = size, .size = 11.3, .right = true, .color = colors.sub });
}
/// Work from parent IDs, not path separators. This also handles remote
/// folders, repeated names and the synthetic roots of a multi-root workspace.
fn breadcrumbs(self: *Browser, c: anytype, source: anytype, options: anytype) !void {
    const b = self.path_bounds;
    const colors = c.colors();
    const pad = 6;
    const Crumb = struct { id: ?usize, label: []const u8, width: f32, tip: []const u8 };
    var trail: std.ArrayList(Crumb) = .empty;
    defer trail.deinit(c.scratch);
    var id = self.dir;
    while (id) |i| {
        if (i >= source.items.len or !source.items[i].folder) break;
        const name = source.label(i);
        const font = c.font(if (i == self.dir and self.len == 0) .strong else .ui, 12.2);
        try trail.append(c.scratch, .{ .id = i, .label = name, .width = @min(164, @ceil(font.width(name)) + 2 * pad), .tip = source.items[i].path });
        id = source.items[i].parent;
        if (id != null and id.? >= i) break;
    }
    const root_name = if (source.multiple() or source.title.len == 0) c.tr(source.home) else source.title;
    const root_tip = if (source.hint.len > 0) source.hint else if (source.roots.len == 1) source.roots[0] else translate(.go_to_root);
    const root_font = c.font(if (self.dir == null and self.len == 0) .strong else .ui, 12.2);
    try trail.append(c.scratch, .{ .id = null, .label = root_name, .width = @min(147, @ceil(root_font.width(root_name)) + 2 * pad), .tip = root_tip });

    const home = rect(b.x, b.y, 23, b.height);
    try c.flatTool(home, options.map(.{ .navigate = .home }), .home, translate(.go_to_root), false);
    const gap: f32 = 12;
    var room = b.width - home.width - 2;
    var full = gap * f(trail.items.len - 1);
    for (trail.items) |part| full += part.width;
    const overflow = full > room and trail.items.len > 1;
    var x = right(home) + 2;
    if (overflow) {
        const w: f32 = if (b.width > 110) 21 else 14;
        room -= 2 * w;
        self.path_max = trail.items.len - 1;
        self.path_offset = @min(self.path_offset, self.path_max);
        if (self.path_offset != 0) try c.flatTool(rect(right(b) - w, b.y, w, b.height), options.map(.{ .scroll_path = .later }), .right, translate(.forward), false);
        x += w;
    } else {
        self.path_offset = 0;
        self.path_max = 0;
    }
    var last = self.path_offset;
    var used = @min(room, trail.items[last].width);
    while (last + 1 < trail.items.len) {
        const next = used + gap + trail.items[last + 1].width;
        if (next > room) break;
        used = next;
        last += 1;
    }
    if (overflow) {
        if (last + 1 < trail.items.len) {
            const start = right(home) + 2;
            try c.flatTool(rect(start, b.y, x - start, b.height), options.map(.{ .scroll_path = .earlier }), .left, translate(.up), false);
        } else self.path_max = self.path_offset;
    }
    var highlight = c.listHighlight(@src(), .{ .radius = 5 });
    var i = last + 1;
    while (i > self.path_offset) {
        i -= 1;
        const part = trail.items[i];
        const cell = rect(x, b.y + 1, @min(part.width, room), b.height - 2);
        const heat = try c.listItem(&highlight, cell, options.map(.{ .crumb = part.id }), part.tip);
        const current = i == 0 and self.len == 0;
        const ink = if (current) colors.ink else ui.mix(colors.sub, colors.ink, heat);
        const font = c.font(if (current) .strong else .ui, 12.2);
        const label = try font.fit(c.scratch, part.label, @max(0, cell.width - 2 * pad));
        try c.text(cell, .{ .value = label, .size = 12.2, .face = if (current) .strong else .ui, .centered = true, .color = ink });
        x = right(cell);
        if (i > self.path_offset) {
            try c.icon(rect(x, b.y, gap, b.height), .right, 10, colors.dim);
            x += gap;
        }
    }
    if (self.len > 0 and right(b) - x >= 85 and !overflow) {
        try c.fittedTitle(rect(x + 7, b.y, right(b) - x - 7, b.height), translate(.all_files), 11.6, .ui, colors.muted);
    }
    try highlight.paint();
}

fn paintTree(self: *Browser, c: anytype, source: anytype, options: anytype) !void {
    const b = c.clip;
    try c.paintStyle(b, c.style(.sidebar), 0);
    var count: usize = 1;
    var target: usize = 0;
    if (self.tree_follow) if (self.dir) |index| data.reveal(source.items, index);
    var cursor: usize = 0;
    while (cursor < source.items.len) : (cursor = data.nextVisible(source.items, cursor)) {
        if (cursor == self.dir) target = count;
        if (source.items[cursor].folder) count += 1;
    }
    if (self.tree_follow) {
        const page = @max(1, ui.index(@max(0, b.height - 4) / 23));
        self.tree_first = std.math.clamp(self.tree_first, target + 1 -| page, target);
        self.tree_follow = false;
    }
    self.tree_first = @min(self.tree_first, count -| ui.index(b.height / 23));
    var highlight = c.listHighlight(@src(), .{ .radius = 2, .gap = 0.5 });
    var y = b.y + 4 - f(self.tree_first) * 23;
    try folder(self, c, &highlight, options, null, heading(source.title), y, 0, true, false, null, if (source.hint.len > 0) source.hint else heading(source.title));
    y += 23;
    cursor = 0;
    while (cursor < source.items.len) : (cursor = data.nextVisible(source.items, cursor)) {
        const i = cursor;
        const e = &source.items[i];
        if (!e.folder) continue;
        if (y >= bottom(b)) break;
        const has_children = data.hasFolders(source.items, i);
        const root = source.multiple() and e.parent == null;
        const name = source.label(i);
        if (y + 23 > b.y) try folder(self, c, &highlight, options, i, name, y, e.depth + 1, e.expanded, has_children, if (root) e.root_id else null, e.path);
        y += 23;
    }
    try highlight.paint();
}
fn folder(self: *Browser, c: anytype, highlight: *ui.ListHighlight, options: anytype, i: ?usize, label: []const u8, y: f32, depth: usize, expanded: bool, children: bool, root: ?usize, tip: []const u8) !void {
    const colors = c.colors();
    const b = c.clip;
    const row = rect(b.x + 3, y, b.width - 6, 22.5);
    const selected = i == self.dir;
    _ = try c.listItem(highlight, row, options.map(.{ .folder = i }), tip);
    if (selected) try c.rowSelection(row, 2);
    const x = b.x + 8 + f(depth) * 13;
    const label_color = if (selected) colors.ink else colors.sub;
    if (children) {
        const expander = rect(x - 4, y, 17, 22);
        _ = try c.hit(expander, options.map(.{ .toggle = i.? }), translate(.expand_or_collapse));
        try c.icon(expander, if (expanded) .down else .right, 11, label_color);
    }
    try c.icon(rect(x + 14, y, 17, 22), if (selected) .folder_open else .folder, 16, c.list.theme.iconColor(.folder));
    const remove = options.remove_root_tip != null and root != null and row.contains(c.controls.pointer);
    const area = rect(x + 37, y, right(b) - x - if (remove) @as(f32, 63) else 46, 22);
    if (root != null) try c.strong(area, label, 12, colors.ink) else try c.label(area, label, 12, label_color);
    if (remove) try c.tool(rect(right(row) - 22, y + 1, 20, 20), options.map(.{ .remove_root = root.? }), .close, options.remove_root_tip.?, false);
}
fn paintEntries(self: *Browser, c: anytype, source: anytype, options: anytype) !void {
    const colors = c.colors();
    const b = c.clip;
    const cells = self.cells(b);
    const grid = cells.grid;
    const cols = cells.cols;
    self.columns_per_row = cols;
    const stride = cells.height;
    const cell_w = cells.width;
    self.visible_rows = cells.rows;
    self.total = 0;
    const range = data.Range.init(source.items, self.dir, self.len != 0);
    var walker = range;
    while (walker.next(source.items)) |i| {
        const e = &source.items[i];
        if (!self.matches(e)) continue;
        if (self.reveal and self.selected == i) {
            const row = self.total / cols;
            if (row < self.first) self.first = row;
            if (row >= self.first + self.visible_rows) self.first = row + 1 - self.visible_rows;
        }
        self.total += 1;
    }
    self.reveal = false;
    self.first = @min(self.first, self.maxScroll());
    var highlight = c.listHighlight(@src(), .{ .radius = if (grid) 5 else 2, .gap = if (grid) 1 else 5 });
    var j: usize = 0;
    walker = range;
    while (walker.next(source.items)) |i| {
        const e = &source.items[i];
        if (!self.matches(e)) continue;
        defer j += 1;
        if (j < self.first * cols) continue;
        const at = j - self.first * cols;
        const y = b.y + 5 + f(at / cols) * stride;
        if (y >= bottom(b)) break;
        const r = rect(b.x + 6 + f(at % cols) * cell_w, y, cell_w - 5, stride - 5);
        const item = c.clipped(r);
        const active = if (self.multi_select and options.selection != null) options.selection.?.contains(i) else self.selected == i;
        const is_root = source.multiple() and e.parent == null;
        const name = source.label(i);
        // Use the whole cell for the travelling backdrop so it remains visible
        // around opaque file previews and between two adjacent tiles.
        highlight.track(if (grid) r.inset(-2) else r);
        const heat = try item.hit(r, options.map(.{ .select = i }), if (is_root) e.path else source.relative(i));
        const override = if (options.preview_provider) |provider|
            if (!e.folder and provider.icon != null) provider.icon.?(provider.context, e, c.list.theme) else null
        else
            null;
        const glyph = override orelse options.file_icon(c.list.theme, e.path);
        const tint = if (e.folder) c.list.theme.iconColor(.folder) else glyph.color;
        if (!grid) {
            if (active) try item.rowSelection(r, 2);
            try item.icon(rect(r.x + 3, r.y, 20, r.height), if (e.folder) .folder else glyph.kind, 16, tint);
            try item.label(rect(r.x + 30, r.y, r.width - 37, r.height), if (self.len > 0 and source.multiple()) source.relative(i) else name, 12.5, colors.ink);
            continue;
        }
        const thumb = rect(r.x + 2, r.y + 2, r.width - 4, r.height - 41);
        const label = rect(r.x + 4, bottom(thumb) + 2, r.width - 8, 19);
        const sub = rect(r.x + 4, bottom(thumb) + 20, r.width - 8, 16);
        if (e.folder) {
            if (active) try item.rowSelection(r, 3);
            const icon_size = @max(1, @min(67 * cells.scale + heat * 2, thumb.height + 1, thumb.width));
            const fb = ui.mid(thumb, icon_size, icon_size);
            const top = fb.y + icon_size * 0.315 + heat * 3;
            const h = fb.y + icon_size * 0.838 - top;
            try item.fill(rect(fb.x + 3, top + 3, icon_size - 6, h + 1), ui.alpha(rgb(0x000000), 0.45), 3);
            try item.icon(thumb, .folder_back, icon_size, rgb(0x536374));
            try item.fill(rect(fb.x + 6, top - 2 - heat * 5, icon_size - 12, 8), rgb(0xb7c9d9), 1.6);
            try item.material(rect(fb.x + 3, top, icon_size - 6, h), ui.mix(rgb(0x93a5b9), rgb(0xb3c8de), heat), 2.8, .folder, heat);
            var n: usize = 0;
            var children = data.Range.init(source.items, i, false);
            while (children.next(source.items) != null) n += 1;
            try item.center(label, try item.font(.ui, 12.4).fit(c.scratch, name, label.width), 12.4, colors.ink);
            if (n > 0) try item.center(sub, try shared.count(c.scratch, n, .one_item, .item_count), 10.8, if (active) colors.sub else colors.muted);
        } else {
            const face = c.resolve(.card, .{ .selected = active, .hovered = heat > 0, .heat = heat });
            try ui.Surface.frameStyle(item, r, face, 4);
            try item.material(thumb, ui.mix(c.tone(0x151517, 0xf1f4f9), tint, 0.026), 2, .tile, heat);
            const has_preview = if (options.preview_provider) |provider| try provider.paint(provider.context, e, item, thumb, heat) else if (options.preview) |callback| try callback(e, item, thumb, heat) else false;
            if (has_preview) {
                const tag = rect(right(thumb) - 25, bottom(thumb) - 24, 23, 22);
                try item.paintStyle(tag, c.style(.badge), 3);
                try item.icon(tag, glyph.kind, 17, tint);
            } else try item.icon(thumb, glyph.kind, @min(32 * cells.scale, thumb.height * 0.58, thumb.width), tint);
            try item.fill(rect(thumb.x, bottom(thumb) - 1.2, thumb.width, 1.3), tint, 0);
            try item.fittedTitle(rect(label.x + 3, label.y, label.width - 5, label.height), name, 11.9, .strong, colors.ink);
            const kind = if (self.len > 0 and source.multiple() and e.root_id < source.labels.len) source.labels[e.root_id] else c.tr(glyph.label);
            try item.label(rect(sub.x + 3, sub.y, sub.width - 5, sub.height), kind, 10.6, if (active) colors.ink else colors.muted);
        }
    }
    try highlight.paint();
    if (self.total == 0) try c.center(b, if (self.len > 0) translate(.no_matches) else translate(.no_files_to_open), 12, colors.muted);
    self.track = .{};
    self.thumb = .{};
    if (self.maxScroll() > 0) {
        self.track = rect(right(b) - 8, b.y + 1, 8, b.height - 2);
        const h = @max(15, self.track.height * f(self.visible_rows) / f(self.maxScroll() + self.visible_rows));
        const state = try c.state(self.track, options.map(.scroll), "");
        const heat = state.heat orelse @as(f32, if (state.hovered) 1 else 0);
        self.thumb = rect(self.track.x + 2, self.track.y + (self.track.height - h) * f(self.first) / f(self.maxScroll()), 4 + heat, h);
        try c.fill(self.thumb, c.scrollThumb(heat, state.pressed), 2);
    }
}
