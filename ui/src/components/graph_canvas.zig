//! Copyable per-view camera. Node positions and row selection belong to the
//! view, while the caller can share one immutable graph between many views.
const std = @import("std");
const ui = @import("controls.zig");
const Point = ui.Point;
const Rect = ui.Rect;
const zero = Point{ .x = 0, .y = 0 };

pub fn GraphCanvas(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        bounds: Rect = .{},
        scale: f32 = 1,
        zoom: f32 = 1,
        pan: Point = zero,
        offsets: [capacity]Point = @splat(zero),
        grab: Point = zero,
        selected: ?usize = null,
        followed: ?usize = null,
        scene: ?u64 = null,

        pub fn reset(self: *Self) void {
            self.* = .{ .bounds = self.bounds, .scene = self.scene };
        }

        pub fn begin(self: *Self, bounds: Rect, scene: u64, fit: f32) void {
            if (self.scene != scene) {
                self.reset();
                self.scene = scene;
            }
            self.bounds = bounds;
            self.scale = @max(0.01, fit) * self.zoom;
        }

        pub fn origin(self: *const Self) Point {
            return .{ .x = ui.cx(self.bounds) + self.pan.x, .y = ui.cy(self.bounds) + self.pan.y };
        }

        pub fn place(self: *const Self, id: usize, world: Rect) Rect {
            const p = self.origin();
            const d = self.offsets[id];
            return ui.rect(p.x + (world.x + d.x) * self.scale, p.y + (world.y + d.y) * self.scale, world.width * self.scale, world.height * self.scale);
        }

        /// Follow a changed selection once. Free panning must still work
        /// while the selection stays in the same block.
        pub fn follow(self: *Self, id: usize, world: Rect) void {
            if (self.followed == id) return;
            self.followed = id;
            const b = self.place(id, world);
            const area = self.bounds.inset(16);
            // Reveal just the clipped portion. Centering a topmost entry
            // wastes half the viewport as soon as a tall graph overflows.
            self.pan.x += reveal(b.x, b.width, area.x, area.width);
            self.pan.y += reveal(b.y, b.height, area.y, area.height);
        }

        fn reveal(at: f32, size: f32, start: f32, extent: f32) f32 {
            if (size > extent) return start - at + (extent - size) * 0.5;
            if (at < start) return start - at;
            return @min(0, start + extent - at - size);
        }

        pub fn magnify(self: *Self, factor: f32, at: Point) void {
            const previous = self.zoom;
            self.zoom = std.math.clamp(self.zoom * factor, 0.32, 2.75);
            const change = self.zoom / previous;
            const x = at.x - ui.cx(self.bounds);
            const y = at.y - ui.cy(self.bounds);
            self.pan = .{ .x = x + (self.pan.x - x) * change, .y = y + (self.pan.y - y) * change };
            self.scale *= change;
        }

        pub fn beginDrag(self: *Self, id: ?usize) void {
            self.grab = if (id) |node| self.offsets[node] else self.pan;
        }

        pub fn drag(self: *Self, id: ?usize, dx: f32, dy: f32) void {
            if (id) |node| {
                self.offsets[node] = .{ .x = self.grab.x + dx / self.scale, .y = self.grab.y + dy / self.scale };
            } else self.pan = .{ .x = self.grab.x + dx, .y = self.grab.y + dy };
        }
    };
}

test "graph camera zoom is cursor anchored, drags are in world units and following does not fight panning" {
    const t = std.testing;
    var view: GraphCanvas(2) = .{};
    const area = ui.rect(14, 10, 520, 420);
    view.begin(area, 7, 0.8);
    const box = ui.rect(50, -125, 90, 60);
    const start = view.place(0, box);
    view.magnify(1.5, .{ .x = start.x, .y = start.y });
    const scaled = view.place(0, box);
    try t.expectApproxEqAbs(start.x, scaled.x, 0.001);
    try t.expectApproxEqAbs(start.y, scaled.y, 0.001);
    view.beginDrag(0);
    view.drag(0, 60, 30);
    try t.expectApproxEqAbs(start.x + 60, view.place(0, box).x, 0.001);
    const far = ui.rect(-5000, 2000, 90, 60);
    view.follow(1, far);
    try t.expect(!view.place(1, far).intersect(area).empty());
    try t.expectApproxEqAbs(area.x + 16, view.place(1, far).x, 0.001);
    try t.expectApproxEqAbs(ui.bottom(area) - 16, ui.bottom(view.place(1, far)), 0.001);
    view.beginDrag(null);
    view.drag(null, 1500, 0);
    view.follow(1, far);
    try t.expect(view.place(1, far).intersect(area).empty());
    view.begin(area, 8, 1);
    try t.expectEqual(zero, view.pan);
    try t.expectEqual(zero, view.offsets[0]);
    try t.expectEqual(@as(f32, 1), view.zoom);
}
