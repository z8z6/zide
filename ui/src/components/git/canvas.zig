//! A spatial view of the same immutable commit graph used by the history
//! list. Layout changes never edit refs. Only an explicit run action can
//! send a reviewed plan to the Git worker.
const std = @import("std");
const ui = @import("../controls.zig");
const Panel = @import("root.zig");
const Graph = @import("graph.zig");
const Plan = @import("plan.zig");
const Card = @import("../graph_node.zig");
const Nodes = @import("operation_nodes.zig");
const Palette = @import("palette.zig");
const Editor = @This();
const tr = Panel.tr;
const f = ui.f;
const rect = ui.rect;
const Point = ui.Point;
const Rect = ui.Rect;
const zero = Point{ .x = 0, .y = 0 };
const width = 184;
const pitch_x = 242;
const pitch_y = 94;
const pin_in = Card.Port{ .side = .input, .index = 0 };
const pin_out = Card.Port{ .side = .output, .index = 0 };
const Grab = struct {
    action: enum { pan, move, link, move_step, output, spawn },
    node: usize = 0,
    kind: Plan.Kind = .merge,
    origin: Point,
    before: Point = zero,
    pointer: Point,
    target: ?usize = null,
    step: ?usize = null,
    dragged: bool = false,
};
const Key = [64]u8;

enabled: bool = false,
bounds: Rect = .{},
scale: f32 = 0,
pan: Point = zero,
palette: Palette = .{},
moves: std.AutoHashMapUnmanaged(Key, Point) = .empty,
grab: ?Grab = null,
plan: Plan.Queue = .{},
nodes: Nodes = .{},
inspector: Rect = .{},
extent: Rect = .{},
issue: ?Plan.Error = null,
notice: bool = false,

pub fn deinit(self: *Editor, a: std.mem.Allocator) void {
    self.plan.clear();
    self.moves.deinit(a);
    self.* = .{};
}

pub fn cancel(self: *Editor) bool {
    const changed = self.grab != null or self.plan.count > 0 or self.issue != null or self.notice;
    self.grab = null;
    self.plan.clear();
    self.issue = null;
    self.notice = false;
    return changed;
}

fn key(node: *const Graph.Node) Key {
    var bytes: Key = @splat(0);
    @memcpy(bytes[0..node.commit.oid.len], node.commit.oid);
    return bytes;
}

fn offset(self: *const Editor, g: *const Graph, index: usize) Point {
    if (self.grab) |held| {
        if (held.action == .move and held.node == index and held.dragged) return .{
            .x = held.before.x + (held.pointer.x - held.origin.x) / self.scale,
            .y = held.before.y + (held.pointer.y - held.origin.y) / self.scale,
        };
    }
    return self.moves.get(key(&g.nodes[index])) orelse zero;
}

fn base(scale: f32) Card {
    return .{ .scale = scale, .title = "", .inputs = &.{.{}}, .outputs = &.{.{}}, .header_height = 25, .padding = 4, .row_height = 23 };
}

pub fn box(self: *const Editor, g: *const Graph, i: usize) Rect {
    const n = &g.nodes[i];
    const delta = self.offset(g, i);
    return rect(
        self.bounds.x + self.pan.x + (delta.x - f(n.depth) * pitch_x) * self.scale,
        self.bounds.y + self.pan.y + (delta.y + f(n.lane) * pitch_y) * self.scale,
        width * self.scale,
        base(self.scale).height(),
    );
}

pub fn fit(self: *Editor, g: *const Graph) void {
    self.moves.clearRetainingCapacity();
    self.grab = null;
    self.nodes = .{};
    _ = self.nodes.sync(&self.plan, g, pitch_x, pitch_y);
    self.fitContent(g, false);
}

