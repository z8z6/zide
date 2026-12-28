//! Movable operation nodes share sockets, materials and hit geometry with
//! dependency-graph cards. Their positions never enter the command plan.
const ui = @import("../controls.zig");
const Card = @import("../graph_node.zig");
const Graph = @import("graph.zig");
const Plan = @import("plan.zig");
const Editor = @import("canvas.zig");
const tr = @import("root.zig").tr;
const Palette = @import("palette.zig");
const Nodes = @This();
const Point = ui.Point;
const Rect = ui.Rect;
const width = 213;
const header = 25;
const padding = 4;
const row = 23;
const Place = struct {
    id: u64 = 0,
    position: Point = .{ .x = 0, .y = 0 },
    height: f32 = 0,
    moved: bool = false,
};
places: [Plan.Queue.capacity]Place = @splat(.{}),

pub fn custom(self: *const Nodes) bool {
    for (self.places) |place| if (place.moved) return true;
    return false;
}

fn height(edit: *const Plan.Edit) f32 {
    const rows: usize = switch (edit.kind) {
        .branch => 2,
        .merge => edit.inputCount() + 1,
        .rebase, .pick => 1,
    };
    return header + 2 * padding + ui.f(rows) * row;
}

/// Two tracks keep new branch outputs to the right of the merging steps.
/// Reordering the execution list does not reset hand-placed cards.
pub fn sync(self: *Nodes, plan: *const Plan.Queue, g: *const Graph, pitch_x: f32, pitch_y: f32) bool {
    var next: Nodes = .{};
    var changed = false;
    var bottom = [_]f32{ 0, 0 };
    const has_op = for (plan.items[0..plan.count]) |*item| {
        if (item.kind != .branch) break true;
    } else false;
    for (plan.items[0..plan.count], 0..) |*edit, i| {
        const h = height(edit);
        const lane: usize = @intFromBool(edit.kind == .branch);
        // Keep data flowing left to right. Position the merge close to
        // its source lanes and reserve the rightmost track for its output.
        const x = pitch_x + 25 + @as(f32, if (lane == 1 and has_op) 285 else 0);
        var mid: f32 = 0;
        if (edit.inputCount() != 0) {
            for (0..edit.inputCount()) |k| mid += ui.f(g.nodes[edit.input(k)].lane) * pitch_y;
            mid /= ui.f(edit.inputCount());
        }
        var y = mid - ui.f(edit.inputCount() -| 1) * row * 0.5;
        if (edit.kind == .branch and has_op) {
            for (plan.items[0..plan.count]) |*link| {
                if (link.kind == .branch or link.inputCount() == 0 or !@import("std").mem.eql(u8, link.name, edit.name)) continue;
                var sum: f32 = 0;
                for (0..link.inputCount()) |k| sum += ui.f(g.nodes[link.input(k)].lane) * pitch_y;
                y = (mid + sum / ui.f(link.inputCount()) - row) * 0.5;
                break;
            }
        }
        const position_ = Point{ .x = x, .y = @max(bottom[lane], y) };
        bottom[lane] = position_.y + h + 46;
        next.places[i] = .{ .id = edit.id, .position = position_, .height = h };
        for (self.places) |old| {
            if (old.id != edit.id) continue;
            if (old.moved) {
                next.places[i].position = old.position;
                next.places[i].moved = true;
            }
            break;
        }
    }
    for (self.places, next.places) |old, new| {
        if (old.id != new.id or old.height != new.height or old.position.y != new.position.y) changed = true;
    }
    self.* = next;
    return changed;
}

pub fn worldBox(self: *const Nodes, edit: *const Plan.Edit, i: usize) Rect {
    const p = self.places[i].position;
    return ui.rect(p.x, p.y, width, height(edit));
}

pub fn position(view: *const Editor, i: usize) Point {
    if (view.grab) |held| if (held.action == .move_step and held.node == i and held.dragged) {
        return .{
            .x = held.before.x + (held.pointer.x - held.origin.x) / view.scale,
            .y = held.before.y + (held.pointer.y - held.origin.y) / view.scale,
        };
    };
    return view.nodes.places[i].position;
}

pub fn box(view: *const Editor, i: usize) Rect {
    const p = position(view, i);
    return ui.rect(view.bounds.x + view.pan.x + p.x * view.scale, view.bounds.y + view.pan.y + p.y * view.scale, width * view.scale, height(&view.plan.items[i]) * view.scale);
}

fn port(view: *const Editor, i: usize, slot: usize, side: Card.Side) Point {
    const b = box(view, i);
    return .{
        .x = if (side == .input) b.x else ui.right(b),
        .y = b.y + (header + padding + (ui.f(slot) + 0.5) * row) * view.scale,
    };
}

pub fn inlet(view: *const Editor, i: usize) Point {
    const item = &view.plan.items[i];
    const slot: usize = switch (item.kind) {
        .branch => 1,
        .merge => item.inputCount(),
        .pick, .rebase => 0,
    };
    return port(view, i, slot, .input);
}

pub fn output(view: *const Editor, i: usize) Point {
    return port(view, i, 0, .output);
}

