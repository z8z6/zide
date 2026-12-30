//! A disk snapshot is shared by all tabs in a layer. Live buffers shadow it,
//! so typing never launches a workspace scan. Build only the selected family.
const std = @import("std");
const background = @import("../../background.zig");
const sources = @import("../../index/sources.zig");
const Workspace = @import("../../editor/workspace.zig");
const Doc = @import("../../editor/document.zig");
const Language = @import("../../languages/registry.zig").Language;
const Decl = @import("../../editor/inheritance.zig");
const Graph = @import("../../editor/type_graph.zig");
const Layout = @import("zide_ui").FlowLayout;
const Cache = @This();
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Task = background.Worker(Index);
const Key = struct { lang: Language, tree: u64, saved: u64, tabs: u64 };

const Index = struct {
    files: []const sources.File,
    nearby: usize,
    lang: Language,
    preview: ?Graph.Directory = null,
    published: std.atomic.Value(bool) = .init(false),
    types: std.ArrayList(Decl.Type) = .empty,
    directory: ?Graph.Directory = null,
    partial: bool = false,

    pub fn run(self: *Index, ctx: background.Context) !void {
        var scratch = Arena.init(@import("zide_ui").Memory.temporary());
        defer scratch.deinit();
        for (self.files, 0..) |file, i| {
            if (ctx.canceled()) return;
            if (i == self.nearby and self.files.len > 512 and self.types.items.len > 0) {
                // Never expose the growing ArrayList to the UI. All names
                // and bases are immutable and owned by this worker's arena.
                const stable = try ctx.a.dupe(Decl.Type, self.types.items);
                self.preview = try Graph.Directory.init(ctx.a, stable);
                self.published.store(true, .release);
            }
            if (self.types.items.len >= 150000) {
                self.partial = true;
                break;
            }
            _ = scratch.reset(.retain_capacity);
            const source = file.read(scratch.allocator(), ctx.io) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            try Decl.collect(ctx.a, self.lang, file.path, source, &self.types);
        }
        if (!ctx.canceled()) self.directory = try Graph.Directory.init(ctx.a, self.types.items);
    }
};

key: ?Key = null,
job: ?*Task = null,
show_preview: bool = false,
failed: bool = false,
stamp: ?u64 = null,
live: Arena.State = .{},
directory: ?Graph.Directory = null,
count: usize = 0,
current: ?usize = null,
storage: Arena.State = .{},
graph: Graph = .{},
layout: Layout = .{},
expand: ?bool = null,
expanded: ?bool = null,
hidden: usize = 0,

pub fn setDepth(self: *Cache, expand: bool) void {
    self.expand = expand;
    self.current = null;
}

fn clearFamily(self: *Cache, a: Allocator) void {
    self.storage.promote(a).deinit();
    self.storage = .{};
    self.graph = .{};
    self.layout = .{};
    self.current = null;
    self.expanded = null;
    self.hidden = 0;
}

fn clearLive(self: *Cache, a: Allocator) void {
    self.clearFamily(a);
    self.live.promote(a).deinit();
    self.live = .{};
    self.stamp = null;
    self.directory = null;
    self.count = 0;
}

pub fn deinit(self: *Cache, a: Allocator) void {
    self.clearLive(a);
    if (self.job) |task| task.destroy();
    self.* = .{};
}

pub fn pending(self: *const Cache) bool {
    const task = self.job orelse return false;
    return task.future != null;
}

pub fn poll(self: *Cache) bool {
    const task = self.job orelse return false;
    if (!self.pending()) return false;
    if (!task.ready()) {
        if (self.show_preview or !task.job.published.load(.acquire)) return false;
        self.show_preview = true;
        self.stamp = null;
        return true;
    }
    task.finish() catch {
        self.failed = true;
    };
    self.stamp = null;
    return true;
}

pub fn partial(self: *const Cache) bool {
    if (self.failed) return true;
    if (self.job) |task| return !self.pending() and task.job.partial;
    return false;
}

