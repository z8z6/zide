//! A workspace file tree in display order. Entries own their paths and
//! catalogs. The lookup table borrows those paths until the next rebuild.
const filter = @import("../workspace/filter.zig");
const std = @import("std");
const Doc = @import("document.zig");
const Catalog = @import("catalog.zig");
const Folders = @import("folders.zig");
const Allocator = std.mem.Allocator;
const Memory = @import("zide_ui").Memory;
const Index = @This();
const remote_limits = @import("../remote/files.zig");
const max_depth = 96;
const Names = @import("../index/names.zig");

pub const Entry = struct {
    path: []const u8,
    parent: ?usize,
    root_id: usize,
    depth: usize,
    folder: bool,
    remote_size: ?u64 = null,
    expanded: bool = false,
    /// Exclusive end of this subtree in depth-first order.
    subtree_end: usize = 0,
    catalog: Catalog = .{},

    pub fn name(e: Entry) []const u8 {
        return std.fs.path.basename(e.path);
    }
    pub fn searchable(e: Entry) bool {
        return !e.folder and filter.isTextFile(e.name());
    }

    fn before(_: void, a: Entry, b: Entry) bool {
        if (a.folder != b.folder) return a.folder;
        return std.ascii.lessThanIgnoreCase(a.name(), b.name());
    }
};

const PathContext = @import("../workspace/path.zig").Context;

list: std.ArrayList(Entry) = .empty,
context: PathContext = .{},
by_path: std.HashMapUnmanaged([]const u8, usize, PathContext, std.hash_map.default_max_load_percentage) = .empty,
truncated: bool = false,
next_catalog: usize = 0,
/// Saved document generations are independent of background preview loading.
source_version: u64 = 0,
pool: ?std.heap.ArenaAllocator.State = null,
names: Names = .{},
more: bool = false,

pub fn deinit(self: *Index, a: Allocator) void {
    self.by_path.deinit(a);
    self.names.deinit(a);
    for (self.list.items) |*entry| {
        if (entry.catalog.preview != null or entry.catalog.symbols.len != 0) entry.catalog.deinit(a);
        if (self.pool == null) a.free(entry.path);
    }
    if (self.pool) |state| state.promote(a).deinit();
    self.list.deinit(a);
    self.* = .{};
}

pub fn entries(self: *const Index) []const Entry {
    return self.list.items;
}

pub fn find(self: *const Index, path: []const u8) ?usize {
    return self.by_path.getContext(path, self.context);
}

pub fn setExpanded(self: *Index, id: usize, expanded: bool) void {
    if (id >= self.list.items.len) return;
    const entry = &self.list.items[id];
    if (entry.folder) entry.expanded = expanded;
}

pub fn collapseAll(self: *Index) void {
    for (self.list.items) |*entry| entry.expanded = false;
}

pub fn reveal(self: *Index, id: usize) void {
    var parent = self.list.items[id].parent;
    while (parent) |i| {
        self.list.items[i].expanded = true;
        parent = self.list.items[i].parent;
    }
}

pub fn visible(self: *const Index, id: usize) bool {
    var parent = self.list.items[id].parent;
    while (parent) |i| {
        if (!self.list.items[i].expanded) return false;
        parent = self.list.items[i].parent;
    }
    return true;
}

pub fn indexing(self: *const Index) bool {
    return self.more or self.next_catalog < self.list.items.len;
}

pub fn indexDocument(self: *Index, a: Allocator, doc: *Doc) !void {
    if (!doc.isText()) return;
    self.source_version +%= 1;
    const id = self.find(doc.path) orelse return;
    const sample = Memory.probe(a, .workspace);
    defer sample.end();
    try self.list.items[id].catalog.index(a, doc);
}

