//! Source-level hierarchy with a dependency view available in the same panel.
//! Hollow triangles point to bases. Teal edges denote interface implementation.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const kit = @import("zide_ui");
const Scene = @import("scene.zig");
const Graph = @import("../../editor/type_graph.zig");
const messages = @import("../../strings.zig").catalog;
const rect = ui.rect;
const f = ui.f;
const metrics = kit.FlowLayout.Metrics{ .width = 192, .height = 58, .gap_x = 30, .gap_y = 54 };
const sideways = kit.FlowLayout.Metrics{ .width = metrics.height, .height = metrics.width, .gap_x = 16, .gap_y = 78 };

fn box(layout: kit.FlowLayout, i: usize, horizontal: bool) ui.Rect {
    if (!horizontal) return layout.box(i, metrics);
    const r = layout.box(i, sideways);
    return rect(r.y, r.x, r.height, r.width);
}

pub fn locate(scene: Scene, hit: Scene.Hit, double: bool) ?Scene.Destination {
    _ = double;
    const cache = &scene.cache.classes;
    if (hit == .step) return .{ .position = cache.neighbor(hit.step) orelse return null };
    if (hit.node >= cache.graph.nodes.len) return null;
    const node = cache.graph.nodes[hit.node];
    if (scene.ws.folders.equal(node.path, scene.doc.path)) {
        return .{ .position = scene.doc.startOf(node.row) + node.column };
    }
    return .{ .source = .{ .path = node.path, .row = node.row, .column = node.column } };
}

pub fn paint(scene: Scene, c: ui.Canvas, region: ui.Rect) !Scene.Caption {
    const cache = &scene.cache.classes;
    try cache.buildHierarchy(scene.allocator, scene.ws, scene.doc);
    const graph = cache.graph;
    const layout = cache.layout;
    const view = scene.view;
    const size = layout.size(metrics);
    const upright = @min((region.width - 38) / @max(1, size.x), (region.height - 38) / @max(1, size.y));
    const other = layout.size(sideways);
    const across = @min((region.width - 38) / @max(1, other.y), (region.height - 38) / @max(1, other.x));
    const horizontal = layout.columns >= 4 and across > upright * 1.1;
    const fit = if (horizontal) across else upright;
    const current = cache.current orelse {
        try scene.grid(c, region, 0x10000, 1);
        return .{ .title = translate(.class_hierarchy), .empty = translate(.no_type_declarations_in_this_file) };
    };
    const scope = 0x10001 + current * 1024 + graph.nodes.len * 2 + @as(usize, @intFromBool(horizontal));
    try scene.grid(c, region, scope, std.math.clamp(fit, 0.62, 1.24));
    view.follow(0, box(layout, 0, horizontal));
    const boxes = try c.scratch.alloc(ui.Rect, graph.nodes.len);
    for (boxes, 0..) |*b, i| b.* = view.place(i, box(layout, i, horizontal));
    for (graph.edges) |edge| try wire(c, graph, boxes, edge, view.scale, horizontal);
    const raised = scene.topNode(c) orelse 0;
    for (graph.nodes, 0..) |node, i| if (raised != i) try card(c, boxes[i], node, i, view.scale);
    if (raised < boxes.len) try card(c, boxes[raised], graph.nodes[raised], raised, view.scale);

    const detail = if (graph.truncated)
        translate(.graph_display_limit_reached)
    else if (cache.partial())
        translate(.partial_workspace_index)
    else if (cache.pending() or scene.ws.scan != null)
        translate(.indexing)
    else if (cache.hidden != 0)
        try c.formatText(messages.message(.types_collapsed), .{ graph.nodes.len, cache.hidden })
    else
        try c.formatText(messages.message(.types_relationships), .{ graph.nodes.len, graph.edges.len });
    const title = graph.nodes[0].name;
    return .{
        .step_tips = .{ .previous = translate(.previous_type), .next = translate(.next_type) },
        .expanded = cache.expanded,
        .title = if (cache.count > 1) try c.format("{s}   {d}/{d}", .{ title, current + 1, cache.count }) else title,
        .detail = detail,
        .warning = graph.truncated or cache.partial(),
        .previous = current != 0,
        .next = current + 1 < cache.count,
    };
}

