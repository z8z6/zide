//! Immutable, topology-ordered Git history. OIDs, names and commit text borrow
//! the worker's snapshot arena. The paint path only needs rows and rail spans.
const std = @import("std");
const model = @import("model.zig");
const Graph = @This();
const Allocator = std.mem.Allocator;
const Index = std.StringHashMapUnmanaged(usize);
const eql = std.mem.eql;

pub const Scope = enum { all, current };
pub const initial_limit = model.history_page_size;
pub const max_limit = 4096;
const max_links = max_limit * 8;

pub const Ref = struct {
    pub const Kind = enum { current, local, remote, tag };
    kind: Kind,
    name: []const u8,
    row: usize,

    fn less(_: void, a: Ref, b: Ref) bool {
        if (a.row != b.row) return a.row < b.row;
        if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

pub const Node = struct {
    commit: model.Commit,
    parents: []const u8,
    refs: []const Ref = &.{},
    lane: usize = 0,
    /// Longest path from a visible tip, used for the editable canvas.
    depth: usize = 0,
    incoming: ?usize = null,

    pub fn merge(self: *const Node) bool {
        return std.mem.findScalar(u8, self.parents, ' ') != null;
    }
};

pub const Link = struct {
    from: usize,
    /// Equal to nodes.len when the parent lies beyond the page.
    to: usize,
    lane: usize,
    next: ?usize,
};

scope: Scope = .all,
limit: usize = initial_limit,
nodes: []const Node = &.{},
links: []const Link = &.{},
lanes: usize = 0,
head: ?usize = null,
more: bool = false,

pub fn find(self: *const Graph, oid: []const u8) ?usize {
    for (self.nodes, 0..) |*row, i| if (eql(u8, row.commit.oid, oid)) return i;
    return null;
}

pub fn parse(a: Allocator, repo: *const model.Status, scope: Scope, limit: usize, log: []const u8, refs: []const u8) !Graph {
    if (limit == 0 or limit > max_limit or !std.unicode.utf8ValidateSlice(log)) return error.InvalidGitLog;
    var graph = Graph{ .scope = scope, .limit = limit };
    var index: Index = .empty;
    defer index.deinit(a);
    var nodes: std.ArrayList(Node) = .empty;
    var fields = std.mem.splitScalar(u8, log, 0);
    while (fields.next()) |oid| {
        if (oid.len == 0) continue;
        if (nodes.items.len == limit) {
            graph.more = true;
            break;
        }
        if (!model.validOid(oid)) return error.InvalidGitLog;
        const entry = try index.getOrPut(a, oid);
        if (entry.found_existing) return error.InvalidGitLog;
        entry.value_ptr.* = nodes.items.len;
        if (eql(u8, oid, repo.head)) graph.head = nodes.items.len;
        const parents = fields.next() orelse return error.InvalidGitLog;
        const author = fields.next() orelse return error.InvalidGitLog;
        const date = fields.next() orelse return error.InvalidGitLog;
        const subject = fields.next() orelse return error.InvalidGitLog;
        try nodes.append(a, .{
            .commit = .{ .oid = oid, .author = author, .date = date, .subject = subject },
            .parents = parents,
        });
    }
    if (nodes.items.len == 0) return graph;
    const missing_tips = try attachNames(a, nodes.items, &index, repo, refs);
    try graph.route(a, nodes.items, &index);
    graph.nodes = nodes.items;
    // A complete page can also be the entire graph. An omitted branch tip
    // or parent edge identifies a continuation without reading another row.
    if (graph.nodes.len == limit and scope == .all and (missing_tips or (repo.head.len > 0 and graph.head == null))) graph.more = true;
    return graph;
}

/// Reference names may contain commas and slashes. Read exact fields instead
/// of splitting the human-oriented decoration printed by git log.
fn attachNames(a: Allocator, nodes: []Node, index: *const Index, repo: *const model.Status, refs: []const u8) !bool {
    var names: std.ArrayList(Ref) = .empty;
    var missing_tips = false;
    var lines = std.mem.tokenizeAny(u8, refs, "\r\n");
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, 0);
        const oid = fields.next() orelse continue;
        const peeled = fields.next() orelse continue;
        const path = fields.next() orelse continue;
        const symbolic = fields.next() orelse continue;
        if (symbolic.len != 0 or !std.unicode.utf8ValidateSlice(path)) continue;
        const tip = if (peeled.len == 0) oid else peeled;
        const row = index.get(tip) orelse {
            if (model.validOid(tip)) missing_tips = true;
            continue;
        };
        const prefixes = .{ "refs/heads/", "refs/remotes/", "refs/tags/" };
        inline for (prefixes, [_]Ref.Kind{ .local, .remote, .tag }) |prefix, kind| {
            if (std.mem.startsWith(u8, path, prefix) and path.len > prefix.len) {
                const name = path[prefix.len..];
                const current = kind == .local and !repo.detached and eql(u8, name, repo.branch) and eql(u8, oid, repo.head);
                try names.append(a, .{ .row = row, .name = name, .kind = if (current) .current else kind });
            }
        }
    }
    std.mem.sort(Ref, names.items, {}, Ref.less);
    var first: usize = 0;
    while (first < names.items.len) {
        const row = names.items[first].row;
        var end = first + 1;
        while (end < names.items.len and names.items[end].row == row) end += 1;
        nodes[row].refs = names.items[first..end];
        first = end;
    }
    return missing_tips;
}

