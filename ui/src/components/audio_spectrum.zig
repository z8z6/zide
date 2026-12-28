//! A passive spectrum display. The host supplies normalized, low-to-high
//! frequency levels and uses the return from update() to schedule a repaint.
const std = @import("std");
const ui = @import("controls.zig");
const Spectrum = @This();

levels: [64]f32 = @splat(0),
average: [64]f32 = @splat(0),
count: usize = 0,
phase: f32 = 0,
last_ms: u64 = 0,

/// Input is borrowed for this call only. Null or empty input fades the display
/// away. Reduced motion skips the transition and samples at most four times/s.
pub fn update(self: *Spectrum, now_ms: u64, reduced: bool, input: ?[]const f32) bool {
    const bands = input orelse &.{};
    const active = bands.len != 0;
    if (!active and self.phase == 0) return false;
    const target: f32 = if (active) 1 else 0;
    const elapsed = now_ms -| self.last_ms;
    if (reduced and self.phase == target and elapsed < 250) return false;
    if (!reduced and self.phase > 0 and elapsed < 12) return false;
    self.last_ms = now_ms;
    const dt = if (self.phase == 0) 16 else ui.f(@min(250, elapsed));
    const previous = self.phase;
    self.phase = if (reduced) target else std.math.clamp(previous + (if (active) dt else -dt) / 180, 0, 1);
    if (!active) {
        if (self.phase == 0) self.count = 0;
        return true;
    }

    const count = @min(bands.len, self.levels.len);
    var changed = self.count != count or self.phase != previous;
    const snap = reduced or self.count != count or elapsed > 250;
    self.count = count;
    // Follow a separate local average per band. Brief attacks stand out even
    // in compressed mixes, without making quiet treble follow a bass drum.
    const memory = @exp2(-dt / 180);
    const attack = @exp2(-dt / 8);
    const release = @exp2(-dt / 44);
    for (self.levels[0..count], 0..) |*value, i| {
        const peak = maximum(bands, i, count);
        const delta = if (snap) 0 else peak - self.average[i];
        self.average[i] = peak - delta * memory;
        // Do not magnify small fluctuations or change the steady-state gain.
        const accent = 0.95 * @max(0, delta - 0.03) + 0.60 * @min(0, delta + 0.03);
        const goal = std.math.clamp(peak + accent, 0, 1);
        const decay = if (goal > value.*) attack else release;
        const level = if (snap or @abs(goal - value.*) < 0.002) goal else goal + (value.* - goal) * decay;
        changed = changed or level != value.*;
        value.* = level;
    }
    return changed;
}

fn maximum(bands: []const f32, i: usize, count: usize) f32 {
    var result: f32 = 0;
    for (bands[i * bands.len / count .. (i + 1) * bands.len / count]) |v| {
        if (std.math.isFinite(v)) result = @max(result, v);
    }
    return @min(1, result);
}

pub fn opacity(self: *const Spectrum) f32 {
    return ui.ease(self.phase);
}

pub fn paint(self: *const Spectrum, canvas: anytype, bounds: ui.Rect) !void {
    if (self.count == 0 or bounds.empty()) return;
    const c = canvas.clipped(bounds);
    if (c.clip.empty()) return;
    const n = std.math.clamp(ui.index(bounds.width / 5), 1, 144);
    const step = bounds.width / ui.f(n);
    const width = @min(step, @max(1, @round(@min(3.25, step * 0.55) * c.scale)) / c.scale);
    const base = @min(bounds.height, @max(2, width));
    // Levels and opacity change independently of the common baseline.
    const baseline = ui.bottom(bounds);
    // Keep the colour tied to frequency, so a beat changes only the height.
    const gold = c.tone(0xffce5c, 0xb36f04);
    const orange = c.tone(0xff903d, 0xd65513);
    const coral = c.tone(0xff6261, 0xcb3340);
    const fade = self.opacity();
    for (0..n) |i| {
        const t = ui.f(i) / ui.f(@max(1, n - 1));
        const level = if (n <= self.count)
            maximum(self.levels[0..self.count], i, n)
        else blk: {
            const p = t * ui.f(self.count - 1);
            const a = ui.index(p);
            const b = @min(a + 1, self.count - 1);
            break :blk self.levels[a] + (self.levels[b] - self.levels[a]) * (p - ui.f(a));
        };
        const h = base + (bounds.height - base) * level * fade;
        const x = bounds.x + (ui.f(i) + 0.5) * step - width * 0.5;
        const left = std.math.clamp(@round(x * c.scale) / c.scale, bounds.x, @max(bounds.x, ui.right(bounds) - width));
        const tint = if (t < 0.5) ui.mix(gold, orange, 2 * t) else ui.mix(orange, coral, 2 * t - 1);
        try c.fill(ui.rect(left, baseline - h, width, h), ui.alpha(tint, fade * (0.52 + 0.48 * level)), width * 0.5);
    }
}

