//! Replay a frozen draw list so moving the light or its pointer reflection
//! cannot change the clock, caret, performance readings or hover selections.
const std = @import("std");
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const capture = @import("frame_capture.zig");
const events = @import("input.zig");
const Light = @import("zide_ui").Light;

fn strip(app: *App, item: ui.Dock.Item) ui.Rect {
    const frame = &app.layer.frame;
    return frame.dock.regions(frame.dock.find(item).?, frame.tab_height).strip;
}

fn target(app: *App, item: ui.Dock.Item) [2]f32 {
    const s = &app.desk.main;
    const size = s.renderer.post.target.?.extent;
    const header = strip(app, item);
    return .{ ui.cx(header) / (ui.f(size.width) / s.scale), ui.cy(header) / (ui.f(size.height) / s.scale) };
}

/// Let the normal event loop repaint between actions. Empty panel areas must
/// work as well as tabs, while just crossing another group must not steal focus.
pub fn checkInput(app: *App, step: *u8) !bool {
    const s = &app.desk.main;
    const frame = &app.layer.frame;
    const editor = ui.Dock.Item.doc(app.layer.ws.active);
    const expected: ui.Dock.Item = switch (step.*) {
        1, 2 => .outline,
        3 => .browser,
        else => editor,
    };
    if (frame.dock.selected != frame.dock.find(expected)) return error.WrongActivePanel;
    const goal = target(app, expected);
    if (!std.meta.eql(s.renderer.focus_target, @as(?[2]f32, goal))) return false;
    const outline = frame.body(.outline);
    const files = app.layer.browser.view;
    const blank = ui.Point{ .x = ui.right(files) - 32, .y = ui.cy(files) };
    switch (step.*) {
        0 => try events.click(s, .{ .x = ui.cx(outline), .y = ui.cy(outline) }),
        1 => try events.move(s, blank),
        2 => try events.click(s, blank),
        3 => {
            try events.click(s, try events.tab(s, editor));
            try events.send(s, .pointer_left);
        },
        else => return true,
    }
    step.* += 1;
    return false;
}

fn draw(app: *App, seconds: f32) !void {
    const s = &app.desk.main;
    const r = s.renderer;
    const extent = r.post.target.?.extent;
    const calls = r.stats.draw_calls;
    if (try r.draw(extent.width, extent.height, s.scale, seconds, r.theme.tone(0x101010, 0xdfe4ed), s.list.commands.items)) return error.UnexpectedResize;
    if (r.stats.draw_calls != calls) return error.LightingChangedDrawCount;
}

fn pixels(app: *App, comptime name: []const u8) ![]u8 {
    const r = app.desk.main.renderer;
    try capture.save(app.process.io, app.allocator, r, name);
    const size: usize = @as(usize, r.post.target.?.extent.width) * r.post.target.?.extent.height * 4 + 54;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(app.process.io, ".zig-cache/proofs/" ++ name ++ ".bmp", app.allocator, .limited(size + 1));
    errdefer app.allocator.free(bytes);
    if (bytes.len != size) return error.IncompleteLightCapture;
    return bytes;
}

fn difference(a: []const u8, b: []const u8, bounds: ui.Rect, width: usize, scale: f32) !f32 {
    const left: usize = @intFromFloat(@ceil(bounds.x * scale));
    const top: usize = @intFromFloat(@ceil(bounds.y * scale));
    const right: usize = @intFromFloat(@floor((bounds.x + bounds.width) * scale));
    const bottom: usize = @intFromFloat(@floor((bounds.y + bounds.height) * scale));
    if (left >= right or top >= bottom) return error.NoLightSample;
    var shift: i64 = 0;
    for (top..bottom) |y| {
        for (left..right) |x| {
            const i = 54 + (y * width + x) * 4;
            shift += @as(i64, a[i + 1]) - b[i + 1];
        }
    }
    return @as(f32, @floatFromInt(shift)) / @as(f32, @floatFromInt((bottom - top) * (right - left)));
}

