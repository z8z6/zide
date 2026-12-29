//! A view is an arrangement within one layer. Only the visible arrangement
//! is mounted in the frame. Documents, file indexes, jobs and shells stay
//! owned by the layer and are never copied during a switch.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const Workspace = @import("../../editor/workspace.zig");
const Panels = @import("panels.zig");
const Doc = @import("../../editor/document.zig");
const Browser = @import("zide_ui").FileBrowser;
const Graph = @import("../visualization/panel.zig");
const Inspector = @import("../editor/inspector.zig");
const Views = @This();
const i18n = @import("zide_ui").i18n;
pub const defaults = [_]Panels.Preset{ .studio, .editing, .terminal };
const Allocator = std.mem.Allocator;
pub const capacity = 9;
pub const Request = union(enum) { select: usize, duplicate, close };

const Location = struct {
    revision: ?u64 = null,
    caret: Doc.Caret = .{},
    visual_row: usize = 0,
    x: f32 = 0,
    y: f32 = 0,
    goal: f32 = 0,
    fn capture(d: *const Doc) Location {
        return .{ .revision = d.revision, .caret = d.caret, .x = d.scroll_x, .y = d.scroll_y, .goal = d.goal_y, .visual_row = d.displayLocation().row };
    }
    fn restore(self: Location, d: *Doc) void {
        // A different view can edit the same buffer. Old byte offsets may
        // no longer point to UTF-8 boundaries after an edit.
        if (self.revision == null or self.revision.? != d.revision) return;
        d.caret = self.caret;
        d.index.folds.reveal(d.rowAt(d.caret.pos));
        if (d.caret.selected()) d.index.folds.reveal(d.rowAt(d.caret.anchor));
        d.desired_col = null;
        d.scroll_x = self.x;
        d.scroll_y = self.y;
        d.goal_y = self.goal;
        d.reveal = self.visual_row != d.displayLocation().row;
    }
};
pub const Page = struct {
    title: [72]u8 = undefined,
    title_len: usize = 0,
    generated: bool = false,
    dock: Panels.Dock = .{},
    status: @import("status_layout.zig") = .{},
    preset: Panels.Preset = .studio,
    active: usize = 0,
    positions: [Panels.max_documents]Location = @splat(.{}),
    jumps: @import("../editor/jump_history.zig") = .{},
    browser: Browser = .{},
    browser_selection: Browser.Selection = .{},
    browser_size: @import("../files/browser.zig").SelectionSize = .{},
    graph: Graph.View = .{},
    inspector: Inspector = .{},
    terminal: @import("zide_ui").Terminal.ViewState = .{},
    visited: bool = false,

    pub fn name(self: *const Page) []const u8 {
        return self.title[0..self.title_len];
    }
    pub fn initialPreset(self: *const Page) Panels.Preset {
        if (self.generated) for (defaults) |preset| {
            if (std.mem.eql(u8, self.name(), preset.label())) return preset;
        };
        return .studio;
    }
    /// Keep the stored and user-supplied names stable across language changes.
    pub fn displayName(self: *const Page, buffer: *[72]u8) []const u8 {
        const title = self.name();
        if (!self.generated) return title;
        const prefix = "视图 ";
        if (std.mem.startsWith(u8, title, prefix))
            return std.fmt.bufPrint(buffer, "{s} {s}", .{ translate(.view), title[prefix.len..] }) catch title;
        return i18n.text(title);
    }
    pub fn rename(self: *Page, raw: []const u8) !void {
        const title = std.mem.trim(u8, raw, " \t\r\n");
        if (title.len == 0 or title.len > self.title.len or !std.unicode.utf8ValidateSlice(title)) return error.InvalidViewName;
        for (title) |ch| if (ch < 32) return error.InvalidViewName;
        @memcpy(self.title[0..title.len], title);
        self.title_len = title.len;
        self.generated = false;
    }
    pub fn capture(self: *Page, layer: anytype) void {
        self.dock = layer.frame.dock;
        self.status = layer.frame.status;
        self.preset = layer.frame.preset;
        self.active = layer.ws.active;
        for (layer.ws.tabs.items, 0..) |*doc, i| self.positions[i] = Location.capture(doc);
        self.browser = layer.browser;
        self.graph = layer.graph;
        self.inspector = layer.inspector;
        self.terminal = layer.terminal.captureView(self.dock.isActive(.terminal));
        self.visited = true;
    }
    pub fn mount(self: *Page, layer: anytype) void {
        if (!self.visited) {
            // The first visit follows the current file, later visits restore
            // the page's own tab and viewport.
            self.active = layer.ws.active;
            if (!self.terminal.focused) _ = self.dock.select(.doc(self.active));
            self.visited = true;
        } else {
            for (layer.ws.tabs.items, 0..) |*doc, i| self.positions[i].restore(doc);
        }
        layer.frame.dock = self.dock;
        layer.frame.status = self.status;
        layer.frame.preset = self.preset;
        layer.ws.activate(self.active);
        layer.browser = self.browser;
        layer.browser.zoom_delta = 0;
        layer.browser.filtering = false;
        layer.browser.focused = false;
        layer.search_panel.focused = false;
        layer.graph = self.graph;
        layer.inspector = self.inspector;
        layer.inspector.filtering = false;
        layer.view.caret.valid = false;
        layer.terminal.restoreView(self.terminal);
    }
};