test "spectrum transitions are reversible, damped and quiet at rest" {
    const t = std.testing;
    var display: Spectrum = .{};
    try t.expect(!display.update(0, false, null));
    try t.expect(display.update(10_000, false, &.{ 0, 1 }));
    try t.expect(display.opacity() > 0 and display.opacity() < 1);
    try t.expect(display.update(10_200, false, &.{ 1, 0 }));
    try t.expectEqual(1, display.opacity());
    try t.expect(display.levels[0] > 1 - display.levels[1] and display.levels[1] > 0);
    try t.expect(display.update(10_270, false, null));
    const fading = display.opacity();
    try t.expect(fading > 0 and fading < 1);
    try t.expect(display.update(10_310, false, &.{ 0.25, 1 }));
    try t.expect(display.opacity() > fading);
    try t.expect(display.update(10_600, false, &.{}));
    try t.expectEqual(0, display.opacity());
    try t.expect(!display.update(10_800, false, null));
    try t.expect(display.update(10_810, true, &.{1}));
    try t.expectEqual(1, display.opacity());
    try t.expect(!display.update(10_850, true, &.{0}));
    try t.expect(display.update(11_060, true, &.{0}));
    try t.expect(display.update(11_060, true, null));
    try t.expectEqual(0, display.opacity());
}

test "spectrum preserves peaks in compact views and registers no controls" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { unused });
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var list = @import("../draw_list.zig").List{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    var display: Spectrum = .{};
    var input: [128]f32 = @splat(0);
    input[0] = std.math.nan(f32);
    input[1] = -5;
    input[127] = 2;
    _ = display.update(0, true, &input);
    input[127] = 0;
    try t.expectEqual(0, display.levels[0]);
    for (std.meta.tags(@import("../theme.zig").Theme)) |theme| {
        list.theme = theme;
        for ([_]f32{ 0.5, 5, 75, 166, 380, 910 }) |width| {
            list.clear();
            const r = ui.rect(17, 10, width, 24);
            const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = t.allocator, .clip = r, .scale = 1.25, .time = 0 };
            try display.paint(c, r);
            try t.expect(list.commands.items.len > 0 and list.commands.items.len <= 144);
            for (list.commands.items) |cmd| {
                try t.expect(cmd.paint == .rectangle);
                const color = cmd.paint.rectangle.color;
                try t.expect(color[0] > color[1] and color[0] > color[2]);
                try t.expect(cmd.bounds.x >= r.x and ui.right(cmd.bounds) <= ui.right(r));
                try t.expect(cmd.bounds.y >= r.y);
                try t.expectApproxEqAbs(ui.bottom(r), ui.bottom(cmd.bounds), 0.0001);
            }
            try t.expectEqual(r.height, list.commands.items[list.commands.items.len - 1].bounds.height);
            if (list.commands.items.len > 1) {
                const first = list.commands.items[0];
                const last = list.commands.items[list.commands.items.len - 1];
                try t.expect(first.bounds.y > last.bounds.y);
                try t.expect(first.paint.rectangle.color[1] > last.paint.rectangle.color[1]);
            }
            try t.expectEqual(0, controls.hits.items.len);
        }
    }
}

test "a beat rises in one sample, releases before the next and leaves steady bands alone" {
    const t = std.testing;
    var display = Spectrum{};
    for (0..12) |i| _ = display.update(i * 20, false, &.{ 0.40, 0.35, 0 });
    try t.expectEqual(1, display.opacity());
    try t.expect(display.update(240, false, &.{ 0.70, 0.35, 0 }));
    const crest = display.levels[0];
    try t.expect(crest > 0.84 and crest <= 1);
    for (13..19) |i| {
        const previous = display.levels[0];
        _ = display.update(i * 20, false, &.{ 0.28, 0.35, 0 });
        try t.expect(display.levels[0] < previous);
        try t.expectEqual(@as(f32, 0.35), display.levels[1]);
        try t.expectEqual(0, display.levels[2]);
    }
    try t.expect(crest - display.levels[0] > 0.50);
    _ = display.update(380, false, &.{ 0.70, 0.35, 0 });
    try t.expect(display.levels[0] > 0.84);
    for (20..110) |i| _ = display.update(i * 20, false, &.{ 0.7, 0.35, 0 });
    try t.expectApproxEqAbs(@as(f32, 0.70), display.levels[0], 0.002);
    _ = display.update(2500, true, &.{ 0.1, 0.6, 0 });
    try t.expectEqual(@as(f32, 0.1), display.levels[0]);
    try t.expectEqual(@as(f32, 0.6), display.levels[1]);
}
