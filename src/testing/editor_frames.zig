//! Interactive Vulkan benchmark using the same frame clock as the status bar.
//! Keep content and viewport comparable across runs. Warm up each view before
//! sampling and report real present intervals, including the slower frames.
const std = @import("std");
const App = @import("../workbench/app.zig");
const spec = @import("scenario.zig").spec(.frames);
const project = spec.base ++ "/project";
const Stage = enum { small, large, minimap, scroll, middle, spectrum };
var stage: Stage = .small;
var first: ?u64 = null;
var started: f32 = 0;
var opened: ?f32 = null;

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
        first = frame;
        started = now;
        return;
    }
    if (stage == .scroll) {
        doc.goal_y = @mod((now - started) * 1050, @max(app.layer.view.max_y, 1));
        doc.reveal = false;
    }
    if (stage == .spectrum) {
        // Exercise the active music strip without depending on playback.
        const ms: u64 = @intFromFloat(now * 1000);
        const accent: f32 = if (ms % 440 < 65) 0.75 else 0.20;
        _ = app.monitor.spectrum.update(ms, false, &.{ accent, 0.10, 0.44, accent, 0.32, 0.08, 0.35, 0.18 });
    }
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
            doc.scroll_y = app.layer.view.max_y * 0.5;
            doc.goal_y = doc.scroll_y;
            stage = .middle;
        },
        .middle => stage = .spectrum,
        .spectrum => return app.command(.quit),
    }
}