pages: [capacity]*Page = undefined,
len: usize = 0,
current: usize = 0,
pending: ?Request = null,
serial: usize = 3,

pub fn init(layer: anytype) !Views {
    var self: Views = .{};
    errdefer self.deinit(layer.allocator);
    for (defaults) |preset| {
        const p = try self.append(layer.allocator, preset.label());
        p.generated = true;
        p.capture(layer);
        if (preset != .studio) {
            p.preset = preset;
            Panels.reset(&p.dock, preset, layer.ws.tabs.items.len, layer.ws.active);
            p.terminal.focused = preset == .terminal;
            p.visited = false;
        }
    }
    return self;
}
pub fn append(self: *Views, a: Allocator, title: []const u8) !*Page {
    if (self.len >= capacity) return error.ViewLimit;
    const p = try a.create(Page);
    errdefer a.destroy(p);
    p.* = .{};
    try p.rename(title);
    self.pages[self.len] = p;
    self.len += 1;
    return p;
}
fn destroyPage(a: Allocator, page: *Page) void {
    page.browser_selection.deinit(a);
    page.jumps.deinit(a);
    a.destroy(page);
}
pub fn deinit(self: *Views, a: Allocator) void {
    for (self.pages[0..self.len]) |p| destroyPage(a, p);
    self.len = 0;
}
pub fn active(self: *const Views) *Page {
    return self.pages[self.current];
}
pub fn request(self: *Views, op: Request) !void {
    switch (op) {
        .select => |id| {
            if (id >= self.len) return;
            if (id == self.current) {
                // Input can arrive twice before the next frame mounts the page.
                if (self.pending) |pending| if (pending == .select) {
                    self.pending = null;
                };
                return;
            }
        },
        .duplicate => if (self.len == capacity) return error.ViewLimit,
        .close => if (self.len < 2) return error.LastView,
    }
    self.pending = op;
}
pub fn step(self: *Views, back: bool) void {
    const from = if (self.pending) |req| switch (req) {
        .select => |i| i,
        else => return,
    } else self.current;
    const dest = (from + if (back) self.len - 1 else 1) % self.len;
    self.pending = if (dest == self.current) null else .{ .select = dest };
}
pub fn apply(self: *Views, layer: anytype) !void {
    const op = self.pending orelse return;
    self.pending = null;
    self.active().capture(layer);
    switch (op) {
        .select => |i| self.current = i,
        .duplicate => {
            var name: [48]u8 = undefined;
            const title = try std.fmt.bufPrint(&name, "视图 {d}", .{self.serial + 1});
            const p = try self.append(layer.allocator, title);
            p.* = self.active().*;
            // Each view owns its jump history and multi-selection storage.
            p.jumps = .{};
            p.browser_selection = .{};
            p.browser.multi_select = false;
            p.browser_size = .{};
            try p.rename(title);
            p.generated = true;
            self.serial += 1;
            self.current = self.len - 1;
        },
        .close => {
            destroyPage(layer.allocator, self.active());
            std.mem.copyForwards(*Page, self.pages[self.current .. self.len - 1], self.pages[self.current + 1 .. self.len]);
            self.len -= 1;
            self.current = @min(self.current, self.len - 1);
        },
    }
    self.active().mount(layer);
}
pub fn resetBrowser(self: *Views) void {
    for (self.pages[0..self.len]) |p| p.browser.reset();
}
pub fn opened(self: *Views, i: usize) void {
    for (self.pages[0..self.len], 0..) |p, id| {
        if (id == self.current or p.dock.find(.doc(i)) != null) continue;
        const group = p.dock.find(.doc(p.active)).?;
        const tabs = p.dock.nodes[group].tabs();
        const old = tabs.current;
        tabs.insert(.doc(i), null);
        tabs.current = old;
        p.positions[i] = .{};
    }
}
pub fn closed(self: *Views, i: usize, n: usize) void {
    for (self.pages[0..self.len], 0..) |p, id| {
        if (id == self.current) continue;
        p.active = Workspace.activeAfterClose(p.active, i, n);
        Panels.closeDoc(&p.dock, i, n, p.active);
        std.mem.copyForwards(Location, p.positions[i .. n - 1], p.positions[i + 1 .. n]);
        p.positions[n - 1] = .{};
    }
}

