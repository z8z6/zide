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
        other.blame.invalidate();
        other.view.caret.valid = false;
    }
}

pub fn update(self: *State, app: *App, layer: *Layer, changed_status: bool, now: u64) !void {
    const current = layer == app.layer and !app.deck.open;
    const panel = &layer.git;
    const dock = &layer.frame.dock;
    if (changed_status) {
        layer.blame.invalidate();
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
    index: ?[]u8 = null,
    stamp: ?i128 = null,

    fn deinit(self: *Watch, a: Allocator) void {
        if (self.index) |index| a.free(index);
        if (self.root) |root| a.free(root);
        self.* = .{};
    }
    fn locate(a: Allocator, io: std.Io, root: []const u8) !?[]u8 {
        var dir: ?[]const u8 = root;
        while (dir) |d| : (dir = path.dirname(d)) {
            const dot = try path.join(a, &.{ d, ".git" });
            defer a.free(dot);
            const stat = std.Io.Dir.cwd().statFile(io, dot, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return null,
            };
            if (stat.kind == .directory) return try path.join(a, &.{ dot, "index" });
            if (stat.kind != .file or stat.size > 32768) return null;
            // Linked worktrees and submodules use a gitdir file.
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, dot, a, .limited(32768)) catch return null;
            defer a.free(bytes);
            if (!std.mem.startsWith(u8, bytes, "gitdir: ")) return null;
            const value = std.mem.trimEnd(u8, bytes[8..], "\r\n");
            if (value.len == 0 or std.mem.startsWith(u8, value, "\\\\") or std.mem.startsWith(u8, value, "//") or
                !std.unicode.utf8ValidateSlice(value) or std.mem.findScalar(u8, value, 0) != null) return null;
            return try path.resolveAlloc(a, &.{ d, value, "index" });
        }
        return null;
    }
    fn changed(self: *Watch, a: Allocator, io: std.Io, root: []const u8, now: u64) !bool {
        if (self.root) |old| if (!std.mem.eql(u8, root, old)) self.deinit(a);
        if (now < self.next) return false;
        self.next = now + 1100;
        if (self.root == null) self.root = try a.dupe(u8, root);
        if (self.index == null) self.index = try locate(a, io, root);
        const index = self.index orelse {
            self.next = now + 8000;
            return false;
        };
        const stat = std.Io.Dir.cwd().statFile(io, index, .{ .follow_symlinks = false }) catch {
            a.free(index);
            self.index = null;
            self.stamp = null;
            return false;
        };
        if (stat.kind != .file or self.stamp == stat.mtime.nanoseconds) return false;
        self.stamp = stat.mtime.nanoseconds;
        return true;
    }
};