/// Compare complete pixels, including selected rows and thumbnail backgrounds.
/// An average would miss opposite changes that cancel each other out.
fn stableRegion(name: []const u8, bounds: ui.Rect, width: usize, scale: f32, reference: []const u8, samples: []const []const u8) !usize {
    if (bounds.empty()) return error.MissingContentRegion;
    const x: usize = @intFromFloat(@ceil(bounds.x * scale));
    const y: usize = @intFromFloat(@ceil(bounds.y * scale));
    const end_x: usize = @intFromFloat(@floor(ui.right(bounds) * scale));
    const end_y: usize = @intFromFloat(@floor(ui.bottom(bounds) * scale));
    if (x >= end_x or y >= end_y or end_x > width or end_y > (reference.len - 54) / (4 * width)) return error.BadContentBounds;
    const stride = 4 * (end_x - x);
    for (y..end_y) |row| {
        const offset = 54 + 4 * (row * width + x);
        for (samples) |sample| {
            if (!std.mem.eql(u8, reference[offset..][0..stride], sample[offset..][0..stride])) {
                std.debug.print("Lighting changed {s} at pixel row {d}\n", .{ name, row });
                return error.LitContentRegion;
            }
        }
    }
    return (end_x - x) * (end_y - y);
}

pub fn verify(app: *App, comptime palette: []const u8) !void {
    const s = &app.desk.main;
    const r = s.renderer;
    if (!r.reduce_motion or r.render_style != .matte or r.light_mode != .focus) return error.UnexpectedLightSettings;
    const old_contrast = r.appearance.high_contrast;
    const old_motion = r.motion;
    const old_target = r.focus_target;
    const old_track = r.focus_track;
    defer {
        r.focus_target = old_target;
        r.focus_track = old_track;
        r.motion = old_motion;
        r.appearance.high_contrast = old_contrast;
        r.reduce_motion = true;
        r.light_mode = .focus;
    }
    r.appearance.high_contrast = false;
    r.motion = .{};
    const prefix = "matte-" ++ palette;
    const half_period = r.light.period_seconds * 0.5;
    r.reduce_motion = false;
    r.light_mode = .dynamic;
    try draw(app, 0);
    const left = try pixels(app, prefix ++ "-left");
    defer app.allocator.free(left);
    try draw(app, half_period);
    const right = try pixels(app, prefix ++ "-right");
    defer app.allocator.free(right);

    const width = r.post.target.?.extent.width;
    const bar = app.layer.frame.bounds(.title).inset(2);
    var patch = bar;
    patch.width = bar.width * 0.25;
    patch.x += bar.width * 0.1;
    const a = try difference(left, right, patch, width, s.scale);
    patch.x += bar.width * 0.55;
    const b = try difference(left, right, patch, width, s.scale);
    if (a < 3 or b > -3) return error.NoLightTravel;

    const browser = &app.layer.browser;
    const panel = app.layer.frame.body(.browser);
    const toolbar = ui.rect(panel.x, panel.y, panel.width, browser.view.y - panel.y);
    if (toolbar.empty() or browser.view.empty() or browser.tree.empty()) return error.MissingBrowserRegion;
    const tools = ui.rect(toolbar.x + 3, toolbar.y + 2, toolbar.width * 0.25, toolbar.height - 4);
    if (try difference(left, right, tools, width, s.scale) < 1) return error.UnlitBrowserToolbar;
    r.motion = .{ .pointer = .{ browser.view.x + 55, browser.view.y + 42 }, .hover = 1, .view = .{ 0.7, -0.25 } };
    try draw(app, 0);
    const pointer = try pixels(app, prefix ++ "-pointer");
    defer app.allocator.free(pointer);
    r.motion = .{};
    r.light_mode = .off;
    try draw(app, half_period);
    const off = try pixels(app, prefix ++ "-off");
    defer app.allocator.free(off);
    if (std.mem.eql(u8, left, off)) return error.LightDidNotSwitchOff;
    const samples = &[_][]const u8{ right, off, pointer };
    const files = ui.rect(panel.x, browser.view.y, panel.width, ui.bottom(panel) - browser.view.y);
    const code_count = try stableRegion("code", app.layer.view.content().inset(3), width, s.scale, left, samples);
    const files_count = try stableRegion("file browser", files, width, s.scale, left, samples);
    const outline_count = try stableRegion("outline", app.layer.frame.body(.outline), width, s.scale, left, samples);
    r.light_mode = .fixed;
    try draw(app, half_period);
    const fixed = try pixels(app, prefix ++ "-fixed");
    defer app.allocator.free(fixed);
    if (!std.mem.eql(u8, left, fixed)) return error.FixedLightStillMoving;
    r.light_mode = .dynamic;
    r.reduce_motion = true;
    try draw(app, half_period);
    const still = try pixels(app, prefix ++ "-still");
    defer app.allocator.free(still);
    if (!std.mem.eql(u8, left, still)) return error.ReducedMotionStillMoving;
    std.debug.print("{s} key delta {d:.1}/{d:.1}, stable pixels: {d} code, {d} files, {d} outline, static reduced motion, {d} draws OK\n", .{ prefix, a, b, code_count, files_count, outline_count, r.stats.draw_calls });
    try verifyFocus(app, prefix, off, files, tools);
}