/// Resizing a dock preserves hand-placed nodes. Only the explicit arrange
/// button discards their offsets.
fn fitContent(self: *Editor, g: *const Graph, reviewing: bool) void {
    if (g.nodes.len == 0) return;
    var min_x: f32 = std.math.inf(f32);
    var min_y: f32 = std.math.inf(f32);
    var max_x: f32 = -std.math.inf(f32);
    var max_y: f32 = -std.math.inf(f32);
    for (g.nodes, 0..) |*node, i| {
        const delta = self.offset(g, i);
        const x = delta.x - f(node.depth) * pitch_x;
        const y = delta.y + f(node.lane) * pitch_y;
        min_x = @min(min_x, x);
        max_x = @max(max_x, x + width);
        min_y = @min(min_y, y);
        max_y = @max(max_y, y + base(1).height());
    }
    for (self.plan.items[0..self.plan.count], 0..) |*step, i| {
        const r = self.nodes.worldBox(step, i);
        min_x = @min(min_x, r.x);
        min_y = @min(min_y, r.y);
        max_x = @max(max_x, ui.right(r));
        max_y = @max(max_y, ui.bottom(r));
    }
    const w = max_x - min_x;
    const h = max_y - min_y;
    const lower: f32 = if (reviewing and self.bounds.width > 850 and self.bounds.height > 370) 0.77 else 0.54;
    self.scale = std.math.clamp(@min((self.bounds.width - 54) / w, (self.bounds.height - 20) / h), lower, 1.14);
    self.pan = .{
        .x = self.bounds.width - max_x * self.scale - @max(22, (self.bounds.width - w * self.scale) * 0.5),
        .y = @max(10, (self.bounds.height - h * self.scale) * 0.5) - min_y * self.scale,
    };
}

pub fn center(self: *Editor, g: *const Graph, index: usize) void {
    if (self.scale == 0 or index >= g.nodes.len) return;
    const b = self.box(g, index);
    self.pan.x += ui.cx(self.bounds) - ui.cx(b);
    self.pan.y += ui.cy(self.bounds) - ui.cy(b);
}

pub fn magnify(self: *Editor, at: Point, factor: f32) void {
    if (self.grab != null or self.scale == 0) return;
    const old = self.scale;
    self.scale = std.math.clamp(old * factor, 0.36, 2.1);
    const ratio = self.scale / old;
    const dx = at.x - self.bounds.x;
    const dy = at.y - self.bounds.y;
    self.pan.x = dx + (self.pan.x - dx) * ratio;
    self.pan.y = dy + (self.pan.y - dy) * ratio;
}

pub fn press(self: *Editor, g: *const Graph, action: Panel.Action, p: Point, shift: bool) void {
    if (self.scale == 0) return;
    if (action == .new_node and self.palette.bounds.contains(p)) {
        self.grab = .{ .action = .spawn, .kind = action.new_node, .origin = p, .pointer = p };
        return;
    }
    if (!self.bounds.contains(p)) return;
    switch (action) {
        .graph_pan => self.grab = .{ .action = .pan, .origin = p, .pointer = p, .before = self.pan },
        .step_card, .step_output => |i| {
            if (i >= self.plan.count) return;
            self.plan.selected = i;
            self.issue = null;
            self.grab = .{
                .action = if (action == .step_output) .output else .move_step,
                .origin = p,
                .pointer = p,
                .node = i,
                .before = self.nodes.places[i].position,
            };
        },
        .graph_card, .graph_pin => |i| {
            if (i >= g.nodes.len) return;
            const edge = action == .graph_pin or shift;
            self.grab = .{
                .action = if (edge) .link else .move,
                .kind = if (shift) .rebase else .merge,
                .origin = p,
                .pointer = p,
                .node = i,
                .before = self.offset(g, i),
            };
        },
        else => {},
    }
}

pub fn drag(self: *Editor, g: *const Graph, at: Point) void {
    const grab = if (self.grab) |*v| v else return;
    grab.pointer = at;
    const dx = at.x - grab.origin.x;
    const dy = at.y - grab.origin.y;
    if (@abs(dx) + @abs(dy) < 3 and !grab.dragged) return;
    grab.dragged = true;
    switch (grab.action) {
        .pan => self.pan = .{ .x = grab.before.x + dx, .y = grab.before.y + dy },
        .move, .move_step, .spawn => {},
        .link, .output => {
            grab.target = null;
            grab.step = null;
            if (!self.bounds.contains(at)) return;
            var i = self.plan.count;
            while (i != 0) {
                i -= 1;
                if (grab.action == .output and grab.node == i) continue;
                if (Nodes.box(self, i).inset(-3).contains(at)) {
                    grab.step = i;
                    return;
                }
            }
            // Lower row numbers are painted last.
            for (0..g.nodes.len) |j| {
                if (grab.action == .link and j == grab.node) continue;
                if (self.box(g, j).inset(-4).contains(at)) {
                    grab.target = j;
                    break;
                }
            }
        },
    }
}

