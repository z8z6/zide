//! The status bar stays live while the detachable panel can hold an immutable
//! snapshot for inspection. Frame counters are strictly for the main presenter.
const translate = @import("../messages.zig").tr;
const shared = @import("../i18n.zig").shared;
const std = @import("std");
const Win = @import("win");
const metrics = @import("../metrics.zig");
const Memory = @import("../memory.zig");
const MemoryTable = @import("memory_table.zig");
const ui = @import("controls.zig");
const Monitor = @This();
const Rect = ui.Rect;
const Color = ui.Color;
const rect = ui.rect;
const f = ui.f;
const right = ui.right;
const bottom = ui.bottom;
pub const Page = enum { overview, memory };
const Data = struct {
    memory: ?Memory.Snapshot = null,
    frames: metrics.FrameHistory = .{},
    process: metrics.ProcessHistory = .{},
    summary: metrics.Summary = .{},
    windows: usize = 1,
    resolution: [2]u32 = .{ 0, 0 },
    present_mode: []const u8 = "—",
};
live: Data = .{},
held: ?Data = null,
memory_source: ?*Memory = null,
page: Page = .overview,
spectrum: @import("audio_spectrum.zig") = .{},
next_summary: u64 = 0,
next_process: u64 = 0,
scroll: usize = 0,
gpu_available: bool = false,
gpu_name: []const u8 = "",

pub fn pause(self: *Monitor) void {
    if (self.held != null) self.held = null else self.held = self.live;
}
pub fn clear(self: *Monitor) void {
    self.live = .{
        .windows = self.live.windows,
        .resolution = self.live.resolution,
        .present_mode = self.live.present_mode,
    };
    self.held = null;
    if (self.memory_source) |source| {
        source.resetStats();
        self.live.memory = source.snapshot();
    }
    self.next_process = 0;
    self.next_summary = 0;
}

pub fn selectPage(self: *Monitor, page: Page) void {
    if (self.page == page) return;
    self.page = page;
    self.scroll = 0;
    if (self.memory_source) |source| self.live.memory = source.snapshot();
}
/// Native adapter. A different host can push its own metrics.Process
/// samples to live.process and call summarize() on its own clock.
pub fn update(self: *Monitor, now_ms: u64, windows: usize, usage: *Win.ProcessUsage) bool {
    if (now_ms >= self.next_process) {
        self.next_process = now_ms + 500;
        if (self.memory_source) |source| self.live.memory = source.snapshot();
        const counters = Win.ProcessUsage.memory();
        self.live.process.push(.{
            .time_ms = now_ms,
            .cpu_percent = usage.cpu(now_ms),
            .working_set = if (counters) |m| m.working_set else null,
            .peak_working_set = if (counters) |m| m.peak_working_set else null,
            .private_commit = if (counters) |m| m.private_commit else null,
        });
    }
    return self.summarize(now_ms, windows);
}