fn startIndex(a: Allocator, ws: *const Workspace, lang: Language) !?*Task {
    if (ws.remote() != null or ws.entries().len == 0 or ws.scan != null) return null;
    const task = try Task.create(a, ws.io);
    errdefer task.destroy();
    const files = try sources.collect(task.arena.allocator(), ws, .{ .classes = lang }, false);
    if (files.len == 0) {
        task.destroy();
        return null;
    }
    // Keep declarations next to the current file ahead of tests and
    // generated sources, including when the workspace reaches the limit.
    const folder = std.fs.path.dirname(ws.tabs.items[ws.active].path) orelse "";
    var head: usize = 0;
    for (files, 0..) |file, i| {
        if (ws.folders.equal(std.fs.path.dirname(file.path) orelse "", folder)) {
            std.mem.swap(sources.File, &files[head], &files[i]);
            head += 1;
        }
    }
    const nearby = std.math.clamp(head, 32, 384);
    if (lang == .cpp) {
        for (files[head..], head..) |file, i| {
            if (Language.isHeader(file.path)) {
                std.mem.swap(sources.File, &files[head], &files[i]);
                head += 1;
            }
        }
    }
    task.job = .{ .files = files, .lang = lang, .nearby = nearby };
    try task.start();
    return task;
}

const Snapshot = struct { stamp: u64, tabs: u64 };
fn snapshot(ws: *const Workspace, active: *const Doc, file: u64) Snapshot {
    var hash = std.hash.Wyhash.init(file);
    var tabs: u64 = 0;
    for (ws.tabs.items) |*doc| {
        if (doc != active and !(sources.Family{ .classes = active.index.lang }).matches(doc.path)) continue;
        tabs ^= std.hash.Wyhash.hash(doc.uid, doc.path);
        hash.update(std.mem.asBytes(&doc.uid));
        hash.update(std.mem.asBytes(&doc.revision));
        hash.update(doc.path);
    }
    return .{ .stamp = hash.final(), .tabs = tabs };
}

// Workspace paths and paths opened by the user can differ in case and
// separator style. Always use one spelling for the overlay and its index.
fn pathOf(ws: *const Workspace, doc: *const Doc) []const u8 {
    if (ws.findEntry(doc.path)) |i| return ws.entries()[i].path;
    return doc.path;
}

fn overlay(self: *Cache, a: Allocator, ws: *const Workspace, doc: *const Doc, state: Snapshot) !void {
    const lang = doc.index.lang;
    var arena = Arena.init(a);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    var types: std.ArrayList(Decl.Type) = .empty;
    const active_path = try alloc.dupe(u8, pathOf(ws, doc));
    try Decl.collect(alloc, if (lang == .c) .cpp else lang, active_path, doc.text(), &types);
    const count = types.items.len;
    var open: std.StringHashMapUnmanaged(void) = .empty;
    if (count != 0 and lang != .c) {
        try open.put(alloc, active_path, {});
        for (ws.tabs.items) |*tab| {
            if (tab == doc or !(sources.Family{ .classes = lang }).matches(tab.path)) continue;
            const path = try alloc.dupe(u8, pathOf(ws, tab));
            try open.put(alloc, path, {});
            try Decl.collect(alloc, lang, path, tab.text(), &types);
        }
    }
    var directory = try Graph.Directory.init(alloc, types.items);
    if (self.job) |task| {
        if (!self.pending() and !self.failed) {
            if (task.job.directory) |*disk| directory.disk = disk;
        } else if (self.show_preview) {
            if (task.job.preview) |*disk| directory.disk = disk;
        }
    }
    directory.hidden = open;
    self.clearLive(a);
    self.live = arena.state;
    self.directory = directory;
    self.count = count;
    self.stamp = state.stamp;
}

/// Updating the available views needs only the lexical selection. Do not
/// crawl a workspace simply because a visible file happens to contain classes.
pub fn updateSelection(self: *Cache, a: Allocator, ws: *const Workspace, doc: *const Doc, file: u64) !void {
    const state = snapshot(ws, doc, file);
    if (self.key) |*key| {
        // An autosave cannot change the currently visible declarations.
        // Revisit disk only when a saved overlay might have been closed.
        const saved = key.saved != ws.files.source_version;
        if (key.lang != doc.index.lang or key.tree != ws.tree_version or (saved and key.tabs != state.tabs)) {
            self.deinit(a);
        } else if (!saved) key.tabs = state.tabs;
    }
    if (self.stamp != state.stamp) try self.overlay(a, ws, doc, state);
    if (self.count == 0) return;
    const focus = selectedType(self.directory.?.items[0..self.count], doc);
    if (self.current != focus) {
        self.clearFamily(a);
        self.current = focus;
    }
}

