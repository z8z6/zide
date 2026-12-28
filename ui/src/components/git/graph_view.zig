//! A clipped, virtualized commit graph. Only crossings and nodes intersecting
//! the viewport are painted. The route is computed once by the Git worker.
const std = @import("std");
const ui = @import("../controls.zig");
const Panel = @import("root.zig");
const Graph = Panel.Graph;
const f = ui.f;
const rect = ui.rect;
const tr = Panel.tr;

pub fn tint(c: anytype, lane: usize) ui.Color {
    const p = c.colors();
    return switch (lane % 7) {
        0 => p.aqua,
        1 => p.lilac,
        2 => p.gold,
        3 => p.sky,
        4 => c.tone(0xf798b1, 0xab405a),
        5 => p.success,
        else => c.tone(0xec9762, 0x9a4517),
    };
}

const Layout = struct {
    top: f32,
    left: f32,
    step: f32,
    pitch: f32,
    first: usize,
    offset: usize,

    fn x(l: Layout, lane: usize) f32 {
        return l.left + (f(lane) - f(l.offset)) * l.pitch;
    }
    fn y(l: Layout, row: usize) f32 {
        return l.top + (f(row) - f(l.first) + 0.5) * l.step;
    }
};

fn curve(c: anytype, from: ui.Point, to: ui.Point, color: ui.Color) !void {
    if (to.y < c.clip.y - 2 or from.y > ui.bottom(c.clip) + 2) return;
    var p = from;
    for (1..11) |i| {
        const t = f(i) / 10;
        const q = ui.Point{
            .x = from.x + (to.x - from.x) * (t * t * (3 - 2 * t)),
            .y = from.y + (to.y - from.y) * t,
        };
        try c.line(p, q, 1.65, color);
        p = q;
    }
}

fn paths(c: anytype, g: *const Graph, l: Layout, last: usize) !void {
    for (g.links) |link| {
        if (link.from >= last) break;
        if (link.to < l.first) continue;
        const a = l.x(g.nodes[link.from].lane);
        const track = l.x(link.lane);
        const b = if (link.to < g.nodes.len) l.x(g.nodes[link.to].lane) else track;
        if (@max(a, track, b) < c.clip.x or @min(a, track, b) > ui.right(c.clip)) continue;
        const y0 = l.y(link.from);
        const y1 = if (link.to < g.nodes.len) l.y(link.to) else l.y(link.to) - l.step * 0.5;
        const color = tint(c, link.lane);
        const bend = @min(21, (y1 - y0) / @as(f32, if (a != track and b != track) 2 else 1));
        const start = if (a == track) y0 else y0 + bend;
        const end = if (b == track) y1 else y1 - bend;
        if (a != track) try curve(c, .{ .x = a, .y = y0 }, .{ .x = track, .y = start }, color);
        if (end > start) try c.line(.{ .x = track, .y = @max(c.clip.y - 2, start) }, .{ .x = track, .y = @min(ui.bottom(c.clip) + 2, end) }, 1.65, color);
        if (b != track) try curve(c, .{ .x = track, .y = end }, .{ .x = b, .y = y1 }, color);
    }
}

fn dot(c: anytype, x: f32, y: f32, radius: f32, color: ui.Color) !void {
    try c.fill(rect(x - radius, y - radius, 2 * radius, 2 * radius), color, radius);
}

fn mark(c: anytype, g: *const Graph, l: Layout, i: usize, active: bool) !void {
    const row = &g.nodes[i];
    const color = tint(c, row.lane);
    const x = l.x(row.lane);
    const y = l.y(i);
    if (x < c.clip.x or x > ui.right(c.clip)) {
        const left = x < c.clip.x;
        try c.icon(rect(if (left) c.clip.x else ui.right(c.clip) - 11, y - 7, 11, 14), if (left) .left else .right, 11, color);
        return;
    }
    const head = g.head == i;
    const outer: f32 = if (head) 6.2 else if (row.merge()) 4.9 else 3.65;
    const bg = c.tone(0x19191a, 0xf5f5f4);
    if (active or head) {
        try dot(c, x, y, outer + 1.1, bg);
        try dot(c, x, y, outer, color);
        try dot(c, x, y, outer - 1.35, bg);
        try dot(c, x, y, outer - 3, color);
    } else {
        try dot(c, x, y, outer, color);
        if (row.merge()) try dot(c, x, y, 2.5, bg);
    }
}

