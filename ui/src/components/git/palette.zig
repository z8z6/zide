//! Shared node catalog for the sidebar, drag preview and canvas context menu.
const std = @import("std");
const ui = @import("../controls.zig");
const Graph = @import("graph.zig");
const Plan = @import("plan.zig");
const Panel = @import("root.zig");
const Editor = @import("canvas.zig");
const tr = Panel.tr;
const Palette = @This();
const Rect = ui.Rect;
const Point = ui.Point;
const rect = ui.rect;
const f = ui.f;

pub const items = [_]Plan.Kind{ .branch, .merge, .pick, .rebase };
pub const Menu = struct { at: Point, choice: ?usize = null };
collapsed: bool = false,
menu: ?Menu = null,
bounds: Rect = .{},
list: Rect = .{},
first: usize = 0,

pub fn glyph(kind: Plan.Kind) ui.Icon {
    return switch (kind) {
        .branch => .branch,
        .merge => .node_graph,
        .pick => .copy,
        .rebase => .layers,
    };
}
pub fn tint(c: anytype, kind: Plan.Kind) ui.Color {
    const p = c.colors();
    return switch (kind) {
        .branch => p.aqua,
        .merge => p.gold,
        .pick => p.sky,
        .rebase => p.lilac,
    };
}
fn label(kind: Plan.Kind) []const u8 {
    return switch (kind) {
        .branch => Editor.title(kind),
        .merge => tr("合并节点", "Merge"),
        .pick => tr("拣选节点", "Cherry-pick"),
        .rebase => tr("变基节点", "Rebase"),
    };
}
pub fn help(kind: Plan.Kind) []const u8 {
    return switch (kind) {
        .branch => tr("从选中提交创建本地分支", "Create a branch from the selected commit"),
        .merge => tr("多个分支合入一个目标分支", "Merge multiple inputs into one branch"),
        .pick => tr("将一个提交拣选到目标分支", "Apply one commit to a local branch"),
        .rebase => tr("把本地分支移到新的基点", "Move a local branch to a new base"),
    };
}

pub fn width(self: *const Palette, b: Rect) f32 {
    if (b.width < 215 or b.height < 94) return 0;
    if (self.collapsed or b.width < 620 or b.height < 186) return 35;
    return std.math.clamp(@round(b.width * 0.16), 158, 206);
}

fn row(c: anytype, r: Rect, kind: Plan.Kind, compact: bool, handle: bool) !void {
    const icon = rect(r.x + 1, r.y, 26, r.height);
    try c.icon(icon, glyph(kind), 16, tint(c, kind));
    if (compact) return;
    try c.fittedTitle(rect(r.x + 31, r.y, r.width - 53, r.height), label(kind), 12.3, .ui, c.colors().ink);
    if (handle) try c.icon(rect(ui.right(r) - 21, r.y, 18, r.height), .grip, 12, c.colors().muted);
}

