//! Cache a compact function directory and one materialized CFG per layer.
//! Cameras remain independent across views. No borrowed document slices
//! survive a revision change and no work is done while the panel is hidden.
const std = @import("std");
const Doc = @import("../../editor/document.zig");
const Region = @import("../../editor/flow/regions.zig");
const Flow = @import("../../editor/flow/blocks.zig");
const Layout = @import("zide_ui").FlowLayout;
const Cache = @This();
const Allocator = std.mem.Allocator;

regions: std.ArrayList(Region.Region) = .empty,
file: ?u64 = null,
revision: ?u64 = null,
current: ?usize = null,
graph: Flow.Graph = .{},
layout: Layout = .{},
storage: std.heap.ArenaAllocator.State = .{},

fn clear(self: *Cache, a: Allocator) void {
    self.storage.promote(a).deinit();
    self.storage = .{};
    self.graph = .{};
    self.layout = .{};
    self.current = null;
}

pub fn deinit(self: *Cache, a: Allocator) void {
    self.clear(a);
    self.regions.deinit(a);
    self.* = .{};
}

pub fn update(self: *Cache, a: Allocator, doc: *const Doc, file: u64) !void {
    if (file != self.file or self.revision != doc.revision) {
        self.clear(a);
        self.file = null;
        try Region.scan(a, doc, &self.regions);
        self.revision = doc.revision;
        self.file = file;
    }
    const index = Region.at(self.regions.items, doc.caret.pos) orelse return;
    if (self.current == index) return;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const graph = try Flow.build(alloc, doc, self.regions.items[index]);
    const links = try alloc.alloc(Layout.Edge, graph.edges.len);
    for (links, graph.edges) |*link, edge| link.* = .{ .from = edge.from, .to = edge.to };
    const layout = try Layout.build(alloc, graph.blocks.len, links);
    self.clear(a);
    self.storage = arena.state;
    self.graph = graph;
    self.layout = layout;
    self.current = index;
}

pub fn neighbor(self: *const Cache, forward: bool) ?usize {
    const current = self.current orelse return null;
    if (forward) {
        if (current + 1 >= self.regions.items.len) return null;
        return self.regions.items[current + 1].start;
    }
    if (current == 0) return null;
    return self.regions.items[current - 1].start;
}