pub fn release(self: *Editor, a: std.mem.Allocator, g: *const Graph, repo: *const Panel.Status, at: Point) !?usize {
    self.drag(g, at);
    const held = self.grab orelse return null;
    defer self.grab = null;
    switch (held.action) {
        .pan, .spawn => return null,
        .move => if (held.dragged) {
            const delta = self.offset(g, held.node);
            try self.moves.put(a, key(&g.nodes[held.node]), delta);
        },
        .move_step => {
            if (held.dragged) {
                self.nodes.places[held.node].position = Nodes.position(self, held.node);
                self.nodes.places[held.node].moved = true;
            }
            return null;
        },
        .output => {
            self.issue = null;
            if (held.step) |j| {
                if (self.plan.items[j].kind != .branch) {
                    self.issue = error.MissingLocalBranch;
                    return null;
                }
                self.plan.connect(g, repo, held.node, self.plan.items[j].from, j) catch |err| {
                    self.issue = err;
                };
            } else if (held.target) |target| {
                self.plan.connect(g, repo, held.node, target, null) catch |err| {
                    self.issue = err;
                };
            }
            return null;
        },
        .link => {
            self.notice = false;
            self.issue = null;
            if (held.step) |index| {
                const op = &self.plan.items[index];
                if (op.kind != .branch) {
                    self.plan.addInput(a, g, repo, index, held.node) catch |err| {
                        self.issue = err;
                    };
                } else if (held.kind == .merge) {
                    self.plan.add(a, g, repo, .{ .kind = .merge, .from = held.node, .to = op.from, .name = op.name }) catch |err| {
                        self.issue = err;
                    };
                } else self.issue = error.MissingLocalBranch;
                return held.node;
            }
            const dest = held.target orelse return held.node;
            self.plan.add(a, g, repo, .{ .kind = held.kind, .from = held.node, .to = dest }) catch |err| {
                self.issue = err;
            };
        },
    }
    return held.node;
}

fn tone(c: anytype, lane: usize) ui.Color {
    return @import("graph_view.zig").tint(c, lane);
}

pub fn title(kind: Plan.Kind) []const u8 {
    return switch (kind) {
        .merge => tr("合并", "Merge"),
        .pick => tr("拣选", "Pick"),
        .rebase => tr("变基", "Rebase"),
        .branch => tr("新建分支", "New branch"),
    };
}

pub fn issueText(err: Plan.Error) []const u8 {
    return issueCaption(err).text(@import("../../i18n.zig").language());
}

pub fn issueCaption(err: Plan.Error) @import("../../i18n.zig").Message {
    return switch (err) {
        error.SameCommit => Panel.caption("请选择两个不同的提交", "Choose two different commits"),
        error.PickMerge => Panel.caption("合并提交需要指定主线，请选择普通提交", "Choose a non-merge commit to cherry-pick"),
        error.MissingLocalBranch => Panel.caption("合并和拣选需指向本地分支。变基需从本地分支开始。", "Merge or pick into a local branch. Start a rebase from a local branch."),
        error.AmbiguousBranch => Panel.caption("该节点包含多个本地分支，请先检出要操作的分支", "Check out the intended branch first. Multiple local branches share this tip."),
        error.InvalidGitLog => Panel.caption("分支图已变化，原计划失效", "Graph changed. The old plan is no longer valid."),
        error.DuplicateStep => Panel.caption("此操作已在计划中", "This action is already in the plan"),
        error.PlanFull => Panel.caption("计划已满，最多包含 32 步", "A plan can contain up to 32 steps"),
        error.InvalidBranch => Panel.caption("分支名称无效，请检查空格、斜杠和特殊字符", "Invalid branch name. Check spaces, slashes and special characters."),
        error.ExistingBranch => Panel.caption("此分支已存在或已加入计划", "This branch exists or has already been planned"),
        error.MissingBranchStep => Panel.caption("请先创建合并所需的目标分支", "Create the receiving branch before the merge"),
        error.BranchInUse => Panel.caption("请先移除引用这个分支的步骤", "Remove the dependent steps first"),
        error.DuplicateInput => Panel.caption("此提交已接入合并节点", "This commit is already connected"),
        error.IncompleteMerge => Panel.caption("请接入分支并连接唯一的输出到目标分支", "Connect inputs and link the single output to a target branch"),
        error.OutOfMemory => Panel.caption("内存不足", "Out of memory"),
        error.RebaseAfterEdit => Panel.caption("请将变基放在同一分支的其他操作之前", "Rebase a branch before other operations on that branch"),
    };
}

