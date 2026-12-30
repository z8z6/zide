//! Workbench bindings for the reusable Git panel. Conflict sessions borrow
//! the Git dock temporarily and never replace a dirty editor buffer.
const std = @import("std");
const App = @import("app.zig");
const Layer = @import("layers.zig").Layer;
const Dock = @import("interface.zig").Dock;
const Panel = @import("zide_ui").GitPanel;
const Allocator = std.mem.Allocator;
const path = std.fs.path;
const State = @This();

const Zoom = struct { group: Dock.Id, prior: ?Dock.Id };
zoom: ?Zoom = null,
watch: Watch = .{},

pub fn deinit(self: *State, a: Allocator) void {
    self.watch.deinit(a);
}

pub fn restore(self: *State, dock: *Dock) void {
    const old = self.zoom orelse return;
    self.zoom = null;
    if (dock.zoom != old.group or dock.find(.git) != old.group) return;
    dock.zoom = null;
    if (old.prior) |prior| {
        if (dock.nodes[prior].kind == .tabs and dock.visibleCount(prior) > 0 and !dock.nodes[prior].collapsed) dock.zoom = prior;
    }
}

fn blocked(app: *App, filename: []const u8) bool {
    for (app.layers.items()) |other| {
        if (other.ws.remote() != null) continue;
        const id = other.ws.findTab(filename) orelse continue;
        const doc = &other.ws.tabs.items[id];
        if (doc.dirty() or doc.autosave.job != null) return true;
    }
    return false;
}

pub fn act(app: *App, action: Panel.Action) !void {
    const panel = &app.layer.git;
    if (action == .merge and action.merge == .apply) {
        const s = panel.mergeSession() orelse return;
        panel.merge_blocked = blocked(app, s.doc.source.path);
        if (panel.merge_blocked) return app.tellText(true, Panel.caption("此文件在编辑器中有未保存的修改，暂不能写回", "Unsaved changes in an open editor block applying this file."));
    }
    if (panel.activate(action, app.click_count == 2)) |file| try app.openFile(file);
}

fn syncOpenFiles(app: *App, job: *const Panel.Local.Task) !void {
    const file = job.resolved orelse return;
    const bytes = job.result orelse return;
    for (app.layers.items()) |other| {
        if (other.ws.remote() != null) continue;
        const id = other.ws.findTab(file) orelse continue;
        const doc = &other.ws.tabs.items[id];
        if (doc.dirty() or doc.autosave.job != null) continue;
        try doc.adoptMerged(bytes);
        try other.ws.files.indexDocument(other.allocator, doc);
        other.invalidateGit();
        other.view.caret.valid = false;
    }
}

pub fn update(self: *State, app: *App, layer: *Layer, changed_status: bool, now: u64) !void {
    const current = layer == app.layer and !app.deck.open;
    const panel = &layer.git;
    const dock = &layer.frame.dock;
    if (changed_status) {
        layer.invalidateGit();
        if (panel.repo) |job| if (job.resolved != null) try syncOpenFiles(app, job);
    }
    if (!panel.merge_open and self.zoom != null) {
        self.restore(dock);
        if (current) app.desk.invalidate();
    }
    if (!current or panel.switching) return;
    if (panel.reveal_merge and app.overlay.mode == .none and !layer.host.dragging()) {
        const prior = dock.zoom;
        panel.reveal_merge = false;
        app.clearFilters();
        app.controls.keyboard = null;
        app.selectItem(.git);
        if (dock.find(.git)) |group| {
            if (dock.nodes[group].floating == null and dock.zoom != group) {
                self.zoom = .{ .group = group, .prior = prior };
                dock.zoom = group;
            }
        }
        panel.focused = true;
        app.desk.invalidate();
    }
    if (panel.mergeSession()) |session| {
        const locked = blocked(app, session.doc.source.path);
        if (locked and !panel.merge_blocked) app.tellText(true, Panel.caption("此文件在编辑器中有未保存的修改，暂不能写回", "Unsaved changes in an open editor block applying this file."));
        if (panel.merge_blocked != locked) app.desk.invalidate();
        panel.merge_blocked = locked;
    }
    if (panel.loading() or panel.merge_open or panel.confirming or panel.branch_base != null or panel.canvas.grab != null) return;
    const root = panel.root orelse return;
    if (try self.watch.changed(layer.allocator, layer.ws.io, root, now)) panel.checkConflicts();
}