pub fn indexNext(self: *Index, a: Allocator, io: std.Io) !bool {
    while (self.next_catalog < self.list.items.len) {
        const entry = &self.list.items[self.next_catalog];
        if (!entry.searchable() or entry.catalog.preview != null) {
            self.next_catalog += 1;
            continue;
        }
        const sample = Memory.probe(a, .workspace);
        defer sample.end();
        entry.catalog.load(a, io, entry.path) catch |err| if (err == error.OutOfMemory) return err;
        self.next_catalog += 1;
        return true;
    }
    return false;
}

/// Commit only after all roots have been scanned successfully.
pub fn rebuild(self: *Index, a: Allocator, io: std.Io, folders: *const Folders) !void {
    return self.scanRoots(a, io, folders, std.math.maxInt(usize), null);
}

/// Small workspaces stay synchronous. A bounded first pass gives immediate
/// navigation while the worker builds a complete tree for larger projects.
pub fn initial(self: *Index, a: Allocator, io: std.Io, folders: *const Folders) !void {
    try self.scanRoots(a, io, folders, 768, null);
    if (self.more) self.next_catalog = self.list.items.len;
}

pub fn scanRoots(self: *Index, a: Allocator, io: std.Io, folders: *const Folders, budget: usize, stop: ?*const std.atomic.Value(bool)) !void {
    var next: Index = .{};
    errdefer next.deinit(a);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const pooled = stop != null;
    var scan: Scanner = .{ .a = a, .scratch = Memory.select(a, .scratch), .paths = if (pooled) arena.allocator() else a, .io = io, .folders = folders, .previous = self, .next = &next, .budget = budget, .stop = stop };
    defer for (&scan.levels) |*level| level.deinit(scan.scratch);
    // On failure the temporary arena owns even partially appended paths.
    if (pooled) next.pool = .{};
    for (folders.paths, 0..) |path, i| try scan.root(path, i);
    if (pooled) {
        next.pool = arena.state;
        arena = .init(a);
        try next.finishLarge(a, folders);
    }
    self.deinit(a);
    self.* = next;
}

pub fn finishLarge(self: *Index, a: Allocator, folders: *const Folders) !void {
    self.next_catalog = self.list.items.len;
    self.names = try Names.build(a, self.list.items, folders);
}

/// Include extensionless ELF executables without opening every file during
/// tree discovery. Content detection is deferred to the document loader.
fn visibleFile(name: []const u8) bool {
    return filter.isTextFile(name) or std.fs.path.extension(name).len == 0 or
        @import("zide_ui").Image.supportsPath(name) or Doc.Binary.supportsPath(name);
}

