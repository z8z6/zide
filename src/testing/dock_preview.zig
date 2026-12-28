//! Pause a native drag before releasing it. Compare a frozen Vulkan command
//! list with and without its final backdrop, then exercise the OS drop sheet.
const std = @import("std");
const api = @import("win").api;
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const input = @import("input.zig");
const capture = @import("frame_capture.zig");

var phase: u8 = 0;
var next: f32 = 0;
var placement: api.RECT = undefined;

fn pixels(app: *App, end: usize, comptime file: []const u8) ![]u8 {
    const s = &app.desk.main;
    const r = s.renderer;
    const extent = r.post.target.?.extent;
    if (try r.draw(extent.width, extent.height, s.scale, 0, r.theme.tone(0x101010, 0xdfe4ed), s.list.commands.items[0..end])) return error.PreviewResized;
    try capture.save(app.process.io, app.allocator, r, file);
    const size = 54 + @as(usize, extent.width) * extent.height * 4;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(app.process.io, ".zig-cache/proofs/" ++ file ++ ".bmp", app.allocator, .limited(size + 1));
    errdefer app.allocator.free(bytes);
    if (bytes.len != size) return error.IncompleteCapture;
    return bytes;
}

pub fn verifyGlass(app: *App, comptime name: []const u8) !void {
    const s = &app.desk.main;
    const drag = app.layer.host.drag orelse return error.PreviewLostDrag;
    const drop = drag.drop orelse return error.MissingDockTarget;
    var index: ?usize = null;
    for (s.list.commands.items, 0..) |cmd, i| {
        if (cmd.paint != .backdrop) continue;
        if (index != null or !std.meta.eql(cmd.bounds, drop.preview.inset(2))) return error.BadPreviewBounds;
        index = i;
    }
    const end = index orelse return error.NoFrostedPreview;
    const clear = try pixels(app, end, name ++ "-before");
    defer app.allocator.free(clear);
    const frosted = try pixels(app, end + 1, name);
    defer app.allocator.free(frosted);
    const region = s.list.commands.items[end].bounds;
    const left = ui.index(@round(region.x * s.scale));
    const top = ui.index(@round(region.y * s.scale));
    const right = ui.index(@round(ui.right(region) * s.scale));
    const bottom = ui.index(@round(ui.bottom(region) * s.scale));
    const size = s.renderer.post.target.?.extent;
    var before: usize = 0;
    var after: usize = 0;
    var outside: usize = 0;
    for (0..size.height) |y| {
        for (0..size.width) |x| {
            const i = 54 + (y * size.width + x) * 4;
            if (x < left or x >= right or y < top or y >= bottom or (x == left and y == top)) {
                if (!std.mem.eql(u8, clear[i..][0..4], frosted[i..][0..4])) return error.PreviewLeaked;
                outside += 1;
            } else if (x > left + 6 and x + 6 < right and y > top + 6 and y + 6 < bottom) {
                before += @abs(@as(i32, clear[i + 1]) - clear[i - 3]);
                after += @abs(@as(i32, frosted[i + 1]) - frosted[i - 3]);
            }
        }
    }
    std.debug.print("{s}: {d} outside pixels unchanged, horizontal detail {d} -> {d}\n", .{ name, outside, before, after });
    if (outside == 0 or after == 0 or after * 5 > before * 4) return error.MissingBackgroundBlur;
}

fn checkSheet(app: *App, s: *App.Surface, p: ui.Point) !api.RECT {
    const sheet = &app.desk.preview;
    if (!sheet.visible or api.IsWindowVisible(sheet.hwnd) == 0) {
        std.debug.print("Placement test phase {d}: drag={any}, capture={}, visible={}, hwnd={any}\n", .{
            phase, app.layer.host.drag, api.GetCapture() == s.window.hwnd, sheet.visible, sheet.hwnd,
        });
        return error.NoPlacementSheet;
    }
    if (api.GetActiveWindow() == sheet.hwnd or api.GetCapture() != s.window.hwnd or
        api.WindowFromPoint(s.screenPoint(p)) == sheet.hwnd) return error.PreviewInterceptedInput;
    var r: api.RECT = undefined;
    if (api.GetWindowRect(sheet.hwnd, &r) == 0) return error.BadSheetBounds;
    std.debug.print("External placement {d} x {d}, DWM acrylic {}\n", .{ r.right - r.left, r.bottom - r.top, sheet.acrylic });
    return r;
}