pub fn tip(c: anytype, g: *const Graph, i: usize) ![]const u8 {
    const row = &g.nodes[i];
    const commit = row.commit;
    var names: []const u8 = if (g.head == i) "HEAD" else "";
    for (row.refs[0..@min(8, row.refs.len)]) |ref| {
        names = try c.format("{s}{s}{s}", .{ names, if (names.len == 0) @as([]const u8, "") else "  ·  ", ref.name });
    }
    if (row.refs.len > 8) names = try c.format("{s}  +{d}", .{ names, row.refs.len - 8 });
    return c.format("{s}\n{s}   ·   {s}\n{s}{s}{s}", .{
        commit.subject, commit.author, commit.date, commit.oid, if (names.len == 0) @as([]const u8, "") else "\n", names,
    });
}

fn chip(c: anytype, x: f32, y: f32, room: f32, icon: ?ui.Icon, label: []const u8, color: ui.Color) !f32 {
    if (room < 35) return 0;
    const prefix: f32 = if (icon != null) 21 else 6;
    const width = @min(room, 172, @ceil(c.font(.ui, 11).width(label)) + prefix + 7);
    const b = rect(x, y - 8.5, width, 17);
    try c.fill(b, ui.alpha(color, if (c.list.theme == .light) 0.11 else 0.17), 4);
    if (icon) |glyph| try c.icon(rect(x + 4, b.y, 14, b.height), glyph, 12, color);
    try c.fittedTitle(rect(x + prefix, b.y, width - prefix - 3, b.height), label, 11, .ui, color);
    return width + 5;
}

fn badges(c: anytype, g: *const Graph, i: usize, start: f32, y: f32, end: f32) !f32 {
    const row = &g.nodes[i];
    const color = tint(c, row.lane);
    var x = start;
    var shown: usize = 0;
    if (g.head == i and (row.refs.len == 0 or row.refs[0].kind != .current)) {
        x += try chip(c, x, y, end - x, .crosshair, "HEAD", color);
    }
    for (row.refs) |ref| {
        const room = end - x;
        if (shown == 2 or room < 38) break;
        const label = if (ref.kind == .current) try c.format("HEAD  {s}", .{ref.name}) else ref.name;
        const fg = switch (ref.kind) {
            .remote => c.colors().sky,
            .tag => c.colors().gold,
            .local, .current => color,
        };
        const icon: ui.Icon = switch (ref.kind) {
            .current, .local => .branch,
            .remote => .server,
            .tag => .flag,
        };
        x += try chip(c, x, y, room, icon, label, fg);
        shown += 1;
    }
    if (shown < row.refs.len and end - x >= 22) {
        try c.label(rect(x, y - 9, end - x, 18), try c.format("+{d}", .{row.refs.len - shown}), 10.7, c.colors().muted);
        x += 25;
    }
    return x;
}

fn caption(c: anytype, g: *const Graph, i: usize, b: ui.Rect, active: bool) !void {
    if (b.width < 8) return;
    const row = &g.nodes[i];
    const item = row.commit;
    const p = c.colors();
    const subject = if (item.subject.len == 0) tr("无标题提交", "Untitled commit") else item.subject;
    const color = if (active or g.head == i) p.ink else p.sub;
    if (b.height > 30) {
        try c.fittedTitle(rect(b.x, b.y, b.width, 19), subject, 12.1, .ui, color);
        const end = ui.right(b);
        const x = try badges(c, g, i, b.x, b.y + 28, end - @min(67, b.width * 0.38));
        const metadata = if (end - x > 160) try c.format("{s}   {s}", .{ item.short(), item.date }) else item.short();
        try c.fittedTitle(rect(x, b.y + 19, end - x, 18), metadata, 10.9, .code, p.muted);
        return;
    }
    var end = ui.right(b);
    if (b.width >= 245) {
        end -= 63;
        try c.code(rect(end, b.y, 63, b.height), item.short(), 11.2, if (active) p.gold else p.muted);
    }
    if (b.width >= 430) {
        end -= 87;
        try c.code(rect(end, b.y, 80, b.height), item.date, 11.2, p.muted);
    }
    if (b.width >= 560) {
        const w = @min(144, b.width * 0.17);
        end -= w;
        try c.fittedTitle(rect(end, b.y, w - 10, b.height), item.author, 11.5, .ui, p.muted);
    }
    const x = try badges(c, g, i, b.x, ui.cy(b), b.x + (end - b.x) * 0.6);
    try c.fittedTitle(rect(x, b.y, end - x - 6, b.height), subject, 12.3, .ui, color);
}

