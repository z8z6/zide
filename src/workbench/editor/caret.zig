//! The document moves immediately. Only the visual insertion mark is eased.
//! Coordinates are logical columns and rows, so scrolling never moves the
//! animation target, and scale changes never introduce a second animation.
const std = @import("std");
const Point = @import("zide_ui").layout.Point;
const Motion = @This();

point: Point = .{ .x = 0, .y = 0 },
target: Point = .{ .x = 0, .y = 0 },
start: Point = .{ .x = 0, .y = 0 },
valid: bool = false,
elapsed: f32 = 0,
duration: f32 = 0,
revision: u64 = 0,

pub fn moving(self: Motion) bool {
    return self.elapsed < self.duration;
}
pub fn advance(self: *Motion, to: Point, revision: u64, dt: f32, direct: bool) void {
    const dx = @abs(to.x - self.point.x);
    const dy = @abs(to.y - self.point.y);
    const typing = self.revision != revision;
    self.revision = revision;
    if (!self.valid or direct or dy > 6 or dx > 90 or (typing and (dx > 4 or dy > 0.01))) {
        self.* = .{ .valid = true, .point = to, .target = to, .start = to, .revision = revision };
        return;
    }
    if (self.target.x != to.x or self.target.y != to.y) {
        self.target = to;
        self.start = self.point;
        self.duration = if (typing) 0.045 else @min(0.128, 0.069 + dy * 0.013 + dx * 0.0013);
        self.elapsed = 0;
    }
    if (!self.moving()) return;
    self.elapsed += std.math.clamp(dt, 0, 0.04);
    if (!self.moving()) {
        self.point = to;
        return;
    }
    const t = self.elapsed / self.duration;
    const remain = (1 - t) * (1 - t) * (1 - t);
    self.point = .{
        .x = to.x + (self.start.x - to.x) * remain,
        .y = to.y + (self.start.y - to.y) * remain,
    };
}
test "caret retargets without a jump, settles exactly and snaps on selection or large jumps" {
    var m: Motion = .{};
    const p = Point{ .x = 4, .y = 2 };
    const q = Point{ .x = 13, .y = 3 };
    m.advance(p, 0, 0.01, false);
    m.advance(q, 0, 0.016, false);
    try std.testing.expect(m.point.x > 4 and m.point.x < 13 and m.point.y > 2 and m.point.y < 3);
    const x = m.point.x;
    m.advance(p, 0, 0, false);
    try std.testing.expectApproxEqAbs(x, m.point.x, 0.0001);
    for (0..9) |_| m.advance(p, 0, 0.016, false);
    try std.testing.expectEqual(p, m.point);
    m.advance(q, 0, 0.01, true);
    try std.testing.expectEqual(q, m.point);
    m.advance(.{ .x = 2, .y = 200 }, 0, 0.01, false);
    try std.testing.expect(!m.moving());
    try std.testing.expectEqual(200, m.point.y);
}