const Scanner = struct {
    a: Allocator,
    scratch: Allocator,
    // A child scan must not invalidate its parent's sorted entries. Siblings
    // share their level's buffer; exceptionally wide directories drop it.
    levels: [max_depth + 1]std.ArrayList(Entry) = @splat(.empty),
    paths: Allocator,
    io: std.Io,
    folders: *const Folders,
    previous: *const Index,
    next: *Index,
    root_id: usize = 0,
    limit: usize = 0,
    budget: usize = std.math.maxInt(usize),
    stop: ?*const std.atomic.Value(bool) = null,

    fn wasExpanded(self: *const Scanner, path: []const u8, default: bool) bool {
        const id = self.previous.find(path) orelse return default;
        return self.previous.list.items[id].expanded;
    }

    // Ownership of entry.path transfers only on successful insertion.
    fn append(self: *Scanner, entry: Entry) !usize {
        const id = self.next.list.items.len;
        try self.next.list.ensureUnusedCapacity(self.a, 1);
        const slot = try self.next.by_path.getOrPutContext(self.a, entry.path, self.next.context);
        if (!slot.found_existing) slot.value_ptr.* = id;
        self.next.list.appendAssumeCapacity(entry);
        return id;
    }

    fn root(self: *Scanner, path: []const u8, id: usize) !void {
        self.root_id = id;
        var parent: ?usize = null;
        if (self.folders.paths.len > 1) {
            const owned = try self.paths.dupe(u8, path);
            errdefer self.paths.free(owned);
            parent = try self.append(.{
                .path = owned,
                .parent = null,
                .depth = 0,
                .folder = true,
                .root_id = id,
                .expanded = self.wasExpanded(path, false),
            });
        }
        self.limit = self.next.list.items.len +| self.budget;
        try self.directory(path, parent, @intFromBool(parent != null));
        if (parent) |entry_id| self.next.list.items[entry_id].subtree_end = self.next.list.items.len;
    }

    fn directory(self: *Scanner, path: []const u8, parent: ?usize, depth: usize) anyerror!void {
        if (self.stop) |stop| if (stop.load(.acquire)) return error.Canceled;
        if (depth > max_depth) {
            self.next.truncated = true;
            return;
        }
        if (self.next.list.items.len >= self.limit) {
            self.next.more = true;
            return;
        }
        const children = &self.levels[depth];
        var transferred: usize = 0;
        defer {
            for (children.items[transferred..]) |child| self.paths.free(child.path);
            if (children.capacity * @sizeOf(Entry) > 256 * 1024)
                children.clearAndFree(self.scratch)
            else
                children.clearRetainingCapacity();
        }
        {
            const sample = Memory.probe(self.scratch, .scratch);
            defer sample.end();
            try self.readChildren(path, parent, depth, children);
        }
        std.mem.sort(Entry, children.items, {}, Entry.before);
        for (children.items) |child| {
            if (self.next.list.items.len >= self.limit) {
                self.next.more = true;
                break;
            }
            const id = try self.append(child);
            transferred += 1;
            if (child.folder) self.directory(child.path, id, depth + 1) catch |err| {
                if (err == error.OutOfMemory or err == error.Canceled) return err;
                self.next.truncated = true;
            };
            self.next.list.items[id].subtree_end = self.next.list.items.len;
        }
    }

    fn readChildren(self: *Scanner, path: []const u8, parent: ?usize, depth: usize, children: *std.ArrayList(Entry)) !void {
        const dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            const name = entry.name;
            if (name.len == 0 or name[0] == '.' or !std.unicode.utf8ValidateSlice(name)) continue;
            const folder = entry.kind == .directory;
            switch (entry.kind) {
                .directory => if (filter.ignoredFolder(name)) continue,
                .file => if (!visibleFile(name)) continue,
                else => continue,
            }
            if (self.next.list.items.len + children.items.len >= self.limit) {
                self.next.more = true;
                break;
            }
            const full = try std.fs.path.join(self.paths, &.{ path, name });
            errdefer self.paths.free(full);
            if (folder and std.mem.eql(u8, name, "lsp") and std.mem.eql(u8, std.fs.path.basename(path), "tools")) {
                const marker = try std.fs.path.join(self.scratch, &.{ full, ".zide-tools" });
                defer self.scratch.free(marker);
                if (std.Io.Dir.cwd().access(self.io, marker, .{})) {
                    self.paths.free(full);
                    continue;
                } else |_| {}
            }
            // Nested workspace roots appear only at the top level.
            if (folder and self.folders.index(full) != null) {
                self.paths.free(full);
                continue;
            }
            try children.append(self.scratch, .{
                .path = full,
                .folder = folder,
                .root_id = self.root_id,
                .parent = parent,
                .depth = depth,
                .expanded = folder and self.wasExpanded(full, depth == 0 and std.mem.eql(u8, name, "src")),
            });
        }
    }
};

fn scanTwice(a: Allocator, roots: *const Folders) !void {
    var index: Index = .{};
    defer index.deinit(a);
    try index.rebuild(a, std.testing.io, roots);
    const old = index.entries();
    index.rebuild(a, std.testing.io, roots) catch |err| {
        try std.testing.expectEqual(old.ptr, index.entries().ptr);
        for (old, 0..) |entry, i| try std.testing.expectEqual(i, index.find(entry.path).?);
        return err;
    };
}

