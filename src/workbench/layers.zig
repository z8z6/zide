//! Project-local state has a stable address even when layers are reordered.
//! In particular a running build owns a pointer into its layer until joined.
const std = @import("std");
const Workspace = @import("../editor/workspace.zig");
const Output = @import("targets/output.zig");
const Frame = @import("layout/frame.zig");
const Panels = @import("layout/panels.zig");
const Session = @import("session.zig");
const Views = @import("layout/views.zig");
const History = @import("editor/jump_history.zig");
const Reload = @import("style_reload.zig");
const ui = @import("interface.zig");
const Stack = @This();
pub const capacity = @import("zide_ui").Draw.Plane.capacity;
pub const Slot = u8;
pub const Source = union(enum) {
    startup,
    path: []const u8,
    project: struct { root: []const u8, entry: []const u8 },
    folders: []const []const u8,
    sibling: *const Workspace,
    remote: @import("../remote/ssh.zig").Connection,
};
pub const Layer = struct {
    slot: Slot,
    ordinal: usize,
    preview_aspect: ?f32 = null,
    preview_theme: ?ui.Theme = null,
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    ws: Workspace,
    frame: Frame,
    view: @import("editor/view.zig") = .{},
    views: Views = .{},
    jump_serial: u64 = 0,
    browser: @import("zide_ui").FileBrowser = .{},
    thumbnails: @import("files/image_cache.zig") = .{ .max_side = 256 },
    graph: @import("visualization/panel.zig").View = .{},
    visuals: @import("visualization/panel.zig").Cache = .{},
    panel_info: @import("panel_info.zig").State = .empty,
    settings: @import("preferences/settings.zig") = .{},
    colors_panel: @import("preferences/colors_panel.zig") = .{},
    language_panel: @import("preferences/language_panel.zig") = .{},
    cache: @import("preferences/cache_panel.zig") = .{},
    terminal: @import("zide_ui").Terminal = .{},
    hub: @import("remote/hub.zig") = .{},
    language: @import("editor/language.zig") = .{},
    formatting: @import("editor/formatting.zig") = .{},
    debug_session: @import("../debugger/session.zig") = undefined,
    debug_panel: @import("debug/panel.zig") = .{},
    search_panel: @import("search/panel.zig") = .{},
    refactor: @import("editor/rename.zig") = .{},
    builds: @import("../build/manager.zig") = .{},
    targets: @import("targets/panel.zig") = .{},
    git: @import("zide_ui").GitPanel = .{},
    git_ui: @import("git_panel.zig") = .{},
    blame: @import("../editor/blame.zig") = .{},
    inspector: @import("editor/inspector.zig") = .{},
    host: ui.Host = .{},
    output: Output,
    problems: @import("editor/problems.zig") = .{},
    session: Session,
    styles: Reload,
    style_error: ?[]const u8 = null,
    style_buf: [220]u8 = undefined,

    pub fn invalidateGit(self: *Layer) void {
        self.blame.invalidate();
        for (self.ws.tabs.items) |*doc| doc.git_lines.invalidate();
    }

    pub fn tasksRunning(self: *const Layer) bool {
        return self.output.busy() or self.builds.pending != null;
    }

    /// New terminals and unconfigured projects use the current workspace root.
    pub fn workingDirectory(self: *Layer) []const u8 {
        const root_index = self.ws.folders.owner(self.ws.doc().path) orelse self.browser.rootIndex(self.ws.entries()) orelse 0;
        return self.ws.folders.paths[root_index];
    }

    /// Switching to another folder's document must not discard edits in a
    /// three-way merge, or redirect a pending write to a different repository.
    pub fn gitDirectory(self: *Layer) ?[]const u8 {
        if (self.ws.remote() != null or self.ws.folders.paths.len == 0) return null;
        if (self.git.merge_open or self.git.mutating()) {
            if (self.git.root) |root| {
                for (self.ws.folders.paths) |folder| if (self.ws.folders.equal(folder, root)) return folder;
            }
        }
        return self.workingDirectory();
    }

    pub fn resetBrowsers(self: *Layer) void {
        self.search_panel.refresh_pending = true;
        self.views.resetBrowser();
        @import("files/browser.zig").reset(&self.browser, &self.ws);
    }

    pub fn refreshFiles(self: *Layer) !void {
        try self.ws.refresh();
        if (self.ws.remote() == null) self.resetBrowsers();
    }

    /// Every tab mutation updates both the mounted dock and hidden views.
    pub fn openDocument(self: *Layer, path: []const u8, location: Workspace.Remote.Location) !bool {
        const previous = self.ws.active;
        if (!try self.ws.openAt(path, location)) return false;
        self.showDocument(previous);
        return true;
    }

    pub fn newDraft(self: *Layer, comptime language: @import("../languages/registry.zig").Language) !void {
        const previous = self.ws.active;
        try self.ws.newDraft(language);
        self.showDocument(previous);
    }

    pub fn showDocument(self: *Layer, previous: usize) void {
        for (self.views.pages[0..self.views.len]) |page| page.jumps.opened(&self.ws);
        self.views.opened(self.ws.active);
        Panels.openDoc(&self.frame.dock, self.ws.active, previous);
    }

    pub fn closeDocument(self: *Layer, tab_index: usize) !void {
        const old_len = self.ws.tabs.items.len;
        for (self.views.pages[0..self.views.len]) |page| try page.jumps.closing(self.allocator, &self.ws.tabs.items[tab_index]);
        try self.ws.close(tab_index);
        self.views.closed(tab_index, old_len);
        Panels.closeDoc(&self.frame.dock, tab_index, old_len, self.ws.active);
    }

    pub fn rememberJump(self: *Layer, from: ?History.Point) !void {
        try self.views.active().jumps.record(self.allocator, from, self.ws.doc());
    }

    pub fn jumpTo(self: *Layer, offset: usize) !void {
        const doc = self.ws.doc();
        const from = History.Point.capture(doc);
        doc.jump(offset);
        try self.rememberJump(from);
    }

    pub fn restoreJump(self: *Layer, forward: bool) void {
        const history = &self.views.active().jumps;
        const point = history.target(forward) orelse return;
        const doc = self.ws.doc();
        if (point.uid != doc.uid) return;
        self.language.cancel();
        point.restore(doc);
        history.advance(forward);
        self.ws.revealFile();
    }

    fn destroy(self: *Layer) void {
        self.session.saveBookmarks(&self.ws, null) catch |err| std.log.warn("Saving bookmarks: {s}", .{@errorName(err)});
        self.blame.deinit();
        self.search_panel.deinit(self.allocator);
        self.refactor.clear();
        self.git.deinit(self.allocator, self.ws.io);
        self.git_ui.deinit(self.allocator);
        self.debug_panel.offline.deinit(self.allocator);
        self.debug_session.deinit();
        self.settings.panel.deinit(self.allocator);
        self.cache.usage.deinit(self.allocator, self.ws.io);
        self.hub.deinit(self.allocator);
        self.formatting.deinit(self.ws.io);
        self.language.deinit(self.allocator);
        self.views.deinit(self.allocator);
        self.visuals.deinit(self.allocator);
        self.thumbnails.deinit(self.allocator);
        self.terminal.deinit(self.allocator);
        self.builds.clear();
        self.targets.reset(self.allocator);
        self.output.deinit();
        self.problems.deinit(self.allocator);
        self.styles.deinit();
        self.frame.deinit();
        self.ws.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }
    pub fn dirtyCount(self: *const Layer) usize {
        var count: usize = 0;
        for (self.ws.tabs.items) |*d| if (d.dirty()) {
            count += 1;
        };
        return count;
    }
    pub fn name(self: *const Layer) []const u8 {
        return self.ws.folders.name;
    }
    pub fn tint(self: *const Layer, theme: ui.Theme) ui.Color {
        const color = [_]u24{ 0x72b4ff, 0x72d2b0, 0xc1a2fa, 0xe3ac6a, 0xe4869c, 0x85cbd7, 0xe4d07e, 0x9dacf2 };
        const on_light = [_]u24{ 0x125fa8, 0x116549, 0x7344a9, 0x924a06, 0xa33456, 0x006878, 0x82600f, 0x414eaa };
        return ui.rgb(if (theme == .light) on_light[self.slot] else color[self.slot]);
    }
};
storage: *@import("../storage/paths.zig"),
list: [capacity]*Layer = undefined,
len: usize = 0,
pub fn items(self: *const Stack) []const *Layer {
    return self.list[0..self.len];
}
pub fn index(self: *const Stack, target: *const Layer) usize {
    for (self.items(), 0..) |layer, i| if (layer == target) return i;
    unreachable;
}
pub fn deinit(self: *Stack) void {
    for (self.items()) |layer| layer.destroy();
    self.len = 0;
}
pub fn remove(self: *Stack, layer: *Layer) void {
    const i = self.index(layer);
    std.mem.copyForwards(*Layer, self.list[i .. self.len - 1], self.list[i + 1 .. self.len]);
    self.len -= 1;
    layer.destroy();
}
pub fn add(self: *Stack, process: std.process.Init, source: Source) !*Layer {
    if (self.len >= capacity) return error.LayerLimit;
    var used: [capacity]bool = @splat(false);
    for (self.items()) |layer| used[layer.slot] = true;
    const slot: Slot = @intCast(std.mem.findScalar(bool, &used, false).?);
    const a = process.gpa;
    const p = try a.create(Layer);
    errdefer a.destroy(p);
    p.* = .{ .slot = slot, .ordinal = 0, .allocator = a, .arena = .init(a), .ws = undefined, .frame = undefined, .output = .init(a, process.io), .styles = undefined, .session = undefined };
    errdefer p.arena.deinit();
    p.debug_session = .init(@import("zide_ui").Memory.select(a, .background), process.io, process.environ_map);
    errdefer p.debug_session.deinit();
    p.ws = switch (source) {
        .startup => try Workspace.init(process, self.storage.dir(.config)),
        .path => |file| try Workspace.at(process, file),
        .project => |project| try Workspace.fromProject(a, process.io, project.root, project.entry),
        .folders => |paths| try Workspace.fromPaths(a, process.io, paths),
        .sibling => |ws| try ws.sibling(),
        .remote => |c| try Workspace.connect(a, process.io, c),
    };
    errdefer p.ws.deinit();
    if (p.ws.remote()) |r| p.terminal.default_title = r.connection.profile.transport();
    try p.ws.update();
    p.frame = try Frame.init(a);
    errdefer p.frame.deinit();
    p.styles = try Reload.init(process);
    errdefer p.styles.deinit();
    @import("files/browser.zig").reset(&p.browser, &p.ws);
    Panels.reset(&p.frame.dock, .studio, p.ws.tabs.items.len, p.ws.active);
    p.views = try Views.init(p);
    errdefer p.views.deinit(a);
    try self.bindSession(p);
    self.list[self.len] = p;
    self.len += 1;
    return p;
}

/// A workspace file and each unsaved set of folders have independent layouts.
pub fn bindSession(self: *Stack, p: *Layer) !void {
    var taken: [capacity]bool = @splat(false);
    for (self.items()) |other| if (other != p and other.ws.folders.sameWorkspace(&p.ws.folders)) {
        taken[other.ordinal] = true;
    };
    const ordinal = std.mem.findScalar(bool, &taken, false).?;
    var arena = std.heap.ArenaAllocator.init(p.allocator);
    errdefer arena.deinit();
    const session = try Session.init(arena.allocator(), self.storage, &p.ws, ordinal);
    p.arena.deinit();
    p.arena = arena;
    p.session = session;
    // Re-keying a workspace preserves the current marks and imports any
    // closed files already associated with the new folder combination.
    var groups = Workspace.Bookmarks.groups(&p.ws);
    if (groups.next() != null) p.ws.bookmarks.dirty = true;
    session.loadBookmarks(&p.ws) catch |err| {
        p.ws.bookmarks.issue = err;
    };
    p.language.manager.storage = self.storage;
    p.cache.reset(p.allocator);
    p.ordinal = ordinal;
}
