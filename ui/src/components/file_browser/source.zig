//! Tree entries are in depth-first order. Each parent precedes its children.
//! The browser borrows this data for one call. Hosts can use a richer entry
//! type, avoiding any copy of their project index or preview metadata.
const std = @import("std");

pub const Entry = struct {
    path: []const u8,
    parent: ?usize = null,
    root_id: usize = 0,
    depth: usize = 0,
    folder: bool = false,
    expanded: bool = false,
};

pub fn SourceFor(comptime T: type) type {
    return struct {
        pub const Item = T;
        const Self = @This();

        items: []T,
        /// Literal root or project name. Empty selects the built-in caption.
        title: []const u8 = "",
        hint: []const u8 = "",
        roots: []const []const u8 = &.{},
        labels: []const []const u8 = &.{},
        home: []const u8 = "根目录",
        search: []const u8 = "按名称筛选",
        truncated: bool = false,

        pub fn multiple(self: Self) bool {
            return self.roots.len > 1;
        }

        pub fn label(self: Self, i: usize) []const u8 {
            const e = &self.items[i];
            if (self.multiple() and e.parent == null and e.root_id < self.labels.len) return self.labels[e.root_id];
            const name = std.fs.path.basename(e.path);
            return if (name.len == 0) e.path else name;
        }

        pub fn relative(self: Self, i: usize) []const u8 {
            const e = &self.items[i];
            if (e.root_id >= self.roots.len) return e.path;
            const root = self.roots[e.root_id];
            if (root.len == 0 or !std.mem.startsWith(u8, e.path, root)) return e.path;
            const suffix = e.path[root.len..];
            if (suffix.len != 0 and !separator(root[root.len - 1]) and !separator(suffix[0])) return e.path;
            if (self.multiple() or suffix.len == 0) {
                const leaf = std.fs.path.basename(root);
                return if (leaf.len == 0) e.path else e.path[root.len - leaf.len ..];
            }
            return if (separator(suffix[0])) suffix[1..] else suffix;
        }

        fn separator(c: u8) bool {
            return c == '/' or c == '\\';
        }
    };
}

pub fn visible(items: anytype, id: usize) bool {
    if (id >= items.len) return false;
    var child = id;
    while (items[child].parent) |i| {
        if (i >= child or !items[i].expanded) return false;
        child = i;
    }
    return true;
}

/// A host with a persistent tree can supply an exclusive end offset. Basic
/// browser entries still work using the depth-first ordering alone.
pub fn after(items: anytype, id: usize) usize {
    const e = &items[id];
    if (!e.folder) return id + 1;
    if (comptime @hasField(@TypeOf(e.*), "subtree_end")) {
        if (e.subtree_end > id and e.subtree_end <= items.len) return e.subtree_end;
    }
    var next = id + 1;
    while (next < items.len and items[next].depth > e.depth) next += 1;
    return next;
}
pub fn nextVisible(items: anytype, id: usize) usize {
    return if (items[id].folder and !items[id].expanded) after(items, id) else id + 1;
}
pub const Range = struct {
    cursor: usize,
    limit: usize,
    filtering: bool,

    pub fn init(items: anytype, parent: ?usize, filtering: bool) Range {
        if (!filtering) if (parent) |id| if (id < items.len) return .{ .cursor = id + 1, .limit = after(items, id), .filtering = false };
        return .{ .cursor = 0, .limit = items.len, .filtering = filtering };
    }
    pub fn next(self: *Range, items: anytype) ?usize {
        if (self.cursor >= self.limit) return null;
        const id = self.cursor;
        self.cursor = if (self.filtering) id + 1 else after(items, id);
        return id;
    }
};

test "collapsed and indexed trees visit only immediate children" {
    const t = std.testing;
    const items = [_]Entry{
        .{ .path = "a", .folder = true },
        .{ .path = "a/b", .parent = 0, .depth = 1, .folder = true },
        .{ .path = "a/b/c", .parent = 1, .depth = 2 },
        .{ .path = "a/d", .parent = 0, .depth = 1 },
        .{ .path = "e" },
    };
    try t.expectEqual(4, nextVisible(&items, 0));
    var direct = Range.init(&items, 0, false);
    try t.expectEqual(1, direct.next(&items).?);
    try t.expectEqual(3, direct.next(&items).?);
    try t.expect(direct.next(&items) == null);
    var all = Range.init(&items, 0, true);
    for (0..items.len) |i| try t.expectEqual(i, all.next(&items).?);
    const fast = [_]struct { depth: usize = 0, folder: bool = true, subtree_end: usize = 2 }{ .{}, .{} };
    try t.expectEqual(2, after(&fast, 0));
}

pub fn reveal(items: anytype, id: usize) void {
    if (id >= items.len) return;
    var child = id;
    while (items[child].parent) |i| {
        if (i >= child) break;
        items[i].expanded = true;
        child = i;
    }
}

pub fn hasFolders(items: anytype, id: usize) bool {
    const depth = items[id].depth;
    for (items[id + 1 ..]) |*child| {
        if (child.depth <= depth) break;
        if (child.parent == id and child.folder) return true;
    }
    return false;
}