/// The index is replaced by Git when conflicts appear (including in a
/// terminal). Idle ticks do no work. Only an index change schedules an
/// asynchronous ls-files --unmerged, never a periodic worktree scan.
const Watch = struct {
    next: u64 = 0,
    root: ?[]u8 = null,
    index: std.ArrayList(u8) = .empty,
    located: bool = false,
    stamp: ?i128 = null,

    fn deinit(self: *Watch, a: Allocator) void {
        self.index.deinit(a);
        if (self.root) |root| a.free(root);
        self.* = .{};
    }
    // Keep one path buffer even when a project has no .git or no index yet.
    // The next check can still discover git init, worktree moves and deletion.
    fn locate(self: *Watch, a: Allocator, io: std.Io, root: []const u8) !bool {
        var dir: ?[]const u8 = root;
        while (dir) |d| : (dir = path.dirname(d)) {
            self.index.clearRetainingCapacity();
            try path.resolveAppend(a, &self.index, &.{ d, ".git" });
            const dot = self.index.items;
            const stat = std.Io.Dir.cwd().statFile(io, dot, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return false,
            };
            if (stat.kind == .directory) {
                try self.index.appendSlice(a, path.sep_str ++ "index");
                return true;
            }
            if (stat.kind != .file or stat.size >= 32768) return false;
            // Linked worktrees and submodules use a gitdir file.
            var buffer: [32768]u8 = undefined;
            const bytes = std.Io.Dir.cwd().readFile(io, dot, &buffer) catch return false;
            if (bytes.len == buffer.len or !std.mem.startsWith(u8, bytes, "gitdir: ")) return false;
            const value = std.mem.trimEnd(u8, bytes[8..], "\r\n");
            if (value.len == 0 or std.mem.startsWith(u8, value, "\\\\") or std.mem.startsWith(u8, value, "//") or
                !std.unicode.utf8ValidateSlice(value) or std.mem.findScalar(u8, value, 0) != null) return false;
            self.index.clearRetainingCapacity();
            try path.resolveAppend(a, &self.index, &.{ d, value, "index" });
            return true;
        }
        return false;
    }
    fn changed(self: *Watch, a: Allocator, io: std.Io, root: []const u8, now: u64) !bool {
        if (self.root) |old| if (!std.mem.eql(u8, root, old)) self.deinit(a);
        if (now < self.next) return false;
        self.next = now + 1100;
        if (self.root == null) self.root = try a.dupe(u8, root);
        if (!self.located) self.located = try self.locate(a, io, root);
        if (!self.located) {
            self.next = now + 8000;
            return false;
        }
        const stat = std.Io.Dir.cwd().statFile(io, self.index.items, .{ .follow_symlinks = false }) catch {
            self.located = false;
            self.stamp = null;
            return false;
        };
        if (stat.kind != .file or self.stamp == stat.mtime.nanoseconds) return false;
        self.stamp = stat.mtime.nanoseconds;
        return true;
    }
};

test "idle git checks reuse path storage and notice an index created later" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "project/src");
    try tmp.dir.createDirPath(t.io, "project/.git");
    const root = try tmp.dir.realPathFileAlloc(t.io, "project/src", t.allocator);
    defer t.allocator.free(root);
    var meter = t.FailingAllocator.init(t.allocator, .{});
    const a = meter.allocator();
    var watch: Watch = .{};
    defer watch.deinit(a);
    try t.expect(!try watch.changed(a, t.io, root, 0));
    const warm = meter.allocated_bytes;
    for (1..11) |i| try t.expect(!try watch.changed(a, t.io, root, i * 1100));
    try t.expectEqual(warm, meter.allocated_bytes);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "project/.git/index", .data = "first" });
    try t.expect(try watch.changed(a, t.io, root, 13000));
    try t.expect(!try watch.changed(a, t.io, root, 15000));
    try t.expectEqual(warm, meter.allocated_bytes);

    try tmp.dir.rename("project/.git", tmp.dir, "metadata", t.io);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "project/.git", .data = "gitdir: ../metadata\n" });
    try t.expect(!try watch.changed(a, t.io, root, 17000));
    try t.expect(try watch.changed(a, t.io, root, 19000));
    try tmp.dir.deleteFile(t.io, "metadata/index");
    try t.expect(!try watch.changed(a, t.io, root, 21000));
    const linked = meter.allocated_bytes;
    for (1..11) |i| try t.expect(!try watch.changed(a, t.io, root, 21000 + i * 2000));
    try t.expectEqual(linked, meter.allocated_bytes);
}
