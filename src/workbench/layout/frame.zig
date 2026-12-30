const std = @import("std");
const Context = @import("zide_ui").Context;
const Style = @import("zide_ui").Style;
const layout = @import("zide_ui").layout;
const Dock = @import("panels.zig").Dock;
const widget = @import("zide_ui").widget;
const Rect = layout.Rect;
const Frame = @This();

// The retained outer stack is styled by ZSS. A single workspace owns a
// user-editable split tree. Style nodes are reused when panels move.
pub const Part = enum { root, title, workspace, bottom, tabs, editor, browser, graph, inspector, output };
const parts = @typeInfo(Part).@"enum".field_names.len;
ui: Context,
targets: [parts]Style.Target = undefined,
dock: Dock = .{},
status: @import("status_layout.zig") = .{},
left_bar: Rect = .{},
right_bar: Rect = .{},
preset: @import("panels.zig").Preset = .studio,
tab_height: f32 = 30,

pub fn init(a: std.mem.Allocator) !Frame {
    var self: Frame = .{ .ui = try Context.init(a, .{ .axis = .vertical, .background = .{ 0.061, 0.064, 0.071, 1 } }) };
    errdefer self.deinit();
    self.targets[0] = .{ .id = Context.root, .name = "root" };
    try self.add(.title, "title-bar", .{ .fixed = 36 });

    try self.add(.workspace, "workspace", .fill);
    try self.add(.bottom, "bottom-toolbar", .{ .fixed = 25 });
    try self.add(.tabs, "dock-tabs", .{ .fixed = 30 });
    try self.add(.editor, "editor", .fill);
    try self.add(.browser, "content-browser", .fill);
    try self.add(.graph, "dependency-graph", .fill);
    try self.add(.inspector, "inspector", .fill);
    try self.add(.output, "output", .fill);
    @import("panels.zig").reset(&self.dock, .studio, 1, 0);
    return self;
}
pub fn deinit(self: *Frame) void {
    self.ui.deinit();
}
fn add(self: *Frame, part: Part, name: []const u8, length: layout.Length) !void {
    const template = @backingInt(part) >= @backingInt(Part.tabs);
    const parent = if (template) self.targets[@backingInt(Part.workspace)].id else Context.root;
    const id = try self.ui.append(parent, length, .{ .panel = .{ .axis = .horizontal } });
    self.ui.node(id).hidden = template;
    self.targets[@backingInt(part)] = .{ .id = id, .name = name };
}
pub fn node(self: *Frame, part: Part) *widget.Node {
    return self.ui.node(self.targets[@backingInt(part)].id);
}
pub fn bounds(self: *Frame, part: Part) Rect {
    const n = self.node(part);
    if (n.hidden) return .{};
    return n.bounds.inset(n.style.padding orelse 0);
}
fn fixed(len: ?layout.Length, fallback: f32) f32 {
    if (len) |v| if (v == .fixed) return v.fixed;
    return fallback;
}
pub fn arrange(self: *Frame, r: Rect, active_doc: usize) void {
    self.node(.bottom).hidden = !self.status.bottom;
    self.ui.arrange(r);
    self.tab_height = std.math.clamp(fixed(self.node(.tabs).style.height, 30), 26, 48);
    const area = self.bounds(.workspace);
    const left = @min(self.status.width(.left), area.width * 0.25);
    const right = @min(self.status.width(.right), area.width * 0.25);
    const gap = std.math.clamp(self.node(.workspace).style.gap orelse 3, 2, 20);
    self.left_bar = .{ .x = area.x, .y = area.y, .width = left, .height = area.height };
    self.right_bar = .{ .x = area.x + area.width - right, .y = area.y, .width = right, .height = area.height };
    const lead = if (left > 0) left + gap else 0;
    const tail = if (right > 0) right + gap else 0;
    self.dock.arrange(.{ .x = area.x + lead, .y = area.y, .width = @max(0, area.width - lead - tail), .height = area.height }, .{
        .gap = gap,
        .trailing_width = std.math.clamp(fixed(self.node(.inspector).style.width, 336), 210, 700),
        .trailing_height = std.math.clamp(fixed(self.node(.browser).style.height, 234), 131, 600),
    }, .doc(active_doc));
}
pub fn barBounds(self: *Frame, edge: @import("status_layout.zig").Edge) Rect {
    return switch (edge) {
        .bottom => self.bounds(.bottom),
        .left => self.left_bar,
        .right => self.right_bar,
    };
}
pub fn panelStyle(self: *Frame, it: Dock.Item) widget.Style {
    return self.node(switch (it) {
        .graph, .remote => .graph,
        .browser => .browser,
        .terminal, .output, .problems, .performance, .cache, .debugger, .git, .refactor => .output,
        .disassembly => .editor,
        .details, .bookmarks, .outline, .search_panel => .inspector,
        .settings, .code_colors, .language_paths, .targets => .editor,
        _ => .editor,
    }).style;
}
pub fn panelSurface(self: *Frame, c: @import("../interface.zig").Canvas, it: Dock.Item, radius: f32) @import("zide_ui").Draw.Rectangle {
    var panel = self.panelStyle(it).surface(c.appearance(), .{
        .color = c.tone(0x202020, 0xf8f9fc),
        .radius = radius,
        .intensity = if (it.document() != null) 0.24 else 0.58,
    });
    // All dock bodies are reading surfaces, even when a custom layout borrows
    // a chrome tint. The tab strip and internal toolbars paint independently.
    panel.light_response = 0;
    return panel;
}
pub fn body(self: *Frame, it: Dock.Item) Rect {
    return self.dock.body(it, self.tab_height).inset(self.panelStyle(it).padding orelse 0);
}

