//! IR visualizer. Edges always point into the top of a card. Back edges and
//! edges that skip ranks travel outside the cards, including for self loops.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const kit = @import("zide_ui");
const Scene = @import("scene.zig");
const Flow = @import("../../editor/flow/blocks.zig");
const messages = @import("../../strings.zig").catalog;
const rect = ui.rect;
const f = ui.f;
const metrics = kit.FlowLayout.Metrics{ .width = 178, .height = 68, .gap_x = 36, .gap_y = 44 };

pub fn locate(scene: Scene, hit: Scene.Hit, double: bool) ?Scene.Destination {
    const cache = &scene.cache.flow;
    if (cache.file != scene.file or cache.revision != scene.doc.revision) return null;
    const pos = switch (hit) {
        .step => |forward| cache.neighbor(forward) orelse return null,
        .node => |i| if (i < cache.graph.blocks.len) cache.graph.blocks[i].target(double) else return null,
    };
    return .{ .position = pos };
}

pub fn paint(scene: Scene, c: ui.Canvas, region: ui.Rect) !Scene.Caption {
    const cache = &scene.cache.flow;
    try cache.update(scene.allocator, scene.doc, scene.file);
    const graph = cache.graph;
    const layout = cache.layout;
    const view = scene.view;
    const size = layout.size(metrics);
    const fit = @min((region.width - 38) / @max(1, size.x), (region.height - 38) / @max(1, size.y));
    try scene.grid(c, region, (cache.current orelse 0) + 1, std.math.clamp(fit, 0.60, 1.20));
    const current = cache.current orelse return .{ .title = translate(.basic_blocks), .empty = translate(.no_function_body_to_visualize) };
    const scope = cache.regions.items[current];
    const doc = scene.doc;
    const line = doc.line(doc.rowAt(doc.caret.pos));
    const indent = line.len - std.mem.trimStart(u8, line, " \t").len;
    const active = graph.active(@max(doc.caret.pos, doc.startOf(doc.rowAt(doc.caret.pos)) + indent));
    if (active) |id| view.follow(id, layout.box(id, metrics));
    const boxes = try c.scratch.alloc(ui.Rect, graph.blocks.len);
    for (boxes, 0..) |*b, i| b.* = view.place(i, layout.box(i, metrics));
    const raised = scene.topNode(c);
    const data = Drawing{
        .scene = scene,
        .c = c,
        .graph = graph,
        .boxes = boxes,
        .active = active,
        .width = size.x * view.scale,
        .scale = view.scale,
    };
    for (graph.edges, 0..) |edge, i| try data.wire(edge, i);
    for (boxes, 0..) |_, i| if (raised != i) try data.card(i);
    if (raised) |i| if (i < boxes.len) try data.card(i);

    const detail = if (graph.truncated)
        translate(.graph_display_limit_reached)
    else if (graph.missing > 0)
        try c.formatText(messages.message(.unresolved_targets), .{graph.missing})
    else
        try c.formatText(messages.message(.blocks_edges), .{ graph.blocks.len, graph.edges.len });
    return .{
        .title = if (cache.regions.items.len > 1) try c.format("{s}   {d}/{d}", .{ scope.label(doc), current + 1, cache.regions.items.len }) else scope.label(doc),
        .detail = detail,
        .warning = graph.truncated or graph.missing != 0,
        .empty = if (boxes.len == 0) translate(.no_function_body_to_visualize) else null,
        .previous = current > 0,
        .next = current + 1 < cache.regions.items.len,
    };
}

