//! Bounded presentation and process counters. No process API or renderer
//! dependency. Use one FrameHistory per viewport, one process history per app.
const std = @import("std");

pub fn History(comptime T: type, comptime n: usize) type {
    return struct {
        pub const capacity = n;
        const Self = @This();
        items: [n]T = @splat(.{}),
        next: usize = 0,
        len: usize = 0,
        pub fn push(self: *Self, point: T) void {
            self.items[self.next] = point;
            self.next = (self.next + 1) % n;
            self.len = @min(n, self.len + 1);
        }
        pub fn at(self: *const Self, i: usize) T {
            std.debug.assert(i < self.len);
            return self.items[(self.next + n - self.len + i) % n];
        }
        pub fn latest(self: *const Self) T {
            return if (self.len > 0) self.at(self.len - 1) else .{};
        }
    };
}
pub const Process = struct {
    time_ms: u64 = 0,
    cpu_percent: ?f32 = null,
    working_set: ?usize = null,
    peak_working_set: ?usize = null,
    private_commit: ?usize = null,
};
pub const ProcessHistory = History(Process, 120);
pub const Frame = struct {
    interval_ms: f32 = 0,
    ui_ms: f32 = 0,
    gpu_ms: ?f32 = null,
    calls: usize = 0,
    commands: usize = 0,
    instances: usize = 0,
};
pub const Summary = struct {
    fps: f32 = 0,
    frame_ms: f32 = 0,
    ui_ms: f32 = 0,
    gpu_ms: ?f32 = null,
    p95_ms: f32 = 0,
    samples: usize = 0,
};
pub const FrameHistory = struct {
    const Samples = History(Frame, 240);
    samples: Samples = .{},
    last_ns: ?u64 = null,
    pub fn breakInterval(self: *FrameHistory) void {
        self.last_ns = null;
    }
    pub fn presented(self: *FrameHistory, time_ns: u64, sample: Frame, previous_gpu_ms: ?f32) void {
        const prior = self.last_ns;
        self.last_ns = time_ns;
        if (prior == null or time_ns <= prior.?) return;
        const elapsed = time_ns - prior.?;
        if (self.samples.len > 0) self.samples.items[(self.samples.next + Samples.capacity - 1) % Samples.capacity].gpu_ms = previous_gpu_ms;
        var point = sample;
        point.interval_ms = @as(f32, @floatFromInt(elapsed)) / 1_000_000;
        self.samples.push(point);
    }
    /// FPS is the number of successful frame intervals divided by their
    /// elapsed time. Never average instantaneous reciprocals.
    pub fn summary(self: *const FrameHistory) Summary {
        if (self.last_ns == null or self.samples.len == 0) return .{};
        var total: f32 = 0;
        var cpu: f32 = 0;
        var measured: f32 = 0;
        var gpu_count: usize = 0;
        var durations: [Samples.capacity]f32 = undefined;
        var count: usize = 0;
        while (count < self.samples.len and total < 1000) : (count += 1) {
            const frame = self.samples.at(self.samples.len - 1 - count);
            total += frame.interval_ms;
            cpu += frame.ui_ms;
            if (frame.gpu_ms) |ms| {
                measured += ms;
                gpu_count += 1;
            }
            durations[count] = frame.interval_ms;
        }
        const n: f32 = @floatFromInt(count);
        std.mem.sort(f32, durations[0..count], {}, std.sort.asc(f32));
        return .{ .fps = n * 1000 / total, .frame_ms = total / n, .p95_ms = durations[(count * 95 + 99) / 100 - 1], .samples = count, .ui_ms = cpu / n, .gpu_ms = if (gpu_count == 0) null else measured / @as(f32, @floatFromInt(gpu_count)) };
    }
};
test "present intervals are averaged by elapsed time, and GPU timings lag one submit" {
    var stats: FrameHistory = .{};
    stats.presented(0, .{}, null);
    stats.presented(10_000_000, .{ .ui_ms = 1 }, 0.3);
    try std.testing.expectEqual(null, stats.summary().gpu_ms);
    stats.presented(40_000_000, .{ .ui_ms = 3 }, 1.25);
    const s = stats.summary();
    try std.testing.expectEqual(50, s.fps);
    try std.testing.expectEqual(20, s.frame_ms);
    try std.testing.expectEqual(30, s.p95_ms);
    try std.testing.expectEqual(2, s.ui_ms);
    try std.testing.expectEqual(1.25, s.gpu_ms.?);
    stats.breakInterval();
    stats.presented(4_000_000_000, .{}, null);
    try std.testing.expectEqual(2, stats.samples.len);
    for (1..301) |i| stats.presented(4_000_000_000 + i * 20_000_000, .{ .commands = i }, null);
    try std.testing.expectEqual(240, stats.samples.len);
    try std.testing.expectEqual(61, stats.samples.at(0).commands);
    try std.testing.expectEqual(300, stats.samples.latest().commands);
    try std.testing.expectEqual(50, stats.summary().samples);
}
test "short frame intervals keep their actual rate above a display refresh" {
    var stats: FrameHistory = .{};
    for (0..501) |i| stats.presented(i * 1_250_000, .{}, null);
    const sample = stats.summary();
    try std.testing.expectEqual(240, sample.samples);
    try std.testing.expectEqual(800, sample.fps);
    try std.testing.expectEqual(1.25, sample.frame_ms);
    try std.testing.expectEqual(1.25, sample.p95_ms);
}
test "process ring stays ordered and preserves unavailable counters" {
    var h: ProcessHistory = .{};
    for (0..225) |i| h.push(.{ .working_set = i });
    try std.testing.expectEqual(120, h.len);
    try std.testing.expectEqual(105, h.at(0).working_set.?);
    try std.testing.expectEqual(224, h.latest().working_set.?);
    try std.testing.expectEqual(null, h.latest().private_commit);
}
