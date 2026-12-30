//! A passive pointer query has its own lifetime. It never owns keyboard
//! focus, a popup selection, or a pointer into an editor or LSP message.
const std = @import("std");
const ui = @import("../interface.zig");
const View = @import("view.zig");
const Doc = @import("../../editor/document.zig");
const Client = @import("../../lsp/client.zig");
const Manager = @import("../../lsp/manager.zig");
const Preview = @import("../../editor/inspection.zig");
const HoverCard = @import("hover_card.zig");
const Hover = @This();

const delay_ms = 350;
const Projection = struct {
    uid: u64,
    revision: u64,
    scroll_x: f32,
    scroll_y: f32,
    bounds: ui.Rect,
    cell: f32,
    height: f32,
    folds: u64,
    hints: u64,
    wrap: usize,
};

owner: ?ui.Dock.Id = null,
armed: bool = false,
control: bool = false,
seen: bool = false,
projection: ?Projection = null,
pointer: ui.Point = ui.none,
symbol: ?View.SymbolHit = null,
ticket: u64 = 0,
due: ?u64 = null,
pending: bool = false,
preview: Preview = .{},

pub fn arm(self: *Hover, owner: ?ui.Dock.Id, control: bool) void {
    self.owner = owner;
    self.control = control;
    self.armed = true;
}

pub fn visible(self: *const Hover, owner: ?ui.Dock.Id) bool {
    return self.armed and self.owner == owner and self.preview.len != 0;
}

fn resetTarget(self: *Hover, manager: *Manager) void {
    if (self.pending) manager.cancelInspection(self.projection.?.uid);
    self.pending = false;
    self.due = null;
    self.symbol = null;
    self.preview.clear();
}

pub fn dismiss(self: *Hover, manager: *Manager) void {
    self.resetTarget(manager);
    self.armed = false;
    self.control = false;
    self.seen = false;
    self.projection = null;
}

/// Called on the actual view being painted. Inactive splits use a temporary
/// View and can be inspected without activating the tab or moving its caret.
pub fn observe(self: *Hover, manager: *Manager, owner: ?ui.Dock.Id, v: *const View, doc: *const Doc, p: ui.Point) void {
    if (!self.armed or owner != self.owner or !v.bounds.contains(p)) return;
    if (v.alt_preview) return self.dismiss(manager);
    self.seen = true;
    const projection = Projection{
        .uid = doc.uid,
        .revision = doc.revision,
        .scroll_x = doc.scroll_x,
        .scroll_y = doc.scroll_y,
        .bounds = v.content(),
        .cell = v.cell,
        .height = v.line_height,
        .folds = doc.index.folds.generation,
        .hints = doc.visualHints().generation,
        .wrap = doc.wrapping.width,
    };
    if (self.projection) |old| {
        if (std.meta.eql(old, projection)) {
            if (std.meta.eql(p, self.pointer)) return;
            if (self.symbol) |symbol| if (symbol.bounds.contains(p)) return;
        }
    }
    self.resetTarget(manager);
    self.pointer = p;
    self.projection = projection;
    self.symbol = v.symbolAt(doc, p) orelse return;
    self.ticket +%= 1;
    self.due = @import("win").api.GetTickCount64() + delay_ms;
}

pub fn target(self: *const Hover) ?Client.Target {
    const hit = self.symbol orelse return null;
    const view = self.projection orelse return null;
    return .{ .ticket = self.ticket, .uid = view.uid, .revision = view.revision, .offset = hit.offset };
}

pub fn receive(self: *Hover, request: Client.Target, value: []const u8) bool {
    if (!self.pending or !std.meta.eql(self.target() orelse return false, request)) return false;
    self.pending = false;
    if (value.len == 0) return false;
    self.preview.server(value);
    return true;
}

/// Resolve hit priority only after menus, scrollbars and other panels have
/// been added. The card deliberately installs no hit boxes of its own.
pub fn finish(self: *Hover, manager: *Manager, owner: ?ui.Dock.Id, c: ui.Canvas, allowed: bool, style: HoverCard.Style) !bool {
    if (!self.armed or self.owner != owner) return false;
    if (!allowed or !self.seen) {
        self.dismiss(manager);
        return false;
    }
    self.seen = false;
    const hit = self.symbol orelse return false;
    if (self.control) {
        const body = c.clipped(self.projection.?.bounds);
        try body.hline(hit.bounds.x, ui.bottom(hit.bounds) - 2, hit.bounds.width, c.colors().aqua);
    }
    if (self.preview.len != 0) _ = try HoverCard.draw(c, hit.bounds, &self.preview, style);
    return self.control;
}

test "a passive query stays on one symbol and rejects stale and cancelled answers" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "pointer.zig", "const target = 42;\nconst value = target;\n");
    defer doc.deinit();
    try doc.index.update(&doc);
    try doc.reflow(0);
    const v = View{ .bounds = ui.rect(0, 0, 720, 300), .cell = 10, .line_height = 20, .gutter = 80 };
    var hover = Hover{};
    var manager = Manager{};
    hover.arm(null, false);
    hover.observe(&manager, null, &v, &doc, .{ .x = 141, .y = 20 });
    const first = hover.target().?;
    hover.pending = true;
    hover.observe(&manager, null, &v, &doc, .{ .x = 199, .y = 20 });
    try t.expectEqual(first, hover.target().?);
    hover.observe(&manager, null, &v, &doc, .{ .x = 151, .y = 40 });
    const second = hover.target().?;
    hover.pending = true;
    try t.expect(!hover.receive(first, "old"));
    try t.expect(hover.receive(second, "new"));
    try t.expectEqualStrings("new", hover.preview.text());
    hover.dismiss(&manager);
    try t.expect(!hover.receive(second, "late"));
    try t.expect(!hover.visible(null));
    try t.expectEqual(@as(usize, 0), doc.caret.pos);
    try t.expectEqual(@as(u64, 0), manager.ticket);
}