pub fn summarize(self: *Monitor, now_ms: u64, windows: usize) bool {
    self.live.windows = windows;
    if (now_ms < self.next_summary) return false;
    self.next_summary = now_ms + 250;
    self.live.summary = self.live.frames.summary();
    return true;
}
pub fn present(self: *Monitor, time_ns: u64, ui_ns: u64, renderer: anytype, commands: usize, width: u32, height: u32) void {
    const stats = renderer.stats;
    self.live.present_mode = renderer.presenter.swapchain.modeName();
    self.live.resolution = .{ width, height };
    self.live.frames.presented(time_ns, .{
        .ui_ms = f(ui_ns) / 1_000_000,
        .commands = commands,
        .calls = stats.draw_calls,
        .instances = stats.quads,
    }, stats.previous_gpu_ms);
}
fn mib(bytes: usize) f32 {
    return f(bytes) / 1048576;
}
fn memoryValue(c: anytype, bytes: ?usize) ![]const u8 {
    return if (bytes) |v| try c.format("{d:.1} MiB", .{mib(v)}) else "—";
}
fn fpsText(c: anytype, s: metrics.Summary) ![]const u8 {
    return if (s.samples == 0) "— FPS" else try c.format("{d:.0} FPS", .{s.fps});
}
fn alignRight(c: anytype, r: Rect, s: []const u8, color: Color) !void {
    try c.text(r, .{ .value = s, .color = color, .right = true, .size = 11.9, .face = .code });
}
const StatusItem = @import("status_bar.zig").Item;
/// The compact representation always reads live samples, even when the
/// full inspector has been paused to examine an earlier frame.
pub fn statusItem(self: *const Monitor, c: anytype, fallback: StatusItem) !StatusItem {
    const mem = self.live.process.latest();
    var item = fallback;
    const fps = try fpsText(c, self.live.summary);
    const memory = if (mem.working_set) |bytes| try c.format("{d:.0} MiB", .{mib(bytes)}) else "— MiB";
    const tint = c.list.theme.iconColor(.pulse);
    item.horizontal = .{
        .icon = .pulse,
        .label = fps,
        .tint = tint,
        .secondary = .{ .icon = .memory, .label = memory, .tint = c.list.theme.iconColor(.memory) },
        .mono = true,
        .min_width = 184,
    };
    item.vertical = .{
        .icon = .pulse,
        .tint = tint,
        .tip = try c.format("{s}   {s}    {s}", .{ fps, memory, fallback.tip }),
    };
    return item;
}
pub fn status(self: *const Monitor, c: anytype, r: Rect, active: bool, action: @TypeOf(c).ActionType, tip: []const u8) !void {
    const item = try self.statusItem(c, .{ .tip = tip, .active = active });
    try item.paint(c, r, action);
}
pub fn Actions(comptime Action: type) type {
    return struct {
        pause: Action,
        reset: Action,
        pages: ?struct { overview: Action, memory: Action } = null,
        inspect: ?Action = null,
    };
}
pub fn paint(self: *Monitor, canvas: anytype, b: Rect, actions: Actions(@TypeOf(canvas).ActionType)) !void {
    const data = if (self.held) |*d| d else &self.live;
    const c = canvas.clipped(b);
    const colors = c.colors();
    const y = b.y;
    const header = rect(b.x, y, b.width, 31);
    try c.toolbarSurface(header, 0);
    const paused = self.held != null;
    try c.fill(rect(b.x + 13, y + 12, 6, 6), if (paused) colors.gold else colors.success, 3);
    const state = if (paused) translate(.paused) else translate(.live);
    const pages = if (data.memory != null) actions.pages else null;
    const compact = pages != null and b.width < 325;
    if (!compact) try c.strong(rect(b.x + 25, y, 52, 31), state, 11.9, colors.ink);
    var start: f32 = 78;
    if (pages) |tabs| {
        const offset: f32 = if (compact) 25 else 77;
        const width = std.math.clamp(b.width - offset - 68, 0, 176);
        const icons = width < 139;
        try c.segments(rect(b.x + offset, y + 3, width, 25), &.{
            .{ .label = if (icons) "" else translate(.mem_overview), .icon = if (icons) .pulse else null, .action = tabs.overview, .tip = translate(.mem_overview) },
            .{ .label = if (icons) "" else translate(.mem_modules), .icon = if (icons) .memory else null, .action = tabs.memory, .tip = translate(.mem_page_tip) },
        }, @backingInt(self.page));
        start = offset + width + 10;
    }
    if (b.width >= start + 302 and data.resolution[0] != 0 and data.resolution[1] != 0) {
        try c.vline(b.x + start, y + 8, 15, colors.edge);
        try c.label(rect(b.x + start + 14, y, @min(244, b.width - start - 78), 31), try c.formatText(shared.message(.main_windows), .{ data.resolution[0], data.resolution[1], data.windows }), 11.6, colors.sub);
    }
    if (b.width > start + 427) try c.label(rect(b.x + start + 258, y, 83, 31), data.present_mode, 11.6, colors.sub);
    if (b.width > start + 730) try c.label(rect(b.x + start + 343, y, b.width - start - 425, 31), self.gpu_name, 11.6, colors.muted);
    try c.flatTool(rect(right(b) - 62, y + 3, 26, 25), actions.pause, if (paused) .play else .pause, if (paused) translate(.resume_label) else translate(.pause_updates), paused);
    try c.flatTool(rect(right(b) - 33, y + 3, 26, 25), actions.reset, .refresh, if (pages != null) translate(.mem_counters_reset) else translate(.clear_history), false);
    const body = rect(b.x, y + 31, b.width, b.height - 31);
    if (body.empty()) return;
    if (self.page == .memory) if (data.memory) |*snapshot|
        return MemoryTable.paint(c.clipped(body), body, snapshot, &self.scroll, actions.inspect);
    const columns: usize = if (b.width >= 786) 3 else if (b.width >= 510) 2 else 1;
    const rows: usize = if (columns == 3) 1 else if (columns == 2) 2 else 3;
    const h = @max(156, @floor(body.height / f(rows)));
    const total = h * f(rows);
    self.scroll = @min(self.scroll, ui.index(@ceil(@max(0, total - body.height) / 16)));
    const y0 = body.y - @min(f(self.scroll) * 16, @max(0, total - body.height));
    const w = if (columns == 3) (b.width - 218) * 0.5 else if (columns == 2) b.width * 0.5 else b.width;
    const cells = c.clipped(body);
    const frame_box = rect(b.x, y0, w, h);
    const mem_box = if (columns >= 2) rect(right(frame_box), y0, w, h) else rect(b.x, y0 + h, w, h);
    const stat_box = if (columns == 3) rect(right(mem_box), y0, b.width - w * 2, h) else rect(b.x, y0 + f(rows - 1) * h, b.width, h);
    try chart(cells.clipped(frame_box), data, frame_box, false);
    try chart(cells.clipped(mem_box), data, mem_box, true);
    try self.breakdown(cells.clipped(stat_box), data, stat_box);
    if (columns >= 2) try cells.vline(mem_box.x, y0, h, colors.line) else try cells.hline(b.x, mem_box.y, b.width, colors.line);
    if (columns == 3) try cells.vline(stat_box.x, y0, h, colors.line) else try cells.hline(b.x, stat_box.y, b.width, colors.line);
    if (total > body.height) {
        const thumb = body.height * body.height / total;
        try cells.fill(rect(right(body) - 4, body.y + (body.y - y0) / total * body.height, 3, thumb), cells.scrollThumb(0, false), 1);
    }
}
fn breakdown(self: *const Monitor, c: anytype, data: *const Data, b: Rect) !void {
    const colors = c.colors();
    if (c.clip.empty()) return;
    const frame = data.frames.samples.latest();
    const s = data.summary;
    const info = data.process.latest();
    const rows = [_]struct { []const u8, []const u8, Color }{
        .{ translate(.process_cpu), if (info.cpu_percent) |pc| try c.format("{d:.1}%", .{pc}) else "—", colors.ink },
        .{ translate(.ui_build), if (s.samples > 0) try c.format("{d:.2} ms", .{s.ui_ms}) else "—", colors.sky },
        .{ translate(.gpu_render), if (s.gpu_ms) |ms| try c.format("{d:.2} ms", .{ms}) else if (self.gpu_available) "—" else translate(.n_a), colors.gold },
        .{ translate(.draw_calls), try c.format("{d}", .{frame.calls}), colors.ink },
        .{ translate(.commands), try c.format("{d}", .{frame.commands}), colors.ink },
        .{ translate(.instances), try c.format("{d}", .{frame.instances}), colors.ink },
    };
    const step = @min(29, (b.height - 14) / 6);
    var y = b.y + 7;
    for (rows, 0..) |row, i| {
        if (i == 3) try c.hline(b.x + 15, y, b.width - 30, colors.line);
        try c.label(rect(b.x + 15, y, b.width * 0.48, step), row[0], 11.9, colors.sub);
        try alignRight(c, rect(b.x + b.width * 0.45, y, b.width * 0.55 - 14, step), row[1], row[2]);
        y += step;
    }
}
fn chart(c: anytype, data: *const Data, b: Rect, memory: bool) !void {
    const colors = c.colors();
    if (c.clip.empty()) return;
    const col = if (memory) c.tone(0x56d4ba, 0x007264) else c.tone(0x58aaff, 0x0e63b9);
    const x = b.x + 14;
    const width = b.width - 28;
    const latest = data.process.latest();
    const s = data.summary;
    const chart_h = @min(440, b.height - 82);
    const chart_box = rect(x, b.y + 35, width, chart_h);
    const capacity = if (memory) metrics.ProcessHistory.capacity else @min(180, ui.index(chart_box.width));
    const n = if (memory) data.process.len else @min(data.frames.samples.len, capacity);
    const area = chart_box.inset(3);
    const caption = if (memory) translate(.memory_working_set) else translate(.main_frame_time);
    try c.strong(rect(x, b.y + 2, width - 102, 31), caption, 12, colors.sub);
    try alignRight(c, rect(x + width - 110, b.y + 2, 110, 31), if (memory) try memoryValue(c, latest.working_set) else try fpsText(c, s), col);
    try c.paintStyle(chart_box, c.style(.chart), 0);
    for (1..4) |i| try c.hline(area.x, area.y + f(i) * area.height * 0.25, area.width, c.tone(0x272727, 0xdce2ed));
    for (1..8) |i| try c.vline(area.x + f(i) * area.width * 0.125, area.y, area.height, c.tone(0x202020, 0xe7ecf3));
    // Keep the same arena footprint as the process history fills over a minute.
    const values = (try c.scratch.alloc(f32, capacity))[0..n];
    const secondary = if (memory) (try c.scratch.alloc(f32, capacity))[0..n] else values[0..0];
    const nan = std.math.nan(f32);
    var peak: f32 = if (memory) 1 else @max(2, s.p95_ms);
    for (0..n) |i| {
        if (memory) {
            const point = data.process.at(i);
            values[i] = if (point.working_set) |v| mib(v) else nan;
            secondary[i] = if (point.private_commit) |v| mib(v) else nan;
            peak = @max(peak, secondary[i]);
        } else values[i] = data.frames.samples.at(data.frames.samples.len - n + i).interval_ms;
        peak = @max(peak, values[i]);
    }
    peak = if (memory) @ceil(peak * 1.10 / 16) * 16 else @ceil(peak * 1.08);
    for (values) |*v| v.* /= peak;
    for (secondary) |*v| v.* /= peak;
    if (memory) {
        try c.plot(area, .{ .data = secondary, .color = c.tone(0xbe9bff, 0x7644ae), .area = 0.025, .thickness = 1.05 });
    } else if (s.samples > 0) {
        const y = bottom(area) - area.height * s.p95_ms / peak;
        var dx: f32 = 0;
        while (dx < area.width) : (dx += 8) try c.hline(area.x + dx, y, @min(4, area.width - dx), ui.alpha(colors.muted, 0.45));
    }
    try c.plot(area, .{ .data = values, .color = col });
    const p = c.controls.pointer;
    if (n > 0 and area.contains(p) and c.controls.pressed == null) {
        const idx = @min(n - 1, ui.index((p.x - area.x) / area.width * f(n - 1) + 0.5));
        const px = area.x + area.width * f(idx) / @max(1, f(n - 1));
        try c.vline(px, area.y, area.height, ui.alpha(colors.ink, 0.56));
        if (std.math.isFinite(values[idx])) try c.fill(rect(px - 2.5, bottom(area) - area.height * values[idx] - 2.5, 5, 5), colors.ink, 2.5);
        const label = if (memory) blk: {
            const point = data.process.at(idx);
            break :blk try c.format("−{d:.1}s   {s}", .{ f(latest.time_ms - point.time_ms) / 1000, try memoryValue(c, point.working_set) });
        } else try c.formatText(shared.message(.f_ms), .{ n - 1 - idx, values[idx] * peak });
        const tip = rect(std.math.clamp(px + 9, area.x, @max(area.x, right(area) - 150)), area.y + 3, @min(150, area.width), 21);
        try c.coat(tip, c.tone(0x303030, 0xffffff), 2, 0.5);
        try c.center(tip, label, 11.5, colors.ink);
    } else {
        const limit = try c.format("{d:.0} {s}", .{ peak, if (memory) "MiB" else "ms" });
        try c.label(rect(area.x + 4, area.y, 84, 18), limit, 10.4, colors.muted);
    }
    const y = bottom(chart_box) + 2;
    const first = if (memory) try c.formatText(shared.message(.private), .{try memoryValue(c, latest.private_commit)}) else try c.formatText(shared.message(.avg_ms), .{s.frame_ms});
    const second = if (memory) try c.formatText(shared.message(.peak_working_set), .{try memoryValue(c, latest.peak_working_set)}) else try c.format("P95   {d:.2} ms", .{s.p95_ms});
    const stack = width < 264;
    try c.label(rect(x, y, width, 21), first, 11.4, if (memory) c.tone(0xbe9bff, 0x7644ae) else colors.sub);
    try c.text(rect(x, if (stack) y + 18 else y, width, 21), .{ .value = second, .right = !stack, .size = 11.4, .color = colors.sub });
    if (!stack) try c.label(rect(x, y + 19, width, 19), if (memory) try c.formatText(shared.message(.process_samples), .{n}) else try c.formatText(shared.message(.last_frames), .{n}), 10.9, colors.muted);
}