/// Resolve after DockView has laid out multi-row or vertical tabs. Native
/// floating groups have their own coordinate system, independent of the host.
pub fn lightTarget(self: *const Frame, viewport: Rect, group: ?Dock.Id, keyboard: ?layout.Point) ?[2]f32 {
    if (viewport.empty()) return null;
    if (group) |id| return self.stripCenter(viewport, id, true);
    if (keyboard) |point| if (self.dock.at(point, null)) |id| {
        if (self.stripCenter(viewport, id, false)) |pos| return pos;
    };
    if (self.stripCenter(viewport, self.dock.selected, false)) |pos| return pos;
    // Selection may be in a detached window or hidden by a zoomed group.
    for (0..self.dock.nodes.len) |i| {
        if (self.stripCenter(viewport, @intCast(i), false)) |pos| return pos;
    }
    return null;
}

fn stripCenter(self: *const Frame, viewport: Rect, id: Dock.Id, floating: bool) ?[2]f32 {
    if (id >= self.dock.nodes.len) return null;
    const group = &self.dock.nodes[id];
    if (group.kind != .tabs or group.bounds.empty() or (group.floating != null) != floating or self.dock.visibleCount(id) == 0) return null;
    const strip = self.dock.regions(id, self.tab_height).strip.intersect(viewport);
    if (strip.empty()) return null;
    return .{
        (strip.x + 0.5 * strip.width - viewport.x) / viewport.width,
        (strip.y + 0.5 * strip.height - viewport.y) / viewport.height,
    };
}

test "live ZSS sizes drive dock geometry and leave the previous layout intact on error" {
    var frame = try Frame.init(std.testing.allocator);
    defer frame.deinit();
    var issue: Style.Diagnostic = undefined;
    try Style.apply(&frame.ui, &frame.targets, "#inspector { width: 288dp; } #content-browser { height: 205dp; } #dock-tabs { height: 33dp; }", &issue);
    try std.testing.expectError(error.InvalidStylesheet, Style.apply(&frame.ui, &frame.targets, "#inspector { width: 77dp; nope: 42dp; }", &issue));
    frame.arrange(.{ .width = 1198, .height = 790 }, 0);
    try std.testing.expectEqual(286, frame.body(.outline).width);
    try std.testing.expectEqual(171, frame.body(.browser).height);
    frame.arrange(.{ .width = 500, .height = 380 }, 0);
    try std.testing.expect(frame.body(.graph).empty());
    try std.testing.expect(frame.body(.doc(0)).width > 450);
    const before = frame.dock.bounds.height;
    frame.status.place(.performance, .right);
    frame.status.place(.terminal, .left);
    frame.status.toggle(.bottom);
    frame.arrange(.{ .width = 500, .height = 380 }, 0);
    try std.testing.expect(frame.bounds(.bottom).empty() and frame.dock.bounds.height > before);
    try std.testing.expect(frame.dock.bounds.intersect(frame.left_bar).empty());
    try std.testing.expect(frame.dock.bounds.intersect(frame.right_bar).empty());
    try std.testing.expectEqual(frame.right_bar.width, frame.left_bar.width);
}

test "focus light anchors to the real tab strip, including keyboard focus and side tabs" {
    const t = std.testing;
    var frame = try Frame.init(t.allocator);
    defer frame.deinit();
    const viewport = Rect{ .x = 10, .y = 12, .width = 1240, .height = 780 };
    frame.arrange(viewport, 0);
    const dock = &frame.dock;
    const editor = frame.lightTarget(viewport, null, null).?;
    const files = frame.body(.browser);
    const keyboard = frame.lightTarget(viewport, null, .{ .x = files.x + 5, .y = files.y + 5 }).?;
    try t.expect(keyboard[1] > editor[1] + 0.4);
    try t.expectEqual(editor, frame.lightTarget(viewport, null, null).?);
    const id = dock.select(.outline);
    const top = frame.lightTarget(viewport, null, null).?;
    try t.expect(top[0] > editor[0] + 0.3);
    dock.setTabPosition(id, .right);
    const side = frame.lightTarget(viewport, null, null).?;
    try t.expect(side[0] > top[0] and side[1] > top[1]);
    dock.setTabPosition(id, .left);
    try t.expect(frame.lightTarget(viewport, null, null).?[0] < top[0]);
    dock.setTabPosition(id, .top);
    dock.nodes[id].kind.tabs.rows = 2;
    try t.expect(frame.lightTarget(viewport, null, null).?[1] > top[1]);
    try t.expect(frame.lightTarget(viewport, id, null) == null);
    try t.expect(frame.lightTarget(.{}, null, null) == null);
    try t.expect(frame.lightTarget(viewport, Dock.invalid, null) == null);
}
