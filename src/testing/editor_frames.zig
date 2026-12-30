//! Interactive Vulkan benchmark using the same frame clock as the status bar.
//! Keep content and viewport comparable across runs. Warm up each view before
//! sampling and report real present intervals, including the slower frames.
const std = @import("std");
const App = @import("../workbench/app.zig");
const spec = @import("scenario.zig").spec(.frames);
const project = spec.base ++ "/project";
const Stage = enum { small, large, minimap, scroll, scroll_repeat, middle, spectrum, typing };
var stage: Stage = .small;
var first: ?u64 = null;
var started: f32 = 0;
var opened: ?f32 = null;

// Time from the document mutation through the end of the next redraw.
// This excludes the OS event queue and physical display scanout.
const Typing = struct {
    io: std.Io,
    generation: u64,
    issued: ?std.Io.Timestamp = null,
    last: f32 = 0,
    samples: [40]u64 = undefined,
    n: usize = 0,

    fn painted(self: *Typing) void {
        const start = self.issued orelse return;
        self.samples[self.n] = @intCast(start.durationTo(std.Io.Clock.awake.now(self.io)).toNanoseconds());
        self.n += 1;
        self.issued = null;
    }

    fn exercise(self: *Typing, app: *App, now: f32) !bool {
        const doc = app.layer.ws.doc();
        if (self.issued != null or now - self.last < 0.035) return false;
        if (self.n < self.samples.len) {
            self.last = now;
            self.issued = std.Io.Clock.awake.now(self.io);
            if (self.n % 2 == 0) try doc.insert("x") else try doc.undo(false);
            return false;
        }
        if (now - self.last < 0.12 or doc.index.pending or doc.index.revision != doc.revision) return false;
        if (doc.dirty() or self.generation == doc.index.structure_generation) return error.UnsettledEdit;
        return true;
    }

    fn report(self: *Typing, generation: u64) void {
        std.mem.sort(u64, &self.samples, {}, std.sort.asc(u64));
        std.debug.print("BENCH edit-to-redraw n={d} median_us={d} p95_us={d} structural_updates={d}\n", .{
            self.n, self.samples[self.n / 2] / 1000, self.samples[self.n * 95 / 100 - 1] / 1000, generation - self.generation,
        });
    }
};
var typing: Typing = undefined;

// Observe the UI thread's calls to process.gpa, including arena growth.
// Language workers, driver allocations and OS caches are outside this scope.
threadlocal var painting: bool = false;
var draws: u64 = 0;
var draws_allocating: u64 = 0;
var requests: u64 = 0;
var requested_bytes: u64 = 0;
var before_draw: u64 = 0;
const warmup = 60;

pub fn measurePaint(active: bool) void {
    if (active and first != null) {
        draws += 1;
        before_draw = requests;
        painting = draws > warmup;
        return;
    }
    if (painting and before_draw != requests) draws_allocating += 1;
    if (!active and stage == .typing) typing.painted();
    painting = false;
}

