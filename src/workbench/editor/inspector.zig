const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Icons = @import("../icons.zig");
const Workspace = @import("../../editor/workspace.zig");
const columns = @import("zide_ui").columns;
const rect = ui.rect;
const f = ui.f;
const right = ui.right;
const bottom = ui.bottom;
const Inspector = @This();
symbol_first: usize = 0,
mark_first: usize = 0,
details_first: usize = 0,
query: [144]u8 = undefined,
len: usize = 0,
filtering: bool = false,
functions: bool = false,
expanded: bool = true,
details_open: bool = true,
search: ui.Rect = .{},

pub fn append(self: *Inspector, bytes: []const u8) void {
    if (bytes.len + self.len > self.query.len) return;
    @memcpy(self.query[self.len..][0..bytes.len], bytes);
    self.len += bytes.len;
    self.symbol_first = 0;
}
pub fn backspace(self: *Inspector) void {
    self.len = columns.prev(self.query[0..self.len], self.len);
    self.symbol_first = 0;
}
pub fn matches(self: *const Inspector, ws: *Workspace, i: usize) bool {
    const s = ws.doc().index.symbols.items[i];
    return (!self.functions or s.kind == .function) and (self.len == 0 or ws.matching.find(s.name(ws.doc()), self.query[0..self.len]) != null);
}
pub fn bookmarks(self: *Inspector, canvas: ui.Canvas, b: ui.Rect, ws: *Workspace) !void {
    const c = canvas.clipped(b);
    const colors = c.colors();
    const row_h: f32 = 23;
    const page = @max(1, ui.index(b.height / row_h));
    var it = Workspace.Bookmarks.groups(ws);
    var total: usize = 0;
    while (it.next()) |group| total += group.rows.len + 1;
    self.mark_first = @min(self.mark_first, total -| page);
    if (total == 0) return c.center(b, translate(.no_bookmarks), 12, colors.muted);

    // Headers scroll with their rows, but never consume an action index.
    var highlight = c.listHighlight(@src(), .{ .radius = 2 });
    var skip = self.mark_first;
    var index: usize = 0;
    var y = b.y;
    it = Workspace.Bookmarks.groups(ws);
    while (it.next()) |group| {
        defer index += group.rows.len;
        if (skip > group.rows.len) {
            skip -= group.rows.len + 1;
            continue;
        }
        if (y >= bottom(b)) break;
        const open = if (group.tab) |i| &ws.tabs.items[i] else null;
        const name = std.fs.path.basename(group.path);
        if (skip == 0) {
            const header = rect(b.x, y, b.width, row_h);
            try c.coat(header, colors.bar, 0, 0.65);
            try c.icon(rect(b.x + 5, y, 18, row_h), .bookmark, 13, c.list.theme.iconColor(.bookmark));
            const path = ws.relative(group.path);
            const title = rect(b.x + 28, y, b.width - 64, row_h);
            const font = c.font(.strong, 12);
            const label = if (font.width(path) <= title.width) path else try font.fit(c.scratch, name, title.width);
            try c.strong(title, label, 12, colors.ink);
            try c.text(rect(right(b) - 35, y, 23, row_h), .{ .value = try c.format("{d}", .{group.rows.len}), .size = 11, .right = true, .color = colors.muted });
            y += row_h;
        }
        const start = skip -| 1;
        skip = 0;
        for (group.rows[start..], start..) |row, i| {
            if (y >= bottom(b)) break;
            const hit = rect(b.x + 2, y, b.width - 31, row_h);
            const label = if (open) |doc| std.mem.trim(u8, doc.line(row), " \t") else name;
            const heat = try c.listItem(&highlight, hit, .{ .mark = index + i }, group.path);
            const chosen = group.tab == ws.active and ws.doc().rowAt(ws.doc().caret.pos) == row;
            if (chosen) try c.rowSelection(hit, 4);
            try c.text(rect(hit.x + 3, y, 42, row_h), .{ .value = try c.format("{d}", .{row + 1}), .face = .code, .right = true, .size = 11.4, .color = colors.muted });
            try c.code(rect(hit.x + 54, y, hit.width - 58, row_h), if (label.len == 0) "…" else label, 12, if (chosen) colors.ink else ui.mix(colors.sub, colors.ink, heat));
            try c.flatTool(rect(right(b) - 28, y + 2, 19, 19), .{ .remove_mark = index + i }, .close, translate(.remove_bookmark), false);
            y += row_h;
        }
    }
    try highlight.paint();
    if (total > page) {
        const h = @max(20, b.height * f(page) / f(total));
        try c.fill(rect(right(b) - 5, b.y + (b.height - h) * f(self.mark_first) / f(total - page), 3, h), c.scrollThumb(0, false), 1.5);
    }
}

