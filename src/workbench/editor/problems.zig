//! One table per work layer. A wrapped message is one navigation target,
//! with a separate copy button and a file column before the source position.
const std = @import("std");
const ui = @import("../interface.zig");
const Scroll = @import("../panel_scroll.zig");
const Workspace = @import("../../editor/workspace.zig");
const Project = @import("../../editor/project_problems.zig");
const Problems = @This();
const rect = ui.rect;
const f = ui.f;
const right = ui.right;
const line_height = 21;
const font_size = 12.3;
const Row = struct { issue: usize, start: usize, len: usize };
const Key = struct { generation: u64, width: f32 };

model: Project = .{},
key: ?Key = null,
rows: std.ArrayList(Row) = .empty,
scroll: Scroll = .{},
next_issue: usize = 0,
next_byte: usize = 0,

pub fn deinit(self: *Problems, a: std.mem.Allocator) void {
    self.rows.deinit(a);
    self.model.deinit(a);
}

fn layout(self: *Problems, a: std.mem.Allocator, font: anytype, width: f32, end: usize) !void {
    const key = Key{ .generation = self.model.generation, .width = width };
    if (self.key == null or !std.meta.eql(self.key.?, key)) {
        self.key = key;
        self.rows.clearRetainingCapacity();
        self.next_issue = 0;
        self.next_byte = 0;
    }
    // Avoid measuring the entire project on every edit or splitter drag.
    // Use at least one row per unseen issue when estimating the scrollbar.
    while (self.rows.items.len < end and self.next_issue < self.model.items.len) {
        const full = self.model.items[self.next_issue].message;
        var rest = full[self.next_byte..];
        const line = font.takeLine(&rest, width);
        try self.rows.append(a, .{ .issue = self.next_issue, .start = self.next_byte, .len = line.len });
        if (rest.len == 0) {
            self.next_issue += 1;
            self.next_byte = 0;
        } else self.next_byte = full.len - rest.len;
    }
}

pub fn paint(self: *Problems, canvas: ui.Canvas, b: ui.Rect, ws: *Workspace, build: *const @import("../../editor/build_job.zig")) !void {
    if (b.empty()) return;
    try self.model.sync(ws, build);
    const c = canvas.clipped(b);
    const colors = c.colors();
    const h: f32 = 29;
    const width = @max(0, b.width - 19);
    const x = b.x + 6;
    const loc_w = @min(85, width * 0.2);
    const file_w = @min(232, width * 0.26);
    const loc_x = x + width - loc_w;
    const file_x = loc_x - file_w;
    const text_x = x + 26;
    const text_width = file_x - text_x - 31;
    const jobs = self.model.items;
    const busy = self.model.checking or self.model.scanner != null or ws.scan != null;
    const partial = self.model.incomplete or ws.files.truncated or ws.remote() != null;
    const status = if (busy) "…" else if (partial) c.tr(" · 部分结果") else "";
    try c.coat(rect(b.x, b.y, b.width, h), colors.bar, 0, 0.65);
    try c.flatTool(rect(x, b.y + 3, 22, 23), .refresh_problems, .refresh, c.tr("刷新项目问题"), false);
    if (text_width > 0) {
        try c.fittedTitle(rect(text_x, b.y, file_x - text_x - 8, h), try c.format("{s}  {d}{s}", .{ c.tr("问题"), jobs.len, status }), 12, .ui, colors.sub);
        try c.label(rect(file_x, b.y, file_w, h), c.tr("文件名"), 12, colors.sub);
        try c.label(rect(loc_x, b.y, loc_w, h), c.tr("行号"), 12, colors.sub);
    }
    const view = rect(b.x, b.y + h + 3, b.width, b.height - h - 3);
    if (view.empty()) return;
    const content = c.clipped(view);
    if (jobs.len == 0) {
        try content.icon(rect(b.x + 12, view.y + 8, 20, 24), if (busy) .refresh else if (partial) .error_circle else .check_circle, 15, if (busy) colors.sub else if (partial) colors.gold else colors.success);
        return content.label(rect(b.x + 38, view.y + 8, b.width - 50, 24), c.tr(if (busy) "正在检查项目…" else if (partial) "部分文件未完成检查" else "未发现问题"), 12.7, colors.sub);
    }
    if (text_width <= 0) return;
    const page = @max(1, ui.index(@ceil(view.height / line_height)));
    try self.layout(ws.allocator, c.font(.code, font_size), text_width, ui.index(self.scroll.offset / line_height) + page + 128);
    const estimated = self.rows.items.len + (jobs.len - self.next_issue);
    const origin = try self.scroll.begin(c, .problems_scroll, view, f(estimated) * line_height + 3);
    const start = ui.index(@max(0, view.y - origin) / line_height);
    const visible = self.rows.items[start..@min(self.rows.items.len, start + page + 1)];
    var highlight = content.listHighlight(@src(), .{ .radius = 2 });
    var first: usize = 0;
    while (first < visible.len) {
        const i = visible[first].issue;
        var end = first + 1;
        while (end < visible.len and visible[end].issue == i) end += 1;
        const y = origin + f(start + first) * line_height;
        if (y >= ui.bottom(view)) break;
        const item = jobs[i];
        const bounds = rect(x, y, width, f(end - first) * line_height);
        const heat = try content.listItem(&highlight, bounds, .{ .issue = i }, item.path);
        const top = @max(y, @min(view.y, ui.bottom(bounds) - line_height));
        try content.icon(rect(x + 1, top, 21, line_height), .error_circle, 14, switch (item.severity) {
            .err => colors.red,
            .warning => colors.gold,
            .info => colors.sky,
        });
        for (visible[first..end], first..) |line, row| {
            const label = item.message[line.start..][0..line.len];
            try content.code(rect(text_x, origin + f(start + row) * line_height, text_width, line_height), label, font_size, colors.ink);
        }
        const copy = rect(file_x - 28, top, 23, line_height);
        const over = try content.hit(copy, .{ .copy_issue = i }, c.tr("点击复制"));
        try content.icon(copy, .copy, 13, ui.mix(colors.muted, colors.ink, @max(heat * 0.5, over)));
        try content.fittedTitle(rect(file_x, top, file_w - 8, line_height), std.fs.path.basename(item.path), 12.3, .ui, ui.mix(colors.sub, colors.ink, heat));
        try content.code(rect(loc_x, top, loc_w, line_height), try c.format("{d}:{d}", .{ item.row + 1, item.col + 1 }), 12, ui.mix(colors.sub, colors.sky, heat));
        first = end;
    }
    try highlight.paint();
}
