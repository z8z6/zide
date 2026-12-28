//! Short-time power spectrum of a stereo render mix. Only the current
//! analysis window is retained. No allocations are made on the audio path.
const std = @import("std");
const Complex = std.math.Complex(f32);
const Analyzer = @This();
const size = 2048;
const half = size / 2;
const zero = Complex.init(0, 0);
const band_count = 48;
pub const Levels = [band_count]f32;

window: [size]Complex = @splat(zero),
roots: [half]Complex = undefined,
edges: [band_count + 1]usize = undefined,
first_peak: usize,
last_peak: usize,
cursor: usize = 0,
filled: usize = 0,
stride: u32,
partial: Complex = zero,
pending: u32 = 0,
reference: f32 = 0,
gate: Gate = .{},

fn f(v: anytype) f32 {
    return @floatFromInt(v);
}

/// Average high-rate frames before the transform so a 96/192 kHz mixer
/// retains the same bass resolution as its 48 kHz counterpart.
pub fn init(rate: u32) Analyzer {
    const stride = @max(1, (rate + 24_000) / 48_000);
    const hz = f(rate) / f(stride * size);
    var self = Analyzer{
        .stride = stride,
        .first_peak = @max(3, @as(usize, @intFromFloat(@ceil(85 / hz)))),
        .last_peak = @min(half - 3, @as(usize, @intFromFloat(5600 / hz))),
    };
    for (&self.roots, 0..) |*root, i| {
        const angle = -2 * std.math.pi * f(i) / size;
        root.* = .init(@cos(angle), @sin(angle));
    }
    // Nearly linear below 300 Hz, then logarithmically spaced up to 16 kHz.
    for (&self.edges, 0..) |*edge, i| {
        const limit = 30 + 360 * (@exp2(5.5 * f(i) / band_count) - 1);
        edge.* = @min(half, @as(usize, @intFromFloat(@ceil(limit / hz))));
    }
    return self;
}

pub fn resetWindow(self: *Analyzer) void {
    @memset(self.window[0..self.filled], zero);
    self.cursor = 0;
    self.filled = 0;
    self.partial = zero;
    self.pending = 0;
}

pub fn sample(self: *Analyzer, left: f32, right: f32) void {
    var z = Complex.init(left, right);
    if (self.stride > 1) {
        self.partial = self.partial.add(z);
        self.pending += 1;
        if (self.pending < self.stride) return;
        z = .init(self.partial.re / f(self.stride), self.partial.im / f(self.stride));
        self.partial = zero;
        self.pending = 0;
    }
    self.window[self.cursor] = z;
    self.cursor = (self.cursor + 1) % size;
    self.filled = @min(size, self.filled + 1);
}

fn powers(self: *const Analyzer, bins: *[half]f32) void {
    var fft: [size]Complex = undefined;
    for (0..size) |i| {
        // Hann window, in the bit-reversed order needed by the radix-2 FFT.
        const cosine = self.roots[i % half].re;
        const gain = 0.5 + (if (i < half) -cosine else cosine) * 0.5;
        const z = self.window[(self.cursor + i) % size];
        const dest = @bitReverse(@as(u11, @intCast(i)));
        fft[dest] = .init(z.re * gain, z.im * gain);
    }
    var width: usize = 2;
    while (width <= size) : (width *= 2) {
        const step = size / width;
        var start: usize = 0;
        while (start < size) : (start += width) {
            for (0..width / 2) |j| {
                const a = fft[start + j];
                const b = fft[start + j + width / 2].mul(self.roots[j * step]);
                fft[start + j] = a.add(b);
                fft[start + j + width / 2] = a.sub(b);
            }
        }
    }
    // The real and imaginary parts carry separate channels. Adding the
    // mirror-bin powers cancels cross terms, including for anti-phase stereo.
    bins[0] = 0;
    for (1..half) |k| {
        bins[k] = (fft[k].squaredMagnitude() + fft[size - k].squaredMagnitude()) / (size * size * 0.375);
    }
}

/// A musical frame needs distinct spectral peaks above the local floor.
/// Broadband hiss and low mains rumble alone should not replace the graphs.
fn tonal(self: *const Analyzer, bins: *const [half]f32, total: f32) bool {
    var peaks: f32 = 0;
    for (self.first_peak..self.last_peak) |i| {
        const p = bins[i];
        if (p < total * 0.004 or p < bins[i - 1] or p <= bins[i + 1]) continue;
        const floor = (bins[i - 3] + bins[i - 2] + bins[i + 2] + bins[i + 3]) * 0.25;
        if (p > 5 * floor) peaks += p;
    }
    return peaks > 0.062 * total;
}

