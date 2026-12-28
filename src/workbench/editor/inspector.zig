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
pub fn list(self: *Inspector, canvas: ui.Canvas, b: ui.Rect, ws: *Workspace, marks: bool) !void {
    const c = canvas.clipped(b);
    const colors = c.colors();
    const doc = ws.doc();
    const index = &doc.index;
    const count = if (marks) doc.bookmarks.items.len else index.symbols.items.len;
    if (!doc.isText() or count == 0) {
        if (c.interactive and !marks) {
            self.search = .{};
            self.filtering = false;
            self.symbol_first = 0;
        }
        return c.center(b, if (marks) c.tr("暂无书签") else c.tr("暂无大纲"), 12, colors.muted);
    }
    const caret = doc.rowAt(doc.caret.pos);
    const first = if (marks) &self.mark_first else &self.symbol_first;
    const row_h: f32 = 23;
    var y = b.y;
    if (!marks) {
        const r = rect(b.x + 7, y + 6, b.width - 47, 23);
        self.search = r;
        const heat = try c.hit(r, .cmd(.outline_filter), c.tr("按名称筛选符号"));
        try c.border(r, if (self.filtering) colors.focus else ui.mix(colors.edge, colors.dim, heat), 3, colors.field);
        try c.icon(rect(r.x + 4, r.y, 19, 23), .search, 13, c.list.theme.iconColor(.search));
        const text = rect(r.x + 26, r.y, r.width - 30, 23);
        if (self.len == 0 and !self.filtering) try c.label(text, c.tr("筛选符号"), 11.8, colors.muted) else {
            const value = self.query[0..self.len];
            const w = f(columns.width(value, 0)) * columns.cellWidth(12);
            const x = @min(text.x, right(text) - w - 3);
            const field = c.clipped(text);
            try field.code(rect(x, text.y, w + 2, 23), value, 12, colors.ink);
            if (self.filtering) try field.vline(x + w + 1, text.y + 5, 13, colors.ink);
        }
        try c.flatTool(rect(right(b) - 33, y + 5, 25, 25), .cmd(.symbol_view), .funnel, c.tr("只显示函数"), self.functions);
        y += 35;
    }
    var total: usize = 0;
    var active: ?usize = null;
    for (0..count) |i| {
        if (!marks and !self.matches(ws, i)) continue;
        const row = if (marks) doc.bookmarks.items[i] else index.symbols.items[i].row;
        if (if (marks) row == caret else row <= caret) active = i;
        total += 1;
    }
    const header = rect(b.x, y, b.width, 24);
    try c.coat(header, colors.bar, 0, 0.65);
    if (!marks) _ = try c.button(header, .cmd(.expand_outline), c.tr("展开或折叠符号"));
    try c.icon(rect(b.x + 5, y, 17, 24), if (marks) .bookmark else if (self.expanded) .down else .right, 12, if (marks) c.list.theme.iconColor(.bookmark) else colors.sub);
    const title = rect(b.x + 27, y, b.width - 81, 24);
    const suffix = try c.format("   ({d})", .{total});
    const font = c.font(.strong, 12);
    const filename = try font.fit(c.scratch, doc.name(), title.width - font.width(suffix) - 2);
    try c.strong(title, try c.format("{s}{s}", .{ filename, suffix }), 12, colors.ink);
    try c.text(rect(right(b) - 62, y, 47, 24), .{ .value = c.tr("行号"), .size = 11, .right = true, .color = colors.muted });
    y += 25;
    if (!marks and !self.expanded) return;
    const area = rect(b.x, y, b.width, bottom(b) - y - 2);
    const page = @max(1, ui.index(area.height / row_h));
    first.* = @min(first.*, total -| page);
    if (total == 0) {
        try c.label(rect(b.x + 16, y, b.width - 30, 34), c.tr("没有匹配的符号"), 12, colors.muted);
        return;
    }
    var highlight = c.clipped(area).listHighlight(@src(), .{ .id = @intFromBool(marks), .radius = 2 });
    var seen: usize = 0;
    for (0..count) |i| {
        if (!marks and !self.matches(ws, i)) continue;
        defer seen += 1;
        if (seen < first.*) continue;
        if (y + row_h > bottom(area) + 1) break;
        const row = if (marks) doc.bookmarks.items[i] else index.symbols.items[i].row;
        const label = if (marks) std.mem.trim(u8, doc.line(row), " \t") else index.symbols.items[i].name(doc);
        const r = rect(b.x + 2, y, b.width - 4, row_h);
        const heat = try c.listItem(&highlight, r, if (marks) .{ .mark = i } else .{ .symbol = i }, label);
        const chosen = i == active;
        if (chosen) try c.rowSelection(r, 4) else if (seen % 2 == 1) try c.fill(r, ui.alpha(colors.ink, 0.008), 0);
        const glyph: Icons.FileIcon = if (marks) .{ .kind = .flag, .color = colors.gold } else Icons.symbol(c.list.theme, index.symbols.items[i].kind);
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
    if (doc.start_page) return c.center(b, c.tr("未打开文件"), 12, colors.muted);
    const idx = &doc.index;
    const glyph = Icons.document(c.list.theme, doc);
    try c.icon(rect(b.x + 12, b.y, 23, 40), glyph.kind, 19, glyph.color);
    try c.fittedTitle(rect(b.x + 42, b.y, b.width - 84, 40), doc.name(), 13.6, .strong, colors.ink);
    try c.flatTool(rect(right(b) - 35, b.y + 7, 26, 26), .cmd(.copy_path), .copy, c.tr("复制文件路径"), false);
    const head = rect(b.x, b.y + 40, b.width, 25);
    try c.coat(head, colors.bar, 0, 0.65);
    _ = try c.button(head, .cmd(.toggle_details), c.tr("展开或收起文件属性"));
    try c.icon(rect(head.x + 5, head.y, 21, 25), if (self.details_open) .down else .right, 12, colors.sub);
    try c.label(rect(head.x + 31, head.y, head.width - 42, 25), c.tr("文件属性"), 12.1, colors.ink);
    if (!self.details_open) return;
    const Pair = struct { []const u8, []const u8 };
    const pairs: []const Pair = if (doc.image) |*pic| &.{
        .{ c.tr("相对路径"), ws.relative(doc.path) },
        .{ c.tr("图像尺寸"), try c.format("{d} × {d} px", .{ pic.bitmap.source_width, pic.bitmap.source_height }) },
        .{ c.tr("预览尺寸"), try c.format("{d} × {d} px", .{ pic.bitmap.width, pic.bitmap.height }) },
        .{ c.tr("图像帧数"), try c.format("{d}", .{pic.bitmap.frame_count}) },
        .{ c.tr("修改状态"), c.tr("只读") },
    } else if (doc.binary) |*bin| &.{
        .{ c.tr("相对路径"), ws.relative(doc.path) },
        .{ c.tr("格式"), bin.info.format.label() },
        .{ c.tr("架构"), if (bin.info.architecture().len > 0) bin.info.architecture() else "—" },
        .{ c.tr("文件大小"), try c.format("{d} B", .{bin.bytes.len}) },
        .{ c.tr("文件偏移"), try c.format("0x{X}", .{bin.cursor}) },
        .{ c.tr("当前节区"), if (bin.selected_section) |i| bin.info.sections.items[i].name() else "—" },
        if (bin.info.image_base != null)
            .{ c.tr("数据目录"), try c.format("{d}", .{bin.info.directories.items.len}) }
        else if (bin.info.format == .archive)
            .{ c.tr("库成员"), try c.format("{d}", .{bin.info.member_count}) }
        else
            .{ c.tr("程序段"), try c.format("{d}", .{bin.info.programs.items.len}) },
        .{ c.tr("修改状态"), if (bin.read_only) c.tr("只读") else if (bin.dirty()) try c.format("{d} B", .{bin.modified_count}) else c.tr("已保存") },
    } else &.{
        .{ c.tr("相对路径"), ws.relative(doc.path) },
        .{ c.tr("语言"), c.tr(idx.lang.fileLabel(doc.path)) },
        .{ c.tr("编码"), if (doc.has_bom) "UTF-8 BOM" else "UTF-8" },
        .{ c.tr("换行符"), if (doc.crlf) "CRLF" else "LF" },
        .{ c.tr("行数"), try c.format("{d}", .{doc.lineCount()}) },
        .{ c.tr("符号"), try c.format("{d}", .{idx.symbols.items.len}) },
        .{ c.tr("直接导入"), try c.format("{d}", .{idx.imports.items.len}) },
        .{ c.tr("书签"), try c.format("{d}", .{doc.bookmarks.items.len}) },
        .{ c.tr("修改状态"), if (doc.dirty()) c.tr("有未保存的修改") else if (doc.untitled) c.tr("未命名") else c.tr("已保存") },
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
