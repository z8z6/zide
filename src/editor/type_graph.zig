//! Resolve the family of the declaration under the caret. Visit descendants
//! first and then their bases. This avoids expanding every sibling of a
//! common framework base. Ambiguous and external parents stay visible.
const std = @import("std");
const Decl = @import("inheritance.zig");
const Type = Decl.Type;
const Allocator = std.mem.Allocator;
const Graph = @This();
const max_nodes = 256;
const max_edges = 1024;
const eq = std.mem.eql;

pub const Node = struct {
    name: []const u8,
    kind: ?Decl.Kind,
    path: []const u8,
    row: usize,
    column: usize,
    parents: usize = 0,
    children: usize = 0,
    folded: usize = 0,
};
pub const Edge = struct {
    base: usize,
    child: usize,
    implementation: bool,
    output: usize,
    input: usize,
};
nodes: []const Node = &.{},
edges: []const Edge = &.{},
truncated: bool = false,

/// Keep the complete ancestry of the focus, but stop after the first
/// generation of descendants. A child may itself have unrelated bases.
pub fn neighborhood(self: Graph, a: Allocator) !Graph {
    if (self.nodes.len == 0) return self;
    var ancestors: [max_nodes]bool = @splat(false);
    ancestors[0] = true;
    var changed = true;
    while (changed) {
        changed = false;
        for (self.edges) |edge| {
            if (ancestors[edge.child] and !ancestors[edge.base]) {
                ancestors[edge.base] = true;
                changed = true;
            }
        }
    }
    var keep = ancestors;
    for (self.edges) |edge| {
        if (edge.base == 0) keep[edge.child] = true;
    }
    var map: [max_nodes]usize = undefined;
    var nodes: std.ArrayList(Node) = .empty;
    var edges: std.ArrayList(Edge) = .empty;
    for (self.nodes, 0..) |node, i| {
        if (!keep[i]) continue;
        map[i] = nodes.items.len;
        var copy = node;
        copy.parents = 0;
        copy.children = 0;
        try nodes.append(a, copy);
    }
    if (nodes.items.len == self.nodes.len) return self;
    for (self.edges) |edge| {
        if (!keep[edge.base]) continue;
        const parent = &nodes.items[map[edge.base]];
        if (!keep[edge.child]) {
            parent.folded += 1;
            continue;
        }
        const child = &nodes.items[map[edge.child]];
        try edges.append(a, .{
            .base = map[edge.base],
            .child = map[edge.child],
            .implementation = edge.implementation,
            .input = child.parents,
            .output = parent.children,
        });
        parent.children += 1;
        child.parents += 1;
    }
    return .{ .nodes = nodes.items, .edges = edges.items, .truncated = self.truncated };
}

