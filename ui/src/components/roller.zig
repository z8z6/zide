//! A quarter-turn of a square prism. Both faces share the same edge, focal
//! length and easing curve. Turning back mid-movement retraces the same arc.
const std = @import("std");
const Rect = @import("../layout.zig").Rect;
const Roller = @This();

pub const Face = struct {
    cosine: f32,
    sine: f32,
    depth: f32,
    pub fn denominator(self: Face, y: f32) f32 {
        return 1 + (y * self.sine + 1 - self.cosine) * self.depth;
    }
    // Compensate for the taller diagonal at 45 degrees. The viewport
    // remains stationary and both sets of controls stay inside the bar.
    pub fn fit(self: Face) f32 {
        return 1 / (self.cosine + @abs(self.sine));
    }
    // y is measured in half heights, relative to the centre of the bar.
    pub fn projectY(self: Face, y: f32) f32 {
        return self.fit() * (y * self.cosine + self.sine) / self.denominator(y);
    }
};
pub const Turns = struct {
    front: Face,
    top: Face,
    seam: f32,
    pub fn at(b: Rect, amount: f32) Turns {
        const angle = amount * (std.math.pi / 2.0);
        const c = if (amount == 1) 0 else @cos(angle);
        const s = if (amount == 1) 1 else @sin(angle);
        const d = b.height * 0.5 / @max(460, b.width * 1.18);
        const front = Face{ .cosine = c, .sine = s, .depth = d };
        const top = Face{ .cosine = s, .sine = -c, .depth = d };
        return .{ .front = front, .top = top, .seam = front.projectY(-1) };
    }
};

progress: f32 = 0,
last: ?f32 = null,
departed: ?f32 = null,
target: bool = false,
pub fn phase(self: Roller) f32 {
    const x = self.progress;
    return x * x * (3 - 2 * x);
}
pub fn moving(self: Roller) bool {
    return self.departed != null or (self.progress > 0 and self.progress < 1) or (self.target and self.progress != 1);
}
pub fn update(self: *Roller, now: f32, hover: bool, pin: bool, reduced: bool) void {
    const dt = std.math.clamp(now - (self.last orelse now), 0, 0.055);
    self.last = now;
    if (hover or pin) {
        self.departed = null;
        self.target = true;
    } else if (self.target) {
        if (self.departed == null) self.departed = now;
        if (reduced or now - self.departed.? >= 0.095) {
            self.departed = null;
            self.target = false;
        }
    }
    if (reduced) {
        self.progress = if (self.target) 1 else 0;
    } else {
        self.progress = std.math.clamp(self.progress + if (self.target) dt / 0.228 else -dt / 0.264, 0, 1);
    }
}
test "prism faces share an edge all the way through a quarter turn" {
    for (0..101) |i| {
        const p = Turns.at(.{ .width = 1360, .height = 44 }, @as(f32, @floatFromInt(i)) / 100);
        try std.testing.expectApproxEqAbs(p.top.projectY(1), p.front.projectY(-1), 0.000001);
        try std.testing.expectApproxEqAbs(p.top.denominator(1), p.front.denominator(-1), 0.000001);
        try std.testing.expect(p.seam >= -1 and p.seam <= 1);
    }
}
test "rapid reentry, a pinned menu and reduced motion" {
    var r: Roller = .{};
    r.update(0, true, false, false);
    for (1..7) |i| r.update(@as(f32, @floatFromInt(i)) * 0.05, true, false, false);
    try std.testing.expectEqual(1, r.phase());
    r.update(0.31, false, false, false);
    r.update(0.36, false, false, false);
    try std.testing.expectEqual(1, r.phase());
    r.update(0.51, false, false, false);
    const halfway = r.phase();
    try std.testing.expect(halfway > 0 and halfway < 1);
    r.update(0.53, true, false, false);
    try std.testing.expect(r.phase() > halfway);
    r.update(0.65, false, true, false);
    r.update(1.0, false, true, false);
    try std.testing.expectEqual(1, r.phase());
    r.update(1.02, false, false, true);
    try std.testing.expectEqual(0, r.phase());
    try std.testing.expect(!r.moving());
    r.update(1.03, true, false, true);
    try std.testing.expectEqual(1, r.phase());
}