/// Call once per visual frame after draining the available packets. An
/// incomplete window represents silence, including a stopped render engine.
pub fn analyze(self: *Analyzer, now_ms: u64) ?Levels {
    var energy: Levels = @splat(0);
    var music = false;
    if (self.filled == size) {
        var bins: [half]f32 = undefined;
        self.powers(&bins);
        var total: f32 = 0;
        for (&energy, 0..) |*band, i| {
            for (bins[self.edges[i]..self.edges[i + 1]]) |p| band.* += p;
            total += band.*;
        }
        if (total > 0.0000005) music = self.tonal(&bins, total);
    }
    // Follow the loudest band slowly between transients so both overall
    // volume changes and the relative frequency balance remain visible.
    const elapsed = @min(1000, now_ms -| self.gate.last_ms);
    const decay_ms: f32 = if (self.gate.active) 640 else 200;
    self.reference = @max(0.000005, self.reference * @exp2(-f(elapsed) / decay_ms));
    for (energy) |p| self.reference = @max(self.reference, p);
    if (!self.gate.update(now_ms, music)) return null;
    for (&energy) |*p| {
        p.* = if (p.* < self.reference / 4096) 0 else 1 + @log2(p.* / self.reference) / 12;
    }
    return energy;
}

const Gate = struct {
    last_ms: u64 = 0,
    last_music: u64 = 0,
    credit: u64 = 0,
    active: bool = false,

    fn update(self: *Gate, now_ms: u64, music: bool) bool {
        const dt = now_ms -| self.last_ms;
        self.last_ms = now_ms;
        if (now_ms -| self.last_music >= 900) {
            self.credit = 0;
            self.active = false;
        }
        if (music) {
            self.last_music = now_ms;
            self.credit = @min(950, self.credit + @min(60, dt));
            if (self.credit == 950) self.active = true;
        } else {
            self.credit -|= 2 *| dt;
        }
        return self.active;
    }
};

fn tone(self: *Analyzer, rate: u32, frequency: f32, amplitude: f32) void {
    for (0..size * self.stride) |i| {
        const value = amplitude * @sin(2 * std.math.pi * frequency * f(i) / f(rate));
        self.sample(value, -value);
    }
}

fn strongest(levels: Levels) usize {
    var best: usize = 0;
    for (levels, 0..) |level, i| {
        if (level > levels[best]) best = i;
    }
    return best;
}

test "short notifications do not enter, persistent tone enters, gaps hold briefly and a pause exits" {
    const t = std.testing;
    var a = init(48_000);
    tone(&a, 48_000, 440, 0.2);
    for (1..12) |i| try t.expect(a.analyze(i * 32) == null);
    a.resetWindow();
    for (12..24) |i| try t.expect(a.analyze(i * 32) == null);
    tone(&a, 48_000, 440, 0.2);
    for (24..51) |i| try t.expect(a.analyze(i * 32) == null);
    for (51..56) |i| _ = a.analyze(i * 32);
    try t.expect(a.gate.active);
    a.resetWindow();
    const silent = a.analyze(1900).?;
    for (silent) |v| try t.expectEqual(0, v);
    try t.expect(a.analyze(2680) == null);
}

test "opposite-phase stereo peaks survive, track frequency and respond to an amplitude drop" {
    const t = std.testing;
    for ([_]u32{ 44_100, 48_000, 96_000, 192_000 }) |rate| {
        var a = init(rate);
        tone(&a, rate, 220, 0.4);
        for (1..32) |i| _ = a.analyze(i * 35);
        const bass = a.analyze(1120).?;
        const i = strongest(bass);
        try t.expect(i < 8 and bass[i] > 0.95);
        tone(&a, rate, 220, 0.04);
        const quiet = a.analyze(1155).?;
        try t.expect(quiet[i] < bass[i] - 0.4 and quiet[i] > 0.1);
        tone(&a, rate, 3200, 0.4);
        const high = a.analyze(1190).?;
        try t.expect(strongest(high) > 25 and high[i] < 0.05);
    }
}

test "quiet background, mains hum and broadband noise do not enable the strip" {
    const t = std.testing;
    var a = init(48_000);
    tone(&a, 48_000, 440, 0.0001);
    for (1..42) |i| try t.expect(a.analyze(i * 32) == null);
    tone(&a, 48_000, 60, 0.1);
    for (42..84) |i| try t.expect(a.analyze(i * 32) == null);
    var prng = std.Random.DefaultPrng.init(3207);
    const random = prng.random();
    for (84..171) |i| {
        for (0..size) |_| a.sample(random.float(f32) - 0.5, random.float(f32) - 0.5);
        try t.expect(a.analyze(i * 32) == null);
    }
}