fn wire(c: ui.Canvas, graph: Graph, boxes: []const ui.Rect, edge: Graph.Edge, s: f32, horizontal: bool) !void {
    const parent = boxes[edge.base];
    const child = boxes[edge.child];
    const count = graph.nodes[edge.base].children;
    const joined = count > (if (horizontal) @as(usize, 4) else 13);
    const out = if (joined) 0.5 else f(edge.output + 1) / f(count + 1);
    const in = f(edge.input + 1) / f(graph.nodes[edge.child].parents + 1);
    const from = if (horizontal)
        ui.Point{ .x = child.x, .y = child.y + child.height * in }
    else
        ui.Point{ .x = child.x + child.width * in, .y = child.y };
    const tip = if (horizontal)
        ui.Point{ .x = ui.right(parent) + s, .y = parent.y + parent.height * out }
    else
        ui.Point{ .x = parent.x + parent.width * out, .y = ui.bottom(parent) + s };
    if (@max(from.y, tip.y) + 12 * s < c.clip.y or @min(from.y, tip.y) - 12 * s > ui.bottom(c.clip) or
        @max(from.x, tip.x) + 12 * s < c.clip.x or @min(from.x, tip.x) - 12 * s > ui.right(c.clip)) return;
    const radius = std.math.clamp(4.8 * s, 2.9, 8);
    const to = if (horizontal) ui.Point{ .x = tip.x + radius * 1.65, .y = tip.y } else ui.Point{ .x = tip.x, .y = tip.y + radius * 1.65 };
    const colors = c.colors();
    const tint = if (graph.nodes[edge.base].kind == null) colors.muted else if (edge.implementation) colors.success else colors.sky;
    const hovered = @max(c.controls.heat(.{ .graph_node = edge.base }), c.controls.heat(.{ .graph_node = edge.child }));
    const heat = if (edge.child == 0 or edge.base == 0) @as(f32, 1) else hovered;
    const ink = ui.alpha(tint, 0.78 + 0.22 * heat);
    if (horizontal) try c.cable(from, to, ink, heat) else try c.verticalCable(from, to, ink, heat);
    try c.fill(rect(from.x - 3 * s, from.y - 3 * s, 6 * s, 6 * s), tint, 3 * s);
    if (joined and edge.output != 0) return;
    const dx = if (horizontal) 0 else radius;
    const dy = if (horizontal) radius else 0;
    const left = ui.Point{ .x = to.x - dx, .y = to.y - dy };
    const right = ui.Point{ .x = to.x + dx, .y = to.y + dy };
    try c.line(left, tip, 1.5, tint);
    try c.line(right, tip, 1.5, tint);
    try c.line(left, right, 1.5, tint);
}

fn card(c: ui.Canvas, b: ui.Rect, node: Graph.Node, i: usize, s: f32) !void {
    if (b.intersect(c.clip).empty()) return;
    const colors = c.colors();
    const external = node.kind == null;
    const kind = if (node.kind) |tag| switch (tag) {
        .class => "class",
        .interface => "interface",
        .structure => "struct",
        .record => "record",
    } else translate(.external_types);
    const title = try c.format("{s} {s}", .{ kind, node.name });
    const hint = if (external) translate(.no_unique_declaration_click_to_go_to_the) else translate(.click_to_go_to_the_type_declaration);
    const tip = try c.format("{s}\n{s}    L{d}\n{s}", .{ title, node.path, node.row + 1, hint });
    const hot = try c.hit(b, .{ .graph_node = i }, tip);
    const face = kit.GraphNode{
        .title = node.name,
        .icon = if (external) .popout else if (node.kind == .interface) .interface_type else if (node.kind == .class) .class_type else .type_symbol,
        .badge = if (i == 0) colors.gold else null,
        .accent = ui.rgb(if (external) 0x545862 else if (node.kind == .interface) 0x136f65 else if (i == 0) 0x365ea9 else 0x544785),
        .scale = s,
        .header_height = 26,
        .padding = 3,
        .row_height = metrics.height - 32,
    };
    try face.paint(c, b, .{ .selected = i == 0, .hover = hot });
    if (s < 0.43) return;
    const inner = c.clipped(b);
    const footer = rect(b.x + 10 * s, b.y + 29 * s, b.width - 20 * s, 23 * s);
    const label = if (node.folded == 0) kind else try c.format("{s} +{d}", .{ kind, node.folded });
    const width = c.font(.code, 11.5 * s).width(label) + 8 * s;
    try inner.text(footer, .{ .value = label, .size = 11.5 * s, .face = .code, .color = if (external) colors.muted else if (node.kind == .interface) colors.success else colors.lilac });
    const source = try c.format("{s} · {d}", .{ std.fs.path.basename(node.path), node.row + 1 });
    if (footer.width > width) {
        const room = rect(footer.x + width, footer.y, footer.width - width, footer.height);
        try inner.text(room, .{ .value = try c.font(.ui, 11.5 * s).fit(c.scratch, source, room.width), .size = 11.5 * s, .right = true, .color = colors.sub });
    }
}
