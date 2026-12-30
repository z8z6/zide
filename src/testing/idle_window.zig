//! Measure whole idle intervals, including work between paints and other threads.
const std = @import("std");
const App = @import("../workbench/app.zig");
const UI = @import("zide_ui");
const events = @import("input.zig");
const fixture = @import("scenario.zig").spec(.idle);

pub fn prepare(proc: std.process.Init) !void {
    extended = std.mem.eql(u8, proc.environ_map.get(fixture.flag.?) orelse "", "long");
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(proc.io, fixture.base ++ "/project");
    // Keep the analyzer in the fixture even while the host repository is changing.
    try cwd.writeFile(proc.io, .{ .sub_path = fixture.base ++ "/project/build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });
    try cwd.createDirPath(proc.io, fixture.state ++ "/config");
    try cwd.writeFile(proc.io, .{ .sub_path = fixture.state ++ "/config/preferences.json", .data = "{}" });
    try cwd.writeFile(proc.io, .{ .sub_path = fixture.entry.?, .data = "pub fn example() u32 {\n    return 42;\n}\n" });
}

const Stage = enum { editor, memory, overview, welcome };
var stage: Stage = .editor;
var extended = false;
var entered: f32 = 0;
var frame: u64 = 0;
var start: ?UI.Memory.Snapshot = null;
var sample_at: f32 = 0;
var failures: usize = 0;

pub fn exercise(app: *App) !void {
    const surface = &app.desk.main;
    const now = app.time();
    if (now > 125) return error.IdleTimeout;
    surface.request();
    if (surface.renderer.post.target == null) return;
    if (!std.meta.eql(surface.controls.pointer, @import("../workbench/interface.zig").none))
        try events.send(surface, .pointer_left);
    const manager = app.monitor.memory_source orelse return error.MissingManager;
    const frames = surface.renderer.stats.frames;
    if (start == null) {
        if (now - entered < @as(f32, if (stage == .editor) 4 else 1.5) or frames - frame < 60) return;
        start = manager.snapshot();
        sample_at = now;
        frame = frames;
        return;
    }
    const duration: f32 = switch (stage) {
        .editor => 9,
        .overview => if (extended) 64 else 3,
        else => 3,
    };
    if (now - sample_at < duration) return;
    if (frames - frame < 2) return error.NoIdlePaints;
    const end = manager.snapshot();
    std.debug.print("IDLE {s} {d:.2}s {d} frames\n", .{ @tagName(stage), now - sample_at, frames - frame });
    for (UI.Memory.domains) |id| {
        const before = start.?.get(id);
        const after = end.get(id);
        if (after.allocations == before.allocations and after.growths == before.growths and after.denied == before.denied) continue;
        std.debug.print("  {s}: allocs={d} growths={d} denied={d} bytes={d}->{d}\n", .{ @tagName(id), after.allocations - before.allocations, after.growths - before.growths, after.denied - before.denied, before.live, after.live });
        failures += 1;
    }
    start = null;
    entered = now;
    frame = frames;
    const dock = &app.layer.frame.dock;
    switch (stage) {
        .editor => {
            if (!std.mem.eql(u8, app.layer.ws.doc().name(), "sample.zig")) return error.MissingIdleDocument;
            app.selectItem(.performance);
            dock.zoom = dock.find(.performance);
            app.monitor.selectPage(.memory);
            app.desk.invalidate();
            stage = .memory;
        },
        .memory => {
            if (app.monitor.page != .memory) return error.MissingMemoryPanel;
            try events.click(surface, try events.target(surface, .{ .metrics_page = .overview }));
            stage = .overview;
        },
        .overview => {
            if (app.monitor.page != .overview) return error.MissingOverview;
            const history = &app.monitor.live.process;
            if (extended and history.len != history.items.len) return error.ProcessHistoryIncomplete;
            dock.zoom = null;
            try app.command(.layout_reset);
            try app.command(.close_tab);
            stage = .welcome;
        },
        .welcome => {
            if (!app.layer.ws.doc().start_page) return error.MissingStartPage;
            if (failures != 0) return error.IdleAllocated;
            return app.command(.quit);
        },
    }
}