pub fn outline(self: *Inspector, canvas: ui.Canvas, b: ui.Rect, ws: *Workspace) !void {
    const c = canvas.clipped(b);
    const colors = c.colors();
    const doc = ws.doc();
    const index = &doc.index;
    const count = index.symbols.items.len;
    if (!doc.isText() or count == 0) {
        if (c.interactive) {
            self.search = .{};
            self.filtering = false;
            self.symbol_first = 0;
        }
        return c.center(b, translate(.no_outline), 12, colors.muted);
    }
    const caret = doc.rowAt(doc.caret.pos);
    const first = &self.symbol_first;
    const row_h: f32 = 23;
    var y = b.y;
    {
        const r = rect(b.x + 7, y + 6, b.width - 47, 23);
        self.search = r;
        const heat = try c.hit(r, .cmd(.outline_filter), translate(.filter_symbols_by_name));
        try c.border(r, if (self.filtering) colors.focus else ui.mix(colors.edge, colors.dim, heat), 3, colors.field);
        try c.icon(rect(r.x + 4, r.y, 19, 23), .search, 13, c.list.theme.iconColor(.search));
        const text = rect(r.x + 26, r.y, r.width - 30, 23);
        if (self.len == 0 and !self.filtering) try c.label(text, translate(.filter_symbols), 11.8, colors.muted) else {
            const value = self.query[0..self.len];
            const w = f(columns.width(value, 0)) * columns.cellWidth(12);
            const x = @min(text.x, right(text) - w - 3);
            const field = c.clipped(text);
            try field.code(rect(x, text.y, w + 2, 23), value, 12, colors.ink);
            if (self.filtering) {
                field.textCaret(x + w + 1, text.y + 5, 13);
                try field.vline(x + w + 1, text.y + 5, 13, colors.ink);
            }
        }
        try c.flatTool(rect(right(b) - 33, y + 5, 25, 25), .cmd(.symbol_view), .funnel, translate(.functions_only), self.functions);
        y += 35;
    }
    var total: usize = 0;
    var active: ?usize = null;
    for (0..count) |i| {
        if (!self.matches(ws, i)) continue;
        const row = index.symbols.items[i].row;
        if (row <= caret) active = i;
        total += 1;
    }
    const header = rect(b.x, y, b.width, 24);
    try c.coat(header, colors.bar, 0, 0.65);
    _ = try c.button(header, .cmd(.expand_outline), translate(.expand_or_collapse_symbols));
    try c.icon(rect(b.x + 5, y, 17, 24), if (self.expanded) .down else .right, 12, colors.sub);
    const title = rect(b.x + 27, y, b.width - 81, 24);
    const suffix = try c.format("   ({d})", .{total});
    const font = c.font(.strong, 12);
    const filename = try font.fit(c.scratch, doc.name(), title.width - font.width(suffix) - 2);
    try c.strong(title, try c.format("{s}{s}", .{ filename, suffix }), 12, colors.ink);
    try c.text(rect(right(b) - 62, y, 47, 24), .{ .value = translate(.line), .size = 11, .right = true, .color = colors.muted });
    y += 25;
    if (!self.expanded) return;
    const area = rect(b.x, y, b.width, bottom(b) - y - 2);
    const page = @max(1, ui.index(area.height / row_h));
    first.* = @min(first.*, total -| page);
    if (total == 0) {
        try c.label(rect(b.x + 16, y, b.width - 30, 34), translate(.no_matching_symbols), 12, colors.muted);
        return;
    }
    var highlight = c.clipped(area).listHighlight(@src(), .{ .radius = 2 });
    var seen: usize = 0;
    for (0..count) |i| {
        if (!self.matches(ws, i)) continue;
        defer seen += 1;
        if (seen < first.*) continue;
        if (y + row_h > bottom(area) + 1) break;
        const row = index.symbols.items[i].row;
        const label = index.symbols.items[i].name(doc);
        const r = rect(b.x + 2, y, b.width - 4, row_h);
        const heat = try c.listItem(&highlight, r, .{ .symbol = i }, label);
        const chosen = i == active;
        if (chosen) try c.rowSelection(r, 4) else if (seen % 2 == 1) try c.fill(r, ui.alpha(colors.ink, 0.008), 0);
        const glyph: Icons.FileIcon = Icons.symbol(c.list.theme, index.symbols.items[i].kind);
        try c.vline(r.x + 14, y, row_h, c.tone(0x434343, 0xc3cdd9));
        try c.hline(r.x + 14, y + row_h * 0.5, 9, c.tone(0x434343, 0xc3cdd9));
        try c.icon(rect(r.x + 25, y, 19, row_h), glyph.kind, 14.6, glyph.color);
        try c.code(rect(r.x + 49, y, r.width - 105, row_h), if (label.len > 0) label else "…", 12.4, if (chosen) colors.ink else ui.mix(colors.sub, colors.ink, heat));
        try c.text(rect(right(r) - 53, y, 39, row_h), .{ .value = try c.format("{d}", .{row + 1}), .face = .code, .right = true, .size = 11.4, .color = if (chosen) colors.ink else colors.muted });
        y += row_h;
    }
    try highlight.paint();
    if (total > page) {
        const h = @max(20, area.height * f(page) / f(total));
        try c.fill(rect(right(b) - 6, area.y + (area.height - h) * f(first.*) / f(total - page), 4, h), c.scrollThumb(0, false), 2);
    }
}
pub fn details(self: *Inspector, canvas: ui.Canvas, b: ui.Rect, ws: *Workspace) !void {
    const c = canvas.clipped(b);
    const colors = c.colors();
    const doc = ws.doc();
    if (doc.start_page) return c.center(b, translate(.no_file_open), 12, colors.muted);
    const idx = &doc.index;
    const glyph = Icons.document(c.list.theme, doc);
    try c.icon(rect(b.x + 12, b.y, 23, 40), glyph.kind, 19, glyph.color);
    try c.fittedTitle(rect(b.x + 42, b.y, b.width - 84, 40), doc.name(), 13.6, .strong, colors.ink);
    try c.flatTool(rect(right(b) - 35, b.y + 7, 26, 26), .cmd(.copy_path), .copy, translate(.copy_file_path), false);
    const head = rect(b.x, b.y + 40, b.width, 25);
    try c.coat(head, colors.bar, 0, 0.65);
    _ = try c.button(head, .cmd(.toggle_details), translate(.expand_or_collapse_file_properties));
    try c.icon(rect(head.x + 5, head.y, 21, 25), if (self.details_open) .down else .right, 12, colors.sub);
    try c.label(rect(head.x + 31, head.y, head.width - 42, 25), translate(.file_properties), 12.1, colors.ink);
    if (!self.details_open) return;
    const Pair = struct { []const u8, []const u8 };
    const pairs: []const Pair = if (doc.image) |*pic| &.{
        .{ translate(.relative_path), ws.relative(doc.path) },
        .{ translate(.dimensions), try c.format("{d} × {d} px", .{ pic.bitmap.source_width, pic.bitmap.source_height }) },
        .{ translate(.preview_size), try c.format("{d} × {d} px", .{ pic.bitmap.width, pic.bitmap.height }) },
        .{ translate(.frames), try c.format("{d}", .{pic.bitmap.frame_count}) },
        .{ translate(.status), translate(.read_only) },
    } else if (doc.binary) |*bin| &.{
        .{ translate(.relative_path), ws.relative(doc.path) },
        .{ translate(.format), bin.info.format.label() },
        .{ translate(.architecture), if (bin.info.architecture().len > 0) bin.info.architecture() else "—" },
        .{ translate(.file_size), try c.format("{d} B", .{bin.bytes.len}) },
        .{ translate(.file_offset), try c.format("0x{X}", .{bin.cursor}) },
        .{ translate(.current_section), if (bin.selected_section) |i| bin.info.sections.items[i].name() else "—" },
        if (bin.info.image_base != null)
            .{ translate(.data_folder), try c.format("{d}", .{bin.info.directories.items.len}) }
        else if (bin.info.format == .archive)
            .{ translate(.members), try c.format("{d}", .{bin.info.member_count}) }
        else
            .{ translate(.segments), try c.format("{d}", .{bin.info.programs.items.len}) },
        .{ translate(.status), if (bin.read_only) translate(.read_only) else if (bin.dirty()) try c.format("{d} B", .{bin.modified_count}) else translate(.saved) },
    } else &.{
        .{ translate(.relative_path), ws.relative(doc.path) },
        .{ translate(.language), c.tr(idx.lang.fileLabel(doc.path)) },
        .{ translate(.encoding), if (doc.has_bom) "UTF-8 BOM" else "UTF-8" },
        .{ translate(.line_ending), if (doc.crlf) "CRLF" else "LF" },
        .{ translate(.lines), try c.format("{d}", .{doc.lineCount()}) },
        .{ translate(.symbols), try c.format("{d}", .{idx.symbols.items.len}) },
        .{ translate(.direct_imports), try c.format("{d}", .{idx.imports.items.len}) },
        .{ translate(.bookmarks), try c.format("{d}", .{doc.bookmarks.items.len}) },
        .{ translate(.status), if (doc.dirty()) translate(.unsaved_changes) else if (doc.untitled) translate(.untitled) else translate(.saved) },
    };
    self.details_first = @min(self.details_first, pairs.len -| ui.index((b.height - 65) / 26));
    var highlight = c.listHighlight(@src(), .{ .radius = 2 });
    for (pairs[self.details_first..], 0..) |pair, i| {
        const y = bottom(head) + f(i) * 26;
        if (y >= bottom(b)) break;
        highlight.track(rect(b.x + 2, y, b.width - 4, 26));
        const label_w = @min(113, b.width * 0.4);
        try c.label(rect(b.x + 15, y, label_w - 18, 26), pair[0], 12.2, colors.sub);
        const value = rect(b.x + label_w, y + 3, b.width - label_w - 10, 20);
        try c.coat(value, colors.field, 4, 0.45);
        try c.fittedTitle(rect(value.x + 6, value.y, value.width - 12, 20), pair[1], 11.9, .ui, colors.ink);
        _ = try c.hit(value, .block, pair[1]);
        try c.hline(b.x, y + 25, b.width, c.tone(0x303030, 0xd0d7e1));
    }
    try highlight.paint();
}
