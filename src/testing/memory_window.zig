//! Exercise real UI, document and Vulkan owners; the host checks all balances
//! again after the last surface and language worker have been destroyed.
const std = @import("std");
const App = @import("../workbench/app.zig");
const UI = @import("zide_ui");
const vk = @import("vulkan");
const api = vk.api;
const events = @import("input.zig");
const capture = @import("frame_capture.zig");
const fixture = @import("scenario.zig").spec(.memory);

pub fn prepare(proc: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(proc.io, fixture.base ++ "/project");
    try cwd.createDirPath(proc.io, fixture.state ++ "/config");
    try cwd.writeFile(proc.io, .{ .sub_path = fixture.state ++ "/config/preferences.json", .data = "{}" });
    try cwd.writeFile(proc.io, .{ .sub_path = fixture.entry.?, .data = "// memory\npub fn example() u32 {\n    return 42;\n}\n" });
}

fn checkOwners(app: *App, manager: *UI.Memory) !void {
    const doc = app.layer.ws.doc();
    const initial = manager.snapshot();
    for ([_]UI.Memory.Domain{ .workspace, .document, .permanent, .frame, .gpu, .cache }) |id| {
        if (initial.get(id).live == 0) return error.UntrackedStorage;
    }
    const buffer = try vk.Buffer.init(app.desk.primary.gpu, .{
        .size = 16384,
        .usage = api.VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
        .memory_properties = api.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT,
    });
    const allocated = manager.snapshot().get(.gpu);
    buffer.deinit();
    if (allocated.live < initial.get(.gpu).live + 16384 or
        manager.snapshot().get(.gpu).live != initial.get(.gpu).live) return error.DeviceBalance;
    doc.move(3, false);
    try doc.insert("x");
    try doc.reflow(92);
    try doc.undo(false);
    try doc.reflow(92);
    const scratch = manager.snapshot().get(.scratch);
    if (scratch.peak == 0 or scratch.samples == 0 or manager.snapshot().get(.document).samples == 0) return error.UntrackedEdit;
    const watch = UI.Memory.guard(app.allocator, .caret, .deny);
    defer watch.end();
    const mark = manager.snapshot().get(.document);
    doc.move(0, false);
    const after = manager.snapshot().get(.document);
    if (mark.denied != after.denied or mark.live != after.live) return error.CaretAllocated;
}

var stage: u8 = 0;
var first_frame: u64 = 0;

pub fn exercise(app: *App, comptime resize: anytype) !void {
    const s = &app.desk.main;
    const panel = &app.monitor;
    const manager = panel.memory_source orelse return error.MissingManager;
    if (app.time() > 30) return error.MemoryProbeTimeout;
    if (s.renderer.post.target == null) return;
    s.request();
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            app.layer.view.reduced = true;
            try app.command(.layout_reset);
            try checkOwners(app, manager);
            app.setLanguage(.zh);
            app.setTheme(.dark);
            app.selectItem(.performance);
            const dock = &app.layer.frame.dock;
            dock.zoom = dock.find(.performance);
            app.desk.invalidate();
        },
        1 => {
            const p = events.findTarget(s, .{ .metrics_page = .memory }) orelse return;
            try events.click(s, p);
            if (panel.page != .memory) return error.PageSelection;
            first_frame = s.renderer.stats.frames;
        },
        2 => {
            if (!events.drawnText(s, "临时计算") or !events.drawnText(s, "复用率")) return error.MissingModuleTable;
            if (s.renderer.stats.frames < first_frame + 40) {
                panel.next_process = 0;
                return;
            }
            const live = manager.snapshot();
            for ([_]UI.Memory.Domain{ .frame, .cache, .gpu }) |id| {
                if (live.get(id).reused == 0) return error.NoFrameReuse;
            }
            try capture.save(app.process.io, app.allocator, s.renderer, "memory-modules");
            try events.click(s, try events.target(s, .cmd(.pause_metrics)));
            const frozen = panel.held.?.memory.?.get(.document).live;
            const a = manager.allocator(.document);
            const block = try a.alloc(u8, 16384);
            defer a.free(block);
            panel.next_process = 0;
            _ = panel.update(@import("win").api.GetTickCount64(), 1, &app.process_usage);
            if (panel.held.?.memory.?.get(.document).live != frozen or panel.live.memory.?.get(.document).live < frozen + block.len)
                return error.PauseChanged;
            try events.click(s, try events.target(s, .cmd(.reset_metrics)));
            if (panel.held != null or panel.live.memory.?.get(.document).allocations != 0 or
                panel.live.memory.?.get(.document).live < block.len) return error.ResetLostLive;
            app.setTheme(.light);
            app.setLanguage(.en);
            try resize(s, 708, 608);
        },
        3 => {
            const body = app.layer.frame.body(.performance);
            if (body.width >= 816 or !events.drawnText(s, "Documents")) return;
            if (s.renderer.stats.frames < first_frame + 72) {
                panel.next_process = 0;
                return;
            }
            try capture.save(app.process.io, app.allocator, s.renderer, "memory-compact");
            try events.wheel(s, .{ .x = UI.controls.cx(body), .y = UI.controls.cy(body) }, -1200);
            if (panel.scroll == 0) return error.MemoryNotScrollable;
        },
        4 => {
            if (!events.drawnText(s, "Jobs & LSP")) return error.LastRowsUnavailable;
            try capture.save(app.process.io, app.allocator, s.renderer, "memory-scroll");
            try events.click(s, try events.target(s, .{ .metrics_page = .overview }));
            if (panel.page != .overview or panel.scroll != 0) return error.OverviewScroll;
        },
        5 => {
            try capture.save(app.process.io, app.allocator, s.renderer, "memory-overview");
            std.debug.print("Document and device balances, frozen samples, reset, compact table, scrolling and overview OK\n", .{});
            return app.command(.quit);
        },
        else => unreachable,
    }
    stage += 1;
}