/// Both the hierarchy and the editor's "find related" command use the same
/// index. Navigating from source doesn't need to lay out the graph.
pub fn requestIndex(self: *Cache, a: Allocator, ws: *const Workspace, doc: *const Doc) void {
    if (self.current == null or self.key != null or doc.index.lang == .c) return;
    const lang = doc.index.lang;
    self.key = .{ .lang = lang, .tree = ws.tree_version, .saved = ws.files.source_version, .tabs = snapshot(ws, doc, 0).tabs };
    self.job = startIndex(a, ws, lang) catch blk: {
        self.failed = true;
        break :blk null;
    };
}

pub fn buildHierarchy(self: *Cache, a: Allocator, ws: *const Workspace, doc: *const Doc) !void {
    const focus = self.current orelse return;
    if (self.graph.nodes.len != 0) return;
    self.requestIndex(a, ws, doc);
    const directory = &self.directory.?;
    var arena = Arena.init(a);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const family = try directory.family(alloc, focus);
    const short = try family.neighborhood(alloc);
    const expanded = self.expand orelse (family.nodes.len <= 15);
    const graph = if (expanded) family else short;
    const links = try alloc.alloc(Layout.Edge, graph.edges.len);
    for (links, graph.edges) |*link, edge| link.* = .{ .from = edge.base, .to = edge.child };
    const layout = try Layout.hierarchy(alloc, graph.nodes.len, links);
    self.graph = graph;
    self.expanded = if (family.nodes.len != short.nodes.len) expanded else null;
    self.hidden = family.nodes.len - graph.nodes.len;
    self.layout = layout;
    self.storage = arena.state;
}

pub fn neighbor(self: *const Cache, forward: bool) ?usize {
    const index = self.current orelse return null;
    if (forward and index + 1 >= self.count or !forward and index == 0) return null;
    return self.directory.?.items[if (forward) index + 1 else index - 1].start;
}

/// A declaration is active only within its lexical extent. Do not infer
/// selection from the nearest preceding declaration in an unrelated function.
fn selectedType(types: []const Decl.Type, doc: *const Doc) ?usize {
    const pos = if (doc.caret.selected()) doc.caret.range().start else doc.caret.pos;
    var found: ?usize = null;
    for (types, 0..) |ty, i| {
        if (ty.start > pos) {
            // Outline navigation may place the caret on the leading indent.
            const prefix = doc.text()[pos..ty.start];
            if (std.mem.trim(u8, prefix, " \t").len == 0) found = i;
            break;
        }
        if (pos < ty.end) found = i;
    }
    return found;
}

pub fn selected(self: *const Cache) ?Decl.Type {
    const index = self.current orelse return null;
    return self.directory.?.items[index];
}

test "only a containing class is selected, including nested declarations" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const text = "#include <map>\nstruct Outer {\n  class Inner {};\n  int value;\n};\nvoid unrelated() {}\n";
    var doc = try Doc.init(t.allocator, "scope.cpp", text);
    defer doc.deinit();
    var types: std.ArrayList(Decl.Type) = .empty;
    try Decl.collect(arena.allocator(), .cpp, doc.path, doc.text(), &types);
    try t.expectEqual(2, types.items.len);
    try t.expect(selectedType(types.items, &doc) == null);
    doc.jump(std.mem.find(u8, text, "Inner").?);
    try t.expectEqual(@as(?usize, 1), selectedType(types.items, &doc));
    doc.jump(std.mem.find(u8, text, "value").?);
    try t.expectEqual(@as(?usize, 0), selectedType(types.items, &doc));
    doc.jump(std.mem.find(u8, text, "unrelated").?);
    try t.expect(selectedType(types.items, &doc) == null);
}