/// Index base names before resolving them. A live layer can then replace
/// a single file without re-resolving every reference on disk. Both indices
/// are immutable while traversing one family.
pub const Directory = struct {
    const Use = struct { child: usize, parent: usize, next: ?usize };
    items: []const Type,
    heads: std.StringHashMapUnmanaged(usize) = .empty,
    next: []?usize,
    derived: std.StringHashMapUnmanaged(usize) = .empty,
    uses: []Use,
    disk: ?*const Directory = null,
    hidden: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(a: Allocator, all: []const Type) !Directory {
        var count: usize = 0;
        for (all) |decl| count += decl.bases.len;
        var self = Directory{
            .items = all,
            .next = try a.alloc(?usize, all.len),
            .uses = try a.alloc(Use, count),
        };
        var at: usize = 0;
        for (all, 0..) |decl, i| {
            const entry = try self.heads.getOrPut(a, decl.lookup orelse decl.name);
            self.next[i] = if (entry.found_existing) entry.value_ptr.* else null;
            entry.value_ptr.* = i;
            for (decl.bases, 0..) |base, j| {
                const child = try self.derived.getOrPut(a, base.lookup orelse base.name);
                self.uses[at] = .{ .child = i, .parent = j, .next = if (child.found_existing) child.value_ptr.* else null };
                child.value_ptr.* = at;
                at += 1;
            }
        }
        return self;
    }

    pub fn get(self: *const Directory, i: usize) Type {
        if (i < self.items.len) return self.items[i];
        return self.disk.?.items[i - self.items.len];
    }

    fn resolve(self: *const Directory, owner: Type, base: Decl.Base) ?usize {
        var best: ?usize = null;
        var score: u8 = 0;
        const local = std.fs.path.dirname(owner.path) orelse "";
        for ([_]?*const Directory{ self, self.disk }, 0..) |part, pass| {
            const dir = part orelse break;
            var at = dir.heads.get(base.lookup orelse base.name);
            while (at) |id| : (at = dir.next[id]) {
                const ty = dir.items[id];
                if (pass == 1 and self.hidden.contains(ty.path)) continue;
                // A reference to a template family resolves to its primary
                // declaration. Specializations remain separate jump targets.
                if (ty.template == .specialization) continue;
                const folder = std.fs.path.dirname(ty.path) orelse "";
                const level: u8 = if (base.qualifier) |qualifier|
                    if (eq(u8, std.fs.path.stem(ty.path), qualifier) or eq(u8, std.fs.path.basename(folder), qualifier)) 4 else 1
                else if (eq(u8, ty.path, owner.path)) 3 else if (eq(u8, local, folder)) 2 else 1;
                if (level > score) {
                    score = level;
                    best = pass * self.items.len + id;
                } else if (level == score) best = null;
            }
        }
        return best;
    }

    /// Resolve gutter targets against the same live/disk snapshot as the
    /// graph, independently of its current zoom, folding and node budget.
    pub fn related(self: *const Directory, a: Allocator, id: usize) ![]const Type {
        const focus = self.get(id);
        const key = focus.lookup orelse focus.name;
        var matches: std.ArrayList(Type) = .empty;
        for ([_]?*const Directory{ self, self.disk }, 0..) |part, pass| {
            const dir = part orelse break;
            if (focus.template != .none) {
                var same = dir.heads.get(key);
                while (same) |j| : (same = dir.next[j]) {
                    const ty = dir.items[j];
                    if (pass == 1 and self.hidden.contains(ty.path)) continue;
                    if (ty.template == .none or ty.template == focus.template) continue;
                    try matches.append(a, ty);
                }
            }
            var next = dir.derived.get(key);
            while (next) |j| {
                const use = dir.uses[j];
                next = use.next;
                const child = dir.items[use.child];
                if (pass == 1 and self.hidden.contains(child.path)) continue;
                if (self.resolve(child, child.bases[use.parent]) == id) try matches.append(a, child);
            }
        }
        if (matches.items.len == 0) {
            for (focus.bases) |base| if (self.resolve(focus, base)) |parent| try matches.append(a, self.get(parent));
        }
        return matches.items;
    }

    fn children(self: *const Directory, work: *Builder, id: usize) !void {
        const parent = self.get(id);
        for ([_]?*const Directory{ self, self.disk }, 0..) |part, pass| {
            const dir = part orelse break;
            var next = dir.derived.get(parent.lookup orelse parent.name);
            while (next) |j| {
                const use = dir.uses[j];
                next = use.next;
                const child = dir.items[use.child];
                if (pass == 1 and self.hidden.contains(child.path)) continue;
                const i = pass * self.items.len + use.child;
                if (work.known.contains(i) or self.resolve(child, child.bases[use.parent]) != id) continue;
                // Reserve space for ancestors on a very wide base.
                if (work.ids.items.len >= max_nodes - 32) {
                    work.truncated = true;
                    return;
                }
                _ = try work.add(i);
            }
        }
    }

    pub fn family(self: *const Directory, a: Allocator, focus: usize) !Graph {
        if (focus >= self.items.len) return .{};
        var work: Builder = .{ .a = a, .directory = self };
        _ = try work.add(focus);
        var i: usize = 0;
        while (i < work.ids.items.len and !work.truncated) : (i += 1) {
            try self.children(&work, work.ids.items[i]);
        }
        i = 0;
        while (i < work.ids.items.len and work.edges.items.len < max_edges) : (i += 1) {
            const id = work.ids.items[i];
            const child = work.known.get(id).?;
            const ty = self.get(id);
            for (ty.bases) |base| {
                const parent = if (self.resolve(ty, base)) |found|
                    try work.add(found) orelse continue
                else
                    try work.external(ty, base) orelse continue;
                if (work.edges.items.len == max_edges) {
                    work.truncated = true;
                    break;
                }
                const from = &work.nodes.items[parent];
                const to = &work.nodes.items[child];
                try work.edges.append(a, .{
                    .base = parent,
                    .child = child,
                    .implementation = base.implementation or (from.kind == .interface and to.kind != .interface),
                    .output = from.children,
                    .input = to.parents,
                });
                from.children += 1;
                to.parents += 1;
            }
        }
        return .{ .nodes = work.nodes.items, .edges = work.edges.items, .truncated = work.truncated or i < work.ids.items.len };
    }
};