fn vacant(occupied: []const bool, start: usize) usize {
    return std.mem.findScalarPos(bool, occupied, start, false).?;
}

/// One live rail per parent edge. Do not combine two paths merely because
/// they share a future parent. They join exactly on that parent's row.
/// First parents continue straight, including HEAD on lane zero. New tips
/// take the leftmost free lane. Closed paths can immediately reuse a lane.
fn route(self: *Graph, a: Allocator, nodes: []Node, index: *const Index) !void {
    var links: std.ArrayList(Link) = .empty;
    var occupied: std.ArrayList(bool) = .empty;
    defer occupied.deinit(a);
    try occupied.append(a, false);
    for (nodes, 0..) |*node, i| {
        const reserve: usize = if (i < (self.head orelse 0)) 1 else 0;
        var incoming = node.incoming;
        var lane: ?usize = null;
        while (incoming) |k| {
            const link = links.items[k];
            occupied.items[link.lane] = false;
            lane = @min(lane orelse link.lane, link.lane);
            incoming = link.next;
        }
        if (occupied.items.len <= reserve or occupied.getLast()) try occupied.append(a, false);
        node.lane = if (self.head == i) 0 else lane orelse vacant(occupied.items, reserve);
        self.lanes = @max(self.lanes, node.lane + 1);
        var parents = std.mem.tokenizeScalar(u8, node.parents, ' ');
        var first = true;
        while (parents.next()) |oid| {
            if (links.items.len >= max_links or !model.validOid(oid) or oid.len != node.commit.oid.len) return error.InvalidGitLog;
            const to = index.get(oid) orelse nodes.len;
            if (to == nodes.len and nodes.len == self.limit) self.more = true;
            if (to <= i) return error.InvalidGitLog;
            if (occupied.getLast()) try occupied.append(a, false);
            const path = if (first) node.lane else vacant(occupied.items, reserve);
            first = false;
            occupied.items[path] = true;
            self.lanes = @max(self.lanes, path + 1);
            const target = if (to < nodes.len) &nodes[to] else null;
            try links.append(a, .{
                .from = i,
                .to = to,
                .lane = path,
                .next = if (target) |p| p.incoming else null,
            });
            if (target) |p| p.incoming = links.items.len - 1;
        }
    }
    self.links = links.items;
    const next = try a.alloc(usize, self.lanes);
    defer a.free(next);
    @memset(next, 0);
    var link_index: usize = 0;
    for (nodes, 0..) |*node, i| {
        node.depth = @max(node.depth, next[node.lane]);
        next[node.lane] = node.depth + 1;
        while (link_index < self.links.len and self.links[link_index].from == i) : (link_index += 1) {
            const target = self.links[link_index].to;
            if (target < nodes.len) nodes[target].depth = @max(nodes[target].depth, node.depth + 1);
        }
    }
}