fn bar(self: *Editor, c: anytype, b: Rect, comptime map: anytype) !void {
    if (b.empty()) return;
    try c.toolbarSurface(b, 3);
    const right = ui.right(b);
    try c.flatTool(rect(right - 28, b.y + 2, 24, 25), map(.graph_fit), .focus, tr("整理节点并适应画布", "Fit and arrange nodes"), false);
    if (b.width > 132) {
        try c.flatTool(rect(right - 54, b.y + 2, 24, 25), map(.graph_in), .plus, tr("放大", "Zoom in"), false);
        try c.center(rect(right - 93, b.y + 2, 39, 25), try c.format("{d}%", .{ui.index(self.scale * 100 + 0.5)}), 11, c.colors().sub);
        try c.flatTool(rect(right - 118, b.y + 2, 24, 25), map(.graph_out), .minimize, tr("缩小", "Zoom out"), false);
    }
}

fn card(self: *Editor, panel: *Panel, c: anytype, g: *const Graph, i: usize, comptime map: anytype) !void {
    const box_ = self.box(g, i);
    if (box_.inset(-7).intersect(c.clip).empty()) return;
    const row = &g.nodes[i];
    const selected = panel.current_node == i;
    const head = g.head == i;
    const hot = if (self.grab) |dragging| dragging.target == i else false;
    const pending = if (self.plan.current()) |edit|
        i == edit.from or i == edit.to or std.mem.findScalar(usize, edit.extra.items, i) != null
    else
        false;
    const color = tone(c, row.lane);
    const id = if (row.refs.len == 0) row.commit.short() else row.refs[0].name;
    const label = if (head) try c.format("HEAD  {s}", .{id}) else id;
    const input = [_]Card.Pin{.{ .label = row.commit.subject, .color = color, .connected = row.parents.len > 0 or hot }};
    const output = [_]Card.Pin{.{ .color = color, .shape = .flow, .connected = row.incoming != null or pending }};
    var node = base(self.scale);
    node.title = label;
    node.inputs = &input;
    node.outputs = &output;
    node.icon = if (row.refs.len == 0) .hash else switch (row.refs[0].kind) {
        .tag => .flag,
        .remote => .server,
        .local, .current => .branch,
    };
    node.accent = if (head) ui.rgb(0x007c66) else if (row.refs.len == 0) ui.rgb(0x42444b) else ui.mix(ui.rgb(0x111318), color, 0.55);
    if (head or hot) node.badge = if (hot) c.colors().gold else color;
    const help = try @import("graph_view.zig").tip(c, g, i);
    const heat = try c.hit(box_, map(.{ .graph_card = i }), help);
    const pin = node.socket(box_, pin_out).?;
    const size = @min(box_.height * 0.6, @max(16, 22 * self.scale));
    _ = try c.protectedHit(rect(pin.x - size * 0.5, pin.y - size * 0.5, size, size), map(.{ .graph_pin = i }), tr("拖到目标节点，将操作加入计划", "Drag to the target node to add a step to the plan"));
    try node.paint(c, box_, .{
        .selected = selected or hot or pending,
        .hover = if (hot) 1 else heat,
        .hot_pin = if (hot) pin_in else node.hitPin(box_, c.controls.pointer),
    });
}

pub fn anchors(self: *const Editor, g: *const Graph, i: usize, port: Card.Port) Point {
    return base(self.scale).anchor(self.box(g, i), port).?;
}

// Preserve the direction of backward links by routing the wire outside
// both sockets. Otherwise the cards themselves hide most of the signal.
pub fn cable(self: *const Editor, c: anytype, from: Point, to: Point, color: ui.Color, heat: f32) !void {
    if (to.x > from.x + 6 * self.scale) return c.cable(from, to, color, heat);
    const pad = @max(14, 23 * self.scale);
    const turn = if (@abs(to.y - from.y) < 66 * self.scale)
        @max(from.y, to.y) + 31 * self.scale
    else if (to.y < from.y) from.y - 56 * self.scale else from.y + 34 * self.scale;
    const a = Point{ .x = from.x + pad, .y = turn };
    const b = Point{ .x = to.x - pad, .y = turn };
    try c.cable(from, a, color, heat);
    try c.cable(a, b, color, heat);
    try c.cable(b, to, color, heat);
}