pub const Meter = struct {
    child: std.mem.Allocator,
    const Alignment = std.mem.Alignment;

    pub fn allocator(self: *Meter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn childAllocator(ctx: *anyopaque) std.mem.Allocator {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        return self.child;
    }
    fn record(old: usize, len: usize) void {
        if (painting and len > old) {
            requests += 1;
            requested_bytes += len - old;
        }
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const ptr = childAllocator(ctx).rawAlloc(len, alignment, ra) orelse return null;
        record(0, len);
        return ptr;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) bool {
        if (!childAllocator(ctx).rawResize(memory, alignment, len, ra)) return false;
        record(memory.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
        const ptr = childAllocator(ctx).rawRemap(memory, alignment, len, ra) orelse return null;
        record(memory.len, len);
        return ptr;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
        childAllocator(ctx).rawFree(memory, alignment, ra);
    }
};

pub fn prepare(init: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, project);
    try cwd.writeFile(init.io, .{ .sub_path = project ++ "/unicode.zig", .data = @embedFile("bench-unicode") });
    // A short control file leaves room in the same viewport for the outline.
    var source: std.ArrayList(u8) = .empty;
    for (0..99) |i| try source.print(init.arena.allocator(), "pub const value{d}: usize = {d};\n", .{ i, i });
    try cwd.writeFile(init.io, .{ .sub_path = spec.entry.?, .data = source.items });
}

fn openUnicode(app: *App) !void {
    const path = try std.Io.Dir.cwd().realPathFileAlloc(app.process.io, project ++ "/unicode.zig", app.allocator);
    defer app.allocator.free(path);
    const start = app.time();
    try app.openFile(path);
    opened = (app.time() - start) * 1000;
}

pub fn exercise(app: *App) !void {
    const surface = &app.desk.main;
    const now = app.time();
    surface.live_until = now + 1;
    surface.request();
    const stats = &app.monitor.live;
    const frame = surface.renderer.stats.frames;
    if (now > 90) return error.BenchmarkTimeout;
    if (frame == 0) return;
    // A real pointer crossing the probe must not roll the title bar or open
    // a hover card in the measured frames. Never move the system cursor.
    if (!std.meta.eql(surface.controls.pointer, @import("../workbench/interface.zig").none))
        try @import("input.zig").send(surface, .pointer_left);
    const doc = app.layer.ws.doc();
    if (stage != .small and !std.mem.eql(u8, doc.name(), "unicode.zig")) return error.UnexpectedBenchmarkFile;

    if (first == null) {
        // Each phase can surface a different allocation site. Keep all live
        // storage, but allow Debug's first-growth trace to fire again.
        if (@import("builtin").mode == .debug) {
            if (app.monitor.memory_source) |source| source.resetStats();
        }
        draws = 0;
        draws_allocating = 0;
        requests = 0;
        requested_bytes = 0;
        first = frame;
        started = now;
        return;
    }
    if (stage == .scroll or stage == .scroll_repeat) {
        doc.goal_y = @mod((now - started) * 1050, @max(app.layer.view.max_y, 1));
        doc.reveal = false;
    }
    if (stage == .spectrum) {
        // Exercise the active music strip without depending on playback.
        const ms: u64 = @intFromFloat(now * 1000);
        const accent: f32 = if (ms % 440 < 65) 0.75 else 0.20;
        _ = app.monitor.spectrum.update(ms, false, &.{ accent, 0.10, 0.44, accent, 0.32, 0.08, 0.35, 0.18 });
    }
    if (stage == .typing and !try typing.exercise(app, now)) return;
    if (frame - first.? < 300 or now - started < 1.5) return;
    const expect_map = stage != .small and stage != .large;
    if (stage == .spectrum and app.monitor.spectrum.opacity() != 1) return error.InactiveSpectrum;
    if ((app.layer.view.map.width > 0) != expect_map) return error.IncorrectMinimap;
    const sample = stats.frames.summary();
    const latest = stats.frames.samples.latest();
    if (sample.samples < 8) return error.InsufficientSamples;
    if (stage == .small) std.debug.print("BENCH {s} {s} {d}x{d} {s}\n", .{
        @tagName(@import("builtin").mode), app.monitor.gpu_name, stats.resolution[0], stats.resolution[1], stats.present_mode,
    });
    if (stage == .minimap) std.debug.print("BENCH semantic spans={d} requests={d}\n", .{ doc.semantic.spans.len, app.layer.language.manager.semantic_ticket });
    if (stage == .scroll) std.debug.print("BENCH scroll-end semantic spans={d} requests={d}\n", .{ doc.semantic.spans.len, app.layer.language.manager.semantic_ticket });
    std.debug.print("BENCH {s} {d} lines | fps={d:.1} frame={d:.3} p95={d:.3} ui={d:.3} gpu={d:.3} ms | commands={d} calls={d} quads={d} open_ms={?d:.2}\n", .{
        @tagName(stage), doc.lineCount(), sample.fps,       sample.frame_ms, sample.p95_ms, sample.ui_ms, sample.gpu_ms orelse -1,
        latest.commands, latest.calls,    latest.instances, opened,
    });
    const memory = stats.process.latest();
    std.debug.print("BENCH {s} command_capacity={d} offset_capacity={d} quad_capacity={d}\n", .{
        @tagName(stage), surface.list.commands.capacity, surface.renderer.text.offsets.capacity, surface.renderer.text.quads.capacity,
    });
    std.debug.print("BENCH {s} paint_gpa={d} bytes={d} allocating_frames={d}/{d} scratch={d} working_set={d} private_commit={d}\n", .{
        @tagName(stage),
        requests,
        requested_bytes,
        draws_allocating,
        draws -| warmup,
        surface.scratch.queryCapacity(),
        memory.working_set orelse 0,
        memory.private_commit orelse 0,
    });
    if (stage == .minimap) try @import("frame_capture.zig").save(app.process.io, app.allocator, surface.renderer, "bench-minimap");
    first = null;
    opened = null;
    switch (stage) {
        .small => {
            try openUnicode(app);
            stage = .large;
        },
        .large => {
            app.layer.view.minimap = true;
            stage = .minimap;
        },
        .minimap => stage = .scroll,
        .scroll => {
            // Replay the same route after the first pass warmed glyphs and
            // reached the high-water mark for visible rows and draw commands.
            doc.scroll_y = 0;
            doc.goal_y = 0;
            stage = .scroll_repeat;
        },
        .scroll_repeat => {
            doc.scroll_y = app.layer.view.max_y * 0.5;
            doc.goal_y = doc.scroll_y;
            stage = .middle;
        },
        .middle => stage = .spectrum,
        .spectrum => {
            doc.move(doc.startOf(doc.lineCount() / 2), false);
            typing = .{ .io = app.process.io, .generation = doc.index.structure_generation };
            stage = .typing;
        },
        .typing => {
            typing.report(doc.index.structure_generation);
            return app.command(.quit);
        },
    }
}
