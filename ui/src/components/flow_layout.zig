//! Layered placement for directed graphs, including joins, cycles, isolated
//! nodes and self loops. Stable source order within a layer is intentional.
const std = @import("std");
const ui = @import("controls.zig");
const Layout = @This();
const Allocator = std.mem.Allocator;

pub const Edge = struct { from: usize, to: usize };
pub const Cell = struct { rank: usize = 0, column: usize = 0 };
pub const Metrics = struct {
    width: f32,
    height: f32,
    gap_x: f32,
    gap_y: f32,
};
cells: []const Cell = &.{},
widths: []const usize = &.{},
columns: usize = 0,

pub fn size(self: Layout, m: Metrics) ui.Point {
    return .{
        .x = ui.f(self.columns) * m.width + ui.f(self.columns -| 1) * m.gap_x,
        .y = ui.f(self.widths.len) * m.height + ui.f(self.widths.len -| 1) * m.gap_y,
    };
}

pub fn box(self: Layout, i: usize, m: Metrics) ui.Rect {
    const cell = self.cells[i];
    const w = ui.f(self.widths[cell.rank]);
    const x = (ui.f(cell.column) - (w - 1) / 2) * (m.width + m.gap_x);
    const y = (ui.f(cell.rank) - ui.f(self.widths.len - 1) / 2) * (m.height + m.gap_y);
    return ui.rect(x - m.width / 2, y - m.height / 2, m.width, m.height);
}

/// All output belongs to the caller's arena. The graph is never recursively
/// visited, even for a very long chain. Running time is O(nodes + edges).
pub fn build(arena: Allocator, count: usize, edges: []const Edge) !Layout {
    return arrange(arena, count, edges, false);
}

/// Allow independent roots to share the first row, e.g. a class that
/// inherits from multiple interfaces. Keep their join below every parent.
pub fn hierarchy(arena: Allocator, count: usize, edges: []const Edge) !Layout {
    return arrange(arena, count, edges, true);
}

fn arrange(arena: Allocator, count: usize, edges: []const Edge, shared_roots: bool) !Layout {
    if (count == 0 and edges.len == 0) return .{};
    const State = enum { unseen, visiting, done };
    const Vertex = struct {
        state: State = .unseen,
        first: ?usize = null,
        next: ?usize = null,
        order: usize = 0,
    };
    const nodes = try arena.alloc(Vertex, count);
    @memset(nodes, .{});
    const links = try arena.alloc(?usize, edges.len);
    var cursor = edges.len;
    while (cursor != 0) {
        cursor -= 1;
        const edge = edges[cursor];
        if (edge.from >= count or edge.to >= count) return error.InvalidEdge;
        links[cursor] = nodes[edge.from].first;
        nodes[edge.from].first = cursor;
        nodes[edge.from].next = cursor;
    }
    const cells = try arena.alloc(Cell, count);
    @memset(cells, .{});
    const stack = try arena.alloc(usize, count);
    const order = try arena.alloc(usize, count);
    var rank_count: usize = 0;
    var first = count;
    for (nodes, 0..) |*start, root| {
        if (start.state != .unseen) continue;
        start.state = .visiting;
        var depth: usize = 1;
        stack[0] = root;
        while (depth > 0) {
            const id = stack[depth - 1];
            const v = &nodes[id];
            if (v.next) |j| {
                v.next = links[j];
                const to = edges[j].to;
                if (nodes[to].state != .unseen) continue;
                nodes[to].state = .visiting;
                stack[depth] = to;
                depth += 1;
            } else {
                first -= 1;
                order[first] = id;
                v.order = first;
                v.state = .done;
                depth -= 1;
            }
        }
        if (shared_roots and first != 0) continue;
        // Reverse postorder ignores feedback arcs for placement only.
        // The original edges remain intact for the renderer.
        if (!shared_roots) cells[root].rank = rank_count;
        for (order[first..]) |i| {
            const level = cells[i].rank + 1;
            rank_count = @max(rank_count, level);
            var next = nodes[i].first;
            while (next) |j| : (next = links[j]) {
                const to = edges[j].to;
                if (nodes[to].order > nodes[i].order and order[nodes[to].order] == to)
                    cells[to].rank = @max(level, cells[to].rank);
            }
        }
        first = count;
    }
    const widths = try arena.alloc(usize, rank_count);
    @memset(widths, 0);
    var columns: usize = 0;
    for (cells) |*cell| {
        cell.column = widths[cell.rank];
        widths[cell.rank] += 1;
        columns = @max(columns, widths[cell.rank]);
    }
    return .{ .cells = cells, .widths = widths, .columns = columns };
}

test "directed layout aligns a diamond, retains cycles and isolates unreachable blocks" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layout = try build(a, 6, &.{
        .{ .from = 0, .to = 1 }, .{ .from = 0, .to = 2 },
        .{ .from = 1, .to = 3 }, .{ .from = 2, .to = 3 },
        .{ .from = 3, .to = 1 }, .{ .from = 2, .to = 2 },
        .{ .from = 4, .to = 3 },
    });
    try t.expectEqualSlices(usize, &.{ 1, 2, 1, 1, 1 }, layout.widths);
    const m: Metrics = .{ .width = 160, .height = 62, .gap_x = 30, .gap_y = 36 };
    try t.expectEqual(ui.cx(layout.box(0, m)), ui.cx(layout.box(3, m)));
    try t.expect(ui.right(layout.box(1, m)) < layout.box(2, m).x);
    try t.expectError(error.InvalidEdge, build(a, 2, &.{.{ .from = 0, .to = 2 }}));
}

test "hierarchy layout places a shared child below both parents even when discovered first" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const l = try hierarchy(arena.allocator(), 4, &.{
        .{ .from = 1, .to = 0 }, .{ .from = 2, .to = 0 }, .{ .from = 0, .to = 3 },
    });
    try t.expectEqualSlices(usize, &.{ 2, 1, 1 }, l.widths);
    try t.expectEqual(1, l.cells[0].rank);
}