const Builder = struct {
    a: Allocator,
    directory: *const Directory,
    ids: std.ArrayList(usize) = .empty,
    known: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    placeholders: std.StringHashMapUnmanaged(usize) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    truncated: bool = false,

    fn add(self: *Builder, id: usize) !?usize {
        if (self.known.get(id)) |index| return index;
        if (self.nodes.items.len == max_nodes) {
            self.truncated = true;
            return null;
        }
        const index = self.nodes.items.len;
        const ty = self.directory.get(id);
        try self.known.put(self.a, id, index);
        try self.ids.append(self.a, id);
        try self.nodes.append(self.a, .{
            .name = ty.name,
            .kind = ty.kind,
            .path = ty.path,
            .row = ty.row,
            .column = ty.column,
        });
        return index;
    }

    fn external(self: *Builder, ty: Type, base: Decl.Base) !?usize {
        const key = if (base.qualifier) |prefix| try std.fmt.allocPrint(self.a, "{s}.{s}", .{ prefix, base.name }) else base.name;
        if (self.placeholders.get(key)) |index| return index;
        if (self.nodes.items.len == max_nodes) {
            self.truncated = true;
            return null;
        }
        const index = self.nodes.items.len;
        try self.placeholders.put(self.a, key, index);
        try self.nodes.append(self.a, .{
            .name = key,
            .kind = null,
            .path = ty.path,
            .row = base.row,
            .column = base.column,
        });
        return index;
    }
};

test "class hierarchy finds transitive ancestors, interfaces and children without unrelated siblings" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var all: std.ArrayList(Type) = .empty;
    try Decl.collect(a, .java, "Player.java", "class Player extends Engine implements Sink {}", &all);
    try Decl.collect(a, .java, "Engine.java", "class Engine extends Object {}\nclass Other extends Engine {}", &all);
    try Decl.collect(a, .java, "Sink.java", "interface Sink {}", &all);
    try Decl.collect(a, .java, "Local.java", "class Local extends Player {}", &all);
    const directory = try Directory.init(a, all.items);
    const g = try directory.family(a, 0);
    try t.expectEqual(5, g.nodes.len);
    try t.expectEqual(4, g.edges.len);
    try t.expectEqual(2, g.nodes[0].parents);
    try t.expectEqual(1, g.nodes[0].children);
    try t.expect(g.edges[1].implementation);
    for (g.nodes) |node| try t.expect(!eq(u8, node.name, "Other"));
    try t.expect(g.nodes[4].kind == null);
    try t.expectEqualStrings("Object", g.nodes[4].name);
}

test "ambiguous parents do not select an arbitrary file and cycles are bounded" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var all: std.ArrayList(Type) = .empty;
    try Decl.collect(a, .python, "main.py", "class Local(Base,Child): pass\nclass Child(Local): pass\n", &all);
    try Decl.collect(a, .python, "a.py", "class Base: pass", &all);
    try Decl.collect(a, .python, "b.py", "class Base: pass", &all);
    const directory = try Directory.init(a, all.items);
    const graph = try directory.family(a, 0);
    try t.expectEqual(3, graph.nodes.len);
    try t.expectEqual(3, graph.edges.len);
    try t.expect(graph.nodes[2].kind == null);
}