/// Compact, always-live process readout for the resting title bar. The
/// monitor panel's pause button only freezes the detailed view.
pub fn strip(self: *const Monitor, c: anytype, r: Rect, remote: ?*const metrics.ProcessHistory, source_label: []const u8) !void {
    const fade = self.spectrum.opacity();
    if (fade > 0) {
        const h = @min(28, r.height * 0.9);
        try self.spectrum.paint(c, rect(r.x, ui.cy(r) - h * 0.5, @min(r.width, 792), h));
        if (fade == 1) return;
    }
    const opacity = 1 - fade;
    const colors = c.colors();
    const samples = remote orelse &self.live.process;
    const p = samples.latest();
    const mem = if (p.working_set) |bytes| if (remote != null) try c.format("{d:.1} GiB", .{mib(bytes) / 1024}) else try c.format("{d:.0} MiB", .{mib(bytes)}) else "— MiB";
    // Reserve label, value and separator space before adding the second
    // trace. The memory plot stays in place as the CPU group disappears.
    const min_plot = 240;
    const show_cpu = r.width >= 2 * min_plot + 238;
    const target = std.math.clamp(r.width * 0.30, min_plot, 480);
    const graph_w = @round(@min(target, @max(0, r.width - 128)) * c.scale) / c.scale;
    const y = ui.cy(r);
    const x = r.x;
    try c.label(rect(x, y - 11, 32, 22), if (remote != null) source_label else translate(.ram), 11.8, ui.alpha(if (remote != null) colors.aqua else colors.muted, opacity));
    const plot = rect(x + 36, y - 9, graph_w, 18);
    try trace(samples, c, plot, true, ui.alpha(c.tone(0x56d4ba, 0x007264), opacity));
    try c.code(rect(right(plot) + 11, y - 11, 80, 22), mem, 12.1, ui.alpha(colors.ink, opacity));
    if (show_cpu) {
        const left = right(plot) + 93;
        try c.vline(left - 12, y - 7, 14, ui.alpha(colors.edge, opacity));
        try c.label(rect(left, y - 11, 35, 22), "CPU", 11.9, ui.alpha(colors.muted, opacity));
        const xx = left + 32;
        try trace(samples, c, rect(xx, y - 9, graph_w, 18), false, ui.alpha(c.tone(0x58aaff, 0x0e63b9), opacity));
        const usage = if (p.cpu_percent) |v| try c.format("{d:.1}%", .{v}) else "—";
        try c.code(rect(xx + graph_w + 11, y - 11, 65, 22), usage, 12.1, ui.alpha(colors.ink, opacity));
    }
}
fn trace(history: *const metrics.ProcessHistory, c: anytype, r: Rect, memory: bool, tone: Color) !void {
    const capacity = @min(96, metrics.ProcessHistory.capacity);
    const n = @min(capacity, history.len);
    if (n == 0) return;
    const values = (try c.scratch.alloc(f32, capacity))[0..n];
    var lo = std.math.inf(f32);
    var hi: f32 = 0;
    for (values, 0..) |*v, i| {
        const p = history.at(history.len - n + i);
        const value = if (memory) (if (p.working_set) |bytes| mib(bytes) else std.math.nan(f32)) else p.cpu_percent orelse std.math.nan(f32);
        v.* = value;
        if (std.math.isFinite(value)) {
            lo = @min(lo, value);
            hi = @max(hi, value);
        }
    }
    if (!std.math.isFinite(lo)) return;
    // A minimum span keeps very small fluctuations from filling the graph.
    const range = if (memory) @max(4, hi - lo) else @max(8, hi);
    const base = if (memory) (hi + lo - range) * 0.5 else 0;
    for (values) |*v| v.* = 0.095 + (v.* - base) / range * 0.8;
    var first: usize = 0;
    while (first < n and !std.math.isFinite(values[first])) : (first += 1) {}
    try c.plot(r, .{ .data = values[first..], .color = tone, .thickness = 1.12, .area = 0.076 });
    if (std.math.isFinite(values[n - 1])) {
        const y = bottom(r) - 1 - values[n - 1] * (r.height - 2);
        try c.fill(rect(right(r) - 1.5, y - 1.5, 3, 3), tone, 0);
    }
}