pub fn paint(self: *Panel, canvas: anytype, bounds: ui.Rect, g: *const Graph, comptime map: anytype) !void {
    const step: f32 = if (bounds.width < 480) 39 else 25;
    const pitch: f32 = if (bounds.width < 480) 13 else 16;
    const budget = @max(1, ui.index((bounds.width * 0.36 - 11) / pitch));
    const lanes = @min(g.lanes, budget);
    self.lane_count = lanes;
    const lane_overflow = g.lanes > lanes;
    const count = g.nodes.len;
    const more = g.more or lane_overflow;
    const footer: f32 = if (more and bounds.height >= 60) 23 else 0;
    const b = rect(bounds.x, bounds.y, bounds.width, bounds.height - footer);
    self.list_bounds = b;
    const visible = @max(1, ui.index(b.height / step));
    if (self.reveal_node) {
        if (self.current_node) |idx| {
            if (idx < self.list_first or idx >= self.list_first + visible)
                self.list_first = idx -| (visible / 2);
            const lane = g.nodes[idx].lane;
            if (lane < self.lane_first or lane >= self.lane_first + lanes)
                self.lane_first = lane -| (lanes / 2);
        }
        self.reveal_node = false;
    }
    self.list_first = @min(self.list_first, count -| visible);
    self.lane_first = @min(self.lane_first, g.lanes -| lanes);
    const last = @min(count, self.list_first + visible + 1);
    const c = canvas.clipped(b);
    const l = Layout{
        .top = b.y,
        .left = b.x + 16,
        .step = step,
        .pitch = pitch,
        .first = self.list_first,
        .offset = self.lane_first,
    };
    const gutter = rect(b.x + 6, b.y, 20 + f(lanes -| 1) * pitch, b.height);
    const rails = c.clipped(gutter);
    var highlight = c.listHighlight(@src(), .{ .radius = 4 });
    for (self.list_first..last) |i| {
        const r = rect(b.x + 4, l.y(i) - step * 0.5, b.width - 9, step);
        if (r.intersect(c.clip).empty()) continue;
        _ = try c.listItem(&highlight, r, map(.{ .choose_node = i }), try tip(c, g, i));
        if (self.current_node == i) try c.rowSelection(r, 4);
    }
    try highlight.paint();
    try paths(rails, g, l, last);
    for (self.list_first..last) |i| {
        const y = l.y(i) - step * 0.5;
        if (y >= ui.bottom(c.clip)) break;
        try mark(rails, g, l, i, self.current_node == i);
        const x = ui.right(gutter) + 5;
        try caption(c, g, i, rect(x, y, ui.right(b) - x - 9, step), self.current_node == i);
    }
    try @import("paint.zig").scrollBar(c, b, self.list_first, count, step);
    if (footer == 0) return;
    const foot = rect(b.x + 3, ui.bottom(b), b.width - 6, footer);
    try canvas.hline(foot.x, foot.y, foot.width, canvas.colors().line);
    var x = foot.x;
    if (lane_overflow) {
        const left = tr("向左查看分支", "Previous lanes");
        const right = tr("向右查看分支", "Next lanes");
        try canvas.flatTool(rect(x, foot.y + 1, 22, 22), map(.lane_left), .left, left, false);
        try canvas.flatTool(rect(x + 23, foot.y + 1, 22, 22), map(.lane_right), .right, right, false);
        x += 49;
    }
    if (g.more and ui.right(foot) > x + 36) {
        const button = rect(x, foot.y + 1, ui.right(foot) - x, 22);
        const can_load = g.limit < Graph.max_limit;
        const label = if (can_load) tr("加载更早的提交", "Load older commits") else tr("已达到显示上限", "Display limit reached");
        const heat = if (can_load) try canvas.hit(button, map(.graph_more), label) else 0;
        const text = try canvas.format("{s}   ·   {d}", .{ label, count });
        try canvas.center(button, try canvas.font(.ui, 11.4).fit(canvas.scratch, text, button.width - 6), 11.4, if (heat > 0) canvas.colors().ink else canvas.colors().muted);
    }
}