test "wide hierarchies retain parent edges and mark the clipped family" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var all: std.ArrayList(Type) = .empty;
    try Decl.collect(a, .cpp, "wide.hpp", "class Root : public Parent {};", &all);
    for (0..max_nodes + 10) |i| {
        const sample = try std.fmt.allocPrint(a, "class Derived{d} : public Root {{}};", .{i});
        try Decl.collect(a, .cpp, "wide.hpp", sample, &all);
    }
    const directory = try Directory.init(a, all.items);
    const g = try directory.family(a, 0);
    try std.testing.expect(g.truncated);
    try std.testing.expectEqual(1, g.nodes[0].parents);
    try std.testing.expectEqual(g.nodes.len - 1, g.edges.len);
}

test "PowerShell retains display spelling and compares class names without case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var types: std.ArrayList(Type) = .empty;
    try Decl.collect(a, .powershell, "ps.ps1", "Class Item:ROOT {}\nclass Root {}", &types);
    const directory = try Directory.init(a, types.items);
    const g = try directory.family(a, 0);
    try std.testing.expectEqual(2, g.nodes.len);
    try std.testing.expectEqualStrings("Root", g.nodes[1].name);
}

test "compact inheritance keeps the full parent chain and immediate children" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var types: std.ArrayList(Type) = .empty;
    try Decl.collect(a, .java, "A.java", "class A extends B {} class B extends C {} class C {} class D extends A {} class E extends D {}", &types);
    const directory = try Directory.init(a, types.items);
    const full = try directory.family(a, 0);
    const short = try full.neighborhood(a);
    try std.testing.expectEqual(5, full.nodes.len);
    try std.testing.expectEqual(4, short.nodes.len);
    try std.testing.expectEqual(3, short.edges.len);
    try std.testing.expectEqualStrings("D", short.nodes[1].name);
    try std.testing.expectEqual(1, short.nodes[1].folded);
    try std.testing.expectEqualStrings("C", short.nodes[3].name);
}

test "unsaved buffers replace a disk class without reindexing dependent files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var on_disk: std.ArrayList(Type) = .empty;
    var edited: std.ArrayList(Type) = .empty;
    try Decl.collect(a, .cpp, "Device.h", "class Device : public Old {};", &on_disk);
    try Decl.collect(a, .cpp, "Player.h", "class Player : public Device {};", &on_disk);
    try Decl.collect(a, .cpp, "New.h", "class New {};", &on_disk);
    try Decl.collect(a, .cpp, "Device.h", "class Device : public New {};", &edited);
    const disk = try Directory.init(a, on_disk.items);
    var live = try Directory.init(a, edited.items);
    live.disk = &disk;
    try live.hidden.put(a, "Device.h", {});
    const g = try live.family(a, 0);
    try std.testing.expectEqual(3, g.nodes.len);
    try std.testing.expectEqualStrings("Player", g.nodes[1].name);
    try std.testing.expectEqualStrings("New", g.nodes[2].name);
    try std.testing.expectEqual(2, g.edges.len);
    try live.hidden.put(a, "Player.h", {});
    try std.testing.expectEqual(2, (try live.family(a, 0)).nodes.len);
}

test "gutter indexes specializations and UTF-16 positions independently from graph layout" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var types: std.ArrayList(Type) = .empty;
    try Decl.collect(a, .cpp, "base.h", "template<class T> struct Link {};", &types);
    try Decl.collect(a, .cpp, "special.h", "template<> struct Link<float> {};", &types);
    try Decl.collect(a, .cpp, "use.cpp", "/*🎨*/ struct Paint : Link<int> {};", &types);
    const directory = try Directory.init(a, types.items);
    const matches = try directory.related(a, 0);
    try t.expectEqual(2, matches.len);
    try t.expectEqualStrings("Link<float>", matches[0].display.?);
    try t.expectEqualStrings("Paint", matches[1].name);
    try t.expectEqual(14, matches[1].utf16_column);
    try t.expectEqualStrings("base.h", (try directory.related(a, 1))[0].path);
    try t.expectEqualStrings("base.h", (try directory.related(a, 2))[0].path);
}