test "every allocation failure rolls back the tree and releases temporary paths" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "a/src");
    try tmp.dir.createDirPath(t.io, "b");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a/src/main.zig", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a/other.zig", .data = "" });
    const first = try tmp.dir.realPathFileAlloc(t.io, "a", t.allocator);
    defer t.allocator.free(first);
    const second = try tmp.dir.realPathFileAlloc(t.io, "b", t.allocator);
    defer t.allocator.free(second);
    const roots = Folders{ .paths = &.{ first, second } };
    try t.checkAllAllocationFailures(t.allocator, scanTwice, .{&roots});
}

test "lookup keeps case-insensitive ASCII matches beyond a hash buffer" {
    const ctx = PathContext{};
    const prefix: [300]u8 = @splat('A');
    try std.testing.expectEqual(ctx.hash(prefix ++ "长目录/MAIN.zig"), ctx.hash(prefix ++ "长目录/main.ZIG"));
}

/// Build in isolation. Child paths must appear after their directory in
/// depth-first order; reject malformed trees before publishing any entries.
pub fn mount(self: *Index, a: Allocator, root: []const u8, sensitive: bool, tree: @import("../remote/files.zig").Tree) !void {
    const paths = @import("../remote/path.zig");
    if (tree.items.len > remote_limits.max_nodes) return error.InvalidRemoteTree;
    var next = Index{ .context = .{ .sensitive = sensitive }, .truncated = tree.truncated };
    errdefer next.deinit(a);
    var parents: [remote_limits.max_depth + 1]usize = undefined;
    var level: usize = 0;
    for (tree.items, 0..) |source, id| {
        const rel = source.path;
        try paths.validateRelative(rel, !sensitive);
        const depth = std.mem.countScalar(u8, rel, '/');
        if (depth > remote_limits.max_depth or depth > level) return error.InvalidRemoteTree;
        const full = try paths.join(a, root, rel);
        errdefer a.free(full);
        const parent = if (depth == 0) null else parents[depth - 1];
        if (parent) |i| {
            if (!std.mem.eql(u8, next.list.items[i].path, full[0..std.mem.findScalarLast(u8, full, '/').?])) return error.InvalidRemoteTree;
        }
        const expanded = if (self.find(full)) |i| self.list.items[i].expanded else std.mem.eql(u8, rel, "src");
        try next.list.ensureUnusedCapacity(a, 1);
        const slot = try next.by_path.getOrPutContext(a, full, next.context);
        if (slot.found_existing) return error.InvalidRemoteTree;
        slot.value_ptr.* = id;
        next.list.appendAssumeCapacity(.{ .path = full, .parent = parent, .folder = source.folder, .remote_size = if (source.folder) null else source.size, .depth = depth, .root_id = 0, .expanded = expanded and source.folder });
        if (source.folder) parents[depth] = id;
        level = depth + @as(usize, @intFromBool(source.folder));
    }
    // Remote names must never be read by the local preview indexer.
    next.next_catalog = next.list.items.len;
    self.deinit(a);
    self.* = next;
}

test "Linux case-distinct files coexist and invalid tree replacements roll back" {
    const t = std.testing;
    var tree = Index{};
    defer tree.deinit(t.allocator);
    try tree.mount(t.allocator, "/ws", true, .{ .items = &.{
        .{ .path = "src", .folder = true }, .{ .path = "src/Main.zig", .folder = false }, .{ .path = "src/main.zig", .folder = false },
    } });
    try t.expectEqual(1, tree.find("/ws/src/Main.zig").?);
    try t.expectEqual(2, tree.find("/ws/src/main.zig").?);
    try t.expect(!tree.indexing());
    try t.expectError(error.InvalidRemoteTree, tree.mount(t.allocator, "/ws", true, .{ .items = &.{.{ .path = "missing/x", .folder = false }} }));
    try t.expectEqual(3, tree.entries().len);
}