const Drawing = struct {
    scene: Scene,
    c: ui.Canvas,
    graph: Flow.Graph,
    boxes: []const ui.Rect,
    active: ?usize,
    width: f32,
    scale: f32,

    fn back(self: Drawing, edge: Flow.Edge) bool {
        const cells = self.scene.cache.flow.layout.cells;
        return cells[edge.to].rank <= cells[edge.from].rank;
    }

    fn color(self: Drawing, edge: Flow.Edge) ui.Color {
        const colors = self.c.colors();
        if (self.back(edge)) return colors.gold;
        return switch (edge.kind) {
            .on_true, .normal => colors.success,
            .on_false, .unwind => colors.red,
            .fallback => colors.lilac,
            .fallthrough, .inferred => colors.aqua,
            .case, .direct => colors.sky,
        };
    }

    fn output(self: Drawing, i: usize) ui.Point {
        const edge = self.graph.edges[i];
        const from = self.graph.blocks[edge.from];
        const b = self.boxes[edge.from];
        // Source order need not agree with the spatial order of the branch
        // destinations. Ports and their T/F labels move together.
        var slot = i - from.edge_start;
        if (from.outgoing == 2) {
            const edges = self.graph.edges[from.edge_start..][0..2];
            if (self.boxes[edges[0].to].x > self.boxes[edges[1].to].x) slot = 1 - slot;
        }
        const x = (f(slot) + 1) / f(from.outgoing + 1);
        return .{ .x = b.x + x * b.width, .y = ui.bottom(b) };
    }

    fn wire(self: Drawing, edge: Flow.Edge, i: usize) !void {
        const c = self.c;
        const s = self.scale;
        const from = self.output(i);
        const dst = self.boxes[edge.to];
        const fraction = (f(edge.input) + 1) / f(self.graph.blocks[edge.to].incoming + 1);
        const to = ui.Point{ .x = dst.x + fraction * dst.width, .y = dst.y - 2 * s };
        const gap = 18 * s;
        if (@max(from.y, to.y) + gap < c.clip.y or @min(from.y, to.y) - gap > ui.bottom(c.clip)) return;
        const color_ = self.color(edge);
        const hot = @max(c.controls.heat(.{ .graph_node = edge.from }), c.controls.heat(.{ .graph_node = edge.to }));
        const heat = if (edge.from == self.active or edge.to == self.active) @as(f32, 1) else hot;
        const ink = ui.alpha(color_, 0.80 + 0.20 * heat);
        const cells = self.scene.cache.flow.layout.cells;
        if (cells[edge.to].rank == cells[edge.from].rank + 1 and to.y > from.y + 8 * s) {
            try c.verticalCable(from, to, ink, heat);
        } else {
            const center = self.scene.view.origin().x;
            const left = from.x + to.x < 2 * center;
            const extra = (11 + 4 * f(i % 3)) * s;
            const track = if (left)
                @min(center - self.width / 2, self.boxes[edge.from].x, dst.x) - extra
            else
                @max(center + self.width / 2, ui.right(self.boxes[edge.from]), ui.right(dst)) + extra;
            const exit = ui.Point{ .x = track, .y = from.y + gap };
            const enter = ui.Point{ .x = track, .y = to.y - gap };
            try c.verticalCable(from, exit, ink, heat);
            try c.verticalCable(exit, enter, ink, heat);
            try c.verticalCable(enter, to, ink, heat);
        }
        // Keep direction readable when animation is disabled.
        const arrow = std.math.clamp(4.2 * s, 2.8, 7.5);
        for ([_]f32{ -arrow, arrow }) |dx| {
            try c.line(.{ .x = to.x + dx, .y = to.y - 1.3 * arrow }, to, 1.8, color_);
        }
    }

    fn card(self: Drawing, i: usize) !void {
        const c = self.c;
        const b = self.boxes[i];
        if (b.intersect(c.clip).empty()) return;
        const doc = self.scene.doc;
        const block = self.graph.blocks[i];
        const colors = c.colors();
        const s = self.scale;
        const exit = block.outgoing == 0 and block.unresolved == 0;
        const fork = block.outgoing > 1;
        const accent = ui.rgb(if (block.unresolved > 0) 0xbb6b18 else if (i == 0) 0x13766a else if (exit) 0xac3946 else if (fork) 0x365ea9 else 0x51507f);
        const node = kit.GraphNode{
            .title = block.title(doc),
            .icon = if (block.unresolved > 0) .warning else if (i == 0) .entry_point else if (exit) .return_flow else if (fork) .flow_branch else .basic_block,
            .badge = if (i == self.active) colors.gold else null,
            .scale = s,
            .accent = accent,
            .header_height = 24,
            .padding = 3,
            .row_height = metrics.height - 30,
        };
        const term = if (block.terminator) |span| short(span.text(doc)) else if (block.last) |span| short(span.text(doc)) else "";
        const first = if (block.first) |span| short(span.text(doc)) else translate(.empty_block);
        const summary = if (std.mem.eql(u8, first, term) or term.len == 0) first else try c.format("{s}\n{s}", .{ first, term });
        const tip = try c.format("{s}    L{d}\n{s}\n{s}", .{ node.title, block.row + 1, summary, translate(.click_for_block_start_double_click_for_terminator) });
        const hot = try c.hit(b, .{ .graph_node = i }, tip);
        try node.paint(c, b, .{ .selected = i == self.active, .hover = hot });
        const inner = c.clipped(b);
        if (s >= 0.43) {
            const body = rect(b.x + 10 * s, b.y + 26 * s, b.width - 20 * s, 19 * s);
            const font = c.font(.code, 11.8 * s);
            const sample = if (std.mem.find(u8, first, ", !dbg ")) |at| first[0..at] else first;
            const value = if (font.width(sample) <= body.width - 2) sample else try c.format("{s}…", .{sample[0..font.lineEnd(sample, body.width - 2 - font.width("…"))]});
            try inner.text(body, .{ .value = value, .size = 11.8 * s, .face = .code, .color = colors.ink });
            const footer = rect(b.x + 10 * s, b.y + 45 * s, b.width - 20 * s, 18 * s);
            const line = try c.format("L{d}", .{block.row + 1});
            try inner.label(footer, line, 10.8 * s, colors.muted);
            const op = std.mem.sliceTo(term, ' ');
            const branch = if (block.outgoing > 0) self.graph.edges[block.edge_start].kind else Flow.Branch.direct;
            const text = if (block.unresolved != 0)
                try c.formatText(messages.message(.unresolved_targets), .{block.unresolved})
            else if (branch == .fallthrough)
                translate(.fallthrough)
            else if (branch == .inferred)
                translate(.inferred_successor)
            else if (branch == .on_true and block.outgoing == 2)
                ""
            else if (block.terminator != null) op else "";
            const room = footer.width - 64 * s;
            if (text.len != 0 and room > 0) {
                try inner.text(rect(ui.right(footer) - room, footer.y, room, footer.height), .{
                    .value = try c.font(.ui, 10.8 * s).fit(c.scratch, text, room),
                    .size = 10.8 * s,
                    .right = true,
                    .color = if (block.unresolved != 0) colors.gold else colors.sub,
                });
            }
        }
        if (block.outgoing > 20) return;
        for (block.edge_start..block.edge_start + block.outgoing) |j| {
            const edge = self.graph.edges[j];
            const point = self.output(j);
            const tint = self.color(edge);
            try c.fill(rect(point.x - 3.2 * s, point.y - 3.2 * s, 6.4 * s, 6.4 * s), tint, 3.2 * s);
            if (s >= 0.5 and block.outgoing == 2 and (edge.kind == .on_true or edge.kind == .on_false)) {
                try inner.center(rect(point.x - 18 * s, point.y - 23 * s, 36 * s, 17 * s), if (edge.kind == .on_true) "T" else "F", 11 * s, tint);
            }
        }
    }
};

fn short(bytes: []const u8) []const u8 {
    var end = @min(bytes.len, 192);
    while (end != 0 and end < bytes.len and bytes[end] & 0xc0 == 0x80) end -= 1;
    return bytes[0..end];
}