pub fn exercise(app: *App, id: ui.Dock.Id) !bool {
    if (app.time() < next) return false;
    const s = &app.desk.main;
    const frame = &app.layer.frame;
    const editor = frame.body(.doc(app.layer.ws.active));
    // Far enough in from the edge to miss the old 135 dp split zone.
    const target = ui.Point{ .x = editor.x + @min(190, editor.width * 0.27), .y = ui.cy(editor) };
    const center = ui.Point{ .x = ui.cx(editor), .y = ui.cy(editor) };
    switch (phase) {
        0, 2 => {
            const start = if (phase == 0) try input.target(s, .{ .dock = .{ .group = id } }) else try input.tab(s, .outline);
            const covered = api.WindowFromPoint(s.screenPoint(target)) != s.window.hwnd;
            if (covered) try s.window.setTopmost(true);
            defer if (covered) s.window.setTopmost(false) catch {};
            try input.mouseLeft(s, start, true);
            try input.dragTo(s, target, false);
        },
        1 => {
            if (s.window.cursor != .arrow) return error.MoveCursorDuringDock;
            try verifyGlass(app, "dock-preview-dark");
            try input.key(s, api.VK_ESCAPE, .{});
            if (app.layer.host.dragging() or frame.dock.n_floating != 0) return error.DockCancelFailed;
            try app.command(.theme_light);
        },
        3 => {
            try verifyGlass(app, "dock-preview-light");
            try input.keyAction(s, api.VK_SHIFT, .{ .shift = true }, .press);
            _ = try checkSheet(app, s, target);
        },
        4 => {
            _ = try checkSheet(app, s, target);
            // Re-enter through the sheet itself, without moving the pointer.
            const covered = api.WindowFromPoint(s.screenPoint(target)) != s.window.hwnd;
            if (covered) try s.window.setTopmost(true);
            defer if (covered) s.window.setTopmost(false) catch {};
            try input.keyAction(s, api.VK_SHIFT, .{}, .release);
            const drop = app.layer.host.drag.?.drop orelse return error.LostTargetBehindSheet;
            if (app.desk.preview.visible or drop.side != .left) return error.SheetDidNotYield;
            try input.dragTo(s, center, false);
            _ = try checkSheet(app, s, center);
            try input.dragTo(s, target, false);
            if (app.desk.preview.visible or app.layer.host.drag.?.drop.?.side != .left) return error.StaleCenterSheet;
            try input.dragTo(s, center, false);
            _ = try checkSheet(app, s, center);
            try input.key(s, api.VK_ESCAPE, .{});
            if (app.desk.preview.visible or api.IsWindowVisible(app.desk.preview.hwnd) != 0 or frame.dock.n_floating != 0)
                return error.CancelLeftSheet;
            try app.command(.theme_dark);
        },
        else => return true,
    }
    phase += 1;
    next = app.time() + 0.28;
    app.desk.invalidate();
    return false;
}

pub fn detach(s: *App.Surface, app: *App, start: ui.Point) !void {
    const editor = app.layer.frame.body(.doc(app.layer.ws.active));
    const p = ui.Point{ .x = ui.cx(editor), .y = ui.cy(editor) };
    const covered = api.WindowFromPoint(s.screenPoint(p)) != s.window.hwnd;
    if (covered) try s.window.setTopmost(true);
    defer if (covered) s.window.setTopmost(false) catch {};
    if (api.WindowFromPoint(s.screenPoint(p)) != s.window.hwnd) return error.CenterCovered;
    try input.mouseLeft(s, start, true);
    try input.dragTo(s, p, false);
    placement = try checkSheet(app, s, p);
    if (app.layer.frame.dock.n_floating != 0 or app.layer.host.drag.?.drop.?.side != .floating)
        return error.PrematureCenterDrop;
    try input.mouseLeft(s, p, false);
    if (app.desk.preview.visible) return error.ReleaseLeftSheet;
}

pub fn checkPlacement(s: *App.Surface) !void {
    var actual: api.RECT = undefined;
    if (api.GetWindowRect(s.window.hwnd, &actual) == 0 or !std.meta.eql(actual, placement)) return error.PreviewPlacementMismatch;
}