fn verifyFocus(app: *App, comptime prefix: []const u8, off: []const u8, files: ui.Rect, tools: ui.Rect) !void {
    const s = &app.desk.main;
    const r = s.renderer;
    const w = r.post.target.?.extent.width;
    const document = ui.Dock.Item.doc(app.layer.ws.active);
    r.light_mode = .focus;
    r.reduce_motion = false;
    r.focus_target = target(app, document);
    try draw(app, 0);
    const editor = try pixels(app, prefix ++ "-focus-editor");
    defer app.allocator.free(editor);
    r.focus_target = target(app, .outline);
    try draw(app, 1);
    try draw(app, 1 + Light.Focus.duration * 0.5);
    const middle = try pixels(app, prefix ++ "-focus-moving");
    defer app.allocator.free(middle);
    try draw(app, 1 + Light.Focus.duration);
    const outline = try pixels(app, prefix ++ "-focus-outline");
    defer app.allocator.free(outline);
    if (std.mem.eql(u8, middle, editor) or std.mem.eql(u8, middle, outline)) return error.NoFocusTransition;
    try draw(app, 50);
    const idle = try pixels(app, prefix ++ "-focus-idle");
    defer app.allocator.free(idle);
    if (!std.mem.eql(u8, idle, outline)) return error.FocusLightDrift;
    r.focus_target = target(app, .browser);
    r.reduce_motion = true;
    try draw(app, 50);
    const browser = try pixels(app, prefix ++ "-focus-files");
    defer app.allocator.free(browser);
    const a = try difference(editor, outline, strip(app, document), w, s.scale);
    const b = try difference(outline, editor, strip(app, .outline), w, s.scale);
    const c = try difference(browser, outline, tools, w, s.scale);
    if (a < 3 or b < 3 or c < 3) return error.MissingFocusHighlight;
    const samples = &[_][]const u8{ editor, middle, outline, browser };
    _ = try stableRegion("code", app.layer.view.content().inset(3), w, s.scale, off, samples);
    _ = try stableRegion("files", files, w, s.scale, off, samples);
    _ = try stableRegion("outline", app.layer.frame.body(.outline), w, s.scale, off, samples);
    r.appearance.high_contrast = true;
    try draw(app, 51);
    const contrast = try pixels(app, prefix ++ "-focus-contrast");
    defer app.allocator.free(contrast);
    if (!std.mem.eql(u8, off, contrast)) return error.ContrastLightLeak;
    std.debug.print("{s} focus delta editor {d:.1}, outline {d:.1}, files {d:.1}, stable interiors and idle light OK\n", .{ prefix, a, b, c });
}