fn diagram(self: *Editor, panel: *Panel, g: *const Graph, c: anytype, comptime map: anytype) !void {
    const b = self.bounds;
    try Card.grid(c, b, .{ .x = b.x + self.pan.x, .y = b.y + self.pan.y }, 18 * self.scale);
    _ = try c.hit(b, map(.graph_pan), tr("拖动画布平移，滚轮缩放，拖动标题移动节点", "Pan the canvas, scroll to zoom, drag a header to move a node"));
    for (g.links) |edge| {
        if (edge.to >= g.nodes.len) continue;
        const from = self.anchors(g, edge.to, pin_out);
        const to = self.anchors(g, edge.from, pin_in);
        if (@max(from.x, to.x) < b.x - 8 or @min(from.x, to.x) > ui.right(b) + 8 or
            @max(from.y, to.y) < b.y - 8 or @min(from.y, to.y) > ui.bottom(b) + 8) continue;
        const selected = edge.to == panel.current_node or edge.from == panel.current_node;
        try self.cable(c, from, to, tone(c, edge.lane), if (selected) 0.64 else 0.03);
    }
    for (0..self.plan.count) |i| try Nodes.wires(self, c, g, i);
    if (self.grab) |held| {
        if ((held.action == .link or held.action == .output) and held.dragged) {
            const from = if (held.action == .output) Nodes.output(self, held.node) else self.anchors(g, held.node, pin_out);
            const dest = if (held.target) |to| self.anchors(g, to, pin_in) else if (held.step) |j| Nodes.inlet(self, j) else held.pointer;
            try self.cable(c, from, dest, c.colors().gold, 1);
        }
    }
    // Match visual stacking and the input hit order.
    const raised: ?usize = if (self.grab) |held| if (held.action == .move) held.node else null else null;
    var i = g.nodes.len;
    while (i > 0) {
        i -= 1;
        if (i != raised) try self.card(panel, c, g, i, map);
    }
    if (raised) |id| try self.card(panel, c, g, id, map);
    for (0..self.plan.count) |j| try Nodes.paint(self, c, g, j, map);
}

pub fn placeNew(self: *Editor, p: Point) void {
    if (self.scale == 0 or self.plan.count == 0) return;
    const index = self.plan.selected;
    const item = &self.plan.items[index];
    const w = 213 * self.scale;
    const h = self.nodes.worldBox(item, index).height * self.scale;
    const x = std.math.clamp(p.x - self.bounds.x - w * 0.5, 0, @max(0, self.bounds.width - w));
    const y = std.math.clamp(p.y - self.bounds.y - 14 * self.scale, 0, @max(0, self.bounds.height - h - 50));
    self.nodes.places[index] = .{
        .id = item.id,
        .moved = true,
        .height = h / self.scale,
        .position = .{ .x = (x - self.pan.x) / self.scale, .y = (y - self.pan.y) / self.scale },
    };
}

pub fn paint(self: *Editor, panel: *Panel, canvas: anytype, area: Rect, g: *const Graph, comptime map: anytype) !void {
    var storage: [Plan.Queue.capacity]Plan = undefined;
    const actions = try self.plan.inspect(g, panel.status().?, &storage);
    const changed = self.nodes.sync(&self.plan, g, pitch_x, pitch_y);
    const inspector = @import("plan_view.zig");
    const h = @min(area.height, inspector.height(panel, actions, area));
    const body = rect(area.x, area.y, area.width, area.height - h);
    const side = self.palette.width(body);
    const content = rect(area.x + side, area.y, area.width - side, body.height);
    const top: f32 = if (content.height > 66) 30 else 0;
    const view = rect(content.x, content.y + top, content.width, content.height - top);
    self.inspector = rect(area.x, ui.bottom(area) - h, area.width, h);
    self.bounds = view;
    if (!view.empty()) {
        const resized = self.extent.width != content.width or self.extent.height != area.height;
        if (self.scale == 0 or ((resized or (changed and !self.nodes.custom())) and self.grab == null)) {
            self.fitContent(g, self.plan.count > 0);
            self.extent = rect(content.x, content.y, content.width, area.height);
        }
        try self.diagram(panel, g, canvas.clipped(view), map);
    }
    try self.palette.paint(panel, canvas, rect(body.x, body.y, side, body.height), g, map);
    if (top > 0) try self.bar(canvas, rect(content.x, content.y, content.width, top - 1), map);
    if (h > 0) try inspector.paint(panel, canvas.clipped(self.inspector), actions, map);
    if (self.grab) |held| if (held.action == .spawn and held.dragged) try Palette.ghost(canvas, held.pointer, held.kind);
    try self.palette.popup(panel, canvas, area, map);
}
