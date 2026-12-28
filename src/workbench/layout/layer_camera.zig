//! Framing for both the oblique stage and the contact sheet. The camera fits
//! the *projected* corners, since the nearer edge can extend past its box.
const std = @import("std");
const Core = @import("zide_ui");
const Rect = Core.layout.Rect;
const Projection = Core.Projection;
const Camera = @This();

pub const side_angle = 0.89;
pub const limit = 1.23;
pub const Pose = struct {
    transform: Projection,
    focus: f32,
    visible: f32,
};
area: Rect,
count: usize,
position: f32,
angle: f32,
tilt: f32,
cols: usize,
rows: usize,
gap: f32,

fn f(n: usize) f32 {
    return @floatFromInt(n);
}
fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .width = w, .height = h };
}
fn blend(a: f32, b: f32, p: f32) f32 {
    return a + (b - a) * p;
}
fn smooth(v: f32) f32 {
    const x = std.math.clamp(v, 0, 1);
    return x * x * (3 - 2 * x);
}

pub fn init(area: Rect, count: usize, position: f32, angle: f32, ratio: f32) Camera {
    std.debug.assert(count != 0);
    const gap: f32 = @min(25, area.width * 0.028, area.height * 0.03);
    var columns: usize = 1;
    var largest: f32 = -1;
    for (1..count + 1) |i| {
        const rows = (count + i - 1) / i;
        const available = @min((area.width - gap) / f(i) - gap, ((area.height - gap) / f(rows) - gap) * ratio);
        if (available > largest) {
            columns = i;
            largest = available;
        }
    }
    return .{
        .area = area,
        .count = count,
        .position = position,
        .angle = angle,
        .tilt = smooth((@abs(angle) - 0.04) / 0.60),
        .cols = columns,
        .rows = (count + columns - 1) / columns,
        .gap = gap,
    };
}
fn grid(self: Camera, i: usize, ratio: f32) Rect {
    const b = self.area;
    const row = i / self.cols;
    const col = i % self.cols;
    const peers = @min(self.cols, self.count - row * self.cols);
    const cw = (b.width - self.gap) / f(self.cols);
    const ch = (b.height - self.gap) / f(self.rows);
    const width = @max(1, @min(cw - self.gap, (ch - self.gap) * ratio, b.width * 0.88));
    const height = width / ratio;
    return rect(
        b.x + (b.width - width) * 0.5 + cw * (f(col) - f(peers - 1) * 0.5),
        b.y + self.gap * 0.5 + (f(row) + 0.5) * ch - height * 0.5,
        width,
        height,
    );
}
fn bounds(p: Projection) Rect {
    const a = p.project(0, 0);
    const b = p.project(1, 0);
    const c = p.project(0, 1);
    const d = p.project(1, 1);
    const x = @min(a.x, b.x, c.x, d.x);
    const y = @min(a.y, b.y, c.y, d.y);
    return rect(x, y, @max(a.x, b.x, c.x, d.x) - x, @max(a.y, b.y, c.y, d.y) - y);
}

pub fn place(self: Camera, i: usize, ratio: f32) Pose {
    const b = self.area;
    const flat = self.grid(i, ratio);
    const layer = f(i) - self.position;
    const d = @abs(layer);
    const focus = @max(0, 1 - d);
    const panel_height = @max(1, b.height);
    const width = @min(b.width * 0.80, panel_height * ratio * 0.68) / (1 + 0.22 * d);
    var transform = Projection{
        .box = rect(0, 0, width, width / ratio),
        .yaw = std.math.clamp(self.angle * (1 + 0.13 * (1 - focus)), -1.31, 1.31),
        .pitch = 0.108 * @abs(self.angle),
        .focal = b.width * 1.34,
    };
    const projected = bounds(transform);
    const scale = @min(1, panel_height * 0.88 / projected.height, b.width * 0.84 / projected.width);
    transform.box.width *= scale;
    transform.box.height *= scale;
    const edge = bounds(transform);
    // Leave more room on the side that has neighbours when at either end.
    const bias = 0.10 * (@min(self.position, 1) - @min(f(self.count - 1) - self.position, 1));
    const offset = @min(d, 1) * 0.302 + @max(0, d - 1) * 0.115;
    const mid_x = b.x + b.width * (0.5 + bias + if (layer < 0) -offset else offset);
    const mid_y = b.y + panel_height * (0.50 - 0.041 * std.math.clamp(layer, -2.5, 2.5));
    const side_x = mid_x - edge.x - edge.width * 0.5;
    const side_y = mid_y - edge.y - edge.height * 0.5;
    transform.box = rect(
        blend(flat.x, side_x, self.tilt),
        blend(flat.y, side_y, self.tilt),
        blend(flat.width, transform.box.width, self.tilt),
        blend(flat.height, transform.box.height, self.tilt),
    );
    transform.yaw *= self.tilt;
    transform.pitch *= self.tilt;
    return .{
        .transform = transform,
        .focus = focus,
        .visible = 1 - self.tilt * smooth(d - 2.8),
    };
}
test "all focus corners fit the stage from both sides, in compact and panoramic windows" {
    const expect = std.testing.expect;
    for ([_]Rect{ rect(10, 50, 395, 203), rect(220, 90, 930, 532), rect(303, 90, 2240, 640), rect(0, 90, 610, 961) }) |r| {
        for (1..9) |count| for (0..count) |i| {
            for ([_]f32{ -limit, -side_angle, -0.52, -0.34, 0, 0.42, side_angle, limit }) |angle| {
                for ([_]f32{ 0.65, 1.58, 2.33, 3.2 }) |aspect| {
                    const camera = Camera.init(r, count, f(i), angle, aspect);
                    const p = camera.place(i, aspect).transform;
                    const edge = bounds(p);
                    try expect(edge.x >= r.x and edge.y >= r.y);
                    try expect(edge.x + edge.width <= r.x + r.width and edge.y + edge.height <= r.y + r.height);
                    try expect(p.contains(p.project(0.5, 0.5)));
                }
            }
        };
    }
}
test "front view lays every project out in its own non-overlapping cell" {
    for (1..9) |count| {
        const cam = Camera.init(rect(260, 60, 940, 630), count, 0, 0, 1.6);
        for (0..count) |i| {
            const a = cam.place(i, if (i % 2 == 0) 2.4 else 0.85);
            try std.testing.expect(a.visible == 1 and a.transform.yaw == 0);
            for (0..i) |j| {
                const b = cam.place(j, if (j % 2 == 0) 2.4 else 0.85);
                try std.testing.expect(a.transform.box.intersect(b.transform.box).empty());
            }
        }
    }
}