test "pausing freezes the panel and leaves live data available to the status bar" {
    var monitor: Monitor = .{};
    try std.testing.expect(monitor.summarize(0, 1));
    monitor.pause();
    try std.testing.expect(!monitor.summarize(100, 2));
    try std.testing.expectEqual(1, monitor.held.?.windows);
    try std.testing.expectEqual(2, monitor.live.windows);
    monitor.clear();
    try std.testing.expect(monitor.held == null);
    try std.testing.expect(monitor.summarize(110, 2));
}

test "music replaces only the title readout and restores the latest local or remote history" {
    const t = std.testing;
    const Kit = ui.Toolkit(enum { unused });
    var controls: Kit.Controls = .{ .allocator = t.allocator };
    defer controls.deinit();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    var list = @import("../draw_list.zig").List{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    var monitor: Monitor = .{};
    var remote: metrics.ProcessHistory = .{};
    monitor.live.process.push(.{ .working_set = 1024 * 1024, .cpu_percent = 1 });
    monitor.pause();
    for ([_]bool{ false, true }) |ssh| {
        const history = if (ssh) &remote else &monitor.live.process;
        const source = if (ssh) &remote else null;
        const r = rect(17, 0, if (ssh) 164 else 810, 36);
        const c = Kit.Canvas{ .list = &list, .controls = &controls, .scratch = scratch.allocator(), .clip = r, .scale = 1.25, .time = 0 };
        list.clear();
        _ = monitor.spectrum.update(0, true, &.{ 0.42, 0.9, 0.12 });
        try monitor.strip(c, r, source, "SSH");
        try t.expect(list.commands.items.len > 3);
        for (list.commands.items) |item| try t.expect(item.paint == .rectangle);
        history.push(.{ .working_set = 2 * 1024 * 1024 * 1024, .cpu_percent = 23 });
        list.clear();
        _ = monitor.spectrum.update(300, true, null);
        try monitor.strip(c, r, source, "SSH");
        var plots: usize = 0;
        var latest = false;
        for (list.commands.items) |item| {
            if (item.paint == .plot) plots += 1;
            if (item.paint == .text and std.mem.eql(u8, item.paint.text.value, if (ssh) "2.0 GiB" else "2048 MiB")) latest = true;
        }
        try t.expect(latest and plots == (if (ssh) @as(usize, 1) else 2));
        try t.expectEqual(1024 * 1024, monitor.held.?.process.latest().working_set.?);
    }
}