pub fn wires(view: *const Editor, c: anytype, g: *const Graph, i: usize) !void {
    const edit = &view.plan.items[i];
    const selected = view.plan.selected == i;
    const tint = Palette.tint(c, edit.kind);
    for (0..edit.inputCount()) |k| {
        const source = edit.input(k);
        const color = if (edit.kind == .branch) tint else @import("graph_view.zig").tint(c, g.nodes[source].lane);
        const from = view.anchors(g, source, .{ .side = .output, .index = 0 });
        try view.cable(c, from, port(view, i, k, .input), color, if (selected) 0.98 else 0.44);
    }
    if (edit.kind != .branch and edit.to != Plan.none) {
        const dest = if (edit.name.len == 0)
            view.anchors(g, edit.to, .{ .side = .input, .index = 0 })
        else
            inlet(view, view.plan.branchIndex(edit.name).?);
        try view.cable(c, output(view, i), dest, tint, if (selected) 1 else 0.62);
    }
}

pub fn name(node: *const Graph.Node) []const u8 {
    return if (node.refs.len != 0) node.refs[0].name else node.commit.short();
}

fn branchConnected(view: *const Editor, label: []const u8) bool {
    for (view.plan.items[0..view.plan.count]) |*item| {
        if (item.kind != .branch and @import("std").mem.eql(u8, label, item.name)) return true;
    }
    return false;
}

pub fn paint(view: *const Editor, c: anytype, g: *const Graph, i: usize, comptime map: anytype) !void {
    const b = box(view, i);
    if (b.inset(-8).intersect(c.clip).empty()) return;
    const edit = &view.plan.items[i];
    const operation = edit.kind != .branch;
    const n = edit.inputCount();
    const hot = if (view.grab) |drag| drag.step == i else false;
    const p = c.colors();
    const inputs = try c.scratch.alloc(Card.Pin, switch (edit.kind) {
        .branch, .merge => n + 1,
        .pick, .rebase => 1,
    });
    for (inputs[0..n], 0..) |*pin, k| {
        const node = &g.nodes[edit.input(k)];
        pin.* = .{
            .label = if (operation) name(node) else try c.format("{s}  {s}", .{ tr("起点", "From"), node.commit.short() }),
            .color = if (operation) @import("graph_view.zig").tint(c, node.lane) else p.aqua,
            .connected = true,
        };
    }
    if (inputs.len > n) inputs[n] = .{
        .label = switch (edit.kind) {
            .branch => tr("接收结果", "Receive result"),
            .merge => tr("接入分支", "Add input"),
            .pick => tr("提交", "Commit"),
            .rebase => tr("本地分支", "Branch"),
        },
        .color = if (operation) Palette.tint(c, edit.kind) else p.gold,
        .shape = if (operation) .value else .square,
        .connected = hot or (!operation and branchConnected(view, edit.name)),
    };
    const outputs = [_]Card.Pin{.{
        .label = if (edit.to == Plan.none) (if (edit.kind == .rebase) tr("新基点", "Base") else tr("目标分支", "Target")) else if (edit.name.len > 0) edit.name else name(&g.nodes[edit.to]),
        .shape = .flow,
        .color = Palette.tint(c, edit.kind),
        .connected = edit.to != Plan.none,
    }};
    const card = Card{
        .header_height = header,
        .row_height = row,
        .padding = padding,
        .scale = view.scale,
        .title = switch (edit.kind) {
            .merge => try c.format("{s}   ·   {d}", .{ Editor.title(.merge), n }),
            .branch => edit.name,
            else => Editor.title(edit.kind),
        },
        .accent = ui.rgb(switch (edit.kind) {
            .merge => 0x9a510f,
            .branch => 0x00695e,
            .pick => 0x275786,
            .rebase => 0x6b4487,
        }),
        .icon = Palette.glyph(edit.kind),
        .badge = Palette.tint(c, edit.kind),
        .inputs = inputs,
        .outputs = if (operation) &outputs else &.{},
    };
    const help = Palette.help(edit.kind);
    const hover = try c.hit(b, map(.{ .step_card = i }), help);
    const size = @max(12, @min(row * view.scale, 21 * view.scale));
    if (operation) {
        const socket = card.socket(b, .{ .side = .output, .index = 0 }).?;
        _ = try c.protectedHit(ui.rect(socket.x - size / 2, socket.y - size / 2, size, size), map(.{ .step_output = i }), if (edit.kind == .rebase) tr("拖到新的基点提交", "Drag onto the new base commit") else tr("拖到本地分支或计划中的新分支", "Drag onto a local or planned branch"));
        for (0..n) |k| {
            const input = card.socket(b, .{ .side = .input, .index = k }).?;
            _ = try c.protectedHit(ui.rect(input.x - size / 2, input.y - size / 2, size, size), map(.{ .disconnect = .{ .step = i, .input = k } }), tr("移除此输入", "Disconnect input"));
        }
    }
    try card.paint(c, b, .{ .selected = view.plan.selected == i or hot, .hover = if (hot) 1 else hover, .hot_pin = card.hitPin(b, c.controls.pointer) });
}
