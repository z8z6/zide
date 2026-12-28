//! A flat UI surface in camera space, rotated around Y then X. The same
//! projection drives pixel placement and pointer hit testing at any DPI.
const std = @import("std");
const layout = @import("layout.zig");
const Point = layout.Point;
const Rect = layout.Rect;
const Projection = @This();
box: Rect,
yaw: f32 = 0,
pitch: f32 = 0,
focal: f32 = 1700,

pub fn project(self: Projection, u: f32, v: f32) Point {
    const x = (u - 0.5) * self.box.width;
    const y = (v - 0.5) * self.box.height;
    const z = x * @sin(self.yaw);
    const w = 1 + (z * @cos(self.pitch) + y * @sin(self.pitch)) / self.distance();
    return .{
        .x = self.box.x + 0.5 * self.box.width + x * @cos(self.yaw) / w,
        .y = self.box.y + 0.5 * self.box.height + (y * @cos(self.pitch) - z * @sin(self.pitch)) / w,
    };
}
pub fn distance(self: Projection) f32 {
    return @max(self.focal, 1, 0.68 * (self.box.width + self.box.height));
}
fn side(a: Point, b: Point, p: Point) f32 {
    return (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x);
}
pub fn contains(self: Projection, p: Point) bool {
    if (self.box.empty()) return false;
    const a = self.project(0, 0);
    const b = self.project(1, 0);
    const c = self.project(1, 1);
    const d = self.project(0, 1);
    return side(a, b, p) >= 0 and side(b, c, p) >= 0 and side(c, d, p) >= 0 and side(d, a, p) >= 0;
}
test "perspective shortens the receding edge and hits the projected sheet" {
    const r = Projection{ .box = .{ .x = 50, .y = 70, .width = 750, .height = 471 }, .yaw = 0.79, .pitch = 0.18, .focal = 1200 };
    try std.testing.expect(r.project(1, 1).y - r.project(1, 0).y < r.project(0, 1).y - r.project(0, 0).y);
    try std.testing.expect(r.contains(r.project(0.25, 0.66)));
    try std.testing.expect(!r.contains(r.project(1.02, 0.6)));
    try std.testing.expect(!r.contains(r.project(0.09, -0.05)));
}