test "returning to the current view cancels a queued switch but keeps a queued close" {
    var views: Views = .{ .len = 3 };
    views.step(false);
    try views.request(.{ .select = 0 });
    try std.testing.expect(views.pending == null);
    try views.request(.close);
    try views.request(.{ .select = 0 });
    try std.testing.expect(views.pending.? == .close);
}

test "hidden views keep their own focus and shift saved positions with shared tabs" {
    const a = std.testing.allocator;
    var views: Views = .{};
    defer views.deinit(a);
    _ = try views.append(a, "Visible");
    const page = try views.append(a, "Hidden");
    page.active = 2;
    page.positions[2].revision = 42;
    Panels.reset(&page.dock, .studio, 3, 2);
    const terminal = page.dock.select(.terminal);
    page.dock.toggleZoom(terminal);
    views.closed(1, 3);
    try std.testing.expectEqual(1, page.active);
    try std.testing.expectEqual(42, page.positions[1].revision.?);
    try std.testing.expect(page.positions[2].revision == null);
    try std.testing.expectEqual(terminal, page.dock.zoom.?);
    views.closed(1, 2);
    views.closed(0, 1);
    try std.testing.expectEqual(0, page.active);
    try std.testing.expect(page.positions[0].revision == null);
    try std.testing.expectEqual(terminal, page.dock.selected);
}

test "an explicit view name can equal a translated built-in caption" {
    const catalog = @import("../../strings.zig").catalog;
    const previous = i18n.language();
    defer i18n.setLanguage(previous);
    i18n.setCatalog(catalog);
    defer i18n.setCatalog(null);
    var page: Page = .{};
    var buf: [72]u8 = undefined;
    try page.rename("终端");
    page.generated = true;
    i18n.setLanguage(.en);
    try std.testing.expectEqualStrings("Terminal", page.displayName(&buf));
    try page.rename("终端");
    try std.testing.expectEqualStrings("终端", page.displayName(&buf));
    try page.rename("视图 4");
    page.generated = true;
    try std.testing.expectEqualStrings("View 4", page.displayName(&buf));
    i18n.setLanguage(.zh);
    try std.testing.expectEqualStrings("视图 4", page.displayName(&buf));
}