pub fn paint(self: *Palette, panel: *Panel, canvas: anytype, b: Rect, g: *const Graph, comptime map: anytype) !void {
    self.bounds = b;
    self.list = .{};
    if (b.empty()) return;
    const c = canvas.clipped(b);
    const compact = b.width < 70;
    const p = c.colors();
    try c.toolbarSurface(b, 3);
    try c.vline(ui.right(b) - 1, b.y, b.height, ui.alpha(p.line, 0.6));
    var y = b.y + 3;
    if (!compact) {
        try c.strong(rect(b.x + 12, y, b.width - 43, 26), tr("节点库", "Nodes"), 12.4, p.sub);
        try c.flatTool(rect(ui.right(b) - 29, y, 24, 24), map(.toggle_palette), .left, tr("收起节点库", "Collapse nodes"), false);
        y += 29;
    } else if (b.height >= 175 and self.collapsed and panel.canvas.extent.width >= 620) {
        try c.flatTool(rect(b.x + 4, y, 26, 24), map(.toggle_palette), .right, tr("展开节点库", "Expand nodes"), false);
        y += 26;
    }
    const step = @min(@as(f32, if (compact) 31 else 32), (ui.bottom(b) - y - 3) / f(items.len));
    var hover = c.listHighlight(@src(), .{ .radius = 4 });
    for (items) |kind| {
        const r = rect(b.x + 3, y, b.width - 7, step);
        _ = try c.listItem(&hover, r, map(.{ .new_node = kind }), try c.format("{s}  ·  {s}\n{s}", .{ label(kind), help(kind), tr("点击添加，或拖到画布", "Click or drag onto the canvas") }));
        try row(c, r, kind, compact, true);
        y += step;
    }
    try hover.paint();
    if (compact or y + 64 > ui.bottom(b)) return;
    y += 8;
    try c.hline(b.x + 9, y, b.width - 18, ui.alpha(p.line, 0.65));
    try c.strong(rect(b.x + 12, y + 5, b.width - 20, 26), tr("本地分支", "Local branches"), 11.8, p.muted);
    y += 33;
    self.list = rect(b.x, y, b.width, ui.bottom(b) - y - 3);
    const rows = ui.index(self.list.height / 27);
    var count: usize = 0;
    for (g.nodes) |node| for (node.refs) |ref| {
        if (ref.kind == .current or ref.kind == .local) count += 1;
    };
    self.first = @min(self.first, count -| rows);
    var seen: usize = 0;
    var hilite = c.listHighlight(@src(), .{ .radius = 4 });
    for (g.nodes, 0..) |node, i| {
        if (seen >= self.first + rows) break;
        for (node.refs, 0..) |ref, j| {
            if (ref.kind != .current and ref.kind != .local) continue;
            seen += 1;
            if (seen <= self.first or seen > self.first + rows) continue;
            const r = rect(b.x + 4, y, b.width - 9, 27);
            const here = ref.kind == .current;
            if (panel.current_node == i and j == 0) try c.rowSelection(r, 4);
            const hint = try c.format("{s}   {s}\n{s}", .{ ref.name, node.commit.short(), node.commit.subject });
            _ = try c.listItem(&hilite, r, map(.{ .locate_branch = i }), hint);
            const color = @import("graph_view.zig").tint(c, node.lane);
            try c.icon(rect(r.x + 2, r.y, 23, r.height), if (here) .branch else .hash, 13, color);
            const extra: f32 = if (here) 23 else 5;
            try c.fittedTitle(rect(r.x + 27, r.y, r.width - extra - 28, r.height), ref.name, 11.8, .ui, if (here) p.ink else p.sub);
            if (here) try c.icon(rect(ui.right(r) - 20, r.y, 16, r.height), .check, 12, p.aqua);
            y += r.height;
        }
    }
    try hilite.paint();
    if (rows != 0 and count > rows) {
        const h = self.list.height / f(count);
        try c.fill(rect(ui.right(b) - 4, self.list.y + h * f(self.first), 2, h * f(rows)), p.muted, 1);
    }
}

pub fn popup(self: *const Palette, panel: *Panel, c: anytype, b: Rect, comptime map: anytype) !void {
    const state = self.menu orelse return;
    const p = c.colors();
    const w = @min(220, b.width - 8);
    const h = @min(169, b.height - 8);
    if (w < 32 or h < 65) return;
    const x = std.math.clamp(state.at.x, b.x + 4, ui.right(b) - 4 - w);
    const y = std.math.clamp(state.at.y, b.y + 4, ui.bottom(b) - 4 - h);
    const menu = rect(x, y, w, h);
    _ = try c.protectedHit(b, map(.close_node_menu), "");
    try c.menuSurface(menu, 5);
    var top = y + 5;
    if (h > 122) {
        try c.strong(rect(x + 12, top, w - 85, 26), tr("添加节点", "Add node"), 12, p.sub);
        if (panel.graphCommit()) |commit| try c.code(rect(x + w - 70, top, 65, 26), commit.short(), 11.5, p.muted);
        top += 27;
        try c.hline(x + 8, top, w - 16, p.line);
        top += 4;
    }
    var hover = c.listHighlight(@src(), .{ .radius = c.resolve(.menu_item, .{ .hovered = true }).corner(3) });
    const step = (ui.bottom(menu) - top - 5) / f(items.len);
    for (items, 0..) |kind, i| {
        const r = rect(x + 5, top + f(i) * step, w - 10, step);
        _ = try c.menuCandidate(&hover, r, map(.{ .menu_node = kind }), help(kind), state.choice == i, null);
        try row(c, r, kind, false, false);
    }
    try hover.paint();
}

pub fn ghost(c: anytype, p: Point, kind: Plan.Kind) !void {
    const r = rect(p.x - 74, p.y - 14, 148, 29);
    try c.menuSurface(r, 4);
    try row(c, r, kind, false, false);
}
